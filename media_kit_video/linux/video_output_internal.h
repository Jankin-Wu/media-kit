#ifndef MEDIA_KIT_VIDEO_OUTPUT_INTERNAL_H_
#define MEDIA_KIT_VIDEO_OUTPUT_INTERNAL_H_

#include "include/media_kit_video/texture_gl.h"
#include "include/media_kit_video/video_output.h"

void video_output_lock(VideoOutput* self);
void video_output_unlock(VideoOutput* self);
gboolean video_output_is_destroyed(VideoOutput* self);
void texture_gl_release_mpv_resources(TextureGL* self);

#endif  // MEDIA_KIT_VIDEO_OUTPUT_INTERNAL_H_
