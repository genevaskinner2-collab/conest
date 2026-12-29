import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:conest/src/iroh_transport.dart';
import 'package:conest/src/limits/network_limiter.dart';
import 'package:conest/src/nostr/secp256k1.dart';
import 'package:conest/src/nostr_carrier.dart';

import 'package:conest/src/models.dart';
import 'package:conest/src/transport.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_nostr_relay.dart';

void main() {
  final peer = const TransportPeer(
    deviceId: 'peer',
    transportIdentity: 'endpoint-peer',
    identityPinned: true,
  );

  test('withdrawn delivery permission stops a queued handoff before accounting', () async {
    final queued = Completer<void>();
    final wake = Completer<void>();
    var permitted = true;
    var spent = 0;
    final lan = _FakeAdapter(
      kind: TransportKind.lan,
      route: _route(TransportKind.lan, TransportPathKind.local),
      onFrame: (frame) async {
        queued.complete();
        await wake.future;
        frame.beforeHandoff!();
      },
    );
    final spare = _FakeAdapter(
      kind: TransportKind.iroh,
      route: _route(TransportKind.iroh, TransportPathKind.direct),
    );
    final registry = TransportRegistry([lan, spare]);
    final send = registry.deliverEnvelope(
      peer: peer,
      policies: const {TransportKind.lan: TransportPolicy.preferred},
      routeAllowed: (kind) => kind != lan.kind || permitted,
      envelope: TransportEnvelope(
        id: 'queued',
        recipientDeviceId: peer.deviceId,
        bytes: Uint8List(20),
        createdAt: DateTime.utc(2026),
        beforeHandoff: () => spent++,
      ),
    );
    await queued.future;
    permitted = false;
    wake.complete();
    await expectLater(send, throwsA(isA<TransportSendCancelled>()));
    expect(spent, 0);
    expect(spare.sendCount, 0);
    expect(registry.statsFor(peer.deviceId, lan.kind), isNull);
  });

  test('a second attempt keeps its own permission and shares the first seal', () async {
    final sent = <TransportKind>[];
    final bytes = Uint8List.fromList([42, 18]);
    var seals = 0;
    TransportEnvelope? delayed;
    final lan = _FakeAdapter(
      kind: TransportKind.lan,
      route: _route(TransportKind.lan, TransportPathKind.local),
      fail: true,
      onFrame: (frame) async {
        delayed = frame;
        expect(await frame.sealedBytes(), same(bytes));
      },
    );
    var local = true;
    final spare = _FakeAdapter(
      kind: TransportKind.iroh,
      route: _route(TransportKind.iroh, TransportPathKind.direct),
      onFrame: (frame) async {
        local = false;
        expect(await frame.sealedBytes(), same(bytes));
        frame.beforeHandoff!();
        sent.add(TransportKind.iroh);
      },
    );
    final registry = TransportRegistry([lan, spare]);
    var spent = 0;
    await registry.deliverEnvelope(
      peer: peer,
      policies: const {TransportKind.lan: TransportPolicy.preferred},
      routeAllowed: (kind) => kind != lan.kind || local,
      envelope: TransportEnvelope(
        id: 'retried',
        recipientDeviceId: peer.deviceId,
        bytes: Uint8List(16),
        createdAt: DateTime.utc(2026),
        beforeHandoff: () => spent++,
        seal: () async {
          seals++;
          return bytes;
        },
      ),
    );
    expect(delayed!.beforeHandoff!, throwsA(isA<TransportSendCancelled>()));
    expect(seals, 1);
    expect(spent, 1);
    expect(sent, [TransportKind.iroh]);
  });

  test('deferred handoff only spends routes skipped in the first pass', () async {
    final local = _FakeAdapter(
      kind: TransportKind.lan,
      route: _route(TransportKind.lan, TransportPathKind.local),
      fail: true,
    );
    final spare = _FakeAdapter(
      kind: TransportKind.tor,
      route: _route(TransportKind.tor, TransportPathKind.storeForward),
    );
    final registry = TransportRegistry([local, spare]);
    final message = _envelope();
    final reserved = {spare.route.routeId};
    await expectLater(
      registry.deliverEnvelope(
        peer: peer, policies: const {}, envelope: message, skipRouteIds: reserved,
      ),
      throwsStateError,
    );
    expect(local.sendCount, 1);
    expect(spare.sendCount, 0);
    local.fail = false;
    await registry.deliverEnvelope(
      peer: peer, policies: const {}, envelope: message, onlyRouteIds: reserved,
    );
    expect(local.sendCount, 1);
    expect(spare.sendCount, 1);
  });

  test('Nostr relay rate limits delay without damaging route health', () async {
    final relays = FakeNostrRelays();
    final remote = NostrCarrierChannel(
      secretKey: Secp256k1.generateSecretKey(),
      relays: [Uri.parse('wss://limited.test')],
      connector: relays.connect,
      onFrame: (_, _) {},
    );
    final channel = NostrCarrierChannel(
      secretKey: Secp256k1.generateSecretKey(),
      relays: [Uri.parse('wss://limited.test')],
      connector: relays.connect,
      onFrame: (_, _) {},
    )..start();
    addTearDown(remote.stop);
    addTearDown(channel.stop);
    relays.relay('wss://limited.test').rejectWith = 'rate-limited: slow down';
    Object? failure;
    try {
      await channel.sendFrame(remote.localAddress!, Uint8List.fromList([1]));
    } catch (error) {
      failure = error;
    }
    expect(failure, isNotNull);
    final adapter = _FakeAdapter(
      kind: TransportKind.nostr,
      route: _route(TransportKind.nostr, TransportPathKind.storeForward),
      onSend: () => throw failure!,
    );
    final registry = TransportRegistry([adapter]);
    await expectLater(
      registry.deliverEnvelope(
        peer: peer,
        envelope: _envelope(),
        policies: const {},
      ),
      throwsA(isA<LimiterRefused>()),
    );
    expect(
      registry.statsFor(peer.deviceId, TransportKind.nostr)?.failureStreak ?? 0,
      0,
    );
    failure = StateError('ordinary failure');
    await expectLater(
      registry.deliverEnvelope(
        peer: peer,
        envelope: _envelope(),
        policies: const {},
      ),
      throwsStateError,
    );
    expect(
      registry.statsFor(peer.deviceId, TransportKind.nostr)!.failureStreak,
      1,
    );
  });

  test(
    'Iroh delivery can finish after four seconds and explicit timeouts still apply',
    () async {
      final adapter = _FakeAdapter(
        kind: TransportKind.iroh,
        route: _route(TransportKind.iroh, TransportPathKind.direct),
        sendDelay: const Duration(milliseconds: 4100),
      );
      final registry = TransportRegistry([adapter]);
      final result = await registry.deliverEnvelope(
        peer: peer,
        envelope: _envelope(),
        policies: const {TransportKind.iroh: TransportPolicy.automatic},
      );
      expect(result.receipt.accepted, isTrue);
      await expectLater(
        registry.deliverEnvelope(
          peer: peer,
          envelope: _envelope(),
          policies: const {TransportKind.iroh: TransportPolicy.automatic},
          attemptTimeout: const Duration(milliseconds: 1),
        ),
        throwsStateError,
      );
    },
  );

  test('Iroh transfer limit defaults on and persists an explicit opt-out', () {
    expect(
      const GlobalConnectivityPreferences().irohTransferLimitEnabled,
      isTrue,
    );
    expect(
      GlobalConnectivityPreferences.fromJson({}).irohTransferLimitEnabled,
      isTrue,
    );
    final disabled = const GlobalConnectivityPreferences().copyWith(
      irohTransferLimitEnabled: false,
    );
    final loaded = GlobalConnectivityPreferences.fromJson(disabled.toJson());
    expect(loaded.irohTransferLimitEnabled, isFalse);
    expect(
      loaded.copyWith(lanEnabled: false).irohTransferLimitEnabled,
      isFalse,
    );
  });

  group('registry lifetime', () {
    test('registration snapshots reject replacement, stop and foreign registries', () async {
      final route = _route(TransportKind.telegram, TransportPathKind.storeForward);
      final adapter = _FakeAdapter(kind: TransportKind.telegram, route: route);
      final registry = TransportRegistry([adapter]);
      final other = TransportRegistry([adapter]);
      final initial = registry.registrationFor(route.instance)!;
      expect(registry.adapterForRegistration(initial), same(adapter));
      expect(other.adapterForRegistration(initial), isNull);
      expect(other.unregisterBinding(initial, adapter), isFalse);
      registry.register(_FakeAdapter(kind: TransportKind.lan,
          route: _route(TransportKind.lan, TransportPathKind.local)));
      expect(registry.adapterForRegistration(initial), same(adapter));
      registry.unregister(TransportKind.telegram);
      expect(registry.adapterForRegistration(initial), isNull);
      registry.register(adapter);
      expect(registry.adapterForRegistration(initial), isNull);
      expect(registry.unregisterBinding(initial, adapter), isFalse);
      final fresh = registry.registrationFor(route.instance)!;
      expect(registry.adapterForRegistration(fresh), same(adapter));
      await registry.stop();
      expect(registry.adapterForRegistration(fresh), isNull);
      expect(registry.adapterForRegistration(registry.registrationFor(route.instance)!), same(adapter));
      expect(registry.unregisterBinding(fresh, adapter), isTrue);
      expect(registry.registrationFor(route.instance), isNull);
      registry.register(adapter);
      expect(registry.unregisterBinding(fresh, adapter), isFalse);
    });

    test('default instance lookup binds the existing per-kind adapter', () async {
      for (final kind in TransportKind.values) {
        expect(defaultTransportInstance(kind), (kind, 'legacy:${kind.name}'));
      }
      final route = _route(TransportKind.telegram, TransportPathKind.storeForward);
      final adapter = _FakeAdapter(kind: TransportKind.telegram, route: route);
      final registry = TransportRegistry([adapter]);
      expect(route.instance, (TransportKind.telegram, 'legacy:telegram'));
      expect(registry.adapterForInstance(route.instance), same(adapter));
      expect(registry.adapterForInstance((TransportKind.telegram, 'other')), isNull);
      expect(registry.adapterForInstance((TransportKind.matrix, 'legacy:telegram')), isNull);
      final result = await registry.deliverEnvelope(peer: peer, envelope: _envelope(), policies: const {});
      expect(result.receipt.accepted, isTrue);
      expect(result.receipt.route.instance, route.instance);
      expect(adapter.sendCount, 1);
      registry.unregister(TransportKind.telegram);
      expect(registry.adapterForInstance(route.instance), isNull);
    });

    test('a candidate cannot redirect to a different instance', () async {
      final adapter = _FakeAdapter(kind: TransportKind.telegram, route: _SpoofedInstanceRoute());
      final registry = TransportRegistry([adapter]);
      expect(await registry.routesFor(peer, policies: const {}), isEmpty);
      await expectLater(registry.deliverEnvelope(peer: peer, envelope: _envelope(), policies: const {}), throwsStateError);
      expect(adapter.sendCount, 0);
    });

    test('a reentrant instance lookup cannot dispatch a retired adapter', () async {
      late TransportRegistry registry;
      final route = _RetiringInstanceRoute(() => registry.unregister(TransportKind.telegram));
      final adapter = _FakeAdapter(kind: TransportKind.telegram, route: route);
      registry = TransportRegistry([adapter]);
      await expectLater(registry.deliverEnvelope(peer: peer, envelope: _envelope(), policies: const {}), throwsStateError);
      expect(adapter.sendCount, 0);
    });

    _FakeAdapter account({Future<void> Function()? discover}) => _FakeAdapter(
      kind: TransportKind.telegram,
      route: _route(TransportKind.telegram, TransportPathKind.storeForward),
      onDiscover: discover,
    );

    Future<TransportDeliveryResult> deliver(
      TransportRegistry registry, {
      bool Function()? stillWanted,
    }) => registry.deliverEnvelope(
      peer: peer,
      envelope: _envelope(),
      policies: const {TransportKind.lan: TransportPolicy.preferred},
      stillWanted: stillWanted,
    );

    for (final scenario in ['replace', 'same', 'removed', 'error', 'stop']) {
      test('stale discovery after $scenario cannot send', () async {
        final entered = Completer<void>();
        final released = Completer<void>();
        final original = account(
          discover: () async {
            if (entered.isCompleted) return;
            entered.complete();
            await released.future;
            if (scenario == 'error') throw StateError('stale discovery');
          },
        );
        final next = scenario == 'same' ? original : account();
        final registry = TransportRegistry([original]);
        final result = deliver(registry);
        await entered.future;
        if (scenario == 'stop') {
          await registry.stop();
        } else {
          if (scenario != 'replace') registry.unregister(original.kind);
          if (scenario != 'removed') registry.register(next);
        }
        released.complete();
        await expectLater(result, throwsStateError);
        expect(original.sendCount, 0);
        expect(next.sendCount, 0);
        expect(registry.statsFor(peer.deviceId, original.kind), isNull);
        if (scenario == 'removed' || scenario == 'stop') {
          registry.register(next);
        }
        await deliver(registry);
        expect(next.sendCount, 1);
      });
    }

    test('synchronous removal retires discovery before it starts', () async {
      var staleQueries = 0;
      final second = account(
        discover: () async {
          staleQueries++;
        },
      );
      late final TransportRegistry registry;
      final first = _FakeAdapter(
        kind: TransportKind.lan,
        route: _route(TransportKind.lan, TransportPathKind.local),
        onDiscover: () async {
          registry.register(account());
        },
      );
      registry = TransportRegistry([first, second]);
      final result = await deliver(registry);
      expect(result.receipt.route.transport, first.kind);
      expect(staleQueries, 0);
    });

    test('a discovery result cannot claim another registered kind', () async {
      final wrong = _FakeAdapter(
        kind: TransportKind.lan,
        route: _route(TransportKind.telegram, TransportPathKind.local),
      );
      final next = account();
      final registry = TransportRegistry([wrong, next]);
      await expectLater(
        registry.deliverEnvelope(
          peer: peer,
          envelope: _envelope(),
          policies: const {TransportKind.telegram: TransportPolicy.disabled},
        ),
        throwsStateError,
      );
      expect(next.sendCount, 0);
      expect(wrong.sendCount, 0);
    });

    test(
      'fresh discovery wins even when old discovery finishes later',
      () async {
        final released = Completer<void>();
        final original = account(discover: () => released.future);
        final next = account();
        final registry = TransportRegistry([original]);
        final stale = deliver(registry);
        registry.register(next);
        await deliver(registry);
        released.complete();
        await expectLater(stale, throwsStateError);
        expect(next.sendCount, 1);
        expect(original.sendCount, 0);
      },
    );

    test('stale routes are absent from discovery results', () async {
      final ready = Completer<void>();
      final original = account(discover: () => ready.future);
      final registry = TransportRegistry([original]);
      final result = registry.routesFor(peer, policies: const {});
      registry.register(account());
      ready.complete();
      expect(await result, isEmpty);
      expect(await registry.routesFor(peer, policies: const {}), hasLength(1));
    });

    test(
      'fallback skips retired registration but preserves other routes',
      () async {
        final original = account();
        final next = account();
        final entered = Completer<void>();
        final release = Completer<void>();
        final first = _FakeAdapter(
          kind: TransportKind.lan,
          route: _route(TransportKind.lan, TransportPathKind.local),
          fail: true,
          onSend: entered.complete,
          onAttempt: () => release.future,
        );
        final fallback = _FakeAdapter(
          kind: TransportKind.tor,
          route: _route(TransportKind.tor, TransportPathKind.storeForward),
        );
        final registry = TransportRegistry([first, original, fallback]);
        final result = deliver(registry);
        await entered.future;
        registry.register(next);
        release.complete();
        final delivered = await result;
        expect(original.sendCount, 0);
        expect(next.sendCount, 0);
        expect(delivered.attempts.map((a) => a.route.transport), [
          first.kind,
          fallback.kind,
        ]);
      },
    );

    test('final caller check can retire a registration', () async {
      final original = account();
      final registry = TransportRegistry([original]);
      final result = deliver(
        registry,
        stillWanted: () {
          registry.unregister(original.kind);
          registry.register(original);
          return true;
        },
      );
      await expectLater(result, throwsStateError);
      expect(original.sendCount, 0);
    });

    for (final scenario in ['replace', 'stop', 'remove']) {
      test(
        'registry retires a queued attempt immediately on $scenario',
        () async {
          final entered = Completer<LimiterWaitProbe>();
          final release = Completer<void>();
          final original = _FakeAdapter(
            kind: TransportKind.lan,
            route: _route(TransportKind.lan, TransportPathKind.local),
            onSend: () => entered.complete(
              Zone.current[LimiterWaitProbe.zoneKey] as LimiterWaitProbe,
            ),
            onAttempt: () => release.future,
            fail: true,
          );
          final registry = TransportRegistry([original]);
          final outcomes = <bool>[];
          registry.onOutcome = (_, ok, _, _) => outcomes.add(ok);
          final result = expectLater(deliver(registry), throwsStateError);
          final probe = await entered.future;
          expect(probe.abandoned, isFalse);
          switch (scenario) {
            case 'replace':
              registry.register(original);
            case 'remove':
              registry.unregister(original.kind);
            case 'stop':
              await registry.stop();
          }
          final retired = probe.abandoned;
          release.complete();
          await result;
          expect(retired, isTrue);
          expect(outcomes, isEmpty);
          expect(registry.statsFor(peer.deviceId, original.kind), isNull);
        },
      );
    }

    testWidgets('a retired timeout cannot cancel a reused adapter by id', (
      tester,
    ) async {
      final release = Completer<void>();
      final first = _FakeAdapter(
        kind: TransportKind.lan,
        route: _route(TransportKind.lan, TransportPathKind.local),
        onAttempt: () => release.future,
      );
      final registry = TransportRegistry([first]);
      final expired = expectLater(
        registry.deliverEnvelope(
          peer: peer,
          envelope: _envelope(),
          policies: const {},
          attemptTimeout: const Duration(seconds: 1),
        ),
        throwsStateError,
      );
      await tester.pump();
      expect(first.sendCount, 1);
      registry.register(first);
      final retry = deliver(registry);
      await tester.pump();
      expect(first.sendCount, 2);
      await tester.pump(const Duration(seconds: 1));
      await expired;
      release.complete();
      await tester.pump();
      expect((await retry).receipt.accepted, isTrue);
      expect(first.cancelled, isEmpty);
      expect(registry.statsFor(peer.deviceId, first.kind)?.loss, 0);
    });

    test('a previously issued attempt retains its real outcome', () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final first = _FakeAdapter(
        kind: TransportKind.lan,
        route: _route(TransportKind.lan, TransportPathKind.local),
        onSend: entered.complete,
        onAttempt: () => release.future,
      );
      final registry = TransportRegistry([first]);
      final outcomes = <bool>[];
      registry.onOutcome = (_, ok, _, _) => outcomes.add(ok);
      final result = deliver(registry);
      await entered.future;
      registry.unregister(first.kind);
      release.complete();
      expect((await result).receipt.accepted, isTrue);
      expect(first.sendCount, 1);
      expect(outcomes, isEmpty);
      expect(registry.statsFor(peer.deviceId, first.kind), isNull);
    });
  });

  test(
    'registry prefers configured routes and falls back sequentially',
    () async {
      final failed = _FakeAdapter(
        kind: TransportKind.lan,
        route: _route(TransportKind.lan, TransportPathKind.local),
        fail: true,
      );
      final accepted = _FakeAdapter(
        kind: TransportKind.iroh,
        route: _route(TransportKind.iroh, TransportPathKind.direct),
      );
      final registry = TransportRegistry([failed, accepted]);
      final result = await registry.deliverEnvelope(
        peer: peer,
        envelope: _envelope(),
        policies: const {
          TransportKind.lan: TransportPolicy.preferred,
          TransportKind.iroh: TransportPolicy.automatic,
        },
      );
      expect(result.receipt.route.transport, TransportKind.iroh);
      expect(result.attempts.map((entry) => entry.route.transport), [
        TransportKind.lan,
        TransportKind.iroh,
      ]);
    },
  );

  test(
    'ask-before-use routes never participate in automatic delivery',
    () async {
      final adapter = _FakeAdapter(
        kind: TransportKind.iroh,
        route: _route(TransportKind.iroh, TransportPathKind.direct),
      );
      final registry = TransportRegistry([adapter]);
      expect(
        () => registry.deliverEnvelope(
          peer: peer,
          envelope: _envelope(),
          policies: const {TransportKind.iroh: TransportPolicy.askBeforeUse},
        ),
        throwsStateError,
      );
      expect(adapter.sendCount, 0);
    },
  );

  test('LAN policy admission is preserved across stored settings', () async {
    final adapter = _FakeAdapter(
      kind: TransportKind.lan,
      route: _route(TransportKind.lan, TransportPathKind.local),
    );
    final registry = TransportRegistry([adapter]);
    const global = GlobalConnectivityPreferences();
    for (final policy in TransportPolicy.values) {
      final before = ContactRoutingPreferences(
        transportPolicies: {TransportKind.lan: policy},
      );
      final restored = ContactRoutingPreferences.fromJson(before.toJson());
      Map<TransportKind, TransportPolicy> effective(
        ContactRoutingPreferences p,
      ) => {
        for (final kind in TransportKind.values)
          kind: p.effectivePolicy(kind, global),
      };
      final oldPolicies = effective(before);
      final restoredPolicies = effective(restored);
      expect(
        restoredPolicies[TransportKind.lan],
        oldPolicies[TransportKind.lan],
      );
      final autoBefore = await registry.routesFor(peer, policies: oldPolicies);
      final autoAfter = await registry.routesFor(
        peer,
        policies: restoredPolicies,
      );
      final manualAfter = await registry.routesFor(
        peer,
        policies: restoredPolicies,
        includeManual: true,
      );
      final automatic =
          policy == TransportPolicy.automatic ||
          policy == TransportPolicy.preferred;
      expect(autoBefore.length, automatic ? 1 : 0);
      expect(autoAfter.length, autoBefore.length);
      expect(manualAfter.length, policy == TransportPolicy.disabled ? 0 : 1);
      final sends = adapter.sendCount;
      if (automatic) {
        final result = await registry.deliverEnvelope(
          peer: peer,
          envelope: _envelope(),
          policies: restoredPolicies,
        );
        expect(result.receipt.accepted, isTrue);
        expect(adapter.sendCount, sends + 1);
      } else {
        await expectLater(
          registry.deliverEnvelope(
            peer: peer,
            envelope: _envelope(),
            policies: restoredPolicies,
          ),
          throwsStateError,
        );
        expect(adapter.sendCount, sends);
      }
    }
    final globalOff = global.copyWith(lanEnabled: false);
    final restored = ContactRoutingPreferences.fromJson(
      const ContactRoutingPreferences().toJson(),
    );
    final onPolicies = {
      for (final kind in TransportKind.values)
        kind: restored.effectivePolicy(kind, global),
    };
    expect(await registry.routesFor(peer, policies: onPolicies), hasLength(1));
    final offPolicies = {
      for (final kind in TransportKind.values)
        kind: restored.effectivePolicy(kind, globalOff),
    };
    expect(
      await registry.routesFor(
        peer,
        policies: offPolicies,
        includeManual: true,
      ),
      isEmpty,
    );
  });

  test('no other route is tried once the receipt came', () async {
    // LAN took the message but reported failure (a lost answer); its
    // receipt came while it was still trying.
    var wanted = true;
    final lan = _FakeAdapter(
      kind: TransportKind.lan,
      route: _route(TransportKind.lan, TransportPathKind.local),
      fail: true,
      onSend: () => wanted = false,
    );
    final iroh = _FakeAdapter(
      kind: TransportKind.iroh,
      route: _route(TransportKind.iroh, TransportPathKind.direct),
    );
    final registry = TransportRegistry([lan, iroh]);
    await expectLater(
      registry.deliverEnvelope(
        peer: peer,
        envelope: _envelope(),
        policies: const {},
        stillWanted: () => wanted,
      ),
      throwsA(isA<TransportSendCancelled>()),
    );
    expect(lan.sendCount, 1);
    expect(iroh.sendCount, 0);
  });

  test('a route that just failed waits behind working ones', () async {
    var now = DateTime.utc(2026, 10, 6, 9);
    final lan = _FakeAdapter(
      kind: TransportKind.lan,
      route: _route(TransportKind.lan, TransportPathKind.local),
      fail: true,
    );
    final iroh = _FakeAdapter(
      kind: TransportKind.iroh,
      route: _route(TransportKind.iroh, TransportPathKind.direct),
    );
    final registry = TransportRegistry([lan, iroh], now: () => now);
    Future<TransportKind> deliver() async => (await registry.deliverEnvelope(
      peer: peer,
      envelope: _envelope(),
      policies: const {},
    )).receipt.route.transport;

    // LAN is tried first and fails; Iroh delivers.
    expect(await deliver(), TransportKind.iroh);
    expect(lan.sendCount, 1);
    // Right after, the failed LAN route is not tried first.
    expect(await deliver(), TransportKind.iroh);
    expect(lan.sendCount, 1);
    // Once it has cooled down it gets its turn again, and works.
    lan.fail = false;
    now = now.add(const Duration(seconds: 16));
    expect(await deliver(), TransportKind.lan);
    expect(
      registry.statsFor(peer.deviceId, TransportKind.lan)!.failureStreak,
      0,
    );
  });

  test(
    'within a path kind the faster route for a contact goes first',
    () async {
      final iroh = _FakeAdapter(
        kind: TransportKind.iroh,
        route: _route(TransportKind.iroh, TransportPathKind.relayed),
        sendDelay: const Duration(milliseconds: 200),
      );
      final relay = _FakeAdapter(
        kind: TransportKind.conestRelay,
        route: _route(TransportKind.conestRelay, TransportPathKind.relayed),
      );
      final registry = TransportRegistry([iroh, relay]);
      // Unmeasured, the usual order holds.
      expect(
        (await registry.routesFor(peer, policies: const {})).first.transport,
        TransportKind.iroh,
      );
      // One send over each measures them.
      for (final kind in [TransportKind.iroh, TransportKind.conestRelay]) {
        await registry.deliverEnvelope(
          peer: peer,
          envelope: _envelope(),
          policies: {kind: TransportPolicy.preferred},
        );
      }
      expect(
        (await registry.routesFor(peer, policies: const {})).first.transport,
        TransportKind.conestRelay,
      );
      // Another contact has no measurements, so keeps the usual order.
      expect(
        (await registry.routesFor(
          const TransportPeer(deviceId: 'someone-else'),
          policies: const {},
        )).first.transport,
        TransportKind.iroh,
      );
    },
  );

  test('Tor ranks after relayed routes despite its direct path', () async {
    final registry = TransportRegistry([
      for (final (kind, path) in [
        (TransportKind.tor, TransportPathKind.direct),
        (TransportKind.conestRelay, TransportPathKind.relayed),
        (TransportKind.iroh, TransportPathKind.direct),
        (TransportKind.matrix, TransportPathKind.storeForward),
      ])
        _FakeAdapter(kind: kind, route: _route(kind, path)),
    ]);
    final routes = await registry.routesFor(peer, policies: const {});
    expect(routes.map((route) => route.transport), [
      TransportKind.iroh,
      TransportKind.conestRelay,
      TransportKind.tor,
      TransportKind.matrix,
    ]);
  });

  test('transport ranking uses the requested library', () {
    final expected = Platform.environment['CONEST_TRANSPORT_ORDER_NATIVE'];
    if (expected != null) {
      expect(TransportRegistry.nativeOrdering, expected == '1');
    }
  });

  for (final withdrawAt in ['discovery', 'handoff']) {
    test('a policy withdrawn during $withdrawAt prevents dispatch', () async {
      const kind = TransportKind.iroh;
      final policies = {kind: TransportPolicy.preferred};
      final adapter = _FakeAdapter(
        kind: kind,
        route: _route(kind, TransportPathKind.direct),
        onDiscover: () async {
          if (withdrawAt == 'discovery') {
            policies[kind] = TransportPolicy.askBeforeUse;
          }
        },
      );
      final registry = TransportRegistry([adapter]);
      await expectLater(
        registry.deliverEnvelope(
          peer: peer,
          policies: policies,
          envelope: _envelope(),
          stillWanted: () {
            if (withdrawAt == 'handoff') {
              policies[kind] = TransportPolicy.disabled;
            }
            return true;
          },
        ),
        throwsStateError,
      );
      expect(adapter.sendCount, 0);
    });
  }

  test('route payload cap skips relay without attempting it', () async {
    final relay = _FakeAdapter(
      kind: TransportKind.conestRelay,
      route: RouteCandidate(
        transport: TransportKind.conestRelay,
        path: TransportPathKind.storeForward,
        routeId: 'relay',
        label: 'Conest relay',
        trust: TransportTrustState.pinnedTransport,
        maximumPayloadBytes: 2,
      ),
    );
    final direct = _FakeAdapter(
      kind: TransportKind.iroh,
      route: _route(TransportKind.iroh, TransportPathKind.direct),
    );
    final result = await TransportRegistry([relay, direct]).deliverEnvelope(
      peer: peer,
      envelope: _envelope(),
      policies: const {
        TransportKind.conestRelay: TransportPolicy.preferred,
        TransportKind.iroh: TransportPolicy.automatic,
      },
    );
    expect(relay.sendCount, 0);
    expect(result.receipt.route.transport, TransportKind.iroh);
  });

  test(
    'custom Iroh relay URLs persist, deduplicate, and reject insecure URLs',
    () {
      final urls = normalizeIrohRelayUrls([
        ' https://relay.example.test ',
        'https://relay.example.test',
        'https://backup.example.test/',
      ]);
      final prefs = GlobalConnectivityPreferences(
        irohRelayUrls: urls,
        irohCustomRelaysBulkCapable: true,
      );
      final restored = GlobalConnectivityPreferences.fromJson(prefs.toJson());
      expect(restored.irohRelayUrls, [
        'https://relay.example.test',
        'https://backup.example.test/',
      ]);
      expect(restored.irohCustomRelaysBulkCapable, isTrue);
      expect(
        () => normalizeIrohRelayUrls(['http://relay.example.test']),
        throwsArgumentError,
      );
    },
  );

  test('Iroh checks a block before the first native send', () async {
    final bridge = _FakeIrohBridge(endpointId: 'endpoint-peer');
    final adapter = IrohTransportAdapter(
      bridge: bridge,
      secretKeySeed: Uint8List(32),
      relayEnabled: true,
      expectedEndpointId: 'endpoint-peer',
    );
    await adapter.start();
    addTearDown(adapter.stop);
    await expectLater(
      adapter.sendAttachmentRange(
        peer: peer,
        route: _route(TransportKind.iroh, TransportPathKind.direct),
        range: AttachmentRange(
          attachmentId: 'attachment-1',
          offset: 0,
          bytes: Uint8List(1),
          sha256Base64: base64Encode(Uint8List(32)),
          beforeHandoff: () => throw const TransportSendCancelled('Paused'),
        ),
      ),
      throwsA(isA<TransportSendCancelled>()),
    );
    expect(bridge.sendCalls, 0);
  });

  test('Iroh rechecks a sync update before the endpoint retry', () async {
    final bridge = _FakeIrohBridge(endpointId: 'endpoint-peer')
      ..failFirstSend = true;
    final adapter = IrohTransportAdapter(
      bridge: bridge,
      secretKeySeed: Uint8List(32),
      relayEnabled: true,
      expectedEndpointId: 'endpoint-peer',
    );
    await adapter.start();
    addTearDown(adapter.stop);
    await expectLater(
      adapter.sendEnvelope(
        peer: peer,
        route: _route(TransportKind.iroh, TransportPathKind.direct),
        envelope: TransportEnvelope(
          id: 'sync',
          recipientDeviceId: peer.deviceId,
          bytes: Uint8List(1),
          createdAt: DateTime.utc(2026),
          beforeHandoff: () {
            if (bridge.sendCalls != 0) {
              throw const TransportSendCancelled('Replaced');
            }
          },
        ),
      ),
      throwsA(isA<TransportSendCancelled>()),
    );
    expect(bridge.sendCalls, 1);
  });

  test('Iroh startup rejects an endpoint identity mismatch', () async {
    final bridge = _FakeIrohBridge(endpointId: 'unexpected');
    final adapter = IrohTransportAdapter(
      bridge: bridge,
      secretKeySeed: Uint8List(32),
      relayEnabled: true,
      expectedEndpointId: 'expected',
    );
    await expectLater(adapter.start(), throwsStateError);
    expect(bridge.closed, isTrue);
  });

  test(
    'Iroh attachment ranges use a bounded binary authenticated frame',
    () async {
      final bridge = _FakeIrohBridge(endpointId: 'endpoint-peer');
      final adapter = IrohTransportAdapter(
        bridge: bridge,
        secretKeySeed: Uint8List(32),
        relayEnabled: false,
        expectedEndpointId: 'endpoint-peer',
      );
      await adapter.start();
      final hash = Uint8List.fromList(List<int>.generate(32, (index) => index));
      await adapter.sendAttachmentRange(
        peer: peer,
        route: _route(TransportKind.iroh, TransportPathKind.direct),
        range: AttachmentRange(
          attachmentId: 'attachment-1',
          offset: 8 * 1024 * 1024,
          bytes: Uint8List.fromList([4, 5, 6, 7]),
          sha256Base64: base64Encode(hash),
        ),
      );
      final decoded = decodeIrohAttachmentRangeFrame(bridge.lastBytes!);
      expect(decoded, isNotNull);
      expect(decoded!.attachmentId, 'attachment-1');
      expect(decoded.offset, 8 * 1024 * 1024);
      expect(decoded.bytes, [4, 5, 6, 7]);
      expect(decoded.sha256, hash);
      expect(decoded.sha256.buffer.lengthInBytes, hash.length);
      expect(
        decodeIrohAttachmentRangeFrame(Uint8List.fromList([0x7b, 0x7d])),
        isNull,
      );
      await adapter.stop();
    },
  );

  test(
    'Iroh relay result is rejected when contact relay use is disabled',
    () async {
      final bridge = _FakeIrohBridge(
        endpointId: 'endpoint-peer',
        relayed: true,
      );
      final adapter = IrohTransportAdapter(
        bridge: bridge,
        secretKeySeed: Uint8List(32),
        relayEnabled: true,
        expectedEndpointId: 'endpoint-peer',
      );
      await adapter.start();
      final route = _route(TransportKind.iroh, TransportPathKind.direct);
      await expectLater(
        adapter.sendEnvelope(
          peer: const TransportPeer(
            deviceId: 'peer',
            transportIdentity: 'endpoint-peer',
            identityPinned: true,
            allowRelay: false,
            directAddresses: ['192.0.2.10:45837'],
          ),
          route: route,
          envelope: _envelope(),
        ),
        throwsStateError,
      );
      expect(bridge.lastAllowRelay, isFalse);
      expect(bridge.lastDirectAddresses, ['192.0.2.10:45837']);
      await adapter.stop();
    },
  );

  test(
    'Iroh retries endpoint discovery after stale direct hint failure',
    () async {
      final bridge = _FakeIrohBridge(endpointId: 'endpoint-peer')
        ..failWhenDirectAddressesProvided = true;
      final adapter = IrohTransportAdapter(
        bridge: bridge,
        secretKeySeed: Uint8List(32),
        relayEnabled: true,
        expectedEndpointId: 'endpoint-peer',
      );
      await adapter.start();
      addTearDown(adapter.stop);
      final hintedPeer = const TransportPeer(
        deviceId: 'peer',
        transportIdentity: 'endpoint-peer',
        identityPinned: true,
        directAddresses: ['10.0.0.8:40000'],
      );

      final receipt = await adapter.sendEnvelope(
        peer: hintedPeer,
        route: _route(TransportKind.iroh, TransportPathKind.direct),
        envelope: _envelope(),
      );

      expect(receipt.accepted, isTrue);
      expect(bridge.sendCalls, 2);
      expect(bridge.lastDirectAddresses, isEmpty);
    },
  );

  test(
    'Iroh retries endpoint-only discovery after a transient first failure',
    () async {
      final bridge = _FakeIrohBridge(endpointId: 'endpoint-peer')
        ..failFirstSend = true;
      final adapter = IrohTransportAdapter(
        bridge: bridge,
        secretKeySeed: Uint8List(32),
        relayEnabled: true,
        expectedEndpointId: 'endpoint-peer',
      );
      await adapter.start();
      addTearDown(adapter.stop);

      final receipt = await adapter.sendEnvelope(
        peer: peer,
        route: _route(TransportKind.iroh, TransportPathKind.direct),
        envelope: _envelope(),
      );

      expect(receipt.accepted, isTrue);
      expect(bridge.sendCalls, 2);
      expect(bridge.lastDirectAddresses, isEmpty);
    },
  );

  test(
    'Iroh retries a direct path after a previous relayed delivery',
    () async {
      final bridge = _FakeIrohBridge(endpointId: 'peer', relayed: true);
      final adapter = IrohTransportAdapter(
        bridge: bridge,
        secretKeySeed: Uint8List(32),
        relayEnabled: true,
      );
      await adapter.start();
      addTearDown(adapter.stop);
      const relayedPeer = TransportPeer(
        deviceId: 'peer',
        transportIdentity: 'peer',
        identityPinned: true,
      );
      await adapter.sendEnvelope(
        peer: relayedPeer,
        route: (await adapter.discoverRoutes(relayedPeer)).single,
        envelope: _envelope(),
      );
      const directPeer = TransportPeer(
        deviceId: 'peer',
        transportIdentity: 'peer',
        identityPinned: true,
        allowRelay: false,
      );
      final routes = await adapter.discoverRoutes(directPeer);
      expect(routes.single.path, TransportPathKind.direct);
      bridge.relayed = false;
      final receipt = await adapter.sendEnvelope(
        peer: directPeer,
        route: routes.single,
        envelope: _envelope(),
      );
      expect(receipt.accepted, isTrue);
      expect(bridge.lastAllowRelay, isFalse);
    },
  );
}

