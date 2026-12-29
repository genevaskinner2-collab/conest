import 'dart:convert';

import 'package:conest/src/conversation_json.dart';
import 'package:conest/src/conversation_wire.dart';
import 'package:conest/src/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final at = DateTime.utc(2026, 12, 29, 1, 2, 3, 4, 5);
  final basic = ChatMessage(
    id: 'm',
    conversationId: 'c',
    senderDeviceId: 'a',
    recipientDeviceId: 'b',
    body: 'Hello 💬\n"\ud800\t',
    outbound: true,
    state: DeliveryState.read,
    createdAt: at,
    receivedAt: at,
    editedAt: at,
    editClock: '1|private',
    replyToMessageId: 'r',
    replySnippet: '',
    replySenderDeviceId: 's',
    senderDisplayName: 'Name',
    replySenderDisplayName: 'Answer',
  );
  final group = ChatMessage(
    id: 'g',
    conversationId: 'group',
    senderDeviceId: 'a',
    recipientDeviceId: 'b',
    body: '日本語',
    outbound: false,
    state: DeliveryState.relayed,
    createdAt: at,
    untrusted: true,
    deleted: true,
    groupHistoryLamport: 17,
    groupHistoryAuthorDeviceId: 'a',
    groupHistorySequence: 4,
    groupHistoryEventId: 'e',
    groupHistoryClaimed: true,
    albumId: 'album',
    transportKind: TransportKind.lan,
    transportPath: TransportPathKind.direct,
    transportDetail: 'detail',
    route: MessageRoute.lanDirect,
    recipientStates: const {
      'a': DeliveryState.local,
      'b': DeliveryState.delivered,
    },
    routeTrace: [
      RouteTrace(
        route: MessageRoute.lanDirect,
        mark: MessageRouteMark.confirmed,
        at: at,
        signedAt: at,
        observedAt: at,
        receiptDeviceId: 'r',
        deviceId: 'd',
        bytes: 42,
      ),
    ],
    recipientReadAt: {'a': at, 'b': at.add(const Duration(microseconds: 1))},
  );
  final complex = basic.copyWith(
    reactions: {
      '👍': {'device'},
    },
  );

  test(
    'native and fallback rows preserve the model sync layout and exact byte budget',
    () {
      for (final row in [
        basic,
        group,
        complex,
        basic.copyWith(body: 'z' * 40000),
      ]) {
        final result = ConversationJson.sync(row);
        final expected = jsonEncode(row.toJson(forSync: true));
        expect(result.json, expected);
        expect(result.json, isNot(contains('editClock')));
        if (nativeConversationJson &&
            (identical(row, basic) || identical(row, group))) {
          expect(result.quotedBytes, utf8.encode(jsonEncode(expected)).length);
        } else {
          expect(result.quotedBytes, isNull);
        }
      }
    },
  );

  test(
    'worker preserves every captured field, omission and local stamp in place',
    () {
      final owner = IdentityRecord.fromJson({
        'accountId': 'account',
        'deviceId': 'a',
        'displayName': 'Owner',
        'createdAt': at.toIso8601String(),
        'publicKeyBase64': 'key',
        'privateKeyBase64': '',
        'safetyNumber': '',
      });
      final messages = [
        basic,
        complex,
        ChatMessage.fromJson({...basic.toJson(), 'id': 'omit'}),
      ];
      final snapshot = VaultSnapshot.empty().copyWith(
        identity: owner,
        conversations: [
          for (final peer in ['before', 'a', 'after'])
            ConversationRecord(
              id: peer,
              kind: ConversationKind.direct,
              peerDeviceId: peer,
              messages: messages,
            ),
        ],
      );
      final frozen = snapshot.captureForVaultWorker(excludeSaved: {'omit'});
      final expected = utf8.encode(
        jsonEncode(snapshot.toJson(excludeSaved: {'omit'})),
      );
      messages.clear();
      final bytes = ConversationJson.snapshot(frozen, 1);
      expect(bytes, orderedEquals(expected));
      expect(utf8.decode(bytes), contains('"editClock":"1|private"'));
    },
  );
}
