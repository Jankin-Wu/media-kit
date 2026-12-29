/// This file is a part of media_kit (https://github.com/media-kit/media-kit).
///
/// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
/// All rights reserved.
/// Use of this source code is governed by MIT license that can be found in the LICENSE file.
import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart';

/// Version of the native composition protocol. Bumped only on breaking
/// changes; unknown native versions disable the native path.
const int kNativeCompositionProtocolVersion = 1;

/// Channel prefix shared with the native implementation.
const String kNativeCompositionChannelPrefix =
    'com.alexmercerind/media_kit_video/composition/v1';

/// MethodChannel used for versioned command envelopes.
const String kNativeCompositionCommandsChannel =
    '$kNativeCompositionChannelPrefix/commands';

/// EventChannel used for versioned event envelopes.
const String kNativeCompositionEventsChannel =
    '$kNativeCompositionChannelPrefix/events';

/// Platform view factory id for the native playback host.
const String kNativeCompositionViewType =
    '$kNativeCompositionChannelPrefix/view';

/// Retry cadence for the binding handshake events on older Flutter engines.
const Duration kNativeCompositionBindingPollInterval = Duration(
  milliseconds: 100,
);

/// Presentation preference for the composition host. The first macOS release
/// only implements [auto] and [nativePreferred]; [textureOnly] always keeps
/// the existing texture path.
enum NativeCompositionPresentation { auto, nativePreferred, textureOnly }

/// Requested libmpv renderer. [auto] tries `gpu-next` first and then the
/// legacy `gpu` renderer in a documented order.
enum NativeCompositionRenderer { auto, gpuNext, gpu }

/// Requested render API. The first macOS release only accepts OpenGL.
enum NativeCompositionGraphics { auto, openGL, d3d11, software }

/// Requested output color range/transfer policy.
enum NativeCompositionColorRange { auto, forceSdr, preferHdr }

/// How the content is fitted into the viewport.
enum NativeCompositionFit { contain, cover, fill }

/// Stable string encoding for protocol enums (never Dart ordinals).
extension NativeCompositionWireNames on Enum {
  /// Wire value sent to the native implementation.
  String get wireName => name;
}

/// Decodes a stable wire string; returns [fallback] for unknown values.
T _decodeEnum<T extends Enum>(
  List<T> values,
  Object? raw,
  T fallback,
) {
  if (raw is String) {
    for (final value in values) {
      if (value.name == raw) return value;
    }
  }
  return fallback;
}

/// Outcome of the asynchronous native context setup. `ready` means the native
/// context is attached; it never implies that a media frame was drawn.
enum NativeCompositionReadyOutcome {
  nativeReady,
  textureReady,
  failed,
  cancelled,
}

/// Coarse lifecycle state reported by [NativeCompositionController.status].
enum NativeCompositionState {
  initializing,
  nativeReady,
  textureFallback,
  unavailable,
}

/// Per-media first-frame outcome. Each media generation has its own one-shot,
/// replayable result.
enum NativeCompositionFirstFrameOutcome {
  submitted,
  superseded,
  failed,
  cancelled,
}

/// Classification of a composition command's confirmation. `accepted` only
/// means the native side received the command.
enum NativeCompositionAck { accepted, stale, invalid, busy }

/// Evidence level for a committed first frame. Without a display scan feedback
/// the native side only reports [submitted].
enum NativeCompositionFrameEvidence { submitted, displayed }

/// Evidence level for one capability clause. Unconfirmed values stay
/// [unknown]; HDR is never claimed without [validated].
enum NativeCompositionCapabilityEvidence {
  unknown,
  compiled,
  initialized,
  validated,
}

/// Options passed to `NativeCompositionController.create`.
@immutable
class CompositionOptions {
  final NativeCompositionPresentation presentation;
  final NativeCompositionRenderer renderer;
  final NativeCompositionGraphics graphics;
  final NativeCompositionColorRange range;

  /// Whether the host may fall back to the existing texture output path when
  /// the native host is unavailable.
  final bool allowTextureFallback;

  /// Whether `auto` may explicitly retry once with the legacy `gpu` renderer
  /// after a `gpu-next` creation failure.
  final bool allowGpuRendererRetry;