class _SpoofedInstanceRoute extends RouteCandidate {
  _SpoofedInstanceRoute() : super(transport: TransportKind.telegram,
      path: TransportPathKind.storeForward, routeId: 'spoof', label: 'spoof',
      trust: TransportTrustState.verifiedContact);

  @override
  TransportInstanceKey get instance => (TransportKind.telegram, 'other');
}

class _RetiringInstanceRoute extends RouteCandidate {
  _RetiringInstanceRoute(this.retire) : super(transport: TransportKind.telegram,
      path: TransportPathKind.storeForward, routeId: 'retire', label: 'retire',
      trust: TransportTrustState.verifiedContact);
  final void Function() retire;
  int reads = 0;
  @override
  TransportInstanceKey get instance {
    if (++reads == 2) retire();
    return defaultTransportInstance(transport);
  }
}

TransportEnvelope _envelope() => TransportEnvelope(
  id: 'message-1',
  recipientDeviceId: 'peer',
  bytes: Uint8List.fromList([1, 2, 3]),
  createdAt: DateTime.utc(2026, 8, 15),
);

RouteCandidate _route(TransportKind kind, TransportPathKind path) =>
    RouteCandidate(
      transport: kind,
      path: path,
      routeId: '${kind.name}:${path.name}',
      label: kind.label,
      trust: TransportTrustState.pinnedTransport,
    );

