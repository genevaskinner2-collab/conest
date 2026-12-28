import 'dart:async';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/ui/network_chat_sources.dart';
import 'package:conest/src/ui/xmpp_chats_screen.dart';
import 'package:conest/src/xmpp/xmpp_chat_client.dart';
import 'package:conest/src/xmpp/xmpp_chats.dart';
import 'package:conest/src/xmpp/xmpp_session.dart';
import 'package:conest/src/xmpp/xmpp_xml.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _peer = 'peer@xmpp.test';
const _config = XmppClientConfig(
  jid: 'local@xmpp.test',
  password: 'fixture',
  resource: 'fixture',
);

// The real chat client reads and writes the controller's current collection.
// Its transport remains disconnected and only records outbound stanza kinds.
class _Session extends XmppSession {
  _Session()
    : super(
        jid: _config.jid,
        password: _config.password,
        resource: _config.resource,
        endpoints: const [],
      );

  final sent = <String>[];
  @override
  Future<void> send(XmppElement stanza) async => sent.add(stanza.name);
}

class _Owner extends Fake implements MessengerController {
  _Owner() {
    _start();
    addTearDown(() => xmppChatClient.stop());
  }

  @override
  Object? appModeOwner = Object();
  @override
  XmppClientConfig get xmppClientConfig => _config;
  @override
  Null get xmppCarrierConfig => null;
  @override
  late XmppChatClient xmppChatClient;
  @override
  XmppChats xmppChats = const XmppChats();
  @override
  bool showsChatNetwork(String network) => visible;
  bool visible = true;
  int writes = 0;
  late _Session transport;
  final _listeners = <VoidCallback>{};
  @override
  void addListener(VoidCallback listener) => _listeners.add(listener);
  @override
  void removeListener(VoidCallback listener) => _listeners.remove(listener);
  void changed() {
    for (final notify in _listeners.toList()) {
      notify();
    }
  }

  void _start() {
    transport = _Session();
    xmppChatClient = XmppChatClient(
      session: transport,
      ownsSession: false,
      chats: () => xmppChats,
      save: (next) {
        writes++;
        xmppChats = next;
        changed();
      },
      sendReadMarkers: () => true,
    )..start();
  }

  Future<void> restart({bool replace = true}) async {
    await xmppChatClient.stop();
    if (replace) {
      _start();
    } else {
      xmppChatClient.start();
    }
    changed();
  }

  void receive(String text, {bool request = false}) {
    xmppChats = xmppChats.addMessage(
      _peer,
      XmppChatMessage(
        id: 'm1',
        from: _peer,
        text: text,
        at: DateTime.utc(2025),
        outgoing: false,
      ),
      request: request,
    );
    changed();
  }
}

