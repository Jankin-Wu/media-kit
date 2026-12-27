import AppKit
import Foundation
import OpenGL.GL
import OpenGL.GL3
import QuartzCore

/// Per-binding native output state: one mpv render context, one view, one
/// overlay timeline. Commands are applied serially on `queue`; replies are
/// delivered to Flutter from the main thread.
final class OutputSession {
  // MARK: Identity

  let hostId: String
  let attemptId: Int64
  let bindingId: Int64
  let mpvHandle: OpaquePointer

  /// Options decoded from the `prepare` envelope.
  struct Options {
    var presentation: String
    var renderer: String
    var graphics: String
    var range: String
    var allowTextureFallback: Bool
    var allowGpuRendererRetry: Bool

    static let `default` = Options(
      presentation: "auto",
      renderer: "auto",
      graphics: "auto",
      range: "auto",
      allowTextureFallback: true,
      allowGpuRendererRetry: true
    )

    static func from(_ dict: [String: Any]) -> Options {
      var options = Options.default
      if let value = CompositionWire.string(dict["presentation"]) { options.presentation = value }
      if let value = CompositionWire.string(dict["renderer"]) { options.renderer = value }
      if let value = CompositionWire.string(dict["graphics"]) { options.graphics = value }
      if let value = CompositionWire.string(dict["range"]) { options.range = value }
      if let value = CompositionWire.bool(dict["allowTextureFallback"]) { options.allowTextureFallback = value }
      if let value = CompositionWire.bool(dict["allowGpuRendererRetry"]) { options.allowGpuRendererRetry = value }
      return options
    }
  }

  enum State: String {
    case preparing
    case awaitingView
    case creatingContext
    case ready
    case failed
    case cancelled
    case released
  }

  let options: Options
  let queue: DispatchQueue
  /// Weak reference to the registry used to deliver events.
  weak var registry: CompositionRegistry?

  /// Output epoch increments on each render context creation or presentation
  /// transfer.
  private(set) var outputEpoch: Int = 0
  private(set) var state: State = .preparing
  private(set) var fallbackReason: String?

  // Generations
  private(set) var mediaGen: Int64 = 0
  private(set) var timelineGen: Int64 = 0

  // View
  weak var view: PlaybackHostView?
  private(set) var viewId: Int64?

  // Renderer
  private(set) var renderer: MpvOpenGLRenderer?
  private(set) var activeRenderer: String?
  private(set) var requestedRenderer: String
  private var rendererCandidates: [String]
  private var candidateIndex: Int = 0
  private(set) var surfaceFormat: String = "unknown"
  private(set) var glVersion: String?

  // Layout
  private var viewportFit: String = "contain"
  private var aspectOverride: Double?
  private var safeInsets: (top: Double, right: Double, bottom: Double, left: Double) = (0, 0, 0, 0)
  private(set) var geometry: CompositionGeometry = .zero
  private var geometryRevision: Int = 0
  private(set) var viewportRevision: Int = 0
  private(set) var logicalWidth: Double = 0
  private(set) var logicalHeight: Double = 0
  private(set) var backingScale: Double = 1
  private(set) var pixelWidth: Int = 0
  private(set) var pixelHeight: Int = 0

  // Color
  private(set) var colorRevision: Int = 0
  private(set) var appliedColorRevision: Int = 0
  private(set) var colorIntent: ColorIntent = .default
  private(set) var displayCapability: DisplayCapability = .unknown
  private(set) var sourceColor: SourceColorMetadata = SourceColorMetadata(transfer: nil, primaries: nil)
  private(set) var outputTransfer: String?
  private(set) var outputPrimaries: String?
  private(set) var overlayOwner: String = "mpv"

  // First frame
  private var firstFrameEmittedGen: Int64 = 0
  private var renderDirty: Bool = true
  private var forceNextDraw: Bool = true
  private var masked: Bool = true
  private var widthPx: Int = 0
  private var heightPx: Int = 0

