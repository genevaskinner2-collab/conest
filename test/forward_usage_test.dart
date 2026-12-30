import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:conest/src/own_mesh/forward_usage.dart';
import 'package:conest/src/own_mesh/mesh_owner.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final today = DateTime.utc(2026, 12, 29);
  final tomorrow = today.add(const Duration(days: 1));
  ForwardUsage? reserve(
    ForwardUsage? prior, {
    String sender = 'a',
    DateTime? at,
    int size = 1,
    int pending = 0,
    int total = 0,
  }) => ForwardUsage.reserve(
    previous: prior,
    sender: sender,
    at: at ?? today,
    size: size,
    senderPending: pending,
    totalPending: total,
  );

  test(
    'M45 ingress keeps endpoint and total consumption across clock corrections',
    () {
      final mode = Platform.environment['CONEST_MESH_INGRESS_NATIVE'];
      if (mode != null) expect(MeshOwner.isIngressNative, mode == '1');
      var tick = 17;
      final ledger = ForwardIngress(elapsedMicros: () => tick);
      final before = tomorrow.subtract(const Duration(microseconds: 1));
      expect(ledger.take('peer-0', before), isTrue);
      for (var peer = 0; peer < 10; peer++) {
        final id = 'peer-$peer';
        for (var i = peer == 0 ? 1 : 0; i < 60; i++) {
          expect(ledger.take(id, i.isEven ? tomorrow : today), isTrue);
        }
        expect(ledger.take(id, today), isFalse);
        expect(ledger.take(id, tomorrow), isFalse);
      }
      expect(ledger.take('other', tomorrow), isFalse);
      tick++;
      for (var i = 0; i < 60; i++) {
        expect(ledger.take('peer-0', today), isTrue);
      }
      expect(ledger.take('peer-0', before), isFalse);
      // A clock source restart or duplicate boundary must not refill again.
      tick = 0;
      expect(ledger.take('peer-0', today), isFalse);
      tick = 17;
      expect(ledger.take('other', today), isFalse);
      tick = 18;
      expect(ledger.take('peer-0', tomorrow), isFalse);
      expect(ledger.take('other', today), isTrue);
      tick += Duration.microsecondsPerMinute - 1;
      expect(ledger.take('peer-0', tomorrow), isFalse);
      tick++;
      expect(ledger.take('peer-0', today), isTrue);
    },
  );

  test('M45 frame direction and both wire sizes bound admission', () {
    final mode = Platform.environment['CONEST_MESH_FRAME_NATIVE'];
    if (mode != null) expect(MeshOwner.isFrameNative, mode == '1');
    const limit = MeshOwner.maxEnvelopeBytes;
    for (var flags = 0; flags < 256; flags++) {
      for (final (wire, received) in [
        (limit, 0),
        (limit + 1, 0),
        (0, 0),
        (1, -1),
        (limit, 1),
        (1, limit),
        (1, limit + 1),
      ]) {
        final actual = MeshOwner.forwardFrame(
          sealed: flags & 1 != 0,
          supported: flags & 2 != 0,
          addressed: flags & 4 != 0,
          recipientMatches: flags & 8 != 0,
          toSender: flags & 16 != 0,
          fromSender: flags & 32 != 0,
          returnEndpoint: flags & 64 != 0,
          hintsEmpty: flags & 128 != 0,
          wire: wire,
          received: received,
        );
        final expected = switch (flags) {
          47 || 111 || 175 || 239
              when wire > 0 &&
                  wire <= limit &&
                  received >= 0 &&
                  received <= limit =>
            (reply: false, bytes: max(wire, received)),
          207 when wire > 0 && wire <= limit && received == 0 => (
            reply: true,
            bytes: wire,
          ),
          _ => null,
        };
        expect(actual, expected, reason: 'flags=$flags sizes=$wire/$received');
      }
    }
  });

  test(
    'M45 holder admission checks both directions against current membership',
    () {
      final mode = Platform.environment['CONEST_MESH_PEER_NATIVE'];
      if (mode != null) expect(MeshOwner.isPeerNative, mode == '1');
      for (final side in ForwardSide.values) {
        for (var flags = 0; flags < 1024; flags++) {
          final allowed = MeshOwner.forwardAllowed(
            side,
            known: flags & 1 != 0,
            active: flags & 2 != 0,
            sibling: flags & 4 != 0,
            listed: flags & 8 != 0,
            revoked: flags & 16 != 0,
            removed: flags & 32 != 0,
            currentLink: flags & 64 != 0,
            localConfirmed: flags & 128 != 0,
            sharing: flags & 256 != 0,
            consent: flags & 512 != 0,
          );
          final hint = flags & (1 | 4 | 8 | 16 | 32) == 0;
          final ordinary = flags & 31 == 3;
          final member = flags & (31 | 64) == 79;
          final private = member && flags & (128 | 256) == 384;
          final optedIn = flags & 512 != 0;
          expect(allowed, switch (side) {
            ForwardSide.destination => hint || ordinary || member,
            ForwardSide.request => (ordinary && optedIn) || private,
            ForwardSide.reply => (ordinary || private) && optedIn,
          });
        }
      }
    },
  );

  test('M45 forwarding counts persist per sender across UTC rollover', () {
    final mode = Platform.environment['CONEST_MESH_FORWARD_NATIVE'];
    if (mode != null) expect(MeshOwner.isForwardNative, mode == '1');
    ForwardUsage? ledger;
    for (var i = 0; i < 500; i++) {
      ledger = reserve(ledger)!;
    }
    final wire = jsonEncode(ledger!.toJson());
    final restored = ForwardUsage.fromJson(jsonDecode(wire));
    expect(restored.usageOf('a'), (500, 500));
    expect(reserve(restored), isNull);
    final second = reserve(restored, sender: 'b')!;
    expect(second.usageOf('a'), (500, 500));
    expect(second.usageOf('b'), (1, 1));
    expect(restored.usageOf('b'), isNull);
    final fresh = reserve(second, at: tomorrow)!;
    expect(fresh.usageOf('a'), (1, 1));
    expect(fresh.usageOf('b'), isNull);
    expect(reserve(fresh, sender: 'b'), isNull);
    expect(reserve(fresh, at: tomorrow)!.usageOf('a'), (2, 2));
  });

  test('M45 forwarding bytes and queue limits apply independently', () {
    ForwardUsage? ledger;
    for (var i = 0; i < 128; i++) {
      ledger = reserve(ledger, size: 65536)!;
    }
    expect(ledger!.usageOf('a'), (128, 8388608));
    expect(reserve(ledger), isNull);
    expect(reserve(ledger, at: tomorrow, size: 65537), isNull);
    expect(reserve(ledger, at: tomorrow, pending: 50, total: 50), isNull);
    expect(reserve(ledger, at: tomorrow, pending: 0, total: 500), isNull);
    expect(
      reserve(ledger, at: tomorrow, pending: 49, total: 499)!.usageOf('a'),
      (1, 1),
    );
  });

  test('M45 invalid forwarding usage stays blocked even on rollover', () {
    final valid = reserve(null)!.toJson() as List;
    final hash = (valid.last as List).first;
    for (final broken in <Object?>[
      null,
      false,
      {},
      [],
      [1],
      [
        1,
        [hash, 0, 0],
      ],
      [
        1,
        [hash, 1, 65537],
      ],
      [
        1,
        [hash, 501, 501],
      ],
      [
        1,
        [hash, 129, 8388609],
      ],
      [
        1,
        ['G' * 64, 1, 1],
      ],
      [
        1,
        [hash, 5, 4],
      ],
      [...valid, valid.last],
      [-1, valid.last],
      [1.0, valid.last],
      [1, ...List.filled(4097, valid.last)],
    ]) {
      final ledger = ForwardUsage.fromJson(broken);
      expect(ledger.blocked, isTrue);
      expect(reserve(ledger, at: tomorrow), isNull);
      expect(ForwardUsage.fromJson(ledger.toJson()).blocked, isTrue);
    }
  });

  test('M45 legacy migration keeps only latest daily charges', () {
    expect(ForwardUsage.migrate([]), isNull);
    final ledger = ForwardUsage.migrate([
      (sender: 'a', at: today, size: 3),
      (sender: 'b', at: tomorrow, size: 4),
      (sender: 'a', at: today, size: 5),
      (sender: 'b', at: tomorrow, size: 6),
    ])!;
    expect(ledger.usageOf('a'), isNull);
    expect(ledger.usageOf('b'), (2, 10));
    expect(reserve(ledger, at: tomorrow, sender: 'b')!.usageOf('b'), (3, 11));
  });

  test('M45 admission at count, byte and clock boundaries', () {
    final rng = Random(2319);
    for (var i = 0; i < 4096; i++) {
      final count = rng.nextInt(504);
      final bytes = rng.nextInt(8388608 + 50000);
      final size = rng.nextInt(66560);
      final day = 99 + rng.nextInt(3);
      final pending = rng.nextInt(54);
      final total = rng.nextInt(510);
      final admitted = MeshOwner.forward(
        priorDay: 100,
        day: day,
        count: count,
        bytes: bytes,
        size: size,
        senderPending: pending,
        totalPending: total,
      );
      final nextCount = day > 100 ? 1 : count + 1;
      final nextBytes = day > 100 ? size : bytes + size;
      final valid =
          day >= 100 &&
          count <= 500 &&
          bytes >= count &&
          bytes <= 8388608 &&
          bytes <= count * 65536 &&
          size > 0 &&
          size <= 65536 &&
          pending <= total &&
          pending < 50 &&
          total < 500 &&
          nextCount <= 500 &&
          nextBytes <= 8388608;
      expect(
        admitted,
        valid
            ? (count: nextCount, bytes: nextBytes, rollover: day > 100)
            : null,
      );
    }
  });
}
