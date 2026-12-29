import CoreVideo
import Foundation
import OpenGL.GL
import OpenGL.GL3

#if SWIFT_PACKAGE
  import Mpv
  import MediaKitVideoMPVCompat
#endif

/// Owns the single `mpv_render_context` for one mpv core (one `OutputSession`).
///
/// Threading contract:
/// * All libmpv render calls happen while the session's CGL context is current
///   and the renderer's lock is held.
/// * The update callback never renders; it only marks a dirty flag and wakes a
///   scheduler on the main queue.
/// * The update callback userdata is kept alive until the callback has been
///   unregistered and the render context has been freed.
final class MpvOpenGLRenderer {
  enum CreateOutcome {
    case ok
    /// The requested renderer could not be selected because the headers or the
    /// loaded libmpv do not support `MPV_RENDER_PARAM_RENDERER`.
    case rendererSelectionUnavailable
    /// mpv rejected the render context creation.
    case failed(status: Int32, message: String)
  }

  let mpv: OpaquePointer
  private(set) var requestedRenderer: String?
  /// Renderer name after creation (`gpu-next` or `gpu`). Set by the session.
  private(set) var activeRenderer: String?
  private(set) var context: CGLContextObj?
  private(set) var renderContext: OpaquePointer?
  private(set) var depthBits: Int32 = 8

  /// Called on the main queue when mpv has a new frame or redraw request.
  var onUpdate: (() -> Void)?
  /// Called on the main queue when rendering fails with a non-zero status.
  var onRenderError: ((_ status: Int32) -> Void)?

  private let lock = NSRecursiveLock()
  /// True while the render context is being created (a blocking libmpv call
  /// that must hold the core lock). Other entry points refuse to block.
  private var creating = false
  /// Atomic flags (see media_kit_video_flag_raise/clear) so the mpv update
  /// callback never takes `lock`: mpv invokes the callback on its vo thread
  /// from inside draw_frame(), while the layer's main-thread draw holds `lock`
  /// across mpv_render_context_render(), which blocks until the vo thread
  /// acknowledges the frame. Locking in the callback would deadlock the main
  /// thread and freeze the app.
  private var updatePending: Int32 = 0
  /// Atomic teardown flag readable from the callback thread without `lock`.
  private var callbackActive: Int32 = 0
  private var destroyed = false
  private var renderErrorReported = false

  init(mpv: OpaquePointer) {
    self.mpv = mpv
  }

  /// Creates the render context on `context`. Must be called with the context
  /// current. `renderer` is "gpu-next", "gpu" or nil.
  func create(context: CGLContextObj, renderer: String?) -> CreateOutcome {
    lock.lock()
    defer {
      creating = false
      lock.unlock()
    }
    creating = true
    if renderContext != nil, self.context == context {
      return .ok
    }
    if renderContext != nil {
      // Context was swapped by the system; free the old context first.
      _ = destroyLocked()
    }
    self.context = context
    requestedRenderer = renderer

    var glInit = mpv_opengl_init_params(
      get_proc_address: { ctx, name in
        MpvOpenGLRenderer.getProcAddress(ctx, name)
      },
      get_proc_address_ctx: nil
    )

    var created: OpaquePointer?
    let status: Int32 = withUnsafeMutablePointer(to: &glInit) { glInitPointer in
      MpvBridge.createRenderContext(
        &created,
        mpv: mpv,
        glInit: glInitPointer,
        renderer: renderer
      )
    }
    guard status == 0, let created = created else {
      if status == MpvBridge.rendererSelectionUnavailableCode {
        return .rendererSelectionUnavailable
      }
      return .failed(status: status, message: MpvBridge.errorString(status))
    }
    renderContext = created
    activeRenderer = renderer ?? "auto"

    // Determine the draw surface depth for dithering.
    var redBits: GLint = 0
    glGetIntegerv(GLenum(GL_RED_BITS), &redBits)
    depthBits = redBits > 0 ? Int32(min(redBits, 16)) : 8

    installUpdateCallback(created)
    return .ok
  }

  private func installUpdateCallback(_ context: OpaquePointer) {
    let userdata = Unmanaged.passUnretained(self).toOpaque()
    _ = media_kit_video_flag_raise(&callbackActive)
    mpv_render_context_set_update_callback(
      context,
      { ctx in
        guard let ctx = ctx else { return }
        let renderer = Unmanaged<MpvOpenGLRenderer>.fromOpaque(ctx).takeUnretainedValue()
        renderer.handleUpdate()
      },
      userdata
    )
    // Mark dirty once: mpv may have produced frames before the callback was
    // installed (paused first frame, resize redraw).
    DispatchQueue.main.async { [weak self] in
      self?.scheduleOnUpdateFromMain()
    }
  }

  /// Called on mpv's callback thread. Must not block, lock, or render.
  ///
  /// mpv invokes the callback from `draw_frame()` on its vo thread while the
  /// layer's main-thread draw may be holding `lock` inside
  /// `mpv_render_context_render()`, which blocks until the vo thread
  /// acknowledges the frame. Taking `lock` here deadlocks the main thread and
  /// freezes the app. Only an atomic flag is touched before hopping to main.
  private func handleUpdate() {
    // `callbackActive` is raised once at install time and stays 1 until
    // teardown; it must be read here, not raised (raising a 1 flag CAS-fails
    // and would swallow every update callback).
    if media_kit_video_flag_load(&callbackActive) == 0 {
      return
    }
    if media_kit_video_flag_raise(&updatePending) == 0 {
      return
    }
    DispatchQueue.main.async { [weak self] in
      self?.scheduleOnUpdateFromMain()
    }
  }