  // Overlay
  var timeline: OverlayTimeline { overlayHost?.timeline ?? overlayTimeline }
  private let overlayTimeline = OverlayTimeline()
  private var overlayHost: OverlayHost? { view?.overlayHost }

  private var released = false
  private var releaseCompletions: [() -> Void] = []
  private let lock = NSRecursiveLock()

  init(
    hostId: String,
    attemptId: Int64,
    bindingId: Int64,
    mpvHandle: OpaquePointer,
    options: Options,
    registry: CompositionRegistry
  ) {
    self.hostId = hostId
    self.attemptId = attemptId
    self.bindingId = bindingId
    self.mpvHandle = mpvHandle
    self.options = options
    self.registry = registry
    self.queue = DispatchQueue(label: "com.alexmercerind.media_kit_video.composition.session.\(hostId)")
    self.requestedRenderer = options.renderer
    self.rendererCandidates = OutputSession.candidates(
      requested: options.renderer,
      allowRetry: options.allowGpuRendererRetry
    )
  }

  /// Ordered renderer candidates. `auto` explicitly tries gpu-next first and
  /// (when allowed) the legacy gpu renderer once.
  static func candidates(requested: String, allowRetry: Bool) -> [String] {
    switch requested {
    case "gpuNext":
      return ["gpu-next"]
    case "gpu":
      return ["gpu"]
    default:
      return allowRetry ? ["gpu-next", "gpu"] : ["gpu-next"]
    }
  }

  /// Whether the requested graphics API is supported. First release: OpenGL.
  var supportsGraphics: Bool {
    options.graphics == "auto" || options.graphics == "openGL"
  }

  // MARK: View attachment

  func attachView(_ view: PlaybackHostView, viewId: Int64) {
    DispatchQueue.main.async { [weak self, weak view] in
      guard let self = self, !self.released, let view = view else { return }
      self.lock.lock()
      self.view = view
      self.viewId = viewId
      if self.state == .preparing { self.state = .awaitingView }
      self.lock.unlock()
      self.updateGeometryFromView()
      view.setMasked(self.masked)
      view.playbackLayer?.setNeedsDisplay()
    }
  }

