import 'dart:io';

import 'package:conest/src/conversation_attachment_offer_plan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('direct file offer distinguishes completion from preparation', () {
    final mode = Platform.environment['CONEST_CONVERSATION_OFFER_NATIVE'];
    if (mode != null) {
      expect(nativeConversationOfferAvailable, mode == '1');
    }
    for (var flags = 0; flags < 4096; flags++) {
      bool has(int bit) => flags & bit != 0;
      final choice = projectOffer(
        current: has(1),
        active: has(2),
        held: has(4),
        outbound: has(8),
        deleted: has(16),
        canceled: has(32),
        recipient: has(64),
        sender: has(128),
        exact: has(256),
        local: has(512),
        delivered: has(1024),
        reserved: has(2048),
      );
      final accepted = flags & 511 == 453;
      final action = switch (flags) {
        _ when !has(1) => OfferAction.retire,
        2501 => OfferAction.prepare,
        _ when has(2048) => OfferAction.retire,
        _ when !has(2) && !has(4) => OfferAction.inspect,
        _ when accepted && (has(512) || has(1024)) => OfferAction.confirm,
        _ => OfferAction.duplicate,
      };
      expect(choice, action, reason: 'offer flags $flags');
    }
  });

  test('direct file offer never replaces an existing or deleted parent', () {
    OfferAction place({
      int caption = 4096,
      int album = 160,
      int parent = 160,
      int poster = 32768,
      bool deleted = false,
      bool occupied = false,
    }) => placeOffer(
      caption: caption,
      album: album,
      parent: parent,
      poster: poster,
      deleted: deleted,
      occupied: occupied,
    );
    expect(place(), OfferAction.senderId);
    expect(
      place(caption: 0, album: -1, poster: -1, parent: 1),
      OfferAction.senderId,
    );
    expect(place(occupied: true), OfferAction.freshId);
    expect(place(parent: -1), OfferAction.freshId);
    expect(place(deleted: true), OfferAction.retire);
    expect(place(occupied: true, deleted: true), OfferAction.retire);
    for (final outside in [-2, 1 << 32]) {
      expect(place(caption: outside), OfferAction.invalid);
      expect(place(album: outside), OfferAction.invalid);
      expect(
        place(parent: outside + (outside > 0 ? 1 : 0)),
        OfferAction.invalid,
      );
      expect(place(poster: outside), OfferAction.invalid);
    }
    expect(place(caption: 4097), OfferAction.invalid);
    expect(place(album: 161), OfferAction.invalid);
    expect(place(parent: 161), OfferAction.invalid);
    expect(place(parent: 0), OfferAction.invalid);
    expect(place(poster: 32769), OfferAction.invalid);
  });
}
