// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.
#include "windows_composition_session.h"

#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <utility>

namespace media_kit_video {
namespace composition {

namespace {

std::string GetMpvStringProp(mpv_handle* mpv, const char* name) {
  if (!mpv) {
    return std::string();
  }
  char* raw = mpv_get_property_string(mpv, name);
  if (!raw) {
    return std::string();
  }
  std::string value(raw);
  mpv_free(raw);
  return value;
}

bool SetMpvStringProp(mpv_handle* mpv, const char* name, const std::string& value) {
  if (!mpv) {
    return false;
  }
  return mpv_set_property_string(mpv, name, value.c_str()) >= 0;
}

int ReadLuminance(mpv_handle* mpv, const char* property) {
  double nits = 0;
  if (mpv_get_property(mpv, property, MPV_FORMAT_DOUBLE, &nits) < 0 ||
      !std::isfinite(nits) || nits <= 0 || nits > 10000) {
    return 0;
  }
  return static_cast<int>(std::lround(nits));
}

int64_t ParseInt64Safe(const std::string& text, int64_t fallback = 0) {
  if (text.empty()) {
    return fallback;
  }
  char* end = nullptr;
  const long long v = std::strtoll(text.c_str(), &end, 10);
  if (end == text.c_str()) {
    return fallback;
  }
  return static_cast<int64_t>(v);
}

const char* SessionWireState(SessionState state) {
  switch (state) {
    case SessionState::ready:
      return "nativeReady";
    case SessionState::failed:
      return "unavailable";
    case SessionState::cancelled:
    case SessionState::released:
      return "textureFallback";
    default:
      return "initializing";
  }
}

std::string NormalizeTransferString(std::string value) {
  for (char& c : value) {
    if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
  }
  return value;
}

std::string NormalizePrimariesString(std::string value) {
  for (char& c : value) {
    if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
  }
  if (value == "bt2020") return "bt.2020";
  if (value == "bt709") return "bt.709";
  return value;
}

}  // namespace

WindowsCompositionSession::WindowsCompositionSession(
    std::string hostId,
    int64_t attemptId,
    int64_t bindingId,
    int64_t outputEpoch,
    int64_t mpvHandleValue,
    SessionOptions options,
    HWND rootHwnd,
    HWND viewHwnd,
    flutter::TextureRegistrar* textureRegistrar,
    SessionCallbacks callbacks)
    : hostId_(std::move(hostId)),
      attemptId_(attemptId),
      bindingId_(bindingId),
      outputEpoch_(outputEpoch),
      mpvHandleValue_(mpvHandleValue),
      mpv_(reinterpret_cast<mpv_handle*>(mpvHandleValue)),
      options_(std::move(options)),
      rootHwnd_(rootHwnd),
      viewHwnd_(viewHwnd),
      textureRegistrar_(textureRegistrar),
      callbacks_(std::move(callbacks)) {
  colorIntent_.range = options_.range;
  wakeEvent_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
  perfWindowStartForSummary_ = MonotonicSecondsNow();

  RECT clientRect = {};
  if (viewHwnd_ && GetClientRect(viewHwnd_, &clientRect)) {
    const UINT dpi = GetDpiForWindow(viewHwnd_);
    const double scale = dpi > 0 ? static_cast<double>(dpi) / 96.0 : 1.0;
    if (clientRect.right - clientRect.left > 0) {
      fallbackViewLogicalWidth_ =
          static_cast<double>(clientRect.right - clientRect.left) / scale;
    }
    if (clientRect.bottom - clientRect.top > 0) {
      fallbackViewLogicalHeight_ =
          static_cast<double>(clientRect.bottom - clientRect.top) / scale;
    }
  }
  recomputeGeometryLocked();
}

WindowsCompositionSession::~WindowsCompositionSession() {
  Release();
  if (wakeEvent_) {
    CloseHandle(wakeEvent_);
    wakeEvent_ = nullptr;
  }
}

double WindowsCompositionSession::MonotonicSecondsNow() {
  const auto now = std::chrono::steady_clock::now().time_since_epoch();
  return std::chrono::duration<double>(now).count();
}

SessionState WindowsCompositionSession::state() const {
  std::lock_guard<std::mutex> lock(stateMutex_);
  return state_;
}

bool WindowsCompositionSession::supportsGraphics() const {
  return options_.graphics == "auto" || options_.graphics == "d3d11";
}

void WindowsCompositionSession::Start() {
  {
    std::lock_guard<std::mutex> lock(stateMutex_);
    state_ = SessionState::creatingContext;
  }
  std::shared_ptr<WindowsCompositionSession> selfKeepAlive =
      shared_from_this();
  renderThread_ = std::thread([selfKeepAlive]() mutable {
    selfKeepAlive->RenderThreadMain();
  });
}

void WindowsCompositionSession::cancelPrepareMainThread() { Release(); }

void WindowsCompositionSession::Release() {
  {
    std::lock_guard<std::mutex> lock(stateMutex_);
    if (released_.load()) {
      return;
    }
    released_.store(true);
    stopRequested_.store(true);
    state_ = SessionState::released;
  }
  overlayWindowVisible_.store(false);
  if (wakeEvent_) {
    SetEvent(wakeEvent_);
  }

  HWND hwnd = overlayHwnd_.load(std::memory_order_acquire);
  if (hwnd) {
    ShowWindow(hwnd, SW_HIDE);
  }

  if (renderThread_.joinable()) {
    if (renderThread_.get_id() == std::this_thread::get_id()) {
      renderThread_.detach();
    } else {
      renderThread_.join();
    }
  }
  overlayHwnd_.store(nullptr, std::memory_order_release);

  if (callbacks_.onNativePresentationChanged) {
    callbacks_.onNativePresentationChanged(hostId_, false);
  }
}

void WindowsCompositionSession::recomputeGeometryLocked() {
  const double logicalW = overlayFrameDipsInView_.width > 0
                              ? overlayFrameDipsInView_.width
                              : fallbackViewLogicalWidth_;
  const double logicalH = overlayFrameDipsInView_.height > 0
                              ? overlayFrameDipsInView_.height
                              : fallbackViewLogicalHeight_;
  double ratio = aspectOverride_.value_or(0.0);
  if (ratio <= 0) {
    ratio = sourceAspectRatio_ > 0 ? sourceAspectRatio_ : (16.0 / 9.0);
  }
  geometry_ = CompositionGeometry::compute(
      logicalW, logicalH, ratio, viewportFit_, geometryRevision_, safeTop_,
      safeRight_, safeBottom_, safeLeft_);
}

Map WindowsCompositionSession::geometryWireLocked() const {
  Map map;
  map[Value("revision")] = MakeInt(geometry_.revision);
  map[Value("contentRect")] = RectToWire(geometry_.contentRect);
  map[Value("visibleRect")] = RectToWire(geometry_.visibleRect);
  return map;
}

Map WindowsCompositionSession::geometryWire() const {
  std::lock_guard<std::mutex> lock(stateMutex_);
  return geometryWireLocked();
}

Map WindowsCompositionSession::statusWireLocked() const {
  Map capabilities;
  capabilities[Value("appKitView")] = Value(false);
  capabilities[Value("openGL")] = Value(false);
  capabilities[Value("gpuNext")] = Value(activeRenderer_ == "gpu-next");
  capabilities[Value("pq")] = Value(outputTransfer_ == "pq");
  capabilities[Value("evidence")] = Value("initialized");
  capabilities[Value("d3d11")] = Value(contextCreated_.load());
  capabilities[Value("overlayWindow")] = Value(true);

  Map wire;
  wire[Value("state")] = Value(SessionWireState(state_));
  wire[Value("nativeReady")] = Value(state_ == SessionState::ready);
  wire[Value("requestedRenderer")] = Value(options_.renderer);
  wire[Value("activeHost")] =
      Value(state_ == SessionState::ready ? "overlayWindow" : "none");
  wire[Value("graphics")] = Value("d3d11");
  wire[Value("surfaceFormat")] =
      Value(outputTransfer_ == "pq" ? "R10G10B10A2" : "B8G8R8A8");
  wire[Value("colorRevision")] = MakeInt(appliedColorRevision_);
  wire[Value("overlayOwner")] = Value(overlayOwner_);
  wire[Value("capabilities")] = capabilities;
  wire[Value("mediaGen")] = MakeInt(mediaGen_);
  wire[Value("timelineGen")] = MakeInt(timelineGen_);
  wire[Value("outputEpoch")] = MakeInt(outputEpoch_);
  wire[Value("bindingId")] = MakeInt(bindingId_);
  if (!activeRenderer_.empty()) {
    wire[Value("activeRenderer")] = Value(activeRenderer_);
  }
  wire[Value("outputTransfer")] = Value(outputTransfer_);
  wire[Value("primaries")] = Value(outputPrimaries_);
  if (!sourceTransfer_.empty()) {
    wire[Value("inputTransfer")] = Value(sourceTransfer_);
  }
  wire[Value("blurPreviewTextureId")] =
      MakeInt(blurPreviewTextureId_.load(std::memory_order_acquire));
  if (!fallbackReason_.empty()) {
    wire[Value("fallbackReason")] = Value(fallbackReason_);
  }
  return wire;
}

Map WindowsCompositionSession::statusWire() const {
  std::lock_guard<std::mutex> lock(stateMutex_);
  return statusWireLocked();
}

Map WindowsCompositionSession::overlayPerfWire(bool reset) const {
  std::lock_guard<std::mutex> perfLock(perfMutex_);
  const double now = MonotonicSecondsNow();
  const double windowSeconds =
      std::max(0.0, now - perfWindowStartForSummary_);
  const auto& c = overlayPerf_;
  Map out;
  out[Value("renderer")] = Value("d3d11");
  out[Value("windowSeconds")] = Value(windowSeconds);
  out[Value("drawCount")] = MakeInt(static_cast<int64_t>(c.drawCount));
  out[Value("drawsPerSecond")] =
      Value(windowSeconds > 0.05 ? static_cast<double>(c.drawCount) / windowSeconds
                                 : 0.0);
  out[Value("averageDrawMs")] =
      Value(c.drawCount > 0 ? c.totalMs / static_cast<double>(c.drawCount) : 0.0);
  out[Value("maxDrawMs")] = Value(c.maxMs);
  out[Value("averageQuads")] =
      Value(c.drawCount > 0 ? c.totalQuads / static_cast<double>(c.drawCount) : 0.0);
  out[Value("maxQuads")] = MakeInt(c.maxQuads);
  if (reset) {
    overlayPerf_ = OverlayPerfCounters();
    perfWindowStartForSummary_ = now;
  }
  return out;
}

void WindowsCompositionSession::recordOverlayPerf(size_t quads, double totalMs) {
  std::lock_guard<std::mutex> perfLock(perfMutex_);
  overlayPerf_.drawCount += 1;
  overlayPerf_.totalMs += totalMs;
  overlayPerf_.maxMs = std::max(overlayPerf_.maxMs, totalMs);
  overlayPerf_.totalQuads += static_cast<double>(quads);
  overlayPerf_.maxQuads =
      std::max(overlayPerf_.maxQuads, static_cast<int>(quads));
}

Map WindowsCompositionSession::snapshotWire(bool resetOverlayPerf,
                                           int64_t lastEventSeq) const {
  Map perf = overlayPerfWire(resetOverlayPerf);
  const OverlayOptions options = timeline_.options();
  const OverlayDanmakuDebugSnapshot snap =
      timeline_.debugSnapshot(MonotonicSecondsNow());
  std::lock_guard<std::mutex> lock(stateMutex_);
  Map wire = statusWireLocked();
  wire[Value("v")] = MakeInt(1);
  wire[Value("hostId")] = Value(hostId_);
  wire[Value("lastEventSeq")] = MakeInt(lastEventSeq);
  wire[Value("geometry")] = geometryWireLocked();
  const double logicalW = overlayFrameDipsInView_.width > 0
                              ? overlayFrameDipsInView_.width
                              : fallbackViewLogicalWidth_;
  const double logicalH = overlayFrameDipsInView_.height > 0
                              ? overlayFrameDipsInView_.height
                              : fallbackViewLogicalHeight_;
  const UINT dpi = rootHwnd_ ? GetDpiForWindow(rootHwnd_) : 96;
  const double scale = dpi > 0 ? static_cast<double>(dpi) / 96.0 : 1.0;
  wire[Value("viewportWidth")] = Value(logicalW);
  wire[Value("viewportHeight")] = Value(logicalH);
  wire[Value("backingScale")] = Value(scale);
  wire[Value("pixelWidth")] =
      MakeInt(static_cast<int64_t>(std::lround(logicalW * scale)));
  wire[Value("pixelHeight")] =
      MakeInt(static_cast<int64_t>(std::lround(logicalH * scale)));
  wire[Value("status")] = statusWireLocked();
  Map overlay;
  overlay[Value("positionUs")] = MakeInt(snap.positionUs);
  overlay[Value("wallUs")] = MakeInt(snap.wallUs);
  overlay[Value("activeCount")] = MakeInt(snap.activeCount);
  overlay[Value("pendingCount")] = MakeInt(snap.pendingCount);
  overlay[Value("droppedCount")] = MakeInt(snap.droppedCount);
  overlay[Value("visible")] = Value(snap.visible);
  overlay[Value("timelineGeneration")] =
      MakeInt(timeline_.timelineGeneration());
  overlay[Value("area")] = Value(options.area);
  overlay[Value("opacity")] = Value(options.opacity);
  overlay[Value("fontSize")] = Value(options.fontSize);
  overlay[Value("fontFamily")] = Value(options.fontFamily);
  overlay[Value("durationUs")] = MakeInt(options.durationUs);
  overlay[Value("staticDurationUs")] = MakeInt(options.staticDurationUs);
  overlay[Value("lastFrameCostMs")] = Value(snap.lastFrameCostMs);
  overlay[Value("averageFrameCostMs")] = Value(snap.averageFrameCostMs);
  overlay[Value("maxFrameCostMs")] = Value(snap.maxFrameCostMs);
  overlay[Value("lastAdvanceDeltaMs")] = Value(snap.lastAdvanceDeltaMs);
  overlay[Value("drawCount")] = MakeInt(static_cast<int64_t>(snap.drawCount));
  overlay[Value("areaWidth")] = Value(snap.areaWidth);
  overlay[Value("areaHeight")] = Value(snap.areaHeight);
  std::vector<Value> placements;
  placements.reserve(snap.placements.size());
  for (const auto& p : snap.placements) {
    Map item;
    item[Value("id")] = MakeInt(p.item.id);
    item[Value("kind")] = Value(DanmakuKindToString(p.item.kind));
    item[Value("text")] = Value(p.item.text);
    item[Value("startUs")] = MakeInt(p.item.startUs);
    item[Value("x")] = Value(p.x);
    item[Value("y")] = Value(p.y);
    item[Value("width")] = Value(p.width);
    item[Value("height")] = Value(p.height);
    item[Value("lane")] = MakeInt(p.lane);
    placements.emplace_back(item);
  }
  overlay[Value("placements")] = Value(placements);
  wire[Value("overlay")] = overlay;
  wire[Value("overlayPerf")] = perf;
  return wire;
}

Map WindowsCompositionSession::beginMedia(int64_t mediaGen,
                                        int64_t requestToken) {
  (void)requestToken;
  {
    std::lock_guard<std::mutex> lock(stateMutex_);
    if (mediaGen <= mediaGen_) {
      return AckMap("stale");
    }
    mediaGen_ = mediaGen;
    timelineGen_ = 0;
    firstFrameEmittedGen_ = 0;
    mediaVideoW_ = 0;
    mediaVideoH_ = 0;
    sourceTransfer_.clear();
    sourcePrimaries_.clear();
    streamMaxLumNits_ = 0;
    streamMaxCll_ = 0;
    streamMaxFall_ = 0;
    if (colorRevision_ > 0) {
      appliedColorRevision_ = 0;
    }
  }
  timeline_.beginMedia();
  forceRedraw_.store(true);
  overlayDirty_.store(true);
  if (wakeEvent_) SetEvent(wakeEvent_);
  ApplyColorOnMainThread(false);
  return AckMap("accepted");
}

Map WindowsCompositionSession::resetTimeline(int64_t timelineGen,
                                            const std::string& reason,
                                            int64_t targetUs) {
  {
    std::lock_guard<std::mutex> lock(stateMutex_);
    if (timelineGen <= timelineGen_) {
      return AckMap("stale");
    }
    if (targetUs < 0) {
      return AckMap("invalid");
    }
    timelineGen_ = timelineGen;
  }
  timeline_.reset(reason, targetUs, timelineGen, MonotonicSecondsNow());
  forceRedraw_.store(true);
  overlayDirty_.store(true);
  if (wakeEvent_) SetEvent(wakeEvent_);
  return AckMap("accepted");
}

Map WindowsCompositionSession::setViewport(int64_t revision,
                                          const std::string& fit,
                                          std::optional<double> aspectOverride,
                                          double safeTop,
                                          double safeRight,
                                          double safeBottom,
                                          double safeLeft) {
  std::optional<double> aspectToApply;
  Map reply = AckMap("accepted");
  {
    std::lock_guard<std::mutex> lock(stateMutex_);
    if (revision <= viewportRevision_) {
      return AckMap("stale");
    }
    if ((fit != "contain" && fit != "cover" && fit != "fill") ||
        !std::isfinite(safeTop) || !std::isfinite(safeRight) ||
        !std::isfinite(safeBottom) || !std::isfinite(safeLeft)) {
      return AckMap("invalid");
    }
    if (aspectOverride.has_value() &&
        (!std::isfinite(*aspectOverride) || *aspectOverride <= 0)) {
      return AckMap("invalid");
    }
    viewportRevision_ = revision;
    const bool unchanged =
        viewportFit_ == fit && aspectOverride_ == aspectOverride &&
        safeTop_ == safeTop && safeRight_ == safeRight &&
        safeBottom_ == safeBottom && safeLeft_ == safeLeft;
    if (unchanged) {
      reply[Value("geometry")] = geometryWireLocked();
      return reply;
    }
    viewportFit_ = fit;
    aspectOverride_ = aspectOverride;
    safeTop_ = safeTop;
    safeRight_ = safeRight;
    safeBottom_ = safeBottom;
    safeLeft_ = safeLeft;
    geometryRevision_ += 1;
    recomputeGeometryLocked();
    reply[Value("geometry")] = geometryWireLocked();
    aspectToApply = aspectOverride;
  }
  if (aspectToApply.has_value()) {
    char buf[64];
    std::snprintf(buf, sizeof(buf), "%.6f", *aspectToApply);
    SetMpvStringProp(mpv_, "video-aspect-override", buf);
  }
  forceRedraw_.store(true);
  overlayDirty_.store(true);
  if (wakeEvent_) SetEvent(wakeEvent_);
  return reply;
}

Map WindowsCompositionSession::setClock(int64_t positionUs,
                                        double rate,
                                        bool playing,
                                        bool buffering,
                                        std::optional<int64_t> timelineGen) {
  {
    std::lock_guard<std::mutex> lock(stateMutex_);
    if (timelineGen.has_value() && *timelineGen != timelineGen_) {
      return AckMap("stale");
    }
    if (!std::isfinite(rate) || rate <= 0) {
      return AckMap("invalid");
    }
  }
  timeline_.setClock(positionUs, rate, playing, buffering,
                     MonotonicSecondsNow());
  overlayDirty_.store(true);
  if (wakeEvent_) SetEvent(wakeEvent_);
  return AckMap("accepted");
}

Map WindowsCompositionSession::setSubtitle(
    int64_t trackId,
    int64_t revision,
    const std::string& owner,
    const std::vector<std::string>& lines,
    const Map& style,
    bool visible) {
  SubtitleSnapshot snapshot;
  snapshot.owner = owner;
  snapshot.trackId = trackId;
  snapshot.revision = revision;
  snapshot.lines = lines;
  snapshot.fontFamily =
      StrOpt(Find(style, "fontFamily")).value_or("PingFang SC");
  snapshot.fontSize = DoubleOpt(Find(style, "fontSize")).value_or(24);
  snapshot.lineHeight = DoubleOpt(Find(style, "lineHeight")).value_or(1.35);
  snapshot.bottomInset = DoubleOpt(Find(style, "bottomInset")).value_or(40);
  snapshot.horizontalInset =
      DoubleOpt(Find(style, "horizontalInset")).value_or(24);
  snapshot.textColorArgb = static_cast<uint32_t>(
      IntOpt(Find(style, "colorArgb"), 0, 0xFFFFFFFF).value_or(0xFFFFFFFF));
  snapshot.visible = visible;

  timeline_.setSubtitle(snapshot);
  {
    std::lock_guard<std::mutex> lock(stateMutex_);
    overlayOwner_ = owner;
  }
  overlayDirty_.store(true);
  if (wakeEvent_) SetEvent(wakeEvent_);
  return AckMap("accepted");
}

Map WindowsCompositionSession::appendDanmaku(
    int64_t batchId,
    int64_t fromUs,
    int64_t toUs,
    const std::vector<DanmakuItem>& items,
    std::optional<int64_t> timelineGen) {
  {
    std::lock_guard<std::mutex> lock(stateMutex_);
    if (timelineGen.has_value() && *timelineGen != timelineGen_) {
      return AckMap("stale");
    }
  }
  const auto accepted = timeline_.appendDanmaku(batchId, fromUs, toUs, items,
                                                MonotonicSecondsNow());
  if (!accepted.has_value()) {
    return AckMap("busy");
  }
  overlayDirty_.store(true);
  if (wakeEvent_) SetEvent(wakeEvent_);
  Map reply = AckMap("accepted");
  reply[Value("acceptedThroughUs")] = MakeInt(*accepted);
  return reply;
}

Map WindowsCompositionSession::setOverlayOptions(
    int64_t revision,
    const OverlayOptions& options) {
  if (revision <= 0 || revision <= lastOverlayOptionsRevision_) {
    return AckMap(revision <= 0 ? "invalid" : "stale");
  }
  lastOverlayOptionsRevision_ = revision;
  timeline_.setOptions(options);
  overlayDirty_.store(true);
  if (wakeEvent_) SetEvent(wakeEvent_);
  return AckMap("accepted");
}

bool WindowsCompositionSession::QueryMonitorDesc1(
    HMONITOR targetMon,
    DXGI_OUTPUT_DESC1* outDesc1) {
  if (!targetMon || !outDesc1) {
    return false;
  }
  std::lock_guard<std::mutex> lock(displayQueryMutex_);
  Microsoft::WRL::ComPtr<IDXGIFactory2> factory;
  if (FAILED(CreateDXGIFactory2(0, IID_PPV_ARGS(&factory))) || !factory) {
    return false;
  }
  for (UINT ai = 0;; ++ai) {
    Microsoft::WRL::ComPtr<IDXGIAdapter1> adapter;
    if (FAILED(factory->EnumAdapters1(ai, &adapter))) {
      break;
    }
    for (UINT oi = 0;; ++oi) {
      Microsoft::WRL::ComPtr<IDXGIOutput> output;
      if (FAILED(adapter->EnumOutputs(oi, &output))) {
        break;
      }
      DXGI_OUTPUT_DESC od{};
      if (FAILED(output->GetDesc(&od)) || od.Monitor != targetMon ||
          od.AttachedToDesktop == FALSE) {
        continue;
      }
      Microsoft::WRL::ComPtr<IDXGIOutput6> out6;
      if (SUCCEEDED(output->QueryInterface(IID_PPV_ARGS(&out6))) && out6) {
        DXGI_OUTPUT_DESC1 d1{};
        if (SUCCEEDED(out6->GetDesc1(&d1))) {
          *outDesc1 = d1;
          return true;
        }
      }
    }
  }
  return false;
}

bool WindowsCompositionSession::QueryDisplayCapability(bool forceRefresh,
                                                       bool* hasAdvancedColor,
                                                       int* peakNits) {
  (void)forceRefresh;
  *hasAdvancedColor = false;
  *peakNits = 0;
  if (!rootHwnd_) {
    return false;
  }
  HMONITOR hmon = MonitorFromWindow(rootHwnd_, MONITOR_DEFAULTTONEAREST);
  DXGI_OUTPUT_DESC1 desc1{};
  if (!hmon || !QueryMonitorDesc1(hmon, &desc1)) {
    return false;
  }
  lastDisplayColorSpace_.store(static_cast<int64_t>(desc1.ColorSpace));
  // True PQ HDR output only: output must be attached to the desktop and
  // currently running in RGB_FULL_G2084_NONE_P2020 (Erika/verified spike rule).
  const bool pqActive =
      desc1.AttachedToDesktop != 0 &&
      desc1.ColorSpace == DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020;
  lastDisplayHasAC_.store(pqActive);
  displayMaxLumNits_.store(desc1.MaxLuminance);
  displayMinLumNits_.store(desc1.MinLuminance);
  *hasAdvancedColor = pqActive;
  *peakNits = static_cast<int>(std::lround(desc1.MaxLuminance));
  return true;
}

void WindowsCompositionSession::ApplyColorOnMainThread(bool force) {
  bool hasAC = false;
  int peakNits = 0;
  QueryDisplayCapability(force, &hasAC, &peakNits);

  SourceColorMetadata source;
  ColorIntent intentCopy;
  {
    std::lock_guard<std::mutex> lock(stateMutex_);
    source.transfer = NormalizeTransferString(
        !colorIntent_.sourceTransfer.empty() ? colorIntent_.sourceTransfer
                                            : sourceTransfer_);
    source.primaries = NormalizePrimariesString(
        !colorIntent_.sourcePrimaries.empty() ? colorIntent_.sourcePrimaries
                                             : sourcePrimaries_);
    intentCopy = colorIntent_;
  }
  const DisplayColorConfiguration cfg =
      decideDisplayColor(hasAC && !hdrUnavailable_.load(), peakNits, source, intentCopy);

  bool ok = true;
  ok = SetMpvStringProp(mpv_, "icc-profile-auto", "no") && ok;
  ok = SetMpvStringProp(mpv_, "target-prim", cfg.targetPrimaries) && ok;
  ok = SetMpvStringProp(mpv_, "target-trc", cfg.targetTransfer) && ok;
  const int sourcePeak = std::max(streamMaxLumNits_.load(), streamMaxCll_.load());
  const bool compress = cfg.pqOutput && peakNits > 0 && sourcePeak > peakNits;
  const char* curve = !cfg.pqOutput ? "auto" : compress ? "mobius" : "bt.2390";
  // A peak-only change can leave gpu-next using the previous display's LUT.
  const bool refreshLut = cfg.pqOutput &&
      GetMpvStringProp(mpv_, "target-peak") != cfg.targetPeak &&
      GetMpvStringProp(mpv_, "tone-mapping") == curve;
  ok = SetMpvStringProp(mpv_, "target-peak", cfg.targetPeak) && ok;
  if (refreshLut) {
    ok = SetMpvStringProp(mpv_, "tone-mapping", "auto") && ok;
  }
  // The linear knee is relative to display peak, not a fixed nit value.
  ok = SetMpvStringProp(mpv_, "tone-mapping-param", "default") && ok;
  if (compress && !SetMpvStringProp(mpv_, "tone-mapping-linear-knee", "0.1")) {
    curve = "bt.2390";
  }
  ok = SetMpvStringProp(mpv_, "tone-mapping", curve) && ok;

  {
    std::lock_guard<std::mutex> lock(stateMutex_);
    if (ok) {
      appliedColorRevision_ = colorRevision_;
    }
    outputTransfer_ = cfg.targetTransfer;
    outputPrimaries_ = cfg.targetPrimaries;
  }
  forceRedraw_.store(true);
  overlayDirty_.store(true);
  if (wakeEvent_) SetEvent(wakeEvent_);
  if (ok) {
    emitStatusOnMain();
  }
}

Map WindowsCompositionSession::setColor(int64_t revision,
                                       const std::string& range,
                                       bool forceSdr,
                                       const std::string& sourceTransfer,
                                       const std::string& sourcePrimaries) {
  {
    std::lock_guard<std::mutex> lock(stateMutex_);
    if (revision <= colorRevision_) {
      return AckMap("stale");
    }
    if (range != "auto" && range != "forceSdr" && range != "preferHdr") {
      return AckMap("invalid");
    }
    colorRevision_ = revision;
    colorIntent_.range = range;
    colorIntent_.forceSdr = forceSdr;
    colorIntent_.sourceTransfer = sourceTransfer;
    colorIntent_.sourcePrimaries = sourcePrimaries;
  }
  ApplyColorOnMainThread(true);
  std::lock_guard<std::mutex> lock(stateMutex_);
  Map reply = AckMap("accepted");
  reply[Value("applied")] = Value(appliedColorRevision_ == revision);
  reply[Value("revision")] = MakeInt(revision);
  return reply;
}

void WindowsCompositionSession::SampleVideoTextureOnRenderThread(
    uint32_t pixelW, uint32_t pixelH) {
  if (!device_ || !deviceContext_ || !videoTexture_) return;
  if (!stagingTex1x1_ || videoTextureFormat_ != DXGI_FORMAT_B8G8R8A8_UNORM) {
    stagingTex1x1_.Reset();
    if (videoTextureFormat_ != DXGI_FORMAT_B8G8R8A8_UNORM) return;
    D3D11_TEXTURE2D_DESC desc = {};
    desc.Width = 1;
    desc.Height = 1;
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_STAGING;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    if (FAILED(device_->CreateTexture2D(
            &desc, nullptr, stagingTex1x1_.ReleaseAndGetAddressOf()))) {
      return;
    }
  }
  auto readAt = [&](uint32_t x, uint32_t y) -> uint32_t {
    D3D11_BOX box = {x, y, 0, x + 1, y + 1, 1};
    deviceContext_->CopySubresourceRegion(stagingTex1x1_.Get(), 0, 0, 0, 0,
                                          videoTexture_.Get(), 0, &box);
    D3D11_MAPPED_SUBRESOURCE mapped = {};
    if (FAILED(deviceContext_->Map(stagingTex1x1_.Get(), 0, D3D11_MAP_READ, 0,
                                   &mapped))) {
      return 0xDEADBEEFu;
    }
    uint32_t v = *static_cast<const uint32_t*>(mapped.pData);
    deviceContext_->Unmap(stagingTex1x1_.Get(), 0);
    return v;
  };
  texSampleCorner_.store(readAt(2, 2));
  texSampleCenter_.store(readAt(pixelW / 2u, pixelH / 2u));

}

void WindowsCompositionSession::RefreshMpvMetadataOnMainThread() {
  metadataRefreshCount_.fetch_add(1);
  if (released_.load()) {
    return;
  }
  {
    std::lock_guard<std::mutex> lock(stateMutex_);
    if (state_ != SessionState::ready) {
      return;
    }
  }
  const std::string rawW = GetMpvStringProp(mpv_, "video-params/w");
  const std::string rawH = GetMpvStringProp(mpv_, "video-params/h");
  const std::string topW = GetMpvStringProp(mpv_, "width");
  int64_t w = ParseInt64Safe(rawW, 0);
  int64_t h = ParseInt64Safe(rawH, 0);
  if (w <= 0) w = ParseInt64Safe(topW, 0);
  const std::string topH = GetMpvStringProp(mpv_, "height");
  if (h <= 0) h = ParseInt64Safe(topH, 0);
  {
    std::lock_guard<std::mutex> lock(stateMutex_);
    if (rawW != lastRawW_ || rawH != lastRawH_) {
      lastRawW_ = rawW;
      lastRawH_ = rawH;
    }
  }
  double aspectFromMpv = 0.0;
  if (mpv_get_property(mpv_, "video-params/aspect", MPV_FORMAT_DOUBLE,
                       &aspectFromMpv) < 0 ||
      !std::isfinite(aspectFromMpv)) {
    aspectFromMpv = 0.0;
  }
  const std::string gamma = GetMpvStringProp(mpv_, "video-params/gamma");
  const std::string primaries = GetMpvStringProp(mpv_, "video-params/primaries");
  const int maxCll = ReadLuminance(mpv_, "video-params/max-cll");
  const int maxFall = ReadLuminance(mpv_, "video-params/max-fall");
  const int maxLum = ReadLuminance(mpv_, "video-params/max-luma");

  bool changed = false;
  {
    std::lock_guard<std::mutex> lock(stateMutex_);
    changed = streamMaxCll_.load() != maxCll || streamMaxLumNits_.load() != maxLum;
    streamMaxCll_ = maxCll;
    streamMaxFall_ = maxFall;
    streamMaxLumNits_ = maxLum;
    const double ratio =
        aspectFromMpv > 0
            ? aspectFromMpv
            : (w > 0 && h > 0 ? static_cast<double>(w) / static_cast<double>(h)
                              : sourceAspectRatio_);
    if (w != mediaVideoW_ || h != mediaVideoH_ || ratio != sourceAspectRatio_) {
      mediaVideoW_ = w;
      mediaVideoH_ = h;
      sourceAspectRatio_ = ratio;
      geometryRevision_ += 1;
      recomputeGeometryLocked();
      changed = true;
    }
    if (gamma != sourceTransfer_ || primaries != sourcePrimaries_) {
      sourceTransfer_ = gamma;
      sourcePrimaries_ = primaries;
      changed = true;
    }
  }
  if (changed) {
    forceRedraw_.store(true);
    overlayDirty_.store(true);
    ApplyColorOnMainThread(false);
  }
}

void WindowsCompositionSession::updateOverlayFrame(
    const Rect& frameDipsInView) {
  {
    std::lock_guard<std::mutex> lock(stateMutex_);
    const bool valid = frameDipsInView.width > 0.5 &&
                       frameDipsInView.height > 0.5;
    overlaySurfaceVisible_ = valid;
    if (valid) {
      overlayFrameDipsInView_ = frameDipsInView;
      hasOverlayFrame_ = true;
      geometryRevision_ += 1;
      recomputeGeometryLocked();
    }
  }
  overlayDirty_.store(true);
  forceRedraw_.store(true);
  if (wakeEvent_) SetEvent(wakeEvent_);
}

void WindowsCompositionSession::setBlurPreviewEnabled(bool enabled) {
  {
    std::lock_guard<std::mutex> lock(stateMutex_);
    previewEnabled_ = enabled;
  }
  previewEnabledAtomic_.store(enabled);
  if (wakeEvent_) SetEvent(wakeEvent_);
}

bool WindowsCompositionSession::blurPreviewEnabled() const {
  std::lock_guard<std::mutex> lock(stateMutex_);
  return previewEnabled_;
}

Map WindowsCompositionSession::diagnosticsMap() const {
  Map info;
  std::lock_guard<std::mutex> lock(stateMutex_);
  const double scale = rootHwnd_ ? GetDpiForWindow(rootHwnd_) / 96.0 : 1.0;
  const double logicalW = overlayFrameDipsInView_.width > 0
                              ? overlayFrameDipsInView_.width
                              : fallbackViewLogicalWidth_;
  const double logicalH = overlayFrameDipsInView_.height > 0
                              ? overlayFrameDipsInView_.height
                              : fallbackViewLogicalHeight_;
  info[Value("hostId")] = Value(hostId_);
  info[Value("state")] = Value(SessionWireState(state_));
  info[Value("nativeReady")] = Value(state_ == SessionState::ready);
  HWND hwnd = overlayHwnd_.load(std::memory_order_acquire);
  info[Value("overlayHwnd")] = MakeInt(reinterpret_cast<int64_t>(hwnd));
  info[Value("viewportWidth")] = Value(logicalW);
  info[Value("viewportHeight")] = Value(logicalH);
  info[Value("backingScale")] = Value(scale);
  info[Value("pixelWidth")] = MakeInt(static_cast<int64_t>(
      hostWindow_ ? hostWindow_->pixelWidth()
                  : static_cast<uint32_t>(std::lround(logicalW * scale))));
  info[Value("pixelHeight")] = MakeInt(static_cast<int64_t>(
      hostWindow_ ? hostWindow_->pixelHeight()
                  : static_cast<uint32_t>(std::lround(logicalH * scale))));
  info[Value("overlayOwner")] = Value(overlayOwner_);
  info[Value("outputTransfer")] = Value(outputTransfer_);
  info[Value("appliedColorRevision")] = MakeInt(appliedColorRevision_);
  info[Value("colorRevision")] = MakeInt(colorRevision_);
  info[Value("mediaVideoW")] = MakeInt(mediaVideoW_);
  info[Value("mediaVideoH")] = MakeInt(mediaVideoH_);
  info[Value("firstFrameEmittedGen")] = MakeInt(firstFrameEmittedGen_);
  info[Value("mediaGen")] = MakeInt(mediaGen_);
  info[Value("firstFramePostedGen")] = MakeInt(firstFrameTaskPostedGen_);
  info[Value("bbSampleCenter")] = MakeInt(static_cast<int64_t>(bbSampleCenter_.load()));
  info[Value("activeRenderer")] = Value(activeRenderer_);
  info[Value("overlayWindowVisible")] =
      Value(overlayWindowVisible_.load());
  info[Value("contextCreated")] = Value(contextCreated_.load());
  info[Value("metadataRefreshCount")] = MakeInt(metadataRefreshCount_.load());
  info[Value("renderAttemptCount")] = MakeInt(renderAttemptCount_.load());
  info[Value("lastRenderStatus")] = MakeInt(lastRenderStatus_.load());
  info[Value("texSampleCorner")] =
      MakeInt(static_cast<int64_t>(texSampleCorner_.load()));
  info[Value("texSampleCenter")] =
      MakeInt(static_cast<int64_t>(texSampleCenter_.load()));
  info[Value("lastRawW")] = Value(lastRawW_);
  info[Value("lastRawH")] = Value(lastRawH_);
  info[Value("displayColorSpace")] =
      MakeInt(lastDisplayColorSpace_.load());
  info[Value("displayHasAC")] = Value(lastDisplayHasAC_.load());
  if (hwnd) {
    RECT wr = {};
    if (GetWindowRect(hwnd, &wr)) {
      Map m;
      m[Value("left")] = MakeInt(wr.left);
      m[Value("top")] = MakeInt(wr.top);
      m[Value("width")] = MakeInt(wr.right - wr.left);
      m[Value("height")] = MakeInt(wr.bottom - wr.top);
      info[Value("overlayWindowScreenRect")] = m;
    }
  }
  if (viewHwnd_) {
    RECT vr = {};
    if (GetWindowRect(viewHwnd_, &vr)) {
      Map m;
      m[Value("left")] = MakeInt(vr.left);
      m[Value("top")] = MakeInt(vr.top);
      m[Value("width")] = MakeInt(vr.right - vr.left);
      m[Value("height")] = MakeInt(vr.bottom - vr.top);
      info[Value("flutterViewScreenRect")] = m;
    }
  }
  if (rootHwnd_) {
    RECT rr = {};
    if (GetWindowRect(rootHwnd_, &rr)) {
      Map m;
      m[Value("left")] = MakeInt(rr.left);
      m[Value("top")] = MakeInt(rr.top);
      m[Value("width")] = MakeInt(rr.right - rr.left);
      m[Value("height")] = MakeInt(rr.bottom - rr.top);
      info[Value("rootWindowScreenRect")] = m;
      info[Value("rootHwndVal")] = MakeInt(reinterpret_cast<int64_t>(rootHwnd_));
      info[Value("viewHwndVal")] = MakeInt(reinterpret_cast<int64_t>(viewHwnd_));
      info[Value("overlayOwnerHwndVal")] = MakeInt(
          reinterpret_cast<int64_t>(hwnd ? GetWindow(hwnd, GW_OWNER) : nullptr));
    }
  }
  info[Value("previewEnabled")] = Value(previewEnabledAtomic_.load());
  info[Value("previewFrameCount")] =
      MakeInt(blurPreview_ ? blurPreview_->frame_count() : 0);
  info[Value("previewSampleCenter")] =
      MakeInt(blurPreview_ ? static_cast<int64_t>(blurPreview_->sample_center()) : 0);
  info[Value("blurPreviewTextureId")] =
      MakeInt(blurPreviewTextureId_.load());
  info[Value("geometry")] = geometryWireLocked();
  info[Value("overlaySurfaceVisible")] = Value(overlaySurfaceVisible_);
  info[Value("monitorIsPq")] =
      Value(lastDisplayColorSpace_.load() ==
            static_cast<int64_t>(DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020));
  info[Value("outputIsPq")] = Value(outputTransfer_ == "pq");
  info[Value("popupIsWindowVisible")] =
      Value(hwnd && IsWindowVisible(hwnd) != FALSE);
  info[Value("popupMonitorIsPq")] = Value(lastDisplayHasAC_.load());
  info[Value("monitorMaxLum")] =
      Value(static_cast<double>(displayMaxLumNits_.load()));
  info[Value("monitorMinLum")] =
      Value(static_cast<double>(displayMinLumNits_.load()));
  if (hwnd) {
    info[Value("popupHasLayered")] =
        Value((GetWindowLongW(hwnd, GWL_EXSTYLE) & WS_EX_LAYERED) != 0);
    const HWND prev = GetWindow(hwnd, GW_HWNDPREV);
    info[Value("popupPrevIsHost")] = Value(prev == rootHwnd_);
    info[Value("popupDirectlyBelowHost")] =
        Value(hostWindow_ && hostWindow_->isBelowHostZOrder());
    info[Value("popupStyle")] =
        MakeInt(static_cast<int64_t>(GetWindowLongW(hwnd, GWL_STYLE)));
    info[Value("popupExStyle")] =
        MakeInt(static_cast<int64_t>(GetWindowLongW(hwnd, GWL_EXSTYLE)));
  }
  if (rootHwnd_) {
    const HWND next = GetWindow(rootHwnd_, GW_HWNDNEXT);
    info[Value("hostNextIsPopup")] = Value(next == hwnd);
    info[Value("hostIsIconic")] = Value(IsIconic(rootHwnd_) != FALSE);
    info[Value("hostExStyle")] = MakeInt(static_cast<int64_t>(
        GetWindowLongW(rootHwnd_, GWL_EXSTYLE)));
  }
  if (viewHwnd_) {
    info[Value("viewExStyle")] = MakeInt(
        static_cast<int64_t>(GetWindowLongW(viewHwnd_, GWL_EXSTYLE)));
  }
  info[Value("setColorSpaceHr")] =
      MakeInt(hostWindow_ ? hostWindow_->colorSpaceHr() : -999);
  info[Value("checkColorSpaceHr")] =
      MakeInt(hostWindow_ ? hostWindow_->checkColorSpaceHr() : -999);
  info[Value("checkColorSpaceSupport")] =
      MakeInt(hostWindow_ ? hostWindow_->checkColorSpaceSupport() : 0);
  if (hostWindow_) {
    info[Value("hdrMasteringPeak")] = MakeInt(hostWindow_->hdrMasteringPeak());
    info[Value("hdrMaxCll")] = MakeInt(hostWindow_->hdrMaxCll());
    info[Value("hdrMaxFall")] = MakeInt(hostWindow_->hdrMaxFall());
  }
  info[Value("hdrMetaSetHr")] =
      MakeInt(hostWindow_ ? hostWindow_->hdrMetaSetHr() : -999);
  info[Value("hdrMetaClearHr")] =
      MakeInt(hostWindow_ ? hostWindow_->hdrMetaClearHr() : 0);
  info[Value("presentHr")] =
      MakeInt(hostWindow_ ? hostWindow_->presentHr() : -999);
  info[Value("hdrComposition")] = Value(hostWindow_ && hostWindow_->composed());
  info[Value("hdrUnavailable")] = Value(hdrUnavailable_.load());
  info[Value("appliedColorSpace")] =
      MakeInt(hostWindow_ ? hostWindow_->appliedColorSpace() : -1);
  return info;
}

void WindowsCompositionSession::emitOnMain(const std::string& eventName,
                                          const Map& payload) {
  if (!callbacks_.emitEvent) {
    return;
  }
  int64_t mediaGen = 0;
  int64_t timelineGen = 0;
  {
    std::lock_guard<std::mutex> lock(stateMutex_);
    mediaGen = mediaGen_;
    timelineGen = timelineGen_;
  }
  callbacks_.emitEvent(hostId_, bindingId_, outputEpoch_, mediaGen, timelineGen,
                       eventName, payload);
}

void WindowsCompositionSession::emitStatusOnMain() {
  emitOnMain("status", statusWire());
}

void WindowsCompositionSession::wakeRenderThreadFromMainThread() {
  forceRedraw_.store(true);
  overlayDirty_.store(true);
  if (wakeEvent_) {
    SetEvent(wakeEvent_);
  }
}

void WindowsCompositionSession::failImmediatelyOnMainThread(
    const std::string& reason) {
  {
    std::lock_guard<std::mutex> lock(stateMutex_);
    if (released_.load() || state_ == SessionState::ready) {
      return;
    }
    state_ = SessionState::failed;
    fallbackReason_ = reason;
  }
  Map payload;
  payload[Value("reason")] = Value(reason);
  emitOnMain("failed", payload);
  emitStatusOnMain();
}

void WINAPI WindowsCompositionSession::UpdateCallbackTrampoline(void* ctx) {
  if (!ctx) {
    return;
  }
  static_cast<WindowsCompositionSession*>(ctx)->OnMpvRenderUpdate();
}

void WindowsCompositionSession::OnMpvRenderUpdate() {
  renderUpdatePending_.store(true, std::memory_order_release);
  if (wakeEvent_) {
    SetEvent(wakeEvent_);
  }
}

bool WindowsCompositionSession::EnsureVideoTexture(uint32_t pixelWidth,
                                                   uint32_t pixelHeight,
                                                   DXGI_FORMAT format) {
  if (pixelWidth == 0 || pixelHeight == 0) {
    return false;
  }
  if (videoTexture_ && videoTextureW_ == pixelWidth &&
      videoTextureH_ == pixelHeight && videoTextureFormat_ == format) {
    return true;
  }
  videoTextureSrv_.Reset();
  videoTextureRtv_.Reset();
  videoTexture_.Reset();

  D3D11_TEXTURE2D_DESC desc = {};
  desc.Width = pixelWidth;
  desc.Height = pixelHeight;
  desc.MipLevels = 1;
  desc.ArraySize = 1;
  desc.Format = format;
  desc.SampleDesc.Count = 1;
  desc.Usage = D3D11_USAGE_DEFAULT;
  desc.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
  if (FAILED(device_->CreateTexture2D(&desc, nullptr, &videoTexture_))) {
    return false;
  }
  if (FAILED(device_->CreateRenderTargetView(videoTexture_.Get(), nullptr,
                                             &videoTextureRtv_)) ||
      FAILED(device_->CreateShaderResourceView(videoTexture_.Get(), nullptr,
                                               &videoTextureSrv_))) {
    return false;
  }
  videoTextureW_ = pixelWidth;
  videoTextureH_ = pixelHeight;
  videoTextureFormat_ = format;
  forceRedraw_.store(true);
  return true;
}

bool WindowsCompositionSession::CreateMpvRenderContext(
    std::string* outActiveRenderer) {
  const bool preferGpu = options_.renderer == "gpu";
  auto tryCreate = [&](const char* rendererName) -> mpv_render_context* {
    mpv_d3d11_init_params d3dInit = {};
    d3dInit.device = device_.Get();
    char apiType[] = MPV_RENDER_API_TYPE_D3D11;
    mpv_render_param params[] = {
        {MPV_RENDER_PARAM_API_TYPE, apiType},
        {MPV_RENDER_PARAM_D3D11_INIT_PARAMS, &d3dInit},
        {MPV_RENDER_PARAM_RENDERER, const_cast<char*>(rendererName)},
        {MPV_RENDER_PARAM_INVALID, nullptr},
    };
    mpv_render_context* ctx = nullptr;
    const int err = mpv_render_context_create(&ctx, mpv_, params);
    if (err < 0) {
      fprintf(stderr, "[WinComp] create render ctx %s err=%d %s\n",
              rendererName, err, mpv_error_string(err));
      fflush(stderr);
    }
    return err >= 0 ? ctx : nullptr;
  };

  mpv_render_context* ctx = nullptr;
  std::string chosen = preferGpu ? "gpu" : "gpu-next";
  ctx = tryCreate(chosen.c_str());
  if (!ctx && !preferGpu && options_.allowGpuRendererRetry) {
    ctx = tryCreate("gpu");
    if (ctx) {
      chosen = "gpu";
    }
  }
  if (!ctx) {
    return false;
  }
  renderContext_ = ctx;
  mpv_render_context_set_update_callback(renderContext_,
                                         &WindowsCompositionSession::
                                             UpdateCallbackTrampoline,
                                         this);
  *outActiveRenderer = chosen;
  return true;
}

void WindowsCompositionSession::ReleaseMpvRenderContextOnRenderThread() {
  if (renderContext_) {
    mpv_render_context_set_update_callback(renderContext_, nullptr, nullptr);
    mpv_render_context_free(renderContext_);
    renderContext_ = nullptr;
  }
}

void WindowsCompositionSession::RenderThreadMain() {
  const D3D_FEATURE_LEVEL levels[] = {D3D_FEATURE_LEVEL_11_1,
                                      D3D_FEATURE_LEVEL_11_0,
                                      D3D_FEATURE_LEVEL_10_1,
                                      D3D_FEATURE_LEVEL_10_0};
  const UINT createFlags = D3D11_CREATE_DEVICE_BGRA_SUPPORT;
  HRESULT hr = D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr,
                                 createFlags, levels,
                                 static_cast<UINT>(ARRAYSIZE(levels)),
                                 D3D11_SDK_VERSION, &device_, nullptr,
                                 &deviceContext_);
  if (FAILED(hr)) {
    hr = D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_WARP, nullptr, createFlags,
                           levels, static_cast<UINT>(ARRAYSIZE(levels)),
                           D3D11_SDK_VERSION, &device_, nullptr,
                           &deviceContext_);
  }

