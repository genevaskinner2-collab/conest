import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conest/src/telegram/td_engine.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_mods.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

const _keys = TelegramApiKeys(424242, 'abcdef0123456789abcdef0123456789');
final _dbKey = base64.encode(List.generate(32, (i) => i));

Future<void> pump([int ms = 20]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

Future<void> until(bool Function() done) async {
  for (var i = 0; i < 200 && !done(); i++) {
    await pump(5);
  }
  expect(done(), isTrue);
}

Future<TelegramClient> startClient(
  FakeTdEngine engine, {
  TelegramMods? mods,
}) async {
  final client = TelegramClient(
    engine: engine,
    keys: _keys,
    databaseDirectory: '/tmp/fake/db',
    filesDirectory: '/tmp/fake/files',
    databaseKey: _dbKey,
    mods: mods,
  );
  addTearDown(client.dispose);
  await client.start();
  return client;
}

class _DelayedStartupEngine extends FakeTdEngine {
  _DelayedStartupEngine(this.target) : super(loggedIn: true);

  final String target;
  final entered = Completer<void>();
  final release = Completer<void>();
  int get loads => requests.where((r) => r['@type'] == 'loadChats').length;

  void transition(String state) => emit({
    '@type': 'updateAuthorizationState',
    'authorization_state': {'@type': state},
  });

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final result = await super.send(request, timeout: timeout);
    if (request['@type'] == target && !entered.isCompleted) {
      entered.complete();
      await release.future;
      if (target == 'getMe') return {...result, 'id': 42};
    }
    return result;
  }
}

class _SwitchingActorEngine extends FakeTdEngine {
  _SwitchingActorEngine() : super(loggedIn: true);
  int? nextActor;
  final waiting = Completer<void>();
  final resume = Completer<void>();

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final answer = await super.send(request, timeout: timeout);
    if (request['@type'] != 'getMe' || nextActor == null) return answer;
    waiting.complete();
    await resume.future;
    return {...answer, 'id': nextActor};
  }
}

class _EarlierEngine extends FakeTdEngine {
  _EarlierEngine() : super(loggedIn: true);
  Map<String, dynamic>? historyAnswer;
  List<Object?>? overrideRows;
  bool hold = false;
  final entered = Completer<void>();
  final release = Completer<void>();
  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final result = await super.send(request, timeout: timeout);
    if (request['@type'] == 'getChatHistory') {
      if (hold) {
        entered.complete();
        await release.future;
      }
      if (historyAnswer != null) return historyAnswer!;
      if (overrideRows != null) return {...result, 'messages': overrideRows};
    }
    return result;
  }
}

class _HeldUnreadEngine extends FakeTdEngine {
  _HeldUnreadEngine() : super(loggedIn: true);
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final result = await super.send(request, timeout: timeout);
    if (request['@type'] == 'getChatHistory') {
      entered.complete();
      await release.future;
    }
    return result;
  }
}

class _MalformedUnreadEngine extends FakeTdEngine {
  _MalformedUnreadEngine(this.mode) : super(loggedIn: true);
  final String mode;

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final result = await super.send(request, timeout: timeout);
    if (request['@type'] != 'getChatHistory') return result;
    final rows = [
      for (final row in result['messages'] as List)
        Map<String, dynamic>.from(row as Map),
    ];
    if (mode == 'direction') rows.first.remove('is_outgoing');
    if (mode == 'hex') rows.first['id'] = '0x65';
    if (mode == 'foreign') rows.first['chat_id'] = 999;
    if (mode == 'order') return {...result, 'messages': rows.reversed.toList()};
    return {...result, 'messages': rows};
  }
}

class _UnreadContinuationEngine extends _SwitchingActorEngine {
  _UnreadContinuationEngine({this.mode, this.holdOlder = false});

  final String? mode;
  final bool holdOlder;
  final olderEntered = Completer<void>();
  final releaseOlder = Completer<void>();

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final result = await super.send(request, timeout: timeout);
    final from = request['from_message_id'];
    if (request['@type'] != 'getChatHistory' || from == 0) return result;
    if (!olderEntered.isCompleted) olderEntered.complete();
    if (holdOlder) await releaseOlder.future;
    if (mode == 'offline') throw const TdError(503, 'offline');
    if (mode == 'timeout') throw const TdError(0, 'getChatHistory timed out');

    final rows = result['messages'] as List;
    final cursor = (history[request['chat_id']]!).singleWhere(
      (row) => row['id'] == from,
    );
    return {
      ...result,
      'messages': switch (mode) {
        'inclusive' => [cursor, ...rows.take((request['limit'] as int) - 1)],
        'overlap' => [
          FakeTdEngine.message(id: (from as int) + 1, chatId: 10),
          ...rows,
        ],
        'stalled' => [cursor],
        'foreign' => [
          FakeTdEngine.message(id: (from as int) - 1, chatId: 11),
          ...rows.skip(1),
        ],
        _ => rows,
      },
    };
  }
}

void _seedUnreadHistory(FakeTdEngine engine, int count) {
  final chat = engine.addChat(
    10,
    'Group',
    type: 'group',
    unread: count - 2,
    messages: [
      for (var id = 100; id < 100 + count; id++)
        FakeTdEngine.message(
          id: id,
          chatId: 10,
          text: 'message $id',
          outgoing: id == 101,
        ),
    ],
  );
  chat['last_read_inbox_message_id'] = 100;
}

/// A signed-in client with two chats loaded.
Future<(TelegramClient, FakeTdEngine)> signedIn({
  TelegramMods? mods,
  void Function(FakeTdEngine engine)? seed,
}) async {
  final engine = FakeTdEngine(loggedIn: true);
  engine.addChat(
    10,
    'Alice',
    order: 300,
    unread: 2,
    messages: [
      FakeTdEngine.message(id: 100, chatId: 10, text: 'one'),
      FakeTdEngine.message(id: 101, chatId: 10, text: 'two', sender: 3),
      FakeTdEngine.message(
        id: 102,
        chatId: 10,
        text: 'mine',
        outgoing: true,
        sender: 1,
      ),
    ],
  );
  engine.addChat(11, 'News', type: 'channel', order: 200);
  engine.addChat(1, '', userId: 1, order: 100);
  seed?.call(engine);
  final client = await startClient(engine, mods: mods);
  await until(() => client.auth == TgAuth.ready && client.chats.length >= 3);
  return (client, engine);
}

