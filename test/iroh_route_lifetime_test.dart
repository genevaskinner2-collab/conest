import 'dart:async';
import 'dart:typed_data';

import 'package:conest/src/iroh_transport.dart';
import 'package:conest/src/transport.dart';
import 'package:conest/src/transport_models.dart';
import 'package:flutter_test/flutter_test.dart';

class _Bridge implements NativeIrohDatagramBridge, NativeIrohNetworkAware {
  final frames = <(String, List<int>, List<String>, bool)>[];
  final media = <String>[];
  final mediaPermissions = <bool>[];
  final changes = <Completer<void>>[];
  Completer<void>? opening;
  Completer<void>? closing;
  Completer<IrohBridgeReceipt>? pending;
  Completer<IrohBridgeReceipt>? pendingMedia;
  final started = Completer<void>();
  final handedOff = Completer<void>();
  final sentMedia = Completer<void>();
  int starts = 0;
  int stops = 0;
  int refreshing = 0;
  int peak = 0;
  bool live = false;
  bool failSubscribe = false;
  bool accepted = true;
  bool relay = true;
  bool? reportedRelay;

  @override
  Stream<IrohBridgeInbound> get inbound => const Stream.empty();

  @override
  Stream<IrohBridgeDatagram> get datagrams =>
      failSubscribe ? throw StateError('unavailable') : const Stream.empty();

  @override
  Future<IrohBridgeStatus> start({
    required Uint8List secretKeySeed,
    required bool relayEnabled,
    required List<String> relayUrls,
  }) async {
    if (live) throw StateError('overlapping endpoints');
    starts++;
    live = true;
    if (!started.isCompleted) started.complete();
    await opening?.future;
    return IrohBridgeStatus(
      endpointId: 'local',
      relayEnabled: reportedRelay ?? relayEnabled,
      directAddresses: const [],
    );
  }

  @override
  Future<void> close() async {
    if (!live) throw StateError('double close');
    stops++;
    await closing?.future;
    live = false;
  }

  @override
  Future<void> networkChanged() async {
    if (!live) throw StateError('change after close');
    final waiting = Completer<void>();
    changes.add(waiting);
    refreshing++;
    if (refreshing > peak) peak = refreshing;
    try {
      await waiting.future;
    } finally {
      refreshing--;
    }
  }

  @override
  Future<IrohBridgeReceipt> sendEnvelope({
    required String remoteEndpointId,
    required Uint8List bytes,
    required bool allowRelay,
    List<String> directAddresses = const [],
  }) async {
    if (!live) throw StateError('handoff after close');
    frames.add((remoteEndpointId, bytes.toList(), directAddresses, allowRelay));
    if (!handedOff.isCompleted) handedOff.complete();
    final waiting = pending;
    pending = null;
    if (waiting != null) return waiting.future;
    return IrohBridgeReceipt(
      endpointId: remoteEndpointId,
      accepted: accepted,
      relayed: relay,
    );
  }

  @override
  Future<IrohBridgeReceipt> sendDatagram({
    required String remoteEndpointId,
    required Uint8List bytes,
    required bool allowRelay,
  }) async {
    if (!live) throw StateError('media after close');
    media.add(remoteEndpointId);
    mediaPermissions.add(allowRelay);
    if (!sentMedia.isCompleted) sentMedia.complete();
    final waiting = pendingMedia;
    pendingMedia = null;
    if (waiting != null) return waiting.future;
    return IrohBridgeReceipt(
      endpointId: remoteEndpointId,
      accepted: accepted,
      relayed: relay,
    );
  }
}

TransportPeer _peer(String endpoint, {bool allowRelay = true}) => TransportPeer(
  deviceId: 'dev-$endpoint',
  transportIdentity: endpoint,
  identityPinned: true,
  allowRelay: allowRelay,
  directAddresses: const ['192.0.2.1:41234'],
);

class _Harness {
  _Harness({this.relayEnabled = true});

