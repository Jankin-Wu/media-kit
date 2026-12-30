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

/// A placed danmaku entry for the current frame. `x` and `y` are the item
/// box's top-left corner in the rect's top-left coordinate space.
struct DanmakuPlacement {
  let item: DanmakuItem
  let lane: Int
  let x: CGFloat
  let y: CGFloat
  let width: CGFloat
  let height: CGFloat
  let fontSize: CGFloat
  let family: String
  let glyphHeight: CGFloat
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

/// Overlay presentation options. `durationUs` and `staticDurationUs` are
/// wall-clock durations (microseconds) of effective playback time (frozen
/// while paused or buffering), matching canvas_danmaku's Ticker clock.
struct OverlayOptions: Equatable {
  var area: Double = 1.0
  var opacity: Double = 1.0
  var fontFamily: String = "PingFang SC"
  var fontSize: Double = 20
  var durationUs: Int64 = 10_000_000
  var staticDurationUs: Int64 = 5_000_000
  /// Danmaku master switch. Unlike `opacity = 0` (which keeps advancing the
  /// simulation invisibly), `visible = false` clears and stops scheduling.
  var visible: Bool = true
}

/// Playback clock anchor. Holds both the media clock (for item entry timing)
/// and an effective wall-clock axis (for post-entry motion and lifetimes) that
/// advances at 1x wall speed while `playing && !buffering` and freezes otherwise.
struct ClockAnchor: Equatable {
  let positionUs: Int64
  let rate: Double
  let playing: Bool
  let buffering: Bool
  /// Monotonic host time (seconds) when the anchor was received.
  let hostTime: CFTimeInterval
  /// Accumulated effective wall-clock time (microseconds) at the anchor.
  let wallUs: Int64

  static func now() -> CFTimeInterval { CACurrentMediaTime() }

  /// Media position at `hostTime`, clamped to be non-negative.
  func position(at hostTime: CFTimeInterval) -> Int64 {
    guard playing, !buffering else { return positionUs }
    let elapsed = max(0, hostTime - self.hostTime)
    return positionUs + Int64(elapsed * rate * 1_000_000.0)
  }

