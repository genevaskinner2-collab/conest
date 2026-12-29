import 'dart:async';
import 'dart:io';

import 'package:conest/src/limits/network_limiter.dart';
import 'package:conest/src/own_mesh/mesh_owner.dart';
import 'package:flutter_test/flutter_test.dart';

class _Pushback implements ServerSlowDown {
  @override
  Duration get slowDownFor => const Duration(seconds: 10);
}

void main() {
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
