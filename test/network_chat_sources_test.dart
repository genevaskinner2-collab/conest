import 'package:conest/src/conest_theme.dart';
import 'package:conest/src/discord/discord_service.dart';
import 'package:conest/src/matrix_service.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/models.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_bridge.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:conest/src/ui/matrix_room_screen.dart';
import 'package:conest/src/ui/network_chat_sources.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_discord.dart';
import 'support/fake_matrix_native.dart';
import 'support/fake_td_engine.dart';

class _Telegram extends Fake implements TelegramService {
  @override
  TelegramClient? client;
}

class _Controller extends Fake implements MessengerController {
  @override
  final _Telegram telegram = _Telegram();
  @override
  final telegramBridgeInbox = TelegramBridgeInbox();
  @override
  late DiscordService discord;
  @override
  MatrixClientService? matrixClient;
  @override
  AppMode appMode = AppMode.both;
  final hidden = <String>{};
  @override
  bool showsChatNetwork(String network) => !hidden.contains(network);
}

const _id = '!room:test';
const _room = {'roomId': _id, 'name': 'Room'};
Future<void> _login(MatrixClientService client) => client.signInWithPassword(
  homeserver: 'https://matrix.test',
  user: 'alice',
  password: 'fixture',
);

Future<MatrixClientService> _matrix(
  _Controller owner,
  FakeMatrixNative native,
) async {
  final client = MatrixClientService(
    api: native,
    store: () async => (path: '/store', passphrase: 'fixture'),
    onSession: (_) async {},
  );
  addTearDown(client.dispose);
  owner.matrixClient = client;
  await _login(client);
  return client;
}

Map<String, dynamic> _message(int id, String text) => {
  'event_id': 'event$id',
  'type': 'm.room.message',
  'sender': '@sender:test',
  'origin_server_ts': id,
  'content': {'msgtype': 'm.text', 'body': text},
};

Future<BuildContext> _landing(WidgetTester tester) async {
  await tester.pumpWidget(
    const MaterialApp(home: Scaffold(body: Text('Inbox'))),
  );
  return tester.element(find.text('Inbox'));
}

