/// This file is a part of media_kit (https://github.com/media-kit/media-kit).
///
/// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
/// All rights reserved.
/// Use of this source code is governed by MIT license that can be found in the LICENSE file.
import 'dart:async';
import 'dart:collection' show ListQueue;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

import 'package:media_kit_video/src/native_composition/composition_platform.dart';
import 'package:media_kit_video/src/native_composition/composition_protocol.dart';
import 'package:media_kit_video/src/video_controller/platform_video_controller.dart';
import 'package:media_kit_video/src/video_controller/video_controller.dart';

/// Whether the controller is currently backed by the native composition host
/// or by the legacy texture path.
enum NativeCompositionHost { native, texture }

/// Synchronous video generation state exposed to views that drive media loads
/// through [NativeCompositionController.beginMedia].
abstract class CompositionVideoHost {
  /// Increments once per [NativeCompositionController.beginMedia] call and
  /// resets the timeline generation.
  int get mediaGeneration;

  /// Monotonic revision bumped whenever the color intent changes.
  int get colorRevision;
}

int _hostIdCounter = 0;

/// Allocates a process-unique, never-reused host identifier.
String nextNativeCompositionHostId() => 'h${++_hostIdCounter}';

/// Native composition facade over exactly one [VideoController].
///
/// Creation is synchronous: the controller allocates a stable [hostId],
/// subscribes to the shared event stream, installs the Player release hook and
/// then starts the asynchronous `prepare` handshake. The application-owned
/// [Player] is never disposed here.
///
/// ```dart
/// final composition = NativeCompositionController.create(
///   player,
///   options: const CompositionOptions(),
/// );
/// // Mount immediately; no native future needs to complete first.
/// NativePlaybackView(controller: composition);
/// ```
class NativeCompositionController implements CompositionVideoHost {
  NativeCompositionController._({
    required Player player,
    required CompositionOptions options,
    required String hostId,
    required CompositionCommands commands,
    required Stream<Object?> events,
    required Future<int> Function() handleProvider,
    required Future<void> Function() videoOutputConfigurator,
    VideoController? videoController,
    VideoControllerConfiguration videoControllerConfiguration =
        const VideoControllerConfiguration(),
  })  : _player = player,
        _videoController = videoController?.nativeHost is NativeVideoHost
            ? videoController!
            : _createVideoController(player, videoControllerConfiguration),
        _options = options,
        _hostId = hostId,
        _commands = commands,
        _handleProvider = handleProvider,
        _videoOutputConfigurator = videoOutputConfigurator {
    final host = _videoController.nativeHost as NativeVideoHost;
    host.attachReadiness(_readyCompleter.future);
    unawaited(_configureVideoOutput());
    _eventSubscription = events.listen(
      _handleEvent,
      onError: (Object error, StackTrace stackTrace) {
        _onEventStreamError(error);
      },
      onDone: _onEventStreamDone,
    );
    // Install the cleanup hook before starting the handshake so a Player
    // disposal racing with initialization still releases the binding.
    _player.platform?.release.add(dispose);
    unawaited(_prepare());
  }

  /// Creates the single [VideoController] for [player], opting it into the
  /// composition host instead of a second texture output.
  static VideoController _createVideoController(
    Player player,
    VideoControllerConfiguration configuration,
  ) {
    final host = NativeVideoHost(player, configuration);
    return VideoController(player, nativeHost: host);
  }

  Future<void> _configureVideoOutput() async {
    if (_disposed) return;
    final supported = CompositionPlatformCapabilities.resolveSupport(
      platformOverride: _options.platformSupportOverride,
    );
    if (!supported ||
        _options.presentation == NativeCompositionPresentation.textureOnly) {
      return;
    }
    try {
      await _videoOutputConfigurator();
    } catch (error) {
      debugPrint(
        'NativeCompositionController: video output setup failed: $error',
      );
    }
  }

  /// Enables video decoding for the composition host without defaulting part
  /// of the decode path: `vo=libmpv` routes frames through the render API and
  /// `vid=auto` overrides the Player's audio-first default. The host never
  /// touches `hwdec`, preserving the caller's decode mode.
  ///
  /// The composition handshake can start before mpv finishes initializing
  /// (the application creates the controller right after constructing the
  /// Player). Waiting for `waitForPlayerInitialization` before writing is the
  /// only way to make sure these properties are not sent into a not-yet
  /// allocated mpv context; the writes themselves use
  /// `waitForInitialization: false` so they never wait on the legacy
  /// video-controller gate completed later in this handshake.
  @visibleForTesting
  static Future<void> defaultVideoOutputConfigurator(Player player) async {
    final platform = player.platform;
    if (platform is! NativePlayer) return;
    await platform.waitForPlayerInitialization;
    await platform.setProperty('vo', 'libmpv', waitForInitialization: false);
    await platform.setProperty('vid', 'auto', waitForInitialization: false);
  }

  /// Creates a controller synchronously for [player].
  ///
  /// A supplied [videoController] is reused only when it already carries a
  /// [NativeVideoHost]. A plain texture controller is deliberately ignored:
  /// it would create a legacy `TextureHW` render context and race the
  /// composition host for the same mpv core.
  factory NativeCompositionController.create(
    Player player, {
    CompositionOptions options = const CompositionOptions(),
    VideoController? videoController,
    VideoControllerConfiguration videoControllerConfiguration =
        const VideoControllerConfiguration(),
    CompositionCommands? commands,
    CompositionEvents? events,
  }) {
    final hostId = nextNativeCompositionHostId();
    final useNativeCommands =
        commands ?? ChannelCompositionCommands(hostId: hostId);
    final useNativeEvents = events ??
        EventChannelCompositionEvents(
          const EventChannel(kNativeCompositionEventsChannel),
        );

    return NativeCompositionController._(
      player: player,
      videoController: videoController,
      videoControllerConfiguration: videoControllerConfiguration,
      options: options,
      hostId: hostId,
      commands: useNativeCommands,
      events: useNativeEvents.stream,
      handleProvider: () => player.platform?.handle ?? Future<int>.value(0),
      videoOutputConfigurator: () => defaultVideoOutputConfigurator(player),
    );
  }

  final Player _player;
  final VideoController _videoController;
  final CompositionOptions _options;
  final String _hostId;
  final CompositionCommands _commands;
  final Future<int> Function() _handleProvider;
  final Future<void> Function() _videoOutputConfigurator;

  /// The single [VideoController] owned by this composition host.
  VideoController get videoController => _videoController;

  /// Stable, never-reused identifier of this host.
  String get hostId => _hostId;

  /// Options this controller was created with.
  CompositionOptions get options => _options;