  auto cleanupGpuAndHost = [&]() {
    ReleaseMpvRenderContextOnRenderThread();
    if (blurPreview_) {
      blurPreview_->Shutdown();
      blurPreview_.reset();
    }
    blurPreviewTextureId_.store(-1);
    videoTextureSrv_.Reset();
    videoTextureRtv_.Reset();
    videoTexture_.Reset();
    stagingTex1x1_.Reset();
    if (hostWindow_) {
      hostWindow_->Shutdown();
      hostWindow_.reset();
    }
    overlayHwnd_.store(nullptr, std::memory_order_release);
    quadRenderer_.reset();
    textRasterizer_.reset();
    deviceContext_.Reset();
    device_.Reset();
    contextCreated_.store(false);
  };

  auto failWithReason = [&](const std::string& reason) {
    {
      std::lock_guard<std::mutex> lock(stateMutex_);
      state_ = SessionState::failed;
      fallbackReason_ = reason;
    }
    Map payload;
    payload[Value("reason")] = Value(reason);
    emitOnMain("failed", payload);
    emitStatusOnMain();
  };

  if (!device_ || !deviceContext_) {
    failWithReason("d3d11DeviceCreateFailed");
    cleanupGpuAndHost();
    return;
  }

  textRasterizer_ = std::make_unique<TextRasterizer>();
  quadRenderer_ = std::make_unique<QuadRenderer>();
  hostWindow_ = std::make_unique<OverlayHostWindow>();
  textRasterizer_->Initialize(device_.Get());