  /// Timeout for the binding handshake, measured from [NativePlaybackView]
  /// being mounted. Inject a shorter value in tests.
  final Duration bindingTimeout;

  /// Test-only override for whether this platform supports the native host.
  /// When null the runtime platform check is used.
  final bool? platformSupportOverride;

  const CompositionOptions({
    this.presentation = NativeCompositionPresentation.auto,
    this.renderer = NativeCompositionRenderer.auto,
    this.graphics = NativeCompositionGraphics.openGL,
    this.range = NativeCompositionColorRange.auto,
    this.allowTextureFallback = true,
    this.allowGpuRendererRetry = true,
    this.bindingTimeout = const Duration(seconds: 3),
    this.platformSupportOverride,
  });

  /// Stable string map sent in the `prepare` envelope.
  Map<String, Object?> toWire() => <String, Object?>{
        'presentation': presentation.name,
        'renderer': renderer.name,
        'graphics': graphics.name,
        'range': range.name,
        'allowTextureFallback': allowTextureFallback,
        'allowGpuRendererRetry': allowGpuRendererRetry,
      };

  CompositionOptions copyWith({
    NativeCompositionPresentation? presentation,
    NativeCompositionRenderer? renderer,
    NativeCompositionGraphics? graphics,
    NativeCompositionColorRange? range,
    bool? allowTextureFallback,
    bool? allowGpuRendererRetry,
    Duration? bindingTimeout,
    bool? platformSupportOverride,
  }) {
    return CompositionOptions(
      presentation: presentation ?? this.presentation,
      renderer: renderer ?? this.renderer,
      graphics: graphics ?? this.graphics,
      range: range ?? this.range,
      allowTextureFallback: allowTextureFallback ?? this.allowTextureFallback,
      allowGpuRendererRetry:
          allowGpuRendererRetry ?? this.allowGpuRendererRetry,
      bindingTimeout: bindingTimeout ?? this.bindingTimeout,
      platformSupportOverride:
          platformSupportOverride ?? this.platformSupportOverride,
    );
  }
}

/// Result of the asynchronous readiness handshake.
@immutable
class ReadyResult {
  final NativeCompositionReadyOutcome outcome;

  /// Log-safe reason; never contains URLs, headers or handles.
  final String? reason;

  /// Binding identifier returned by the native `prepare` command.
  final int? bindingId;

  /// Output epoch assigned when the native context is created.
  final int? outputEpoch;

  const ReadyResult(
    this.outcome, {
    this.reason,
    this.bindingId,
    this.outputEpoch,
  });

  /// Whether the native composition context is attached.
  bool get isNativeReady =>
      outcome == NativeCompositionReadyOutcome.nativeReady;

  /// Whether the controller fell back to the texture path.
  bool get isTextureReady =>
      outcome == NativeCompositionReadyOutcome.textureReady;

  /// Whether setup failed.
  bool get isFailed => outcome == NativeCompositionReadyOutcome.failed;

  /// Whether setup was cancelled by dispose or a newer attempt.
  bool get isCancelled => outcome == NativeCompositionReadyOutcome.cancelled;

  @override
  String toString() => 'ReadyResult(${outcome.name}'
      '${reason == null ? '' : ', reason: $reason'}'
      '${bindingId == null ? '' : ', bindingId: $bindingId'}'
      '${outputEpoch == null ? '' : ', outputEpoch: $outputEpoch'})';
}

/// Result of waiting for one media generation's first committed frame.
@immutable
class FirstFrameResult {
  final NativeCompositionFirstFrameOutcome outcome;
  final NativeCompositionFrameEvidence evidence;
  final String? renderer;
  final int? colorRevision;
  final int? widthPx;
  final int? heightPx;
  final String? reason;

  const FirstFrameResult({
    required this.outcome,
    this.evidence = NativeCompositionFrameEvidence.submitted,
    this.renderer,
    this.colorRevision,
    this.widthPx,
    this.heightPx,
    this.reason,
  });

  /// Whether a frame was committed (`submitted` or `displayed`).
  bool get isSubmitted =>
      outcome == NativeCompositionFirstFrameOutcome.submitted;