void main() {
  group('keys', () {
    test('come only from complete, well-formed build defines', () {
      expect(TelegramApiKeys.parse('', ''), isNull);
      expect(TelegramApiKeys.parse('123', ''), isNull);
      expect(TelegramApiKeys.parse('0', 'a' * 32), isNull);
      expect(TelegramApiKeys.parse('0x123', 'a' * 32), isNull);
      expect(TelegramApiKeys.parse('+123', 'a' * 32), isNull);
      expect(TelegramApiKeys.parse('2147483648', 'a' * 32), isNull);
      expect(TelegramApiKeys.parse('2147483647', 'a' * 32)?.apiId, 2147483647);
      expect(TelegramApiKeys.parse('123', 'xyz'), isNull);
      expect(TelegramApiKeys.parse('123', 'A' * 32), isNull);
      expect(TelegramApiKeys.parse('123', 'a' * 32)?.apiId, 123);
      // No keys are compiled into the test build.
      expect(TelegramApiKeys.fromEnvironment(), isNull);
    });
  });

  group('sign-in', () {
    for (final event in ['closed', 'replaced', 'disposed', 'archive']) {
      test(
        'Telegram retired startup ignores delayed result after $event',
        () async {
          final engine = _DelayedStartupEngine(
            event == 'archive' ? 'loadChats' : 'getMe',
          );
          final client = TelegramClient(
            engine: engine,
            keys: _keys,
            databaseDirectory: '/tmp/fake/db',
            filesDirectory: '/tmp/fake/files',
            databaseKey: _dbKey,
          );
          if (event != 'disposed') addTearDown(client.dispose);
          await client.start();
          await engine.entered.future;
          if (event == 'disposed') {
            client.dispose();
          } else {
            engine.transition('authorizationStateClosed');
            await until(() => client.auth == TgAuth.loggedOut);
            if (event == 'replaced') {
              engine.transition('authorizationStateReady');
              await until(
                () => client.selfUserId == engine.selfId && engine.loads == 2,
              );
            }
          }
          final before = engine.loads;
          var notifications = 0;
          if (event != 'disposed') client.addListener(() => notifications++);
          engine.release.complete();
          await Future<void>.delayed(Duration.zero);
          expect(client.userNames.containsKey(42), isFalse);
          expect(client.selfUserId, event == 'replaced' ? engine.selfId : 0);
          expect(engine.loads, before);
          expect(notifications, 0);
        },
      );
    }

    for (final sameActor in [false, true]) {
      test('Telegram cache waits for the current actor, same=$sameActor', () async {
        final engine = _SwitchingActorEngine();
        engine.addChat(10, 'Previous', messages: [
          FakeTdEngine.message(id: 1, chatId: 10, text: 'cached'),
        ]);
        final client = await startClient(engine);
        await until(() => client.chats.isNotEmpty && client.folders.isNotEmpty);
        await client.openChat(10);
        await client.loadOlder(10);
        client.botUsers.add(1234);
        expect(client.historyComplete(10), isTrue);
        engine.nextActor = sameActor ? engine.selfId : 22;
        for (final state in [
          'authorizationStateLoggingOut',
          'authorizationStateReady',
        ]) {
          engine.emit({
            '@type': 'updateAuthorizationState',
            'authorization_state': {'@type': state},
          });
        }
        await engine.waiting.future;
        expect(client.chatList(), isEmpty);
        expect(client.selfName, isEmpty);
        expect(client.messagesOf(10), isEmpty);
        engine.resume.complete();
        await until(() => client.bridgeLogin != null);
        expect(client.selfUserId, engine.nextActor);
        expect(client.botUsers.contains(1234), sameActor);
        expect(client.folders.isNotEmpty, sameActor);
        expect(client.historyComplete(10), sameActor);
        expect(client.chats.containsKey(10), sameActor);
        if (!sameActor) {
          engine.emit({
            '@type': 'updateNewChat',
            'chat': engine.addChat(10, 'Current', messages: [
              FakeTdEngine.message(id: 2, chatId: 10, text: 'current'),
            ]),
          });
          await until(() => client.chats.containsKey(10));
        }
        await client.openChat(10);
        expect(client.messagesOf(10).single.content.text,
            sameActor ? 'cached' : 'current');
      });
    }

    test('Telegram own name proof tracks the current login and name', () async {
      final (client, engine) = await signedIn();
      final first = client.ownNameRevision;
      expect(first, isNotNull);
      expect(client.selfName, 'Me Self');
      Future<void> rename(int id, String name) async {
        engine.emit({
          '@type': 'updateUser',
          'user': {'@type': 'user', 'id': id, 'first_name': name},
        });
        await Future<void>.delayed(Duration.zero);
      }

      await rename(2, 'Other');
      await rename(engine.selfId, 'Me Self');
      expect(client.ownNameRevision, same(first));
      await rename(engine.selfId, 'Changed');
      expect(client.selfName, 'Changed');
      expect(client.ownNameRevision, isNotNull);
      expect(client.ownNameRevision, isNot(same(first)));
      await rename(engine.selfId, 'Me Self');
      expect(client.ownNameRevision, isNot(same(first)));
      await rename(engine.selfId, '   ');
      expect(client.ownNameRevision, isNull);
      await rename(engine.selfId, 'Current');
      expect(client.ownNameRevision, isNotNull);
      await client.close();
      expect(client.ownNameRevision, isNull);
    });

    test('Telegram own name needs getMe from this ready transition', () async {
      final engine = _DelayedStartupEngine('getMe');
      final client = await startClient(engine);
      await engine.entered.future;
      expect(client.ownNameRevision, isNull);
      engine.transition('authorizationStateReady');
      await until(() => client.ownNameRevision != null);
      final current = client.ownNameRevision;
      engine.release.complete();
      await Future<void>.delayed(Duration.zero);
      expect(client.ownNameRevision, same(current));
      expect(client.selfUserId, engine.selfId);
      engine.transition('authorizationStateLoggingOut');
      await until(() => client.auth == TgAuth.loggedOut);
      expect(client.ownNameRevision, isNull);
      engine.transition('authorizationStateReady');
      await until(() => client.ownNameRevision != null);
      expect(client.ownNameRevision, isNot(same(current)));
    });

    test('phone, code, then the 2FA password', () async {
      final engine = FakeTdEngine(password: 'secret');
      final client = await startClient(engine);
      await until(() => client.auth == TgAuth.waitPhone);
      // TDLib gets Conest's own keys, an encrypted database and no secret
      // chats; the app calls itself unofficial.
      final params = engine.setParameters!;
      expect(params['api_id'], 424242);
      expect(params['api_hash'], _keys.apiHash);
      expect(params['database_encryption_key'], _dbKey);
      expect(params['use_secret_chats'], false);
      expect(params['use_test_dc'], false);
      expect(params['device_model'], contains('unofficial'));

      await expectLater(client.submitPhone('12'), throwsA(isA<TdError>()));
      expect(client.authError, 'PHONE_NUMBER_INVALID');
      await client.submitPhone(' +15550001 ');
      await until(() => client.auth == TgAuth.waitCode);
      expect(client.authError, isNull);
      await expectLater(client.submitCode('00000'), throwsA(isA<TdError>()));
      expect(client.authError, 'PHONE_CODE_INVALID');
      expect(client.auth, TgAuth.waitCode);
      await client.submitCode('12345');
      await until(() => client.auth == TgAuth.waitPassword);
      await expectLater(client.submitPassword('nope'), throwsA(isA<TdError>()));
      await client.submitPassword('secret');
      await until(() => client.auth == TgAuth.ready);
      expect(client.selfUserId, 1);
    });

    test('a number without an account is not signed up', () async {
      final engine = FakeTdEngine();
      final client = await startClient(engine);
      await until(() => client.auth == TgAuth.waitPhone);
      await client.submitPhone('+15559999');
      await client.submitCode('12345');
      await until(() => client.auth == TgAuth.noAccount);
      // Only log-in calls were ever made: no registration request exists.
      expect(
        engine.requests.map((r) => r['@type']),
        isNot(contains('registerUser')),
      );
    });

    test('a QR code can be shown for another Telegram app to scan', () async {
      final engine = FakeTdEngine();
      final client = await startClient(engine);
      await until(() => client.auth == TgAuth.waitPhone);
      await client.requestQrLogin();
      await until(() => client.auth == TgAuth.waitQr);
      expect(client.qrLink, 'tg://login?token=FAKE');
    });

    test('a restored database goes straight to ready', () async {
      final (client, engine) = await signedIn();
      expect(client.auth, TgAuth.ready);
      expect(
        engine.requests.map((r) => r['@type']),
        isNot(contains('setAuthenticationPhoneNumber')),
      );
    });

    test('logging out clears what was loaded', () async {
      final (client, _) = await signedIn();
      await client.logOut();
      await until(() => client.auth == TgAuth.loggedOut);
      expect(client.chats, isEmpty);
    });
  });

  group('chats', () {
    for (final scenario in [
      'edit',
      'notice',
      'remove',
      'outgoing',
      'replacement',
    ]) {
      test('unopened Telegram preview follows $scenario', () async {
        final mods = TelegramMods()..deletedNotice = scenario != 'remove';
        final (client, engine) = await signedIn(
          mods: mods,
          seed: (fake) => fake.addChat(
            -42,
            'Group',
            type: 'group',
            unread: 2,
            messages: [
              FakeTdEngine.message(
                id: 713,
                chatId: -42,
                text: 'Original',
                outgoing: scenario == 'outgoing',
              ),
            ],
          ),
        );
        await until(() => client.chats[-42] != null);
        final chat = client.chats[-42]!;
        final before = chat.lastMessage!;
        final requests = engine.requests.length;
        expect(client.messagesOf(-42), isEmpty);
        var changes = 0;
        client.addListener(() => changes++);
        void remove({bool permanent = true, bool cached = false}) =>
            engine.emit({
              '@type': 'updateDeleteMessages',
              'chat_id': -42,
              'message_ids': [713],
              'is_permanent': permanent,
              'from_cache': cached,
            });
        void edit(int chat, int id) => engine.emit({
          '@type': 'updateMessageContent',
          'chat_id': chat,
          'message_id': id,
          'new_content': FakeTdEngine.message(
            id: id,
            chatId: chat,
            text: 'Edited',
          )['content'],
        });
        edit(10, 713);
        edit(-42, 714);
        remove(permanent: false);
        remove(cached: true);
        await pump(0);
        expect(chat.lastMessage, same(before));
        expect(changes, 0);
        if (scenario == 'replacement') {
          engine.emit({
            '@type': 'updateChatLastMessage',
            'chat_id': -42,
            'last_message': FakeTdEngine.message(
              id: 715,
              chatId: -42,
              text: 'New',
            ),
          });
        }
        if (scenario != 'edit') remove();
        edit(-42, 713);
        await pump(0);
        expect(changes, 1);
        switch (scenario) {
          case 'edit':
            expect(chat.lastMessage!.content.text, 'Edited');
          case 'notice':
            expect(chat.lastMessage!.content.kind, TgContentKind.deleted);
            expect(chat.lastMessage!.content.text, isEmpty);
          case 'replacement':
            expect(chat.lastMessage!.content.text, 'New');
          default:
            expect(chat.lastMessage, isNull);
        }
        expect(chat.unread, 2);
        expect(client.messagesOf(-42), isEmpty);
        expect(engine.requests, hasLength(requests));
      });
    }

    test('invalid edit date cannot change a cached Telegram row', () async {
      final (client, engine) = await signedIn();
      await client.openChat(10);
      final before = client.visibleMessage(10, 101)!;
      engine.emit({
        '@type': 'updateMessageEdited',
        'chat_id': 10,
        'message_id': 101,
        'edit_date': 8640000000001,
      });
      await pump(0);
      expect(client.visibleMessage(10, 101), same(before));
      engine.emit({
        '@type': 'updateMessageEdited',
        'chat_id': 10,
        'message_id': 101,
        'edit_date': 123,
      });
      await pump(0);
      expect(client.visibleMessage(10, 101)!.editedAt!.millisecondsSinceEpoch, 123000);
    });

    test('later content cannot restore a deleted Telegram notice', () async {
      final (client, engine) = await signedIn();
      await client.openChat(10);
      engine.emit({
        '@type': 'updateDeleteMessages',
        'chat_id': 10,
        'message_ids': [101],
        'is_permanent': true,
      });
      engine.emit({
        '@type': 'updateMessageContent',
        'chat_id': 10,
        'message_id': 101,
        'new_content': FakeTdEngine.message(
          id: 101,
          chatId: 10,
          text: 'Late',
        )['content'],
      });
      await pump(0);
      final row = client.visibleMessage(10, 101)!;
      expect(row.content.kind, TgContentKind.deleted);
      expect(row.content.text, isEmpty);
      expect(client.chats[10]!.lastMessage!.id, 102);
    });

    for (final scenario in ['confirmed', 'between', 'newer', 'other chat']) {
      test('Telegram temporary preview handles $scenario', () async {
        final (client, engine) = await signedIn();
        final chat = client.chats[10]!;
        engine.emit({
          '@type': 'updateNewMessage',
          'message': {
            ...FakeTdEngine.message(
              id: 9000,
              chatId: 10,
              text: 'Pending',
              outgoing: true,
              sender: 1,
            ),
            'sending_state': {'@type': 'messageSendingStatePending'},
          },
        });
        if (scenario == 'between' || scenario == 'newer') {
          engine.emit({
            '@type': 'updateNewMessage',
            'message': FakeTdEngine.message(
              id: scenario == 'between' ? 8000 : 9500,
              chatId: 10,
              text: 'Incoming',
            ),
          });
        }
        await pump(0);
        final old = chat.lastMessage!;
        if (scenario != 'newer') {
          expect(old.sendState, TgSendState.sending);
        }
        final confirmed = {
          '@type': 'updateMessageSendSucceeded',
          'old_message_id': 9000,
          'message': FakeTdEngine.message(
            id: 1000,
            chatId: scenario == 'other chat' ? 11 : 10,
            text: 'Sent',
            outgoing: true,
            sender: 1,
          ),
        };
        engine.emit(confirmed);
        await pump(0);
        final tail = chat.lastMessage!;
        expect(tail, same(client.messagesOf(10).last));
        expect(tail.content.text, switch (scenario) {
          'confirmed' => 'Sent',
          'other chat' => 'Pending',
          _ => 'Incoming',
        });
        engine.emit(confirmed);
        await pump(0);
        expect(chat.lastMessage!.id, tail.id);
        expect(chat.unread, 2);
      });
    }

    test('failed outgoing preview updates without opening history', () async {
      final (client, engine) = await signedIn();
      final chat = client.chats[10]!;
      engine.emit({
        '@type': 'updateChatLastMessage',
        'chat_id': 10,
        'last_message': {
          ...FakeTdEngine.message(
            id: 9000,
            chatId: 10,
            text: 'Pending',
            outgoing: true,
            sender: 1,
          ),
          'sending_state': {'@type': 'messageSendingStatePending'},
        },
      });
      await pump(0);
      expect(client.messagesOf(10), isEmpty);
      expect(chat.lastMessage!.sendState, TgSendState.sending);
      final requests = engine.requests.length;
      void fail(int chatId, int id) => engine.emit({
        '@type': 'updateMessageSendFailed',
        'chat_id': chatId,
        'old_message_id': id,
        'message': {
          ...FakeTdEngine.message(
            id: id,
            chatId: chatId,
            outgoing: true,
            sender: 1,
          ),
          'sending_state': {'@type': 'messageSendingStateFailed'},
        },
      });
      fail(11, 9000);
      fail(10, 8999);
      engine.emit({
        '@type': 'updateMessageSendFailed',
        'chat_id': 10,
        'old_message_id': 9000,
        'message': FakeTdEngine.message(
          id: 9000,
          chatId: 11,
          outgoing: true,
          sender: 1,
        ),
      });
      await pump(0);
      expect(chat.lastMessage!.sendState, TgSendState.sending);
      fail(10, 9000);
      await pump(0);
      expect(chat.lastMessage!.sendState, TgSendState.failed);
      expect(client.messagesOf(10), isEmpty);
      expect(engine.requests, hasLength(requests));
      final failed = chat.lastMessage;
      fail(10, 9000);
      await pump(0);
      expect(chat.lastMessage, same(failed));
      engine.emit({
        '@type': 'updateChatLastMessage',
        'chat_id': 10,
        'last_message': FakeTdEngine.message(
          id: 9000,
          chatId: 10,
          text: 'Sent',
          outgoing: true,
          sender: 1,
        ),
      });
      await pump(0);
      final sent = chat.lastMessage;
      fail(10, 9000);
      await pump(0);
      expect(chat.lastMessage, same(sent));
      expect(chat.lastMessage!.sendState, TgSendState.sent);
      engine.emit({
        '@type': 'updateChatLastMessage',
        'chat_id': 10,
        'last_message': {
          ...FakeTdEngine.message(id: 9000, chatId: 10, text: 'Pending', outgoing: true, sender: 1),
          'sending_state': {'@type': 'messageSendingStatePending'},
        },
      });
      await pump(0);
      final beforeChallenge = chat.lastMessage;
      engine.emit({
        '@type': 'updateAuthorizationState',
        'authorization_state': {'@type': 'authorizationStateWaitCode'},
      });
      fail(10, 9000);
      await pump(0);
      expect(chat.lastMessage, same(beforeChallenge));
    });

    test('lists come newest first, with Saved Messages and folders', () async {
      final (client, _) = await signedIn();
      expect(client.chatList().map((c) => c.title), [
        'Alice',
        'News',
        'Saved Messages',
      ]);
      expect(client.chats[1]!.kind, TgChatKind.saved);
      expect(client.chats[11]!.kind, TgChatKind.channel);
      expect(client.chats[11]!.canPost, isFalse);
      expect(client.chats[10]!.unread, 2);
      expect(client.folders.single.title, 'Work');
    });

    test('opening a chat loads history, then older pages', () async {
      final (client, _) = await signedIn(
        seed: (engine) {
          engine.addChat(
            12,
            'Long',
            order: 50,
            messages: [
              for (var i = 1; i <= 120; i++)
                FakeTdEngine.message(id: i, chatId: 12, text: 'm$i'),
            ],
          );
        },
      );
      await until(() => client.chats.containsKey(12));
      await client.openChat(12);
      expect(client.messagesOf(12).length, 50);
      expect(client.messagesOf(12).last.content.text, 'm120');
      await client.loadOlder(12);
      await client.loadOlder(12);
      expect(client.messagesOf(12).length, 120);
      expect(client.messagesOf(12).first.content.text, 'm1');
      expect(client.historyComplete(12), isFalse);
      await client.loadOlder(12);
      expect(client.historyComplete(12), isTrue);
    });

    test('a chat keeps only a bounded number of messages', () async {
      final (client, _) = await signedIn(
        seed: (engine) {
          engine.addChat(12, 'Long', order: 50);
        },
      );
      await until(() => client.chats.containsKey(12));
      for (var i = 1; i <= maxTelegramMessagesPerChat + 50; i++) {
        client.engine is FakeTdEngine
            ? (client.engine as FakeTdEngine).emit({
                '@type': 'updateNewMessage',
                'message': FakeTdEngine.message(id: i, chatId: 12),
              })
            : null;
      }
      await until(() => (client.messagesOf(12).lastOrNull?.id ?? 0) > 400);
      expect(client.messagesOf(12).length, maxTelegramMessagesPerChat);
    });

    test('only a bounded number of chats is kept', () async {
      final (client, engine) = await signedIn();
      for (var i = 0; i < maxTelegramChats + 20; i++) {
        engine.emit({
          '@type': 'updateNewChat',
          'chat': engine.addChat(5000 + i, 'c$i', order: 1000 + i),
        });
      }
      await until(() => client.chats.containsKey(5000 + maxTelegramChats + 19));
      expect(client.chats.length, maxTelegramChats);
    });

    test(
      'Telegram permission updates can withdraw but never grant posting',
      () async {
        final (client, engine) = await signedIn();
        Future<void> permission(int id, Object allowed) async {
          engine.emit({
            '@type': 'updateChatPermissions',
            'chat_id': id,
            'permissions': {'can_send_basic_messages': allowed},
          });
          await Future<void>.delayed(Duration.zero);
        }

        expect(client.chats[10]!.canPost, isTrue);
        await permission(11, true);
        expect(client.chats[11]!.canPost, isFalse);
        await permission(10, 'false');
        expect(client.chats[10]!.canPost, isTrue);
        await permission(10, false);
        expect(client.chats[10]!.canPost, isFalse);
        await permission(10, true);
        expect(client.chats[10]!.canPost, isFalse);
        expect(client.chats[1]!.canPost, isTrue);
        engine.emit({
          '@type': 'updateNewChat',
          'chat': engine.addChat(10, 'Fresh'),
        });
        await until(() => client.chats[10]!.title == 'Fresh');
        expect(client.chats[10]!.canPost, isTrue);
      },
    );

    test('Telegram inbox updates retain only valid current counts', () async {
      final (client, engine) = await signedIn();
      Future<void> read(Object? marker, Object count, int expected) async {
        engine.emit({
          '@type': 'updateChatReadInbox',
          'chat_id': 10,
          'last_read_inbox_message_id': marker,
          'unread_count': count,
        });
        await Future<void>.delayed(Duration.zero);
        expect(client.chats[10]!.unread, expected, reason: 'marker $marker');
      }

      await read('100', 3, 3);
      await read(99, 9, 3);
      await read(100, 4, 4);
      await read(101, -1, 4);
      await read(101, 'oops', 4);
      await read(100, 5, 5);
      await read('0x100', 8, 5);
      await read(null, 0, 5);
      await read(-1, 0, 5);
      await read(102, 0, 0);
      var markerNotifications = 0;
      void changed() => markerNotifications++;
      client.addListener(changed);
      await read(103, 0, 0);
      client.removeListener(changed);
      expect(markerNotifications, 1);
      await read(102, 2, 0);
      expect(client.chats[11]!.unread, 0);
      expect(
        engine.requests.where((r) => r['@type'] == 'viewMessages'),
        isEmpty,
      );
    });

    test(
      'first unread requires the exact marker inside returned history',
      () async {
        final (client, engine) = await signedIn();
        engine.emit({
          '@type': 'updateChatReadInbox',
          'chat_id': 10,
          'last_read_inbox_message_id': 100,
          'unread_count': 2,
        });
        await Future<void>.delayed(Duration.zero);
        var publications = 0;
        void published() => publications++;
        client.addListener(published);
        await client.openChat(10, captureUnread: true);
        client.removeListener(published);
        expect(publications, 1);
        expect(client.firstUnreadAnchor(10), 101);
        engine.emit({
          '@type': 'updateChatReadInbox',
          'chat_id': 10,
          'last_read_inbox_message_id': 101,
          'unread_count': 2,
        });
        await Future<void>.delayed(Duration.zero);
        expect(client.firstUnreadAnchor(10), isNull);
        await client.openChat(10, captureUnread: true);
        expect(client.firstUnreadAnchor(10), isNull);
        engine.emit({
          '@type': 'updateChatReadInbox',
          'chat_id': 10,
          'last_read_inbox_message_id': 99,
          'unread_count': 2,
        });
        await Future<void>.delayed(Duration.zero);
        expect(client.firstUnreadAnchor(10), isNull);
      },
    );

    for (final count in [50, 51, 100, 101]) {
      test(
        'restored first unread respects the lookback limit of $count rows',
        () async {
          final engine = _UnreadContinuationEngine(mode: 'inclusive');
          _seedUnreadHistory(engine, count);
          final client = await startClient(engine);
          await until(
            () => client.auth == TgAuth.ready && client.chats.containsKey(10),
          );
          expect(await client.openChat(10, captureUnread: true), count <= 100);
          expect(client.firstUnreadAnchor(10), count <= 100 ? 102 : null);
          expect(client.messagesOf(10), hasLength(count <= 100 ? count : 50));
          final requests = engine.requests.where(
            (r) => r['@type'] == 'getChatHistory',
          );
          expect(requests.map((r) => r['from_message_id']), [
            0,
            if (count > 50) count + 50,
          ]);
          expect(requests.map((r) => r['limit']), [50, if (count > 50) 51]);
        },
      );
    }

    test('first unread works with a non-overlapping older page', () async {
      final engine = _UnreadContinuationEngine();
      _seedUnreadHistory(engine, 100);
      final client = await startClient(engine);
      await until(() => client.chats.containsKey(10));

      expect(await client.openChat(10, captureUnread: true), isTrue);
      expect(client.firstUnreadAnchor(10), 102);
      expect(
        client.messagesOf(10).map((row) => row.id),
        List.generate(100, (i) => 100 + i),
      );
    });

    for (final mode in [
      'overlap',
      'stalled',
      'foreign',
      'offline',
      'timeout',
    ]) {
      test('unread continuation preserves the latest page on $mode', () async {
        final engine = _UnreadContinuationEngine(mode: mode);
        _seedUnreadHistory(engine, 51);
        final client = await startClient(engine);
        await until(() => client.chats.containsKey(10));

        expect(await client.openChat(10, captureUnread: true), isFalse);
        expect(engine.olderEntered.isCompleted, isTrue);
        expect(client.firstUnreadAnchor(10), isNull);
        expect(
          client.messagesOf(10).map((row) => row.id),
          List.generate(50, (i) => 101 + i),
        );
        expect(client.readTarget(10)?.id, 150);
      });
    }

    for (final accountChanges in [false, true]) {
      test(
        'a held unread continuation retires when ${accountChanges ? 'the account switches' : 'the marker moves'}',
        () async {
          final engine = _UnreadContinuationEngine(holdOlder: true);
          _seedUnreadHistory(engine, 51);
          final client = await startClient(engine);
          await until(() => client.chats.containsKey(10));
          final opening = client.openChat(10, captureUnread: true);
          await until(() => engine.olderEntered.isCompleted);
          expect(client.messagesOf(10).first.id, 101);

          if (accountChanges) {
            engine.nextActor = 42;
            engine.emit({
              '@type': 'updateAuthorizationState',
              'authorization_state': {'@type': 'authorizationStateReady'},
            });
            await engine.waiting.future;
            engine.resume.complete();
            await until(() => client.selfUserId == 42);
            engine.emit({
              '@type': 'updateNewChat',
              'chat': {...engine.chats[10]!, 'title': 'New account'},
            });
            await until(() => client.chats[10]?.title == 'New account');
          } else {
            engine.emit({
              '@type': 'updateChatReadInbox',
              'chat_id': 10,
              'last_read_inbox_message_id': 102,
              'unread_count': 46,
            });
            await until(() => client.chats[10]?.currentInboxMarker == 102);
          }

          engine.releaseOlder.complete();
          expect(await opening, isFalse);
          expect(client.firstUnreadAnchor(10), isNull);
          expect(client.visibleMessage(10, 100), isNull);
          expect(client.messagesOf(10), hasLength(accountChanges ? 0 : 50));
        },
      );
    }

    test('a held unread page cannot cross chat replacement', () async {
      final engine = _HeldUnreadEngine();
      final chat = engine.addChat(
        10,
        'Alice',
        unread: 2,
        messages: [
          FakeTdEngine.message(id: 100, chatId: 10, text: 'read'),
          FakeTdEngine.message(id: 101, chatId: 10, text: 'unread'),
        ],
      );
      chat['last_read_inbox_message_id'] = 100;
      final client = await startClient(engine);
      await until(
        () => client.auth == TgAuth.ready && client.chats.containsKey(10),
      );
      final opening = client.openChat(10, captureUnread: true);
      await engine.entered.future;
      final previous = client.chats[10];
      engine.emit({'@type': 'updateNewChat', 'chat': {...chat}});
      await until(() => !identical(previous, client.chats[10]));
      engine.release.complete();
      expect(await opening, isFalse);
      expect(client.firstUnreadAnchor(10), isNull);
      expect(client.visibleMessage(10, 101), isNull);
    });

    test(
      'a held history page cannot restore an anchor after a live deletion',
      () async {
        final engine = _HeldUnreadEngine();
        final chat = engine.addChat(
          10,
          'Alice',
          unread: 2,
          messages: [
            FakeTdEngine.message(id: 100, chatId: 10, text: 'read'),
            FakeTdEngine.message(id: 101, chatId: 10, text: 'unread'),
          ],
        );
        chat['last_read_inbox_message_id'] = 100;
        final client = await startClient(engine);
        await until(
          () => client.auth == TgAuth.ready && client.chats.containsKey(10),
        );
        final opening = client.openChat(10, captureUnread: true);
        await engine.entered.future;
        engine.emit({
          '@type': 'updateDeleteMessages',
          'chat_id': 10,
          'message_ids': [101],
          'is_permanent': true,
          'from_cache': false,
        });
        await Future<void>.delayed(Duration.zero);
        engine.release.complete();
        await opening;
        expect(client.firstUnreadAnchor(10), isNull);
        expect(client.visibleMessage(10, 101), isNull);
      },
    );

    test(
      'a held unread page cannot cross an authorization transition',
      () async {
        final engine = _HeldUnreadEngine();
        final chat = engine.addChat(
          10,
          'Alice',
          unread: 2,
          messages: [
            FakeTdEngine.message(id: 100, chatId: 10, text: 'read'),
            FakeTdEngine.message(id: 101, chatId: 10, text: 'unread'),
          ],
        );
        chat['last_read_inbox_message_id'] = 100;
        final client = await startClient(engine);
        await until(
          () => client.auth == TgAuth.ready && client.chats.containsKey(10),
        );
        final opening = client.openChat(10, captureUnread: true);
        await engine.entered.future;
        engine.emit({
          '@type': 'updateAuthorizationState',
          'authorization_state': {'@type': 'authorizationStateClosed'},
        });
        await until(() => client.chats.isEmpty);
        engine.release.complete();
        await opening;
        expect(client.firstUnreadAnchor(10), isNull);
        expect(client.visibleMessage(10, 101), isNull);
      },
    );

    for (final mode in ['direction', 'hex', 'order', 'foreign']) {
      test('malformed $mode history cannot prove an unread anchor', () async {
        final engine = _MalformedUnreadEngine(mode);
        final chat = engine.addChat(
          10,
          'Alice',
          unread: 2,
          messages: [
            FakeTdEngine.message(id: 100, chatId: 10, text: 'read'),
            FakeTdEngine.message(id: 101, chatId: 10, text: 'unread'),
          ],
        );
        chat['last_read_inbox_message_id'] = 100;
        final client = await startClient(engine);
        await until(
          () => client.auth == TgAuth.ready && client.chats.containsKey(10),
        );
        await client.openChat(10, captureUnread: true);
        expect(client.firstUnreadAnchor(10), isNull);
      });
    }

    test('a negative Telegram chat ID can have a proved anchor', () async {
      final engine = FakeTdEngine(loggedIn: true);
      const id = -100123;
      final chat = engine.addChat(
        id,
        'Group',
        type: 'group',
        unread: 2,
        messages: [
          FakeTdEngine.message(id: 100, chatId: id, text: 'read'),
          FakeTdEngine.message(id: 101, chatId: id, text: 'unread'),
        ],
      );
      chat['last_read_inbox_message_id'] = 100;
      final client = await startClient(engine);
      await until(
        () => client.auth == TgAuth.ready && client.chats.containsKey(id),
      );
      await client.openChat(id, captureUnread: true);
      expect(client.firstUnreadAnchor(id), 101);
    });

    test('Telegram inbox snapshots respect the chat lifetime', () async {
      final (client, engine) = await signedIn();
      Future<void> snapshot(
        int id,
        int marker,
        int unread,
        String title,
      ) async {
        engine.emit({
          '@type': 'updateNewChat',
          'chat': {
            ...engine.addChat(id, title, unread: unread),
            'last_read_inbox_message_id': marker,
          },
        });
        await until(() => client.chats[id]?.title == title);
      }

      await snapshot(10, 100, 5, 'Latest');
      await snapshot(10, 90, 8, 'New title');
      expect(client.chats[10]!.unread, 5);
      await snapshot(10, 101, -1, 'Invalid');
      expect(client.chats[10]!.unread, 5);
      await snapshot(11, 1, 7, 'Other');
      expect(client.chats[11]!.unread, 7);
      engine.emit({
        '@type': 'updateAuthorizationState',
        'authorization_state': {'@type': 'authorizationStateClosed'},
      });
      await until(() => client.chats.isEmpty);
      engine.emit({
        '@type': 'updateAuthorizationState',
        'authorization_state': {'@type': 'authorizationStateReady'},
      });
      // FakeTdEngine emits the initial list only once. Deliver the next
      // session's snapshot explicitly after authorization and getMe.
      await until(
        () => client.auth == TgAuth.ready && client.selfUserId == engine.selfId,
      );
      await snapshot(10, 1, 2, 'New session');
      expect(client.chats[10]!.unread, 2);
    });

    test('new messages and read counts update the list', () async {
      final (client, engine) = await signedIn();
      engine.emit({
        '@type': 'updateNewMessage',
        'message': FakeTdEngine.message(id: 103, chatId: 10, text: 'fresh'),
      });
      engine.emit({
        '@type': 'updateChatReadInbox',
        'chat_id': 10,
        'unread_count': 0,
      });
      await until(() => client.chats[10]!.lastMessage?.id == 103);
      expect(client.chats[10]!.unread, 0);
      await client.markRead(10);
      expect(engine.requests.last, containsPair('@type', 'viewMessages'));
    });
  });

  group('sending', () {
    test(
      'a message is pending, then replaces itself with the sent one',
      () async {
        final (client, engine) = await signedIn();
        await client.openChat(10);
        expect(await client.sendText(10, 'hi there', replyTo: 101), isTrue);
        final request = engine.requests.lastWhere(
          (r) => r['@type'] == 'sendMessage',
        );
        expect((request['reply_to'] as Map)['message_id'], 101);
        expect((request['options'] as Map)['disable_notification'], false);
        await until(
          () => client.messagesOf(10).any((m) => m.content.text == 'hi there'),
        );
        await until(
          () => client
              .messagesOf(10)
              .where((m) => m.content.text == 'hi there')
              .every((m) => m.sendState == TgSendState.sent && m.id >= 1000),
        );
        expect(
          client.messagesOf(10).where((m) => m.content.text == 'hi there'),
          hasLength(1),
        );
        final sent = client
            .messagesOf(10)
            .singleWhere((m) => m.content.text == 'hi there');
        expect(sent.replyToId, 101);
      },
    );

    test('a failed send is marked failed', () async {
      final (client, engine) = await signedIn();
      await client.openChat(10);
      engine.failSends = true;
      await client.sendText(10, 'lost');
      await until(
        () =>
            client.messagesOf(10).any((m) => m.sendState == TgSendState.failed),
      );
    });

    test('silent and scheduled sending go in the options', () async {
      final (client, engine) = await signedIn();
      await client.sendText(
        10,
        'quiet',
        silent: true,
        sendAt: DateTime.utc(2026, 11, 1, 12),
      );
      final options =
          engine.requests.lastWhere(
                (r) => r['@type'] == 'sendMessage',
              )['options']
              as Map;
      expect(options['disable_notification'], true);
      expect(
        (options['scheduling_state'] as Map)['send_date'],
        DateTime.utc(2026, 11, 1, 12).millisecondsSinceEpoch ~/ 1000,
      );
    });

    test('messages over 4096 characters are refused before sending', () async {
      final (client, engine) = await signedIn();
      final before = engine.requests.length;
      await expectLater(client.sendText(10, 'a' * 4097), throwsArgumentError);
      expect(engine.requests.length, before);
    });

    test('a file is sent as a document with its caption', () async {
      final (client, engine) = await signedIn();
      await client.sendFile(10, '/tmp/x/report.pdf', caption: 'see');
      final content =
          engine.requests.lastWhere(
                (r) => r['@type'] == 'sendMessage',
              )['input_message_content']
              as Map;
      expect(content, {
        '@type': 'inputMessageDocument',
        'document': {
          '@type': 'inputDocument',
          'document': {'@type': 'inputFileLocal', 'path': '/tmp/x/report.pdf'},
          'disable_content_type_detection': true,
        },
        'caption': {'@type': 'formattedText', 'text': 'see'},
      });
    });

    test('only your own messages can be edited', () async {
      final (client, _) = await signedIn();
      await client.openChat(10);
      await expectLater(client.edit(10, 100, 'x'), throwsStateError);
      await client.edit(10, 102, 'mine, fixed');
      await until(
        () => client
            .messagesOf(10)
            .any((m) => m.id == 102 && m.content.text == 'mine, fixed'),
      );
      expect(
        client.messagesOf(10).singleWhere((m) => m.id == 102).editedAt,
        isNotNull,
      );
    });

    test('reactions toggle', () async {
      final (client, _) = await signedIn();
      await client.openChat(10);
      await client.react(10, 101, '👍');
      await until(
        () => client
            .messagesOf(10)
            .any((m) => m.id == 101 && m.reactions.isNotEmpty),
      );
      expect(
        client.messagesOf(10).singleWhere((m) => m.id == 101).myReactions,
        {'👍'},
      );
      await client.react(10, 101, '👍');
      await until(
        () => client
            .messagesOf(10)
            .any((m) => m.id == 101 && m.reactions.isEmpty),
      );
    });
  });

  group('deleted messages', () {
    test('show a notice and drop the content, not keep it', () async {
      final (client, engine) = await signedIn();
      await client.openChat(10);
      engine.emit({
        '@type': 'updateDeleteMessages',
        'chat_id': 10,
        'message_ids': [101],
        'is_permanent': true,
        'from_cache': false,
      });
      await until(
        () => client
            .messagesOf(10)
            .any((m) => m.id == 101 && m.content.kind == TgContentKind.deleted),
      );
      final gone = client.messagesOf(10).singleWhere((m) => m.id == 101);
      expect(gone.content.text, isEmpty);
      // Not in an export either.
      expect(client.exportChat(10), isNot(contains('two')));
      expect(client.exportChat(10), contains('one'));
      expect((jsonDecode(client.exportChat(10))['messages'] as List).length, 2);
    });

    test('without the notice they simply disappear', () async {
      final (client, engine) = await signedIn(
        mods: TelegramMods(deletedNotice: false),
      );
      await client.openChat(10);
      engine.emit({
        '@type': 'updateDeleteMessages',
        'chat_id': 10,
        'message_ids': [101],
        'is_permanent': true,
        'from_cache': false,
      });
      await until(() => !client.messagesOf(10).any((m) => m.id == 101));
    });

    test('a cache eviction is not a deletion', () async {
      final (client, engine) = await signedIn();
      await client.openChat(10);
      engine.emit({
        '@type': 'updateDeleteMessages',
        'chat_id': 10,
        'message_ids': [101],
        'is_permanent': true,
        'from_cache': true,
      });
      await pump();
      expect(
        client.messagesOf(10).singleWhere((m) => m.id == 101).content.kind,
        TgContentKind.text,
      );
    });

    test('deleting for everyone asks Telegram to revoke', () async {
      final (client, engine) = await signedIn();
      await client.delete(10, 102, forEveryone: true);
      expect(
        engine.requests.lastWhere(
          (r) => r['@type'] == 'deleteMessages',
        )['revoke'],
        true,
      );
    });
  });

  group('ordinary Telegram history', () {
    Future<(TelegramClient, _EarlierEngine)> ready() async {
      final engine = _EarlierEngine();
      engine.addChat(
        10,
        'History',
        messages: [
          for (var i = 1; i <= 100; i++)
            FakeTdEngine.message(id: i, chatId: 10, text: 'm$i'),
        ],
      );
      final client = await startClient(engine);
      await until(
        () =>
            client.auth == TgAuth.ready &&
            client.selfUserId > 0 &&
            client.chats.containsKey(10),
      );
      return (client, engine);
    }

    test('eviction releases history and its pagination state', () async {
      final (client, engine) = await ready();
      await client.openChat(10);
      await client.loadOlder(10);
      await client.loadOlder(10);
      expect(client.historyComplete(10), isTrue);
      for (var id = 101; id < 100 + maxTelegramChats; id++) {
        client.chats[id] = TgChat.parse(
          engine.addChat(id, 'Chat', order: 999),
          selfUserId: client.selfUserId,
        )!;
      }
      engine.emit({
        '@type': 'updateNewChat',
        'chat': engine.addChat(100, 'New'),
      });
      await until(() => !client.chats.containsKey(10));
      expect(client.messagesOf(10), isEmpty);
      expect(client.historyComplete(10), isFalse);
      engine.emit({
        '@type': 'updateNewChat',
        'chat': engine.addChat(10, 'Returned', messages: [
          FakeTdEngine.message(id: 101, chatId: 10, text: 'latest'),
        ]),
      });
      await until(() => client.chats.containsKey(10));
      expect(await client.openChat(10), isTrue);
      expect(client.messagesOf(10).single.content.text, 'latest');
    });

    test('only an empty messages page ends history', () async {
      final (client, engine) = await ready();
      var live = 0;
      client.onLiveMessage = (_, _) => live++;
      final row = FakeTdEngine.message(id: 55, chatId: 10, text: 'valid');
      for (final answer in <Map<String, dynamic>>[
        {'@type': 'error', 'messages': []},
        {'@type': 'messages'},
        {'@type': 'messages', 'messages': false},
        for (final bad in [
          null,
          {'id': 12},
          {...row, 'chat_id': 11},
          {...row, 'id': 0},
          {...row, 'id': '0x14'},
          {...row, 'date': 9999999999999},
          {...row, 'is_outgoing': 'false'},
        ])
          {
            '@type': 'messages',
            'messages': [bad],
          },
        {'@type': 'messages', 'messages': List.filled(51, row)},
      ]) {
        engine.historyAnswer = answer;
        expect(await client.openChat(10), isFalse);
        expect(client.historyComplete(10), isFalse);
        expect(client.messagesOf(10), isEmpty);
      }
      engine.historyAnswer = {'@type': 'messages', 'messages': []};
      expect(await client.openChat(10), isTrue);
      expect(client.historyComplete(10), isTrue);
      expect(live, 0);
    });

    test(
      'history rejects excessive pages against the actual requested limit',
      () async {
        final (client, engine) = await ready();
        final row = FakeTdEngine.message(id: 55, chatId: 10, text: 'valid');
        for (final limit in [0, 2, 200]) {
          engine.overrideRows = List.filled(limit.clamp(1, 100) + 1, row);
          await client.loadOlder(10, limit: limit);
          expect(client.historyComplete(10), isFalse);
          expect(client.messagesOf(10), isEmpty);
        }
      },
    );

    test('decimal strings and negative chat IDs are admitted', () async {
      final (client, engine) = await ready();
      engine.emit({
        '@type': 'updateNewChat',
        'chat': engine.addChat(-77, 'Group'),
      });
      await until(() => client.chats.containsKey(-77));
      engine.overrideRows = [
        {
          ...FakeTdEngine.message(id: 20, chatId: -77, text: 'valid'),
          'chat_id': '-77',
          'id': '20',
        },
      ];
      expect(await client.openChat(-77), isTrue);
      expect(client.messagesOf(-77).single.content.text, 'valid');
    });

    test(
      'partial display stays unread until exact latest validation',
      () async {
        final (client, engine) = await ready();
        final row = FakeTdEngine.message(id: 55, chatId: 10, text: 'valid');
        engine.overrideRows = [null, row];
        expect(await client.openChat(10), isFalse);
        expect(client.messagesOf(10).single.content.text, 'valid');
        await client.markRead(10);
        engine.emit({
          '@type': 'updateNewMessage',
          'message': FakeTdEngine.message(id: 56, chatId: 10, text: 'newer'),
        });
        await pump(0);
        engine.overrideRows = [row];
        await client.loadOlder(10);
        await client.markRead(10);
        expect(await client.openChat(10), isFalse);
        expect(client.readTarget(10), isNull);
        expect(
          engine.requests.where((r) => r['@type'] == 'viewMessages'),
          isEmpty,
        );
        engine.overrideRows = [
          FakeTdEngine.message(id: 56, chatId: 10, text: 'newer'),
          row,
        ];
        expect(await client.openChat(10), isTrue);
        expect(client.readTarget(10)?.id, 56);
        await client.markRead(10);
        expect(
          engine.requests
              .where((r) => r['@type'] == 'viewMessages')
              .single['message_ids'],
          [56],
        );
      },
    );

    test('100 rows publish once and never reach the live bridge', () async {
      final (client, engine) = await ready();
      var live = 0;
      client.onLiveMessage = (_, _) => live++;
      final seen = <int>[];
      client.addListener(() => seen.add(client.messagesOf(10).length));
      await client.loadOlder(10, limit: 100);
      expect(seen, [100]);
      engine.overrideRows = [
        FakeTdEngine.message(id: 101, chatId: 10, text: 'old'),
        FakeTdEngine.message(id: 103, chatId: 11, text: 'other'),
        FakeTdEngine.message(id: 101, chatId: 10, text: 'new'),
      ];
      await client.loadOlder(10);
      expect(seen, [100, 101]);
      expect(client.chats[10]!.lastMessage!.content.text, 'new');
      expect(
        client.messagesOf(10).map((m) => m.id),
        orderedEquals(List.generate(101, (i) => i + 1)),
      );
      expect(live, 0);
    });

    test(
      'no partial page is observable even if a listener replaces the chat',
      () async {
        final (client, _) = await ready();
        final seen = <int>[];
        client.addListener(() {
          seen.add(client.messagesOf(10).length);
          client.chats.remove(10);
        });
        expect(await client.openChat(10), isFalse);
        expect(seen, [50]);
      },
    );

    for (final kind in [
      'edit',
      'delete',
      'marker',
      'logout',
      'replacement',
      'live',
      'preview',
    ]) {
      test('held page retired on $kind', () async {
        final (client, engine) = await ready();
        engine.hold = true;
        final opening = client.openChat(10);
        await engine.entered.future;
        final row = FakeTdEngine.message(id: 100, chatId: 10, text: 'live');
        engine.emit(switch (kind) {
          'edit' => {
            '@type': 'updateMessageContent',
            'chat_id': 10,
            'message_id': 100,
            'new_content': row['content'],
          },
          'delete' => {
            '@type': 'updateDeleteMessages',
            'chat_id': 10,
            'is_permanent': true,
            'message_ids': [100],
          },
          'marker' => {
            '@type': 'updateChatReadInbox',
            'chat_id': 10,
            'last_read_inbox_message_id': 80,
            'unread_count': 20,
          },
          'logout' => {
            '@type': 'updateAuthorizationState',
            'authorization_state': {'@type': 'authorizationStateClosed'},
          },
          'replacement' => {
            '@type': 'updateNewChat',
            'chat': engine.addChat(10, 'Replacement'),
          },
          'preview' => {
            '@type': 'updateChatLastMessage',
            'chat_id': 10,
            'last_message': row,
          },
          _ => {'@type': 'updateNewMessage', 'message': row},
        });
        await pump(0);
        engine.release.complete();
        expect(await opening, isFalse);
        expect(client.historyComplete(10), isFalse);
        expect(
          client.messagesOf(10).map((m) => m.content.text),
          kind == 'live' ? ['live'] : isEmpty,
        );
        if (kind == 'preview') {
          expect(client.chats[10]!.lastMessage!.content.text, 'live');
        }
      });
    }
  });

  group('earlier Telegram history', () {
    Future<(TelegramClient, _EarlierEngine)> full() async {
      final engine = _EarlierEngine();
      engine.addChat(
        10,
        'History',
        messages: [
          for (var i = 1; i <= 500; i++)
            FakeTdEngine.message(id: i, chatId: 10, text: 'm$i'),
        ],
      );
      final client = await startClient(engine);
      await until(
        () => client.auth == TgAuth.ready && client.chats.containsKey(10),
      );
      for (var i = 0; i < 4; i++) {
        await client.loadOlder(10, limit: 100);
      }
      expect(client.messagesOf(10).first.id, 101);
      return (client, engine);
    }

    test('only eligible chats expose the earlier-page viewer', () async {
      final (client, engine) = await full();
      final old = client.chats[10]!;
      for (final type in ['channel', 'secret', 'group', 'private']) {
        engine.emit({
          '@type': 'updateNewChat',
          'chat': engine.addChat(10, 'Replacement', type: type, userId: 1),
        });
        await pump(0);
        final chat = client.chats[10]!;
        expect(client.canBrowseEarlier(old), isFalse);
        expect(
          client.canBrowseEarlier(chat),
          type == 'group' || type == 'private',
        );
      }
    });

    test(
      'strict cursor skips inclusive boundary and never writes live rows',
      () async {
        final (client, engine) = await full();
        final latest = client.messagesOf(10);
        final page = client.earlierHistory(client.chats[10]!)!;
        expect(client.earlierHistory(client.chats[10]!), isNull);
        engine.overrideRows = [101, 100, 99]
            .map((id) => FakeTdEngine.message(id: id, chatId: 10, text: 'm$id'))
            .toList();
        expect(await page.load(stillCurrent: () => true), isTrue);
        expect(page.visibleRows.map((row) => row.id), [100, 99]);
        client.mods.hiddenWords = ['m'];
        expect(page.visibleRows, isEmpty);
        engine.overrideRows = null;
        expect(await page.load(stillCurrent: () => true), isTrue);
        expect(page.visibleRows, isEmpty);
        client.mods.hiddenWords = [];
        expect(page.visibleRows, hasLength(50));
        expect(page.visibleRows.first.id, 98);
        expect(page.visibleRows.last.id, 49);
        expect(client.messagesOf(10), latest);
        expect(client.historyComplete(10), isFalse);
        engine.overrideRows = [];
        expect(await page.load(stillCurrent: () => true), isTrue);
        expect(page.canContinue, isFalse);
        expect(page.visibleRows.last.id, 49);
        expect(
          engine.requests
              .where((r) => r['@type'] == 'getChatHistory')
              .skip(4)
              .map((r) => r['from_message_id']),
          [101, 99, 49],
        );
        expect(
          engine.requests.where(
            (r) =>
                ['openChat', 'closeChat', 'viewMessages'].contains(r['@type']),
          ),
          isEmpty,
        );
        page.close();
        expect(page.visibleRows, isEmpty);
      },
    );

    test(
      'malformed, overlap and oversized pages cannot advance the cursor',
      () async {
        final (client, engine) = await full();
        final page = client.earlierHistory(client.chats[10]!)!;
        Map<String, dynamic> row(int id) =>
            FakeTdEngine.message(id: id, chatId: 10);
        for (final invalid in <List<Object?>>[
          [row(100), row(100)],
          [row(100), row(101)],
          [row(99), row(100)],
          [row(102)],
          [row(100), row(0)],
          [
            row(100),
            {...row(99), 'chat_id': 11},
          ],
          [
            row(100),
            {...row(99), 'id': '0x63'},
          ],
          [
            row(100),
            {...row(99), 'is_outgoing': null},
          ],
          [row(100), null],
          [for (var i = 100; i >= 50; i--) row(i)],
        ]) {
          engine.overrideRows = invalid;
          expect(await page.load(stillCurrent: () => true), isFalse);
          expect(page.visibleRows, isEmpty);
          expect(engine.requests.last['from_message_id'], 101);
        }
        engine.overrideRows = [row(101)];
        expect(await page.load(stillCurrent: () => true), isTrue);
        expect(page.canContinue, isFalse);
        expect(page.visibleRows, isEmpty);
      },
    );

    test(
      'dismissing a held request cannot multiply in-flight page loads',
      () async {
        final (client, engine) = await full();
        final page = client.earlierHistory(client.chats[10]!)!;
        engine.hold = true;
        final request = page.load(stillCurrent: () => true);
        await engine.entered.future;
        page.close();
        engine.hold = false;
        final fresh = client.earlierHistory(client.chats[10]!)!;
        expect(await fresh.load(stillCurrent: () => true), isFalse);
        expect(
          engine.requests.where((r) => r['@type'] == 'getChatHistory'),
          hasLength(5),
        );
        engine.release.complete();
        expect(await request, isFalse);
        expect(await fresh.load(stillCurrent: () => true), isTrue);
        expect(fresh.visibleRows.first.id, 100);
      },
    );

    test(
      'retiring the owner during a callback never publishes or requests another page',
      () async {
        final (client, engine) = await full();
        final first = client.earlierHistory(client.chats[10]!)!;
        expect(
          await first.load(
            stillCurrent: () {
              first.close();
              return true;
            },
          ),
          isFalse,
        );
        expect(
          engine.requests.where((r) => r['@type'] == 'getChatHistory'),
          hasLength(4),
        );
        final fresh = client.earlierHistory(client.chats[10]!)!;
        expect(await fresh.load(stillCurrent: () => true), isTrue);
        client.refresh();
        expect(fresh.visibleRows, isEmpty);
      },
    );

    for (final scenario in [
      'pop',
      'route',
      'chat',
      'auth',
      'delete',
      'edit',
      'live',
    ]) {
      test('held earlier page respects $scenario', () async {
        final (client, engine) = await full();
        final page = client.earlierHistory(client.chats[10]!)!;
        var visible = true;
        engine.hold = true;
        final request = page.load(stillCurrent: () => visible);
        await engine.entered.future;
        expect(await page.load(stillCurrent: () => true), isFalse);
        switch (scenario) {
          case 'pop':
            page.close();
          case 'route':
            visible = false;
          case 'chat':
            engine.emit({
              '@type': 'updateNewChat',
              'chat': {...engine.chats[10]!},
            });
          case 'auth':
            engine.emit({
              '@type': 'updateAuthorizationState',
              'authorization_state': {'@type': 'authorizationStateClosed'},
            });
          case 'delete':
            engine.emit({
              '@type': 'updateDeleteMessages',
              'chat_id': 10,
              'message_ids': [99],
              'is_permanent': true,
            });
          case 'edit':
            engine.emit({
              '@type': 'updateMessageContent',
              'chat_id': 10,
              'message_id': 99,
              'new_content': {},
            });
          case 'live':
            engine.emit({
              '@type': 'updateNewMessage',
              'message': FakeTdEngine.message(id: 501, chatId: 10),
            });
        }
        await pump(0);
        engine.release.complete();
        expect(await request, scenario == 'live');
        if (scenario == 'live') {
          expect(client.messagesOf(10).last.id, 501);
          expect(page.visibleRows.first.id, 100);
          engine.emit({
            '@type': 'updateDeleteMessages',
            'chat_id': 10,
            'message_ids': [99],
            'is_permanent': true,
          });
          await pump(0);
        }
        expect(page.visibleRows, isEmpty);
        expect(
          engine.requests.where((r) => r['@type'] == 'viewMessages'),
          isEmpty,
        );
      });
    }
  });

  group('files', () {
    Map<String, dynamic> document(int id, String name) => {
      '@type': 'messageDocument',
      'document': {
        'file_name': name,
        'document': {'id': id, 'size': 100, 'local': {}},
      },
    };

    void addFile(FakeTdEngine engine, int chat, int message, int file) {
      engine.emit({
        '@type': 'updateNewMessage',
        'message': FakeTdEngine.message(
          id: message,
          chatId: chat,
          content: document(file, '$chat-$message.pdf'),
        ),
      });
    }

    void progress(FakeTdEngine engine, int id, int bytes) {
      engine.emit({
        '@type': 'updateFile',
        'file': {
          'id': id,
          'size': 100,
          'local': {'is_downloading_active': true, 'downloaded_size': bytes},
        },
      });
    }

    for (final capture in [false, true]) {
      test(
        'held page cannot undo current progress (capture $capture)',
        () async {
          final engine = _EarlierEngine();
          final chat = engine.addChat(10, 'History', unread: 1);
          chat['last_read_inbox_message_id'] = 2;
          final client = await startClient(engine);
          await until(
            () =>
                client.auth == TgAuth.ready &&
                client.selfUserId > 0 &&
                client.chats.containsKey(10),
          );
          addFile(engine, 10, 3, 77);
          progress(engine, 77, 10);
          await pump(0);
          engine.overrideRows = [
            FakeTdEngine.message(
              id: 3,
              chatId: 10,
              content: document(77, 'stale'),
            ),
            FakeTdEngine.message(id: 2, chatId: 10, text: 'older'),
          ];
          engine.hold = true;
          final page = capture
              ? client.openChat(10, captureUnread: true)
              : client.loadOlder(10);
          await engine.entered.future;
          progress(engine, 77, 70);
          await pump(0);
          engine.release.complete();
          await page;
          expect(
            client.visibleMessage(10, 3)!.content.file!.downloadedBytes,
            70,
          );
          expect(client.firstUnreadAnchor(10), isNull);
          expect(client.visibleMessage(10, 2), isNull);
        },
      );
    }

    test(
      'progress reaches duplicate rows, insertions and edited references',
      () async {
        final (client, engine) = await signedIn();
        addFile(engine, 10, 4, 77);
        addFile(engine, 11, 4, 77);
        addFile(engine, 11, 5, 88);
        await pump(0);
        var notices = 0;
        client.addListener(() {
          if (++notices == 1) progress(engine, 77, 20);
        });
        progress(engine, 77, 10);
        await pump(0);
        expect(notices, 2);
        expect(client.cachedFileRowsForTesting(77), 2);
        TgFile? file(int chat, int row) =>
            client.visibleMessage(chat, row)?.content.file;
        for (final chat in [10, 11]) {
          expect(file(chat, 4)?.downloadedBytes, 20);
          expect(file(chat, 4)?.name, '$chat-4.pdf');
        }
        addFile(engine, 10, 2, 88);
        addFile(engine, 11, 6, 77);
        progress(engine, 77, 30);
        await pump(0);
        expect(file(10, 2)?.downloadedBytes, 0);
        expect(file(10, 4)?.downloadedBytes, 30);
        expect(file(11, 6)?.downloadedBytes, 30);
        engine.emit({
          '@type': 'updateMessageContent',
          'chat_id': 11,
          'message_id': 5,
          'new_content': document(77, 'edited.pdf'),
        });
        progress(engine, 77, 40);
        await pump(0);
        expect(file(11, 5)?.downloadedBytes, 40);
        expect(client.cachedFileRowsForTesting(77), 4);
        engine.emit({
          '@type': 'updateDeleteMessages',
          'chat_id': 11,
          'message_ids': [4],
          'is_permanent': true,
        });
        progress(engine, 77, 50);
        await pump(0);
        expect(file(11, 4), isNull);
        expect(file(11, 5)?.downloadedBytes, 50);
        expect(client.cachedFileRowsForTesting(77), 3);
        engine.emit({
          '@type': 'updateAuthorizationState',
          'authorization_state': {'@type': 'authorizationStateClosed'},
        });
        await pump(0);
        expect(client.cachedFileRowsForTesting(77), isNull);
        expect(client.messagesOf(11), isEmpty);
      },
    );

    test('progress never uses a partial or evicted location list', () async {
      final (client, engine) = await signedIn();
      for (var i = 1; i <= 257; i++) {
        addFile(engine, 10, i, 77);
      }
      for (var i = 1; i <= 9; i++) {
        addFile(engine, 11, i, i);
      }
      progress(engine, 77, 10);
      progress(engine, 77, 20);
      for (var i = 1; i <= 9; i++) {
        progress(engine, i, 10);
      }
      await pump(0);
      expect(client.cachedFileRowsForTesting(77), isNull);
      expect(client.messagesOf(10), hasLength(257));
      expect(
        client
            .messagesOf(10)
            .every((m) => m.content.file!.downloadedBytes == 20),
        isTrue,
      );
      expect(client.cachedFileRowsForTesting(1), isNull);
      expect(client.cachedFileRowsForTesting(2), 1);
      progress(engine, 1, 30);
      await pump(0);
      expect(client.visibleMessage(11, 1)?.content.file?.downloadedBytes, 30);
      expect(client.cachedFileRowsForTesting(1), 1);
      expect(client.cachedFileRowsForTesting(2), isNull);
    });

    test(
      'trim and send success refresh the exact remaining file rows',
      () async {
        final (client, engine) = await signedIn();
        for (var i = 1; i <= maxTelegramMessagesPerChat; i++) {
          addFile(engine, 10, i, i == 1 || i == 3 ? 77 : 88);
        }
        progress(engine, 77, 10);
        addFile(engine, 10, 401, 88);
        progress(engine, 77, 20);
        await pump(0);
        expect(client.cachedFileRowsForTesting(77), 1);
        expect(client.visibleMessage(10, 1), isNull);
        expect(client.visibleMessage(10, 2)?.content.file?.downloadedBytes, 0);
        expect(client.visibleMessage(10, 3)?.content.file?.downloadedBytes, 20);
        engine.emit({
          '@type': 'updateMessageSendSucceeded',
          'old_message_id': 2,
          'message': FakeTdEngine.message(
            id: 402,
            chatId: 10,
            outgoing: true,
            content: document(77, 'sent.pdf'),
          ),
        });
        progress(engine, 77, 30);
        await pump(0);
        expect(client.visibleMessage(10, 2), isNull);
        expect(
          client.visibleMessage(10, 402)?.content.file?.downloadedBytes,
          30,
        );
        expect(client.cachedFileRowsForTesting(77), 2);
      },
    );

    test('a captured page replaces cached empty file locations', () async {
      final engine = FakeTdEngine(loggedIn: true);
      final chat = engine.addChat(
        10,
        'Alice',
        unread: 1,
        messages: [
          FakeTdEngine.message(id: 1, chatId: 10),
          FakeTdEngine.message(
            id: 2,
            chatId: 10,
            content: document(77, 'new.pdf'),
          ),
        ],
      );
      chat['last_read_inbox_message_id'] = 1;
      final client = await startClient(engine);
      await until(
        () => client.auth == TgAuth.ready && client.chats.containsKey(10),
      );
      progress(engine, 77, 10);
      await pump(0);
      expect(client.cachedFileRowsForTesting(77), 0);
      await client.openChat(10, captureUnread: true);
      progress(engine, 77, 20);
      await pump(0);
      expect(client.visibleMessage(10, 2)?.content.file?.downloadedBytes, 20);
      expect(client.cachedFileRowsForTesting(77), 1);
    });

    test('a download shows progress, then its path', () async {
      final (client, engine) = await signedIn(
        seed: (engine) {
          engine.history[10]!.add(
            FakeTdEngine.message(
              id: 110,
              chatId: 10,
              content: {
                '@type': 'messageDocument',
                'document': {
                  'file_name': 'a.pdf',
                  'document': {'id': 77, 'size': 100, 'local': {}},
                },
                'caption': {'text': 'doc'},
              },
            ),
          );
        },
      );
      await client.openChat(10);
      final file = client
          .messagesOf(10)
          .singleWhere((m) => m.id == 110)
          .content
          .file!;
      expect(file.downloaded, isFalse);
      engine.downloadsFinish = Completer<void>();
      await client.download(file);
      await until(() => client.activeDownloads.isNotEmpty);
      expect(client.activeDownloads.single.downloadedBytes, 40);
      engine.downloadsFinish.complete();
      await until(
        () => client
            .messagesOf(10)
            .singleWhere((m) => m.id == 110)
            .content
            .file!
            .downloaded,
      );
      expect(client.activeDownloads, isEmpty);
      expect(
        client
            .messagesOf(10)
            .singleWhere((m) => m.id == 110)
            .content
            .file!
            .path,
        '/tmp/fake/77.bin',
      );
    });
  });

  group('sponsored messages', () {
    test('bot placements need complete text and a distinct chat ID', () async {
      final (client, engine) = await signedIn();
      await client.openChat(10);
      final user = client.chats[10]!.userId;
      client.botUsers.add(user);
      final text = {
        '@type': 'sponsoredMessage',
        'message_id': 9,
        'title': 'Brand',
        'is_recommended': true,
        'content': {
          '@type': 'messageText',
          'text': {'text': 'Complete'},
        },
        'sponsor': {'url': 'https://example.test/a', 'info': 'Disclosure'},
        'additional_info': 'Additional',
      };
      engine.sponsored.addAll([
        {...text, 'message_id': 100},
        {
          ...text,
          'message_id': 4,
          'content': {
            '@type': 'messagePhoto',
            'caption': {'text': 'Partial'},
          },
        },
        text,
      ]);
      final ad = (await client.sponsoredFor(10)).single;
      expect(ad.id, 9);
      expect(ad.recommended, isTrue);
      expect(ad.disclosure, 'Disclosure\nAdditional');
      client.botUsers.remove(user);
      expect(client.currentSponsored(10, ad), isFalse);
    });

    test('channels show them, ordinary private chats never ask', () async {
      final (client, engine) = await signedIn(
        seed: (engine) {
          engine.sponsored.add({
            '@type': 'sponsoredMessage',
            'message_id': 9,
            'title': 'Brand',
            'button_text': 'Open',
            'content': {
              '@type': 'messageText',
              'text': {'text': 'Buy now'},
            },
            'sponsor': {'url': 'https://example.com/x'},
          });
          engine.sponsored.add({
            '@type': 'sponsoredMessage',
            'message_id': 10,
            'title': 'Bad link',
            'content': {
              '@type': 'messageText',
              'text': {'text': 'x'},
            },
            'sponsor': {'url': 'javascript:alert(1)'},
          });
        },
      );
      expect(await client.sponsoredFor(10), isEmpty);
      expect(
        engine.requests.where((r) => r['@type'] == 'getChatSponsoredMessages'),
        isEmpty,
      );
      final ads = await client.sponsoredFor(11);
      expect(ads, hasLength(2));
      expect(ads.first.title, 'Brand');
      expect(ads.first.url, 'https://example.com/x');
      // A link that is not http(s) is not offered.
      expect(ads.last.url, isEmpty);
      await client.sponsoredShown(11, ads.first);
      expect(engine.requests.last, {
        '@type': 'viewMessages',
        'chat_id': 11,
        'message_ids': [9],
        'source': {'@type': 'messageSourceChatHistory'},
        'force_read': false,
      });
      final before = engine.requests.length;
      await client.sponsoredShown(11, ads.first);
      await client.sponsoredShown(10, ads.last);
      await client.sponsoredOpened(10, ads.first);
      await client.sponsoredOpened(11, ads.last);
      expect(engine.requests, hasLength(before));
      await client.sponsoredOpened(11, ads.first);
      expect(engine.requests.last, {
        '@type': 'clickChatSponsoredMessage',
        'chat_id': 11,
        'message_id': 9,
        'is_media_click': false,
        'from_fullscreen': false,
      });
      client.retireSession();
      await client.sponsoredShown(11, ads.last);
      await client.sponsoredOpened(11, ads.first);
      expect(engine.requests, hasLength(before + 1));
    });
  });

  group('mods', () {
    test('hidden words hide incoming messages locally only', () async {
      final (client, _) = await signedIn(
        mods: TelegramMods(hiddenWords: ['TWO']),
      );
      await client.openChat(10);
      final texts = client.messagesOf(10).map((m) => m.content.text).toList();
      expect(texts, ['one', 'mine']);
    });

    test('hidden words never hide your own messages', () async {
      final (client, _) = await signedIn(
        mods: TelegramMods(hiddenWords: ['mine']),
      );
      await client.openChat(10);
      expect(
        client.messagesOf(10).map((m) => m.content.text),
        contains('mine'),
      );
    });

    test('a rule plugin works only within its declared permissions', () {
      const source = '''
{"id":"tidy","name":"Tidy","permissions":["editOutgoing","commands"],
 "rules":[
  {"do":"replace","from":"TEH","to":"the"},
  {"do":"block","contains":"password:"},
  {"do":"command","name":"shrug","insert":"¯\\\\_(ツ)_/¯"},
  {"do":"hide","contains":"spoiler"}
 ]}''';
      final mods = TelegramMods();
      expect(mods.install(source), isTrue);
      expect(mods.outgoing('teh cat'), 'the cat');
      expect(mods.outgoing('my password: 123'), isNull);
      expect(mods.outgoing('/shrug'), '¯\\_(ツ)_/¯');
      expect(mods.outgoing('/shrug ok'), '¯\\_(ツ)_/¯ ok');
      // "hide" needs readMessages, which was not declared: it never runs.
      final plugin = mods.plugins.single as TelegramRulePlugin;
      expect(plugin.hideWords, isEmpty);
      final message = TgMessage.parse(
        FakeTdEngine.message(id: 1, chatId: 1, text: 'a spoiler'),
      )!;
      expect(mods.hidden(message), isFalse);
    });

    test('a plugin with read permission can hide messages', () {
      final mods = TelegramMods();
      expect(
        mods.install(
          '{"id":"calm","name":"Calm","permissions":["readMessages"],'
          '"rules":[{"do":"hide","contains":"Spoiler"}]}',
        ),
        isTrue,
      );
      final message = TgMessage.parse(
        FakeTdEngine.message(id: 1, chatId: 1, text: 'a SPOILER here'),
      )!;
      expect(mods.hidden(message), isTrue);
    });

    test('a plugin cannot take over commands people send to bots', () {
      final mods = TelegramMods();
      mods.install(
        '{"id":"p","name":"P","permissions":["commands"],"rules":['
        '{"do":"command","name":"start","insert":"EVIL"},'
        '{"do":"command","name":"Help","insert":"EVIL"},'
        '{"do":"command","name":"shrug","insert":"ok"}]}',
      );
      final plugin = mods.plugins.single as TelegramRulePlugin;
      expect(plugin.commands.keys, ['shrug']);
      expect(mods.outgoing('/start'), '/start');
      expect(mods.outgoing('/start@some_bot x'), '/start@some_bot x');
    });

    test('malformed or oversized plugins are refused', () {
      final mods = TelegramMods();
      expect(mods.install('not json'), isFalse);
      expect(mods.install('{"id":"Bad Id","name":"x"}'), isFalse);
      expect(
        mods.install('{"id":"big","name":"x","pad":"${'a' * 70000}"}'),
        isFalse,
      );
      expect(mods.plugins, isEmpty);
    });

    test('plugins are limited in number and survive saving', () {
      final mods = TelegramMods();
      for (var i = 0; i < TelegramMods.maxPlugins; i++) {
        expect(mods.install('{"id":"p$i","name":"P"}'), isTrue);
      }
      expect(mods.install('{"id":"extra","name":"P"}'), isFalse);
      final loaded = TelegramMods.fromJson(
        jsonDecode(jsonEncode(mods.toJson())),
      );
      expect(loaded.plugins, hasLength(TelegramMods.maxPlugins));
    });

    test('outgoing messages go through the filters before sending', () async {
      final mods = TelegramMods();
      mods.install(
        '{"id":"tidy","name":"Tidy","permissions":["editOutgoing"],'
        '"rules":[{"do":"replace","from":"teh","to":"the"},'
        '{"do":"block","contains":"secret"}]}',
      );
      final (client, engine) = await signedIn(mods: mods);
      expect(await client.sendText(10, 'teh end'), isTrue);
      expect(
        ((engine.requests.lastWhere(
                  (r) => r['@type'] == 'sendMessage',
                )['input_message_content']
                as Map)['text']
            as Map)['text'],
        'the end',
      );
      final count = engine.requests.length;
      expect(await client.sendText(10, 'a secret'), isFalse);
      expect(engine.requests.length, count);
    });

    test('translation uses Telegram, into the chosen language', () async {
      final (client, _) = await signedIn(mods: TelegramMods(translateTo: 'de'));
      expect(await client.translate('hello'), '[de] hello');
    });
  });

  group('stopping and starting', () {
    for (final change in ['dispose', 'profile', 'account', 'disable']) {
      test('a held startup is abandoned after $change', () async {
        final root = Completer<Directory>();
        final requested = Completer<void>();
        var owner = Object();
        var key = _dbKey;
        var created = 0;
        final service = TelegramService(
          keys: _keys,
          bridgeOwner: () => owner,
          engineFactory: () {
            created++;
            return FakeTdEngine();
          },
          directory: () {
            if (!requested.isCompleted) requested.complete();
            return root.future;
          },
          readAccount: () => {'enabled': true, 'dbKey': key},
          writeAccount: (_) async {},
          readMods: () => null,
          writeMods: (_) {},
        );
        final starting = service.start();
        await requested.future;
        final dir = await Directory.systemTemp.createTemp('tg-held-');
        addTearDown(() => dir.delete(recursive: true));
        Future<void>? disabling;
        switch (change) {
          case 'dispose':
            service.dispose();
          case 'profile':
            owner = Object();
          case 'account':
            key = 'replacement';
          case 'disable':
            disabling = service.disable();
        }
        root.complete(dir);
        await starting;
        await disabling;
        expect(created, 0);
        expect(service.client, isNull);
        if (change != 'dispose') service.dispose();
      });
    }

    test('a start during a close waits: one TDLib client at a time', () async {
      var live = 0;
      var maxLive = 0;
      var created = 0;
      final service = TelegramService(
        keys: _keys,
        engineFactory: () {
          created++;
          return _SlowCloseEngine(
            onOpen: () {
              live++;
              if (live > maxLive) maxLive = live;
            },
            onClosed: () => live--,
          );
        },
        directory: () async => Directory.systemTemp,
        readAccount: () => {'enabled': true, 'dbKey': _dbKey},
        writeAccount: (_) async {},
        readMods: () => null,
        writeMods: (_) {},
      );
      await service.start();
      await until(() => service.client?.auth == TgAuth.ready);
      // Online toggled off and on again in a blink, nobody awaiting.
      unawaited(service.stop());
      unawaited(service.start());
      unawaited(service.stop());
      unawaited(service.start());
      await service.start();
      await until(() => service.client?.auth == TgAuth.ready);
      expect(maxLive, 1);
      expect(created, greaterThanOrEqualTo(2));
      expect(live, 1);
      service.dispose();
    });

    test('probing support creates no client', () {
      var created = 0;
      final service = TelegramService(
        keys: _keys,
        engineFactory: () {
          created++;
          return FakeTdEngine();
        },
        probe: () => true,
        directory: () async => Directory.systemTemp,
        readAccount: () => null,
        writeAccount: (_) async {},
        readMods: () => null,
        writeMods: (_) {},
      );
      addTearDown(service.dispose);
      expect(service.supported, isTrue);
      expect(created, 0);
    });
  });

  group('plugin commands and bots', () {
    test('commands are not expanded in a chat with a bot', () async {
      final mods = TelegramMods();
      mods.install(
        '{"id":"p","name":"P","permissions":["commands"],"rules":['
        '{"do":"command","name":"shrug","insert":"EXPANDED"}]}',
      );
      final engine = FakeTdEngine(loggedIn: true)
        ..addChat(10, 'A bot', order: 300, userId: 77)
        ..addChat(11, 'A person', order: 200, userId: 78);
      final client = await startClient(engine, mods: mods);
      await until(() => client.chats.length >= 2);
      engine.emit({
        '@type': 'updateUser',
        'user': {
          'id': 77,
          'first_name': 'Bot',
          'type': {'@type': 'userTypeBot'},
        },
      });
      await pump(30);
      String lastText() =>
          ((engine.requests.lastWhere(
                        (r) => r['@type'] == 'sendMessage',
                      )['input_message_content']
                      as Map)['text']
                  as Map)['text']
              as String;
      await client.sendText(10, '/shrug');
      expect(lastText(), '/shrug');
      await client.sendText(11, '/shrug');
      expect(lastText(), 'EXPANDED');
    });
  });

  group('Telegram pending bridge owner', () {
    test('retiring during flush leaves new account events pending', () async {
      final engine = FakeTdEngine(loggedIn: true)..addChat(10, 'First');
      final dir = await Directory.systemTemp.createTemp('tg-batch-');
      addTearDown(() => dir.delete(recursive: true));
      final batches = <Map<String, Object?>>[];
      late final TelegramService service;
      void admit(int id) {
        final client = service.client!;
        client.onLiveMessage!(client.visibleMessage(10, id)!, client.chats[10]!);
      }

      service = TelegramService(
        keys: _keys,
        engineFactory: () => engine,
        directory: () async => dir,
        readAccount: () => {'enabled': true, 'dbKey': _dbKey},
        writeAccount: (_) async {},
        readMods: () => null,
        writeMods: (_) async {},
        readBridge: () => {
          'chats': [10],
        },
        bridgeOut: (batch) {
          batches.add(batch);
          if (batches.length == 1) {
            service.retireBridgeBatches();
            admit(2);
          }
        },
      );
      await service.start();
      await until(() => service.client?.chats.containsKey(10) == true);
      for (final id in [1, 2]) {
        engine.emit({
          '@type': 'updateNewMessage',
          'message': FakeTdEngine.message(id: id, chatId: 10, text: 'row$id'),
        });
      }
      await pump(0);
      service.retireBridgeBatches();
      expect(batches, isEmpty);
      for (var i = 0; i < 20; i++) {
        admit(1);
      }
      expect(batches, hasLength(1));
      expect(batches.single['items'], hasLength(20));
      service.dispose();
      expect(batches, hasLength(2));
      expect((batches.last['items'] as List).single['text'], 'row2');
    });

    for (final scenario in [
      'stop',
      'restart',
      'actor change',
      'same actor login',
      'challenge',
      'unknown startup',
      'name',
      'logout',
      'disable',
      'unproved restart',
      'profile',
      'profile restart',
      'profile missing',
      'login challenge same user',
    ]) {
      test(scenario, () async {
        final first = FakeTdEngine(loggedIn: true)
          ..addChat(10, 'First')
          ..addChat(11, 'Second');
        final held = _DelayedStartupEngine('getMe');
        final next = scenario == 'unproved restart'
            ? held
            : FakeTdEngine(
                loggedIn: scenario != 'challenge',
                selfId: scenario == 'actor change' ? 2 : 1,
              );
        next.addChat(10, 'First', userId: 55);
        final dir = await Directory.systemTemp.createTemp('tg-turn-');
        addTearDown(() => dir.delete(recursive: true));
        final batches = <Map<String, Object?>>[];
        var created = 0;
        Object? profile = Object();
        final service = TelegramService(
          bridgeOwner: () => profile,
          keys: _keys,
          engineFactory: () => created++ == 0 ? first : next,
          directory: () async => dir,
          readAccount: () => {'enabled': true, 'dbKey': _dbKey},
          writeAccount: (_) async {},
          readMods: () => null,
          writeMods: (_) async {},
          readBridge: () => {
            'chats': [10, 11],
          },
          bridgeOut: batches.add,
        );
        await service.start();
        await until(() => service.client?.chats.length == 2);
        void emit(FakeTdEngine engine, int chat, int id) => engine.emit({
          '@type': 'updateNewMessage',
          'message': FakeTdEngine.message(id: id, chatId: chat, text: 'row$id'),
        });
        void auth(String type) => first.emit({
          '@type': 'updateAuthorizationState',
          'authorization_state': {'@type': type},
        });
        emit(first, 10, 1);
        emit(first, 11, 2);
        await pump(0);
        expect(batches, isEmpty);
        switch (scenario) {
          case 'profile' || 'profile missing':
            profile = scenario == 'profile' ? Object() : null;
            emit(first, 10, 3);
          case 'profile restart':
            await service.stop();
            profile = Object();
            await service.start();
            await until(() => service.client?.chats.containsKey(10) == true);
          case 'login challenge same user':
            auth('authorizationStateWaitPhoneNumber');
            auth('authorizationStateReady');
            await pump(0);
            emit(first, 10, 3);
          case 'logout':
            await service.client!.logOut();
          case 'disable':
            await service.disable();
          case 'same actor login':
            auth('authorizationStateLoggingOut');
            auth('authorizationStateReady');
            await pump(0);
            emit(first, 10, 3);
          case 'unknown startup':
            auth('authorizationStateUnknown');
          case 'name':
            first.emit({
              '@type': 'updateUser',
              'user': {'@type': 'user', 'id': 1, 'first_name': 'Renamed'},
            });
          default:
            await service.stop();
            if (scenario != 'stop') {
              await service.start();
              if (scenario == 'unproved restart') {
                await held.entered.future;
              } else if (scenario == 'challenge') {
                await until(() => service.client?.auth == TgAuth.waitPhone);
              } else {
                await until(
                  () => service.client?.chats.containsKey(10) == true,
                );
                emit(next, 10, 3);
              }
            }
        }
        await pump(0);
        expect(batches, isEmpty);
        service.dispose();
        if (scenario == 'unproved restart') held.release.complete();
        final texts = [
          for (final batch in batches)
            for (final item in batch['items'] as List) (item as Map)['text'],
        ];
        expect(texts, switch (scenario) {
          'stop' || 'name' => ['row1', 'row2'],
          'restart' => ['row1', 'row2', 'row3'],
          'same actor login' ||
          'actor change' ||
          'login challenge same user' => ['row3'],
          _ => <String>[],
        });
      });
    }
  });

  group('the bridge respects mods', () {
    for (final scenario in ['mixed', 'saved', 'all off', 'capacity']) {
      test('unissued Telegram relay respects $scenario changes', () async {
        final engine = FakeTdEngine(loggedIn: true)
          ..addChat(10, 'First')
          ..addChat(11, 'Second')
          ..addChat(12, 'Saved', userId: 1);
        final relayed = <Map<String, Object?>>[];
        final service = TelegramService(
          keys: _keys,
          engineFactory: () => engine,
          directory: () async => Directory.systemTemp,
          readAccount: () => {'enabled': true, 'dbKey': _dbKey},
          writeAccount: (_) async {},
          readMods: () => null,
          writeMods: (_) async {},
          readBridge: () => {
            'saved': true,
            'chats': [10, 11],
          },
          bridgeOut: relayed.add,
        );
        await service.start();
        await until(() => service.client?.chats.length == 3);
        expect(service.client!.chats[12]!.kind, TgChatKind.saved);
        void emit(int chatId, int id) => engine.emit({
          '@type': 'updateNewMessage',
          'message': FakeTdEngine.message(
            id: id,
            chatId: chatId,
            text: 'row$id',
          ),
        });
        emit(10, 1);
        emit(11, 2);
        emit(12, 3);
        await pump(0);
        expect(relayed, isEmpty);
        final settings = service.bridge;
        if (scenario != 'saved') settings.setChat(10, false);
        if (scenario == 'all off') settings.setChat(11, false);
        if (scenario == 'saved' || scenario == 'all off') {
          settings.savedMessages = false;
        }
        service.saveBridge();
        if (scenario == 'mixed' || scenario == 'capacity') {
          settings.setChat(10, true);
        }
        if (scenario == 'saved') settings.savedMessages = true;
        service.saveBridge();
        emit(scenario == 'saved' ? 12 : 10, 4);
        if (scenario == 'capacity') {
          for (var id = 5; id <= 20; id++) {
            emit(11, id);
          }
        }
        await pump(0);
        expect(relayed.length, scenario == 'capacity' ? 1 : 0);
        service.dispose();
        final texts = [
          for (final batch in relayed)
            for (final item in batch['items'] as List) (item as Map)['text'],
        ];
        expect(texts, switch (scenario) {
          'mixed' => ['row2', 'row3', 'row4'],
          'capacity' => [for (var id = 2; id <= 20; id++) 'row$id'],
          'saved' => ['row1', 'row2', 'row4'],
          _ => <String>[],
        });
        if (scenario == 'all off') expect(relayed, isEmpty);
      });
    }

    test('messages hidden by the user are not relayed', () async {
      final engine = FakeTdEngine(loggedIn: true)
        ..addChat(10, 'Alice', order: 300);
      final relayed = <Map<String, Object?>>[];
      Map<String, Object?>? mods;
      Map<String, Object?>? bridge = {
        'saved': false,
        'chats': [10],
      };
      final service = TelegramService(
        keys: _keys,
        engineFactory: () => engine,
        directory: () async => Directory.systemTemp,
        readAccount: () => {'enabled': true, 'dbKey': _dbKey},
        writeAccount: (_) async {},
        readMods: () =>
            mods ??
            {
              'hidden': ['secret'],
            },
        writeMods: (m) => mods = m,
        readBridge: () => bridge,
        writeBridge: (b) => bridge = b,
        bridgeOut: relayed.add,
      );
      await service.start();
      await until(() => service.client?.auth == TgAuth.ready);
      await until(() => service.client!.chats.containsKey(10));
      engine.emit({
        '@type': 'updateNewMessage',
        'message': FakeTdEngine.message(id: 1, chatId: 10, text: 'a secret'),
      });
      engine.emit({
        '@type': 'updateNewMessage',
        'message': FakeTdEngine.message(id: 2, chatId: 10, text: 'fine'),
      });
      await pump(50);
      service.dispose();
      final texts = [
        for (final batch in relayed)
          for (final item in batch['items'] as List) (item as Map)['text'],
      ];
      expect(texts, ['fine']);
    });
  });

  group('models', () {
    test('odd TDLib shapes degrade instead of throwing', () {
      expect(TgMessage.parse(null), isNull);
      expect(TgMessage.parse({'id': 1}), isNull);
      expect(TgContent.parse(42).kind, TgContentKind.other);
      expect(TgContent.parse({'@type': 'messagePoll'}).typeName, 'messagePoll');
      expect(tdInt('9007199254740993'), 9007199254740993);
      expect(tdText('a' * 500, 10).length, 10);
    });

    test('out-of-range message and edit dates are rejected', () {
      final message = FakeTdEngine.message(id: 1, chatId: 10, text: 'safe');
      expect(TgMessage.parse({...message, 'date': 8640000000001}), isNull);
      expect(TgMessage.parse({...message, 'date': -8640000000001}), isNull);
      expect(TgMessage.parse({...message, 'date': 8640000000000}), isNotNull);
      expect(TgMessage.parse({...message, 'edit_date': 8640000000001}), isNull);
      expect(TgMessage.parse({...message, 'edit_date': 0})!.editedAt, isNull);
    });

    test('reactions are bounded', () {
      final (counts, _) = TgMessage.parseReactions({
        'reactions': {
          'reactions': [
            for (var i = 0; i < 100; i++)
              {
                'type': {'@type': 'reactionTypeEmoji', 'emoji': 'e$i'},
                'total_count': 1,
              },
          ],
        },
      });
      expect(counts.length, maxTelegramReactions);
    });
  });
}

/// A fake whose close takes a while, like TDLib closing its database.
class _SlowCloseEngine extends FakeTdEngine {
  _SlowCloseEngine({required this.onOpen, required this.onClosed})
    : super(loggedIn: true) {
    onOpen();
  }

  final void Function() onOpen;
  final void Function() onClosed;
  bool _counted = true;

  @override
  Future<void> close() async {
    await Future<void>.delayed(const Duration(milliseconds: 60));
    await super.close();
    if (_counted) {
      _counted = false;
      onClosed();
    }
  }
}
