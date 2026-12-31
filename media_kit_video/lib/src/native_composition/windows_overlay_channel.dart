/// This file is a part of media_kit (https://github.com/media-kit/media-kit).
///
/// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
/// All rights reserved.
/// Use of this source code is governed by MIT license that can be found in the
/// LICENSE file.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Dart client for the Windows native overlay helper channel
/// (`.../windows_overlay/v1`), used to keep the top-level WS_POPUP underlay HWND
/// aligned with Flutter's video layout and to control the shared blur preview
/// texture.
class WindowsOverlayBridge {
  WindowsOverlayBridge({MethodChannel? channel})
    : _channel =
          channel ??
          const MethodChannel(
            'com.alexmercerind/media_kit_video/windows_overlay/v1',
          );

  static final WindowsOverlayBridge instance = WindowsOverlayBridge();

  final MethodChannel _channel;

  /// Latest visible video surface rect in Flutter view logical DIPs reported
  /// by the Windows native overlay surface, or null when the native underlay
  /// surface is not mounted/visible. The app uses this same rect to cut its
  /// alpha=0 background hole so Dart cutout and native popup placement share
  /// one exact geometry source.
  final ValueNotifier<Rect?> overlayFrameInViewDips =
      ValueNotifier<Rect?>(null);

  static bool get isSupportedPlatform =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  Future<void> setOverlayFrame({
    required String hostId,
    required Rect frameInViewDips,
  }) async {
    try {
      await _channel.invokeMethod<Object?>('setOverlayFrame', <String, Object?>{
        'hostId': hostId,
        'left': frameInViewDips.left,
        'top': frameInViewDips.top,
        'width': frameInViewDips.width,
        'height': frameInViewDips.height,
      });
    } on MissingPluginException {
      // Plugin not present (e.g. widget tests).
    } on PlatformException {
      // Ignore transient channel teardown errors.
    }
  }

  /// Returns the external texture id carrying the blur preview frames, or
  /// null when unavailable.
  Future<int?> setBlurPreviewEnabled({
    required String hostId,
    required bool enabled,
  }) async {
    try {
      final Object? raw = await _channel.invokeMethod<Object?>(
        'setBlurPreviewEnabled',
        <String, Object?>{'hostId': hostId, 'enabled': enabled},
      );
      if (raw is Map && raw['textureId'] is num) {
        final int id = (raw['textureId'] as num).toInt();
        return id >= 0 ? id : null;
      }
      return null;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  Future<int?> getBlurPreviewTextureId({required String hostId}) async {
    try {
      final Object? raw = await _channel.invokeMethod<Object?>(
        'getBlurPreviewTextureId',
        <String, Object?>{'hostId': hostId},
      );
      if (raw is Map && raw['textureId'] is num) {
        final int id = (raw['textureId'] as num).toInt();
        return id >= 0 ? id : null;
      }
      return null;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  Future<Map<String, Object?>> getDiagnostics({String? hostId}) async {
    try {
      final Object? raw = await _channel.invokeMethod<Object?>(
        'getDiagnostics',
        <String, Object?>{if (hostId != null) 'hostId': hostId},
      );
      if (raw is Map) {
        return raw.map((key, value) => MapEntry(key.toString(), value));
      }
    } on PlatformException {
      // Fall through to empty map.
    } on MissingPluginException {
      // Fall through to empty map.
    }
    return <String, Object?>{};
  }
}
