import 'dart:async';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_profile.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

const _left = {'@type': 'chatMemberStatusLeft'};
const _creator = {'@type': 'chatMemberStatusCreator', 'is_member': true};
const _publisher = {
  '@type': 'chatMemberStatusAdministrator',
  'rights': {'@type': 'chatAdministratorRights', 'can_post_messages': true},
};

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(-1005, 'News', type: 'channel')['type'] = {
      '@type': 'chatTypeSupergroup',
      'supergroup_id': 5,
      'is_channel': true,
    };
  }
  Map<String, Object?> status = _left;
  String handle = 'news_test';
  String answer = 'chatJoinResultSuccess';
  int joins = 0;
  Completer<void>? paused;
  Map<String, dynamic> get group => {
    '@type': 'supergroup',
    'id': 5,
    'member_count': 17,
    'usernames': {
      'active_usernames': [handle],
    },
    'is_channel': true,
    'status': status,
  };
  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    switch (request['@type']) {
      case 'getChat':
        return chats[request['chat_id']]!;
      case 'getSupergroup':
        final snapshot = group;
        await paused?.future;
        return snapshot;
      case 'getSupergroupFullInfo':
        return {'@type': 'supergroupFullInfo', 'description': 'Announcements'};
      case 'joinChat':
        joins++;
        return {'@type': answer, 'chat_id': request['chat_id']};
      default:
        return super.send(request, timeout: timeout);
    }
  }
}

void main() {
  late _Engine engine;
  late TelegramClient client;
  late TgChat channel;
  late TelegramProfile profile;
  bool current() => true;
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
    channel = client.chats[-1005]!;
    profile = TelegramProfile(client, client.bridgeLogin!, chat: channel);
  });
  test(
    'M30 only a current publisher role enables the channel composer',
    () async {
      expect(channel.canPost, isFalse);
      engine.status = _creator;
      await client.refreshChannelRole(channel);
      expect(channel.canPost, isTrue);
      final draft = client.saveDraft(client.bridgeLogin!, channel.id, 'Keep');
      engine.status = _left;
      engine.emit({'@type': 'updateSupergroup', 'supergroup': engine.group});
      await Future<void>.delayed(Duration.zero);
      expect(channel.canPost, isFalse);
      expect(client.draftOf(channel.id), same(draft));
      engine.status = _publisher;
      engine.emit({'@type': 'updateSupergroup', 'supergroup': engine.group});
      await Future<void>.delayed(Duration.zero);
      expect(channel.canPost, isTrue);
    },
  );
  test(
    'M30 stale role replies cannot restore posting after demotion',
    () async {
      engine.status = _publisher;
      engine.paused = Completer();
      final pending = client.refreshChannelRole(channel);
      engine.status = _left;
      engine.emit({'@type': 'updateSupergroup', 'supergroup': engine.group});
      await Future<void>.delayed(Duration.zero);
      engine.paused!.complete();
      await pending;
      expect(channel.canPost, isFalse);
    },
  );
  test('M30 joining checks public name and current membership again', () async {
    final details = await profile.load();
    expect(details.canJoin, isTrue);
    expect(engine.joins, 0);
    engine.handle = 'changed';
    expect(
      await profile.joinConfirmed(details, stillCurrent: current),
      TelegramJoin.rejected,
    );
    engine.handle = 'news_test';
    engine.status = _creator;
    expect(
      await profile.joinConfirmed(details, stillCurrent: current),
      TelegramJoin.rejected,
    );
    expect(engine.joins, 0);
  });
  for (final result in {
    'chatJoinResultSuccess': TelegramJoin.joined,
    'chatJoinResultRequestSent': TelegramJoin.requested,
    'chatJoinResultGuardBotApprovalRequired': TelegramJoin.rejected,
  }.entries) {
    test(
      'M30 public join handles ${result.key} without a second attempt',
      () async {
        engine.answer = result.key;
        final details = await profile.load();
        expect(
          await profile.joinConfirmed(details, stillCurrent: current),
          result.value,
        );
        expect(
          await profile.joinConfirmed(details, stillCurrent: current),
          TelegramJoin.rejected,
        );
        expect(engine.joins, 1);
        expect(channel.canPost, isFalse);
      },
    );
  }
}
