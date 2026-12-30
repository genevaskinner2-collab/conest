import 'dart:async';
import 'dart:io';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_bridge.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_members.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:conest/src/ui/telegram_chats_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

const _member = {'@type': 'chatMemberStatusMember'};
const _left = {'@type': 'chatMemberStatusLeft'};
const _admin = {
  '@type': 'chatMemberStatusAdministrator',
  'rights': {'@type': 'chatAdministratorRights'},
};

Map<String, dynamic> _row(int id, Map status) => {
  '@type': 'chatMember',
  'member_id': {'@type': 'messageSenderUser', 'user_id': id},
  'status': status,
};

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(10, 'Book club', type: 'group');
    addChat(11, 'News', type: 'channel');
  }
  Map actor = _member;
  Map other = _admin;
  Completer<void>? barrier;
  final searched = Completer<void>();
  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    switch (request['@type']) {
      case 'getSupergroup':
        requests.add(request);
        return {
          '@type': 'supergroup',
          'id': 11,
          'is_channel': true,
          'status': actor,
        };
      case 'getChatMember':
        requests.add(request);
        final id = (request['member_id'] as Map)['user_id'] as int;
        return _row(id, id == selfId ? actor : other);
      case 'searchChatMembers':
        requests.add(request);
        if (!searched.isCompleted) searched.complete();
        await barrier?.future;
        return {
          '@type': 'chatMembers',
          'members': [
            _row(selfId, actor),
            _row(7, other),
            _row(7, other),
            _row(8, _left),
            {
              '@type': 'chatMember',
              'member_id': {'@type': 'messageSenderChat', 'chat_id': 12},
              'status': _admin,
            },
          ],
        };
      case 'getUser':
        requests.add(request);
        return {
          '@type': 'user',
          'id': request['user_id'],
          'first_name': 'Alex',
        };
      case 'createPrivateChat':
        requests.add(request);
        final id = request['user_id'] as int;
        return addChat(id, 'Alex', userId: id);
    }
    return super.send(request, timeout: timeout);
  }
}

class _Service extends Fake implements TelegramService {
  _Service(this.client);
  @override
  final TelegramClient client;
  @override
  final bridge = TelegramBridgeSettings();
  @override
  bool get bridgeAvailable => false;
  @override
  void addListener(VoidCallback listener) => client.addListener(listener);
  @override
  void removeListener(VoidCallback listener) => client.removeListener(listener);
}

class _Owner extends Fake implements MessengerController {
  _Owner(TelegramClient client) : telegram = _Service(client);
  @override
  final _Service telegram;
  @override
  Null get identity => null;
}

