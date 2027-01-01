// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.
#ifndef MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_OVERLAY_HOST_WINDOW_H_
#define MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_OVERLAY_HOST_WINDOW_H_

#include <Windows.h>
#include <d3d11.h>
#include <dcomp.h>
#include <dxgi1_4.h>
#include <dxgi1_5.h>
#include <dxgi1_6.h>
#include <wrl/client.h>

#include <atomic>
#include <cstdint>

#include "overlay_timeline.h"

namespace media_kit_video {
namespace composition {

struct HdrOutputMetadata {
  uint32_t maxMasteringLuminance = 1000;
  uint32_t minMasteringLuminance = 0;
  uint16_t maxCll = 0;
  uint16_t maxFall = 0;
};

// Top-level WS_POPUP underlay HWND placed directly below the app's top-level
// host window in global Z order (never a child of FLUTTERVIEW). Video and
// native overlay quads render into one flip-model swapchain; Flutter reveals
// it through a genuine alpha=0 hole in its window background. All methods
// except SetWindowVisibleSync run on the session render thread.
class OverlayHostWindow {
 public:
  OverlayHostWindow() = default;
  ~OverlayHostWindow();

  bool Initialize(HWND flutterRootHwnd,
                  HWND flutterViewHwnd,
                  ID3D11Device* device);
  void Shutdown();

  HWND hwnd() const { return hwnd_; }
  IDXGISwapChain1* videoSwapChain() const { return videoSwapChain_.Get(); }
  uint32_t pixelWidth() const { return pixelWidth_; }
  uint32_t pixelHeight() const { return pixelHeight_; }
  ID3D11RenderTargetView* backBufferRtv() const { return videoRtv_.Get(); }

  // Updates logical frame (DIPs within Flutter view client), backing scale,
  // visibility and swapchain format/color space/HDR metadata.
  bool ApplyFrameAndScale(const Rect& frameDipsInView,
                          double backingScale,
                          DXGI_FORMAT videoFormat,
                          DXGI_COLOR_SPACE_TYPE videoColorSpace,
                          bool wantVisible,
                          bool* outResized,
                          const HdrOutputMetadata* hdrMeta = nullptr,
                          bool preferNativeViewRect = false);

  // Re-asserts Z-order below host root and visibility (minimize/show/rect).
  // Safe to call frequently from the render thread.
  void SyncWindowPlacement();

  HRESULT Present();

  // Main-thread helper that only toggles visibility of the popup window.
  void SetWindowVisibleSync(bool visible);

  bool isPopupShown() const {
    return hwnd_ && IsWindowVisible(hwnd_) != FALSE;
  }

  // True when no other visible top-level window sits between host and popup
  // (invisible windows such as IME helpers may legitimately sit between).
  bool isBelowHostZOrder() const;

  bool composed() const { return composed_.load(); }
  long colorSpaceHr() const { return colorSpaceHr_.load(); }
  long checkColorSpaceHr() const { return checkColorSpaceHr_.load(); }
  uint32_t checkColorSpaceSupport() const {
    return checkColorSpaceSupport_.load();
  }
  uint32_t hdrMasteringPeak() const { return hdrMasteringPeak_.load(); }
  uint16_t hdrMaxCll() const { return hdrMaxCll_.load(); }
  uint16_t hdrMaxFall() const { return hdrMaxFall_.load(); }
  long hdrMetaSetHr() const { return hdrMetaSetHr_.load(); }
  long hdrMetaClearHr() const { return hdrMetaClearHr_.load(); }
  long presentHr() const { return presentHr_.load(); }
  long appliedColorSpace() const { return appliedColorSpace_.load(); }

  static LRESULT CALLBACK StaticWndProc(HWND hwnd,
                                        UINT message,
                                        WPARAM wParam,
                                        LPARAM lParam);

 private:
  LRESULT HandleMessage(UINT message, WPARAM wParam, LPARAM lParam);

  bool EnsureSwapChain(uint32_t pixelWidth,
                       uint32_t pixelHeight,
                       DXGI_FORMAT videoFormat,
                       bool* outResized);
  bool CreateVideoSwapChain(uint32_t pixelWidth,
                            uint32_t pixelHeight,
                            DXGI_FORMAT videoFormat);
  bool ResizeVideoSwapChain(uint32_t pixelWidth,
                            uint32_t pixelHeight,
                            DXGI_FORMAT videoFormat);
  bool ApplyColorSpaceAndMetadata(DXGI_COLOR_SPACE_TYPE videoColorSpace,
                                  bool isHdr,
                                  const HdrOutputMetadata& hdrMeta);
  bool CreateHdrComposition(const DXGI_SWAP_CHAIN_DESC1& desc);
  void ReleaseComposition();
  void ClearHdrMetadata();
  bool EnsureBackBufferRtv();
  bool ComputeClampedScreenRect(RECT* outRect) const;
  void ApplyPlacement();

  Microsoft::WRL::ComPtr<ID3D11Device> device_;
  HWND flutterRootHwnd_ = nullptr;
  HWND flutterViewHwnd_ = nullptr;
  HWND hwnd_ = nullptr;

  Microsoft::WRL::ComPtr<IDCompositionDevice> composition_;
  Microsoft::WRL::ComPtr<IDCompositionTarget> target_;
  Microsoft::WRL::ComPtr<IDCompositionVisual> visual_;
  std::atomic<bool> composed_{false};
  Microsoft::WRL::ComPtr<IDXGIFactory2> dxgiFactory_;
  Microsoft::WRL::ComPtr<IDXGISwapChain1> videoSwapChain_;
  Microsoft::WRL::ComPtr<ID3D11RenderTargetView> videoRtv_;

  uint32_t pixelWidth_ = 0;
  uint32_t pixelHeight_ = 0;
  Rect frameDipsInView_{0, 0, 0, 0};
  double scale_ = 1.0;
  bool wantVisible_ = false;
  bool preferNativeViewRect_ = false;
  DXGI_FORMAT currentVideoFormat_ = DXGI_FORMAT_UNKNOWN;
  DXGI_COLOR_SPACE_TYPE currentVideoColorSpace_ = DXGI_COLOR_SPACE_CUSTOM;
  std::atomic<long> colorSpaceHr_{0};
  std::atomic<long> checkColorSpaceHr_{0};
  std::atomic<uint32_t> checkColorSpaceSupport_{0};
  std::atomic<uint32_t> hdrMasteringPeak_{0};
  std::atomic<uint16_t> hdrMaxCll_{0};
  std::atomic<uint16_t> hdrMaxFall_{0};
  std::atomic<long> hdrMetaSetHr_{0};
  std::atomic<long> hdrMetaClearHr_{0};
  std::atomic<long> presentHr_{0};
  std::atomic<long> appliedColorSpace_{-1};
  bool hdrMetaActive_ = false;
  bool hasAppliedColorSpace_ = false;
  HdrOutputMetadata lastHdrMeta_{0, 0, 0, 0};
  bool hasLastHdrMeta_ = false;
  bool initialized_ = false;
  RECT lastPlacedRect_{0, 0, 0, 0};
  bool lastPlacedValid_ = false;
};

}  // namespace composition
}  // namespace media_kit_video

#endif  // MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_OVERLAY_HOST_WINDOW_H_