  /// The host that currently serves the Player's video output.
  NativeCompositionHost get activeHost =>
      _host == NativeCompositionHost.native && _nativeReady
          ? NativeCompositionHost.native
          : NativeCompositionHost.texture;

  /// Whether the controller fell back to (or never left) the texture path.
  bool get isTextureFallback => activeHost == NativeCompositionHost.texture;

  final ValueNotifier<CompositionStatus> _status =
      ValueNotifier<CompositionStatus>(
    const CompositionStatus(state: NativeCompositionState.initializing),
  );

  /// Read-only listenable for the full latest status snapshot.
  ValueListenable<CompositionStatus> get status => _status;

  late final StreamSubscription<Object?> _eventSubscription;

  /// Completes with the readiness handshake outcome (never on first frame).
  Future<ReadyResult> get ready => _readyCompleter.future;
  final Completer<ReadyResult> _readyCompleter = Completer<ReadyResult>();

  bool _disposed = false;
  bool _disposeStarted = false;
  Future<void>? _disposeFuture;
  bool _nativeReady = false;
  bool _bindingConfirmed = false;

  int _attemptCounter = 0;
  int _currentAttempt = 0;
  int _bindingId = 0;
  int _outputEpoch = 0;
  int _seq = 0;
  int _displayedEventSeq = 0;
  int _pendingResyncAttempts = 0;
  Timer? _bindingPollTimer;
  Timer? _bindingTimeoutTimer;

  int _mediaGeneration = 0;
  int _timelineGeneration = 0;
  int _viewportRevision = 0;
  int _colorRevision = 0;
  int _subtitleRevision = 0;
  int _optionsRevision = 0;
  int _batchCounter = 0;

  final Map<int, Completer<FirstFrameResult>> _firstFrameWaiters = {};
  final Map<int, FirstFrameResult> _firstFrameResults = {};
  final Set<int> _seenDanmakuIds = <int>{};
  final ListQueue<int> _seenDanmakuIdOrder = ListQueue<int>();
  static const int _maxSeenDanmakuIds = 20000;

  @visibleForTesting
  int get debugSeenDanmakuIdCount => _seenDanmakuIds.length;

  /// Diagnostics-only count for non-test runtime inspection (driver probes).
  int get danmakuSeenIdCountForDiagnostics => _seenDanmakuIds.length;

  void _pruneSeenDanmakuIds() {
    while (_seenDanmakuIds.length > _maxSeenDanmakuIds &&
        _seenDanmakuIdOrder.isNotEmpty) {
      _seenDanmakuIds.remove(_seenDanmakuIdOrder.removeFirst());
    }
  }

  void _rollbackSeenDanmakuIds(Iterable<int> ids) {
    for (final id in ids) {
      _seenDanmakuIds.remove(id);
    }
  }

  CompositionViewport? _pendingViewport;
  CompositionViewport? _lastRequestedViewport;
  CompositionClock? _lastClock;
  int? _lastClockTimelineGeneration;

  @override
  int get mediaGeneration => _mediaGeneration;

  @override
  int get colorRevision => _colorRevision;

  /// Current timeline generation (resets to zero on every new media).
  int get timelineGeneration => _timelineGeneration;

  /// Monotonically increasing command sequence number.
  int get commandSeq => _seq;

  /// Current capability report, derived from the latest status snapshot.
  CompositionCapabilities get capabilities => _status.value.capabilities;

  NativeCompositionHost _host = NativeCompositionHost.texture;

  /// Media generations started before the binding was confirmed. Only the
  /// latest one reaches the native host; older starts are skipped so a burst
  /// of opens never replies `stale` and stalls first-frame gating.
  final List<int> _pendingMediaStarts = <int>[];
  final Map<int, int> _pendingRequestTokens = <int, int>{};
  int? _lastNativeMediaGen;
  bool _hasAckedMedia = false;

  /// Color intent last requested by the caller; replayed once the binding is
  /// confirmed because the first intent is usually pushed before `prepare`
  /// finishes.
  ColorIntent? _pendingColorIntent;

  /// Commands sent while the binding was still being prepared. They are kept
  /// in order and flushed once the binding is confirmed.
  final List<_PendingCommand> _pendingCommands = <_PendingCommand>[];

  bool get _bindingReady =>
      _host == NativeCompositionHost.native && _bindingConfirmed;

  void _enqueuePendingCommand(
    String op,
    Map<String, Object?> payload, {
    int? mediaGen,
    int? timelineGen,
  }) {
    _pendingCommands.add(
      _PendingCommand(
        op: op,
        payload: payload,
        mediaGen: mediaGen ?? _mediaGeneration,
        timelineGen: timelineGen ?? _timelineGeneration,
      ),
    );
  }

  Future<void> _flushPendingCommands() async {
    if (_disposed || !_bindingReady) return;
    while (_pendingCommands.isNotEmpty) {
      final command = _pendingCommands.removeAt(0);
      if (_disposed || !_bindingReady) break;
      if (command.mediaGen != null &&
          _hasAckedMedia &&
          command.mediaGen != _lastNativeMediaGen) {
        continue;
      }
      await _sendCommand(
        command.op,
        command.payload,
        mediaGen: command.mediaGen,
        timelineGen: command.timelineGen,
      );
    }
  }

  Future<void> _flushPendingColorIntent() async {
    if (_disposed || !_bindingReady) return;
    final intent = _pendingColorIntent;
    if (intent == null) return;
    _pendingColorIntent = null;
    await _sendCommand('color', <String, Object?>{
      'revision': _colorRevision,
      ...intent.toWire(),
    });
  }

  Future<void> _sendPendingMediaStart() async {
    if (_disposed || !_bindingReady) return;
    if (_pendingMediaStarts.isEmpty) return;
    final generation = _pendingMediaStarts.removeLast();
    for (final skipped in _pendingMediaStarts) {
      _pendingRequestTokens.remove(skipped);
    }
    _pendingMediaStarts.clear();
    final token = _pendingRequestTokens.remove(generation) ?? 0;
    await _sendCommand(
      'beginMedia',
      <String, Object?>{'mediaGen': generation, 'requestToken': token},
      mediaGen: generation,
      timelineGen: 0,
    );
  }

  // ----------------------------------------------------------------
  // Handshake
  // ----------------------------------------------------------------

