/// This file is a part of media_kit (https://github.com/media-kit/media-kit).
///
/// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
/// All rights reserved.
/// Use of this source code is governed by MIT license that can be found in the LICENSE file.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';

import 'package:media_kit_video/src/native_composition/composition_platform.dart';
import 'package:media_kit_video/src/native_composition/composition_protocol.dart';
import 'package:media_kit_video/src/native_composition/native_composition_controller.dart';
import 'package:media_kit_video/src/video_controller/platform_video_controller.dart';
import 'package:media_kit_video/src/video_controller/video_controller.dart';

class _FakePlatformPlayer extends PlatformPlayer {
  _FakePlatformPlayer() : super(configuration: const PlayerConfiguration());

  Future<int> Function() handleProvider = () async => 42;

  @override
  Future<int> get handle => handleProvider();

  bool get isReleased => release.every((_) => true);
}

class _FakeCommands implements CompositionCommands {
  final List<(String, Object?)> calls = <(String, Object?)>[];
  final Completer<Object?> prepareCompleter = Completer<Object?>();
  Object? Function(String method, Object? arguments)? responder;

  @override
  Future<Object?> invoke(String method, [Object? arguments]) {
    calls.add((method, arguments));
    final custom = responder?.call(method, arguments);
    if (custom != null) return Future<Object?>.value(custom);
    if (method == 'prepare') return prepareCompleter.future;
    return Future<Object?>.value(<String, Object?>{'ack': 'accepted'});
  }

  List<Map<String, Object?>> envelopesFor(String op) => calls
      .where((entry) => entry.$1 == op)
      .map(
        (entry) => Map<String, Object?>.from(entry.$2! as Map),
      )
      .toList();
}

class _FakeEvents {
  final StreamController<Object?> controller =
      StreamController<Object?>.broadcast();

  CompositionEvents asTransport() => _FakeEventsTransport(controller.stream);
}

class _FakeEventsTransport implements CompositionEvents {
  _FakeEventsTransport(this.stream);

  @override
  final Stream<Object?> stream;
}

Player _fakePlayer() => Player(platformPlayer: _FakePlatformPlayer());