  /// Effective wall-clock time (microseconds) at `hostTime`.
  func wallPosition(at hostTime: CFTimeInterval) -> Int64 {
    guard playing, !buffering else { return wallUs }
    let elapsed = max(0, hostTime - self.hostTime)
    return wallUs + Int64(elapsed * 1_000_000.0)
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

/// Read-only diagnostic snapshot of the native danmaku simulation and timings.
struct OverlayDanmakuDebugSnapshot {
  let positionUs: Int64
  let wallUs: Int64
  let activeCount: Int
  let pendingCount: Int
  let droppedCount: Int
  let visible: Bool
  let lastFrameCostMs: Double
  let averageFrameCostMs: Double
  let maxFrameCostMs: Double
  let lastAdvanceDeltaMs: Double
  let drawCount: UInt64
  let areaWidth: Double
  let areaHeight: Double
  let placements: [DanmakuPlacement]
}

/// Clock, danmaku queue and subtitle state for the native overlay.
///
/// Lifecycle model aligned with `canvas_danmaku`:
/// - `pending` holds only not-yet-entered items. At the first frame where
///   `startUs <= positionUs` (and the item is within `maxEntryLateUs` late), an
///   `ActiveDanmaku` is created with a fixed `yPosition` chosen from the lane
///   occupancy at that moment, right-edge `x`, and measured size.
/// - Once active, an item's `yPosition` never changes when `area`, `laneCount`
///   or settings change. Scroll `x` is advanced by incremental wall-clock
///   integration (`dx = (viewWidth + item.width) / duration * dtWall`), so
///   changing speed/duration only changes future speed without position jumps.
/// - `fontSize` / `fontFamily` changes re-measure width and rebuild bitmaps in
///   the host while keeping scroll `x` and `yPosition` (matching canvas).
/// - Static danmaku lifetime uses the current global `options.staticDurationUs`
///   against accumulated effective wall time (100% canvas semantics).
/// - `opacity` applies immediately without pausing the simulation; `visible`
///   false clears all queues and stops scheduling.
///
/// All mutable state is guarded by `lock` because `OutputSession` mutates it on
/// its session queue while `OverlayHost.draw` reads it on the main thread.
final class OverlayTimeline {
  private let lock = NSRecursiveLock()

  private var _clock: ClockAnchor?
  private var _timelineGeneration: Int = 0
  private var _subtitle = SubtitleSnapshot()
  private var _options = OverlayOptions()

  /// Unentered items sorted by (startUs, id).
  private var pending: [DanmakuItem] = []
  private let pendingCapacity = 1024
  private let maxVisible = 300
  private var _acceptedThroughUs: Int64 = -1
  private var _droppedCount: Int = 0
  private var seenIds: Set<Int> = []
  private var seenIdQueue: [Int] = []
  private var seenQueueHead: Int = 0

  private struct ActiveDanmaku {
    let item: DanmakuItem
    /// Top offset for top/scroll, bottom offset parameter for bottom (canvas
    /// `yPosition` semantics). Never changes after entry.
    let yPosition: CGFloat
    /// Lane spacing (line height) at entry, for cross-font-size lane matching.
    let laneSpacing: CGFloat
    var x: CGFloat
    var width: CGFloat
    var height: CGFloat
    var glyphHeight: CGFloat
    var fontSize: CGFloat
    var family: String
    /// Accumulated effective wall time (microseconds) since first frame.
    var elapsedWallUs: Int64 = 0
  }

  private var active: [ActiveDanmaku] = []
  private var lastAdvanceWallUs: Int64?
  private var lastReferenceHostTime: CFTimeInterval?
  private var lastFrameHostTime: CFTimeInterval?
  private var lastAdvanceDeltaMs: Double = 0
  private var lastFrameCostMs: Double = 0
  private var averageFrameCostMs: Double = 0
  private var maxFrameCostMs: Double = 0
  private var drawCount: UInt64 = 0
  private var lastPlacements: [DanmakuPlacement] = []
  private var lastAreaWidth: Double = 0
  private var lastAreaHeight: Double = 0

  static let maxBatchItems = 128
  /// Maximum lateness at entry: items started more than 500 ms ago are dropped
  /// instead of popping up mid-screen. Matches Flutter `_dispatchLookBehindMs`.
  static let maxEntryLateUs: Int64 = 500_000
  /// Stroke width in points, matching `canvas_danmaku`'s default.
  static let strokeWidth: CGFloat = 1.5
  /// Track line-height multiplier (`DanmakuOption.lineHeight` default 1.6).
  static let lineHeightMultiplier: CGFloat = 1.6

  var clock: ClockAnchor? {
    lock.lock()
    defer { lock.unlock() }
    return _clock
  }

  var timelineGeneration: Int {
    lock.lock()
    defer { lock.unlock() }
    return _timelineGeneration
  }

  var subtitle: SubtitleSnapshot {
    lock.lock()
    defer { lock.unlock() }
    return _subtitle
  }

  var options: OverlayOptions {
    lock.lock()
    defer { lock.unlock() }
    return _options
  }

  var acceptedThroughUs: Int64 {
    lock.lock()
    defer { lock.unlock() }
    return _acceptedThroughUs
  }

  var droppedCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return _droppedCount
  }

  /// Sets or re-anchors the clock. Small drift is smoothed; larger drift
  /// re-anchors immediately (threshold 150 ms). The effective wall clock
  /// (`wallUs`) is inherited from the previous anchor so in-flight animation
  /// never jumps or resets when playback rate or position updates arrive.
  func setClock(positionUs: Int64, rate: Double, playing: Bool, buffering: Bool) {
    lock.lock()
    defer { lock.unlock() }
    let now = ClockAnchor.now()
    setClockInternal(
      positionUs: positionUs,
      rate: rate,
      playing: playing,
      buffering: buffering,
      at: now
    )
  }

  /// Deterministic clock entry point used by pure logic tests.
  func setClock(
    positionUs: Int64,
    rate: Double,
    playing: Bool,
    buffering: Bool,
    at hostTime: CFTimeInterval
  ) {
    lock.lock()
    defer { lock.unlock() }
    setClockInternal(
      positionUs: positionUs,
      rate: rate,
      playing: playing,
      buffering: buffering,
      at: hostTime
    )
  }

  private func setClockInternal(
    positionUs: Int64,
    rate: Double,
    playing: Bool,
    buffering: Bool,
    at now: CFTimeInterval
  ) {
    let inheritedWallUs = _clock.map { $0.wallPosition(at: now) } ?? 0
    var effectivePositionUs = max(0, positionUs)
    if let existing = _clock {
      if existing.playing, !existing.buffering, playing, !buffering,
         existing.rate == rate {
        let predicted = existing.position(at: now)
        let drift = abs(predicted - effectivePositionUs)
        if drift < 150_000 {
          return
        }
      } else if existing.playing, !playing {
        // Transitioning to pause: avoid pulling the playhead back by up to one
        // stale Dart position tick (typically 50–250 ms).
        let predicted = existing.position(at: now)
        if predicted > effectivePositionUs, predicted - effectivePositionUs < 300_000 {
          effectivePositionUs = predicted
        }
      }
    }
    let anchor = ClockAnchor(
      positionUs: effectivePositionUs,
      rate: rate,
      playing: playing,
      buffering: buffering,
      hostTime: now,
      wallUs: inheritedWallUs
    )
    _clock = anchor
    lastAdvanceWallUs = anchor.wallPosition(at: now)
    lastReferenceHostTime = now
  }

  /// Current media position at `hostTime`.
  func position(at hostTime: CFTimeInterval = ClockAnchor.now()) -> Int64 {
    lock.lock()
    defer { lock.unlock() }
    guard let clock = _clock else { return 0 }
    return clock.position(at: hostTime)
  }

  /// Resets the timeline after a seek or track switch.
  func reset(
    reason: String,
    targetUs: Int64,
    timelineGen: Int,
    at hostTime: CFTimeInterval? = nil
  ) {
    lock.lock()
    defer { lock.unlock() }
    _ = reason
    _timelineGeneration = timelineGen
    pending.removeAll()
    active.removeAll()
    lastPlacements = []
    seenIds.removeAll()
    seenIdQueue.removeAll()
    seenQueueHead = 0
    _acceptedThroughUs = max(0, targetUs)
    let now = hostTime ?? lastReferenceHostTime ?? ClockAnchor.now()
    let inheritedWallUs = _clock.map { $0.wallPosition(at: now) } ?? 0
    if let previous = _clock {
      _clock = ClockAnchor(
        positionUs: max(0, targetUs),
        rate: previous.rate,
        playing: previous.playing,
        buffering: previous.buffering,
        hostTime: now,
        wallUs: inheritedWallUs
      )
    } else {
      _clock = ClockAnchor(
        positionUs: max(0, targetUs),
        rate: 1,
        playing: true,
        buffering: false,
        hostTime: now,
        wallUs: inheritedWallUs
      )
    }
    lastAdvanceWallUs = _clock?.wallPosition(at: now)
    lastReferenceHostTime = now
  }

  /// Clears danmaku and subtitle state for a new media generation.
  func beginMedia() {
    lock.lock()
    defer { lock.unlock() }
    _timelineGeneration = 0
    pending.removeAll()
    active.removeAll()
    lastPlacements = []
    seenIds.removeAll()
    seenIdQueue.removeAll()
    seenQueueHead = 0
    lastAdvanceWallUs = nil
    _acceptedThroughUs = -1
    _subtitle = SubtitleSnapshot()
    _clock = nil
  }

  /// Appends one danmaku batch. Returns the accepted watermark, or nil when
  /// busy (queue over capacity after dropping only overdue unenterable items).
  /// On `nil` (busy) nothing from this batch is marked seen, so the sender can
  /// safely retry the same items later. When `visible == false` the batch is
  /// acknowledged without being queued so nothing pops up on re-enable.
  func appendDanmaku(batchId: Int64, fromUs: Int64, toUs: Int64, items: [DanmakuItem]) -> Int64? {
    lock.lock()
    defer { lock.unlock() }
    _ = batchId
    guard items.count <= OverlayTimeline.maxBatchItems else { return nil }
    guard _options.visible else {
      _acceptedThroughUs = max(_acceptedThroughUs, toUs)
      return _acceptedThroughUs
    }
    let now = lastReferenceHostTime ?? ClockAnchor.now()
    let pos = _clock?.position(at: now) ?? 0
    // Prune only items that can never enter within the late-entry tolerance.
    pending.removeAll { $0.startUs + Self.maxEntryLateUs < pos }
    var newItems: [DanmakuItem] = []
    var batchSeen: Set<Int> = []
    for item in items {
      if seenIds.contains(item.id) || batchSeen.contains(item.id) { continue }
      batchSeen.insert(item.id)
      newItems.append(item)
    }
    guard pending.count + newItems.count <= pendingCapacity else {
      return nil
    }
    for item in newItems {
      seenIds.insert(item.id)
      seenIdQueue.append(item.id)
      pending.append(item)
    }
    if !newItems.isEmpty {
      pending.sort {
        if $0.startUs != $1.startUs { return $0.startUs < $1.startUs }
        return $0.id < $1.id
      }
    }
    pruneSeenIdsIfNeeded()
    _acceptedThroughUs = max(_acceptedThroughUs, toUs)
    return _acceptedThroughUs
  }

  private func pruneSeenIdsIfNeeded() {
    guard seenIds.count > 20_000, seenQueueHead < seenIdQueue.count else { return }
    let targetRemove = seenIds.count - 16_000
    var removed = 0
    while seenQueueHead < seenIdQueue.count, removed < targetRemove {
      let id = seenIdQueue[seenQueueHead]
      seenQueueHead += 1
      if seenIds.remove(id) != nil { removed += 1 }
    }
    if seenQueueHead > 8_192 {
      seenIdQueue.removeFirst(seenQueueHead)
      seenQueueHead = 0
    }
  }

  func setSubtitle(_ snapshot: SubtitleSnapshot) {
    lock.lock()
    defer { lock.unlock() }
    _subtitle = snapshot
  }

  func setOptions(_ options: OverlayOptions) {
    lock.lock()
    defer { lock.unlock() }
    let wasVisible = _options.visible
    _options = options
    if wasVisible && !options.visible {
      clearDanmakuQueue()
    } else if !options.visible && (!pending.isEmpty || !active.isEmpty) {
      clearDanmakuQueue()
    }
  }

  private func clearDanmakuQueue() {
    pending.removeAll()
    active.removeAll()
    lastPlacements = []
    seenIds.removeAll()
    seenIdQueue.removeAll()
    seenQueueHead = 0
    if let clock = _clock {
      lastAdvanceWallUs = clock.wallPosition(at: lastReferenceHostTime ?? ClockAnchor.now())
    }
  }

  /// Whether the display-link/timer overlay animation should run for danmaku.
  ///
  /// Runs while visible and playing with active or upcoming unexpired items,
  /// including `opacity == 0` (transparent danmaku still advances its
  /// lifecycle so restoring opacity never teleports items).
  func shouldAnimateDanmaku(at hostTime: CFTimeInterval = ClockAnchor.now()) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard _options.visible, let clock = _clock else { return false }
    guard clock.playing, !clock.buffering else { return false }
    if !active.isEmpty { return true }
    let pos = clock.position(at: hostTime)
    for item in pending {
      if item.startUs + Self.maxEntryLateUs >= pos { return true }
    }
    return false
  }