  Future<void> _prepare() async {
    final attempt = ++_attemptCounter;
    _currentAttempt = attempt;

    final supported = CompositionPlatformCapabilities.resolveSupport(
      platformOverride: _options.platformSupportOverride,
    );
    if (!supported ||
        _options.presentation == NativeCompositionPresentation.textureOnly) {
      final reason = supported ? 'textureOnly' : 'unsupportedPlatform';
      _completeReady(
        ReadyResult(NativeCompositionReadyOutcome.textureReady, reason: reason),
      );
      _updateStatus(
        state: NativeCompositionState.textureFallback,
        requestedRenderer: _options.renderer.name,
        activeHost: 'textureAdapter',
        fallbackReason: reason,
      );
      _completeControllerGate();
      return;
    }

    int handle;
    try {
      handle = await _handleProvider();
    } catch (error) {
      _completeReady(
        ReadyResult(
          NativeCompositionReadyOutcome.failed,
          reason: 'handleUnavailable:'
              '${classifyCompositionError(error).code.name}',
        ),
      );
      _completeControllerGate();
      return;
    }

    if (_disposed || attempt != _currentAttempt) {
      _completeReady(
        const ReadyResult(
          NativeCompositionReadyOutcome.cancelled,
          reason: 'superseded',
        ),
      );
      return;
    }

    try {
      final Object? response = await _commands.invoke(
        'prepare',
        CompositionEnvelope(
          op: 'prepare',
          hostId: _hostId,
          seq: ++_seq,
          payload: <String, Object?>{
            'attemptId': attempt,
            'handle': handle,
            'options': _options.toWire(),
          },
        ).toWire(),
      );

      if (_disposed || attempt != _currentAttempt) {
        _completeReady(
          const ReadyResult(
            NativeCompositionReadyOutcome.cancelled,
            reason: 'superseded',
          ),
        );
        return;
      }

      final map = response is Map ? response : const <Object?, Object?>{};
      _bindingId = _asInt(map['bindingId']) ?? 0;
      _outputEpoch = _asInt(map['outputEpoch']) ?? 0;
      _host = NativeCompositionHost.native;
      _bindingConfirmed = true;
      _updateStatus(
        requestedRenderer: _options.renderer.name,
        activeHost: defaultTargetPlatform == TargetPlatform.windows
            ? 'overlayWindow'
            : 'appKitView',
        outputEpoch: _outputEpoch,
      );

      await _flushPendingViewport(attempt);
      if (_nativeReady) {
        await _flushReadyCommands();
      }

      // The native context may have signalled readiness through the event
      // stream while `prepare` was in flight. If not, poll until the binding
      // is confirmed by the host. This also covers engines that don't deliver
      // event-channel messages to listeners attached before the first
      // subscription arrives.
      if (!_nativeReady && !_disposed && attempt == _currentAttempt) {
        _startBindingPoll(attempt);
        _startBindingTimeout(attempt);
      }
    } catch (error) {
      _finishPrepare(attempt, classifyCompositionError(error));
    }
  }

  Future<void> _flushPendingViewport(int attempt) async {
    final viewport = _pendingViewport;
    if (viewport == null || _disposed || attempt != _currentAttempt) return;
    _pendingViewport = null;
    await _sendViewport(viewport);
  }

  void _startBindingPoll(int attempt) {
    _cancelBindingTimers();
    _bindingPollTimer = Timer.periodic(kNativeCompositionBindingPollInterval, (
      _,
    ) {
      if (_disposed || attempt != _currentAttempt || _nativeReady) {
        _cancelBindingTimers();
        return;
      }
      unawaited(_pollSnapshot(attempt));
    });
  }

  Future<void> _pollSnapshot(int attempt) async {
    try {
      final Object? snapshot = await _commands.invoke(
        'snapshot',
        CompositionEnvelope(
          op: 'snapshot',
          hostId: _hostId,
          bindingId: _bindingId == 0 ? null : _bindingId,
          outputEpoch: _outputEpoch == 0 ? null : _outputEpoch,
          seq: ++_seq,
        ).toWire(),
      );
      if (_disposed || attempt != _currentAttempt || _nativeReady) return;
      final payload = _payloadOf(snapshot);
      if (payload['nativeReady'] == true ||
          payload['contextReady'] == true ||
          payload['state'] == NativeCompositionState.nativeReady.name) {
        _onContextReady(payload);
      }
    } catch (_) {
      // Binding not installed yet; keep polling until the timeout fires.
    }
  }

  void _startBindingTimeout(int attempt) {
    _bindingTimeoutTimer = Timer(_options.bindingTimeout, () {
      if (_disposed ||
          attempt != _currentAttempt ||
          _nativeReady ||
          !_bindingConfirmed) {
        return;
      }
      _cancelBindingTimers();
      unawaited(_onBindingTimeout(attempt));
    });
  }

  Future<void> _onBindingTimeout(int attempt) async {
    if (_disposed || attempt != _currentAttempt) return;
    // Cancel the pending native attempt and wait for the host to acknowledge
    // `detached` before considering any texture fallback.
    try {
      await _commands.invoke(
        'cancelPrepare',
        CompositionEnvelope(
          op: 'cancelPrepare',
          hostId: _hostId,
          bindingId: _bindingId,
          outputEpoch: _outputEpoch,
          seq: ++_seq,
          payload: <String, Object?>{'attemptId': attempt},
        ).toWire(),
      );
    } catch (_) {
      // The host may already be gone; the timeout decision still stands.
    }
    if (_disposed || attempt != _currentAttempt) return;
    _fallbackToTexture('bindingTimeout');
  }

  void _cancelBindingTimers() {
    _bindingPollTimer?.cancel();
    _bindingPollTimer = null;
    _bindingTimeoutTimer?.cancel();
    _bindingTimeoutTimer = null;
  }

  void _onContextReady(Map<String, Object?> payload) {
    if (_nativeReady || _disposed) return;
    _nativeReady = true;
    _cancelBindingTimers();
    final bindingId = _asInt(payload['bindingId']) ?? _bindingId;
    final outputEpoch = _asInt(payload['outputEpoch']) ?? _outputEpoch;
    if (bindingId != 0) _bindingId = bindingId;
    if (outputEpoch != 0) _outputEpoch = outputEpoch;
    final activeRenderer = payload['activeRenderer'] is String
        ? payload['activeRenderer'] as String
        : null;
    _updateStatus(
      state: NativeCompositionState.nativeReady,
      nativeReady: true,
      activeRenderer: activeRenderer,
      activeHost: defaultTargetPlatform == TargetPlatform.windows
          ? 'overlayWindow'
          : 'appKitView',
      clearFallbackReason: true,
      outputEpoch: _outputEpoch,
    );
    _completeReady(
      ReadyResult(
        NativeCompositionReadyOutcome.nativeReady,
        bindingId: _bindingId,
        outputEpoch: _outputEpoch,
      ),
    );
    _completeControllerGate();
  }