  /// Runs on the main queue: clears the pending flag and notifies the session
  /// through `onUpdate` unless the renderer was torn down.
  private func scheduleOnUpdateFromMain() {
    lock.lock()
    let cleared = media_kit_video_flag_clear(&updatePending) != 0
    let active: Bool = cleared && destroyed == false
    lock.unlock()
    if active { onUpdate?() }
  }

  /// Renders the current frame into `fbo` (the layer's draw framebuffer).
  ///
  /// Returns the mpv render status (0 on success). The OpenGL context must be
  /// current in the calling thread.
  func render(fbo: GLuint, width: Int, height: Int, flipY: Bool, depth: Int32) -> Int32 {
    // Blocking briefly on the renderer lock is safe: all renders and context
    // teardown are serialized on the layer's single `renderQueue`, and
    // `scheduleOnUpdateFromMain` never holds this lock across `onUpdate`.
    lock.lock()
    guard !creating else {
      lock.unlock()
      return MpvOpenGLRenderer.renderSkippedStatus
    }
    defer { lock.unlock() }
    guard let renderContext = renderContext, !destroyed else {
      return -1
    }
    var fboStruct = mpv_opengl_fbo(
      fbo: Int32(fbo),
      w: Int32(width),
      h: Int32(height),
      internal_format: 0
    )
    var flip: CInt = flipY ? 1 : 0
    var depthValue: CInt = CInt(depth)
    let status: Int32 = withUnsafeMutablePointer(to: &fboStruct) { fboPointer in
      withUnsafeMutablePointer(to: &flip) { flipPointer in
        withUnsafeMutablePointer(to: &depthValue) { depthPointer in
          var params: [mpv_render_param] = [
            mpv_render_param(
              type: MPV_RENDER_PARAM_OPENGL_FBO,
              data: UnsafeMutableRawPointer(fboPointer)
            ),
            mpv_render_param(
              type: MPV_RENDER_PARAM_FLIP_Y,
              data: UnsafeMutableRawPointer(flipPointer)
            ),
            mpv_render_param(
              type: MPV_RENDER_PARAM_DEPTH,
              data: UnsafeMutableRawPointer(depthPointer)
            ),
            mpv_render_param(),
          ]
          return mpv_render_context_render(renderContext, &params)
        }
      }
    }
    checkRenderStatus(status)
    return status
  }

  /// Consumes pending frames without drawing, for occluded / zero-sized /
  /// minimized surfaces. The context must be current.
  @discardableResult
  func skipRendering() -> Int32 {
    guard !creating, lock.try() else { return 0 }
    defer { lock.unlock() }
    guard let renderContext = renderContext, !destroyed else {
      return -1
    }
    var skip: CInt = 1
    return withUnsafeMutablePointer(to: &skip) { skipPointer in
      var params: [mpv_render_param] = [
        mpv_render_param(
          type: MPV_RENDER_PARAM_SKIP_RENDERING,
          data: UnsafeMutableRawPointer(skipPointer)
        ),
        mpv_render_param(),
      ]
      return mpv_render_context_render(renderContext, &params)
    }
  }

  /// Whether mpv has a frame available to render.
  func hasFrameAvailable() -> Bool {
    guard !creating, lock.try() else { return false }
    defer { lock.unlock() }
    guard let renderContext = renderContext, !destroyed else {
      return false
    }
    return mpv_render_context_update(renderContext) & (1 << 0) != 0
  }

  private func checkRenderStatus(_ status: Int32) {
    guard status < 0, !renderErrorReported else { return }
    renderErrorReported = true
    let error = status
    DispatchQueue.main.async { [weak self] in
      self?.onRenderError?(error)
    }
  }

  /// Frees the mpv render context. Must be called with the renderer's context
  /// current. Returns the error status string (nil on success).
  @discardableResult
  func destroy() -> String? {
    lock.lock()
    defer { lock.unlock() }
    return destroyLocked()
  }

  private func destroyLocked() -> String? {
    if destroyed {
      return nil
    }
    destroyed = true
    _ = media_kit_video_flag_clear(&callbackActive)
    if let renderContext = renderContext {
      mpv_render_context_set_update_callback(renderContext, nil, nil)
      mpv_render_context_free(renderContext)
      self.renderContext = nil
    }
    context = nil
    return nil
  }

  /// Whether the render context has been destroyed.
  var isDestroyed: Bool {
    lock.lock()
    defer { lock.unlock() }
    return destroyed
  }

  /// Returned by [render] when the renderer is busy or being created; the
  /// caller should redraw later instead of blocking the layer draw.
  static let renderSkippedStatus: Int32 = Int32.min

  /// OpenGL function loader for libmpv.
  static func getProcAddress(
    _ ctx: UnsafeMutableRawPointer?,
    _ name: UnsafePointer<Int8>?
  ) -> UnsafeMutableRawPointer? {
    _ = ctx
    guard let name = name else { return nil }
    let symbol = CFStringCreateWithCString(
      kCFAllocatorDefault,
      name,
      kCFStringEncodingASCII
    )
    guard let bundle = CFBundleGetBundleWithIdentifier(
      "com.apple.opengl" as CFString
    ) else {
      return nil
    }
    let address = CFBundleGetFunctionPointerForName(bundle, symbol)
    if address == nil {
      // Fall back to dlsym on the OpenGL framework for symbols not exported
      // through the bundle lookup.
      let handle = dlopen(
        "/System/Library/Frameworks/OpenGL.framework/OpenGL",
        RTLD_LAZY
      )
      if let handle = handle {
        return dlsym(handle, name)
      }
    }
    return address
  }
}