  /// Advances the active simulation by the effective wall-clock delta since the
  /// previous call and computes placements.
  ///
  /// `measure` receives `(text, family, fontSize)` and returns the glyph text
  /// size (width without stroke, natural line box height), from which box
  /// width/height add `strokeWidth` exactly like canvas_danmaku.
  func activeDanmaku(
    visibleRect: CGRect,
    positionUs: Int64? = nil,
    at hostTime: CFTimeInterval = ClockAnchor.now(),
    measure: (_ text: String, _ family: String, _ fontSize: CGFloat) -> CGSize
  ) -> [DanmakuPlacement] {
    let frameStart = CFAbsoluteTimeGetCurrent()
    lock.lock()
    let placements = computeActivePlacementsLocked(
      visibleRect: visibleRect,
      positionUs: positionUs,
      hostTime: hostTime,
      measure: measure
    )
    let costMs = (CFAbsoluteTimeGetCurrent() - frameStart) * 1000.0
    recordFrameStatsLocked(costMs: costMs, hostTime: hostTime)
    lastPlacements = placements
    lock.unlock()
    return placements
  }

  /// Steps the danmaku simulation and refreshes `lastPlacements` without
  /// counting a painted overlay frame. `OverlayHost` calls this on every
  /// display-link tick so the simulation advances at effective wall-clock
  /// rate even while `opacity == 0` skips painting.
  func advanceDanmakuFrame(
    visibleRect: CGRect,
    at hostTime: CFTimeInterval = ClockAnchor.now(),
    measure: (_ text: String, _ family: String, _ fontSize: CGFloat) -> CGSize
  ) {
    lock.lock()
    defer { lock.unlock() }
    lastPlacements = computeActivePlacementsLocked(
      visibleRect: visibleRect,
      positionUs: nil,
      hostTime: hostTime,
      measure: measure
    )
  }

