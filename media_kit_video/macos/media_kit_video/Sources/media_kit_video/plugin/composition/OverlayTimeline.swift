import CoreGraphics
import Foundation
import QuartzCore

/// One danmaku item received from Dart (media microseconds).
struct DanmakuItem: Equatable {
  let id: Int
  let startUs: Int64
  let text: String
  let argb: UInt32
  let kind: DanmakuKind

  enum DanmakuKind: String {
    case scroll
    case top
    case bottom
  }
}

/// A placed danmaku entry for the current frame.
struct DanmakuPlacement {
  let item: DanmakuItem
  let lane: Int
  let x: CGFloat
  let y: CGFloat
  let width: CGFloat
  let height: CGFloat
}

/// Subtitle snapshot received from Dart.
struct SubtitleSnapshot: Equatable {
  var owner: String = "nativeText"
  var trackId: Int = 0
  var revision: Int = 0
  var lines: [String] = []
  var fontFamily: String = "PingFang SC"
  var fontSize: Double = 24
  var lineHeight: Double = 1.35
  var bottomInset: Double = 40
  var horizontalInset: Double = 24
  var textColorArgb: UInt32 = 0xFFFFFFFF
  var visible: Bool = true
}

/// Overlay presentation options.
struct OverlayOptions: Equatable {
  var area: Double = 1.0
  var opacity: Double = 1.0
  var fontFamily: String = "PingFang SC"
  var fontSize: Double = 20
  var durationUs: Int64 = 10_000_000
  var staticDurationUs: Int64 = 5_000_000
}

/// Playback clock anchor.
struct ClockAnchor: Equatable {
  let positionUs: Int64
  let rate: Double
  let playing: Bool
  let buffering: Bool
  /// Monotonic host time (seconds) when the anchor was received.
  let hostTime: CFTimeInterval

  static func now() -> CFTimeInterval { CACurrentMediaTime() }

  /// Position at `hostTime`, clamped to be non-negative.
  func position(at hostTime: CFTimeInterval) -> Int64 {
    guard playing, !buffering else { return positionUs }
    let elapsed = max(0, hostTime - self.hostTime)
    return positionUs + Int64(elapsed * rate * 1_000_000.0)
  }
}

/// Pure layout math shared with Dart `computeCompositionGeometry`.
struct CompositionGeometry: Equatable {
  let contentRect: CGRect
  let visibleRect: CGRect
  let revision: Int

  static let zero = CompositionGeometry(
    contentRect: .zero,
    visibleRect: .zero,
    revision: 0
  )

  static func compute(
    viewportWidth: Double,
    viewportHeight: Double,
    aspectRatio: Double,
    fit: String,
    revision: Int,
    safeTop: Double = 0,
    safeRight: Double = 0,
    safeBottom: Double = 0,
    safeLeft: Double = 0
  ) -> CompositionGeometry {
    let sw = viewportWidth - safeLeft - safeRight
    let sh = viewportHeight - safeTop - safeBottom
    guard sw.isFinite, sh.isFinite, sw > 0, sh > 0,
          aspectRatio.isFinite, aspectRatio > 0
    else {
      return CompositionGeometry(contentRect: .zero, visibleRect: .zero, revision: revision)
    }
    let contentWidth: Double
    let contentHeight: Double
    switch fit {
    case "cover":
      if viewportWidth / viewportHeight > aspectRatio {
        contentWidth = viewportWidth
      } else {
        contentWidth = viewportHeight * aspectRatio
      }
      contentHeight = contentWidth / aspectRatio
    case "fill":
      contentWidth = viewportWidth
      contentHeight = viewportHeight
    default:
      if viewportWidth / viewportHeight > aspectRatio {
        contentWidth = viewportHeight * aspectRatio
      } else {
        contentWidth = viewportWidth
      }
      contentHeight = contentWidth / aspectRatio
    }
    let content = CGRect(
      x: safeLeft + (sw - contentWidth) / 2,
      y: safeTop + (sh - contentHeight) / 2,
      width: contentWidth,
      height: contentHeight
    )
    let visible = content.intersection(
      CGRect(x: safeLeft, y: safeTop, width: sw, height: sh)
    )
    return CompositionGeometry(contentRect: content, visibleRect: visible, revision: revision)
  }
}

/// Clock, danmaku queue and subtitle state for the native overlay.
///
/// Times are media microseconds. `position(at:)` is anchored on reception and
/// re-anchored when a new clock arrives; explicit resets bump the generation.
final class OverlayTimeline {
  private(set) var clock: ClockAnchor?
  private(set) var timelineGeneration: Int = 0
  private(set) var subtitle = SubtitleSnapshot()
  private(set) var options = OverlayOptions()

  /// Pending danmaku sorted by start time.
  private var pending: [DanmakuItem] = []
  private let pendingCapacity = 1024
  private let maxVisible = 150
  private(set) var acceptedThroughUs: Int64 = -1
  private(set) var droppedCount: Int = 0
  private var seenIds: Set<Int> = []

  static let maxBatchItems = 128