  /// Ends the `prepare` step for [attempt], applying fallback when permitted.
  void _finishPrepare(int attempt, CompositionException? error) {
    if (_disposed || attempt != _currentAttempt) return;
    if (_nativeReady) return;
    final reason = error?.message ?? 'prepareFailed';
    final canFallback = _options.allowTextureFallback &&
        _options.presentation != NativeCompositionPresentation.nativePreferred;
    if (canFallback) {
      _fallbackToTexture(reason);
      return;
    }
    _host = NativeCompositionHost.texture;
    _updateStatus(
      state: NativeCompositionState.unavailable,
      nativeReady: false,
      requestedRenderer: _options.renderer.name,
      activeHost: 'none',
      fallbackReason: reason,
    );
    _completeReady(
      ReadyResult(NativeCompositionReadyOutcome.failed, reason: reason),
    );
    _failPendingFirstFrames(reason);
    _completeControllerGate();
  }

  /// Real texture [VideoController] created on Windows after native detach.
  final ValueNotifier<VideoController?> textureFallbackVideoController =
      ValueNotifier<VideoController?>(null);
  VideoController? _ownedTextureController;
  bool _enteringTextureFallback = false;

  void _fallbackToTexture(String reason) {
    if (_disposed) return;
    final bool alreadyFallback =
        _status.value.state == NativeCompositionState.textureFallback &&
            _enteringTextureFallback;
    if (alreadyFallback) return;
    _cancelBindingTimers();
    _pendingCommands.clear();
    _pendingMediaStarts.clear();
    _pendingRequestTokens.clear();
    _lastNativeMediaGen = null;
    _hasAckedMedia = false;
    final needsDetach = _bindingConfirmed || _nativeReady;
    final bindingId = _bindingId;
    _bindingConfirmed = false;
    _nativeReady = false;
    _host = NativeCompositionHost.texture;
    _updateStatus(
      state: NativeCompositionState.textureFallback,
      nativeReady: false,
      requestedRenderer: _options.renderer.name,
      activeHost: 'textureAdapter',
      fallbackReason: reason,
    );
    _completeReady(
      ReadyResult(NativeCompositionReadyOutcome.textureReady, reason: reason),
    );
    _failPendingFirstFrames(reason);
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows) {
      unawaited(_enterWindowsTextureFallback(bindingId, reason));
    } else if (needsDetach && bindingId != 0) {
      unawaited(
        _commands
            .invoke(
              'detach',
              CompositionEnvelope(
                op: 'detach',
                hostId: _hostId,
                bindingId: bindingId,
                payload: <String, Object?>{'bindingId': bindingId},
              ).toWire(),
            )
            .then<void>((_) {}, onError: (_) {}),
      );
    }
    _completeControllerGate();
  }

  /// Switches a native render-API session over to a real Flutter texture output.
  ///
  /// The native render context must be released before the texture
  /// `VideoController` creates its own libmpv render context; detaching `vo`
  /// first prevents libmpv's VO queue from stalling on the destroyed context.
  Future<void> _enterWindowsTextureFallback(
    int bindingId,
    String reason,
  ) async {
    if (_enteringTextureFallback) return;
    _enteringTextureFallback = true;
    try {
      final playlistBefore = _player.state.playlist;
      final positionBefore = _player.state.position;
      final wasPlaying = _player.state.playing;
      var voConfiguredBefore = false;
      try {
        final platformBefore = _player.platform;
        if (platformBefore is NativePlayer) {
          voConfiguredBefore =
              await platformBefore.getProperty('vo-configured') == 'yes';
        }
      } catch (_) {}
      final platform = _player.platform;
      if (platform is NativePlayer) {
        try {
          await platform.setProperty(
            'vo',
            'null',
            waitForInitialization: false,
          );
        } catch (_) {}
      }
      await _commands.invoke(
        'detach',
        CompositionEnvelope(
          op: 'detach',
          hostId: _hostId,
          bindingId: bindingId,
          payload: <String, Object?>{'bindingId': bindingId},
        ).toWire(),
      );
      if (_disposed || _host != NativeCompositionHost.texture) return;
      final vc = VideoController(_player);
      _ownedTextureController = vc;
      await vc.platform.future;
      if (_disposed || _host != NativeCompositionHost.texture) {
        if (identical(_ownedTextureController, vc)) {
          _ownedTextureController = null;
        }
        // Leave native VideoOutput cleanup to Player.dispose() via the
        // registered platform.release callback; calling dispose() here only
        // disposes Dart ValueNotifiers and skips VideoOutputManager.Dispose.
        return;
      }
      textureFallbackVideoController.value = vc;
      _updateStatus(
        state: NativeCompositionState.textureFallback,
        nativeReady: false,
        requestedRenderer: _options.renderer.name,
        activeHost: 'textureAdapter',
        fallbackReason: reason,
      );
      // Switching `vo` through `null` and back to `libmpv` on Windows detaches
      // the VO queue and leaves `vo-configured` at `no` for the current file
      // until media is loaded again. Re-open the already-loaded playlist only
      // when media was actively outputting (never at initial startup fallback).
      if (voConfiguredBefore &&
          playlistBefore.medias.isNotEmpty &&
          !_disposed &&
          _host == NativeCompositionHost.texture) {
        final safeIndex = playlistBefore.index >= 0 &&
                playlistBefore.index < playlistBefore.medias.length
            ? playlistBefore.index
            : 0;
        await _player.open(
          Playlist(
            List<Media>.unmodifiable(playlistBefore.medias),
            index: safeIndex,
          ),
          play: wasPlaying,
        );
        unawaited(Future<void>.delayed(const Duration(milliseconds: 600))
            .then<void>((_) async {
          if (_disposed || _host != NativeCompositionHost.texture) return;
          try {
            await _player.seek(positionBefore);
          } catch (_) {}
        }));
      }
    } catch (error) {
      debugPrint('NativeCompositionController: texture fallback error: $error');
    }
  }

  void _failPendingFirstFrames(String reason) {
    final pending = List<Completer<FirstFrameResult>>.of(
      _firstFrameWaiters.values,
    );
    _firstFrameWaiters.clear();
    for (final waiter in pending) {
      if (!waiter.isCompleted) {
        waiter.complete(
          FirstFrameResult(
            outcome: NativeCompositionFirstFrameOutcome.failed,
            reason: reason,
          ),
        );
      }
    }
  }

  void _completeReady(ReadyResult result) {
    if (_readyCompleter.isCompleted) return;
    _readyCompleter.complete(result);
    if (result.isNativeReady) {
      unawaited(_flushReadyCommands());
    }
  }

  Future<void> _flushReadyCommands() async {
    if (_disposed || !_bindingReady) return;
    await _sendPendingMediaStart();
    await _flushPendingCommands();
    await _flushPendingColorIntent();
  }

  /// Completes the legacy `VideoController`/`Player` initialization gate
  /// exactly once.
  void _completeControllerGate() {
    final platform = _player.platform;
    if (platform != null && !platform.videoControllerCompleter.isCompleted) {
      platform.videoControllerCompleter.complete();
    }
  }

  // ----------------------------------------------------------------
  // Events
  // ----------------------------------------------------------------

  void _handleEvent(Object? raw) {
    if (_disposed) return;
    final envelope = CompositionEnvelope.tryFromWire(raw);
    if (envelope == null) {
      final map = raw is Map ? raw : const <Object?, Object?>{};
      debugPrint(
        'NativeCompositionController: dropped incompatible event '
        '(v=${map['v']}) for host $_hostId',
      );
      return;
    }
    if (envelope.hostId.isNotEmpty && envelope.hostId != _hostId) return;

    final eventSeq = envelope.eventSeq ?? 0;
    if (eventSeq > 0) {
      if (eventSeq > _displayedEventSeq + 1 && _pendingResyncAttempts < 3) {
        _pendingResyncAttempts++;
        unawaited(_requestSnapshot());
        return;
      }
      if (eventSeq > _displayedEventSeq) _displayedEventSeq = eventSeq;
      _updateStatus(lastEventSeq: _displayedEventSeq);
    }

    switch (envelope.op) {
      case 'contextReady':
      case 'ready':
      case 'bindingReady':
        _onContextReady(envelope.payload);
      case 'textureReady':
        _onTextureFallbackEvent(envelope);
      case 'failed':
      case 'error':
        _onFailedEvent(envelope);
      case 'firstFrame':
        _onFirstFrameEvent(envelope);
      case 'status':
      case 'snapshot':
        _onStatusEvent(envelope.payload);
      case 'geometry':
      case 'colorApplied':
      case 'colorRejected':
      case 'acceptedThroughUs':
      case 'ack':
      case 'detached':
      default:
        break;
    }
  }

  Future<void> _requestSnapshot() async {
    try {
      final Object? snapshot = await _commands.invoke(
        'snapshot',
        CompositionEnvelope(
          op: 'snapshot',
          hostId: _hostId,
          bindingId: _bindingId == 0 ? null : _bindingId,
          outputEpoch: _outputEpoch == 0 ? null : _outputEpoch,
          seq: ++_seq,
        ).toWire(),
      );
      if (_disposed) return;
      _onStatusEvent(_payloadOf(snapshot));
    } catch (_) {
      // Best effort; the next event or snapshot poll keeps state current.
    }
  }

  void _onTextureFallbackEvent(CompositionEnvelope envelope) {
    if (_nativeReady) return;
    final reason = envelope.payload['reason'] is String
        ? envelope.payload['reason'] as String
        : 'nativeTexture';
    _fallbackToTexture(reason);
  }

  void _onFailedEvent(CompositionEnvelope envelope) {
    final reason = envelope.payload['reason'] is String
        ? envelope.payload['reason'] as String
        : 'nativeFailed';
    if (!_nativeReady) {
      _finishPrepare(
        _currentAttempt,
        CompositionException(classifyCompositionError(reason).code, reason),
      );
      return;
    }
    _updateStatus(fallbackReason: reason);
    _failPendingFirstFrames(reason);
  }

  void _onStatusEvent(Map<String, Object?> payload) {
    final parsed = CompositionStatus.fromWire(payload);
    final lastEventSeq = parsed.lastEventSeq ?? _displayedEventSeq;
    if (lastEventSeq > _displayedEventSeq) _displayedEventSeq = lastEventSeq;
    if (parsed.nativeReady && !_nativeReady) {
      _onContextReady(payload);
    }
    _status.value = parsed.copyWith(
      lastEventSeq: lastEventSeq,
      mediaGen: parsed.mediaGen ?? _mediaGeneration,
      timelineGen: parsed.timelineGen ?? _timelineGeneration,
    );
  }

  void _onFirstFrameEvent(CompositionEnvelope envelope) {
    final payload = envelope.payload;
    final int mediaGen = envelope.mediaGen ?? _asInt(payload['mediaGen']) ?? 0;
    if (mediaGen <= 0) return;
    if (mediaGen != _mediaGeneration) {
      // Late callbacks from an older generation are dropped.
      return;
    }
    if (envelope.bindingId != null &&
        _bindingId != 0 &&
        envelope.bindingId != _bindingId) {
      return;
    }
    if (envelope.outputEpoch != null &&
        _outputEpoch != 0 &&
        envelope.outputEpoch != _outputEpoch) {
      return;
    }
    if (envelope.timelineGen != null &&
        envelope.timelineGen != _timelineGeneration) {
      return;
    }

    final outcome = FirstFrameResult(
      outcome: NativeCompositionFirstFrameOutcome.submitted,
      evidence: _decodeEnum(
        NativeCompositionFrameEvidence.values,
        payload['evidence'],
        NativeCompositionFrameEvidence.submitted,
      ),
      renderer:
          payload['renderer'] is String ? payload['renderer'] as String : null,
      colorRevision: _asInt(payload['colorRevision']),
      widthPx: _asInt(payload['widthPx']),
      heightPx: _asInt(payload['heightPx']),
    );
    _resolveFirstFrame(mediaGen, outcome);
  }

  void _onEventStreamError(Object error) {
    debugPrint(
      'NativeCompositionController: event stream error for $_hostId: '
      '${classifyCompositionError(error).code.name}',
    );
  }

  void _onEventStreamDone() {
    _cancelBindingTimers();
    if (_disposed || _nativeReady || !_bindingConfirmed) return;
    // No host responds on this engine's event stream. The binding timeout
    // still owns the fallback decision.
  }

  // ----------------------------------------------------------------
  // Command helpers
  // ----------------------------------------------------------------

  Map<String, Object?> _payloadOf(Object? raw) {
    if (raw is CompositionEnvelope) return raw.payload;
    if (raw is Map) {
      final payload = raw['payload'];
      if (payload is Map) return Map<String, Object?>.from(payload);
      return Map<String, Object?>.from(raw);
    }
    return const <String, Object?>{};
  }

  NativeCompositionAck _classifyAck(Object? raw) {
    if (raw is String) {
      for (final value in NativeCompositionAck.values) {
        if (value.name == raw) return value;
      }
      return _classifyAckError(raw);
    }
    if (raw is Map) {
      final ack = raw['ack'];
      if (ack is String) return _classifyAck(ack);
      final reason = raw['reason'] ?? raw['error'];
      if (reason != null) return _classifyAckError(reason.toString());
      return raw['ok'] == true
          ? NativeCompositionAck.accepted
          : NativeCompositionAck.invalid;
    }
    if (raw == true) return NativeCompositionAck.accepted;
    if (raw == false) return NativeCompositionAck.invalid;
    return NativeCompositionAck.accepted;
  }

  NativeCompositionAck _classifyAckError(String message) {
    final lower = message.toLowerCase();
    if (lower.contains('busy')) return NativeCompositionAck.busy;
    if (lower.contains('stale')) return NativeCompositionAck.stale;
    if (lower.contains('invalid') ||
        lower.contains('unsupported') ||
        lower.contains('bad')) {
      return NativeCompositionAck.invalid;
    }
    return NativeCompositionAck.stale;
  }

  /// Whether [generation] is the media generation the native host has
  /// actually accepted. Commands for a newer or older generation are held
  /// back until the matching `beginMedia` is acknowledged.
  bool isMediaGenerationActive(int generation) =>
      !_hasAckedMedia || _lastNativeMediaGen == generation;

  Future<NativeCompositionAck> _sendCommand(
    String op,
    Map<String, Object?> payload, {
    int? mediaGen,
    int? timelineGen,
  }) async {
    if (_disposed) return NativeCompositionAck.stale;
    if (_host != NativeCompositionHost.native || !_bindingConfirmed) {
      return NativeCompositionAck.stale;
    }
    final gen = mediaGen ?? _mediaGeneration;
    if (op == 'beginMedia') {
      final isLatest = gen == _mediaGeneration;
      if (!isLatest || (_hasAckedMedia && gen <= (_lastNativeMediaGen ?? 0))) {
        return NativeCompositionAck.stale;
      }
      final ack = await _invokeCommand(
        CompositionEnvelope(
          op: op,
          hostId: _hostId,
          bindingId: _bindingId,
          outputEpoch: _outputEpoch,
          mediaGen: gen,
          timelineGen: timelineGen ?? _timelineGeneration,
          seq: ++_seq,
          payload: payload,
        ).toWire(),
      );
      if (ack == NativeCompositionAck.accepted) {
        _hasAckedMedia = true;
        _lastNativeMediaGen = gen;
        if (isLatest) {
          await _flushPendingCommands();
          await _flushPendingColorIntent();
        }
      }
      return ack;
    }
    // Viewport and color policy are media-independent; layout and the initial
    // color intent must be accepted before `beginMedia` too. Other commands
    // for a generation that is not yet acknowledged are retained by their
    // callers until its media start is accepted.
    if (op != 'beginMedia' &&
        op != 'viewport' &&
        op != 'color' &&
        _hasAckedMedia &&
        gen != _lastNativeMediaGen) {
      return NativeCompositionAck.stale;
    }
    return _invokeCommand(
      CompositionEnvelope(
        op: op,
        hostId: _hostId,
        bindingId: _bindingId,
        outputEpoch: _outputEpoch,
        mediaGen: gen,
        timelineGen: timelineGen ?? _timelineGeneration,
        seq: ++_seq,
        payload: payload,
      ).toWire(),
    );
  }

  Future<NativeCompositionAck> _invokeCommand(Map<String, Object?> wire) async {
    final op = wire['op'] as String? ?? '';
    try {
      final result = await _commands.invoke(op, wire);
      return _classifyAck(result);
    } catch (error) {
      final classified = classifyCompositionError(error);
      switch (classified.code) {
        case CompositionErrorCode.busy:
          return NativeCompositionAck.busy;
        case CompositionErrorCode.stale:
          return NativeCompositionAck.stale;
        case CompositionErrorCode.invalidArgument:
        case CompositionErrorCode.unsupportedVersion:
          return NativeCompositionAck.invalid;
        case CompositionErrorCode.unavailable:
        case CompositionErrorCode.failed:
        case CompositionErrorCode.cancelled:
          return NativeCompositionAck.invalid;
      }
    }
  }

  Future<NativeCompositionAck> _sendViewport(CompositionViewport viewport) {
    return _sendCommand('viewport', <String, Object?>{
      'revision': _viewportRevision,
      ...viewport.toWire(),
    });
  }

  // ----------------------------------------------------------------
  // Public API
  // ----------------------------------------------------------------

  /// Marks the start of a new media load and returns its media generation.
  ///
  /// Completes first-frame waiters of older generations with `superseded`,
  /// clears danmaku state and resets the timeline generation to zero.
  int beginMedia([int requestToken = 0]) {
    final generation = ++_mediaGeneration;
    _timelineGeneration = 0;
    _lastClock = null;
    _lastClockTimelineGeneration = null;
    _seenDanmakuIds.clear();
    _seenDanmakuIdOrder.clear();
    _batchCounter = 0;
    _pendingCommands.clear();
    _pendingMediaStarts
      ..clear()
      ..add(generation);
    _pendingRequestTokens
      ..clear()
      ..[generation] = requestToken;

    final pending = List<Completer<FirstFrameResult>>.of(
      _firstFrameWaiters.values,
    );
    _firstFrameWaiters.clear();
    for (final waiter in pending) {
      if (!waiter.isCompleted) {
        waiter.complete(
          const FirstFrameResult(
            outcome: NativeCompositionFirstFrameOutcome.superseded,
          ),
        );
      }
    }

    _updateStatus(mediaGen: generation, timelineGen: 0);

    if (_bindingReady) {
      unawaited(_sendPendingMediaStart());
    }
    return generation;
  }

  /// Waits for the first committed frame of [mediaGeneration].
  ///
  /// The result is one-shot per generation and replays for later callers.
  Future<FirstFrameResult> firstFrame(int mediaGeneration) {
    final cached = _firstFrameResults[mediaGeneration];
    if (cached != null) return Future<FirstFrameResult>.value(cached);
    if (mediaGeneration < _mediaGeneration ||
        _host == NativeCompositionHost.texture) {
      return Future<FirstFrameResult>.value(
        const FirstFrameResult(
          outcome: NativeCompositionFirstFrameOutcome.superseded,
        ),
      );
    }
    final completer = _firstFrameWaiters.putIfAbsent(
      mediaGeneration,
      Completer<FirstFrameResult>.new,
    );
    return completer.future;
  }

  void _resolveFirstFrame(int mediaGen, FirstFrameResult result) {
    if (_firstFrameResults.containsKey(mediaGen)) return;
    _firstFrameResults[mediaGen] = result;
    final waiter = _firstFrameWaiters.remove(mediaGen);
    if (waiter != null && !waiter.isCompleted) waiter.complete(result);
  }

  /// Pushes layout and fit intent. Consecutive updates coalesce to the latest
  /// value; the returned revision describes the final geometry.
  int setViewport(CompositionViewport viewport) {
    if (_disposed) return _viewportRevision;
    if (viewport == _lastRequestedViewport) return _viewportRevision;
    _lastRequestedViewport = viewport;
    final revision = ++_viewportRevision;
    if (_host == NativeCompositionHost.native && _bindingConfirmed) {
      unawaited(_sendViewport(viewport));
    } else {
      _pendingViewport = viewport;
    }
    return revision;
  }

  /// Pushes a new color intent and returns the configuration revision.
  ///
  /// The native side reports the outcome for this revision asynchronously via
  /// status updates (`colorRevision`).
  int setColorIntent(ColorIntent intent) {
    final revision = ++_colorRevision;
    if (_disposed) return revision;
    final payload = <String, Object?>{'revision': revision, ...intent.toWire()};
    if (!_bindingReady) {
      _pendingColorIntent = intent;
      return revision;
    }
    unawaited(_sendCommand('color', payload));
    return revision;
  }

  /// Pushes a complete subtitle snapshot. Empty [SubtitleSnapshot.lines]
  /// clears the native layer immediately.
  NativeCompositionAck setSubtitle(SubtitleSnapshot snapshot) {
    final revision = ++_subtitleRevision;
    final payload = <String, Object?>{
      'revision': revision,
      ...snapshot.toWire(),
    };
    if (!_bindingReady || !isMediaGenerationActive(_mediaGeneration)) {
      _enqueuePendingCommand('subtitle', payload);
      return NativeCompositionAck.accepted;
    }
    unawaited(_sendCommand('subtitle', payload));
    return NativeCompositionAck.accepted;
  }

  /// Appends one danmaku batch.
  ///
  /// Duplicate item ids are dropped. Returns `invalid` for batches violating
  /// the size limits and `stale` for out-of-order batch ids. Fire-and-forget:
  /// if the native host later replies `busy`, the reserved ids are rolled back
  /// so a subsequent retry can deliver them.
  NativeCompositionAck appendDanmaku(DanmakuBatch batch) {
    if (_disposed) return NativeCompositionAck.stale;
    if (!batch.isValid) return NativeCompositionAck.invalid;
    if (batch.batchId != 0 && batch.batchId <= _batchCounter) {
      return NativeCompositionAck.stale;
    }
    unawaited(appendDanmakuAsync(batch));
    return NativeCompositionAck.accepted;
  }

  /// Appends one danmaku batch and completes with the native ack. When the
  /// native ack is not `accepted`, ids reserved for this batch are released
  /// from `_seenDanmakuIds` so retrying the items is not suppressed as dupes.
  Future<NativeCompositionAck> appendDanmakuAsync(DanmakuBatch batch) async {
    if (_disposed) return NativeCompositionAck.stale;
    if (!batch.isValid) return NativeCompositionAck.invalid;
    if (batch.batchId != 0 && batch.batchId <= _batchCounter) {
      return NativeCompositionAck.stale;
    }
    final List<DanmakuItem> filtered = <DanmakuItem>[];
    final List<int> addedIds = <int>[];
    for (final item in batch.items) {
      if (_seenDanmakuIds.add(item.id)) {
        filtered.add(item);
        addedIds.add(item.id);
        _seenDanmakuIdOrder.addLast(item.id);
      }
    }
    _pruneSeenDanmakuIds();
    if (batch.batchId > _batchCounter) _batchCounter = batch.batchId;
    if (filtered.isEmpty) return NativeCompositionAck.accepted;
    final filteredBatch = DanmakuBatch(
      batchId: batch.batchId,
      fromUs: batch.fromUs,
      toUs: batch.toUs,
      items: filtered,
    );
    if (!_bindingReady || !isMediaGenerationActive(_mediaGeneration)) {
      _enqueuePendingCommand('danmaku', filteredBatch.toWire());
      return NativeCompositionAck.accepted;
    }
    final ack = await _sendCommand('danmaku', filteredBatch.toWire());
    if (ack != NativeCompositionAck.accepted) {
      _rollbackSeenDanmakuIds(addedIds);
    }
    return ack;
  }

  /// Pushes the playback clock anchor. Coalesces with the previous anchor of
  /// the same timeline generation.
  NativeCompositionAck setClock(CompositionClock clock) {
    if (_disposed) return NativeCompositionAck.stale;
    if (!clock.rate.isFinite || clock.rate <= 0) {
      return NativeCompositionAck.invalid;
    }
    if (_lastClockTimelineGeneration != _timelineGeneration) {
      _lastClockTimelineGeneration = _timelineGeneration;
      _lastClock = null;
    }
    if (_lastClock == clock) return NativeCompositionAck.accepted;
    _lastClock = clock;
    if (!_bindingReady || !isMediaGenerationActive(_mediaGeneration)) {
      _enqueuePendingCommand('clock', clock.toWire());
      return NativeCompositionAck.accepted;
    }
    unawaited(_sendCommand('clock', clock.toWire()));
    return NativeCompositionAck.accepted;
  }

  /// Updates native overlay options without rebuilding video.
  NativeCompositionAck setOptions(CompositionOverlayOptions options) {
    if (_disposed) return NativeCompositionAck.stale;
    if (!options.area.isFinite ||
        options.area <= 0 ||
        !options.opacity.isFinite ||
        options.opacity < 0 ||
        !options.fontSize.isFinite ||
        options.fontSize <= 0) {
      return NativeCompositionAck.invalid;
    }
    final revision = ++_optionsRevision;
    final payload = <String, Object?>{
      'revision': revision,
      ...options.toWire(),
    };
    if (!_bindingReady || !isMediaGenerationActive(_mediaGeneration)) {
      _enqueuePendingCommand('options', payload);
      return NativeCompositionAck.accepted;
    }
    unawaited(_sendCommand('options', payload));
    return NativeCompositionAck.accepted;
  }

  /// Resets the overlay timeline after a seek or track switch.
  ///
  /// Invalidates old cues without rebuilding the renderer.
  NativeCompositionAck resetTimeline(String reason, {required int targetUs}) {
    if (_disposed) return NativeCompositionAck.stale;
    if (targetUs < 0) return NativeCompositionAck.invalid;
    final generation = ++_timelineGeneration;
    _lastClock = null;
    _lastClockTimelineGeneration = generation;
    _seenDanmakuIds.clear();
    _seenDanmakuIdOrder.clear();
    _batchCounter = 0;
    _pendingCommands.removeWhere((command) => command.op == 'danmaku');
    _updateStatus(timelineGen: generation);
    final payload = <String, Object?>{
      'timelineGen': generation,
      'reason': reason,
      'targetUs': targetUs,
    };
    if (!_bindingReady || !isMediaGenerationActive(_mediaGeneration)) {
      _enqueuePendingCommand('resetTimeline', payload, timelineGen: generation);
      return NativeCompositionAck.accepted;
    }
    unawaited(_sendCommand('resetTimeline', payload, timelineGen: generation));
    return NativeCompositionAck.accepted;
  }

  /// Requests a full snapshot of the native status.
  Future<CompositionStatus?> snapshot() async {
    if (_disposed) return null;
    try {
      final Object? raw = await _commands.invoke(
        'snapshot',
        CompositionEnvelope(
          op: 'snapshot',
          hostId: _hostId,
          bindingId: _bindingId == 0 ? null : _bindingId,
          outputEpoch: _outputEpoch == 0 ? null : _outputEpoch,
          seq: ++_seq,
        ).toWire(),
      );
      _onStatusEvent(_payloadOf(raw));
    } catch (_) {
      // Return the last known status.
    }
    return _status.value;
  }

  /// Fetches raw overlay diagnostics (`overlay` and `overlayPerf` maps) from
  /// the native host without disturbing the controller's status listenable.
  /// Used by diagnostics and automated A/B benchmarks.
  Future<Map<String, Object?>> overlayDiagnostics({
    bool resetPerf = false,
  }) async {
    if (_disposed || _host != NativeCompositionHost.native) {
      return <String, Object?>{
        'activeHost':
            _host == NativeCompositionHost.native ? 'native' : 'texture',
      };
    }
    try {
      final envelope = CompositionEnvelope(
        op: 'snapshot',
        hostId: _hostId,
        bindingId: _bindingId == 0 ? null : _bindingId,
        outputEpoch: _outputEpoch == 0 ? null : _outputEpoch,
        seq: ++_seq,
      ).toWire();
      final Map<String, Object?> request = resetPerf
          ? <String, Object?>{...envelope, 'resetPerf': true}
          : envelope;
      final Object? raw = await _commands.invoke('snapshot', request);
      final map = _payloadOf(raw);
      final overlay = map['overlay'];
      final perf = map['overlayPerf'];
      return <String, Object?>{
        'activeHost':
            _host == NativeCompositionHost.native ? 'native' : 'texture',
        'nativeReady': _nativeReady,
        'timelineGen': _timelineGeneration,
        if (overlay is Map) 'overlay': Map<String, Object?>.from(overlay),
        if (perf is Map) 'overlayPerf': Map<String, Object?>.from(perf),
      };
    } catch (_) {
      return <String, Object?>{
        'activeHost':
            _host == NativeCompositionHost.native ? 'native' : 'texture',
      };
    }
  }

  /// Releases the native binding and output. Idempotent; never disposes the
  /// application-owned [Player].
  Future<void> dispose() {
    _disposeFuture ??= _dispose();
    return _disposeFuture!;
  }

  Future<void> _dispose() async {
    if (_disposeStarted) return;
    _disposeStarted = true;
    _disposed = true;
    _cancelBindingTimers();

    for (final waiter in _firstFrameWaiters.values) {
      if (!waiter.isCompleted) {
        waiter.complete(
          const FirstFrameResult(
            outcome: NativeCompositionFirstFrameOutcome.cancelled,
          ),
        );
      }
    }
    _firstFrameWaiters.clear();
    if (!_readyCompleter.isCompleted) {
      _readyCompleter.complete(
        const ReadyResult(
          NativeCompositionReadyOutcome.cancelled,
          reason: 'disposed',
        ),
      );
    }
    _completeControllerGate();

    try {
      await _eventSubscription.cancel();
    } catch (_) {}

    if (_bindingConfirmed || _nativeReady) {
      try {
        await _commands.invoke(
          'detach',
          CompositionEnvelope(
            op: 'detach',
            hostId: _hostId,
            bindingId: _bindingId,
            outputEpoch: _outputEpoch,
            seq: ++_seq,
            payload: <String, Object?>{'bindingId': _bindingId},
          ).toWire(),
        );
      } catch (_) {
        // Shutdown drain is best effort; the Player is being destroyed.
      }
    }

    // Do not call PlatformVideoController.dispose() here: it only disposes
    // Dart ValueNotifiers and never releases the native VideoOutput. Native
    // texture outputs register their own cleanup in player.platform.release
    // and Player.dispose() awaits them before terminating the mpv handle.
    // Disposing the notifiers early makes that release callback throw on
    // double disposal and skip VideoOutputManager.Dispose, leaving a live
    // mpv render context behind.
    _ownedTextureController = null;
    textureFallbackVideoController.value = null;
    textureFallbackVideoController.dispose();
    _status.dispose();
  }

  void _updateStatus({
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
    bool clearFallbackReason = false,
    CompositionCapabilities? capabilities,
    int? lastEventSeq,
    int? mediaGen,
    int? timelineGen,
    int? outputEpoch,
  }) {
    if (_disposed) return;
    _status.value = _status.value.copyWith(
      state: state,
      nativeReady: nativeReady,
      requestedRenderer: requestedRenderer,
      activeRenderer: activeRenderer,
      activeHost: activeHost,
      graphics: graphics,
      inputTransfer: inputTransfer,
      outputTransfer: outputTransfer,
      primaries: primaries,
      surfaceFormat: surfaceFormat,
      displayId: displayId,
      headroom: headroom,
      colorRevision: colorRevision,
      overlayOwner: overlayOwner,
      fallbackReason: fallbackReason,
      clearFallbackReason: clearFallbackReason,
      capabilities: capabilities,
      lastEventSeq: lastEventSeq,
      mediaGen: mediaGen,
      timelineGen: timelineGen,
      outputEpoch: outputEpoch,
    );
  }

  static int? _asInt(Object? raw) {
    if (raw is int) return raw;
    if (raw is num && raw == raw.roundToDouble()) return raw.toInt();
    return null;
  }

  /// Test-only: forces the controller into the texture path as if native
  /// setup had failed, without waiting for the binding timeout.
  @visibleForTesting
  void debugFallbackToTexture(String reason) => _fallbackToTexture(reason);
}

class _PendingCommand {
  const _PendingCommand({
    required this.op,
    required this.payload,
    this.mediaGen,
    this.timelineGen,
  });

  final String op;
  final Map<String, Object?> payload;
  final int? mediaGen;
  final int? timelineGen;
}

T _decodeEnum<T extends Enum>(List<T> values, Object? raw, T fallback) {
  if (raw is String) {
    for (final value in values) {
      if (value.name == raw) return value;
    }
  }
  return fallback;
}
