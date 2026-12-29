import 'dart:async';

import 'package:conest/src/conest_theme.dart';
import 'package:conest/src/matrix_service.dart';
import 'package:conest/src/ui/courier_chat.dart';
import 'package:conest/src/ui/matrix_room_screen.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_matrix_native.dart';

const _roomId = '!room:test';
const _otherId = '!other:test';
const _joined = {'roomId': _roomId, 'name': 'Room'};
const _invited = {..._joined, 'invited': true};
const _other = {'roomId': _otherId, 'name': 'Other'};
const _message = {
  'event_id': 'original',
  'type': 'm.room.message',
  'sender': '@bob:test',
  'origin_server_ts': 1,
  'content': {'msgtype': 'm.text', 'body': 'Hello'},
};

Map<String, dynamic> _reaction(String sender) => {
  'event_id': 'reaction-$sender',
  'type': 'm.reaction',
  'sender': sender,
  'content': {
    'm.relates_to': {
      'rel_type': 'm.annotation',
      'event_id': 'original',
      'key': '👍',
    },
  },
};

class _Native extends FakeMatrixNative {
  _Native({bool invited = false}) : super(FakeMatrixHub()) {
    rooms = [invited ? _invited : _joined, _other];
  }

  final _held = <String, Completer<Map<String, dynamic>>>{};
  final cursors = <Object?>[];
  final reads = <(String, String)>[];

  Completer<Map<String, dynamic>> hold(String operation) =>
      _held[operation] = Completer<Map<String, dynamic>>();

  @override
  Future<Map<String, dynamic>> request(
    String op, [
    Map<String, Object?> parameters = const {},
    Duration timeout = const Duration(minutes: 2),
  ]) async {
    if (op == 'messages' && parameters['roomId'] == _roomId) {
      cursors.add(parameters['from']);
    }
    if (op == 'read_receipt') {
      reads.add((
        parameters['roomId'] as String,
        parameters['eventId'] as String,
      ));
    }
    final held = _held.remove(op);
    if (held != null) {
      ops.add(op);
      return held.future;
    }
    return super.request(op, parameters, timeout);
  }
}

Future<void> _login(MatrixClientService client) => client.signInWithPassword(
  homeserver: 'https://matrix.test',
  user: 'alice',
  password: 'fixture',
);

Future<MatrixClientService> _client(_Native native) async {
  final client = MatrixClientService(
    api: native,
    store: () async => (path: '/store', passphrase: 'fixture'),
    onSession: (_) async {},
  );
  addTearDown(client.dispose);
  await _login(client);
  return client;
}

