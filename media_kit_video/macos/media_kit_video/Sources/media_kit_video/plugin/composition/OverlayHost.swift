import AppKit
import CoreGraphics
import Foundation
import Metal
import MetalKit
import QuartzCore

/// Transparent, non-interactive view that draws the native subtitle and
/// danmaku layers above the video.
///
/// It never accepts pointer input (`hitTest` returns nil) so Flutter owns all
/// interaction. When Metal is available, the view's backing layer is a
/// non-opaque sRGB `CAMetalLayer` and danmaku/subtitle text bitmaps are uploaded
/// once as `MTLTexture`s and composited on the GPU as premultiplied-alpha quads
/// (avoiding per-frame CPU alpha blending into a full-window software backing
/// store). A CPU `draw(_:)` fallback is kept for environments without Metal.
/// Danmaku advances on the screen's display link (macOS 14+) or a 60 Hz
/// fallback timer (macOS 12–13) while active.
final class OverlayHost: NSView {
  /// Current geometry in logical points, relative to the viewport's top-left.
  var geometry: CompositionGeometry = .zero {
    didSet {
      if oldValue != geometry { renderOrMarkDisplay() }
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
  private var metalRenderer: OverlayMetalRenderer?

  // Draw performance counters for diagnostics/benchmarks.
  private var perfDrawCount: UInt64 = 0
  private var perfTotalDrawMs: Double = 0
  private var perfMaxDrawMs: Double = 0
  private var perfTotalEncodeMs: Double = 0
  private var perfMaxEncodeMs: Double = 0
  private var perfTotalDrawableWaitMs: Double = 0
  private var perfMaxDrawableWaitMs: Double = 0
  private var perfTotalQuads: UInt64 = 0
  private var perfMaxQuads: Int = 0
  private var perfWindowStartHostTime: CFTimeInterval?

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    commonInit()
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
    commonInit()
  }

  private func commonInit() {
    cachedDanmakuImages.totalCostLimit = 192 * 1024 * 1024
    cachedDanmakuImages.countLimit = 2048
    if let renderer = OverlayMetalRenderer() {
      metalRenderer = renderer
      wantsLayer = true
      layer = renderer.metalLayer
      // AppKit must never rasterize this view into a CPU backing store; frames
      // are encoded directly to the CAMetalLayer drawables in renderFrame().
      layerContentsRedrawPolicy = .never
      canDrawSubviewsIntoLayer = false
      updateMetalDrawableSize()
    } else {
      wantsLayer = true
      layer?.backgroundColor = NSColor.clear.cgColor
      layer?.isOpaque = false
      canDrawSubviewsIntoLayer = false
    }
    // Overlay views must never steal events from Flutter's gesture detector.
  }

  override func layout() {
    super.layout()
    if metalRenderer != nil {
      updateMetalDrawableSize()
      if window != nil, !timeline.shouldAnimateDanmaku() {
        renderFrame()
      }
    } else {
      needsDisplay = true
    }
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    if #available(macOS 14.0, *), displayLink != nil {
      stopTimer()
      updateTimer()
    }
    if metalRenderer != nil {
      updateMetalDrawableSize()
      if window != nil { renderFrame() }
    } else {
      needsDisplay = true
    }
  }

