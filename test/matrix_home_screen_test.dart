import 'dart:async';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/conest_theme.dart';
import 'package:conest/src/matrix_service.dart';
import 'package:conest/src/matrix_timeline.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/ui/matrix_home_screen.dart';
import 'package:conest/src/ui/matrix_room_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_matrix_native.dart';

class _Client extends MatrixClientService {
  _Client(FakeMatrixNative native)
    : super(
        api: native,
        store: () async => (path: '/store', passphrase: 'fixture'),
        onSession: (_) async {},
      );

  int sorts = 0;
  int previews = 0;

  @override
  List<MatrixRoom> get rooms {
    sorts++;
    return super.rooms;
  }

  @override
  MatrixTimelineItem? lastVisible(String roomId) {
    previews++;
    return super.lastVisible(roomId);
  }

  Future<void> login() => signInWithPassword(
    homeserver: 'https://matrix.test',
    user: 'alice',
    password: 'fixture',
  );
}

class _Controller extends Fake implements MessengerController {
  _Controller(this.matrixClient);

  @override
  final _Client matrixClient;

  @override
  void addListener(VoidCallback listener) => matrixClient.addListener(listener);

  @override
  void removeListener(VoidCallback listener) =>
      matrixClient.removeListener(listener);
}

Map<String, dynamic> _room(String name, {bool invited = false}) => {
  'roomId': '!room:test',
  'name': name,
  'invited': invited,
  'unread': 1,
};

Future<_Controller> _controller(FakeMatrixNative native) async {
  final client = _Client(native);
  addTearDown(client.dispose);
  await client.login();
  return _Controller(client);
}

Future<void> _show(WidgetTester tester, _Controller controller) async {
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: MatrixHomeScreen(controller: controller, palette: ConestPalette()),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  final room = find.byKey(const ValueKey('matrix-room-!room:test'));
  final search = find.byType(TextField);
  NavigatorState navigator(WidgetTester tester) =>
      Navigator.of(tester.element(room));

  testWidgets(
    'Matrix home reuses one room order while filtering and rejects stale taps',
    (tester) async {
      final native = FakeMatrixNative(FakeMatrixHub())
        ..rooms = [
          _room('Original'),
          for (var i = 0; i < 250; i++)
            {'roomId': '!room$i:test', 'name': 'Room $i', 'invited': true},
        ];
      final owner = await _controller(native);
      final client = owner.matrixClient;
      await _show(tester, owner);
      final nav = navigator(tester);
      final oldTap = tester.widget<ListTile>(room).onTap!;
      final sorts = client.sorts;
      final previews = client.previews;
      for (final query in ['roo', 'room 2', 'room 24']) {
        await tester.enterText(search, query);
        await tester.pumpAndSettle();
      }
      expect(client.sorts, sorts);
      expect(client.previews, previews);
      expect(find.textContaining('Room 24'), findsWidgets);
      oldTap();
      expect(nav.canPop(), isFalse);
      await tester.enterText(search, 'original');
      await tester.pumpAndSettle();
      await tester.tap(room);
      await tester.pumpAndSettle();
      expect(find.byType(MatrixRoomScreen), findsOneWidget);
      nav.pop();
      await tester.pumpAndSettle();
      expect(find.text('original'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Matrix home defers hidden refreshes and retains scroll position',
    (tester) async {
      final native = FakeMatrixNative(FakeMatrixHub())
        ..rooms = [
          _room('Original'),
          for (var i = 0; i < 80; i++)
            {'roomId': '!room$i:test', 'name': 'Room $i'},
        ];
      final owner = await _controller(native);
      final client = owner.matrixClient;
      await _show(tester, owner);
      final nav = navigator(tester);
      final oldTap = tester.widget<ListTile>(room).onTap!;
      final scroll = tester.state<ScrollableState>(
        find.descendant(
          of: find.byType(ListView),
          matching: find.byType(Scrollable),
        ),
      );
      scroll.position.jumpTo(720);
      await tester.pumpAndSettle();
      unawaited(
        nav.push<void>(
          MaterialPageRoute(
            builder: (_) => const Scaffold(body: Text('Cover')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final sorts = client.sorts;
      final previews = client.previews;
      for (var i = 1; i <= 5; i++) {
        native.rooms[0] = _room('Updated $i');
        await client.refreshRooms();
        await tester.pump();
      }
      oldTap();
      await tester.pumpAndSettle();
      expect(find.text('Cover'), findsOneWidget);
      expect(client.sorts, sorts);
      expect(client.previews, previews);
      nav.pop();
      await tester.pumpAndSettle();
      expect(scroll.position.pixels, 720);
      scroll.position.jumpTo(0);
      await tester.pumpAndSettle();
      expect(find.text('Updated 5'), findsOneWidget);
      expect(native.ops, isNot(contains('read_receipt')));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Matrix home discards query and callbacks on same-user login and controller change',
    (tester) async {
      final native = FakeMatrixNative(FakeMatrixHub())
        ..rooms = [_room('First')];
      final owner = await _controller(native);
      await _show(tester, owner);
      await tester.enterText(search, 'fir');
      await tester.pumpAndSettle();
      final nav = navigator(tester);
      final oldTap = tester.widget<ListTile>(room).onTap!;
      final start = tester
          .widget<FloatingActionButton>(find.byType(FloatingActionButton))
          .onPressed!;
      final session = owner.matrixClient.sessionIncarnation;
      native.rooms = [_room('Second')];
      await owner.matrixClient.login();
      expect(owner.matrixClient.sessionIncarnation, isNot(same(session)));
      // Before the frame, the old controls are still mounted.
      oldTap();
      start();
      expect(nav.canPop(), isFalse);
      await tester.pumpAndSettle();
      expect(find.text('fir'), findsNothing);
      expect(find.text('Second'), findsOneWidget);
      await tester.enterText(search, 'sec');
      await tester.pumpAndSettle();
      final previous = tester.widget<ListTile>(room).onTap!;
      final replacement = FakeMatrixNative(FakeMatrixHub())
        ..rooms = [_room('Third')];
      final fresh = await _controller(replacement);
      await _show(tester, fresh);
      previous();
      expect(nav.canPop(), isFalse);
      expect(find.text('sec'), findsNothing);
      expect(find.text('Third'), findsOneWidget);
      final sorts = fresh.matrixClient.sorts;
      await owner.matrixClient.refreshRooms();
      await tester.pump();
      expect(fresh.matrixClient.sorts, sorts);
      replacement.rooms = [_room('Fourth')];
      await fresh.matrixClient.refreshRooms();
      await tester.pumpAndSettle();
      expect(find.text('Fourth'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Matrix home checks membership both on tap and on route admission',
    (tester) async {
      final native = FakeMatrixNative(FakeMatrixHub())
        ..rooms = [_room('First')];
      final owner = await _controller(native);
      await _show(tester, owner);
      final nav = navigator(tester);
      final stale = tester.widget<ListTile>(room).onTap!;
      native.rooms = [_room('Invite', invited: true)];
      await owner.matrixClient.refreshRooms();
      stale();
      expect(nav.canPop(), isFalse);
      await tester.pumpAndSettle();
      await tester.tap(room);
      expect(nav.canPop(), isTrue);
      native.rooms = [_room('Rejoined')];
      await owner.matrixClient.refreshRooms();
      await tester.pumpAndSettle();
      expect(find.byType(MatrixRoomScreen), findsNothing);
      expect(native.ops, isNot(contains('read_receipt')));
      nav.pop();
      await tester.pumpAndSettle();
      expect(find.text('Rejoined'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
