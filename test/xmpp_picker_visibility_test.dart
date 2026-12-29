import 'dart:async';
import 'dart:io';

import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/ui/xmpp_chats_screen.dart';
import 'package:conest/src/xmpp/xmpp_chat_client.dart';
import 'package:conest/src/xmpp/xmpp_chats.dart';
import 'package:conest/src/xmpp/xmpp_session.dart';
import 'package:conest/src/xmpp/xmpp_xml.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _peer = 'peer@xmpp.test';
const _channel = MethodChannel('miguelruivo.flutter.plugins.filepicker');

// This session never connects. Use the actual chat client's read-marker path.
class _Session extends XmppSession {
  _Session()
    : super(
        jid: 'local@xmpp.test',
        password: 'fixture',
        resource: 'fixture',
        endpoints: const [],
      );

  final reads = <String>[];
  @override
  Future<void> send(XmppElement stanza) async {
    final marker = stanza.child('displayed', XmppNs.markers);
    if (marker != null) reads.add(marker.attr('id')!);
  }
}

class _Client extends XmppChatClient {
  _Client(_Owner owner)
    : super(
        session: owner.session,
        ownsSession: false,
        chats: () => owner.xmppChats,
        save: owner.save,
        sendReadMarkers: () => true,
      );

  int sends = 0;
  Completer<void>? entered;
  Completer<String>? upload;
  @override
  bool get canSendFiles => true;
  @override
  Future<String> sendFile(String jid, File file, {String? contentType}) async {
    sends++;
    entered?.complete();
    return upload?.future ?? Future.value('done');
  }
}

class _Owner extends ChangeNotifier implements MessengerController {
  final session = _Session();
  @override
  final appModeOwner = Object();
  @override
  late final _Client xmppChatClient = _Client(this)..start();
  @override
  XmppChats xmppChats = const XmppChats();
  final opened = <Uri>[];

  @override
  Future<void> openExternalUrl(Uri url) async => opened.add(url);
  void save(XmppChats chats) {
    xmppChats = chats;
    notifyListeners();
  }

