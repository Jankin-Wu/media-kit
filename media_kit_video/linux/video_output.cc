// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.
//
// Linux EGL render fix for Flutter 3.38+:
// On Flutter 3.38+ (including 3.50.x), Flutter's EGL context lives exclusively
// on the raster thread, so eglGetCurrentDisplay()/eglGetCurrentContext() return
// EGL_NO_DISPLAY/EGL_NO_CONTEXT when VideoOutputManager.Create runs on the GTK
// platform thread. Fall back to obtaining the shared native EGLDisplay from
// GDK (Wayland or X11), initialize an isolated GLES 3/2 EGLContext, and unbind
// it from the platform thread so Flutter's raster thread can render via
// EGLImage with full VAAPI/GPU hardware acceleration.

#include "include/media_kit_video/video_output.h"
#include "include/media_kit_video/texture_gl.h"
#include "include/media_kit_video/texture_sw.h"
#include "video_output_internal.h"

#include <cstring>
#include <epoxy/egl.h>
#include <epoxy/glx.h>
#include <gdk/gdkwayland.h>
#include <gdk/gdkx.h>

#ifndef EGL_PLATFORM_WAYLAND_EXT
#define EGL_PLATFORM_WAYLAND_EXT 0x31D8
#endif
#ifndef EGL_PLATFORM_X11_EXT
#define EGL_PLATFORM_X11_EXT 0x31D5
#endif

struct _VideoOutput {
  GObject parent_instance;
  TextureGL* texture_gl;
  EGLDisplay egl_display; /* EGL display for mpv rendering (shared with flutter). */
  EGLContext egl_context; /* Isolated EGL context (non-shared). */
  EGLSurface egl_surface; /* Optional pbuffer surface when surfaceless is unavailable. */
  guint8* pixel_buffer;
  TextureSW* texture_sw;
  GMutex mutex; /* Protects render_context and EGL/SW state across threads. */
  mpv_handle* handle;
  mpv_render_context* render_context;
  gint64 width;
  gint64 height;
  VideoOutputConfiguration configuration;
  TextureUpdateCallback texture_update_callback;
  gpointer texture_update_callback_context;
  FlTextureRegistrar* texture_registrar;
  gint destroyed; /* Accessed atomically via g_atomic_int_*. */
};

G_DEFINE_TYPE(VideoOutput, video_output, G_TYPE_OBJECT)

void video_output_lock(VideoOutput* self) {
  g_mutex_lock(&self->mutex);
}

void video_output_unlock(VideoOutput* self) {
  g_mutex_unlock(&self->mutex);
}

gboolean video_output_is_destroyed(VideoOutput* self) {
  return g_atomic_int_get(&self->destroyed) != 0;
}

