// Pure C++ unit tests for OverlayTimeline and CompositionGeometry.
// Runs without Win32, Flutter or libmpv dependencies on both macOS and Windows.
#include "../composition/overlay_timeline.h"

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <vector>

using namespace media_kit_video::composition;

namespace {
int g_failures = 0;

void Check(bool condition, const char* message) {
  if (!condition) {
    ++g_failures;
    std::fprintf(stderr, "[FAIL] %s\n", message);
  }
}

void CheckNear(double actual, double expected, double eps, const char* message) {
  if (std::fabs(actual - expected) > eps) {
    ++g_failures;
    std::fprintf(stderr, "[FAIL] %s (actual=%.4f expected=%.4f)\n", message,
                 actual, expected);
  }
}

OverlayTimeline::MeasureFn FixedMeasure(double width, double height) {
  return [width, height](const std::string&, const std::string&, double,
                         double* outW, double* outH) {
    *outW = width;
    *outH = height;
  };
}

DanmakuItem MakeItem(int64_t id,
                     int64_t startUs,
                     DanmakuKind kind = DanmakuKind::kScroll,
                     const std::string& text = "hello") {
  DanmakuItem item;
  item.id = id;
  item.startUs = startUs;
  item.kind = kind;
  item.text = text;
  return item;
}

void TestGeometry() {
  const auto contain = CompositionGeometry::compute(1000, 500, 16.0 / 9.0,
                                                     "contain", 1);
  CheckNear(contain.contentRect.width, 500 * 16.0 / 9.0, 0.001, "contain width");
  CheckNear(contain.contentRect.height, 500, 0.001, "contain height");
  CheckNear(contain.contentRect.x, (1000 - 500 * 16.0 / 9.0) / 2.0, 0.001,
            "contain x centered");
  CheckNear(contain.visibleRect.width, contain.contentRect.width, 0.001,
            "contain visible == content when inside");

  const auto cover = CompositionGeometry::compute(1000, 500, 4.0 / 3.0, "cover",
                                                  2);
  CheckNear(cover.contentRect.width, 1000, 0.001, "cover width");
  CheckNear(cover.contentRect.height, 750, 0.001, "cover height");
  CheckNear(cover.visibleRect.height, 500, 0.001, "cover visible clipped");
  CheckNear(cover.visibleRect.y, 0, 0.001, "cover visible top");

  const auto insets = CompositionGeometry::compute(1000, 500, 1.0, "fill", 3, 50,
                                                   40, 30, 20);
  // Swift fill uses viewportWidth/viewportHeight and centers inside sw/sh.
  CheckNear(insets.contentRect.width, 1000, 0.001, "insets fill width");
  CheckNear(insets.contentRect.height, 500, 0.001, "insets fill height");
  CheckNear(insets.contentRect.x, 20 + (940.0 - 1000.0) / 2.0, 0.001,
            "insets fill x");

  const auto invalid = CompositionGeometry::compute(0, 500, 1.777, "contain", 4);
  Check(invalid.contentRect.width == 0 && invalid.revision == 4,
        "zero viewport gives zero rect with revision");
}

void TestClockAnchor() {
  OverlayTimeline timeline;
  Check(timeline.position(10.0) == 0, "no clock position is 0");
  timeline.setClock(1000000, 2.0, true, false, 10.0);
  Check(timeline.position(10.5) == 2000000, "clock advances at rate 2x");

  // Small drift (<150ms) is ignored while playing at same rate.
  timeline.setClock(2120000, 2.0, true, false, 10.5);
  CheckNear(timeline.position(10.5) - 2000000.0, 0.0, 1.0, "small drift smoothed");
  // Larger drift re-anchors immediately.
  timeline.setClock(3000000, 2.0, true, false, 10.5);
  Check(timeline.position(10.5) == 3000000, "large drift reanchors");

  // Wall clock advances at 1x even at 2x playback rate, and pauses on pause.
  const auto beforePause = timeline.clock().value();
  const int64_t wallAt105 = beforePause.wallPosition(10.5);
  Check(timeline.position(11.0) == 4000000, "media position advances by rate");
  // Transition to pause keeps predicted position within 300ms.
  timeline.setClock(3800000, 2.0, false, false, 11.0);
  Check(timeline.position(20.0) == 4000000, "pause transition avoids pullback");
  const auto pausedClock = timeline.clock().value();
  Check(pausedClock.wallPosition(20.0) == wallAt105 + 500000,
        "wall clock frozen while paused");
}

void TestDanmakuQueueAndBusy() {
  OverlayTimeline timeline;
  timeline.setClock(0, 1.0, true, false, 1.0);

  // Busy does not mark ids seen, so retry with smaller capacity can succeed.
  std::vector<DanmakuItem> batch;
  for (int i = 0; i < 128; ++i) {
    batch.push_back(MakeItem(i + 1, 100000000));
  }
  for (int b = 0; b < 8; ++b) {
    std::vector<DanmakuItem> distinct;
    for (int i = 0; i < 128; ++i) {
      distinct.push_back(MakeItem(b * 128 + i + 1, 100000000));
    }
    const auto accepted = timeline.appendDanmaku(b, 0, 100000000, distinct, 1.0);
    Check(accepted.has_value(), "initial batches accepted");
  }
  std::vector<DanmakuItem> overflowBatch;
  for (int i = 2000; i < 2100; ++i) {
    overflowBatch.push_back(MakeItem(i, 100000000));
  }
  const auto busy = timeline.appendDanmaku(99, 0, 100000000, overflowBatch, 1.0);
  Check(!busy.has_value(), "over-capacity batch returns busy");
  Check(timeline.acceptedThroughUs() == 100000000, "busy does not change watermark");

  // Oversized batch (>128 items) rejected as busy/invalid optional nullopt.
  std::vector<DanmakuItem> huge;
  for (int i = 0; i < 129; ++i) {
    huge.push_back(MakeItem(50000 + i, 0));
  }
  Check(!timeline.appendDanmaku(100, 0, 100, huge, 1.0).has_value(),
        "batch larger than maxBatchItems rejected");

  // visible=false acknowledges and does not queue.
  OverlayOptions hidden = timeline.options();
  hidden.visible = false;
  timeline.setOptions(hidden);
  Check(timeline.appendDanmaku(101, 0, 500000, {MakeItem(777, 0)}, 1.0)
            .has_value(), "hidden visible=false batch acknowledged");
  Check(timeline.appendDanmaku(102, 0, 500000, {MakeItem(777, 0)}, 1.0)
            .has_value(), "hidden batch ids not marked seen");
  hidden.visible = true;
  timeline.setOptions(hidden);

  // Re-sending id=777 after hidden ack should still enter queue (not seen).
  const auto retry = timeline.appendDanmaku(103, 0, 500000, {MakeItem(777, 0)}, 1.0);
  Check(retry.has_value() && timeline.debugSnapshot(1.0).pendingCount == 1,
        "id from hidden batch can be queued later");
}

void TestPlacementsAndLanes() {
  OverlayTimeline timeline;
  timeline.setClock(0, 1.0, true, false, 0.0);
  const Rect area{0, 0, 800, 320};
  const auto measure = FixedMeasure(100, 24);

  // 20pt font -> lineSpacing = 32 -> laneCount = floor(320/32)-1 = 9.
  timeline.appendDanmaku(1, 0, 1000000, {MakeItem(1, 0)}, 0.0);
  auto placements = timeline.activeDanmaku(area, std::nullopt, 0.0, measure);
  Check(placements.size() == 1, "one due item becomes active");
  CheckNear(placements[0].x, 800, 0.001, "scroll starts at right edge");
  CheckNear(placements[0].y, 0, 0.001, "scroll starts in first lane");

  // Scroll collision prevents a second item in lane 0 immediately behind it.
  timeline.appendDanmaku(2, 0, 1000000, {MakeItem(2, 0)}, 0.0);
  placements = timeline.activeDanmaku(area, std::nullopt, 0.0, measure);
  Check(placements.size() == 2, "second item placed in different lane");
  Check(placements[1].y != placements[0].y, "collision avoided lane overlap");

  // Advance in 0.1s steps (each below the 250ms dt clamp) for 1s total.
  for (int s = 1; s <= 10; ++s) {
    placements = timeline.activeDanmaku(area, std::nullopt, s * 0.1, measure);
  }
  const double boxWidth = 100 + OverlayTimeline::kStrokeWidth;
  const double expectedX = 800 - ((800.0 + boxWidth) * 1.0 / 10.0);
  CheckNear(placements[0].x, expectedX, 0.01, "scroll integrates wall delta");

  // A single 1s jump is clamped to dtWallUs = 250_000 (250ms).
  OverlayTimeline jumpTimeline;
  jumpTimeline.setClock(0, 1.0, true, false, 0.0);
  jumpTimeline.appendDanmaku(1, 0, 100, {MakeItem(1, 0)}, 0.0);
  jumpTimeline.activeDanmaku(area, std::nullopt, 0.0, measure);
  const auto jumpP = jumpTimeline.activeDanmaku(area, std::nullopt, 1.0, measure);
  CheckNear(jumpP[0].x, 800 - ((800.0 + boxWidth) * 0.25 / 10.0), 0.01,
            "single long delta clamped to 250ms");

  // Top danmaku: centered and expires after staticDurationUs (5s default).
  OverlayTimeline staticTimeline;
  staticTimeline.setClock(0, 1.0, true, false, 0.0);
  staticTimeline.appendDanmaku(
      1, 0, 1000, {MakeItem(10, 0, DanmakuKind::kTop),
                   MakeItem(11, 0, DanmakuKind::kBottom)},
      0.0);
  auto staticP = staticTimeline.activeDanmaku(area, std::nullopt, 0.0, measure);
  Check(staticP.size() == 2, "top and bottom active");
  CheckNear(staticP[0].x, 400 - boxWidth / 2.0, 0.001, "top centered x");
  // Bottom skips lane 0 (candidateY <= lineSpacing), so yPosition >= 32.
  const double bottomYOffset = 320 - staticP[1].y - staticP[1].height;
  Check(bottomYOffset >= 32.0 - 0.01, "bottom lane skips first line for subtitle");

  // Paused timeline does not advance and does not consume pending items.
  staticTimeline.setClock(1000000, 1.0, false, false, 2.0);
  staticTimeline.appendDanmaku(2, 0, 2000000, {MakeItem(12, 2000000)}, 2.0);
  auto pausedP = staticTimeline.activeDanmaku(area, std::nullopt, 4.0, measure);
  Check(pausedP.size() == 2, "paused timeline keeps existing items, no spawn");
  const auto wallBefore = staticTimeline.debugSnapshot(4.0).wallUs;
  Check(staticTimeline.debugSnapshot(5.0).wallUs == wallBefore,
        "wall clock frozen while paused");

  // Late entry > 500ms is dropped.
  OverlayTimeline lateTimeline;
  lateTimeline.setClock(1000000, 1.0, true, false, 10.0);
  lateTimeline.appendDanmaku(1, 0, 1000, {MakeItem(99, 0)}, 10.0);
  const auto lateP = lateTimeline.activeDanmaku(area, std::nullopt, 10.0, measure);
  Check(lateP.empty() && lateTimeline.droppedCount() == 1,
        "late item beyond 500ms dropped");

  // resetTimeline clears queues and bumps timelineGeneration.
  lateTimeline.reset("seek", 3000000, 5, 10.5);
  Check(lateTimeline.timelineGeneration() == 5 &&
            lateTimeline.debugSnapshot(10.5).pendingCount == 0,
        "reset clears queue and sets generation");

  lateTimeline.beginMedia();
  Check(lateTimeline.timelineGeneration() == 0 &&
            !lateTimeline.clock().has_value(),
        "beginMedia resets clock and generation");
}

void TestOpacityZeroAdvancesWithoutDrawStats() {
  OverlayTimeline timeline;
  timeline.setClock(0, 1.0, true, false, 0.0);
  const Rect area{0, 0, 800, 320};
  const auto measure = FixedMeasure(100, 24);
  timeline.appendDanmaku(1, 0, 100, {MakeItem(1, 0)}, 0.0);
  const auto painted = timeline.activeDanmaku(area, std::nullopt, 0.0, measure);
  Check(painted.size() == 1 && timeline.debugSnapshot(0.0).drawCount == 1,
        "activeDanmaku records drawCount");

  timeline.advanceDanmakuFrame(area, 0.1, measure);
  const auto snap = timeline.debugSnapshot(0.1);
  Check(snap.drawCount == 1 && snap.activeCount == 1, "advance does not bump drawCount");
  CheckNear(snap.placements[0].x,
            800 - (800.0 + 101.5) * 0.1 / 10.0, 0.01, "advance moves item while hidden");
}
}  // namespace

int main() {
  TestGeometry();
  TestClockAnchor();
  TestDanmakuQueueAndBusy();
  TestPlacementsAndLanes();
  TestOpacityZeroAdvancesWithoutDrawStats();
  if (g_failures != 0) {
    std::fprintf(stderr, "OverlayTimeline tests: %d failure(s)\n", g_failures);
    return 1;
  }
  std::printf("OverlayTimeline tests: all passed\n");
  return 0;
}
