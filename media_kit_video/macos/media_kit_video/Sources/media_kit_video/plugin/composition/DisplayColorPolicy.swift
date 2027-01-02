import AppKit
import CoreGraphics
import Foundation

#if SWIFT_PACKAGE
  import Mpv
  import MediaKitVideoMPVCompat
#endif

/// Output color configuration chosen for the current display/source.
struct DisplayColorConfiguration: Equatable {
  /// mpv `target-prim` value (e.g. `bt.2020`, `display-p3`, `bt.709`).
  let targetPrimaries: String
  /// mpv `target-trc` value (e.g. `pq`, `srgb`).
  let targetTransfer: String
  /// Whether the layer advertises an EDR/wide-gamut color space.
  let edr: Bool
  /// Layer color space label (`itur_2100_PQ`, `displayP3_PQ`, `sRGB`).
  let layerColorSpace: String
  /// Whether automatic ICC handling is disabled (explicit target colors).
  let disableAutoICC: Bool
  /// Output display peak in nits for mpv's `target-peak`. For HDR output this
  /// is the display's HDR peak luminance; `"auto"` (or `nil`) keeps mpv's
  /// automatic target.
  let targetPeak: String?

  static let sdr = DisplayColorConfiguration(
    targetPrimaries: "bt.709",
    targetTransfer: "srgb",
    edr: false,
    layerColorSpace: "sRGB",
    disableAutoICC: true,
    targetPeak: nil
  )
}

/// Result of applying one color revision.
struct DisplayColorApplyResult {
  let applied: Bool
  let revision: Int
  let configuration: DisplayColorConfiguration
  let reason: String?
}

/// Reads the display capability of the screen hosting the playback view.
struct DisplayCapability {
  let displayId: Int?
  let hasEDR: Bool
  let maximumPotentialEDR: Double
  let currentHeadroom: Double
  let scale: Double
  /// Display HDR peak luminance in nits, read from CoreDisplay
  /// (`NonReferencePeakHDRLuminance` on Apple Silicon, `DisplayBacklight` on
  /// Intel); the same source IINA uses for mpv's `target-peak`.
  let peakHDRLuminance: Int?

  static let unknown = DisplayCapability(
    displayId: nil,
    hasEDR: false,
    maximumPotentialEDR: 1.0,
    currentHeadroom: 1.0,
    scale: 1.0,
    peakHDRLuminance: nil
  )

  static func from(screen: NSScreen?, window: NSWindow?) -> DisplayCapability {
    let resolved = screen ?? window?.screen
    guard let screen = resolved else { return .unknown }
    let displayId = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.intValue
    #if canImport(AppKit)
      let potential = Double(screen.maximumPotentialExtendedDynamicRangeColorComponentValue)
      let current = Double(screen.maximumExtendedDynamicRangeColorComponentValue)
    #else
      let potential = 1.0
      let current = 1.0
    #endif
    return DisplayCapability(
      displayId: displayId,
      hasEDR: potential > 1.0,
      maximumPotentialEDR: potential,
      currentHeadroom: current,
      scale: Double(screen.backingScaleFactor),
      peakHDRLuminance: peakHDRLuminance(displayId: displayId)
    )
  }

  private static let peakLuminanceCacheLock = NSLock()
  private static var peakLuminanceCache: [Int: Int] = [:]

  /// Reads the HDR peak luminance of the display from CoreDisplay. Returns nil
  /// when the framework or the keys are unavailable (mpv `auto` is used).
  /// Cached per display: CoreDisplay queries cross an IPC boundary and are
  /// constant for a given display unit.
  private static func peakHDRLuminance(displayId: Int?) -> Int? {
    guard let displayId = displayId, displayId > 0 else { return nil }
    peakLuminanceCacheLock.lock()
    if let cached = peakLuminanceCache[displayId] {
      peakLuminanceCacheLock.unlock()
      return cached
    }
    peakLuminanceCacheLock.unlock()
    guard let result = queryPeakHDRLuminance(displayId: displayId) else { return nil }
    peakLuminanceCacheLock.lock()
    peakLuminanceCache[displayId] = result
    peakLuminanceCacheLock.unlock()
    return result
  }

  private static func queryPeakHDRLuminance(displayId: Int?) -> Int? {
    guard let displayId = displayId, displayId > 0,
      let handle = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY)
    else { return nil }
    defer { dlclose(handle) }
    guard let symbol = dlsym(handle, "CoreDisplay_DisplayCreateInfoDictionary") else { return nil }
    typealias InfoFunction = @convention(c) (UInt32) -> Unmanaged<CFDictionary>?
    let createInfo = unsafeBitCast(symbol, to: InfoFunction.self)
    guard let info = createInfo(UInt32(displayId))?.takeRetainedValue() as? [String: Any] else {
      return nil
    }
    if let value = (info["NonReferencePeakHDRLuminance"] as? NSNumber)?.intValue, value > 0 {
      return value
    }
    if let value = (info["NonReferencePeakHDRLuminance"] as? Int), value > 0 {
      return value
    }
    if let value = (info["DisplayBacklight"] as? NSNumber)?.intValue, value > 0 {
      return value
    }
    if let value = (info["DisplayBacklight"] as? Int), value > 0 {
      return value
    }
    return nil
  }
}

/// Source color metadata as reported by mpv.
struct SourceColorMetadata {
  let transfer: String?
  let primaries: String?

  var isPQ: Bool { transfer == "pq" }
  var isBT2020: Bool { primaries == "bt.2020" }
  var isDisplayP3: Bool { primaries == "display-p3" }
}

