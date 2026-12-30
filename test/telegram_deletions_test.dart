import 'dart:io';

import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_deletions.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

void main() {
  setUpAll(() {
    final mode =
        Platform.environment['CONEST_TELEGRAM_DELETIONS_NATIVE'] ??
        Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramDeletions.native, mode == '1');
  });

  late TelegramClient client;
  late FakeTdEngine engine;
  late List<Map<String, Object?>> outbound;

  Future<void> drain() => Future<void>.delayed(Duration.zero);
  void add(int id, {bool outgoing = false}) => engine.emit({
    '@type': 'updateNewMessage',
    'message': FakeTdEngine.message(
      id: id,
      chatId: 10,
      text: 'm$id',
      outgoing: outgoing,
    ),
  });
  void remove(
    List<Object?> ids, {
    Object chat = 10,
    bool permanent = true,
    bool cached = false,
  }) => engine.emit({
    '@type': 'updateDeleteMessages',
    'chat_id': chat,
    'message_ids': ids,
    'is_permanent': permanent,
    'from_cache': cached,
  });

  setUp(() async {
    engine = FakeTdEngine(loggedIn: true)..addChat(10, 'Main');
    outbound = [];
    final service = TelegramService(
      keys: const TelegramApiKeys(1, 'fixture'),
      engineFactory: () => engine,
      directory: () async => Directory.systemTemp,
      readAccount: () => {'enabled': true, 'dbKey': 'same-db'},
      writeAccount: (_) async {},
      readMods: () => null,
      writeMods: (_) {},
      readBridge: () => {
        'relayActor': 1,
        'chats': [10],
      },
      bridgeOut: outbound.add,
    );
    addTearDown(service.dispose);
    await service.start();
    await drain();
    client = service.client!;
    expect(client.bridgeLogin, isNotNull);
  });

  for (final notices in [false, true]) {
    test(
      'M30 a permanent deletion covers the complete history window, notices=$notices',
      () async {
        client.onLiveMessage = null;
        client.mods.deletedNotice = notices;
        for (var i = 1; i <= maxTelegramMessagesPerChat; i++) {
          add(i, outgoing: i.isEven);
        }
        await drain();
        expect(client.historyWindowFull(10), isTrue);
        final retained = client.visibleMessage(10, 13);
        var changes = 0;
        client.addListener(() => changes++);
        remove([
          for (var i = 1; i <= maxTelegramMessagesPerChat; i++)
            if (i != 13) i,
        ]);
        await drain();
        final rows = client.messagesOf(10);
        expect(changes, 1);
        expect(client.visibleMessage(10, 13), same(retained));
        expect(
          rows.map((m) => m.id),
          notices
              ? [for (var i = 1; i <= maxTelegramMessagesPerChat; i += 2) i]
              : [13],
        );
        for (final row in rows) {
          if (row.id == 13) continue;
          expect(row.content.kind, TgContentKind.deleted);
          expect(row.content.text, isEmpty);
        }
        expect(client.chats[10]!.lastMessage, same(rows.last));
      },
    );
  }

  test(
    'M30 deleted tail entries never leave a pending linked-device batch',
    () async {
      for (var i = 1; i <= 19; i++) {
        add(i);
      }
      await drain();
      expect(outbound, isEmpty);
      remove([for (var i = 1; i <= 1500; i++) i + 2000, 19]);
      add(20);
      add(21);
      await drain();
      expect((outbound.single['items'] as List).map((e) => (e as Map)['id']), [
        for (var i = 1; i <= 21; i++)
          if (i != 19) '$i',
      ]);
      expect(
        client.visibleMessage(10, 19)!.content.kind,
        TgContentKind.deleted,
      );
    },
  );

  test(
    'M30 deleting a preview outside the cache never promotes a stale row',
    () async {
      client.mods.deletedNotice = false;
      add(2);
      engine.emit({
        '@type': 'updateChatLastMessage',
        'chat_id': 10,
        'last_message': FakeTdEngine.message(id: 9000, chatId: 10),
      });
      await drain();
      expect(client.chats[10]!.lastMessage!.id, 9000);
      remove([for (var i = 1; i <= 512; i++) i + 1000, '9000']);
      await drain();
      expect(client.chats[10]!.lastMessage, isNull);
      expect(client.messagesOf(10).single.id, 2);
    },
  );

  test(
    'M30 malformed deletion IDs cannot alias live messages or chats',
    () async {
      client.mods.deletedNotice = false;
      for (final i in [1, 2, 3]) {
        add(i);
      }
      await drain();
      remove([1], chat: '010');
      remove(['0x2', ' 1', null, 0, 1 << 53, 3]);
      await drain();
      expect(client.messagesOf(10).map((m) => m.id), [1, 2]);
      expect(client.chats[10]!.lastMessage!.id, 2);
    },
  );

  test(
    'M30 a deletion notice drops quote, reaction and edit metadata',
    () async {
      final info = {
        'reply_info': {'@type': 'messageReplyInfo', 'reply_count': 2},
        'reactions': [
          {
            'type': {'@type': 'reactionTypeEmoji', 'emoji': '👍'},
            'total_count': 3,
            'is_chosen': true,
          },
        ],
      };
      add(1);
      final message = {
        ...FakeTdEngine.message(
          id: 2,
          chatId: 10,
          replyTo: {'@type': 'messageReplyToMessage', 'message_id': 1},
        ),
        'interaction_info': info,
        'edit_date': 123,
      };
      engine.emit({'@type': 'updateNewMessage', 'message': message});
      await drain();
      final original = client.visibleMessage(10, 2)!;
      expect(original.replyToId, 1);
      expect(original.reactions, isNotEmpty);
      expect(original.replyCount, 2);
      remove([2]);
      await drain();
      final notice = client.visibleMessage(10, 2)!;
      expect(notice.replyToId, isNull);
      expect(notice.reactions, isEmpty);
      expect(notice.myReactions, isEmpty);
      expect(notice.replyCount, -1);
      expect(notice.editedAt, isNull);
      expect(notice.content.kind, TgContentKind.deleted);
      engine.emit({
        '@type': 'updateMessageInteractionInfo',
        'chat_id': 10,
        'message_id': 2,
        'interaction_info': info,
      });
      engine.emit({
        '@type': 'updateMessageEdited',
        'chat_id': 10,
        'message_id': 2,
        'edit_date': 500,
      });
      engine.emit({'@type': 'updateNewMessage', 'message': message});
      engine.emit({
        '@type': 'updateChatLastMessage',
        'chat_id': 10,
        'last_message': message,
      });
      await drain();
      expect(client.visibleMessage(10, 2), same(notice));
      expect(client.chats[10]!.lastMessage, same(notice));
    },
  );

  test('M30 a malformed change cannot alias a live Telegram message', () async {
    add(1);
    await drain();
    final original = client.visibleMessage(10, 1);
    engine.emit({
      '@type': 'updateMessageContent',
      'chat_id': '010',
      'message_id': 1,
      'new_content': FakeTdEngine.message(
        id: 1,
        chatId: 10,
        text: 'replacement',
      )['content'],
    });
    engine.emit({
      '@type': 'updateMessageEdited',
      'chat_id': 10,
      'message_id': '0x1',
      'edit_date': 500,
    });
    await drain();
    expect(client.visibleMessage(10, 1), same(original));
  });

  test('M30 temporary removals and cache evictions retain messages', () async {
    add(1);
    await drain();
    final prior = client.visibleMessage(10, 1);
    remove([1], cached: true);
    remove([1], permanent: false);
    await drain();
    expect(client.visibleMessage(10, 1), same(prior));
  });
}
