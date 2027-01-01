import Foundation

#if SWIFT_PACKAGE
  import Mpv
  import MediaKitVideoMPVCompat
#endif

/// Compile-time/runtime libmpv capability report used to gate the native host.
struct MpvRenderCapabilities {
  let compiledClientApiVersion: Int64
  let runtimeClientApiVersion: Int64
  /// Whether the headers the plugin was built with declare
  /// `MPV_RENDER_PARAM_RENDERER` (client API 2.7+).
  let rendererParameterSupported: Bool
  /// Whether the loaded libmpv can actually select a renderer at runtime.
  let rendererSelectionAvailable: Bool

  static var current: MpvRenderCapabilities {
    MpvRenderCapabilities(
      compiledClientApiVersion: media_kit_video_client_api_version(),
      runtimeClientApiVersion: media_kit_video_runtime_client_api_version(),
      rendererParameterSupported: media_kit_video_renderer_parameter_supported() != 0,
      rendererSelectionAvailable: media_kit_video_renderer_selection_available() != 0
    )
  }

  /// Major version of a packed client API version.
  static func major(of version: Int64) -> Int64 { (version >> 16) & 0xffff }
  static func minor(of version: Int64) -> Int64 { version & 0xffff }
}

/// Small wrapper around the compatibility C bridge.
///
/// All mpv render calls must be made with the same CGL context current.
enum MpvBridge {
  /// Custom error code returned by the compat bridge when explicit renderer
  /// selection is impossible with the compiled headers / loaded library.
  static let rendererSelectionUnavailableCode: Int32 = -100

  /// Creates an OpenGL render context. `renderer` is "gpu-next", "gpu" or nil
  /// (libmpv default; only used when no explicit renderer is requested).
  ///
  /// Returns the mpv status code. A non-zero value means no context exists.
  static func createRenderContext(
    _ out: UnsafeMutablePointer<OpaquePointer?>,
    mpv: OpaquePointer,
    glInit: UnsafeMutablePointer<mpv_opengl_init_params>,
    renderer: String?
  ) -> Int32 {
    var context: OpaquePointer?
    let status: Int32 = {
      if let renderer = renderer, !renderer.isEmpty {
        return renderer.withCString { rendererCString in
          media_kit_video_render_context_create_opengl(
            &context, mpv, glInit, rendererCString
          )
        }
      }
      return media_kit_video_render_context_create_opengl(&context, mpv, glInit, nil)
    }()
    if status == 0, let context = context {
      out.pointee = context
    }
    return status
  }

  static func errorString(_ status: Int32) -> String {
    if status == rendererSelectionUnavailableCode {
      return "rendererSelectionUnavailable"
    }
    if let message = media_kit_video_error_string(status) {
      let text = String(cString: message)
      if !text.isEmpty && text != "unknown mpv error" {
        return "\(text)(status=\(status))"
      }
    }
    return "mpv error \(status)"
  }

  /// Reads a string property, returning nil when unavailable.
  static func getString(_ mpv: OpaquePointer, _ name: String) -> String? {
    let value = name.withCString { mpv_get_property_string(mpv, $0) }
    guard let value = value else {
      return nil
    }
    defer { mpv_free(value) }
    return String(cString: value)
  }

  /// Sets a string property. Returns true on success.
  @discardableResult
  static func setString(_ mpv: OpaquePointer, _ name: String, _ value: String) -> Bool {
    let status = name.withCString { nameCString in
      value.withCString { valueCString in
        mpv_set_property_string(mpv, nameCString, valueCString)
      }
    }
    return status >= 0
  }

  /// Sets an integer property. Returns true on success.
  @discardableResult
  static func setInt(_ mpv: OpaquePointer, _ name: String, _ value: Int64) -> Bool {
    var mutable = value
    let status = name.withCString { nameCString in
      mpv_set_property(mpv, nameCString, MPV_FORMAT_INT64, &mutable)
    }
    return status >= 0
  }

  /// Reads the video-params/gamma and primaries metadata, returning nil when
  /// unknown. Values are mpv's `video-params` strings (e.g. "pq", "bt.2020").
  static func videoColorMetadata(_ mpv: OpaquePointer) -> (gamma: String?, primaries: String?) {
    (getString(mpv, "video-params/gamma"), getString(mpv, "video-params/primaries"))
  }

  /// Reads whether the current video is HDR-capable per mpv's `video-params`.
  static func videoParamsSize(_ mpv: OpaquePointer) -> (width: Int, height: Int)? {
    guard let widthString = getString(mpv, "video-params/w"),
          let heightString = getString(mpv, "video-params/h"),
          let width = Int(widthString),
          let height = Int(heightString),
          width > 0,
          height > 0
    else {
      return nil
    }
    return (width, height)
  }
}
