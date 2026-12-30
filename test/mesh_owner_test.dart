import 'dart:async';
import 'dart:io';
import 'dart:math' show Random;

import 'package:conest/src/limits/network_budgets.dart';
import 'package:conest/src/limits/network_limiter.dart';
import 'package:conest/src/own_mesh/mesh_owner.dart';
import 'package:flutter_test/flutter_test.dart';

class _Pushback implements ServerSlowDown {
  @override
  Duration get slowDownFor => const Duration(seconds: 10);
}

void main() {
  test('M45 sibling reach respects consent, pairing and both clocks', () {
    final mode = Platform.environment['CONEST_MESH_REACH_NATIVE'];
    if (mode != null) expect(MeshOwner.isReachNative, mode == '1');
    const window = 900000000;
    for (var flags = 0; flags < 16; flags++) {
      for (final age in [-1, 0, 1, 999999, 1000000, window, window + 1]) {
        for (final seconds in [null, -1, 0, 1, 899, 900, 901, 86400, 86401]) {
          final result = MeshOwner.reach(
            contactsAllowed: flags.isOdd,
            currentLink: flags & 2 != 0,
            confirmed: flags & 4 != 0,
            samePairing: flags & 8 != 0,
            elapsed: Duration(microseconds: age),
            heardSeconds: seconds,
          );
          final valid =
              flags == 15 &&
              age >= 0 &&
              age <= window &&
              (seconds == null || (seconds >= 0 && seconds <= 86400));
          final total = seconds == null ? null : seconds * 1000000 + age;
          expect(result.reported, valid);
          expect(
            result.heardAgo?.inMicroseconds,
            valid && total != null && total <= window ? total : null,
          );
        }
      }
    }
  });

  group('M45 mailbox changes', () {
    final ordinary = NetworkBudgets.email();
    final chatmail = NetworkBudgets.email(chatmail: true);
    final start = DateTime.utc(2026, 12, 30);
    late DateTime now;
    late LimiterBook book;
    NetworkLimiter bind(LimiterBudget policy) =>
        book.forAccount('local', policy, retainFor: ordinary);

    setUp(() {
      now = start;
      book = LimiterBook(now: () => now);
      addTearDown(book.close);
    });

    test('an expired minute still counts in the hourly window', () async {
      final turns = bind(chatmail);
      for (var sent = 0; sent < 175; sent++) {
        await turns.acquire(maxWait: Duration.zero);
        now = now.add(const Duration(seconds: 2));
      }
      now = start.add(const Duration(seconds: 500));
      expect(turns.usedShare, 0);
      expect(turns.hasQuotaDebt, isTrue);
      expect(bind(ordinary), same(turns));
      expect(turns.usedShare, 1);
      // The newest 150 sends began at t=50, so the first frees at 3650.
      expect(turns.projectedWait, const Duration(seconds: 3150));
      expect(turns.projectedWaitFor(2), const Duration(seconds: 3152));
      expect(bind(chatmail).usedShare, 0);
      now = start.add(const Duration(seconds: 3650));
      expect(bind(ordinary).usedShare, 149 / 150);
      await turns.acquire(maxWait: Duration.zero);
      expect(turns.usedShare, 1);
      now = now.add(const Duration(hours: 1));
      expect(turns.hasQuotaDebt, isFalse);
    });

    test('repeated switches cannot refill a burst early', () async {
      final turns = bind(chatmail);
      for (var sent = 0; sent < 10; sent++) {
        await turns.acquire(maxWait: Duration.zero);
      }
      expect(bind(ordinary).projectedWait, ordinary.gap);
      expect(bind(chatmail).projectedWait, chatmail.gap);
      now = now.add(const Duration(milliseconds: 600));
      expect(bind(ordinary).projectedWait, const Duration(milliseconds: 600));
      expect(bind(chatmail).usedShare, 10 / 50);
      expect(bind(ordinary).usedShare, 10 / 150);
    });

    test('a partial older charge keeps its original expiry', () async {
      final turns = bind(ordinary);
      await turns.acquire(cost: 45, maxWait: Duration.zero);
      now = now.add(const Duration(seconds: 1));
      await turns.acquire(cost: 15, maxWait: Duration.zero);
      expect(bind(chatmail).usedShare, 1);
      expect(turns.projectedWait, const Duration(seconds: 59));
      now = start.add(const Duration(minutes: 1));
      expect(turns.usedShare, 15 / 50);
      expect(bind(ordinary).usedShare, 60 / 150);
      expect(bind(chatmail).usedShare, 15 / 50);
    });

    test('a conflicting history bound cannot replace a live limiter', () async {
      final turns = bind(chatmail);
      await turns.acquire(maxWait: Duration.zero);
      expect(
        () => book.forAccount('local', chatmail, retainFor: chatmail),
        throwsStateError,
      );
      expect(() => bind(ordinary.copyWith(quota: 151)), throwsArgumentError);
      expect(book.peek('local'), same(turns));
      expect(turns.budget, same(chatmail));
      expect(bind(ordinary).usedShare, 1 / 150);
    });

    test('the tighter pace releases a queued turn past its deadline', () async {
      final turns = bind(chatmail);
      for (var sent = 0; sent < 20; sent++) {
        await turns.acquire(maxWait: Duration.zero);
      }
      final queued = turns.acquire(maxWait: const Duration(milliseconds: 600));
      expect(turns.queueLength, 1);
      final refused = expectLater(
        queued,
        throwsA(
          isA<LimiterRefused>()
              .having((e) => e.reason, 'reason', LimiterRefusal.wouldWait)
              .having((e) => e.retryIn, 'retryIn', ordinary.gap),
        ),
      );
      expect(bind(ordinary).queueLength, 0);
      await refused;
      expect(turns.usedShare, 20 / 150);
    });

    test('a late wait belongs only to its issuing mailbox', () async {
      final turns = bind(ordinary);
      final entered = Completer<void>();
      final release = Completer<void>();
      final sent = turns.run<void>(() async {
        entered.complete();
        await release.future;
        throw _Pushback();
      });
      await entered.future;
      expect(bind(chatmail).hasOutstandingTurns, isTrue);
      final other = book.forAccount('other', chatmail, retainFor: ordinary);
      final failed = expectLater(sent, throwsA(isA<_Pushback>()));
      release.complete();
      await failed;
      expect(other.isResting, isFalse);
      expect(bind(ordinary).restRemaining, const Duration(seconds: 10));
      expect(bind(chatmail).restRemaining, const Duration(seconds: 10));
      expect(turns.projectedWait, const Duration(milliseconds: 10500));
      expect(turns.usedShare, 1 / 50);
    });

    test('a slower policy cannot erase an unnamed server penalty', () {
      final turns = bind(chatmail)..pushedBack();
      expect(turns.currentGap, const Duration(seconds: 1));
      expect(bind(ordinary).currentGap, ordinary.gap);
      expect(turns.isThrottled, isTrue);
      expect(bind(chatmail).currentGap, const Duration(seconds: 1));
      turns.succeeded();
      expect(turns.currentGap, const Duration(milliseconds: 750));
    });

    test('a backward clock correction does not duplicate or refund', () async {
      final turns = bind(chatmail);
      await turns.acquire(maxWait: Duration.zero);
      now = now.subtract(const Duration(minutes: 5));
      expect(bind(ordinary).usedShare, 1 / 150);
      await turns.acquire(maxWait: Duration.zero);
      expect(bind(chatmail).usedShare, 2 / 50);
      now = now.add(const Duration(minutes: 1));
      expect(turns.usedShare, 0);
      expect(bind(ordinary).usedShare, 2 / 150);
      now = now.add(const Duration(minutes: 59));
      expect(turns.hasQuotaDebt, isFalse);
    });
  });

  test('M45 mailbox quota changes retain turns across both windows', () {
    final mode = Platform.environment['CONEST_MESH_QUOTA_CHANGE_NATIVE'];
    if (mode != null) expect(MeshOwner.isQuotaChangeNative, mode == '1');
    final random = Random(7745);
    for (var trial = 0; trial < 1200; trial++) {
      final window = trial.isEven ? 60 : 3600;
      final quota = trial.isEven ? 50 : 150;
      final burst = trial.isEven ? 20 : 10;
      final gap = random.nextInt(90) + 1;
      final available = random.nextInt(81) / 4;
      final rows = <(int, int)>[];
      var age = 0;
      final count = random.nextInt(151);
      for (var i = 0; i < count; i++) {
        age += random.nextInt(64);
        rows.add((age, random.nextInt(3) + 1));
      }
      final ordered = rows.reversed.toList();
      var credit = burst.toDouble();
      var spent = 0;
      for (final (at, cost) in ordered) {
        credit = (credit + (age - at) / gap).clamp(-150, burst).toDouble() - 1;
        if (at < window) spent += cost;
        age = at;
      }
      credit = (credit + age / gap).clamp(0, burst).toDouble();
      final result = MeshOwner.quotaChange(
        rows: ordered,
        gap: gap,
        burst: burst,
        quota: quota,
        window: window,
        tokens: available,
      );
      expect(result.spent, spent.clamp(0, quota));
      expect(result.tokens, closeTo(credit.clamp(0, available), 1e-10));
      expect(result.tokens, lessThanOrEqualTo(available));
    }
    for (final malformed in <List<(int, int)>>[
      [(1, 1), (2, 1)],
      [(-1, 1)],
      [(1, 0)],
      List.filled(MeshOwner.maxProjection + 1, (0, 1)),
    ]) {
      expect(
        () => MeshOwner.quotaChange(
          rows: malformed,
          gap: 20,
          burst: 3,
          quota: 4,
          window: 100,
          tokens: 2,
        ),
        throwsStateError,
      );
    }
  });

  test('M45 turn delay uses bounded relative times and preserves a rest', () {
    final mode = Platform.environment['CONEST_MESH_TURN_NATIVE'];
    if (mode != null) expect(MeshOwner.isTurnNative, mode == '1');
    int delay({int ahead = 3, int windows = 2}) => MeshOwner.turn(
      gap: 100,
      elapsed: -900,
      tokens: 4,
      rest: 900,
      quotaWait: 600,
      window: 10000,
      windows: windows,
      ahead: ahead,
    );
    expect(delay(), 21300);
    expect(delay(ahead: MeshOwner.maxDelay), MeshOwner.maxDelay);
    expect(delay(windows: MeshOwner.maxDelay), MeshOwner.maxDelay);
    expect(() => delay(ahead: -1), throwsStateError);
    final turns = NetworkLimiter(
      const LimiterBudget(name: 'project', gap: Duration(seconds: 1)),
    );
    expect(
      turns.projectedWaitFor(MeshOwner.maxDelay).inMicroseconds,
      MeshOwner.maxDelay,
    );
    turns.close();
  });

  test(
    'M45 quota projection checks its bounds and leaves the ledger intact',
    () {
      final mode = Platform.environment['CONEST_MESH_WINDOW_NATIVE'];
      if (mode != null) expect(MeshOwner.isWindowNative, mode == '1');
      int plan(List<int> releases, {int frames = 4, int gap = 10}) =>
          MeshOwner.windowWait(
            releases: releases,
            frames: frames,
            gap: gap,
            elapsed: 0,
            tokens: 0.5,
            rest: 0,
            window: 60,
            burst: 2,
          );
      final ledger = [0, 40, 50];
      expect(plan(ledger), 65);
      expect(plan(ledger, gap: 0), 60);
      expect(plan(ledger, gap: MeshOwner.maxDelay), MeshOwner.maxDelay);
      expect(ledger, [0, 40, 50]);
      for (final slots in <List<int>>[
        [],
        [-1],
        [50, 20],
        [61],
        List.filled(MeshOwner.maxProjection + 1, 0),
      ]) {
        expect(() => plan(slots), throwsStateError);
      }
      expect(
        () => plan(ledger, frames: MeshOwner.maxProjection + 1),
        throwsStateError,
      );
      expect(() => plan(ledger, frames: 0), throwsStateError);
    },
  );

  test('M45 whole-frame planning uses bounded scratch and relative times', () {
    final mode = Platform.environment['CONEST_MESH_BYTES_NATIVE'];
    if (mode != null) expect(MeshOwner.isBytesNative, mode == '1');
    int plan(List<(int, int)> rows, {int spent = 1, int pending = 3}) =>
        MeshOwner.byteWait(
          rows: rows,
          spent: spent,
          pending: pending,
          quota: 10,
          gap: 10,
          elapsed: 0,
          tokens: 0.5,
          rest: 0,
          window: 60,
          burst: 2,
        );
    final ledger = [(60, 10), (0, 6), (3, 6), (3, 6)];
    expect(plan(ledger), 180);
    expect(ledger, [(60, 10), (0, 6), (3, 6), (3, 6)]);
    expect(
      plan([(0, 1), (MeshOwner.maxDelay, 1)], spent: 0, pending: 2),
      MeshOwner.maxDelay,
    );
    for (final rows in <List<(int, int)>>[
      ledger.take(3).toList(),
      [...ledger, (0, 1)],
      [(61, 10), (0, 1), (0, 1), (0, 1)],
      [(60, 10), (0, 1), (-1, 1), (0, 1)],
      [(60, 10), (0, 1), (0, 1), (0, 11)],
    ]) {
      expect(() => plan(rows), throwsStateError);
    }
    expect(
      () => plan(ledger, pending: MeshOwner.maxProjection + 1),
      throwsStateError,
    );
  });

  test('M45 radio layout keeps the original decoder limits', () {
    final mode = Platform.environment['CONEST_MESH_LAYOUT_NATIVE'];
    if (mode != null) expect(MeshOwner.isLayoutNative, mode == '1');
    ({int count, int leading}) plan(
      int length,
      int quota, {
      int limit = 4096,
    }) => MeshOwner.radioLayout(
      length: length,
      limit: limit,
      chunk: 102,
      full: 152,
      short: 148,
      quota: quota,
    );
    expect(plan(306, 450), (count: 3, leading: 3));
    expect(plan(4096, 447), (count: 41, leading: 3));
    expect(plan(4096, 450), (count: 41, leading: 1));
    expect(plan(4096, 452), (count: 41, leading: 2));
    expect(plan(4096, 456), (count: 41, leading: 3));
    expect(plan(4080, 450, limit: 4080), (count: 40, leading: 3));
    expect(() => plan(4097, 450), throwsStateError);
  });

  test('M45 same-profile binding changes retire only the affected carrier', () {
    final mode = Platform.environment['CONEST_MESH_BINDINGS_NATIVE'];
    if (mode != null) expect(MeshOwner.isBindingsNative, mode == '1');
    final extended = Platform.environment['CONEST_MESH_EXTENDED_NATIVE'];
    if (extended != null) {
      expect(MeshOwner.isExtendedBindingsNative, extended == '1');
    }
    ({int retire, int preferences}) select({
      int presence = 0,
      int principal = 0,
      int endpoint = 0,
      int network = 0,
    }) => MeshOwner.localBindings(
      presence: presence,
      principal: principal,
      endpoint: endpoint,
      network: network,
      preferences: 3,
      cursor: 8,
    );
    expect(select(), (retire: 0, preferences: 3));
    expect(select(endpoint: 1), (retire: 1, preferences: 2));
    expect(select(network: 12), (retire: 12, preferences: 3));
    expect(select(principal: 2, presence: 8), (retire: 10, preferences: 1));
    expect(select(presence: 16, network: 32), (retire: 48, preferences: 3));
    expect(select(principal: 18), (retire: 18, preferences: 1));
    expect(select(principal: 32), (retire: 32, preferences: 3));
    expect(() => select(presence: 64), throwsStateError);
    expect(() => select(network: 16), throwsStateError);
    expect(() => select(network: 1), throwsStateError);
    expect(() => select(principal: 257), throwsStateError);
  });

  test('M45 bot sessions remain distinct from in-place radio settings', () {
    final mode = Platform.environment['CONEST_MESH_BOTS_NATIVE'];
    if (mode != null) expect(MeshOwner.isBotBindingsNative, mode == '1');
    ({int retire, int preferences}) select({
      int presence = 0,
      int principal = 0,
      int endpoint = 0,
      int network = 0,
    }) => MeshOwner.localBindings(
      includeBots: true,
      presence: presence,
      principal: principal,
      endpoint: endpoint,
      network: network,
      preferences: 3,
      cursor: 8,
    );
    expect(select(principal: 64, endpoint: 128), (retire: 192, preferences: 3));
    expect(select(presence: 128, principal: 16, endpoint: 1, network: 32), (
      retire: 177,
      preferences: 2,
    ));
    expect(select(principal: 2, endpoint: 64), (retire: 66, preferences: 1));
    expect(() => select(presence: 256), throwsStateError);
    expect(() => select(network: 64), throwsStateError);
    expect(() => select(endpoint: 8), throwsStateError);
    expect(() => select(principal: -1), throwsStateError);
  });

  test('M45 batch estimates honor fractional credit and named waits', () {
    final mode = Platform.environment['CONEST_MESH_BURST_NATIVE'];
    if (mode != null) expect(MeshOwner.isBurstNative, mode == '1');
    int delay({
      int ahead = 3,
      int burst = 10,
      int rest = 0,
      int quotaWait = 0,
    }) => MeshOwner.turn(
      gap: 200000,
      tokens: 2,
      elapsed: 100000,
      rest: rest,
      quotaWait: quotaWait,
      window: 0,
      windows: 0,
      ahead: ahead,
      burst: burst,
    );
    expect(delay(ahead: 1), 0);
    expect(delay(ahead: 2), 100000);
    expect(delay(), 300000);
    expect(delay(burst: 2), 400000);
    expect(delay(burst: 1), 600000);
    expect(delay(rest: 750), 800750);
    expect(delay(quotaWait: 600), 300600);
    expect(delay(ahead: MeshOwner.maxDelay), MeshOwner.maxDelay);
    expect(() => delay(burst: 0), throwsStateError);
    expect(() => delay(burst: 1 << 32), throwsStateError);
  });

  test('M45 real holder owner and account budget binding', () {
    final expected = Platform.environment['CONEST_MESH_NATIVE'];
    if (expected != null) expect(MeshOwner.isNative, expected == '1');
    for (var flags = 0; flags < 32; flags++) {
      for (var choice = -1; choice <= 3; choice++) {
        final active = flags & 7 == 7;
        final explicit = choice == 1 || choice == 2;
        final allowed = active && explicit && flags & 8 != 0;
        final inherited = active && choice == -1 && flags & 16 != 0;
        expect(
          MeshOwner.mode(
            currentLink: flags & 1 != 0,
            supported: flags & 2 != 0,
            ownerPresent: flags & 4 != 0,
            ownerMatches: flags & 8 != 0,
            keepLegacy: flags & 16 != 0,
            choice: choice,
          ),
          allowed ? choice : (inherited ? 1 : 0),
        );
      }
    }
  });

  test('M45 only a live SDK device can refresh a private carrier login', () {
    final native = Platform.environment['CONEST_MESH_SESSION_NATIVE'];
    if (native != null) expect(MeshOwner.isSessionNative, native == '1');
    for (final carrier in SessionCarrier.values) {
      for (var flags = 0; flags < 32; flags++) {
        final sdk = flags & 16 != 0;
        final local = flags & 4 != 0 && !sdk;
        final server = flags & 8 != 0;
        final allowed = switch (carrier) {
          SessionCarrier.xmpp => local,
          SessionCarrier.matrix => server && (sdk || local),
          SessionCarrier.email => server && local,
        };
        expect(
          MeshOwner.sessionCurrent(
            carrier,
            samePrincipal: flags & 1 != 0,
            sameDevice: flags & 2 != 0,
            sameLogin: flags & 4 != 0,
            sameServer: server,
            sdkOwned: sdk,
          ),
          flags & 3 == 3 && allowed,
          reason: '$carrier flags=$flags',
        );
      }
    }
  });

  test('M45 retirement distinguishes login changes from sync progress', () {
    final expected = Platform.environment['CONEST_MESH_RETIRE_NATIVE'];
    if (expected != null) expect(MeshOwner.isRetireNative, expected == '1');
    int retire({
      int presence = 0,
      int principal = 0,
      int device = 0,
      int login = 0,
      int server = 0,
      int cursor = 0,
    }) => MeshOwner.retire(
      presence: presence,
      principal: principal,
      device: device,
      login: login,
      server: server,
      cursor: cursor,
    );
    for (var mask = 0; mask <= 7; mask++) {
      expect(retire(presence: mask), mask);
      expect(retire(principal: mask), mask);
      expect(retire(device: mask), mask);
      expect(retire(login: mask), mask);
      expect(retire(server: mask), mask & 6);
      expect(retire(cursor: mask), 0);
    }
    expect(retire(device: 1, login: 2, server: 5, cursor: 7), 7);
    expect(() => retire(cursor: -1), throwsArgumentError);
    expect(() => retire(login: 8), throwsArgumentError);
  });

  test('M45 budget slots protect each debt class in LRU order', () {
    int select(int mask, {bool same = false}) => MeshOwner.budget(
      occupied: 16,
      sameOwner: same,
      outstanding: mask & 0x1111,
      waiting: mask & 0x2222,
      spent: mask & 0x4444,
      throttled: mask & 0x8888,
    );
    expect(select(65535), MeshOwner.refused);
    expect(select(65535, same: true), MeshOwner.reuse);
    for (var i = 0; i < 16; ++i) {
      expect(select((1 << i) - 1), MeshOwner.retireBase + i);
      expect(select(65535 ^ (1 << i)), MeshOwner.retireBase + i);
    }
    expect(MeshOwner.budget(occupied: 0, sameOwner: false), MeshOwner.vacant);
    for (final n in [-1, 0, 17]) {
      expect(
        () => MeshOwner.budget(occupied: n, sameOwner: true),
        throwsArgumentError,
      );
    }
    expect(
      () => MeshOwner.budget(occupied: 2, sameOwner: false, waiting: 4),
      throwsArgumentError,
    );
  });

  test('M45 one available turn cannot reset a partly spent burst', () async {
    var now = DateTime.utc(2026, 12, 27);
    final turns = NetworkLimiter(
      const LimiterBudget(name: 'local', burst: 2, gap: Duration(seconds: 2)),
      now: () => now,
    );
    addTearDown(turns.close);
    expect(turns.burstIsFull, isTrue);
    await turns.acquire();
    expect(turns.projectedWait, Duration.zero);
    expect(turns.burstIsFull, isFalse);
    now = now.add(const Duration(microseconds: 1999999));
    expect(turns.burstIsFull, isFalse);
    now = now.add(const Duration(microseconds: 1));
    expect(turns.burstIsFull, isTrue);
  });

  test(
    'M45 estimates do not change a deadline or spend on clock jumps',
    () async {
      final origin = DateTime.utc(2026, 12, 27);
      var now = origin;
      const second = Duration(seconds: 1);
      final turns = NetworkLimiter(
        const LimiterBudget(
          name: 'local',
          gap: second,
          maxRest: Duration(seconds: 10),
          quota: 1,
          window: Duration(seconds: 5),
        ),
        now: () => now,
      );
      addTearDown(turns.close);
      await turns.acquire();
      turns.pushedBack(retryAfter: second * 7);
      now = origin.subtract(const Duration(hours: 1));
      expect(turns.restRemaining, second * 10);
      expect(turns.projectedWaitFor(1), second * 11);
      expect(turns.isResting, isTrue);
      now = origin.add(const Duration(hours: 1));
      expect(turns.usedShare, 0);
      expect(turns.projectedWait, Duration.zero);
      now = origin;
      expect(turns.usedShare, 1);
      expect(turns.restRemaining, second * 7);
      expect(turns.projectedWait, second * 8);
    },
  );

  test('M45 late outcomes cannot refill a burst during a named wait', () {
    var now = DateTime.utc(2026, 12, 27);
    const second = Duration(seconds: 1);
    final turns = NetworkLimiter(
      const LimiterBudget(name: 'local', gap: second, burst: 2),
      now: () => now,
    );
    addTearDown(turns.close);
    turns.pushedBack();
    turns.pushedBack(retryAfter: second * 10);
    now = now.add(second);
    turns.succeeded();
    expect(turns.restRemaining, second * 9);
    expect(turns.projectedWait, second * 9 + turns.currentGap);
    now = now.add(second * 9);
    expect(turns.isResting, isFalse);
    expect(turns.burstIsFull, isFalse);
    expect(turns.projectedWait, turns.currentGap);
  });

  test('M45 bounded history preserves quota beyond 4096 timestamps', () async {
    final origin = DateTime.utc(2026, 12, 27);
    var now = origin;
    const window = Duration(minutes: 1);
    final turns = NetworkLimiter(
      const LimiterBudget(
        name: 'local',
        quota: 8192,
        window: window,
        maxWait: Duration.zero,
      ),
      now: () => now,
    );
    addTearDown(turns.close);
    for (var i = 0; i < 8192; i++) {
      now = origin.add(Duration(microseconds: i));
      await turns.acquire();
    }
    expect(turns.usedShare, 1);
    await expectLater(turns.acquire(), throwsA(isA<LimiterRefused>()));
    now = origin.add(window);
    expect(turns.projectedWait, greaterThan(Duration.zero));
    now = now.add(const Duration(microseconds: 8191));
    expect(turns.usedShare, 0);
    expect(turns.projectedWait, Duration.zero);
    await turns.acquire();
    expect(turns.usedShare, 1 / 8192);
  });

  test('M45 an outstanding turn can still establish a server wait', () async {
    var now = DateTime.utc(2026, 12, 27);
    const gap = Duration(seconds: 1);
    final turns = NetworkLimiter(
      const LimiterBudget(name: 'local', gap: gap, burst: 2),
      now: () => now,
    );
    addTearDown(turns.close);
    final sent = Completer<void>();
    final done = Completer<void>();
    final operation = turns.run(() {
      sent.complete();
      return done.future;
    });
    expect(turns.hasOutstandingTurns, isTrue);
    await sent.future;
    now = now.add(gap);
    expect(turns.burstIsFull, isTrue);
    expect(turns.hasOutstandingTurns, isTrue);
    final rejected = expectLater(operation, throwsA(isA<_Pushback>()));
    done.completeError(_Pushback());
    await rejected;
    expect(turns.hasOutstandingTurns, isFalse);
    expect(turns.burstIsFull, isFalse);
    expect(turns.restRemaining, const Duration(seconds: 10));
    now = now.add(const Duration(seconds: 9));
    expect(turns.burstIsFull, isFalse);
    expect(turns.restRemaining, gap);
    now = now.add(gap);
    expect(turns.isResting, isFalse);
    expect(turns.burstIsFull, isFalse);
    now = now.add(gap * 2);
    expect(turns.burstIsFull, isTrue);
    turns.close();
    await expectLater(turns.run(() async {}), throwsA(isA<LimiterRefused>()));
    expect(turns.hasOutstandingTurns, isFalse);
  });
}
