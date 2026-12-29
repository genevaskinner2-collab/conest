import 'dart:async';

import 'package:conest/src/conest_theme.dart';
import 'package:conest/src/matrix_service.dart';
import 'package:conest/src/ui/forwarding.dart';
import 'package:conest/src/ui/matrix_room_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_matrix_native.dart';

class _HeldMatrixNative extends FakeMatrixNative {
  _HeldMatrixNative() : super(FakeMatrixHub());
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Future<Map<String, dynamic>> request(String op, [
    Map<String, Object?> parameters = const {},
    Duration timeout = const Duration(minutes: 2),
  ]) async {
    if (op == 'send_raw') {
      entered.complete();
      await release.future;
    }
    return super.request(op, parameters, timeout);
  }
}

void main() {
  testWidgets('a direct chat offers to verify the other person', (
    tester,
  ) async {
    final native = FakeMatrixNative(FakeMatrixHub())
      ..rooms = [
        {
          'roomId': '!dm:x',
          'name': 'Bob',
          'direct': true,
          'encrypted': true,
          'directTargets': ['@bob:x'],
        },
      ]
      ..crossSigningUsers.add('@bob:x');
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
          roomId: '!dm:x',
          palette: ConestPalette(),
        ),
      ),
    );
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    expect(find.byKey(const ValueKey('matrix-verify-partner')), findsOneWidget);
    expect(find.textContaining('see who talks to whom'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('matrix-verify-partner')));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    expect(native.verificationsStarted, ['@bob:x']);
    expect(find.text('Verify Bob'), findsOneWidget);
    await tester.runAsync(() async {
      native.emit({
        'type': 'verification',
        'flowId': 'flow-@bob:x',
        'state': 'done',
      });
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
    await tester.pump();
    native.verifiedUsers.add('@bob:x');
    await tester.tap(find.text('Close').last);
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    expect(
      find.byKey(const ValueKey('matrix-partner-verified')),
      findsOneWidget,
    );
    native.rooms = [{
      'roomId': '!dm:x', 'name': 'Another', 'direct': true,
      'encrypted': true, 'directTargets': ['@other:x'],
    }];
    await tester.runAsync(client.refreshRooms);
    await tester.pump();
    expect(find.byKey(const ValueKey('matrix-partner-verified')), findsNothing);
    expect(find.byKey(const ValueKey('matrix-verify-partner')), findsOneWidget);
    for (final fields in [
      {'members': 3},
      {'public': true},
      {'directTargets': ['@alice:fake.test']},
    ]) {
      native.rooms = [{
        'roomId': '!dm:x', 'name': 'Group', 'direct': true,
        'encrypted': true, 'directTargets': ['@bob:x'], ...fields,
      }];
      await tester.runAsync(client.refreshRooms);
      await tester.pump();
      expect(find.byKey(const ValueKey('matrix-partner-verified')), findsNothing);
      expect(find.byKey(const ValueKey('matrix-verify-partner')), findsNothing);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a Matrix message can be forwarded into Conest', (tester) async {
    final native = FakeMatrixNative(FakeMatrixHub())
      ..rooms = [
        {'roomId': '!r:x', 'name': 'Room', 'direct': false, 'encrypted': true},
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
    String? forwarded;
    forwardTextToConest = (context, text) async => forwarded = text;
    addTearDown(() => forwardTextToConest = null);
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
        'events': [
          {
            'event_id': r'$1',
            'type': 'm.room.message',
            'sender': '@bob:x',
            'origin_server_ts': 1,
            'content': {'msgtype': 'm.text', 'body': 'worth passing on'},
          },
        ],
      });
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
    await tester.pump();
    expect(find.text('worth passing on'), findsOneWidget);
    // The message's actions (long press, or a secondary click).
    final bubble = tester.widget(
      find.byWidgetPredicate(
        (w) => w.runtimeType.toString() == '_MatrixBubble',
      ),
    );
    (bubble as dynamic).onLongPress();
    await tester.pumpAndSettle();
    await tester.runAsync(client.refreshRooms);
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('matrix-forward')));
    await tester.pumpAndSettle();
    expect(forwarded, 'worth passing on');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a redacted Matrix message cannot be forwarded from an open menu', (tester) async {
    final native = FakeMatrixNative(FakeMatrixHub())
      ..rooms = [{'roomId': '!r:x', 'name': 'Room', 'direct': false, 'encrypted': true}];
    late MatrixClientService client;
    await tester.runAsync(() async {
      client = MatrixClientService(api: native,
          store: () async => (path: '/store', passphrase: 'p'), onSession: (_) async {});
      await client.signInWithPassword(homeserver: 'https://x', user: 'alice', password: 'p');
      await client.refreshRooms();
    });
    addTearDown(client.dispose);
    final forwarded = <String>[];
    forwardTextToConest = (context, text) async => forwarded.add(text);
    addTearDown(() => forwardTextToConest = null);
    await tester.pumpWidget(MaterialApp(home: MatrixRoomScreen(
      client: client, roomId: '!r:x', palette: ConestPalette(),
    )));
    await tester.runAsync(() async {
      native.emit({'type': 'timeline', 'roomId': '!r:x', 'events': [
        {'event_id': r'$1', 'type': 'm.room.message', 'sender': '@bob:x',
         'origin_server_ts': 1, 'content': {'msgtype': 'm.text', 'body': 'private'}},
      ]});
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
    await tester.pump();
    final bubble = tester.widget(find.byWidgetPredicate((w) => w.runtimeType.toString() == '_MatrixBubble'));
    (bubble as dynamic).onLongPress();
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      native.emit({'type': 'timeline', 'roomId': '!r:x', 'events': [
        {'event_id': r'$redaction', 'type': 'm.room.redaction', 'redacts': r'$1'},
      ]});
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('matrix-forward')));
    await tester.pumpAndSettle();
    expect(forwarded, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('an old Matrix menu cannot act after switching rooms away and back', (tester) async {
    final native = FakeMatrixNative(FakeMatrixHub())..rooms = [
      {'roomId': '!r:x', 'name': 'Room'}, {'roomId': '!other:x', 'name': 'Other'},
    ];
    late MatrixClientService client;
    await tester.runAsync(() async {
      client = MatrixClientService(api: native,
          store: () async => (path: '/store', passphrase: 'p'), onSession: (_) async {});
      await client.signInWithPassword(homeserver: 'https://x', user: 'alice', password: 'p');
      await client.refreshRooms();
    });
    addTearDown(client.dispose);
    final forwarded = <String>[];
    forwardTextToConest = (context, text) async => forwarded.add(text);
    addTearDown(() => forwardTextToConest = null);
    final room = ValueNotifier('!r:x');
    addTearDown(room.dispose);
    await tester.pumpWidget(MaterialApp(home: ValueListenableBuilder<String>(
      valueListenable: room,
      builder: (_, id, _) => MatrixRoomScreen(client: client, roomId: id, palette: ConestPalette()),
    )));
    await tester.runAsync(() async {
      native.emit({'type': 'timeline', 'roomId': '!r:x', 'events': [
        {'event_id': r'$1', 'type': 'm.room.message', 'sender': '@bob:x',
         'origin_server_ts': 1, 'content': {'msgtype': 'm.text', 'body': 'private'}},
      ]});
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
    await tester.pump();
    final bubble = tester.widget(find.byWidgetPredicate((w) => w.runtimeType.toString() == '_MatrixBubble'));
    (bubble as dynamic).onLongPress();
    await tester.pumpAndSettle();
    room.value = '!other:x';
    await tester.pump();
    room.value = '!r:x';
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('matrix-forward')));
    await tester.pumpAndSettle();
    expect(forwarded, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('an older Matrix send does not clear a newer draft', (tester) async {
    final native = _HeldMatrixNative()
      ..rooms = [{'roomId': '!r:x', 'name': 'Room', 'direct': false, 'encrypted': true}];
    late MatrixClientService client;
    await tester.runAsync(() async {
      client = MatrixClientService(api: native,
          store: () async => (path: '/store', passphrase: 'p'), onSession: (_) async {});
      await client.signInWithPassword(homeserver: 'https://x', user: 'alice', password: 'p');
      await client.refreshRooms();
    });
    addTearDown(client.dispose);
    await tester.pumpWidget(MaterialApp(home: MatrixRoomScreen(
      client: client, roomId: '!r:x', palette: ConestPalette(),
    )));
    await tester.enterText(find.byType(TextField), 'first draft');
    await tester.tap(find.byIcon(Icons.send));
    await tester.pump();
    expect(native.entered.isCompleted, isTrue);
    await tester.enterText(find.byType(TextField), 'new draft');
    native.release.complete();
    await tester.pumpAndSettle();
    expect(find.text('new draft'), findsOneWidget);
    expect(native.sentMessages.single.content['body'], 'first draft');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a redacted Matrix reply target is not sent as ordinary text', (tester) async {
    final native = FakeMatrixNative(FakeMatrixHub())
      ..rooms = [{'roomId': '!r:x', 'name': 'Room', 'direct': false, 'encrypted': true}];
    late MatrixClientService client;
    await tester.runAsync(() async {
      client = MatrixClientService(api: native,
          store: () async => (path: '/store', passphrase: 'p'), onSession: (_) async {});
      await client.signInWithPassword(homeserver: 'https://x', user: 'alice', password: 'p');
      await client.refreshRooms();
    });
    addTearDown(client.dispose);
    await tester.pumpWidget(MaterialApp(home: MatrixRoomScreen(
      client: client, roomId: '!r:x', palette: ConestPalette(),
    )));
    await tester.runAsync(() async {
      native.emit({'type': 'timeline', 'roomId': '!r:x', 'events': [
        {'event_id': r'$1', 'type': 'm.room.message', 'sender': '@bob:x',
         'origin_server_ts': 1, 'content': {'msgtype': 'm.text', 'body': 'original'}},
      ]});
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
    await tester.pump();
    final bubble = tester.widget(find.byWidgetPredicate((w) => w.runtimeType.toString() == '_MatrixBubble'));
    (bubble as dynamic).onLongPress();
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.reply).last);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'keep this draft');
    await tester.runAsync(() async {
      native.emit({'type': 'timeline', 'roomId': '!r:x', 'events': [
        {'event_id': r'$redaction', 'type': 'm.room.redaction', 'redacts': r'$1'},
      ]});
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
    await tester.pump();
    await tester.tap(find.byIcon(Icons.send));
    await tester.pumpAndSettle();
    expect(native.sentMessages, isEmpty);
    expect(find.text('keep this draft'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final removed in [false, true]) {
  testWidgets('room ${removed ? 'replacement retires' : 'summary refresh clears'} an unchanged sent draft', (tester) async {
    final native = _HeldMatrixNative()
      ..rooms = [{'roomId': '!r:x', 'name': 'Room', 'direct': false, 'encrypted': true}];
    late MatrixClientService client;
    await tester.runAsync(() async {
      client = MatrixClientService(api: native,
          store: () async => (path: '/store', passphrase: 'p'), onSession: (_) async {});
      await client.signInWithPassword(homeserver: 'https://x', user: 'alice', password: 'p');
      await client.refreshRooms();
    });
    addTearDown(client.dispose);
    await tester.pumpWidget(MaterialApp(home: MatrixRoomScreen(
      client: client, roomId: '!r:x', palette: ConestPalette(),
    )));
    await tester.enterText(find.byType(TextField), 'send once');
    await tester.tap(find.byIcon(Icons.send));
    await tester.pump();
    expect(native.entered.isCompleted, isTrue);
    if (removed) {
      native.rooms = [];
      await tester.runAsync(client.refreshRooms);
    }
    native.rooms = [{'roomId': '!r:x', 'name': 'New summary', 'unread': 1}];
    await tester.runAsync(client.refreshRooms);
    native.release.complete();
    await tester.pumpAndSettle();
    expect(find.text('send once'), findsNothing);
    if (removed) expect(find.text('Unavailable'), findsOneWidget);
    expect(native.sentMessages, hasLength(1));
    await tester.pumpWidget(const SizedBox.shrink());
  });
  }

  testWidgets('a changed Matrix edit target does not send a stale draft', (tester) async {
    final native = FakeMatrixNative(FakeMatrixHub())
      ..rooms = [{'roomId': '!r:x', 'name': 'Room'}];
    late MatrixClientService client;
    await tester.runAsync(() async {
      client = MatrixClientService(api: native,
          store: () async => (path: '/store', passphrase: 'p'), onSession: (_) async {});
      await client.signInWithPassword(homeserver: 'https://x', user: 'alice', password: 'p');
      await client.refreshRooms();
    });
    addTearDown(client.dispose);
    await tester.pumpWidget(MaterialApp(home: MatrixRoomScreen(
      client: client, roomId: '!r:x', palette: ConestPalette(),
    )));
    await tester.runAsync(() async {
      native.emit({'type': 'timeline', 'roomId': '!r:x', 'events': [
        {'event_id': r'$1', 'type': 'm.room.message', 'sender': client.userId,
         'origin_server_ts': 1, 'content': {'msgtype': 'm.text', 'body': 'original'}},
      ]});
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
    await tester.pump();
    final bubble = tester.widget(find.byWidgetPredicate((w) => w.runtimeType.toString() == '_MatrixBubble'));
    (bubble as dynamic).onLongPress();
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.edit_outlined).last);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'my draft');
    await tester.runAsync(() async {
      native.emit({'type': 'timeline', 'roomId': '!r:x', 'events': [
        {'event_id': r'$edit', 'type': 'm.room.message', 'sender': client.userId,
         'origin_server_ts': 2, 'content': {
           'm.relates_to': {'rel_type': 'm.replace', 'event_id': r'$1'},
           'm.new_content': {'msgtype': 'm.text', 'body': 'original'},
         }},
      ]});
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
    await tester.pump();
    await tester.tap(find.byIcon(Icons.send));
    await tester.pumpAndSettle();
    expect(native.sentMessages, isEmpty);
    expect(find.text('my draft'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('an old Matrix client completion does not clear a replacement draft', (tester) async {
    final oldNative = _HeldMatrixNative()
      ..rooms = [{'roomId': '!r:x', 'name': 'Old'}];
    final newNative = FakeMatrixNative(FakeMatrixHub())
      ..rooms = [{'roomId': '!r:x', 'name': 'New'}];
    Future<MatrixClientService> make(FakeMatrixNative native) async {
      final client = MatrixClientService(api: native,
          store: () async => (path: '/store', passphrase: 'p'), onSession: (_) async {});
      await client.signInWithPassword(homeserver: 'https://x', user: 'alice', password: 'p');
      await client.refreshRooms();
      return client;
    }
    final clients = await tester.runAsync(() async => [await make(oldNative), await make(newNative)]);
    final oldClient = clients![0];
    final newClient = clients[1];
    addTearDown(oldClient.dispose);
    addTearDown(newClient.dispose);
    Widget host(MatrixClientService client) => MaterialApp(home: MatrixRoomScreen(
      client: client, roomId: '!r:x', palette: ConestPalette(),
    ));
    await tester.pumpWidget(host(oldClient));
    await tester.enterText(find.byType(TextField), 'send once');
    await tester.tap(find.byIcon(Icons.send));
    await tester.pump();
    expect(oldNative.entered.isCompleted, isTrue);
    await tester.pumpWidget(host(newClient));
    expect(find.text('send once'), findsNothing);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
    final readsBefore = newNative.ops.where((op) => op == 'read_receipt').length;
    newClient.timeline('!r:x').appendAll([
      {'event_id': r'$new', 'type': 'm.room.message', 'sender': '@b:x',
       'origin_server_ts': 1, 'content': {'msgtype': 'm.text', 'body': 'unnotified'}},
    ]);
    await tester.runAsync(() async {
      oldNative.emit({'type': 'timeline', 'roomId': '!r:x', 'events': [
        {'event_id': r'$old', 'type': 'm.room.message', 'sender': '@b:x',
         'origin_server_ts': 1, 'content': {'msgtype': 'm.text', 'body': 'old event'}},
      ]});
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
    await tester.pump();
    expect(newNative.ops.where((op) => op == 'read_receipt').length, readsBefore);
    await tester.enterText(find.byType(TextField), 'new account draft');
    oldNative.release.complete();
    await tester.pumpAndSettle();
    expect(find.text('new account draft'), findsOneWidget);
    expect(oldNative.sentMessages, hasLength(1));
    expect(newNative.sentMessages, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('sign-out retires a Matrix room and its private draft', (tester) async {
    final native = FakeMatrixNative(FakeMatrixHub())
      ..rooms = [{'roomId': '!r:x', 'name': 'Room'}];
    late MatrixClientService client;
    await tester.runAsync(() async {
      client = MatrixClientService(api: native,
          store: () async => (path: '/store', passphrase: 'p'), onSession: (_) async {});
      await client.signInWithPassword(homeserver: 'https://x', user: 'alice', password: 'p');
      await client.refreshRooms();
    });
    addTearDown(client.dispose);
    await tester.pumpWidget(MaterialApp(home: MatrixRoomScreen(
      client: client, roomId: '!r:x', palette: ConestPalette(),
    )));
    await tester.enterText(find.byType(TextField), 'private draft');
    await tester.runAsync(() => client.signOut(force: true));
    await tester.pump();
    expect(find.text('private draft'), findsNothing);
    expect(find.text('Unavailable'), findsOneWidget);
    await tester.runAsync(() async {
      await client.signInWithPassword(homeserver: 'https://x', user: 'alice', password: 'p');
      await client.refreshRooms();
    });
    await tester.pump();
    expect(find.text('private draft'), findsNothing);
    expect(find.text('Unavailable'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('switching Matrix rooms clears the old room draft', (tester) async {
    final native = FakeMatrixNative(FakeMatrixHub())..rooms = [
      {'roomId': '!r:x', 'name': 'Room'}, {'roomId': '!other:x', 'name': 'Other'},
    ];
    late MatrixClientService client;
    await tester.runAsync(() async {
      client = MatrixClientService(api: native,
          store: () async => (path: '/store', passphrase: 'p'), onSession: (_) async {});
      await client.signInWithPassword(homeserver: 'https://x', user: 'alice', password: 'p');
      await client.refreshRooms();
    });
    addTearDown(client.dispose);
    Widget host(String roomId) => MaterialApp(home: MatrixRoomScreen(
      client: client, roomId: roomId, palette: ConestPalette(),
    ));
    await tester.pumpWidget(host('!r:x'));
    await tester.enterText(find.byType(TextField), 'private old room draft');
    await tester.pumpWidget(host('!other:x'));
    expect(find.text('private old room draft'), findsNothing);
    await tester.enterText(find.byType(TextField), 'new room draft');
    expect(find.text('new room draft'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('an unencrypted direct chat says so', (tester) async {
    final native = FakeMatrixNative(FakeMatrixHub())
      ..rooms = [
        {
          'roomId': '!plain:x',
          'name': 'Bridge',
          'direct': true,
          'encrypted': false,
          'directTargets': ['@bridge:x'],
        },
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
          roomId: '!plain:x',
          palette: ConestPalette(),
        ),
      ),
    );
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    expect(find.textContaining('This chat is not encrypted'), findsOneWidget);
    expect(find.textContaining('end-to-end encrypted'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