  @override
  String toString() => 'FirstFrameResult(${outcome.name}, '
      'evidence: ${evidence.name}'
      '${renderer == null ? '' : ', renderer: $renderer'}'
      '${colorRevision == null ? '' : ', colorRevision: $colorRevision'}'
      '${widthPx == null ? '' : ', widthPx: $widthPx'}'
      '${heightPx == null ? '' : ', heightPx: $heightPx'}'
      '${reason == null ? '' : ', reason: $reason'})';
}

/// Layout intent for the native video surface. Coordinates are logical points
/// with a top-left origin; the native side computes physical pixels from the
/// real NSView bounds.
@immutable
class CompositionViewport {
  /// Hint size in logical points. Zero means "derive from the native view".
  final double width;
  final double height;

  /// Fit strategy.
  final NativeCompositionFit fit;

  /// Target content aspect ratio (width / height). When null the plugin uses
  /// the decoded video's display aspect ratio.
  final double? aspectOverride;

  /// Safe insets that overlays must keep clear of, in logical points.
  final double safeTop;
  final double safeRight;
  final double safeBottom;
  final double safeLeft;

  const CompositionViewport({
    this.width = 0,
    this.height = 0,
    this.fit = NativeCompositionFit.contain,
    this.aspectOverride,
    this.safeTop = 0,
    this.safeRight = 0,
    this.safeBottom = 0,
    this.safeLeft = 0,
  });

  CompositionViewport copyWith({
    double? width,
    double? height,
    NativeCompositionFit? fit,
    double? aspectOverride,
    bool clearAspect = false,
    double? safeTop,
    double? safeRight,
    double? safeBottom,
    double? safeLeft,
  }) {
    return CompositionViewport(
      width: width ?? this.width,
      height: height ?? this.height,
      fit: fit ?? this.fit,
      aspectOverride:
          clearAspect ? null : (aspectOverride ?? this.aspectOverride),
      safeTop: safeTop ?? this.safeTop,
      safeRight: safeRight ?? this.safeRight,
      safeBottom: safeBottom ?? this.safeBottom,
      safeLeft: safeLeft ?? this.safeLeft,
    );
  }

  Map<String, Object?> toWire() => <String, Object?>{
        'fit': fit.name,
        'aspectOverride': aspectOverride,
        'safeInsets': <String, Object?>{
          'top': safeTop,
          'right': safeRight,
          'bottom': safeBottom,
          'left': safeLeft,
        },
      };

  @override
  bool operator ==(Object other) =>
      other is CompositionViewport &&
      other.width == width &&
      other.height == height &&
      other.fit == fit &&
      other.aspectOverride == aspectOverride &&
      other.safeTop == safeTop &&
      other.safeRight == safeRight &&
      other.safeBottom == safeBottom &&
      other.safeLeft == safeLeft;

  @override
  int get hashCode => Object.hash(
        width,
        height,
        fit,
        aspectOverride,
        safeTop,
        safeRight,
        safeBottom,
        safeLeft,
      );
}

/// Viewer color intent pushed to the native host. The native side decides the
/// actual output configuration from the source metadata, the display's EDR
/// capability and this intent.
@immutable
class ColorIntent {
  final NativeCompositionColorRange range;

  /// True while the player is in picture-in-picture. The first version forces
  /// SDR in PiP regardless of source.
  final bool forceSdr;

  /// Optional source metadata hint, e.g. `pq`, `hlg` or `sdr`.
  final String? sourceTransfer;

  /// Optional source primaries hint, e.g. `bt2020` or `bt709`.
  final String? sourcePrimaries;

  const ColorIntent({
    this.range = NativeCompositionColorRange.auto,
    this.forceSdr = false,
    this.sourceTransfer,
    this.sourcePrimaries,
  });

  Map<String, Object?> toWire() => <String, Object?>{
        'range': range.name,
        'forceSdr': forceSdr,
        'sourceTransfer': sourceTransfer,
        'sourcePrimaries': sourcePrimaries,
      };

  @override
  bool operator ==(Object other) =>
      other is ColorIntent &&
      other.range == range &&
      other.forceSdr == forceSdr &&
      other.sourceTransfer == sourceTransfer &&
      other.sourcePrimaries == sourcePrimaries;

  @override
  int get hashCode =>
      Object.hash(range, forceSdr, sourceTransfer, sourcePrimaries);
}

