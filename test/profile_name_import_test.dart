import 'dart:async';
import 'dart:convert';

import 'package:conest/src/ui/profile_name_import.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

ProfileNamePreview _proposal([String name = '  Ada  ']) => ProfileNamePreview(
  sourceLabel: 'Matrix account',
  targetLabel: 'Local account',
  currentName: 'Alex',
  proposedName: name,
);

void main() {
  late ValueNotifier<ProfileNamePreview?> preview;
  late List<String> writes;

  setUp(() {
    preview = ValueNotifier<ProfileNamePreview?>(_proposal());
    writes = [];
  });

  tearDown(() => preview.dispose());

  Future<void> mount(WidgetTester tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
  }

  Future<bool> open(WidgetTester tester) => confirmProfileNameImport(
    tester.element(find.byType(Scaffold)),
    preview: preview,
    title: 'Import display name?',
    applyLabel: 'Apply',
    updateDisplayName: (name) async => writes.add(name),
  );

  testWidgets('only explicit approval writes the reviewed name', (
    tester,
  ) async {
    await mount(tester);
    final result = open(tester);
    await tester.pumpAndSettle();
    for (final text in ['Local account', 'Alex', 'Matrix account', 'Ada']) {
      expect(find.text(text), findsOneWidget);
    }
    expect(writes, isEmpty);
    await tester.tap(find.text('Apply'));
    await tester.pumpAndSettle();
    expect(await result, isTrue);
    expect(writes, ['Ada']);
  });

  testWidgets('cancel and barrier dismissal leave the profile alone', (
    tester,
  ) async {
    await mount(tester);
    final cancel = open(tester);
    await tester.pumpAndSettle();
    await tester.tap(find.byType(TextButton));
    await tester.pumpAndSettle();
    expect(await cancel, isFalse);
    final dismiss = open(tester);
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(await dismiss, isFalse);
    expect(writes, isEmpty);
  });

  testWidgets('repeated cancel leaves the parent route open', (tester) async {
    await mount(tester);
    final result = open(tester);
    await tester.pumpAndSettle();
    final cancel = tester.widget<TextButton>(find.byType(TextButton));
    cancel.onPressed!();
    cancel.onPressed!();
    await tester.pumpAndSettle();
    expect(await result, isFalse);
    expect(find.byType(Scaffold), findsOneWidget);
    expect(writes, isEmpty);
  });

  testWidgets('repeated approval invokes the writer once', (tester) async {
    await mount(tester);
    final result = open(tester);
    await tester.pumpAndSettle();
    final apply = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Apply'),
    );
    apply.onPressed!();
    apply.onPressed!();
    await tester.pumpAndSettle();
    expect(await result, isTrue);
    expect(writes, ['Ada']);
  });

  testWidgets('rapid Apply taps leave the profile screen open', (tester) async {
    await mount(tester);
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    unawaited(
      navigator.push<void>(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Profile')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final result = open(tester);
    await tester.pumpAndSettle();
    final position = tester.getCenter(find.text('Apply'));
    await tester.tapAt(position);
    await tester.tapAt(position);
    await tester.pumpAndSettle();
    expect(await result, isTrue);
    expect(writes, ['Ada']);
    expect(find.text('Profile'), findsOneWidget);
    expect(navigator.canPop(), isTrue);
  });

  testWidgets('a route result alone cannot approve import', (tester) async {
    await mount(tester);
    final result = open(tester);
    await tester.pumpAndSettle();
    Navigator.pop(tester.element(find.byType(AlertDialog)), true);
    await tester.pumpAndSettle();
    expect(await result, isFalse);
    expect(writes, isEmpty);
  });

  testWidgets('stale cancel cannot close another dialog', (tester) async {
    await mount(tester);
    final result = open(tester);
    await tester.pumpAndSettle();
    final cancel = tester.widget<TextButton>(find.byType(TextButton));
    final other = showDialog<bool>(
      context: tester.element(find.byType(Scaffold)),
      builder: (_) => const AlertDialog(title: Text('Other')),
    );
    await tester.pumpAndSettle();
    cancel.onPressed!();
    await tester.pumpAndSettle();
    expect(find.text('Other'), findsOneWidget);
    Navigator.pop(tester.element(find.text('Other')));
    await tester.pumpAndSettle();
    expect(await other, isNull);
    await tester.tap(find.byType(TextButton));
    await tester.pumpAndSettle();
    expect(await result, isFalse);
    expect(writes, isEmpty);
  });

  testWidgets('revocation removes the preview and apply action', (
    tester,
  ) async {
    await mount(tester);
    final result = open(tester);
    await tester.pumpAndSettle();
    preview.value = null;
    await tester.pumpAndSettle();
    expect(find.text('Ada'), findsNothing);
    expect(find.text('Apply'), findsNothing);
    await tester.tap(find.byType(TextButton));
    await tester.pumpAndSettle();
    expect(await result, isFalse);
    expect(writes, isEmpty);
  });

  testWidgets('same-name relogin before the next frame rejects a stale tap', (
    tester,
  ) async {
    await mount(tester);
    final result = open(tester);
    await tester.pumpAndSettle();
    preview.value = _proposal();
    await tester.tap(find.text('Apply'));
    await tester.pumpAndSettle();
    expect(await result, isFalse);
    expect(writes, isEmpty);
  });

  testWidgets('names changed by UTF-8 encoding cannot be approved', (
    tester,
  ) async {
    await mount(tester);
    for (final name in ['A\ud800B', 'A\udfffB', '\udc00\ud800']) {
      expect(utf8.decode(utf8.encode(name)), isNot(name));
      expect(canImportProfileName(name, 'Alex'), isFalse);
      preview.value = _proposal(name);
      expect(await open(tester), isFalse);
    }
    expect(find.byType(AlertDialog), findsNothing);
    expect(writes, isEmpty);
  });

  testWidgets('emoji and literal replacement characters survive approval', (
    tester,
  ) async {
    await mount(tester);
    const name = 'Ada \u{1f680} \ufffd';
    preview.value = _proposal(name);
    final result = open(tester);
    await tester.pumpAndSettle();
    expect(find.text(name), findsOneWidget);
    await tester.tap(find.text('Apply'));
    await tester.pumpAndSettle();
    expect(await result, isTrue);
    expect(writes, [name]);
  });

  testWidgets('invalid or unchanged names never open a dialog', (tester) async {
    await mount(tester);
    for (final name in [' ', ' Alex ', 'A\nB', 'A\u202eB', 'x' * 129]) {
      preview.value = _proposal(name);
      expect(await open(tester), isFalse);
    }
    expect(find.byType(AlertDialog), findsNothing);
    expect(writes, isEmpty);
  });
}
