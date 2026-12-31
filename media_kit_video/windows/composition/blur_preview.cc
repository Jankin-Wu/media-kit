// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.
#include "blur_preview.h"

#include <Windows.h>

#include <algorithm>
#include <cmath>
#include <future>

namespace media_kit_video {
namespace composition {

namespace {
constexpr size_t kRingSlots = 3;

uint32_t Align16(uint32_t v) {
  return std::max(16u, (v + 15u) & ~15u);
}
}  // namespace

BlurPreview::BlurPreview() = default;

BlurPreview::~BlurPreview() { Shutdown(); }

bool BlurPreview::Initialize(flutter::TextureRegistrar* textureRegistrar,
                             ID3D11Device* device,
                             ID3D11DeviceContext* context,
                             int sourceWidthPx,
                             int sourceHeightPx) {
  if (!textureRegistrar || !device || !context) {
    return false;
  }
  textureRegistrar_ = textureRegistrar;
  context_ = context;
  // Low-resolution preview texture: stretched back to panel size by Flutter's
  // Texture widget it yields a soft frosted backdrop without backdrop passes.
  const double scaleW = static_cast<double>(sourceWidthPx) / 16.0;
  previewWidth_ =
      std::min(320u, std::max(48u, Align16(static_cast<uint32_t>(scaleW))));
  // Preserve source aspect ratio so stretching Texture keeps video proportions.
  previewHeight_ = std::max(
      32u, static_cast<uint32_t>(std::lround(
               previewWidth_ * static_cast<double>(sourceHeightPx) /
               static_cast<double>(std::max(1, sourceWidthPx)))));
  if (previewWidth_ == 0 || previewHeight_ == 0) {
    previewWidth_ = 128;
    previewHeight_ = 72;
  }

  auto makeIntermediate = [&](uint32_t w,
                             uint32_t h,
                             Microsoft::WRL::ComPtr<ID3D11Texture2D>* tex,
                             Microsoft::WRL::ComPtr<ID3D11ShaderResourceView>* srv,
                             Microsoft::WRL::ComPtr<ID3D11RenderTargetView>* rtv) {
    D3D11_TEXTURE2D_DESC desc = {};
    desc.Width = w;
    desc.Height = h;
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_DEFAULT;
    desc.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
    if (FAILED(device->CreateTexture2D(
            &desc, nullptr, tex->ReleaseAndGetAddressOf()))) {
      return false;
    }
    if (FAILED(device->CreateShaderResourceView(
            tex->Get(), nullptr, srv->ReleaseAndGetAddressOf())) ||
        FAILED(device->CreateRenderTargetView(
            tex->Get(), nullptr, rtv->ReleaseAndGetAddressOf()))) {
      return false;
    }
    return true;
  };

  const uint32_t halfW = previewWidth_ * 2u;
  const uint32_t halfH = previewHeight_ * 2u;
  if (!makeIntermediate(halfW, halfH, &halfTex_, &halfSrv_, &halfRtv_) ||
      !makeIntermediate(previewWidth_, previewHeight_, &eighthTex_, &eighthSrv_,
                        &eighthRtv_)) {
    return false;
  }

  state_ = std::make_shared<SharedState>();
  for (size_t i = 0; i < kRingSlots; ++i) {
    D3D11_TEXTURE2D_DESC desc = {};
    desc.Width = previewWidth_;
    desc.Height = previewHeight_;
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_DEFAULT;
    desc.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_RENDER_TARGET;
    desc.MiscFlags = D3D11_RESOURCE_MISC_SHARED;
    if (FAILED(device->CreateTexture2D(
            &desc, nullptr,
            state_->publicTextures[i].ReleaseAndGetAddressOf()))) {
      return false;
    }
    Microsoft::WRL::ComPtr<IDXGIResource> resource;
    HANDLE sharedHandle = nullptr;
    if (FAILED(state_->publicTextures[i].As(&resource)) ||
        FAILED(resource->GetSharedHandle(&sharedHandle)) ||
        sharedHandle == nullptr) {
      return false;
    }
    state_->descriptors[i].struct_size =
        sizeof(FlutterDesktopGpuSurfaceDescriptor);
    state_->descriptors[i].handle = sharedHandle;
    state_->descriptors[i].width = previewWidth_;
    state_->descriptors[i].height = previewHeight_;
    state_->descriptors[i].visible_width = previewWidth_;
    state_->descriptors[i].visible_height = previewHeight_;
    state_->descriptors[i].release_context = nullptr;
    state_->descriptors[i].release_callback = [](void*) {};
    state_->descriptors[i].format = kFlutterDesktopPixelFormatBGRA8888;
  }

  {
    D3D11_TEXTURE2D_DESC sdesc = {};
    sdesc.Width = 1;
    sdesc.Height = 1;
    sdesc.MipLevels = 1;
    sdesc.ArraySize = 1;
    sdesc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    sdesc.SampleDesc.Count = 1;
    sdesc.Usage = D3D11_USAGE_STAGING;
    sdesc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    device->CreateTexture2D(&sdesc, nullptr, &stagingTex1x1_);
  }
  std::weak_ptr<SharedState> weakState = state_;
  state_->textureVariant = std::make_unique<flutter::TextureVariant>(
      flutter::GpuSurfaceTexture(
          kFlutterDesktopGpuSurfaceTypeDxgiSharedHandle,
          [weakState](size_t, size_t) -> const FlutterDesktopGpuSurfaceDescriptor* {
            auto locked = weakState.lock();
            if (!locked || !locked->valid.load(std::memory_order_acquire)) {
              return nullptr;
            }
            return &locked->descriptors[locked->currentSlot.load(
                std::memory_order_acquire)];
          }));

  textureId_ = textureRegistrar_->RegisterTexture(state_->textureVariant.get());
  if (textureId_ != 0) {
    state_->valid.store(true, std::memory_order_release);
  }
  return textureId_ != 0;
}

void BlurPreview::SetEnabled(bool enabled) {
  enabled_.store(enabled);
}

void BlurPreview::ProduceFrame(QuadRenderer& blitter,
                               ID3D11ShaderResourceView* sourceSrv,
                               double nowHostTimeSec) {
  if (!enabled_.load() || !sourceSrv || !context_ || textureId_ == 0) {
    return;
  }
  if (lastProduceHostTime_ > 0 &&
      (nowHostTimeSec - lastProduceHostTime_) < (1.0 / 30.0)) {
    return;
  }
  lastProduceHostTime_ = nowHostTimeSec;

  // Successive bilinear downsample (2x then 2x again) gives a soft blurred preview.
  blitter.Blit(halfRtv_.Get(), static_cast<int>(previewWidth_ * 2u),
               static_cast<int>(previewHeight_ * 2u), sourceSrv);
  blitter.Blit(eighthRtv_.Get(), static_cast<int>(previewWidth_),
               static_cast<int>(previewHeight_), halfSrv_.Get());

  // Keep a single stable shared handle so Flutter's external texture importer
  // binds once and samples the latest downsampled frame.
  context_->CopyResource(state_->publicTextures[0].Get(), eighthTex_.Get());
  if (stagingTex1x1_) {
    D3D11_BOX box = {previewWidth_ / 2u, previewHeight_ / 2u, 0,
                     previewWidth_ / 2u + 1u, previewHeight_ / 2u + 1u, 1};
    context_->CopySubresourceRegion(stagingTex1x1_.Get(), 0, 0, 0, 0,
                                    eighthTex_.Get(), 0, &box);
    D3D11_MAPPED_SUBRESOURCE mapped = {};
    if (SUCCEEDED(context_->Map(stagingTex1x1_.Get(), 0, D3D11_MAP_READ, 0,
                                &mapped))) {
      sampleCenter_.store(*reinterpret_cast<const uint32_t*>(mapped.pData));
      context_->Unmap(stagingTex1x1_.Get(), 0);
    }
  }
  context_->Flush();
  frameCount_.fetch_add(1);
  state_->currentSlot.store(0, std::memory_order_release);
  if (state_->valid.load(std::memory_order_acquire)) {
    textureRegistrar_->MarkTextureFrameAvailable(textureId_);
  }
}

void BlurPreview::Shutdown() {
  if (shutdown_) {
    return;
  }
  shutdown_ = true;
  enabled_.store(false);
  if (state_) {
    state_->valid.store(false, std::memory_order_release);
  }
  if (textureId_ != 0 && textureRegistrar_) {
    auto done = std::make_shared<std::promise<void>>();
    std::future<void> future = done->get_future();
    std::weak_ptr<SharedState> weakState = state_;
    textureRegistrar_->UnregisterTexture(textureId_, [done, weakState]() {
      auto locked = weakState.lock();
      if (locked) {
        std::lock_guard<std::mutex> lock(locked->mutex);
        for (size_t i = 0; i < kRingSlots; ++i) {
          locked->publicTextures[i].Reset();
        }
        locked->textureVariant.reset();
      }
      done->set_value();
    });
    // Do not deadlock on engine shutdown: bound the wait.
    future.wait_for(std::chrono::seconds(2));
    textureId_ = 0;
  }
  halfRtv_.Reset();
  halfSrv_.Reset();
  halfTex_.Reset();
  eighthRtv_.Reset();
  eighthSrv_.Reset();
  eighthTex_.Reset();
  stagingTex1x1_.Reset();
  context_.Reset();
}

}  // namespace composition
}  // namespace media_kit_video