Future<void> _show(
  WidgetTester tester,
  _Owner owner, {
  bool nested = false,
}) async {
  final panel = Scaffold(body: XmppChatsPanel(controller: owner));
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: nested
          ? Navigator(
              onGenerateRoute: (_) =>
                  MaterialPageRoute<void>(builder: (_) => panel),
            )
          : panel,
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  final start = find.byKey(const ValueKey('xmpp-new-chat'));
  final address = find.byKey(const ValueKey('xmpp-new-chat-address'));
  final open = find.byKey(const ValueKey('xmpp-new-chat-open'));
  final screen = find.byType(XmppChatScreen);

  testWidgets('XMPP navigation cannot accept a replacement account request', (
    tester,
  ) async {
    final owner = _Owner();
    final previous = owner.transport;
    await _show(tester, owner);
    await tester.tap(start);
    await tester.pumpAndSettle();
    await tester.enterText(address, _peer);
    await owner.restart();
    owner.receive('New account request', request: true);
    await tester.pumpAndSettle();
    await tester.tap(open);
    await tester.pumpAndSettle();
    expect(owner.writes, 0);
    expect(owner.xmppChats.chats[_peer]!.request, isTrue);
    expect(previous.sent, isEmpty);
    expect(owner.transport.sent, isEmpty);
    expect(screen, findsNothing);
  });

  testWidgets('XMPP navigation rejects an inbox result from a retired client', (
    tester,
  ) async {
    final owner = _Owner()..receive('Original text');
    await _show(tester, owner);
    final stale = XmppChatSource(owner).chats().single;
    expect(stale.matches('original'), isTrue);
    await owner.restart();
    await tester.pumpAndSettle();
    stale.open(tester.element(start));
    await tester.pumpAndSettle();
    expect(screen, findsNothing);
    expect(stale.preview, isEmpty);
    expect(stale.matches('original'), isFalse);
    expect(owner.xmppChats.chats[_peer]!.unread, 1);
    expect(owner.transport.sent, isEmpty);
  });

  testWidgets(
    'XMPP navigation keeps cancel and current direct chat creation usable',
    (tester) async {
      final owner = _Owner();
      await _show(tester, owner);
      await tester.tap(start);
      await tester.pumpAndSettle();
      final stale = tester.widget<FilledButton>(open).onPressed!;
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(owner.writes, 0);
      await tester.tap(start);
      await tester.pumpAndSettle();
      stale();
      await tester.pumpAndSettle();
      expect(address, findsOneWidget);
      await tester.enterText(address, _peer);
      await tester.tap(open);
      await tester.pumpAndSettle();
      expect(screen, findsOneWidget);
      expect(owner.xmppChats.chats.keys, [_peer]);
      expect(owner.transport.sent, ['presence']);
    },
  );

  testWidgets(
    'XMPP navigation binds room joins to the same client generation',
    (tester) async {
      final owner = _Owner();
      await _show(tester, owner);
      final oldTap = tester.widget<ListTile>(start).onTap!;
      await tester.tap(start);
      await tester.pumpAndSettle();
      await tester.enterText(address, _peer);
      await tester.tap(find.byKey(const ValueKey('xmpp-new-chat-room')));
      await tester.pumpAndSettle();
      await owner.restart(replace: false);
      await tester.tap(open);
      await tester.pumpAndSettle();
      oldTap();
      await tester.pumpAndSettle();
      expect(address, findsNothing);
      expect(owner.writes, 0);
      expect(screen, findsNothing);

      await tester.tap(start);
      await tester.pumpAndSettle();
      await tester.enterText(address, _peer);
      await tester.tap(find.byKey(const ValueKey('xmpp-new-chat-room')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, 'Pilot');
      await tester.tap(open);
      await tester.pumpAndSettle();
      expect(screen, findsOneWidget);
      expect(owner.xmppChats.chats[_peer]!.room, isTrue);
      expect(owner.xmppChats.chats[_peer]!.nick, 'Pilot');
    },
  );

  testWidgets('XMPP navigation checks profile again after dialog completion', (
    tester,
  ) async {
    final owner = _Owner();
    await _show(tester, owner);
    await tester.tap(start);
    await tester.pumpAndSettle();
    await tester.enterText(address, _peer);
    tester.widget<FilledButton>(open).onPressed!();
    owner.appModeOwner = Object();
    await tester.pumpAndSettle();
    expect(owner.writes, 0);
    expect(owner.transport.sent, isEmpty);
    expect(screen, findsNothing);
  });

  testWidgets(
    'XMPP navigation rejects a nested selection under an unrelated root route',
    (tester) async {
      final owner = _Owner()..receive('Visible later');
      await _show(tester, owner, nested: true);
      final context = tester.element(start);
      final root = Navigator.of(context, rootNavigator: true);
      final row = XmppChatSource(owner).chats().single;
      await tester.tap(start);
      await tester.pumpAndSettle();
      await tester.enterText(address, _peer);
      tester.widget<FilledButton>(open).onPressed!();
      unawaited(
        root.push<void>(
          MaterialPageRoute(
            builder: (_) => const Scaffold(body: Text('Unrelated')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      row.open(context);
      await tester.pumpAndSettle();
      expect(find.text('Unrelated'), findsOneWidget);
      root.pop();
      await tester.pumpAndSettle();
      expect(screen, findsNothing);
      expect(owner.writes, 0);
      expect(owner.transport.sent, isEmpty);
      expect(owner.xmppChats.chats[_peer]!.unread, 1);
      row.open(context);
      await tester.pumpAndSettle();
      expect(screen, findsOneWidget);
      expect(owner.xmppChats.chats[_peer]!.unread, 0);
      expect(owner.transport.sent, ['message']);
    },
  );

  test(
    'XMPP navigation follows edits and retracts across inbox snapshots',
    () async {
      final owner = _Owner()..receive('Original text');
      final source = XmppChatSource(owner);
      final old = source.chats().single;
      expect(old.preview, 'Original text');
      owner.xmppChats = owner.xmppChats.updateMessage(
        _peer,
        (_) => true,
        (message) => message.copyWith(text: 'Replacement text'),
      );
      final edited = source.chats().single;
      expect(edited.session, same(old.session));
      expect(old.preview, isEmpty);
      expect(old.matches('original'), isFalse);
      expect(old.matches('replacement'), isTrue);
      owner.xmppChats = owner.xmppChats.updateMessage(
        _peer,
        (_) => true,
        (message) => message.copyWith(retracted: true),
      );
      expect(edited.searchText!(), isEmpty);
      expect(edited.preview, isEmpty);
      expect(edited.matches('replacement'), isFalse);
      owner.visible = false;
      expect(edited.matches('peer'), isFalse);
      owner.visible = true;
      await owner.restart(replace: false);
      expect(source.chats().single.session, isNot(same(old.session)));
      expect(edited.matches('peer'), isFalse);
    },
  );

  testWidgets(
    'XMPP navigation retires a replaced chat before the first frame',
    (tester) async {
      final owner = _Owner()..receive('Original');
      await _show(tester, owner);
      final source = XmppChatSource(owner);
      final original = source.chats().single;
      original.open(tester.element(start));
      owner.xmppChats = owner.xmppChats.withoutChat(_peer);
      owner.receive('Another membership');
      await tester.pumpAndSettle();
      expect(screen, findsNothing);
      expect(owner.transport.sent, isEmpty);
      expect(owner.xmppChats.chats[_peer]!.unread, 1);
      expect(source.chats().single.session, isNot(same(original.session)));
      expect(original.preview, isEmpty);
      expect(original.matches('original'), isFalse);
    },
  );

  testWidgets('XMPP navigation retires a mounted chat on account replacement', (
    tester,
  ) async {
    final owner = _Owner()..receive('First account');
    await _show(tester, owner);
    final source = XmppChatSource(owner);
    final original = source.chats().single;
    original.open(tester.element(start));
    await tester.pumpAndSettle();
    final composer = find.byKey(const ValueKey('xmpp-composer'));
    expect(composer, findsOneWidget);
    await tester.enterText(composer, 'Private draft');
    await owner.restart();
    owner.xmppChats = owner.xmppChats.withoutChat(_peer);
    owner.receive('Other account');
    await tester.pumpAndSettle();
    expect(composer, findsNothing);
    expect(find.text('Private draft'), findsNothing);
    expect(find.text('Other account'), findsNothing);
    expect(owner.xmppChats.chats[_peer]!.unread, 1);
    expect(owner.transport.sent, isEmpty);
  });
}