  /// Sets or re-anchors the clock. Small drift is smoothed; larger drift
  /// re-anchors immediately (threshold 150 ms).
  func setClock(positionUs: Int64, rate: Double, playing: Bool, buffering: Bool) {
    let now = ClockAnchor.now()
    let newAnchor = ClockAnchor(
      positionUs: positionUs,
      rate: rate,
      playing: playing,
      buffering: buffering,
      hostTime: now
    )
    if let existing = clock, existing.playing, !existing.buffering, playing, !buffering,
       existing.rate == rate, let _ = Optional(existing.position(at: now)) {
      let predicted = existing.position(at: now)
      let drift = abs(predicted - positionUs)
      if drift < 150_000 {
        return
      }
    }
    clock = newAnchor
  }

  /// Current media position at `hostTime`.
  func position(at hostTime: CFTimeInterval = ClockAnchor.now()) -> Int64 {
    guard let clock = clock else { return 0 }
    return clock.position(at: hostTime)
  }

  /// Resets the timeline after a seek or track switch.
  func reset(reason: String, targetUs: Int64, timelineGen: Int) {
    _ = reason
    timelineGeneration = timelineGen
    pending.removeAll()
    seenIds.removeAll()
    acceptedThroughUs = targetUs
    if let previous = clock {
      clock = ClockAnchor(
        positionUs: targetUs,
        rate: previous.rate,
        playing: previous.playing,
        buffering: previous.buffering,
        hostTime: ClockAnchor.now()
      )
    } else {
      clock = ClockAnchor(
        positionUs: targetUs,
        rate: 1,
        playing: true,
        buffering: false,
        hostTime: ClockAnchor.now()
      )
    }
  }

  /// Clears danmaku and subtitle state for a new media generation.
  func beginMedia() {
    timelineGeneration = 0
    pending.removeAll()
    seenIds.removeAll()
    acceptedThroughUs = -1
    subtitle = SubtitleSnapshot()
    clock = nil
  }

  /// Appends one danmaku batch. Returns the accepted watermark or nil when
  /// busy (queue at capacity).
  func appendDanmaku(batchId: Int64, fromUs: Int64, toUs: Int64, items: [DanmakuItem]) -> Int64? {
    _ = batchId
    guard items.count <= OverlayTimeline.maxBatchItems else { return nil }
    if pending.count + items.count > pendingCapacity {
      // Drop expired entries first.
      pruneExpired()
      if pending.count + items.count > pendingCapacity {
        // Drop the oldest pending entries rather than blocking video.
        let overflow = pending.count + items.count - pendingCapacity
        if overflow > 0 {
          pending.removeFirst(min(overflow, pending.count))
          droppedCount += overflow
        }
      }
    }
    for item in items {
      if seenIds.contains(item.id) { continue }
      seenIds.insert(item.id)
      pending.append(item)
    }
    pending.sort {
      if $0.startUs != $1.startUs { return $0.startUs < $1.startUs }
      return $0.id < $1.id
    }
    acceptedThroughUs = max(acceptedThroughUs, toUs)
    return acceptedThroughUs
  }

  private func pruneExpired() {
    let now = position()
    pending.removeAll { $0.startUs + maxOptionDuration() < now }
  }

  private func maxOptionDuration() -> Int64 {
    max(options.durationUs, options.staticDurationUs)
  }

  func setSubtitle(_ snapshot: SubtitleSnapshot) {
    subtitle = snapshot
  }

  func setOptions(_ options: OverlayOptions) {
    self.options = options
  }

  /// Whether any danmaku item can currently be on screen. Used to drive the
  /// overlay display timer independently of subtitle presence.
  func hasVisibleDanmaku(at hostTime: CFTimeInterval = ClockAnchor.now()) -> Bool {
    guard options.opacity > 0 else { return false }
    guard let clock = clock else { return false }
    let positionUs = clock.position(at: hostTime)
    let maxDuration = max(options.durationUs, options.staticDurationUs)
    for item in pending {
      if item.startUs > positionUs { break }
      let endUs = item.startUs + maxDuration
      if endUs >= positionUs { return true }
    }
    return false
  }

