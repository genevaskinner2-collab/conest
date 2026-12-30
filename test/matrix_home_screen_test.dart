import 'dart:async';
import 'dart:collection';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/conest_theme.dart';
import 'package:conest/src/matrix_service.dart';
import 'package:conest/src/matrix_timeline.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/models.dart' show AppMode, IdentityRecord;
import 'package:conest/src/ui/matrix_home_screen.dart';
import 'package:conest/src/ui/matrix_room_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_matrix_native.dart';

class _Order extends UnmodifiableListView<MatrixRoom> {
  _Order(this.source) : super(source);

  final List<MatrixRoom> source;
  int reads = 0;

  @override
  MatrixRoom operator [](int index) {
    reads++;
    return super[index];
  }
}

class _AlertApi extends FakeMatrixNative {
  _AlertApi() : super(FakeMatrixHub()) {
    rooms = [_room('Current room')];
  }

  final reads = <String>[];

  @override
  Future<Map<String, dynamic>> request(
    String op, [
    Map<String, Object?> parameters = const {},
    Duration timeout = const Duration(minutes: 2),
  ]) async {
    if (op == 'start_sync') return {'notifications': 1};
    if (op == 'read_receipt') reads.add(parameters['eventId'] as String);
    return super.request(op, parameters, timeout);
  }
}

class _Client extends MatrixClientService {
  _Client(FakeMatrixNative native, {List<String>? taps})
    : super(
        api: native,
        store: () async => (path: '/store', passphrase: 'fixture'),
        onSession: (_) async {},
        notificationsAllowed: () => true,
        showNotification: (id, _, _) async => taps?.add(id),
        dismissNotification: (id) async {},
      );

  int sorts = 0;
  int previews = 0;
  _Order? order;

  @override
  List<MatrixRoom> get orderedRooms {
    final source = super.orderedRooms;
    if (!identical(source, order?.source)) order = _Order(source);
    return order!;
  }

  void changed() => notifyListeners();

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
  Object appModeOwner = Object();

  @override
  AppMode appMode = AppMode.matrixOnly;

  @override
  IdentityRecord? get identity => null;

  final _listeners = <VoidCallback>{};

  @override
  void addListener(VoidCallback listener) {
    _listeners.add(listener);
    matrixClient.addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    _listeners.remove(listener);
    matrixClient.removeListener(listener);
  }

  void unrelatedChange() {
    for (final notify in _listeners.toList()) {
      notify();
    }
  }
}

