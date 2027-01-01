// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.
//
// Linux EGL render fix for Flutter 3.38+:
// Coordinates EGL context switching safely across Flutter's raster thread and
// VideoOutput disposal on the GTK platform thread, supports optional pbuffer
// surfaces, and validates EGLImage / eglMakeCurrent calls before drawing.

#include "include/media_kit_video/texture_gl.h"
#include "video_output_internal.h"

#include <epoxy/egl.h>
#include <epoxy/gl.h>

typedef EGLImageKHR (*PFNEGLCREATEIMAGEKHRPROC)(EGLDisplay dpy,
                                                EGLContext ctx,
                                                EGLenum target,
                                                EGLClientBuffer buffer,
                                                const EGLint* attrib_list);
typedef EGLBoolean (*PFNEGLDESTROYIMAGEKHRPROC)(EGLDisplay dpy,
                                                EGLImageKHR image);
typedef void (*PFNGLEGLIMAGETARGETTEXTURE2DOESPROC)(GLenum target,
                                                    GLeglImageOES image);

#ifndef eglCreateImageKHR
static PFNEGLCREATEIMAGEKHRPROC eglCreateImageKHR = NULL;
#endif
#ifndef eglDestroyImageKHR
static PFNEGLDESTROYIMAGEKHRPROC eglDestroyImageKHR = NULL;
#endif
#ifndef glEGLImageTargetTexture2DOES
static PFNGLEGLIMAGETARGETTEXTURE2DOESPROC glEGLImageTargetTexture2DOES = NULL;
#endif

static void init_egl_image_extensions() {
  static gsize initialized = 0;
  if (g_once_init_enter(&initialized)) {
    eglCreateImageKHR =
        (PFNEGLCREATEIMAGEKHRPROC)eglGetProcAddress("eglCreateImageKHR");
    eglDestroyImageKHR =
        (PFNEGLDESTROYIMAGEKHRPROC)eglGetProcAddress("eglDestroyImageKHR");
    glEGLImageTargetTexture2DOES =
        (PFNGLEGLIMAGETARGETTEXTURE2DOESPROC)eglGetProcAddress(
            "glEGLImageTargetTexture2DOES");
    g_once_init_leave(&initialized, 1);
  }
}

struct _TextureGL {
  FlTextureGL parent_instance;
  guint32 name;          // Flutter's texture name
  guint32 fbo;           // mpv's FBO
  guint32 mpv_texture;   // mpv's texture
  EGLImageKHR egl_image; // EGLImage for sharing between contexts
  guint32 current_width;
  guint32 current_height;
  VideoOutput* video_output;
};

G_DEFINE_TYPE(TextureGL, texture_gl, fl_texture_gl_get_type())

static void texture_gl_init(TextureGL* self) {
  self->name = 0;
  self->fbo = 0;
  self->mpv_texture = 0;
  self->egl_image = EGL_NO_IMAGE_KHR;
  self->current_width = 1;
  self->current_height = 1;
  self->video_output = NULL;
}

// Called from video_output_dispose while mpv's isolated EGL context is current.
void texture_gl_release_mpv_resources(TextureGL* self) {
  if (self == NULL) {
    return;
  }
  VideoOutput* video_output = self->video_output;
  if (self->egl_image != EGL_NO_IMAGE_KHR && video_output != NULL &&
      eglDestroyImageKHR != NULL) {
    EGLDisplay egl_display = video_output_get_egl_display(video_output);
    if (egl_display != EGL_NO_DISPLAY) {
      eglDestroyImageKHR(egl_display, self->egl_image);
    }
    self->egl_image = EGL_NO_IMAGE_KHR;
  }
  if (self->mpv_texture != 0) {
    glDeleteTextures(1, &self->mpv_texture);
    self->mpv_texture = 0;
  }
  if (self->fbo != 0) {
    glDeleteFramebuffers(1, &self->fbo);
    self->fbo = 0;
  }
}

