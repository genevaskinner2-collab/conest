import 'dart:collection';

import 'package:conest/src/chat_message_rows.dart';
import 'package:conest/src/chat_message_search.dart';
import 'package:conest/src/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

ChatMessage _message(String id, {String? album, String sender = 'peer'}) =>
    ChatMessage(
      id: id,
      conversationId: 'room',
      senderDeviceId: sender,
      recipientDeviceId: 'local',
      body: id,
      albumId: album,
      outbound: false,
      state: DeliveryState.delivered,
      createdAt: DateTime.utc(2026),
    );

class _History extends ListBase<ChatMessage> {
  int reads = 0;
  @override
  int get length => 100000;
  @override
  set length(int value) => throw UnsupportedError('fixed');
  @override
  ChatMessage operator [](int index) {
    reads++;
    return _message('$index');
  }

  @override
  void operator []=(int index, ChatMessage value) =>
      throw UnsupportedError('fixed');
}

void main() {
  testWidgets('search matches captions and file names and opens the newest hit', (
    tester,
  ) async {
    final changes = ValueNotifier(0);
    addTearDown(changes.dispose);
    final file = AttachmentDescriptor(
      id: 'media',
      fileName: 'Map.png',
      mimeType: 'image/png',
      sizeBytes: 120,
      chunkSize: 64,
      chunkHashes: const [],
      encryptionKeyBase64: '',
      createdAt: DateTime.utc(2026),
    );
    final latest = _message('latest').copyWith(
      body: 'Weekend walk',
      attachment: file,
    );
    int scans = 0;
    ChatMessage? selected;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                selected = await showChatMessageSearch(
                  context,
                  ChatMessageSearch(
                    changes: changes,
                    messages: () {
                      scans++;
                      return [_message('Map walk'), latest];
                    },
                  ),
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'ma');
    await tester.enterText(find.byType(TextField), 'map walk');
    await tester.pump(const Duration(milliseconds: 220));
    await tester.pumpAndSettle();
    expect(scans, 1);
    expect(find.text('Messages · 2'), findsOneWidget);
    expect(find.text('Map.png · Weekend walk', findRichText: true), findsOneWidget);
    expect(find.textContaining('00:00:00'), findsNothing);
    await tester.tap(find.byTooltip('Clear search'));
    await tester.pumpAndSettle();
    expect(find.byType(ListTile), findsNothing);
    await tester.enterText(find.byType(TextField), 'map');
    await tester.pump(const Duration(milliseconds: 220));
    await tester.pumpAndSettle();
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(selected, same(latest));
  });

  test('album targets stay in one contiguous run by one sender', () {
    final rows = [
      _message('a', album: 'one'),
      _message('b', album: 'one'),
      _message('c', album: 'one', sender: 'other'),
      _message('d'),
      _message('e', album: 'one'),
    ];
    expect(chatBubbleId(rows, 'a'), 'b');
    expect(chatBubbleId(rows, 'b'), 'b');
    expect(chatBubbleId(rows, 'c'), 'c');
    expect(chatBubbleId(rows, 'd'), 'd');
    expect(chatBubbleId(rows, 'e'), 'e');
    expect(chatBubbleId(rows, 'missing'), isNull);
  });

  testWidgets(
    'continuous scrolling prunes message and menu keys without read sweeps',
    (tester) async {
      final history = _History();
      final rows = ChatMessageRows();
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              height: 300,
              child: ListView.builder(
                controller: scroll,
                reverse: true,
                itemExtent: 60,
                itemCount: history.length,
                itemBuilder: (_, i) {
                  final message = history[history.length - 1 - i];
                  return Center(
                    key: rows.register(message),
                    child: PopupMenuButton<String>(
                      key: rows.action(message.id),
                      itemBuilder: (_) => const [],
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      );
      for (var index = 100; index <= 3000; index += 100) {
        scroll.jumpTo(index * 60.0);
        await tester.pump();
        expect(rows.keys.length, lessThan(60));
        expect(rows.actionCount, lessThan(60));
        expect(
          rows.keys['${history.length - 1 - index}']?.currentContext,
          isNotNull,
        );
      }
      expect(history.reads, greaterThan(300));
      expect(rows.keys['99999'], isNull);
    },
  );

  testWidgets(
    'read sweeps inspect visible rows without scanning a 100000 message history',
    (tester) async {
      final history = _History();
      final rows = ChatMessageRows();
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      final viewport = GlobalKey();
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              height: 300,
              child: ListView.builder(
                key: viewport,
                reverse: true,
                controller: scroll,
                itemExtent: 60,
                itemCount: history.length,
                itemBuilder: (_, i) {
                  final message = history[history.length - 1 - i];
                  return Text(message.id, key: rows.register(message));
                },
              ),
            ),
          ),
        ),
      );
      for (final index in [0, 1000, 500, 99995, 0]) {
        scroll.jumpTo(index * 60.0);
        await tester.pumpAndSettle();
        final before = history.reads;
        final checked = <String>[];
        final newest = rows.latestUnread(viewport, (message) {
          checked.add(message.id);
          return true;
        });
        expect(newest!.id, '${history.length - 1 - index}');
        expect(checked.length, lessThanOrEqualTo(5));
        expect(rows.keys.length, lessThan(24));
        expect(history.reads, before);
      }
    },
  );

  testWidgets('a recent reply jump avoids indexing 100000 rows', (
    tester,
  ) async {
    final history = _History();
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    final key = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        home: ListView(
          controller: scroll,
          reverse: true,
          children: [
            Text('newest', key: key),
            const SizedBox(height: 2000),
          ],
        ),
      ),
    );
    final id = chatBubbleId(history, '99999')!;
    final result = revealChatMessage(
      scroll: scroll,
      keys: {id: key},
      messages: history,
      messageId: id,
      isCurrent: () => true,
    );
    await tester.pumpAndSettle();
    expect(await result, isTrue);
    expect(history.reads, lessThanOrEqualTo(2));
  });
}
