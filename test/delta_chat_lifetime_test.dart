import 'dart:async';

import 'package:conest/src/delta_chats.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/ui/courier_chat.dart';
import 'package:conest/src/ui/delta_chats_screen.dart';
import 'package:conest/src/ui/delta_content_widgets.dart';
import 'package:conest/src/ui/network_chat_sources.dart';
import 'package:conest/src/voice_message_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _key = 'peer';

DeltaChatMessage _message(int id) => DeltaChatMessage(
  id: 'm$id',
  author: _key,
  text: 'Row $id',
  at: DateTime.utc(2025, 1, 1, 0, id),
  wantsReceipt: id > 1,
);

DeltaChat _thread() => DeltaChat(
  key: _key,
  members: const [_key],
  name: 'Chat',
  kept: true,
  messages: [_message(1)],
);

class _Owner extends ChangeNotifier implements MessengerController {
  @override
  final voiceMessageService = VoiceMessageService();
  @override
  DeltaChats deltaChats = DeltaChats(chats: {_key: _thread()});
  @override
  Object? deltaChatOwner = Object();
  @override
  bool get conestActive => true;
  @override
  bool get deltaChatEnabled => deltaChatOwner != null;
  @override
  bool showsChatNetwork(String network) => true;
  @override
  String deltaName(String fingerprint) => 'Chat';
  @override
  String get deltaFingerprint => 'self';
  @override
  Future<void> openExternalUrl(Uri url) async {}

  final reads = <String>[];
  final sent = <String>[];
  Completer<void>? reading;
  Completer<void>? sending;
  @override
  Future<void> markDeltaChatRead(String key) async {
    final snapshot = deltaChats.chats[key]!;
    reads.add(snapshot.messages.last.id);
    if (reading case final gate?) await gate.future;
    if (!identical(deltaChats.chats[key], snapshot)) return;
    deltaChats = deltaChats.markRead(key);
    notifyListeners();
  }

  @override
  Future<void> sendDeltaMessage(String key, String text) async {
    sent.add(text);
    await sending?.future;
  }

  void incoming(int id) {
    deltaChats = deltaChats.add(_key, _message(id), create: _thread);
    notifyListeners();
  }

