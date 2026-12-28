import AppKit
import FlutterMacOS
import Foundation
import QuartzCore

/// `FlutterPlatformViewFactory` for `com.alexmercerind/media_kit_video/composition/v1/view`.
///
/// Creation arguments only carry `{v, hostId}`. The registry resolves the
/// session by `hostId` and attaches this view's platform-view id.
final class PlaybackViewFactory: NSObject, FlutterPlatformViewFactory {
  private weak var registry: CompositionRegistry?

  init(registry: CompositionRegistry) {
    self.registry = registry
    super.init()
  }

  func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? {
    return FlutterStandardMessageCodec.sharedInstance()
  }

  func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
    let payload = CompositionWire.dictionary(args)
    let hostId = CompositionWire.string(payload["hostId"]) ?? ""
    let view = PlaybackHostView()
    view.viewId = viewId
    view.hostId = hostId
    view.registry = registry
    registry?.registerView(view, hostId: hostId, viewId: viewId)
    return view
  }
}

/// Host view for the native playback output: the GL layer draws video, the
/// overlay host draws subtitles and danmaku, and the view passes pointer input
/// through so Flutter owns interaction. A `CALayer` mask is used while the
/// first frame of a new media generation is pending.
final class PlaybackHostView: NSView {
  var viewId: Int64 = -1
  var hostId: String = ""
  weak var registry: CompositionRegistry?

  /// Native video layer (float EDR `CAOpenGLLayer`).
  private(set) var playbackLayer: PlaybackGLLayer?
  /// Native text/danmaku overlay.
  private(set) var overlayHost: OverlayHost?
  /// Opaque cover shown between `beginMedia` and the first committed frame.
  private(set) var maskLayer: CALayer?

  private var screenObserver: NSObjectProtocol?
  private var backingObserver: NSKeyValueObservation?
  private var resizeObserver: NSObjectProtocol?
  private var lastBoundsSize: CGSize = .zero

  var isOccluded: Bool {
    guard let window = window else { return true }
    return !window.isVisible || window.isMiniaturized || window.occlusionState.contains(.visible) == false
  }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    commonInit()
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
    commonInit()
  }

  private func commonInit() {
    wantsLayer = true
    layer?.backgroundColor = NSColor.black.cgColor
    layer?.masksToBounds = true
    autoresizingMask = [.width, .height]

    let selection = PlaybackGLFormat.select()
    let glLayer = PlaybackGLLayer(selection: selection) { [weak self] context, fbo, width, height in
      guard let self = self else {
        return PlaybackGLLayer.DrawResult(rendered: false, skipped: true, contextChanged: false)
      }
      return self.handleDraw(context: context, fbo: fbo, width: width, height: height)
    }
    glLayer.frame = bounds
    glLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
    layer?.addSublayer(glLayer)
    playbackLayer = glLayer

    let overlay = OverlayHost(frame: bounds)
    overlay.autoresizingMask = [.width, .height]
    addSubview(overlay)
    overlayHost = overlay

    let mask = CALayer()
    mask.backgroundColor = NSColor.black.cgColor
    mask.frame = bounds
    mask.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
    layer?.addSublayer(mask)
    maskLayer = mask
    setMasked(true)
  }

  /// Shows or hides the opaque cover used while a generation is pending.
  func setMasked(_ masked: Bool) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    maskLayer?.isHidden = !masked
    CATransaction.commit()
  }

  override var isOpaque: Bool { true }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  // Pointer input must pass through to Flutter (the single video click
  // interpreter). The native view never consumes mouse events.
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    playbackLayer?.frame = bounds
    overlayHost?.frame = bounds
    maskLayer?.frame = bounds
    CATransaction.commit()
    if bounds.size != lastBoundsSize {
      lastBoundsSize = bounds.size
      notifyGeometryChange()
    }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if let window = window {
      installObservers(window: window)
      notifyGeometryChange()
      // Ensure the GL layer draws once attached so the render context can be
      // created even before any media is loaded.
      playbackLayer?.requestRender()
    } else {
      removeObservers()
    }
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    notifyGeometryChange()
  }

  private func installObservers(window: NSWindow) {
    removeObservers()
    screenObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.notifyGeometryChange()
    }
    resizeObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.didResizeNotification,
      object: window,
      queue: .main
    ) { [weak self] _ in
      self?.notifyGeometryChange()
    }
  }

  private func removeObservers() {
    if let screenObserver = screenObserver {
      NotificationCenter.default.removeObserver(screenObserver)
      self.screenObserver = nil
    }
    if let resizeObserver = resizeObserver {
      NotificationCenter.default.removeObserver(resizeObserver)
      self.resizeObserver = nil
    }
    backingObserver = nil
  }

  private func notifyGeometryChange() {
    let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1.0
    let pixelWidth = Int((bounds.width * scale).rounded())
    let pixelHeight = Int((bounds.height * scale).rounded())
    playbackLayer?.updateDrawable(pixelWidth: pixelWidth, pixelHeight: pixelHeight, scale: scale)
    registry?.viewGeometryChanged(
      hostId: hostId,
      viewId: viewId,
      logicalWidth: Double(bounds.width),
      logicalHeight: Double(bounds.height),
      scale: Double(scale),
      pixelWidth: pixelWidth,
      pixelHeight: pixelHeight,
      screen: window?.screen
    )
  }

  /// Called by the layer while its context is current.
  private func handleDraw(
    context: CGLContextObj,
    fbo: GLuint,
    width: Int,
    height: Int
  ) -> PlaybackGLLayer.DrawResult {
    guard let registry = registry else {
      return PlaybackGLLayer.DrawResult(rendered: false, skipped: true, contextChanged: false)
    }
    return registry.viewDidDraw(
      hostId: hostId,
      viewId: viewId,
      context: context,
      fbo: fbo,
      width: width,
      height: height
    )
  }

  /// Requests a redraw of the video layer on the main thread.
  @MainActor
  func requestDisplay() {
    playbackLayer?.requestRender()
  }
}
