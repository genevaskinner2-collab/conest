import 'dart:async';
import 'dart:io';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_bridge.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_members.dart';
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
