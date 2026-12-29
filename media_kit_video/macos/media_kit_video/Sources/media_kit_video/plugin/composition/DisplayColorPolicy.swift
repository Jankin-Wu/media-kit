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
  /// Layer color space label (`extendedLinearSRGB`, `extendedLinearDisplayP3`,
  /// `sRGB`).
  let layerColorSpace: String
  /// Whether automatic ICC handling is disabled (explicit target colors).
  let disableAutoICC: Bool
  /// Output reference peak in nits for linear HDR output. libplacebo scales
  /// linear surface values by this peak (a 1000-nit highlight lands near
  /// 5.0 on an extended-linear surface). `nil` keeps mpv's automatic target.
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

  static let unknown = DisplayCapability(
    displayId: nil,
    hasEDR: false,
    maximumPotentialEDR: 1.0,
    currentHeadroom: 1.0,
    scale: 1.0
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
      scale: Double(screen.backingScaleFactor)
    )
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
  /// Decides the configuration. HLG is only converted to PQ after sample
  /// validation; the first version maps HLG to SDR.
  static func decide(
    display: DisplayCapability,
    source: SourceColorMetadata,
    intent: ColorIntent,
    hlgValidated: Bool
  ) -> DisplayColorConfiguration {
    let forceSdr = intent.forceSdr || intent.range == "forceSdr"
    if forceSdr || !display.hasEDR {
      return .sdr
    }
    if intent.range == "preferHdr" || intent.range == "auto" {
      // macOS Core Animation does not expand PQ-tagged IOSurface contents into
      // EDR headroom: the compositor shows PQ values as-is, so the picture
      // stays in the SDR range. Render linear light (PQ EOTF applied by mpv,
      // normalized to `target-peak`) into an extended-linear surface instead;
      // the system passes those 16-bit float values through 1:1 up to the
      // display's EDR headroom.
      if source.isPQ && source.isBT2020 {
        return DisplayColorConfiguration(
          targetPrimaries: "bt.2020",
          targetTransfer: "linear",
          edr: true,
          layerColorSpace: "extendedLinearSRGB",
          disableAutoICC: true,
          targetPeak: "1000"
        )
      }
      if source.isPQ && source.isDisplayP3 {
        return DisplayColorConfiguration(
          targetPrimaries: "display-p3",
          targetTransfer: "linear",
          edr: true,
          layerColorSpace: "extendedLinearDisplayP3",
          disableAutoICC: true,
          targetPeak: "1000"
        )
      }
      if source.transfer == "hlg" && source.isBT2020 && hlgValidated {
        return DisplayColorConfiguration(
          targetPrimaries: "bt.2020",
          targetTransfer: "linear",
          edr: true,
          layerColorSpace: "extendedLinearSRGB",
          disableAutoICC: true,
          targetPeak: "1000"
        )
      }
    }
    return .sdr
  }

  /// Builds the layer color space for a configuration label.
  static func layerColorSpace(for label: String) -> CGColorSpace? {
    switch label {
    case "extendedLinearSRGB":
      return CGColorSpace(name: CGColorSpace.extendedLinearSRGB) ?? CGColorSpace(name: CGColorSpace.sRGB)
    case "extendedLinearDisplayP3":
      return CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) ?? CGColorSpace(name: CGColorSpace.sRGB)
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
      // Keep libplacebo's automatic tone mapping untouched; HDR output is
      // direct (no SDR mapping). The explicit peak sets the linear surface
      // normalization (values above 1.0 carry real EDR headroom).
      _ = MpvBridge.setString(mpv, "hdr-compute-peak", "no")
      _ = MpvBridge.setString(mpv, "target-peak", configuration.targetPeak ?? "auto")
    } else {
      _ = MpvBridge.setString(mpv, "hdr-compute-peak", "no")
      _ = MpvBridge.setString(mpv, "tone-mapping", "auto")
      _ = MpvBridge.setString(mpv, "target-peak", "auto")
    }
    return ok
  }
}
