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
  private var cachedFontKey: String = ""
  private var cachedFont: NSFont?
  private let cachedDanmakuImages = NSCache<NSString, DanmakuBitmapBox>()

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

  /// Schedules a display around the next frame while there is animated content.
  func refresh() {
    updateTimer()
    needsDisplay = true
  }

  private func updateTimer() {
    // Subtitle text changes already push `refresh()`; only danmaku advances
    // continuously between pushes. Avoid a permanent 60 Hz redraw loop for
    // static subtitles.
    let shouldAnimate = timeline.shouldAnimateDanmaku()
    if shouldAnimate, displayTimer == nil, window != nil {
      let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
        guard let self = self else { return }
        if !self.timeline.shouldAnimateDanmaku() {
          self.stopTimer()
        }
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
    let font = danmakuFont(family: options.fontFamily, size: fontSize)
    let lineHeight = ("弹" as NSString).size(withAttributes: [.font: font]).height
    let scale = max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1)
    context.saveGState()
    context.clip(to: area)
    for placement in placements {
      guard let bitmap = danmakuBitmap(
        text: placement.item.text,
        argb: placement.item.argb,
        family: options.fontFamily,
        fontSize: fontSize,
        scale: scale
      ) else { continue }
      // AppKit coordinates are bottom-left; the protocol is top-left.
      // Top-align the glyph line with the lane instead of bottom-aligning it
      // in the taller 1.6em lane box, which sits text a few points too low
      // compared with the Flutter overlay.
      let origin = NSPoint(
        x: placement.x + area.minX,
        y: area.maxY - placement.y - lineHeight
      )
      context.setAlpha(opacity)
      context.draw(
        bitmap.image,
        in: CGRect(
          x: origin.x - Self.danmakuBitmapPadding,
          y: origin.y - Self.danmakuBitmapPadding,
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
    if key == cachedFontKey, let cachedFont = cachedFont {
      return cachedFont
    }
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
    cachedFontKey = key
    cachedFont = font
    return font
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
    let lineHeight = ("弹" as NSString).size(withAttributes: [.font: font]).height
    let textWidth = measure(text, family: family, fontSize: fontSize)
    let padding = Self.danmakuBitmapPadding
    let widthPt = max(1, ceil(textWidth + padding * 2))
    let heightPt = max(1, ceil(lineHeight + padding * 2))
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