const CompositionOptions _nativeOptions = CompositionOptions(
  platformSupportOverride: true,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('composition protocol', () {
    test('envelope round-trips and rejects wrong versions', () {
      final envelope = CompositionEnvelope(
        op: 'clock',
        hostId: 'h1',
        bindingId: 12,
        outputEpoch: 2,
        mediaGen: 4,
        timelineGen: 1,
        seq: 35,
        payload: const <String, Object?>{
          'positionUs': 42000000,
          'rate': 1.25,
          'playing': true,
          'buffering': false,
        },
      );
      final wire = envelope.toWire();
      final parsed = CompositionEnvelope.tryFromWire(wire);
      expect(parsed, isNotNull);
      expect(parsed!.op, 'clock');
      expect(parsed.hostId, 'h1');
      expect(parsed.bindingId, 12);
      expect(parsed.payload['positionUs'], 42000000);

      final wrongVersion = Map<String, Object?>.from(wire)..['v'] = 99;
      expect(CompositionEnvelope.tryFromWire(wrongVersion), isNull);
      expect(
          CompositionEnvelope.tryFromWire(<String, Object?>{'v': 1}), isNull);
    });

    test('geometry solver matches native contain/cover math', () {
      final contain = computeCompositionGeometry(
        viewportWidth: 1000,
        viewportHeight: 800,
        aspectRatio: 16 / 9,
      );
      expect(contain.contentRect.left, closeTo(0, 1e-9));
      expect(contain.contentRect.top, closeTo(118.75, 1e-9));
      expect(contain.contentRect.width, closeTo(1000, 1e-9));
      expect(contain.contentRect.height, closeTo(562.5, 1e-9));
      expect(contain.visibleRect, contain.contentRect);

      final cover = computeCompositionGeometry(
        viewportWidth: 1000,
        viewportHeight: 800,
        aspectRatio: 16 / 9,
        fit: NativeCompositionFit.cover,
      );
      expect(cover.contentRect.left, closeTo(-211.111111, 1e-5));
      expect(cover.contentRect.width, closeTo(1422.222222, 1e-5));
      expect(cover.visibleRect.width, closeTo(1000, 1e-5));
      expect(cover.visibleRect.height, closeTo(800, 1e-5));

      final fill = computeCompositionGeometry(
        viewportWidth: 1000,
        viewportHeight: 800,
        aspectRatio: 4 / 3,
        fit: NativeCompositionFit.fill,
      );
      expect(fill.contentRect, const Rect.fromLTWH(0, 0, 1000, 800));

      final degenerate = computeCompositionGeometry(
        viewportWidth: 0,
        viewportHeight: 800,
        aspectRatio: 16 / 9,
      );
      expect(degenerate.contentRect, Rect.zero);
      expect(degenerate.visibleRect, Rect.zero);
    });

    test('stable wire names do not depend on ordinals', () {
      expect(NativeCompositionFit.values.map((e) => e.name).toList(), [
        'contain',
        'cover',
        'fill',
      ]);
      expect(NativeCompositionAck.values.map((e) => e.name).toList(), [
        'accepted',
        'stale',
        'invalid',
        'busy',
      ]);
      expect(NativeCompositionState.values.map((e) => e.name).toList(), [
        'initializing',
        'nativeReady',
        'textureFallback',
        'unavailable',
      ]);
      expect(SubtitleOwner.values.map((e) => e.name).toList(), [
        'mpv',
        'nativeText',
        'flutterText',
        'none',
      ]);
    });
  });

  group('NativeCompositionController', () {
    test('create is synchronous and assigns a stable hostId', () {
      final player = _fakePlayer();
      final commands = _FakeCommands();
      final events = _FakeEvents();

      final controller = NativeCompositionController.create(
        player,
        options: _nativeOptions,
        commands: commands,
        events: events.asTransport(),
      );

      expect(controller.hostId, startsWith('h'));
      expect(controller.videoController.player, same(player));
      expect(
        controller.status.value.state,
        NativeCompositionState.initializing,
      );

      // Host id is never reused.
      final second = NativeCompositionController.create(
        _fakePlayer(),
        options: _nativeOptions,
        commands: _FakeCommands(),
        events: _FakeEvents().asTransport(),
      );
      expect(second.hostId, isNot(controller.hostId));
    });

    test('prepare returns binding and contextReady completes ready', () async {
      final player = _fakePlayer();
      final commands = _FakeCommands();
      final events = _FakeEvents();

      final controller = NativeCompositionController.create(
        player,
        options: _nativeOptions,
        commands: commands,
        events: events.asTransport(),
      );

      await Future<void>.delayed(Duration.zero);
      expect(commands.envelopesFor('prepare'), hasLength(1));
      final prepare = commands.envelopesFor('prepare').first;
      expect(prepare['v'], kNativeCompositionProtocolVersion);
      expect(prepare['hostId'], controller.hostId);
      expect((prepare['payload'] as Map)['handle'], 42);

      commands.prepareCompleter.complete(<String, Object?>{
        'bindingId': 12,
        'outputEpoch': 2,
      });
      await Future<void>.delayed(Duration.zero);

      expect(controller.activeHost, NativeCompositionHost.texture);
      events.controller.add(<String, Object?>{
        'v': 1,
        'hostId': controller.hostId,
        'bindingId': 12,
        'outputEpoch': 2,
        'eventSeq': 1,
        'op': 'contextReady',
        'payload': <String, Object?>{'activeRenderer': 'gpu-next'},
      });

      final ready = await controller.ready;
      expect(ready.outcome, NativeCompositionReadyOutcome.nativeReady);
      expect(ready.bindingId, 12);
      expect(ready.outputEpoch, 2);
      expect(controller.activeHost, NativeCompositionHost.native);
      expect(controller.status.value.state, NativeCompositionState.nativeReady);
      expect(controller.status.value.activeRenderer, 'gpu-next');

      await controller.dispose();
      expect(commands.envelopesFor('detach'), hasLength(1));
    });

    test('viewport updates are sent after binding', () async {
      final player = _fakePlayer();
      final commands = _FakeCommands();
      final events = _FakeEvents();
      final controller = NativeCompositionController.create(
        player,
        options: _nativeOptions,
        commands: commands,
        events: events.asTransport(),
      );

      final revision = controller.setViewport(
        const CompositionViewport(width: 1280, height: 720),
      );
      expect(revision, 1);
      // Queued until the binding is established.
      expect(commands.envelopesFor('viewport'), isEmpty);

      await Future<void>.delayed(Duration.zero);
      commands.prepareCompleter.complete(<String, Object?>{
        'bindingId': 1,
        'outputEpoch': 1,
      });
      await Future<void>.delayed(Duration.zero);

      final sent = commands.envelopesFor('viewport');
      expect(sent, hasLength(1));
      expect((sent.first['payload'] as Map)['revision'], 1);
      expect((sent.first['payload'] as Map)['fit'], 'contain');

      final duplicateRevision = controller.setViewport(
        const CompositionViewport(width: 1280, height: 720),
      );
      expect(duplicateRevision, 1);
      final changedRevision = controller.setViewport(
        const CompositionViewport(width: 1280, height: 800),
      );
      expect(changedRevision, 2);
      expect(
          controller.setViewport(
            const CompositionViewport(width: 1280, height: 720),
          ),
          3);

      await controller.dispose();
    });

    test('beginMedia bumps generation and supersedes old waiters', () async {
      final controller = NativeCompositionController.create(
        _fakePlayer(),
        options: _nativeOptions,
        commands: _FakeCommands(),
        events: _FakeEvents().asTransport(),
      );

      final firstGeneration = controller.beginMedia(7);
      final firstFrameFuture = controller.firstFrame(firstGeneration);
      final nextGeneration = controller.beginMedia(8);
      expect(nextGeneration, firstGeneration + 1);

      final superseded = await firstFrameFuture;
      expect(
        superseded.outcome,
        NativeCompositionFirstFrameOutcome.superseded,
      );
      expect(controller.mediaGeneration, nextGeneration);
      expect(controller.timelineGeneration, 0);

      await controller.dispose();
    });

    test('first-frame event is attributed to current media generation',
        () async {
      final player = _fakePlayer();
      final commands = _FakeCommands();
      final events = _FakeEvents();
      final controller = NativeCompositionController.create(
        player,
        options: _nativeOptions,
        commands: commands,
        events: events.asTransport(),
      );
      await Future<void>.delayed(Duration.zero);
      commands.prepareCompleter.complete(<String, Object?>{
        'bindingId': 3,
        'outputEpoch': 1,
      });
      await Future<void>.delayed(Duration.zero);

      events.controller.add(const CompositionEnvelope(
        op: 'contextReady',
        hostId: '',
        eventSeq: 1,
      ).toWire());
      await controller.ready;

      final generation = controller.beginMedia(1);
      final wait = controller.firstFrame(generation);
      // Rebinding a new hostId would be required for the host filter; use a
      // direct event for the same host.
      events.controller.add(<String, Object?>{
        'v': 1,
        'hostId': controller.hostId,
        'bindingId': 3,
        'outputEpoch': 1,
        'mediaGen': generation,
        'timelineGen': 0,
        'eventSeq': 2,
        'op': 'firstFrame',
        'payload': <String, Object?>{
          'evidence': 'submitted',
          'renderer': 'gpu-next',
          'colorRevision': 3,
          'widthPx': 3840,
          'heightPx': 2160,
        },
      });
      final result = await wait;
      expect(result.outcome, NativeCompositionFirstFrameOutcome.submitted);
      expect(result.evidence, NativeCompositionFrameEvidence.submitted);
      expect(result.widthPx, 3840);
      expect(result.colorRevision, 3);

      // Replays the same outcome.
      final replay = await controller.firstFrame(generation);
      expect(replay.widthPx, 3840);

      await controller.dispose();
    });

    test('prepare failure falls back to texture when allowed', () async {
      final player = _fakePlayer();
      final commands = _FakeCommands();
      commands.responder = (method, arguments) {
        if (method == 'prepare') {
          throw PlatformException(
            code: 'unsupportedVersion',
            message: 'unsupportedVersion',
          );
        }
        return null;
      };
      final controller = NativeCompositionController.create(
        player,
        options: _nativeOptions,
        commands: commands,
        events: _FakeEvents().asTransport(),
      );
      final ready = await controller.ready;
      expect(ready.outcome, NativeCompositionReadyOutcome.textureReady);
      expect(ready.reason, contains('unsupportedVersion'));
      expect(
        controller.status.value.state,
        NativeCompositionState.textureFallback,
      );
      expect(controller.status.value.fallbackReason, isNotNull);
      await controller.dispose();
      // Never dropped into the native host.
      expect(controller.activeHost, NativeCompositionHost.texture);
    });

    test('prepare failure reports failed when fallback disallowed', () async {
      final commands = _FakeCommands();
      commands.responder = (method, arguments) {
        if (method == 'prepare') {
          throw PlatformException(code: 'unsupportedVersion', message: 'old');
        }
        return null;
      };
      final controller = NativeCompositionController.create(
        _fakePlayer(),
        options: const CompositionOptions(
          presentation: NativeCompositionPresentation.nativePreferred,
          allowTextureFallback: false,
          platformSupportOverride: true,
        ),
        commands: commands,
        events: _FakeEvents().asTransport(),
      );
      final ready = await controller.ready;
      expect(ready.outcome, NativeCompositionReadyOutcome.failed);
      expect(
        controller.status.value.state,
        NativeCompositionState.unavailable,
      );
      await controller.dispose();
    });

    test('binding timeout cancels prepare and falls back', () async {
      final commands = _FakeCommands();
      final controller = NativeCompositionController.create(
        _fakePlayer(),
        options: const CompositionOptions(
          bindingTimeout: Duration(milliseconds: 10),
          platformSupportOverride: true,
        ),
        commands: commands,
        events: _FakeEvents().asTransport(),
      );
      await Future<void>.delayed(Duration.zero);
      commands.prepareCompleter.complete(<String, Object?>{
        'bindingId': 5,
        'outputEpoch': 1,
      });

      final ready = await controller.ready;
      expect(ready.outcome, NativeCompositionReadyOutcome.textureReady);
      expect(ready.reason, 'bindingTimeout');
      expect(commands.envelopesFor('cancelPrepare'), isNotEmpty);
      await controller.dispose();
    });

    test('danmaku dedupe, validation and stale handling', () async {
      final commands = _FakeCommands();
      final controller = NativeCompositionController.create(
        _fakePlayer(),
        options: _nativeOptions,
        commands: commands,
        events: _FakeEvents().asTransport(),
      );
      await Future<void>.delayed(Duration.zero);
      commands.prepareCompleter.complete(<String, Object?>{
        'bindingId': 1,
        'outputEpoch': 1,
      });
      await Future<void>.delayed(Duration.zero);

      const batch = DanmakuBatch(
        batchId: 1,
        fromUs: 0,
        toUs: 5000000,
        items: <DanmakuItem>[
          DanmakuItem(id: 1, startUs: 0, text: 'a', argb: 0xFFFFFFFF),
          DanmakuItem(id: 2, startUs: 1, text: 'b', argb: 0xFFFFFFFF),
        ],
      );
      expect(controller.appendDanmaku(batch), NativeCompositionAck.accepted);
      // Duplicate batch id is stale.
      expect(controller.appendDanmaku(batch), NativeCompositionAck.stale);
      // Empty text is invalid.
      expect(
        controller.appendDanmaku(
          const DanmakuBatch(
            batchId: 2,
            fromUs: 0,
            toUs: 1,
            items: <DanmakuItem>[
              DanmakuItem(id: 3, startUs: 0, text: '', argb: 0),
            ],
          ),
        ),
        NativeCompositionAck.invalid,
      );
      // Duplicate item ids are dropped across batches.
      expect(
        controller.appendDanmaku(
          const DanmakuBatch(
            batchId: 3,
            fromUs: 0,
            toUs: 1,
            items: <DanmakuItem>[
              DanmakuItem(id: 1, startUs: 0, text: 'dup', argb: 0),
              DanmakuItem(id: 4, startUs: 0, text: 'new', argb: 0),
            ],
          ),
        ),
        NativeCompositionAck.accepted,
      );
      await Future<void>.delayed(Duration.zero);
      final sent = commands.envelopesFor('danmaku');
      expect(sent, hasLength(2));
      final secondItems = (sent[1]['payload'] as Map)['items'] as List<Object?>;
      expect(secondItems.length, 1);
      expect((secondItems.single as Map)['id'], 4);

      await controller.dispose();
    });

    test('resetTimeline bumps timeline generation and clears clock', () async {
      final commands = _FakeCommands();
      final controller = NativeCompositionController.create(
        _fakePlayer(),
        options: _nativeOptions,
        commands: commands,
        events: _FakeEvents().asTransport(),
      );
      await Future<void>.delayed(Duration.zero);
      commands.prepareCompleter.complete(<String, Object?>{
        'bindingId': 1,
        'outputEpoch': 1,
      });
      await Future<void>.delayed(Duration.zero);

      expect(
        controller.setClock(
          const CompositionClock(positionUs: 100, playing: true),
        ),
        NativeCompositionAck.accepted,
      );
      // Identical anchor is coalesced.
      expect(
        controller.setClock(
          const CompositionClock(positionUs: 100, playing: true),
        ),
        NativeCompositionAck.accepted,
      );
      await Future<void>.delayed(Duration.zero);
      expect(commands.envelopesFor('clock'), hasLength(1));

      expect(
        controller.resetTimeline('seek', targetUs: 5000000),
        NativeCompositionAck.accepted,
      );
      expect(controller.timelineGeneration, 1);
      await Future<void>.delayed(Duration.zero);
      final reset = commands.envelopesFor('resetTimeline');
      expect(reset, hasLength(1));
      expect((reset.first['payload'] as Map)['timelineGen'], 1);
      expect((reset.first['payload'] as Map)['targetUs'], 5000000);

      // Invalid clock rate is rejected.
      expect(
        controller.setClock(const CompositionClock(positionUs: 1, rate: 0)),
        NativeCompositionAck.invalid,
      );

      await controller.dispose();
    });

    test('resetTimeline allows restarted danmaku batch ids and item ids',
        () async {
      final commands = _FakeCommands();
      final controller = NativeCompositionController.create(
        _fakePlayer(),
        options: _nativeOptions,
        commands: commands,
        events: _FakeEvents().asTransport(),
      );
      await Future<void>.delayed(Duration.zero);
      commands.prepareCompleter.complete(<String, Object?>{
        'bindingId': 1,
        'outputEpoch': 1,
      });
      await Future<void>.delayed(Duration.zero);

      const batch = DanmakuBatch(
        batchId: 1,
        fromUs: 0,
        toUs: 5000000,
        items: <DanmakuItem>[
          DanmakuItem(id: 1, startUs: 0, text: 'a', argb: 0xFFFFFFFF),
        ],
      );
      expect(controller.appendDanmaku(batch), NativeCompositionAck.accepted);
      expect(controller.appendDanmaku(batch), NativeCompositionAck.stale);

      expect(
        controller.resetTimeline('seek', targetUs: 0),
        NativeCompositionAck.accepted,
      );
      // After a seek the window source restarts batch ids from 1 and resends
      // items from the new position, so both must be accepted again.
      expect(controller.appendDanmaku(batch), NativeCompositionAck.accepted);
      await Future<void>.delayed(Duration.zero);
      final sent = commands.envelopesFor('danmaku');
      expect(sent, hasLength(2));
      final resentItems = (sent[1]['payload'] as Map)['items'] as List<Object?>;
      expect(resentItems, hasLength(1));

      await controller.dispose();
    });

    test('dispose is idempotent and never disposes the Player', () async {
      final player = _fakePlayer();
      final controller = NativeCompositionController.create(
        player,
        options: _nativeOptions,
        commands: _FakeCommands(),
        events: _FakeEvents().asTransport(),
      );
      await controller.dispose();
      await controller.dispose();
      expect((player.platform as _FakePlatformPlayer).isReleased, isTrue);
    });

    test('textureOnly presentation never calls prepare', () async {
      final commands = _FakeCommands();
      final controller = NativeCompositionController.create(
        _fakePlayer(),
        options: const CompositionOptions(
          presentation: NativeCompositionPresentation.textureOnly,
          platformSupportOverride: true,
        ),
        commands: commands,
        events: _FakeEvents().asTransport(),
      );
      final ready = await controller.ready;
      expect(ready.outcome, NativeCompositionReadyOutcome.textureReady);
      expect(commands.calls, isEmpty);
      await controller.dispose();
    });

    test('status snapshot parses unknown fields as unknown', () async {
      final commands = _FakeCommands();
      commands.responder = (method, arguments) {
        if (method == 'snapshot') {
          return <String, Object?>{
            'state': 'nativeReady',
            'nativeReady': true,
            'activeRenderer': 'gpu-next',
            'outputTransfer': 'pq',
            'primaries': 'bt2020',
            'colorRevision': 3,
            'capabilities': <String, Object?>{
              'appKitView': true,
              'openGL': true,
              'gpuNext': true,
              'pq': false,
              'evidence': 'validated',
            },
          };
        }
        return null;
      };
      final controller = NativeCompositionController.create(
        _fakePlayer(),
        options: _nativeOptions,
        commands: commands,
        events: _FakeEvents().asTransport(),
      );
      await Future<void>.delayed(Duration.zero);
      commands.prepareCompleter.complete(<String, Object?>{
        'bindingId': 1,
        'outputEpoch': 1,
      });
      final status = await controller.snapshot();
      expect(status!.nativeReady, isTrue);
      expect(status.outputTransfer, 'pq');
      expect(status.primaries, 'bt2020');
      expect(status.capabilities.gpuNext, isTrue);
      expect(status.capabilities.pq, isFalse);
      expect(status.displayId, isNull);

      await controller.dispose();
    });
  });

  group('NativeCompositionController (platform gating)', () {
    test('status is exposed as ValueListenable', () {
      final controller = NativeCompositionController.create(
        _fakePlayer(),
        options: _nativeOptions,
        commands: _FakeCommands(),
        events: _FakeEvents().asTransport(),
      );
      expect(controller.status, isA<ValueListenable<CompositionStatus>>());
    });

    test('unsupported platform resolves to texture without prepare', () async {
      final commands = _FakeCommands();
      final controller = NativeCompositionController.create(
        _fakePlayer(),
        options: const CompositionOptions(platformSupportOverride: false),
        commands: commands,
        events: _FakeEvents().asTransport(),
      );
      final ready = await controller.ready;
      expect(ready.outcome, NativeCompositionReadyOutcome.textureReady);
      expect(ready.reason, 'unsupportedPlatform');
      expect(commands.calls, isEmpty);
      expect(controller.status.value.activeHost, 'textureAdapter');
      await controller.dispose();
    });

    test('gap in event sequence requests a snapshot', () async {
      final commands = _FakeCommands();
      final eventController = StreamController<Object?>.broadcast();
      commands.responder = (method, arguments) {
        if (method == 'snapshot') {
          return <String, Object?>{
            'state': 'nativeReady',
            'nativeReady': true,
            'lastEventSeq': 5,
          };
        }
        return null;
      };
      final controller = NativeCompositionController.create(
        _fakePlayer(),
        options: _nativeOptions,
        commands: commands,
        events: _FakeEventsTransport(eventController.stream),
      );
      await Future<void>.delayed(Duration.zero);
      commands.prepareCompleter.complete(<String, Object?>{
        'bindingId': 1,
        'outputEpoch': 1,
      });
      await Future<void>.delayed(Duration.zero);

      // eventSeq 3 arrives while nothing was displayed yet: gap -> snapshot.
      eventController.add(<String, Object?>{
        'v': 1,
        'hostId': controller.hostId,
        'eventSeq': 3,
        'op': 'status',
        'payload': <String, Object?>{'state': 'nativeReady'},
      });
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(commands.envelopesFor('snapshot'), isNotEmpty);
      expect(controller.status.value.lastEventSeq, 5);

      await controller.dispose();
      await eventController.close();
    });
  });
  group('ChannelCompositionCommands', () {
    test('falls back to per-host channel on MissingPluginException', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel(kNativeCompositionCommandsChannel),
        (_) async => throw MissingPluginException(),
      );
      final calls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('$kNativeCompositionChannelPrefix/commands/h9'),
        (call) async {
          calls.add(call.method);
          return <String, Object?>{'ack': 'accepted'};
        },
      );
      final commands = ChannelCompositionCommands(hostId: 'h9');
      final result =
          await commands.invoke('snapshot', <String, Object?>{'v': 1});
      expect(result, isA<Map>());
      expect(calls, ['snapshot']);
      await commands.invoke('snapshot', <String, Object?>{'v': 1});
      expect(calls, ['snapshot', 'snapshot']);

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel(kNativeCompositionCommandsChannel),
        null,
      );
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('$kNativeCompositionChannelPrefix/commands/h9'),
        null,
      );
    });

    test('uses shared channel when available', () async {
      final calls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel(kNativeCompositionCommandsChannel),
        (call) async {
          calls.add(call.method);
          return <String, Object?>{'ack': 'accepted'};
        },
      );
      final commands = ChannelCompositionCommands(hostId: 'h10');
      await commands.invoke('snapshot');
      await commands.invoke('snapshot');
      expect(calls, ['snapshot', 'snapshot']);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel(kNativeCompositionCommandsChannel),
        null,
      );
    });
  });

  group('NativeVideoHost', () {
    test('completes legacy first-frame future when readiness completes',
        () async {
      final player = _fakePlayer();
      final host = NativeVideoHost(
        player,
        const VideoControllerConfiguration(),
      );
      final readiness = Completer<Object?>();
      host.attachReadiness(readiness.future);
      var completed = false;
      host.waitUntilFirstFrameRendered.then((_) => completed = true);
      await Future<void>.delayed(Duration.zero);
      expect(completed, isFalse);
      readiness.complete(null);
      await Future<void>.delayed(Duration.zero);
      expect(completed, isTrue);
    });

    test('composition ignores a plain texture VideoController and creates one '
        'native host controller', () async {
      final player = _fakePlayer();
      final plain = VideoController(player);
      final configuration = const VideoControllerConfiguration(hwdec: 'auto');
      final controller = NativeCompositionController.create(
        player,
        options: const CompositionOptions(
          platformSupportOverride: false,
        ),
        videoController: plain,
        videoControllerConfiguration: configuration,
        commands: _FakeCommands(),
        events: _FakeEvents().asTransport(),
      );

      expect(controller.videoController, isNot(same(plain)));
      expect(controller.videoController.player, same(player));
      expect(controller.videoController.nativeHost, isA<NativeVideoHost>());
      expect(
        controller.videoController.nativeHost!.configuration.hwdec,
        'auto',
      );
      await controller.dispose();
    });

    test('composition reuses a supplied controller that already has a '
        'native host', () async {
      final player = _fakePlayer();
      final host = NativeVideoHost(
        player,
        const VideoControllerConfiguration(),
      );
      final existing = VideoController(player, nativeHost: host);
      final controller = NativeCompositionController.create(
        player,
        options: const CompositionOptions(
          platformSupportOverride: false,
        ),
        videoController: existing,
        commands: _FakeCommands(),
        events: _FakeEvents().asTransport(),
      );

      expect(controller.videoController, same(existing));
      await controller.dispose();
    });
  });
  group('NativeCompositionController start ordering', () {
    test('queues beginMedia and color until prepare and contextReady',
        () async {
      final commands = _FakeCommands();
      final events = _FakeEvents();
      final controller = NativeCompositionController.create(
        _fakePlayer(),
        options: _nativeOptions,
        commands: commands,
        events: events.asTransport(),
      );
      await Future<void>.delayed(Duration.zero);

      final generation = controller.beginMedia(9);
      controller.setColorIntent(const ColorIntent(forceSdr: true));
      expect(commands.envelopesFor('beginMedia'), isEmpty);
      expect(commands.envelopesFor('color'), isEmpty);

      commands.prepareCompleter.complete(<String, Object?>{
        'bindingId': 4,
        'outputEpoch': 1,
      });
      await Future<void>.delayed(Duration.zero);
      // Binding response alone is not readiness: wait for contextReady.
      expect(commands.envelopesFor('beginMedia'), isEmpty);

      events.controller.add(<String, Object?>{
        'v': 1,
        'hostId': controller.hostId,
        'bindingId': 4,
        'outputEpoch': 1,
        'eventSeq': 1,
        'op': 'contextReady',
        'payload': <String, Object?>{'activeRenderer': 'gpu-next'},
      });
      await controller.ready;
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      final begins = commands.envelopesFor('beginMedia');
      expect(begins, hasLength(1));
      expect((begins.single['payload'] as Map)['mediaGen'], generation);
      final colors = commands.envelopesFor('color');
      expect(colors, hasLength(1));
      expect((colors.single['payload'] as Map)['forceSdr'], isTrue);
      await controller.dispose();
    });

    test('only latest queued beginMedia is sent before ready', () async {
      final commands = _FakeCommands();
      final events = _FakeEvents();
      final controller = NativeCompositionController.create(
        _fakePlayer(),
        options: _nativeOptions,
        commands: commands,
        events: events.asTransport(),
      );
      await Future<void>.delayed(Duration.zero);
      controller.beginMedia(1);
      controller.beginMedia(2);
      commands.prepareCompleter.complete(<String, Object?>{
        'bindingId': 5,
        'outputEpoch': 1,
      });
      events.controller.add(<String, Object?>{
        'v': 1,
        'hostId': controller.hostId,
        'bindingId': 5,
        'outputEpoch': 1,
        'eventSeq': 1,
        'op': 'contextReady',
        'payload': <String, Object?>{'activeRenderer': 'gpu-next'},
      });
      await controller.ready;
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      final begins = commands.envelopesFor('beginMedia');
      expect(begins, hasLength(1));
      expect((begins.single['payload'] as Map)['mediaGen'], 2);
      await controller.dispose();
    });
  });

  group('VideoController native host gate', () {
    test('native host marks the player attached and completes the gate',
        () async {
      final platform = _FakePlatformPlayer();
      final player = Player(platformPlayer: platform);

      expect(platform.isVideoControllerAttached, isFalse);
      expect(platform.videoControllerCompleter.isCompleted, isFalse);

      final commands = _FakeCommands();
      final events = _FakeEvents();
      final controller = NativeCompositionController.create(
        player,
        options: _nativeOptions,
        commands: commands,
        events: events.asTransport(),
      );

      expect(platform.isVideoControllerAttached, isTrue);
      final gate = platform.waitForVideoControllerInitializationIfAttached;
      var gateCompleted = false;
      unawaited(gate.then((_) => gateCompleted = true));
      await Future<void>.delayed(Duration.zero);
      expect(gateCompleted, isFalse);

      commands.prepareCompleter.complete(<String, Object?>{
        'bindingId': 6,
        'outputEpoch': 1,
      });
      events.controller.add(<String, Object?>{
        'v': 1,
        'hostId': controller.hostId,
        'bindingId': 6,
        'outputEpoch': 1,
        'eventSeq': 1,
        'op': 'contextReady',
        'payload': <String, Object?>{'activeRenderer': 'gpu-next'},
      });
      await controller.ready;
      await Future<void>.delayed(Duration.zero);
      expect(gateCompleted, isTrue);
      expect(platform.videoControllerCompleter.isCompleted, isTrue);

      await controller.dispose();
    });
  });

  group('NativeCompositionController overlay hardening', () {
    Future<NativeCompositionController> readyController(
      _FakeCommands commands,
      _FakeEvents events,
    ) async {
      final controller = NativeCompositionController.create(
        _fakePlayer(),
        options: _nativeOptions,
        commands: commands,
        events: events.asTransport(),
      );
      await Future<void>.delayed(Duration.zero);
      commands.prepareCompleter.complete(<String, Object?>{
        'bindingId': 12,
        'outputEpoch': 2,
      });
      await Future<void>.delayed(Duration.zero);
      events.controller.add(<String, Object?>{
        'v': 1,
        'hostId': controller.hostId,
        'bindingId': 12,
        'outputEpoch': 2,
        'eventSeq': 1,
        'op': 'contextReady',
        'payload': <String, Object?>{'activeRenderer': 'gpu-next'},
      });
      await controller.ready;
      final gen = controller.beginMedia(1);
      expect(gen, greaterThan(0));
      await Future<void>.delayed(Duration.zero);
      return controller;
    }

    test('CompositionOverlayOptions visible wire and equality', () {
      const defaults = CompositionOverlayOptions();
      expect(defaults.visible, isTrue);
      expect(defaults.toWire()['visible'], isTrue);
      expect(
          defaults.toWire()['v'], isNull); // protocol version lives on envelope

      const hidden = CompositionOverlayOptions(visible: false);
      expect(hidden.visible, isFalse);
      expect(hidden.toWire()['visible'], isFalse);
      expect(hidden, isNot(equals(defaults)));
      expect(defaults, equals(const CompositionOverlayOptions(visible: true)));
    });

    test('appendDanmakuAsync rolls back ids on busy so retry delivers them',
        () async {
      final commands = _FakeCommands();
      final events = _FakeEvents();
      final controller = await readyController(commands, events);

      var busyNext = true;
      commands.responder = (method, arguments) {
        if (method == 'danmaku' && busyNext) {
          busyNext = false;
          return <String, Object?>{'ack': 'busy'};
        }
        return null;
      };

      const item = DanmakuItem(
        id: 10,
        startUs: 1000000,
        text: 'retry me',
        argb: 0xFFFFFFFF,
      );
      final ack1 = await controller.appendDanmakuAsync(
        const DanmakuBatch(
          batchId: 1,
          fromUs: 1000000,
          toUs: 6000000,
          items: <DanmakuItem>[item],
        ),
      );
      expect(ack1, NativeCompositionAck.busy);
      expect(controller.debugSeenDanmakuIdCount, 0);

      final sent1 = commands.envelopesFor('danmaku');
      expect(sent1, hasLength(1));
      expect(sent1.first['timelineGen'], controller.timelineGeneration);

      // Retry with a fresh batchId and the same item id: must be delivered.
      final ack2 = await controller.appendDanmakuAsync(
        const DanmakuBatch(
          batchId: 2,
          fromUs: 1000000,
          toUs: 6000000,
          items: <DanmakuItem>[item],
        ),
      );
      expect(ack2, NativeCompositionAck.accepted);
      expect(controller.debugSeenDanmakuIdCount, 1);
      final sent2 = commands.envelopesFor('danmaku');
      expect(sent2, hasLength(2));
      final items = (sent2.last['payload'] as Map)['items'] as List<Object?>;
      expect(items, hasLength(1));
      expect((items.first as Map)['id'], 10);

      // Synchronous wrapper still reports duplicate batchId as stale.
      expect(
        controller.appendDanmaku(
          const DanmakuBatch(
            batchId: 2,
            fromUs: 1000000,
            toUs: 6000000,
            items: <DanmakuItem>[item],
          ),
        ),
        NativeCompositionAck.stale,
      );
      await controller.dispose();
    });

    test('_seenDanmakuIds stays bounded under high volume', () async {
      final commands = _FakeCommands();
      final events = _FakeEvents();
      final controller = await readyController(commands, events);

      for (var batch = 1; batch <= 220; batch++) {
        final items = List<DanmakuItem>.generate(
          100,
          (i) => DanmakuItem(
            id: (batch - 1) * 100 + i,
            startUs: batch * 1000000,
            text: 'item ${(batch - 1) * 100 + i}',
            argb: 0xFFFFFFFF,
          ),
        );
        await controller.appendDanmakuAsync(
          DanmakuBatch(
            batchId: batch,
            fromUs: batch * 1000000,
            toUs: (batch + 5) * 1000000,
            items: items,
          ),
        );
      }
      expect(controller.debugSeenDanmakuIdCount, lessThanOrEqualTo(20000));
      expect(controller.debugSeenDanmakuIdCount, greaterThan(10000));
      await controller.dispose();
    });
  });
}