static void texture_gl_dispose(GObject* object) {
  TextureGL* self = TEXTURE_GL(object);

  // Only delete Flutter's texture name if a GL context is actually current on
  // this thread (video_output_dispose runs on the GTK thread without one).
  if (self->name != 0 && eglGetCurrentContext() != EGL_NO_CONTEXT) {
    glDeleteTextures(1, &self->name);
  }
  self->name = 0;

  // mpv resources are normally released in video_output_dispose while mpv's
  // isolated EGL context is still alive.
  self->egl_image = EGL_NO_IMAGE_KHR;
  self->mpv_texture = 0;
  self->fbo = 0;
  self->current_width = 1;
  self->current_height = 1;
  self->video_output = NULL;
  G_OBJECT_CLASS(texture_gl_parent_class)->dispose(object);
}

static void texture_gl_class_init(TextureGLClass* klass) {
  FL_TEXTURE_GL_CLASS(klass)->populate = texture_gl_populate_texture;
  G_OBJECT_CLASS(klass)->dispose = texture_gl_dispose;
}

TextureGL* texture_gl_new(VideoOutput* video_output) {
  init_egl_image_extensions();
  TextureGL* self = TEXTURE_GL(g_object_new(texture_gl_get_type(), NULL));
  self->video_output = video_output;
  return self;
}

static void ensure_dummy_flutter_texture(TextureGL* self) {
  if (self->name == 0) {
    glGenTextures(1, &self->name);
    glBindTexture(GL_TEXTURE_2D, self->name);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    static const guint8 black_pixel[4] = {0, 0, 0, 255};
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 1, 1, 0, GL_RGBA, GL_UNSIGNED_BYTE,
                 black_pixel);
    glBindTexture(GL_TEXTURE_2D, 0);
    self->current_width = 1;
    self->current_height = 1;
  }
}

