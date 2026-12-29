/*
 * MediaKitVideoMPVCompat.c
 *
 * See MediaKitVideoMPVCompat.h.
 */

#include "MediaKitVideoMPVCompat.h"

#include <stdatomic.h>
#include <string.h>

#ifndef MPV_MAKE_VERSION
#define MPV_MAKE_VERSION(major, minor) (((major) << 16) | (minor))
#endif

/*
 * Client API 2.7 ships the renderer parameter. MPV_RENDER_PARAM_RENDERER is an
 * enum constant (not a macro), so it cannot be tested with #ifdef. Gate on the
 * client API version macro instead: older headers (< 2.7) exclude the code that
 * names the enum constant entirely, new headers compile it by name (the value
 * is never hardcoded).
 */
#define MEDIA_KIT_VIDEO_MIN_CLIENT_API_MAJOR 2
#define MEDIA_KIT_VIDEO_MIN_CLIENT_API_MINOR 7
#define MEDIA_KIT_VIDEO_MIN_CLIENT_API \
  MPV_MAKE_VERSION(MEDIA_KIT_VIDEO_MIN_CLIENT_API_MAJOR, \
                   MEDIA_KIT_VIDEO_MIN_CLIENT_API_MINOR)

#if MPV_CLIENT_API_VERSION >= MEDIA_KIT_VIDEO_MIN_CLIENT_API
#define MEDIA_KIT_VIDEO_HAS_RENDERER_PARAM 1
#else
#define MEDIA_KIT_VIDEO_HAS_RENDERER_PARAM 0
#endif

int media_kit_video_flag_raise(void *flag) {
  int expected = 0;
  return atomic_compare_exchange_strong((_Atomic int *)flag, &expected, 1);
}

int media_kit_video_flag_clear(void *flag) {
  int expected = 1;
  return atomic_compare_exchange_strong((_Atomic int *)flag, &expected, 0);
}

int media_kit_video_flag_load(void *flag) {
  return atomic_load((_Atomic int *)flag);
}

int64_t media_kit_video_client_api_version(void) {
  return (int64_t)MPV_CLIENT_API_VERSION;
}

int64_t media_kit_video_runtime_client_api_version(void) {
  const unsigned long version = mpv_client_api_version();
  return (int64_t)version;
}

int media_kit_video_renderer_parameter_supported(void) {
  return MEDIA_KIT_VIDEO_HAS_RENDERER_PARAM;
}

static int media_kit_video_api_version_compatible(uint64_t version) {
  const uint64_t major = (version >> 16) & 0xffff;
  const uint64_t minor = version & 0xffff;
  return major == MEDIA_KIT_VIDEO_MIN_CLIENT_API_MAJOR &&
         minor >= MEDIA_KIT_VIDEO_MIN_CLIENT_API_MINOR;
}

int media_kit_video_renderer_selection_available(void) {
  if (!media_kit_video_renderer_parameter_supported()) {
    return 0;
  }
  return media_kit_video_api_version_compatible(
    (uint64_t)mpv_client_api_version());
}

const char *media_kit_video_renderer_name(const char *renderer) {
  if (renderer == NULL || renderer[0] == '\0') {
    return NULL;
  }
  return renderer;
}

const char *media_kit_video_error_string(int status) {
  const char *message = mpv_error_string(status);
  return message != NULL ? message : "unknown mpv error";
}

int media_kit_video_render_context_create_opengl(
  mpv_render_context **res,
  mpv_handle *mpv,
  mpv_opengl_init_params *gl_init,
  const char *renderer
) {
  if (res == NULL || mpv == NULL || gl_init == NULL) {
    return MPV_ERROR_INVALID_PARAMETER;
  }
  *res = NULL;

  const char *api_type = MPV_RENDER_API_TYPE_OPENGL;

  if (renderer != NULL && renderer[0] != '\0') {
#if MEDIA_KIT_VIDEO_HAS_RENDERER_PARAM
    if (!media_kit_video_renderer_selection_available()) {
      return MEDIA_KIT_VIDEO_ERROR_RENDERER_SELECTION_UNAVAILABLE;
    }
    mpv_render_param params[4];
    memset(params, 0, sizeof(params));
    params[0].type = MPV_RENDER_PARAM_API_TYPE;
    params[0].data = (void *)api_type;
    params[1].type = MPV_RENDER_PARAM_RENDERER;
    params[1].data = (void *)renderer;
    params[2].type = MPV_RENDER_PARAM_OPENGL_INIT_PARAMS;
    params[2].data = (void *)gl_init;
    params[3].type = MPV_RENDER_PARAM_INVALID;
    params[3].data = NULL;
    return mpv_render_context_create(res, mpv, params);
#else
    /*
     * Headers do not declare MPV_RENDER_PARAM_RENDERER. Never silently
     * create a context with the default renderer when one was requested.
     */
    return MEDIA_KIT_VIDEO_ERROR_RENDERER_SELECTION_UNAVAILABLE;
#endif
  }

  mpv_render_param params[3];
  memset(params, 0, sizeof(params));
  params[0].type = MPV_RENDER_PARAM_API_TYPE;
  params[0].data = (void *)api_type;
  params[1].type = MPV_RENDER_PARAM_OPENGL_INIT_PARAMS;
  params[1].data = (void *)gl_init;
  params[2].type = MPV_RENDER_PARAM_INVALID;
  params[2].data = NULL;
  return mpv_render_context_create(res, mpv, params);
}
