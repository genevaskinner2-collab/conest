import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:conest/src/tor_carrier.dart';
import 'package:flutter_test/flutter_test.dart';

class _ControlledTor implements TorApi {
  final stream = StreamController<Map<String, dynamic>>.broadcast(sync: true);
  final proxies = <Completer<int>>[];
  final credentials = <(String, String)>[];
  Completer<void>? stopGate;
  Completer<String>? startGate;
  Completer<void>? sendGate;
  final sent = <Uint8List>[];
  int starts = 0;
  int stops = 0;
  @override
  Stream<Map<String, dynamic>> get events => stream.stream;
  @override
  Future<String> start({
    required String stateDirectory,
    required String cacheDirectory,
    required List<String> bridges,
    String? transportPath,
  }) async {
    starts++;
    final gate = startGate;
    startGate = null;
    return gate == null ? '${'a' * 56}.onion' : gate.future;
  }

  @override
  Future<void> stop() async {
    stops++;
    final gate = stopGate;
    stopGate = null;
    if (gate != null) await gate.future;
  }

  @override
  Future<void> send(String onion, Uint8List frame) async {
    sent.add(frame);
    await sendGate?.future;
  }

  @override
  Future<int> openWebProxy(String user, String password) {
    credentials.add((user, password));
    final result = Completer<int>();
    proxies.add(result);
    return result.future;
  }
}

