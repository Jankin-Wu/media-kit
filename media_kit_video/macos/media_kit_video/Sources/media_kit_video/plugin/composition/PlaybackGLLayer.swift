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

/// `CAOpenGLLayer` hosting the single native video output.
///
/// Core Animation may copy the layer (`init(layer:)`); the copy must share the
/// same render state and must never create another OpenGL context or mpv
/// render context.
final class PlaybackGLLayer: CAOpenGLLayer {
  /// Draw callback invoked after the layer's context is current. It receives
  /// the real draw framebuffer binding and viewport and returns whether a
  /// frame was rendered.
  typealias DrawHandler = (_ context: CGLContextObj, _ fbo: GLuint, _ width: Int, _ height: Int) -> DrawResult

  struct DrawResult {
    let rendered: Bool
    let skipped: Bool
    /// False when the layer's context changed and the render context must be
    /// rebuilt in a controlled way.
    let contextChanged: Bool
  }

  private(set) var pixelFormat: CGLPixelFormatObj?
  private(set) var context: CGLContextObj?
  private var selection: PlaybackGLFormat.Selection?
  private var drawHandler: DrawHandler?
  private var drawCount: Int = 0
  private var lastContextIdentity: CGLContextObj?

  /// Number of times the layer has drawn (diagnostics).
  var draws: Int { drawCount }

  /// EDR / wide-gamut layer content hints.
  var wantsEDR: Bool = false {
    didSet {
      wantsExtendedDynamicRangeContent = wantsEDR
      if wantsEDR {
        contentsFormat = .RGBA16Float
      }
    }
  }

  /// Layer color space label used for PQ / P3 output.
  var colorSpaceLabel: CGColorSpace? {
    didSet {
      if let colorSpaceLabel = colorSpaceLabel {
        colorspace = colorSpaceLabel
      } else {
        colorspace = nil
      }
    }
  }

  init(selection: PlaybackGLFormat.Selection, drawHandler: @escaping DrawHandler) {
    self.selection = selection
    self.drawHandler = drawHandler
    self.pixelFormat = selection.pixelFormat
    super.init()
    autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
    backgroundColor = NSColor.black.cgColor
    isOpaque = true
    isAsynchronous = false
    needsDisplayOnBoundsChange = true
    if selection.colorBits >= 64 {
      contentsFormat = .RGBA16Float
    }
  }

  /// Core Animation copies the layer; the copy shares the render state.
  override init(layer: Any) {
    if let previous = layer as? PlaybackGLLayer {
      selection = previous.selection
      pixelFormat = previous.pixelFormat
      context = previous.context
      drawHandler = previous.drawHandler
      drawCount = previous.drawCount
      lastContextIdentity = previous.lastContextIdentity
    }
    super.init(layer: layer)
    autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
    backgroundColor = NSColor.black.cgColor
    isOpaque = true
    isAsynchronous = false
    needsDisplayOnBoundsChange = true
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
  }

  override func copyCGLPixelFormat(forDisplayMask mask: UInt32) -> CGLPixelFormatObj {
    if let pixelFormat = pixelFormat {
      return pixelFormat
    }
    let created = PlaybackGLFormat.select()
    selection = created
    pixelFormat = created.pixelFormat
    if let selected = created.pixelFormat {
      return selected
    }
    return super.copyCGLPixelFormat(forDisplayMask: mask)
  }

  override func copyCGLContext(forPixelFormat pf: CGLPixelFormatObj) -> CGLContextObj {
    if let context = context {
      return context
    }
    var created: CGLContextObj?
    let err = CGLCreateContext(pf, nil, &created)
    if err == kCGLNoError, let created = created {
      context = created
      return created
    }
    return super.copyCGLContext(forPixelFormat: pf)
  }

  override func canDraw(
    inCGLContext ctx: CGLContextObj,
    pixelFormat pf: CGLPixelFormatObj,
    forLayerTime t: CFTimeInterval,
    displayTime ts: UnsafePointer<CVTimeStamp>?
  ) -> Bool {
    _ = ctx
    _ = pf
    _ = t
    _ = ts
    return true
  }

  override func draw(
    inCGLContext ctx: CGLContextObj,
    pixelFormat pf: CGLPixelFormatObj,
    forLayerTime t: CFTimeInterval,
    displayTime ts: UnsafePointer<CVTimeStamp>?
  ) {
    _ = pf
    _ = t
    _ = ts
    drawCount += 1

    if let handler = drawHandler {
      var fbo: GLint = 0
      glGetIntegerv(GLenum(GL_DRAW_FRAMEBUFFER_BINDING), &fbo)
      var viewport: [GLint] = [0, 0, 0, 0]
      glGetIntegerv(GLenum(GL_VIEWPORT), &viewport)
      let width = Int(viewport[2])
      let height = Int(viewport[3])
      let result = handler(ctx, GLuint(max(fbo, 0)), width, height)
      if result.contextChanged {
        lastContextIdentity = ctx
      }
      if !result.skipped {
        glFlush()
      }
    }
    glFlush()
  }

  /// Forces the layer to draw immediately on the main thread.
  @MainActor
  func requestDisplay() {
    display()
  }
}
