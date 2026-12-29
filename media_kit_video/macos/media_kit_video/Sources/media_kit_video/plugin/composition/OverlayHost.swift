import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// Transparent, non-interactive view that draws the native subtitle and
/// danmaku layers above the video.
///
/// It never accepts pointer input (`hitTest` returns nil) so Flutter owns all
/// interaction. Text is drawn with Core Text/AppKit attributed strings on the
/// main thread; danmaku advances on the screen's display link (macOS 14+) or a
/// 60 Hz fallback timer (macOS 12–13) while active.
final class OverlayHost: NSView {
  /// Current geometry in logical points, relative to the viewport's top-left.
  var geometry: CompositionGeometry = .zero {
    didSet {
      if oldValue != geometry { needsDisplay = true }
    }
  }

  /// Clock/danmaku/subtitle state shared with `OutputSession`. Mutated via the
  /// session (thread-safe inside `OverlayTimeline`) and drawn on the main thread.
  var timeline: OverlayTimeline = OverlayTimeline() {
    didSet {
      if oldValue !== timeline { refresh() }
    }
  }

  private var displayTimer: Timer?
  private var displayLink: AnyObject?
  private var cachedMeasurements: [String: CGFloat] = [:]
  private var cachedFonts: [String: NSFont] = [:]
  private let cachedDanmakuImages = NSCache<NSString, DanmakuBitmapBox>()

