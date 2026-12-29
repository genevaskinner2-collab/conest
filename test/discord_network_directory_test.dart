import 'package:conest/src/discord/discord_account.dart';
import 'package:conest/src/discord/discord_client.dart';
import 'package:conest/src/discord/discord_directory.dart';
import 'package:conest/src/discord/discord_oauth.dart';
import 'package:conest/src/discord/discord_service.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/ui/network_chat_sources.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Connection extends Fake implements DiscordConnection {
  @override
  Future<DiscordDirectory> authorize(
    String applicationId,
    DiscordBrowser open, {
    required bool includeConnections,
  }) async => DiscordDirectory.fromResponses(
    {'id': '42', 'username': 'person'},
    [
      {'id': '53', 'name': 'Acacia', 'owner': false, 'permissions': '0'},
      {'id': '54', 'name': 'Maple', 'owner': false, 'permissions': '0'},
    ],
  );
  @override
  Future<List<DiscordLinkedAccount>> connections(String userId) async =>
      DiscordLinkedAccount.fromResponse([
        {
          'id': '1',
          'name': 'Private Name',
          'type': 'steam',
          'verified': true,
          'visibility': 0,
          'friend_sync': true,
          'show_activity': false,
        },
        {
          'id': '2',
          'name': 'Profile Name',
          'type': 'github',
          'verified': true,
          'visibility': 1,
          'friend_sync': false,
          'show_activity': true,
        },
      ], expected: userId);

  @override
  void close() {}
}

class _Directory extends Fake implements DiscordService {
  _Directory(void Function() changed)
    : oauth = DiscordAccount(
        canConnect: () => true,
        changed: changed,
        connection: _Connection.new,
      );
  @override
  final DiscordAccount oauth;
  @override
  DiscordClient? get client => null;
}

class _Controller extends Fake implements MessengerController {
  @override
  late final _Directory discord = _Directory(changes.notify);
  bool hidden = false;
  final changes = _Notifications();
  @override
  bool showsChatNetwork(String network) => !hidden && network == 'discord';
  @override
  void addListener(VoidCallback listener) => changes.addListener(listener);
  @override
  void removeListener(VoidCallback listener) =>
      changes.removeListener(listener);
}

class _Notifications extends ChangeNotifier {
  void notify() => notifyListeners();
}

void main() {
  testWidgets(
    'linked account filters stay separate from the shared directory search',
    (tester) async {
      final controller = _Controller();
      final account = controller.discord.oauth;
      addTearDown(account.dispose);
      addTearDown(controller.changes.dispose);
      await account.connect(
        clientId: '100000000000000001',
        owner: account.selection,
        acceptedRisk: true,
        includeConnections: true,
        open: (_) async => throw StateError('unexpected browser request'),
      );
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: Text('Landing'))),
      );
      final row = DiscordChatSource(controller).chats().single;
      row.open(tester.element(find.text('Landing')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('discord-oauth-links')));
      await tester.pumpAndSettle();
      expect(find.text('Private Name'), findsOneWidget);
      expect(find.text('Profile Name'), findsOneWidget);
      expect(row.matches('private name'), isFalse);
      if (DiscordDirectory.features.sharing) {
        await tester.tap(
          find.byKey(const ValueKey('discord-oauth-filter-friends')),
        );
        await tester.pumpAndSettle();
        expect(find.text('Profile Name'), findsNothing);
        await tester.tap(find.text('Private Name'));
        await tester.pumpAndSettle();
        expect(find.text('Friend sync · On'), findsOneWidget);
        expect(find.text('Activity sharing · Off'), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey('discord-oauth-filter-friends')),
        );
      } else {
        expect(
          find.byKey(const ValueKey('discord-oauth-filter-friends')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('discord-oauth-filter-activity')),
          findsNothing,
        );
        await tester.tap(
          find.byKey(const ValueKey('discord-oauth-filter-public')),
        );
        await tester.pumpAndSettle();
        expect(find.text('Private Name'), findsNothing);
        expect(find.text('Profile Name'), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey('discord-oauth-filter-public')),
        );
      }
      await tester.enterText(
        find.byKey(const ValueKey('discord-oauth-linked-search')),
        'gitHub',
      );
      await tester.pumpAndSettle();
      expect(find.text('Private Name'), findsNothing);
      expect(find.text('Profile Name'), findsOneWidget);
      await account.disconnect(account.selection);
      await tester.pumpAndSettle();
      expect(find.text('Profile Name'), findsNothing);
      expect(row.preview, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'a Discord directory entry can search only its active account and retires on view change',
    (tester) async {
      final controller = _Controller();
      final view = ValueNotifier(Object());
      final source = DiscordChatSource(controller, view: view);
      final account = controller.discord.oauth;
      addTearDown(account.dispose);
      addTearDown(controller.changes.dispose);
      addTearDown(view.dispose);
      Future<void> connect() => account.connect(
        clientId: '100000000000000001',
        owner: account.selection,
        acceptedRisk: true,
        open: (_) async => throw StateError('unexpected browser request'),
      );
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: Text('Landing'))),
      );
      final context = tester.element(find.text('Landing'));
      expect(source.active, isFalse);
      await connect();
      expect(source.active, isTrue);
      final row = source.chats().single;
      expect(row.network, 'discord');
      expect(row.matches('acac'), isTrue);
      expect(row.matches('54'), isTrue);
      expect(row.matches('person'), isTrue);
      expect(row.unread, 0);
      expect(row.at, isNull);
      controller.hidden = true;
      row.open(context);
      expect(row.preview, isEmpty);
      expect(row.searchText!(), isEmpty);
      expect(Navigator.of(context).canPop(), isFalse);
      controller.hidden = false;
      row.open(context);
      await tester.pumpAndSettle();
      expect(find.text('Acacia'), findsOneWidget);
      view.value = Object();
      await tester.pumpAndSettle();
      expect(find.text('Acacia'), findsNothing);
      expect(row.preview, isEmpty);
      expect(row.matches('acac'), isFalse);
      Navigator.of(context).pop();
      await tester.pumpAndSettle();
      final previous = source.chats().single;
      await account.disconnect(account.selection);
      await connect();
      final next = source.chats().single;
      expect(next.id, previous.id);
      expect(next.session, isNot(same(previous.session)));
      expect(previous.searchText!(), isEmpty);
      previous.open(context);
      expect(Navigator.of(context).canPop(), isFalse);
    },
    skip: !DiscordDirectory.available,
  );
}
