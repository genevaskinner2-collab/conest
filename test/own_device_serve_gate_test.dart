import 'package:conest/src/transfer/own_device_serve_gate.dart';
import 'package:conest/src/transfer/own_device_sync_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('serving blocks to an own device', () {
    const allowed = SyncPermission(allowed: true, bytesPerSecond: 256 * 1024);
    const denied = SyncPermission(allowed: false, reason: 'Sync is paused.');
    const block = 256 * 1024;

    test('a denied permission serves nothing and spends nothing', () {
      final now = DateTime.utc(2026);
      final gate = OwnDeviceServeGate(now: () => now);
      expect(gate.admit('phone', block, denied), isNull);
      // Nothing was reserved: the first block after it goes at once.
      expect(gate.admit('phone', block, allowed), Duration.zero);
    });

    test('blocks are spaced to the cap, per device', () {
      final gate = OwnDeviceServeGate(now: () => DateTime.utc(2026));
      expect(gate.admit('phone', block, allowed), Duration.zero);
      expect(gate.admit('phone', block, allowed), const Duration(seconds: 1));
      expect(gate.admit('phone', block, allowed), const Duration(seconds: 2));
      // Another device has its own pace.
      expect(gate.admit('tablet', block, allowed), Duration.zero);
    });

    test('steady 100 MB service needs a moving clock and 24 turns', () {
      const size = 100000000;
      const range = 4 << 20;
      final start = DateTime.utc(2026);
      var now = start;
      final frozen = OwnDeviceServeGate(now: () => start);
      final moving = OwnDeviceServeGate(now: () => now);
      var turns = 0;
      for (var offset = 0; offset < size; offset += range) {
        final bytes = (size - offset).clamp(1, range);
        final scheduled = Duration(seconds: 16 * turns);
        final wait = frozen.admit('phone', bytes, allowed);
        expect(wait, scheduled <= frozen.maxWait ? scheduled : null);
        now = now.add(moving.admit('phone', bytes, allowed)!);
        expect(now.difference(start), scheduled);
        turns++;
      }
      expect(turns, 24);
      expect(now.difference(start), const Duration(seconds: 368));
      expect(
        moving.busyUntil('phone')!.difference(start),
        const Duration(microseconds: 381469727),
      );
    });

    test('no cap serves at once, however much', () {
      final gate = OwnDeviceServeGate(now: () => DateTime.utc(2026));
      const fast = SyncPermission(allowed: true, maxPaths: 8);
      for (var i = 0; i < 50; i++) {
        expect(gate.admit('phone', 4 << 20, fast), Duration.zero);
      }
    });

    test('a block too far ahead is refused and does not push the others', () {
      var now = DateTime.utc(2026);
      final gate = OwnDeviceServeGate(
        now: () => now,
        maxWait: const Duration(seconds: 3),
      );
      expect(gate.admit('phone', block, allowed), Duration.zero);
      expect(gate.admit('phone', block, allowed), const Duration(seconds: 1));
      expect(gate.admit('phone', block, allowed), const Duration(seconds: 2));
      expect(gate.admit('phone', block, allowed), const Duration(seconds: 3));
      expect(gate.admit('phone', block, allowed), isNull);
      expect(gate.admit('phone', block, allowed), isNull);
      // The refusals reserved nothing: once the four admitted blocks have
      // gone (4 s), the next is not held up by them.
      now = now.add(const Duration(seconds: 4));
      expect(gate.admit('phone', block, allowed), Duration.zero);
    });

    test('what was spent for a block that was not served is given back', () {
      final start = DateTime.utc(2026);
      final gate = OwnDeviceServeGate(now: () => start);
      expect(gate.admit('phone', block, allowed), Duration.zero);
      expect(gate.admit('phone', block, allowed), const Duration(seconds: 1));
      gate.refund(
        'phone',
        block,
        allowed,
        reservedUntil: gate.busyUntil('phone'),
      );
      expect(gate.busyUntil('phone'), start.add(const Duration(seconds: 1)));
      expect(gate.admit('phone', block, allowed), const Duration(seconds: 1));
      // Giving back more than was spent never goes before now.
      gate.refund(
        'phone',
        10 * block,
        allowed,
        reservedUntil: gate.busyUntil('phone'),
      );
      expect(gate.busyUntil('phone'), start);
    });

    test('cancelling an earlier turn cannot move a later timer', () {
      final start = DateTime.utc(2026);
      final gate = OwnDeviceServeGate(now: () => start);
      expect(gate.admit('phone', block, allowed), Duration.zero);
      final first = gate.busyUntil('phone');
      expect(first, start.add(const Duration(seconds: 1)));
      expect(gate.admit('phone', block, allowed), const Duration(seconds: 1));
      gate.refund('phone', block, allowed, reservedUntil: first);
      expect(gate.admit('phone', block, allowed), const Duration(seconds: 2));
    });

    test('cancelling the queued suffix leaves the spent block intact', () {
      var now = DateTime.utc(2026);
      final gate = OwnDeviceServeGate(now: () => now);
      gate.admit('phone', block, allowed);
      final spent = gate.busyUntil('phone');
      final pending = [
        for (var i = 0; i < 8; i++) gate.reserve('phone', block, allowed)!,
      ];
      now = now.add(const Duration(milliseconds: 125));
      for (final turn in pending.reversed) {
        gate.refund('phone', block, allowed, reservation: turn);
      }
      expect(gate.busyUntil('phone'), same(spent));
      expect(
        gate.admit('phone', block, allowed),
        const Duration(milliseconds: 875),
      );
    });

    test('a stale cancellation cannot replay after a later turn unwinds', () {
      final gate = OwnDeviceServeGate(now: () => DateTime.utc(2026));
      final first = gate.reserve('phone', block, allowed)!;
      final second = gate.reserve('phone', block, allowed)!;
      gate.refund('phone', block, allowed, reservation: first);
      gate.refund('phone', block, allowed, reservation: second);
      gate.refund('phone', block, allowed, reservation: first);
      expect(gate.admit('phone', block, allowed), const Duration(seconds: 1));
    });

    test('a stale refund at a clock correction cannot reset a sibling', () {
      var now = DateTime.utc(2026);
      final gate = OwnDeviceServeGate(now: () => now);
      final retired = gate.reserve('phone', block, allowed)!;
      gate.forget('phone');
      gate.admit('tablet', block, allowed);
      final until = gate.busyUntil('tablet');
      now = now.subtract(const Duration(hours: 1));
      gate.refund('phone', block, allowed, reservation: retired);
      expect(gate.busyUntil('tablet'), same(until));
    });

    test('a previous runtime cannot refund the same block after restart', () {
      final gate = OwnDeviceServeGate(now: () => DateTime.utc(2026));
      final old = gate.reserve('phone', block, allowed)!;
      gate.clear();
      gate.admit('phone', block, allowed);
      final current = gate.busyUntil('phone');
      gate.refund('phone', block, allowed, reservation: old);
      expect(gate.busyUntil('phone'), same(current));
    });

    test('a reentrant refund never consumes a replacement generation', () {
      final now = DateTime.utc(2026);
      void Function()? interrupt;
      final gate = OwnDeviceServeGate(
        now: () {
          final callback = interrupt;
          interrupt = null;
          callback?.call();
          return now;
        },
      );
      final first = gate.reserve('phone', block, allowed)!;
      interrupt = () {
        gate.forget('phone');
        gate.admit('phone', block, allowed);
      };
      gate.refund('phone', block, allowed, reservation: first);
      expect(gate.admit('phone', block, allowed), const Duration(seconds: 1));
    });

    test('a forgotten device cannot refund a new turn at the same time', () {
      final gate = OwnDeviceServeGate(now: () => DateTime.utc(2026));
      gate.admit('phone', block, allowed);
      final previous = gate.busyUntil('phone');
      gate.forget('phone');
      gate.admit('phone', block, allowed);
      gate.refund('phone', block, allowed, reservedUntil: previous);
      expect(gate.admit('phone', block, allowed), const Duration(seconds: 1));
    });

    test('no reservation can run past the last timestamp', () {
      const end = 8640000000000000000;
      final now = DateTime.fromMicrosecondsSinceEpoch(
        end - 1000000,
        isUtc: true,
      );
      final gate = OwnDeviceServeGate(now: () => now);
      expect(gate.admit('one', block, allowed), Duration.zero);
      final first = gate.busyUntil('one');
      expect(first!.microsecondsSinceEpoch, end);
      expect(gate.admit('one', 1, allowed), isNull);
      expect(gate.busyUntil('one'), same(first));
      gate.refund('one', block, allowed, reservedUntil: first);
      expect(gate.busyUntil('one'), now);
    });

    test('a clock set back does not leave hours of debt', () {
      var now = DateTime.utc(2026, 1, 1, 12);
      final gate = OwnDeviceServeGate(now: () => now);
      for (var i = 0; i < 3; i++) {
        gate.admit('phone', block, allowed);
      }
      now = now.subtract(const Duration(hours: 1));
      expect(
        gate.admit('phone', block, allowed),
        Duration.zero,
        reason: 'held off for an hour by a clock jump',
      );
    });

    test('a time ahead of now does not count as recent', () {
      final now = DateTime.utc(2026, 1, 1, 12);
      const lifetime = Duration(minutes: 10);
      expect(
        isFresh(now.subtract(const Duration(minutes: 9)), now, lifetime),
        isTrue,
      );
      expect(
        isFresh(now.subtract(const Duration(minutes: 11)), now, lifetime),
        isFalse,
      );
      expect(
        isFresh(now.add(const Duration(minutes: 1)), now, lifetime),
        isFalse,
      );
      expect(isFresh(now, now, lifetime), isTrue);
    });

    test('it is bounded in devices, and forgets one on request', () {
      final gate = OwnDeviceServeGate(
        now: () => DateTime.utc(2026),
        maxDevices: 3,
      );
      for (var i = 0; i < 10; i++) {
        gate.admit('d$i', block, allowed);
      }
      expect(gate.length, 3);
      gate.forget('d9');
      expect(gate.length, 2);
      gate.clear();
      expect(gate.length, 0);
    });

    test('invalid sizes and rates cannot change pending work', () {
      final gate = OwnDeviceServeGate(now: () => DateTime.utc(2026));
      gate.admit('phone', block, allowed);
      final end = gate.busyUntil('phone');
      for (final n in [0, -1]) {
        final invalid = SyncPermission(allowed: true, bytesPerSecond: n);
        expect(gate.admit('phone', n, allowed), isNull);
        expect(gate.admit('phone', block, invalid), isNull);
        gate.refund(
          'phone',
          n,
          allowed,
          reservedUntil: gate.busyUntil('phone'),
        );
        gate.refund(
          'phone',
          block,
          invalid,
          reservedUntil: gate.busyUntil('phone'),
        );
      }
      expect(gate.admit('', block, allowed), isNull);
      expect(gate.busyUntil('phone'), end);
      expect(gate.length, 1);
    });

    test('rejects unrepresentable delays and rounds small costs up', () {
      final gate = OwnDeviceServeGate(now: () => DateTime.utc(2026));
      const slow = SyncPermission(allowed: true, bytesPerSecond: 1);
      const quick = SyncPermission(allowed: true, bytesPerSecond: 4000000);
      expect(gate.admit('a', 10000000000, slow), isNull);
      expect(gate.admit('a', 1, quick), Duration.zero);
      gate.refund('a', 10000000000, slow, reservedUntil: gate.busyUntil('a'));
      expect(gate.admit('a', 1, quick), const Duration(microseconds: 1));
    });

    test('eviction preserves the recently used device', () {
      final gate = OwnDeviceServeGate(
        now: () => DateTime.utc(2026),
        maxDevices: 2,
      );
      for (final id in ['a', 'b', 'a', 'c']) {
        gate.admit(id, block, allowed);
      }
      expect(gate.busyUntil('b'), isNull);
      expect(gate.admit('a', block, allowed), const Duration(seconds: 2));
      gate.forget('a');
      gate.refund('a', block, allowed, reservedUntil: gate.busyUntil('a'));
      expect(gate.busyUntil('a'), isNull);
    });

    test('invalid bounds fail before serving', () {
      expect(() => OwnDeviceServeGate(maxDevices: 0), throwsRangeError);
      expect(
        () => OwnDeviceServeGate(maxWait: const Duration(seconds: -1)),
        throwsArgumentError,
      );
    });
  });
}
