// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.
#include "overlay_timeline.h"

#include <algorithm>
#include <chrono>
#include <cmath>

namespace media_kit_video {
namespace composition {

namespace {
double SteadyNowSec() {
  const auto now = std::chrono::steady_clock::now().time_since_epoch();
  return std::chrono::duration<double>(now).count();
}

int64_t SafeSecondsToMicroseconds(double seconds) {
  if (!std::isfinite(seconds)) {
    return 0;
  }
  const double micros = seconds * 1000000.0;
  if (micros <= 0) {
    return 0;
  }
  constexpr double kMaxSafe = 9.0e18;
  if (micros >= kMaxSafe) {
    return 9000000000000000000LL;
  }
  return static_cast<int64_t>(micros);
}
}  // namespace

const char* DanmakuKindToString(DanmakuKind kind) {
  switch (kind) {
    case DanmakuKind::kScroll:
      return "scroll";
    case DanmakuKind::kTop:
      return "top";
    case DanmakuKind::kBottom:
      return "bottom";
  }
  return "scroll";
}

DanmakuKind DanmakuKindFromString(const std::string& value) {
  if (value == "top") {
    return DanmakuKind::kTop;
  }
  if (value == "bottom") {
    return DanmakuKind::kBottom;
  }
  return DanmakuKind::kScroll;
}

Rect Rect::intersection(const Rect& other) const {
  const double left = std::max(minX(), other.minX());
  const double top = std::max(minY(), other.minY());
  const double right = std::min(maxX(), other.maxX());
  const double bottom = std::min(maxY(), other.maxY());
  if (right <= left || bottom <= top) {
    return Rect{left, top, 0, 0};
  }
  return Rect{left, top, right - left, bottom - top};
}

int64_t ClockAnchor::position(double atHostTime) const {
  if (!playing || buffering) {
    return positionUs;
  }
  const double elapsed = std::max(0.0, atHostTime - hostTime);
  return positionUs + SafeSecondsToMicroseconds(elapsed * rate);
}

int64_t ClockAnchor::wallPosition(double atHostTime) const {
  if (!playing || buffering) {
    return wallUs;
  }
  const double elapsed = std::max(0.0, atHostTime - hostTime);
  return wallUs + SafeSecondsToMicroseconds(elapsed);
}

CompositionGeometry CompositionGeometry::compute(double viewportWidth,
                                                 double viewportHeight,
                                                 double aspectRatio,
                                                 const std::string& fit,
                                                 int64_t revision,
                                                 double safeTop,
                                                 double safeRight,
                                                 double safeBottom,
                                                 double safeLeft) {
  const double sw = viewportWidth - safeLeft - safeRight;
  const double sh = viewportHeight - safeTop - safeBottom;
  if (!std::isfinite(sw) || !std::isfinite(sh) || sw <= 0 || sh <= 0 ||
      !std::isfinite(aspectRatio) || aspectRatio <= 0 || viewportHeight <= 0 ||
      !std::isfinite(viewportHeight) || !std::isfinite(viewportWidth)) {
    return CompositionGeometry{Rect{}, Rect{}, revision};
  }
  double contentWidth = viewportWidth;
  double contentHeight = viewportHeight;
  if (fit == "cover") {
    if (viewportWidth / viewportHeight > aspectRatio) {
      contentWidth = viewportWidth;
    } else {
      contentWidth = viewportHeight * aspectRatio;
    }
    contentHeight = contentWidth / aspectRatio;
  } else if (fit == "fill") {
    contentWidth = viewportWidth;
    contentHeight = viewportHeight;
  } else {
    if (viewportWidth / viewportHeight > aspectRatio) {
      contentWidth = viewportHeight * aspectRatio;
    } else {
      contentWidth = viewportWidth;
    }
    contentHeight = contentWidth / aspectRatio;
  }
  const Rect content{safeLeft + (sw - contentWidth) / 2,
                     safeTop + (sh - contentHeight) / 2,
                     contentWidth,
                     contentHeight};
  const Rect bounds{safeLeft, safeTop, sw, sh};
  return CompositionGeometry{content, content.intersection(bounds), revision};
}

OverlayTimeline::OverlayTimeline() = default;

std::optional<ClockAnchor> OverlayTimeline::clock() const {
  std::lock_guard<std::recursive_mutex> lock(mutex_);
  return clock_;
}

void OverlayTimeline::setClock(int64_t positionUs,
                               double rate,
                               bool playing,
                               bool buffering,
                               double hostTimeSec) {
  std::lock_guard<std::recursive_mutex> lock(mutex_);
  setClockInternal(positionUs, rate, playing, buffering, hostTimeSec);
}

void OverlayTimeline::setClockInternal(int64_t positionUs,
                                       double rate,
                                       bool playing,
                                       bool buffering,
                                       double nowSec) {
  const int64_t inheritedWallUs =
      clock_.has_value() ? clock_->wallPosition(nowSec) : 0;
  int64_t effectivePositionUs = std::max<int64_t>(0, positionUs);
  if (clock_.has_value()) {
    if (clock_->playing && !clock_->buffering && playing && !buffering &&
        clock_->rate == rate) {
      const int64_t predicted = clock_->position(nowSec);
      const int64_t drift =
          predicted >= effectivePositionUs
              ? predicted - effectivePositionUs
              : effectivePositionUs - predicted;
      if (drift < 150000) {
        return;
      }
    } else if (clock_->playing && !playing) {
      const int64_t predicted = clock_->position(nowSec);
      if (predicted > effectivePositionUs &&
          predicted - effectivePositionUs < 300000) {
        effectivePositionUs = predicted;
      }
    }
  }
  ClockAnchor anchor;
  anchor.positionUs = effectivePositionUs;
  anchor.rate = rate;
  anchor.playing = playing;
  anchor.buffering = buffering;
  anchor.hostTime = nowSec;
  anchor.wallUs = inheritedWallUs;
  clock_ = anchor;
  lastAdvanceWallUs_ = anchor.wallPosition(nowSec);
  lastReferenceHostTime_ = nowSec;
}

int64_t OverlayTimeline::position(double atHostTimeSec) const {
  std::lock_guard<std::recursive_mutex> lock(mutex_);
  if (!clock_.has_value()) {
    return 0;
  }
  return clock_->position(atHostTimeSec);
}

void OverlayTimeline::reset(const std::string& reason,
                            int64_t targetUs,
                            int64_t timelineGen,
                            double hostTimeSec) {
  (void)reason;
  std::lock_guard<std::recursive_mutex> lock(mutex_);
  timelineGeneration_ = timelineGen;
  pending_.clear();
  active_.clear();
  lastPlacements_.clear();
  seenIds_.clear();
  seenIdQueue_.clear();
  seenQueueHead_ = 0;
  acceptedThroughUs_ = std::max<int64_t>(0, targetUs);
  const double now = hostTimeSec > 0 ? hostTimeSec
                                      : lastReferenceHostTime_.value_or(SteadyNowSec());
  const int64_t inheritedWallUs =
      clock_.has_value() ? clock_->wallPosition(now) : 0;
  ClockAnchor anchor;
  if (clock_.has_value()) {
    anchor.rate = clock_->rate;
    anchor.playing = clock_->playing;
    anchor.buffering = clock_->buffering;
  } else {
    anchor.rate = 1.0;
    anchor.playing = true;
    anchor.buffering = false;
  }
  anchor.positionUs = std::max<int64_t>(0, targetUs);
  anchor.hostTime = now;
  anchor.wallUs = inheritedWallUs;
  clock_ = anchor;
  lastAdvanceWallUs_ = anchor.wallPosition(now);
  lastReferenceHostTime_ = now;
}

void OverlayTimeline::beginMedia() {
  std::lock_guard<std::recursive_mutex> lock(mutex_);
  timelineGeneration_ = 0;
  pending_.clear();
  active_.clear();
  lastPlacements_.clear();
  seenIds_.clear();
  seenIdQueue_.clear();
  seenQueueHead_ = 0;
  lastAdvanceWallUs_.reset();
  acceptedThroughUs_ = -1;
  subtitle_ = SubtitleSnapshot();
  clock_.reset();
}

std::optional<int64_t> OverlayTimeline::appendDanmaku(
    int64_t batchId,
    int64_t fromUs,
    int64_t toUs,
    const std::vector<DanmakuItem>& items,
    double nowHostTimeSec) {
  (void)batchId;
  (void)fromUs;
  std::lock_guard<std::recursive_mutex> lock(mutex_);
  if (static_cast<int>(items.size()) > kMaxBatchItems) {
    return std::nullopt;
  }
  if (!options_.visible) {
    acceptedThroughUs_ = std::max(acceptedThroughUs_, toUs);
    return acceptedThroughUs_;
  }
  const double now = lastReferenceHostTime_.value_or(nowHostTimeSec);
  const int64_t pos = clock_.has_value() ? clock_->position(now) : 0;
  pending_.erase(
      std::remove_if(pending_.begin(), pending_.end(),
                     [pos](const DanmakuItem& item) {
                       return item.startUs + kMaxEntryLateUs < pos;
                     }),
      pending_.end());
  std::vector<DanmakuItem> newItems;
  std::unordered_set<int64_t> batchSeen;
  for (const auto& item : items) {
    if (seenIds_.count(item.id) > 0 || batchSeen.count(item.id) > 0) {
      continue;
    }
    batchSeen.insert(item.id);
    newItems.push_back(item);
  }
  if (pending_.size() + newItems.size() > kPendingCapacity) {
    return std::nullopt;
  }
  for (const auto& item : newItems) {
    seenIds_.insert(item.id);
    seenIdQueue_.push_back(item.id);
    pending_.push_back(item);
  }
  if (!newItems.empty()) {
    std::stable_sort(pending_.begin(), pending_.end(),
                     [](const DanmakuItem& a, const DanmakuItem& b) {
                       if (a.startUs != b.startUs) {
                         return a.startUs < b.startUs;
                       }
                       return a.id < b.id;
                     });
  }
  pruneSeenIdsIfNeeded();
  acceptedThroughUs_ = std::max(acceptedThroughUs_, toUs);
  return acceptedThroughUs_;
}

void OverlayTimeline::pruneSeenIdsIfNeeded() {
  if (seenIds_.size() <= 20000 || seenQueueHead_ >= seenIdQueue_.size()) {
    return;
  }
  const size_t targetRemove = seenIds_.size() - 16000;
  size_t removed = 0;
  while (seenQueueHead_ < seenIdQueue_.size() && removed < targetRemove) {
    const int64_t id = seenIdQueue_[seenQueueHead_];
    ++seenQueueHead_;
    if (seenIds_.erase(id) > 0) {
      ++removed;
    }
  }
  if (seenQueueHead_ > 8192) {
    seenIdQueue_.erase(seenIdQueue_.begin(),
                       seenIdQueue_.begin() +
                           static_cast<std::ptrdiff_t>(seenQueueHead_));
    seenQueueHead_ = 0;
  }
}

void OverlayTimeline::setSubtitle(const SubtitleSnapshot& snapshot) {
  std::lock_guard<std::recursive_mutex> lock(mutex_);
  subtitle_ = snapshot;
}

SubtitleSnapshot OverlayTimeline::subtitle() const {
  std::lock_guard<std::recursive_mutex> lock(mutex_);
  return subtitle_;
}

void OverlayTimeline::setOptions(const OverlayOptions& options) {
  std::lock_guard<std::recursive_mutex> lock(mutex_);
  const bool wasVisible = options_.visible;
  options_ = options;
  if ((wasVisible && !options.visible) ||
      (!options.visible && (!pending_.empty() || !active_.empty()))) {
    clearDanmakuQueue(lastReferenceHostTime_.value_or(SteadyNowSec()));
  }
}

void OverlayTimeline::clearDanmakuQueue(double nowSec) {
  pending_.clear();
  active_.clear();
  lastPlacements_.clear();
  seenIds_.clear();
  seenIdQueue_.clear();
  seenQueueHead_ = 0;
  if (clock_.has_value()) {
    lastAdvanceWallUs_ = clock_->wallPosition(nowSec);
  }
}

OverlayOptions OverlayTimeline::options() const {
  std::lock_guard<std::recursive_mutex> lock(mutex_);
  return options_;
}

int64_t OverlayTimeline::timelineGeneration() const {
  std::lock_guard<std::recursive_mutex> lock(mutex_);
  return timelineGeneration_;
}

int64_t OverlayTimeline::acceptedThroughUs() const {
  std::lock_guard<std::recursive_mutex> lock(mutex_);
  return acceptedThroughUs_;
}

int OverlayTimeline::droppedCount() const {
  std::lock_guard<std::recursive_mutex> lock(mutex_);
  return droppedCount_;
}

bool OverlayTimeline::shouldAnimateDanmaku(double hostTimeSec) const {
  std::lock_guard<std::recursive_mutex> lock(mutex_);
  if (!options_.visible || !clock_.has_value()) {
    return false;
  }
  if (!clock_->playing || clock_->buffering) {
    return false;
  }
  if (!active_.empty()) {
    return true;
  }
  const int64_t pos = clock_->position(hostTimeSec);
  for (const auto& item : pending_) {
    if (item.startUs + kMaxEntryLateUs >= pos) {
      return true;
    }
  }
  return false;
}

std::vector<DanmakuPlacement> OverlayTimeline::activeDanmaku(
    const Rect& areaRect,
    std::optional<int64_t> positionUs,
    double hostTimeSec,
    const MeasureFn& measure) {
  const auto frameStart = std::chrono::steady_clock::now();
  std::lock_guard<std::recursive_mutex> lock(mutex_);
  std::vector<DanmakuPlacement> placements = computeActivePlacementsLocked(
      areaRect, positionUs, hostTimeSec, measure);
  const auto frameEnd = std::chrono::steady_clock::now();
  const double costMs =
      std::chrono::duration<double, std::milli>(frameEnd - frameStart).count();
  recordFrameStatsLocked(costMs, hostTimeSec);
  lastPlacements_ = placements;
  return placements;
}

std::vector<DanmakuPlacement> OverlayTimeline::advanceDanmakuFrame(
    const Rect& areaRect,
    double hostTimeSec,
    const MeasureFn& measure) {
  std::lock_guard<std::recursive_mutex> lock(mutex_);
  lastPlacements_ = computeActivePlacementsLocked(areaRect, std::nullopt,
                                                   hostTimeSec, measure);
  return lastPlacements_;
}

void OverlayTimeline::recordFrameStatsLocked(double costMs, double hostTimeSec) {
  lastFrameCostMs_ = costMs;
  averageFrameCostMs_ =
      averageFrameCostMs_ == 0
          ? costMs
          : averageFrameCostMs_ * 0.9 + costMs * 0.1;
  maxFrameCostMs_ = std::max(maxFrameCostMs_, costMs);
  if (lastFrameHostTime_.has_value()) {
    lastAdvanceDeltaMs_ = std::max(0.0, (hostTimeSec - *lastFrameHostTime_) * 1000.0);
  }
  lastFrameHostTime_ = hostTimeSec;
  ++drawCount_;
}

std::vector<DanmakuPlacement> OverlayTimeline::computeActivePlacementsLocked(
    const Rect& areaRect,
    std::optional<int64_t> positionUs,
    double hostTimeSec,
    const MeasureFn& measure) {
  lastReferenceHostTime_ = hostTimeSec;
  const double viewWidth = areaRect.width;
  const double viewHeight = areaRect.height;
  lastAreaWidth_ = viewWidth;
  lastAreaHeight_ = viewHeight;
  const int64_t wallUs =
      clock_.has_value()
          ? clock_->wallPosition(hostTimeSec)
          : SafeSecondsToMicroseconds(hostTimeSec);

  if (!options_.visible || viewWidth <= 0 || viewHeight <= 0) {
    if (!options_.visible && (!active_.empty() || !pending_.empty())) {
      clearDanmakuQueue(hostTimeSec);
    }
    lastAdvanceWallUs_ = wallUs;
    return {};
  }

  const bool canAdvanceAndSpawn =
      clock_.has_value() && clock_->playing && !clock_->buffering;
  int64_t dtWallUs = 0;
  if (canAdvanceAndSpawn && lastAdvanceWallUs_.has_value()) {
    dtWallUs = std::min<int64_t>(
        std::max<int64_t>(0, wallUs - *lastAdvanceWallUs_), 250000);
  }
  lastAdvanceWallUs_ = wallUs;
  const double dtWallSeconds = static_cast<double>(dtWallUs) / 1000000.0;

  const double currentFontSize = std::max(1.0, options_.fontSize);
  const std::string currentFamily = options_.fontFamily;
  const double lineSpacing = currentFontSize * kLineHeightMultiplier;
  const int64_t positionUsValue =
      positionUs.has_value()
          ? *positionUs
          : (clock_.has_value() ? clock_->position(hostTimeSec) : 0);
  const double durationWallSeconds =
      static_cast<double>(std::max<int64_t>(options_.durationUs, 1)) / 1000000.0;
  const int64_t staticDurationUs = std::max<int64_t>(options_.staticDurationUs, 1);

  size_t index = 0;
  while (index < active_.size()) {
    ActiveDanmaku entry = active_[index];
    if (entry.fontSize != currentFontSize || entry.family != currentFamily ||
        entry.width <= 0) {
      double measuredWidth = 0;
      double measuredHeight = 0;
      measure(entry.item.text, currentFamily, currentFontSize, &measuredWidth,
              &measuredHeight);
      entry.width = measuredWidth + kStrokeWidth;
      entry.glyphHeight = measuredHeight;
      entry.height = entry.glyphHeight + kStrokeWidth;
      entry.fontSize = currentFontSize;
      entry.family = currentFamily;
    }
    const double boxWidth = entry.width;

    bool remove = false;
    if (entry.item.kind == DanmakuKind::kScroll) {
      if (canAdvanceAndSpawn) {
        const double distance = viewWidth + boxWidth;
        entry.x -= (distance / durationWallSeconds) * dtWallSeconds;
      }
      if (entry.x < -boxWidth || entry.x > viewWidth) {
        remove = true;
      }
    } else {
      if (canAdvanceAndSpawn) {
        entry.elapsedWallUs += dtWallUs;
      }
      if (entry.elapsedWallUs >= staticDurationUs) {
        remove = true;
      } else {
        entry.x = viewWidth / 2.0 - boxWidth / 2.0;
      }
    }

    if (remove) {
      active_.erase(active_.begin() + static_cast<std::ptrdiff_t>(index));
    } else {
      active_[index] = entry;
      ++index;
    }
  }

  if (canAdvanceAndSpawn) {
    size_t consumedCount = 0;
    while (consumedCount < pending_.size() &&
           pending_[consumedCount].startUs <= positionUsValue) {
      ++consumedCount;
    }
    if (consumedCount > 0) {
      std::vector<DanmakuItem> dueItems(pending_.begin(),
                                        pending_.begin() +
                                            static_cast<std::ptrdiff_t>(consumedCount));
      pending_.erase(pending_.begin(),
                     pending_.begin() + static_cast<std::ptrdiff_t>(consumedCount));
      const double area = std::max(0.0, std::min(1.0, options_.area));
      int laneCount = static_cast<int>(std::floor(viewHeight * area / lineSpacing));
      if (area >= 1.0 - 0.0001) {
        laneCount -= 1;
      }

      for (const auto& item : dueItems) {
        const int64_t lateUs = positionUsValue - item.startUs;
        if (lateUs > kMaxEntryLateUs) {
          ++droppedCount_;
          continue;
        }
        if (active_.size() >= kMaxVisible || laneCount <= 0 || lineSpacing <= 0) {
          ++droppedCount_;
          continue;
        }
        double measuredWidth = 0;
        double measuredHeight = 0;
        measure(item.text, currentFamily, currentFontSize, &measuredWidth,
                &measuredHeight);
        const double boxWidth = measuredWidth + kStrokeWidth;
        const double glyphHeight = measuredHeight;
        const double boxHeight = glyphHeight + kStrokeWidth;

        const auto yPosition =
            allocateLaneYPosition(item.kind, laneCount, lineSpacing, boxWidth,
                                  viewWidth);
        if (!yPosition.has_value()) {
          ++droppedCount_;
          continue;
        }

        double startX = areaRect.maxX();
        if (item.kind != DanmakuKind::kScroll) {
          startX = viewWidth / 2.0 - boxWidth / 2.0 + areaRect.minX();
        }
        ActiveDanmaku added;
        added.item = item;
        added.yPosition = *yPosition;
        added.laneSpacing = lineSpacing;
        added.x = startX;
        added.width = boxWidth;
        added.height = boxHeight;
        added.glyphHeight = glyphHeight;
        added.fontSize = currentFontSize;
        added.family = currentFamily;
        added.elapsedWallUs = 0;
        active_.push_back(added);
      }
    }
  }

  std::vector<DanmakuPlacement> placements;
  placements.reserve(active_.size());
  for (const auto& entry : active_) {
    double y = areaRect.minY() + entry.yPosition;
    if (entry.item.kind == DanmakuKind::kBottom) {
      y = areaRect.maxY() - entry.yPosition - entry.height;
    }
    DanmakuPlacement placement;
    placement.item = entry.item;
    placement.lane = static_cast<int>(std::round(entry.yPosition / std::max(entry.laneSpacing, 1.0)));
    placement.x = entry.x;
    placement.y = y;
    placement.width = entry.width;
    placement.height = entry.height;
    placement.fontSize = entry.fontSize;
    placement.family = entry.family;
    placement.glyphHeight = entry.glyphHeight;
    placements.push_back(placement);
  }
  return placements;
}

std::optional<double> OverlayTimeline::allocateLaneYPosition(
    DanmakuKind kind,
    int laneCount,
    double lineSpacing,
    double newBoxWidth,
    double viewWidth) const {
  for (int i = 0; i < laneCount; ++i) {
    const double candidateY = static_cast<double>(i) * lineSpacing;
    if (kind == DanmakuKind::kBottom && candidateY <= lineSpacing) {
      continue;
    }
    bool available = false;
    if (kind == DanmakuKind::kScroll) {
      available = scrollCanAddToTrack(candidateY, lineSpacing, newBoxWidth,
                                      viewWidth);
    } else {
      available = staticCanAddToTrack(candidateY, kind, lineSpacing);
    }
    if (available) {
      return candidateY;
    }
  }
  return std::nullopt;
}

bool OverlayTimeline::tracksOverlap(const ActiveDanmaku& existing,
                                    double candidateY,
                                    double lineSpacing) const {
  return std::abs(existing.yPosition - candidateY) <
         std::min(existing.laneSpacing, lineSpacing) * 0.85;
}

bool OverlayTimeline::staticCanAddToTrack(double candidateY,
                                          DanmakuKind kind,
                                          double lineSpacing) const {
  for (const auto& entry : active_) {
    if (entry.item.kind == kind &&
        tracksOverlap(entry, candidateY, lineSpacing)) {
      return false;
    }
  }
  return true;
}

bool OverlayTimeline::scrollCanAddToTrack(double candidateY,
                                          double lineSpacing,
                                          double newBoxWidth,
                                          double viewWidth) const {
  for (const auto& entry : active_) {
    if (entry.item.kind != DanmakuKind::kScroll ||
        !tracksOverlap(entry, candidateY, lineSpacing)) {
      continue;
    }
    const double existingEndPosition = entry.x + entry.width;
    if (viewWidth - existingEndPosition < 0) {
      return false;
    }
    if (entry.width < newBoxWidth) {
      const double remaining =
          1.0 - ((viewWidth - entry.x) / (entry.width + viewWidth));
      const double allowed = viewWidth / (viewWidth + newBoxWidth);
      if (remaining > allowed) {
        return false;
      }
    }
  }
  return true;
}

void OverlayTimeline::resetPerfStats() {
  std::lock_guard<std::recursive_mutex> lock(mutex_);
  lastFrameCostMs_ = 0;
  averageFrameCostMs_ = 0;
  maxFrameCostMs_ = 0;
  drawCount_ = 0;
}

OverlayDanmakuDebugSnapshot OverlayTimeline::debugSnapshot(
    double nowHostTimeSec) const {
  std::lock_guard<std::recursive_mutex> lock(mutex_);
  OverlayDanmakuDebugSnapshot snapshot;
  snapshot.positionUs = clock_.has_value() ? clock_->position(nowHostTimeSec) : 0;
  snapshot.wallUs = clock_.has_value() ? clock_->wallPosition(nowHostTimeSec) : 0;
  snapshot.activeCount = static_cast<int>(active_.size());
  snapshot.pendingCount = static_cast<int>(pending_.size());
  snapshot.droppedCount = droppedCount_;
  snapshot.visible = options_.visible;
  snapshot.lastFrameCostMs = lastFrameCostMs_;
  snapshot.averageFrameCostMs = averageFrameCostMs_;
  snapshot.maxFrameCostMs = maxFrameCostMs_;
  snapshot.lastAdvanceDeltaMs = lastAdvanceDeltaMs_;
  snapshot.drawCount = drawCount_;
  snapshot.areaWidth = lastAreaWidth_;
  snapshot.areaHeight = lastAreaHeight_;
  snapshot.placements = lastPlacements_;
  return snapshot;
}

}  // namespace composition
}  // namespace media_kit_video