  // Draw performance counters for diagnostics/benchmarks.
  private var perfDrawCount: UInt64 = 0
  private var perfTotalDrawMs: Double = 0
  private var perfMaxDrawMs: Double = 0
  private var perfWindowStartHostTime: CFTimeInterval?

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    cachedDanmakuImages.totalCostLimit = 64 * 1024 * 1024
    cachedDanmakuImages.countLimit = 1024
    wantsLayer = true
    layer?.backgroundColor = NSColor.clear.cgColor
    layer?.isOpaque = false
    // Overlay views must never steal events from Flutter's gesture detector.
    canDrawSubviewsIntoLayer = false
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    if #available(macOS 14.0, *), displayLink != nil {
      stopTimer()
      updateTimer()
    }
    needsDisplay = true
  }

  override var isOpaque: Bool { false }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      stopTimer()
    } else {
      updateTimer()
    }
  }

  deinit {
    displayTimer?.invalidate()
    if #available(macOS 14.0, *) {
      (displayLink as? CADisplayLink)?.invalidate()
    }
  }

  /// Schedules a display around the next frame while there is animated content.
  func refresh() {
    updateTimer()
    // While danmaku animation is running on the display link, redraw on the
    // next vsync instead of also forcing an immediate draw on every batch/clock
    // push from Dart (which previously pushed draw rate well above refresh rate).
    let shouldAnimate = timeline.shouldAnimateDanmaku()
    let linkActive = if #available(macOS 14.0, *) {
      displayLink != nil
    } else {
      displayTimer != nil
    }
    if !(shouldAnimate && linkActive && window != nil) {
      needsDisplay = true
    }
  }

  private func updateTimer() {
    // Subtitle text changes already push `refresh()`; only danmaku advances
    // continuously between pushes. Avoid a permanent redraw loop for static
    // subtitles.
    let shouldAnimate = timeline.shouldAnimateDanmaku()
    guard shouldAnimate, window != nil else {
      stopTimer()
      return
    }
    if #available(macOS 14.0, *) {
      if displayTimer != nil {
        displayTimer?.invalidate()
        displayTimer = nil
      }
      if displayLink == nil {
        let link = self.displayLink(
          target: self,
          selector: #selector(handleDisplayLinkTick(_:))
        )
        link.add(to: .main, forMode: .common)
        displayLink = link
      }
    } else if displayTimer == nil {
      let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
        guard let self = self else { return }
        self.handleFrameTick()
      }
      RunLoop.main.add(timer, forMode: .common)
      displayTimer = timer
    }
  }

  @available(macOS 14.0, *)
  @objc private func handleDisplayLinkTick(_ link: CADisplayLink) {
    _ = link
    handleFrameTick()
  }

  private func handleFrameTick() {
    guard timeline.shouldAnimateDanmaku() else {
      stopTimer()
      needsDisplay = true
      return
    }
    // drawDanmaku steps the simulation once per painted frame. Only step here
    // while opacity == 0 skips painting so positions and static lifetimes still
    // track effective wall-clock time and restoring opacity never teleports items.
    if timeline.options.opacity <= 0, bounds.width > 0, bounds.height > 0 {
      timeline.advanceDanmakuFrame(
        visibleRect: CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height),
        at: ClockAnchor.now(),
        measure: danmakuMeasure
      )
    }
    needsDisplay = true
  }

  private func stopTimer() {
    displayTimer?.invalidate()
    displayTimer = nil
    if #available(macOS 14.0, *) {
      (displayLink as? CADisplayLink)?.invalidate()
      displayLink = nil
    }
  }

  override func draw(_ dirtyRect: NSRect) {
    _ = dirtyRect
    let start = CFAbsoluteTimeGetCurrent()
    guard let context = NSGraphicsContext.current?.cgContext else { return }
    context.clear(bounds)

    let visible = geometry.visibleRect
    let visibleRect = NSRect(
      x: visible.minX,
      y: bounds.height - visible.maxY,
      width: visible.width,
      height: visible.height
    )

    // Danmaku uses the whole viewport, matching the Flutter overlay which
    // fills the player area over any letterbox bars. Subtitles stay inside
    // the visible video rect.
    let danmakuArea = NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height)
    drawDanmaku(context: context, area: danmakuArea)
    drawSubtitle(context: context, visibleRect: visibleRect)

    let costMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
    if perfWindowStartHostTime == nil {
      perfWindowStartHostTime = ClockAnchor.now()
    }
    perfDrawCount &+= 1
    perfTotalDrawMs += costMs
    perfMaxDrawMs = max(perfMaxDrawMs, costMs)
  }

  /// Draw timing summary. Optionally resets counters to start a measurement window.
  func perfSummary(reset: Bool = false) -> [String: Any] {
    let now = ClockAnchor.now()
    let start = perfWindowStartHostTime ?? now
    let windowSeconds = max(0, now - start)
    let draws = perfDrawCount
    let avgMs = draws > 0 ? perfTotalDrawMs / Double(draws) : 0
    let result: [String: Any] = [
      "windowSeconds": windowSeconds,
      "drawCount": Int(draws),
      "drawsPerSecond": windowSeconds > 0.05 ? Double(draws) / windowSeconds : 0,
      "averageDrawMs": avgMs,
      "maxDrawMs": perfMaxDrawMs,
    ]
    if reset {
      perfDrawCount = 0
      perfTotalDrawMs = 0
      perfMaxDrawMs = 0
      perfWindowStartHostTime = now
      timeline.resetPerfStats()
    }
    return result
  }

  private func danmakuMeasure(_ text: String, family: String, fontSize: CGFloat) -> CGSize {
    return CGSize(
      width: measure(text, family: family, fontSize: fontSize),
      height: danmakuGlyphHeight(family: family, fontSize: fontSize)
    )
  }

  private func drawDanmaku(context: CGContext, area: NSRect) {
    let options = timeline.options
    guard options.visible else { return }
    let opacity = CGFloat(max(0, min(1, options.opacity)))
    guard opacity > 0 else { return }
    let placements = timeline.activeDanmaku(
      visibleRect: CGRect(x: 0, y: 0, width: area.width, height: area.height),
      measure: danmakuMeasure
    )
    guard !placements.isEmpty else { return }
    let scale = max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1)
    context.saveGState()
    context.clip(to: area)
    for placement in placements {
      guard let bitmap = danmakuBitmap(
        text: placement.item.text,
        argb: placement.item.argb,
        family: placement.family,
        fontSize: placement.fontSize,
        scale: scale
      ) else { continue }
      // AppKit coordinates are bottom-left; placement.y is the item box top
      // in screen top-left coordinates (same convention as canvas_danmaku).
      // Text inside the box starts at strokeWidth/2, and inside our bitmap
      // at danmakuBitmapPadding.
      let bitmapLeftFromScreenLeft =
        placement.x + OverlayTimeline.strokeWidth * 0.5 - Self.danmakuBitmapPadding
      let textLineTopFromScreenTop =
        placement.y + OverlayTimeline.strokeWidth * 0.5
      let bitmapTopFromScreenTop = textLineTopFromScreenTop - Self.danmakuBitmapPadding
      let appKitBottomY = area.maxY - (bitmapTopFromScreenTop + bitmap.size.height)
      context.setAlpha(opacity)
      context.draw(
        bitmap.image,
        in: CGRect(
          x: bitmapLeftFromScreenLeft,
          y: appKitBottomY,
          width: bitmap.size.width,
          height: bitmap.size.height
        )
      )
    }
    context.restoreGState()
  }

  private func drawSubtitle(context: CGContext, visibleRect: NSRect) {
    let snapshot = timeline.subtitle
    guard snapshot.visible, snapshot.owner == "nativeText", !snapshot.lines.isEmpty else {
      return
    }
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center
    paragraph.lineBreakMode = .byWordWrapping
    let fontSize = CGFloat(snapshot.fontSize)
    let attributes: [NSAttributedString.Key: Any] = [
      .font: NSFont(name: snapshot.fontFamily, size: fontSize) ?? NSFont.systemFont(ofSize: fontSize),
      .foregroundColor: NSColor(argb: snapshot.textColorArgb),
      .paragraphStyle: paragraph,
      .strokeColor: NSColor.black.withAlphaComponent(0.75),
      .strokeWidth: -2.0,
    ]
    let text = NSAttributedString(
      string: snapshot.lines.joined(separator: "\n"),
      attributes: attributes
    )
    let horizontalInset = CGFloat(snapshot.horizontalInset)
    // Subtitle must stay inside the visible video rect and clear of the
    // bottom safe inset.
    let bottomInset = max(CGFloat(snapshot.bottomInset), bounds.height - visibleRect.maxY)
    let availableWidth = max(10, visibleRect.width - horizontalInset * 2)
    let bounding = text.boundingRect(
      with: NSSize(width: availableWidth, height: .greatestFiniteMagnitude),
      options: [.usesLineFragmentOrigin, .usesFontLeading]
    )
    let origin = NSPoint(
      x: visibleRect.minX + horizontalInset,
      y: visibleRect.minY + bottomInset
    )
    _ = context
    text.draw(
      with: NSRect(
        x: origin.x,
        y: origin.y,
        width: availableWidth,
        height: ceil(bounding.height)
      ),
      options: [.usesLineFragmentOrigin, .usesFontLeading]
    )
  }

  /// Flutter's canvas_danmaku renders danmaku with `FontWeight.w600`
  /// (semibold). Looking a family up by name alone yields the regular face,
  /// so resolve the semibold face through a weighted descriptor.
  private func danmakuFont(family: String, size: CGFloat) -> NSFont {
    let key = "\(family)|\(size)"
    if let cached = cachedFonts[key] { return cached }
    let font: NSFont
    if !family.isEmpty {
      let descriptor = NSFontDescriptor(fontAttributes: [
        .family: family,
        .traits: [NSFontDescriptor.TraitKey.weight: NSFont.Weight.semibold.rawValue],
      ])
      if let matched = descriptor.matchingFontDescriptor(withMandatoryKeys: [.family, .traits]),
         let resolved = NSFont(descriptor: matched, size: size) {
        font = resolved
      } else if let resolved = NSFont(name: family, size: size) {
        font = resolved
      } else {
        font = NSFont.systemFont(ofSize: size, weight: .semibold)
      }
    } else {
      font = NSFont.systemFont(ofSize: size, weight: .semibold)
    }
    if cachedFonts.count > 32 {
      cachedFonts.removeAll(keepingCapacity: true)
    }
    cachedFonts[key] = font
    return font
  }

  private func danmakuGlyphHeight(family: String, fontSize: CGFloat) -> CGFloat {
    let font = danmakuFont(family: family, size: fontSize)
    return ("弹" as NSString).size(withAttributes: [.font: font]).height
  }

  /// Rasterizes a danmaku once per (text, color, font, scale) so per-frame
  /// drawing is an image blit, matching `canvas_danmaku`'s cached images.
  private func danmakuBitmap(
    text: String,
    argb: UInt32,
    family: String,
    fontSize: CGFloat,
    scale: CGFloat
  ) -> DanmakuBitmapBox? {
    let key = "\(family)|\(fontSize)|\(scale)|\(argb)|\(text)" as NSString
    if let cached = cachedDanmakuImages.object(forKey: key) {
      return cached
    }
    let font = danmakuFont(family: family, size: fontSize)
    let glyphHeight = danmakuGlyphHeight(family: family, fontSize: fontSize)
    let textWidth = measure(text, family: family, fontSize: fontSize)
    let padding = Self.danmakuBitmapPadding
    // Cap rasterized width like canvas's maxRasterizeSize to avoid huge bitmaps.
    let widthPt = max(1, min(8192, ceil(textWidth + padding * 2)))
    let heightPt = max(1, ceil(glyphHeight + padding * 2))
    let pixelWidth = max(1, Int((widthPt * scale).rounded(.up)))
    let pixelHeight = max(1, Int((heightPt * scale).rounded(.up)))
    guard let context = CGContext(
      data: nil,
      width: pixelWidth,
      height: pixelHeight,
      bitsPerComponent: 8,
      bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    context.scaleBy(x: scale, y: scale)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    let strokeWidth = Self.danmakuStrokeWidth
    let strokePercent = (strokeWidth / max(fontSize, 1)) * 100.0
    let strokeAttributes: [NSAttributedString.Key: Any] = [
      .font: font,
      .strokeColor: NSColor.black,
      .strokeWidth: strokePercent,
    ]
    let fillAttributes: [NSAttributedString.Key: Any] = [
      .font: font,
      .foregroundColor: NSColor(argb: argb),
    ]
    let text = text as NSString
    let point = NSPoint(x: padding, y: padding)
    // Two passes like canvas_danmaku: stroke-only outline first, then the
    // fill on top so the stroke never eats into the glyph interior.
    text.draw(at: point, withAttributes: strokeAttributes)
    text.draw(at: point, withAttributes: fillAttributes)
    NSGraphicsContext.restoreGraphicsState()
    guard let image = context.makeImage() else { return nil }
    let box = DanmakuBitmapBox(
      image: image,
      size: CGSize(width: widthPt, height: heightPt)
    )
    cachedDanmakuImages.setObject(box, forKey: key, cost: pixelWidth * pixelHeight * 4)
    return box
  }

  /// Stroke width in logical points, matching `canvas_danmaku`'s default.
  private static let danmakuStrokeWidth: CGFloat = 1.5
  /// Padding around the rasterized text so the stroke is never clipped.
  private static let danmakuBitmapPadding: CGFloat = 2.0

  private func measure(_ text: String, family: String, fontSize: CGFloat) -> CGFloat {
    let key = "\(family)|\(fontSize)|\(text)"
    if let cached = cachedMeasurements[key] {
      return cached
    }
    let attributes: [NSAttributedString.Key: Any] = [
      .font: danmakuFont(family: family, size: fontSize),
    ]
    let size = (text as NSString).size(withAttributes: attributes)
    if cachedMeasurements.count > 4096 {
      cachedMeasurements.removeAll(keepingCapacity: true)
    }
    cachedMeasurements[key] = size.width
    return size.width
  }
}

final class DanmakuBitmapBox {
  let image: CGImage
  let size: CGSize

  init(image: CGImage, size: CGSize) {
    self.image = image
    self.size = size
  }
}

extension NSColor {
  /// Creates a color from a 32-bit ARGB value.
  convenience init(argb: UInt32) {
    let alpha = CGFloat((argb >> 24) & 0xFF) / 255.0
    let red = CGFloat((argb >> 16) & 0xFF) / 255.0
    let green = CGFloat((argb >> 8) & 0xFF) / 255.0
    let blue = CGFloat(argb & 0xFF) / 255.0
    self.init(srgbRed: red, green: green, blue: blue, alpha: alpha)
  }
}
