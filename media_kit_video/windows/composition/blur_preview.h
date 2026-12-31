// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.
#ifndef MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_BLUR_PREVIEW_H_
#define MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_BLUR_PREVIEW_H_

#include <flutter/plugin_registrar_windows.h>
#include <flutter/texture_registrar.h>

#include <d3d11.h>
#include <wrl/client.h>

#include <atomic>
#include <memory>
#include <mutex>

#include "quad_renderer.h"

namespace media_kit_video {
namespace composition {

class BlurPreview {
 public:
  BlurPreview();
  ~BlurPreview();

  // Registers the Flutter external texture once for this session.
  bool Initialize(flutter::TextureRegistrar* textureRegistrar,
                  ID3D11Device* device,
                  ID3D11DeviceContext* context,
                  int sourceWidthPx,
                  int sourceHeightPx);

  int64_t texture_id() const { return textureId_; }
  int64_t frame_count() const { return frameCount_.load(); }
  uint32_t sample_center() const { return sampleCenter_.load(); }

  // Enables or disables preview sampling. Disabled state does zero GPU work.
  void SetEnabled(bool enabled);

  bool enabled() const { return enabled_.load(); }

  // Called on the session render thread after a fresh video frame was rendered.
  // Throttled internally to at most 30 Hz.
  void ProduceFrame(QuadRenderer& blitter,
                    ID3D11ShaderResourceView* sourceSrv,
                    double nowHostTimeSec);

  // Safe to call from main thread or session teardown. Idempotent.
  void Shutdown();

 private:
  struct SharedState {
    std::mutex mutex;
    std::atomic<int> currentSlot{0};
    std::atomic<bool> valid{false};
    FlutterDesktopGpuSurfaceDescriptor descriptors[3] = {};
    Microsoft::WRL::ComPtr<ID3D11Texture2D> publicTextures[3];
    std::unique_ptr<flutter::TextureVariant> textureVariant;
  };

  std::shared_ptr<SharedState> state_;
  flutter::TextureRegistrar* textureRegistrar_ = nullptr;
  Microsoft::WRL::ComPtr<ID3D11DeviceContext> context_;

  Microsoft::WRL::ComPtr<ID3D11Texture2D> halfTex_;
  Microsoft::WRL::ComPtr<ID3D11ShaderResourceView> halfSrv_;
  Microsoft::WRL::ComPtr<ID3D11RenderTargetView> halfRtv_;
  Microsoft::WRL::ComPtr<ID3D11Texture2D> eighthTex_;
  Microsoft::WRL::ComPtr<ID3D11ShaderResourceView> eighthSrv_;
  Microsoft::WRL::ComPtr<ID3D11RenderTargetView> eighthRtv_;

  uint32_t previewWidth_ = 0;
  uint32_t previewHeight_ = 0;
  std::atomic<bool> enabled_{false};
  int64_t textureId_ = 0;
  double lastProduceHostTime_ = 0;
  std::atomic<int64_t> frameCount_{0};
  std::atomic<uint32_t> sampleCenter_{0};
  Microsoft::WRL::ComPtr<ID3D11Texture2D> stagingTex1x1_;
  bool shutdown_ = false;
};

}  // namespace composition
}  // namespace media_kit_video

#endif  // MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_BLUR_PREVIEW_H_