/// Owner of the subtitle rendering for the current track.
enum SubtitleOwner { mpv, nativeText, flutterText, none }

/// Full subtitle snapshot for the native text layer. Sending an empty
/// [lines] list clears the native layer immediately.
@immutable
class SubtitleSnapshot {
  final SubtitleOwner owner;
  final int trackId;
  final int revision;
  final List<String> lines;
  final String fontFamily;
  final double fontSize;
  final double lineHeight;
  final double bottomInset;
  final double horizontalInset;
  final int textColorArgb;
  final bool visible;

  const SubtitleSnapshot({
    this.owner = SubtitleOwner.nativeText,
    this.trackId = 0,
    this.revision = 0,
    this.lines = const <String>[],
    this.fontFamily = 'PingFang SC',
    this.fontSize = 24,
    this.lineHeight = 1.35,
    this.bottomInset = 40,
    this.horizontalInset = 24,
    this.textColorArgb = 0xFFFFFFFF,
    this.visible = true,
  });

  SubtitleSnapshot copyWith({
    SubtitleOwner? owner,
    int? trackId,
    int? revision,
    List<String>? lines,
    String? fontFamily,
    double? fontSize,
    double? lineHeight,
    double? bottomInset,
    double? horizontalInset,
    int? textColorArgb,
    bool? visible,
  }) {
    return SubtitleSnapshot(
      owner: owner ?? this.owner,
      trackId: trackId ?? this.trackId,
      revision: revision ?? this.revision,
      lines: lines ?? this.lines,
      fontFamily: fontFamily ?? this.fontFamily,
      fontSize: fontSize ?? this.fontSize,
      lineHeight: lineHeight ?? this.lineHeight,
      bottomInset: bottomInset ?? this.bottomInset,
      horizontalInset: horizontalInset ?? this.horizontalInset,
      textColorArgb: textColorArgb ?? this.textColorArgb,
      visible: visible ?? this.visible,
    );
  }

  Map<String, Object?> toWire() => <String, Object?>{
        'owner': owner.name,
        'trackId': trackId,
        'revision': revision,
        'lines': lines,
        'style': <String, Object?>{
          'fontFamily': fontFamily,
          'fontSize': fontSize,
          'lineHeight': lineHeight,
          'bottomInset': bottomInset,
          'horizontalInset': horizontalInset,
          'colorArgb': textColorArgb,
        },
        'visible': visible,
      };

  @override
  bool operator ==(Object other) =>
      other is SubtitleSnapshot &&
      other.owner == owner &&
      other.trackId == trackId &&
      other.revision == revision &&
      listEquals(other.lines, lines) &&
      other.fontFamily == fontFamily &&
      other.fontSize == fontSize &&
      other.lineHeight == lineHeight &&
      other.bottomInset == bottomInset &&
      other.horizontalInset == horizontalInset &&
      other.textColorArgb == textColorArgb &&
      other.visible == visible;

  @override
  int get hashCode => Object.hash(
        owner,
        trackId,
        revision,
        Object.hashAll(lines),
        fontFamily,
        fontSize,
        lineHeight,
        bottomInset,
        horizontalInset,
        textColorArgb,
        visible,
      );
}

/// Danmaku lane placement mode.
enum DanmakuKind { scroll, top, bottom }

/// One danmaku item in protocol form. Times are media microseconds.
@immutable
class DanmakuItem {
  final int id;
  final int startUs;
  final String text;
  final int argb;
  final DanmakuKind kind;

  const DanmakuItem({
    required this.id,
    required this.startUs,
    required this.text,
    required this.argb,
    this.kind = DanmakuKind.scroll,
  });

  Map<String, Object?> toWire() => <String, Object?>{
        'id': id,
        'startUs': startUs,
        'text': text,
        'argb': argb,
        'kind': kind.name,
      };

  @override
  bool operator ==(Object other) =>
      other is DanmakuItem &&
      other.id == id &&
      other.startUs == startUs &&
      other.text == text &&
      other.argb == argb &&
      other.kind == kind;

  @override
  int get hashCode => Object.hash(id, startUs, text, argb, kind);
}

/// One prefetched danmaku window `[fromUs, toUs)`.
@immutable
class DanmakuBatch {
  final int batchId;
  final int fromUs;
  final int toUs;
  final List<DanmakuItem> items;

