import 'package:conest/src/conest_theme.dart';
import 'package:conest/src/matrix_service.dart';
import 'package:conest/src/ui/matrix_room_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_matrix_native.dart';

class _ReadNative extends FakeMatrixNative {
  _ReadNative() : super(FakeMatrixHub());
  final receipts = <String>[];
  final pages = <List<Map<String, dynamic>>>[];
  int pageRequests = 0;
  int previewRequests = 0;
  bool emptyPreview = false;

  @override
  Future<Map<String, dynamic>> request(
    String op, [
    Map<String, Object?> parameters = const {},
    Duration timeout = const Duration(minutes: 2),
  ]) async {
    if (op == 'read_receipt') receipts.add(parameters['eventId'] as String);
    if (op == 'messages') {
      if (emptyPreview && parameters['limit'] == 10) {
        previewRequests++;
        return {'events': <Object>[], 'end': 'older'};
      }
      pageRequests++;
      if (pages.isNotEmpty) {
        return {
          'events': pages.removeAt(0),
          'end': pages.isEmpty ? null : 'more',
        };
      }
    }
    return super.request(op, parameters, timeout);
  }
}

Map<String, dynamic> _message(int n) => {
  'event_id': '\$event$n',
  'type': 'm.room.message',
  'sender': '@bob:x',
  'origin_server_ts': n,
  'content': {'msgtype': 'm.text', 'body': 'Message $n'},
};