  void replace(String reason) {
    if (reason == 'account') {
      deltaChatOwner = Object();
      deltaChats = DeltaChats(chats: {_key: _thread()});
    } else {
      deltaChats = deltaChats
          .withoutChat(_key, DateTime.utc(2024))
          .withChat(_thread());
    }
    incoming(2);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  const channel = MethodChannel('miguelruivo.flutter.plugins.filepicker');
  late _Owner owner;
  late DeltaChatSource source;
  final field = find.byKey(const ValueKey('delta-composer'));
  final landing = find.text('Inbox');

  setUp(() {
    owner = _Owner();
    addTearDown(owner.dispose);
    addTearDown(owner.voiceMessageService.dispose);
    source = DeltaChatSource(owner);
  });

  Future<void> start(WidgetTester tester, {bool open = true}) async {
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: Text('Inbox'))),
    );
    if (open) {
      source.chats().single.open(tester.element(landing));
      await tester.pumpAndSettle();
      expect(field, findsOneWidget);
    }
  }

  Future<void> choose(WidgetTester tester, Completer<Object?> gate) async {
    var launches = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      _,
    ) {
      launches++;
      return gate.future;
    });
    await tester.tap(find.byIcon(Icons.attach_file));
    await tester.pumpAndSettle();
    await tester.tap(find.text('File'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(launches, 1);
  }

  for (final reason in ['account', 'deletion']) {
    testWidgets('Delta Chat lifetime rejects an old inbox row after $reason', (
      tester,
    ) async {
      await start(tester, open: false);
      final stale = source.chats().single;
      owner.incoming(2);
      final updated = source.chats().single;
      expect(updated.session, same(stale.session));
      expect(stale.preview, isEmpty);
      expect(stale.matches('row 2'), isTrue);
      owner.replace(reason);
      expect(updated.preview, isEmpty);
      expect(updated.matches('chat'), isFalse);
      expect(source.chats().single.session, isNot(same(updated.session)));
      updated.open(tester.element(landing));
      await tester.pumpAndSettle();
      expect(field, findsNothing);
      expect(owner.reads, isEmpty);
      source.chats().single.open(tester.element(landing));
      await tester.pumpAndSettle();
      expect(field, findsOneWidget);
      expect(owner.reads, ['m2']);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'Delta Chat lifetime retires a picker and draft after $reason',
      (tester) async {
        await start(tester);
        await tester.enterText(field, 'Previous caption');
        final send = tester
            .widget<CourierComposer>(find.byType(CourierComposer))
            .onSend!;
        final picker = Completer<Object?>();
        await choose(tester, picker);
        owner.replace(reason);
        await tester.pump();
        picker.complete([
          {'name': 'demo.txt', 'path': '/synthetic/demo.txt', 'size': 1},
        ]);
        await tester.pumpAndSettle();
        send();
        await tester.pumpAndSettle();
        expect(owner.sent, isEmpty);
        expect(owner.reads, isEmpty);
        expect(find.byType(SnackBar), findsNothing);
        expect(field, findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  for (final cover in ['picker', 'dialog', 'inactive']) {
    testWidgets(
      'Delta Chat lifetime defers reads under $cover and catches up once',
      (tester) async {
        await start(tester);
        final picker = Completer<Object?>();
        final context = tester.element(field);
        switch (cover) {
          case 'picker':
            await choose(tester, picker);
          case 'dialog':
            unawaited(
              showDialog<void>(
                context: context,
                builder: (_) => const AlertDialog(content: Text('Cover')),
              ),
            );
            await tester.pumpAndSettle();
          case 'inactive':
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.inactive,
            );
        }
        for (final id in [2, 3]) {
          owner.incoming(id);
          await tester.pump();
          await tester.pump();
        }
        final before = List.of(owner.reads);
        switch (cover) {
          case 'picker':
            picker.complete(null);
          case 'dialog':
            Navigator.of(context, rootNavigator: true).pop();
          case 'inactive':
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.resumed,
            );
        }
        await tester.pumpAndSettle();
        expect(before, isEmpty);
        expect(owner.reads, ['m3']);
        expect(field, findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('Delta Chat lifetime checks direct rows again on route entry', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(home: DeltaChatsScreen(controller: owner)),
    );
    final row = find.widgetWithText(ListTile, 'Chat');
    final retained = tester.widget<ListTile>(row).onTap!;
    owner.replace('account');
    await tester.pumpAndSettle();
    retained();
    await tester.pumpAndSettle();
    expect(field, findsNothing);
    await tester.tap(row);
    owner.replace('deletion');
    await tester.pumpAndSettle();
    expect(field, findsNothing);
    expect(owner.reads, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'Delta Chat lifetime waits for the newest row after scrolling back',
    (tester) async {
      owner.deltaChats = owner.deltaChats
          .withChat(
            _thread().copyWith(
              messages: [for (var i = 1; i <= 60; i++) _message(i)],
            ),
          )
          .markRead(_key);
      await start(tester);
      final history = tester
          .widget<ListView>(find.byType(ListView))
          .controller!;
      history.jumpTo(history.position.maxScrollExtent);
      await tester.pumpAndSettle();
      owner.incoming(61);
      await tester.pumpAndSettle();
      expect(owner.reads, isEmpty);
      history.jumpTo(0);
      await tester.pumpAndSettle();
      expect(owner.reads, ['m61']);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Delta Chat lifetime rechecks visibility after an older read completes',
    (tester) async {
      await start(tester);
      owner.reading = Completer<void>();
      owner.incoming(2);
      await tester.pumpAndSettle();
      expect(owner.reads, ['m2']);
      final picker = Completer<Object?>();
      await choose(tester, picker);
      owner.incoming(3);
      await tester.pump();
      await tester.pump();
      owner.reading!.complete();
      await tester.pump();
      await tester.pump();
      expect(owner.reads, ['m2']);
      picker.complete(null);
      await tester.pumpAndSettle();
      expect(owner.reads, ['m2', 'm3']);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Delta Chat lifetime explains a pathless selection and keeps the caption',
    (tester) async {
      await start(tester);
      await tester.enterText(field, 'My caption');
      final picker = Completer<Object?>();
      await choose(tester, picker);
      picker.complete([
        {'name': 'demo.txt', 'size': 1},
      ]);
      await tester.pumpAndSettle();
      expect(
        find.textContaining('local file path unavailable'),
        findsOneWidget,
      );
      expect(tester.widget<TextField>(field).controller!.text, 'My caption');
      expect(owner.sent, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('Delta Chat lifetime checks ownership again after file consent', (
    tester,
  ) async {
    await start(tester, open: false);
    final account = owner.deltaChatOwner;
    final attempts = <bool>[];
    final pending = sendDeltaFileAsking(
      tester.element(landing),
      'demo.txt',
      (keep) async {
        attempts.add(keep);
        if (!keep) throw FileMetadataException('demo.txt');
      },
      stillCurrent: () => identical(account, owner.deltaChatOwner),
    );
    await tester.pumpAndSettle();
    owner.replace('account');
    await tester.tap(find.text('Send anyway'));
    await tester.pumpAndSettle();
    await pending;
    expect(attempts, [false]);
  });

  testWidgets('Delta Chat lifetime keeps text typed during a pending send', (
    tester,
  ) async {
    await start(tester);
    owner.sending = Completer<void>();
    await tester.enterText(field, 'First');
    await tester.tap(find.byIcon(Icons.send));
    await tester.pump();
    expect(owner.sent, ['First']);
    await tester.enterText(field, 'New text');
    owner.sending!.complete();
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, 'New text');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'Delta Chat lifetime discards file consent after its source is gone',
    (tester) async {
      final showing = ValueNotifier(true);
      addTearDown(showing.dispose);
      final attempts = <bool>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder(
              valueListenable: showing,
              builder: (_, visible, _) =>
                  visible ? const Text('Source') : const SizedBox.shrink(),
            ),
          ),
        ),
      );
      final pending = sendDeltaFileAsking(
        tester.element(find.text('Source')),
        'demo.txt',
        (keep) async {
          attempts.add(keep);
          if (!keep) throw FileMetadataException('demo.txt');
        },
      );
      await tester.pumpAndSettle();
      showing.value = false;
      await tester.pump();
      await tester.tap(find.text('Send anyway'));
      await tester.pumpAndSettle();
      await pending;
      expect(attempts, [false]);
    },
  );
}