  const DanmakuBatch({
    required this.batchId,
    required this.fromUs,
    required this.toUs,
    required this.items,
  });

  /// Maximum items allowed in one batch.
  static const int maxItems = 128;

  /// Maximum byte size of one encoded batch.
  static const int maxEncodedBytes = 64 * 1024;

  Map<String, Object?> toWire() => <String, Object?>{
        'batchId': batchId,
        'fromUs': fromUs,
        'toUs': toUs,
        'items': items.map((item) => item.toWire()).toList(),
      };

  /// Coarse validity check matching the native validation rules.
  bool get isValid =>
      batchId >= 0 &&
      toUs >= fromUs &&
      items.length <= maxItems &&
      items.every((item) => item.id >= 0 && item.text.isNotEmpty);
}

/// Playback clock anchor pushed to the native overlay timeline. Times are
/// media microseconds; the native side anchors them to its monotonic clock.
@immutable
class CompositionClock {
  final int positionUs;
  final double rate;
  final bool playing;
  final bool buffering;

  const CompositionClock({
    required this.positionUs,
    this.rate = 1,
    this.playing = false,
    this.buffering = false,
  });

  Map<String, Object?> toWire() => <String, Object?>{
        'positionUs': positionUs,
        'rate': rate,
        'playing': playing,
        'buffering': buffering,
      };

  @override
  bool operator ==(Object other) =>
      other is CompositionClock &&
      other.positionUs == positionUs &&
      other.rate == rate &&
      other.playing == playing &&
      other.buffering == buffering;

  @override
  int get hashCode => Object.hash(positionUs, rate, playing, buffering);
}

/// Native overlay presentation options. Updating them never rebuilds video.
@immutable
class CompositionOverlayOptions {
  final double area;
  final double opacity;
  final String fontFamily;
  final double fontSize;

  /// Wall-clock cross-screen duration in microseconds (frozen on pause/buffer).
  final int durationUs;

  /// Wall-clock static danmaku lifetime in microseconds.
  final int staticDurationUs;

  /// Master visibility switch. Distinct from `opacity == 0`: hiding clears
  /// queued/in-flight danmaku on the host, whereas zero opacity keeps them
  /// advancing invisibly.
  final bool visible;

  const CompositionOverlayOptions({
    this.area = 1.0,
    this.opacity = 1.0,
    this.fontFamily = 'PingFang SC',
    this.fontSize = 20,
    this.durationUs = 10000000,
    this.staticDurationUs = 5000000,
    this.visible = true,
  });

  Map<String, Object?> toWire() => <String, Object?>{
        'area': area,
        'opacity': opacity,
        'font': fontFamily,
        'fontSize': fontSize,
        'durationUs': durationUs,
        'staticDurationUs': staticDurationUs,
        'visible': visible,
      };

  @override
  bool operator ==(Object other) =>
      other is CompositionOverlayOptions &&
      other.area == area &&
      other.opacity == opacity &&
      other.fontFamily == fontFamily &&
      other.fontSize == fontSize &&
      other.durationUs == durationUs &&
      other.staticDurationUs == staticDurationUs &&
      other.visible == visible;

  @override
  int get hashCode => Object.hash(
        area,
        opacity,
        fontFamily,
        fontSize,
        durationUs,
        staticDurationUs,
        visible,
      );
}

/// Composite capability report. Capabilities are reported as a combination
/// rather than as independent lists that callers could cross-multiply.
@immutable
class CompositionCapabilities {
  final bool appKitView;
  final bool openGL;
  final bool gpuNext;
  final bool pq;
  final NativeCompositionCapabilityEvidence evidence;

  const CompositionCapabilities({
    this.appKitView = false,
    this.openGL = false,
    this.gpuNext = false,
    this.pq = false,
    this.evidence = NativeCompositionCapabilityEvidence.unknown,
  });

  Map<String, Object?> toWire() => <String, Object?>{
        'appKitView': appKitView,
        'openGL': openGL,
        'gpuNext': gpuNext,
        'pq': pq,
        'evidence': evidence.name,
      };

