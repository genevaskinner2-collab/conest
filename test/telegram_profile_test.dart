import 'dart:async';
import 'dart:io';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_inbox.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_profile.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(2, 'Peer')['notification_settings'] = settings;
    addChat(3, 'Channel', type: 'channel');
    addChat(4, 'Group', type: 'group')['notification_settings'] = settings;
  }
  final settings = <String, Object?>{
    '@type': 'chatNotificationSettings',
    'mute_for': 0,
    'use_default_mute_for': true,
    'show_preview': false,
    'sound_id': '-7',
    'disable_mention_notifications': true,
  };
  final edits = <Map<String, Object?>>[];
  String bio = 'About';
  Completer<void>? paused;

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    switch (request['@type']) {
      case 'getChat':
        return chats[request['chat_id']]!;
      case 'getScopeNotificationSettings':
        return {'@type': 'scopeNotificationSettings', 'mute_for': 0};
      case 'getUser':
        return {
          '@type': 'user',
          'id': request['user_id'],
          'first_name': 'Peer',
          'usernames': {
            'active_usernames': ['public_peer'],
          },
        };
      case 'getUserFullInfo':
        await paused?.future;
        return {
          '@type': 'userFullInfo',
          'bio': {'text': bio},
        };
      case 'getSupergroup':
        return {'@type': 'supergroup', 'id': 3, 'member_count': 17};
      case 'getSupergroupFullInfo':
        return {'@type': 'supergroupFullInfo', 'description': 'Announcements'};
      case 'setName':
      case 'setBio':
      case 'setChatNotificationSettings':
        edits.add(request);
        return {'@type': 'ok'};
      default:
        return super.send(request, timeout: timeout);
    }
  }
}

void main() {
  test('M30 temporary count-only summaries retain the marker floor', () {
    final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramInboxChange.native, mode == '1');
    final chat = TgChat(id: 2, title: 'Peer', kind: TgChatKind.private);
    bool apply(int count, Object? marker) => chat.applyInbox({
      'unread_count': count,
      'last_read_inbox_message_id': marker,
    });
    expect(apply(1, 17), isTrue);
    expect(chat.applyInbox({'unread_count': 1}), isTrue);
    expect(chat.currentInboxMarker, isNull);
    expect(apply(2, 16), isFalse);
    expect(apply(3, null), isFalse);
    expect(apply(3, -1), isFalse);
    expect(chat.unread, 1);
    expect(apply(1, 17), isTrue);
    expect(chat.currentInboxMarker, 17);
    expect(apply(1, 17), isFalse);
  });
  group('M30 Telegram profile', () {
    late _Engine engine;
    late TelegramClient client;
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
    });
    bool current() => true;

    test(
      'private peer details protect account edits and current settings',
      () async {
        final profile = TelegramProfile(
          client,
          client.bridgeLogin!,
          chat: client.chats[2]!,
        );
        final shown = await profile.load();
        expect(shown.username, 'public_peer');
        expect(shown.description, 'About');
        expect(shown.inherited, isTrue);
        expect(shown.muted, isFalse);
        expect(
          await profile.changeName(shown, 'No', stillCurrent: current),
          isFalse,
        );
        engine.settings['sound_id'] = '-500';
        expect(
          await profile.mute(shown, TelegramMute.hour, stillCurrent: current),
          isTrue,
        );
        expect(engine.edits.single, {
          '@type': 'setChatNotificationSettings',
          'chat_id': 2,
          'notification_settings': {
            ...engine.settings,
            'mute_for': 3600,
            'use_default_mute_for': false,
          },
        });
        expect(
          await profile.mute(shown, TelegramMute.day, stillCurrent: current),
          isFalse,
        );
      },
    );

    test('channel details stay available in read-only rooms', () async {
      final channel = client.chats[3]!;
      expect(channel.canPost, isFalse);
      final profile = TelegramProfile(
        client,
        client.bridgeLogin!,
        chat: channel,
      );
      final shown = await profile.load();
      expect(shown.members, 17);
      expect(shown.description, 'Announcements');
      expect(engine.edits, isEmpty);
    });

    test(
      'a different basic group cannot inherit reviewed notification changes',
      () async {
        final profile = TelegramProfile(
          client,
          client.bridgeLogin!,
          chat: client.chats[4]!,
        );
        final shown = await profile.load();
        expect(shown.muted, isFalse);
        engine.chats[4]!['type'] = {
          '@type': 'chatTypeBasicGroup',
          'basic_group_id': 44,
        };
        await expectLater(
          profile.mute(shown, TelegramMute.hour, stillCurrent: current),
          throwsStateError,
        );
        expect(engine.edits, isEmpty);
        await expectLater(profile.load(), throwsStateError);
      },
    );

    test(
      'own name preserves surname and bio edits reject changed text',
      () async {
        final profile = TelegramProfile(client, client.bridgeLogin!);
        final shown = await profile.load();
        expect(
          await profile.changeName(shown, 'Other', stillCurrent: current),
          isTrue,
        );
        expect(engine.edits.single, {
          '@type': 'setName',
          'first_name': 'Other',
          'last_name': 'Self',
        });
        final bio = await profile.load();
        engine.bio = 'Changed';
        expect(
          await profile.changeBio(bio, 'Stale', stillCurrent: current),
          isFalse,
        );
        expect(engine.edits, hasLength(1));
        final fresh = await profile.load();
        expect(
          await profile.changeBio(fresh, '', stillCurrent: current),
          isTrue,
        );
        expect(engine.edits.last, {'@type': 'setBio', 'bio': ''});
      },
    );
    test('sign-out cancels an outstanding profile mutation', () async {
      final profile = TelegramProfile(client, client.bridgeLogin!);
      final shown = await profile.load();
      engine.paused = Completer();
      final pending = expectLater(
        profile.changeBio(shown, 'Cancelled', stillCurrent: current),
        throwsStateError,
      );
      client.retireSession();
      engine.paused!.complete();
      await pending;
      expect(engine.edits, isEmpty);
    });
  });
}
