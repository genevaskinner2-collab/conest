import 'dart:async';
import 'dart:io';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_forward.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_posting.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

const _member = {'@type': 'chatMemberStatusMember'};
const _owner = {'@type': 'chatMemberStatusCreator', 'is_member': true};
const _restricted = {
  '@type': 'chatMemberStatusRestricted',
  'is_member': true,
  'permissions': {
    '@type': 'chatPermissions',
    'can_send_basic_messages': true,
    'can_send_voice_notes': true,
  },
};

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(
      2,
      'Peer',
      messages: [
        FakeTdEngine.message(
          id: 9,
          chatId: 2,
          content: {
            '@type': 'messagePhoto',
            'photo': {
              'sizes': [
                {
                  'photo': {'id': 12, 'size': 6},
                },
              ],
            },
          },
        ),
      ],
    );
    addChat(-12, 'Group', type: 'group')['type'] = {
      '@type': 'chatTypeBasicGroup',
      'basic_group_id': 12,
    };
    addChat(-1005, 'Supergroup', type: 'group')['type'] = {
      '@type': 'chatTypeSupergroup',
      'supergroup_id': 5,
      'is_channel': false,
    };
  }
  Map role = _member;
  Completer<void>? wait;
  Completer<void>? forwarding;

  Map<String, dynamic> group(int id) => {
    '@type': id == 12 ? 'basicGroup' : 'supergroup',
    'id': id,
    'is_active': true,
    'is_channel': false,
    'status': role,
  };

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    switch (request['@type']) {
      case 'getBasicGroup':
      case 'getSupergroup':
        final answer = group(
          (request['basic_group_id'] ?? request['supergroup_id']) as int,
        );
        await wait?.future;
        return answer;
      case 'getMessageProperties':
        await forwarding?.future;
        return {'@type': 'messageProperties', 'can_be_forwarded': true};
      default:
        return super.send(request, timeout: timeout);
    }
  }
}

void main() {
  late _Engine engine;
  late TelegramClient client;
  setUp(() async {
    final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramPosting.native, mode == '1');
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
    await client.loadOlder(2);
  });

  test('M30 poll forwarding requires an explicit grant', () {
    final group = client.chats[-12]!;
    const defaults = {
      '@type': 'chatPermissions',
      'can_send_basic_messages': true,
      'can_send_polls': true,
    };
    expect(group.permits(TgContentKind.poll), isFalse);
    group.restrictPermissions(defaults);
    group.applyRole(1, null, publisher: false);
    expect(group.permits(TgContentKind.poll), isTrue);
    group.applyRole(2, _restricted['permissions'], publisher: false);
    expect(group.permits(TgContentKind.poll), isFalse);
    expect(group.canPost, isTrue);
  });

  test('M30 video note rights never follow ordinary video or voice', () {
    final group = client.chats[-12]!;
    const defaults = {
      '@type': 'chatPermissions',
      'can_send_basic_messages': true,
      'can_send_voice_notes': true,
      'can_send_videos': true,
    };
    expect(TelegramPosting.mask(null) & TelegramPosting.videoNotes, 0);
    group.restrictPermissions({...defaults, 'can_send_video_notes': true});
    group.applyRole(1, null, publisher: false);
    expect(group.permits(TgContentKind.videoNote), isTrue);
    group.applyRole(2, defaults, publisher: false);
    expect(group.permits(TgContentKind.videoNote), isFalse);
    expect(group.permits(TgContentKind.video), isTrue);
    expect(group.permits(TgContentKind.voice), isTrue);
    group.applyRole(2, {
      ...defaults,
      'can_send_video_notes': true,
    }, publisher: false);
    expect(group.permits(TgContentKind.videoNote), isTrue);
    group.restrictPermissions(defaults);
    expect(group.permits(TgContentKind.videoNote), isFalse);
    expect(group.permits(TgContentKind.video), isTrue);
    expect(TelegramPosting.decide(1024, role: 4, channel: true), 0);
  });

  for (final id in [-12, -1005]) {
    test('M30 active group role bound media and reactions $id', () async {
      final group = client.chats[id]!;
      engine.role = _restricted;
      await client.refreshGroupRole(group);
      expect(group.canPost, isTrue);
      expect(group.permits(TgContentKind.voice), isTrue);
      for (final kind in [
        TgContentKind.document,
        TgContentKind.photo,
        TgContentKind.video,
        TgContentKind.audio,
      ]) {
        expect(group.permits(kind), isFalse);
      }
      expect(group.canReact, isFalse);
      await expectLater(client.react(id, 9, '👍'), throwsStateError);
      await expectLater(
        client.sendFile(id, '/synthetic/a.jpg', photo: (width: 8, height: 8)),
        throwsStateError,
      );
      await expectLater(
        client.sendFile(id, '/synthetic/a.pdf'),
        throwsStateError,
      );
      final source = client.messagesOf(2).single;
      final action = TelegramForward.prepare(client, source)!;
      expect(action.destinations().any((d) => d.id == id), isFalse);
      expect(
        engine.requests.where(
          (r) => ['sendMessage', 'addMessageReaction'].contains(r['@type']),
        ),
        isEmpty,
      );
      engine.role = _owner;
      await client.refreshGroupRole(group);
      expect(group.permits(TgContentKind.photo), isTrue);
      expect(action.destinations().any((d) => d.id == id), isTrue);
    });

    test('M30 a late group lookup cannot undo a revocation $id', () async {
      final group = client.chats[id]!;
      final draft = client.saveDraft(client.bridgeLogin!, id, 'Keep');
      engine.role = _owner;
      engine.wait = Completer();
      final pending = client.refreshGroupRole(group);
      engine.role = {'@type': 'chatMemberStatusLeft'};
      engine.emit(
        id == -12
            ? {'@type': 'updateBasicGroup', 'basic_group': engine.group(12)}
            : {'@type': 'updateSupergroup', 'supergroup': engine.group(5)},
      );
      await Future<void>.delayed(Duration.zero);
      engine.wait!.complete();
      await pending;
      expect(group.canPost, isFalse);
      expect(client.draftOf(id), same(draft));
      await expectLater(
        client.sendText(id, 'Keep', draft: draft),
        throwsStateError,
      );
      expect(
        engine.requests.where((r) => r['@type'] == 'sendMessage'),
        isEmpty,
      );
    });
  }

  test('M30 a changed media default stops an admitted destination', () async {
    final group = client.chats[-12]!;
    final forward = TelegramForward.prepare(
      client,
      client.messagesOf(2).single,
    )!;
    final target = forward.destinations().singleWhere((d) => d.id == -12);
    engine.forwarding = Completer();
    final pending = forward.send(target, stillCurrent: () => true);
    Future<void> photos(bool enabled) async {
      engine.emit({
        '@type': 'updateChatPermissions',
        'chat_id': group.id,
        'permissions': {'can_send_photos': enabled},
      });
      await Future<void>.delayed(Duration.zero);
    }

    await photos(false);
    await photos(true);
    expect(group.canPost, isTrue);
    expect(group.permits(TgContentKind.photo), isFalse);
    engine.forwarding!.complete();
    expect(await pending, TelegramForwardState.stale);
    expect(
      engine.requests.where((r) => r['@type'] == 'forwardMessages'),
      isEmpty,
    );
    await client.refreshGroupRole(group);
    expect(group.permits(TgContentKind.photo), isTrue);
  });
}
