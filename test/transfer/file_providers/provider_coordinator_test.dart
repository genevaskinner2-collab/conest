import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conest/src/transfer/block_sources.dart';
import 'package:conest/src/transfer/file_providers/provider_coordinator.dart';
import 'package:conest/src/transfer/file_providers/provider_deadline.dart';
import 'package:conest/src/transfer/file_providers/relay_blob_reply.dart';
import 'package:conest/src/transfer/verified_blocks.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('M53 review deadlines do not renew after expiry or clock reversal', () {
    for (final invalid in [-1, 0, 4, 8, 9]) {
      final valid = ProviderCoordinator.reviewDeadline(
        openedMs: 1,
        expiresAtMs: 8,
      );
      expect(valid(1), isTrue);
      expect(valid(5), isTrue);
      expect(valid(5), isTrue);
      expect(valid(invalid), isFalse);
      expect(valid(7), isFalse);
    }
    final other = ProviderCoordinator.reviewDeadline(
      openedMs: 1,
      expiresAtMs: 8,
    );
    expect(other(7), isTrue);
    expect(other(8), isFalse);
  });

  test('M53 XMPP admission binds exact geometry, limit and lifetime', () {
    final mode = Platform.environment['CONEST_PROVIDER_XMPP_NATIVE'];
    if (mode != null) expect(ProviderCoordinator.nativeXmpp, mode == '1');
    const block = 131072;
    const maximum = 4 << 20;
    for (var count = 1; count <= 33; count++) {
      for (final last in [1, block - 513, block - 512, block - 511, block]) {
        final size = (count - 1) * block + last;
        final sealed = size + 16 * count;
        for (final advertised in [sealed - 1, sealed, sealed + 1]) {
          for (final occupied in [-1, 0, 15, 16]) {
            for (final left in [-1, 0, 1, 900000, 900001]) {
              final fits =
                  sealed <= maximum &&
                  sealed <= advertised &&
                  occupied >= 0 &&
                  occupied < 16 &&
                  left > 0 &&
                  left <= 900000;
              expect(
                ProviderCoordinator.xmppBytes(
                  size,
                  block,
                  count,
                  advertisedLimit: advertised,
                  occupied: occupied,
                  remainingMs: left,
                ),
                fits ? sealed : 0,
              );
            }
          }
        }
      }
    }
    for (final (size, width, count) in [
      (-1, block, 1),
      (0, block, 1),
      (1, 0, 1),
      (1, 1 << 20, 1),
      (1, block, 0),
      (1, block, 2),
      (block + 1, block, 1),
      (0x7fffffffffffffff, block, 1),
      (1, block, 0x7fffffffffffffff),
    ]) {
      expect(ProviderCoordinator.xmppBytes(size, width, count), 0);
    }
  });

  test('M53 command deadlines do not restart after a wait', () {
    final mode = Platform.environment['CONEST_PROVIDER_ATTEMPT_NATIVE'];
    if (mode != null) expect(ProviderCoordinator.nativeAttempts, mode == '1');
    const max = 0x7fffffffffffffff;
    for (final (opened, observed, now, budget, expected) in [
      (0, 0, 0, 1, 1),
      (1, 1, 1, 60000, 60000),
      (1, 1000, 60000, 60000, 1),
      (1, 1000, 60001, 60000, 0),
      (2, 3, 5, 6, 3),
      (10, 20, 19, 100, 0),
      (10, 9, 20, 100, 0),
      (0, 0, 1, 60001, 0),
      (0, 0, 0, max, 0),
      (max - 1, max, max, 2, 1),
      (0, 1, max, 2000, 0),
      (-1, 0, 0, 10, 0),
      (0, -1, 0, 10, 0),
      (0, 0, -1, 10, 0),
      (0, 0, 0, -1, 0),
    ]) {
      expect(
        ProviderCoordinator.attemptLeft(
          openedMs: opened,
          observedMs: observed,
          nowMs: now,
          timeoutMs: budget,
        ),
        expected,
      );
    }

    var now = 100;
    ProviderDeadline? begin(int expires) => ProviderDeadline.start(
      nowMs: () => now,
      sealedBytes: 3,
      expiresAtMs: expires,
    );
    expect(begin(now), isNull);
    final short = begin(102)!;
    final long = begin(100000)!;
    now++;
    expect(short.current, isTrue);
    expect(long.current, isTrue);
    now++;
    expect(short.current, isFalse);
    now = 100;
    expect(short.current, isFalse);
    expect(long.current, isFalse);
    now = 103;
    expect(long.current, isFalse);
  });

  test('M53 personal mail admits only the next explicit review', () {
    final mode = Platform.environment['CONEST_PROVIDER_MAIL_NATIVE'];
    if (mode != null) expect(ProviderCoordinator.nativeMail, mode == '1');
    ProviderMailWindow? review(
      int facts, {
      int bytes = 131072,
      int others = 15,
      int elapsed = 0,
      int? left = 1,
    }) => ProviderCoordinator.mailWindow(
      receiver: facts & 1 != 0,
      requested: facts & 2 != 0,
      announced: facts & 4 != 0,
      active: facts & 8 != 0,
      attempted: facts & 16 != 0,
      plainBytes: bytes,
      otherRequests: others,
      elapsedMs: elapsed,
      remainingMs: left,
    );

    // Enumerate all directions and states, including impossible combinations.
    // A second send stays blocked after submission even after it stops.
    const actions = {
      1: ProviderMailAction.request,
      2: ProviderMailAction.send,
      3: ProviderMailAction.wait,
      7: ProviderMailAction.download,
      10: ProviderMailAction.wait,
      15: ProviderMailAction.wait,
      18: ProviderMailAction.wait,
      26: ProviderMailAction.wait,
    };
    for (var facts = 0; facts < 32; facts++) {
      final action = actions[facts];
      expect(
        review(facts, left: null),
        facts == 1
            ? (action: ProviderMailAction.request, remainingMs: 900000)
            : null,
      );
      expect(review(facts, left: null, elapsed: 1), isNull);
      for (final (elapsed, left) in [(0, 900000), (0, 1), (899999, 1)]) {
        expect(
          review(facts, elapsed: elapsed, left: left),
          action == null ? null : (action: action, remainingMs: left),
        );
      }
      for (final (elapsed, left) in [
        (-1, 1),
        (0, -1),
        (0, 0),
        (1, 900000),
        (0, 900001),
        (0x7fffffffffffffff, 0x7fffffffffffffff),
      ]) {
        expect(review(facts, elapsed: elapsed, left: left), isNull);
      }
      for (final bytes in [-1, 0, 131073, 0x7fffffffffffffff]) {
        expect(review(facts, bytes: bytes), isNull);
      }
      for (final others in [-1, 16, 0x7fffffffffffffff]) {
        expect(review(facts, others: others), isNull);
      }
      expect(review(facts, bytes: 1, others: 0)?.action, action);
    }
  });

  test('relay pause retains live reads and wakes only inside the grant', () {
    final mode = Platform.environment['CONEST_PROVIDER_READ_NATIVE'];
    if (mode != null) expect(ProviderCoordinator.nativeRead, mode == '1');
    for (final pending in [false, true]) {
      RelayReadWindow step(int? ms, int? us, {bool allowed = true}) =>
          ProviderCoordinator.readWindow(
            authorized: allowed,
            pending: pending,
            remainingMs: ms,
            pause: us == null ? null : Duration(microseconds: us),
          );
      final retry = pending
          ? RelayReadWindow.drainAndWait
          : RelayReadWindow.wait;
      final finalRead = pending
          ? RelayReadWindow.drain
          : RelayReadWindow.withdraw;
      expect(step(null, null), RelayReadWindow.ready);
      expect(step(1, null), RelayReadWindow.ready);
      expect(step(null, 1), retry);
      expect(step(2, 1000), retry);
      expect(step(2, 1001), finalRead);
      expect(step(1, 1), finalRead);
      expect(step(1, 0x7fffffffffffffff), finalRead);
      expect(step(0x7fffffffffffffff, 0x7fffffffffffffff), retry);
      for (final pause in [null, 1, 9000000]) {
        expect(step(0, pause), RelayReadWindow.withdraw);
        expect(step(-1, pause), RelayReadWindow.withdraw);
        expect(step(null, pause, allowed: false), RelayReadWindow.withdraw);
        expect(step(2, pause, allowed: false), RelayReadWindow.withdraw);
      }
      expect(step(null, -1), RelayReadWindow.withdraw);
      expect(retry.draining, pending);
      expect(retry.recheck, isTrue);
      expect(finalRead.draining, pending);
      expect(finalRead.recheck, isFalse);
    }
  });

  test('relay renewals stay separate from credential-free duplicate calls', () {
    final mode = Platform.environment['CONEST_PROVIDER_REGISTRATION_NATIVE'];
    if (mode != null) {
      expect(ProviderCoordinator.nativeRegistration, mode == '1');
    }
    const hour = Duration(hours: 1);
    const day = Duration(days: 1);
    const tick = Duration(microseconds: 1);
    const plan = ProviderCoordinator.registration;
    expect(plan(pending: false), RelayRegistrationStep.start);
    expect(plan(pending: true), RelayRegistrationStep.busy);
    expect(plan(pending: true, sameRequest: true), RelayRegistrationStep.join);
    expect(plan(remaining: day * 3, pending: true), RelayRegistrationStep.skip);
    expect(
      plan(remaining: day * 3 + tick, pending: false),
      RelayRegistrationStep.skip,
    );
    expect(
      plan(remaining: day * 3, pending: false),
      RelayRegistrationStep.start,
    );
    for (final age in [-hour, Duration.zero, hour - tick, hour, hour + tick]) {
      expect(
        plan(remaining: -tick, sinceAttempt: age, pending: false),
        age < hour ? RelayRegistrationStep.skip : RelayRegistrationStep.start,
      );
    }
  });

  test('a proven relay can overlap reads only while permitted and healthy', () {
    final mode = Platform.environment['CONEST_PROVIDER_RECOVERY_NATIVE'];
    if (mode != null) expect(ProviderCoordinator.nativeRecovery, mode == '1');
    for (final parallel in [false, true]) {
      for (final proven in [false, true]) {
        int slots(int available, int ready) =>
            ProviderCoordinator.recoverySlots(
              available: available,
              ready: ready,
              proven: proven,
              parallel: parallel,
            );
        expect(slots(0, 0), 0);
        expect(slots(1, 0), proven ? 0 : 1);
        expect(slots(1, 1), parallel && proven ? 2 : 1);
        expect(slots(2, 1), slots(1, 1));
        expect(slots(2, 2), parallel ? 2 : 1);
        expect(slots(1, 2), 0);
      }
    }
  });

  test(
    'spool recovery preserves order and rechecks energy between bounded batches',
    () async {
      final calls = <int>[];
      final stored = <int>[];
      final first = Completer<Uint8List>();
      var slots = 9;
      final pending = ProviderCoordinator.restoreSpool(
        count: 5,
        sealedBytes: 131088,
        slots: () => slots,
        read: (index) {
          calls.add(index);
          if (index >= 2) expect(stored.length, index);
          return index == 0
              ? first.future
              : Future.value(Uint8List.fromList([index]));
        },
        write: (bytes) async => stored.add(bytes.single),
      );
      await Future<void>.delayed(Duration.zero);
      expect(calls, [0, 1]);
      expect(stored, isEmpty);
      slots = 1;
      first.complete(Uint8List.fromList([0]));
      await pending;
      expect(calls, [0, 1, 2, 3, 4]);
      expect(stored, calls);
    },
  );

  test(
    'a failed spool batch drains its sibling without any publication or retry',
    () async {
      final sibling = Completer<Uint8List>();
      final calls = <int>[];
      final pending = ProviderCoordinator.restoreSpool(
        count: 3,
        sealedBytes: 131088,
        slots: () => 2,
        read: (index) {
          calls.add(index);
          if (index == 0) throw const FormatException('bad source');
          return sibling.future;
        },
        write: (_) async => fail('partial recovery was written'),
      );
      final check = expectLater(pending, throwsFormatException);
      await Future<void>.delayed(Duration.zero);
      expect(calls, [0, 1]);
      sibling.complete(Uint8List(1));
      await check;
      expect(calls, [0, 1]);
    },
  );

  test(
    'spool recovery stops immediately on revoked storage or missing sources',
    () async {
      final calls = <int>[];
      for (final slots in [0, 2]) {
        await expectLater(
          ProviderCoordinator.restoreSpool(
            count: 3,
            sealedBytes: 131088,
            slots: () => slots,
            read: (index) async {
              calls.add(index);
              return Uint8List(1);
            },
            write: (_) async => throw StateError('cancelled'),
          ),
          throwsStateError,
        );
        expect(calls.length, slots);
      }
    },
  );

  test(
    'out-of-order service, policy and pauses preserve the next relay opportunity',
    () {
      final mode = Platform.environment['CONEST_PROVIDER_DISPATCH_NATIVE'];
      if (mode != null) expect(ProviderCoordinator.nativeDispatch, mode == '1');
      final pause =
          Platform.environment['CONEST_PROVIDER_DISPATCH_AFTER_NATIVE'];
      if (pause != null) {
        expect(ProviderCoordinator.nativeDispatchAfter, pause == '1');
      }
      final served = VerifiedBlocks(3, const []);
      ({RelayDispatch action, Duration wait}) decide({
        int idleMs = 0,
        bool blocked = false,
        int total = 3,
        Duration availableAfter = Duration.zero,
      }) => ProviderCoordinator.relayDispatch(
        total: total,
        served: served.length,
        blocked: blocked,
        idle: Duration(milliseconds: idleMs),
        stall: const Duration(minutes: 1),
        availableAfter: availableAfter,
      );
      const late = Duration(seconds: 90);
      expect(decide(availableAfter: late).wait, late);
      expect(
        decide(availableAfter: const Duration(microseconds: 1)).wait,
        const Duration(milliseconds: 1),
      );
      expect(
        decide(availableAfter: late, blocked: true).action,
        RelayDispatch.waitForChange,
      );
      expect(decide(total: 0).action, RelayDispatch.stop);
      expect(decide(total: 16385).action, RelayDispatch.stop);
      expect(decide(blocked: true).action, RelayDispatch.waitForChange);
      expect(decide().action, RelayDispatch.initial);
      served
        ..add(2)
        ..add(2);
      expect(
        decide(idleMs: 2000, availableAfter: const Duration(seconds: 3)).wait,
        const Duration(seconds: 58),
      );
      expect(decide(idleMs: 90000, availableAfter: late).wait, late);
      expect(decide(idleMs: -300).wait, const Duration(minutes: 1));
      expect(decide(idleMs: 59999), (
        action: RelayDispatch.wait,
        wait: const Duration(milliseconds: 1),
      ));
      expect(
        decide(idleMs: 60000, blocked: true).action,
        RelayDispatch.waitForChange,
      );
      expect(decide(idleMs: 60000).action, RelayDispatch.stalled);
      served
        ..add(0)
        ..add(1);
      expect(decide(blocked: true).action, RelayDispatch.stop);
      expect(decide(idleMs: 90000).action, RelayDispatch.stop);
      expect(decide(availableAfter: late).action, RelayDispatch.stop);
      served.clear();
      expect(decide().action, RelayDispatch.initial);
    },
  );

  const blockBytes = 128 * 1024;
  const peer = BlockSource.peer('peer');
  const relay = BlockSource.relayBlob('relay');
  const other = BlockSource.relayBlob('other');

  BlockSourceSet sources({int bytes = blockBytes}) =>
      BlockSourceSet(primary: peer, blockBytes: bytes)
        ..add(relay)
        ..add(other);

  test('M53 all claim facts preserve the exact owner and slot bounds', () {
    final mode =
        Platform.environment['CONEST_PROVIDER_CLAIM_NATIVE'] ??
        Platform.environment['CONEST_PROVIDER_NATIVE'];
    if (mode != null) expect(ProviderCoordinator.nativeClaims, mode == '1');
    // Independent table of valid input records, including v1 exact-only
    // reservations. Corrupt combinations cannot change durable evidence.
    for (var facts = 0; facts < 32; facts++) {
      for (var event = 0; event < 3; event++) {
        for (var free = 0; free <= 4; free++) {
          final action = ProviderCoordinator.claimAction(
            exact: facts & 1 != 0,
            related: facts & 2 != 0,
            accepted: facts & 4 != 0,
            scoped: facts & 8 != 0,
            ownerMatches: facts & 16 != 0,
            free: free,
            reserve: event == 1,
            confirm: event == 2,
          );
          final expected = switch (facts) {
            0 || 8 when event == 0 => ProviderClaimAction.available,
            0 || 8 when event == 1 && free >= (facts == 0 ? 2 : 3) =>
              ProviderClaimAction.appendClaim,
            1 || 3 || 25 || 27 when event != 2 => ProviderClaimAction.uncertain,
            3 || 27 when event == 2 && free > 0 =>
              ProviderClaimAction.appendAcceptance,
            7 || 31 => ProviderClaimAction.accepted,
            2 || 9 || 10 || 11 || 15 => ProviderClaimAction.otherBinding,
            _ => ProviderClaimAction.blocked,
          };
          expect(
            action,
            expected,
            reason: 'facts=$facts event=$event free=$free',
          );
        }
      }
    }
  });

  test('M53 relay order stays within the authenticated route list', () {
    final mode = Platform.environment['CONEST_PROVIDER_PAIR_NATIVE'];
    if (mode != null) expect(ProviderCoordinator.nativePair, mode == '1');
    final choose = ProviderCoordinator.relayPair;
    expect(choose(1, -1, 0), (0, null));
    expect(choose(3, 2, 0), (2, 0));
    expect(choose(3, 2, 1), (0, 2));
    expect(choose(3, 2, 2), (1, 2));
    expect(choose(3, 2, 3), (2, 0));
    expect(() => choose(0, -1, 0), throwsRangeError);
    expect(() => choose(2, 2, 0), throwsRangeError);
    expect(() => choose(2, 0, -1), throwsRangeError);
  });

  test('M53 relay failover stays inside the configured server list', () {
    final mode = Platform.environment['CONEST_PROVIDER_DESTINATIONS_NATIVE'];
    if (mode != null) {
      expect(ProviderCoordinator.nativeDestinations, mode == '1');
    }
    for (final n in [1, 2, 3, 5, 37, 63, 64, 71]) {
      final entries = List.generate(n, (i) => i);
      bool shared(int i) => i == n - 1 || i == 1;
      final reached = <int>{};
      for (var turn = 0; turn <= n; turn++) {
        final (first, second) = ProviderCoordinator.sharedRelayPair(
          entries,
          shared,
          turn,
          hasAlias: (i) => i == n - 1,
        );
        expect(second != null, n > 1);
        expect(first, isNot(second));
        expect(shared(first) || (second != null && shared(second)), isTrue);
        reached.add(first);
        if (second != null) reached.add(second);
      }
      expect(reached, unorderedEquals(entries));
    }
  });

  test('M53 rotates all shared destinations before local-only addresses', () {
    final mode = Platform.environment['CONEST_PROVIDER_SHARED_PAIR_NATIVE'];
    if (mode != null) expect(ProviderCoordinator.nativeSharedPair, mode == '1');
    final choose = ProviderCoordinator.sharedRelayPair<int>;
    for (final n in [3, 4, 17, 63, 64, 71]) {
      final entries = List.generate(n, (i) => i);
      bool shared(int i) => i == 1 || i == n - 1;
      final order = [1, n - 1, ...entries.where((i) => !shared(i))];
      for (var retry = 0; retry <= n; retry++) {
        final primary = order[retry % n];
        final alternate = primary == 1 ? n - 1 : 1;
        expect(choose(entries, shared, retry), (primary, alternate));
      }
    }
    expect(choose([0], (_) => true, 3), (0, null));
    expect(() => choose([], (_) => true, 0), throwsRangeError);
    expect(() => choose([0], (_) => false, -1), throwsRangeError);
  });

  test('M53 saved replicas break ties within each priority class', () {
    final mode = Platform.environment['CONEST_PROVIDER_RESUME_PAIR_NATIVE'];
    if (mode != null) expect(ProviderCoordinator.nativeResumePair, mode == '1');
    final choose = ProviderCoordinator.sharedRelayPair<int>;
    for (final n in [5, 63, 64, 71]) {
      final entries = List.generate(n, (i) => i);
      bool shared(int i) => i == 1 || i == n - 1;
      bool saved(int i) => i >= n - 2;
      final order = [
        n - 1,
        1,
        n - 2,
        ...entries.where((i) => !shared(i) && !saved(i)),
      ];
      for (var retry = 0; retry <= n; retry++) {
        final primary = order[retry % n];
        final alternate = primary == n - 1 ? 1 : n - 1;
        expect(choose(entries, shared, retry, reusable: saved), (
          primary,
          alternate,
        ));
        bool alias(int i) => i == n - 1;
        final pair = choose(
          entries,
          shared,
          retry,
          reusable: saved,
          hasAlias: alias,
        );
        final plain = choose(order, shared, retry, hasAlias: alias);
        expect(pair, (order[plain.$1], order[plain.$2!]));
      }
    }
  });

  test('M53 provider reads require a live slot and unexpired clock', () {
    final mode = Platform.environment['CONEST_PROVIDER_SESSION_NATIVE'];
    if (mode != null) expect(ProviderCoordinator.nativeSessions, mode == '1');
    const pending = ProviderReadPhase.pending;
    const reading = ProviderReadPhase.reading;
    const cancelled = ProviderReadPhase.cancelled;
    const received = ProviderReadPhase.received;
    const transitions = {
      (pending, ProviderReadEvent.claim): reading,
      (pending, ProviderReadEvent.cancel): cancelled,
      (reading, ProviderReadEvent.release): pending,
      (reading, ProviderReadEvent.cancel): cancelled,
      (reading, ProviderReadEvent.check): reading,
      (reading, ProviderReadEvent.commit): received,
      (received, ProviderReadEvent.receipt): received,
    };
    const max = 0x7fffffffffffffff;
    for (final phase in ProviderReadPhase.values) {
      for (final event in ProviderReadEvent.values) {
        final next = transitions[(phase, event)];
        final timed =
            event == ProviderReadEvent.check ||
            event == ProviderReadEvent.commit ||
            event == ProviderReadEvent.receipt;
        for (final (prior, now, deadline, valid) in [
          (0, 0, 1, true),
          (1, 2, 3, true),
          (2, 2, 3, true),
          (max - 1, max - 1, max, true),
          (2, 1, 3, false),
          (0, 0, 0, false),
          (0, 1, 1, false),
          (0, max, 1, false),
          (-1, 0, 2, false),
          (0, -1, 1, false),
          (0, 0, -1, false),
        ]) {
          expect(
            ProviderCoordinator.advanceRead(
              phase,
              event,
              observedMs: prior,
              nowMs: now,
              deadlineMs: deadline,
            ),
            valid || (!timed && prior >= 0 && now >= 0 && deadline >= 0)
                ? next
                : null,
            reason: '$phase $event $prior $now $deadline',
          );
        }
      }
    }
  });

  test('M53 loads the requested provider backend and bounds sealed pieces', () {
    final mode = Platform.environment['CONEST_PROVIDER_NATIVE'];
    if (mode != null) expect(ProviderCoordinator.isNative, mode == '1');
    ProviderWindow? plan(int bytes, int ttl, int slots) =>
        ProviderCoordinator.plan(
          sealedBytes: bytes,
          remainingMs: ttl,
          slots: slots,
        );
    expect(plan(blockBytes + 16, 90000, 10), (pieces: 8, timeoutMs: 60000));
    expect(plan(1048576 + 16, 10000, 8), (pieces: 3, timeoutMs: 10000));
    expect(plan(4 << 20, 1, 8), (pieces: 1, timeoutMs: 1));
    expect(plan(1, 1, 1), (pieces: 1, timeoutMs: 1));
    for (final (bytes, ttl, slots) in [
      (0, 1000, 8),
      (-1, 1000, 8),
      ((4 << 20) + 1, 1000, 8),
      (1, 0, 1),
      (1, -1, 1),
      (1, 1, 0),
      (1, 1, -1),
    ]) {
      expect(plan(bytes, ttl, slots), isNull);
    }
  });

  test(
    'M53 content-addressed PUT backoff matches the deployed retry limit',
    () {
      Duration? retry(int attempts, [int seconds = 60]) =>
          ProviderCoordinator.retryBlob(attempts, Duration(seconds: seconds));
      expect(
        [for (var index = 0; index <= 5; index++) retry(index)?.inSeconds],
        [null, 60, 120, 240, 480, null],
      );
      expect(retry(-1), isNull);
      expect(retry(1, -1), isNull);
      expect(retry(4, 5000), const Duration(minutes: 10));
    },
  );

  test(
    'M53 relay sources share a sealed-byte window and leave peer capacity',
    () {
      final set = sources(bytes: 1048576);
      set.begin(0, relay);
      set.begin(1, other);
      set.begin(2, relay);
      expect(set.choose(3), peer);
      set.delivered(0, relay);
      set.begin(3, peer);
      expect(set.choose(3), anyOf(relay, other));
      final oversize = sources(bytes: 4 << 20)..begin(0, peer);
      expect(oversize.choose(0), isNull);
    },
  );

  test('M53 a provider must own one live scheduler request before reading', () {
    final set = sources();
    expect(set.claimProvider(0, relay), isNull);
    set.begin(0, peer);
    set.begin(0, relay, hedge: true);
    expect(set.claimProvider(0, peer), isNull);
    expect(set.claimProvider(1, relay), isNull);
    expect(set.claimProvider(0, other), isNull);
    final lease = set.claimProvider(0, relay)!;
    expect(lease.current, isTrue);
    expect(set.claimProvider(0, relay), isNull);
    expect(set.delivered(0, peer), isTrue);
    expect(lease.current, isFalse);
    expect(set.deliveredBy(relay), 0);
    expect(set.striper.isResting(relay), isFalse);
  });

  for (final reason in [
    'pause',
    'timeout',
    'drop',
    'failure',
    'prune',
    'remove',
    'peer wins',
  ]) {
    test(
      'M53 $reason retires a stalled provider and rejects late callbacks',
      () async {
        final set = sources()..begin(7, relay);
        final lease = set.claimProvider(7, relay)!;
        final response = Completer<int>();
        final result = lease.wait(response.future);
        switch (reason) {
          case 'pause':
            expect(set.cancelProviders(), [7]);
            expect(set.cancelProviders(), isEmpty);
          case 'timeout':
            set.timedOut();
          case 'drop':
            expect(set.drop(relay), [7]);
          case 'failure':
            set.failed(7, relay);
          case 'prune':
            set.reconcile({});
          case 'remove':
            expect(set.remove(relay), [7]);
          case 'peer wins':
            set.begin(7, peer, hedge: true);
            set.delivered(7, peer);
        }
        expect(lease.current, isFalse);
        expect(set.hasRequest(7), isFalse);
        expect(await result.timeout(const Duration(seconds: 1)), isNull);
        if (reason == 'drop') {
          expect(set.add(relay), isFalse);
          response.complete(1);
          return;
        }
        if (!set.contains(relay)) expect(set.add(relay), isTrue);
        set.begin(7, relay);
        final replacement = set.claimProvider(7, relay)!;
        response.completeError(StateError('stale'));
        await Future<void>.delayed(Duration.zero);
        expect(lease.current, isFalse);
        expect(replacement.current, isTrue);
        expect(set.deliveredBy(relay), 0);
        expect(await replacement.wait(Future.value(2)), 2);
        expect(set.delivered(7, relay), isTrue);
        expect(replacement.current, isFalse);
        expect(set.deliveredBy(relay), 1);
      },
    );
  }

  test('M53 retiring all providers preserves outstanding peer hedges', () {
    final set = sources()
      ..begin(0, peer)
      ..begin(0, relay, hedge: true)
      ..begin(1, other)
      ..begin(2, relay)
      ..begin(2, other, hedge: true);
    final leases = [
      set.claimProvider(0, relay)!,
      set.claimProvider(1, other)!,
      set.claimProvider(2, relay)!,
      set.claimProvider(2, other)!,
    ];
    expect(set.cancelProviders(), unorderedEquals([1, 2]));
    expect(leases.every((l) => !l.current), isTrue);
    expect(set.inFlightOn(peer), 1);
    expect(set.hasRequest(0), isTrue);
    expect(set.delivered(0, peer), isTrue);
    expect(set.hasRequests, isFalse);
    expect(set.striper.isResting(relay), isFalse);
    expect(set.striper.isResting(other), isFalse);
  });

  test('M53 decodes the deployed full range and the last short range', () {
    const cap = RelayBlobReply.partBytes;
    final bytes = Uint8List(cap)..last = 55;
    final full = RelayBlobReply.part(
      {'offset': 0, 'size': cap + 1, 'data': base64Encode(bytes)},
      size: cap + 1,
      offset: 0,
    );
    expect(full, bytes);
    expect(
      RelayBlobReply.part(
        {'offset': cap, 'size': cap + 1, 'data': 'Ew=='},
        size: cap + 1,
        offset: cap,
      ),
      [19],
    );
  });

  test('M53 refuses misplaced, trickled and oversized blob ranges', () {
    for (final change in [
      {'size': 2},
      {'size': 3.0},
      {'size': null},
      {'offset': 1},
      {'offset': 0.0},
      {'offset': null},
      {'data': ''},
      {'data': 'Ew=='},
      {'data': 'AQIDBA=='},
      {'data': null},
    ]) {
      expect(
        () => RelayBlobReply.part(
          {'offset': 0, 'size': 3, 'data': 'AQID', ...change},
          size: 3,
          offset: 0,
        ),
        throwsStateError,
      );
    }
  });

  test('M53 a relay cannot add a cleanup target to the next batch', () {
    final first = 'a' * 64;
    final other = 'b' * 64;
    final unrelated = 'c' * 64;
    final sent = [first, other];
    expect(RelayBlobReply.matching([unrelated, first, first], sent), {first});
    expect(RelayBlobReply.matching(List.filled(65, first), sent), isEmpty);
    expect(RelayBlobReply.matching(null, sent), isEmpty);
    expect(RelayBlobReply.matching(['x', 1, other], sent), {other});
  });

  test('M53 complete transfer windows use one plan per file', () {
    var count = 0;
    const samples = 20000;
    for (var i = 0; i < 1000; i++) {
      ProviderCoordinator.plan(
        sealedBytes: blockBytes + 16,
        remainingMs: 60000,
        slots: 8,
      );
    }
    final timer = Stopwatch()..start();
    for (var i = 0; i < samples; i++) {
      final plan = ProviderCoordinator.plan(
        sealedBytes: blockBytes + 16,
        remainingMs: 90000 - i,
        slots: 8,
      )!;
      count += plan.pieces;
    }
    timer.stop();
    expect(count, samples * 8);
    // ignore: avoid_print
    print(
      'M53_PROVIDER_PLAN native=${ProviderCoordinator.isNative} '
      'offers=$samples us=${timer.elapsedMicroseconds}',
    );
  });
}