  factory CompositionCapabilities.fromWire(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return CompositionCapabilities(
      appKitView: map['appKitView'] == true,
      openGL: map['openGL'] == true,
      gpuNext: map['gpuNext'] == true,
      pq: map['pq'] == true,
      evidence: _decodeEnum(
        NativeCompositionCapabilityEvidence.values,
        map['evidence'],
        NativeCompositionCapabilityEvidence.unknown,
      ),
    );
  }
}

/// Full host status snapshot. Fields that cannot be confirmed stay `null`
/// (`unknown`) instead of reporting a fake HDR configuration.
@immutable
class CompositionStatus {
  final NativeCompositionState state;
  final bool nativeReady;
  final String? requestedRenderer;
  final String? activeRenderer;
  final String? activeHost;
  final String? graphics;
  final String? inputTransfer;
  final String? outputTransfer;
  final String? primaries;
  final String? surfaceFormat;
  final int? displayId;
  final double? headroom;
  final int? colorRevision;
  final String? overlayOwner;
  final String? fallbackReason;
  final CompositionCapabilities capabilities;
  final int? lastEventSeq;
  final int? mediaGen;
  final int? timelineGen;
  final int? outputEpoch;

  const CompositionStatus({
    this.state = NativeCompositionState.initializing,
    this.nativeReady = false,
    this.requestedRenderer,
    this.activeRenderer,
    this.activeHost,
    this.graphics,
    this.inputTransfer,
    this.outputTransfer,
    this.primaries,
    this.surfaceFormat,
    this.displayId,
    this.headroom,
    this.colorRevision,
    this.overlayOwner,
    this.fallbackReason,
    this.capabilities = const CompositionCapabilities(),
    this.lastEventSeq,
    this.mediaGen,
    this.timelineGen,
    this.outputEpoch,
  });

  factory CompositionStatus.fromWire(Object? raw) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    String? str(String key) => map[key] is String ? map[key] as String : null;
    int? integer(String key) {
      final value = map[key];
      if (value is int) return value;
      if (value is num && value == value.roundToDouble()) {
        return value.toInt();
      }
      return null;
    }

    double? real(String key) =>
        map[key] is num ? (map[key] as num).toDouble() : null;

    return CompositionStatus(
      state: _decodeEnum(
        NativeCompositionState.values,
        map['state'],
        NativeCompositionState.initializing,
      ),
      nativeReady: map['nativeReady'] == true,
      requestedRenderer: str('requestedRenderer'),
      activeRenderer: str('activeRenderer'),
      activeHost: str('activeHost'),
      graphics: str('graphics'),
      inputTransfer: str('inputTransfer'),
      outputTransfer: str('outputTransfer'),
      primaries: str('primaries'),
      surfaceFormat: str('surfaceFormat'),
      displayId: integer('displayId'),
      headroom: real('headroom'),
      colorRevision: integer('colorRevision'),
      overlayOwner: str('overlayOwner'),
      fallbackReason: str('fallbackReason'),
      capabilities: CompositionCapabilities.fromWire(map['capabilities']),
      lastEventSeq: integer('lastEventSeq'),
      mediaGen: integer('mediaGen'),
      timelineGen: integer('timelineGen'),
      outputEpoch: integer('outputEpoch'),
    );
  }

  /// Returns a copy with the given fields replaced.
  CompositionStatus copyWith({
    NativeCompositionState? state,
    bool? nativeReady,
    String? requestedRenderer,
    String? activeRenderer,
    String? activeHost,
    String? graphics,
    String? inputTransfer,
    String? outputTransfer,
    String? primaries,
    String? surfaceFormat,
    int? displayId,
    double? headroom,
    int? colorRevision,
    String? overlayOwner,
    String? fallbackReason,
    CompositionCapabilities? capabilities,
    int? lastEventSeq,
    int? mediaGen,
    int? timelineGen,
    int? outputEpoch,
    bool clearFallbackReason = false,
  }) {
    return CompositionStatus(
      state: state ?? this.state,
      nativeReady: nativeReady ?? this.nativeReady,
      requestedRenderer: requestedRenderer ?? this.requestedRenderer,
      activeRenderer: activeRenderer ?? this.activeRenderer,
      activeHost: activeHost ?? this.activeHost,
      graphics: graphics ?? this.graphics,
      inputTransfer: inputTransfer ?? this.inputTransfer,
      outputTransfer: outputTransfer ?? this.outputTransfer,
      primaries: primaries ?? this.primaries,
      surfaceFormat: surfaceFormat ?? this.surfaceFormat,
      displayId: displayId ?? this.displayId,
      headroom: headroom ?? this.headroom,
      colorRevision: colorRevision ?? this.colorRevision,
      overlayOwner: overlayOwner ?? this.overlayOwner,
      fallbackReason:
          clearFallbackReason ? null : (fallbackReason ?? this.fallbackReason),
      capabilities: capabilities ?? this.capabilities,
      lastEventSeq: lastEventSeq ?? this.lastEventSeq,
      mediaGen: mediaGen ?? this.mediaGen,
      timelineGen: timelineGen ?? this.timelineGen,
      outputEpoch: outputEpoch ?? this.outputEpoch,
    );
  }

  @override
  String toString() => 'CompositionStatus(${state.name}, '
      'nativeReady: $nativeReady, '
      'activeRenderer: $activeRenderer, '
      'activeHost: $activeHost, '
      'outputTransfer: $outputTransfer, '
      'primaries: $primaries)';
}