gboolean texture_gl_populate_texture(FlTextureGL* texture,
                                     guint32* target,
                                     guint32* name,
                                     guint32* width,
                                     guint32* height,
                                     GError** error) {
  (void)error;
  TextureGL* self = TEXTURE_GL(texture);
  VideoOutput* video_output = self->video_output;
  gboolean should_notify_resize = FALSE;

  if (video_output != NULL && !video_output_is_destroyed(video_output)) {
    video_output_lock(video_output);

    mpv_render_context* render_context =
        video_output_get_render_context(video_output);
    EGLDisplay egl_display = video_output_get_egl_display(video_output);
    EGLContext egl_context = video_output_get_egl_context(video_output);
    EGLSurface egl_surface = video_output_get_egl_surface(video_output);

    if (!video_output_is_destroyed(video_output) && render_context != NULL &&
        egl_display != EGL_NO_DISPLAY && egl_context != EGL_NO_CONTEXT &&
        eglCreateImageKHR != NULL && eglDestroyImageKHR != NULL &&
        glEGLImageTargetTexture2DOES != NULL) {
      gint64 raw_width = video_output_get_width(video_output);
      gint64 raw_height = video_output_get_height(video_output);

      if (raw_width > 0 && raw_height > 0) {
        guint32 required_width = (guint32)raw_width;
        guint32 required_height = (guint32)raw_height;

        gboolean first_frame = self->name == 0 || self->fbo == 0 ||
                               self->mpv_texture == 0 ||
                               self->egl_image == EGL_NO_IMAGE_KHR;
        gboolean resize = self->current_width != required_width ||
                          self->current_height != required_height;

        EGLDisplay flutter_display = eglGetCurrentDisplay();
        EGLContext flutter_context = eglGetCurrentContext();
        EGLSurface flutter_draw = eglGetCurrentSurface(EGL_DRAW);
        EGLSurface flutter_read = eglGetCurrentSurface(EGL_READ);

        if (first_frame || resize) {
          if (eglMakeCurrent(egl_display, egl_surface, egl_surface,
                             egl_context)) {
            if (self->egl_image != EGL_NO_IMAGE_KHR) {
              eglDestroyImageKHR(egl_display, self->egl_image);
              self->egl_image = EGL_NO_IMAGE_KHR;
            }
            if (self->mpv_texture != 0) {
              glDeleteTextures(1, &self->mpv_texture);
              self->mpv_texture = 0;
            }
            if (self->fbo != 0) {
              glDeleteFramebuffers(1, &self->fbo);
              self->fbo = 0;
            }

            glGenFramebuffers(1, &self->fbo);
            glBindFramebuffer(GL_FRAMEBUFFER, self->fbo);

            glGenTextures(1, &self->mpv_texture);
            glBindTexture(GL_TEXTURE_2D, self->mpv_texture);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
            glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, required_width,
                         required_height, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);

            glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
                                   GL_TEXTURE_2D, self->mpv_texture, 0);

            EGLint egl_image_attribs[] = {EGL_NONE};
            self->egl_image = eglCreateImageKHR(
                egl_display, egl_context, EGL_GL_TEXTURE_2D_KHR,
                (EGLClientBuffer)(guintptr)self->mpv_texture,
                egl_image_attribs);
            if (self->egl_image == EGL_NO_IMAGE_KHR) {
              g_printerr(
                  "media_kit: TextureGL: eglCreateImageKHR failed. Error: "
                  "0x%x\n",
                  eglGetError());
            }

            glBindFramebuffer(GL_FRAMEBUFFER, 0);
            glBindTexture(GL_TEXTURE_2D, 0);
            glFlush();

            if (flutter_display != egl_display) {
              eglMakeCurrent(egl_display, EGL_NO_SURFACE, EGL_NO_SURFACE,
                             EGL_NO_CONTEXT);
            }
            eglMakeCurrent(flutter_display, flutter_draw, flutter_read,
                           flutter_context);

            if (self->egl_image != EGL_NO_IMAGE_KHR) {
              if (self->name != 0) {
                glDeleteTextures(1, &self->name);
                self->name = 0;
              }
              glGenTextures(1, &self->name);
              glBindTexture(GL_TEXTURE_2D, self->name);
              glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
              glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
              glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S,
                              GL_CLAMP_TO_EDGE);
              glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T,
                              GL_CLAMP_TO_EDGE);
              glEGLImageTargetTexture2DOES(GL_TEXTURE_2D, self->egl_image);
              glBindTexture(GL_TEXTURE_2D, 0);

              self->current_width = required_width;
              self->current_height = required_height;
              should_notify_resize = TRUE;
            }
          } else {
            g_printerr(
                "media_kit: TextureGL: Failed to make mpv EGL context current "
                "for resize. Error: 0x%x\n",
                eglGetError());
            eglMakeCurrent(flutter_display, flutter_draw, flutter_read,
                           flutter_context);
          }
        }

        if (self->fbo != 0 && self->egl_image != EGL_NO_IMAGE_KHR &&
            self->name != 0) {
          if (eglMakeCurrent(egl_display, egl_surface, egl_surface,
                             egl_context)) {
            glBindFramebuffer(GL_FRAMEBUFFER, self->fbo);

            mpv_opengl_fbo fbo{(gint32)self->fbo, (gint32)required_width,
                               (gint32)required_height, 0};
            int flip_y = 0;
            int block_for_target_time = 0;
            mpv_render_param params[] = {
                {MPV_RENDER_PARAM_OPENGL_FBO, &fbo},
                {MPV_RENDER_PARAM_FLIP_Y, &flip_y},
                {MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME,
                 &block_for_target_time},
                {MPV_RENDER_PARAM_INVALID, NULL},
            };
            mpv_render_context_render(render_context, params);

            glBindFramebuffer(GL_FRAMEBUFFER, 0);
            glFlush();

            if (flutter_display != egl_display) {
              eglMakeCurrent(egl_display, EGL_NO_SURFACE, EGL_NO_SURFACE,
                             EGL_NO_CONTEXT);
            }
            eglMakeCurrent(flutter_display, flutter_draw, flutter_read,
                           flutter_context);
          } else {
            g_printerr(
                "media_kit: TextureGL: Failed to make mpv EGL context current "
                "for render. Error: 0x%x\n",
                eglGetError());
            eglMakeCurrent(flutter_display, flutter_draw, flutter_read,
                           flutter_context);
          }
        }
      }
    }

    video_output_unlock(video_output);
  }

  if (should_notify_resize && video_output != NULL &&
      !video_output_is_destroyed(video_output)) {
    video_output_notify_texture_update(video_output);
  }

  ensure_dummy_flutter_texture(self);

  *target = GL_TEXTURE_2D;
  *name = self->name;
  *width = self->current_width;
  *height = self->current_height;

  return TRUE;
}
