import AppKit
import OpenGL.GL
import OpenGL.GL3
import QuartzCore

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

/// `CAOpenGLLayer` presenting the single native video output.
///
/// The layer follows IINA's `ViewLayer`: Core Animation provides the OpenGL
/// drawable, the layer's `colorspace` describes the rendered frames (for HDR
/// output the source PQ color space, e.g. ITU-R 2100 PQ) and the EDR flags let
/// the system color-match and tone-map those frames into the display's EDR
/// headroom. The drawable is a standard OpenGL framebuffer (origin at the
/// bottom-left), so mpv renders with the Y axis flipped.
///
/// Core Animation may copy the layer (`init(layer:)`); the copy must share the
/// same render state and must never create another OpenGL context or mpv
/// render context.
final class PlaybackGLLayer: CAOpenGLLayer {
  /// Draw callback invoked with the drawable's CGL context current. It
  /// receives the target framebuffer binding and its pixel size and returns
  /// whether a frame was rendered.
  typealias DrawHandler = (_ context: CGLContextObj, _ fbo: GLuint, _ width: Int, _ height: Int) -> DrawResult

  struct DrawResult {
    let rendered: Bool
    let skipped: Bool
    /// False when the layer's context changed and the render context must be
    /// rebuilt in a controlled way.
    let contextChanged: Bool
  }

  private let selection: PlaybackGLFormat.Selection
  private(set) var pixelFormat: CGLPixelFormatObj?
  private(set) var context: CGLContextObj?
  private var drawHandler: DrawHandler?

  private let renderQueue = DispatchQueue(
    label: "com.alexmercerind.media_kit_video.composition.surface"
  )
  private let renderStateLock = NSLock()
  /// Serializes `display()` calls: Core Animation may drive a display on the
  /// main thread while the render queue requests one.
  private let displayLock = NSRecursiveLock()
  private var renderScheduled = false
  private var renderRequested = false
  private var drawCount: Int = 0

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

  /// Layer color space used for the rendered frames (`itur_2100_PQ`,
  /// `displayP3_PQ` or `sRGB`).
  var colorSpaceLabel: CGColorSpace? {
    didSet {
      colorspace = colorSpaceLabel ?? PlaybackGLLayer.defaultColorSpace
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
    isAsynchronous = false
    colorspace = PlaybackGLLayer.defaultColorSpace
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
      wantsEDR = previous.wantsEDR
    } else {
      selection = PlaybackGLFormat.Selection(
        pixelFormat: nil,
        error: kCGLNoError,
        profile: "unknown",
        colorBits: 0,
        isFloat: false
      )
    }
    super.init(layer: layer)
    autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
    backgroundColor = NSColor.black.cgColor
    isOpaque = true
    needsDisplayOnBoundsChange = false
    contentsGravity = .resize
    contentsFormat = .RGBA16Float
    isAsynchronous = false
    if let previous = layer as? PlaybackGLLayer {
      colorspace = previous.colorspace
    } else {
      colorspace = PlaybackGLLayer.defaultColorSpace
    }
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
    colorspace = PlaybackGLLayer.defaultColorSpace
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

  // MARK: - CAOpenGLLayer

  /// The layer owns its pixel format and context for its whole lifetime;
  /// Core Animation must not release them.
  override func copyCGLPixelFormat(forDisplayMask mask: UInt32) -> CGLPixelFormatObj {
    if let pixelFormat = pixelFormat { return pixelFormat }
    return super.copyCGLPixelFormat(forDisplayMask: mask)
  }

  override func copyCGLContext(forPixelFormat pf: CGLPixelFormatObj) -> CGLContextObj {
    if let context = context { return context }
    var created: CGLContextObj?
    if CGLCreateContext(pf, nil, &created) == kCGLNoError, let created = created {
      context = created
      return created
    }
    return super.copyCGLContext(forPixelFormat: pf)
  }

  override func releaseCGLPixelFormat(_ pf: CGLPixelFormatObj) {}

  override func releaseCGLContext(_ ctx: CGLContextObj) {}

  override func canDraw(
    inCGLContext ctx: CGLContextObj,
    pixelFormat pf: CGLPixelFormatObj,
    forLayerTime t: CFTimeInterval,
    displayTime ts: UnsafePointer<CVTimeStamp>?
  ) -> Bool {
    return drawHandler != nil
  }

  override func draw(
    inCGLContext ctx: CGLContextObj,
    pixelFormat pf: CGLPixelFormatObj,
    forLayerTime t: CFTimeInterval,
    displayTime ts: UnsafePointer<CVTimeStamp>?
  ) {
    guard let handler = drawHandler else { return }
    var fbo: GLint = 0
    glGetIntegerv(GLenum(GL_DRAW_FRAMEBUFFER_BINDING), &fbo)
    var dims: [GLint] = [0, 0, 0, 0]
    glGetIntegerv(GLenum(GL_VIEWPORT), &dims)
    let width = Int(dims[2])
    let height = Int(dims[3])
    guard width > 0, height > 0 else { return }
    let result = handler(ctx, GLuint(max(fbo, 0)), width, height)
    if result.rendered && !result.skipped {
      glFlush()
      renderStateLock.lock()
      drawCount += 1
      renderStateLock.unlock()
    }
  }

  /// Forces a display cycle; called on the render queue inside an explicit
  /// transaction (Core Animation allows drawing off the main thread).
  override func display() {
    displayLock.lock()
    defer { displayLock.unlock() }
    if Thread.isMainThread {
      super.display()
    } else {
      CATransaction.begin()
      super.display()
      CATransaction.commit()
    }
    CATransaction.flush()
  }

  /// Updates the drawable scale to the window's backing scale. Must be called
  /// on the main thread.
  func updateDrawable(pixelWidth: Int, pixelHeight: Int, scale: CGFloat) {
    _ = pixelWidth
    _ = pixelHeight
    if contentsScale != scale {
      contentsScale = scale
    }
  }

  /// Requests a display on the layer's render queue. Calls are coalesced: at
  /// most one display task is scheduled at a time.
  func requestRender() {
    renderStateLock.lock()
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
      renderRequested = false
      renderStateLock.unlock()

      display()

      renderStateLock.lock()
      if !renderRequested {
        renderScheduled = false
        renderStateLock.unlock()
        return
      }
      renderStateLock.unlock()
    }
  }
}
