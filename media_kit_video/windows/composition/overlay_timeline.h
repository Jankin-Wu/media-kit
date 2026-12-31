// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.
#ifndef MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_OVERLAY_TIMELINE_H_
#define MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_OVERLAY_TIMELINE_H_

#include <cstdint>
#include <deque>
#include <functional>
#include <mutex>
#include <optional>
#include <string>
#include <unordered_set>
#include <vector>

namespace media_kit_video {
namespace composition {

enum class DanmakuKind { kScroll, kTop, kBottom };

const char* DanmakuKindToString(DanmakuKind kind);
DanmakuKind DanmakuKindFromString(const std::string& value);

struct Rect {
  double x = 0;
  double y = 0;
  double width = 0;
  double height = 0;

  double minX() const { return x; }
  double minY() const { return y; }
  double maxX() const { return x + width; }
  double maxY() const { return y + height; }

  Rect intersection(const Rect& other) const;
};

struct DanmakuItem {
  int64_t id = 0;
  int64_t startUs = 0;
  std::string text;
  uint32_t argb = 0xFFFFFFFF;
  DanmakuKind kind = DanmakuKind::kScroll;
};

struct DanmakuPlacement {
  DanmakuItem item;
  int lane = 0;
  double x = 0;
  double y = 0;
  double width = 0;
  double height = 0;
  double fontSize = 20;
  std::string family;
  double glyphHeight = 0;
};

struct SubtitleSnapshot {
  std::string owner = "nativeText";
  int64_t trackId = 0;
  int64_t revision = 0;
  std::vector<std::string> lines;
  std::string fontFamily = "PingFang SC";
  double fontSize = 24;
  double lineHeight = 1.35;
  double bottomInset = 40;
  double horizontalInset = 24;
  uint32_t textColorArgb = 0xFFFFFFFF;
  bool visible = true;
};

struct OverlayOptions {
  double area = 1.0;
  double opacity = 1.0;
  std::string fontFamily = "PingFang SC";
  double fontSize = 20;
  int64_t durationUs = 10000000;
  int64_t staticDurationUs = 5000000;
  bool visible = true;
};

struct ClockAnchor {
  int64_t positionUs = 0;
  double rate = 1.0;
  bool playing = false;
  bool buffering = false;
  double hostTime = 0;
  int64_t wallUs = 0;

  int64_t position(double atHostTime) const;
  int64_t wallPosition(double atHostTime) const;
};

struct CompositionGeometry {
  Rect contentRect;
  Rect visibleRect;
  int64_t revision = 0;

  static CompositionGeometry compute(double viewportWidth,
                                     double viewportHeight,
                                     double aspectRatio,
                                     const std::string& fit,
                                     int64_t revision,
                                     double safeTop = 0,
                                     double safeRight = 0,
                                     double safeBottom = 0,
                                     double safeLeft = 0);
};

struct OverlayDanmakuDebugSnapshot {
  int64_t positionUs = 0;
  int64_t wallUs = 0;
  int activeCount = 0;
  int pendingCount = 0;
  int droppedCount = 0;
  bool visible = true;
  double lastFrameCostMs = 0;
  double averageFrameCostMs = 0;
  double maxFrameCostMs = 0;
  double lastAdvanceDeltaMs = 0;
  uint64_t drawCount = 0;
  double areaWidth = 0;
  double areaHeight = 0;
  std::vector<DanmakuPlacement> placements;
};

// Pure C++ port of the native overlay clock, danmaku queue and lane allocator.
// All time parameters are monotonic host seconds; tests pass them explicitly.
class OverlayTimeline {
 public:
  using MeasureFn =
      std::function<void(const std::string&, const std::string&, double, double*, double*)>;

  static constexpr int kMaxBatchItems = 128;
  static constexpr int64_t kMaxEntryLateUs = 500000;
  static constexpr double kStrokeWidth = 1.5;
  static constexpr double kLineHeightMultiplier = 1.6;
  static constexpr double kDanmakuBitmapPadding = 2.0;

  OverlayTimeline();
  ~OverlayTimeline() = default;

