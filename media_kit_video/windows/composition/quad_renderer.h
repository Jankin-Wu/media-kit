// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.
#ifndef MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_QUAD_RENDERER_H_
#define MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_QUAD_RENDERER_H_

#include <d3d11.h>
#include <wrl/client.h>

#include <vector>

#include "overlay_timeline.h"

namespace media_kit_video {
namespace composition {

struct QuadSpec {
  ID3D11ShaderResourceView* srv = nullptr;
  Rect rect;  // In logical DIPs within (areaDipsW, areaDipsH).
  float opacity = 1.0f;
};

// Pixel pass behavior:
//  - kQuadPassBlit: sample source and write unchanged values (video texture
//    already carries target transfer: PQ-encoded for R10G10B10A2, sRGB for
//    B8G8R8A8).
//  - kQuadPassOverlaySdr: premultiplied SDR sRGB text/danmaku values unchanged.
//  - kQuadPassOverlayPq: convert premultiplied sRGB overlay text to linear,
//    scale to reference white in nits, encode PQ and premultiply again so SDR
//    danmaku/subtitles keep reference white luminance on a PQ swapchain.
enum QuadPassMode {
  kQuadPassBlit = 0,
  kQuadPassOverlaySdr = 1,
  kQuadPassOverlayPq = 2,
};

class QuadRenderer {
 public:
  QuadRenderer() = default;
  ~QuadRenderer() = default;

  bool Initialize(ID3D11Device* device, ID3D11DeviceContext* context);

  void RenderQuads(ID3D11RenderTargetView* targetView,
                   int targetWidthPx,
                   int targetHeightPx,
                   double areaDipsW,
                   double areaDipsH,
                   const std::vector<QuadSpec>& quads,
                   bool clearTarget = true,
                   QuadPassMode passMode = kQuadPassOverlaySdr);

  void Blit(ID3D11RenderTargetView* targetView,
            int targetWidthPx,
            int targetHeightPx,
            ID3D11ShaderResourceView* sourceSrv);

 private:
  bool CreateResources(ID3D11Device* device);

  Microsoft::WRL::ComPtr<ID3D11Device> device_;
  Microsoft::WRL::ComPtr<ID3D11DeviceContext> context_;
  Microsoft::WRL::ComPtr<ID3D11VertexShader> vertexShader_;
  Microsoft::WRL::ComPtr<ID3D11PixelShader> pixelShader_;
  Microsoft::WRL::ComPtr<ID3D11InputLayout> inputLayout_;
  Microsoft::WRL::ComPtr<ID3D11Buffer> vertexBuffer_;
  Microsoft::WRL::ComPtr<ID3D11Buffer> constantBuffer_;
  Microsoft::WRL::ComPtr<ID3D11BlendState> blendState_;
  Microsoft::WRL::ComPtr<ID3D11RasterizerState> rasterizerState_;
  Microsoft::WRL::ComPtr<ID3D11DepthStencilState> depthStencilState_;
  Microsoft::WRL::ComPtr<ID3D11SamplerState> samplerLinear_;
  Microsoft::WRL::ComPtr<ID3D11SamplerState> samplerPoint_;

  static constexpr UINT kMaxQuads = 1024;
};

}  // namespace composition
}  // namespace media_kit_video

#endif  // MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_QUAD_RENDERER_H_