void main() {
  late _ControlledTor api;
  late TorCarrierChannel channel;
  Future<void> settle() => Future<void>.delayed(Duration.zero);
  Future<void> connect() async {
    channel.start();
    await settle();
    expect(channel.state, TorCarrierState.connected);
  }

  setUp(() {
    api = _ControlledTor();
    channel = TorCarrierChannel(
      config: const TorCarrierConfig(),
      api: api,
      stateDirectory: 'test-state',
      cacheDirectory: 'test-cache',
      onFrame: (_, _) {},
    );
  });
  tearDown(() async {
    if (api.stopGate case final gate? when !gate.isCompleted) gate.complete();
    if (api.startGate case final gate? when !gate.isCompleted) {
      gate.complete('${'a' * 56}.onion');
    }
    if (api.sendGate case final gate? when !gate.isCompleted) gate.complete();
    for (final gate in api.proxies) {
      if (!gate.isCompleted) gate.complete(12345);
    }
    await channel.stop();
    await api.stream.close();
  });

  test('concurrent proxy callers share one credential binding', () async {
    await connect();
    final first = channel.webProxy();
    final second = channel.webProxy();
    await settle();
    expect(api.proxies, hasLength(1));
    api.proxies.single.complete(12345);
    final one = (await first)!;
    final two = (await second)!;
    expect(two, one);
    expect((one.user, one.password), api.credentials.single);
    expect(await channel.webProxy(), one);
  });

  test('a late proxy result is retired by stop', () async {
    await connect();
    final opening = channel.webProxy();
    await settle();
    await channel.stop();
    api.proxies.single.complete(12345);
    expect(await opening, isNull);
    expect(await channel.webProxy(), isNull);
  });

  test('stopping releases proxy waiters before the native response', () async {
    await connect();
    var released = 0;
    for (var i = 0; i < 3; i++) {
      unawaited(
        channel.webProxy().then((value) {
          expect(value, isNull);
          released++;
        }),
      );
    }
    await channel.stop();
    await settle();
    expect(released, 3);
    api.proxies.single.completeError(StateError('retired request'));
    await settle();
    expect(released, 3);
  });

  test('a stop during subscription leaves no listener behind', () async {
    api.stream.onListen = () => unawaited(channel.stop());
    channel.start();
    await settle();
    expect(api.starts, 0);
    expect(api.stream.hasListener, isFalse);
    api.stream.onListen = null;
    await connect();
    api.stream.add({'type': 'bootstrap', 'fraction': 0.75});
    expect(channel.progress, 0.75);
  });

  test('the native stream limit includes the sender frame header', () async {
    await connect();
    final target = '${'b' * 56}.onion';
    const header = 63;
    const limit = 1 << 20;
    final block = Uint8List(limit - header)
      ..first = 19
      ..last = 27;
    await channel.sendFrame(target, block);
    block.first = 0;
    final packet = api.sent.single;
    expect(packet.length, limit);
    expect(packet.first, 1);
    expect(ascii.decode(packet.sublist(1, header)), channel.localAddress);
    expect(packet[header], 19);
    expect(packet.last, 27);
    await expectLater(
      channel.sendFrame(target, Uint8List(limit - header + 1)),
      throwsArgumentError,
    );
    expect(api.sent, hasLength(1));
  });

  test(
    'an old proxy completion cannot clear the new session request',
    () async {
      await connect();
      final old = channel.webProxy();
      await settle();
      await channel.stop();
      await connect();
      final fresh = channel.webProxy();
      await settle();
      api.proxies[0].complete(12000);
      expect(await old, isNull);
      final shared = channel.webProxy();
      await settle();
      expect(api.proxies, hasLength(2));
      api.proxies[1].complete(13000);
      expect((await fresh)!.port, 13000);
      expect(await shared, await fresh);
      expect(await channel.webProxy(), await fresh);
    },
  );

  test('a failed live proxy request allows a later fresh attempt', () async {
    await connect();
    final first = channel.webProxy();
    final failure = expectLater(first, throwsStateError);
    await settle();
    api.proxies[0].completeError(StateError('local listener unavailable'));
    await failure;
    final second = channel.webProxy();
    await settle();
    expect(api.proxies, hasLength(2));
    expect(api.credentials[1], api.credentials[0]);
    api.proxies[1].complete(14000);
    expect((await second)!.port, 14000);
  });

  test(
    'address callbacks cannot publish a stopped session as connected',
    () async {
      Future<void>? stopped;
      var publishedConnected = 0;
      channel = TorCarrierChannel(
        config: const TorCarrierConfig(),
        api: api,
        stateDirectory: 'test-state',
        cacheDirectory: 'test-cache',
        onFrame: (_, _) {},
        onAddress: (_) => stopped = channel.stop(),
        onStatusChanged: () {
          if (channel.state == TorCarrierState.connected) publishedConnected++;
        },
      );
      channel.start();
      await settle();
      await stopped!;
      expect(channel.state, TorCarrierState.stopped);
      expect(publishedConnected, 0);
    },
  );

  test(
    'restart waits for shutdown and keeps its own event subscription',
    () async {
      await connect();
      final gate = api.stopGate = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final stopping = channel.stop();
      channel.start();
      await settle();
      expect(api.starts, 1);
      gate.complete();
      await stopping;
      await settle();
      expect(api.starts, 2);
      expect(channel.state, TorCarrierState.connected);
      api.stream.add({'type': 'bootstrap', 'fraction': 0.75});
      expect(channel.progress, 0.75);
    },
  );

  test('stopping a pending bootstrap does not wait for its response', () async {
    final gate = api.startGate = Completer<String>();
    channel.start();
    await settle();
    await channel.stop().timeout(const Duration(seconds: 1));
    expect(api.stops, 1);
    gate.complete('${'a' * 56}.onion');
    await settle();
    expect(channel.state, TorCarrierState.stopped);
    expect(channel.localAddress, isNull);
  });

  test('an old proxy failure cannot fail a replacement session', () async {
    await connect();
    final old = channel.webProxy();
    await settle();
    await channel.stop();
    await connect();
    api.proxies.single.completeError(StateError('old proxy closed'));
    expect(await old, isNull);
    expect(channel.state, TorCarrierState.connected);
  });

  test('a fresh start waits for every overlapping shutdown', () async {
    await connect();
    final firstGate = api.stopGate = Completer<void>();
    final first = channel.stop();
    channel.start();
    final secondGate = api.stopGate = Completer<void>();
    final second = channel.stop();
    channel.start();
    addTearDown(() {
      if (!firstGate.isCompleted) firstGate.complete();
      if (!secondGate.isCompleted) secondGate.complete();
    });
    secondGate.complete();
    await settle();
    expect(api.starts, 1);
    firstGate.complete();
    await Future.wait([first, second]);
    await settle();
    expect(api.starts, 2);
    expect(channel.state, TorCarrierState.connected);
  });

  test('stop cancels the existing bootstrap retry timer', () async {
    Timer? retry;
    await runZoned<Future<void>>(
      () async {
        final failed = api.startGate = Completer<String>();
        channel.start();
        await settle();
        failed.completeError(StateError('synthetic blocked bootstrap'));
        await settle();
        expect(channel.state, TorCarrierState.failed);
        expect(retry, isNotNull);
        expect(retry!.isActive, isTrue);
        await channel.stop();
        expect(retry!.isActive, isFalse);
      },
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, delay, callback) {
          final timer = parent.createTimer(zone, delay, callback);
          if (delay == const Duration(seconds: 5)) retry = timer;
          return timer;
        },
      ),
    );
  });

  test('a send receipt cannot belong to a replaced Tor session', () async {
    await connect();
    final gate = api.sendGate = Completer<void>();
    final sending = channel.sendFrame('${'b' * 56}.onion', Uint8List(3));
    final rejected = expectLater(sending, throwsStateError);
    await channel.stop();
    await connect();
    gate.complete();
    await rejected;
  });
}