  void setClock(int64_t positionUs,
                double rate,
                bool playing,
                bool buffering,
                double hostTimeSec);
  std::optional<ClockAnchor> clock() const;
  int64_t position(double atHostTimeSec) const;

  void reset(const std::string& reason,
             int64_t targetUs,
             int64_t timelineGen,
             double hostTimeSec);
  void beginMedia();

  std::optional<int64_t> appendDanmaku(int64_t batchId,
                                       int64_t fromUs,
                                       int64_t toUs,
                                       const std::vector<DanmakuItem>& items,
                                       double nowHostTimeSec);
  void setSubtitle(const SubtitleSnapshot& snapshot);
  SubtitleSnapshot subtitle() const;
  void setOptions(const OverlayOptions& options);
  OverlayOptions options() const;

  int64_t timelineGeneration() const;
  int64_t acceptedThroughUs() const;
  int droppedCount() const;

  bool shouldAnimateDanmaku(double hostTimeSec) const;

  std::vector<DanmakuPlacement> activeDanmaku(
      const Rect& areaRect,
      std::optional<int64_t> positionUs,
      double hostTimeSec,
      const MeasureFn& measure);
  std::vector<DanmakuPlacement> advanceDanmakuFrame(const Rect& areaRect,
                                                     double hostTimeSec,
                                                     const MeasureFn& measure);

  void resetPerfStats();
  OverlayDanmakuDebugSnapshot debugSnapshot(double nowHostTimeSec) const;

 private:
  struct ActiveDanmaku {
    DanmakuItem item;
    double yPosition = 0;
    double laneSpacing = 0;
    double x = 0;
    double width = 0;
    double height = 0;
    double glyphHeight = 0;
    double fontSize = 0;
    std::string family;
    int64_t elapsedWallUs = 0;
  };

  void setClockInternal(int64_t positionUs,
                        double rate,
                        bool playing,
                        bool buffering,
                        double nowSec);
  void clearDanmakuQueue(double nowSec);
  void pruneSeenIdsIfNeeded();
  void recordFrameStatsLocked(double costMs, double hostTimeSec);
  std::vector<DanmakuPlacement> computeActivePlacementsLocked(
      const Rect& areaRect,
      std::optional<int64_t> positionUs,
      double hostTimeSec,
      const MeasureFn& measure);
  std::optional<double> allocateLaneYPosition(DanmakuKind kind,
                                              int laneCount,
                                              double lineSpacing,
                                              double newBoxWidth,
                                              double viewWidth) const;
  bool tracksOverlap(const ActiveDanmaku& existing,
                     double candidateY,
                     double lineSpacing) const;
  bool staticCanAddToTrack(double candidateY,
                           DanmakuKind kind,
                           double lineSpacing) const;
  bool scrollCanAddToTrack(double candidateY,
                           double lineSpacing,
                           double newBoxWidth,
                           double viewWidth) const;

  mutable std::recursive_mutex mutex_;
  std::optional<ClockAnchor> clock_;
  int64_t timelineGeneration_ = 0;
  SubtitleSnapshot subtitle_;
  OverlayOptions options_;

  std::vector<DanmakuItem> pending_;
  static constexpr size_t kPendingCapacity = 1024;
  static constexpr size_t kMaxVisible = 300;
  int64_t acceptedThroughUs_ = -1;
  int droppedCount_ = 0;
  std::unordered_set<int64_t> seenIds_;
  std::deque<int64_t> seenIdQueue_;
  size_t seenQueueHead_ = 0;

  std::vector<ActiveDanmaku> active_;
  std::optional<int64_t> lastAdvanceWallUs_;
  std::optional<double> lastReferenceHostTime_;
  std::optional<double> lastFrameHostTime_;
  double lastAdvanceDeltaMs_ = 0;
  double lastFrameCostMs_ = 0;
  double averageFrameCostMs_ = 0;
  double maxFrameCostMs_ = 0;
  uint64_t drawCount_ = 0;
  std::vector<DanmakuPlacement> lastPlacements_;
  double lastAreaWidth_ = 0;
  double lastAreaHeight_ = 0;
};

}  // namespace composition
}  // namespace media_kit_video

#endif  // MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_OVERLAY_TIMELINE_H_