void main() {
  late _Engine engine;
  late TelegramClient client;
  setUp(() {
    engine = _Engine();
    client = TelegramClient(
      engine: engine,
      keys: const TelegramApiKeys(1, 'fixture'),
      databaseKey: 'fixture',
      databaseDirectory: 'unused',
      filesDirectory: 'unused',
    );
    addTearDown(client.dispose);
  });
  bool active() => true;

  group('M30 reviewed group', () {
    const id = (1 << 36) + 71;
    final ordinary = TgChat(
      id: -700,
      title: 'Group',
      kind: TgChatKind.group,
      supergroupId: id,
    );
    final channel = TgChat(
      id: -701,
      title: 'News',
      kind: TgChatKind.channel,
      supergroupId: id,
    );
    const group = {
      '@type': 'supergroup',
      'id': id,
      'is_channel': false,
      'is_forum': false,
      'is_direct_messages_group': false,
      'is_broadcast_group': false,
      'paid_message_star_count': '0',
      'status': _member,
    };
    final review = TelegramMembers.reviewedGroup;

    test('checks the selected policy and exact peer identity', () {
      final mode =
          Platform.environment['CONEST_TELEGRAM_REVIEW_NATIVE'] ??
          Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) expect(TelegramMembers.nativeReview, mode == '1');
      expect(review(ordinary, group)?.role, TelegramRole.member);
      expect(review(channel, group), isNull);
      for (final change in [
        {'id': 71},
        {'id': '0x47'},
        {'@type': 'basicGroup'},
        {'is_channel': true},
        {'status': _left},
        {'paid_message_star_count': '00'},
        {'paid_message_star_count': 1},
      ]) {
        expect(review(ordinary, {...group, ...change}), isNull);
      }
      for (final key in group.keys) {
        expect(review(ordinary, {...group}..remove(key)), isNull, reason: key);
      }
    });

    test('only an active basic group without an upgrade is accepted', () {
      final basic = TgChat(
        id: -71,
        title: 'Basic',
        kind: TgChatKind.group,
        basicGroupId: 71,
      );
      const current = {
        '@type': 'basicGroup',
        'id': 71,
        'status': _member,
        'is_active': true,
        'upgraded_to_supergroup_id': 0,
      };
      expect(review(basic, current)?.role, TelegramRole.member);
      expect(review(basic, {...current, 'is_active': false}), isNull);
      expect(
        review(basic, {...current, 'upgraded_to_supergroup_id': id}),
        isNull,
      );
      for (final key in current.keys) {
        expect(review(basic, {...current}..remove(key)), isNull, reason: key);
      }
    });

    test('group owner and admin both have to prove visible identity', () {
      for (final anonymous in [false, true, null]) {
        final owner = {
          '@type': 'chatMemberStatusCreator',
          'is_member': true,
          'is_anonymous': anonymous,
        };
        final admin = {
          ..._admin,
          'rights': {
            '@type': 'chatAdministratorRights',
            'is_anonymous': anonymous,
          },
        };
        for (final status in [owner, admin]) {
          final member = review(ordinary, {...group, 'status': status});
          expect(member != null, anonymous == false);
        }
      }
    });

    test('signed and sender-visible channels cannot post after review', () {
      final data = {
        ...group,
        'is_channel': true,
        'status': {
          ..._admin,
          'rights': {
            '@type': 'chatAdministratorRights',
            'can_post_messages': true,
          },
        },
        'sign_messages': false,
        'show_message_sender': false,
      };
      final authority = review(channel, data)!;
      expect(authority.publisher, isTrue);
      expect(authority.role, TelegramRole.administrator);
      for (final key in ['sign_messages', 'show_message_sender']) {
        expect(review(channel, {...data, key: true}), isNull);
        expect(review(channel, {...data}..remove(key)), isNull);
      }
    });

    test('personal restrictions survive the authority check', () {
      const permissions = {'@type': 'chatPermissions', 'can_send_polls': false};
      const status = {
        '@type': 'chatMemberStatusRestricted',
        'is_member': true,
        'permissions': permissions,
      };
      final authority = review(ordinary, {...group, 'status': status})!;
      expect(authority.role, TelegramRole.restricted);
      expect(authority.permissions, same(permissions));
      expect(authority.publisher, isFalse);
    });
  });

  test(
    'M30 only a current group member can open an exact member dialog',
    () async {
      final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) expect(TelegramMembers.native, mode == '1');
      await client.start();
      await Future<void>.delayed(Duration.zero);
      final directory = client.memberDirectory(client.chats[10]!)!;
      expect(await directory.search('@Alex', stillCurrent: active), isTrue);
      final alex = directory.peers.single;
      expect(alex.userId, 7);
      expect(alex.role, TelegramRole.administrator);
      expect(
        engine.requests.where((r) => r['@type'] == 'searchPublicChat'),
        isEmpty,
      );
      expect(
        engine.requests.singleWhere((r) => r['@type'] == 'searchChatMembers'),
        {
          '@type': 'searchChatMembers',
          'chat_id': 10,
          'query': '@Alex',
          'limit': 200,
        },
      );
      engine.other = _left;
      expect(await directory.select(alex, stillCurrent: active), isNull);
      expect(directory.peers, isEmpty);
      expect(
        engine.requests.where((r) => r['@type'] == 'createPrivateChat'),
        isEmpty,
      );
      engine.other = _admin;
      expect(await directory.search('', stillCurrent: active), isTrue);
      expect(await directory.select(alex, stillCurrent: active), isNull);
      final dialog = await directory.select(
        directory.peers.single,
        stillCurrent: active,
      );
      expect(dialog?.id, 7);
      expect(
        engine.requests.where((r) => r['@type'] == 'sendMessage'),
        isEmpty,
      );
    },
  );

  test(
    'M30 a channel demotion invalidates the member request before publication',
    () async {
      await client.start();
      await Future<void>.delayed(Duration.zero);
      final channel = client.chats[11]!;
      expect(client.memberDirectory(channel), isNull);
      engine.actor = _admin;
      await client.refreshChannelRole(channel);
      expect(channel.canPost, isFalse);
      final directory = client.memberDirectory(channel)!;
      engine.barrier = Completer<void>();
      final loading = directory.search('', stillCurrent: active);
      await engine.searched.future.timeout(const Duration(seconds: 2));
      engine.emit({
        '@type': 'updateSupergroup',
        'supergroup': {
          '@type': 'supergroup',
          'id': 11,
          'is_channel': true,
          'status': _member,
        },
      });
      await Future<void>.delayed(Duration.zero);
      engine.barrier!.complete();
      expect(await loading, isFalse);
      expect(directory.current, isFalse);
      expect(directory.peers, isEmpty);
      expect(client.memberDirectory(channel), isNull);
    },
  );

  test(
    'M30 sender updates use a scoped signal and skip unrelated inbox refreshes',
    () async {
      engine.addChat(24, 'Contact', userId: 34);
      await client.start();
      await Future<void>.delayed(Duration.zero);
      var full = 0;
      var visible = 0;
      client.addListener(() => full++);
      final sender = client.senderName(42);
      void changed() => visible++;
      sender.addListener(changed);
      expect(client.senderName(42), same(sender));
      void name(int id, String text) => engine.emit({
        '@type': 'updateUser',
        'user': {'@type': 'user', 'id': id, 'first_name': text},
      });
      for (var i = 100; i < 1100; i++) {
        name(i, 'User $i');
      }
      name(42, 'Active sender');
      name(42, 'Active sender');
      await Future<void>.delayed(Duration.zero);
      expect(sender.value, 'Active sender');
      expect(client.nameOf(1099), 'User 1099');
      expect(visible, 1);
      expect(full, 0);
      name(34, 'Contact');
      name(34, 'Renamed');
      name(34, 'Renamed');
      await Future<void>.delayed(Duration.zero);
      expect(client.chats[24]!.title, 'Renamed');
      expect(full, 1);
      engine.emit({
        '@type': 'updateNewChat',
        'chat': engine.addChat(24, 'Other', userId: 35),
      });
      await Future<void>.delayed(Duration.zero);
      full = 0;
      name(34, 'Old title');
      name(35, 'Current');
      await Future<void>.delayed(Duration.zero);
      expect(client.chats[24]!.title, 'Current');
      expect(full, 1);
      sender.removeListener(changed);
      final replacement = client.senderName(42);
      expect(replacement, isNot(same(sender)));
      replacement.addListener(changed);
      client.retireSession();
      expect(replacement.value, isEmpty);
      name(42, 'Stale');
      await Future<void>.delayed(Duration.zero);
      expect(visible, 1);
      replacement.removeListener(changed);
    },
  );

  testWidgets(
    'M30 visible group sender changes do not refresh the whole inbox',
    (tester) async {
      engine.history[10]!.add(
        FakeTdEngine.message(id: 42, chatId: 10, text: 'Hello', sender: 7),
      );
      await client.start();
      await tester.pump();
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: TelegramChatScreen(controller: _Owner(client), chatId: 10),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Hello'), findsOneWidget);
      var refreshes = 0;
      client.addListener(() => refreshes++);
      for (final name in ['Author A', 'Author B']) {
        engine.emit({
          '@type': 'updateUser',
          'user': {'@type': 'user', 'id': 7, 'first_name': name},
        });
        await tester.pumpAndSettle();
        expect(find.text(name), findsOneWidget);
        expect(refreshes, 0);
      }
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'M30 chat menu opens a member dialog without joining or messaging',
    (tester) async {
      final owner = _Owner(client);
      await client.start();
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => openTelegramChat(
                  context,
                  owner,
                  10,
                  client: client,
                  actor: client.selfUserId,
                ),
                child: const Text('Open group'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open group'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('telegram-chat-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('telegram-chat-members')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('telegram-new-group')), findsNothing);
      expect(
        find.byKey(const ValueKey('telegram-directory-saved')),
        findsNothing,
      );
      await tester.tap(find.text('Alex'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('telegram-directory-query')),
        findsNothing,
      );
      expect(
        engine.requests.lastWhere((r) => r['@type'] == 'openChat')['chat_id'],
        7,
      );
      expect(
        engine.requests.where(
          (r) => r['@type'] == 'joinChat' || r['@type'] == 'sendMessage',
        ),
        isEmpty,
      );
    },
  );
}
