/// This file is a part of media_kit (https://github.com/media-kit/media-kit).
///
/// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
/// All rights reserved.
/// Use of this source code is governed by MIT license that can be found in the LICENSE file.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'package:media_kit_video/src/native_composition/composition_protocol.dart';
import 'package:media_kit_video/src/video_controller/platform_video_controller.dart';

/// Default command channel implementation backed by a `MethodChannel`.
class MethodChannelCompositionCommands implements CompositionCommands {
  MethodChannelCompositionCommands(this.channel);

  final MethodChannel channel;

  @override
  Future<Object?> invoke(String method, [Object? arguments]) {
    return channel.invokeMethod<Object?>(method, arguments);
  }
}

/// Command transport that prefers the shared `/commands` channel and falls
/// back to the per-host `.../commands/<hostId>` channel when a host bridge
/// only listens on the per-host name. The choice is remembered after the
/// first successful call.
class ChannelCompositionCommands implements CompositionCommands {
  ChannelCompositionCommands({
    required String hostId,
    MethodChannel? sharedChannel,
    MethodChannel? perHostChannel,
  }) : _shared =
           sharedChannel ??
           const MethodChannel(kNativeCompositionCommandsChannel),
       _perHost =
           perHostChannel ??
           MethodChannel('$kNativeCompositionChannelPrefix/commands/$hostId');

  final MethodChannel _shared;
  final MethodChannel _perHost;
  bool _usePerHost = false;
  bool _resolved = false;

  @override
  Future<Object?> invoke(String method, [Object? arguments]) {
    if (_usePerHost) {
      return _perHost.invokeMethod<Object?>(method, arguments);
    }
    return _shared
        .invokeMethod<Object?>(method, arguments)
        .then(
          (value) {
            _resolved = true;
            return value;
          },
          onError: (Object error) {
            if (error is MissingPluginException && !_resolved) {
              _usePerHost = true;
              _resolved = true;
              return _perHost.invokeMethod<Object?>(method, arguments);
            }
            throw error;
          },
        );
  }
}

/// Default event stream implementation backed by an `EventChannel`.
///
/// The event channel is shared by every composition host on one Flutter
/// engine, but Flutter engines only deliver event-channel messages to a single
/// listener per channel name. [EventChannelCompositionEvents] therefore
/// exposes one lazily-created broadcast stream; every controller filters by
/// its own `hostId`.
class EventChannelCompositionEvents implements CompositionEvents {
  EventChannelCompositionEvents(this.channel);

  final EventChannel channel;

  static Stream<Object?>? _sharedStream;

  @override
  Stream<Object?> get stream {
    return _sharedStream ??= channel
        .receiveBroadcastStream()
        .asBroadcastStream();
  }

  /// Resets the shared stream; test-only.
  @visibleForTesting
  static void resetForTesting() {
    _sharedStream = null;
  }
}

/// Composition video host used as the [PlatformVideoController] for a
/// [VideoController] created by [NativeCompositionController].
///
/// It never creates a second native render context: the texture path, if used
/// as fallback, is the existing [Video] widget driven by the same
/// [VideoController]. Its `id`/`rect` stay empty, and
/// `waitUntilFirstFrameRendered` follows the composition host's readiness,
/// which itself never waits for the native context to be created.
class NativeVideoHost extends PlatformVideoController {
  NativeVideoHost(super.player, super.configuration);

  /// Attaches the composition host's readiness future. Once it completes the
  /// legacy first-frame completer completes too, breaking the initialization
  /// dependency cycle: `Player.open`/`dispose` wait on this completer while
  /// the composition host never waits on `open`.
  void attachReadiness(Future<Object?> readiness) {
    unawaited(_wireReadiness(readiness));
  }

  Future<void> _wireReadiness(Future<Object?> readiness) async {
    try {
      await readiness;
    } catch (_) {
      // Readiness failures fall back to the texture path; the legacy
      // first-frame future then completes when the texture renders.
      return;
    }
    if (!waitUntilFirstFrameRenderedCompleter.isCompleted) {
      waitUntilFirstFrameRenderedCompleter.complete();
    }
  }

  @override
  Future<void> setSize({int? width, int? height}) async {}

  @override
  void dispose() {
    if (!waitUntilFirstFrameRenderedCompleter.isCompleted) {
      waitUntilFirstFrameRenderedCompleter.complete();
    }
    super.dispose();
  }
}

/// Transport used to send versioned command envelopes to the native side.
abstract class CompositionCommands {
  Future<Object?> invoke(String method, [Object? arguments]);
}

/// Transport used to receive versioned event envelopes from the native side.
abstract class CompositionEvents {
  Stream<Object?> get stream;
}

/// Helpers describing whether a native composition host can be used on the
/// current platform and what the current host reports as capabilities.
abstract class CompositionPlatformCapabilities {
  /// Whether the current platform has a native composition backend. The first
  /// release only ships a macOS backend; other platforms use the texture
  /// adapter.
  static bool get supportsNative =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.windows);

  /// Whether the running OS can host the macOS AppKit platform view.
  static bool get supportsAppKitView =>
      supportsNative && defaultTargetPlatform == TargetPlatform.macOS;

  /// Resolves support for callers that need an injectable value (tests).
  ///
  /// When [platformOverride] is provided it replaces [supportsNative] and is
  /// not narrowed by the OS check; otherwise the default runtime check is
  /// used.
  static bool resolveSupport({bool? platformOverride}) =>
      platformOverride ?? supportsNative;
}
