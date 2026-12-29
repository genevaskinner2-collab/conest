import 'dart:convert';
import 'dart:io';

import 'package:conest/src/conversation_wire.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'native row and history budget match deployed JSON for every string form',
    () {
      final native = Platform.environment['CONEST_CONVERSATION_JSON_NATIVE'];
      if (native != null) expect(nativeConversationJson, native == '1');
      if (!nativeConversationJson) return;
      const created = '2026-03-04T05:06:07.008009Z';
      for (final body in [
        '',
        'ASCII and "quotes"\\slashes/\t\n',
        'Русский, 漢字, 💬 and e\u0301',
        '\ud800-\udfff-\ud834\udd1e-\u2028-\u2029',
        String.fromCharCodes(List.generate(32, (i) => i)),
        'x' * 31000,
      ]) {
        for (final sync in [true, false]) {
          final expected = jsonEncode({
            'id': 'id',
            'conversationId': 'c',
            'senderDeviceId': 'a',
            'recipientDeviceId': 'b',
            'body': body,
            'outbound': true,
            'state': 'read',
            'createdAt': created,
            'senderDisplayName': null,
            'untrusted': true,
            'editedAt': created,
            if (!sync) 'editClock': '1|a',
            'receivedAt': created,
            'deleted': true,
            'replyToMessageId': 'r',
            'replySnippet': null,
            'replySenderDeviceId': 's',
            'replySenderDisplayName': '',
            'groupHistoryLamport': 10000000000,
            'groupHistoryAuthorDeviceId': 'writer',
            'groupHistorySequence': -3,
            'groupHistoryEventId': 'e',
            'groupHistoryClaimed': true,
            'albumId': 'album',
            'transportKind': 'lan',
            'transportPath': 'direct',
            'transportDetail': 'detail',
            'route': 'lanDirect',
            'recipientStates': {'a': 'pending', 'b': 'read'},
            'routeTrace': [
              {'route': 'lanDirect', 'mark': 'stored', 'at': created},
              {
                'route': 'lanDirect',
                'mark': 'confirmed',
                'at': created,
                'signedAt': created,
                'observedAt': created,
                'receiptDeviceId': 'a',
                'deviceId': 'b',
                'bytes': 90,
              },
            ],
            'recipientReadAt': {'a': created},
          });
          final got = writeConversationJson([
            sync ? 31 : 15,
            'id',
            'c',
            'a',
            'b',
            body,
            'read',
            created,
            null,
            created,
            '1|a',
            created,
            'r',
            null,
            's',
            '',
            '10000000000',
            'writer',
            '-3',
            'e',
            'album',
            'lan',
            'direct',
            'detail',
            'lanDirect',
            2,
            'a',
            'pending',
            'b',
            'read',
            2,
            'lanDirect',
            'stored',
            created,
            null,
            null,
            null,
            null,
            null,
            'lanDirect',
            'confirmed',
            created,
            created,
            created,
            'a',
            'b',
            '90',
            1,
            'a',
            created,
          ], (bytes, quoted) => (utf8.decode(bytes), quoted));
          expect(got, (expected, utf8.encode(jsonEncode(expected)).length));
        }
      }
    },
  );

  test('unsupported layout never publishes partial native output', () {
    for (final fields in <List<Object?>>[
      [],
      [0],
      [1, null],
      [2, 'x' * 32768],
      [1, -1],
      [1, true],
    ]) {
      expect(writeConversationJson(fields, (_, _) => true), isNull);
    }
  });
}
