import 'dart:async';
import 'dart:typed_data';

import 'package:conest/src/limits/network_limiter.dart';
import 'package:conest/src/models.dart'
    show ContactRoutingPreferences, PrivateHolderMode, PrivateHolderSettings;
import 'package:conest/src/transport.dart';
import 'package:conest/src/transport_models.dart';
import 'package:flutter_test/flutter_test.dart';

const _kind = TransportKind.xmpp;
const _delay = Duration(seconds: 9);
final _now = DateTime.utc(2026, 12, 27);
const _budget = LimiterBudget(name: 'local', gap: Duration(seconds: 1));

class _Account implements TransportAdapter, RateLimited {
  _Account(this.id, {this.kind = _kind}) {
    limiter = NetworkLimiter(_budget, now: () => now);
    addTearDown(limiter!.close);
  }

  final String id;
  @override
  final TransportKind kind;
  @override
  NetworkLimiter? limiter;
  Object session = Object();
  DateTime now = _now;
  bool eligible = true;
  int starts = 0;
  int stops = 0;
  int discoveries = 0;
  TransportInstanceKey get key => (kind, id);

  LocalHolderAccount candidate({DateTime? cooldown, bool Function()? check}) =>
      LocalHolderAccount(
        id: id,
        adapter: this,
        session: session,
        authorized: check ?? () => eligible,
        cooldownUntil: cooldown,
      );

  @override
  Future<void> start() async => starts++;
  @override
  Future<void> stop() async => stops++;
  @override
  Future<List<RouteCandidate>> discoverRoutes(TransportPeer peer) async {
    discoveries++;
    return [];
  }

  @override
  TransportCapabilities get capabilities => const TransportCapabilities(
    requiresPeerOnline: false,
    supportsStoreForward: true,
    duplex: true,
    requiresUserAction: false,
    supportsAttachmentStreaming: false,
    reportsPath: true,
  );
  @override
  Stream<RouteCandidate> get pathChanges => const Stream.empty();
  @override
  Stream<TransportInboundEnvelope> get inboundEnvelopes => const Stream.empty();
  @override
  Future<void> cancel(String operationId) async {}
  @override
  Future<DeliveryReceipt> sendEnvelope({
    required TransportPeer peer,
    required RouteCandidate route,
    required TransportEnvelope envelope,
  }) => throw StateError('Unexpected public send');
  @override
  Future<DeliveryReceipt> sendAttachmentRange({
    required TransportPeer peer,
    required RouteCandidate route,
    required AttachmentRange range,
  }) => throw StateError('Unexpected public attachment');
}

class _RestartingAccount extends _Account implements HolderTransport {
  _RestartingAccount() : super('restart');
  @override
  HolderConnection? holderConnection = (generation: Object(), owner: Object());
}

class _SessionMarker {
  @override
  bool operator ==(Object other) => other is _SessionMarker;

  @override
  int get hashCode => 1;
}

class _Slow implements ServerSlowDown {
  @override
  Duration get slowDownFor => _delay;
}

/// Like production carrier adapters, the channel takes a turn for each
/// frame and checks the registry's wait probe before issuing the frame.
class _PacedAccount extends _Account {
  _PacedAccount() : super('legacy:xmpp');
  int frames = 0;

  @override
  Future<List<RouteCandidate>> discoverRoutes(TransportPeer peer) async {
    discoveries++;
    return [
      RouteCandidate(
        transport: kind,
        path: TransportPathKind.storeForward,
        routeId: id,
        label: id,
        trust: TransportTrustState.pinnedTransport,
      ),
    ];
  }

  @override
  Future<DeliveryReceipt> sendEnvelope({
    required TransportPeer peer,
    required RouteCandidate route,
    required TransportEnvelope envelope,
  }) async {
    final attempt = TransportAttempt.watch(kind)!;
    await limiter!.acquire();
    if (attempt.abandoned) throw TransportRegistrationRetired(kind);
    frames++;
    return DeliveryReceipt(
      state: DeliveryReceiptState.storedForPeer,
      route: route,
      at: now,
    );
  }
}

