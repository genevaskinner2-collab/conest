import 'dart:collection';

import 'package:conest/src/chat_message_search.dart';
import 'package:conest/src/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

ChatMessage _message(int index, String body) => ChatMessage(
  id: 'm$index',
  conversationId: 'room',
  senderDeviceId: 'peer',
  recipientDeviceId: 'self',
  body: body,
  outbound: false,
  state: DeliveryState.delivered,
  createdAt: DateTime.utc(2026, 1, 1, 0, index),
);

class _History extends UnmodifiableListView<ChatMessage> {
  _History(Map<int, String> overrides)
    : super(List.generate(512, (i) => _message(i, overrides[i] ?? 'other $i')));
  int reads = 0;
  @override
  ChatMessage operator [](int index) {
    reads++;
    return super[index];
  }
}

Future<void> _query(WidgetTester tester, String value) async {
  await tester.enterText(find.byType(TextField), value);
  await tester.pump(const Duration(milliseconds: 180));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('a narrower Unicode query visits only prior local hits', (
    tester,
  ) async {
    final changes = ValueNotifier(0);
    addTearDown(changes.dispose);
    var history = _History({22: 'Дом 🍉', 274: 'Домик 🍉', 511: 'ДОМИК'});
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ChatMessageSearch(
            messages: () => history,
            immutableHistory: () => history,
            changes: changes,
          ),
        ),
      ),
    );
    await _query(tester, 'Дом');
    expect(find.text('Messages · 3'), findsOneWidget);
    expect(history.reads, 512);
    await _query(tester, '🍉 ДОМИ');
    expect(find.text('Домик 🍉', findRichText: true), findsOneWidget);
    expect(history.reads, 515);
    await _query(tester, 'дом');
    expect(find.text('Messages · 3'), findsOneWidget);
    expect(history.reads, 1027);
    await _query(tester, 'дом новый');
    expect(find.text('Messages · 0'), findsOneWidget);
    final reads = history.reads;
    await _query(tester, 'дом новый год');
    expect(history.reads, reads);

    // The edit replaces the source without changing the visible length.
    history = _History({10: 'Дом Новый Год'});
    changes.value++;
    await tester.pumpAndSettle();
    expect(find.text('Дом Новый Год', findRichText: true), findsOneWidget);
    expect(history.reads, 512);
    history = _History({});
    changes.value++;
    await tester.pumpAndSettle();
    expect(find.text('Messages · 0'), findsOneWidget);
    expect(history.reads, 512);
  });

  testWidgets('a profile replacement retires the previous hit list', (
    tester,
  ) async {
    final first = ValueNotifier(0);
    final second = ValueNotifier(0);
    addTearDown(first.dispose);
    addTearDown(second.dispose);
    Widget show(_History rows, ValueNotifier<int> changes) => MaterialApp(
      home: Scaffold(
        body: ChatMessageSearch(
          messages: () => rows,
          immutableHistory: () => rows,
          changes: changes,
        ),
      ),
    );
    final oldRows = _History({4: 'shared old'});
    final newRows = _History({218: 'shared new'});
    await tester.pumpWidget(show(oldRows, first));
    await _query(tester, 'shared');
    expect(find.text('shared old', findRichText: true), findsOneWidget);
    await tester.pumpWidget(show(newRows, second));
    first.value++;
    await tester.pumpAndSettle();
    expect(find.text('shared old', findRichText: true), findsNothing);
    expect(find.text('shared new', findRichText: true), findsOneWidget);
    expect(newRows.reads, 512);
    await _query(tester, 'shared new');
    expect(newRows.reads, 513);
  });

  testWidgets(
    'arbitrary caller lists always rescan, including same length edits',
    (tester) async {
      final changes = ValueNotifier(0);
      addTearDown(changes.dispose);
      final rows = [_message(0, 'alpha'), _message(1, 'other')];
      final view = UnmodifiableListView(rows);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ChatMessageSearch(messages: () => view, changes: changes),
          ),
        ),
      );
      await _query(tester, 'alpha');
      rows[1] = _message(1, 'alphabet');
      await _query(tester, 'alphabet');
      final result = find.descendant(
        of: find.byKey(const ValueKey('m1')),
        matching: find.text('alphabet', findRichText: true),
      );
      expect(result, findsOneWidget);
      rows.removeLast();
      changes.value++;
      await tester.pumpAndSettle();
      expect(result, findsNothing);
      expect(find.text('Messages · 0'), findsOneWidget);
    },
  );
}