  if (!quadRenderer_->Initialize(device_.Get(), deviceContext_.Get()) ||
      !hostWindow_->Initialize(rootHwnd_, viewHwnd_, device_.Get())) {
    failWithReason("underlayHostInitializeFailed");
    cleanupGpuAndHost();
    return;
  }
  overlayHwnd_.store(hostWindow_->hwnd(), std::memory_order_release);

  std::string activeRenderer = "gpu-next";
  if (!CreateMpvRenderContext(&activeRenderer)) {
    failWithReason("rendererSelectionUnavailable");
    cleanupGpuAndHost();
    return;
  }
  {
    std::lock_guard<std::mutex> lock(stateMutex_);
    activeRenderer_ = activeRenderer;
    state_ = SessionState::ready;
    fallbackReason_.clear();
  }
  contextCreated_.store(true);

  uint32_t initialPreviewW = 160;
  uint32_t initialPreviewH = 90;
  {
    const UINT dpi = GetDpiForWindow(rootHwnd_);
    const double scale = dpi > 0 ? static_cast<double>(dpi) / 96.0 : 1.0;
    const double w = overlayFrameDipsInView_.width > 0 ? overlayFrameDipsInView_.width
                                                       : fallbackViewLogicalWidth_;
    const double h = overlayFrameDipsInView_.height > 0 ? overlayFrameDipsInView_.height
                                                        : fallbackViewLogicalHeight_;
    initialPreviewW = std::max(32u, static_cast<uint32_t>(std::lround(w * scale)));
    initialPreviewH = std::max(32u, static_cast<uint32_t>(std::lround(h * scale)));
  }
  blurPreview_ = std::make_unique<BlurPreview>();
  if (!blurPreview_->Initialize(textureRegistrar_, device_.Get(),
                                deviceContext_.Get(),
                                static_cast<int>(initialPreviewW),
                                static_cast<int>(initialPreviewH))) {
    blurPreview_.reset();
    blurPreviewTextureId_.store(-1);
  } else {
    blurPreviewTextureId_.store(blurPreview_->texture_id());
  }

