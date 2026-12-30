import 'package:conest/src/conest_theme.dart';
import 'package:conest/src/matrix_service.dart';
import 'package:conest/src/ui/matrix_room_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_matrix_native.dart';

const _room = '!history:test';
final _query = find.byKey(const ValueKey('matrix-history-query'));
Finder _hit(int id) => find.byKey(ValueKey(('matrix-history-hit', 'e$id')));

Future<FakeMatrixNative> _open(WidgetTester tester) async {
  final native = FakeMatrixNative(FakeMatrixHub())
    ..rooms = [
      {'roomId': _room, 'name': 'Room'},
    ];
  final client = MatrixClientService(
    api: native,
    store: () async => (path: '/store', passphrase: 'fixture'),
    onSession: (_) async {},
  );
  addTearDown(client.dispose);
  await client.signInWithPassword(
    homeserver: 'https://matrix.test',
    user: 'alice',
    password: 'fixture',
  );
  client.timeline(_room).appendAll([
    for (var n = 1; n <= 200; n++)
      {
        'event_id': 'e$n',
        'sender': '@bob:test',
        'type': 'm.room.message',
        'origin_server_ts': n,
        'content': {'msgtype': 'm.text', 'body': 'Message number $n'},
      },
  ]);
  await tester.pumpWidget(
    MaterialApp(
      home: MatrixRoomScreen(
        client: client,
        roomId: _room,
        palette: ConestPalette(),
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('matrix-room-search')));
  await tester.pumpAndSettle();
  native.ops.clear();
  await tester.enterText(_query, 'message');
  await tester.pump(const Duration(milliseconds: 180));
  await tester.pumpAndSettle();
  expect(_hit(200), findsOneWidget);
  return native;
}

void main() {
  testWidgets(
    'Matrix search preserves a scrolled result when leaving context',
    (tester) async {
      final native = await _open(tester);
      final selected = _hit(168);
      final scroll = find.descendant(
        of: find.byType(ListView),
        matching: find.byType(Scrollable),
      );
      await tester.scrollUntilVisible(selected, 350, scrollable: scroll);
      await tester.pumpAndSettle();
      expect(_hit(200), findsNothing);
      final before = tester.getTopLeft(selected);
      await tester.tap(selected);
      await tester.pumpAndSettle();
      expect(find.text('Message context'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(_query).controller!.text, 'message');
      expect(selected.hitTestable(), findsOneWidget);
      expect(tester.getTopLeft(selected), before);
      expect(tester.testTextInput.isVisible, isFalse);
      expect(native.ops, isEmpty);
      await tester.enterText(_query, 'number 19');
      await tester.pump(const Duration(milliseconds: 180));
      await tester.pumpAndSettle();
      expect(_hit(199).hitTestable(), findsOneWidget);
      expect(selected, findsNothing);
    },
  );

  testWidgets('Matrix search ignores a second result tap behind context', (
    tester,
  ) async {
    final native = await _open(tester);
    final second = tester.widget<ListTile>(_hit(199)).onTap!;
    await tester.tap(_hit(200));
    second();
    await tester.pumpAndSettle();
    expect(find.byType(SelectableText), findsOneWidget);
    expect(
      tester.widget<SelectableText>(find.byType(SelectableText)).data,
      'Message number 200',
    );
    expect(native.ops, isEmpty);
  });
}
