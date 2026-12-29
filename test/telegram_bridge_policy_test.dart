import 'dart:io';
import 'dart:math';

import 'package:conest/src/telegram/telegram_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _row(
  String id, {
  String chat = '-3',
  String title = '',
  int second = 0,
  bool out = false,
  bool saved = false,
}) => {
  'chat': chat,
  'id': id,
  'text': 'item$id',
  'title': title,
  'saved': saved,
  'out': out,
  'at': DateTime.utc(2025, 1, 1, 0, 0, second).toIso8601String(),
};

void main() {
  test(
    'M30 native bridge retains decimal identity, title order and late unread',
    () {
      final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) expect(TelegramBridgePolicy.native, mode == '1');
      var inbox = TelegramBridgeInbox();
      const large = '99999999999999999999';
      expect(
        inbox.acceptBatch([
          _row('12', title: 'Current'),
          _row('12', title: 'Duplicate'),
          _row('1', title: 'Older'),
          _row('01'),
          _row(large, out: true, saved: true),
        ]),
        isTrue,
      );
      final chat = inbox.chats['-3']!;
      expect(chat.messages.map((m) => m.id), ['1', '01', '12', large]);
      expect(chat.title, 'Current');
      expect(chat.saved, isTrue);
      expect(chat.unread, 3);
      expect(inbox.acceptBatch([_row('12'), _row(large)]), isFalse);
      chat.unread = 0;
      expect(inbox.accept(_row('10')), isTrue);
      inbox = TelegramBridgeInbox.fromJson(inbox.toJson());
      expect(inbox.chats['-3']!.unread, 1);
      expect((inbox.toJson()['chats'] as List).single['unreadIds'], ['10']);
    },
  );

  test('M30 bridge restores legacy count and duplicate first occurrence', () {
    final inbox = TelegramBridgeInbox.fromJson({
      'chats': [
        {
          'id': '-3',
          'unread': 3,
          'messages': [
            _row('2'),
            _row('1'),
            _row('3', out: true),
            _row('2', out: true),
          ],
        },
      ],
    });
    final chat = inbox.chats['-3']!;
    expect(chat.messages.map((m) => m.id), ['1', '2', '3']);
    expect(chat.messages[1].outgoing, isFalse);
    expect(chat.unread, 2);
  });

  test(
    'M30 bridge envelopes match serial delivery across capacity and reload',
    () {
      final random = Random(72);
      var serial = TelegramBridgeInbox();
      var batches = TelegramBridgeInbox();
      for (var i = 0; i < 8; i++) {
        final events = [
          for (var j = 0; j < 50; j++)
            _row(
              '${random.nextInt(700)}',
              title: j % 3 == 0 ? 'Chat$j' : '',
              second: random.nextInt(500),
              out: j % 4 == 0,
              saved: j % 7 == 0,
            ),
        ];
        var changed = false;
        for (final event in events) {
          changed |= serial.accept(event);
        }
        expect(batches.acceptBatch(events), changed);
        expect(batches.toJson(), serial.toJson());
        if (i == 2) {
          serial.chats['-3']!.unread = 0;
          batches.chats['-3']!.unread = 0;
        }
        if (i == 4) {
          serial = TelegramBridgeInbox.fromJson(serial.toJson());
          batches = TelegramBridgeInbox.fromJson(batches.toJson());
        }
      }
      expect(
        batches.chats['-3']!.messages,
        hasLength(TelegramBridgeInbox.maxMessagesPerChat),
      );
    },
  );

  test('M30 bridge consumes at most fifty rows across multiple chats', () {
    final inbox = TelegramBridgeInbox();
    inbox.acceptBatch([
      for (var i = 0; i < 55; i++) _row('$i', chat: '${i % 2}'),
    ]);
    expect(inbox.chats['0']!.messages, hasLength(25));
    expect(inbox.chats['1']!.messages, hasLength(25));
  });
}
