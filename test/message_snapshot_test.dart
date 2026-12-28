import 'dart:convert';

import 'package:conest/src/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final at = DateTime.utc(2026, 12, 27, 21, 43, 2, 1, 999);
  final basic = ChatMessage(
    id: 'm',
    conversationId: 'c',
    senderDeviceId: 's',
    recipientDeviceId: 'r',
    body: 'Hello 🌍',
    outbound: true,
    state: DeliveryState.delivered,
    createdAt: at,
  );

  test(
    'vault capture preserves identical JSON and takes ownership before waiting',
    () {
      final me = IdentityRecord.fromJson({
        'accountId': 'account',
        'deviceId': 'device',
        'displayName': 'Laptop',
        'createdAt': at.toIso8601String(),
        'publicKeyBase64': 'key',
        'privateKeyBase64': '',
        'safetyNumber': '',
      });
      final updated = basic.copyWith(
        body: 'Unicode ع🌎\n\u0000',
        editedAt: at,
        editClock: 'local',
        recipientStates: {'device': DeliveryState.read},
        reactions: {
          'device': {'☕'},
        },
      );
      final mutable = [
        updated,
        ChatMessage.fromJson({...basic.toJson(), 'id': 'omit'}),
        ChatMessage.fromJson({
          ...basic.toJson(),
          'id': 'time',
          'createdAt': '2026-12-27T09:00:00',
        }),
      ];
      final chats = [
        for (final peer in [me.deviceId, 'friend'])
          ConversationRecord(
            id: peer,
            kind: ConversationKind.direct,
            peerDeviceId: peer,
            messages: mutable,
          ),
      ];
      final input = VaultSnapshot.empty().copyWith(
        identity: me,
        conversations: chats,
      );
      final omitted = {'omit'};
      final expected = jsonEncode(input.toJson(excludeSaved: omitted));
      final captured = input.captureForVaultWorker(excludeSaved: omitted);
      final saved =
          (captured['conversations'] as List).first['messages'] as List;
      expect(saved.first, same(updated));
      expect(saved.last, isA<Map>());
      expect(saved, hasLength(2));
      mutable
        ..clear()
        ..add(basic);
      chats.clear();
      omitted.clear();
      expect(jsonEncode(captured), expected);
      final decoded = VaultSnapshot.fromJson(jsonDecode(expected));
      expect(decoded.conversations[0].messages.map((m) => m.id), ['m', 'time']);
      expect(decoded.conversations[1].messages.map((m) => m.id), [
        'm',
        'omit',
        'time',
      ]);
    },
  );

  test('legacy rows keep optional times absent and unknown routes unset', () {
    final row = basic.toJson();
    expect(ChatMessage.fromJson(row).toJson(), row);
    for (final missing in [null, '', 'not-a-time']) {
      final restored = ChatMessage.fromJson({
        ...row,
        'receivedAt': missing,
        'transportKind': 'new',
        'transportPath': ['other'],
        'route': 'future',
        'recipientReadAt': {'one': missing},
        'reactionClocks': {'other': missing},
      });
      expect(restored.toJson(), row);
    }
  });

  test('message delivery metadata round trips on every supported route', () {
    for (final route in MessageRoute.values) {
      final row = {
        ...basic.toJson(),
        'receivedAt': at.toIso8601String(),
        'transportKind': TransportKind.lan.name,
        'transportPath': TransportPathKind.local.name,
        'route': route.name,
        'recipientStates': {'one': DeliveryState.read.name},
        'recipientReadAt': {'one': at.toIso8601String()},
        'reactions': {
          'one': ['🍏'],
        },
        'reactionClocks': {'one': at.toIso8601String()},
      };
      final raw = jsonDecode(jsonEncode(row)) as Map<String, dynamic>;
      expect(ChatMessage.fromJson(raw).toJson(), row);
    }
  });

  test('bad typed fields still prevent rotating an unreadable snapshot', () {
    for (final invalid in [
      {'receivedAt': 7},
      {'reactionClocks': 'bad'},
      {
        'recipientStates': {'r': 3},
      },
      {
        'reactions': {'r': 'bad'},
      },
    ]) {
      expect(
        () => ChatMessage.fromJson({...basic.toJson(), ...invalid}),
        throwsA(isA<TypeError>()),
      );
    }
    expect(
      () => ChatMessage.fromJson({...basic.toJson(), 'createdAt': ''}),
      throwsFormatException,
    );
  });
}