Map<String, dynamic> _message(String id, String body) => {
  'event_id': id,
  'type': 'm.room.message',
  'sender': '@bob:test',
  'origin_server_ts': 1,
  'content': {'msgtype': 'm.text', 'body': body},
};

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

  final filter = find.byKey(const ValueKey('matrix-room-filter'));
  final clear = find.byKey(const ValueKey('matrix-room-clear-filter'));
  Future<void> choose(WidgetTester tester, String view) async {
    await tester.tap(filter);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('matrix-room-view-$view')));
    await tester.pumpAndSettle();
  }

  testWidgets('Matrix room filters narrow search without opening a room', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 480);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final native = FakeMatrixNative(FakeMatrixHub())
      ..rooms = [
        {..._room('Direct A'), 'direct': true},
        {'roomId': '!b:test', 'name': 'Direct B', 'direct': true},
        {'roomId': '!c:test', 'name': 'Group', 'unread': 1},
        {
          'roomId': '!invite:test',
          'name': 'Pending',
          'invited': true,
          'direct': true,
          'unread': 1,
        },
      ];
    final owner = await _controller(native);
    await _show(tester, owner);
    final stale = tester.widget<ListTile>(room).onTap!;
    final requests = List.of(native.ops);
    await choose(tester, 'unread');
    expect(find.text('Direct A'), findsOneWidget);
    expect(find.text('Group'), findsOneWidget);
    expect(find.text('Direct B'), findsNothing);
    expect(find.textContaining('Pending'), findsNothing);
    await tester.enterText(search, 'direct');
    await tester.pumpAndSettle();
    expect(find.text('Direct A'), findsOneWidget);
    expect(find.text('Group'), findsNothing);
    await choose(tester, 'direct');
    expect(find.text('Direct A'), findsOneWidget);
    expect(find.text('Direct B'), findsOneWidget);
    await choose(tester, 'groups');
    expect(find.text('No rooms found'), findsOneWidget);
    await tester.enterText(search, '');
    await tester.pumpAndSettle();
    expect(find.text('Group'), findsOneWidget);
    expect(find.text('Direct A'), findsNothing);
    expect(find.textContaining('Pending'), findsNothing);
    await choose(tester, 'invitations');
    expect(find.textContaining('Pending'), findsOneWidget);
    expect(find.text('Group'), findsNothing);
    expect(find.text('Direct A'), findsNothing);
    await tester.tap(clear);
    await tester.pumpAndSettle();
    stale();
    await tester.pumpAndSettle();
    expect(clear, findsNothing);
    expect(find.byType(MatrixRoomScreen), findsNothing);
    expect(find.text('Direct B'), findsOneWidget);
    expect(native.ops, requests);
  });

  testWidgets('Matrix unread filter refreshes once and retires on new login', (
    tester,
  ) async {
    final native = FakeMatrixNative(FakeMatrixHub())
      ..rooms = [
        _room('Original'),
        for (var i = 0; i < 512; i++)
          {
            'roomId': '!other$i:test',
            'name': 'Other $i',
            'invited': true,
            if (i == 0) 'unread': 9,
          },
      ];
    final owner = await _controller(native);
    final client = owner.matrixClient;
    await _show(tester, owner);
    final nav = navigator(tester);
    await choose(tester, 'unread');
    final order = client.order!;
    final reads = order.reads;
    final oldTap = tester.widget<ListTile>(room).onTap!;
    for (var i = 0; i < 4; i++) {
      client.changed();
      await tester.pump();
    }
    expect(order.reads, reads);
    native.rooms[0] = {..._room('Original'), 'unread': 0};
    await client.refreshRooms();
    oldTap();
    expect(nav.canPop(), isFalse);
    await tester.pumpAndSettle();
    expect(find.text('No rooms found'), findsOneWidget);
    native.rooms[0] = _room('Replacement');
    await client.refreshRooms();
    await tester.pumpAndSettle();
    expect(find.text('Replacement'), findsOneWidget);
    final oldClear = tester.widget<IconButton>(clear).onPressed!;
    await client.login();
    oldClear();
    await tester.pumpAndSettle();
    expect(clear, findsNothing);
    expect(find.textContaining('Other 0'), findsOneWidget);
    await choose(tester, 'unread');
    oldClear();
    await tester.pumpAndSettle();
    expect(clear, findsOneWidget);
    expect(find.textContaining('Other 0'), findsNothing);
    expect(native.ops, isNot(contains('read_receipt')));
  });

  testWidgets('a Matrix room can leave the unread filter before navigation', (
    tester,
  ) async {
    final native = FakeMatrixNative(FakeMatrixHub())..rooms = [_room('First')];
    final owner = await _controller(native);
    await _show(tester, owner);
    await choose(tester, 'unread');
    final nav = navigator(tester);
    await tester.tap(room);
    expect(nav.canPop(), isTrue);
    native.rooms[0] = {..._room('First'), 'unread': 0};
    await owner.matrixClient.refreshRooms();
    await tester.pumpAndSettle();
    expect(find.byType(MatrixRoomScreen), findsNothing);
    expect(native.ops, isNot(contains('read_receipt')));
    nav.pop();
    await tester.pumpAndSettle();
    expect(find.text('No rooms found'), findsOneWidget);
  });

  for (final outcome in [
    'tap',
    'replacement',
    'profile change',
    'edit before navigation',
    'redaction before navigation',
    'gap before navigation',
    'retirement before navigation',
    'newer posts before navigation',
    'redaction after navigation',
  ]) {
    testWidgets(
      'Matrix notification opens only the bound room after $outcome',
      (tester) async {
        final taps = <String>[];
        final native = _AlertApi();
        final client = _Client(native, taps: taps);
        addTearDown(client.dispose);
        await client.login();
        final owner = _Controller(client);
        final opened = StreamController<String>.broadcast(sync: true);
        addTearDown(opened.close);
        await client.setNotificationsEnabled(client.sessionIncarnation!, true);
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: MatrixHomeScreen(
              controller: owner,
              palette: ConestPalette(),
              notificationOpens: opened.stream,
            ),
          ),
        );
        await tester.pumpAndSettle();
        native.emit({
          'type': 'timeline',
          'roomId': '!room:test',
          'events': [_message(r'$new', 'Private text')],
          'notice': {'eventId': r'$new', 'silent': false},
        });
        await tester.pumpAndSettle();
        expect(taps, hasLength(1));
        if (outcome == 'replacement') {
          await client.login();
        }
        opened.add(taps.single);
        if (outcome == 'profile change') {
          owner.appModeOwner = Object();
        }
        // The tap is synchronous. The route first builds on the next frame.
        final timeline = client.timeline('!room:test');
        switch (outcome) {
          case 'edit before navigation':
            timeline.appendAll([
              {
                ..._message(r'$edit', '* edited'),
                'content': {
                  'm.relates_to': {
                    'rel_type': 'm.replace',
                    'event_id': r'$new',
                  },
                  'm.new_content': {'msgtype': 'm.text', 'body': 'edited'},
                },
              },
            ]);
          case 'redaction before navigation':
            timeline.appendAll([
              {
                'type': 'm.room.redaction',
                'event_id': r'$remove',
                'redacts': r'$new',
              },
            ]);
          case 'gap before navigation':
            client.resetTimelines();
            client.timeline('!room:test').appendAll([
              _message(r'$new', 'Private text'),
            ]);
          case 'retirement before navigation':
            client.retireNotifications();
          case 'newer posts before navigation':
            timeline.appendAll([
              for (var i = 0; i < 50; i++) _message('\$later$i', 'Newer $i'),
            ]);
        }
        await tester.pumpAndSettle();
        expect(native.reads, isEmpty);
        if (outcome == 'tap' ||
            outcome == 'newer posts before navigation' ||
            outcome == 'redaction after navigation') {
          expect(find.byType(MatrixRoomScreen), findsOneWidget);
          expect(find.text('Private text'), findsOneWidget);
          if (outcome == 'newer posts before navigation') {
            expect(find.text('Newer 49'), findsNothing);
            await tester.tap(
              find.byKey(const ValueKey('matrix-history-latest')),
            );
            await tester.pumpAndSettle();
            expect(find.text('Newer 49'), findsOneWidget);
            expect(native.reads, [r'$later49']);
          } else if (outcome == 'redaction after navigation') {
            native.emit({
              'type': 'timeline',
              'roomId': '!room:test',
              'events': [
                {
                  'type': 'm.room.redaction',
                  'event_id': r'$remove',
                  'redacts': r'$new',
                },
                _message(r'$later', 'Later'),
              ],
            });
            await tester.pumpAndSettle();
            expect(find.text('Private text'), findsNothing);
            expect(find.text('Later'), findsNothing);
            expect(native.reads, isEmpty);
          }
          Navigator.of(tester.element(find.byType(MatrixRoomScreen))).pop();
          await tester.pumpAndSettle();
          opened.add(taps.single);
          await tester.pumpAndSettle();
        }
        expect(find.byType(MatrixRoomScreen), findsNothing);
      },
    );
  }

  testWidgets(
    'Matrix home work ignores unrelated controller churn for an active login',
    (tester) async {
      final native = FakeMatrixNative(FakeMatrixHub())..rooms = [_room('Room')];
      final owner = await _controller(native);
      await _show(tester, owner);
      final client = owner.matrixClient;
      final previews = client.previews;
      for (var i = 0; i < 5; i++) {
        owner.unrelatedChange();
        await tester.pump();
      }
      expect(client.previews, previews);
      client.timeline('!room:test').appendAll([_message('m', 'Visible')]);
      client.changed();
      await tester.pumpAndSettle();
      expect(find.text('bob: Visible'), findsOneWidget);
    },
  );

  testWidgets(
    'Matrix home work refreshes previews without copying or refiltering a stable order',
    (tester) async {
      final native = FakeMatrixNative(FakeMatrixHub())
        ..rooms = [
          _room('Original'),
          for (var i = 0; i < 1024; i++)
            {'roomId': '!room$i:test', 'name': 'Room $i', 'invited': true},
        ];
      final owner = await _controller(native);
      final client = owner.matrixClient;
      await _show(tester, owner);
      await tester.enterText(search, 'original');
      await tester.pumpAndSettle();
      final order = client.order!;
      order.reads = 0;
      final copies = client.sorts;
      final history = client.timeline('!room:test');
      for (var i = 1; i <= 3; i++) {
        history.appendAll([_message('m$i', 'Update $i')]);
        client.changed();
        await tester.pump();
        expect(find.text('bob: Update $i'), findsOneWidget);
      }
      history.appendAll([
        {'event_id': 'delete', 'type': 'm.room.redaction', 'redacts': 'm3'},
      ]);
      client.changed();
      await tester.pumpAndSettle();
      expect(find.text('bob: Message deleted'), findsOneWidget);
      expect(client.sorts, copies);
      expect(order.reads, 0);
      native.rooms[0] = _room('Updated');
      await client.refreshRooms();
      await tester.pumpAndSettle();
      expect(room, findsNothing);
      await tester.enterText(search, 'updated');
      await tester.pumpAndSettle();
      expect(find.text('Updated'), findsOneWidget);
    },
  );

  for (final login in [false, true]) {
    testWidgets(
      'Matrix home work rejects an old lazy row before reading a replacement preview login=$login',
      (tester) async {
        final native = FakeMatrixNative(FakeMatrixHub())
          ..rooms = [_room('First')];
        final owner = await _controller(native);
        final client = owner.matrixClient;
        await _show(tester, owner);
        final list = tester.widget<ListView>(find.byType(ListView));
        final build =
            (list.childrenDelegate as SliverChildBuilderDelegate).builder;
        if (login) {
          native.rooms = [_room('Second')];
          await client.login();
        } else {
          native.rooms = [];
          await client.refreshRooms();
          native.rooms = [_room('Second')];
          await client.refreshRooms();
        }
        client.timeline('!room:test').appendAll([_message('m', 'Private')]);
        final previews = client.previews;
        final stale = build(tester.element(room), 0);
        expect(client.previews, previews);
        expect(stale, isNot(isA<ListTile>()));
        await tester.pumpAndSettle();
        expect(find.text('Second'), findsOneWidget);
        expect(find.text('bob: Private'), findsOneWidget);
      },
    );
  }

  testWidgets(
    'Matrix home work defers previews behind a modal and catches up on return',
    (tester) async {
      final native = FakeMatrixNative(FakeMatrixHub())
        ..rooms = [_room('First')];
      final owner = await _controller(native);
      final client = owner.matrixClient;
      await _show(tester, owner);
      final nav = navigator(tester);
      unawaited(
        showDialog<void>(
          context: tester.element(room),
          builder: (_) => const AlertDialog(content: Text('Dialog')),
        ),
      );
      await tester.pumpAndSettle();
      final previews = client.previews;
      for (var i = 1; i <= 3; i++) {
        client.timeline('!room:test').appendAll([_message('m$i', 'Update $i')]);
        client.changed();
        await tester.pump();
      }
      expect(client.previews, previews);
      nav.pop();
      await tester.pumpAndSettle();
      expect(find.text('bob: Update 3'), findsOneWidget);
    },
  );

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