void main() {
  late _Account primary;
  late _Account b;
  late _Account c;
  late _Account d;
  late TransportRegistry registry;

  setUp(() {
    primary = _Account('legacy:xmpp');
    b = _Account('second');
    c = _Account('third');
    d = _Account('fourth');
    registry = TransportRegistry([primary], now: () => primary.now);
  });

  List<TransportRegistration> select(
    List<_Account> accounts, {
    int slots = 3,
  }) => registry.reconcileLocalHolders(_kind, [
    for (final a in accounts) a.candidate(),
  ], powerSlots: slots);

  HolderTurn turn(_Account account) =>
      registry.holderTurn(account.key, authorized: () => account.eligible)!;

  group('M45 local holders', () {
    for (final owner in [false, true]) {
      test(
        'equal session values cannot inherit a holder turn, owner=$owner',
        () {
          final initial = (
            generation: _SessionMarker(),
            owner: _SessionMarker(),
          );
          final account = _RestartingAccount()..holderConnection = initial;
          final registration = select([account]).single;
          final issued = turn(account);
          account.holderConnection = (
            generation: initial.generation,
            owner: initial.owner,
          );
          expect(issued.current, isTrue);
          account.holderConnection = (
            generation: owner ? initial.generation : _SessionMarker(),
            owner: owner ? _SessionMarker() : initial.owner,
          );
          expect(account.holderConnection, initial);
          expect(issued.current, isFalse);
          expect(
            registry.holderTurn(account.key, authorized: () => true),
            isNull,
          );
          expect(select([account]).single, isNot(same(registration)));
          expect(turn(account).current, isTrue);
        },
      );
    }

    for (final change in [
      'same',
      'owner',
      'generation',
      'registration',
      'profile',
      'budget',
    ]) {
      test(
        'a planned primary carrier must match its live attempt: $change',
        () {
          final initial = (
            generation: _SessionMarker(),
            owner: _SessionMarker(),
          );
          final account = _RestartingAccount()..holderConnection = initial;
          final key = defaultTransportInstance(_kind);
          registry.register(account);
          HolderTurn fresh() =>
              registry.holderTurn(key, authorized: () => true)!;
          final turn = fresh();
          final plan = HolderObservation(turn);
          turn.cancel();
          switch (change) {
            case 'same':
              account.holderConnection = (
                generation: initial.generation,
                owner: initial.owner,
              );
            case 'owner':
              account.holderConnection = (
                generation: initial.generation,
                owner: _SessionMarker(),
              );
            case 'generation':
              account.holderConnection = (
                generation: _SessionMarker(),
                owner: initial.owner,
              );
            case 'registration':
              registry.register(account);
            case 'profile':
              registry.clearLocalHolders();
            case 'budget':
              account.limiter = b.limiter;
          }
          final operation = fresh();
          expect(operation.current, isTrue);
          expect(account.holderConnection, initial);
          expect(plan.matches(operation), change == 'same');
          expect(operation.current, isTrue);
          expect(account.limiter!.burstIsFull, isTrue);
          operation.cancel();
        },
      );
    }

    test('a restarted owner needs a fresh grant even at the same address', () {
      final account = _RestartingAccount();
      final registration = select([account]).single;
      final old = turn(account);
      final connection = account.holderConnection!;
      expect(old.current, isTrue);
      account.holderConnection = null;
      expect(old.current, isFalse);
      expect(registry.holderTurn(account.key, authorized: () => true), isNull);
      account.holderConnection = (
        generation: Object(),
        owner: connection.owner,
      );
      expect(old.current, isFalse);
      expect(registry.holderTurn(account.key, authorized: () => true), isNull);
      final restarted = select([account]).single;
      expect(restarted, isNot(same(registration)));
      final fresh = turn(account);
      expect(fresh.current, isTrue);
      account.holderConnection = (
        generation: account.holderConnection!.generation,
        owner: Object(),
      );
      expect(fresh.current, isFalse);
      expect(select([account]).single, isNot(same(restarted)));
      expect(turn(account).current, isTrue);
      expect(old.current, isFalse);
    });

    test('a fresh selector cannot revive the authority of an older turn', () {
      var original = true;
      final selected = registry.reconcileLocalHolders(_kind, [
        b.candidate(check: () => original),
      ], powerSlots: 2).single;
      final issued = turn(b);
      original = false;
      expect(select([b]).single, same(selected));
      expect(issued.current, isFalse);
      expect(turn(b).current, isTrue);
    });

    test('only an absent field means the legacy forwarding policy', () {
      final legacy = ContactRoutingPreferences.fromJson({});
      expect(legacy.privateHolder.isLegacy, isTrue);
      expect(legacy.toJson(), isNot(contains('privateHolder')));
      final link = 'a' * 64;
      final owner = 'b' * 64;
      final reviewed = legacy.privateHolder.reviewed(
        link: link,
        kind: _kind,
        mode: PrivateHolderMode.relay,
        owner: owner,
      );
      final saved = legacy.copyWith(privateHolder: reviewed).toJson();
      final restored = ContactRoutingPreferences.fromJson(saved).privateHolder;
      expect(restored.mode(_kind, owner), PrivateHolderMode.relay);
      expect(
        restored.mode(_kind, owner, currentLink: false),
        PrivateHolderMode.off,
      );
      expect(
        restored.mode(_kind, null, legacyRoute: true),
        PrivateHolderMode.off,
      );
      expect(restored.mode(_kind, 'c' * 64), PrivateHolderMode.off);
      expect(restored.mode(TransportKind.nostr, owner), PrivateHolderMode.off);
      for (final damaged in [
        null,
        'unexpected',
        {},
        {'v': 2},
        {...reviewed.toJson(), 'link': 'stale'},
        {...reviewed.toJson(), 'v': 1.0},
        {...reviewed.toJson(), 'keep': 1},
        for (final route in [
          {},
          {
            'xmpp': ['replace', owner],
          },
          {
            'xmpp': ['relay', null],
          },
          {
            'xmpp': ['off', owner],
          },
          {
            'unknown': ['merge', owner],
          },
          {
            for (var index = 0; index < 64; index++)
              'slot$index': ['relay', owner],
          },
        ])
          {...reviewed.toJson(), 'routes': route},
      ]) {
        final restored = ContactRoutingPreferences.fromJson({
          'privateHolder': damaged,
        });
        expect(restored.privateHolder.denied, isTrue);
        expect(
          ContactRoutingPreferences.fromJson(
            restored.toJson(),
          ).privateHolder.denied,
          isTrue,
        );
      }
    });

    test('M45 carrier withdrawal retains only independently bound routes', () {
      final link = 'a' * 64;
      final digest = 'b' * 64;
      final reviewed = const PrivateHolderSettings.off().reviewed(
        link: link,
        kind: TransportKind.matrix,
        mode: PrivateHolderMode.merge,
        owner: digest,
      );
      final keep = reviewed.retainOtherRoutes(link, TransportKind.xmpp);
      expect(keep('matrix:$digest'), isTrue);
      for (final proof in [
        null,
        digest,
        'matrix:',
        'matrix:${'z' * 64}',
        'matrix:${digest}a',
        'xmpp:$digest',
        'deltaChat:$digest',
        'nostr:$digest',
      ]) {
        expect(keep(proof), isFalse);
      }
      final replaced = reviewed.retainOtherRoutes('c' * 64, TransportKind.xmpp);
      expect(replaced('matrix:$digest'), isFalse);
      final previous = const PrivateHolderSettings.legacy().reviewed(
        link: link,
        kind: TransportKind.deltaChat,
        mode: PrivateHolderMode.off,
        owner: null,
      );
      final inherited = previous.retainOtherRoutes(link, TransportKind.xmpp);
      expect(inherited(digest), isTrue);
      expect(inherited('matrix:$digest'), isTrue);
      expect(inherited('xmpp:$digest'), isFalse);
      expect(inherited('deltaChat:$digest'), isFalse);
    });

    test('reviewing one account never restores other withdrawn routes', () {
      final link = 'a' * 64;
      final owner = 'b' * 64;
      final one = const PrivateHolderSettings.off().reviewed(
        link: link,
        kind: _kind,
        mode: PrivateHolderMode.merge,
        owner: owner,
      );
      expect(one.permitsUnscoped, isFalse);
      expect(one.mode(TransportKind.matrix, owner), PrivateHolderMode.off);
      final newPeer = one.reviewed(
        link: 'c' * 64,
        kind: TransportKind.matrix,
        mode: PrivateHolderMode.relay,
        owner: owner,
      );
      expect(newPeer.mode(_kind, owner), PrivateHolderMode.off);
      expect(
        newPeer.mode(TransportKind.matrix, owner),
        PrivateHolderMode.relay,
      );
      expect(
        () => one.reviewed(
          link: link,
          kind: TransportKind.matrix,
          mode: PrivateHolderMode.replace,
          owner: owner,
        ),
        throwsFormatException,
      );
    });
    test('a carrier grant can authorize one submitted request only', () async {
      final account = _PacedAccount();
      registry.register(account);
      final pin = turn(account);
      Future<TransportDeliveryResult> issue(String id) =>
          registry.deliverEnvelope(
            peer: const TransportPeer(deviceId: 'sibling'),
            envelope: TransportEnvelope(
              id: id,
              recipientDeviceId: 'sibling',
              bytes: Uint8List(20),
              createdAt: account.now,
            ),
            policies: const {},
            holderCarriers: {_kind: pin},
          );
      final first = issue('first');
      final duplicate = expectLater(issue('duplicate'), throwsStateError);
      expect((await first).receipt.accepted, isTrue);
      await duplicate;
      expect(account.frames, 1);
      expect(account.limiter!.queueLength, 0);
      await expectLater(
        pin.withAccountTurn((_) async => 1),
        throwsA(isA<TransportSendCancelled>()),
      );
    });

    test('a single session cannot mint two accounts or network budgets', () {
      select([b]);
      c.session = b.session;
      expect(select([b, c]), isEmpty);
      expect(registry.registrationFor(b.key), isNull);
      expect(registry.registrationFor(c.key), isNull);
      expect(select([b]), hasLength(1));
      const other = TransportKind.matrix;
      registry.register(_Account('legacy:matrix', kind: other));
      final alias = _Account('other', kind: other)..session = b.session;
      expect(
        registry.reconcileLocalHolders(other, [
          alias.candidate(),
        ], powerSlots: 3),
        isEmpty,
      );
      expect(registry.registrationFor(b.key), isNotNull);
      expect(registry.adapterForInstance(alias.key), isNull);
    });

    testWidgets('holder withdrawals drop only the retired queued grant', (
      tester,
    ) async {
      final turns = primary.limiter!;
      await turns.acquire();
      final old = Object();
      final fresh = Object();
      final declined = <Future<void>>[];
      HolderTurn queue(String peer, String recipient, Object choice) {
        final grant = registry.holderTurn(
          primary.key,
          authorized: () => true,
          privateRoute: (peer: peer, recipient: recipient, choice: choice),
        )!;
        declined.add(
          expectLater(
            grant.withAccountTurn((_) async => fail('retired grant issued')),
            throwsA(isA<TransportSendCancelled>()),
          ),
        );
        return grant;
      }

      final previous = queue('sibling', 'recipient', old);
      final replacement = queue('sibling', 'recipient', fresh);
      final other = queue('later', 'sibling', old);
      final ordinary = turns.acquire();
      expect(turns.queueLength, 4);
      registry.withdrawQueuedHolders(
        (id) => id == 'sibling',
        previousChoice: old,
      );
      expect(turns.queueLength, 3);
      expect(previous.current, isFalse);
      expect(replacement.current, isTrue);
      expect(other.current, isTrue);
      registry.withdrawQueuedHolders((id) => id == 'sibling');
      expect(turns.queueLength, 2);
      expect(replacement.current, isFalse);
      expect(other.current, isTrue);
      registry.withdrawQueuedHolders(
        (id) => id == 'sibling',
        destinations: true,
      );
      expect(turns.queueLength, 1);
      expect(other.current, isFalse);
      queue('later', 'recipient', fresh);
      registry.clearLocalHolders();
      expect(turns.queueLength, 1);
      expect(turns.burstIsFull, isFalse);
      primary.now = primary.now.add(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      await Future.wait([...declined, ordinary]);
      expect(turns.queueLength, 0);
    });

    for (final change in ['profile', 'revoke', 'registration', 'cancel']) {
      testWidgets('a queued carrier frame is free after $change', (
        tester,
      ) async {
        final account = _PacedAccount();
        registry.register(account);
        final permission = turn(account);
        final turns = account.limiter!;
        await turns.acquire();
        final pending = registry.deliverEnvelope(
          peer: const TransportPeer(deviceId: 'sibling'),
          envelope: TransportEnvelope(
            id: 'fwd-id',
            recipientDeviceId: 'sibling',
            bytes: Uint8List(20),
            createdAt: account.now,
          ),
          policies: const {},
          holderCarriers: {_kind: permission},
        );
        final rejected = expectLater(pending, throwsStateError);
        await tester.pump();
        expect(turns.queueLength, 1);
        switch (change) {
          case 'profile':
            registry.clearLocalHolders();
          case 'revoke':
            account.eligible = false;
          case 'registration':
            registry.register(account);
          case 'cancel':
            permission.cancel();
        }
        if (change != 'revoke') {
          expect(turns.queueLength, 0);
          expect(turns.burstIsFull, isFalse);
        }
        account.now = account.now.add(const Duration(seconds: 1));
        await tester.pump(const Duration(seconds: 1));
        await rejected;
        expect(account.frames, 0);
        expect(permission.current, isFalse);
        expect(registry.statsFor('sibling', _kind), isNull);
        final ordinary = await registry.deliverEnvelope(
          peer: const TransportPeer(deviceId: 'chat'),
          envelope: TransportEnvelope(
            id: 'chat-id',
            recipientDeviceId: 'chat',
            bytes: Uint8List(20),
            createdAt: account.now,
          ),
          policies: const {},
        );
        expect(ordinary.receipt.accepted, isTrue);
        expect(account.frames, 1);
      });
    }

    test('a stale observation cannot discover a replacement account', () async {
      final old = turn(primary);
      final account = _PacedAccount();
      registry.register(account);
      await expectLater(
        registry.deliverEnvelope(
          peer: const TransportPeer(deviceId: 'sibling'),
          envelope: TransportEnvelope(
            id: 'fwd-id',
            recipientDeviceId: 'sibling',
            bytes: Uint8List(20),
            createdAt: account.now,
          ),
          policies: const {},
          holderCarriers: {_kind: old},
        ),
        throwsStateError,
      );
      expect(account.discoveries, 0);
      expect(account.frames, 0);
    });

    test(
      'a fourth instance stays idle until failure without public discovery',
      () async {
        final original = select([b, c, d]);
        expect(original.map((r) => r.instance), [b.key, c.key]);
        expect(registry.adapterForInstance(d.key), isNull);
        await registry.start();
        await registry.routesFor(
          const TransportPeer(deviceId: 'target'),
          policies: const {},
        );
        expect(primary.starts, 1);
        expect(primary.discoveries, 1);
        expect([
          b.starts,
          c.starts,
          d.starts,
          b.discoveries,
          c.discoveries,
          d.discoveries,
        ], everyElement(0));
        b.eligible = false;
        final next = select([b, c, d]);
        expect(next.map((r) => r.instance), [c.key, d.key]);
        expect(registry.adapterForRegistration(original.first), isNull);
        expect(next.first, same(original.last));
        b.eligible = true;
        expect(select([b, c, d]), next);
        expect(select([b, c, d], slots: 1), isEmpty);
        expect(registry.adapterFor(_kind), same(primary));
        expect(registry.adapterForRegistration(next.first), isNull);
        expect(select([b, c, d]), hasLength(2));
        await registry.stop();
        expect(registry.adapterForInstance(b.key), isNull);
        expect(primary.stops, 1);
        expect([b.stops, c.stops, d.stops], everyElement(0));
      },
    );

    test('selection observes cooldown, opaque IDs and the local owner', () {
      final due = _now.add(_delay);
      List<TransportRegistration> reconcile() => registry.reconcileLocalHolders(
        _kind,
        [b.candidate(cooldown: due)],
        powerSlots: 3,
      );
      expect(reconcile(), isEmpty);
      primary.now = due;
      expect(reconcile().single.instance, b.key);
      expect(select([b, b]), isEmpty);
      expect(registry.registrationFor(b.key), isNull);
      expect(select([_Account('legacy:xmpp')]), isEmpty);
      expect(select([_Account('address@example.org')]), isEmpty);
      expect(select([_Account('other', kind: TransportKind.matrix)]), isEmpty);
      expect(select([c..limiter = null]), isEmpty);
      expect(registry.holderTurn(primary.key, authorized: () => false), isNull);
      expect(
        registry.holderTurn(
          primary.key,
          authorized: () => throw StateError('unknown'),
        ),
        isNull,
      );
      expect(registry.adapterFor(_kind), same(primary));
    });

    test(
      'a retired instance cannot unregister or dispatch its replacement',
      () {
        final old = select([b, c]).first;
        final granted = turn(b);
        b.session = Object();
        final fresh = select([b, c]).singleWhere((r) => r.instance == b.key);
        expect(granted.current, isFalse);
        expect(registry.unregisterBinding(old, b), isFalse);
        expect(registry.adapterForRegistration(fresh), same(b));
        expect(registry.unregisterBinding(fresh, c), isFalse);
        expect(registry.unregisterBinding(fresh, b), isTrue);
        expect(registry.adapterFor(_kind), same(primary));
        expect(registry.adapterForInstance(c.key), same(c));
        registry.unregister(_kind);
        expect(registry.adapterForInstance(c.key), isNull);
      },
    );

    test(
      'a synchronous power change inside policy cannot revive the old choice',
      () {
        select([c]);
        final result = registry.reconcileLocalHolders(_kind, [
          b.candidate(
            check: () {
              select([], slots: 1);
              return true;
            },
          ),
        ], powerSlots: 3);
        expect(result, isEmpty);
        expect(registry.registrationFor(b.key), isNull);
        expect(registry.registrationFor(c.key), isNull);
      },
    );

    test(
      'profile retirement releases private observations before shutdown',
      () {
        final registered = select([b]).single;
        final first = turn(b);
        registry.clearLocalHolders();
        expect(first.current, isFalse);
        expect(registry.registrationFor(b.key), isNull);
        expect(registry.adapterFor(_kind), same(primary));
        expect(b.stops, 0);
        final second = select([b]).single;
        expect(second, isNot(same(registered)));
        expect(registry.unregisterBinding(registered, b), isFalse);
        expect(registry.adapterForRegistration(second), same(b));
      },
    );

    test('an unresolved account session cannot alias a live budget', () {
      select([b]);
      c.limiter = b.limiter;
      expect(select([b, c]), isEmpty);
      expect(registry.adapterForInstance(b.key), isNull);
      expect(registry.adapterForInstance(c.key), isNull);
      c.limiter = primary.limiter;
      expect(select([c]), isEmpty);
      expect(registry.adapterFor(_kind), same(primary));
    });

    test(
      'the same account budget covers ordinary and private commands',
      () async {
        select([b, c]);
        await b.limiter!.acquire();
        final scoped = turn(b);
        await expectLater(
          scoped.withAccountTurn((_) async => 1, maxWait: Duration.zero),
          throwsA(isA<LimiterRefused>()),
        );
        await expectLater(
          scoped.withAccountTurn((_) async => 2),
          throwsA(isA<TransportSendCancelled>()),
        );
        expect(
          await turn(c).withAccountTurn((check) async {
            check();
            return 3;
          }),
          3,
        );
        await expectLater(
          c.limiter!.acquire(maxWait: Duration.zero),
          throwsA(isA<LimiterRefused>()),
        );
      },
    );

    test(
      'a named slowdown is local to the account and keeps its exact wait',
      () async {
        select([b, c]);
        final failure = _Slow();
        await expectLater(
          turn(b).withAccountTurn((_) async => throw failure),
          throwsA(same(failure)),
        );
        expect(b.limiter!.restRemaining, _delay);
        expect(c.limiter!.isResting, isFalse);
        final ordinary = StateError('offline');
        await expectLater(
          turn(c).withAccountTurn((_) async => throw ordinary),
          throwsA(same(ordinary)),
        );
        expect(c.limiter!.isResting, isFalse);
      },
    );

    for (final change in ['revoke', 'replace', 'stop', 'cancel', 'budget']) {
      testWidgets('a queued handoff cannot outlive $change', (tester) async {
        select([b]);
        final scoped = turn(b);
        final original = b.limiter!;
        await original.acquire();
        var issued = false;
        final pending = scoped.withAccountTurn((check) async {
          check();
          issued = true;
        });
        final refused = expectLater(
          pending,
          throwsA(
            anyOf(
              isA<TransportSendCancelled>(),
              isA<TransportRegistrationRetired>(),
            ),
          ),
        );
        expect(b.limiter!.queueLength, 1);
        switch (change) {
          case 'revoke':
            b.eligible = false;
          case 'replace':
            b.session = Object();
            select([b]);
          case 'stop':
            await registry.stop();
          case 'cancel':
            scoped.cancel();
            expect(original.queueLength, 0);
            expect(original.burstIsFull, isFalse);
          case 'budget':
            b.limiter = c.limiter;
        }
        if (change == 'replace' || change == 'stop') {
          expect(original.queueLength, 0);
          expect(original.burstIsFull, isFalse);
        }
        b.now = b.now.add(const Duration(seconds: 1));
        await tester.pump(const Duration(seconds: 1));
        await refused;
        expect(issued, isFalse);
        await original.acquire(maxWait: Duration.zero);
        b.eligible = true;
        expect(scoped.current, isFalse);
      });
    }

    test('rechecking after a wait cannot borrow a new consent epoch', () async {
      select([b]);
      final scoped = turn(b);
      final entered = Completer<void>();
      final finish = Completer<void>();
      final pending = scoped.withAccountTurn((check) async {
        entered.complete();
        await finish.future;
        check();
        return true;
      });
      await entered.future;
      b.eligible = false;
      expect(scoped.current, isFalse);
      b.eligible = true;
      finish.complete();
      await expectLater(pending, throwsA(isA<TransportSendCancelled>()));
    });
  });
}