static void restore_or_unbind_egl_context(EGLDisplay mpv_display,
                                          EGLDisplay prev_display,
                                          EGLSurface prev_draw,
                                          EGLSurface prev_read,
                                          EGLContext prev_context) {
  if (prev_display != EGL_NO_DISPLAY && prev_context != EGL_NO_CONTEXT) {
    eglMakeCurrent(prev_display, prev_draw, prev_read, prev_context);
  } else if (mpv_display != EGL_NO_DISPLAY) {
    eglMakeCurrent(mpv_display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
  }
}

static EGLDisplay get_gdk_egl_display() {
  GdkDisplay* display = gdk_display_get_default();
  EGLDisplay egl_display = EGL_NO_DISPLAY;

  if (display != NULL) {
    if (GDK_IS_WAYLAND_DISPLAY(display)) {
      struct wl_display* wl_display =
          gdk_wayland_display_get_wl_display(display);
      if (wl_display != NULL) {
        if (epoxy_has_egl_extension(EGL_NO_DISPLAY,
                                    "EGL_EXT_platform_wayland") ||
            epoxy_has_egl_extension(EGL_NO_DISPLAY,
                                    "EGL_KHR_platform_wayland")) {
          egl_display = eglGetPlatformDisplayEXT(EGL_PLATFORM_WAYLAND_EXT,
                                                 wl_display, NULL);
        }
        if (egl_display == EGL_NO_DISPLAY) {
          egl_display = eglGetDisplay((EGLNativeDisplayType)wl_display);
        }
      }
    } else if (GDK_IS_X11_DISPLAY(display)) {
      Display* xdisplay = gdk_x11_display_get_xdisplay(display);
      if (xdisplay != NULL) {
        if (epoxy_has_egl_extension(EGL_NO_DISPLAY, "EGL_EXT_platform_x11") ||
            epoxy_has_egl_extension(EGL_NO_DISPLAY, "EGL_KHR_platform_x11")) {
          egl_display =
              eglGetPlatformDisplayEXT(EGL_PLATFORM_X11_EXT, xdisplay, NULL);
        }
        if (egl_display == EGL_NO_DISPLAY) {
          egl_display = eglGetDisplay((EGLNativeDisplayType)xdisplay);
        }
      }
    }
  }

  if (egl_display == EGL_NO_DISPLAY) {
    egl_display = eglGetDisplay(EGL_DEFAULT_DISPLAY);
  }
  return egl_display;
}

// Desktop OpenGL config for the isolated mpv context. libmpv's gpu-next
// renderer (libplacebo) does not support OpenGL ES 3.0 contexts: every frame
// fails to render and the FBO keeps libplacebo's magenta error output. Prefer
// a desktop OpenGL core profile context and fall back to GLES only when the
// platform cannot provide one.
static EGLConfig choose_gl_egl_config(EGLDisplay egl_display,
                                      gboolean require_pbuffer) {
  EGLConfig config = NULL;
  EGLint num_configs = 0;

  if (require_pbuffer) {
    const EGLint pbuffer_attribs[] = {
        EGL_SURFACE_TYPE, EGL_PBUFFER_BIT,
        EGL_RENDERABLE_TYPE, EGL_OPENGL_BIT,
        EGL_RED_SIZE, 8,
        EGL_GREEN_SIZE, 8,
        EGL_BLUE_SIZE, 8,
        EGL_ALPHA_SIZE, 8,
        EGL_NONE,
    };
    if (eglChooseConfig(egl_display, pbuffer_attribs, &config, 1,
                        &num_configs) &&
        num_configs > 0) {
      return config;
    }
  }

  const EGLint config_attribs[] = {
      EGL_RENDERABLE_TYPE, EGL_OPENGL_BIT,
      EGL_RED_SIZE, 8,
      EGL_GREEN_SIZE, 8,
      EGL_BLUE_SIZE, 8,
      EGL_ALPHA_SIZE, 8,
      EGL_NONE,
  };
  if (eglChooseConfig(egl_display, config_attribs, &config, 1, &num_configs) &&
      num_configs > 0) {
    return config;
  }

  const EGLint minimal_attribs[] = {
      EGL_RENDERABLE_TYPE, EGL_OPENGL_BIT,
      EGL_NONE,
  };
  if (eglChooseConfig(egl_display, minimal_attribs, &config, 1, &num_configs) &&
      num_configs > 0) {
    return config;
  }

  return NULL;
}

static EGLContext create_isolated_gl_context(EGLDisplay egl_display,
                                             EGLConfig config) {
  // Request a desktop OpenGL core profile context (3.3 is the minimum for
  // libmpv's gpu-next; try 4.0 first where available).
  eglBindAPI(EGL_OPENGL_API);
  const EGLint gl4_attribs[] = {
      EGL_CONTEXT_MAJOR_VERSION, 4,
      EGL_CONTEXT_MINOR_VERSION, 0,
      EGL_CONTEXT_OPENGL_PROFILE_MASK, EGL_CONTEXT_OPENGL_CORE_PROFILE_BIT,
      EGL_NONE,
  };
  EGLContext context =
      eglCreateContext(egl_display, config, EGL_NO_CONTEXT, gl4_attribs);
  if (context != EGL_NO_CONTEXT) {
    return context;
  }
  const EGLint gl3_attribs[] = {
      EGL_CONTEXT_MAJOR_VERSION, 3,
      EGL_CONTEXT_MINOR_VERSION, 3,
      EGL_CONTEXT_OPENGL_PROFILE_MASK, EGL_CONTEXT_OPENGL_CORE_PROFILE_BIT,
      EGL_NONE,
  };
  return eglCreateContext(egl_display, config, EGL_NO_CONTEXT, gl3_attribs);
}

static EGLConfig choose_es_egl_config(EGLDisplay egl_display,
                                      gboolean require_pbuffer) {
  EGLConfig config = NULL;
  EGLint num_configs = 0;

  if (require_pbuffer) {
    const EGLint pbuffer_attribs[] = {
        EGL_SURFACE_TYPE, EGL_PBUFFER_BIT,
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
        EGL_RED_SIZE, 8,
        EGL_GREEN_SIZE, 8,
        EGL_BLUE_SIZE, 8,
        EGL_ALPHA_SIZE, 8,
        EGL_NONE,
    };
    if (eglChooseConfig(egl_display, pbuffer_attribs, &config, 1,
                        &num_configs) &&
        num_configs > 0) {
      return config;
    }
  }

  const EGLint config_attribs[] = {
      EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
      EGL_RED_SIZE, 8,
      EGL_GREEN_SIZE, 8,
      EGL_BLUE_SIZE, 8,
      EGL_ALPHA_SIZE, 8,
      EGL_NONE,
  };
  if (eglChooseConfig(egl_display, config_attribs, &config, 1, &num_configs) &&
      num_configs > 0) {
    return config;
  }

  const EGLint minimal_attribs[] = {
      EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
      EGL_NONE,
  };
  if (eglChooseConfig(egl_display, minimal_attribs, &config, 1, &num_configs) &&
      num_configs > 0) {
    return config;
  }

  return NULL;
}

static EGLContext create_isolated_es_context(EGLDisplay egl_display,
                                             EGLConfig config) {
  // Prefer OpenGL ES 3.0 so VAAPI zero-copy import can use RG/R16 textures
  // (e.g. NV12 / 10-bit P010), falling back to OpenGL ES 2.0 if unavailable.
  const EGLint es3_attribs[] = {
      EGL_CONTEXT_CLIENT_VERSION, 3,
      EGL_NONE,
  };
  EGLContext context =
      eglCreateContext(egl_display, config, EGL_NO_CONTEXT, es3_attribs);
  if (context != EGL_NO_CONTEXT) {
    return context;
  }

  const EGLint es2_attribs[] = {
      EGL_CONTEXT_CLIENT_VERSION, 2,
      EGL_NONE,
  };
  return eglCreateContext(egl_display, config, EGL_NO_CONTEXT, es2_attribs);
}

static void video_output_dispose(GObject* object) {
  VideoOutput* self = VIDEO_OUTPUT(object);
  g_atomic_int_set(&self->destroyed, 1);

  // Stop further update notifications from mpv and unregister the texture
  // before acquiring self->mutex so we cannot invert lock order with Flutter's
  // texture registrar on the raster thread.
  if (self->render_context) {
    mpv_render_context_set_update_callback(self->render_context, NULL, NULL);
  }

  if (self->texture_gl) {
    fl_texture_registrar_unregister_texture(self->texture_registrar,
                                            FL_TEXTURE(self->texture_gl));
  }
  if (self->texture_sw) {
    fl_texture_registrar_unregister_texture(self->texture_registrar,
                                            FL_TEXTURE(self->texture_sw));
  }

  // Wait for any in-flight raster populate / SW render call to finish before
  // destroying mpv's render context and EGL resources.
  g_mutex_lock(&self->mutex);

  // H/W
  if (self->texture_gl) {
    EGLDisplay current_display = eglGetCurrentDisplay();
    EGLContext flutter_context = eglGetCurrentContext();
    EGLSurface flutter_draw_surface = eglGetCurrentSurface(EGL_DRAW);
    EGLSurface flutter_read_surface = eglGetCurrentSurface(EGL_READ);

    if (self->egl_context != EGL_NO_CONTEXT &&
        self->egl_display != EGL_NO_DISPLAY) {
      gboolean made_current =
          eglMakeCurrent(self->egl_display, self->egl_surface,
                         self->egl_surface, self->egl_context);
      if (made_current) {
        texture_gl_release_mpv_resources(self->texture_gl);
      }
      if (self->render_context != NULL) {
        mpv_render_context_free(self->render_context);
        self->render_context = NULL;
      }
      if (made_current) {
        restore_or_unbind_egl_context(self->egl_display, current_display,
                                      flutter_draw_surface,
                                      flutter_read_surface, flutter_context);
      }
      eglDestroyContext(self->egl_display, self->egl_context);
      self->egl_context = EGL_NO_CONTEXT;
    } else if (self->render_context != NULL) {
      mpv_render_context_free(self->render_context);
      self->render_context = NULL;
    }

    if (self->egl_surface != EGL_NO_SURFACE &&
        self->egl_display != EGL_NO_DISPLAY) {
      eglDestroySurface(self->egl_display, self->egl_surface);
      self->egl_surface = EGL_NO_SURFACE;
    }

    g_object_unref(self->texture_gl);
    self->texture_gl = NULL;
  }

  // S/W
  if (self->texture_sw) {
    g_free(self->pixel_buffer);
    self->pixel_buffer = NULL;
    g_object_unref(self->texture_sw);
    self->texture_sw = NULL;
    if (self->render_context != NULL) {
      mpv_render_context_free(self->render_context);
      self->render_context = NULL;
    }
  }

  g_mutex_unlock(&self->mutex);
  g_mutex_clear(&self->mutex);
  G_OBJECT_CLASS(video_output_parent_class)->dispose(object);
}

static void video_output_class_init(VideoOutputClass* klass) {
  G_OBJECT_CLASS(klass)->dispose = video_output_dispose;
}

static void video_output_init(VideoOutput* self) {
  self->texture_gl = NULL;
  self->egl_display = EGL_NO_DISPLAY;
  self->egl_context = EGL_NO_CONTEXT;
  self->egl_surface = EGL_NO_SURFACE;
  self->texture_sw = NULL;
  self->pixel_buffer = NULL;
  self->handle = NULL;
  self->render_context = NULL;
  self->width = 0;
  self->height = 0;
  self->configuration = VideoOutputConfiguration{};
  self->texture_update_callback = NULL;
  self->texture_update_callback_context = NULL;
  self->texture_registrar = NULL;
  self->destroyed = 0;
  g_mutex_init(&self->mutex);
}

VideoOutput* video_output_new(FlTextureRegistrar* texture_registrar,
                              FlView* view,
                              gint64 handle,
                              VideoOutputConfiguration configuration) {
  (void)view;
  VideoOutput* self = VIDEO_OUTPUT(g_object_new(video_output_get_type(), NULL));
  self->texture_registrar = texture_registrar;
  self->handle = (mpv_handle*)handle;
  self->width = configuration.width;
  self->height = configuration.height;
  self->configuration = configuration;
#ifndef MPV_RENDER_API_TYPE_SW
  // MPV_RENDER_API_TYPE_SW must be available for S/W rendering.
  if (!self->configuration.enable_hardware_acceleration) {
    g_printerr("media_kit: VideoOutput: S/W rendering is not supported.\n");
  }
  self->configuration.enable_hardware_acceleration = TRUE;
#endif
  mpv_set_option_string(self->handle, "video-sync", "audio");
  // Causes frame drops with `pulse` audio output. (SlotSun/dart_simple_live#42)
  // mpv_set_option_string(self->handle, "video-timing-offset", "0");
  gboolean hardware_acceleration_supported = FALSE;
  if (self->configuration.enable_hardware_acceleration) {
    EGLDisplay flutter_display = eglGetCurrentDisplay();
    EGLContext flutter_context = eglGetCurrentContext();
    EGLSurface flutter_draw_surface = eglGetCurrentSurface(EGL_DRAW);
    EGLSurface flutter_read_surface = eglGetCurrentSurface(EGL_READ);

    EGLConfig config = NULL;
    gboolean use_desktop_gl = FALSE;
    gboolean has_current_flutter_context =
        flutter_display != EGL_NO_DISPLAY && flutter_context != EGL_NO_CONTEXT;

    if (has_current_flutter_context) {
      self->egl_display = flutter_display;
      eglBindAPI(EGL_OPENGL_ES_API);

      EGLint config_id = 0;
      if (eglQueryContext(self->egl_display, flutter_context, EGL_CONFIG_ID,
                          &config_id)) {
        EGLint num_configs = 0;
        EGLint config_attribs[] = {EGL_CONFIG_ID, config_id, EGL_NONE};
        if (eglChooseConfig(self->egl_display, config_attribs, &config, 1,
                            &num_configs) &&
            num_configs > 0) {
          g_print("media_kit: VideoOutput: Using Flutter's EGL config (%d).\n",
                  config_id);
        } else {
          config = NULL;
        }
      }
      if (config == NULL) {
        config = choose_es_egl_config(self->egl_display, FALSE);
      }
    } else {
      self->egl_display = get_gdk_egl_display();
      if (self->egl_display != EGL_NO_DISPLAY) {
        EGLint major = 0;
        EGLint minor = 0;
        if (eglInitialize(self->egl_display, &major, &minor)) {
          gboolean has_surfaceless = epoxy_has_egl_extension(
              self->egl_display, "EGL_KHR_surfaceless_context");
          // Prefer hardware rendering. Try desktop OpenGL core first: libmpv's
          // gpu-next (libplacebo) cannot render into the GLES 3.0 contexts
          // some drivers provide (e.g. Mesa virgl). If desktop GL is absent or
          // its context cannot be created, fall back to GLES hardware
          // rendering; S/W rendering remains the last resort.
          EGLConfig gl_config =
              choose_gl_egl_config(self->egl_display, !has_surfaceless);
          if (gl_config != NULL) {
            self->egl_context =
                create_isolated_gl_context(self->egl_display, gl_config);
            if (self->egl_context != EGL_NO_CONTEXT) {
              config = gl_config;
              use_desktop_gl = TRUE;
            }
          }
          if (self->egl_context == EGL_NO_CONTEXT) {
            eglBindAPI(EGL_OPENGL_ES_API);
            EGLConfig es_config =
                choose_es_egl_config(self->egl_display, !has_surfaceless);
            if (es_config != NULL) {
              self->egl_context =
                  create_isolated_es_context(self->egl_display, es_config);
              if (self->egl_context != EGL_NO_CONTEXT) {
                config = es_config;
                use_desktop_gl = FALSE;
              }
            }
          }
          if (config != NULL && !has_surfaceless) {
            const EGLint pbuffer_attribs[] = {
                EGL_WIDTH, 1,
                EGL_HEIGHT, 1,
                EGL_NONE,
            };
            self->egl_surface = eglCreatePbufferSurface(
                self->egl_display, config, pbuffer_attribs);
          }
          g_print(
              "media_kit: VideoOutput: Obtained GDK EGL display %d.%d "
              "(surfaceless=%s).\n",
              major, minor, has_surfaceless ? "yes" : "no");
        } else {
          g_printerr(
              "media_kit: VideoOutput: Failed to initialize GDK EGL display. "
              "Error: 0x%x\n",
              eglGetError());
          self->egl_display = EGL_NO_DISPLAY;
        }
      } else {
        g_printerr(
            "media_kit: VideoOutput: Failed to obtain GDK EGL display.\n");
      }
    }

    if (self->egl_display != EGL_NO_DISPLAY && config != NULL) {
      if (self->egl_context == EGL_NO_CONTEXT) {
        self->egl_context =
            use_desktop_gl
                ? create_isolated_gl_context(self->egl_display, config)
                : create_isolated_es_context(self->egl_display, config);
      }

      if (self->egl_context != EGL_NO_CONTEXT) {
        gboolean made_current =
            eglMakeCurrent(self->egl_display, self->egl_surface,
                           self->egl_surface, self->egl_context);
        if (!made_current && self->egl_surface == EGL_NO_SURFACE) {
          // Driver rejected surfaceless context; retry with a 1x1 pbuffer.
          const EGLint pbuffer_attribs[] = {
              EGL_WIDTH, 1,
              EGL_HEIGHT, 1,
              EGL_NONE,
          };
          self->egl_surface = eglCreatePbufferSurface(self->egl_display, config,
                                                      pbuffer_attribs);
          if (self->egl_surface != EGL_NO_SURFACE) {
            made_current = eglMakeCurrent(self->egl_display, self->egl_surface,
                                          self->egl_surface, self->egl_context);
          }
        }

        if (made_current) {
          self->texture_gl = texture_gl_new(self);

          if (fl_texture_registrar_register_texture(
                  texture_registrar, FL_TEXTURE(self->texture_gl))) {
            mpv_opengl_init_params gl_init_params{
                [](auto, auto name) {
                  return (void*)eglGetProcAddress(name);
                },
                NULL,
            };

            mpv_render_param params[] = {
                {MPV_RENDER_PARAM_API_TYPE, (void*)MPV_RENDER_API_TYPE_OPENGL},
                {MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, (void*)&gl_init_params},
                {MPV_RENDER_PARAM_INVALID, (void*)0},
                {MPV_RENDER_PARAM_INVALID, (void*)0},
            };

            // VAAPI acceleration requires passing X11/Wayland display
            GdkDisplay* display = gdk_display_get_default();
            if (display != NULL && GDK_IS_WAYLAND_DISPLAY(display)) {
              params[2].type = MPV_RENDER_PARAM_WL_DISPLAY;
              params[2].data = gdk_wayland_display_get_wl_display(display);
            } else if (display != NULL && GDK_IS_X11_DISPLAY(display)) {
              params[2].type = MPV_RENDER_PARAM_X11_DISPLAY;
              params[2].data = gdk_x11_display_get_xdisplay(display);
            }

            if (mpv_render_context_create(&self->render_context, self->handle,
                                          params) == 0) {
              mpv_render_context_set_update_callback(
                  self->render_context,
                  [](void* data) {
                    VideoOutput* self = (VideoOutput*)data;
                    if (video_output_is_destroyed(self)) {
                      return;
                    }
                    fl_texture_registrar_mark_texture_frame_available(
                        self->texture_registrar, FL_TEXTURE(self->texture_gl));
                  },
                  self);
              hardware_acceleration_supported = TRUE;
              g_print(
                  "media_kit: VideoOutput: H/W rendering with isolated %s EGL "
                  "context.\n",
                  use_desktop_gl ? "OpenGL" : "GLES");
            } else {
              g_printerr(
                  "media_kit: VideoOutput: Failed to create "
                  "mpv_render_context.\n");
              fl_texture_registrar_unregister_texture(
                  texture_registrar, FL_TEXTURE(self->texture_gl));
            }
          } else {
            g_printerr(
                "media_kit: VideoOutput: Failed to register texture.\n");
          }

          restore_or_unbind_egl_context(
              self->egl_display, flutter_display, flutter_draw_surface,
              flutter_read_surface, flutter_context);
        } else {
          g_printerr(
              "media_kit: VideoOutput: Failed to make isolated EGL context "
              "current. Error: 0x%x\n",
              eglGetError());
        }
      } else {
        g_printerr(
            "media_kit: VideoOutput: Failed to create isolated EGL context. "
            "Error: 0x%x\n",
            eglGetError());
      }
    } else {
      g_printerr(
          "media_kit: VideoOutput: Could not obtain EGL display or config.\n");
    }

    if (!hardware_acceleration_supported) {
      if (self->texture_gl != NULL) {
        g_object_unref(self->texture_gl);
        self->texture_gl = NULL;
      }
      if (self->egl_context != EGL_NO_CONTEXT &&
          self->egl_display != EGL_NO_DISPLAY) {
        eglDestroyContext(self->egl_display, self->egl_context);
        self->egl_context = EGL_NO_CONTEXT;
      }
      if (self->egl_surface != EGL_NO_SURFACE &&
          self->egl_display != EGL_NO_DISPLAY) {
        eglDestroySurface(self->egl_display, self->egl_surface);
        self->egl_surface = EGL_NO_SURFACE;
      }
      self->egl_display = EGL_NO_DISPLAY;
    }
  }
#ifdef MPV_RENDER_API_TYPE_SW
  if (!hardware_acceleration_supported) {
    g_printerr("media_kit: VideoOutput: S/W rendering.\n");
    // H/W rendering failed. Fallback to S/W rendering.
    self->pixel_buffer = g_new0(guint8, SW_RENDERING_PIXEL_BUFFER_SIZE);
    self->texture_gl = NULL;
    self->texture_sw = texture_sw_new(self);
    if (fl_texture_registrar_register_texture(texture_registrar,
                                              FL_TEXTURE(self->texture_sw))) {
      mpv_render_param params[] = {
          {MPV_RENDER_PARAM_API_TYPE, (void*)MPV_RENDER_API_TYPE_SW},
          {MPV_RENDER_PARAM_INVALID, (void*)0},
      };
      if (mpv_render_context_create(&self->render_context, self->handle,
                                    params) == 0) {
        mpv_render_context_set_update_callback(
            self->render_context,
            [](void* data) {
              gdk_threads_add_idle(
                  [](gpointer data) -> gboolean {
                    VideoOutput* self = (VideoOutput*)data;
                    if (video_output_is_destroyed(self)) {
                      return FALSE;
                    }
                    g_mutex_lock(&self->mutex);
                    if (video_output_is_destroyed(self) ||
                        self->render_context == NULL) {
                      g_mutex_unlock(&self->mutex);
                      return FALSE;
                    }
                    gint64 width = video_output_get_width(self);
                    gint64 height = video_output_get_height(self);
                    if (width > 0 && height > 0) {
                      gint32 size[]{(gint32)width, (gint32)height};
                      gint32 pitch = 4 * (gint32)width;
                      mpv_render_param params[]{
                          {MPV_RENDER_PARAM_SW_SIZE, size},
                          {MPV_RENDER_PARAM_SW_FORMAT, (void*)"rgb0"},
                          {MPV_RENDER_PARAM_SW_STRIDE, &pitch},
                          {MPV_RENDER_PARAM_SW_POINTER, self->pixel_buffer},
                          {MPV_RENDER_PARAM_INVALID, (void*)0},
                      };
                      mpv_render_context_render(self->render_context, params);
                      fl_texture_registrar_mark_texture_frame_available(
                          self->texture_registrar,
                          FL_TEXTURE(self->texture_sw));
                    }
                    g_mutex_unlock(&self->mutex);
                    return FALSE;
                  },
                  data);
            },
            self);
      }
    }
  }
#endif
  return self;
}

void video_output_set_texture_update_callback(
    VideoOutput* self,
    TextureUpdateCallback texture_update_callback,
    gpointer texture_update_callback_context) {
  self->texture_update_callback = texture_update_callback;
  self->texture_update_callback_context = texture_update_callback_context;
  // Notify initial dimensions as (1, 1) if |width| & |height| are 0 i.e.
  // texture & video frame size is based on playing file's resolution. This
  // will make sure that `Texture` widget on Flutter's widget tree is actually
  // mounted & |fl_texture_registrar_mark_texture_frame_available| actually
  // invokes the |TextureGL| or |TextureSW| callbacks. Otherwise it will be a
  // never ending deadlock where no video frames are ever rendered.
  gint64 texture_id = video_output_get_texture_id(self);
  if (self->width == 0 || self->height == 0) {
    self->texture_update_callback(texture_id, 1, 1,
                                  self->texture_update_callback_context);
  } else {
    self->texture_update_callback(texture_id, self->width, self->height,
                                  self->texture_update_callback_context);
  }
}

void video_output_set_size(VideoOutput* self, gint64 width, gint64 height) {
  // H/W
  if (self->texture_gl) {
    self->width = width;
    self->height = height;
  }
  // S/W
  if (self->texture_sw) {
    self->width = CLAMP(width, 0, SW_RENDERING_MAX_WIDTH);
    self->height = CLAMP(height, 0, SW_RENDERING_MAX_HEIGHT);
  }
}

mpv_render_context* video_output_get_render_context(VideoOutput* self) {
  return self->render_context;
}

EGLDisplay video_output_get_egl_display(VideoOutput* self) {
  return self->egl_display;
}

EGLContext video_output_get_egl_context(VideoOutput* self) {
  return self->egl_context;
}

EGLSurface video_output_get_egl_surface(VideoOutput* self) {
  return self->egl_surface;
}

guint8* video_output_get_pixel_buffer(VideoOutput* self) {
  return self->pixel_buffer;
}

gint64 video_output_get_width(VideoOutput* self) {
  // Fixed width.
  if (self->width) {
    return self->width;
  }

  // Video resolution dependent width.
  gint64 width = 0;
  gint64 height = 0;

  mpv_node params;
  if (mpv_get_property(self->handle, "video-out-params", MPV_FORMAT_NODE,
                       &params) < 0) {
    return 0;
  }

  int64_t dw = 0, dh = 0, rotate = 0;
  if (params.format == MPV_FORMAT_NODE_MAP) {
    for (int32_t i = 0; i < params.u.list->num; i++) {
      char* key = params.u.list->keys[i];
      auto value = params.u.list->values[i];
      if (value.format == MPV_FORMAT_INT64) {
        if (strcmp(key, "dw") == 0) {
          dw = value.u.int64;
        }
        if (strcmp(key, "dh") == 0) {
          dh = value.u.int64;
        }
        if (strcmp(key, "rotate") == 0) {
          rotate = value.u.int64;
        }
      }
    }
    mpv_free_node_contents(&params);
  }

  width = rotate == 0 || rotate == 180 ? dw : dh;
  height = rotate == 0 || rotate == 180 ? dh : dw;

  if (self->texture_sw != NULL) {
    if (width >= SW_RENDERING_MAX_WIDTH) {
      return SW_RENDERING_MAX_WIDTH;
    }
    if (height >= SW_RENDERING_MAX_HEIGHT && height > 0) {
      return width * SW_RENDERING_MAX_HEIGHT / height;
    }
  }

  return width;
}

gint64 video_output_get_height(VideoOutput* self) {
  // Fixed height.
  if (self->height) {
    return self->height;
  }

  // Video resolution dependent height.
  gint64 width = 0;
  gint64 height = 0;

  mpv_node params;
  if (mpv_get_property(self->handle, "video-out-params", MPV_FORMAT_NODE,
                       &params) < 0) {
    return 0;
  }

  int64_t dw = 0, dh = 0, rotate = 0;
  if (params.format == MPV_FORMAT_NODE_MAP) {
    for (int32_t i = 0; i < params.u.list->num; i++) {
      char* key = params.u.list->keys[i];
      auto value = params.u.list->values[i];
      if (value.format == MPV_FORMAT_INT64) {
        if (strcmp(key, "dw") == 0) {
          dw = value.u.int64;
        }
        if (strcmp(key, "dh") == 0) {
          dh = value.u.int64;
        }
        if (strcmp(key, "rotate") == 0) {
          rotate = value.u.int64;
        }
      }
    }
    mpv_free_node_contents(&params);
  }

  width = rotate == 0 || rotate == 180 ? dw : dh;
  height = rotate == 0 || rotate == 180 ? dh : dw;

  if (self->texture_sw != NULL) {
    if (height >= SW_RENDERING_MAX_HEIGHT) {
      return SW_RENDERING_MAX_HEIGHT;
    }
    if (width >= SW_RENDERING_MAX_WIDTH && width > 0) {
      return height * SW_RENDERING_MAX_WIDTH / width;
    }
  }

  return height;
}

gint64 video_output_get_texture_id(VideoOutput* self) {
  // H/W
  if (self->texture_gl) {
    return (gint64)self->texture_gl;
  }
  // S/W
  if (self->texture_sw) {
    return (gint64)self->texture_sw;
  }
  g_assert_not_reached();
  return -1;
}

void video_output_notify_texture_update(VideoOutput* self) {
  gint64 id = video_output_get_texture_id(self);
  gint64 width = video_output_get_width(self);
  gint64 height = video_output_get_height(self);
  gpointer context = self->texture_update_callback_context;
  if (self->texture_update_callback != NULL) {
    self->texture_update_callback(id, width, height, context);
  }
}
