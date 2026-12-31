/// This file is a part of media_kit (https://github.com/media-kit/media-kit).
///
/// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
/// All rights reserved.
/// Use of this source code is governed by MIT license that can be found in the LICENSE file.

/// Native composition host public API (macOS and Windows).
///
/// This library is a stable public entry point: applications must not import
/// `package:media_kit_video/src/` directly.
library;

export 'package:media_kit_video/src/native_composition/composition_platform.dart'
    show
        ChannelCompositionCommands,
        CompositionCommands,
        CompositionEvents,
        CompositionPlatformCapabilities,
        EventChannelCompositionEvents,
        MethodChannelCompositionCommands,
        NativeVideoHost;
export 'package:media_kit_video/src/native_composition/composition_protocol.dart';
export 'package:media_kit_video/src/native_composition/native_composition_controller.dart';
export 'package:media_kit_video/src/native_composition/native_playback_view.dart';
export 'package:media_kit_video/src/native_composition/windows_overlay_channel.dart';
