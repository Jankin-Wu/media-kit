/*
 * MediaKitVideoMPVCompat.h
 *
 * Tiny C compatibility bridge between the plugin's Swift code and the libmpv
 * headers it was built against.
 *
 * The native composition host needs the render-context `renderer` parameter
 * (introduced together with libmpv client API 2.7) to explicitly request
 * `gpu-next`. Older headers and older libmpv binaries must still compile and
 * must report the feature as unavailable instead of silently succeeding.
 */

#ifndef MEDIA_KIT_VIDEO_MPV_COMPAT_H
#define MEDIA_KIT_VIDEO_MPV_COMPAT_H

#include <stdint.h>

#if defined(MEDIA_KIT_VIDEO_SPM_COMPAT)
/* Swift Package Manager: Mpv is a binary framework module. */
#include <Mpv/client.h>
#include <Mpv/render.h>
#include <Mpv/render_gl.h>
#elif defined(MEDIA_KIT_VIDEO_COMPAT_USE_MPV_FRAMEWORK)
/* CocoaPods with a libmpv framework: use the framework's own headers. */
#include <Mpv/client.h>
#include <Mpv/render.h>
#include <Mpv/render_gl.h>
#else
/* CocoaPods fallback: headers generated into Headers/mpv. */
#include <mpv/client.h>
#include <mpv/render.h>
#include <mpv/render_gl.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

/// Compile-time libmpv client API version packed as MPV_MAKE_VERSION.
int64_t media_kit_video_client_api_version(void);

/// Runtime libmpv client API version packed as MPV_MAKE_VERSION.
int64_t media_kit_video_runtime_client_api_version(void);

/// Whether the headers this plugin was compiled against declare
/// `MPV_RENDER_PARAM_RENDERER` (libmpv client API >= 2.7).
int media_kit_video_renderer_parameter_supported(void);

/// Whether the currently loaded libmpv can actually select a renderer.
///
/// This requires BOTH a compile-time header with `MPV_RENDER_PARAM_RENDERER`
/// and a loaded libmpv whose client API is new enough. When this returns 0,
/// callers must treat explicit renderer selection as unavailable.
int media_kit_video_renderer_selection_available(void);

/// Custom error code returned when explicit renderer selection is not
/// available (kept distinct from libmpv error codes, which are <= -1).
#define MEDIA_KIT_VIDEO_ERROR_RENDERER_SELECTION_UNAVAILABLE (-100)

/// Creates an OpenGL `mpv_render_context` and optionally selects a renderer.
///
/// `renderer` may be NULL (use libmpv default), "gpu-next" or "gpu". When a
/// non-null renderer is requested but the build or runtime does not support
/// renderer selection, this returns
/// MEDIA_KIT_VIDEO_ERROR_RENDERER_SELECTION_UNAVAILABLE without creating a
/// context (it never falls back silently).
///
/// On macOS CocoaPods builds, include the bundled `Mpv` framework headers
/// (`MEDIA_KIT_VIDEO_COMPAT_USE_MPV_FRAMEWORK`) so the compile-time client API
/// matches the libmpv version that is actually linked.
///
/// Advanced control is never enabled here (the first version cannot honour its
/// threading contract).
int media_kit_video_render_context_create_opengl(
  mpv_render_context **res,
  mpv_handle *mpv,
  mpv_opengl_init_params *gl_init,
  const char *renderer
);

/// Returns the renderer name for a non-empty renderer string, otherwise NULL.
const char *media_kit_video_renderer_name(const char *renderer);

/// Returns a stable string for an mpv error code (never NULL).
const char *media_kit_video_error_string(int status);

/// Lock-free flag helpers for the update-callback thread, which must never
/// block on a mutex (see MpvOpenGLRenderer.handleUpdate). `flag` must be a
/// 32-bit atomic storage initialised to 0.
///
/// Sets *flag to 1 and returns non-zero if it was previously 0; returns 0 if
/// it was already 1.
int media_kit_video_flag_raise(void *flag);
/// Clears *flag to 0 and returns non-zero if it was previously 1; returns 0
/// if it was already 0.
int media_kit_video_flag_clear(void *flag);
/// Atomically reads *flag without changing it.
int media_kit_video_flag_load(void *flag);

#ifdef __cplusplus
}
#endif

#endif /* MEDIA_KIT_VIDEO_MPV_COMPAT_H */
