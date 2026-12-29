import 'dart:async';
import 'dart:io';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_invites.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true);
  final created = <Map<String, Object?>>[];
  bool contact = true;
  int autoDelete = 24 * 3600;
  bool timedOut = false;
  Completer<void>? paused;
  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    switch (request['@type']) {
      case 'searchContacts':
        return {
          '@type': 'users',
          'user_ids': [7, 8],
        };
      case 'getUser':
        final id = request['user_id'];
        return {
          '@type': 'user',
          'id': id,
          'first_name': 'Peer$id',
          'is_contact': contact,
          'type': {'@type': 'userTypeRegular'},
        };
      case 'getDefaultMessageAutoDeleteTime':
        await paused?.future;
        return {'@type': 'messageAutoDeleteTime', 'time': autoDelete};
      case 'createNewBasicGroupChat':
        created.add(request);
        if (timedOut) throw TimeoutException('fixture');
        return {
          '@type': 'createdBasicGroupChat',
          'chat_id': -10,
          'failed_to_add_members': {
            '@type': 'failedToAddMembers',
            'failed_to_add_members': [
              {'@type': 'failedToAddMember', 'user_id': 8},
            ],
          },
        };
      case 'getChat':
        return addChat(-10, 'Project', type: 'group');
      case 'createNewSupergroupChat':
        created.add(request);
        return addChat(-20, 'News', type: 'channel');
      default:
        return super.send(request, timeout: timeout);
    }
  }
}

void main() {
  test('M30 native and fallback invite reports preserve review order', () {
    final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramInvites.native, mode == '1');
    expect(TelegramInvites.failures(1, [2, 4, 7], [7, 2]), [0, 2]);
    expect(TelegramInvites.failures(1, [2, 4, 7], [7, 7]), isNull);
    expect(TelegramInvites.failures(1, [1], []), isNull);
    expect(TelegramInvites.failures(1, [2, 2], []), isNull);
    expect(TelegramInvites.failures(1, [2], [5]), isNull);
  });
  group('M30 Telegram room creation', () {
    late _Engine engine;
    late TelegramClient client;
    late TelegramCreation creator;
    bool valid() => true;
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
      creator = TelegramCreation(client, channel: false);
      await creator.directory.search('', stillCurrent: valid);
    });
    test(
      'only reviewed contacts are added and failures map to exact rows',
      () async {
        for (final member in creator.directory.peers) {
          expect(creator.choose(member, true), isTrue);
        }
        final review = creator.review('Project')!;
        expect(engine.created, isEmpty);
        final result = await creator.createConfirmed(
          review,
          stillCurrent: valid,
        );
        expect(result?.chat?.kind, TgChatKind.group);
        expect(result?.failed?.single.name, 'Peer8');
        expect(engine.created.single, {
          '@type': 'createNewBasicGroupChat',
          'title': 'Project',
          'user_ids': [7, 8],
          'message_auto_delete_time': 86400,
        });
        expect(
          await creator.createConfirmed(review, stillCurrent: valid),
          isNull,
        );
        expect(engine.created, hasLength(1));
      },
    );
    test('contact loss or changed selection invalidates the review', () async {
      final stale = creator.review('Project')!;
      creator.choose(creator.directory.peers.first, true);
      expect(await creator.createConfirmed(stale, stillCurrent: valid), isNull);
      engine.contact = false;
      expect(
        await creator.createConfirmed(
          creator.review('Project')!,
          stillCurrent: valid,
        ),
        isNull,
      );
      expect(engine.created, isEmpty);
    });
    test('a channel never forwards invitees', () async {
      final channel = TelegramCreation(client, channel: true);
      expect(channel.choose(creator.directory.peers.first, true), isFalse);
      final result = await channel.createConfirmed(
        channel.review('News')!,
        stillCurrent: valid,
      );
      expect(result?.chat?.kind, TgChatKind.channel);
      expect(engine.created.single['is_channel'], isTrue);
      expect(engine.created.single.containsKey('user_ids'), isFalse);
    });
    test(
      'login retirement while reading defaults aborts before creation',
      () async {
        engine.paused = Completer();
        final pending = creator.createConfirmed(
          creator.review('Project')!,
          stillCurrent: valid,
        );
        client.retireSession();
        engine.paused!.complete();
        expect(await pending, isNull);
        expect(engine.created, isEmpty);
      },
    );
    test('an uncertain reply consumes the confirmation', () async {
      final review = creator.review('Project')!;
      engine.timedOut = true;
      await expectLater(
        creator.createConfirmed(review, stillCurrent: valid),
        throwsA(isA<TimeoutException>()),
      );
      expect(
        await creator.createConfirmed(review, stillCurrent: valid),
        isNull,
      );
      expect(engine.created, hasLength(1));
    });
  });
}
