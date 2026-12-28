import 'dart:io';
import 'dart:math';

import 'package:conest/src/group_file_manifest.dart';
import 'package:conest/src/group_file_scheduler.dart';
import 'package:conest/src/group_schedule_core.dart';
import 'package:flutter_test/flutter_test.dart';

GroupFileManifest _manifest(int pieces) => GroupFileManifest(
  fileName: 'dense.bin',
  mimeType: 'application/octet-stream',
  sizeBytes: (pieces - 1) * GroupFileManifest.pieceSize + 23,
  fileHash: 'a' * 64,
  pieceHashes: List.filled(pieces, 'b' * 64),
);

void main() {
  test('M61 uses the requested backend only for bounded dense windows', () {
    final expected = Platform.environment['CONEST_SCHEDULE_NATIVE'];
    if (expected != null) expect(GroupScheduleCore.isNative, expected == '1');
    expect(GroupScheduleCore.supports(512, 16), GroupScheduleCore.isNative);
    for (final (count, peers) in [(1, 16), (512, 1), (64, 33), (513, 2)]) {
      expect(GroupScheduleCore.supports(count, peers), isFalse);
    }
  });

  test('high availability bits, exact tails and deterministic ties', () {
    final scheduler = GroupFileScheduler(_manifest(512));
    for (var peer = 31; peer >= 0; peer--) {
      scheduler.updateProvider(
        'peer-${peer.toString().padLeft(2, '0')}',
        Iterable<int>.generate(peer == 31 ? 512 : 511),
        lan: true,
      );
    }
    scheduler.restoreVerified([63, 64, 127, 191, 255, 319, 383, 447]);
    var permissions = 0;
    final now = DateTime.utc(2026, 9);
    final picks = scheduler.reserve(
      now,
      allowed: (_, _) {
        permissions++;
        return true;
      },
    );
    expect(permissions, 32);
    expect(picks.map((request) => (request.piece, request.peer)), [
      (511, 'peer-31'),
      (0, 'peer-00'),
      (1, 'peer-01'),
      (2, 'peer-00'),
    ]);
    expect(scheduler.markDurable(picks.first, now: now), isTrue);
    expect(scheduler.verifiedBytes, 8 * GroupFileManifest.pieceSize + 23);
    scheduler.removeProvider('peer-00');
    expect(scheduler.markDurable(picks[1]), isFalse);
  });

  test('dense planning follows the compatible scheduler through churn', () {
    final random = Random(61227);
    var compared = 0;
    for (final count in [16, 63, 64, 65, 127, 128, 129, 511, 512]) {
      final manifest = _manifest(count);
      final actual = GroupFileScheduler(manifest);
      final reference = GroupFileScheduler(manifest, useNativePlanner: false);
      final peers = List.generate(16, (i) => 'peer-$i')..shuffle(random);
      void announce(String id) {
        final pieces = [
          for (var i = 0; i < count; i++)
            if (random.nextInt(8) != 0) i,
        ];
        final lan = random.nextBool();
        actual.updateProvider(id, pieces, lan: lan);
        reference.updateProvider(id, pieces, lan: lan);
      }

      for (final id in peers) {
        announce(id);
      }
      var now = DateTime.utc(2026, 1);
      final restored = [for (var i = 0; i < count; i += 23) i];
      actual.restoreVerified(restored);
      reference.restoreVerified(restored);
      for (var round = 0; round < 25; round++) {
        final blocked = peers[round % peers.length];
        bool allowed(String peer, bool lan) => peer != blocked;
        if (round % 3 == 2) announce(peers[(round + 2) % peers.length]);
        final slots = 1 + random.nextInt(4);
        final batch = actual.reserve(now, allowed: allowed, window: slots);
        final legacy = reference.reserve(now, allowed: allowed, window: slots);
        Object? record(GroupPieceRequest? r) =>
            r == null ? null : (r.piece, r.peer, r.generation, r.deadline);
        expect(
          batch.map(record),
          legacy.map(record),
          reason: 'pieces=$count round=$round',
        );
        compared += batch.length;
        for (final (i, request) in batch.indexed) {
          final expected = legacy[i];
          final at = now.add(Duration(milliseconds: random.nextInt(900) + 1));
          switch (random.nextInt(7)) {
            case 0:
              actual.failed(request);
              reference.failed(expected);
            case 1:
              expect(
                record(actual.hedge(request, at, allowed: allowed)),
                record(reference.hedge(expected, at, allowed: allowed)),
              );
            case 2:
              actual.cancel(request);
              reference.cancel(expected);
            default:
              expect(
                actual.markDurable(request, now: at),
                reference.markDurable(expected, now: at),
              );
          }
        }
        expect(actual.verifiedBytes, reference.verifiedBytes);
        now = now.add(Duration(seconds: round % 5 == 0 ? 20 : 2));
      }
    }
    expect(compared, greaterThan(150));
  });
}
