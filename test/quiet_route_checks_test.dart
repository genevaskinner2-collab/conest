import 'dart:async';
import 'dart:math';

import 'package:conest/src/quiet_route_checks.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final first = DateTime.utc(2026, 9);

  test('a clock correction restarts only a future contact cooldown', () {
    final checks = QuietRouteChecks(allowed: () => true, run: (_, _) async {});
    final corrected = first.subtract(const Duration(days: 7));
    expect(checks.claim('future', first), isTrue);
    expect(checks.claim('normal', corrected), isTrue);
    expect(checks.due('future', corrected), isTrue);
    expect(checks.claim('future', corrected), isTrue);
    expect(checks.claim('future', corrected), isFalse);
    expect(checks.claim('normal', corrected), isFalse);
    for (final peer in ['normal', 'future']) {
      expect(
        checks.due(peer, corrected.add(const Duration(minutes: 9))),
        isFalse,
      );
      expect(
        checks.due(peer, corrected.add(const Duration(minutes: 10))),
        isTrue,
      );
    }
    checks.reset();
  });

  test(
    'a completed scan stays retired during the next periodic scan',
    () async {
      final turns = <bool Function()>[];
      final release = Completer<void>();
      final checks = QuietRouteChecks(
        allowed: () => true,
        run: (_, current) async {
          turns.add(current);
          if (turns.length == 2) await release.future;
        },
      );
      checks.periodic(first);
      checks.periodic(first.add(const Duration(minutes: 30)));
      await Future<void>.delayed(Duration.zero);
      expect(turns.single(), isFalse);
      checks.periodic(first.add(const Duration(minutes: 60)));
      expect(turns, hasLength(2));
      expect(turns.first(), isFalse);
      expect(turns.last(), isTrue);
      release.complete();
      await Future<void>.delayed(Duration.zero);
      expect(turns.last(), isFalse);
      checks.reset();
    },
  );

  test(
    'a late peer callback cannot use a sibling or a refilled slot',
    () async {
      final turns = <int, bool Function()>{};
      final gates = List.generate(3, (_) => Completer<void>());
      final refresh = RouteRefresh<int>();
      refresh.replace(
        [0, 1, 2],
        parallelism: 2,
        allowed: () => true,
        check: (peer, current) {
          turns[peer] = current;
          return gates[peer].future;
        },
      );
      expect(turns.keys, [0, 1]);
      gates[0].complete();
      await Future<void>.delayed(Duration.zero);
      expect(turns.keys, [0, 1, 2]);
      expect(turns[0]!(), isFalse);
      expect(turns[1]!(), isTrue);
      expect(turns[2]!(), isTrue);
      gates[1].complete();
      gates[2].complete();
      await Future<void>.delayed(Duration.zero);
      expect(turns.values.any((current) => current()), isFalse);
    },
  );

  test('a reconnect replaces queued peers while older sends drain', () async {
    final refresh = RouteRefresh<int>();
    final waiting = <int, Completer<void>>{};
    final seen = <int>[];
    final sent = <int>[];
    var allowed = true;
    void start(int first, int count, int width) {
      refresh.replace(
        Iterable.generate(count, (i) => i + first),
        parallelism: width,
        allowed: () => allowed,
        check: (peer, current) async {
          seen.add(peer);
          final gate = waiting[peer] = Completer<void>();
          await gate.future;
          if (current()) sent.add(peer);
        },
      );
    }

    Future<void> finish(int peer) async {
      waiting.remove(peer)!.complete();
      await Future<void>.delayed(Duration.zero);
    }

    start(0, 1000, 2);
    expect(seen, [0, 1]);
    for (var i = 1; i <= 100; i++) {
      start(i * 1000, 1000, 2);
    }
    expect(seen, [0, 1]);
    await finish(1);
    expect(seen.last, 100000);
    await finish(100000);
    expect(seen.last, 100001);
    start(42, 2, 1);
    await finish(0);
    expect(seen.last, 100001);
    await finish(100001);
    expect(seen.last, 42);
    await finish(42);
    await finish(43);
    expect(sent, [100000, 42, 43]);
    expect(waiting, isEmpty);
    start(100, 2, 1);
    allowed = false;
    await finish(100);
    allowed = true;
    expect(seen.last, 100);
    start(200, 1, 8);
    refresh.cancel();
    await finish(200);
    expect(sent, [100000, 42, 43]);
  });

  test('unbounded caller input cannot flood a route refresh', () async {
    final refresh = RouteRefresh<int>();
    var running = 0;
    var peak = 0;
    var completed = 0;
    final done = Completer<void>();
    refresh.replace(
      Iterable.generate(1000),
      parallelism: 1000,
      allowed: () => true,
      check: (peer, current) async {
        running++;
        peak = max(peak, running);
        await Future<void>.value();
        running--;
        if (current() && ++completed == 1000) done.complete();
      },
    );
    await done.future.timeout(const Duration(seconds: 2));
    expect(peak, 8);
    expect(completed, 1000);
  });

  testWidgets('one trailing scan wins and offline retires a queued scan', (
    tester,
  ) async {
    final events = <String>[];
    final checks = QuietRouteChecks(
      allowed: () => true,
      run: (reason, current) async => events.add(reason),
    );
    for (var i = 0; i < 100; i++) {
      checks.networkChanged('wifi $i', offline: false);
    }
    await tester.pump(const Duration(seconds: 4));
    expect(events, isEmpty);
    checks.networkChanged('none', offline: true);
    await tester.pump(const Duration(hours: 1));
    expect(events, isEmpty);
    checks.networkChanged('mobile', offline: false);
    checks.networkChanged('ethernet', offline: false);
    await tester.pump(const Duration(seconds: 5));
    expect(events, ['network change (ethernet)']);
    await tester.pump(const Duration(hours: 1));
    expect(events, hasLength(1));
    checks.reset();
  });

  testWidgets('a transition during a delayed scan queues only the latest', (
    tester,
  ) async {
    final gate = Completer<void>();
    final events = <String>[];
    var allowed = true;
    final checks = QuietRouteChecks(
      allowed: () => allowed,
      run: (reason, current) async {
        events.add(reason);
        if (events.length == 1) await gate.future;
        if (current()) events.add('applied');
      },
    );
    for (final name in ['wifi', 'mobile', 'ethernet']) {
      checks.networkChanged(name, offline: false);
      await tester.pump(const Duration(seconds: 5));
    }
    expect(events, ['network change (wifi)']);
    gate.complete();
    await tester.pump();
    expect(events, [
      'network change (wifi)',
      'network change (ethernet)',
      'applied',
    ]);
    checks.networkChanged('wifi', offline: false);
    allowed = false;
    await tester.pump(const Duration(seconds: 5));
    expect(events, hasLength(3));
    checks.reset();
  });

  testWidgets('retired profile cannot delay or clear the current scan', (
    tester,
  ) async {
    final a = Completer<void>();
    final b = Completer<void>();
    final events = <String>[];
    final checks = QuietRouteChecks(
      allowed: () => true,
      run: (reason, current) async {
        final gate = events.isEmpty ? a : b;
        events.add(reason);
        await gate.future;
        if (current()) events.add('applied');
      },
    );
    checks.periodic(first);
    checks.periodic(first.add(const Duration(minutes: 29)));
    expect(events, isEmpty);
    checks.periodic(first.add(const Duration(minutes: 30)));
    expect(events, ['periodic']);
    expect(checks.claim('peer', first), isTrue);
    expect(
      checks.claim('peer', first.add(const Duration(minutes: 9))),
      isFalse,
    );
    expect(
      checks.claim('peer', first.add(const Duration(minutes: 10))),
      isTrue,
    );
    checks.reset();
    expect(checks.checked, isEmpty);
    checks.networkChanged('wifi', offline: false);
    await tester.pump(const Duration(seconds: 5));
    expect(events, ['periodic', 'network change (wifi)']);
    a.complete();
    await tester.pump();
    expect(events, hasLength(2));
    b.complete();
    await tester.pump();
    expect(events.last, 'applied');
    checks.reset();
  });
}
