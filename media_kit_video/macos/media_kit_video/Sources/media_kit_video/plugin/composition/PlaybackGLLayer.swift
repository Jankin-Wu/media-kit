import AppKit
import CoreVideo
import OpenGL.GL
import OpenGL.GL3
import QuartzCore

#if SWIFT_PACKAGE
  import Mpv
  import MediaKitVideoMPVCompat
#endif

/// Selects the OpenGL pixel format used by the native playback layer.
///
/// Prefers a hardware-accelerated OpenGL 4.1 Core float format so that PQ
/// content can be rendered to a 16-bit-per-channel drawable; falls back to a
/// 3.2 Core float format. The actual chosen format is verified by the layer
/// (`colorSize` / `float` / profile), never assumed from the request.
enum PlaybackGLFormat {
  struct Selection {
    let pixelFormat: CGLPixelFormatObj?
    let error: CGLError
    let profile: String
    let colorBits: Int
    let isFloat: Bool
  }

  /// Tries a list of attribute configurations in order and returns the first
  /// one that `CGLChoosePixelFormat` accepts.
  static func select() -> Selection {
    let attempts: [[CGLPixelFormatAttribute]] = [
      // OpenGL 4.1 Core, hardware accelerated, float backing, 64-bit color.
      attributes(profile: kCGLOGLPVersion_GL4_Core.rawValue),
      // Compatibility fallback: OpenGL 3.2 Core.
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

  /// Reads the actual color size of the selected pixel format, not the request.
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

/// `CALayer` presenting the single native video output.
///
/// Core Animation may copy the layer (`init(layer:)`); the copy must share the
/// same render state and must never create another OpenGL context or mpv
/// render context.
///
/// The video is rendered off-screen by OpenGL into a pool of half-float
/// (`RGhA`) IOSurfaces owned by this layer and presented through `contents`.
/// A plain `CALayer` is used instead of `CAOpenGLLayer` because the Flutter
/// macOS engine re-orders the platform-view container and tracking view on
/// every Flutter frame, which detaches and re-attaches the host view; a
/// `CAOpenGLLayer` loses its drawable on every re-attach and shows its
/// background color until the next drawable cycle completes. An IOSurface in
/// `contents` is unaffected by view re-ordering.
final class PlaybackGLLayer: CALayer {
  /// Draw callback invoked on the layer's render queue with the layer's CGL
  /// context current. It receives the target framebuffer binding and its
  /// pixel size and returns whether a frame was rendered.
  typealias DrawHandler = (_ context: CGLContextObj, _ fbo: GLuint, _ width: Int, _ height: Int) -> DrawResult

  struct DrawResult {
    let rendered: Bool
    let skipped: Bool
    /// False when the layer's context changed and the render context must be
    /// rebuilt in a controlled way.
    let contextChanged: Bool
  }

  private struct SurfaceTarget {
    let pixelBuffer: CVPixelBuffer
    let surface: IOSurfaceRef
    let texture: GLuint
    let renderBuffer: GLuint
    let frameBuffer: GLuint
    let width: Int
    let height: Int
  }

  private let selection: PlaybackGLFormat.Selection
  private(set) var pixelFormat: CGLPixelFormatObj?
  private(set) var context: CGLContextObj?
  private var drawHandler: DrawHandler?
  private var drawCount: Int = 0

  private let renderQueue = DispatchQueue(
    label: "com.alexmercerind.media_kit_video.composition.surface"
  )
  private let renderStateLock = NSLock()
  private var renderScheduled = false
  private var renderRequested = false
  private var disposed = false
  private var drawableWidth: Int = 0
  private var drawableHeight: Int = 0
  private var drawableColorSpace: CGColorSpace =
    CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

  // Render-queue owned state.
  private var targets: [SurfaceTarget] = []
  private var targetIndex = 0
  private var targetsColorSpace: CGColorSpace?

  /// Number of frames presented so far (diagnostics).
  var draws: Int {
    renderStateLock.lock()
    defer { renderStateLock.unlock() }
    return drawCount
  }

  /// EDR / wide-gamut layer content hints.
  var wantsEDR: Bool = false {
    didSet { applyDynamicRange() }
  }

  /// Layer color space label used for PQ / P3 output.
  var colorSpaceLabel: CGColorSpace? {
    didSet {
      let resolved = colorSpaceLabel ?? PlaybackGLLayer.defaultColorSpace
      renderStateLock.lock()
      drawableColorSpace = resolved
      renderStateLock.unlock()
    }
  }

  private static let defaultColorSpace =
    CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

  init(selection: PlaybackGLFormat.Selection, drawHandler: @escaping DrawHandler) {
    self.selection = selection
    self.drawHandler = drawHandler
    self.pixelFormat = selection.pixelFormat
    super.init()
    autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
    backgroundColor = NSColor.black.cgColor
    isOpaque = true
    needsDisplayOnBoundsChange = false
    contentsGravity = .resize
    contentsFormat = .RGBA16Float
    if let pixelFormat = selection.pixelFormat {
      var created: CGLContextObj?
      let err = CGLCreateContext(pixelFormat, nil, &created)
      if err == kCGLNoError {
        context = created
      }
    }
    applyDynamicRange()
  }

  /// Core Animation copies the layer; the copy shares the render state.
  override init(layer: Any) {
    if let previous = layer as? PlaybackGLLayer {
      selection = previous.selection
      pixelFormat = previous.pixelFormat
      context = previous.context
      drawHandler = previous.drawHandler
      drawCount = previous.drawCount
      previous.renderStateLock.lock()
      drawableWidth = previous.drawableWidth
      drawableHeight = previous.drawableHeight
      drawableColorSpace = previous.drawableColorSpace
      let previousWantsEDR = previous.wantsEDR
      previous.renderStateLock.unlock()
      wantsEDR = previousWantsEDR
    } else {
      selection = PlaybackGLFormat.Selection(
        pixelFormat: nil,
        error: kCGLNoError,
        profile: "unknown",
        colorBits: 0,
        isFloat: false
      )
      if let source = layer as? CALayer {
        drawableWidth = Int((source.bounds.width * source.contentsScale).rounded())
        drawableHeight = Int((source.bounds.height * source.contentsScale).rounded())
      }
    }
    super.init(layer: layer)
    autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
    backgroundColor = NSColor.black.cgColor
    isOpaque = true
    needsDisplayOnBoundsChange = false
    contentsGravity = .resize
    contentsFormat = .RGBA16Float
    applyDynamicRange()
  }

  required init?(coder: NSCoder) {
    selection = PlaybackGLFormat.Selection(
      pixelFormat: nil,
      error: kCGLNoError,
      profile: "unknown",
      colorBits: 0,
      isFloat: false
    )
    super.init(coder: coder)
    contentsFormat = .RGBA16Float
    applyDynamicRange()
  }

  deinit {
    if let context = context {
      CGLSetCurrentContext(nil)
      CGLReleaseContext(context)
    }
    if let pixelFormat = pixelFormat {
      CGLReleasePixelFormat(pixelFormat)
    }
  }

  private func applyDynamicRange() {
    if #available(macOS 26.0, *) {
      preferredDynamicRange = wantsEDR ? .high : .standard
      contentsHeadroom = wantsEDR ? 16.0 : 1.0
    } else if #available(macOS 14.0, *) {
      wantsExtendedDynamicRangeContent = wantsEDR
    }
  }

  /// Updates the pixel dimensions of the surfaces rendered into this layer.
  /// Must be called on the main thread.
  func updateDrawable(pixelWidth: Int, pixelHeight: Int, scale: CGFloat) {
    renderStateLock.lock()
    drawableWidth = max(pixelWidth, 0)
    drawableHeight = max(pixelHeight, 0)
    renderStateLock.unlock()
    if contentsScale != scale {
      contentsScale = scale
    }
  }

  /// Requests a render on the layer's render queue. Calls are coalesced: at
  /// most one render task is scheduled at a time.
  func requestRender() {
    renderStateLock.lock()
    if disposed {
      renderStateLock.unlock()
      return
    }
    if renderScheduled {
      renderRequested = true
      renderStateLock.unlock()
      return
    }
    renderScheduled = true
    renderRequested = false
    renderStateLock.unlock()
    renderQueue.async { [weak self] in
      self?.drainRenderRequests()
    }
  }

  /// Runs `work` on the layer's render queue without altering GL state.
  func performOnRenderQueue(_ work: @escaping () -> Void) {
    renderQueue.async {
      work()
    }
  }

  private func drainRenderRequests() {
    while true {
      renderStateLock.lock()
      if disposed {
        renderScheduled = false
        renderRequested = false
        renderStateLock.unlock()
        return
      }
      renderRequested = false
      renderStateLock.unlock()

      renderOnce()

      renderStateLock.lock()
      if !renderRequested || disposed {
        renderScheduled = false
        renderStateLock.unlock()
        return
      }
      renderStateLock.unlock()
    }
  }

  private func renderOnce() {
    guard let context = context else { return }
    renderStateLock.lock()
    let width = drawableWidth
    let height = drawableHeight
    let colorSpace = drawableColorSpace
    let handler = drawHandler
    renderStateLock.unlock()
    guard width > 0, height > 0, let handler = handler else { return }

    CGLSetCurrentContext(context)
    defer { CGLSetCurrentContext(nil) }

    if targets.isEmpty || targets[0].width != width || targets[0].height != height
      || targetsColorSpace != colorSpace
    {
      recreateTargets(width: width, height: height, colorSpace: colorSpace, context: context)
    }
    guard !targets.isEmpty else { return }
    let target = targets[targetIndex % targets.count]
    targetIndex = (targetIndex + 1) % targets.count

    glBindFramebuffer(GLenum(GL_FRAMEBUFFER), target.frameBuffer)
    glViewport(0, 0, GLsizei(target.width), GLsizei(target.height))
    let result = handler(context, target.frameBuffer, target.width, target.height)
    if result.rendered && !result.skipped {
      glFlush()
      renderStateLock.lock()
      drawCount += 1
      renderStateLock.unlock()
      present(target: target)
    }
    glBindFramebuffer(GLenum(GL_FRAMEBUFFER), 0)
  }

  private func recreateTargets(
    width: Int,
    height: Int,
    colorSpace: CGColorSpace,
    context: CGLContextObj
  ) {
    destroyTargets()
    targetsColorSpace = colorSpace
    var surfaceProperties: [CFString: Any] = [:]
    if let propertyList = colorSpace.copyPropertyList() {
      surfaceProperties[kIOSurfaceColorSpace] = propertyList
    }
    let attributes: [CFString: Any] = [
      kCVPixelBufferIOSurfacePropertiesKey: surfaceProperties as CFDictionary,
      kCVPixelBufferMetalCompatibilityKey: true,
      kCVPixelBufferOpenGLCompatibilityKey: true,
    ]
    for _ in 0 ..< 3 {
      var pixelBuffer: CVPixelBuffer?
      let status = CVPixelBufferCreate(
        kCFAllocatorDefault,
        width,
        height,
        kCVPixelFormatType_64RGBAHalf,
        attributes as CFDictionary,
        &pixelBuffer
      )
      guard status == kCVReturnSuccess, let pixelBuffer = pixelBuffer,
        let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue()
      else {
        break
      }

      var texture: GLuint = 0
      glGenTextures(1, &texture)
      glBindTexture(GLenum(GL_TEXTURE_RECTANGLE), texture)
      glTexParameteri(GLenum(GL_TEXTURE_RECTANGLE), GLenum(GL_TEXTURE_MIN_FILTER), GL_LINEAR)
      glTexParameteri(GLenum(GL_TEXTURE_RECTANGLE), GLenum(GL_TEXTURE_MAG_FILTER), GL_LINEAR)
      let texErr = CGLTexImageIOSurface2D(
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
      glBindTexture(GLenum(GL_TEXTURE_RECTANGLE), 0)
      if texErr != kCGLNoError {
        var unusedTexture = texture
        glDeleteTextures(1, &unusedTexture)
        break
      }

      var renderBuffer: GLuint = 0
      glGenRenderbuffers(1, &renderBuffer)
      glBindRenderbuffer(GLenum(GL_RENDERBUFFER), renderBuffer)
      glRenderbufferStorage(
        GLenum(GL_RENDERBUFFER),
        GLenum(GL_DEPTH24_STENCIL8),
        GLsizei(width),
        GLsizei(height)
      )
      glBindRenderbuffer(GLenum(GL_RENDERBUFFER), 0)

      var frameBuffer: GLuint = 0
      glGenFramebuffers(1, &frameBuffer)
      glBindFramebuffer(GLenum(GL_FRAMEBUFFER), frameBuffer)
      glFramebufferTexture2D(
        GLenum(GL_FRAMEBUFFER),
        GLenum(GL_COLOR_ATTACHMENT0),
        GLenum(GL_TEXTURE_RECTANGLE),
        texture,
        0
      )
      glFramebufferRenderbuffer(
        GLenum(GL_FRAMEBUFFER),
        GLenum(GL_DEPTH_STENCIL_ATTACHMENT),
        GLenum(GL_RENDERBUFFER),
        renderBuffer
      )
      let complete =
        glCheckFramebufferStatus(GLenum(GL_FRAMEBUFFER)) == GLenum(GL_FRAMEBUFFER_COMPLETE)
      glBindFramebuffer(GLenum(GL_FRAMEBUFFER), 0)
      if !complete {
        var unusedFrameBuffer = frameBuffer
        var unusedRenderBuffer = renderBuffer
        var unusedTexture = texture
        glDeleteFramebuffers(1, &unusedFrameBuffer)
        glDeleteRenderbuffers(1, &unusedRenderBuffer)
        glDeleteTextures(1, &unusedTexture)
        break
      }
      targets.append(
        SurfaceTarget(
          pixelBuffer: pixelBuffer,
          surface: surface,
          texture: texture,
          renderBuffer: renderBuffer,
          frameBuffer: frameBuffer,
          width: width,
          height: height
        )
      )
    }
    targetIndex = 0
  }

  private func destroyTargets() {
    for target in targets {
      var frameBuffer = target.frameBuffer
      var renderBuffer = target.renderBuffer
      var texture = target.texture
      glDeleteFramebuffers(1, &frameBuffer)
      glDeleteRenderbuffers(1, &renderBuffer)
      glDeleteTextures(1, &texture)
    }
    targets.removeAll()
  }

  private func present(target: SurfaceTarget) {
    let surface = target.surface
    let keepAlive = target.pixelBuffer
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      _ = keepAlive
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      self.contents = surface
      CATransaction.commit()
    }
  }
}
