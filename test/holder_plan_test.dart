import 'dart:io';
import 'dart:math';

import 'package:conest/src/own_mesh/holder_plan.dart';
import 'package:conest/src/transfer/gateway_election.dart';
import 'package:flutter_test/flutter_test.dart';

HolderCandidate _candidate({
  int reachable = 7,
  int policy = 7,
  int enabled = 7,
  int relay = 0,
  int busy = 0,
  bool otherRoute = false,
  bool failing = false,
  int rank = 0,
  Duration? age,
}) => HolderCandidate(
  reachable: reachable,
  policy: policy,
  enabled: enabled,
  relay: relay,
  busy: busy,
  otherRoute: otherRoute,
  failing: failing,
  gatewayRank: rank,
  heardAgo: age,
);

HolderPlan _check(List<HolderCandidate> rows) {
  final plan = HolderPlan.select(rows);
  final fallback = HolderPlan.compatibilityForTesting(rows);
  expect(plan.first, fallback.first);
  expect(plan.length, rows.length);
  for (var index = 0; index < rows.length; index++) {
    final row = rows[index];
    expect(plan.carriers(index), fallback.carriers(index));
    expect(plan.carriers(index), row.reachable & row.enabled & row.policy);
  }
  return plan;
}

void main() {
  test('M45 runs the requested private holder planner', () {
    final expected = Platform.environment['CONEST_HOLDER_NATIVE'];
    if (expected != null) expect(HolderPlan.isNative, expected == '1');
    final busy = Platform.environment['CONEST_HOLDER_BUSY_NATIVE'];
    if (busy != null) expect(HolderPlan.isBusyNative, busy == '1');
    expect(_check([]).first, isNull);
  });

  test('M45 one complete list preserves preference and gateway ranking', () {
    final rows = [
      _candidate(rank: 1, age: Duration.zero),
      _candidate(relay: HolderPlan.matrix, busy: HolderPlan.matrix),
      _candidate(
        relay: HolderPlan.xmpp,
        enabled: HolderPlan.xmpp,
        policy: HolderPlan.email,
      ),
      _candidate(rank: 0, age: RouteScore.reachWindow),
      _candidate(relay: HolderPlan.email, failing: true),
      _candidate(relay: HolderPlan.matrix, busy: HolderPlan.email),
      _candidate(relay: HolderPlan.xmpp),
    ];
    expect(_check(rows).first, 5);
    expect(_check(rows.take(5).toList()).first, 3);
    expect(_check(rows.take(3).toList()).first, 0);
    expect(_check(rows.sublist(1, 3)).first, isNull);
  });

  test('M45 a fresh report cannot bypass a busy carrier-only route', () {
    final other = _candidate(
      reachable: 0,
      otherRoute: true,
      age: Duration.zero,
      rank: 4,
    );
    for (var enabled = 0; enabled <= 7; enabled++) {
      for (var busy = 0; busy <= 7; busy++) {
        for (final direct in [false, true]) {
          final row = _candidate(
            enabled: enabled,
            relay: enabled,
            busy: busy,
            age: Duration.zero,
            otherRoute: direct,
          );
          final available = direct || enabled & ~busy != 0;
          final plan = _check([row, other]);
          expect(plan.first, available ? 0 : 1);
          expect(plan.carriers(0), enabled);
          expect(_check([row]).first, available ? 0 : null);
        }
      }
    }
  });

  test(
    'M45 exactly fifteen minutes retains priority, future and stale reports do not',
    () {
      const tick = Duration(microseconds: 1);
      final rows = [
        _candidate(age: -tick),
        _candidate(age: RouteScore.reachWindow + tick),
        _candidate(age: const Duration(days: 50000)),
        _candidate(age: Duration.zero, reachable: 0),
        _candidate(age: RouteScore.reachWindow, otherRoute: true, reachable: 0),
      ];
      expect(_check(rows).first, 4);
      expect(_check(rows.take(4).toList()).first, isNull);
    },
  );

  test(
    'M45 every pair of packed rows and the last ordinal stay independent',
    () {
      for (var n = 1; n <= HolderPlan.capacity; n++) {
        final rows = [
          for (var i = 0; i < n; i++)
            _candidate(
              reachable: i == n - 1 ? 7 : i % 8,
              relay: i == n - 1 ? HolderPlan.email : 0,
              rank: i,
            ),
        ];
        final plan = _check(rows);
        expect(plan.first, n - 1);
        expect(() => plan.carriers(n), throwsRangeError);
      }
    },
  );

  test(
    'M45 masks, slot count and preference cannot expand private permissions',
    () {
      for (final row in [
        _candidate(policy: 8),
        _candidate(enabled: 0, relay: 1),
        _candidate(reachable: -1),
        _candidate(rank: HolderPlan.capacity),
        _candidate(busy: 1 << 40),
      ]) {
        expect(() => HolderPlan.select([row]), throwsArgumentError);
      }
      expect(
        () => HolderPlan.select(List.filled(17, _candidate())),
        throwsRangeError,
      );
    },
  );

  test('M45 deterministic mixed private candidate parity', () {
    final random = Random(45);
    for (var run = 0; run < 160; run++) {
      final rows = <HolderCandidate>[];
      for (var i = 0; i <= run % HolderPlan.capacity; i++) {
        final enabled = random.nextInt(8);
        rows.add(
          _candidate(
            reachable: random.nextInt(8),
            enabled: enabled,
            policy: random.nextInt(8),
            relay: random.nextInt(8) & enabled,
            busy: random.nextInt(8),
            failing: random.nextBool(),
            otherRoute: random.nextBool(),
            rank: random.nextInt(16),
            age: random.nextBool()
                ? Duration(microseconds: random.nextInt(1200000000) - 1000)
                : null,
          ),
        );
      }
      _check(rows);
    }
  });
}