  {
    Map ctxPayload;
    ctxPayload[Value("bindingId")] = MakeInt(bindingId_);
    ctxPayload[Value("outputEpoch")] = MakeInt(outputEpoch_);
    ctxPayload[Value("activeRenderer")] = Value(activeRenderer);
    ctxPayload[Value("renderer")] = Value(activeRenderer);
    const Map ctxStatus = statusWire();
    const Value* surfaceFormatValue = Find(ctxStatus, "surfaceFormat");
    ctxPayload[Value("surfaceFormat")] =
        surfaceFormatValue ? *surfaceFormatValue : Value("B8G8R8A8");
    ctxPayload[Value("graphics")] = Value("d3d11");
    emitOnMain("contextReady", ctxPayload);
  }
  emitStatusOnMain();

  bool overlayDrawnOnce = false;
  bool lastOverlayHadContent = false;
  bool videoEverRendered = false;
  bool wasPreviewEnabled = false;
  int64_t observedMediaGen = -1;
  int successfulRendersThisGen = 0;
  double nextMetadataRefreshSec = 0.0;
  double nextDisplayCheckSec = 0.0;
  Rect lastPresentedFrame{-1, -1, 0, 0};

  while (!stopRequested_.load() && !released_.load()) {
    const double loopStartSec = MonotonicSecondsNow();
    const DWORD timeoutMs =
        timeline_.shouldAnimateDanmaku(loopStartSec) ? 16 : 200;
    if (wakeEvent_) {
      WaitForSingleObject(wakeEvent_, timeoutMs);
      ResetEvent(wakeEvent_);
    }
    if (stopRequested_.load() || released_.load()) {
      break;
    }

    MSG msg = {};
    while (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
      if (msg.message == WM_QUIT) {
        continue;
      }
      TranslateMessage(&msg);
      DispatchMessageW(&msg);
    }

    Rect frameDips;
    Rect visibleRectForSubtitle;
    double logicalW = 0;
    double logicalH = 0;
    int64_t mediaGen = 0;
    bool overlaySurfaceVisible = false;
    SessionState currentState = SessionState::preparing;
    std::string outTransfer = "srgb";
    double scale = 1.0;
    {
      std::lock_guard<std::mutex> lock(stateMutex_);
      const UINT dpi = GetDpiForWindow(rootHwnd_);
      scale = dpi > 0 ? static_cast<double>(dpi) / 96.0 : 1.0;
      logicalW = overlayFrameDipsInView_.width > 0 ? overlayFrameDipsInView_.width
                                                   : fallbackViewLogicalWidth_;
      logicalH = overlayFrameDipsInView_.height > 0
                     ? overlayFrameDipsInView_.height
                     : fallbackViewLogicalHeight_;
      frameDips = overlayFrameDipsInView_.width > 0
                      ? overlayFrameDipsInView_
                      : Rect{0, 0, logicalW, logicalH};
      overlaySurfaceVisible = overlaySurfaceVisible_;
      recomputeGeometryLocked();
      visibleRectForSubtitle = geometry_.visibleRect;
      mediaGen = mediaGen_;
      currentState = state_;
      outTransfer = outputTransfer_;
    }

    const double nowSec = MonotonicSecondsNow();
    if (currentState == SessionState::ready && nowSec >= nextMetadataRefreshSec) {
      nextMetadataRefreshSec = nowSec + 0.25;
      RefreshMpvMetadataOnMainThread();
      std::lock_guard<std::mutex> lock(stateMutex_);
      outTransfer = outputTransfer_;
      visibleRectForSubtitle = geometry_.visibleRect;
    }
    bool preferNativeViewRect = false;
    {
      std::lock_guard<std::mutex> lock(stateMutex_);
      preferNativeViewRect = !aspectOverride_.has_value();
    }

    // Detect monitor move or Windows HDR toggle (ColorSpace change) promptly
    // and re-apply mpv target-trc/target-peak + swapchain PQ state.
    if (currentState == SessionState::ready && nowSec >= nextDisplayCheckSec) {
      nextDisplayCheckSec = nowSec + 0.5;
      const HMONITOR hmon =
          MonitorFromWindow(rootHwnd_, MONITOR_DEFAULTTONEAREST);
      bool hasAc = false;
      int peakNits = 0;
      QueryDisplayCapability(true, &hasAc, &peakNits);
      const int64_t cs = lastDisplayColorSpace_.load();
      if (hmon != lastQueriedHmon_ || cs != lastQueriedMonitorCs_ ||
          peakNits != lastQueriedPeakNits_) {
        hdrUnavailable_ = false;
        lastQueriedHmon_ = hmon;
        lastQueriedMonitorCs_ = cs;
        lastQueriedPeakNits_ = peakNits;
        ApplyColorOnMainThread(true);
        std::lock_guard<std::mutex> lock(stateMutex_);
        outTransfer = outputTransfer_;
        visibleRectForSubtitle = geometry_.visibleRect;
      }
    }

    const bool isPQ = (outTransfer == "pq");
    const DXGI_FORMAT videoFormat =
        isPQ ? DXGI_FORMAT_R10G10B10A2_UNORM : DXGI_FORMAT_B8G8R8A8_UNORM;
    const DXGI_COLOR_SPACE_TYPE videoColorSpace =
        isPQ ? DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020
             : DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709;

    HdrOutputMetadata hdrMeta;
    {
      const float dispMaxLum = displayMaxLumNits_.load();
      const float dispMinLum = displayMinLumNits_.load();
      const int streamLum = streamMaxLumNits_.load();
      const uint32_t masteringMax =
          streamLum > 0
              ? static_cast<uint32_t>(streamLum)
              : (dispMaxLum > 0.0f
                     ? static_cast<uint32_t>(std::lround(dispMaxLum))
                     : 1000u);
      hdrMeta.maxMasteringLuminance =
          std::max(1u, std::min(100000u, masteringMax));
      hdrMeta.minMasteringLuminance = static_cast<uint32_t>(
          std::max(0.0, std::min(1000000.0,
                                 static_cast<double>(dispMinLum) * 10000.0)));
      const int dispPeak = dispMaxLum > 0.0f
                               ? static_cast<int>(std::lround(dispMaxLum))
                               : 0;
      // Since mpv tone-maps PQ output to target-peak (display peak when known),
      // describe the post-tonemap signal to DWM rather than advertising raw
      // source mastering/CLL values that exceed the display peak.
      if (dispPeak > 0) {
        const uint32_t mappedMax = streamLum > 0
                                       ? static_cast<uint32_t>(std::min(streamLum, dispPeak))
                                       : static_cast<uint32_t>(dispPeak);
        hdrMeta.maxMasteringLuminance = std::max<uint32_t>(1u, mappedMax);
      }
      const int cll = streamMaxCll_.load();
      const uint32_t cllCap = dispPeak > 0 ? static_cast<uint32_t>(dispPeak) : 65535u;
      uint32_t outCll = cll > 0
                            ? static_cast<uint32_t>(std::min(65535, cll))
                            : std::min<uint32_t>(cllCap, 1000u);
      outCll = std::max<uint32_t>(1u, std::min(outCll, cllCap));
      hdrMeta.maxCll = static_cast<uint16_t>(std::min<uint32_t>(65535u, outCll));
      const int fall = streamMaxFall_.load();
      hdrMeta.maxFall = static_cast<uint16_t>(
          fall > 0 ? std::min<uint32_t>(hdrMeta.maxCll,
                                        static_cast<uint32_t>(std::min(65535, fall)))
                   : 0);
    }

    bool hostResized = false;
    const bool wantHostVisible =
        currentState == SessionState::ready && overlaySurfaceVisible &&
        (videoEverRendered || overlayWindowVisible_.load());
    if (!hostWindow_->ApplyFrameAndScale(frameDips, scale, videoFormat,
                                         videoColorSpace, wantHostVisible,
                                         &hostResized, &hdrMeta,
                                         preferNativeViewRect)) {
      // Never present PQ samples on an untagged surface. Re-evaluate HDR
      // after the display or Windows advanced color configuration changes.
      if (isPQ && !hdrUnavailable_.exchange(true)) {
        ApplyColorOnMainThread(true);
      }
      continue;
    }
    const uint32_t pixelW = std::max(1u, hostWindow_->pixelWidth());
    const uint32_t pixelH = std::max(1u, hostWindow_->pixelHeight());

    if (!EnsureVideoTexture(pixelW, pixelH, videoFormat)) {
      continue;
    }

    const bool drawVideo =
        renderUpdatePending_.exchange(false) ||
        forceRedraw_.exchange(false) || hostResized || !videoEverRendered;

    bool videoDrawn = false;
    bool newVideoFrame = false;
    if (drawVideo) {
      ID3D11ShaderResourceView* nullSrvs[16] = {};
      deviceContext_->PSSetShaderResources(0, 16, nullSrvs);
      deviceContext_->OMSetRenderTargets(0, nullptr, nullptr);
      const float clearBlack[4] = {0.0f, 0.0f, 0.0f, 1.0f};
      deviceContext_->ClearRenderTargetView(videoTextureRtv_.Get(), clearBlack);

      mpv_d3d11_fbo fbo{};
      fbo.tex = static_cast<void*>(videoTexture_.Get());
      int blockForTargetTime = 0;
      mpv_render_param rparams[] = {
          {MPV_RENDER_PARAM_D3D11_FBO, &fbo},
          {MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, &blockForTargetTime},
          {MPV_RENDER_PARAM_INVALID, nullptr},
      };
      const int rstatus = mpv_render_context_render(renderContext_, rparams);
      deviceContext_->ClearState();
      const int64_t attempts = renderAttemptCount_.fetch_add(1) + 1;
      lastRenderStatus_.store(rstatus);
      if (rstatus < 0) {
        fprintf(stderr, "[WinComp] render error status=%d %s\n", rstatus,
                mpv_error_string(rstatus));
        fflush(stderr);
      }
      if (attempts % 30 == 2 || attempts <= 3) {
        SampleVideoTextureOnRenderThread(pixelW, pixelH);
      }

      if (rstatus >= 0) {
        videoDrawn = true;
        newVideoFrame = true;
        videoEverRendered = true;
        if (observedMediaGen != mediaGen) {
          observedMediaGen = mediaGen;
          successfulRendersThisGen = 0;
        }
        successfulRendersThisGen += 1;
      }
    }

    const OverlayOptions overlayOpts = timeline_.options();
    const bool animatingDanmaku = timeline_.shouldAnimateDanmaku(nowSec);
    const bool shouldUpdateOverlay =
        overlayDirty_.exchange(false) || animatingDanmaku ||
        lastOverlayHadContent || !overlayDrawnOnce;

    // Single backbuffer on FLIP_DISCARD: every Present must draw both the
    // video blit and the danmaku/subtitle quads into backBufferRtv().
    const auto drawStart = std::chrono::steady_clock::now();
    std::vector<QuadSpec> quads;
    std::vector<TextTextureHandle> heldTextures;
    quads.reserve(128);
    heldTextures.reserve(128);

    const float opacityF = static_cast<float>(
        std::max(0.0, std::min(1.0, overlayOpts.opacity)));
    const Rect areaRect{0.0, 0.0, logicalW, logicalH};
    auto measureFn = [this](const std::string& text,
                            const std::string& family, double fontSize,
                            double* outW, double* outH) {
      textRasterizer_->MeasureDanmaku(text, family, fontSize, outW, outH);
    };

    if (overlayOpts.visible) {
      if (opacityF > 0.0f) {
        const auto placements =
            timeline_.activeDanmaku(areaRect, std::nullopt, nowSec,
                                    measureFn);
        quads.reserve(placements.size() + 2);
        for (const auto& p : placements) {
          if (quads.size() >= 1024) break;
          TextTextureHandle tex = textRasterizer_->GetDanmakuTexture(
              p.item.text, p.item.argb, p.family, p.fontSize, scale);
          if (!tex.srv) continue;
          heldTextures.push_back(tex);
          QuadSpec spec;
          spec.srv = tex.srv.Get();
          spec.rect = Rect{p.x + OverlayTimeline::kStrokeWidth * 0.5 -
                               OverlayTimeline::kDanmakuBitmapPadding,
                           p.y + OverlayTimeline::kStrokeWidth * 0.5 -
                               OverlayTimeline::kDanmakuBitmapPadding,
                           tex.widthPt, tex.heightPt};
          spec.opacity = opacityF;
          quads.push_back(spec);
        }
      } else {
        // opacity == 0: keep simulation advancing without painting stats.
        timeline_.advanceDanmakuFrame(areaRect, nowSec, measureFn);
      }
    }

    TextTextureHandle subTex;
    Rect subRect;
    if (textRasterizer_->GetSubtitleTexture(
            timeline_.subtitle(), logicalW, logicalH, visibleRectForSubtitle,
            scale, &subTex, &subRect) &&
        subTex.srv && quads.size() < 1024) {
      heldTextures.push_back(subTex);
      QuadSpec subSpec;
      subSpec.srv = subTex.srv.Get();
      subSpec.rect = subRect;
      subSpec.opacity = 1.0f;
      quads.push_back(subSpec);
    }

    const bool frameRectChanged =
        frameDips.x != lastPresentedFrame.x ||
        frameDips.y != lastPresentedFrame.y ||
        frameDips.width != lastPresentedFrame.width ||
        frameDips.height != lastPresentedFrame.height;

    if (videoDrawn || shouldUpdateOverlay || hostResized || frameRectChanged) {
      ID3D11RenderTargetView* bbRtv = hostWindow_->backBufferRtv();
      quadRenderer_->Blit(bbRtv, static_cast<int>(pixelW),
                          static_cast<int>(pixelH), videoTextureSrv_.Get());
      quadRenderer_->RenderQuads(
          bbRtv, static_cast<int>(pixelW), static_cast<int>(pixelH), logicalW,
          logicalH, quads, false,
          isPQ ? kQuadPassOverlayPq : kQuadPassOverlaySdr);
      if (stagingTex1x1_ &&
          (renderAttemptCount_.load() <= 3 ||
           renderAttemptCount_.load() % 30 == 2) &&
          !isPQ && hostWindow_->videoSwapChain()) {
        Microsoft::WRL::ComPtr<ID3D11Texture2D> bb;
        if (SUCCEEDED(hostWindow_->videoSwapChain()->GetBuffer(
                0, IID_PPV_ARGS(&bb))) &&
            bb) {
          D3D11_BOX box = {pixelW / 2u, pixelH / 2u, 0, pixelW / 2u + 1,
                           pixelH / 2u + 1, 1};
          deviceContext_->CopySubresourceRegion(stagingTex1x1_.Get(), 0, 0, 0, 0,
                                                bb.Get(), 0, &box);
          D3D11_MAPPED_SUBRESOURCE mapped = {};
          if (SUCCEEDED(deviceContext_->Map(stagingTex1x1_.Get(), 0,
                                            D3D11_MAP_READ, 0, &mapped))) {
            bbSampleCenter_.store(*static_cast<const uint32_t*>(mapped.pData));
            deviceContext_->Unmap(stagingTex1x1_.Get(), 0);
          }
        }
      }
      hostWindow_->Present();
      const auto drawEnd = std::chrono::steady_clock::now();
      recordOverlayPerf(
          quads.size(),
          std::chrono::duration<double, std::milli>(drawEnd - drawStart).count());
      lastPresentedFrame = frameDips;
      lastOverlayHadContent = !quads.empty();
      overlayDrawnOnce = true;
    }

    const bool previewEnabled = previewEnabledAtomic_.load();
    if (blurPreview_) {
      blurPreview_->SetEnabled(previewEnabled);
      if (previewEnabled && (newVideoFrame || !wasPreviewEnabled)) {
        blurPreview_->ProduceFrame(*quadRenderer_, videoTextureSrv_.Get(), nowSec);
      }
    }
    wasPreviewEnabled = previewEnabled;

    // First frame for this media generation: post main-thread task that reveals
    // the overlay window + applies root transparency before notifying Dart.
    bool shouldEmitFirstFrame = false;
    {
      std::lock_guard<std::mutex> lock(stateMutex_);
      shouldEmitFirstFrame =
          state_ == SessionState::ready && mediaGen_ > 0 &&
          firstFrameEmittedGen_ != mediaGen_ &&
          firstFrameTaskPostedGen_ != mediaGen_ && mediaVideoW_ > 0 &&
          mediaVideoH_ > 0 &&
          (colorRevision_ == 0 || appliedColorRevision_ == colorRevision_) &&
          successfulRendersThisGen > 0;
      if (shouldEmitFirstFrame) {
        firstFrameTaskPostedGen_ = mediaGen_;
      }
    }
    if (shouldEmitFirstFrame && callbacks_.postToMain) {
      const uint32_t fw = pixelW;
      const uint32_t fh = pixelH;
      const int64_t genForFrame = mediaGen;
      std::weak_ptr<WindowsCompositionSession> weak = shared_from_this();
      callbacks_.postToMain([weak, fw, fh, genForFrame]() {
        auto self = weak.lock();
        if (!self || self->released_.load()) return;
        {
          std::lock_guard<std::mutex> lock(self->stateMutex_);
          if (self->state_ != SessionState::ready ||
              self->mediaGen_ != genForFrame || self->mediaGen_ <= 0 ||
              self->firstFrameEmittedGen_ == genForFrame) {
            return;
          }
          self->firstFrameEmittedGen_ = genForFrame;
        }
        self->overlayWindowVisible_.store(true);
        if (self->callbacks_.onNativePresentationChanged) {
          self->callbacks_.onNativePresentationChanged(self->hostId_, true);
        }
        // Let the render thread position the popup at its exact rect and show
        // it via ApplyPlacement rather than showing it at a stale position.
        if (self->wakeEvent_) {
          SetEvent(self->wakeEvent_);
        }
        Map payload;
        payload[Value("evidence")] = Value("submitted");
        payload[Value("renderer")] = Value(self->activeRenderer_);
        {
          std::lock_guard<std::mutex> lock(self->stateMutex_);
          payload[Value("colorRevision")] =
              MakeInt(self->appliedColorRevision_);
        }
        payload[Value("widthPx")] = MakeInt(static_cast<int64_t>(fw));
        payload[Value("heightPx")] = MakeInt(static_cast<int64_t>(fh));
        self->emitOnMain("firstFrame", payload);
        self->emitStatusOnMain();
      });
    }
  }

  cleanupGpuAndHost();
}
}  // namespace composition
}  // namespace media_kit_video
