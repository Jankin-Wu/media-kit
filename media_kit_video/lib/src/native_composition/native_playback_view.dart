/// This file is a part of media_kit (https://github.com/media-kit/media-kit).
///
/// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
/// All rights reserved.
/// Use of this source code is governed by MIT license that can be found in the LICENSE file.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show PlatformViewHitTestBehavior;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'package:media_kit_video/src/native_composition/composition_protocol.dart';
import 'package:media_kit_video/src/native_composition/native_composition_controller.dart';
import 'package:media_kit_video/src/native_composition/windows_overlay_channel.dart';
import 'package:media_kit_video/src/video/video_texture.dart';
import 'package:media_kit_video/src/video_controller/video_controller.dart';

/// Describes which host a [NativePlaybackView] is currently showing.
enum PlaybackViewHost { native, texture, placeholder }

/// Stable video output surface shared by the native composition host and the
/// legacy texture path.
///
/// * While the native host is initializing or active on macOS, the widget
///   mounts one `AppKitView` keyed by the controller's stable `hostId`.
/// * When the controller falls back to (or was created for) the texture path,
///   the widget mounts the regular [Video] widget with the controller's
///   internal [VideoController], so existing texture behavior is unchanged.
/// * On every other platform or when the native host is unavailable, only the
///   texture [Video] is used.
///
/// Layout changes never alter the platform view's `creationParams`: the
/// viewport is pushed through [NativeCompositionController.setViewport] and the
/// native side computes geometry from its real bounds.
class NativePlaybackView extends StatefulWidget {
  /// Controller that owns the single video output for the Player.
  final NativeCompositionController controller;

  /// Optional viewport hint. When null the native view derives its size from
  /// the real bounds of the platform view.
  final CompositionViewport? viewport;

  /// Video controls builder forwarded to the texture-path [Video].
  final VideoControlsBuilder? controls;

  /// Fit used by the texture-path [Video]. The native path computes fit on the
  /// native side from [viewport].
  final BoxFit textureFit;

  /// Background fill used before a frame is available.
  final Color fill;

  /// Whether this view is currently visible and expected to draw. Hidden
  /// views do not push viewport updates.
  final bool visible;

  const NativePlaybackView({
    super.key,
    required this.controller,
    this.viewport,
    this.controls,
    this.textureFit = BoxFit.contain,
    this.fill = const Color(0xFF000000),
    this.visible = true,
  });

  @override
  State<NativePlaybackView> createState() => _NativePlaybackViewState();
}

class _NativePlaybackViewState extends State<NativePlaybackView> {
  @override
  void initState() {
    super.initState();
    _pushViewport();
  }

  @override
  void didUpdateWidget(NativePlaybackView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.viewport != widget.viewport ||
        oldWidget.visible != widget.visible ||
        oldWidget.controller != widget.controller) {
      _pushViewport();
    }
  }

  void _pushViewport() {
    final viewport = widget.viewport;
    if (!widget.visible || viewport == null) return;
    widget.controller.setViewport(viewport);
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<CompositionStatus>(
      valueListenable: widget.controller.status,
      builder: (context, status, _) {
        final host = _resolveHost(status);
        switch (host) {
          case PlaybackViewHost.native:
            if (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows) {
              return _WindowsNativeOverlaySurface(
                controller: widget.controller,
                visible: widget.visible,
              );
            }
            return _NativeHostView(controller: widget.controller);
          case PlaybackViewHost.texture:
            if (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows) {
              return ValueListenableBuilder<VideoController?>(
                valueListenable:
                    widget.controller.textureFallbackVideoController,
                builder: (context, vc, _) {
                  if (vc == null) {
                    return ColoredBox(color: widget.fill);
                  }
                  return Video(
                    key: const ValueKey<String>(
                      'native-composition-texture-video',
                    ),
                    controller: vc,
                    fit: widget.textureFit,
                    fill: widget.fill,
                    controls: widget.controls,
                  );
                },
              );
            }
            return Video(
              key: const ValueKey<String>('native-composition-texture-video'),
              controller: widget.controller.videoController,
              fit: widget.textureFit,
              fill: widget.fill,
              controls: widget.controls,
            );
          case PlaybackViewHost.placeholder:
            return ColoredBox(color: widget.fill);
        }
      },
    );
  }

  PlaybackViewHost _resolveHost(CompositionStatus status) {
    switch (status.state) {
      case NativeCompositionState.initializing:
        // Mount the native host immediately: the controller created a stable
        // hostId synchronously and the view may be created before or after
        // `prepare` without ordering requirements.
        return PlaybackViewHost.native;
      case NativeCompositionState.nativeReady:
        return PlaybackViewHost.native;
      case NativeCompositionState.textureFallback:
        return PlaybackViewHost.texture;
      case NativeCompositionState.unavailable:
        return PlaybackViewHost.placeholder;
    }
  }
}

