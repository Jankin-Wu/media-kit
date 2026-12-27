import FlutterMacOS
import Foundation

/// Registers the macOS-only native composition host with a Flutter engine.
///
/// Called from `MediaKitVideoPlugin.register(with:)` under
/// `#elseif canImport(FlutterMacOS)` so iOS keeps its existing behavior.
enum CompositionPluginRegistration {
  /// Per-engine registries keyed by engine identifier, so repeated
  /// registrations (hot restart) do not create duplicate channels.
  private static var registries: [Int64: CompositionRegistry] = [:]

  static func register(with registrar: FlutterPluginRegistrar) {
    let engineId = registrar.engineIdentifier
    if let existing = registries[engineId] {
      _ = existing
    }
    let registry = CompositionRegistry(messenger: registrar.messenger)
    registry.register()

    let factory = PlaybackViewFactory(registry: registry)
    registrar.register(factory, withId: CompositionProtocol.viewType)
    registries[engineId] = registry
  }
}