  private func recordFrameStatsLocked(costMs: Double, hostTime: CFTimeInterval) {
    lastFrameCostMs = costMs
    averageFrameCostMs = averageFrameCostMs == 0 ? costMs : averageFrameCostMs * 0.9 + costMs * 0.1
    maxFrameCostMs = max(maxFrameCostMs, costMs)
    if let last = lastFrameHostTime {
      lastAdvanceDeltaMs = max(0, (hostTime - last) * 1000.0)
    }
    lastFrameHostTime = hostTime
    drawCount &+= 1
  }

  private func computeActivePlacementsLocked(
    visibleRect: CGRect,
    positionUs: Int64?,
    hostTime: CFTimeInterval,
    measure: (_ text: String, _ family: String, _ fontSize: CGFloat) -> CGSize
  ) -> [DanmakuPlacement] {
    lastReferenceHostTime = hostTime
    let viewWidth = visibleRect.width
    let viewHeight = visibleRect.height
    lastAreaWidth = Double(viewWidth)
    lastAreaHeight = Double(viewHeight)
    let wallUs = _clock?.wallPosition(at: hostTime) ?? Int64(hostTime * 1_000_000.0)

    guard _options.visible, viewWidth > 0, viewHeight > 0 else {
      if !_options.visible, !active.isEmpty || !pending.isEmpty {
        clearDanmakuQueue()
      }
      lastAdvanceWallUs = wallUs
      return []
    }

    let canAdvanceAndSpawn: Bool = {
      guard let clock = _clock else { return false }
      return clock.playing && !clock.buffering
    }()
    let dtWallUs: Int64
    if canAdvanceAndSpawn, let lastWall = lastAdvanceWallUs {
      dtWallUs = min(max(0, wallUs - lastWall), 250_000)
    } else {
      dtWallUs = 0
    }
    lastAdvanceWallUs = wallUs
    let dtWallSeconds = Double(dtWallUs) / 1_000_000.0

    let currentFontSize = CGFloat(max(1, options.fontSize))
    let currentFamily = options.fontFamily
    let lineSpacing = currentFontSize * Self.lineHeightMultiplier
    let positionUsValue = positionUs ?? _clock?.position(at: hostTime) ?? 0
    let durationWallSeconds = Double(max(_options.durationUs, 1)) / 1_000_000.0
    let staticDurationUs = max(_options.staticDurationUs, 1)

    // 1. Advance existing active items. Position x is integrated; width and
    // font follow the current options (like canvas `drawParagraphIfNeeded`),
    // and static lifetime checks the current global staticDurationUs.
    var index = 0
    while index < active.count {
      var entry = active[index]
      // Text width/height depend only on (text, fontSize, family), not on x or
      // time. Reuse the cached size while the font settings are unchanged so a
      // frame does not run N NSString/CoreText measurements for N active items.
      if entry.fontSize != currentFontSize || entry.family != currentFamily || entry.width <= 0 {
        let measured = measure(entry.item.text, currentFamily, currentFontSize)
        entry.width = measured.width + Self.strokeWidth
        entry.glyphHeight = measured.height
        entry.height = entry.glyphHeight + Self.strokeWidth
        entry.fontSize = currentFontSize
        entry.family = currentFamily
      }
      let boxWidth = entry.width

      var remove = false
      switch entry.item.kind {
      case .scroll:
        if canAdvanceAndSpawn {
          let distance = Double(viewWidth + boxWidth)
          entry.x -= CGFloat((distance / durationWallSeconds) * dtWallSeconds)
        }
        if entry.x < -boxWidth || entry.x > viewWidth {
          remove = true
        }
      case .top, .bottom:
        if canAdvanceAndSpawn {
          entry.elapsedWallUs += dtWallUs
        }
        // Global instantaneous lifetime, matching canvas_danmaku.
        if entry.elapsedWallUs >= staticDurationUs {
          remove = true
        } else {
          entry.x = viewWidth / 2 - boxWidth / 2
        }
      }

      if remove {
        active.remove(at: index)
      } else {
        active[index] = entry
        index += 1
      }
    }

    // 2. Consume due pending items only while playing (canvas does not add
    // new danmaku while paused).
    if canAdvanceAndSpawn {
      var consumedCount = 0
      while consumedCount < pending.count, pending[consumedCount].startUs <= positionUsValue {
        consumedCount += 1
      }
      if consumedCount > 0 {
        let dueItems = Array(pending.prefix(consumedCount))
        pending.removeFirst(consumedCount)
        let area = CGFloat(max(0, min(1, _options.area)))
        var laneCount = Int(floor(viewHeight * area / lineSpacing))
        if area >= 1.0 - 0.0001 {
          laneCount -= 1
        }

        for item in dueItems {
          let lateUs = positionUsValue - item.startUs
          guard lateUs <= Self.maxEntryLateUs else {
            _droppedCount += 1
            continue
          }
          guard active.count < maxVisible, laneCount > 0, lineSpacing > 0 else {
            _droppedCount += 1
            continue
          }
          let measured = measure(item.text, currentFamily, currentFontSize)
          let boxWidth = measured.width + Self.strokeWidth
          let glyphHeight = measured.height
          let boxHeight = glyphHeight + Self.strokeWidth

          guard let yPosition = allocateLaneYPosition(
            for: item.kind,
            laneCount: laneCount,
            lineSpacing: lineSpacing,
            newBoxWidth: boxWidth,
            viewWidth: viewWidth
          ) else {
            _droppedCount += 1
            continue
          }

          let startX: CGFloat
          switch item.kind {
          case .scroll:
            startX = visibleRect.maxX
          case .top, .bottom:
            startX = viewWidth / 2 - boxWidth / 2 + visibleRect.minX
          }
          active.append(
            ActiveDanmaku(
              item: item,
              yPosition: yPosition,
              laneSpacing: lineSpacing,
              x: startX,
              width: boxWidth,
              height: boxHeight,
              glyphHeight: glyphHeight,
              fontSize: currentFontSize,
              family: currentFamily,
              elapsedWallUs: 0
            )
          )
        }
      }
    }

    // 3. Build placements with screen top-left y.
    var placements: [DanmakuPlacement] = []
    placements.reserveCapacity(active.count)
    for entry in active {
      let y: CGFloat
      switch entry.item.kind {
      case .scroll, .top:
        y = visibleRect.minY + entry.yPosition
      case .bottom:
        y = visibleRect.maxY - entry.yPosition - entry.height
      }
      placements.append(
        DanmakuPlacement(
          item: entry.item,
          lane: Int((entry.yPosition / max(entry.laneSpacing, 1)).rounded()),
          x: entry.x,
          y: y,
          width: entry.width,
          height: entry.height,
          fontSize: entry.fontSize,
          family: entry.family,
          glyphHeight: entry.glyphHeight
        )
      )
    }
    return placements
  }