  private func updateMetalDrawableSize() {
    guard let metalRenderer = metalRenderer else { return }
    let scale = max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1)
    let pixelWidth = max(1, Int((bounds.width * scale).rounded()))
    let pixelHeight = max(1, Int((bounds.height * scale).rounded()))
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    metalRenderer.metalLayer.contentsScale = scale
    metalRenderer.metalLayer.drawableSize = CGSize(width: pixelWidth, height: pixelHeight)
    CATransaction.commit()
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
      updateMetalDrawableSize()
      if metalRenderer != nil {
        renderFrame()
      } else {
        renderOrMarkDisplay()
      }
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
    // push from Dart. Non-animating updates (paused/seek/visible toggle/subtitle
    // change) render immediately.
    let shouldAnimate = timeline.shouldAnimateDanmaku()
    let linkActive = if #available(macOS 14.0, *) {
      displayLink != nil
    } else {
      displayTimer != nil
    }
    if !(shouldAnimate && linkActive && window != nil) {
      renderOrMarkDisplay()
    }
  }

  private func renderOrMarkDisplay() {
    if metalRenderer != nil {
      renderFrame()
    } else {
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
      renderOrMarkDisplay()
      return
    }
    // drawDanmaku/renderFrame steps the simulation once per painted frame. Only
    // step here while opacity == 0 skips painting so positions and static
    // lifetimes still track effective wall-clock time.
    if timeline.options.opacity <= 0, bounds.width > 0, bounds.height > 0 {
      timeline.advanceDanmakuFrame(
        visibleRect: CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height),
        at: ClockAnchor.now(),
        measure: danmakuMeasure
      )
    }
    renderOrMarkDisplay()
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
    if metalRenderer != nil {
      // CAMetalLayer drawables are presented explicitly by renderFrame().
      return
    }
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

    let danmakuArea = NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height)
    drawDanmakuCPU(context: context, area: danmakuArea)
    drawSubtitleCPU(context: context, visibleRect: visibleRect)

    recordDrawStats(costMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0, quads: 0)
  }

  private func recordDrawStats(costMs: Double, quads: Int) {
    if perfWindowStartHostTime == nil {
      perfWindowStartHostTime = ClockAnchor.now()
    }
    perfDrawCount &+= 1
    perfTotalDrawMs += costMs
    perfMaxDrawMs = max(perfMaxDrawMs, costMs)
    perfTotalQuads &+= UInt64(quads)
    perfMaxQuads = max(perfMaxQuads, quads)
  }

  /// Draw timing summary. Optionally resets counters to start a measurement window.
  func perfSummary(reset: Bool = false) -> [String: Any] {
    perfLock.lock()
    defer { perfLock.unlock() }
    return perfSummaryLocked(reset: reset)
  }

  private func perfSummaryLocked(reset: Bool) -> [String: Any] {
    let now = ClockAnchor.now()
    let start = perfWindowStartHostTime ?? now
    let windowSeconds = max(0, now - start)
    let draws = perfDrawCount
    let avgMs = draws > 0 ? perfTotalDrawMs / Double(draws) : 0
    var result: [String: Any] = [
      "renderer": metalRenderer != nil ? "metal" : "cpu",
      "windowSeconds": windowSeconds,
      "drawCount": Int(draws),
      "drawsPerSecond": windowSeconds > 0.05 ? Double(draws) / windowSeconds : 0,
      "averageDrawMs": avgMs,
      "maxDrawMs": perfMaxDrawMs,
      "averageQuads": draws > 0 ? Double(perfTotalQuads) / Double(draws) : 0,
      "maxQuads": perfMaxQuads,
    ]
    if draws > 0 {
      result["averageEncodeMs"] = perfTotalEncodeMs / Double(draws)
      result["maxEncodeMs"] = perfMaxEncodeMs
      result["averageDrawableWaitMs"] = perfTotalDrawableWaitMs / Double(draws)
      result["maxDrawableWaitMs"] = perfMaxDrawableWaitMs
    }
    if reset {
      perfDrawCount = 0
      perfTotalDrawMs = 0
      perfMaxDrawMs = 0
      perfTotalEncodeMs = 0
      perfMaxEncodeMs = 0
      perfTotalDrawableWaitMs = 0
      perfMaxDrawableWaitMs = 0
      perfTotalQuads = 0
      perfMaxQuads = 0
      perfWindowStartHostTime = now
      timeline.resetPerfStats()
    }
    return result
  }

  // MARK: - Metal rendering

  // Background Metal render pump: the main thread only advances simulation and
  // snapshots lightweight quad specs; a serial render queue blocks on
  // nextDrawable() and encodes/presents off-main-thread. Unstarted intermediate
  // batches are coalesced so the GPU never presents stale positions.
  private let renderQueue = DispatchQueue(label: "com.alexmercerind.media_kit_video.composition.danmaku")
  private let renderInboxLock = NSLock()
  private var pendingSpecs: [OverlayQuadSpec]?
  private var pendingAreaWidth: Float = 1
  private var pendingAreaHeight: Float = 1
  private var renderScheduled = false
  private let perfLock = NSLock()
  private var cachedSubtitleKey: String = ""
  private var cachedSubtitleTexture: MTLTexture?
  private var cachedSubtitleRect: CGRect = .zero

  private func renderFrame() {
    guard let renderer = metalRenderer, bounds.width > 0, bounds.height > 0 else { return }
    updateMetalDrawableSize()

    let scale = max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1)
    let areaW = Float(bounds.width)
    let areaH = Float(bounds.height)
    var specs: [OverlayQuadSpec] = []

    // Danmaku quads over the whole viewport (same as the Flutter overlay).
    let options = timeline.options
    if options.visible {
      let opacity = Float(max(0.0, min(1.0, options.opacity)))
      if opacity > 0 {
        let placements = timeline.activeDanmaku(
          visibleRect: CGRect(x: 0, y: 0, width: CGFloat(areaW), height: CGFloat(areaH)),
          measure: danmakuMeasure
        )
        specs.reserveCapacity(placements.count + 1)
        for placement in placements {
          guard let box = danmakuBitmap(
            text: placement.item.text,
            argb: placement.item.argb,
            family: placement.family,
            fontSize: placement.fontSize,
            scale: scale
          ), let texture = metalTexture(for: box, loader: renderer.textureLoader) else { continue }
          let left = placement.x + OverlayTimeline.strokeWidth * 0.5 - Self.danmakuBitmapPadding
          let top = placement.y + OverlayTimeline.strokeWidth * 0.5 - Self.danmakuBitmapPadding
          specs.append(OverlayQuadSpec(
            texture: texture,
            rect: CGRect(x: left, y: top, width: box.size.width, height: box.size.height),
            opacity: opacity
          ))
        }
      }
    }

    // Subtitle quad (cached texture; re-rasterized only when text/layout changes).
    if let sub = subtitleMetalItem(loader: renderer.textureLoader, scale: scale) {
      specs.append(OverlayQuadSpec(texture: sub.texture, rect: sub.rect, opacity: 1.0))
    }

    renderInboxLock.lock()
    pendingSpecs = specs
    pendingAreaWidth = areaW
    pendingAreaHeight = areaH
    let needsSchedule = !renderScheduled
    if needsSchedule { renderScheduled = true }
    renderInboxLock.unlock()

    if needsSchedule {
      renderQueue.async { [weak self] in
        self?.drainRenderInbox()
      }
    }
  }

  private func drainRenderInbox() {
    guard let renderer = metalRenderer else { return }
    while true {
      renderInboxLock.lock()
      guard let specs = pendingSpecs else {
        renderScheduled = false
        renderInboxLock.unlock()
        return
      }
      let areaW = pendingAreaWidth
      let areaH = pendingAreaHeight
      pendingSpecs = nil
      renderInboxLock.unlock()

      let waitStart = CFAbsoluteTimeGetCurrent()
      guard let drawable = renderer.metalLayer.nextDrawable() else { continue }
      let drawableWaitMs = (CFAbsoluteTimeGetCurrent() - waitStart) * 1000.0

      let encodeStart = CFAbsoluteTimeGetCurrent()
      renderer.encodeAndPresent(specs: specs, areaWidth: areaW, areaHeight: areaH, drawable: drawable)
      let encodeMs = (CFAbsoluteTimeGetCurrent() - encodeStart) * 1000.0

      perfLock.lock()
      recordDrawStats(costMs: (CFAbsoluteTimeGetCurrent() - waitStart) * 1000.0, quads: specs.count)
      perfTotalEncodeMs += encodeMs
      perfMaxEncodeMs = max(perfMaxEncodeMs, encodeMs)
      perfTotalDrawableWaitMs += drawableWaitMs
      perfMaxDrawableWaitMs = max(perfMaxDrawableWaitMs, drawableWaitMs)
      perfLock.unlock()
    }
  }

  private func metalTexture(for box: DanmakuBitmapBox, loader: MTKTextureLoader) -> MTLTexture? {
    if let cached = box.metalTexture { return cached }
    let options: [MTKTextureLoader.Option: Any] = [
      .origin: MTKTextureLoader.Origin.topLeft.rawValue,
      .SRGB: NSNumber(value: false),
      .generateMipmaps: NSNumber(value: false),
    ]
    guard let texture = try? loader.newTexture(cgImage: box.image, options: options) else { return nil }
    box.metalTexture = texture
    return texture
  }

  private func subtitleMetalItem(
    loader: MTKTextureLoader,
    scale: CGFloat
  ) -> (texture: MTLTexture, rect: CGRect)? {
    let snapshot = timeline.subtitle
    guard snapshot.visible, snapshot.owner == "nativeText", !snapshot.lines.isEmpty else {
      cachedSubtitleKey = ""
      return nil
    }
    let visible = geometry.visibleRect
    let useVisibleRect = visible.width > 1 && visible.height > 1
    let videoLeft = useVisibleRect ? visible.minX : 0
    let videoWidth = useVisibleRect ? visible.width : bounds.width
    let videoBottomFromTop = useVisibleRect ? visible.maxY : bounds.height
    let topBarHeight = useVisibleRect ? max(0, visible.minY) : 0
    let horizontalInset = CGFloat(snapshot.horizontalInset)
    // Distance from the bottom of the visible video rect to the bottom of the
    // subtitle block (matching legacy drawSubtitleCPU).
    let bottomInset = max(CGFloat(snapshot.bottomInset), topBarHeight)
    let availableWidth = max(10, videoWidth - horizontalInset * 2)
    let fontSize = CGFloat(snapshot.fontSize)
    let key = "\(snapshot.lines.joined(separator: "\n"))|\(snapshot.fontFamily)|\(fontSize)|\(snapshot.textColorArgb)|\(videoLeft)|\(videoBottomFromTop)|\(availableWidth)|\(bottomInset)|\(scale)"
    if key != cachedSubtitleKey || cachedSubtitleTexture == nil {
      let paragraph = NSMutableParagraphStyle()
      paragraph.alignment = .center
      paragraph.lineBreakMode = .byWordWrapping
      let font = NSFont(name: snapshot.fontFamily, size: fontSize) ?? NSFont.systemFont(ofSize: fontSize)
      let attributes: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: NSColor(argb: snapshot.textColorArgb),
        .paragraphStyle: paragraph,
        .strokeColor: NSColor.black.withAlphaComponent(0.75),
        .strokeWidth: -2.0,
      ]
      let text = NSAttributedString(string: snapshot.lines.joined(separator: "\n"), attributes: attributes)
      let textHeight = max(1, ceil(text.boundingRect(
        with: NSSize(width: availableWidth, height: .greatestFiniteMagnitude),
        options: [.usesLineFragmentOrigin, .usesFontLeading]
      ).height))
      let pad = Self.danmakuBitmapPadding
      let widthPt = max(1, ceil(availableWidth + pad * 2))
      let heightPt = max(1, ceil(textHeight + pad * 2))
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
      text.draw(
        with: NSRect(x: pad, y: pad, width: availableWidth, height: textHeight),
        options: [.usesLineFragmentOrigin, .usesFontLeading]
      )
      NSGraphicsContext.restoreGraphicsState()
      guard let image = context.makeImage(),
            let texture = try? loader.newTexture(cgImage: image, options: [
              .origin: MTKTextureLoader.Origin.topLeft.rawValue,
              .SRGB: NSNumber(value: false),
            ])
      else { return nil }

      // Bottom-left of the text box sits `bottomInset` above the bottom of the
      // visible video rect (matching legacy drawSubtitleCPU).
      let boxBottomFromScreenTop = videoBottomFromTop - bottomInset
      let boxTopFromScreenTop = boxBottomFromScreenTop - textHeight
      cachedSubtitleTexture = texture
      cachedSubtitleRect = CGRect(x: videoLeft + horizontalInset - pad, y: boxTopFromScreenTop - pad, width: widthPt, height: heightPt)
      cachedSubtitleKey = key
    }
    guard let texture = cachedSubtitleTexture else { return nil }
    return (texture, cachedSubtitleRect)
  }

  // MARK: - CPU fallback & shared text rasterization

  private func danmakuMeasure(_ text: String, family: String, fontSize: CGFloat) -> CGSize {
    return CGSize(
      width: measure(text, family: family, fontSize: fontSize),
      height: danmakuGlyphHeight(family: family, fontSize: fontSize)
    )
  }

  private func drawDanmakuCPU(context: CGContext, area: NSRect) {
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

  private func drawSubtitleCPU(context: CGContext, visibleRect: NSRect) {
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

  /// Rasterizes a danmaku once per (text, color, font, scale); Metal textures
  /// and CPU CGImages are both derived from this cached CGImage.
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

private struct OverlayQuadVertex {
  var position: SIMD2<Float>
  var texCoord: SIMD2<Float>
}

struct OverlayQuadSpec {
  let texture: MTLTexture
  let rect: CGRect
  let opacity: Float
}

final class OverlayMetalRenderer {
  let device: MTLDevice
  let commandQueue: MTLCommandQueue
  let metalLayer: CAMetalLayer
  let textureLoader: MTKTextureLoader
  private let pipelineState: MTLRenderPipelineState
  private let vertexBuffers: [MTLBuffer]
  private let maxQuads = 1024
  // Only accessed from the serial background render queue.
  private var nextBufferIndex = 0

  static let shaderSource = """
  #include <metal_stdlib>
  using namespace metal;

  struct QuadVertex {
      float2 position;
      float2 texCoord;
  };

  struct QuadVarying {
      float4 position [[position]];
      float2 texCoord;
  };

  vertex QuadVarying overlayQuadVertex(uint vid [[vertex_id]],
                                       const device QuadVertex *vertices [[buffer(0)]]) {
      QuadVarying out;
      out.position = float4(vertices[vid].position, 0.0, 1.0);
      out.texCoord = vertices[vid].texCoord;
      return out;
  }

  fragment float4 overlayQuadFragment(QuadVarying in [[stage_in]],
                                      texture2d<float> tex [[texture(0)]],
                                      constant float &opacity [[buffer(0)]]) {
      constexpr sampler s(address::clamp_to_edge, filter::linear, coord::normalized);
      float4 c = tex.sample(s, in.texCoord);
      return float4(c.rgb * opacity, c.a * opacity);
  }
  """

  init?() {
    guard let device = MTLCreateSystemDefaultDevice(),
          let queue = device.makeCommandQueue()
    else { return nil }
    self.device = device
    self.commandQueue = queue
    self.textureLoader = MTKTextureLoader(device: device)

    guard let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
          let vertexFn = library.makeFunction(name: "overlayQuadVertex"),
          let fragmentFn = library.makeFunction(name: "overlayQuadFragment")
    else { return nil }

    let pipelineDesc = MTLRenderPipelineDescriptor()
    pipelineDesc.vertexFunction = vertexFn
    pipelineDesc.fragmentFunction = fragmentFn
    pipelineDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
    pipelineDesc.colorAttachments[0].isBlendingEnabled = true
    pipelineDesc.colorAttachments[0].rgbBlendOperation = .add
    pipelineDesc.colorAttachments[0].alphaBlendOperation = .add
    // Textures are rasterized with premultiplied alpha.
    pipelineDesc.colorAttachments[0].sourceRGBBlendFactor = .one
    pipelineDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
    pipelineDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
    pipelineDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
    guard let pipeline = try? device.makeRenderPipelineState(descriptor: pipelineDesc) else {
      return nil
    }
    self.pipelineState = pipeline

    let bytesPerVertex = MemoryLayout<OverlayQuadVertex>.stride
    let bufferLength = maxQuads * 6 * bytesPerVertex
    var buffers: [MTLBuffer] = []
    for _ in 0..<3 {
      guard let buf = device.makeBuffer(length: bufferLength, options: [.storageModeShared]) else {
        return nil
      }
      buffers.append(buf)
    }
    self.vertexBuffers = buffers

    self.metalLayer = CAMetalLayer()
    self.metalLayer.device = device
    self.metalLayer.pixelFormat = .bgra8Unorm
    self.metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
    self.metalLayer.isOpaque = false
    self.metalLayer.backgroundColor = NSColor.clear.cgColor
    self.metalLayer.framebufferOnly = true
    self.metalLayer.displaySyncEnabled = true
    self.metalLayer.allowsNextDrawableTimeout = true
    self.metalLayer.maximumDrawableCount = 3
    self.metalLayer.presentsWithTransaction = false
    self.metalLayer.actions = [
      "position": NSNull(),
      "bounds": NSNull(),
      "frame": NSNull(),
    ]
  }

  func encodeAndPresent(specs: [OverlayQuadSpec], areaWidth: Float, areaHeight: Float, drawable: CAMetalDrawable) {
    let passDesc = MTLRenderPassDescriptor()
    passDesc.colorAttachments[0].texture = drawable.texture
    passDesc.colorAttachments[0].loadAction = .clear
    passDesc.colorAttachments[0].storeAction = .store
    passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
    guard let commandBuffer = commandQueue.makeCommandBuffer(),
          let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc)
    else { return }

    encoder.setScissorRect(MTLScissorRect(
      x: 0,
      y: 0,
      width: drawable.texture.width,
      height: drawable.texture.height
    ))

    let count = min(specs.count, maxQuads)
    if count > 0 {
      let vertexBuffer = vertexBuffers[nextBufferIndex]
      nextBufferIndex = (nextBufferIndex + 1) % vertexBuffers.count
      let ptr = vertexBuffer.contents().assumingMemoryBound(to: OverlayQuadVertex.self)
      let aw = max(1, areaWidth)
      let ah = max(1, areaHeight)

      for i in 0..<count {
        let spec = specs[i]
        let x0 = Float(spec.rect.minX)
        let x1 = Float(spec.rect.maxX)
        let y0 = Float(spec.rect.minY)
        let y1 = Float(spec.rect.maxY)
        let nx0 = (x0 / aw) * 2 - 1
        let nx1 = (x1 / aw) * 2 - 1
        let nyTop = 1 - (y0 / ah) * 2
        let nyBottom = 1 - (y1 / ah) * 2
        let base = i * 6
        ptr[base + 0] = OverlayQuadVertex(position: SIMD2(nx0, nyTop), texCoord: SIMD2(0, 0))
        ptr[base + 1] = OverlayQuadVertex(position: SIMD2(nx0, nyBottom), texCoord: SIMD2(0, 1))
        ptr[base + 2] = OverlayQuadVertex(position: SIMD2(nx1, nyTop), texCoord: SIMD2(1, 0))
        ptr[base + 3] = OverlayQuadVertex(position: SIMD2(nx1, nyTop), texCoord: SIMD2(1, 0))
        ptr[base + 4] = OverlayQuadVertex(position: SIMD2(nx0, nyBottom), texCoord: SIMD2(0, 1))
        ptr[base + 5] = OverlayQuadVertex(position: SIMD2(nx1, nyBottom), texCoord: SIMD2(1, 1))
      }

      encoder.setRenderPipelineState(pipelineState)
      encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
      for i in 0..<count {
        var opacity = specs[i].opacity
        encoder.setFragmentTexture(specs[i].texture, index: 0)
        encoder.setFragmentBytes(&opacity, length: MemoryLayout<Float>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: i * 6, vertexCount: 6)
      }
    }
    encoder.endEncoding()
    commandBuffer.present(drawable)
    commandBuffer.commit()
  }
}

final class DanmakuBitmapBox {
  let image: CGImage
  let size: CGSize
  var metalTexture: MTLTexture?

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
