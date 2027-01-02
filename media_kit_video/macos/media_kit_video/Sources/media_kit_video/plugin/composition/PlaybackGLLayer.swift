import AppKit
import CoreVideo
import IOSurface
import Metal
import OpenGL.GL
import OpenGL.GL3
import QuartzCore

/// Selects the OpenGL pixel format used by the native playback layer.
///
/// Prefers a hardware-accelerated OpenGL 4.1 Core float format so that PQ
/// content can be rendered to a 16-bit-per-channel surface; falls back to a
/// 3.2 Core float format.
enum PlaybackGLFormat {
  struct Selection {
    let pixelFormat: CGLPixelFormatObj?
    let error: CGLError
    let profile: String
    let colorBits: Int
    let isFloat: Bool
  }

  static func select() -> Selection {
    let attempts: [[CGLPixelFormatAttribute]] = [
      attributes(profile: kCGLOGLPVersion_GL4_Core.rawValue),
      attributes(profile: kCGLOGLPVersion_3_2_Core.rawValue),
    ]
    var lastError: CGLError = kCGLNoError
    for attempt in attempts {
      var pixelFormat: CGLPixelFormatObj?
      var npix: GLint = 0
      let err = CGLChoosePixelFormat(attempt, &pixelFormat, &npix)
      if err == kCGLNoError, let pixelFormat = pixelFormat {
        let colorBits = inspectColorBits(pixelFormat)
        return Selection(
          pixelFormat: pixelFormat,
          error: kCGLNoError,
          profile: attempt.contains(CGLPixelFormatAttribute(kCGLOGLPVersion_GL4_Core.rawValue)) ? "4.1" : "3.2",
          colorBits: colorBits,
          isFloat: colorBits >= 64
        )
      }
      lastError = err
      if let pixelFormat = pixelFormat {
        CGLReleasePixelFormat(pixelFormat)
      }
    }
    return Selection(
      pixelFormat: nil,
      error: lastError,
      profile: "unknown",
      colorBits: 0,
      isFloat: false
    )
  }

  private static func attributes(profile: UInt32) -> [CGLPixelFormatAttribute] {
    return [
      kCGLPFAOpenGLProfile,
      CGLPixelFormatAttribute(profile),
      kCGLPFAAccelerated,
      kCGLPFADoubleBuffer,
      kCGLPFAColorSize, _CGLPixelFormatAttribute(rawValue: 64),
      kCGLPFAColorFloat,
      kCGLPFABackingStore,
      kCGLPFAAllowOfflineRenderers,
      kCGLPFASupportsAutomaticGraphicsSwitching,
      _CGLPixelFormatAttribute(rawValue: 0),
    ]
  }

  private static func inspectColorBits(_ pixelFormat: CGLPixelFormatObj) -> Int {
    var value: GLint = 0
    CGLDescribePixelFormat(pixelFormat, 0, kCGLPFAColorSize, &value)
    return Int(value)
  }

  static func describe(_ pixelFormat: CGLPixelFormatObj) -> String {
    var profile: GLint = 0
    var accelerated: GLint = 0
    var colorBits: GLint = 0
    var float: GLint = 0
    CGLDescribePixelFormat(pixelFormat, 0, kCGLPFAOpenGLProfile, &profile)
    CGLDescribePixelFormat(pixelFormat, 0, kCGLPFAAccelerated, &accelerated)
    CGLDescribePixelFormat(pixelFormat, 0, kCGLPFAColorSize, &colorBits)
    CGLDescribePixelFormat(pixelFormat, 0, kCGLPFAColorFloat, &float)
    let profileName: String
    switch UInt32(bitPattern: profile) {
    case UInt32(kCGLOGLPVersion_GL4_Core.rawValue): profileName = "4.1"
    case UInt32(kCGLOGLPVersion_3_2_Core.rawValue): profileName = "3.2"
    default: profileName = "legacy"
    }
    return "profile=\(profileName) accelerated=\(accelerated != 0) colorBits=\(colorBits) float=\(float != 0)"
  }
}