void main() {
  Future<MatrixClientService> enterUnreadRoom(
    WidgetTester tester,
    _ReadNative native,
    String readThrough,
    List<Map<String, dynamic>> loaded,
  ) async {
    // Login prefetches one short, read-only room-list preview. Keep its
    // cursor distinct from the user-requested history page under test.
    native.emptyPreview = true;
    native.rooms = [
      {
        'roomId': '!r:x',
        'name': 'Room',
        // A notification badge must never be subtracted from the last row
        // to guess a message position.
        'unread': 1,
        'readThrough': readThrough,
      },
    ];
    final client = MatrixClientService(
      api: native,
      store: () async => (path: '/store', passphrase: 'p'),
      onSession: (_) async {},
    );
    addTearDown(client.dispose);
    await tester.runAsync(() async {
      await client.signInWithPassword(
        homeserver: 'https://x',
        user: 'alice',
        password: 'p',
      );
      await client.refreshRooms();
    });
    expect(native.previewRequests, 1);
    expect(native.pageRequests, 0);
    expect(native.receipts, isEmpty);
    client.timeline('!r:x').appendAll(loaded);
    await tester.pumpWidget(
      MaterialApp(
        home: MatrixRoomScreen(
          client: client,
          roomId: '!r:x',
          palette: ConestPalette(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return client;
  }

  final unread = find.byKey(const ValueKey('matrix-first-unread'));
  final earlier = find.byKey(const ValueKey('matrix-unread-earlier'));
  final latest = find.byKey(const ValueKey('matrix-history-latest'));
  Finder target(int index) =>
      find.byKey(ValueKey(('matrix-history-target', '\$event$index')));

  testWidgets('Matrix unread position opens exactly after the SDK receipt', (
    tester,
  ) async {
    final native = _ReadNative();
    await enterUnreadRoom(tester, native, r'$event2', [
      for (int i = 1; i <= 45; i++) _message(i),
    ]);
    expect(unread, findsOneWidget);
    expect(target(3), findsOneWidget);
    expect(find.text('Message 45'), findsNothing);
    expect(native.receipts, isEmpty);
    expect(native.pageRequests, 0);
    native.emit({
      'type': 'timeline',
      'roomId': '!r:x',
      'events': [_message(46)],
    });
    await tester.pumpAndSettle();
    expect(target(3), findsOneWidget);
    expect(native.receipts, isEmpty);
    await tester.tap(latest);
    await tester.pumpAndSettle();
    expect(unread, findsNothing);
    expect(native.receipts, [r'$event46']);
  });

  testWidgets('Matrix unread position waits for an explicit earlier page', (
    tester,
  ) async {
    final native = _ReadNative()
      ..pages.add([_message(4), _message(3), _message(2)]);
    await enterUnreadRoom(tester, native, r'$event2', [_message(5)]);
    expect(native.receipts, isEmpty);
    expect(unread, findsNothing);
    expect(native.pageRequests, 0);
    await tester.tap(earlier);
    await tester.pumpAndSettle();
    expect(native.pageRequests, 1);
    expect(target(3), findsOneWidget);
    expect(native.receipts, isEmpty);
  });

  testWidgets('Matrix unread position retires after a gap or logout', (
    tester,
  ) async {
    final native = _ReadNative();
    final client = await enterUnreadRoom(tester, native, r'$event2', [
      _message(2),
      _message(3),
    ]);
    final old = tester.widget<TextButton>(latest).onPressed!;
    native.emit({
      'type': 'timeline',
      'roomId': '!r:x',
      'limited': true,
      'events': [_message(7)],
    });
    await tester.pumpAndSettle();
    old();
    await tester.pumpAndSettle();
    expect(unread, findsNothing);
    expect(native.receipts, isEmpty);
    final load = tester.widget<TextButton>(earlier).onPressed!;
    await client.signOut();
    await tester.pumpAndSettle();
    load();
    old();
    expect(native.receipts, isEmpty);
    expect(native.pageRequests, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Matrix unread position follows redaction of the first row', (
    tester,
  ) async {
    final native = _ReadNative();
    await enterUnreadRoom(tester, native, r'$reaction', [
      _message(1),
      {
        'type': 'm.reaction',
        'event_id': r'$reaction',
        'sender': '@alice:fake.test',
        'content': {
          'm.relates_to': {'event_id': r'$event1', 'key': '👍'},
        },
      },
      _message(2),
      _message(3),
    ]);
    expect(target(2), findsOneWidget);
    final old = tester.widget<TextButton>(latest).onPressed!;
    native.emit({
      'type': 'timeline',
      'roomId': '!r:x',
      'events': [
        {
          'event_id': r'$redaction',
          'type': 'm.room.redaction',
          'redacts': r'$event2',
        },
      ],
    });
    await tester.pumpAndSettle();
    old();
    await tester.pumpAndSettle();
    expect(target(3), findsOneWidget);
    expect(target(2), findsNothing);
    expect(native.receipts, isEmpty);
    expect(native.pageRequests, 0);
  });

  test('Matrix room badges alone do not imply an unread position', () {
    for (final fields in [
      {'unread': 12},
      {'unread': 0, 'readThrough': r'$event'},
      {'unread': 1, 'readThrough': r'$event', 'invited': true},
      {'unread': 1, 'readThrough': 'invalid'},
    ]) {
      final room = MatrixRoom.fromJson({'roomId': '!r:x', ...fields});
      expect(room.readThrough, isNull);
    }
  });

  testWidgets('covered Matrix room does not mark new events until visible', (
    tester,
  ) async {
    final native = _ReadNative()
      ..rooms = [
        {'roomId': '!r:x', 'name': 'Room'},
      ];
    late MatrixClientService client;
    await tester.runAsync(() async {
      client = MatrixClientService(
        api: native,
        store: () async => (path: '/store', passphrase: 'p'),
        onSession: (_) async {},
      );
      await client.signInWithPassword(
        homeserver: 'https://x',
        user: 'alice',
        password: 'p',
      );
      await client.refreshRooms();
    });
    addTearDown(client.dispose);
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        home: MatrixRoomScreen(
          client: client,
          roomId: '!r:x',
          palette: ConestPalette(),
        ),
      ),
    );
    await tester.runAsync(() async {
      native.emit({
        'type': 'timeline',
        'roomId': '!r:x',
        'events': [_message(1)],
      });
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pumpAndSettle();
    expect(native.receipts, contains(r'$event1'));
    native.receipts.clear();
    navigator.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('Cover')),
      ),
    );
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      native.emit({
        'type': 'timeline',
        'roomId': '!r:x',
        'events': [_message(2)],
      });
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pumpAndSettle();
    expect(native.receipts, isEmpty);
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(native.receipts, [r'$event2']);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('Matrix history scroll does not mark a newer offscreen event', (
    tester,
  ) async {
    final native = _ReadNative()
      ..rooms = [
        {'roomId': '!r:x', 'name': 'Room'},
      ];
    late MatrixClientService client;
    await tester.runAsync(() async {
      client = MatrixClientService(
        api: native,
        store: () async => (path: '/store', passphrase: 'p'),
        onSession: (_) async {},
      );
      await client.signInWithPassword(
        homeserver: 'https://x',
        user: 'alice',
        password: 'p',
      );
      await client.refreshRooms();
    });
    addTearDown(client.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: MatrixRoomScreen(
          client: client,
          roomId: '!r:x',
          palette: ConestPalette(),
        ),
      ),
    );
    await tester.runAsync(() async {
      native.emit({
        'type': 'timeline',
        'roomId': '!r:x',
        'events': [for (var i = 1; i <= 30; i++) _message(i)],
      });
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pumpAndSettle();
    expect(native.receipts, contains(r'$event30'));
    native.receipts.clear();
    final scroll = tester.state<ScrollableState>(
      find.descendant(
        of: find.byType(ListView),
        matching: find.byType(Scrollable),
      ),
    );
    scroll.position.jumpTo(500);
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      native.emit({
        'type': 'timeline',
        'roomId': '!r:x',
        'events': [_message(31)],
      });
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pumpAndSettle();
    expect(native.receipts, isEmpty);
    scroll.position.jumpTo(0);
    await tester.pumpAndSettle();
    expect(native.receipts, [r'$event31']);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('inactive Matrix room marks only after app resumes', (
    tester,
  ) async {
    final native = _ReadNative()
      ..rooms = [
        {'roomId': '!r:x', 'name': 'Room'},
      ];
    late MatrixClientService client;
    await tester.runAsync(() async {
      client = MatrixClientService(
        api: native,
        store: () async => (path: '/store', passphrase: 'p'),
        onSession: (_) async {},
      );
      await client.signInWithPassword(
        homeserver: 'https://x',
        user: 'alice',
        password: 'p',
      );
      await client.refreshRooms();
    });
    addTearDown(client.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: MatrixRoomScreen(
          client: client,
          roomId: '!r:x',
          palette: ConestPalette(),
        ),
      ),
    );
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.runAsync(() async {
      native.emit({
        'type': 'timeline',
        'roomId': '!r:x',
        'events': [_message(1)],
      });
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pumpAndSettle();
    expect(native.receipts, isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(native.receipts, [r'$event1']);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('a root route covering nested Matrix navigation blocks reads', (
    tester,
  ) async {
    final native = _ReadNative()
      ..rooms = [
        {'roomId': '!r:x', 'name': 'Room'},
      ];
    late MatrixClientService client;
    await tester.runAsync(() async {
      client = MatrixClientService(
        api: native,
        store: () async => (path: '/store', passphrase: 'p'),
        onSession: (_) async {},
      );
      await client.signInWithPassword(
        homeserver: 'https://x',
        user: 'alice',
        password: 'p',
      );
      await client.refreshRooms();
    });
    addTearDown(client.dispose);
    final root = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: root,
        home: Navigator(
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (_) => MatrixRoomScreen(
              client: client,
              roomId: '!r:x',
              palette: ConestPalette(),
            ),
          ),
        ),
      ),
    );
    await tester.runAsync(() async {
      native.emit({
        'type': 'timeline',
        'roomId': '!r:x',
        'events': [_message(1)],
      });
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pumpAndSettle();
    expect(native.receipts, [r'$event1']);
    native.receipts.clear();
    root.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('Root cover')),
      ),
    );
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      native.emit({
        'type': 'timeline',
        'roomId': '!r:x',
        'events': [_message(2)],
      });
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pumpAndSettle();
    expect(native.receipts, isEmpty);
    root.currentState!.pop();
    await tester.pumpAndSettle();
    expect(native.receipts, [r'$event2']);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a root dialog covering nested Matrix navigation blocks reads', (
    tester,
  ) async {
    final native = _ReadNative()
      ..rooms = [
        {'roomId': '!r:x', 'name': 'Room'},
      ];
    late MatrixClientService client;
    await tester.runAsync(() async {
      client = MatrixClientService(
        api: native,
        store: () async => (path: '/store', passphrase: 'p'),
        onSession: (_) async {},
      );
      await client.signInWithPassword(
        homeserver: 'https://x',
        user: 'alice',
        password: 'p',
      );
      await client.refreshRooms();
    });
    addTearDown(client.dispose);
    final root = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: root,
        home: Navigator(
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (_) => MatrixRoomScreen(
              client: client,
              roomId: '!r:x',
              palette: ConestPalette(),
            ),
          ),
        ),
      ),
    );
    await tester.runAsync(() async {
      native.emit({
        'type': 'timeline',
        'roomId': '!r:x',
        'events': [_message(1)],
      });
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pumpAndSettle();
    expect(native.receipts, [r'$event1']);
    native.receipts.clear();
    root.currentState!.push(
      DialogRoute<void>(
        context: root.currentContext!,
        builder: (_) => const AlertDialog(content: Text('Root dialog')),
      ),
    );
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      native.emit({
        'type': 'timeline',
        'roomId': '!r:x',
        'events': [_message(2)],
      });
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pumpAndSettle();
    expect(native.receipts, isEmpty);
    root.currentState!.pop();
    await tester.pumpAndSettle();
    expect(native.receipts, [r'$event2']);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'a root dialog covering three-level Matrix navigation blocks reads',
    (tester) async {
      final native = _ReadNative()
        ..rooms = [
          {'roomId': '!r:x', 'name': 'Room'},
        ];
      late MatrixClientService client;
      await tester.runAsync(() async {
        client = MatrixClientService(
          api: native,
          store: () async => (path: '/store', passphrase: 'p'),
          onSession: (_) async {},
        );
        await client.signInWithPassword(
          homeserver: 'https://x',
          user: 'alice',
          password: 'p',
        );
        await client.refreshRooms();
      });
      addTearDown(client.dispose);
      final root = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: root,
          home: Navigator(
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (_) => Navigator(
                onGenerateRoute: (_) => MaterialPageRoute<void>(
                  builder: (_) => MatrixRoomScreen(
                    client: client,
                    roomId: '!r:x',
                    palette: ConestPalette(),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.runAsync(() async {
        native.emit({
          'type': 'timeline',
          'roomId': '!r:x',
          'events': [_message(1)],
        });
        await Future<void>.delayed(Duration.zero);
      });
      await tester.pumpAndSettle();
      expect(native.receipts, [r'$event1']);
      native.receipts.clear();
      root.currentState!.push(
        DialogRoute<void>(
          context: root.currentContext!,
          builder: (_) => const AlertDialog(content: Text('Root dialog')),
        ),
      );
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        native.emit({
          'type': 'timeline',
          'roomId': '!r:x',
          'events': [_message(2)],
        });
        await Future<void>.delayed(Duration.zero);
      });
      await tester.pumpAndSettle();
      expect(native.receipts, isEmpty);
      root.currentState!.pop();
      await tester.pumpAndSettle();
      expect(native.receipts, [r'$event2']);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets('a row taller than the viewport is not guessed read', (
    tester,
  ) async {
    final native = _ReadNative()
      ..rooms = [
        {'roomId': '!r:x', 'name': 'Room'},
      ];
    late MatrixClientService client;
    await tester.runAsync(() async {
      client = MatrixClientService(
        api: native,
        store: () async => (path: '/store', passphrase: 'p'),
        onSession: (_) async {},
      );
      await client.signInWithPassword(
        homeserver: 'https://x',
        user: 'alice',
        password: 'p',
      );
      await client.refreshRooms();
    });
    addTearDown(client.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: MatrixRoomScreen(
          client: client,
          roomId: '!r:x',
          palette: ConestPalette(),
        ),
      ),
    );
    final tall = _message(1);
    tall['content'] = {
      'msgtype': 'm.text',
      'body': List.filled(200, 'A long line').join('\n'),
    };
    await tester.runAsync(() async {
      native.emit({
        'type': 'timeline',
        'roomId': '!r:x',
        'events': [tall],
      });
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pumpAndSettle();
    expect(native.receipts, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
