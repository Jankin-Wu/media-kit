import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// Transparent, non-interactive view that draws the native subtitle and
/// danmaku layers above the video.
///
/// It never accepts pointer input (`hitTest` returns nil) so Flutter owns all
/// interaction. Text is drawn with Core Text/AppKit attributed strings on the
/// main thread; a display timer advances animated danmaku while active.
final class OverlayHost: NSView {
  /// Current geometry in logical points, relative to the viewport's top-left.
  var geometry: CompositionGeometry = .zero {
    didSet {
      if oldValue != geometry { needsDisplay = true }
    }
  }

  /// Clock/danmaku/subtitle state. Mutated on the main thread only.
  let timeline = OverlayTimeline()

  private var displayTimer: Timer?
  private var cachedMeasurements: [String: CGFloat] = [:]
  private var cachedFontSize: CGFloat = 0
  private var cachedFontFamily: String = ""

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.backgroundColor = NSColor.clear.cgColor
    layer?.isOpaque = false
    // Overlay views must never steal events from Flutter's gesture detector.
    canDrawSubviewsIntoLayer = false
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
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

  /// Schedules a display around the next frame while there is animated content.
  func refresh() {
    updateTimer()
    needsDisplay = true
  }

  private func updateTimer() {
    let hasVisibleDanmaku = timeline.hasVisibleDanmaku()
    let hasSubtitle = timeline.subtitle.visible &&
      timeline.subtitle.owner == "nativeText" &&
      !timeline.subtitle.lines.isEmpty
    let shouldAnimate = hasVisibleDanmaku || hasSubtitle
    if shouldAnimate, displayTimer == nil, window != nil {
      let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
        guard let self = self else { return }
        self.needsDisplay = true
      }
      RunLoop.main.add(timer, forMode: .common)
      displayTimer = timer
    } else if !shouldAnimate {
      stopTimer()
    }
  }

  private func stopTimer() {
    displayTimer?.invalidate()
    displayTimer = nil
  }

  override func draw(_ dirtyRect: NSRect) {
    _ = dirtyRect
    guard let context = NSGraphicsContext.current?.cgContext else { return }
    context.clear(bounds)

    let visible = geometry.visibleRect
    let position = timeline.position()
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
    drawDanmaku(context: context, area: danmakuArea, positionUs: position)
    drawSubtitle(context: context, visibleRect: visibleRect)
  }

  private func drawDanmaku(
    context: CGContext,
    area: NSRect,
    positionUs: Int64
  ) {
    let options = timeline.options
    let fontSize = CGFloat(options.fontSize)
    let placements = timeline.activeDanmaku(
      visibleRect: CGRect(
        x: area.minX,
        y: area.minY,
        width: area.width,
        height: area.height
      ),
      positionUs: positionUs
    ) { item, size in
      measure(item.text, family: options.fontFamily, fontSize: size)
    }
    guard !placements.isEmpty else { return }
    let opacity = CGFloat(max(0, min(1, options.opacity)))
    guard opacity > 0 else { return }
    // Flutter's canvas_danmaku strokes with a 1.5pt opaque black outline and
    // applies opacity to the composite; NSAttributedString strokeWidth is a
    // percentage of the font point size (positive = stroke only).
    let strokeWidth = Self.danmakuStrokeWidth
    let strokePercent = (strokeWidth / max(fontSize, 1)) * 100.0
    let font = danmakuFont(family: options.fontFamily, size: fontSize)
    let strokeAttributes: [NSAttributedString.Key: Any] = [
      .font: font,
      .strokeColor: NSColor.black,
      .strokeWidth: strokePercent,
    ]
    let lineHeight = ("弹" as NSString).size(withAttributes: [.font: font]).height
    context.saveGState()
    context.clip(to: area)
    for placement in placements {
      let fillAttributes: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: NSColor(argb: placement.item.argb),
      ]
      let text = placement.item.text as NSString
      // AppKit coordinates are bottom-left; the protocol is top-left.
      // Top-align the glyph line with the lane instead of bottom-aligning it
      // in the taller 1.6em lane box, which sits text a few points too low
      // compared with the Flutter overlay.
      let origin = NSPoint(
        x: placement.x + area.minX,
        y: area.maxY - placement.y - lineHeight
      )
      context.setAlpha(opacity)
      // Two passes like canvas_danmaku: stroke-only outline first, then the
      // fill on top so the stroke never eats into the glyph interior.
      text.draw(at: origin, withAttributes: strokeAttributes)
      text.draw(at: origin, withAttributes: fillAttributes)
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
    if !family.isEmpty {
      let descriptor = NSFontDescriptor(fontAttributes: [
        .family: family,
        .traits: [NSFontDescriptor.TraitKey.weight: NSFont.Weight.semibold.rawValue],
      ])
      if let matched = descriptor.matchingFontDescriptor(withMandatoryKeys: [.family, .traits]),
         let font = NSFont(descriptor: matched, size: size) {
        return font
      }
      if let font = NSFont(name: family, size: size) {
        return font
      }
    }
    return NSFont.systemFont(ofSize: size, weight: .semibold)
  }

  /// Stroke width in logical points, matching `canvas_danmaku`'s default.
  private static let danmakuStrokeWidth: CGFloat = 1.5

  private func measure(_ text: String, family: String, fontSize: CGFloat) -> CGFloat {
    if fontSize != cachedFontSize || family != cachedFontFamily {
      cachedFontSize = fontSize
      cachedFontFamily = family
      cachedMeasurements.removeAll()
    }
    if let cached = cachedMeasurements[text] {
      return cached
    }
    let attributes: [NSAttributedString.Key: Any] = [
      .font: danmakuFont(family: family, size: fontSize),
    ]
    let size = (text as NSString).size(withAttributes: attributes)
    cachedMeasurements[text] = size.width
    return size.width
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
