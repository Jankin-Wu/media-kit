// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.
#include "overlay_host_window.h"

#include <algorithm>
#include <dwmapi.h>
#include <cmath>
#include <mutex>

namespace media_kit_video {
namespace composition {

namespace {
const wchar_t kOverlayWindowClass[] = L"MediaKitNativeUnderlayWindow";
std::once_flag g_classOnce;

void EnsureWindowClassRegistered() {
  std::call_once(g_classOnce, []() {
    WNDCLASSEXW wc = {};
    wc.cbSize = sizeof(WNDCLASSEXW);
    wc.style = 0;
    wc.lpfnWndProc = OverlayHostWindow::StaticWndProc;
    wc.hInstance = GetModuleHandleW(nullptr);
    wc.hCursor = LoadCursor(nullptr, IDC_ARROW);
    wc.hbrBackground = nullptr;
    wc.lpszClassName = kOverlayWindowClass;
    RegisterClassExW(&wc);
  });
}
}  // namespace

OverlayHostWindow::~OverlayHostWindow() { Shutdown(); }

bool OverlayHostWindow::Initialize(HWND flutterRootHwnd,
                                   HWND flutterViewHwnd,
                                   ID3D11Device* device) {
  if (!flutterRootHwnd || !flutterViewHwnd || !device) {
    return false;
  }
  device_ = device;
  flutterRootHwnd_ = flutterRootHwnd;
  flutterViewHwnd_ = flutterViewHwnd;
  EnsureWindowClassRegistered();

  // Top-level popup with no owner HWND: placement below flutterRootHwnd_ is
  // controlled explicitly via SetWindowPos(hWndInsertAfter = flutterRootHwnd_).
  // Never set WS_EX_LAYERED on host, Flutter view, or this popup.
  const DWORD exStyle =
      WS_EX_NOACTIVATE | WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW;
  hwnd_ = CreateWindowExW(exStyle, kOverlayWindowClass, L"", WS_POPUP, 0, 0,
                          320, 180, nullptr, nullptr,
                          GetModuleHandleW(nullptr), this);
  if (!hwnd_) {
    return false;
  }
  // Explicitly request DWM rounded corners for the underlay popup. Relying on
  // DWM's default policy can yield square corners when window styles change.
  int cornerPref = 2;  // DWMWCP_ROUND
  DwmSetWindowAttribute(hwnd_, 33 /* DWMWA_WINDOW_CORNER_PREFERENCE */,
                        &cornerPref, sizeof(cornerPref));

  Microsoft::WRL::ComPtr<IDXGIDevice> dxgiDevice;
  Microsoft::WRL::ComPtr<IDXGIAdapter> adapter;
  if (FAILED(device->QueryInterface(IID_PPV_ARGS(&dxgiDevice))) ||
      FAILED(dxgiDevice->GetAdapter(&adapter)) ||
      FAILED(adapter->GetParent(IID_PPV_ARGS(&dxgiFactory_)))) {
    Shutdown();
    return false;
  }

  initialized_ = true;
  return true;
}

void OverlayHostWindow::ClearHdrMetadata() {
  if (videoSwapChain_ && hdrMetaActive_) {
    Microsoft::WRL::ComPtr<IDXGISwapChain4> sc4;
    if (SUCCEEDED(videoSwapChain_->QueryInterface(IID_PPV_ARGS(&sc4))) &&
        sc4) {
      hdrMetaClearHr_ = static_cast<long>(
          sc4->SetHDRMetaData(DXGI_HDR_METADATA_TYPE_NONE, 0, nullptr));
    }
    hdrMasteringPeak_ = 0;
    hdrMaxCll_ = 0;
    hdrMaxFall_ = 0;
    hdrMetaActive_ = false;
    hasLastHdrMeta_ = false;
  }
}

void OverlayHostWindow::Shutdown() {
  if (hwnd_) {
    SetWindowVisibleSync(false);
  }
  ClearHdrMetadata();
  ReleaseComposition();
  videoRtv_.Reset();
  videoSwapChain_.Reset();
  dxgiFactory_.Reset();
  if (hwnd_) {
    DestroyWindow(hwnd_);
    hwnd_ = nullptr;
  }
  device_.Reset();
  initialized_ = false;
  wantVisible_ = false;
}

LRESULT CALLBACK OverlayHostWindow::StaticWndProc(HWND hwnd,
                                                  UINT message,
                                                  WPARAM wParam,
                                                  LPARAM lParam) {
  auto* self = reinterpret_cast<OverlayHostWindow*>(
      GetWindowLongPtrW(hwnd, GWLP_USERDATA));
  if (message == WM_NCCREATE) {
    const auto* cs = reinterpret_cast<const CREATESTRUCTW*>(lParam);
    self = static_cast<OverlayHostWindow*>(cs->lpCreateParams);
    SetWindowLongPtrW(hwnd, GWLP_USERDATA,
                      reinterpret_cast<LONG_PTR>(self));
    if (self) {
      self->hwnd_ = hwnd;
    }
  }
  if (self) {
    return self->HandleMessage(message, wParam, lParam);
  }
  return DefWindowProcW(hwnd, message, wParam, lParam);
}

LRESULT OverlayHostWindow::HandleMessage(UINT message,
                                         WPARAM wParam,
                                         LPARAM lParam) {
  switch (message) {
    case WM_NCHITTEST:
      return HTTRANSPARENT;
    case WM_MOUSEACTIVATE:
      return MA_NOACTIVATE;
    case WM_ERASEBKGND:
      return 1;
    case WM_PAINT: {
      PAINTSTRUCT ps;
      BeginPaint(hwnd_, &ps);
      EndPaint(hwnd_, &ps);
      return 0;
    }
    case WM_SIZE:
      return 0;
    default:
      break;
  }
  return DefWindowProcW(hwnd_, message, wParam, lParam);
}

bool OverlayHostWindow::ComputeClampedScreenRect(RECT* outRect) const {
  if (!outRect || !flutterViewHwnd_ || !flutterRootHwnd_) {
    return false;
  }
  POINT viewOrigin{0, 0};
  ClientToScreen(flutterViewHwnd_, &viewOrigin);
  const int x = viewOrigin.x +
                static_cast<int>(std::lround(frameDipsInView_.x * scale_));
  const int y = viewOrigin.y +
                static_cast<int>(std::lround(frameDipsInView_.y * scale_));
  const int w = std::max(1, static_cast<int>(
                               std::lround(frameDipsInView_.width * scale_)));
  const int h = std::max(1, static_cast<int>(
                               std::lround(frameDipsInView_.height * scale_)));
  RECT want{x, y, x + w, y + h};

  RECT hostClient{0, 0, 0, 0};
  if (!GetClientRect(flutterRootHwnd_, &hostClient)) {
    return false;
  }
  POINT hostOrigin{0, 0};
  ClientToScreen(flutterRootHwnd_, &hostOrigin);
  OffsetRect(&hostClient, hostOrigin.x, hostOrigin.y);

  RECT clamped{};
  if (preferNativeViewRect_ && flutterViewHwnd_) {
    // Use live native view window rect (physical pixels) so underlay placement
    // never lags Dart's logical frame during modal drag or DPI transitions.
    RECT viewRect{};
    if (GetWindowRect(flutterViewHwnd_, &viewRect)) {
      IntersectRect(&clamped, &viewRect, &hostClient);
    } else {
      IntersectRect(&clamped, &want, &hostClient);
    }
  } else if (!IntersectRect(&clamped, &want, &hostClient)) {
    return false;
  }
  if (IsRectEmpty(&clamped)) {
    return false;
  }
  *outRect = clamped;
  return true;
}

void OverlayHostWindow::ApplyPlacement() {
  if (!hwnd_ || !flutterRootHwnd_ || !initialized_) {
    return;
  }
  RECT screenRect{};
  const bool hostOk = IsWindowVisible(flutterRootHwnd_) &&
                      !IsIconic(flutterRootHwnd_) &&
                      frameDipsInView_.width > 0.5 &&
                      frameDipsInView_.height > 0.5;
  const bool show = wantVisible_ && hostOk &&
                    ComputeClampedScreenRect(&screenRect);
  if (show) {
    // hWndInsertAfter = flutterRootHwnd_ anchors the underlay directly below
    // the host top-level window in global Z order. Windows above the host
    // stay above both host and underlay; pointer input stays on Flutter.
    const bool posChanged =
        !lastPlacedValid_ || !EqualRect(&lastPlacedRect_, &screenRect);
    const bool zDrifted = !isBelowHostZOrder();
    if (posChanged || zDrifted) {
      int cpPref = 2;  // DWMWCP_ROUND
      DwmGetWindowAttribute(hwnd_, 33 /* DWMWA_WINDOW_CORNER_PREFERENCE */,
                            &cpPref, sizeof(cpPref));
      if (cpPref != 2) {
        int roundPref = 2;
        DwmSetWindowAttribute(hwnd_, 33 /* DWMWA_WINDOW_CORNER_PREFERENCE */,
                              &roundPref, sizeof(roundPref));
      }
      SetWindowPos(hwnd_, flutterRootHwnd_, screenRect.left, screenRect.top,
                   screenRect.right - screenRect.left,
                   screenRect.bottom - screenRect.top,
                   SWP_NOACTIVATE | SWP_SHOWWINDOW | SWP_NOSENDCHANGING);
      lastPlacedRect_ = screenRect;
      lastPlacedValid_ = true;
    } else if (!IsWindowVisible(hwnd_)) {
      ShowWindow(hwnd_, SW_SHOWNA);
    }
  } else if (IsWindowVisible(hwnd_)) {
    SetWindowPos(hwnd_, flutterRootHwnd_, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_HIDEWINDOW |
                     SWP_NOSENDCHANGING);
  }
}

void OverlayHostWindow::SyncWindowPlacement() {
  ApplyPlacement();
}

bool OverlayHostWindow::isBelowHostZOrder() const {
  if (!hwnd_ || !flutterRootHwnd_) {
    return false;
  }
  HWND h = GetWindow(flutterRootHwnd_, GW_HWNDNEXT);
  for (int i = 0; i < 64 && h != nullptr; ++i) {
    if (h == hwnd_) {
      return true;
    }
    if (IsWindowVisible(h)) {
      return false;
    }
    h = GetWindow(h, GW_HWNDNEXT);
  }
  return false;
}

bool OverlayHostWindow::ApplyFrameAndScale(
    const Rect& frameDipsInView,
    double backingScale,
    DXGI_FORMAT videoFormat,
    DXGI_COLOR_SPACE_TYPE videoColorSpace,
    bool wantVisible,
    bool* outResized,
    const HdrOutputMetadata* hdrMeta,
    bool preferNativeViewRect) {
  if (!initialized_ || !hwnd_) {
    return false;
  }
  const double scale = backingScale > 0 ? backingScale : 1.0;
  const double logicalW = std::max(1.0, frameDipsInView.width);
  const double logicalH = std::max(1.0, frameDipsInView.height);
  scale_ = scale;
  frameDipsInView_ = frameDipsInView;
  wantVisible_ = wantVisible;
  preferNativeViewRect_ = preferNativeViewRect;

  uint32_t newPixelW = std::max(
      1u, static_cast<uint32_t>(std::lround(logicalW * scale)));
  uint32_t newPixelH = std::max(
      1u, static_cast<uint32_t>(std::lround(logicalH * scale)));
  RECT placedRect{};
  if (ComputeClampedScreenRect(&placedRect)) {
    newPixelW = static_cast<uint32_t>(std::max<LONG>(1, placedRect.right - placedRect.left));
    newPixelH = static_cast<uint32_t>(std::max<LONG>(1, placedRect.bottom - placedRect.top));
  }

  HdrOutputMetadata meta;
  if (hdrMeta) {
    meta = *hdrMeta;
  }
  const bool isHdr = videoColorSpace ==
                     DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020;
  if (!EnsureSwapChain(newPixelW, newPixelH, videoFormat, outResized)) {
    ApplyPlacement();
    return false;
  }
  if (!ApplyColorSpaceAndMetadata(videoColorSpace, isHdr, meta) && isHdr) {
    return false;
  }
  ApplyPlacement();
  return true;
}

bool OverlayHostWindow::EnsureSwapChain(uint32_t pixelWidth,
                                        uint32_t pixelHeight,
                                        DXGI_FORMAT videoFormat,
                                        bool* outResized) {
  bool resized = false;
  if (!videoSwapChain_ || currentVideoFormat_ != videoFormat) {
    if (!CreateVideoSwapChain(pixelWidth, pixelHeight, videoFormat)) {
      return false;
    }
    resized = true;
  } else {
    uint32_t curW = 0, curH = 0;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> backBuffer;
    if (FAILED(videoSwapChain_->GetBuffer(0, IID_PPV_ARGS(&backBuffer))) ||
        !backBuffer) {
      return false;
    }
    D3D11_TEXTURE2D_DESC desc{};
    backBuffer->GetDesc(&desc);
    curW = desc.Width;
    curH = desc.Height;
    backBuffer.Reset();
    if (curW != pixelWidth || curH != pixelHeight || !videoRtv_) {
      if (!ResizeVideoSwapChain(pixelWidth, pixelHeight, videoFormat)) {
        return false;
      }
      resized = true;
    }
  }
  pixelWidth_ = pixelWidth;
  pixelHeight_ = pixelHeight;
  if (outResized) {
    *outResized = resized;
  }
  return videoRtv_ != nullptr;
}

bool OverlayHostWindow::EnsureBackBufferRtv() {
  videoRtv_.Reset();
  Microsoft::WRL::ComPtr<ID3D11Texture2D> backBuffer;
  if (FAILED(videoSwapChain_->GetBuffer(0, IID_PPV_ARGS(&backBuffer))) ||
      !backBuffer ||
      FAILED(device_->CreateRenderTargetView(backBuffer.Get(), nullptr,
                                             &videoRtv_))) {
    return false;
  }
  return true;
}

void OverlayHostWindow::ReleaseComposition() {
  composed_ = false;
  if (target_) {
    target_->SetRoot(nullptr);
    composition_->Commit();
  }
  visual_.Reset();
  target_.Reset();
  composition_.Reset();
}

bool OverlayHostWindow::CreateHdrComposition(const DXGI_SWAP_CHAIN_DESC1& desc) {
  Microsoft::WRL::ComPtr<IDXGIDevice> dxgi;
  // An axis-aligned PQ visual can be promoted to an MPO plane whose scanout
  // loses HDR contrast. Keep DWM composition with a subpixel shear (0.216 px
  // at 2160p); the PQ texture and the SDR HWND path remain untouched.
  D2D_MATRIX_3X2_F matrix{};
  matrix._11 = matrix._22 = 1.0f;
  matrix._21 = 0.0001f;
  Microsoft::WRL::ComPtr<IDXGISwapChain1> chain;
  if (FAILED(device_.As(&dxgi)) ||
      FAILED(DCompositionCreateDevice(dxgi.Get(), IID_PPV_ARGS(&composition_))) ||
      FAILED(composition_->CreateTargetForHwnd(hwnd_, TRUE, &target_)) ||
      FAILED(composition_->CreateVisual(&visual_)) ||
      FAILED(dxgiFactory_->CreateSwapChainForComposition(
          device_.Get(), &desc, nullptr, &chain)) ||
      FAILED(visual_->SetTransform(matrix)) ||
      FAILED(visual_->SetContent(chain.Get())) ||
      FAILED(target_->SetRoot(visual_.Get())) || FAILED(composition_->Commit())) {
    ReleaseComposition();
    return false;
  }
  videoSwapChain_ = chain;
  composed_ = true;
  return true;
}

bool OverlayHostWindow::CreateVideoSwapChain(uint32_t pixelWidth,
                                             uint32_t pixelHeight,
                                             DXGI_FORMAT videoFormat) {
  ClearHdrMetadata();
  ReleaseComposition();
  videoRtv_.Reset();
  videoSwapChain_.Reset();

  DXGI_SWAP_CHAIN_DESC1 desc{};
  desc.Width = pixelWidth;
  desc.Height = pixelHeight;
  desc.Format = videoFormat;
  desc.SampleDesc.Count = 1;
  desc.SampleDesc.Quality = 0;
  desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
  desc.BufferCount = 2;
  desc.Scaling = DXGI_SCALING_STRETCH;
  desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
  desc.AlphaMode = DXGI_ALPHA_MODE_IGNORE;
  if (videoFormat == DXGI_FORMAT_R10G10B10A2_UNORM) {
    // Composition swap chains require FLIP_SEQUENTIAL and STRETCH.
    desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL;
    if (!CreateHdrComposition(desc)) return false;
  } else if (FAILED(dxgiFactory_->CreateSwapChainForHwnd(
                 device_.Get(), hwnd_, &desc, nullptr, nullptr,
                 &videoSwapChain_))) {
    return false;
  }
  currentVideoFormat_ = videoFormat;
  hasAppliedColorSpace_ = false;
  hasLastHdrMeta_ = false;
  return EnsureBackBufferRtv();
}

bool OverlayHostWindow::ResizeVideoSwapChain(uint32_t pixelWidth,
                                             uint32_t pixelHeight,
                                             DXGI_FORMAT videoFormat) {
  videoRtv_.Reset();
  // Do not call ResizeBuffers while holding references to backbuffer RTVs.
  const HRESULT hr = videoSwapChain_->ResizeBuffers(0, pixelWidth,
                                                     pixelHeight, videoFormat,
                                                     0);
  if (FAILED(hr)) {
    // Recreate the swapchain cleanly if the existing one cannot resize.
    return CreateVideoSwapChain(pixelWidth, pixelHeight, videoFormat);
  }
  currentVideoFormat_ = videoFormat;
  hasAppliedColorSpace_ = false;
  hasLastHdrMeta_ = false;
  return EnsureBackBufferRtv();
}

bool OverlayHostWindow::ApplyColorSpaceAndMetadata(
    DXGI_COLOR_SPACE_TYPE videoColorSpace,
    bool isHdr,
    const HdrOutputMetadata& hdrMeta) {
  if (!videoSwapChain_) {
    return false;
  }
  Microsoft::WRL::ComPtr<IDXGISwapChain3> sc3;
  if (FAILED(videoSwapChain_->QueryInterface(IID_PPV_ARGS(&sc3))) || !sc3) {
    return false;
  }
  HRESULT sr = S_OK;
  if (!hasAppliedColorSpace_ || currentVideoColorSpace_ != videoColorSpace) {
    UINT support = 0;
    checkColorSpaceHr_ = static_cast<long>(
        sc3->CheckColorSpaceSupport(videoColorSpace, &support));
    checkColorSpaceSupport_ = support;
    if (isHdr && (FAILED(checkColorSpaceHr_.load()) ||
                  !(support & DXGI_SWAP_CHAIN_COLOR_SPACE_SUPPORT_FLAG_PRESENT))) {
      colorSpaceHr_ = DXGI_ERROR_UNSUPPORTED;
      return false;
    }
    sr = sc3->SetColorSpace1(videoColorSpace);
    colorSpaceHr_ = static_cast<long>(sr);
    if (SUCCEEDED(sr)) {
      appliedColorSpace_ = static_cast<long>(videoColorSpace);
      currentVideoColorSpace_ = videoColorSpace;
      hasAppliedColorSpace_ = true;
    }
  } else {
    sr = (colorSpaceHr_ == 0) ? S_OK : S_FALSE;
    appliedColorSpace_ = static_cast<long>(videoColorSpace);
  }

  Microsoft::WRL::ComPtr<IDXGISwapChain4> sc4;
  if (SUCCEEDED(videoSwapChain_->QueryInterface(IID_PPV_ARGS(&sc4))) && sc4) {
    if (isHdr) {
      const bool metaChanged = !hasLastHdrMeta_ ||
          lastHdrMeta_.maxMasteringLuminance != hdrMeta.maxMasteringLuminance ||
          lastHdrMeta_.minMasteringLuminance != hdrMeta.minMasteringLuminance ||
          lastHdrMeta_.maxCll != hdrMeta.maxCll ||
          lastHdrMeta_.maxFall != hdrMeta.maxFall;
      if (!hdrMetaActive_ || metaChanged) {
        DXGI_HDR_METADATA_HDR10 meta{};
        meta.RedPrimary[0] = 35400;
        meta.RedPrimary[1] = 14600;
        meta.GreenPrimary[0] = 8500;
        meta.GreenPrimary[1] = 39850;
        meta.BluePrimary[0] = 6550;
        meta.BluePrimary[1] = 2300;
        meta.WhitePoint[0] = 15635;
        meta.WhitePoint[1] = 16450;
        meta.MaxMasteringLuminance = hdrMeta.maxMasteringLuminance;
        meta.MinMasteringLuminance = hdrMeta.minMasteringLuminance;
        meta.MaxContentLightLevel = hdrMeta.maxCll;
        meta.MaxFrameAverageLightLevel = hdrMeta.maxFall;
        hdrMetaSetHr_ = static_cast<long>(
            sc4->SetHDRMetaData(DXGI_HDR_METADATA_TYPE_HDR10, sizeof(meta),
                                &meta));
        hdrMetaActive_ = hdrMetaSetHr_ == 0;
        hdrMasteringPeak_ = hdrMetaActive_ ? meta.MaxMasteringLuminance : 0;
        hdrMaxCll_ = hdrMetaActive_ ? meta.MaxContentLightLevel : 0;
        hdrMaxFall_ = hdrMetaActive_ ? meta.MaxFrameAverageLightLevel : 0;
        lastHdrMeta_ = hdrMeta;
        hasLastHdrMeta_ = true;
      }
    } else if (hdrMetaActive_) {
      ClearHdrMetadata();
    }
  }
  return SUCCEEDED(sr);
}

void OverlayHostWindow::SetWindowVisibleSync(bool visible) {
  if (!hwnd_) {
    return;
  }
  if (visible && wantVisible_) {
    SetWindowPos(hwnd_, flutterRootHwnd_, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW |
                     SWP_NOSENDCHANGING);
  } else {
    ShowWindow(hwnd_, SW_HIDE);
  }
}

HRESULT OverlayHostWindow::Present() {
  if (!videoSwapChain_) {
    return E_FAIL;
  }
  const HRESULT hr = videoSwapChain_->Present(0, DXGI_PRESENT_DO_NOT_WAIT);
  presentHr_ = static_cast<long>(hr);
  return hr;
}

}  // namespace composition
}  // namespace media_kit_video