  void receive(int id, {bool file = false}) {
    save(
      xmppChats.addMessage(
        _peer,
        XmppChatMessage(
          id: 'm$id',
          from: _peer,
          text: 'Row $id',
          at: DateTime.utc(2025, 1, 1, 0, id),
          outgoing: false,
          fileUrl: file ? 'https://files.test/demo.txt' : null,
        ),
      ),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  final attach = find.byIcon(Icons.attach_file);
  final field = find.byKey(const ValueKey('xmpp-composer'));
  final landing = find.text('Chats');
  late _Owner owner;

  Future<void> open(
    WidgetTester tester, {
    int rows = 1,
    bool file = false,
  }) async {
    owner = _Owner();
    addTearDown(owner.dispose);
    addTearDown(owner.xmppChatClient.stop);
    for (var i = 1; i <= rows; i++) {
      owner.receive(i, file: file);
    }
    await tester.pumpWidget(
      MaterialApp(
        home: Navigator(
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('Chats')),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    openXmppChat(tester.element(landing), owner, _peer);
    await tester.pumpAndSettle();
    expect(owner.session.reads, ['m$rows']);
    expect(attach, findsOneWidget);
  }

  Future<void> choose(WidgetTester tester, Completer<Object?> result) async {
    var launches = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (
      call,
    ) {
      launches++;
      return result.future;
    });
    await tester.tap(attach);
    await tester.pumpAndSettle();
    expect(launches, 1);
  }

  for (final outcome in ['cancel', 'failure', 'pathless']) {
    testWidgets(
      'XMPP picker delays receipts until $outcome and catches up once',
      (tester) async {
        await open(tester);
        final result = Completer<Object?>();
        await choose(tester, result);
        for (final id in [2, 3]) {
          owner.receive(id);
          await tester.pumpAndSettle();
          expect(find.byKey(ValueKey('xmpp-message-m$id')), findsOneWidget);
          expect(owner.session.reads, ['m1']);
        }
        switch (outcome) {
          case 'cancel':
            result.complete(null);
          case 'failure':
            result.completeError(
              PlatformException(code: 'fixture', message: 'private details'),
            );
          case 'pathless':
            result.complete([
              {'name': 'demo.txt', 'size': 1},
            ]);
        }
        await tester.pumpAndSettle();
        expect(owner.session.reads, ['m1', 'm3']);
        expect(owner.xmppChats.chats[_peer]!.unread, 0);
        expect(owner.xmppChatClient.sends, 0);
        expect(find.textContaining('private details'), findsNothing);
        expect(
          find.byType(SnackBar),
          outcome == 'cancel' ? findsNothing : findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  for (final cover in ['dialog', 'inactive']) {
    testWidgets('XMPP picker dismissal under $cover waits for visibility', (
      tester,
    ) async {
      await open(tester);
      final result = Completer<Object?>();
      await choose(tester, result);
      final context = tester.element(field);
      if (cover == 'dialog') {
        unawaited(
          showDialog<void>(
            context: context,
            builder: (_) => const AlertDialog(content: Text('Cover')),
          ),
        );
      } else {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
      }
      await tester.pumpAndSettle();
      owner.receive(2);
      result.complete(null);
      await tester.pumpAndSettle();
      final before = List.of(owner.session.reads);
      if (cover == 'dialog') {
        Navigator.of(context, rootNavigator: true).pop();
      } else {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
      }
      await tester.pumpAndSettle();
      expect(before, ['m1']);
      expect(owner.session.reads, ['m1', 'm2']);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('XMPP picker cancellation respects backscroll', (tester) async {
    await open(tester, rows: 35);
    final history = tester.widget<ListView>(find.byType(ListView)).controller!;
    history.jumpTo(history.position.maxScrollExtent);
    await tester.pumpAndSettle();
    final result = Completer<Object?>();
    await choose(tester, result);
    owner.receive(36);
    result.complete(null);
    await tester.pumpAndSettle();
    expect(owner.session.reads, ['m35']);
    history.jumpTo(0);
    await tester.pumpAndSettle();
    expect(owner.session.reads, ['m35', 'm36']);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('XMPP picker blocks an older file action until cancelled', (
    tester,
  ) async {
    await open(tester, file: true);
    final retained = tester
        .widget<ActionChip>(find.byType(ActionChip))
        .onPressed!;
    final result = Completer<Object?>();
    await choose(tester, result);
    retained();
    expect(owner.opened, isEmpty);
    result.complete(null);
    await tester.pumpAndSettle();
    retained();
    expect(owner.opened, hasLength(1));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('XMPP picker cannot send or read on a restarted client', (
    tester,
  ) async {
    await open(tester);
    final result = Completer<Object?>();
    await choose(tester, result);
    await owner.xmppChatClient.stop();
    owner.xmppChatClient.start();
    owner.receive(2);
    result.complete([
      {'name': 'demo.txt', 'path': '/synthetic/demo.txt', 'size': 1},
    ]);
    await tester.pumpAndSettle();
    expect(owner.xmppChatClient.sends, 0);
    expect(owner.session.reads, ['m1']);
    expect(field, findsNothing);
    expect(find.byType(SnackBar), findsNothing);
    Navigator.of(tester.element(find.byType(XmppChatScreen))).pop();
    await tester.pumpAndSettle();
    openXmppChat(tester.element(landing), owner, _peer);
    await tester.pumpAndSettle();
    expect(owner.session.reads, ['m1', 'm2']);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('XMPP picker releases receipts before an upload finishes', (
    tester,
  ) async {
    await open(tester);
    final client = owner.xmppChatClient;
    final start =
        tester
                .widget<IconButton>(
                  find.widgetWithIcon(IconButton, Icons.attach_file),
                )
                .onPressed!
            as Future<void> Function();
    late Future<void> sending;
    await tester.runAsync(() async {
      final root = await Directory.systemTemp.createTemp('xmpp-picker-');
      try {
        final file = await File(
          '${root.path}/demo.txt',
        ).writeAsString('synthetic');
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          _channel,
          (_) async => [
            {'name': 'demo.txt', 'path': file.path, 'size': 9},
          ],
        );
        client.entered = Completer<void>();
        client.upload = Completer<String>();
        sending = start();
        await Future.any([
          client.entered!.future,
          sending,
        ]).timeout(const Duration(seconds: 10));
      } finally {
        await root.delete(recursive: true);
      }
    });
    try {
      expect(client.sends, 1);
      owner.receive(2);
      await tester.pumpAndSettle();
      expect(owner.session.reads, ['m1', 'm2']);
    } finally {
      await tester.runAsync(() async {
        client.upload!.complete('done');
        await sending.timeout(const Duration(seconds: 10));
      });
    }
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