/// AppKit platform view for the native composition host. The creation
/// parameters only carry `{v, hostId}`; they never change for this key.
class _NativeHostView extends StatelessWidget {
  const _NativeHostView({required this.controller});

  final NativeCompositionController controller;

  @override
  Widget build(BuildContext context) {
    return AppKitView(
      key: ValueKey<String>(controller.hostId),
      viewType: kNativeCompositionViewType,
      layoutDirection: Directionality.maybeOf(context) ?? TextDirection.ltr,
      creationParams: <String, Object?>{
        'v': kNativeCompositionProtocolVersion,
        'hostId': controller.hostId,
      },
      creationParamsCodec: const StandardMessageCodec(),
      // The native view holds only video + danmaku + subtitles and passes
      // pointer input through to Flutter, which owns the interaction UI.
      hitTestBehavior: PlatformViewHitTestBehavior.transparent,
    );
  }
}

/// Transparent Flutter surface for the Windows top-level underlay popup.
///
/// Video, native danmaku and native subtitles render into a top-level
/// WS_POPUP window placed directly below the host top-level window in global
/// Z order. Flutter leaves this exact real rect fully transparent (alpha=0)
/// so the underlay shows through, while controls, icons and dialogs painted
/// above the background stay visible. Pointer input stays on Flutter because
/// the underlay HWND is HTTRANSPARENT and sits below the host. Real bounds are
/// pushed as logical DIPs to `windows_overlay/v1` `setOverlayFrame` and shared
/// with the app background painter via `overlayFrameInViewDips`.
class _WindowsNativeOverlaySurface extends StatefulWidget {
  const _WindowsNativeOverlaySurface({
    required this.controller,
    required this.visible,
  });

  final NativeCompositionController controller;
  final bool visible;

  @override
  State<_WindowsNativeOverlaySurface> createState() =>
      _WindowsNativeOverlaySurfaceState();
}

class _WindowsNativeOverlaySurfaceState
    extends State<_WindowsNativeOverlaySurface>
    with WidgetsBindingObserver {
  final GlobalKey _boxKey = GlobalKey();
  Rect? _lastSentRect;
  bool _lastVisible = false;
  bool _frameReportScheduled = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scheduleFrameReport();
  }

  @override
  void didUpdateWidget(covariant _WindowsNativeOverlaySurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.visible != widget.visible ||
        oldWidget.controller != widget.controller) {
      _scheduleFrameReport();
    }
  }

  @override
  void didChangeMetrics() {
    _scheduleFrameReport();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    WindowsOverlayBridge.instance.overlayFrameInViewDips.value = null;
    _lastSentRect = null;
    unawaited(
      WindowsOverlayBridge.instance.setOverlayFrame(
        hostId: widget.controller.hostId,
        frameInViewDips: Rect.zero,
      ),
    );
    super.dispose();
  }

  void _scheduleFrameReport() {
    if (_frameReportScheduled) return;
    _frameReportScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _frameReportScheduled = false;
      _reportFrame();
    });
  }

  void _reportFrame() {
    if (!mounted) return;
    final bridge = WindowsOverlayBridge.instance;
    final box =
        _boxKey.currentContext?.findRenderObject() as RenderBox?;
    Rect rect = Rect.zero;
    if (widget.visible && box != null && box.attached && box.hasSize) {
      final Size size = box.size;
      if (size.width > 0.5 && size.height > 0.5) {
        // Root view space matches ClientToScreen(flutterViewHwnd) + dip*scale
        // used by the native underlay popup placement.
        final transform = box.getTransformTo(null);
        rect = MatrixUtils.transformRect(transform, Offset.zero & size);
      }
    }
    if (!rect.isFinite || rect.width <= 0.5 || rect.height <= 0.5) {
      rect = Rect.zero;
    }
    final bool visibleNow = rect != Rect.zero;
    final Rect? last = _lastSentRect;
    final bool unchanged = last != null &&
        _lastVisible == visibleNow &&
        (last.left - rect.left).abs() < 0.25 &&
        (last.top - rect.top).abs() < 0.25 &&
        (last.width - rect.width).abs() < 0.25 &&
        (last.height - rect.height).abs() < 0.25;
    if (unchanged) return;
    _lastSentRect = rect;
    _lastVisible = visibleNow;
    bridge.overlayFrameInViewDips.value = visibleNow ? rect : null;
    unawaited(
      bridge.setOverlayFrame(
        hostId: widget.controller.hostId,
        frameInViewDips: rect,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    _scheduleFrameReport();
    return SizedBox.expand(
      key: _boxKey,
      child: const ColoredBox(color: Color(0x00000000)),
    );
  }
}