/// Viewer color intent from the Dart side.
struct ColorIntent {
  let range: String  // auto | forceSdr | preferHdr
  let forceSdr: Bool
  let sourceTransfer: String?
  let sourcePrimaries: String?

  static let `default` = ColorIntent(
    range: "auto",
    forceSdr: false,
    sourceTransfer: nil,
    sourcePrimaries: nil
  )
}

/// Decides the output color configuration from display capability, source
/// metadata and viewer intent. Never guesses PQ: unknown metadata stays SDR.
enum DisplayColorPolicy {
  /// Decides the configuration. PQ and BT.2020 HLG are both output as absolute
  /// PQ light on the PQ-tagged EDR layer: mpv converts HLG to PQ through
  /// libplacebo's HLG OOTF, which scales the HLG nominal peak to mpv's
  /// `target-peak`, so HLG output is only correct with an explicit target peak
  /// (see the HLG branch below). Other/unknown sources stay SDR.
  static func decide(
    display: DisplayCapability,
    source: SourceColorMetadata,
    intent: ColorIntent
  ) -> DisplayColorConfiguration {
    let forceSdr = intent.forceSdr || intent.range == "forceSdr"
    if forceSdr || !display.hasEDR {
      return .sdr
    }
    if intent.range == "preferHdr" || intent.range == "auto" {
      // HDR is output as PQ straight to a PQ-tagged layer, the same way IINA
      // does it: mpv keeps the source PQ transfer (`target-trc=pq`; HLG is
      // converted to PQ) and primaries, the layer's colorspace tells Core
      // Animation the frames are absolute PQ light, and macOS maps that to the
      // display's EDR headroom. `target-peak` is the display's HDR peak.
      let targetPeak = display.peakHDRLuminance.map(String.init) ?? "auto"
      if source.isPQ && source.isBT2020 {
        return DisplayColorConfiguration(
          targetPrimaries: "bt.2020",
          targetTransfer: "pq",
          edr: true,
          layerColorSpace: "itur_2100_PQ",
          disableAutoICC: true,
          targetPeak: targetPeak
        )
      }
      if source.isPQ && source.isDisplayP3 {
        return DisplayColorConfiguration(
          targetPrimaries: "display-p3",
          targetTransfer: "pq",
          edr: true,
          layerColorSpace: "displayP3_PQ",
          disableAutoICC: true,
          targetPeak: targetPeak
        )
      }
      if source.transfer == "hlg" && source.isBT2020 {
        // HLG (ARIB STD-B67 / BT.2100) is display-referred: mpv's HLG -> PQ
        // conversion applies the HLG OOTF with the target peak as the nominal
        // HLG display luminance. Passing `auto` from a libmpv render context
        // (no display attached) falls back to 10000 nits and blows out 100%
        // signal, so always give mpv an explicit peak: the display's HDR peak
        // when known, otherwise HLG's nominal 1000-nit reference display.
        let hlgPeak = display.peakHDRLuminance.map(String.init) ?? "1000"
        return DisplayColorConfiguration(
          targetPrimaries: "bt.2020",
          targetTransfer: "pq",
          edr: true,
          layerColorSpace: "itur_2100_PQ",
          disableAutoICC: true,
          targetPeak: hlgPeak
        )
      }
    }
    return .sdr
  }

  /// Builds the layer color space for a configuration label.
  static func layerColorSpace(for label: String) -> CGColorSpace? {
    switch label {
    case "itur_2100_PQ":
      return CGColorSpace(name: CGColorSpace.itur_2100_PQ) ?? CGColorSpace(name: CGColorSpace.sRGB)
    case "displayP3_PQ":
      return CGColorSpace(name: CGColorSpace.displayP3_PQ) ?? CGColorSpace(name: CGColorSpace.sRGB)
    default:
      return CGColorSpace(name: CGColorSpace.sRGB)
    }
  }

  /// Applies a configuration to mpv by setting the relevant properties.
  ///
  /// Resets properties specific to a previous mode (peak, tone mapping, ICC)
  /// before applying the new ones. Returns true when all properties were set.
  @discardableResult
  static func apply(
    _ configuration: DisplayColorConfiguration,
    to mpv: OpaquePointer
  ) -> Bool {
    var ok = true
    if configuration.disableAutoICC {
      ok = MpvBridge.setString(mpv, "icc-profile-auto", "no") && ok
    }
    ok = MpvBridge.setString(mpv, "target-prim", configuration.targetPrimaries) && ok
    ok = MpvBridge.setString(mpv, "target-trc", configuration.targetTransfer) && ok
    // Reset mode-specific overrides so previous HDR decisions never leak into
    // the next configuration.
    if configuration.edr {
      // HDR: keep PQ output and let macOS map it into the display's EDR
      // headroom. The source is already PQ and the output is PQ, so no tone
      // mapping should occur; `clip` preserves the signal (mpv 0.42's `auto`
      // tone maps down to `target-peak`, dimming the image vs IINA).
      _ = MpvBridge.setString(mpv, "target-peak", configuration.targetPeak ?? "auto")
      _ = MpvBridge.setString(mpv, "tone-mapping", "clip")
      _ = MpvBridge.setString(mpv, "tone-mapping-param", "default")
    } else {
      _ = MpvBridge.setString(mpv, "tone-mapping", "auto")
      _ = MpvBridge.setString(mpv, "tone-mapping-param", "default")
      _ = MpvBridge.setString(mpv, "target-peak", "auto")
    }
    return ok
  }
}