/// Video output layer backed by a `CAMetalLayer` presenting Metal drawables.
///
/// Rendering pipeline:
/// 1. mpv renders PQ/sRGB OpenGL frames off the main thread on `renderQueue`
///    into a pool of IOSurface-backed FBOs owned by our own persistent CGL
///    context. Every published surface has completed `glFinish()`.
/// 2. The main thread copies the latest finished IOSurface texture into
///    `nextDrawable().texture` with a Metal blit encoder and calls
///    `commandBuffer.present(drawable)` before committing.
///
/// Why `CAMetalLayer` instead of `CAOpenGLLayer` or plain `CALayer` + IOSurface:
/// - `CAOpenGLLayer`: Flutter's macOS platform-view presenter re-adds the
///   `FlutterPlatformViewContainer` on every UI commit (even with an empty
///   mutator stack), re-running `_setWindow:` down the subtree and disturbing
///   `CAOpenGLLayer`'s drawable pool. Mouse-driven UI commits then swap pool
///   slots that were never rendered into (black frames / flicker).
/// - Plain `CALayer` + `kIOSurfaceColorSpace`: `CALayer` has no `colorspace`
///   property, and untagged PQ IOSurface contents do not activate the
///   layer's PQ→EDR color matching, collapsing HDR output to SDR (~1.0).
/// - `CAMetalLayer` has a native `colorspace` property (`itur_2100_PQ` etc.),
///   `rgba16Float` drawables with native EDR headroom, and Core Animation only
///   ever presents a drawable after our completed GPU blit `present()` call.
///   Window re-attachments simply retain the last presented drawable, so a
///   mouse-move commit can never produce an unrendered frame.
final class PlaybackGLLayer: CAMetalLayer {
  typealias DrawHandler = (_ context: CGLContextObj, _ fbo: GLuint, _ width: Int, _ height: Int) -> DrawResult
  typealias CanDrawHandler = () -> Bool

  struct DrawResult {
    let rendered: Bool
    let skipped: Bool
    let contextChanged: Bool
  }

  private struct SurfaceSlot {
    let surface: IOSurface
    let metalTexture: MTLTexture
    let texture: GLuint
    let fbo: GLuint
    let width: Int
    let height: Int
  }

  private let slotCount = 6

  private(set) var glPixelFormat: CGLPixelFormatObj?
  private(set) var context: CGLContextObj?
  private let drawHandler: DrawHandler
  private let canDrawHandler: CanDrawHandler?

  private let renderQueue: DispatchQueue
  private let stateLock = NSLock()
  private var renderScheduled = false
  private var renderRequested = false
  private var targetPixelWidth = 0
  private var targetPixelHeight = 0

  // Render-queue-only state.
  private var slots: [SurfaceSlot] = []
  private var slotWidth = 0
  private var slotHeight = 0
  private var nextSlotIndex = 0
  /// Color space tag applied to newly created IOSurface slots on `renderQueue`
  /// (mirrors `colorspace` without reading CAMetalLayer properties off-main).
  private var surfaceColorSpace: CGColorSpace?

  // Main-thread presentation coalescing (protected by `stateLock`).
  private var pendingSlot: SurfaceSlot?
  private var presentScheduled = false
  private let commandQueue: MTLCommandQueue?

  /// EDR / wide-gamut layer content hints (always set on main thread).
  var wantsEDR: Bool = false {
    didSet {
      if oldValue != wantsEDR {
        if Thread.isMainThread {
          applyDynamicRange()
        } else {
          DispatchQueue.main.async { [weak self] in self?.applyDynamicRange() }
        }
      }
    }
  }

