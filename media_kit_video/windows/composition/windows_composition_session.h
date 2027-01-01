// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.
#ifndef MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_WINDOWS_COMPOSITION_SESSION_H_
#define MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_WINDOWS_COMPOSITION_SESSION_H_

#include <Windows.h>
#include <client.h>
#include <dxgi1_5.h>
#include <dxgi1_6.h>
#include <render.h>
#include <render_d3d11.h>

#include <atomic>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <vector>

#include "blur_preview.h"
#include "composition_wire.h"
#include "display_color_policy.h"
#include "overlay_host_window.h"
#include "overlay_timeline.h"
#include "quad_renderer.h"
#include "text_rasterizer.h"

namespace media_kit_video {
namespace composition {

struct SessionOptions {
  std::string presentation = "auto";
  std::string renderer = "auto";  // auto | gpuNext | gpu
  std::string graphics = "auto";  // auto | d3d11 (openGL/software unsupported)
  std::string range = "auto";      // auto | forceSdr | preferHdr
  bool allowTextureFallback = true;
  bool allowGpuRendererRetry = true;

  static SessionOptions fromMap(const Map& dict) {
    SessionOptions o;
    if (auto v = StrOpt(Find(dict, "presentation"))) o.presentation = *v;
    if (auto v = StrOpt(Find(dict, "renderer"))) o.renderer = *v;
    if (auto v = StrOpt(Find(dict, "graphics"))) o.graphics = *v;
    if (auto v = StrOpt(Find(dict, "range"))) o.range = *v;
    if (auto v = BoolOpt(Find(dict, "allowTextureFallback"))) {
      o.allowTextureFallback = *v;
    }
    if (auto v = BoolOpt(Find(dict, "allowGpuRendererRetry"))) {
      o.allowGpuRendererRetry = *v;
    }
    return o;
  }
};

struct SessionCallbacks {
  // Thread-safe: registry serializes event delivery onto the main thread.
  std::function<void(const std::string& hostId,
                     int64_t bindingId,
                     int64_t outputEpoch,
                     int64_t mediaGen,
                     int64_t timelineGen,
                     const std::string& eventName,
                     const Map& payload)> emitEvent;
  std::function<void(std::function<void()> task)> postToMain;
  // Called on main thread to apply/remove root window transparency.
  std::function<void(const std::string& hostId, bool active)>
      onNativePresentationChanged;
};

enum class SessionState {
  preparing,
  creatingContext,
  ready,
  failed,
  cancelled,
  released,
};

class WindowsCompositionSession
    : public std::enable_shared_from_this<WindowsCompositionSession> {
 public:
  WindowsCompositionSession(std::string hostId,
                            int64_t attemptId,
                            int64_t bindingId,
                            int64_t outputEpoch,
                            int64_t mpvHandleValue,
                            SessionOptions options,
                            HWND rootHwnd,
                            HWND viewHwnd,
                            flutter::TextureRegistrar* textureRegistrar,
                            SessionCallbacks callbacks);
  ~WindowsCompositionSession();

  WindowsCompositionSession(const WindowsCompositionSession&) = delete;
  WindowsCompositionSession& operator=(const WindowsCompositionSession&) =
      delete;

  void Start();
  void Release();
  void cancelPrepareMainThread();

  int64_t attemptId() const { return attemptId_; }
  int64_t bindingId() const { return bindingId_; }
  int64_t outputEpoch() const { return outputEpoch_; }
  int64_t mpvHandleValue() const { return mpvHandleValue_; }
  SessionState state() const;
  bool supportsGraphics() const;

  Map beginMedia(int64_t mediaGen, int64_t requestToken);
  Map resetTimeline(int64_t timelineGen,
                    const std::string& reason,
                    int64_t targetUs);
  Map setViewport(int64_t revision,
                  const std::string& fit,
                  std::optional<double> aspectOverride,
                  double safeTop,
                  double safeRight,
                  double safeBottom,
                  double safeLeft);
  Map setClock(int64_t positionUs,
               double rate,
               bool playing,
               bool buffering,
               std::optional<int64_t> timelineGen);
  Map setSubtitle(int64_t trackId,
                  int64_t revision,
                  const std::string& owner,
                  const std::vector<std::string>& lines,
                  const Map& style,
                  bool visible);
  Map appendDanmaku(int64_t batchId,
                    int64_t fromUs,
                    int64_t toUs,
                    const std::vector<DanmakuItem>& items,
                    std::optional<int64_t> timelineGen);
  Map setOverlayOptions(int64_t revision, const OverlayOptions& options);
  Map setColor(int64_t revision,
               const std::string& range,
               bool forceSdr,
               const std::string& sourceTransfer,
               const std::string& sourcePrimaries);

  Map statusWire() const;
  Map geometryWire() const;
  Map snapshotWire(bool resetOverlayPerf, int64_t lastEventSeq) const;

  // Called on main thread from windows_overlay/v1 setOverlayFrame.
  void updateOverlayFrame(const Rect& frameDipsInView);
  void setBlurPreviewEnabled(bool enabled);
  bool blurPreviewEnabled() const;
  Map diagnosticsMap() const;
  void wakeRenderThreadFromMainThread();
  void failImmediatelyOnMainThread(const std::string& reason);

  static double MonotonicSecondsNow();

 private:
  void RenderThreadMain();
  bool CreateMpvRenderContext(std::string* outActiveRenderer);
  void ReleaseMpvRenderContextOnRenderThread();
  bool EnsureVideoTexture(uint32_t pixelWidth,
                          uint32_t pixelHeight,
                          DXGI_FORMAT format);
  Map overlayPerfWire(bool reset) const;
  void recordOverlayPerf(size_t quads, double totalMs);

  void recomputeGeometryLocked();
  Map geometryWireLocked() const;
  Map statusWireLocked() const;
  void ApplyColorOnMainThread(bool force);
  bool QueryDisplayCapability(bool forceRefresh, bool* hasAdvancedColor,
                              int* peakNits);
  bool QueryMonitorDesc1(HMONITOR targetMon, DXGI_OUTPUT_DESC1* outDesc1);
  void RefreshMpvMetadataOnMainThread();
  void SampleVideoTextureOnRenderThread(uint32_t pixelW, uint32_t pixelH);
  void emitOnMain(const std::string& eventName, const Map& payload);
  void emitStatusOnMain();

  static void WINAPI UpdateCallbackTrampoline(void* ctx);
  void OnMpvRenderUpdate();

  const std::string hostId_;
  const int64_t attemptId_;
  const int64_t bindingId_;
  const int64_t outputEpoch_;
  const int64_t mpvHandleValue_;
  mpv_handle* mpv_ = nullptr;
  const SessionOptions options_;
  HWND rootHwnd_ = nullptr;
  HWND viewHwnd_ = nullptr;
  flutter::TextureRegistrar* textureRegistrar_ = nullptr;
  SessionCallbacks callbacks_;

  OverlayTimeline timeline_;
  mutable std::mutex stateMutex_;
  SessionState state_ = SessionState::preparing;
  std::string fallbackReason_;
  std::string activeRenderer_;
  std::string overlayOwner_ = "nativeText";
  int64_t mediaGen_ = 0;
  int64_t timelineGen_ = 0;
  int64_t firstFrameEmittedGen_ = 0;
  int64_t firstFrameTaskPostedGen_ = -1;

  Rect overlayFrameDipsInView_;  // Logical rect inside Flutter view client.
  bool hasOverlayFrame_ = false;
  bool overlaySurfaceVisible_ = false;  // Guarded by stateMutex_.
  double fallbackViewLogicalWidth_ = 1280;
  double fallbackViewLogicalHeight_ = 720;

  std::string viewportFit_ = "contain";
  std::optional<double> aspectOverride_;
  double safeTop_ = 0;
  double safeRight_ = 0;
  double safeBottom_ = 0;
  double safeLeft_ = 0;
  int64_t viewportRevision_ = 0;
  int64_t geometryRevision_ = 1;
  CompositionGeometry geometry_;

  int64_t mediaVideoW_ = 0;
  int64_t mediaVideoH_ = 0;
  double sourceAspectRatio_ = 0;
  std::string sourceTransfer_;
  std::string sourcePrimaries_;

  int64_t colorRevision_ = 0;
  int64_t appliedColorRevision_ = 0;
  int64_t lastOverlayOptionsRevision_ = 0;
  ColorIntent colorIntent_;
  std::string outputTransfer_ = "srgb";
  std::string outputPrimaries_ = "bt.709";
  bool previewEnabled_ = false;

  // Cross-thread atomics (never hold stateMutex_ around waits or mpv calls).
  std::atomic<bool> stopRequested_{false};
  std::atomic<bool> released_{false};
  std::atomic<bool> renderUpdatePending_{false};
  std::atomic<bool> forceRedraw_{true};
  std::atomic<bool> overlayDirty_{true};
  std::atomic<bool> previewEnabledAtomic_{false};
  std::atomic<bool> contextCreated_{false};
  std::atomic<bool> overlayWindowVisible_{false};
  std::atomic<HWND> overlayHwnd_{nullptr};
  std::atomic<int64_t> blurPreviewTextureId_{-1};
  HANDLE wakeEvent_ = nullptr;

  std::thread renderThread_;

  std::atomic<int64_t> metadataRefreshCount_{0};
  std::atomic<int64_t> renderAttemptCount_{0};
  std::atomic<int> lastRenderStatus_{-999};
  std::atomic<uint32_t> texSampleCorner_{0};
  std::atomic<uint32_t> texSampleCenter_{0};
  std::atomic<uint32_t> bbSampleCenter_{0};
  std::string lastRawW_;
  std::string lastRawH_;
  std::atomic<int64_t> lastDisplayColorSpace_{0};
  std::atomic<bool> lastDisplayHasAC_{false};
  std::atomic<bool> hdrUnavailable_{false};
  std::atomic<float> displayMaxLumNits_{0.0f};
  std::atomic<float> displayMinLumNits_{0.0f};
  std::atomic<int> streamMaxCll_{0};
  std::atomic<int> streamMaxFall_{0};
  std::atomic<int> streamMaxLumNits_{0};
  Microsoft::WRL::ComPtr<ID3D11Texture2D> stagingTex1x1_;

  // Render-thread-only objects (never touched by main thread after creation).
  Microsoft::WRL::ComPtr<ID3D11Device> device_;
  Microsoft::WRL::ComPtr<ID3D11DeviceContext> deviceContext_;
  mpv_render_context* renderContext_ = nullptr;
  std::unique_ptr<OverlayHostWindow> hostWindow_;
  std::unique_ptr<TextRasterizer> textRasterizer_;
  std::unique_ptr<QuadRenderer> quadRenderer_;
  std::unique_ptr<BlurPreview> blurPreview_;
  Microsoft::WRL::ComPtr<ID3D11Texture2D> videoTexture_;
  Microsoft::WRL::ComPtr<ID3D11RenderTargetView> videoTextureRtv_;
  Microsoft::WRL::ComPtr<ID3D11ShaderResourceView> videoTextureSrv_;
  uint32_t videoTextureW_ = 0;
  uint32_t videoTextureH_ = 0;
  DXGI_FORMAT videoTextureFormat_ = DXGI_FORMAT_B8G8R8A8_UNORM;
  int64_t lastClearedMediaGen_ = 0;
  bool lastOverlayHadContent_ = false;
  double perfWindowStartSec_ = 0;

  struct OverlayPerfCounters {
    uint64_t drawCount = 0;
    double totalMs = 0;
    double maxMs = 0;
    double totalQuads = 0;
    int maxQuads = 0;
  };
  mutable std::mutex perfMutex_;
  mutable OverlayPerfCounters overlayPerf_;
  mutable double perfWindowStartForSummary_ = 0;

  // Serializes fresh-factory DXGI monitor queries from render/main threads.
  std::mutex displayQueryMutex_;
  HMONITOR lastQueriedHmon_ = nullptr;  // Render thread only.
  int64_t lastQueriedMonitorCs_ = -1;  // Render thread only.
  int lastQueriedPeakNits_ = 0;       // Render thread only.
};

}  // namespace composition
}  // namespace media_kit_video

#endif  // MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_WINDOWS_COMPOSITION_SESSION_H_