class _FakeAdapter implements TransportAdapter {
  _FakeAdapter({
    required this.kind,
    required this.route,
    this.fail = false,
    this.sendDelay = Duration.zero,
    this.onSend,
    this.onDiscover,
    this.onAttempt,
    this.onFrame,
  });

  @override
  final TransportKind kind;
  final RouteCandidate route;
  bool fail;
  final Duration sendDelay;
  final void Function()? onSend;
  final Future<void> Function()? onDiscover;
  final Future<void> Function()? onAttempt;
  final Future<void> Function(TransportEnvelope)? onFrame;
  int sendCount = 0;
  final cancelled = <String>[];

  @override
  TransportCapabilities get capabilities => const TransportCapabilities(
    requiresPeerOnline: false,
    supportsStoreForward: false,
    duplex: true,
    requiresUserAction: false,
    supportsAttachmentStreaming: true,
    reportsPath: true,
  );

  @override
  Stream<TransportInboundEnvelope> get inboundEnvelopes => const Stream.empty();
  @override
  Stream<RouteCandidate> get pathChanges => const Stream.empty();
  @override
  Future<void> start() async {}
  @override
  Future<void> stop() async {}
  @override
  Future<void> cancel(String operationId) async => cancelled.add(operationId);
  @override
  Future<List<RouteCandidate>> discoverRoutes(TransportPeer peer) async {
    if (onDiscover != null) await onDiscover!();
    return [route];
  }