  var colorSpaceLabel: CGColorSpace? {
    didSet {
      let target = colorSpaceLabel ?? PlaybackGLLayer.defaultColorSpace
      if Thread.isMainThread {
        applyLayerColorSpace(target)
      } else {
        DispatchQueue.main.async { [weak self] in self?.applyLayerColorSpace(target) }
      }
      renderQueue.async { [weak self] in
        guard let self = self else { return }
        self.applyColorSpaceToSurfaces(target)
      }
    }
  }

  private static let defaultColorSpace =
    CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

  init(
    selection: PlaybackGLFormat.Selection,
    drawHandler: @escaping DrawHandler,
    canDrawHandler: CanDrawHandler? = nil
  ) {
    self.drawHandler = drawHandler
    self.canDrawHandler = canDrawHandler
    self.glPixelFormat = selection.pixelFormat
    self.renderQueue = DispatchQueue(
      label: "com.alexmercerind.media_kit_video.composition.surface"
    )
    self.commandQueue = MTLCreateSystemDefaultDevice()?.makeCommandQueue()
    super.init()
    commonSetup()
    if let pixelFormat = selection.pixelFormat {
      var created: CGLContextObj?
      if CGLCreateContext(pixelFormat, nil, &created) == kCGLNoError {
        self.context = created
      }
    }
  }

  override init(layer: Any) {
    // Core Animation calls `init(layer:)` to construct presentation-layer
    // copies (e.g. while resolving `actionForKey:` during cross-screen moves).
    // Presentation copies must inherit pixelFormat/colorspace/drawableSize/EDR
    // from `super.init(layer:)` and never re-run commonSetup(): mutating those
    // properties on a half-initialized CA copy crashes in
    // `-[CAMetalLayer setPixelFormat:]` reading `colorspace`. Presentation
    // copies also never render, so reuse the source queue instead of creating
    // a Metal command queue and CGL context per transient copy.
    let other = layer as? PlaybackGLLayer
    drawHandler = { _, _, _, _ in DrawResult(rendered: false, skipped: true, contextChanged: false) }
    canDrawHandler = nil
    glPixelFormat = nil
    context = nil
    renderQueue = other?.renderQueue
      ?? DispatchQueue(label: "com.alexmercerind.media_kit_video.composition.surface.copy")
    commandQueue = other?.commandQueue
    wantsEDR = other?.wantsEDR ?? false
    colorSpaceLabel = other?.colorSpaceLabel
    surfaceColorSpace = nil
    super.init(layer: layer)
  }

  required init?(coder: NSCoder) {
    drawHandler = { _, _, _, _ in DrawResult(rendered: false, skipped: true, contextChanged: false) }
    canDrawHandler = nil
    glPixelFormat = nil
    context = nil
    renderQueue = DispatchQueue(label: "com.alexmercerind.media_kit_video.composition.surface")
    commandQueue = MTLCreateSystemDefaultDevice()?.makeCommandQueue()
    super.init(coder: coder)
    commonSetup()
  }

  deinit {
    // slots are captured on the main thread; Metal textures are ARC-managed and
    // safe to release on any queue, GL ids are deleted on renderQueue with ctx current.
    // Presentation copies own no GL/Metal resources and skip the queue hop.
    let slotsToClean = slots
    let ctx = context
    let pf = glPixelFormat
    let queue = renderQueue
    guard ctx != nil || pf != nil || !slotsToClean.isEmpty else { return }
    queue.async {
      if let ctx = ctx {
        CGLSetCurrentContext(ctx)
      }
      var texToDelete = slotsToClean.map { $0.texture }
      var fboToDelete = slotsToClean.map { $0.fbo }
      if !texToDelete.isEmpty { glDeleteTextures(GLsizei(texToDelete.count), &texToDelete) }
      if !fboToDelete.isEmpty { glDeleteFramebuffers(GLsizei(fboToDelete.count), &fboToDelete) }
      CGLSetCurrentContext(nil)
      if let ctx = ctx {
        CGLReleaseContext(ctx)
      }
      if let pf = pf {
        CGLReleasePixelFormat(pf)
      }
    }
  }

