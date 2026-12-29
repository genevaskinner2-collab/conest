import 'dart:async';
import 'dart:io';

import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_policy.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

Map<String, dynamic> _row(int id) => {
  ...FakeTdEngine.message(id: id, chatId: 10, text: 'Pin $id'),
  'is_pinned': true,
};

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(
      10,
      'News',
      type: 'channel',
      messages: [FakeTdEngine.message(id: 160, chatId: 10)],
    );
    addChat(11, 'Private', type: 'secret');
  }
  final searches = <Map<String, Object?>>[];
  final reply = <String, dynamic>{
    '@type': 'foundChatMessages',
    'total_count': -1,
    'messages': [_row(70), _row(60)],
    'next_from_message_id': 42,
  };
  Completer<void>? gate;

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    if (request['@type'] != 'searchChatMessages') {
      return super.send(request, timeout: timeout);
    }
    searches.add(request);
    await gate?.future;
    return reply;
  }
}

void main() {
  late _Engine engine;
  late TelegramClient client;
  late TelegramEarlierHistory pins;

  setUp(() async {
    engine = _Engine();
    client = TelegramClient(
      engine: engine,
      keys: const TelegramApiKeys(1, 'fixture'),
      databaseKey: 'fixture',
      databaseDirectory: 'unused',
      filesDirectory: 'unused',
    );
    addTearDown(client.dispose);
    await client.start();
    await Future<void>.delayed(Duration.zero);
    expect(await client.openChat(10), isTrue);
    expect(
      client.filteredHistory(client.chats[11]!, TelegramHistoryFilter.pinned),
      isNull,
    );
    pins = client.filteredHistory(
      client.chats[10]!,
      TelegramHistoryFilter.pinned,
    )!;
  });
  Future<bool> load() => pins.load(stillCurrent: () => true);

  test(
    'M30 native and legacy cursors distinguish inclusive pins from repeated history anchors',
    () {
      final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) expect(TelegramPolicy.nativeCursor, mode == '1');
      List<TgMessage> rows(List<int> ids) => [
        for (final id in ids) TgMessage.parse(_row(id))!,
      ];
      expect(TelegramPolicy.cursor(70, rows([70, 68])), (skip: true, next: 68));
      expect(TelegramPolicy.cursor(70, rows([70, 68]), continuation: 61), (
        skip: false,
        next: 61,
      ));
      expect(TelegramPolicy.cursor(70, rows([70])), (skip: true, next: 0));
      expect(TelegramPolicy.cursor(70, [], continuation: 53), (
        skip: false,
        next: 53,
      ));
      expect(TelegramPolicy.cursor(70, [], continuation: 70), isNull);
    },
  );

  for (final mentions in [true, false]) {
    test(
      'M30 TDLib unread filter mentions=$mentions rejects stale rows without clearing counts',
      () async {
        pins.close();
        final filter = mentions
            ? TelegramHistoryFilter.mentions
            : TelegramHistoryFilter.reactions;
        pins = client.filteredHistory(client.chats[10]!, filter)!;
        expect(await load(), isFalse);
        engine.reply['messages'] = [
          {
            ..._row(55),
            if (mentions)
              'contains_unread_mention': true
            else
              'unread_reactions': [
                {'@type': 'unreadReaction'},
              ],
          },
        ];
        expect(await load(), isTrue);
        expect(pins.visibleRows.single.id, 55);
        expect(engine.searches.last['filter'], {
          '@type': mentions
              ? 'searchMessagesFilterUnreadMention'
              : 'searchMessagesFilterUnreadReaction',
        });
        engine.emit({
          '@type': 'updateMessageIsPinned',
          'chat_id': 10,
          'message_id': 55,
          'is_pinned': false,
        });
        await Future<void>.delayed(Duration.zero);
        expect(pins.current, isTrue);
        engine.emit({
          '@type': mentions
              ? 'updateMessageMentionRead'
              : 'updateMessageUnreadReactions',
          'chat_id': 10,
          'message_id': 55,
          if (mentions)
            'unread_mention_count': 0
          else
            'unread_reaction_count': 0,
        });
        await Future<void>.delayed(Duration.zero);
        expect(pins.visibleRows, isEmpty);
        expect(pins.current, isFalse);
        expect(
          engine.requests.where(
            (r) => [
              'viewMessages',
              'readAllChatMentions',
              'readAllChatReactions',
            ].contains(r['@type']),
          ),
          isEmpty,
        );
      },
    );
  }

  test(
    'M30 pinned search applies local filters and never changes receipts or live history',
    () async {
      client.mods.hiddenWords = ['pin 60'];
      expect(engine.searches, isEmpty);
      expect(await load(), isTrue);
      expect(engine.searches.single, {
        '@type': 'searchChatMessages',
        'chat_id': 10,
        'query': '',
        'offset': 0,
        'limit': 50,
        'from_message_id': 0,
        'filter': {'@type': 'searchMessagesFilterPinned'},
      });
      expect(pins.visibleRows.map((r) => r.id), [70]);
      engine.reply['messages'] = [_row(42), _row(21)];
      engine.reply['next_from_message_id'] = 0;
      expect(await load(), isTrue);
      expect(engine.searches.last['from_message_id'], 42);
      expect(pins.visibleRows.map((r) => r.id), [42, 21]);
      expect(pins.canContinue, isFalse);
      expect(await load(), isFalse);
      expect(engine.searches, hasLength(2));
      expect(client.messagesOf(10).single.id, 160);
      expect(
        engine.requests.where((r) => r['@type'] == 'viewMessages'),
        isEmpty,
      );
    },
  );

  test(
    'M30 invalid pin continuations preserve the current page and cursor',
    () async {
      expect(await load(), isTrue);
      for (final invalid in [
        {
          'messages': [_row(45)],
        },
        {
          'messages': [_row(41), _row(41)],
        },
        {
          'messages': [_row(40), _row(41)],
        },
        {
          'messages': [
            {..._row(40), 'is_pinned': false},
          ],
        },
        {
          'messages': [
            {..._row(40), 'chat_id': 11},
          ],
        },
        {
          'messages': [
            {..._row(40), 'sending_state': {}},
          ],
        },
        {'messages': List.filled(51, _row(41))},
        {'next_from_message_id': 41},
        {'next_from_message_id': null},
        {'next_from_message_id': '0x14'},
        {'next_from_message_id': -1},
        {'@type': 'messages'},
      ]) {
        engine.reply.addAll({
          '@type': 'foundChatMessages',
          'messages': [_row(41)],
          'next_from_message_id': 10,
          ...invalid,
        });
        expect(await load(), isFalse, reason: invalid.keys.join());
        expect(engine.searches.last['from_message_id'], 42);
        expect(pins.visibleRows.map((r) => r.id), [70, 60]);
      }
    },
  );

  for (final change in ['logout', 'unpin', 'close']) {
    test('M30 $change retires a pending pin page', () async {
      engine.gate = Completer();
      final pending = load();
      expect(await load(), isFalse);
      switch (change) {
        case 'logout':
          client.retireSession();
        case 'unpin':
          engine.emit({
            '@type': 'updateMessageIsPinned',
            'chat_id': 10,
            'message_id': 70,
            'is_pinned': false,
          });
          await Future<void>.delayed(Duration.zero);
        case 'close':
          pins.close();
      }
      engine.gate!.complete();
      expect(await pending, isFalse);
      expect(pins.visibleRows, isEmpty);
      expect(pins.current, isFalse);
    });
  }
}