  func detachView(viewId: Int64) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self, !self.released else { return }
      self.lock.lock()
      defer { self.lock.unlock() }
      guard self.viewId == viewId else { return }
      self.view = nil
      self.viewId = nil
      if self.state == .ready {
        self.state = .awaitingView
      }
    }
  }

  // MARK: Geometry

  func viewGeometryChanged(
    logicalWidth: Double,
    logicalHeight: Double,
    scale: Double,
    pixelWidth: Int,
    pixelHeight: Int,
    screen: NSScreen?
  ) {
    // NSScreen must be read on the main thread.
    let capability = screen.map { DisplayCapability.from(screen: $0, window: nil) }
    lock.lock()
    let previousCapability = displayCapability
    lock.unlock()
    queue.async { [weak self] in
      guard let self = self, !self.released else { return }
      self.logicalWidth = logicalWidth
      self.logicalHeight = logicalHeight
      self.backingScale = scale
      self.pixelWidth = pixelWidth
      self.pixelHeight = pixelHeight
      if let capability = capability {
        let capabilityChanged = capability.displayId != previousCapability.displayId ||
          capability.hasEDR != previousCapability.hasEDR ||
          abs(capability.maximumPotentialEDR - previousCapability.maximumPotentialEDR) > 0.0001
        self.displayCapability = capability
        if capabilityChanged, self.state == .ready {
          // Screen capability change: re-evaluate the color configuration.
          self.applyColorForCurrentStateLocked(force: true)
        }
      }
      self.recomputeGeometryLocked()
      // Resize/restore must redraw even without a new video frame.
      self.forceNextDraw = true
      DispatchQueue.main.async { [weak self] in
        self?.view?.playbackLayer?.setNeedsDisplay()
      }
    }
  }

  private func updateGeometryFromView() {
    logicalWidth = Double(view?.bounds.width ?? 0)
    logicalHeight = Double(view?.bounds.height ?? 0)
    let scale = Double(view?.window?.backingScaleFactor ?? 1)
    backingScale = scale
    pixelWidth = Int((logicalWidth * scale).rounded())
    pixelHeight = Int((logicalHeight * scale).rounded())
    if let screen = view?.window?.screen {
      displayCapability = DisplayCapability.from(screen: screen, window: nil)
    }
    recomputeGeometryLocked()
  }

  private func recomputeGeometryLocked() {
    let ratio = aspectOverride ?? sourceAspectRatio() ?? (16.0 / 9.0)
    let computed = CompositionGeometry.compute(
      viewportWidth: logicalWidth,
      viewportHeight: logicalHeight,
      aspectRatio: ratio,
      fit: viewportFit,
      revision: geometryRevision,
      safeTop: safeInsets.top,
      safeRight: safeInsets.right,
      safeBottom: safeInsets.bottom,
      safeLeft: safeInsets.left
    )
    geometry = computed
    if Thread.isMainThread {
      overlayHost?.geometry = computed
      overlayHost?.refresh()
    } else {
      DispatchQueue.main.async { [weak self] in
        self?.overlayHost?.geometry = computed
        self?.overlayHost?.refresh()
      }
    }
  }

  private func sourceAspectRatio() -> Double? {
    guard let size = MpvBridge.videoParamsSize(mpvHandle), size.height > 0 else {
      return nil
    }
    return Double(size.width) / Double(size.height)
  }

  // MARK: Commands

  /// Validates and stores a viewport command, then replies with geometry.
  func setViewport(
    revision: Int,
    fit: String,
    aspectOverride: Double?,
    safeTop: Double,
    safeRight: Double,
    safeBottom: Double,
    safeLeft: Double
  ) -> [String: Any] {
    if revision <= viewportRevision {
      return ["ack": "stale"]
    }
    let fitValid = ["contain", "cover", "fill"].contains(fit)
    if !fitValid || !safeTop.isFinite || !safeRight.isFinite || !safeBottom.isFinite || !safeLeft.isFinite {
      return ["ack": "invalid"]
    }
    if let aspectOverride = aspectOverride, (!aspectOverride.isFinite || aspectOverride <= 0) {
      return ["ack": "invalid"]
    }
    viewportRevision = revision
    self.viewportFit = fit
    self.aspectOverride = aspectOverride
    safeInsets = (safeTop, safeRight, safeBottom, safeLeft)
    geometryRevision += 1
    recomputeGeometryLocked()
    // Tell mpv not to re-apply its own aspect fit when the caller overrides.
    if let aspectOverride = aspectOverride {
      _ = MpvBridge.setString(mpvHandle, "video-aspect-override", String(format: "%.6f", aspectOverride))
    }
    forceNextDraw = true
    DispatchQueue.main.async { [weak self] in
      self?.view?.playbackLayer?.setNeedsDisplay()
      self?.overlayHost?.refresh()
    }
    return [
      "ack": "accepted",
      "geometry": geometryWire(),
    ]
  }

  func geometryWire() -> [String: Any] {
    [
      "revision": geometryRevision,
      "contentRect": rectWire(geometry.contentRect),
      "visibleRect": rectWire(geometry.visibleRect),
    ]
  }

  private func rectWire(_ rect: CGRect) -> [String: Any] {
    [
      "left": Double(rect.minX),
      "top": Double(rect.minY),
      "width": Double(rect.width),
      "height": Double(rect.height),
    ]
  }

  /// Begins a new media generation. Returns `stale` for non-increasing gens.
  func beginMedia(mediaGen: Int64, requestToken: Int64) -> [String: Any] {
    _ = requestToken
    if mediaGen <= self.mediaGen {
      return ["ack": "stale"]
    }
    self.mediaGen = mediaGen
    timelineGen = 0
    firstFrameEmittedGen = 0
    timeline.beginMedia()
    masked = true
    renderDirty = true
    forceNextDraw = true
    let metadata = MpvBridge.videoColorMetadata(mpvHandle)
    sourceColor = SourceColorMetadata(transfer: metadata.gamma, primaries: metadata.primaries)
    DispatchQueue.main.async { [weak self] in
      self?.view?.setMasked(true)
      self?.overlayHost?.refresh()
      self?.view?.playbackLayer?.setNeedsDisplay()
    }
    return ["ack": "accepted"]
  }

  func resetTimeline(timelineGen: Int64, reason: String, targetUs: Int64) -> [String: Any] {
    if timelineGen <= self.timelineGen {
      return ["ack": "stale"]
    }
    if targetUs < 0 {
      return ["ack": "invalid"]
    }
    self.timelineGen = timelineGen
    timeline.reset(reason: reason, targetUs: targetUs, timelineGen: Int(timelineGen))
    DispatchQueue.main.async { [weak self] in
      self?.overlayHost?.refresh()
    }
    return ["ack": "accepted"]
  }

  func setClock(positionUs: Int64, rate: Double, playing: Bool, buffering: Bool, timelineGen: Int64?) -> [String: Any] {
    if let timelineGen = timelineGen, timelineGen != self.timelineGen {
      return ["ack": "stale"]
    }
    if !rate.isFinite || rate <= 0 {
      return ["ack": "invalid"]
    }
    timeline.setClock(positionUs: positionUs, rate: rate, playing: playing, buffering: buffering)
    DispatchQueue.main.async { [weak self] in
      self?.overlayHost?.refresh()
    }
    return ["ack": "accepted"]
  }

  func setSubtitle(
    trackId: Int,
    revision: Int,
    owner: String,
    lines: [String],
    style: [String: Any],
    visible: Bool
  ) -> [String: Any] {
    let snapshot = SubtitleSnapshot(
      owner: owner,
      trackId: trackId,
      revision: revision,
      lines: lines,
      fontFamily: CompositionWire.string(style["fontFamily"]) ?? "PingFang SC",
      fontSize: CompositionWire.double(style["fontSize"]) ?? 24,
      lineHeight: CompositionWire.double(style["lineHeight"]) ?? 1.35,
      bottomInset: CompositionWire.double(style["bottomInset"]) ?? 40,
      horizontalInset: CompositionWire.double(style["horizontalInset"]) ?? 24,
      textColorArgb: UInt32(CompositionWire.int(style["colorArgb"], min: 0, max: Int64(UInt32.max)) ?? 0xFFFFFFFF),
      visible: visible
    )
    timeline.setSubtitle(snapshot)
    overlayOwner = owner
    DispatchQueue.main.async { [weak self] in
      self?.overlayHost?.refresh()
    }
    return ["ack": "accepted"]
  }

  func appendDanmaku(batchId: Int64, fromUs: Int64, toUs: Int64, items: [DanmakuItem]) -> [String: Any] {
    guard let accepted = timeline.appendDanmaku(
      batchId: batchId,
      fromUs: fromUs,
      toUs: toUs,
      items: items
    ) else {
      return ["ack": "busy"]
    }
    DispatchQueue.main.async { [weak self] in
      self?.overlayHost?.refresh()
    }
    return ["ack": "accepted", "acceptedThroughUs": accepted]
  }

  func setOverlayOptions(revision: Int, options: OverlayOptions) -> [String: Any] {
    if revision <= 0 {
      return ["ack": "invalid"]
    }
    timeline.setOptions(options)
    DispatchQueue.main.async { [weak self] in
      self?.overlayHost?.refresh()
    }
    return ["ack": "accepted"]
  }

  func setColor(
    revision: Int,
    range: String,
    forceSdr: Bool,
    sourceTransfer: String?,
    sourcePrimaries: String?
  ) -> [String: Any] {
    if revision <= colorRevision {
      return ["ack": "stale"]
    }
    if !["auto", "forceSdr", "preferHdr"].contains(range) {
      return ["ack": "invalid"]
    }
    colorRevision = revision
    colorIntent = ColorIntent(
      range: range,
      forceSdr: forceSdr,
      sourceTransfer: sourceTransfer,
      sourcePrimaries: sourcePrimaries
    )
    let applied = applyColorForCurrentStateLocked(force: false)
    if applied {
      lock.lock()
      renderDirty = true
      forceNextDraw = true
      let v = view
      lock.unlock()
      DispatchQueue.main.async { [weak v] in
        v?.playbackLayer?.setNeedsDisplay()
      }
      return ["ack": "accepted", "applied": true, "revision": revision]
    }
    return ["ack": "accepted", "applied": false, "revision": revision]
  }

  /// Applies the color configuration for the current display/source/intent and
  /// reports `colorApplied` or `colorRejected`. Returns whether it succeeded.
  @discardableResult
  private func applyColorForCurrentStateLocked(force: Bool) -> Bool {
    if !force, appliedColorRevision == colorRevision, colorRevision != 0 {
      return true
    }
    let source: SourceColorMetadata
    let metadata = MpvBridge.videoColorMetadata(mpvHandle)
    source = SourceColorMetadata(
      transfer: metadata.gamma ?? colorIntent.sourceTransfer,
      primaries: metadata.primaries ?? colorIntent.sourcePrimaries
    )
    sourceColor = source
    let config = DisplayColorPolicy.decide(
      display: displayCapability,
      source: source,
      intent: colorIntent,
      hlgValidated: false
    )
    let ok = DisplayColorPolicy.apply(config, to: mpvHandle)
    if ok {
      appliedColorRevision = colorRevision
      outputTransfer = config.targetTransfer
      outputPrimaries = config.targetPrimaries
      DispatchQueue.main.async { [weak self] in
        guard let self = self else { return }
        let layer = self.view?.playbackLayer
        layer?.wantsEDR = config.edr
        layer?.colorSpaceLabel = DisplayColorPolicy.layerColorSpace(for: config.layerColorSpace)
        self.lock.lock()
        self.renderDirty = true
        self.forceNextDraw = true
        self.lock.unlock()
        layer?.setNeedsDisplay()
      }
      emit(event: "colorApplied", payload: [
        "revision": colorRevision,
        "targetPrimaries": config.targetPrimaries,
        "targetTransfer": config.targetTransfer,
        "edr": config.edr,
        "layerColorSpace": config.layerColorSpace,
      ])
      emitStatus()
    } else {
      emit(event: "colorRejected", payload: [
        "revision": colorRevision,
        "reason": "mpvPropertyRejected",
      ])
    }
    return ok
  }

  // MARK: Rendering

  /// Called on the layer's draw callback while `context` is current.
  func draw(context: CGLContextObj, fbo: GLuint, width: Int, height: Int) -> PlaybackGLLayer.DrawResult {
    lock.lock()
    defer { lock.unlock() }
    guard !released else {
      return PlaybackGLLayer.DrawResult(rendered: false, skipped: true, contextChanged: false)
    }

    var contextChanged = false
    if renderer == nil {
      // First draw: create the render context on this (layer) context.
      let created = createRendererWithFallback(context: context)
      switch created {
      case .created:
        contextChanged = true
        // No frame yet; the layer will be redrawn when mpv signals an update.
        return PlaybackGLLayer.DrawResult(rendered: false, skipped: true, contextChanged: contextChanged)
      case .failed, .unavailable:
        return PlaybackGLLayer.DrawResult(rendered: false, skipped: true, contextChanged: false)
      }
    }
    guard let renderer = renderer else {
      return PlaybackGLLayer.DrawResult(rendered: false, skipped: true, contextChanged: false)
    }

    // Controlled rebuild when the system switches the layer to a different
    // context: never keep using an mpv render context bound to the old one.
    if let boundContext = renderer.context, boundContext != context {
      _ = renderer.destroy()
      self.renderer = nil
      let recreated = createRendererWithFallback(context: context)
      if recreated != .created {
        return PlaybackGLLayer.DrawResult(rendered: false, skipped: true, contextChanged: true)
      }
      contextChanged = true
      guard let newRenderer = self.renderer else {
        return PlaybackGLLayer.DrawResult(rendered: false, skipped: true, contextChanged: true)
      }
      _ = newRenderer.skipRendering()
      return PlaybackGLLayer.DrawResult(rendered: false, skipped: true, contextChanged: contextChanged)
    }

    let drawableVisible = rendererReadyForDrawing()
    let zeroSized = width <= 0 || height <= 0
    if zeroSized || !drawableVisible {
      // Consume pending frames without rendering; keep a forced redraw armed
      // for when visibility/size returns.
      if renderDirty {
        _ = renderer.skipRendering()
        renderDirty = false
      }
      forceNextDraw = true
      return PlaybackGLLayer.DrawResult(rendered: false, skipped: true, contextChanged: contextChanged)
    }

    if !renderDirty && !forceNextDraw && !renderer.hasFrameAvailable() {
      return PlaybackGLLayer.DrawResult(rendered: false, skipped: true, contextChanged: contextChanged)
    }
    renderDirty = false
    forceNextDraw = false

    glClearColor(0, 0, 0, 1)
    glClear(GLbitfield(GL_COLOR_BUFFER_BIT))
    let status = renderer.render(
      fbo: fbo,
      width: width,
      height: height,
      flipY: true,
      depth: renderer.depthBits
    )
    if status != 0 {
      renderDirty = true
      return PlaybackGLLayer.DrawResult(rendered: false, skipped: false, contextChanged: contextChanged)
    }
    widthPx = width
    heightPx = height
    maybeEmitFirstFrame()
    return PlaybackGLLayer.DrawResult(rendered: true, skipped: false, contextChanged: contextChanged)
  }

  private func rendererReadyForDrawing() -> Bool {
    guard let view = view else { return false }
    if view.isOccluded { return false }
    return view.bounds.width > 0 && view.bounds.height > 0
  }

  enum RendererCreateResult: Equatable {
    case created
    case failed
    case unavailable
  }

  /// Tries the remaining renderer candidates in order. `auto` lists
  /// `gpu-next` first and (if allowed) `gpu`; a retry is only attempted for
  /// "unsupported / not compiled" failures, never for invalid parameters or a
  /// lost GL context.
  private func createRendererWithFallback(context: CGLContextObj) -> RendererCreateResult {
    if !supportsGraphics {
      failSession(reason: "unsupportedGraphics:\(options.graphics)")
      return .failed
    }
    while candidateIndex < rendererCandidates.count {
      let candidate = rendererCandidates[candidateIndex]
      let renderer = MpvOpenGLRenderer(mpv: mpvHandle)
      let outcome = renderer.create(context: context, renderer: candidate)
      switch outcome {
      case .ok:
        renderer.onUpdate = { [weak self] in
          self?.handleRendererUpdate()
        }
        renderer.onRenderError = { [weak self] status in
          self?.handleRenderError(status)
        }
        self.renderer = renderer
        activeRenderer = candidate
        glVersion = readGLVersion()
        surfaceFormat = readSurfaceFormat()
        state = .ready
        outputEpoch += 1
        emitContextReady()
        return .created
      case .rendererSelectionUnavailable:
        rendererCandidates = []
        failSession(reason: "rendererSelectionUnavailable")
        return .unavailable
      case .failed(_, let message):
        let hasNext = candidateIndex + 1 < rendererCandidates.count
        if hasNext && isRetryableRendererFailure(message: message) {
          candidateIndex += 1
          continue
        }
        failSession(reason: "rendererCreateFailed:\(candidate):\(message)")
        return .failed
      }
    }
    failSession(reason: "noRendererCandidates")
    return .failed
  }

  /// Only "unsupported / not compiled" failures may be retried with the legacy
  /// `gpu` renderer. Invalid parameters, lost GL context and ABI mismatches are
  /// not retried blindly.
  private func isRetryableRendererFailure(message: String) -> Bool {
    let lower = message.lowercased()
    if lower.contains("renderer") || lower.contains("unsupported") || lower.contains("not implemented") ||
        lower.contains("gpu-next") || lower.contains("libplacebo") {
      return true
    }
    return false
  }

  private func readGLVersion() -> String {
    guard let raw = glGetString(GLenum(GL_VERSION)) else { return "unknown" }
    return String(cString: raw)
  }

  private func readSurfaceFormat() -> String {
    var componentType: GLint = 0
    glGetFramebufferAttachmentParameteriv(
      GLenum(GL_DRAW_FRAMEBUFFER),
      GLenum(GL_COLOR_ATTACHMENT0),
      GLenum(GL_FRAMEBUFFER_ATTACHMENT_COMPONENT_TYPE),
      &componentType
    )
    var redBits: GLint = 0
    glGetFramebufferAttachmentParameteriv(
      GLenum(GL_DRAW_FRAMEBUFFER),
      GLenum(GL_COLOR_ATTACHMENT0),
      GLenum(GL_FRAMEBUFFER_ATTACHMENT_RED_SIZE),
      &redBits
    )
    if componentType == GL_FLOAT && redBits >= 16 {
      return "RGBA16Float"
    }
    if componentType == GL_UNSIGNED_INT_10_10_10_2 {
      return "RGB10A2"
    }
    return "RGBA8"
  }

  private func handleRendererUpdate() {
    lock.lock()
    renderDirty = true
    let v = view
    lock.unlock()
    let drawable = rendererReadyForDrawing()
    DispatchQueue.main.async { [weak v] in
      _ = drawable
      v?.playbackLayer?.setNeedsDisplay()
    }
  }

  private func handleRenderError(_ status: Int32) {
    // A negative render status is reported once. Keep the session alive unless
    // the error is fatal for context validity.
    _ = status
  }

  private func maybeEmitFirstFrame() {
    guard state == .ready, let renderer = renderer else { return }
    let gen = mediaGen
    guard gen > 0, firstFrameEmittedGen != gen else { return }
    guard view != nil, widthPx > 0, heightPx > 0 else { return }
    if colorRevision > 0 && appliedColorRevision != colorRevision {
      // Wait until the color configuration for this revision is applied.
      return
    }
    firstFrameEmittedGen = gen
    DispatchQueue.main.async { [weak self] in
      self?.view?.setMasked(false)
      self?.view?.playbackLayer?.setNeedsDisplay()
    }
    emit(
      event: "firstFrame",
      payload: [
        "evidence": "submitted",
        "renderer": activeRenderer ?? renderer.activeRenderer ?? "unknown",
        "colorRevision": appliedColorRevision,
        "widthPx": widthPx,
        "heightPx": heightPx,
      ],
      mediaGen: gen
    )
    emitStatus()
  }

  private func emitContextReady() {
    emit(event: "contextReady", payload: [
      "bindingId": bindingId,
      "outputEpoch": outputEpoch,
      "activeRenderer": activeRenderer ?? "unknown",
      "renderer": activeRenderer ?? "unknown",
      "surfaceFormat": surfaceFormat,
      "glVersion": glVersion ?? "unknown",
    ])
    emitStatus()
  }

  private func failSession(reason: String) {
    state = .failed
    fallbackReason = reason
    emit(event: "failed", payload: ["reason": reason])
    emitStatus()
  }

  // MARK: Status / snapshot

  func statusWire() -> [String: Any] {
    let capabilities: [String: Any] = [
      "appKitView": true,
      "openGL": true,
      "gpuNext": activeRenderer == "gpu-next",
      "pq": outputTransfer == "pq",
      "evidence": activeRenderer == "gpu-next" && outputTransfer == "pq" ? "validated" : "initialized",
    ]
    var wire: [String: Any] = [
      "state": wireState(),
      "nativeReady": state == .ready,
      "requestedRenderer": requestedRenderer,
      "activeHost": state == .ready ? "appKitView" : "none",
      "graphics": "openGL",
      "surfaceFormat": surfaceFormat,
      "colorRevision": appliedColorRevision,
      "overlayOwner": overlayOwner,
      "capabilities": capabilities,
      "mediaGen": mediaGen,
      "timelineGen": timelineGen,
      "outputEpoch": outputEpoch,
      "bindingId": bindingId,
    ]
    if let activeRenderer = activeRenderer { wire["activeRenderer"] = activeRenderer }
    if let outputTransfer = outputTransfer { wire["outputTransfer"] = outputTransfer }
    if let outputPrimaries = outputPrimaries { wire["primaries"] = outputPrimaries }
    if let displayId = displayCapability.displayId { wire["displayId"] = displayId }
    if displayCapability.hasEDR, state == .ready {
      wire["headroom"] = displayCapability.currentHeadroom
    }
    if let fallbackReason = fallbackReason { wire["fallbackReason"] = fallbackReason }
    if let glVersion = glVersion { wire["glVersion"] = glVersion }
    return wire
  }

  private func wireState() -> String {
    switch state {
    case .ready: return "nativeReady"
    case .failed: return fallbackReason == "rendererSelectionUnavailable" ? "unavailable" : "unavailable"
    case .released, .cancelled: return "textureFallback"
    default: return "initializing"
    }
  }

  func snapshotWire() -> [String: Any] {
    var wire = statusWire()
    wire["v"] = CompositionProtocol.version
    wire["hostId"] = hostId
    wire["lastEventSeq"] = registry?.lastEventSeq(hostId: hostId) ?? 0
    wire["geometry"] = geometryWire()
    wire["viewportWidth"] = logicalWidth
    wire["viewportHeight"] = logicalHeight
    wire["backingScale"] = backingScale
    wire["pixelWidth"] = pixelWidth
    wire["pixelHeight"] = pixelHeight
    wire["status"] = statusWire()
    return wire
  }

  // MARK: Event emission

  private func emit(event: String, payload: [String: Any], mediaGen: Int64? = nil) {
    registry?.emitEvent(
      hostId: hostId,
      bindingId: bindingId,
      outputEpoch: outputEpoch,
      mediaGen: mediaGen ?? self.mediaGen,
      timelineGen: timelineGen,
      event: event,
      payload: payload
    )
  }

  private func emitStatus() {
    emit(event: "status", payload: statusWire())
  }

  // MARK: Release

  /// Releases the render context and detaches the view. Idempotent. Calls
  /// `completion` on the main thread when the release drain is complete.
  func release(completion: (() -> Void)? = nil) {
    lock.lock()
    if released {
      lock.unlock()
      DispatchQueue.main.async { completion?() }
      return
    }
    released = true
    state = .released
    if let completion = completion { releaseCompletions.append(completion) }
    let renderer = self.renderer
    let context = renderer?.context
    self.renderer = nil
    let viewRef = view
    view = nil
    viewId = nil
    lock.unlock()

    // Drain: free the mpv render context on the layer's GL context. The layer
    // draw callback is synchronous on the main thread, so run there.
    DispatchQueue.main.async { [weak self] in
      if let renderer = renderer {
        renderer.onUpdate = nil
        renderer.onRenderError = nil
        if let context = context {
          CGLSetCurrentContext(context)
        }
        _ = renderer.destroy()
        CGLSetCurrentContext(nil)
      }
      viewRef?.overlayHost?.refresh()
      self?.completeRelease()
    }
  }

  private func completeRelease() {
    lock.lock()
    let completions = releaseCompletions
    releaseCompletions.removeAll()
    lock.unlock()
    for completion in completions { completion() }
  }
}
