import 'dart:io';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_inbox.dart';
import 'package:conest/src/telegram/telegram_list_actions.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_outbox.dart';
import 'package:conest/src/telegram/telegram_unread.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(2, 'Peer');
  }

  final edits = <Map<String, Object?>>[];
  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    if (request['@type'] == 'addChatToList' ||
        request['@type'] == 'toggleChatIsPinned' ||
        request['@type'] == 'toggleChatIsMarkedAsUnread') {
      edits.add(request);
      return {'@type': 'ok'};
    }
    return super.send(request, timeout: timeout);
  }
}

void main() {
  test('M30 first incoming requires exact descending marker', () {
    final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramUnread.native, mode == '1');
    TgMessage row(int id, {bool outgoing = false}) => TgMessage.parse(
      FakeTdEngine.message(id: id, chatId: 2, outgoing: outgoing),
    )!;
    final rows = [row(9), row(8), row(7, outgoing: true), row(5)];
    expect(TelegramUnread.plan(5, rows).index, 1);
    expect(TelegramUnread.plan(6, rows), TelegramUnread.missing);
    expect(TelegramUnread.plan(4, rows), TelegramUnread.older);
    expect(TelegramUnread.plan(9, rows), TelegramUnread.noIncoming);
    expect(TelegramUnread.plan(5, [...rows, row(5)]), TelegramUnread.invalid);
  });

  group('M30 list actions', () {
    late _Engine engine;
    late TelegramClient client;
    late TgChat chat;
    setUp(() async {
      engine = _Engine();
      client = TelegramClient(
        engine: engine,
        keys: const TelegramApiKeys(1, 'fake'),
        databaseKey: 'fake',
        databaseDirectory: 'unused',
        filesDirectory: 'unused',
      );
      addTearDown(client.dispose);
      await client.start();
      await Future<void>.delayed(Duration.zero);
      chat = client.chats[2]!;
    });

    bool current() => true;
    TelegramListActions action([String list = 'main']) =>
        TelegramListActions.prepare(client, chat, list)!;

    test(
      'M30 list receipt is an explicit single-use action on the exact preview',
      () async {
        engine.emit({
          '@type': 'updateChatReadInbox',
          'chat_id': 2,
          'last_read_inbox_message_id': 10,
          'unread_count': 2,
        });
        for (final id in [11, 12]) {
          engine.emit({
            '@type': 'updateNewMessage',
            'message': FakeTdEngine.message(id: id, chatId: 2),
          });
        }
        await Future<void>.delayed(Duration.zero);
        TelegramListActions shown(TgMessage? row) =>
            TelegramListActions.prepare(client, chat, 'main', displayed: row)!;
        final preview = chat.lastMessage!;
        final first = client.messagesOf(2).first;
        final receipts = engine.requests.where(
          (r) => r['@type'] == 'viewMessages',
        );
        Future<bool> read(TelegramListActions choice) =>
            choice.apply(TelegramListAction.markRead, stillCurrent: current);
        for (final invalid in [null, first, preview.copyWith()]) {
          final choice = shown(invalid);
          expect(choice.canMarkRead, isFalse);
          expect(await read(choice), isFalse);
        }
        final covered = shown(preview);
        expect(
          await covered.apply(
            TelegramListAction.markRead,
            stillCurrent: () => false,
          ),
          isFalse,
        );
        expect(receipts, isEmpty);
        final choice = shown(preview);
        expect(choice.canMarkRead, isTrue);
        expect(await read(choice), isTrue);
        expect(await read(choice), isFalse);
        expect(receipts.single['message_ids'], [12]);
        expect(chat.unread, 2);
        expect(chat.currentInboxMarker, 10);
        final pending = shown(preview);
        chat.unread = 1;
        expect(await read(pending), isFalse);
        expect(receipts, hasLength(1));
      },
    );

    test('direct read receipts follow exact outbox markers only', () async {
      final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) expect(TelegramReceipt.native, mode == '1');
      final sent = TgMessage.parse(
        FakeTdEngine.message(id: 8, chatId: 2, outgoing: true),
      )!;
      final incoming = TgMessage.parse(FakeTdEngine.message(id: 7, chatId: 2))!;
      expect(chat.receipt(sent), TelegramReceipt.sent);
      Future<void> read(Object marker, {Object peer = 2}) async {
        engine.emit({
          '@type': 'updateChatReadOutbox',
          'chat_id': peer,
          'last_read_outbox_message_id': marker,
        });
        await Future<void>.delayed(Duration.zero);
      }

      await read(8, peer: 3);
      await read(8, peer: '0x2');
      for (final marker in [-1, 0, 7, '0x8', 9007199254740992]) {
        await read(marker);
        expect(chat.receipt(sent), TelegramReceipt.sent);
      }
      await read('8');
      await read(0);
      expect(chat.receipt(sent), TelegramReceipt.read);
      expect(chat.receipt(incoming), TelegramReceipt.hidden);
      for (final state in [TgSendState.failed, TgSendState.sending]) {
        expect(
          chat.receipt(sent.copyWith(sendState: state)),
          TelegramReceipt.hidden,
        );
      }
      expect(
        chat.receipt(sent.copyWith(content: TgContent.deleted)),
        TelegramReceipt.hidden,
      );
      expect(chat.receipt(sent.copyWith(id: 9)), TelegramReceipt.sent);
      expect(chat.unread, 0);
      expect(
        engine.requests.where((r) => r['@type'] == 'viewMessages'),
        isEmpty,
      );
      final raw = engine.chats[2]!;
      final same = TgChat.parse(raw, selfUserId: 1, previous: chat)!;
      expect(same.receipt(sent), TelegramReceipt.read);
      final other = TgChat.parse(
        {
          ...raw,
          'type': {'@type': 'chatTypePrivate', 'user_id': 3},
        },
        selfUserId: 1,
        previous: chat,
      )!;
      expect(other.receipt(sent), TelegramReceipt.sent);
      for (final type in [
        {'@type': 'chatTypePrivate', 'user_id': 1},
        {'@type': 'chatTypeBasicGroup', 'basic_group_id': 2},
      ]) {
        final excluded = TgChat.parse({
          ...raw,
          'type': type,
          'last_read_outbox_message_id': 8,
        }, selfUserId: 1)!;
        expect(excluded.receipt(sent), TelegramReceipt.hidden);
      }
      expect(
        TgChat.parse({
          ...raw,
          'last_read_outbox_message_id': 8,
        }, selfUserId: 1)!.receipt(sent),
        TelegramReceipt.read,
      );
    });

    test(
      'M30 scoped unread activity never clears unrelated counters or sends receipts',
      () async {
        final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
        if (mode != null) expect(TelegramActivity.native, mode == '1');
        final first = action();
        expect(
          await first.apply(
            TelegramListAction.toggleUnread,
            stillCurrent: current,
          ),
          isTrue,
        );
        expect(chat.markedUnread, isFalse);
        expect(engine.edits.single, {
          '@type': 'toggleChatIsMarkedAsUnread',
          'chat_id': 2,
          'is_marked_as_unread': true,
        });
        final stale = action();
        void update(String type, Map<String, Object?> fields) {
          engine.emit({'@type': type, 'chat_id': 2, ...fields});
        }

        update('updateChatIsMarkedAsUnread', {'is_marked_as_unread': true});
        update('updateChatUnreadMentionCount', {'unread_mention_count': 4});
        update('updateChatUnreadReactionCount', {'unread_reaction_count': 12});
        update('updateMessageMentionRead', {
          'message_id': 9,
          'unread_mention_count': 3,
          'unread_reaction_count': 0,
        });
        update('updateMessageUnreadReactions', {
          'message_id': 8,
          'unread_reaction_count': 7,
          'is_marked_as_unread': false,
        });
        update('updateChatUnreadReactionCount', {
          'chat_id': '0x2',
          'unread_reaction_count': 0,
        });
        update('updateMessageMentionRead', {
          'message_id': 0,
          'unread_mention_count': 0,
        });
        update('updateChatUnreadReactionCount', {
          'unread_reaction_count': 1 << 31,
        });
        update('updateChatIsMarkedAsUnread', {'is_marked_as_unread': 0});
        await Future<void>.delayed(Duration.zero);
        expect(chat.markedUnread, isTrue);
        expect(chat.unread, 0);
        expect(chat.unreadMentions, 3);
        expect(chat.unreadReactions, 7);
        expect(
          await stale.apply(
            TelegramListAction.toggleUnread,
            stillCurrent: current,
          ),
          isFalse,
        );
        expect(
          await action().apply(
            TelegramListAction.toggleUnread,
            stillCurrent: current,
          ),
          isTrue,
        );
        expect(engine.edits.last['is_marked_as_unread'], isFalse);
        expect(chat.markedUnread, isTrue);
        final raw = engine.chats[2]!;
        final next = TgChat.parse(
          {...raw, 'unread_mention_count': 0},
          selfUserId: 1,
          previous: chat,
        )!;
        expect(next.markedUnread, isTrue);
        expect(next.unreadMentions, 0);
        expect(next.unreadReactions, 7);
        final replaced = TgChat.parse(
          {
            ...raw,
            'type': {'@type': 'chatTypePrivate', 'user_id': 3},
          },
          selfUserId: 1,
          previous: chat,
        )!;
        expect(replaced.markedUnread, isFalse);
        expect(replaced.unreadMentions, 0);
        expect(replaced.unreadReactions, 0);
        expect(
          engine.requests.where((r) => r['@type'] == 'viewMessages'),
          isEmpty,
        );
      },
    );

    test('archive and restore wait for server position updates', () async {
      final archive = action();
      expect(
        await archive.apply(TelegramListAction.move, stillCurrent: current),
        isTrue,
      );
      expect(
        await archive.apply(TelegramListAction.move, stillCurrent: current),
        isFalse,
      );
      expect(engine.edits.single, {
        '@type': 'addChatToList',
        'chat_id': 2,
        'chat_list': {'@type': 'chatListArchive'},
      });
      expect(chat.orders.containsKey('main'), isTrue);
      for (final list in ['main', 'archive']) {
        engine.emit({
          '@type': 'updateChatPosition',
          'chat_id': 2,
          'position': {
            'list': TgChat.listJson(list),
            'order': list == 'main' ? 0 : 91,
            'is_pinned': true,
          },
        });
      }
      await Future<void>.delayed(Duration.zero);
      expect(chat.pinned, isFalse);
      expect(chat.pinnedIn('archive'), isTrue);
      expect(
        await action(
          'archive',
        ).apply(TelegramListAction.move, stillCurrent: current),
        isTrue,
      );
      expect(engine.edits.last['chat_list'], {'@type': 'chatListMain'});
    });

    test(
      'folder pin uses the right list and never follows a replacement',
      () async {
        final folder = TgFolder(17, 'Projects');
        client.folders = [folder];
        chat.applyPosition({
          'list': TgChat.listJson(folder.key, folder: folder),
          'order': 9,
          'is_pinned': true,
        });
        expect(chat.pinned, isFalse);
        expect(
          await action(
            folder.key,
          ).apply(TelegramListAction.togglePin, stillCurrent: current),
          isTrue,
        );
        expect(engine.edits.single, {
          '@type': 'toggleChatIsPinned',
          'chat_id': 2,
          'chat_list': {'@type': 'chatListFolder', 'chat_folder_id': 17},
          'is_pinned': false,
        });
        final stale = action(folder.key);
        client.folders = [TgFolder(17, 'Different')];
        expect(
          await stale.apply(
            TelegramListAction.togglePin,
            stillCurrent: current,
          ),
          isFalse,
        );
        expect(engine.edits, hasLength(1));
      },
    );

    test('retired or changed rows cannot mutate another login', () async {
      final pinned = action();
      chat.pinned = true;
      expect(
        await pinned.apply(TelegramListAction.togglePin, stillCurrent: current),
        isFalse,
      );
      final stale = action();
      client.retireSession();
      expect(
        await stale.apply(TelegramListAction.move, stillCurrent: current),
        isFalse,
      );
      expect(engine.edits, isEmpty);
    });
  });
}
