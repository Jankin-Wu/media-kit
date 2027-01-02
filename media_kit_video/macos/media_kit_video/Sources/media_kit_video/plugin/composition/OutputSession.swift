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
  /// Decoded video size observed after the current media generation began.
  private(set) var mediaVideoSize: (width: Int, height: Int)?
  /// Number of successful renders after the current generation's video was
  /// observed. The first render of a generation can be the layer's clear/empty
  /// draw; a frame is only committed once mpv has produced video and at least
  /// one of those renders completed as a real frame.
  private var successfulRendersForMediaGen: Int = 0
  /// Latest values read from mpv on the main thread. mpv properties are never
  /// read from the render or session queue: mpv's render path can hold the
  /// core dispatch lock while a layer draw waits for it, and a property call
  /// from that draw would deadlock the core thread.
  private var cachedSourceTransfer: String?
  private var cachedSourcePrimaries: String?
  private(set) var mpvPropertyRevision: Int = 0
  private var propertyRefreshScheduled = false
  private var renderDirty: Bool = true
  private var forceNextDraw: Bool = true
  private var masked: Bool = true
  private var widthPx: Int = 0
  private var heightPx: Int = 0

  // Overlay: single session-owned timeline, also injected into the view.
  let timeline = OverlayTimeline()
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
      view.setOverlayTimeline(self.timeline)
      if self.state == .preparing { self.state = .awaitingView }
      self.lock.unlock()
      self.updateGeometryFromView()
      self.cachedDrawableVisible = !view.isOccluded && view.bounds.width > 0 && view.bounds.height > 0
      view.setMasked(self.masked)
      view.playbackLayer?.requestRender()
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
    // NSScreen and every mpv property access must stay on the main thread:
    // reading mpv properties from a background queue can deadlock the render
    // path when it holds the core dispatch lock.
    let capability = screen.map { DisplayCapability.from(screen: $0, window: nil) }
    lock.lock()
    let previousCapability = displayCapability
    lock.unlock()
    DispatchQueue.main.async { [weak self] in
      guard let self = self, !self.released else { return }
      let capabilityChanged: Bool = {
        guard let capability = capability else { return false }
        let changed = capability.displayId != previousCapability.displayId ||
          capability.hasEDR != previousCapability.hasEDR ||
          abs(capability.maximumPotentialEDR - previousCapability.maximumPotentialEDR) > 0.0001
        self.displayCapability = capability
        return changed
      }()
      let geometryChanged = self.logicalWidth != logicalWidth ||
        self.logicalHeight != logicalHeight ||
        self.backingScale != scale ||
        self.pixelWidth != pixelWidth ||
        self.pixelHeight != pixelHeight
      let nextDrawableVisible: Bool = {
        guard let view = self.view else { return false }
        return !view.isOccluded && view.bounds.width > 0 && view.bounds.height > 0
      }()
      let visibilityChanged = self.cachedDrawableVisible != nextDrawableVisible
      guard geometryChanged || capabilityChanged || visibilityChanged else {
        return
      }
      self.logicalWidth = logicalWidth
      self.logicalHeight = logicalHeight
      self.backingScale = scale
      self.pixelWidth = pixelWidth
      self.pixelHeight = pixelHeight
      self.cachedDrawableVisible = nextDrawableVisible
      if capabilityChanged, self.state == .ready {
        // Screen capability change: re-evaluate the color configuration.
        self.applyColorForCurrentStateLocked(force: true)
      }
      self.recomputeGeometryLocked()
      // Resize/restore must redraw even without a new video frame.
      self.forceNextDraw = true
      self.view?.playbackLayer?.requestRender()
    }
  }

  private func updateGeometryFromView() {
    if let view = view {
      cachedDrawableVisible = !view.isOccluded && view.bounds.width > 0 && view.bounds.height > 0
    }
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
    overlayHost?.geometry = computed
    overlayHost?.refresh()
  }

  private func sourceAspectRatio() -> Double? {
    guard let size = mediaVideoSize, size.height > 0 else {
      return nil
    }
    return Double(size.width) / Double(size.height)
  }

  /// Reads mpv properties on the main thread and updates cached values.
  /// Returns true when the cached video size or color metadata changed, in
  /// which case the caller must re-evaluate color and schedule a redraw.
  /// Must only be called from the main thread.
  @discardableResult
  private func refreshMpvPropertiesLocked() -> Bool {
    let size = MpvBridge.videoParamsSize(mpvHandle)
    let metadata = MpvBridge.videoColorMetadata(mpvHandle)
    var sizeChanged = false
    if let size = size, mediaVideoSize?.width != size.width || mediaVideoSize?.height != size.height {
      mediaVideoSize = size
      sizeChanged = true
    }
    var metadataChanged = false
    if metadata.gamma != cachedSourceTransfer {
      cachedSourceTransfer = metadata.gamma
      metadataChanged = true
    }
    if metadata.primaries != cachedSourcePrimaries {
      cachedSourcePrimaries = metadata.primaries
      metadataChanged = true
    }
    if sizeChanged {
      mpvPropertyRevision += 1
      recomputeGeometryLocked()
    }
    if metadataChanged {
      mpvPropertyRevision += 1
      if colorRevision > 0 {
        // The same color revision may already have been applied as SDR while
        // the source metadata was still unknown; re-decide with the new
        // metadata instead of treating the revision as satisfied.
        applyColorForCurrentStateLocked(force: true)
      }
      lock.lock()
      renderDirty = true
      forceNextDraw = true
      lock.unlock()
      view?.playbackLayer?.requestRender()
    }
    return sizeChanged || metadataChanged
  }

  /// Coalesces main-thread property refreshes requested by the render path.
  private func schedulePropertyRefresh() {
    lock.lock()
    if propertyRefreshScheduled || released {
      lock.unlock()
      return
    }
    propertyRefreshScheduled = true
    lock.unlock()
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      self.lock.lock()
      self.propertyRefreshScheduled = false
      let released = self.released
      self.lock.unlock()
      if released { return }
      self.refreshMpvPropertiesLocked()
    }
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
    lock.lock()
    if revision <= viewportRevision {
      lock.unlock()
      return ["ack": "stale"]
    }
    let fitValid = ["contain", "cover", "fill"].contains(fit)
    if !fitValid || !safeTop.isFinite || !safeRight.isFinite || !safeBottom.isFinite || !safeLeft.isFinite {
      lock.unlock()
      return ["ack": "invalid"]
    }
    if let aspectOverride = aspectOverride, (!aspectOverride.isFinite || aspectOverride <= 0) {
      lock.unlock()
      return ["ack": "invalid"]
    }
    viewportRevision = revision
    let unchanged = self.viewportFit == fit &&
      self.aspectOverride == aspectOverride &&
      safeInsets.top == safeTop && safeInsets.right == safeRight &&
      safeInsets.bottom == safeBottom && safeInsets.left == safeLeft
    if unchanged {
      // Acknowledge the newer revision without touching mpv properties or
      // forcing a video redraw; layout and overlays already match this intent.
      let reply: [String: Any] = [
        "ack": "accepted",
        "geometry": geometryWire(),
      ]
      lock.unlock()
      return reply
    }
    self.viewportFit = fit
    self.aspectOverride = aspectOverride
    safeInsets = (safeTop, safeRight, safeBottom, safeLeft)
    geometryRevision += 1
    recomputeGeometryLocked()
    forceNextDraw = true
    lock.unlock()
    DispatchQueue.main.async { [weak self] in
      guard let self = self, !self.released else { return }
      // Tell mpv not to re-apply its own aspect fit when the caller overrides.
      if let aspectOverride = aspectOverride {
        _ = MpvBridge.setString(self.mpvHandle, "video-aspect-override", String(format: "%.6f", aspectOverride))
      }
      self.view?.playbackLayer?.requestRender()
      self.overlayHost?.refresh()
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
    mediaVideoSize = nil
    successfulRendersForMediaGen = 0
    timeline.beginMedia()
    masked = true
    renderDirty = true
    forceNextDraw = true
    // The new media's color metadata is published after the file loads; it is
    // read on the main thread by refreshMpvPropertiesLocked and re-evaluated
    // when the renderer first observes video.
    cachedSourceTransfer = nil
    cachedSourcePrimaries = nil
    sourceColor = SourceColorMetadata(transfer: nil, primaries: nil)
    if colorRevision > 0 {
      appliedColorRevision = 0
    }
    DispatchQueue.main.async { [weak self] in
      self?.view?.setMasked(true)
      self?.overlayHost?.refresh()
      self?.view?.playbackLayer?.requestRender()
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
    // The video output itself is independent of the timeline; keep it
    // drawing after a seek/reset.
    if view != nil {
      requestRedraw(view?.playbackLayer)
    }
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

  func appendDanmaku(
    batchId: Int64,
    fromUs: Int64,
    toUs: Int64,
    items: [DanmakuItem],
    timelineGen: Int64? = nil
  ) -> [String: Any] {
    if let timelineGen = timelineGen, timelineGen != self.timelineGen {
      return ["ack": "stale"]
    }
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
      let layer = view?.playbackLayer
      requestRedraw(layer)
      return ["ack": "accepted", "applied": true, "revision": revision]
    }
    return ["ack": "accepted", "applied": false, "revision": revision]
  }

  /// Applies the color configuration for the current display/source/intent and
  /// reports `colorApplied` or `colorRejected`. Returns whether it succeeded.
  ///
  /// The caller must hold `session.lock`. On a non-main thread the lock is
  /// released across the `DispatchQueue.main.sync` hop: the main thread takes
  /// `session.lock` in viewGeometryChanged/attachView, so holding the lock
  /// while blocked on main deadlocks the main thread against the render queue.
  @discardableResult
  private func applyColorForCurrentStateLocked(force: Bool) -> Bool {
    if !force, appliedColorRevision == colorRevision, colorRevision != 0 {
      return true
    }
    let source = SourceColorMetadata(
      transfer: cachedSourceTransfer ?? colorIntent.sourceTransfer,
      primaries: cachedSourcePrimaries ?? colorIntent.sourcePrimaries
    )
    sourceColor = source
    let config = DisplayColorPolicy.decide(
      display: displayCapability,
      source: source,
      intent: colorIntent,
      hlgValidated: false
    )
    let requestedRevision = colorRevision
    let ok: Bool
    if Thread.isMainThread {
      ok = DisplayColorPolicy.apply(config, to: mpvHandle)
    } else {
      lock.unlock()
      ok = DispatchQueue.main.sync { DisplayColorPolicy.apply(config, to: mpvHandle) }
      lock.lock()
      guard !released else { return false }
    }
    if ok {
      appliedColorRevision = requestedRevision
      outputTransfer = config.targetTransfer
      outputPrimaries = config.targetPrimaries
      DispatchQueue.main.async { [weak self] in
        guard let self = self else { return }
        let layer = self.view?.playbackLayer
        layer?.wantsEDR = config.edr
        layer?.colorSpaceLabel = DisplayColorPolicy.layerColorSpace(for: config.layerColorSpace)
        self.requestRedraw(layer)
      }
      emit(event: "colorApplied", payload: [
        "revision": requestedRevision,
        "targetPrimaries": config.targetPrimaries,
        "targetTransfer": config.targetTransfer,
        "edr": config.edr,
        "layerColorSpace": config.layerColorSpace,
      ])
      emitStatus()
    } else {
      emit(event: "colorRejected", payload: [
        "revision": requestedRevision,
        "reason": "mpvPropertyRejected",
      ])
    }
    return ok
  }

  // MARK: Rendering

  /// Whether the render queue should draw into a fresh IOSurface slot. Once
  /// the session is released we never touch the mpv render context again.
  func canDrawLayer() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return !released
  }

  /// Renders one video frame into `fbo` on the layer's `renderQueue` (with
  /// `context` current) and returns whether a valid surface was produced.
  ///
  /// `session.lock` is released around `mpv_render_context_render` so main
  /// thread work (mpv update callbacks, view attach/geometry events) never
  /// blocks behind a GPU/vo-thread render. Context and renderer teardown are
  /// serialized on the same `renderQueue`, so the local `renderer` reference
  /// stays valid throughout the render.
  func draw(context: CGLContextObj, fbo: GLuint, width: Int, height: Int) -> PlaybackGLLayer.DrawResult {
    let skipped = { contextChanged in
      PlaybackGLLayer.DrawResult(rendered: false, skipped: true, contextChanged: contextChanged)
    }

    lock.lock()
    guard !released else {
      lock.unlock()
      return skipped(false)
    }

    var contextChanged = false
    if renderer == nil {
      // First draw: create the mpv render context on our persistent CGL context.
      let created = createRendererWithFallback(context: context)
      switch created {
      case .created:
        contextChanged = true
      case .failed, .unavailable:
        lock.unlock()
        return skipped(false)
      }
    }
    guard let renderer = renderer else {
      lock.unlock()
      return skipped(false)
    }

    if let boundContext = renderer.context, boundContext != context {
      // Controlled rebuild only if the CGL context itself was ever replaced.
      _ = renderer.destroy()
      self.renderer = nil
      let recreated = createRendererWithFallback(context: context)
      guard recreated == .created, let newRenderer = self.renderer else {
        lock.unlock()
        return skipped(true)
      }
      lock.unlock()
      let redrawStatus = newRenderer.render(fbo: fbo, width: width, height: height, flipY: false, depth: 0)
      return PlaybackGLLayer.DrawResult(rendered: redrawStatus == 0, skipped: redrawStatus != 0, contextChanged: true)
    }

    if width <= 0 || height <= 0 || !rendererReadyForDrawing() {
      if renderDirty {
        _ = renderer.skipRendering()
        renderDirty = false
      }
      forceNextDraw = true
      lock.unlock()
      return skipped(contextChanged)
    }

    // Even without a new mpv frame, redraw mpv's current frame into this pool
    // slot (each IOSurface slot is a distinct surface, so the slot we publish
    // must contain complete pixels) and service mpv's render dispatch queue.
    _ = renderer.hasFrameAvailable()
    renderDirty = false
    forceNextDraw = false

    if colorRevision > 0 && appliedColorRevision != colorRevision && mediaVideoSize != nil {
      if applyColorForCurrentStateLocked(force: false) {
        renderDirty = true
        forceNextDraw = true
      }
      // applyColorForCurrentStateLocked dropped `session.lock` while waiting on
      // the main thread; release() may have run meanwhile.
      guard !released, self.renderer != nil else {
        lock.unlock()
        return skipped(contextChanged)
      }
    }
    let needPropertyRefresh = mediaVideoSize == nil || cachedSourceTransfer == nil
    lock.unlock()

    if needPropertyRefresh {
      schedulePropertyRefresh()
    }

    let status = renderer.render(
      fbo: fbo,
      width: width,
      height: height,
      // The target is an IOSurface-backed FBO published directly as CALayer
      // contents; row 0 is the top of the layer, so no Y flip is applied.
      flipY: false,
      depth: 0
    )

    lock.lock()
    defer { lock.unlock() }
    guard !released else { return skipped(contextChanged) }
    if status == MpvOpenGLRenderer.renderSkippedStatus {
      renderDirty = true
      forceNextDraw = true
      scheduleRenderRetry()
      return skipped(contextChanged)
    }
    if status != 0 {
      renderDirty = true
      return skipped(contextChanged)
    }
    widthPx = width
    heightPx = height
    if let size = mediaVideoSize, size.width > 0, size.height > 0 {
      successfulRendersForMediaGen += 1
      maybeEmitFirstFrame()
    } else {
      forceNextDraw = true
    }
    return PlaybackGLLayer.DrawResult(rendered: true, skipped: false, contextChanged: contextChanged)
  }

  /// Forces another layer draw after color or geometry changes without waiting
  /// for a new video frame (for example while paused / before decoding starts).
  private func requestRedraw(_ layer: PlaybackGLLayer?) {
    lock.lock()
    renderDirty = true
    forceNextDraw = true
    lock.unlock()
    DispatchQueue.main.async { [weak layer] in
      layer?.requestRender()
    }
  }

  /// Last occlusion state observed on the main thread; the async layer draw
  /// thread must not touch NSView properties.
  private var cachedDrawableVisible: Bool = false

  private func rendererReadyForDrawing() -> Bool {
    if Thread.isMainThread {
      guard let view = view else { return false }
      let visible = !view.isOccluded && view.bounds.width > 0 && view.bounds.height > 0
      cachedDrawableVisible = visible
      return visible
    }
    return cachedDrawableVisible
  }

  enum RendererCreateResult: Equatable {
    case created
    case failed
    case unavailable
  }

  /// Tries the remaining renderer candidates in order. `auto` lists
  /// `gpu-next` first and (if allowed) `gpu`. An explicit gpu-next-only
  /// request (`probe` / `gpuNext`) still reports the exact failure instead of
  /// retrying another renderer.
  private func createRendererWithFallback(context: CGLContextObj) -> RendererCreateResult {
    if !supportsGraphics {
      failSession(reason: "unsupportedGraphics:\(options.graphics)")
      return .failed
    }
    let capabilities = MpvRenderCapabilities.current
    if !capabilities.rendererSelectionAvailable {
      let reason =
        "rendererSelectionUnavailable:compiled=\(capabilities.compiledClientApiVersion)," +
        "runtime=\(capabilities.runtimeClientApiVersion)," +
        "parameter=\(capabilities.rendererParameterSupported)"
      rendererCandidates = []
      failSession(reason: reason)
      return .unavailable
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
      case .failed(let status, let message):
        let hasNext = candidateIndex + 1 < rendererCandidates.count
        if hasNext && isRetryableRendererFailure(candidate: candidate, message: message) {
          candidateIndex += 1
          continue
        }
        failSession(reason: "rendererCreateFailed:\(candidate):\(message):status=\(status)")
        return .failed
      }
    }
    failSession(reason: "noRendererCandidates")
    return .failed
  }

  /// `auto` explicitly allows one fallback from `gpu-next` to the legacy `gpu`
  /// renderer. The legacy renderer may still support SDR after a gpu-next
  /// initialization failure, so a generic mpv error must not stop that retry.
  private func isRetryableRendererFailure(candidate: String, message: String) -> Bool {
    if candidate == "gpu-next" {
      return true
    }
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
    let layer = view?.playbackLayer
    lock.unlock()
    layer?.requestRender()
  }

  /// Retries a render that was skipped because the renderer was busy (its
  /// render lock could not be taken), without blocking the render queue.
  private func scheduleRenderRetry() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.008) { [weak self] in
      guard let self = self else { return }
      self.lock.lock()
      let active = !self.released
      self.lock.unlock()
      guard active else { return }
      self.view?.playbackLayer?.requestRender()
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
    guard let size = mediaVideoSize, size.width > 0, size.height > 0 else { return }
    guard successfulRendersForMediaGen > 0 else { return }
    if colorRevision > 0 && appliedColorRevision != colorRevision {
      // Wait until the color configuration for this revision is applied.
      return
    }
    firstFrameEmittedGen = gen
    DispatchQueue.main.async { [weak self] in
      self?.view?.setMasked(false)
      self?.view?.playbackLayer?.requestRender()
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

  func snapshotWire(resetOverlayPerf: Bool = false) -> [String: Any] {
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
    let options = timeline.options
    let snap = timeline.debugSnapshot()
    wire["overlay"] = [
      "positionUs": snap.positionUs,
      "wallUs": snap.wallUs,
      "activeCount": snap.activeCount,
      "pendingCount": snap.pendingCount,
      "droppedCount": snap.droppedCount,
      "visible": snap.visible,
      "timelineGeneration": timeline.timelineGeneration,
      "area": options.area,
      "opacity": options.opacity,
      "fontSize": options.fontSize,
      "fontFamily": options.fontFamily,
      "durationUs": options.durationUs,
      "staticDurationUs": options.staticDurationUs,
      "lastFrameCostMs": snap.lastFrameCostMs,
      "averageFrameCostMs": snap.averageFrameCostMs,
      "maxFrameCostMs": snap.maxFrameCostMs,
      "lastAdvanceDeltaMs": snap.lastAdvanceDeltaMs,
      "drawCount": Int(snap.drawCount),
      "areaWidth": snap.areaWidth,
      "areaHeight": snap.areaHeight,
      "placements": snap.placements.map { placement in
        [
          "id": placement.item.id,
          "kind": placement.item.kind.rawValue,
          "text": placement.item.text,
          "startUs": placement.item.startUs,
          "x": Double(placement.x),
          "y": Double(placement.y),
          "width": Double(placement.width),
          "height": Double(placement.height),
          "lane": placement.lane,
        ] as [String: Any]
      },
    ] as [String: Any]
    if let overlayPerf = overlayHost?.perfSummary(reset: resetOverlayPerf) {
      wire["overlayPerf"] = overlayPerf
    }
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

    // Drain: free the mpv render context on the layer's GL context and render
    // queue so it can never race an in-flight render. The drain keeps the
    // session alive until every completion has run: callers drop the last
    // strong reference (the registry removes the session) before calling
    // `release`, and a deallocated session would never answer the detach.
    DispatchQueue.main.async {
      let finish: () -> Void = {
        DispatchQueue.main.async {
          viewRef?.overlayHost?.refresh()
          self.completeRelease()
        }
      }
      guard let renderer = renderer else {
        finish()
        return
      }
      renderer.onUpdate = nil
      renderer.onRenderError = nil
      let destroy: () -> Void = {
        if let context = context ?? viewRef?.playbackLayer?.context {
          CGLSetCurrentContext(context)
        }
        _ = renderer.destroy()
        CGLSetCurrentContext(nil)
      }
      if let layer = viewRef?.playbackLayer {
        layer.performOnRenderQueue {
          destroy()
          finish()
        }
      } else {
        destroy()
        finish()
      }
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
