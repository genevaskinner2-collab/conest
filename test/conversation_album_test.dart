import 'dart:io';

import 'package:conest/src/conversation_album_plan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('album claims only target original, unambiguous rows', () {
    final mode = Platform.environment['CONEST_CONVERSATION_ALBUM_NATIVE'];
    if (mode != null) {
      expect(mode, anyOf('0', '1'));
      expect(nativeConversationAlbumAvailable, mode == '1');
    }
    for (final route in AlbumRoute.values) {
      for (final cancel in [false, true]) {
        for (var row = 0; row < 512; row++) {
          bool bit(int mask) => row & mask != 0;
          final flags = albumClaim(
            tag: bit(1),
            author: bit(2),
            original: bit(4),
            unique: bit(8),
            file: bit(16),
            outbound: bit(32),
            sender: bit(64),
            pending: bit(128),
            inFlight: bit(256),
          );
          final plan = albumActions(
            route,
            cancel: cancel,
            length: 1,
            claim: (_) => flags,
          );
          final expected = !bit(1) || !bit(2) || !bit(4) || !bit(8)
              ? null
              : !cancel
              ? switch (route) {
                  AlbumRoute.local => AlbumAction.local,
                  AlbumRoute.saved => AlbumAction.saved,
                  AlbumRoute.peer => AlbumAction.peer,
                }
              : route != AlbumRoute.peer ||
                    !bit(16) ||
                    !bit(32) ||
                    !bit(64) ||
                    !bit(256)
              ? AlbumAction.skip
              : bit(128)
              ? AlbumAction.cancelPending
              : AlbumAction.cancelActive;
          expect(
            plan?.single,
            expected,
            reason: '$route cancel=$cancel row=$row',
          );
        }
      }
    }
  });

  test(
    'album claims reject a stale final slot before any earlier mutation',
    () {
      for (final count in [1, 7, 8, 10, 14, 15, 30]) {
        List<AlbumAction>? plan(int last) => albumActions(
          AlbumRoute.peer,
          cancel: true,
          length: count,
          claim: (slot) => slot == count - 1
              ? last
              : slot.isEven
              ? 511
              : 383,
        );
        expect(plan(15), [
          for (var i = 0; i < count - 1; i++)
            i.isEven ? AlbumAction.cancelPending : AlbumAction.cancelActive,
          AlbumAction.skip,
        ]);
        for (final stale in [7, 11, 13, 14, -1, 512]) {
          expect(plan(stale), isNull);
        }
      }
    },
  );
}
