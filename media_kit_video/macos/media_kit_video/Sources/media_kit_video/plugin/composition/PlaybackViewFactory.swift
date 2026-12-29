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
/// through so Flutter owns interaction. A cover view is used while the first
/// frame of a new media generation is pending.
final class PlaybackHostView: NSView {
  var viewId: Int64 = -1
  var hostId: String = ""
  weak var registry: CompositionRegistry?

  /// Native video layer (IOSurface-backed `CALayer` hosting our OpenGL render
  /// targets). Publishing IOSurfaces via `contents` keeps mouse-driven UI
  /// commits and platform-view re-attachments from presenting blank surfaces.
  private(set) var playbackLayer: PlaybackGLLayer?
  /// View hosting `playbackLayer`.
  private var videoView: NSView?
  /// Native text/danmaku overlay.
  private(set) var overlayHost: OverlayHost?
  /// Opaque cover shown between `beginMedia` and the first committed frame.
  private var maskView: NSView?

  private var screenObserver: NSObjectProtocol?
  private var occlusionObserver: NSObjectProtocol?
  private var resizeObserver: NSObjectProtocol?
  private var lastBoundsSize: CGSize = .zero
  private weak var attachedWindow: NSWindow?
  private var detachCleanupScheduled = false
  private var lastNotifiedWidth: Double = -1
  private var lastNotifiedHeight: Double = -1
  private var lastNotifiedScale: Double = -1
  private var lastNotifiedOccluded = false
  private var lastNotifiedDisplayId: Int? = nil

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
    let glLayer = PlaybackGLLayer(
      selection: selection,
      drawHandler: { [weak self] context, fbo, width, height in
        guard let self = self else {
          return PlaybackGLLayer.DrawResult(rendered: false, skipped: true, contextChanged: false)
        }
        return self.handleDraw(context: context, fbo: fbo, width: width, height: height)
      },
      canDrawHandler: { [weak self] in
        guard let self = self else { return false }
        return self.handleCanDraw()
      }
    )
    let videoView = NSView(frame: bounds)
    videoView.wantsLayer = true
    videoView.layer = glLayer
    videoView.autoresizingMask = [.width, .height]
    videoView.wantsBestResolutionOpenGLSurface = true
    videoView.wantsExtendedDynamicRangeOpenGLSurface = true
    addSubview(videoView)
    self.videoView = videoView
    playbackLayer = glLayer
    let initialScale = NSScreen.main?.backingScaleFactor ?? 1.0
    glLayer.updateDrawable(
      pixelWidth: Int((bounds.width * initialScale).rounded()),
      pixelHeight: Int((bounds.height * initialScale).rounded()),
      scale: initialScale
    )

    let overlay = OverlayHost(frame: bounds)
    overlay.autoresizingMask = [.width, .height]
    addSubview(overlay)
    overlayHost = overlay

    let maskView = NSView(frame: bounds)
    maskView.wantsLayer = true
    maskView.layer?.backgroundColor = NSColor.black.cgColor
    maskView.autoresizingMask = [.width, .height]
    addSubview(maskView)
    self.maskView = maskView
    setMasked(true)
  }

  /// Injects the session-owned timeline so state pushed before attachment or
  /// across view re-creations is preserved.
  func setOverlayTimeline(_ timeline: OverlayTimeline) {
    overlayHost?.timeline = timeline
    overlayHost?.refresh()
  }

  /// Shows or hides the opaque cover used while a generation is pending.
  func setMasked(_ masked: Bool) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    maskView?.isHidden = !masked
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
    overlayHost?.frame = bounds
    CATransaction.commit()
    if bounds.size != lastBoundsSize {
      lastBoundsSize = bounds.size
      notifyGeometryChange()
    }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if let window = window {
      // Flutter's platform-view presenter can transiently re-parent the
      // container (`addSubview:` re-runs `_setWindow:` even when the NSWindow
      // does not change). Re-attaching to the same window is a no-op here:
      // rebuilding observers, re-reading display HDR info (SkyLight IPC) and
      // forcing a render on every re-attachment stalls the main thread.
      if attachedWindow !== window || screenObserver == nil || resizeObserver == nil {
        attachedWindow = window
        installObservers(window: window)
        notifyGeometryChange(force: true)
        playbackLayer?.requestRender()
      }
    } else {
      // Only clean up when the view is still detached on the next main-queue
      // turn; synchronous remove/add cycles never reach that point detached.
      guard !detachCleanupScheduled else { return }
      detachCleanupScheduled = true
      DispatchQueue.main.async { [weak self] in
        guard let self = self else { return }
        self.detachCleanupScheduled = false
        if self.window == nil {
          self.attachedWindow = nil
          self.removeObservers()
        }
      }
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
      self?.notifyGeometryChange(force: true)
    }
    occlusionObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.didChangeOcclusionStateNotification,
      object: window,
      queue: .main
    ) { [weak self] _ in
      self?.notifyGeometryChange(force: true)
    }
  }

  private func removeObservers() {
    if let screenObserver = screenObserver {
      NotificationCenter.default.removeObserver(screenObserver)
      self.screenObserver = nil
    }
    if let occlusionObserver = occlusionObserver {
      NotificationCenter.default.removeObserver(occlusionObserver)
      self.occlusionObserver = nil
    }
    if let resizeObserver = resizeObserver {
      NotificationCenter.default.removeObserver(resizeObserver)
      self.resizeObserver = nil
    }
  }

  private func notifyGeometryChange(force: Bool = false) {
    let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1.0
    let pixelWidth = Int((bounds.width * scale).rounded())
    let pixelHeight = Int((bounds.height * scale).rounded())
    let displayId = (window?.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.intValue
    let occluded = isOccluded
    if !force,
      lastNotifiedWidth == Double(bounds.width),
      lastNotifiedHeight == Double(bounds.height),
      lastNotifiedScale == Double(scale),
      lastNotifiedOccluded == occluded,
      lastNotifiedDisplayId == displayId
    {
      return
    }
    lastNotifiedWidth = Double(bounds.width)
    lastNotifiedHeight = Double(bounds.height)
    lastNotifiedScale = Double(scale)
    lastNotifiedOccluded = occluded
    lastNotifiedDisplayId = displayId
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

  /// Called on the layer's render queue while its CGL context is current.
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

  /// Cheap pre-check that the session is still alive before rendering.
  private func handleCanDraw() -> Bool {
    guard let registry = registry else { return false }
    return registry.viewCanDraw(hostId: hostId, viewId: viewId)
  }

  /// Requests a redraw of the video layer on the main thread.
  @MainActor
  func requestDisplay() {
    playbackLayer?.requestRender()
  }
}
