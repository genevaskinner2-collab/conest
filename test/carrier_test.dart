import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:conest/src/carrier.dart';
import 'package:conest/src/limits/network_limiter.dart';
import 'package:conest/src/limits/radio_airtime.dart';
import 'package:conest/src/telegram/telegram_bot_api.dart';
import 'package:conest/src/matrix_carrier.dart';
import 'package:conest/src/meshcore_carrier.dart';
import 'package:conest/src/models.dart';
import 'package:conest/src/transport.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Uint8List pattern(int length) =>
      Uint8List.fromList(List<int>.generate(length, (index) => index % 251));

  group('framing', () {
    test('Matrix frames keep their exact JSON form', () {
      final sealed = pattern(100 * 1024);
      final frames = matrixCarrierFrames('env-1', sealed);
      expect(frames, hasLength(3));
      for (var index = 0; index < 3; index++) {
        final end = min((index + 1) * 40 * 1024, sealed.length);
        expect(
          jsonEncode(frames[index]),
          '{"v":1,"id":"env-1","i":$index,"n":3,"d":'
          '"${base64Encode(sealed.sublist(index * 40 * 1024, end))}"}',
        );
      }
    });

    test('binary frames split and reassemble in any order', () {
      final sealed = pattern(60 * 1024);
      final frames = carrierBinaryFrames(CarrierFraming.nostr, sealed);
      expect(frames, hasLength(3));
      for (final frame in frames) {
        expect(
          frame.length,
          lessThanOrEqualTo(
            CarrierFraming.nostr.chunkBytes + carrierBinaryFrameHeaderBytes,
          ),
        );
        expect(frame[0], carrierBinaryFrameVersion);
      }
      final reassembler = CarrierReassembler(framing: CarrierFraming.nostr);
      Uint8List? result;
      for (final frame in frames.reversed) {
        result = reassembler.addBinary('npub-a', frame);
      }
      expect(result, sealed);
    });

    test('each envelope gets its own frame id', () {
      final sealed = pattern(30 * 1024);
      final first = carrierBinaryFrames(CarrierFraming.nostr, sealed);
      final second = carrierBinaryFrames(CarrierFraming.nostr, sealed);
      expect(first.first.sublist(1, 9), isNot(second.first.sublist(1, 9)));
    });

    test('envelopes over the limit are refused', () {
      for (final framing in [
        CarrierFraming.matrix,
        CarrierFraming.nostr,
        CarrierFraming.email,
        CarrierFraming.bitchat,
      ]) {
        expect(
          () => carrierBinaryFrames(
            framing,
            Uint8List(framing.maxSealedBytes + 1),
          ),
          throwsArgumentError,
        );
        expect(
          carrierBinaryFrames(framing, Uint8List(framing.maxSealedBytes)),
          hasLength(framing.maxFrames),
        );
      }
    });

    test('malformed binary frames are rejected', () {
      final reassembler = CarrierReassembler(framing: CarrierFraming.nostr);
      final id = List<int>.filled(8, 7);
      for (final frame in <List<int>>[
        [],
        [1, ...id, 0, 1],
        [2, ...id, 0, 1, 9],
        [1, ...id, 1, 1, 9],
        [1, ...id, 0, 0, 9],
        // More frames than the largest Nostr envelope needs.
        [1, ...id, 0, CarrierFraming.nostr.maxFrames + 1, 9],
        // A chunk larger than the framing allows.
        [1, ...id, 0, 1, ...List<int>.filled(24 * 1024 + 1, 9)],
      ]) {
        expect(reassembler.addBinary('s', Uint8List.fromList(frame)), isNull);
      }
    });

    test('one sender can only displace its own partial envelopes', () {
      final reassembler = CarrierReassembler(
        framing: CarrierFraming.nostr,
        maxPending: 4,
        maxPendingPerSender: 2,
      );
      List<Uint8List> twoFrames() =>
          carrierBinaryFrames(CarrierFraming.nostr, pattern(30 * 1024));
      final honest = twoFrames();
      expect(reassembler.addBinary('honest', honest.first), isNull);
      for (var flood = 0; flood < 10; flood++) {
        expect(reassembler.addBinary('flooder', twoFrames().first), isNull);
      }
      expect(reassembler.addBinary('honest', honest.last), isNotNull);
    });

    test(
      'a frame of one sender cannot complete another sender\'s envelope',
      () {
        final reassembler = CarrierReassembler(framing: CarrierFraming.nostr);
        final frames = carrierBinaryFrames(
          CarrierFraming.nostr,
          pattern(30 * 1024),
        );
        expect(reassembler.addBinary('a', frames.first), isNull);
        expect(reassembler.addBinary('b', frames.last), isNull);
      },
    );

    test('strangers have their own pool and cannot spoil a request', () {
      final reassembler = CarrierReassembler(
        framing: CarrierFraming.nostr,
        maxPending: 4,
        strangerPrefix: 'in|',
        maxStrangerPending: 3,
      );
      List<Uint8List> twoFrames() =>
          carrierBinaryFrames(CarrierFraming.nostr, pattern(30 * 1024));
      final contact = twoFrames();
      final request = twoFrames();
      expect(reassembler.addBinary('contact', contact.first), isNull);
      expect(reassembler.addBinary('in|victim', request.first), isNull);
      // Same sender id and frame id, another count: its own entry, so the
      // request in progress is neither deleted nor overwritten.
      final forged = Uint8List.fromList(request.last)..[10] = 3;
      expect(reassembler.addBinary('in|victim', forged), isNull);
      final garbage = Uint8List.fromList(request.first);
      garbage[garbage.length - 1] ^= 0xff;
      expect(reassembler.addBinary('in|victim', garbage), isNull);
      expect(
        reassembler.addBinary('in|victim', request.last),
        // The first chunk received for each index stayed.
        carrierBinaryFrameAssembled(request),
      );
      // A flood of strangers never pushes out a contact's partial envelope.
      for (var flood = 0; flood < 20; flood++) {
        expect(reassembler.addBinary('in|$flood', twoFrames().first), isNull);
      }
      expect(reassembler.addBinary('contact', contact.last), isNotNull);
    });

    test('partial envelopes expire', () {
      var now = DateTime.utc(2026, 10, 4);
      final reassembler = CarrierReassembler(
        framing: CarrierFraming.nostr,
        now: () => now,
      );
      final frames = carrierBinaryFrames(
        CarrierFraming.nostr,
        pattern(30 * 1024),
      );
      expect(reassembler.addBinary('a', frames.first), isNull);
      now = now.add(const Duration(minutes: 11));
      // A fresh entry after expiry: the old first frame is gone.
      expect(reassembler.addBinary('a', frames.last), isNull);
    });
  });

  group('adapter', () {
    late _XorSealer sealer;
    late CarrierTransportAdapter adapter;
    late _RecordingChannel channel;

    setUp(() {
      sealer = _XorSealer();
      channel = _RecordingChannel('npub-me|wss://relay.one');
      adapter = CarrierTransportAdapter(
        kind: TransportKind.nostr,
        sealer: sealer,
        framing: CarrierFraming.nostr,
      )..attach(channel);
    });

    const peer = TransportPeer(
      deviceId: 'dev-bob',
      transportAddresses: {TransportKind.nostr: 'npub-bob|wss://relay.two'},
    );

    test(
      'offers a route only with a ready channel and a peer address',
      () async {
        final routes = await adapter.discoverRoutes(peer);
        expect(routes.single.transport, TransportKind.nostr);
        expect(routes.single.path, TransportPathKind.storeForward);
        expect(routes.single.label, 'Nostr (fake relays)');
        expect(
          await adapter.discoverRoutes(const TransportPeer(deviceId: 'x')),
          isEmpty,
        );
        expect(
          await adapter.discoverRoutes(
            const TransportPeer(
              deviceId: 'x',
              transportAddresses: {TransportKind.nostr: 'bad\naddress'},
            ),
          ),
          isEmpty,
        );
        await adapter.detach();
        expect(await adapter.discoverRoutes(peer), isEmpty);
      },
    );

    for (final same in [false, true]) {
      test(
        'carrier discovery ownership survives only unchanged channel same=$same',
        () async {
          await adapter.start();
          final registry = TransportRegistry([adapter]);
          final replacement = same
              ? channel
              : _RecordingChannel(channel.localAddress);
          var sealed = false;
          final envelope = TransportEnvelope(
            id: 'm',
            recipientDeviceId: peer.deviceId,
            bytes: pattern(100),
            createdAt: DateTime.utc(2026),
            seal: () async {
              sealed = true;
              return pattern(80);
            },
          );
          await expectLater(
            registry.deliverEnvelope(
              peer: peer,
              envelope: envelope,
              policies: const {},
              stillWanted: () {
                adapter.attach(replacement);
                return true;
              },
            ),
            throwsStateError,
          );
          expect(sealed, isFalse);
          expect(channel.sent, isEmpty);
          expect(replacement.sent, isEmpty);
          expect(registry.statsFor(peer.deviceId, adapter.kind), isNull);
          final result = await registry.deliverEnvelope(
            peer: peer,
            envelope: envelope,
            policies: const {},
          );
          expect(result.receipt.accepted, isTrue);
          expect(replacement.sent, hasLength(1));
        },
      );
    }

    test('carrier discovery ownership rejects a different issuer', () async {
      final alternate = CarrierTransportAdapter(
        kind: TransportKind.nostr,
        sealer: sealer,
        framing: CarrierFraming.nostr,
      )..attach(channel);
      await adapter.start();
      await alternate.start();
      final route = (await alternate.discoverRoutes(peer)).single;
      await expectLater(
        adapter.sendEnvelope(
          peer: peer,
          route: route,
          envelope: TransportEnvelope(
            id: 'm',
            recipientDeviceId: peer.deviceId,
            bytes: pattern(100),
            createdAt: DateTime.utc(2026),
          ),
        ),
        throwsA(isA<TransportRegistrationRetired>()),
      );
      expect(channel.sent, isEmpty);
    });

    test('sends sealed frames and receives them back', () async {
      await adapter.start();
      final inbound = adapter.inboundEnvelopes.first;
      final route = (await adapter.discoverRoutes(peer)).single;
      final envelope = pattern(50 * 1024);
      final receipt = await adapter.sendEnvelope(
        peer: peer,
        route: route,
        envelope: TransportEnvelope(
          id: 'm1',
          recipientDeviceId: 'dev-bob',
          bytes: envelope,
          createdAt: DateTime.utc(2026, 10, 4),
        ),
      );
      expect(receipt.state, DeliveryReceiptState.storedForPeer);
      expect(channel.sent, hasLength(3));
      expect(
        channel.sent.every((s) => s.$1 == 'npub-bob|wss://relay.two'),
        isTrue,
      );
      for (final (_, frame) in channel.sent) {
        adapter.receiveFrame('npub-bob', frame);
      }
      final received = await inbound.timeout(const Duration(seconds: 2));
      expect(received.transport, TransportKind.nostr);
      expect(received.senderTransportIdentity, 'dev-bob');
      expect(received.bytes, envelope);
    });

    test('frames received while stopped wait for the start', () async {
      final sealed = await sealer.seal(
        TransportKind.nostr,
        'dev-bob',
        pattern(10),
      );
      final frame = carrierBinaryFrames(CarrierFraming.nostr, sealed).single;
      adapter.receiveFrame('npub-bob', frame);
      final inbound = adapter.inboundEnvelopes.first;
      await adapter.start();
      expect(
        (await inbound.timeout(const Duration(seconds: 2))).bytes,
        pattern(10),
      );
    });

    test('frames from senders the sealer refuses are not buffered', () async {
      await adapter.start();
      sealer.accepted = false;
      final frames = carrierBinaryFrames(
        CarrierFraming.nostr,
        await sealer.seal(TransportKind.nostr, 'dev-bob', pattern(30 * 1024)),
      );
      var received = false;
      final subscription = adapter.inboundEnvelopes.listen(
        (_) => received = true,
      );
      for (final frame in frames) {
        adapter.receiveFrame('npub-stranger', frame);
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await subscription.cancel();
      expect(received, isFalse);
      expect(sealer.opened, 0);
    });

    test(
      'a first request goes to the inbox under one sender id, alone',
      () async {
        // Two envelopes to one address at once: the first request (sealed for
        // the inbox) and another; the choice is per envelope, not per address.
        final inboxSealer = _InboxSealer();
        final mesh = _InboxChannel('bc1:me');
        final adapter = CarrierTransportAdapter(
          kind: TransportKind.nostr,
          sealer: inboxSealer,
          framing: CarrierFraming.nostr,
          frameSpacing: const Duration(milliseconds: 5),
        )..attach(mesh);
        await adapter.start();
        final route = (await adapter.discoverRoutes(peer)).single;
        Future<void> send(String id, int size) => adapter.sendEnvelope(
          peer: peer,
          route: route,
          envelope: TransportEnvelope(
            id: id,
            recipientDeviceId: 'dev-bob',
            bytes: pattern(size),
            createdAt: DateTime.utc(2026),
          ),
        );
        inboxSealer.inboxSizes.add(40 * 1024);
        await Future.wait([
          send('request', 40 * 1024),
          send('other', 30 * 1024),
        ]);
        expect(mesh.inbox.length, greaterThan(1));
        expect(mesh.inbox.map((frame) => frame.$3).toSet(), hasLength(1));
        expect(mesh.plain, isNotEmpty);
        // Every request frame by the inbox, none of the other envelope's.
        final inboxBytes = mesh.inbox.fold<int>(0, (n, f) => n + f.$2.length);
        final plainBytes = mesh.plain.fold<int>(0, (n, f) => n + f.$2.length);
        expect(inboxBytes, greaterThan(40 * 1024));
        expect(plainBytes, lessThan(inboxBytes));
      },
    );

    for (final scenario in ['replace', 'remove', 'other']) {
      test(
        'carrier registry ownership during sealing after $scenario',
        () async {
          await adapter.start();
          final fallback = _StaticAdapter(TransportKind.tor);
          final registry = TransportRegistry([adapter, fallback]);
          final entered = Completer<void>();
          final release = Completer<void>();
          final result = registry.deliverEnvelope(
            peer: peer,
            policies: const {TransportKind.nostr: TransportPolicy.preferred},
            envelope: TransportEnvelope(
              id: 'm',
              recipientDeviceId: peer.deviceId,
              bytes: pattern(100),
              createdAt: DateTime.utc(2026),
              seal: () async {
                entered.complete();
                await release.future;
                return pattern(80);
              },
            ),
          );
          await entered.future;
          switch (scenario) {
            case 'replace':
              registry.register(adapter);
            case 'remove':
              registry.unregister(adapter.kind);
            case 'other':
              registry.register(fallback);
          }
          release.complete();
          final sent = await result;
          if (scenario == 'other') {
            expect(sent.receipt.route.transport, adapter.kind);
            expect(channel.sent, hasLength(1));
          } else {
            expect(channel.sent, isEmpty);
            expect(sent.receipt.route.transport, fallback.kind);
            expect(
              sent.attempts.first.error,
              isA<TransportRegistrationRetired>(),
            );
            expect(registry.statsFor(peer.deviceId, adapter.kind), isNull);
          }
        },
      );
    }

    for (final replace in [false, true]) {
      testWidgets(
        'carrier registry timeout isolates same-id retry replace=$replace',
        (tester) async {
          final now = tester.binding.clock.now;
          final limiter = NetworkLimiter(
            const LimiterBudget(name: 'retry', gap: Duration(seconds: 1)),
            now: now,
          );
          addTearDown(limiter.close);
          final lazy = _LazyChannel(channel.localAddress);
          final carrier =
              CarrierTransportAdapter(
                  kind: adapter.kind,
                  sealer: sealer,
                  framing: CarrierFraming.nostr,
                  now: now,
                )
                ..attach(lazy)
                ..limiter = limiter;
          await carrier.start();
          final registry = TransportRegistry([carrier], now: now);
          final seals = <String>[];
          Future<TransportDeliveryResult> send(String name, Duration timeout) =>
              registry.deliverEnvelope(
                peer: peer,
                policies: const {},
                attemptTimeout: timeout,
                envelope: TransportEnvelope(
                  id: 'same',
                  recipientDeviceId: peer.deviceId,
                  bytes: pattern(100),
                  createdAt: now(),
                  seal: () async {
                    seals.add(name);
                    return pattern(80);
                  },
                ),
              );
          final expired = expectLater(
            send('old', const Duration(milliseconds: 10)),
            throwsStateError,
          );
          await tester.pump();
          if (replace) registry.register(carrier);
          final retry = send('new', const Duration(seconds: 2)).then(
            (result) => result.receipt.accepted,
            onError: (Object _) => false,
          );
          await tester.pump();
          expect(limiter.queueLength, 1);
          // The channel asks for the first frame at 30 ms, past its deadline.
          await tester.pump(const Duration(milliseconds: 40));
          await expired;
          await tester.pump(const Duration(seconds: 1));
          await tester.pump(const Duration(milliseconds: 30));
          final accepted = await retry;
          await registry.stop();
          expect(seals, ['new']);
          expect(accepted, isTrue);
          expect(lazy.sent, hasLength(1));
          expect(limiter.queueLength, 0);
        },
      );
    }

    for (final change in ['replace', 'timeout', 'stop']) {
      testWidgets('a queued carrier costs no turn after $change', (
        tester,
      ) async {
        final now = tester.binding.clock.now;
        final limiter = NetworkLimiter(
          const LimiterBudget(
            name: 'shared',
            gap: Duration(seconds: 1),
            quota: 3,
            window: Duration(seconds: 5),
          ),
          now: now,
        );
        addTearDown(limiter.close);
        final registry = TransportRegistry([adapter], now: now);
        adapter.limiter = limiter;
        await registry.start();
        final start = now();
        final issued = <(String, Duration)>[];
        void record(String sender) =>
            issued.add((sender, now().difference(start)));
        Future<TransportDeliveryResult> send(String id, {Duration? deadline}) =>
            registry.deliverEnvelope(
              peer: peer,
              policies: const {},
              attemptTimeout: deadline,
              envelope: TransportEnvelope(
                id: id,
                recipientDeviceId: peer.deviceId,
                bytes: pattern(100),
                createdAt: now(),
                beforeHandoff: () => record(id),
              ),
            );
        await limiter.acquire();
        final count = change == 'stop' ? 4 : 1;
        final deadline = change == 'timeout'
            ? const Duration(milliseconds: 50)
            : null;
        final stale = Future.wait([
          for (var i = 0; i < count; i++)
            expectLater(send('old-$i', deadline: deadline), throwsStateError),
        ]);
        await tester.pump();
        expect(limiter.queueLength, count);
        if (change == 'replace') registry.register(adapter);
        if (change == 'stop') {
          await registry.stop();
          await registry.start();
        }
        // Registration retirement withdraws all of its queued turns
        // synchronously. A live registration waits for the actual timeout.
        final retained = deadline == null ? 0 : count;
        expect(limiter.queueLength, retained);
        // A non-transport user shares the account and owns the next turn.
        final plain = limiter.acquire().then((_) => record('plain'));
        final fresh = send('new');
        await tester.pump();
        expect(limiter.queueLength, retained + 2);
        if (deadline != null) await tester.pump(deadline);
        expect(limiter.queueLength, 2);
        expect(limiter.usedShare, 1 / 3);
        expect(issued, isEmpty);
        await stale;
        await tester.pump(
          const Duration(seconds: 5) - (deadline ?? Duration.zero),
        );
        await plain;
        expect((await fresh).receipt.accepted, isTrue);
        await registry.stop();
        expect(issued, [
          ('plain', const Duration(seconds: 1)),
          ('new', const Duration(seconds: 2)),
        ]);
        expect(channel.sent, hasLength(1));
        expect(limiter.queueLength, 0);
        expect(limiter.usedShare, 2 / 3);
        expect(registry.statsFor(peer.deviceId, adapter.kind)?.loss, 0);
      });
    }

    for (final scenario in ['stop', 'replace', 'same', 'lazy', 'unchanged']) {
      test('carrier ownership after sealing with $scenario', () async {
        if (scenario == 'lazy') {
          channel = _LazyChannel(channel.localAddress);
          adapter.attach(channel);
        }
        await adapter.start();
        final route = (await adapter.discoverRoutes(peer)).single;
        final entered = Completer<void>();
        final release = Completer<void>();
        final sending = adapter.sendEnvelope(
          peer: peer,
          route: route,
          envelope: TransportEnvelope(
            id: 'm',
            recipientDeviceId: peer.deviceId,
            bytes: pattern(600),
            seal: () async {
              entered.complete();
              await release.future;
              return pattern(500);
            },
            createdAt: DateTime.utc(2026),
          ),
        );
        await entered.future;
        final replacement = _RecordingChannel(channel.localAddress);
        switch (scenario) {
          case 'stop':
            await adapter.stop();
          case 'replace':
            adapter.attach(replacement);
          case 'lazy':
          case 'same':
            await adapter.stop();
            adapter.attach(channel);
            await adapter.start();
        }
        release.complete();
        if (scenario == 'unchanged') {
          expect((await sending).accepted, isTrue);
          expect(channel.sent, hasLength(1));
        } else {
          await expectLater(sending, throwsStateError);
          expect(channel.sent, isEmpty);
          expect(replacement.sent, isEmpty);
        }
      });
    }

    for (final index in [0, 1]) {
      test(
        'carrier ownership at frame $index preserves fallback health',
        () async {
          await adapter.start();
          final fallback = _StaticAdapter(TransportKind.tor);
          final registry = TransportRegistry([adapter, fallback]);
          final outcomes = <TransportKind>[];
          registry.onOutcome = (kind, ok, error, id) => outcomes.add(kind);
          final result = await registry.deliverEnvelope(
            peer: peer,
            policies: const {TransportKind.nostr: TransportPolicy.preferred},
            envelope: TransportEnvelope(
              id: 'm',
              recipientDeviceId: peer.deviceId,
              bytes: pattern(50 * 1024),
              createdAt: DateTime.utc(2026),
              beforeHandoff: () {
                if (channel.sent.length == index) adapter.attach(channel);
              },
            ),
          );
          expect(channel.sent, hasLength(index));
          final receiver = CarrierReassembler(framing: CarrierFraming.nostr);
          for (final (_, frame) in channel.sent) {
            expect(receiver.addBinary('sender', frame), isNull);
          }
          expect(result.receipt.route.transport, fallback.kind);
          expect(result.attempts, hasLength(2));
          expect(
            result.attempts.first.error,
            isA<TransportRegistrationRetired>(),
          );
          expect(outcomes, [fallback.kind]);
          expect(registry.statsFor(peer.deviceId, adapter.kind), isNull);
        },
      );
    }

    for (final tracked in [true, false]) {
      test('carrier ownership at tracked=$tracked final handoff', () async {
        final radio = _AckingChannel(channel.localAddress);
        final inbox = _InboxChannel(channel.localAddress);
        final seal = _InboxSealer()..inboxSizes.add(100);
        final target = CarrierTransportAdapter(
          kind: TransportKind.nostr,
          sealer: seal,
          framing: CarrierFraming.nostr,
        )..attach(tracked ? radio : inbox);
        await target.start();
        final route = (await target.discoverRoutes(peer)).single;
        await expectLater(
          target.sendEnvelope(
            peer: peer,
            route: route,
            envelope: TransportEnvelope(
              id: 'retire',
              recipientDeviceId: peer.deviceId,
              bytes: pattern(100),
              createdAt: DateTime.utc(2026),
              beforeHandoff: () => target.attach(channel),
            ),
          ),
          throwsStateError,
        );
        expect(radio.sentIds, isEmpty);
        expect(inbox.inbox, isEmpty);
        expect(inbox.plain, isEmpty);
      });
    }

    test(
      'carrier ownership ignores a retired radio ID returned late',
      () async {
        final first = _HeldRadio(channel.localAddress);
        final next = _AckingChannel(channel.localAddress);
        adapter.attach(first);
        await adapter.start();
        final route = (await adapter.discoverRoutes(peer)).single;
        final receipts = <CarrierDeliveryReceipt>[];
        final subscription = adapter.deliveryReceipts.listen(receipts.add);
        addTearDown(subscription.cancel);
        final sending = adapter.sendEnvelope(
          peer: peer,
          route: route,
          envelope: TransportEnvelope(
            id: 'issued',
            recipientDeviceId: peer.deviceId,
            bytes: pattern(100),
            createdAt: DateTime.utc(2026),
          ),
        );
        await first.entered.future;
        adapter.attach(next);
        first.release.complete();
        expect((await sending).accepted, isTrue);
        next.ack(first.sentIds.single);
        await Future<void>.delayed(Duration.zero);
        expect(receipts, isEmpty);
        expect(next.sentIds, isEmpty);
      },
    );

    testWidgets('carrier ownership rechecks limiter before sealing', (
      tester,
    ) async {
      final limiter = NetworkLimiter(
        const LimiterBudget(name: 'ownership', gap: Duration(seconds: 1)),
        now: tester.binding.clock.now,
      );
      addTearDown(limiter.close);
      adapter.limiter = limiter;
      await adapter.start();
      await limiter.acquire();
      final route = (await adapter.discoverRoutes(peer)).single;
      var seals = 0;
      final result = expectLater(
        adapter.sendEnvelope(
          peer: peer,
          route: route,
          envelope: TransportEnvelope(
            id: 'held',
            recipientDeviceId: peer.deviceId,
            bytes: pattern(100),
            createdAt: DateTime.utc(2026),
            seal: () async {
              seals++;
              return pattern(80);
            },
          ),
        ),
        throwsA(isA<TransportRegistrationRetired>()),
      );
      await tester.pump();
      expect(limiter.queueLength, 1);
      await adapter.stop();
      adapter.attach(channel);
      await adapter.start();
      await tester.pump(const Duration(seconds: 1));
      await result;
      expect(seals, 0);
      expect(channel.sent, isEmpty);
    });

    test('stopping mid-envelope sends no further frames', () async {
      final slow = CarrierTransportAdapter(
        kind: TransportKind.nostr,
        sealer: sealer,
        framing: CarrierFraming.nostr,
        frameSpacing: const Duration(milliseconds: 100),
      )..attach(channel);
      await slow.start();
      final route = (await slow.discoverRoutes(peer)).single;
      final sending = slow.sendEnvelope(
        peer: peer,
        route: route,
        envelope: TransportEnvelope(
          id: 'm',
          recipientDeviceId: 'dev-bob',
          bytes: pattern(100 * 1024),
          createdAt: DateTime.utc(2026),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await slow.stop();
      await expectLater(sending, throwsStateError);
      expect(channel.sent.length, lessThan(5));
    });

    for (final scenario in [
      'replace',
      'early',
      'detach',
      'held cancel',
      'same',
      'restart',
    ]) {
      test('radio ACK ownership across $scenario', () async {
        final first = scenario == 'held cancel'
            ? _DelayedCancelRadio(channel.localAddress)
            : _AckingChannel(channel.localAddress);
        final second = _AckingChannel(channel.localAddress);
        adapter.attach(first);
        await adapter.start();
        final receipts = <CarrierDeliveryReceipt>[];
        final subscription = adapter.deliveryReceipts.listen(receipts.add);
        addTearDown(subscription.cancel);
        Future<void> send(String id) async {
          final result = await adapter.sendEnvelope(
            peer: peer,
            route: (await adapter.discoverRoutes(peer)).single,
            envelope: TransportEnvelope(
              id: id,
              recipientDeviceId: peer.deviceId,
              bytes: pattern(100),
              createdAt: DateTime.utc(2026),
            ),
          );
          expect(result.accepted, isTrue);
        }

        if (scenario == 'same' || scenario == 'restart') {
          await send('original');
          if (scenario == 'same') {
            first.ack(first.sentIds.single);
            adapter.attach(first);
          } else {
            await adapter.stop();
            await adapter.start();
            first.ack(first.sentIds.single);
          }
          await Future<void>.delayed(Duration.zero);
          expect(receipts.single.envelopeId, 'original');
          return;
        }

        if (scenario == 'replace') {
          await send('original');
          adapter.attach(second);
          second.ack(first.sentIds.single);
          await Future<void>.delayed(Duration.zero);
          expect(receipts, isEmpty);
          return;
        }

        if (first is _DelayedCancelRadio) {
          final retiring = adapter.detach();
          await first.entered.future;
          adapter.attach(second);
          await send('current');
          first.release.complete();
          await retiring;
        } else {
          first.ack(100); // Old radio confirms before its send returns.
          await Future<void>.delayed(Duration.zero);
          if (scenario == 'detach') await adapter.detach();
          adapter.attach(second);
          await send('current');
          first.ack(second.sentIds.single);
        }
        await Future<void>.delayed(Duration.zero);
        expect(receipts, isEmpty);
        second.ack(second.sentIds.single);
        await Future<void>.delayed(Duration.zero);
        expect(receipts.single.envelopeId, 'current');
        await adapter.detach();
        expect(second.hasListener, isFalse);
      });
    }

    test('radio ACK ownership survives reentrant cancellation', () async {
      final first = _DelayedCancelRadio(channel.localAddress);
      final interim = _AckingChannel(channel.localAddress);
      final current = _AckingChannel(channel.localAddress);
      adapter.attach(first);
      await adapter.start();
      first.onCancel = () => adapter.attach(current);
      adapter.attach(interim);
      await first.entered.future;
      first.release.complete();
      expect(interim.hasListener, isFalse);
      expect(current.hasListener, isTrue);
      await adapter.detach();
      expect(current.hasListener, isFalse);
    });

    test('radio ACK ownership reentrant same radio starts once', () async {
      final first = _DelayedCancelRadio(channel.localAddress);
      final current = _ManagedRadio(channel.localAddress);
      adapter.attach(first);
      await adapter.start();
      first.onCancel = () => adapter.attach(current);
      adapter.attach(current);
      await first.entered.future;
      first.release.complete();
      expect(current.starts, 1);
      expect(current.hasListener, isTrue);
      await adapter.detach();
      expect(current.hasListener, isFalse);
    });

    for (final change in ['same', 'double detach', 'different']) {
      test('managed radio stop after ACK cancellation and $change', () async {
        final first = _ManagedCancelRadio(channel.localAddress);
        final second = change == 'different'
            ? _ManagedRadio(channel.localAddress)
            : first;
        adapter.attach(first);
        await adapter.start();
        final pending = adapter.detach();
        await first.entered.future;
        adapter.attach(second);
        if (change == 'double detach') await adapter.detach();
        first.release.complete();
        await pending;
        expect(first.stops, change == 'same' ? 0 : 1);
        if (change != 'double detach') {
          expect(second.hasListener, isTrue);
          expect(second.stops, 0);
          await adapter.detach();
          expect(second.stops, 1);
        }
        expect(second.hasListener, isFalse);
      });
    }

    test('a radio receipt comes once every frame is confirmed', () async {
      final radio = _AckingChannel('npub-me|wss://relay.one');
      final tracked = CarrierTransportAdapter(
        kind: TransportKind.nostr,
        sealer: sealer,
        framing: CarrierFraming.nostr,
      )..attach(radio);
      await tracked.start();
      final receipts = <CarrierDeliveryReceipt>[];
      final subscription = tracked.deliveryReceipts.listen(receipts.add);
      addTearDown(subscription.cancel);
      final route = (await tracked.discoverRoutes(peer)).single;
      Future<void> send(String id) => tracked.sendEnvelope(
        peer: peer,
        route: route,
        envelope: TransportEnvelope(
          id: id,
          recipientDeviceId: 'dev-bob',
          bytes: pattern(50 * 1024),
          createdAt: DateTime.utc(2026),
        ),
      );
      await send('m1');
      final frames = List.of(radio.sentIds);
      expect(frames.length, greaterThan(1));
      for (final id in frames.take(frames.length - 1)) {
        radio.ack(id);
      }
      await Future<void>.delayed(Duration.zero);
      expect(receipts, isEmpty, reason: 'one frame still unconfirmed');
      radio.ack(frames.last);
      await Future<void>.delayed(Duration.zero);
      expect(receipts.single.envelopeId, 'm1');
      expect(receipts.single.deviceId, 'dev-bob');

      // A refused frame never makes a receipt.
      radio.sentIds.clear();
      await send('m2');
      for (final id in radio.sentIds) {
        radio.ack(id, ok: id != radio.sentIds.first);
      }
      await Future<void>.delayed(Duration.zero);
      expect(receipts.length, 1);
    });

    test('a withdrawn sync attempt stops between carrier frames', () async {
      await adapter.start();
      final route = (await adapter.discoverRoutes(peer)).single;
      await expectLater(
        adapter.sendEnvelope(
          peer: peer,
          route: route,
          envelope: TransportEnvelope(
            id: 'sync',
            recipientDeviceId: peer.deviceId,
            bytes: pattern(50 * 1024),
            createdAt: DateTime.utc(2026),
            beforeHandoff: () {
              if (channel.sent.isNotEmpty) {
                throw const TransportSendCancelled('Withdrawn');
              }
            },
          ),
        ),
        throwsA(isA<TransportSendCancelled>()),
      );
      expect(channel.sent, hasLength(1));
      await adapter.stop();
    });

    testWidgets('a withdrawn sync attempt cannot leave a carrier limiter', (
      tester,
    ) async {
      final limiter = NetworkLimiter(
        const LimiterBudget(name: 'sync', gap: Duration(seconds: 1)),
        now: tester.binding.clock.now,
      );
      adapter.limiter = limiter;
      await adapter.start();
      final route = (await adapter.discoverRoutes(peer)).single;
      await limiter.acquire();
      var wanted = true;
      final result = expectLater(
        adapter.sendEnvelope(
          peer: peer,
          route: route,
          envelope: TransportEnvelope(
            id: 'sync',
            recipientDeviceId: peer.deviceId,
            bytes: pattern(200),
            createdAt: tester.binding.clock.now(),
            beforeHandoff: () {
              if (!wanted) throw const TransportSendCancelled('Withdrawn');
            },
          ),
        ),
        throwsA(isA<TransportSendCancelled>()),
      );
      await tester.pump();
      expect(limiter.queueLength, 1);
      wanted = false;
      await tester.pump(const Duration(seconds: 1));
      await result;
      expect(channel.sent, isEmpty);
      limiter.close();
      await adapter.stop();
    });

    test('a session-encrypted envelope is sealed after its turn, not before '
        'it; one that is refused is never sealed', () async {
      final limiter = NetworkLimiter(
        const LimiterBudget(
          name: 'test',
          gap: Duration(milliseconds: 300),
          burst: 1,
          maxWait: Duration(seconds: 30),
        ),
      );
      adapter.limiter = limiter;
      await adapter.start();
      final route = (await adapter.discoverRoutes(peer)).single;
      var sealCalls = 0;
      TransportEnvelope sealedLater(String id) => TransportEnvelope(
        id: id,
        recipientDeviceId: 'dev-bob',
        // The placeholder: as big as the sealed bytes can be.
        bytes: pattern(2000),
        seal: () async {
          sealCalls++;
          return pattern(1500);
        },
        createdAt: DateTime.utc(2026, 10, 30),
      );
      // The first takes the turn and is sealed at once (nothing to wait for).
      await adapter.sendEnvelope(
        peer: peer,
        route: route,
        envelope: sealedLater('s1'),
      );
      expect(sealCalls, 1);
      // The second waits for its turn: not sealed while it waits.
      final waiting = adapter.sendEnvelope(
        peer: peer,
        route: route,
        envelope: sealedLater('s2'),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(sealCalls, 1, reason: 'sealed before its turn');
      await waiting;
      expect(sealCalls, 2);
      // A refused one spends no key.
      limiter.pushedBack(retryAfter: const Duration(minutes: 5));
      await expectLater(
        adapter.sendEnvelope(
          peer: peer,
          route: route,
          envelope: sealedLater('s3'),
        ),
        throwsA(isA<LimiterRefused>()),
      );
      expect(sealCalls, 2, reason: 'a refused send was sealed');
    });

    test(
      'a channel that paces its own frames (mail) gets the turn taken for '
      'it: sealed after the turn, and the channel does not take another',
      () async {
        final limiter = NetworkLimiter(
          const LimiterBudget(
            name: 'mail',
            gap: Duration(milliseconds: 300),
            burst: 1,
            maxWait: Duration(seconds: 30),
          ),
        );
        final mail = _TurnCheckingChannel('npub-me|wss://relay.one');
        final paced = CarrierTransportAdapter(
          kind: TransportKind.nostr,
          sealer: sealer,
          framing: CarrierFraming.nostr,
        )..attach(mail);
        paced
          ..limiter = limiter
          ..channelPacesFrames = true;
        await paced.start();
        final route = (await paced.discoverRoutes(peer)).single;
        var seals = 0;
        TransportEnvelope envelope(String id) => TransportEnvelope(
          id: id,
          recipientDeviceId: 'dev-bob',
          bytes: pattern(600),
          seal: () async {
            seals++;
            return pattern(500);
          },
          createdAt: DateTime.utc(2026, 10, 30),
        );
        await paced.sendEnvelope(
          peer: peer,
          route: route,
          envelope: envelope('a'),
        );
        final waiting = paced.sendEnvelope(
          peer: peer,
          route: route,
          envelope: envelope('b'),
        );
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(seals, 1, reason: 'sealed before the turn');
        await waiting;
        expect(seals, 2);
        expect(mail.tokens, [
          true,
          true,
        ], reason: 'the channel took its own turn');
      },
    );

    test(
      'a channel with waits of its own is given the seal to run last',
      () async {
        final lazy = _LazyChannel('npub-me|wss://relay.one');
        final a = CarrierTransportAdapter(
          kind: TransportKind.nostr,
          sealer: sealer,
          framing: CarrierFraming.nostr,
        )..attach(lazy);
        await a.start();
        final route = (await a.discoverRoutes(peer)).single;
        var seals = 0;
        lazy.probe = () => seals;
        await a.sendEnvelope(
          peer: peer,
          route: route,
          envelope: TransportEnvelope(
            id: 'z',
            recipientDeviceId: 'dev-bob',
            bytes: pattern(900),
            seal: () async {
              seals++;
              return pattern(800);
            },
            createdAt: DateTime.utc(2026, 11, 2),
          ),
        );
        expect(lazy.sealsSeenBeforeWait, 0);
        expect(lazy.sealsSeenAfterWait, 1);
        expect(seals, 1);
      },
    );

    test('routes tried for one send share one seal; a seal that failed is '
        'made again by the next route', () async {
      var calls = 0;
      final envelope = TransportEnvelope(
        id: 'x',
        recipientDeviceId: 'dev-bob',
        bytes: pattern(100),
        seal: () async {
          calls++;
          if (calls == 1) throw StateError('no session');
          return pattern(80);
        },
        createdAt: DateTime.utc(2026, 10, 30),
      );
      await expectLater(envelope.sealedBytes(), throwsStateError);
      final second = await envelope.sealedBytes();
      final third = await envelope.sealedBytes();
      expect(calls, 2);
      expect(identical(second, third), isTrue);
    });

    test(
      'an account limiter paces frames, and a flood wait is shared',
      () async {
        var now = DateTime.utc(2026, 10, 30, 12);
        final limiter = NetworkLimiter(
          const LimiterBudget(
            name: 'test',
            gap: Duration(milliseconds: 5),
            burst: 100,
            maxWait: Duration(seconds: 30),
          ),
          now: () => now,
        );
        adapter.limiter = limiter;
        await adapter.start();
        final route = (await adapter.discoverRoutes(peer)).single;
        TransportEnvelope envelope(String id, int size) => TransportEnvelope(
          id: id,
          recipientDeviceId: 'dev-bob',
          bytes: pattern(size),
          createdAt: DateTime.utc(2026, 10, 30),
        );
        // Frames pass the limiter (three frames of a 50 KB envelope).
        await adapter.sendEnvelope(
          peer: peer,
          route: route,
          envelope: envelope('m1', 50 * 1024),
        );
        expect(channel.sent, hasLength(3));
        // The server named a wait on another chat's send: the account rests.
        limiter.pushedBack(retryAfter: const Duration(minutes: 5));
        // This envelope would wait out its deadline: refused before any frame.
        await expectLater(
          adapter.sendEnvelope(
            peer: peer,
            route: route,
            envelope: envelope('m2', 50 * 1024),
          ),
          throwsA(isA<LimiterRefused>()),
        );
        expect(channel.sent, hasLength(3), reason: 'no half-sent envelope');
        // Time passes; the account may send again.
        now = now.add(const Duration(minutes: 6));
        await adapter.sendEnvelope(
          peer: peer,
          route: route,
          envelope: envelope('m3', 50 * 1024),
        );
        expect(channel.sent, hasLength(6));
      },
    );

    test(
      'a server\'s slow-down in a frame\'s error makes the account rest',
      () async {
        final limiter = NetworkLimiter(
          const LimiterBudget(name: 'test', maxWait: Duration(seconds: 30)),
        );
        final failing = _FailingChannel(
          const TelegramBotException(
            'sendMessage',
            429,
            'Too Many Requests',
            retryAfter: 11,
          ),
        );
        final telegram = CarrierTransportAdapter(
          kind: TransportKind.nostr,
          sealer: sealer,
          framing: CarrierFraming.nostr,
        )..attach(failing);
        telegram.limiter = limiter;
        await telegram.start();
        final route = (await telegram.discoverRoutes(peer)).single;
        await expectLater(
          telegram.sendEnvelope(
            peer: peer,
            route: route,
            envelope: TransportEnvelope(
              id: 'm1',
              recipientDeviceId: 'dev-bob',
              bytes: pattern(100),
              createdAt: DateTime.utc(2026, 10, 30),
            ),
          ),
          throwsA(isA<TelegramBotException>()),
        );
        expect(limiter.restRemaining.inSeconds, inInclusiveRange(10, 11));
      },
    );

    test('a radio sends within its airtime budget and skips spare copies '
        'when it runs low', () async {
      var now = DateTime.utc(2026, 10, 30, 12);
      final limiter = NetworkLimiter(
        RadioAirtime.forRate(name: 'test radio', bitsPerSecond: 8000),
        now: () => now,
      );
      // 8000 bit/s with half kept for others: 30000 bytes a minute.
      expect(limiter.budget.quota, 30000);
      final small = NetworkLimiter(
        RadioAirtime.conservative('test radio'),
        now: () => now,
      );
      adapter.limiter = small;
      await adapter.start();
      final route = (await adapter.discoverRoutes(peer)).single;
      TransportEnvelope envelope(String id, int size) => TransportEnvelope(
        id: id,
        recipientDeviceId: 'dev-bob',
        bytes: pattern(size),
        createdAt: DateTime.utc(2026, 10, 30),
      );
      expect(RadioAirtime.allowsExtraCopy(small), isTrue);
      await adapter.sendEnvelope(
        peer: peer,
        route: route,
        envelope: envelope('m1', 300),
      );
      expect(small.usedShare, greaterThan(0.5));
      expect(
        RadioAirtime.allowsExtraCopy(small),
        isFalse,
        reason: 'over half the minute used',
      );
      // The account rests (a flood wait): the envelope would wait out its
      // deadline and is refused before any frame leaves.
      small.pushedBack(retryAfter: const Duration(hours: 1));
      final framesBefore = channel.sent.length;
      await expectLater(
        adapter.sendEnvelope(
          peer: peer,
          route: route,
          envelope: envelope('m2', 300),
        ),
        throwsA(isA<LimiterRefused>()),
      );
      expect(channel.sent.length, framesBefore);
      now = now.add(const Duration(hours: 1));
      // The minute passes: the budget is free again.
      now = now.add(const Duration(minutes: 2));
      expect(small.usedShare, 0);
      expect(RadioAirtime.allowsExtraCopy(small), isTrue);
    });

    for (final spaced in [false, true]) {
      test(
        'M45 radio refuses before a partial envelope, spacing=$spaced',
        () async {
          final limiter = NetworkLimiter(
            LimiterBudget(
              name: 'radio',
              costInBytes: true,
              quota: spaced ? 500 : 100,
              window: const Duration(milliseconds: 1300),
            ),
          );
          final radio = CarrierTransportAdapter(
            kind: TransportKind.nostr,
            sealer: sealer,
            framing: const CarrierFraming(maxSealedBytes: 256, chunkBytes: 50),
            frameSpacing: spaced
                ? const Duration(milliseconds: 1200)
                : Duration.zero,
            sendAttemptTimeout: const Duration(seconds: 4),
          )..attach(channel);
          radio.limiter = limiter;
          await radio.start();
          final route = (await radio.discoverRoutes(peer)).single;
          // Three 61-byte frames need either two complete window releases
          // or two pauses. Both exceed the two seconds left after margin.
          await expectLater(
            radio.sendEnvelope(
              peer: peer,
              route: route,
              envelope: TransportEnvelope(
                id: 'radio',
                recipientDeviceId: 'dev-bob',
                bytes: pattern(150),
                createdAt: DateTime.utc(2026, 10, 30),
              ),
            ),
            throwsA(
              isA<LimiterRefused>()
                  .having(
                    (e) => e.retryIn,
                    'retryIn',
                    Duration(milliseconds: spaced ? 2400 : 2600),
                  )
                  .having((e) => e.sendAttempted, 'sendAttempted', false),
            ),
          );
          expect(channel.sent, isEmpty);
          expect(limiter.usedShare, 0);
          await radio.stop();
          limiter.close();
        },
      );
    }

    test('a long message on a radio waits its minutes, it is not refused '
        'for being long', () async {
      // A radio budget in miniature (a window is 60 ms): 450 bytes a window.
      final limiter = NetworkLimiter(
        const LimiterBudget(
          name: 'radio',
          costInBytes: true,
          quota: 450,
          window: Duration(milliseconds: 60),
          maxQueue: 16,
          maxWait: Duration(milliseconds: 100),
        ),
      );
      final radio = CarrierTransportAdapter(
        kind: TransportKind.nostr,
        sealer: sealer,
        framing: const CarrierFraming(maxSealedBytes: 4096, chunkBytes: 200),
        sendAttemptTimeout: RadioAirtime.sendAttemptTimeout,
      )..attach(channel);
      radio.limiter = limiter;
      await radio.start();
      final route = (await radio.discoverRoutes(peer)).single;
      // About 2 KB: several windows, more than maxWait, less than a full
      // sealed envelope needs.
      final started = DateTime.now();
      await radio.sendEnvelope(
        peer: peer,
        route: route,
        envelope: TransportEnvelope(
          id: 'long',
          recipientDeviceId: 'dev-bob',
          bytes: pattern(2000),
          createdAt: DateTime.utc(2026, 10, 30),
        ),
      );
      expect(channel.sent, hasLength(greaterThan(8)));
      expect(
        DateTime.now().difference(started),
        greaterThan(const Duration(milliseconds: 100)),
      );
    });

    test('a 4 KB envelope over a base64 radio is admitted', () async {
      // A radio budget in miniature (a window is 60 ms): 450 bytes a window.
      // A full base64 frame costs 152 bytes on air. Three cannot share
      // a 450-byte window even when their raw bytes would fit.
      final text = _AirtimeChannel('npub-me|wss://relay.one');
      final radio = CarrierTransportAdapter(
        kind: TransportKind.meshCore,
        sealer: sealer,
        framing: meshCoreFraming,
        sendAttemptTimeout: RadioAirtime.sendAttemptTimeout,
      )..attach(text);
      radio.limiter = NetworkLimiter(
        const LimiterBudget(
          name: 'radio',
          costInBytes: true,
          quota: 450,
          window: Duration(milliseconds: 60),
          maxQueue: 64,
          maxWait: Duration(milliseconds: 100),
        ),
      );
      await radio.start();
      const meshPeer = TransportPeer(
        deviceId: 'dev-bob',
        transportAddresses: {
          TransportKind.meshCore: 'npub-bob|wss://relay.two',
        },
      );
      final route = (await radio.discoverRoutes(meshPeer)).single;
      await radio.sendEnvelope(
        peer: meshPeer,
        route: route,
        envelope: TransportEnvelope(
          id: 'four-kb',
          recipientDeviceId: 'dev-bob',
          bytes: pattern(4096),
          createdAt: DateTime.utc(2026, 10, 30),
        ),
      );
      expect(text.sent, hasLength(meshCoreFraming.maxFrames));
      int air(int index) => text.airBytes(text.sent[index].$2.length);
      expect([air(0), air(1), air(2)], [152, 148, 148]);
      final actual = NetworkLimiter(RadioAirtime.conservative('MeshCore'));
      expect(
        actual.projectedByteWait(
          text.sent.length,
          air,
          spacing: const Duration(seconds: 3),
        ),
        const Duration(minutes: 13, seconds: 3),
      );
      actual.close();
      final decoder = CarrierReassembler(framing: meshCoreFraming);
      Uint8List? sealed;
      for (final (_, frame) in text.sent.reversed) {
        expect(frame.length, lessThanOrEqualTo(meshCorePayloadBytes - 1));
        sealed = decoder.addBinary('peer', frame);
      }
      expect(
        sealed,
        await sealer.seal(TransportKind.meshCore, 'dev-bob', pattern(4096)),
      );
      await radio.stop();
      radio.limiter!.close();
    });

    test(
      'M45 partial radio frames stay within one owner and attempt',
      () async {
        var now = DateTime.utc(2026, 10, 30, 12);
        final radio = CarrierTransportAdapter(
          kind: TransportKind.meshCore,
          sealer: sealer,
          framing: meshCoreFraming,
          sendAttemptTimeout: const Duration(hours: 1),
          now: () => now,
        )..attach(channel);
        await radio.start();
        final bytes = pattern(200);
        final sealed = await sealer.seal(
          TransportKind.meshCore,
          'dev-bob',
          bytes,
        );
        // A receiver accepts the original fixed chunks even when the last
        // one arrives after the ordinary ten-minute reassembly period.
        final legacy = carrierBinaryFrames(meshCoreFraming, sealed);
        final inbound = radio.inboundEnvelopes.first;
        radio.receiveFrame('sender', legacy.first);
        now = now.add(const Duration(minutes: 13, seconds: 3));
        radio.receiveFrame('sender', legacy.last);
        expect(
          (await inbound.timeout(const Duration(seconds: 2))).bytes,
          bytes,
        );

        final expired = carrierBinaryFrames(meshCoreFraming, sealed);
        radio.receiveFrame('sender', expired.first);
        now = now.add(
          RadioAirtime.sendAttemptTimeout + const Duration(seconds: 1),
        );
        radio.receiveFrame('sender', expired.last);
        final old = carrierBinaryFrames(meshCoreFraming, sealed);
        radio.receiveFrame('sender', old.first);
        radio.attach(_AirtimeChannel('replacement'));
        radio.receiveFrame('sender', old.last);
        final detached = carrierBinaryFrames(meshCoreFraming, sealed);
        radio.receiveFrame('sender', detached.first);
        await radio.detach();
        radio.attach(channel);
        radio.receiveFrame('sender', detached.last);
        await Future<void>.delayed(Duration.zero);
        expect(sealer.opened, 1);
        await radio.stop();
      },
    );

    test('waiting for a turn never outlasts the attempt', () async {
      final limiter = NetworkLimiter(
        const LimiterBudget(name: 'net', maxWait: Duration(seconds: 30)),
      );
      final hooked = _HookChannel('npub-me|wss://relay.one');
      final timed = CarrierTransportAdapter(
        kind: TransportKind.nostr,
        sealer: sealer,
        framing: CarrierFraming.nostr,
        sendAttemptTimeout: const Duration(seconds: 4),
      )..attach(hooked);
      timed.limiter = limiter;
      // A flood wait named by another chat after the first frame went out.
      hooked.afterSend = () =>
          limiter.pushedBack(retryAfter: const Duration(minutes: 5));
      await timed.start();
      final route = (await timed.discoverRoutes(peer)).single;
      await expectLater(
        timed.sendEnvelope(
          peer: peer,
          route: route,
          envelope: TransportEnvelope(
            id: 'm1',
            recipientDeviceId: 'dev-bob',
            bytes: pattern(50 * 1024),
            createdAt: DateTime.utc(2026, 10, 30),
          ),
        ),
        throwsA(isA<LimiterRefused>()),
      );
      expect(hooked.sent, hasLength(1));
    });

    test('a frame with no ack code makes no delivery receipt', () async {
      final radio = _AckingChannel('npub-me|wss://relay.one', zeroIds: true);
      final tracked = CarrierTransportAdapter(
        kind: TransportKind.nostr,
        sealer: sealer,
        framing: CarrierFraming.nostr,
      )..attach(radio);
      await tracked.start();
      final receipts = <CarrierDeliveryReceipt>[];
      final subscription = tracked.deliveryReceipts.listen(receipts.add);
      addTearDown(subscription.cancel);
      final route = (await tracked.discoverRoutes(peer)).single;
      await tracked.sendEnvelope(
        peer: peer,
        route: route,
        envelope: TransportEnvelope(
          id: 'm1',
          recipientDeviceId: 'dev-bob',
          bytes: pattern(100),
          createdAt: DateTime.utc(2026, 10, 30),
        ),
      );
      radio.ack(0);
      await Future<void>.delayed(Duration.zero);
      expect(receipts, isEmpty);
    });

    test('a confirmation nobody claimed within 30 s is forgotten', () async {
      var now = DateTime.utc(2026, 10, 30, 12);
      for (final late in [false, true]) {
        final radio = _AckingChannel('npub-me|wss://relay.one');
        final tracked = CarrierTransportAdapter(
          kind: TransportKind.nostr,
          sealer: sealer,
          framing: CarrierFraming.nostr,
          now: () => now,
        )..attach(radio);
        await tracked.start();
        final receipts = <CarrierDeliveryReceipt>[];
        final subscription = tracked.deliveryReceipts.listen(receipts.add);
        addTearDown(subscription.cancel);
        final route = (await tracked.discoverRoutes(peer)).single;
        radio.ack(100); // before anything was sent
        await Future<void>.delayed(Duration.zero);
        now = now.add(Duration(seconds: late ? 31 : 5));
        await tracked.sendEnvelope(
          peer: peer,
          route: route,
          envelope: TransportEnvelope(
            id: 'm1',
            recipientDeviceId: 'dev-bob',
            bytes: pattern(100),
            createdAt: DateTime.utc(2026, 10, 30),
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(receipts.length, late ? 0 : 1, reason: 'late: $late');
      }
    });

    test('a confirmation that beats the send call still counts', () async {
      final radio = _AckingChannel(
        'npub-me|wss://relay.one',
        ackBeforeReturn: true,
      );
      final tracked = CarrierTransportAdapter(
        kind: TransportKind.nostr,
        sealer: sealer,
        framing: CarrierFraming.nostr,
      )..attach(radio);
      await tracked.start();
      final receipts = <CarrierDeliveryReceipt>[];
      final subscription = tracked.deliveryReceipts.listen(receipts.add);
      addTearDown(subscription.cancel);
      final route = (await tracked.discoverRoutes(peer)).single;
      await tracked.sendEnvelope(
        peer: peer,
        route: route,
        envelope: TransportEnvelope(
          id: 'm1',
          recipientDeviceId: 'dev-bob',
          bytes: pattern(50 * 1024),
          createdAt: DateTime.utc(2026),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(receipts.single.envelopeId, 'm1');
    });

    test('a cancelled send puts no more frames on air', () async {
      final slow = CarrierTransportAdapter(
        kind: TransportKind.nostr,
        sealer: sealer,
        framing: CarrierFraming.nostr,
        frameSpacing: const Duration(milliseconds: 100),
      )..attach(channel);
      await slow.start();
      final route = (await slow.discoverRoutes(peer)).single;
      final sending = slow.sendEnvelope(
        peer: peer,
        route: route,
        envelope: TransportEnvelope(
          id: 'm',
          recipientDeviceId: 'dev-bob',
          bytes: pattern(100 * 1024),
          createdAt: DateTime.utc(2026),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 150));
      // Its receipt came by another route.
      await slow.cancel(carrierSendId('dev-bob', 'm'));
      await expectLater(sending, throwsA(isA<TransportSendCancelled>()));
      expect(channel.sent.length, lessThan(4));
      // Another device's copy of the same message still goes.
      channel.sent.clear();
      await slow.cancel(carrierSendId('dev-carol', 'm2'));
      await slow.sendEnvelope(
        peer: peer,
        route: route,
        envelope: TransportEnvelope(
          id: 'm2',
          recipientDeviceId: 'dev-bob',
          bytes: pattern(1024),
          createdAt: DateTime.utc(2026),
        ),
      );
      expect(channel.sent, isNotEmpty);
      // A send of the stopped message started later still goes.
      channel.sent.clear();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await slow.sendEnvelope(
        peer: peer,
        route: route,
        envelope: TransportEnvelope(
          id: 'm',
          recipientDeviceId: 'dev-bob',
          bytes: pattern(1024),
          createdAt: DateTime.utc(2026),
        ),
      );
      expect(channel.sent, isNotEmpty);
    });

    test(
      'confirmations of early frames count while later ones go out',
      () async {
        final radio = _AckingChannel(
          'npub-me|wss://relay.one',
          ackAtOnce: true,
        );
        final tracked = CarrierTransportAdapter(
          kind: TransportKind.nostr,
          sealer: sealer,
          framing: CarrierFraming.nostr,
          frameSpacing: const Duration(milliseconds: 20),
        )..attach(radio);
        await tracked.start();
        final receipts = <CarrierDeliveryReceipt>[];
        final subscription = tracked.deliveryReceipts.listen(receipts.add);
        addTearDown(subscription.cancel);
        final route = (await tracked.discoverRoutes(peer)).single;
        await tracked.sendEnvelope(
          peer: peer,
          route: route,
          envelope: TransportEnvelope(
            id: 'early',
            recipientDeviceId: 'dev-bob',
            bytes: pattern(50 * 1024),
            createdAt: DateTime.utc(2026),
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(radio.sentIds.length, greaterThan(1));
        expect(receipts.single.envelopeId, 'early');
      },
    );

    test('a channel that does not confirm frames makes no receipts', () async {
      await adapter.start();
      final receipts = <CarrierDeliveryReceipt>[];
      final subscription = adapter.deliveryReceipts.listen(receipts.add);
      addTearDown(subscription.cancel);
      await adapter.sendEnvelope(
        peer: peer,
        route: (await adapter.discoverRoutes(peer)).single,
        envelope: TransportEnvelope(
          id: 'plain',
          recipientDeviceId: 'dev-bob',
          bytes: pattern(1024),
          createdAt: DateTime.utc(2026),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(receipts, isEmpty);
    });

    test('file streams are refused', () async {
      final route = (await adapter.discoverRoutes(peer)).single;
      final receipt = await adapter.sendAttachmentRange(
        peer: peer,
        route: route,
        range: AttachmentRange(
          attachmentId: 'a',
          offset: 0,
          bytes: Uint8List(1),
          sha256Base64: '',
        ),
      );
      expect(receipt.accepted, isFalse);
    });

    test('the sender identity is the part before the first bar', () {
      expect(carrierSenderIdentity('npub|wss://a,wss://b'), 'npub');
      expect(carrierSenderIdentity('alone'), 'alone');
    });
  });

  group('registry', () {
    test('routes of equal policy and path are ordered by rank', () async {
      final registry = TransportRegistry([
        _StaticAdapter(TransportKind.deltaChat),
        _StaticAdapter(TransportKind.nostr),
        _StaticAdapter(TransportKind.matrix),
      ]);
      final routes = await registry.routesFor(
        const TransportPeer(deviceId: 'x'),
        policies: defaultTransportPolicies(),
      );
      expect(routes.map((route) => route.transport), [
        TransportKind.matrix,
        TransportKind.nostr,
        TransportKind.deltaChat,
      ]);
    });

    test('a slow carrier gets its own attempt timeout', () async {
      final slow = _StaticAdapter(
        TransportKind.nostr,
        delay: const Duration(milliseconds: 300),
        timeout: const Duration(seconds: 5),
      );
      final registry = TransportRegistry([slow]);
      final result = await registry.deliverEnvelope(
        peer: const TransportPeer(deviceId: 'x'),
        policies: defaultTransportPolicies(),
        envelope: TransportEnvelope(
          id: 'm',
          recipientDeviceId: 'x',
          bytes: Uint8List(1),
          createdAt: DateTime.utc(2026),
        ),
      );
      expect(result.receipt.accepted, isTrue);
    });

    test('without one, a slow send falls back after four seconds', () async {
      final slow = _StaticAdapter(
        TransportKind.nostr,
        delay: const Duration(seconds: 6),
      );
      final registry = TransportRegistry([slow]);
      await expectLater(
        registry.deliverEnvelope(
          peer: const TransportPeer(deviceId: 'x'),
          policies: defaultTransportPolicies(),
          envelope: TransportEnvelope(
            id: 'm',
            recipientDeviceId: 'x',
            bytes: Uint8List(1),
            createdAt: DateTime.utc(2026),
          ),
        ),
        throwsStateError,
      );
    });
  });

  group('kinds and policies', () {
    test('Online gates internet carriers only', () {
      const global = GlobalConnectivityPreferences(onlineEnabled: false);
      for (final kind in [
        TransportKind.nostr,
        TransportKind.deltaChat,
        TransportKind.tor,
        TransportKind.matrix,
      ]) {
        expect(
          global.policyFor(kind),
          TransportPolicy.disabled,
          reason: '$kind',
        );
      }
      for (final kind in [
        TransportKind.reticulum,
        TransportKind.meshtastic,
        TransportKind.meshCore,
        TransportKind.bitchat,
      ]) {
        expect(
          global.policyFor(kind),
          TransportPolicy.automatic,
          reason: '$kind',
        );
      }
    });

    test('only bulk transports carry file chunks', () {
      expect(
        TransportKind.values.where((kind) => kind.carriesBulk),
        unorderedEquals([
          TransportKind.lan,
          TransportKind.iroh,
          TransportKind.conestRelay,
          TransportKind.optical,
          TransportKind.localSend,
          TransportKind.tor,
        ]),
      );
    });

    test('each carrier has a route mark', () {
      for (final kind in TransportKind.values.where((k) => k.isCarrier)) {
        final route = MessageRoute.forCarrier(kind);
        expect(route, isNotNull, reason: '$kind');
        expect(route!.carrierKind, kind);
        expect(MessageRoute.fromTransport(kind, null), route);
      }
      expect(MessageRoute.plainMatrix.carrierKind, TransportKind.matrix);
      expect(MessageRoute.irohDirect.carrierKind, isNull);
    });

    test('Email and Reticulum placeholders saved as disabled are reset', () {
      final saved = {
        'transportPolicies': {
          'deltaChat': 'disabled',
          'reticulum': 'disabled',
          'iroh': 'preferred',
        },
      };
      final old = ContactRoutingPreferences.fromJson(saved);
      expect(old.policyFor(TransportKind.deltaChat), TransportPolicy.automatic);
      expect(old.policyFor(TransportKind.reticulum), TransportPolicy.automatic);
      expect(old.policyFor(TransportKind.iroh), TransportPolicy.preferred);
      expect(old.policyFor(TransportKind.nostr), TransportPolicy.automatic);
      final global = GlobalConnectivityPreferences.fromJson(saved);
      expect(
        global.policyFor(TransportKind.deltaChat),
        TransportPolicy.automatic,
      );

      // A choice saved after the reset is kept.
      final chosen = ContactRoutingPreferences.fromJson(
        jsonDecode(
              jsonEncode(
                old
                    .copyWith(
                      transportPolicies: {
                        ...old.transportPolicies,
                        TransportKind.deltaChat: TransportPolicy.disabled,
                      },
                    )
                    .toJson(),
              ),
            )
            as Map<String, dynamic>,
      );
      expect(
        chosen.policyFor(TransportKind.deltaChat),
        TransportPolicy.disabled,
      );
    });
  });

  group('carrier addresses', () {
    final t1 = DateTime.utc(2026, 10, 4, 10);
    final t2 = DateTime.utc(2026, 10, 4, 11);
    final t3 = DateTime.utc(2026, 10, 4, 12);

    test('a newer exchange sets and clears, an older one is ignored', () {
      final set = mergeCarrierAddresses(const {}, {
        TransportKind.nostr: 'npub-a',
      }, at: t2)!;
      expect(set[TransportKind.nostr]!.value, 'npub-a');
      expect(
        mergeCarrierAddresses(set, const {}, at: t1),
        isNull,
        reason: 'a late older exchange cannot clear it',
      );
      final cleared = mergeCarrierAddresses(set, const {}, at: t3)!;
      expect(cleared[TransportKind.nostr]!.value, isNull);
      expect(
        mergeCarrierAddresses(cleared, {TransportKind.nostr: 'npub-a'}, at: t2),
        isNull,
        reason: 'a late older exchange cannot restore it',
      );
    });

    test('an unchanged address takes the newer time', () {
      final set = mergeCarrierAddresses(const {}, {
        TransportKind.nostr: 'npub-a',
      }, at: t1)!;
      final again = mergeCarrierAddresses(set, {
        TransportKind.nostr: 'npub-a',
      }, at: t3)!;
      expect(again[TransportKind.nostr]!.at, t3);
      expect(mergeCarrierAddresses(again, const {}, at: t2), isNull);
    });

    test('Matrix is left to its own field', () {
      expect(
        mergeCarrierAddresses(const {}, {
          TransportKind.matrix: '@a:b|DEV',
        }, at: t1),
        isNull,
      );
    });

    test('contact records keep carrier addresses across a save', () {
      final contact = ContactRecord(
        accountId: 'acct',
        deviceId: 'dev',
        alias: 'Bob',
        displayName: 'Bob',
        bio: '',
        relayCapable: false,
        publicKeyBase64: 'key',
        routeHints: const [],
        safetyNumber: '1',
        trustedAt: t1,
        matrixAddress: '@bob:fake.test|CONEST_bob',
        carrierAddresses: {
          TransportKind.nostr: CarrierAddress(value: 'npub-b|wss://r', at: t2),
          TransportKind.deltaChat: CarrierAddress(value: null, at: t3),
        },
      );
      final restored = ContactRecord.fromJson(
        jsonDecode(jsonEncode(contact.toJson())) as Map<String, dynamic>,
      );
      expect(restored.carrierAddress(TransportKind.nostr), 'npub-b|wss://r');
      expect(restored.carrierAddresses[TransportKind.nostr]!.at, t2);
      expect(restored.carrierAddress(TransportKind.deltaChat), isNull);
      expect(restored.carrierAddresses[TransportKind.deltaChat]!.at, t3);
      expect(
        restored.carrierAddress(TransportKind.matrix),
        '@bob:fake.test|CONEST_bob',
      );
    });
  });
}

/// Test sealer: XORs with a constant and names the peer `dev-bob`.
class _XorSealer implements CarrierSealer {
  bool accepted = true;
  int opened = 0;

  @override
  bool acceptsSender(TransportKind kind, String sender) => accepted;

  @override
  Future<Uint8List> seal(
    TransportKind kind,
    String peerDeviceId,
    Uint8List envelope,
  ) async => Uint8List.fromList([for (final byte in envelope) byte ^ 0x5a]);

  @override
  Future<({String peerDeviceId, Uint8List envelope})?> open(
    TransportKind kind,
    String sender,
    Uint8List sealed,
  ) async {
    opened++;
    return (
      peerDeviceId: 'dev-bob',
      envelope: Uint8List.fromList([for (final byte in sealed) byte ^ 0x5a]),
    );
  }
}

class _AckingChannel implements AcknowledgingCarrierChannel {
  _AckingChannel(
    this.localAddress, {
    this.ackAtOnce = false,
    this.ackBeforeReturn = false,
    this.zeroIds = false,
  });

  /// The network gives no ack code (id 0), as a radio may for some messages.
  final bool zeroIds;

  /// The confirmation comes before the send call returns.
  final bool ackBeforeReturn;

  /// The far radio confirms each frame as soon as it is sent.
  final bool ackAtOnce;

  final List<int> sentIds = [];
  final _acks = StreamController<({int frameId, bool ok})>.broadcast();
  var _next = 100;

  @override
  final String localAddress;

  @override
  String get routeLabel => 'fake radio';

  @override
  Future<void> sendFrame(String address, Uint8List frame) =>
      sendTrackedFrame(address, frame);

  @override
  Future<int> sendTrackedFrame(String address, Uint8List frame) async {
    final id = zeroIds ? 0 : _next++;
    sentIds.add(id);
    if (ackBeforeReturn) ack(id);
    if (ackAtOnce) scheduleMicrotask(() => ack(id));
    return id;
  }

  @override
  Stream<({int frameId, bool ok})> get frameAcks => _acks.stream;

  bool get hasListener => _acks.hasListener;

  void ack(int id, {bool ok = true}) => _acks.add((frameId: id, ok: ok));
}

class _ManagedRadio extends _AckingChannel implements ManagedCarrierChannel {
  _ManagedRadio(super.localAddress);

  int starts = 0;
  @override
  void start() => starts++;
  @override
  Future<void> stop() async {
    stops++;
  }

  int stops = 0;
}

class _ManagedCancelRadio extends _ManagedRadio {
  _ManagedCancelRadio(super.localAddress);

  final entered = Completer<void>();
  final release = Completer<void>();
  late final _first = StreamController<({int frameId, bool ok})>(
    onCancel: () {
      entered.complete();
      return release.future;
    },
  );

  @override
  Stream<({int frameId, bool ok})> get frameAcks =>
      entered.isCompleted ? super.frameAcks : _first.stream;
}

class _DelayedCancelRadio extends _AckingChannel {
  _DelayedCancelRadio(super.localAddress);

  final entered = Completer<void>();
  final release = Completer<void>();
  void Function()? onCancel;
  late final _stream = StreamController<({int frameId, bool ok})>(
    onCancel: () {
      onCancel?.call();
      entered.complete();
      return release.future;
    },
  );

  @override
  Stream<({int frameId, bool ok})> get frameAcks => _stream.stream;
}

class _HeldRadio extends _AckingChannel {
  _HeldRadio(super.localAddress);

  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Future<int> sendTrackedFrame(String address, Uint8List frame) async {
    final id = await super.sendTrackedFrame(address, frame);
    entered.complete();
    await release.future;
    return id;
  }
}

class _HookChannel extends _RecordingChannel {
  _HookChannel(super.localAddress);

  void Function()? afterSend;

  @override
  Future<void> sendFrame(String address, Uint8List frame) async {
    await super.sendFrame(address, frame);
    afterSend?.call();
  }
}

class _FailingChannel implements CarrierChannel {
  _FailingChannel(this.error);
  final Object error;

  @override
  String get localAddress => 'npub-me|wss://relay.one';

  @override
  String get routeLabel => 'failing';

  @override
  Future<void> sendFrame(String address, Uint8List frame) async => throw error;
}

/// A channel that carries frames as base64 text, like MeshCore.
class _AirtimeChannel extends _RecordingChannel
    implements AirtimeSizedCarrierChannel {
  _AirtimeChannel(super.localAddress);

  @override
  int airBytes(int frameLength) => (frameLength + 1 + 2) ~/ 3 * 4;
}

class _RecordingChannel implements CarrierChannel {
  _RecordingChannel(this.localAddress);

  final List<(String, Uint8List)> sent = [];

  @override
  final String localAddress;

  @override
  String get routeLabel => 'fake relays';

  @override
  Future<void> sendFrame(String address, Uint8List frame) async =>
      sent.add((address, frame));
}

/// A channel that waits on its own before it needs the frame.
class _LazyChannel extends _RecordingChannel
    implements LazyFrameCarrierChannel {
  _LazyChannel(super.localAddress);

  int Function()? probe;
  int sealsSeenBeforeWait = -1;
  int sealsSeenAfterWait = -1;
  int calls = 0;

  @override
  Future<void> sendFrameLazy(
    String address,
    Future<Uint8List> Function() makeFrame,
  ) async {
    // (The adapter counts seals through the envelope; the test reads them
    // via the frame being made only now.)
    await Future<void>.delayed(const Duration(milliseconds: 30));
    sealsSeenBeforeWait = probe?.call() ?? -1;
    final frame = await makeFrame();
    calls++;
    sealsSeenAfterWait = calls;
    sent.add((address, frame));
  }
}

/// A channel that would take its own turn for each frame: it says whether
/// the turn was already taken for it.
class _TurnCheckingChannel extends _RecordingChannel {
  _TurnCheckingChannel(super.localAddress);

  final List<bool> tokens = [];

  @override
  Future<void> sendFrame(String address, Uint8List frame) async {
    tokens.add(TurnToken.take());
    return super.sendFrame(address, frame);
  }
}

/// Always offers one store-and-forward route and accepts after [delay].
class _StaticAdapter implements TransportAdapter {
  _StaticAdapter(this.kind, {this.delay = Duration.zero, this.timeout});

  @override
  final TransportKind kind;
  final Duration delay;
  final Duration? timeout;

  @override
  TransportCapabilities get capabilities => TransportCapabilities(
    requiresPeerOnline: false,
    supportsStoreForward: true,
    duplex: true,
    requiresUserAction: false,
    supportsAttachmentStreaming: false,
    reportsPath: true,
    sendAttemptTimeout: timeout,
  );

  RouteCandidate get _route => RouteCandidate(
    transport: kind,
    path: TransportPathKind.storeForward,
    routeId: kind.name,
    label: kind.label,
    trust: TransportTrustState.pinnedTransport,
  );

  @override
  Future<List<RouteCandidate>> discoverRoutes(TransportPeer peer) async => [
    _route,
  ];

  @override
  Future<DeliveryReceipt> sendEnvelope({
    required TransportPeer peer,
    required RouteCandidate route,
    required TransportEnvelope envelope,
  }) async {
    await Future<void>.delayed(delay);
    return DeliveryReceipt(
      state: DeliveryReceiptState.storedForPeer,
      route: route,
      at: DateTime.now().toUtc(),
    );
  }

  @override
  Future<DeliveryReceipt> sendAttachmentRange({
    required TransportPeer peer,
    required RouteCandidate route,
    required AttachmentRange range,
  }) async => throw UnimplementedError();

  @override
  Future<void> cancel(String operationId) async {}

  @override
  Future<void> start() async {}

  @override
  Future<void> stop() async {}

  @override
  Stream<RouteCandidate> get pathChanges => const Stream.empty();

  @override
  Stream<TransportInboundEnvelope> get inboundEnvelopes => const Stream.empty();
}

/// Seals by XOR; envelopes of the sizes in [inboxSizes] are first requests.
class _InboxSealer extends _XorSealer implements InboxCarrierSealer {
  final Set<int> inboxSizes = {};
  final Expando<Uint8List> _marked = Expando();

  @override
  Future<Uint8List> seal(
    TransportKind kind,
    String peerDeviceId,
    Uint8List envelope,
  ) async {
    final sealed = await super.seal(kind, peerDeviceId, envelope);
    if (inboxSizes.contains(envelope.length)) {
      _marked[sealed] = Uint8List.fromList(List.filled(32, 7));
    }
    return sealed;
  }

  @override
  Uint8List? inboxKeyFor(Uint8List sealed) => _marked[sealed];
}

class _InboxChannel implements InboxCarrierChannel {
  _InboxChannel(this.localAddress);

  final List<(String, Uint8List)> plain = [];
  final List<(String, Uint8List, String)> inbox = [];

  @override
  final String localAddress;

  @override
  String get routeLabel => 'fake mesh';

  @override
  Future<void> sendFrame(String address, Uint8List frame) async =>
      plain.add((address, frame));

  @override
  Future<void> sendInboxFrame(
    String address,
    Uint8List frame,
    Uint8List senderId,
    Uint8List inboxKey,
  ) async => inbox.add((address, frame, senderId.join(',')));
}

/// The envelope [frames] carry, put back together.
Uint8List carrierBinaryFrameAssembled(List<Uint8List> frames) {
  final builder = BytesBuilder(copy: false);
  for (final frame in frames) {
    builder.add(Uint8List.sublistView(frame, carrierBinaryFrameHeaderBytes));
  }
  return builder.takeBytes();
}