  /// Computes active placements for the given visible rect and item width
  /// measurement. `measure` returns the rendered text width (logical points).
  ///
  /// Lane assignment is recomputed deterministically from the active item set
  /// on every call, in start-time order, so an item keeps the same lane for
  /// its whole lifetime and simultaneous items are spread across lanes.
  func activeDanmaku(
    visibleRect: CGRect,
    positionUs: Int64,
    measure: (DanmakuItem, CGFloat) -> CGFloat
  ) -> [DanmakuPlacement] {
    let width = visibleRect.width
    let height = visibleRect.height
    guard width > 0, height > 0 else { return [] }

    let fontSize = CGFloat(options.fontSize)
    let lineHeight = fontSize * 1.6
    guard lineHeight > 0 else { return [] }
    let area = CGFloat(max(0, min(1, options.area)))
    var laneCount = Int(floor(height * area / lineHeight))
    // Keep one track clear at the bottom when the danmaku area covers the
    // full height so subtitles stay readable (matches canvas_danmaku
    // `safeArea`).
    if area >= 1.0 - 0.0001 {
      laneCount -= 1
    }
    guard laneCount > 0 else { return [] }

    let playDuration = Double(max(options.durationUs, 1))
    let staticDuration = Double(max(options.staticDurationUs, 1))

    // Drop pending entries that can no longer be shown.
    let horizon = positionUs - Int64(max(playDuration, staticDuration)) - 1_000_000
    pending.removeAll { $0.startUs < horizon }

    var scrollLanes = [[ScrollLaneEntry]](repeating: [], count: laneCount)
    var topOccupiedUntil = [Int64](repeating: Int64.min, count: laneCount)
    var bottomOccupiedUntil = [Int64](repeating: Int64.min, count: laneCount)
    var placements: [DanmakuPlacement] = []

    for item in pending where item.startUs <= positionUs {
      guard placements.count < maxVisible else { break }
      let durationUs: Double
      let elapsedUs: Double
      switch item.kind {
      case .scroll:
        durationUs = playDuration
        elapsedUs = Double(positionUs - item.startUs)
      case .top, .bottom:
        durationUs = staticDuration
        elapsedUs = Double(positionUs - item.startUs)
      }
      guard elapsedUs >= 0, elapsedUs < durationUs else { continue }
      let textWidth = measure(item, fontSize)
      switch item.kind {
      case .scroll:
        let progress = elapsedUs / durationUs
        let x = width - (width + textWidth) * CGFloat(progress)
        guard let lane = assignScrollLane(
          lanes: &scrollLanes,
          startUs: item.startUs,
          durationUs: durationUs,
          width: textWidth,
          viewWidth: width
        ) else { continue }
        placements.append(
          DanmakuPlacement(
            item: item,
            lane: lane,
            x: x,
            y: visibleRect.minY + CGFloat(lane) * lineHeight,
            width: textWidth,
            height: lineHeight
          )
        )
      case .top, .bottom:
        let lane: Int?
        if item.kind == .top {
          lane = allocateStaticLane(
            &topOccupiedUntil,
            startUs: item.startUs,
            durationUs: staticDuration
          )
        } else {
          lane = allocateStaticLaneReversed(
            &bottomOccupiedUntil,
            startUs: item.startUs,
            durationUs: staticDuration
          )
        }
        guard let lane = lane else { continue }
        placements.append(
          DanmakuPlacement(
            item: item,
            lane: lane,
            x: visibleRect.minX + (width - textWidth) / 2,
            y: visibleRect.minY + CGFloat(lane) * lineHeight,
            width: textWidth,
            height: lineHeight
          )
        )
      }
    }
    return placements
  }

  private struct ScrollLaneEntry {
    let startUs: Int64
    let width: CGFloat
    let durationUs: Double
  }

  private func assignScrollLane(
    lanes: inout [[ScrollLaneEntry]],
    startUs: Int64,
    durationUs: Double,
    width: CGFloat,
    viewWidth: CGFloat
  ) -> Int? {
    for lane in 0 ..< lanes.count {
      let free = lanes[lane].allSatisfy { existing in
        scrollCanPlace(
          existing: existing,
          newStartUs: startUs,
          newWidth: width,
          viewWidth: viewWidth
        )
      }
      if free {
        lanes[lane].append(
          ScrollLaneEntry(startUs: startUs, width: width, durationUs: durationUs)
        )
        return lane
      }
    }
    return nil
  }

  /// Collision rule matching the Flutter overlay: the previous item's tail
  /// must already be on screen when the new item starts, and a faster (wider)
  /// new item must not catch up before the previous item exits.
  private func scrollCanPlace(
    existing: ScrollLaneEntry,
    newStartUs: Int64,
    newWidth: CGFloat,
    viewWidth: CGFloat
  ) -> Bool {
    let elapsedUs = Double(newStartUs - existing.startUs)
    if elapsedUs < 0 { return true }
    let progress = min(1.0, max(0.0, elapsedUs / existing.durationUs))
    let existingX = viewWidth - (viewWidth + existing.width) * CGFloat(progress)
    let existingEnd = existingX + existing.width
    if viewWidth - existingEnd < 0 { return false }
    if existing.width < newWidth {
      let remaining = 1.0 - progress
      let allowed = Double(viewWidth / (viewWidth + newWidth))
      if remaining > allowed { return false }
    }
    return true
  }

  private func allocateStaticLane(
    _ occupiedUntil: inout [Int64],
    startUs: Int64,
    durationUs: Double
  ) -> Int? {
    let endUs = startUs + Int64(durationUs)
    for lane in 0 ..< occupiedUntil.count where occupiedUntil[lane] <= startUs {
      occupiedUntil[lane] = endUs
      return lane
    }
    return nil
  }

  private func allocateStaticLaneReversed(
    _ occupiedUntil: inout [Int64],
    startUs: Int64,
    durationUs: Double
  ) -> Int? {
    let endUs = startUs + Int64(durationUs)
    for lane in stride(from: occupiedUntil.count - 1, through: 0, by: -1)
    where occupiedUntil[lane] <= startUs {
      occupiedUntil[lane] = endUs
      return lane
    }
    return nil
  }
}