  private func commonSetup() {
    backgroundColor = NSColor.black.cgColor
    isOpaque = true
    needsDisplayOnBoundsChange = false
    contentsGravity = .resize
    framebufferOnly = false
    pixelFormat = .rgba16Float
    device = commandQueue?.device ?? MTLCreateSystemDefaultDevice()
    allowsNextDrawableTimeout = true
    displaySyncEnabled = true
    actions = [
      "contents": NSNull(),
      "bounds": NSNull(),
      "position": NSNull(),
      "sublayerTransform": NSNull(),
      "contentsScale": NSNull(),
    ]
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    colorspace = PlaybackGLLayer.defaultColorSpace
    CATransaction.commit()
    applyDynamicRange()
  }

  private func applyLayerColorSpace(_ colorSpace: CGColorSpace) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    colorspace = colorSpace
    CATransaction.commit()
    applyDynamicRange()
  }

  private func applyDynamicRange() {
    // `wantsExtendedDynamicRangeContent` is deprecated on macOS 26 but is still
    // what enables the layer's PQ -> EDR mapping for CAMetalLayer drawables.
    // `preferredDynamicRange` is animatable: always disable implicit actions so
    // cross-screen color/headroom updates never build presentation animations.
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    wantsExtendedDynamicRangeContent = wantsEDR
    if #available(macOS 26.0, *) {
      preferredDynamicRange = wantsEDR ? .high : .standard
      toneMapMode = wantsEDR ? .never : .automatic
    } else if #available(macOS 15.0, *), wantsEDR {
      toneMapMode = .never
    }
    CATransaction.commit()
  }

  private func applyColorSpaceToSurfaces(_ colorSpace: CGColorSpace) {
    surfaceColorSpace = colorSpace
    guard let plist = colorSpace.copyPropertyList() as CFTypeRef? else { return }
    for slot in slots {
      IOSurfaceSetValue(slot.surface, kIOSurfaceColorSpace, plist)
    }
  }

  /// Updates the target pixel dimensions and drawable size. Must be called on
  /// the main thread. Never leaves implicit actions enabled on `contentsScale`:
  /// an animated `contentsScale` change forces Core Animation to build a
  /// presentation layer mid screen transition.
  func updateDrawable(pixelWidth: Int, pixelHeight: Int, scale: CGFloat) {
    stateLock.lock()
    let changed = targetPixelWidth != pixelWidth || targetPixelHeight != pixelHeight
    targetPixelWidth = pixelWidth
    targetPixelHeight = pixelHeight
    stateLock.unlock()

    let size = CGSize(width: pixelWidth, height: pixelHeight)
    let needsContentsScale = contentsScale != scale
    let needsDrawableSize = pixelWidth > 0 && pixelHeight > 0 && drawableSize != size
    if needsContentsScale || needsDrawableSize {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      if needsContentsScale {
        contentsScale = scale
      }
      if needsDrawableSize {
        drawableSize = size
      }
      CATransaction.commit()
    }
    if changed && pixelWidth > 0 && pixelHeight > 0 {
      requestRender()
    }
  }

  /// Schedules an off-main-thread render, coalesced so at most one render pass
  /// (plus a trailing pass if new requests arrived meanwhile) is queued.
  func requestRender() {
    stateLock.lock()
    renderRequested = true
    if renderScheduled {
      stateLock.unlock()
      return
    }
    renderScheduled = true
    stateLock.unlock()
    renderQueue.async { [weak self] in
      self?.drainRenderRequests()
    }
  }

  func performOnRenderQueue(_ work: @escaping () -> Void) {
    renderQueue.async { [weak self] in
      self?.makeContextCurrentOnQueue()
      work()
    }
  }

  // MARK: - Render queue

  private func makeContextCurrentOnQueue() {
    if let context = context, CGLGetCurrentContext() != context {
      CGLSetCurrentContext(context)
    }
  }

  private func drainRenderRequests() {
    while true {
      stateLock.lock()
      renderRequested = false
      let w = targetPixelWidth
      let h = targetPixelHeight
      stateLock.unlock()

      if w > 0, h > 0, let context = context {
        makeContextCurrentOnQueue()
        if (canDrawHandler?() ?? true), let slot = acquireSlot(width: w, height: h) {
          glBindFramebuffer(GLenum(GL_FRAMEBUFFER), slot.fbo)
          glViewport(0, 0, GLsizei(w), GLsizei(h))
          let result = drawHandler(context, slot.fbo, w, h)
          glBindFramebuffer(GLenum(GL_FRAMEBUFFER), 0)
          if result.rendered && !result.skipped {
            // Ensure GPU writes to the IOSurface have completed before Metal reads it.
            glFinish()
            stateLock.lock()
            pendingSlot = slot
            let shouldSchedule = !presentScheduled
            if shouldSchedule { presentScheduled = true }
            stateLock.unlock()
            if shouldSchedule {
              DispatchQueue.main.async { [weak self] in
                self?.commitPendingSlot()
              }
            }
          }
        }
      }

      stateLock.lock()
      if !renderRequested {
        renderScheduled = false
        stateLock.unlock()
        return
      }
      stateLock.unlock()
    }
  }

  // MARK: - Main-thread Metal presentation

  private func commitPendingSlot(isRetry: Bool = false) {
    stateLock.lock()
    let slot = pendingSlot
    if !isRetry {
      pendingSlot = nil
      presentScheduled = false
    }
    stateLock.unlock()
    guard let slot = slot, let commandQueue = commandQueue else { return }

    let desiredSize = CGSize(width: slot.width, height: slot.height)
    // Set drawableSize in its own disabled-actions transaction and commit it
    // BEFORE nextDrawable(): never hold a CATransaction open across a blocking
    // nextDrawable() wait during a cross-screen display transition.
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if drawableSize != desiredSize {
      drawableSize = desiredSize
    }
    CATransaction.commit()

    guard let drawable = nextDrawable() else {
      // Drawable pool momentarily busy (e.g. paused so no follow-up render is
      // queued): retry once shortly after so the completed frame still lands.
      if !isRetry {
        stateLock.lock()
        let stillLatest = pendingSlot == nil
        if stillLatest { pendingSlot = slot }
        let schedule = stillLatest && !presentScheduled
        if schedule { presentScheduled = true }
        stateLock.unlock()
        if schedule {
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            let matches = self.pendingSlot != nil
            self.stateLock.unlock()
            self.commitPendingSlot(isRetry: matches)
          }
        }
      }
      return
    }

    // During cross-screen scale changes a drawable of the previous size can
    // still be returned once; blit.copy requires identical dimensions, so drop
    // this drawable instead of tripping a Metal validation failure.
    guard drawable.texture.width == slot.width, drawable.texture.height == slot.height else {
      requestRender()
      return
    }

    guard let cb = commandQueue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() else {
      return
    }
    blit.copy(from: slot.metalTexture, to: drawable.texture)
    blit.endEncoding()
    cb.present(drawable)
    cb.commit()
  }

  /// Must be called on `renderQueue` with `context` current.
  private func acquireSlot(width: Int, height: Int) -> SurfaceSlot? {
    if slotWidth != width || slotHeight != height || slots.isEmpty {
      destroySlots()
      for _ in 0..<slotCount {
        if let slot = createSlot(width: width, height: height) {
          slots.append(slot)
        }
      }
      slotWidth = width
      slotHeight = height
      nextSlotIndex = 0
    }
    guard !slots.isEmpty else { return nil }
    let slot = slots[nextSlotIndex % slots.count]
    nextSlotIndex += 1
    return slot
  }

  private func createSlot(width: Int, height: Int) -> SurfaceSlot? {
    let bytesPerRow = (width * 8 + 63) & ~63
    let attrs: [CFString: Any] = [
      kIOSurfaceWidth: width,
      kIOSurfaceHeight: height,
      kIOSurfacePixelFormat: kCVPixelFormatType_64RGBAHalf,
      kIOSurfaceBytesPerElement: 8,
      kIOSurfaceBytesPerRow: bytesPerRow,
    ]
    guard let surface = IOSurfaceCreate(attrs as CFDictionary), let context = context else {
      return nil
    }

    // Pre-bind an MTLTexture for this IOSurface once (zero per-frame allocation).
    let texDesc = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba16Float,
      width: width,
      height: height,
      mipmapped: false
    )
    texDesc.usage = [.shaderRead]
    guard let metalTexture = (device ?? MTLCreateSystemDefaultDevice())?.makeTexture(
      descriptor: texDesc,
      iosurface: surface,
      plane: 0
    ) else {
      return nil
    }

    var texture: GLuint = 0
    glGenTextures(1, &texture)
    glBindTexture(GLenum(GL_TEXTURE_RECTANGLE), texture)
    glTexParameteri(GLenum(GL_TEXTURE_RECTANGLE), GLenum(GL_TEXTURE_MIN_FILTER), GL_NEAREST)
    glTexParameteri(GLenum(GL_TEXTURE_RECTANGLE), GLenum(GL_TEXTURE_MAG_FILTER), GL_NEAREST)
    glTexParameteri(GLenum(GL_TEXTURE_RECTANGLE), GLenum(GL_TEXTURE_WRAP_S), GL_CLAMP_TO_EDGE)
    glTexParameteri(GLenum(GL_TEXTURE_RECTANGLE), GLenum(GL_TEXTURE_WRAP_T), GL_CLAMP_TO_EDGE)
    let err = CGLTexImageIOSurface2D(
      context,
      GLenum(GL_TEXTURE_RECTANGLE),
      GLenum(GL_RGBA16F),
      GLsizei(width),
      GLsizei(height),
      GLenum(GL_RGBA),
      GLenum(GL_HALF_FLOAT),
      surface,
      0
    )
    guard err == kCGLNoError else {
      glDeleteTextures(1, &texture)
      return nil
    }
    var fbo: GLuint = 0
    glGenFramebuffers(1, &fbo)
    glBindFramebuffer(GLenum(GL_FRAMEBUFFER), fbo)
    glFramebufferTexture2D(
      GLenum(GL_FRAMEBUFFER),
      GLenum(GL_COLOR_ATTACHMENT0),
      GLenum(GL_TEXTURE_RECTANGLE),
      texture,
      0
    )
    let complete = glCheckFramebufferStatus(GLenum(GL_FRAMEBUFFER)) == GLenum(GL_FRAMEBUFFER_COMPLETE)
    glBindFramebuffer(GLenum(GL_FRAMEBUFFER), 0)
    guard complete else {
      glDeleteFramebuffers(1, &fbo)
      glDeleteTextures(1, &texture)
      return nil
    }
    if let plist = (surfaceColorSpace ?? PlaybackGLLayer.defaultColorSpace).copyPropertyList() as CFTypeRef? {
      IOSurfaceSetValue(surface, kIOSurfaceColorSpace, plist)
    }
    return SurfaceSlot(
      surface: surface,
      metalTexture: metalTexture,
      texture: texture,
      fbo: fbo,
      width: width,
      height: height
    )
  }

  private func destroySlots() {
    guard !slots.isEmpty else { return }
    var textures = slots.map { $0.texture }
    var fbos = slots.map { $0.fbo }
    glDeleteTextures(GLsizei(textures.count), &textures)
    glDeleteFramebuffers(GLsizei(fbos.count), &fbos)
    slots.removeAll()
  }
}
