import Foundation

/// Wire protocol helpers for the native composition host.
///
/// Channel prefix: `com.alexmercerind/media_kit_video/composition/v1`.
/// Commands are versioned envelopes `{v, hostId, bindingId, outputEpoch, ...
/// mediaGen, timelineGen, seq, op, payload}`. Events mirror the envelope with
/// `eventSeq` and `op` (plus the legacy `event` key for compatibility).
enum CompositionProtocol {
  static let version = 1
  static let channelPrefix = "com.alexmercerind/media_kit_video/composition/v1"
  static let commandsChannel = "\(channelPrefix)/commands"
  static let eventsChannel = "\(channelPrefix)/events"
  static let viewType = "\(channelPrefix)/view"
  static let commandsChannelPrefix = "\(channelPrefix)/commands/"

  /// Creates the per-host command channel name used by some host bridges.
  static func commandsChannel(hostId: String) -> String {
    "\(commandsChannelPrefix)\(hostId)"
  }
}

/// Error codes that can be transported through `FlutterError`.
enum CompositionErrorCode: String {
  case unavailable
  case unsupportedVersion
  case invalidArgument
  case stale
  case busy
  case failed
  case cancelled
  case unsupportedRenderer
  case rendererSelectionUnavailable
}

struct CompositionFailure: Error {
  let code: CompositionErrorCode
  let message: String

  static func invalid(_ message: String) -> CompositionFailure {
    CompositionFailure(code: .invalidArgument, message: message)
  }

  static func stale(_ message: String) -> CompositionFailure {
    CompositionFailure(code: .stale, message: message)
  }

  static func busy(_ message: String) -> CompositionFailure {
    CompositionFailure(code: .busy, message: message)
  }
}

/// Tolerant decoders for values coming from `StandardMessageCodec`.
enum CompositionWire {
  static func dictionary(_ raw: Any?) -> [String: Any] {
    if let dict = raw as? [String: Any] {
      return dict
    }
    if let dict = raw as? [AnyHashable: Any] {
      var result: [String: Any] = [:]
      for (key, value) in dict {
        if let key = key as? String {
          result[key] = value
        }
      }
      return result
    }
    return [:]
  }

  static func payload(_ raw: Any?) -> [String: Any] {
    let dict = dictionary(raw)
    if let payload = dict["payload"] as? [String: Any] {
      return payload
    }
    if let payload = dict["payload"] as? [AnyHashable: Any] {
      return dictionary(payload)
    }
    return dict
  }

  static func string(_ raw: Any?) -> String? {
    raw as? String
  }

  /// Integer with type and range validation. Accepts NSNumber-backed ints and
  /// whole doubles, rejecting booleans, fractions and out-of-range values.
  static func int(_ raw: Any?, min: Int64 = Int64.min, max: Int64 = Int64.max) -> Int64? {
    guard let number = raw as? NSNumber else {
      if let value = raw as? Int {
        return value >= min && value <= max ? Int64(value) : nil
      }
      if let value = raw as? Int64 {
        return value >= min && value <= max ? value : nil
      }
      return nil
    }
    if CFGetTypeID(number) == CFBooleanGetTypeID() {
      return nil
    }
    let doubleValue = number.doubleValue
    if !doubleValue.isFinite || doubleValue != doubleValue.rounded(.towardZero) {
      return nil
    }
    if doubleValue < Double(min) || doubleValue > Double(max) {
      return nil
    }
    return number.int64Value
  }

  static func double(_ raw: Any?) -> Double? {
    guard let number = raw as? NSNumber else {
      if let value = raw as? Double { return value.isFinite ? value : nil }
      return nil
    }
    if CFGetTypeID(number) == CFBooleanGetTypeID() {
      return nil
    }
    let value = number.doubleValue
    return value.isFinite ? value : nil
  }

  static func bool(_ raw: Any?) -> Bool? {
    guard let number = raw as? NSNumber else {
      return raw as? Bool
    }
    if CFGetTypeID(number) == CFBooleanGetTypeID() {
      return number.boolValue
    }
    return nil
  }
}