  private func allocateLaneYPosition(
    for kind: DanmakuItem.DanmakuKind,
    laneCount: Int,
    lineSpacing: CGFloat,
    newBoxWidth: CGFloat,
    viewWidth: CGFloat
  ) -> CGFloat? {
    for i in 0 ..< laneCount {
      let candidateY = CGFloat(i) * lineSpacing
      if kind == .bottom, candidateY <= lineSpacing {
        // canvas_danmaku safeArea: bottom skips yPosition <= lineSpacing so
        // subtitle space at the bottom is always kept clear.
        continue
      }
      let available: Bool
      switch kind {
      case .scroll:
        available = scrollCanAddToTrack(candidateY, lineSpacing: lineSpacing, newBoxWidth: newBoxWidth, viewWidth: viewWidth)
      case .top:
        available = staticCanAddToTrack(candidateY, kind: .top, lineSpacing: lineSpacing)
      case .bottom:
        available = staticCanAddToTrack(candidateY, kind: .bottom, lineSpacing: lineSpacing)
      }
      if available { return candidateY }
    }
    return nil
  }

  private func tracksOverlap(existing: ActiveDanmaku, candidateY: CGFloat, lineSpacing: CGFloat) -> Bool {
    abs(existing.yPosition - candidateY) < min(existing.laneSpacing, lineSpacing) * 0.85
  }