void main() {
  testWidgets(
    'Inbox relayed Telegram copies retire independently of the local client',
    (tester) async {
      final owner = _Controller();
      final inbox = owner.telegramBridgeInbox;
      final context = await _landing(tester);
      final source = TelegramBridgeChatSource(owner);
      void receive(String id, String text) {
        expect(
          inbox.accept({
            'chat': '12',
            'id': id,
            'title': 'Relay',
            'text': text,
            'at': '2025-01-01T00:00:00Z',
          }),
          isTrue,
        );
      }

      receive('1', 'Original');
      final stale = source.chats().single;
      expect(stale.matches('original'), isTrue);
      inbox.chats.clear();
      receive('2', 'Replacement');
      final fresh = source.chats().single;
      expect(fresh.session, isNot(same(stale.session)));
      expect(fresh.preview, 'Replacement');
      expect(stale.preview, isEmpty);
      expect(stale.matches('original'), isFalse);
      stale.open(context);
      expect(Navigator.of(context).canPop(), isFalse);
    },
  );

  test(
    'Inbox Matrix room order is immutable and shared across timeline updates',
    () async {
      final native = FakeMatrixNative(FakeMatrixHub())
        ..rooms = [
          {'roomId': '!invite:test', 'name': 'Invite', 'invited': true},
          _room,
          {'roomId': '!other:test', 'name': 'Other', 'unread': 9},
        ];
      final owner = _Controller();
      final matrix = await _matrix(owner, native);
      final source = MatrixChatSource(owner, ConestPalette());
      final first = matrix.orderedRooms;
      expect(first.map((room) => room.roomId), [
        '!other:test',
        _id,
        '!invite:test',
      ]);
      expect(() => first.clear(), throwsUnsupportedError);
      matrix.rooms.clear();
      expect(matrix.orderedRooms, same(first));
      expect(matrix.loadedTimeline('!invite:test'), isNull);
      final rows = source.chats();
      expect(rows.map((row) => row.id), first.map((room) => room.roomId));
      expect(rows.last.matches('unrelated'), isFalse);
      expect(matrix.loadedTimeline('!invite:test'), isNull);
      final active = rows[1];
      native.emit({
        'type': 'timeline',
        'roomId': _id,
        'events': [_message(1, 'Changed')],
      });
      await Future<void>.delayed(Duration.zero);
      expect(matrix.orderedRooms, same(first));
      expect(source.chats()[1].preview, contains('Changed'));
      native.rooms = [
        {..._room, 'unread': 20},
      ];
      await matrix.refreshRooms();
      expect(matrix.orderedRooms, isNot(same(first)));
      expect(source.chats().single.session, same(active.session));
      await matrix.signOut();
      expect(matrix.orderedRooms, isEmpty);
      expect(active.matches('room'), isFalse);
    },
  );

  test(
    'Inbox Matrix search respects hidden membership, redactions and invitations',
    () async {
      final native = FakeMatrixNative(FakeMatrixHub())..rooms = [_room];
      final owner = _Controller();
      final matrix = await _matrix(owner, native);
      final source = MatrixChatSource(owner, ConestPalette());
      final timeline = matrix.timeline(_id);
      timeline.appendAll([
        _message(1, 'First'),
        _message(2, 'Second'),
        {
          'event_id': 'membership',
          'type': 'm.room.member',
          'sender': '@guest:test',
          'state_key': '@guest:test',
          'origin_server_ts': 3,
          'content': {'membership': 'join', 'displayname': 'Glider'},
        },
      ]);
      final row = source.chats().single;
      expect(row.preview, contains('Second'));
      expect(row.matches('first\nsecond'), isTrue);
      expect(row.matches('glider'), isFalse);
      matrix.showMembershipEvents = true;
      expect(row.preview, isEmpty);
      expect(row.matches('glider'), isTrue);
      matrix.showMembershipEvents = false;
      timeline.appendAll([
        {
          'event_id': 'removal',
          'type': 'm.room.redaction',
          'redacts': 'event2',
        },
      ]);
      expect(row.preview, isEmpty);
      expect(row.matches('second'), isFalse);
      native.rooms = [
        {..._room, 'invited': true},
      ];
      await matrix.refreshRooms();
      final invite = source.chats().single;
      expect(invite.session, isNot(same(row.session)));
      expect(invite.matches('first'), isFalse);
      expect(row.matches('first'), isFalse);
    },
  );

  testWidgets(
    'Inbox Matrix rejects old logins, disappeared rooms and a delayed route',
    (tester) async {
      final native = FakeMatrixNative(FakeMatrixHub())..rooms = [_room];
      final owner = _Controller();
      final matrix = await _matrix(owner, native);
      final source = MatrixChatSource(owner, ConestPalette());
      final context = await _landing(tester);
      final navigator = Navigator.of(context);
      matrix.timeline(_id).appendAll([_message(1, 'Old')]);
      final row = source.chats().single;
      final oldSearch = row.searchText!;
      await _login(matrix);
      matrix.timeline(_id).appendAll([_message(1, 'Fresh')]);
      final current = source.chats().single;
      expect(current.session, isNot(same(row.session)));
      expect(oldSearch(), isEmpty);
      expect(row.preview, isEmpty);
      expect(row.matches('fresh'), isFalse);
      row.open(context);
      expect(navigator.canPop(), isFalse);
      owner.hidden.add('matrix');
      expect(current.matches('room'), isFalse);
      current.open(context);
      expect(navigator.canPop(), isFalse);
      owner.hidden.clear();
      current.open(context);
      expect(navigator.canPop(), isTrue);
      native.rooms = [];
      await matrix.refreshRooms();
      native.rooms = [_room];
      await matrix.refreshRooms();
      await tester.pumpAndSettle();
      expect(find.byType(MatrixRoomScreen), findsNothing);
      expect(native.ops, isNot(contains('read_receipt')));
      navigator.pop();
      await tester.pumpAndSettle();
      current.open(context);
      expect(navigator.canPop(), isFalse);
      final rejoined = source.chats().single;
      expect(rejoined.session, isNot(same(current.session)));
      rejoined.open(context);
      await tester.pumpAndSettle();
      expect(find.byType(MatrixRoomScreen), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Inbox Telegram retires previews, searches and taps on same-user reconnect',
    (tester) async {
      final owner = _Controller();
      final engine = FakeTdEngine(loggedIn: true)
        ..addChat(
          12,
          'Thread',
          messages: [FakeTdEngine.message(id: 1, chatId: 12, text: 'Needle')],
        );
      final client = TelegramClient(
        engine: engine,
        keys: const TelegramApiKeys(1, 'fake'),
        databaseDirectory: '/tmp/fake/db',
        filesDirectory: '/tmp/fake/files',
        databaseKey: 'fixture',
      );
      owner.telegram.client = client;
      addTearDown(client.dispose);
      await client.start();
      final context = await _landing(tester);
      await client.loadOlder(12);
      final source = TelegramChatSource(owner);
      final row = source.chats().single;
      final read = row.searchText!;
      expect(row.preview, 'Needle');
      expect(row.matches('needle'), isTrue);
      client.mods.hiddenWords = ['needle'];
      expect(row.matches('needle'), isFalse);
      expect(row.preview, isEmpty);
      client.mods.hiddenWords = [];
      engine.emit({
        '@type': 'updateAuthorizationState',
        'authorization_state': {'@type': 'authorizationStateReady'},
      });
      await tester.pumpAndSettle();
      final fresh = source.chats().single;
      expect(fresh.session, isNot(same(row.session)));
      expect(fresh.matches('needle'), isTrue);
      expect(read(), isEmpty);
      expect(row.preview, isEmpty);
      expect(row.matches('thread'), isFalse);
      row.open(context);
      owner.hidden.add('telegram');
      fresh.open(context);
      expect(Navigator.of(context).canPop(), isFalse);
      expect(
        engine.requests.map((r) => r['@type']),
        isNot(contains('openChat')),
      );
    },
  );

  testWidgets(
    'Inbox Discord selection belongs to one offline profile and live channel',
    (tester) async {
      final hub = FakeDiscord();
      final first = hub.addUser('First');
      final second = hub.addUser('Second');
      final dm = hub.addChannel(members: [first, second]);
      for (final user in [first, second]) {
        user.dms.add({'id': dm, 'name': 'Shared', 'type': 1});
      }
      hub.post(dm, second, 'Synthetic preview');
      Map<String, Object?>? account;
      final owner = _Controller();
      final service = owner.discord = DiscordService(
        network: hub.network,
        readAccount: () => account,
        writeAccount: (value) async {
          account = value;
        },
      );
      addTearDown(service.dispose);
      final context = await _landing(tester);
      await service.enable(first.id, acceptedRisk: true);
      await service.client!.loadMessages(dm);
      final source = DiscordChatSource(owner);
      final old = source.chats().single;
      expect(old.preview, 'Synthetic preview');
      expect(old.matches('shared'), isTrue);
      await service.enable(second.id, acceptedRisk: true);
      final current = source.chats().single;
      expect(current.id, old.id);
      expect(current.session, isNot(same(old.session)));
      expect(old.preview, isEmpty);
      expect(old.matches('shared'), isFalse);
      old.open(context);
      expect(Navigator.of(context).canPop(), isFalse);
      second.dms.clear();
      await service.client!.refreshLists();
      expect(current.matches('shared'), isFalse);
      current.open(context);
      expect(Navigator.of(context).canPop(), isFalse);
      expect(source.chats(), isEmpty);
      expect(hub.calls.where((op) => op.contains('POST')), isEmpty);
    },
  );
}