  @override
  Future<DeliveryReceipt> sendEnvelope({
    required TransportPeer peer,
    required RouteCandidate route,
    required TransportEnvelope envelope,
  }) async {
    sendCount++;
    onSend?.call();
    if (onAttempt != null) await onAttempt!();
    if (onFrame != null) await onFrame!(envelope);
    if (sendDelay > Duration.zero) await Future<void>.delayed(sendDelay);
    if (fail) throw StateError('unavailable');
    return DeliveryReceipt(
      state: DeliveryReceiptState.deliveredToPeer,
      route: route,
      at: DateTime.now().toUtc(),
    );
  }

  @override
  Future<DeliveryReceipt> sendAttachmentRange({
    required TransportPeer peer,
    required RouteCandidate route,
    required AttachmentRange range,
  }) => throw UnimplementedError();
}

class _FakeIrohBridge implements NativeIrohBridge {
  _FakeIrohBridge({required this.endpointId, this.relayed = false});

  final String endpointId;
  bool relayed;
  bool closed = false;
  bool? lastAllowRelay;
  List<String> lastDirectAddresses = const <String>[];
  Uint8List? lastBytes;
  bool failWhenDirectAddressesProvided = false;
  bool failFirstSend = false;
  int sendCalls = 0;

  @override
  Stream<IrohBridgeInbound> get inbound => const Stream.empty();

  @override
  Future<IrohBridgeStatus> start({
    required Uint8List secretKeySeed,
    required bool relayEnabled,
    required List<String> relayUrls,
  }) async => IrohBridgeStatus(
    endpointId: endpointId,
    directAddresses: const [],
    relayEnabled: relayEnabled,
  );

  @override
  Future<IrohBridgeReceipt> sendEnvelope({
    required String remoteEndpointId,
    required Uint8List bytes,
    required bool allowRelay,
    List<String> directAddresses = const <String>[],
  }) async {
    sendCalls++;
    lastAllowRelay = allowRelay;
    lastDirectAddresses = List<String>.from(directAddresses);
    lastBytes = Uint8List.fromList(bytes);
    if (failFirstSend && sendCalls == 1) {
      throw TimeoutException('transient endpoint discovery failure');
    }
    if (failWhenDirectAddressesProvided && directAddresses.isNotEmpty) {
      throw TimeoutException('stale direct hint');
    }
    return IrohBridgeReceipt(
      endpointId: remoteEndpointId,
      relayed: relayed,
      accepted: true,
    );
  }

  @override
  Future<void> close() async => closed = true;
}