/// Snapshot of the surface geometry, in logical points relative to the
/// viewport's top-left corner.
@immutable
class CompositionGeometry {
  final Rect contentRect;
  final Rect visibleRect;
  final int revision;

  const CompositionGeometry({
    required this.contentRect,
    required this.visibleRect,
    this.revision = 0,
  });

  @override
  bool operator ==(Object other) =>
      other is CompositionGeometry &&
      other.contentRect == contentRect &&
      other.visibleRect == visibleRect &&
      other.revision == revision;

  @override
  int get hashCode => Object.hash(contentRect, visibleRect, revision);
}

/// Pure geometry solver shared with the native implementation.
///
/// Layout rule (single authority, same as native):
/// * viewport `W x H`, target aspect ratio `r = contentWidth / contentHeight`;
/// * `contain`: `w = min(W, H * r)`, `h = w / r`;
/// * `cover`: `w = max(W, H * r)`, `h = w / r`;
/// * `fill`: `w = W`, `h = H`;
/// * centered origin `((W - w) / 2, (H - h) / 2)`; `visibleRect` is the
///   intersection with the viewport.
///
/// Returns `null` rectangles when the viewport, ratio or insets are not
/// finite or positive.
CompositionGeometry computeCompositionGeometry({
  required double viewportWidth,
  required double viewportHeight,
  required double aspectRatio,
  NativeCompositionFit fit = NativeCompositionFit.contain,
  int revision = 0,
  double safeTop = 0,
  double safeRight = 0,
  double safeBottom = 0,
  double safeLeft = 0,
}) {
  final double sw = viewportWidth - safeLeft - safeRight;
  final double sh = viewportHeight - safeTop - safeBottom;
  if (!sw.isFinite ||
      !sh.isFinite ||
      sw <= 0 ||
      sh <= 0 ||
      !aspectRatio.isFinite ||
      aspectRatio <= 0) {
    return CompositionGeometry(
      contentRect: Rect.zero,
      visibleRect: Rect.zero,
      revision: revision,
    );
  }
  final double contentWidth;
  final double contentHeight;
  switch (fit) {
    case NativeCompositionFit.contain:
      contentWidth = viewportWidth / viewportHeight > aspectRatio
          ? viewportHeight * aspectRatio
          : viewportWidth;
      contentHeight = contentWidth / aspectRatio;
    case NativeCompositionFit.cover:
      contentWidth = viewportWidth / viewportHeight > aspectRatio
          ? viewportWidth
          : viewportHeight * aspectRatio;
      contentHeight = contentWidth / aspectRatio;
    case NativeCompositionFit.fill:
      contentWidth = viewportWidth;
      contentHeight = viewportHeight;
  }
  final Rect content = Rect.fromLTWH(
    safeLeft + (sw - contentWidth) / 2,
    safeTop + (sh - contentHeight) / 2,
    contentWidth,
    contentHeight,
  );
  return CompositionGeometry(
    contentRect: content,
    visibleRect: content.intersect(
      Rect.fromLTWH(safeLeft, safeTop, sw, sh),
    ),
    revision: revision,
  );
}