  final bool relayEnabled;
  final bridge = _Bridge();
  DateTime now = DateTime.utc(2026, 12, 27);
  late final adapter = IrohTransportAdapter(
    bridge: bridge,
    secretKeySeed: Uint8List(32),
    relayEnabled: relayEnabled,
    expectedEndpointId: 'local',
    now: () => now,
  );

  Future<TransportPathKind> path(String key) async =>
      (await adapter.discoverRoutes(_peer(key))).single.path;

  Future<DeliveryReceipt> send(
    String key, {
    bool allowRelay = true,
    Future<Uint8List> Function()? seal,
    bool Function()? stale,
    void Function()? check,
  }) async {
    final peer = _peer(key, allowRelay: allowRelay);
    return adapter.sendEnvelope(
      peer: peer,
      route: (await adapter.discoverRoutes(peer)).single,
      envelope: TransportEnvelope(
        id: 'm-$key',
        recipientDeviceId: peer.deviceId,
        bytes: Uint8List(1),
        createdAt: now,
        seal: seal,
        sealIsStale: stale,
        beforeHandoff: check,
      ),
    );
  }
}

void main() {
  for (final (source, enabled, reported, peer) in [
    ('adapter', false, true, true),
    ('endpoint', true, false, true),
    ('contact', true, true, false),
    ('all enabled', true, true, true),
  ]) {
    test('Iroh applies $source relay policy before every handoff', () async {
      final h = _Harness(relayEnabled: enabled);
      h.bridge
        ..reportedRelay = reported
        ..relay = false;
      await h.adapter.start();
      addTearDown(h.adapter.stop);
      final held = h.bridge.pending = Completer<IrohBridgeReceipt>();
      final sent = h.send('peer', allowRelay: peer);
      await h.bridge.handedOff.future;
      held.completeError(StateError('obsolete address'));
      expect((await sent).accepted, isTrue);
      final media = await h.adapter.sendCallDatagram(
        peer: _peer('peer', allowRelay: peer),
        bytes: Uint8List(3),
      );
      expect(media.accepted, isTrue);
      final allowed = enabled && reported && peer;
      expect(h.bridge.frames.map((sent) => sent.$4), [allowed, allowed]);
      expect(h.bridge.mediaPermissions, [allowed]);
      h.bridge.relay = true;
      if (allowed) {
        expect((await h.send('peer')).accepted, isTrue);
        expect(await h.path('peer'), TransportPathKind.relayed);
      } else {
        await expectLater(
          h.send('peer', allowRelay: peer),
          throwsA(isA<StateError>()),
        );
        await expectLater(
          h.adapter.sendCallDatagram(
            peer: _peer('peer', allowRelay: peer),
            bytes: Uint8List(3),
          ),
          throwsA(isA<StateError>()),
        );
        expect(await h.path('peer'), TransportPathKind.direct);
      }
    });
  }

  test('Iroh cannot send after a media guard retires the interface', () async {
    final h = _Harness();
    await h.adapter.start();
    addTearDown(h.adapter.stop);
    late Future<void> change;
    await expectLater(
      h.adapter.sendCallDatagram(
        peer: _peer('call'),
        bytes: Uint8List(3),
        stillWanted: () {
          change = h.adapter.networkChanged();
          return true;
        },
      ),
      throwsA(isA<TransportSendCancelled>()),
    );
    expect(h.bridge.media, isEmpty);
    h.bridge.changes.single.complete();
    await change;
  });

  test(
    'Iroh joins 200 simultaneous native changes into two serial calls',
    () async {
      final h = _Harness();
      final bridge = h.bridge;
      await h.adapter.start();
      final errors = <Object>[];
      for (var i = 0; i < 200; i++) {
        h.adapter.noteNetworkChange(errors.add);
      }
      final finish = h.adapter.networkChanged();
      expect(bridge.changes, hasLength(1));
      bridge.changes.single.completeError(StateError('replaced'));
      await Future<void>.delayed(Duration.zero);
      expect(bridge.changes, hasLength(2));
      expect(bridge.peak, 1);
      bridge.changes[1].complete();
      await finish;
      expect(errors, isEmpty);
      final next = h.adapter.networkChanged();
      bridge.changes.last.completeError(StateError('live'));
      await expectLater(next, throwsA(isA<StateError>()));
      final retry = h.adapter.networkChanged();
      bridge.changes.last.complete();
      await retry;
      expect(bridge.changes, hasLength(4));
      await h.adapter.stop();
    },
  );

  test(
    'Iroh close releases queued changes and ignores late completion',
    () async {
      final h = _Harness();
      await h.adapter.start();
      final a = h.adapter.networkChanged();
      final b = h.adapter.networkChanged();
      expect(identical(a, b), isTrue);
      await h.adapter.stop();
      await a;
      await h.adapter.start();
      h.bridge.changes.single.completeError(StateError('old endpoint'));
      await Future<void>.delayed(Duration.zero);
      expect(h.bridge.changes, hasLength(1));
      expect(h.adapter.status?.endpointId, 'local');
      await h.adapter.stop();
    },
  );

  test(
    'Iroh stop during startup drains once before a requested restart',
    () async {
      final h = _Harness();
      final held = h.bridge.opening = Completer<void>();
      final start = h.adapter.start();
      expect(identical(start, h.adapter.start()), isTrue);
      await h.bridge.started.future;
      final change = h.adapter.networkChanged();
      final stop = h.adapter.stop();
      expect(identical(stop, h.adapter.stop()), isTrue);
      final restart = h.adapter.start();
      held.complete();
      await Future.wait([start, stop, change, restart]);
      expect(h.bridge.starts, 2);
      expect(h.bridge.stops, 1);
      expect(h.bridge.changes, isEmpty);
      expect(h.adapter.status?.endpointId, 'local');
      await h.adapter.stop();
      expect(h.bridge.stops, 2);
    },
  );

  test('Iroh a second stop supersedes a queued restart', () async {
    final h = _Harness();
    await h.adapter.start();
    final held = h.bridge.closing = Completer<void>();
    final stop = h.adapter.stop();
    final restart = h.adapter.start();
    final last = h.adapter.stop();
    held.complete();
    await Future.wait([stop, restart, last]);
    expect(h.bridge.starts, 1);
    expect(h.bridge.stops, 1);
    expect(h.adapter.status, isNull);
  });

  test(
    'Iroh listener setup failure closes the partially opened bridge',
    () async {
      final h = _Harness();
      h.bridge.failSubscribe = true;
      await expectLater(h.adapter.start(), throwsA(isA<StateError>()));
      expect(h.adapter.status, isNull);
      expect(h.bridge.stops, 1);
      h.bridge.failSubscribe = false;
      await h.adapter.start();
      await h.adapter.stop();
      expect(h.bridge.stops, 2);
    },
  );

  test(
    'Iroh a late receipt survives without restoring obsolete relay hints',
    () async {
      final h = _Harness();
      await h.adapter.start();
      await h.send('seen');
      expect(await h.path('seen'), TransportPathKind.relayed);
      final events = <RouteCandidate>[];
      final sub = h.adapter.pathChanges.listen(events.add);
      final held = h.bridge.pending = Completer<IrohBridgeReceipt>();
      final sending = h.send('old');
      await h.bridge.handedOff.future;
      await Future<void>.delayed(Duration.zero);
      expect(h.bridge.frames.last.$1, 'old');
      final change = h.adapter.networkChanged();
      expect(await h.path('seen'), TransportPathKind.direct);
      held.complete(
        const IrohBridgeReceipt(
          endpointId: 'old',
          accepted: true,
          relayed: true,
        ),
      );
      final receipt = await sending;
      expect(receipt.accepted, isTrue);
      expect(receipt.route.path, TransportPathKind.relayed);
      expect(await h.path('old'), TransportPathKind.direct);
      h.bridge.changes.single.complete();
      await change;
      expect(events, isEmpty);
      await sub.cancel();
      await h.adapter.stop();
    },
  );

  test(
    'Iroh stale address hints disappear even during deferred sealing',
    () async {
      final h = _Harness();
      h.bridge.relay = false;
      await h.adapter.start();
      final ready = Completer<void>();
      final seal = Completer<Uint8List>();
      final sent = h.send(
        'direct',
        allowRelay: false,
        seal: () {
          ready.complete();
          return seal.future;
        },
      );
      await ready.future;
      final change = h.adapter.networkChanged();
      seal.complete(Uint8List(3));
      expect((await sent).accepted, isTrue);
      expect(h.bridge.frames.single.$3, isEmpty);
      expect(h.bridge.frames.single.$4, isFalse);
      h.bridge.changes.single.complete();
      await change;
      await h.adapter.stop();
    },
  );

  test(
    'Iroh an endpoint-only retry refreshes a stale seal exactly once',
    () async {
      final h = _Harness();
      await h.adapter.start();
      final held = h.bridge.pending = Completer<IrohBridgeReceipt>();
      var seals = 0;
      var checks = 0;
      var stale = false;
      final sent = h.send(
        'peer',
        seal: () async => Uint8List.fromList([++seals]),
        stale: () => stale,
        check: () => checks++,
      );
      await h.bridge.handedOff.future;
      stale = true;
      held.completeError(StateError('obsolete address'));
      expect((await sent).accepted, isTrue);
      expect(seals, 2);
      expect(checks, 2);
      expect(h.bridge.frames.first.$2, [1]);
      expect(h.bridge.frames.first.$3, isNotEmpty);
      expect(h.bridge.frames.last.$2, [2]);
      expect(h.bridge.frames.last.$3, isEmpty);
      await h.adapter.stop();
    },
  );

  test('Iroh a failed handoff cannot retry on a reopened endpoint', () async {
    final h = _Harness();
    await h.adapter.start();
    final held = h.bridge.pending = Completer<IrohBridgeReceipt>();
    final sent = h.send('old');
    await h.bridge.handedOff.future;
    await h.adapter.stop();
    await h.adapter.start();
    held.completeError(StateError('retired'));
    await expectLater(sent, throwsA(isA<TransportSendCancelled>()));
    expect(h.bridge.frames, hasLength(1));
    await h.adapter.stop();
  });

  test('Iroh a queued media frame never crosses an interface change', () async {
    final h = _Harness();
    await h.adapter.start();
    final held = h.bridge.pendingMedia = Completer<IrohBridgeReceipt>();
    final active = h.adapter.sendCallDatagram(
      peer: _peer('old'),
      bytes: Uint8List(3),
    );
    await h.bridge.sentMedia.future;
    final waiting = h.adapter.sendCallDatagram(
      peer: _peer('late'),
      bytes: Uint8List(3),
    );
    final change = h.adapter.networkChanged();
    held.complete(
      const IrohBridgeReceipt(endpointId: 'old', accepted: true, relayed: true),
    );
    await expectLater(waiting, throwsA(isA<TransportSendCancelled>()));
    expect((await active).accepted, isTrue);
    expect(h.bridge.media, ['old']);
    expect(await h.path('old'), TransportPathKind.direct);
    h.bridge.changes.single.complete();
    await change;
    await h.adapter.stop();
  });

  test(
    'Iroh rejected, stale and evicted observations never rank as live',
    () async {
      final h = _Harness();
      await h.adapter.start();
      h.bridge.accepted = false;
      expect((await h.send('rejected')).accepted, isFalse);
      expect(await h.path('rejected'), TransportPathKind.direct);
      h.bridge.accepted = true;
      for (var i = 0; i <= 512; i++) {
        await h.send('p$i');
      }
      expect(await h.path('p0'), TransportPathKind.direct);
      expect(await h.path('p1'), TransportPathKind.relayed);
      final at = h.now;
      h.now = at.subtract(const Duration(seconds: 1));
      expect(await h.path('p1'), TransportPathKind.direct);
      h.now = at.add(const Duration(minutes: 11));
      expect(await h.path('p512'), TransportPathKind.direct);
      await h.adapter.stop();
    },
  );
}