  private func staticCanAddToTrack(
    _ candidateY: CGFloat,
    kind: DanmakuItem.DanmakuKind,
    lineSpacing: CGFloat
  ) -> Bool {
    for entry in active {
      if entry.item.kind == kind, tracksOverlap(existing: entry, candidateY: candidateY, lineSpacing: lineSpacing) {
        return false
      }
    }
    return true
  }

  /// Collision rule matching canvas_danmaku `_scrollCanAddToTrack`, evaluated
  /// against live `ActiveDanmaku` positions rather than theoretical durations.
  private func scrollCanAddToTrack(
    _ candidateY: CGFloat,
    lineSpacing: CGFloat,
    newBoxWidth: CGFloat,
    viewWidth: CGFloat
  ) -> Bool {
    for entry in active where entry.item.kind == .scroll {
      guard tracksOverlap(existing: entry, candidateY: candidateY, lineSpacing: lineSpacing) else { continue }
      let existingEndPosition = entry.x + entry.width
      if viewWidth - existingEndPosition < 0 { return false }
      if entry.width < newBoxWidth {
        let remaining = 1.0 - Double((viewWidth - entry.x) / (entry.width + viewWidth))
        let allowed = Double(viewWidth / (viewWidth + newBoxWidth))
        if remaining > allowed { return false }
      }
    }
    return true
  }

  /// Resets timing statistics (keeps simulation state) for benchmarks.
  func resetPerfStats() {
    lock.lock()
    defer { lock.unlock() }
    lastFrameCostMs = 0
    averageFrameCostMs = 0
    maxFrameCostMs = 0
    drawCount = 0
  }

  /// Diagnostic snapshot including the most recent frame's placements.
  func debugSnapshot() -> OverlayDanmakuDebugSnapshot {
    lock.lock()
    defer { lock.unlock() }
    let now = ClockAnchor.now()
    let pos = _clock?.position(at: now) ?? 0
    let wall = _clock?.wallPosition(at: now) ?? 0
    return OverlayDanmakuDebugSnapshot(
      positionUs: pos,
      wallUs: wall,
      activeCount: active.count,
      pendingCount: pending.count,
      droppedCount: _droppedCount,
      visible: _options.visible,
      lastFrameCostMs: lastFrameCostMs,
      averageFrameCostMs: averageFrameCostMs,
      maxFrameCostMs: maxFrameCostMs,
      lastAdvanceDeltaMs: lastAdvanceDeltaMs,
      drawCount: drawCount,
      areaWidth: lastAreaWidth,
      areaHeight: lastAreaHeight,
      placements: lastPlacements
    )
  }
}
