import 'dart:async';
import 'dart:io';

import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_invites.dart';
import 'package:conest/src/telegram/telegram_members.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(-10, 'Book club', type: 'group')['type'] = {
      '@type': 'chatTypeBasicGroup',
      'basic_group_id': 10,
    };
    addChat(-11, 'Study', type: 'group')['type'] = {
      '@type': 'chatTypeSupergroup',
      'supergroup_id': 11,
      'is_channel': false,
    };
  }
  bool contact = true;
  bool invite = true;
  bool renamed = false;
  bool timeoutOnAdd = false;
  Completer<void>? paused;
  final checking = Completer<void>();
  final added = <Map<String, Object?>>[];
  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    switch (request['@type']) {
      case 'getChat':
        final chat = chats[request['chat_id']]!;
        return {
          ...chat,
          if (renamed) 'title': 'Other',
          'permissions': {
            '@type': 'chatPermissions',
            'can_invite_users': invite,
          },
        };
      case 'getChatMember':
        if (paused != null) {
          checking.complete();
          await paused!.future;
        }
        return {
          '@type': 'chatMember',
          'member_id': {'@type': 'messageSenderUser', 'user_id': selfId},
          'status': {'@type': 'chatMemberStatusMember'},
        };
      case 'searchContacts':
        requests.add(request);
        return {
          '@type': 'users',
          'user_ids': [7, 8],
        };
      case 'getUser':
        final id = request['user_id'];
        return {
          '@type': 'user',
          'id': id,
          'first_name': 'Alex$id',
          'is_contact': contact,
          'type': {'@type': 'userTypeRegular'},
        };
      case 'addChatMember':
      case 'addChatMembers':
        added.add(request);
        if (timeoutOnAdd) throw TimeoutException('fixture');
        return {
          '@type': 'failedToAddMembers',
          'failed_to_add_members': [
            if (request['user_ids'] != null)
              {'@type': 'failedToAddMember', 'user_id': 8},
          ],
        };
      default:
        return super.send(request, timeout: timeout);
    }
  }
}

void main() {
  late _Engine engine;
  late TelegramClient client;
  bool current() => true;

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
  });

  Future<TelegramCreation> prepare(int id) async {
    final creator = (await TelegramCreation.additions(
      client,
      client.chats[id]!,
      stillCurrent: current,
    ))!;
    addTearDown(creator.close);
    await creator.directory.search('', stillCurrent: current);
    expect(creator.review('Any title'), isNull);
    expect(creator.choose(creator.directory.peers.first, true), isTrue);
    return creator;
  }

  test(
    'M30 only effective Telegram group rights grant invitation capacity',
    () async {
      final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) expect(TelegramInvites.nativeLimit, mode == '1');
      int limit(TelegramRole role, bool defaults, bool own) =>
          TelegramInvites.limit(true, role, defaults, own);
      expect(limit(TelegramRole.absent, true, true), 0);
      expect(limit(TelegramRole.restricted, true, false), 0);
      expect(limit(TelegramRole.restricted, false, true), 0);
      expect(limit(TelegramRole.restricted, true, true), 20);
      expect(limit(TelegramRole.administrator, true, false), 0);
      expect(limit(TelegramRole.administrator, false, true), 20);
      expect(limit(TelegramRole.owner, false, false), 20);
      engine.invite = false;
      expect(
        await TelegramCreation.additions(
          client,
          client.chats[-10]!,
          stillCurrent: current,
        ),
        isNull,
      );
      expect(
        engine.requests.where((r) => r['@type'] == 'searchContacts'),
        isEmpty,
      );
    },
  );

  test(
    'M30 one reviewed basic-group contact receives no forwarded history',
    () async {
      final creator = await prepare(-10);
      expect(creator.limit, 1);
      expect(creator.choose(creator.directory.peers.last, true), isFalse);
      final review = creator.review('Ignored')!;
      expect(review.title, 'Book club');
      expect(engine.added, isEmpty);
      final result = await creator.createConfirmed(
        review,
        stillCurrent: current,
      );
      expect(result?.failed, isEmpty);
      expect(result?.chat?.id, -10);
      expect(
        await creator.createConfirmed(review, stillCurrent: current),
        isNull,
      );
      expect(engine.added.single, {
        '@type': 'addChatMember',
        'chat_id': -10,
        'user_id': 7,
        'forward_limit': 0,
      });
    },
  );

  test(
    'M30 supergroup invitation reports partial failures for reviewed users',
    () async {
      final creator = await prepare(-11);
      expect(creator.limit, 20);
      expect(creator.choose(creator.directory.peers.last, true), isTrue);
      final result = await creator.createConfirmed(
        creator.review('')!,
        stillCurrent: current,
      );
      expect(result?.failed?.single.userId, 8);
      expect(engine.added.single, {
        '@type': 'addChatMembers',
        'chat_id': -11,
        'user_ids': [7, 8],
      });
    },
  );

  test(
    'M30 rename, revoked rights, contact removal and stale role responses block adds',
    () async {
      final creator = await prepare(-10);
      final review = creator.review('')!;
      Future<TelegramRoomResult?> send() =>
          creator.createConfirmed(review, stillCurrent: current);
      engine.renamed = true;
      expect(await send(), isNull);
      engine.renamed = false;
      engine.contact = false;
      expect(await send(), isNull);
      engine.contact = true;
      engine.invite = false;
      expect(await send(), isNull);
      engine.invite = true;
      engine.paused = Completer<void>();
      final waiting = send();
      await engine.checking.future.timeout(const Duration(seconds: 2));
      engine.emit({
        '@type': 'updateChatPermissions',
        'chat_id': -10,
        'permissions': {'can_invite_users': false},
      });
      await Future<void>.delayed(Duration.zero);
      engine.paused!.complete();
      expect(await waiting, isNull);
      expect(creator.current, isFalse);
      expect(engine.added, isEmpty);
    },
  );

  test('M30 uncertain add consumes confirmation', () async {
    final creator = await prepare(-10);
    final review = creator.review('')!;
    engine.timeoutOnAdd = true;
    await expectLater(
      creator.createConfirmed(review, stillCurrent: current),
      throwsA(isA<TimeoutException>()),
    );
    expect(
      await creator.createConfirmed(review, stillCurrent: current),
      isNull,
    );
    expect(engine.added, hasLength(1));
  });
}