Future<void> _show(
  WidgetTester tester,
  MatrixClientService client, {
  String roomId = _roomId,
  Future<FilePickerResult?> Function()? pick,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: MatrixRoomScreen(
        client: client,
        roomId: roomId,
        palette: ConestPalette(),
        pickAttachment: pick ?? () async => null,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  for (final replace in [false, true]) {
    testWidgets('busy sync refreshes rooms with replacement=$replace', (
      tester,
    ) async {
      final native = _Native()..rooms = [];
      final client = await _client(native);
      int reads() => native.ops.where((op) => op == 'rooms').length;
      final first = native.hold('rooms');
      for (var i = 0; i < 10; i++) {
        native.emit({'type': 'sync'});
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(reads(), 2);
      if (replace) {
        await client.signOut(force: true);
        await _login(client);
      }
      first.complete({
        'rooms': [
          {'roomId': '!a:x', 'name': 'First', 'invited': true},
        ],
      });
      await tester.pump();
      expect(client.room('!a:x') != null, !replace);
      native.rooms = [_invited];
      await tester.pump(const Duration(seconds: 1));
      expect(reads(), 3);
      expect(client.room(_roomId) != null, !replace);
    });
  }

  final field = find.byType(TextField);
  final send = find.byIcon(Icons.send);
  final attach = find.byIcon(Icons.attach_file);

  testWidgets('Matrix room lifetime joins once and opens the new membership', (
    tester,
  ) async {
    final native = _Native(invited: true);
    final client = await _client(native);
    final invitation = client.roomIncarnation(_roomId);
    final joined = native.hold('join');
    await _show(tester, client);
    expect(field, findsNothing);
    expect(native.cursors, isEmpty);
    final join = tester
        .widget<FilledButton>(find.widgetWithText(FilledButton, 'Join'))
        .onPressed!;
    join();
    join();
    await tester.pump();
    expect(native.ops.where((op) => op == 'join'), hasLength(1));
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, 'Decline'))
          .onPressed,
      isNull,
    );
    native.rooms = [_joined, _other];
    joined.complete({});
    await tester.pumpAndSettle();
    expect(client.roomIncarnation(_roomId), isNot(same(invitation)));
    expect(native.cursors, [null]);
    expect(field, findsOneWidget);
    join();
    await tester.enterText(field, 'joined');
    await tester.tap(send);
    await tester.pumpAndSettle();
    expect(native.sentMessages.single.roomId, _roomId);
    expect(native.ops.where((op) => op == 'join'), hasLength(1));
  });

  testWidgets('Matrix room lifetime rejects a join after removal and rejoin', (
    tester,
  ) async {
    final native = _Native(invited: true);
    final client = await _client(native);
    final joined = native.hold('join');
    await _show(tester, client);
    await tester.tap(find.text('Join'));
    await tester.pump();
    native.rooms = [_other];
    await client.refreshRooms();
    native.rooms = [_joined, _other];
    joined.complete({});
    await tester.pumpAndSettle();
    expect(client.room(_roomId)?.invited, isFalse);
    expect(find.text('Unavailable'), findsOneWidget);
    expect(field, findsNothing);
  });

  testWidgets(
    'Matrix room lifetime lets a decline finish without popping another room',
    (tester) async {
      final native = _Native(invited: true);
      final client = await _client(native);
      final leaving = native.hold('leave');
      await _show(tester, client);
      await tester.tap(find.text('Decline'));
      await tester.pump();
      expect(native.ops, contains('leave'));
      final navigator = Navigator.of(tester.element(find.text('Decline')));
      unawaited(
        navigator.push<void>(
          MaterialPageRoute(
            builder: (_) => MatrixRoomScreen(
              client: client,
              roomId: _otherId,
              palette: ConestPalette(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(field, 'other room');
      native.rooms = [_other];
      leaving.complete({});
      await tester.pumpAndSettle();
      expect(navigator.canPop(), isTrue);
      expect(find.text('other room'), findsOneWidget);
    },
  );

  testWidgets('empty Matrix history waits for an explicit next page', (
    tester,
  ) async {
    final native = _Native();
    final client = await _client(native);
    await _show(tester, client);
    native.cursors.clear();
    final empty = native.hold('messages');
    client.resetTimelines();
    await tester.pump();
    empty.complete({'events': [], 'end': 'next'});
    await tester.pumpAndSettle();
    expect(find.text('Load earlier messages'), findsOneWidget);
    native.emit({
      'type': 'timeline',
      'roomId': _otherId,
      'events': [_message],
    });
    await tester.pumpAndSettle();
    expect(native.cursors, [null]);
    final earlier = native.hold('messages');
    await tester.tap(find.text('Load earlier messages'));
    await tester.pump();
    expect(native.cursors, [null, 'next']);
    earlier.complete({
      'events': [_message],
    });
    await tester.pumpAndSettle();
    expect(find.text('Hello'), findsOneWidget);
    expect(find.text('Load earlier messages'), findsNothing);
  });

  testWidgets(
    'Matrix room lifetime restarts a gap while the old page is pending',
    (tester) async {
      final native = _Native();
      final client = await _client(native);
      await _show(tester, client);
      native.cursors.clear();
      final old = native.hold('messages');
      client.resetTimelines();
      await tester.pump();
      expect(native.cursors, [null]);
      final current = native.hold('messages');
      native.emit({
        'type': 'timeline',
        'roomId': _roomId,
        'limited': true,
        'prevBatch': 'gap',
        'events': [],
      });
      await tester.pump();
      expect(native.cursors, [null, 'gap']);
      old.complete({
        'events': [_message],
        'end': 'obsolete',
      });
      await tester.pumpAndSettle();
      expect(find.text('Hello'), findsNothing);
      expect(find.text('Load earlier messages'), findsNothing);
      current.complete({
        'events': [_message],
        'end': 'next',
      });
      await tester.pumpAndSettle();
      expect(find.text('Hello'), findsOneWidget);
      await tester.tap(find.text('Load earlier messages'));
      await tester.pumpAndSettle();
      expect(native.cursors, [null, 'gap', 'next']);
    },
  );

  testWidgets(
    'Matrix room lifetime ignores stale composer and bubble actions after a round trip',
    (tester) async {
      final native = _Native();
      final client = await _client(native);
      client.timeline(_roomId).appendAll([_message, _reaction('@bob:test')]);
      var picks = 0;
      Future<FilePickerResult?> pick() async {
        picks++;
        return null;
      }

      await _show(tester, client, pick: pick);
      final oldSend = tester
          .widget<CourierComposer>(find.byType(CourierComposer))
          .onSend!;
      final oldAttach = tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.attach_file),
          )
          .onPressed!;
      final oldMenu = tester
          .widget<CourierRoomBubble>(find.byType(CourierRoomBubble))
          .onMenu!;
      final oldReaction = tester
          .widget<InkWell>(find.widgetWithText(InkWell, '👍 1').first)
          .onTap!;
      await _show(tester, client, roomId: _otherId, pick: pick);
      await _show(tester, client, pick: pick);
      await tester.enterText(field, 'keep in this room');
      oldSend();
      oldAttach();
      oldReaction();
      oldMenu();
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsNothing);
      expect(find.text('keep in this room'), findsOneWidget);
      expect(native.sentMessages, isEmpty);
      expect(picks, 0);
      await tester.tap(attach);
      await tester.pumpAndSettle();
      expect(picks, 1);
      await tester.tap(find.text('👍 1'));
      await tester.pumpAndSettle();
      expect(native.sentMessages.single.roomId, _roomId);
    },
  );

  testWidgets(
    'Matrix room lifetime cannot remove a newer reaction with an old add tap',
    (tester) async {
      final native = _Native();
      final client = await _client(native);
      client.timeline(_roomId).appendAll([_message, _reaction('@bob:test')]);
      await _show(tester, client);
      final tap = tester
          .widget<InkWell>(find.widgetWithText(InkWell, '👍 1').first)
          .onTap!;
      native.emit({
        'type': 'timeline',
        'roomId': _roomId,
        'events': [_reaction(client.userId!)],
      });
      await tester.pumpAndSettle();
      expect(find.text('👍 2'), findsOneWidget);
      tap();
      await tester.pumpAndSettle();
      expect(native.ops, isNot(contains('redact')));
      expect(native.sentMessages, isEmpty);
    },
  );

  for (final changed in [false, true]) {
    testWidgets(
      'Matrix room lifetime completes a plain send across a sync gap, changed=$changed',
      (tester) async {
        final native = _Native();
        final client = await _client(native);
        final sent = native.hold('send_raw');
        await _show(tester, client);
        await tester.enterText(field, 'accepted');
        await tester.tap(send);
        await tester.pump();
        expect(native.ops, contains('send_raw'));
        if (changed) await tester.enterText(field, 'new draft');
        native.emit({
          'type': 'timeline',
          'roomId': _roomId,
          'limited': true,
          'prevBatch': 'gap',
          'events': [_message],
        });
        await tester.pump();
        sent.complete({'eventId': 'accepted'});
        await tester.pumpAndSettle();
        expect(
          tester.widget<TextField>(field).controller!.text,
          changed ? 'new draft' : '',
        );
      },
    );
  }

  testWidgets(
    'Matrix room lifetime keeps failed sends for retry and retires a pending retry on logout',
    (tester) async {
      final native = _Native();
      final client = await _client(native);
      await _show(tester, client);
      final failed = native.hold('send_raw');
      await tester.enterText(field, 'retry me');
      await tester.tap(send);
      await tester.pump();
      failed.completeError(StateError('offline'));
      await tester.pumpAndSettle();
      expect(find.text('retry me'), findsOneWidget);
      expect(find.textContaining('offline'), findsOneWidget);
      expect(send.hitTestable(), findsOneWidget);
      expect(attach.hitTestable(), findsOneWidget);
      final retry = native.hold('send_raw');
      await tester.tap(send);
      await tester.pump();
      expect(find.textContaining('offline'), findsNothing);
      expect(native.ops.where((op) => op == 'send_raw'), hasLength(2));
      await client.signOut();
      await _login(client);
      retry.completeError(StateError('obsolete'));
      await tester.pumpAndSettle();
      expect(find.textContaining('obsolete'), findsNothing);
      expect(find.text('retry me'), findsNothing);
      expect(field, findsNothing);
    },
  );

  for (final outcome in ['cancel', 'failure', 'upload']) {
    testWidgets('Matrix attachment picker defers reads until $outcome', (
      tester,
    ) async {
      final native = _Native();
      final client = await _client(native);
      final picker = Completer<FilePickerResult?>();
      await _show(tester, client, pick: () => picker.future);
      await tester.enterText(field, 'keep this draft');
      await tester.tap(attach);
      await tester.pump();
      for (final id in ['one', 'two']) {
        native.emit({
          'type': 'timeline',
          'roomId': _roomId,
          'events': [
            {..._message, 'event_id': id},
          ],
        });
        await tester.pump();
        await tester.pump();
        expect(native.reads, isEmpty);
      }
      final upload = outcome == 'upload' ? native.hold('send_file') : null;
      switch (outcome) {
        case 'cancel':
          picker.complete(null);
        case 'failure':
          picker.completeError(StateError('private picker details'));
        case 'upload':
          picker.complete(
            FilePickerResult([
              PlatformFile(
                name: 'sample.txt',
                path: '/fixture/sample.txt',
                size: 1,
              ),
            ]),
          );
      }
      await tester.pump();
      await tester.pump();
      expect(native.reads, [(_roomId, 'two')]);
      if (upload != null) {
        expect(native.ops.where((op) => op == 'send_file'), hasLength(1));
        upload.completeError(StateError('private upload details'));
      } else {
        expect(native.ops, isNot(contains('send_file')));
      }
      await tester.pumpAndSettle();
      expect(find.textContaining('private'), findsNothing);
      expect(
        find.textContaining('Could not open file picker'),
        outcome == 'failure' ? findsOneWidget : findsNothing,
      );
      expect(
        find.textContaining('Could not send attachment'),
        outcome == 'upload' ? findsOneWidget : findsNothing,
      );
      expect(find.text('keep this draft'), findsOneWidget);
      expect(attach.hitTestable(), findsOneWidget);
      expect(native.reads, [(_roomId, 'two')]);
    });
  }

  testWidgets(
    'Matrix attachment picker in a replacement room owns its own reads',
    (tester) async {
      final native = _Native();
      final client = await _client(native);
      final first = Completer<FilePickerResult?>();
      final next = Completer<FilePickerResult?>();
      await _show(tester, client, pick: () => first.future);
      await tester.tap(attach);
      await tester.pump();
      await _show(tester, client, roomId: _otherId, pick: () => next.future);
      await tester.tap(attach);
      await tester.pump();
      first.complete(
        FilePickerResult([
          PlatformFile(
            name: 'sample.txt',
            path: '/fixture/sample.txt',
            size: 1,
          ),
        ]),
      );
      native.emit({
        'type': 'timeline',
        'roomId': _otherId,
        'events': [_message],
      });
      await tester.pump();
      await tester.pump();
      expect(native.ops, isNot(contains('send_file')));
      expect(native.reads, isEmpty);
      next.complete(null);
      await tester.pumpAndSettle();
      expect(native.reads, [(_otherId, 'original')]);
    },
  );

  testWidgets(
    'Matrix attachment picker explains a selection with no local path',
    (tester) async {
      final native = _Native();
      final client = await _client(native);
      await _show(
        tester,
        client,
        pick: () async =>
            FilePickerResult([PlatformFile(name: 'sample.txt', size: 1)]),
      );
      await tester.tap(attach);
      await tester.pumpAndSettle();
      expect(native.ops, isNot(contains('send_file')));
      expect(
        find.textContaining('local file path unavailable'),
        findsOneWidget,
      );
      expect(attach.hitTestable(), findsOneWidget);
    },
  );

  testWidgets(
    'Matrix room lifetime drops a picker result after leave and rejoin',
    (tester) async {
      final native = _Native();
      final client = await _client(native);
      final picker = Completer<FilePickerResult?>();
      await _show(tester, client, pick: () => picker.future);
      await tester.tap(attach);
      await tester.pump();
      native.rooms = [_other];
      await client.refreshRooms();
      native.rooms = [_joined, _other];
      await client.refreshRooms();
      picker.complete(
        FilePickerResult([
          PlatformFile(
            name: 'sample.txt',
            path: '/fixture/sample.txt',
            size: 1,
          ),
        ]),
      );
      await tester.pumpAndSettle();
      expect(native.ops, isNot(contains('send_file')));
      expect(field, findsNothing);
    },
  );

  for (final stage in ['dialog', 'request']) {
    testWidgets(
      'Matrix room lifetime ignores a DM $stage from a previous login',
      (tester) async {
        final native = _Native();
        final client = await _client(native);
        await tester.pumpWidget(
          const MaterialApp(home: Scaffold(body: Text('Home'))),
        );
        final context = tester.element(find.text('Home'));
        final started = startMatrixChat(context, client, ConestPalette());
        await tester.pumpAndSettle();
        await tester.enterText(field, '@bob:test');
        final created = native.hold('create_dm');
        if (stage == 'request') {
          await tester.tap(find.text('Start chat'));
          await tester.pumpAndSettle();
          expect(native.ops, contains('create_dm'));
        }
        await client.signOut();
        await _login(client);
        if (stage == 'dialog') {
          await tester.tap(find.text('Start chat'));
        }
        created.complete({'roomId': _roomId});
        await tester.pumpAndSettle();
        expect(find.byType(MatrixRoomScreen), findsNothing);
        if (stage == 'dialog') expect(native.ops, isNot(contains('create_dm')));
        await started;
      },
    );
  }
}