/// Versioned envelope wrapping one command or event payload.
@immutable
class CompositionEnvelope {
  final int v;
  final String hostId;
  final int? bindingId;
  final int? outputEpoch;
  final int? mediaGen;
  final int? timelineGen;
  final int? seq;
  final int? eventSeq;
  final String op;
  final Map<String, Object?> payload;

  const CompositionEnvelope({
    required this.op,
    this.payload = const <String, Object?>{},
    this.v = kNativeCompositionProtocolVersion,
    this.hostId = '',
    this.bindingId,
    this.outputEpoch,
    this.mediaGen,
    this.timelineGen,
    this.seq,
    this.eventSeq,
  });

  Map<String, Object?> toWire() => <String, Object?>{
        'v': v,
        'hostId': hostId,
        if (bindingId != null) 'bindingId': bindingId,
        if (outputEpoch != null) 'outputEpoch': outputEpoch,
        if (mediaGen != null) 'mediaGen': mediaGen,
        if (timelineGen != null) 'timelineGen': timelineGen,
        if (seq != null) 'seq': seq,
        if (eventSeq != null) 'eventSeq': eventSeq,
        'op': op,
        'payload': payload,
      };

  /// Parses a wire map tolerantly. Returns `null` when the value is not a
  /// map, the version does not match, or neither `op` nor `event` is present.
  ///
  /// Accepts both the versioned `op` envelope and the legacy flat
  /// `event`/`payload` shape emitted by earlier host bridge versions.
  static CompositionEnvelope? tryFromWire(Object? raw) {
    if (raw is! Map) return null;
    final map = Map<Object?, Object?>.from(raw);
    final rawV = map['v'];
    final int? v = rawV is int
        ? rawV
        : rawV is num && rawV == rawV.roundToDouble()
            ? rawV.toInt()
            : null;
    if (v != kNativeCompositionProtocolVersion) return null;
    final rawOp = map['op'] ?? map['event'];
    if (rawOp is! String || rawOp.isEmpty) return null;
    final mediaGen = map['mediaGen'];
    final timelineGen = map['timelineGen'];
    final payloadRaw = map['payload'];
    final payload = payloadRaw is Map
        ? Map<String, Object?>.from(payloadRaw)
        : const <String, Object?>{};
    return CompositionEnvelope(
      v: v!,
      hostId: map['hostId'] is String ? map['hostId'] as String : '',
      bindingId: _asIntValue(map['bindingId']),
      outputEpoch: _asIntValue(map['outputEpoch']),
      mediaGen: _asIntValue(mediaGen) ?? _asIntValue(payload['mediaGen']),
      timelineGen:
          _asIntValue(timelineGen) ?? _asIntValue(payload['timelineGen']),
      seq: _asIntValue(map['seq']),
      eventSeq: _asIntValue(map['eventSeq']),
      op: rawOp,
      payload: payload,
    );
  }

  static int? _asIntValue(Object? value) {
    if (value is int) return value;
    if (value is num && value == value.roundToDouble()) return value.toInt();
    return null;
  }
}

/// Composition error categories used for diagnostics and fallback decisions.
enum CompositionErrorCode {
  unavailable,
  unsupportedVersion,
  invalidArgument,
  stale,
  busy,
  failed,
  cancelled,
}

/// Thrown by the controller when the native side rejects a command.
class CompositionException implements Exception {
  final CompositionErrorCode code;
  final String message;

  const CompositionException(this.code, this.message);

  @override
  String toString() => 'CompositionException(${code.name}): $message';
}

/// Parses a platform error into a [CompositionException], recognizing the
/// stable `stale` / `invalid` / `busy` / `unsupportedVersion` codes embedded in
/// `PlatformException.code` and `message`.
CompositionException classifyCompositionError(Object error) {
  if (error is CompositionException) return error;
  final text = error.toString().toLowerCase();
  final code = text.contains('unsupportedversion')
      ? CompositionErrorCode.unsupportedVersion
      : text.contains('invalidargument')
          ? CompositionErrorCode.invalidArgument
          : text.contains('stale')
              ? CompositionErrorCode.stale
              : text.contains('busy')
                  ? CompositionErrorCode.busy
                  : CompositionErrorCode.failed;
  return CompositionException(code, error.toString());
}
