import 'dart:async';

import 'package:conest/src/conest_theme.dart';
import 'package:conest/src/external_attachment.dart';
import 'package:conest/src/file_metadata_consent.dart';
import 'package:conest/src/matrix_service.dart';
import 'package:conest/src/ui/courier_chat.dart';
import 'package:conest/src/ui/file_metadata_consent.dart';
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
  final joins = <String>[];
  bool messageCommands = false;
  bool threads = false;
  bool attachmentReplies = false;
  bool attachmentCaptions = false;
  bool attachmentCaptionEdits = false;
  final captionEdits = <Map<String, Object?>>[];
  final files = <(String, Map<String, Object?>)>[];
  final commands = <Map<String, Object?>>[];
  bool privateRooms = false;
  bool reviewedLeave = false;
  bool roomMembers = false;
  bool roomPins = false;
  final pinRequests = <Map<String, Object?>>[];
  List<String> pinIds = [];
  bool inviteMember = false;
  bool openDirect = false;
  final invitations = <Map<String, Object?>>[];
  bool recentHistory = false;
  bool roomAlerts = false;
  bool shareTyping = false;
  final sharedTyping = <bool>[];
  String alertMode = 'matrix';
  int revision = 0;
  final memberSearches = <String>[];
  bool localDrafts = false;
  final draftWrites = <Map<String, Object?>>[];
  final transactions = <String>[];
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
    if (op == 'draft_write') {
      draftWrites.add(parameters);
      return {};
    }
    if (op == 'start_sync' &&
        (messageCommands ||
            attachmentCaptions ||
            attachmentCaptionEdits ||
            privateRooms ||
            localDrafts ||
            reviewedLeave ||
            recentHistory ||
            roomAlerts ||
            shareTyping ||
            roomPins ||
            roomMembers)) {
      ops.add(op);
      return {
        if (messageCommands) 'messageCommands': 1,
        if (threads) 'threads': 1,
        if (attachmentReplies) 'attachmentReplies': 1,
        if (attachmentCaptions) 'attachmentCaptions': 1,
        if (attachmentCaptionEdits) 'attachmentCaptionEdits': 1,
        if (privateRooms) 'privateRooms': 1,
        if (localDrafts) 'localDrafts': 1,
        if (reviewedLeave) 'reviewedLeave': 1,
        if (roomMembers) 'roomMembers': 1,
        if (roomPins) 'roomPins': 1,
        if (recentHistory) 'recentHistory': 1,
        if (roomAlerts) 'notifications': 1,
        if (roomAlerts) 'roomAlerts': 1,
        if (shareTyping) 'shareTyping': 1,
      };
    }
    if (op == 'review_typing') {
      ops.add(op);
      return {
        'roomId': parameters['roomId'],
        'owner': parameters['owner'],
        'membership': r'$initial',
        'refreshAfterMs': 3200,
      };
    }
    if (op == 'share_typing') {
      ops.add(op);
      sharedTyping.add(parameters['typing'] as bool);
      return {'typing': sharedTyping.last};
    }
    if (op == 'room_alerts' || op == 'set_room_alerts') {
      ops.add(op);
      if (op == 'set_room_alerts') {
        alertMode = parameters['choice'] as String;
        revision++;
      }
      return {
        'owner': '@alice:fake.test',
        'roomId': parameters['roomId'],
        'membership': r'$join',
        'mode': alertMode,
        'revision': revision,
      };
    }
    if (op == 'recent_history') {
      ops.add(op);
      return {
        'owner': '@alice:fake.test',
        'roomId': parameters['roomId'],
        'membership': r'$join',
        'events': [
          {
            ..._message,
            'event_id': r'$recent',
            'content': {'msgtype': 'm.text', 'body': 'Cached only'},
          },
        ],
      };
    }
    if (op == 'clear_recent_history') {
      ops.add(op);
      return {'cleared': parameters['roomId']};
    }
    if (op == 'open_roster_chat') {
      ops.add(op);
      return {...parameters};
    }
    if (op == 'review_invite') {
      ops.add(op);
      return {
        ...parameters,
        'encrypted': false,
        'history': 'invited',
        'prior': null,
      };
    }
    if (op == 'invite_member') {
      ops.add(op);
      invitations.add(parameters);
      return {...parameters, 'invited': true};
    }
    if (op == 'room_members') {
      ops.add(op);
      final query = parameters['query'] as String;
      memberSearches.add(query);
      return {
        'owner': '@alice:fake.test',
        'roomId': parameters['roomId'],
        'membership': r'$join',
        'partial': true,
        if (inviteMember) 'inviteMember': 1,
        if (openDirect) 'openDirect': 1,
        'known': 2,
        'rows': [
          if ('@alice:fake.test'.contains(query))
            {'userId': '@alice:fake.test', 'name': 'Alice'},
          if ('@bob:test'.contains(query))
            {
              'userId': '@bob:test',
              'name': 'Bob',
              'power': 10,
              if (openDirect) 'memberEvent': r'$bob',
            },
        ],
      };
    }
    if (op == 'review_leave') {
      ops.add(op);
      return {
        'owner': '@alice:fake.test',
        'roomId': parameters['roomId'],
        'membership': r'$join',
        'lastMember': true,
        'public': false,
      };
    }
    if (op == 'review_group') {
      ops.add(op);
      return Map<String, dynamic>.from(parameters);
    }
    if (op == 'send_message') {
      transactions.add(parameters['transaction'] as String);
      commands.add(parameters);
    }
    if (op == 'edit_attachment_caption') captionEdits.add(parameters);
    if (op == 'send_file' ||
        op == 'send_file_reply' ||
        op == 'send_file_caption' ||
        op == 'send_file_caption_reply') {
      files.add((op, parameters));
    }
    if (op == 'join_address') joins.add(parameters['address'] as String);
    if (op == 'room_pins') pinRequests.add(parameters);
    final held = _held.remove(op);
    if (held != null) {
      ops.add(op);
      return held.future;
    }
    if (op == 'room_pins') {
      ops.add(op);
      return {
        'owner': '@alice:fake.test',
        'roomId': parameters['roomId'],
        'membership': r'$join',
        'ids': pinIds,
      };
    }
    return super.request(op, parameters, timeout);
  }
}

Future<void> _login(MatrixClientService client) => client.signInWithPassword(
  homeserver: 'https://matrix.test',
  user: 'alice',
  password: 'fixture',
);

Future<MatrixClientService> _client(
  _Native native, {
  ExternalAttachmentPolicy? uploadPolicy,
}) async {
  final client = MatrixClientService(
    api: native,
    uploadPolicy: uploadPolicy,
    store: () async => (path: '/store', passphrase: 'fixture'),
    onSession: (_) async {},
    notificationsAllowed: native.roomAlerts ? () => true : null,
    showNotification: native.roomAlerts ? (_, _, _) async {} : null,
    dismissNotification: native.roomAlerts ? (_) async {} : null,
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
  Future<(_Native, MatrixClientService)> showReply(WidgetTester tester) async {
    final native = _Native();
    final client = await _client(native);
    final timeline = client.timeline(_roomId);
    timeline.prependPage([_message]);
    timeline.appendAll([
      for (var index = 0; index < 120; index++)
        {
          ..._message,
          'event_id': 'filler-$index',
          'content': {'msgtype': 'm.text', 'body': 'Earlier $index'},
        },
      {
        ..._message,
        'event_id': 'answer',
        'content': {
          'msgtype': 'm.text',
          'body': 'My reply',
          'm.relates_to': {
            'm.in_reply_to': {'event_id': 'original'},
          },
        },
      },
    ]);
    await _show(tester, client);
    native.cursors.clear();
    native.reads.clear();
    return (native, client);
  }

  final quote = find.byKey(const ValueKey(('matrix-quote', 'answer')));
  Finder target(String id) =>
      find.byKey(ValueKey(('matrix-history-target', id)));
  final backToReply = find.byKey(const ValueKey('matrix-history-to-reply'));
  final latest = find.byKey(const ValueKey('matrix-history-latest'));

  final earlier = {..._message, 'event_id': r'$before'};
  Future<(_Native, MatrixClientService)> showUnloadedQuote(
    WidgetTester tester, {
    bool removed = false,
  }) async {
    final native = _Native();
    final client = await _client(native);
    native.emit({
      'type': 'timeline',
      'roomId': _roomId,
      'limited': true,
      'prevBatch': 'before',
      'events': [
        if (removed)
          {
            'event_id': r'$gone',
            'type': 'm.room.redaction',
            'redacts': r'$before',
          },
        {
          ..._message,
          'event_id': 'answer',
          'content': {
            'msgtype': 'm.text',
            'body': 'My reply',
            'm.relates_to': {
              'm.in_reply_to': {'event_id': r'$before'},
            },
          },
        },
      ],
    });
    await tester.pump();
    await _show(tester, client);
    native.cursors.clear();
    native.reads.clear();
    return (native, client);
  }

  testWidgets('an unloaded Matrix quote requests only one page per tap', (
    tester,
  ) async {
    final (native, _) = await showUnloadedQuote(tester);
    expect(
      find.text('Original message · Load earlier messages'),
      findsOneWidget,
    );
    expect(native.cursors, isEmpty);
    final page = native.hold('messages');
    final stale = tester.widget<InkWell>(quote).onTap!;
    stale();
    stale();
    await tester.pumpAndSettle();
    expect(native.cursors, ['before']);
    expect(tester.widget<InkWell>(quote).onTap, isNull);
    native.emit({
      'type': 'timeline',
      'roomId': _roomId,
      'events': [
        {..._message, 'event_id': 'new'},
      ],
    });
    page.complete({'events': [], 'end': 'another-page'});
    await tester.pumpAndSettle();
    stale();
    await tester.pumpAndSettle();
    expect(native.cursors, ['before']);
    expect(native.reads, isEmpty);
    final second = native.hold('messages');
    await tester.tap(quote);
    second.complete({
      'events': [
        for (var i = 0; i < 29; i++) {..._message, 'event_id': 'filler-$i'},
        earlier,
      ],
    });
    await tester.pumpAndSettle();
    expect(native.cursors, ['before', 'another-page']);
    expect(target(r'$before'), findsOneWidget);
    await tester.tap(backToReply);
    await tester.pumpAndSettle();
    expect(target('answer'), findsOneWidget);
    expect(native.reads, isEmpty);
    await tester.tap(latest);
    await tester.pumpAndSettle();
    expect(native.reads, [(_roomId, 'new')]);
  });

  for (final end in ['removed', 'exhausted']) {
    testWidgets('an unloaded Matrix quote stops when $end', (tester) async {
      final (native, _) = await showUnloadedQuote(
        tester,
        removed: end == 'removed',
      );
      if (end == 'exhausted') {
        final page = native.hold('messages');
        await tester.tap(quote);
        page.complete({'events': []});
        await tester.pumpAndSettle();
      }
      expect(find.text('Original message · Unavailable'), findsOneWidget);
      expect(tester.widget<InkWell>(quote).onTap, isNull);
      expect(native.cursors, end == 'removed' ? [] : ['before']);
      expect(native.reads, isEmpty);
    });
  }

  testWidgets('a failed Matrix quote page needs another explicit tap', (
    tester,
  ) async {
    final (native, _) = await showUnloadedQuote(tester);
    final page = native.hold('messages');
    await tester.tap(quote);
    page.completeError(StateError('offline'));
    await tester.pumpAndSettle();
    expect(native.cursors, ['before']);
    expect(target('answer'), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
    expect(native.cursors, ['before']);
    final retry = native.hold('messages');
    await tester.tap(quote);
    retry.complete({
      'events': [earlier],
    });
    await tester.pumpAndSettle();
    expect(target(r'$before'), findsOneWidget);
    expect(native.cursors, ['before', 'before']);
    expect(native.reads, isEmpty);
  });

  for (final end in [
    'latest',
    'redaction',
    'sign out',
    'covered',
    'inactive',
    'gap',
  ]) {
    testWidgets('a pending Matrix quote page cannot jump after $end', (
      tester,
    ) async {
      final (native, client) = await showUnloadedQuote(tester);
      final page = native.hold('messages');
      await tester.tap(quote);
      await tester.pumpAndSettle();
      expect(native.cursors, ['before']);
      final navigator = Navigator.of(tester.element(quote));
      switch (end) {
        case 'latest':
          await tester.tap(latest);
        case 'redaction':
          native.emit({
            'type': 'timeline',
            'roomId': _roomId,
            'events': [
              {
                'event_id': 'gone',
                'type': 'm.room.redaction',
                'redacts': 'answer',
              },
            ],
          });
        case 'sign out':
          await client.signOut();
        case 'inactive':
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.inactive,
          );
          addTearDown(
            () => tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.resumed,
            ),
          );
        case 'covered':
          unawaited(
            navigator.push<void>(
              MaterialPageRoute(builder: (_) => const Scaffold()),
            ),
          );
        case 'gap':
          native.emit({
            'type': 'timeline',
            'roomId': _roomId,
            'limited': true,
            'events': [_message],
          });
      }
      await tester.pumpAndSettle();
      page.complete({
        'events': [earlier],
      });
      await tester.pumpAndSettle();
      if (end == 'covered') {
        navigator.pop();
        await tester.pumpAndSettle();
      } else if (end == 'inactive') {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();
      }
      expect(target(r'$before'), findsNothing);
      expect(backToReply, findsNothing);
      expect(native.cursors, ['before']);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'a Matrix quote jumps both ways without reading or loading history',
    (tester) async {
      final (native, _) = await showReply(tester);
      await tester.tap(quote);
      await tester.pumpAndSettle();
      expect(target('original'), findsOneWidget);
      expect(backToReply, findsOneWidget);
      native.emit({
        'type': 'timeline',
        'roomId': _roomId,
        'events': [
          {..._message, 'event_id': 'new'},
        ],
      });
      await tester.pumpAndSettle();
      final oldBack = tester.widget<TextButton>(backToReply).onPressed!;
      await tester.tap(backToReply);
      await tester.pumpAndSettle();
      expect(target('answer'), findsOneWidget);
      expect(backToReply, findsNothing);
      expect(native.reads, isEmpty);
      expect(native.cursors, isEmpty);
      await tester.tap(latest);
      await tester.pumpAndSettle();
      oldBack();
      await tester.pumpAndSettle();
      expect(latest, findsNothing);
      expect(native.reads, [(_roomId, 'new')]);
    },
  );

  for (final change in ['redaction', 'timeline reset', 'sign out']) {
    testWidgets('a retained Matrix quote tap is retired by $change', (
      tester,
    ) async {
      final (native, client) = await showReply(tester);
      final tap = tester.widget<InkWell>(quote).onTap!;
      switch (change) {
        case 'redaction':
          native.emit({
            'type': 'timeline',
            'roomId': _roomId,
            'events': [
              {
                'event_id': 'gone',
                'type': 'm.room.redaction',
                'redacts': 'original',
                'origin_server_ts': 300,
                'sender': '@bob:test',
                'content': <String, dynamic>{},
              },
            ],
          });
        case 'timeline reset':
          client.resetTimelines();
        case 'sign out':
          await client.signOut();
      }
      await tester.pumpAndSettle();
      tap();
      await tester.pumpAndSettle();
      expect(target('original'), findsNothing);
      expect(latest, findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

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

  testWidgets(
    'Matrix share typing is opt-in per visit and only reacts to user edits',
    (tester) async {
      final native = _Native()..shareTyping = true;
      final client = await _client(native);
      await _show(tester, client);
      Finder key(String value) => find.byKey(ValueKey(value));
      await tester.enterText(field, 'private');
      await tester.pumpAndSettle();
      expect(native.sharedTyping, isEmpty);
      await tester.tap(key('matrix-room-details'));
      await tester.pumpAndSettle();
      final share = key('matrix-share-typing');
      expect(tester.widget<SwitchListTile>(share).value, isFalse);
      await tester.tap(share);
      await tester.pumpAndSettle();
      final stop = key('matrix-stop-sharing-typing');
      expect(stop, findsOneWidget);
      tester.widget<TextField>(field).controller!.text = 'restored';
      await tester.pump();
      expect(native.sharedTyping, isEmpty);
      await tester.enterText(field, 'new');
      await tester.enterText(field, 'next');
      await tester.pumpAndSettle();
      expect(native.sharedTyping, [true]);
      await tester.tap(key('matrix-room-details'));
      await tester.pumpAndSettle();
      expect(native.sharedTyping, [true, false]);
      expect(tester.widget<SwitchListTile>(share).value, isTrue);
      await tester.tap(share);
      await tester.pumpAndSettle();
      expect(stop, findsNothing);
      await tester.enterText(field, 'off again');
      await tester.pumpAndSettle();
      expect(native.sharedTyping, [true, false]);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Matrix typing stays in the active room and expires on silence', (
    tester,
  ) async {
    final native = _Native();
    final client = await _client(native);
    await _show(tester, client);
    void typing(List<String> users) => native.emit({
      'type': 'sync',
      'typing': {_roomId: users},
    });
    final status = find.byKey(const ValueKey('matrix-typing-status'));
    String? text() => tester.widget<Text>(status).data;
    expect(text(), 'Matrix');
    typing(['@bob:test']);
    await tester.pumpAndSettle();
    expect(text(), '@bob:test is typing…');
    typing([]);
    await tester.pumpAndSettle();
    expect(text(), 'Matrix');
    typing(['@bob:test', '@eve:test']);
    await tester.pumpAndSettle();
    expect(text(), '@bob:test and @eve:test are typing…');
    await tester.pump(const Duration(seconds: 9));
    await tester.pumpAndSettle();
    expect(text(), 'Matrix');
    expect(native.ops, isNot(contains('typing_notice')));
  });

  testWidgets(
    'Matrix member invitation needs review and stops when the room closes',
    (tester) async {
      final native = _Native()
        ..roomMembers = true
        ..inviteMember = true;
      final client = await _client(native);
      await _show(tester, client);
      Finder key(String value) => find.byKey(ValueKey(value));
      Future<void> tap(String name) async {
        final target = key(name);
        await tester.ensureVisible(target);
        await tester.pumpAndSettle();
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      Future<void> review() async {
        await tap('matrix-member-invite');
        await tester.enterText(key('matrix-invite-user'), '@new:test');
        await tap('matrix-invite-review');
        expect(find.text('@new:test'), findsOneWidget);
        expect(
          find.text('Room history starts with the invitation.'),
          findsOneWidget,
        );
        expect(
          find.text('Messages in this room are unencrypted.'),
          findsOneWidget,
        );
      }

      await tap('matrix-room-details');
      await tap('matrix-members');
      await review();
      final cancelled = tester
          .widget<FilledButton>(key('matrix-invite-confirm'))
          .onPressed!;
      await tap('matrix-invite-back');
      cancelled();
      await tester.pumpAndSettle();
      expect(native.invitations, isEmpty);
      await review();
      expect(native.invitations, isEmpty);
      await tap('matrix-invite-confirm');
      expect(native.invitations.single['userId'], '@new:test');
      expect(native.invitations.single['roomId'], _roomId);
      expect(find.textContaining('Invitation sent.'), findsOneWidget);
      await tap('matrix-invite-back');
      await review();
      final stale = tester
          .widget<FilledButton>(key('matrix-invite-confirm'))
          .onPressed!;
      native.rooms = [];
      await client.refreshRooms();
      await tester.pumpAndSettle();
      stale();
      await tester.pumpAndSettle();
      expect(native.invitations, hasLength(1));
      expect(find.text('@new:test'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Matrix roster opens an existing DM and closes it when the pair changes',
    (tester) async {
      const pair = {
        ..._other,
        'direct': true,
        'directTargets': ['@bob:test'],
        'encrypted': true,
        'members': 2,
      };
      final native = _Native()
        ..roomMembers = true
        ..openDirect = true
        ..rooms = [_joined, pair];
      final client = await _client(native);
      await _show(tester, client);
      Finder key(String value) => find.byKey(ValueKey(value));
      for (final name in [
        'matrix-room-details',
        'matrix-members',
        'matrix-member-@bob:test',
        'matrix-member-chat',
      ]) {
        final target = key(name);
        await tester.ensureVisible(target);
        await tester.pumpAndSettle();
        await tester.tap(target);
        await tester.pumpAndSettle();
      }
      expect(native.ops.where((op) => op == 'open_roster_chat'), hasLength(1));
      expect(native.ops, isNot(contains('create_dm')));
      expect(native.ops, isNot(contains('invite_member')));
      expect(
        tester.widget<MatrixRoomScreen>(find.byType(MatrixRoomScreen)).roomId,
        _otherId,
      );
      expect(find.byType(TextField), findsOneWidget);
      native.rooms = [
        _joined,
        {...pair, 'members': 3},
      ];
      await client.refreshRooms();
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
      native.rooms = [_joined, pair];
      await client.refreshRooms();
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(
        tester.widget<MatrixRoomScreen>(find.byType(MatrixRoomScreen)).roomId,
        _roomId,
      );
      expect(find.byType(TextField), findsOneWidget);
    },
  );

  testWidgets(
    'Matrix member search and identity checks retire with the reviewed chat',
    (tester) async {
      final native = _Native()
        ..roomMembers = true
        ..rooms = [
          _joined,
          {
            ..._other,
            'encrypted': true,
            'members': 2,
            'direct': true,
            'directTargets': ['@bob:test'],
          },
        ]
        ..crossSigningUsers.add('@bob:test');
      final client = await _client(native);
      await _show(tester, client);
      Finder key(String value) => find.byKey(ValueKey(value));
      await tester.tap(key('matrix-room-details'));
      await tester.pumpAndSettle();
      await tester.tap(key('matrix-members'));
      await tester.pumpAndSettle();
      expect(key('matrix-member-@alice:fake.test'), findsOneWidget);
      expect(key('matrix-member-invite'), findsNothing);
      expect(find.text('Partial list · 2 synced'), findsOneWidget);
      await tester.enterText(key('matrix-member-search'), 'bob');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(native.memberSearches, ['', 'bob']);
      expect(key('matrix-member-@alice:fake.test'), findsNothing);
      await tester.tap(key('matrix-member-@bob:test'));
      await tester.pumpAndSettle();
      expect(find.text('Power level · 10'), findsOneWidget);
      expect(key('matrix-member-chat'), findsNothing);
      expect(native.ops, isNot(contains('user_verified')));
      await tester.tap(key('matrix-member-check'));
      await tester.pumpAndSettle();
      expect(find.text(_otherId), findsOneWidget);
      final verify = tester
          .widget<FilledButton>(key('matrix-member-verify'))
          .onPressed!;
      expect(native.verificationsStarted, isEmpty);
      native.rooms = [_joined];
      await client.refreshRooms();
      await tester.pumpAndSettle();
      expect(key('matrix-member-verify'), findsNothing);
      verify();
      await tester.pumpAndSettle();
      expect(native.verificationsStarted, isEmpty);
      expect(native.ops, isNot(contains('create_dm')));
      native.rooms = [];
      await client.refreshRooms();
      await tester.pumpAndSettle();
      expect(key('matrix-member-check'), findsNothing);
    },
  );

  testWidgets(
    'Matrix recent messages are read-only and retire on live redaction',
    (tester) async {
      final native = _Native()..recentHistory = true;
      final client = await _client(native);
      await _show(tester, client);
      Finder key(String value) => find.byKey(ValueKey(value));
      await tester.tap(key('matrix-room-details'));
      await tester.pumpAndSettle();
      await tester.tap(key('matrix-recent-history'));
      await tester.pumpAndSettle();
      expect(find.text('Cached only'), findsOneWidget);
      expect(native.reads, isEmpty);
      expect(client.timeline(_roomId).isEmpty, isTrue);
      await tester.tap(key('matrix-history-clear'));
      await tester.pumpAndSettle();
      final stale = tester
          .widget<FilledButton>(key('matrix-history-confirm-clear'))
          .onPressed!;
      native.emit({
        'type': 'timeline',
        'roomId': _roomId,
        'events': [
          {
            'event_id': r'$cut',
            'type': 'm.room.redaction',
            'redacts': r'$recent',
          },
        ],
      });
      await tester.pumpAndSettle();
      expect(find.text('Cached only'), findsNothing);
      expect(find.textContaining('The room changed.'), findsOneWidget);
      stale();
      expect(native.ops, isNot(contains('clear_recent_history')));
      await tester.tap(find.byTooltip('Refresh from local sync'));
      await tester.pumpAndSettle();
      expect(
        find.text('No recent synced messages are available here.'),
        findsOneWidget,
      );
      expect(native.reads, isEmpty);
    },
  );

  testWidgets(
    'Matrix room alert changes require a current membership and explicit save',
    (tester) async {
      final native = _Native()..roomAlerts = true;
      final client = await _client(native);
      await _show(tester, client);
      Finder key(String value) => find.byKey(ValueKey(value));
      Future<void> open() async {
        await tester.tap(key('matrix-room-details'));
        await tester.pumpAndSettle();
        await tester.tap(key('matrix-alerts'));
        await tester.pumpAndSettle();
      }

      await open();
      expect(find.textContaining('Matrix alerts are off'), findsOneWidget);
      await tester.tap(key('matrix-alert-muted'));
      await tester.pumpAndSettle();
      expect(native.alertMode, 'matrix');
      await tester.tap(key('matrix-alert-save'));
      await tester.pumpAndSettle();
      expect(native.alertMode, 'muted');
      expect(native.revision, 1);
      expect(client.notificationsEnabled, isFalse);
      await open();
      expect(
        tester.widget<ChoiceChip>(key('matrix-alert-muted')).selected,
        isTrue,
      );
      await tester.tap(key('matrix-alert-matrix'));
      await tester.pumpAndSettle();
      final stale = tester
          .widget<FilledButton>(key('matrix-alert-save'))
          .onPressed!;
      native.rooms = [_other];
      await client.refreshRooms();
      await tester.pumpAndSettle();
      stale();
      await tester.pumpAndSettle();
      expect(native.revision, 1);
      expect(key('matrix-alert-save'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Matrix room priority dialog retires with its membership', (
    tester,
  ) async {
    final native = _Native()
      ..rooms = [
        {..._joined, 'priority': 'normal', 'alias': '#group:test'},
      ];
    final client = await _client(native);
    await _show(tester, client);
    Finder key(String value) => find.byKey(ValueKey(value));
    await tester.tap(key('matrix-room-details'));
    await tester.pumpAndSettle();
    expect(find.text('#group:test'), findsOneWidget);
    await tester.tap(key('matrix-priority-favorite'));
    await tester.pumpAndSettle();
    final save = tester
        .widget<FilledButton>(key('matrix-priority-save'))
        .onPressed!;
    final result = native.hold('room_priority');
    save();
    save();
    await tester.pumpAndSettle();
    expect(native.ops.where((op) => op == 'room_priority'), hasLength(1));
    native.rooms = [_other];
    await client.refreshRooms();
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    save();
    result.complete({});
    await tester.pumpAndSettle();
    expect(native.ops.where((op) => op == 'room_priority'), hasLength(1));
    expect(find.textContaining('Room priority sent'), findsNothing);
  });

  for (final replaced in [false, true]) {
    testWidgets(
      'Matrix leave confirms the exact room once, replaced=$replaced',
      (tester) async {
        final native = _Native()..reviewedLeave = true;
        final client = await _client(native);
        await _show(tester, client);
        Finder key(String value) => find.byKey(ValueKey(value));
        await tester.tap(key('matrix-room-details'));
        await tester.pumpAndSettle();
        await tester.tap(key('matrix-leave-review'));
        await tester.pumpAndSettle();
        expect(find.text('Leaving as @alice:fake.test'), findsOneWidget);
        expect(find.textContaining('last member'), findsOneWidget);
        final cancelled = tester
            .widget<FilledButton>(key('matrix-leave-confirm'))
            .onPressed!;
        await tester.tap(key('matrix-leave-cancel'));
        await tester.pumpAndSettle();
        cancelled();
        expect(native.ops, isNot(contains('leave_joined')));
        await tester.tap(key('matrix-leave-review'));
        await tester.pumpAndSettle();
        final confirm = tester
            .widget<FilledButton>(key('matrix-leave-confirm'))
            .onPressed!;
        if (replaced) {
          native.rooms = [_other];
          await client.refreshRooms();
          native.rooms = [_joined, _other];
          await client.refreshRooms();
          await tester.pumpAndSettle();
          expect(find.byType(AlertDialog), findsNothing);
        } else {
          native.rooms = [_other];
        }
        confirm();
        confirm();
        await tester.pumpAndSettle();
        expect(
          native.ops.where((op) => op == 'leave_joined'),
          hasLength(replaced ? 0 : 1),
        );
        expect(native.ops, isNot(contains('leave')));
        expect(client.room(_otherId), isNotNull);
        expect(find.text('Unavailable'), findsOneWidget);
      },
    );
  }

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

  for (final action in [
    'start',
    'continue',
    'quote',
    'sign out',
    'older native',
  ]) {
    testWidgets('Matrix thread handles $action', (tester) async {
      final native = _Native()
        ..messageCommands = true
        ..threads = action != 'older native';
      final client = await _client(native);
      client.timeline(_roomId).appendAll([
        {..._message, 'event_id': r'$root'},
        if (action != 'start')
          {
            ..._message,
            'event_id': r'$child',
            'content': {
              'msgtype': 'm.text',
              'body': 'Child',
              'm.relates_to': {'rel_type': 'm.thread', 'event_id': r'$root'},
            },
          },
      ]);
      await _show(tester, client);
      Finder key(String value) => find.byKey(ValueKey(value));
      if (action == 'start') {
        tester
            .widget<CourierRoomBubble>(find.byType(CourierRoomBubble))
            .onMenu!();
        await tester.pumpAndSettle();
        await tester.tap(key('matrix-thread-start'));
      } else {
        await tester.tap(key(r'matrix-thread-$child'));
        await tester.pumpAndSettle();
        expect(find.text('Loaded replies · 1'), findsOneWidget);
        final write = key('matrix-thread-compose');
        if (action == 'older native') {
          expect(write, findsNothing);
          expect(
            find.text('Update Conest to send messages in threads.'),
            findsOneWidget,
          );
          expect(native.commands, isEmpty);
          return;
        }
        if (action == 'sign out') {
          final stale = tester.widget<FilledButton>(write).onPressed!;
          await client.signOut();
          await tester.pumpAndSettle();
          stale();
          await tester.pumpAndSettle();
          expect(find.text('Child'), findsNothing);
          expect(write, findsNothing);
          expect(native.commands, isEmpty);
          return;
        }
        await tester.tap(
          action == 'quote' ? key(r'matrix-thread-quote-$child') : write,
        );
      }
      await tester.pumpAndSettle();
      expect(
        find.text(
          action == 'quote' ? 'Reply in thread · Child' : 'Thread · Hello',
        ),
        findsOneWidget,
      );
      expect(
        tester
            .widget<IconButton>(
              find.widgetWithIcon(IconButton, Icons.attach_file),
            )
            .onPressed,
        isNull,
      );
      await tester.enterText(field, 'reply here');
      final result = native.hold('send_message');
      await tester.tap(send);
      await tester.pump();
      result.complete({'eventId': r'$sent'});
      await tester.pumpAndSettle();
      expect(native.commands.single, {
        'kind': 'thread',
        'roomId': _roomId,
        'body': 'reply here',
        'root': r'$root',
        'target': action == 'start' ? r'$root' : r'$child',
        'fallback': action != 'quote',
        'transaction': native.transactions.single,
      });
      expect(native.ops, isNot(contains('send_raw')));
      expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    });
  }

  testWidgets('Matrix pins use synced state and only loaded messages', (
    tester,
  ) async {
    final native = _Native()
      ..roomPins = true
      ..pinIds = [r'$visible', r'$missing'];
    final client = await _client(native);
    client.timeline(_roomId).appendAll([
      {..._message, 'event_id': r'$visible'},
      {..._message, 'event_id': r'$other'},
    ]);
    await _show(tester, client);
    native.cursors.clear();
    native.reads.clear();
    Finder key(String value) => find.byKey(ValueKey(value));
    Finder hit(String id) => find.byKey(ValueKey(('matrix-history-hit', id)));
    await tester.tap(key('matrix-room-search'));
    await tester.pumpAndSettle();
    expect(native.pinRequests, isEmpty);
    await tester.tap(key('matrix-history-pinned'));
    await tester.pumpAndSettle();
    expect(hit(r'$visible'), findsOneWidget);
    expect(hit(r'$other'), findsNothing);
    expect(native.pinRequests.single, {
      'roomId': _roomId,
      'owner': '@alice:fake.test',
    });
    await tester.enterText(key('matrix-history-query'), 'hello');
    await tester.pump(const Duration(milliseconds: 180));
    await tester.pumpAndSettle();
    await tester.tap(hit(r'$visible'));
    await tester.pumpAndSettle();
    final oldReply = tester
        .widget<TextButton>(key('matrix-history-reply'))
        .onPressed!;
    native.emit({
      'type': 'sync',
      'roomPinsChanged': [_otherId],
    });
    await tester.pump();
    expect(find.text('Message context'), findsOneWidget);
    expect(native.pinRequests, hasLength(1));
    native.pinIds = [r'$other'];
    native.emit({
      'type': 'sync',
      'roomPinsChanged': [_roomId],
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 180));
    await tester.pumpAndSettle();
    oldReply();
    await tester.pumpAndSettle();
    expect(hit(r'$visible'), findsNothing);
    expect(hit(r'$other'), findsOneWidget);
    expect(native.pinRequests, hasLength(2));
    expect(native.pinRequests.last['membership'], r'$join');
    expect(find.text('Message context'), findsNothing);
    expect(find.textContaining('Reply to'), findsNothing);
    expect(native.cursors, isEmpty);
    expect(native.reads, isEmpty);
    expect(native.ops, isNot(contains('download')));
    await tester.pump(const Duration(milliseconds: 320));
    await tester.pumpAndSettle();
  });

  test(
    'Matrix pins reject a stale membership and stale async responses',
    () async {
      final native = _Native()..roomPins = true;
      final client = await _client(native);
      final view = client.openRoomPins(_roomId);
      addTearDown(view.close);
      final delayed = native.hold('room_pins');
      final stale = expectLater(view.read(), throwsStateError);
      native.emit({
        'type': 'sync',
        'roomPinsChanged': [_roomId],
      });
      await Future<void>.delayed(Duration.zero);
      native.pinIds = [r'$live', r'$live'];
      expect(await view.read(), {r'$live'});
      delayed.complete({
        'owner': '@alice:fake.test',
        'roomId': _roomId,
        'membership': r'$join',
        'ids': [r'$late'],
      });
      await stale;
      expect(await view.read(), {r'$live'});
      expect(native.pinRequests, hasLength(2));
      native.emit({
        'type': 'sync',
        'roomPinsChanged': [_roomId],
      });
      await Future<void>.delayed(Duration.zero);
      for (final mismatch in [
        {'roomId': _otherId},
        {'owner': '@other:test'},
        {'membership': r'$rejoin'},
        {
          'ids': ['bad'],
        },
        {'ids': List.filled(1025, r'$live')},
      ]) {
        final response = native.hold('room_pins');
        final invalid = expectLater(view.read(), throwsStateError);
        response.complete({
          'owner': '@alice:fake.test',
          'roomId': _roomId,
          'membership': r'$join',
          'ids': [r'$late'],
          ...mismatch,
        });
        await invalid;
      }
      final pending = native.hold('room_pins');
      final retired = expectLater(view.read(), throwsStateError);
      await client.signOut();
      pending.complete({
        'owner': '@alice:fake.test',
        'roomId': _roomId,
        'membership': r'$join',
        'ids': [r'$late'],
      });
      await retired;
      expect(view.current, isFalse);
      await expectLater(view.read(), throwsStateError);
    },
  );

  testWidgets('Matrix attachment captions appear beside the correct files', (
    tester,
  ) async {
    final native = _Native();
    final client = await _client(native);
    client.timeline(_roomId).appendAll([
      for (final kind in ['file', 'video', 'audio'])
        {
          ..._message,
          'event_id': kind,
          'content': {
            'msgtype': 'm.$kind',
            'body': 'Notes for $kind',
            'filename': 'Evening.$kind',
            'url': 'mxc://test/$kind',
          },
        },
      {
        ..._message,
        'event_id': 'plain',
        'content': {
          'msgtype': 'm.file',
          'body': 'plain.txt',
          'filename': 'plain.txt',
          'url': 'mxc://test/plain',
        },
      },
    ]);
    await _show(tester, client);
    for (final kind in ['file', 'video', 'audio']) {
      expect(find.text('Evening.$kind'), findsOneWidget);
      expect(find.text('Notes for $kind'), findsOneWidget);
    }
    expect(find.text('plain.txt'), findsOneWidget);
    expect(native.ops, isNot(contains('download')));
  });

  testWidgets('Matrix room attachment filters never fetch or mark media read', (
    tester,
  ) async {
    final native = _Native();
    final client = await _client(native);
    client.timeline(_roomId).appendAll([
      _message,
      for (final kind in ['file', 'video', 'audio'])
        {
          ..._message,
          'event_id': kind,
          'content': {
            'msgtype': 'm.$kind',
            'body': 'Shared item',
            'filename': 'Evening.$kind',
            'url': 'mxc://test/$kind',
          },
        },
    ]);
    await _show(tester, client);
    native.cursors.clear();
    native.reads.clear();
    Finder key(String value) => find.byKey(ValueKey(value));
    Finder hit(String id) => find.byKey(ValueKey(('matrix-history-hit', id)));
    await tester.tap(key('matrix-room-search'));
    await tester.pumpAndSettle();
    expect(key('matrix-history-pinned'), findsNothing);
    await tester.tap(key('matrix-history-files'));
    await tester.pumpAndSettle();
    expect(hit('file'), findsOneWidget);
    expect(hit('video'), findsNothing);
    await tester.enterText(key('matrix-history-query'), 'Evening');
    await tester.pump(const Duration(milliseconds: 180));
    await tester.pumpAndSettle();
    expect(hit('file'), findsOneWidget);
    final oldFile = tester.widget<ListTile>(hit('file')).onTap!;
    await tester.tap(key('matrix-history-videos'));
    await tester.pumpAndSettle();
    expect(hit('file'), findsNothing);
    expect(hit('video'), findsOneWidget);
    oldFile();
    await tester.pumpAndSettle();
    expect(find.text('Message context'), findsNothing);
    await tester.tap(key('matrix-history-videos'));
    await tester.pumpAndSettle();
    expect(hit('file'), findsOneWidget);
    expect(hit('video'), findsOneWidget);
    expect(hit('audio'), findsOneWidget);
    expect(hit('original'), findsNothing);
    expect(native.ops, isNot(contains('download')));
    expect(native.cursors, isEmpty);
    expect(native.reads, isEmpty);
  });

  for (final outcome in ['reply', 'redaction', 'sign out']) {
    testWidgets('Matrix local history search handles $outcome', (tester) async {
      final native = _Native();
      final client = await _client(native);
      await _show(tester, client);
      final initial = native.hold('messages');
      client.resetTimelines();
      await tester.pump();
      initial.complete({
        'events': [_message],
        'end': 'older',
      });
      await tester.pumpAndSettle();
      native.cursors.clear();
      native.reads.clear();
      Finder key(String value) => find.byKey(ValueKey(value));
      await tester.tap(key('matrix-room-search'));
      await tester.pumpAndSettle();
      await tester.enterText(key('matrix-history-query'), 'private');
      await tester.pump(const Duration(milliseconds: 180));
      await tester.pumpAndSettle();
      expect(native.cursors, isEmpty);
      expect(find.textContaining('No matches'), findsOneWidget);
      final older = native.hold('messages');
      await tester.tap(key('matrix-search-older'));
      await tester.pump();
      expect(native.cursors, ['older']);
      older.complete({
        'events': [
          {
            ..._message,
            'event_id': 'past',
            'content': {'msgtype': 'm.text', 'body': 'private note'},
          },
        ],
      });
      await tester.pumpAndSettle();
      await tester.tap(find.text('private note'));
      await tester.pumpAndSettle();
      expect(find.text('Message context'), findsOneWidget);
      expect(native.reads, isEmpty);
      final reply = tester
          .widget<TextButton>(key('matrix-history-reply'))
          .onPressed!;
      if (outcome == 'reply') {
        reply();
        await tester.pumpAndSettle();
        expect(find.textContaining('Reply to'), findsOneWidget);
        expect(native.sentMessages, isEmpty);
      } else {
        if (outcome == 'sign out') {
          await client.signOut();
        } else {
          native.emit({
            'type': 'timeline',
            'roomId': _roomId,
            'events': [
              {
                'event_id': 'remove',
                'sender': '@bob:test',
                'type': 'm.room.redaction',
                'redacts': 'past',
                'origin_server_ts': 2,
                'content': <String, dynamic>{},
              },
            ],
          });
        }
        await tester.pumpAndSettle();
        reply();
        await tester.pumpAndSettle();
        expect(find.text('private note'), findsNothing);
        expect(find.textContaining('Reply to'), findsNothing);
        expect(find.text('Message context'), findsNothing);
        expect(native.sentMessages, isEmpty);
        if (outcome == 'sign out') {
          expect(key('matrix-history-query'), findsNothing);
        }
      }
    });
  }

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

  Future<void> startTarget(WidgetTester tester, {bool edit = false}) async {
    tester.widget<CourierRoomBubble>(find.byType(CourierRoomBubble)).onMenu!();
    await tester.pumpAndSettle();
    await tester.tap(
      find.widgetWithIcon(ListTile, edit ? Icons.edit_outlined : Icons.reply),
    );
    await tester.pumpAndSettle();
  }

  final cancelTarget = find.widgetWithIcon(IconButton, Icons.close);
  final fileButton = find.widgetWithIcon(IconButton, Icons.attach_file);
  String composerText(WidgetTester tester) =>
      tester.widget<TextField>(field).controller!.text;

  const media = {
    'msgtype': 'm.file',
    'filename': 'notes.txt',
    'body': 'First caption',
    'file': {
      'url': 'mxc://test/secret-media',
      'key': {'k': 'fixture'},
    },
    'info': {'mimetype': 'text/plain', 'size': 82},
  };
  const attachmentEvent = {
    'type': 'm.room.message',
    'origin_server_ts': 1,
    'event_id': r'$file',
    'sender': '@alice:fake.test',
    'content': media,
  };
  final editCaption = find.byKey(const ValueKey('matrix-edit-caption'));
  final saveCaption = find.byKey(const ValueKey('matrix-save-caption'));
  for (final change in ['add', 'edit', 'remove', 'cancel', 'retry']) {
    testWidgets(
      'Matrix caption edit can $change without uploading or replacing a draft',
      (tester) async {
        final native = _Native()..attachmentCaptionEdits = true;
        final client = await _client(native);
        client.timeline(_roomId).appendAll([
          {
            ...attachmentEvent,
            if (change == 'add') 'content': {...media, 'body': 'notes.txt'},
          },
        ]);
        await _show(tester, client);
        await tester.enterText(field, 'keep in composer');
        await startTarget(tester, edit: true);
        final input = find.descendant(
          of: editCaption,
          matching: find.byType(EditableText),
        );
        expect(
          tester.widget<EditableText>(input).controller.text,
          change == 'add' ? '' : 'First caption',
        );
        expect(tester.widget<FilledButton>(saveCaption).onPressed, isNull);
        await tester.enterText(editCaption, 'notes.txt');
        await tester.pump();
        expect(tester.widget<FilledButton>(saveCaption).onPressed, isNull);
        await tester.enterText(
          editCaption,
          change == 'remove' ? ' ' : 'New\ncaption',
        );
        await tester.pump();
        if (change == 'cancel') {
          await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
          await tester.pumpAndSettle();
          expect(native.captionEdits, isEmpty);
        } else {
          if (change == 'retry') {
            final failed = native.hold('edit_attachment_caption');
            await tester.tap(saveCaption);
            await tester.pump();
            failed.completeError(TimeoutException('uncertain'));
            await tester.pumpAndSettle();
            expect(
              tester.widget<EditableText>(input).controller.text,
              'New\ncaption',
            );
          }
          final pending = native.hold('edit_attachment_caption');
          final submit = tester.widget<FilledButton>(saveCaption).onPressed!;
          submit();
          submit();
          await tester.pump();
          expect(native.captionEdits, hasLength(change == 'retry' ? 2 : 1));
          final command = native.captionEdits.last;
          expect(command, {
            'roomId': _roomId,
            'eventId': r'$file',
            'caption': change == 'remove' ? null : 'New\ncaption',
            'transaction': matches(RegExp(r'^[a-f0-9]{32}$')),
          });
          expect(native.captionEdits.first, command);
          pending.complete({'eventId': r'$edit'});
          await tester.pumpAndSettle();
        }
        expect(editCaption, findsNothing);
        expect(composerText(tester), 'keep in composer');
        expect(native.files, isEmpty);
        expect(native.sentMessages, isEmpty);
        expect(native.commands, isEmpty);
        expect(native.ops, isNot(contains('download')));
      },
    );
  }

  for (final loss in ['redaction', 'edit', 'gap', 'account', 'room']) {
    testWidgets('Matrix caption edit drops stale controls after $loss', (
      tester,
    ) async {
      final native = _Native()..attachmentCaptionEdits = true;
      final client = await _client(native);
      client.timeline(_roomId).appendAll([attachmentEvent]);
      await _show(tester, client);
      await startTarget(tester, edit: true);
      await tester.enterText(editCaption, 'obsolete');
      await tester.pump();
      final submit = tester.widget<FilledButton>(saveCaption).onPressed!;
      if (loss == 'account') {
        await client.signOut();
        await _login(client);
      } else if (loss == 'room') {
        await _show(tester, client, roomId: _otherId);
      } else {
        native.emit({
          'type': 'timeline',
          'roomId': _roomId,
          if (loss == 'gap') 'limited': true,
          'events': [
            if (loss == 'redaction')
              {
                'event_id': r'$delete',
                'type': 'm.room.redaction',
                'redacts': r'$file',
              }
            else if (loss == 'edit')
              {
                ...attachmentEvent,
                'event_id': r'$replace',
                'origin_server_ts': 2,
                'content': {
                  'm.relates_to': {
                    'rel_type': 'm.replace',
                    'event_id': r'$file',
                  },
                  'm.new_content': {...media, 'body': 'Updated elsewhere'},
                },
              }
            else
              attachmentEvent,
          ],
        });
      }
      await tester.pumpAndSettle();
      submit();
      await tester.pumpAndSettle();
      expect(editCaption, findsNothing);
      expect(native.captionEdits, isEmpty);
      expect(native.files, isEmpty);
      expect(native.sentMessages, isEmpty);
      expect(native.commands, isEmpty);
    });
  }

  testWidgets(
    'Matrix caption edit stays unavailable with only upload support',
    (tester) async {
      final native = _Native()..attachmentCaptions = true;
      final client = await _client(native);
      client.timeline(_roomId).appendAll([attachmentEvent]);
      await _show(tester, client);
      tester
          .widget<CourierRoomBubble>(find.byType(CourierRoomBubble))
          .onMenu!();
      await tester.pumpAndSettle();
      expect(find.widgetWithIcon(ListTile, Icons.edit_outlined), findsNothing);
      expect(native.captionEdits, isEmpty);
    },
  );

  testWidgets(
    'Matrix caption edit keeps the new room open on late completion',
    (tester) async {
      final native = _Native()..attachmentCaptionEdits = true;
      final client = await _client(native);
      for (final room in [_roomId, _otherId]) {
        client.timeline(room).appendAll([attachmentEvent]);
      }
      await _show(tester, client);
      await startTarget(tester, edit: true);
      await tester.enterText(editCaption, 'prior room');
      await tester.pump();
      final first = native.hold('edit_attachment_caption');
      await tester.tap(saveCaption);
      await tester.pump();
      expect(native.captionEdits.single['roomId'], _roomId);
      await _show(tester, client, roomId: _otherId);
      await startTarget(tester, edit: true);
      await tester.enterText(editCaption, 'this room');
      await tester.pump();
      first.complete({'eventId': r'$previous'});
      await tester.pumpAndSettle();
      expect(editCaption, findsOneWidget);
      expect(find.text('this room'), findsOneWidget);
      expect(native.captionEdits, hasLength(1));
    },
  );

  test(
    'Matrix caption edit retry binds text, receipt and membership',
    () async {
      final native = _Native()..attachmentCaptionEdits = true;
      final client = await _client(native);
      final timeline = client.timeline(_roomId)..appendAll([attachmentEvent]);
      final item = timeline[r'$file']!;
      final edit = client.prepareCaptionEdit(_roomId, item)!;
      final first = native.hold('edit_attachment_caption');
      final failed = edit.save('new');
      first.complete({});
      await expectLater(failed, throwsStateError);
      final second = native.hold('edit_attachment_caption');
      final pending = edit.save('changed');
      expect(
        native.captionEdits.last['transaction'],
        isNot(native.captionEdits.first['transaction']),
      );
      await expectLater(edit.save('extra'), throwsStateError);
      second.complete({'eventId': r'$updated'});
      await pending;
      expect(edit.current, isFalse);
      await expectLater(edit.save('changed'), throwsStateError);
      final stale = client.prepareCaptionEdit(_roomId, item)!;
      await client.signOut();
      native.attachmentCaptionEdits = false;
      await _login(client);
      client.timeline(_roomId).appendAll([attachmentEvent]);
      await expectLater(stale.save(null), throwsStateError);
      expect(
        client.prepareCaptionEdit(_roomId, client.timeline(_roomId)[r'$file']!),
        isNull,
      );
      expect(native.captionEdits, hasLength(2));
    },
  );

  for (final action in [
    'file picker',
    'cancel edit',
    'send edit',
    'cancel reply',
    'send reply',
  ]) {
    testWidgets('Matrix composer preserves a late plain draft across $action', (
      tester,
    ) async {
      final native = _Native()
        ..messageCommands = true
        ..localDrafts = true;
      final client = await _client(native);
      final edit = action.endsWith('edit');
      client.timeline(_roomId).appendAll([
        {..._message, if (edit) 'sender': client.userId!},
      ]);
      final read = native.hold('draft_read');
      final picker = Completer<FilePickerResult?>();
      await _show(tester, client, pick: () => picker.future);
      final picking = action == 'file picker';
      final submitting = action.startsWith('send');
      if (picking) {
        await tester.tap(attach);
      } else {
        await startTarget(tester, edit: edit);
        if (submitting) await tester.enterText(field, 'targeted text');
      }
      await tester.pump();
      const revision = '12345678901234567890123456789012';
      read.complete({
        'membership': r'$join',
        'body': 'saved plain text',
        'revision': revision,
      });
      await tester.pump();
      if (picking) {
        picker.complete(null);
      } else if (submitting) {
        expect(composerText(tester), 'targeted text');
        final sent = native.hold('send_message');
        await tester.tap(send);
        await tester.pump();
        final command = native.commands.single;
        expect(command['kind'], edit ? 'edit' : 'reply');
        expect(command['target'], 'original');
        expect(command['body'], 'targeted text');
        sent.complete({'eventId': r'$sent'});
      } else {
        expect(composerText(tester), edit ? 'Hello' : '');
        await tester.tap(cancelTarget);
      }
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 1));
      expect(composerText(tester), 'saved plain text');
      expect(native.draftWrites, isEmpty);
      final sent = native.hold('send_message');
      await tester.tap(send);
      await tester.pump();
      expect(native.commands.last['kind'], 'text');
      expect(native.transactions.last, revision);
      sent.complete({'eventId': r'$plain'});
      await tester.pumpAndSettle();
      expect(composerText(tester), isEmpty);
      expect(native.draftWrites.single['expected'], revision);
    });
  }

  testWidgets('Matrix composer retires controls with the selected reply', (
    tester,
  ) async {
    final native = _Native();
    final client = await _client(native);
    client.timeline(_roomId).appendAll([_message]);
    var picks = 0;
    await _show(
      tester,
      client,
      pick: () async {
        picks++;
        return null;
      },
    );
    final plainAttach = tester.widget<IconButton>(fileButton).onPressed!;
    await startTarget(tester);
    await tester.enterText(field, 'only a reply');
    final oldSend = tester
        .widget<CourierComposer>(find.byType(CourierComposer))
        .onSend!;
    final oldCancel = tester.widget<IconButton>(cancelTarget).onPressed!;
    await tester.tap(cancelTarget);
    await tester.pumpAndSettle();
    oldSend();
    await tester.pumpAndSettle();
    expect(native.sentMessages, isEmpty);
    expect(composerText(tester), 'only a reply');
    await startTarget(tester);
    oldCancel();
    plainAttach();
    await tester.pumpAndSettle();
    expect(picks, 0);
    expect(find.textContaining('Reply to'), findsOneWidget);
    expect(tester.widget<IconButton>(fileButton).onPressed, isNull);
    await tester.tap(send);
    await tester.pumpAndSettle();
    expect(native.sentMessages, hasLength(1));
    await tester.tap(attach);
    await tester.pumpAndSettle();
    expect(picks, 1);
  });

  testWidgets('Matrix composer keeps a pending reply out of plain drafts', (
    tester,
  ) async {
    final native = _Native()..messageCommands = true;
    final client = await _client(native);
    client.timeline(_roomId).appendAll([_message]);
    await _show(tester, client);
    await startTarget(tester);
    await tester.enterText(field, 'reply in flight');
    final cancel = tester.widget<IconButton>(cancelTarget).onPressed!;
    final result = native.hold('send_message');
    await tester.tap(send);
    await tester.pump();
    cancel();
    await tester.pump();
    result.complete({'eventId': r'$sent'});
    await tester.pumpAndSettle();
    expect(native.commands.single['kind'], 'reply');
    expect(composerText(tester), isEmpty);
    expect(cancelTarget, findsNothing);
  });

  for (final typed in [false, true]) {
    testWidgets(
      'Matrix composer restores a draft only before typing, typed=$typed',
      (tester) async {
        final native = _Native()
          ..messageCommands = true
          ..localDrafts = true;
        final client = await _client(native);
        final read = native.hold('draft_read');
        await _show(tester, client);
        if (typed) await tester.enterText(field, 'typed');
        const revision = '12345678901234567890123456789012';
        read.complete({
          'membership': r'$join',
          'body': 'restored',
          'revision': revision,
        });
        await tester.pumpAndSettle();
        expect(
          tester.widget<TextField>(field).controller!.text,
          typed ? 'typed' : 'restored',
        );
        await tester.pump(const Duration(seconds: 1));
        if (typed) {
          expect(native.draftWrites.single['body'], 'typed');
        } else {
          expect(native.draftWrites, isEmpty);
        }
        final sendResult = native.hold('send_message');
        await tester.tap(send);
        await tester.pump();
        expect(native.transactions.single, typed ? isNot(revision) : revision);
        sendResult.complete({'eventId': r'$sent'});
        await tester.pumpAndSettle();
        expect(native.draftWrites.last['body'], '');
        expect(native.draftWrites.last['expected'], native.transactions.single);
        expect(tester.widget<TextField>(field).controller!.text, isEmpty);
      },
    );
  }

  testWidgets('a Matrix retry keeps the transaction only for the same draft', (
    tester,
  ) async {
    final native = _Native()..messageCommands = true;
    final client = await _client(native);
    await _show(tester, client);
    await tester.enterText(field, 'retry me');
    for (var i = 0; i < 3; i++) {
      final result = native.hold('send_message');
      await tester.tap(send);
      await tester.pump();
      if (i < 2) {
        result.completeError(StateError('timeout'));
      } else {
        result.complete({'eventId': r'$sent'});
      }
      await tester.pumpAndSettle();
      if (i == 1) {
        await tester.enterText(field, 'different');
        await tester.enterText(field, 'retry me');
      }
    }
    expect(native.transactions, hasLength(3));
    expect(native.transactions[0], native.transactions[1]);
    expect(native.transactions[2], isNot(native.transactions[1]));
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    expect(native.ops, isNot(contains('send_raw')));
  });

  FilePickerResult attachment() => FilePickerResult([
    PlatformFile(name: 'note.txt', path: '/fixture/note.txt', size: 2),
  ]);
  const removeParent = {
    'event_id': r'$remove',
    'sender': '@bob:test',
    'type': 'm.room.redaction',
    'redacts': r'$parent',
    'origin_server_ts': 2,
    'content': <String, dynamic>{},
  };

  for (final outcome in [
    'send',
    'plain',
    'cancel',
    'redaction',
    'room switch',
  ]) {
    testWidgets('Matrix attachment caption review handles $outcome', (
      tester,
    ) async {
      final native = _Native()
        ..messageCommands = true
        ..attachmentReplies = true
        ..attachmentCaptions = true;
      final client = await _client(native);
      client.timeline(_roomId).appendAll([
        {..._message, 'event_id': r'$parent'},
      ]);
      await _show(tester, client, pick: () async => attachment());
      await startTarget(tester);
      await tester.enterText(field, 'keep in composer');
      await tester.tap(attach);
      await tester.pumpAndSettle();
      final caption = find.byKey(const ValueKey('matrix-attachment-caption'));
      expect(caption, findsOneWidget);
      expect(find.text('note.txt'), findsOneWidget);
      expect(find.text('keep in composer'), findsOneWidget);
      expect(native.files, isEmpty);
      await tester.enterText(caption, outcome == 'plain' ? ' ' : 'Extra notes');
      if (outcome == 'redaction') {
        native.emit({
          'type': 'timeline',
          'roomId': _roomId,
          'events': [removeParent],
        });
      } else if (outcome == 'room switch') {
        await _show(tester, client, roomId: _otherId);
      } else if (outcome == 'cancel') {
        await tester.tap(find.byType(TextButton));
      } else {
        final operation = outcome == 'plain'
            ? 'send_file_reply'
            : 'send_file_caption_reply';
        final upload = native.hold(operation);
        await tester.tap(find.byKey(const ValueKey('matrix-attachment-send')));
        await tester.pump();
        final (op, request) = native.files.single;
        expect(op, operation);
        expect(request['target'], r'$parent');
        expect(request['kind'], 'reply');
        expect(request['name'], 'note.txt');
        expect(request['caption'], outcome == 'plain' ? null : 'Extra notes');
        expect(request.values, isNot(contains('keep in composer')));
        upload.complete({'eventId': r'$file'});
      }
      await tester.pumpAndSettle();
      expect(caption, findsNothing);
      if (outcome != 'send' && outcome != 'plain') {
        expect(native.files, isEmpty);
      }
      if (outcome != 'room switch') {
        expect(composerText(tester), 'keep in composer');
      }
      expect(native.commands, isEmpty);
    });
  }

  for (final approve in [false, true]) {
    testWidgets(
      'Matrix caption leaves metadata consent separate, approve=$approve',
      (tester) async {
        final native = _Native()..attachmentCaptions = true;
        final client = await _client(
          native,
          uploadPolicy: ExternalAttachmentPolicy(
            clean: (_, name, {acceptPartial = false}) async =>
                throw FileMetadataException(name),
            rename: (_) => 'approved.txt',
          ),
        );
        await _show(tester, client, pick: () async => attachment());
        await tester.tap(attach);
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('matrix-attachment-caption')),
          'Notes',
        );
        final button = find.byKey(const ValueKey('matrix-attachment-send'));
        final confirm = tester.widget<FilledButton>(button).onPressed!;
        confirm();
        await tester.pump();
        confirm();
        await tester.pumpAndSettle();
        final dialog = find.byType(FileMetadataConsentDialog);
        expect(dialog, findsOneWidget);
        expect(native.files, isEmpty);
        final upload = approve ? native.hold('send_file_caption') : null;
        await tester.tap(
          find.descendant(
            of: dialog,
            matching: find.byType(approve ? FilledButton : TextButton),
          ),
        );
        await tester.pump();
        if (upload == null) {
          expect(native.files, isEmpty);
        } else {
          final (operation, request) = native.files.single;
          expect(operation, 'send_file_caption');
          expect(request['caption'], 'Notes');
          expect(request['name'], 'approved.txt');
          expect(request.containsKey('target'), isFalse);
          upload.complete({'eventId': r'$file'});
        }
        await tester.pumpAndSettle();
        expect(dialog, findsNothing);
      },
    );
  }

  for (final outcome in [
    'sent',
    'typed',
    'failure',
    'cancel',
    'redacted',
    'gap',
    'room switch',
    'edit',
    'review approve',
    'review decline',
    'review redaction',
  ]) {
    testWidgets('Matrix targeted attachment handles $outcome', (tester) async {
      final native = _Native()
        ..messageCommands = true
        ..attachmentReplies = true;
      final review = outcome.startsWith('review');
      final client = await _client(
        native,
        uploadPolicy: review
            ? ExternalAttachmentPolicy(
                clean: (_, name, {acceptPartial = false}) async =>
                    throw FileMetadataException(name),
                rename: (_) => 'approved.txt',
              )
            : null,
      );
      final edit = outcome == 'edit';
      final message = {
        ..._message,
        'event_id': r'$parent',
        if (edit) 'sender': client.userId!,
      };
      client.timeline(_roomId).appendAll([message]);
      final picker = Completer<FilePickerResult?>();
      await _show(tester, client, pick: () => picker.future);
      await startTarget(tester, edit: edit);
      if (edit) {
        expect(tester.widget<IconButton>(fileButton).onPressed, isNull);
        expect(native.files, isEmpty);
        return;
      }
      expect(tester.widget<IconButton>(fileButton).onPressed, isNotNull);
      await tester.tap(attach);
      await tester.pump();
      if (outcome == 'redacted' || outcome == 'gap') {
        native.emit({
          'type': 'timeline',
          'roomId': _roomId,
          if (outcome == 'gap') 'limited': true,
          'events': [outcome == 'gap' ? message : removeParent],
        });
        await tester.pump();
      } else if (outcome == 'room switch') {
        await _show(tester, client, roomId: _otherId);
      }
      final submitted = [
        'sent',
        'typed',
        'failure',
        'review approve',
      ].contains(outcome);
      final upload = submitted ? native.hold('send_file_reply') : null;
      picker.complete(outcome == 'cancel' ? null : attachment());
      await tester.pump();
      if (review) {
        await tester.pumpAndSettle();
        final dialog = find.byType(FileMetadataConsentDialog);
        expect(dialog, findsOneWidget);
        expect(native.files, isEmpty);
        if (outcome == 'review redaction') {
          native.emit({
            'type': 'timeline',
            'roomId': _roomId,
            'events': [removeParent],
          });
        } else {
          await tester.tap(
            find.descendant(
              of: dialog,
              matching: find.byType(submitted ? FilledButton : TextButton),
            ),
          );
        }
        await tester.pump();
      }
      if (upload == null) {
        expect(native.files, isEmpty);
      } else {
        final (operation, request) = native.files.single;
        expect(operation, 'send_file_reply');
        expect(request['roomId'], _roomId);
        expect(request['kind'], 'reply');
        expect(request['target'], r'$parent');
        expect(request.containsKey('root'), isFalse);
        expect(request['name'], review ? 'approved.txt' : 'note.txt');
        if (outcome == 'typed') await tester.enterText(field, 'keep typing');
        if (outcome == 'failure') {
          upload.completeError(StateError('private upload details'));
        } else {
          upload.complete({'eventId': r'$file'});
        }
      }
      await tester.pumpAndSettle();
      expect(find.byType(FileMetadataConsentDialog), findsNothing);
      expect(native.commands, isEmpty);
      expect(native.ops, isNot(contains('send_file')));
      expect(
        find.textContaining('Reply to'),
        outcome == 'sent' ||
                outcome == 'review approve' ||
                outcome == 'room switch'
            ? findsNothing
            : findsOneWidget,
      );
      expect(composerText(tester), outcome == 'typed' ? 'keep typing' : '');
      expect(find.textContaining('private upload details'), findsNothing);
      if (outcome == 'failure') {
        expect(
          find.textContaining('Could not send attachment'),
          findsOneWidget,
        );
        expect(tester.widget<IconButton>(fileButton).onPressed, isNotNull);
      }
    });
  }

  for (final quote in [false, true]) {
    testWidgets(
      'Matrix thread attachment keeps its original child, quote=$quote',
      (tester) async {
        final native = _Native()
          ..messageCommands = true
          ..threads = true
          ..attachmentReplies = true;
        final client = await _client(native);
        final child = {
          ..._message,
          'event_id': r'$child',
          'content': {
            'msgtype': 'm.text',
            'body': 'Child',
            'm.relates_to': {'rel_type': 'm.thread', 'event_id': r'$root'},
          },
        };
        client.timeline(_roomId).appendAll([
          {..._message, 'event_id': r'$root'},
          child,
        ]);
        final picker = Completer<FilePickerResult?>();
        await _show(tester, client, pick: () => picker.future);
        await tester.tap(find.byKey(const ValueKey(r'matrix-thread-$child')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(
            ValueKey(
              quote ? r'matrix-thread-quote-$child' : 'matrix-thread-compose',
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(attach);
        await tester.pump();
        native.emit({
          'type': 'timeline',
          'roomId': _roomId,
          'events': [
            {...child, 'event_id': r'$newest'},
          ],
        });
        await tester.pump();
        final upload = native.hold('send_file_reply');
        picker.complete(attachment());
        await tester.pump();
        final (operation, request) = native.files.single;
        expect(operation, 'send_file_reply');
        expect(request['kind'], 'thread');
        expect(request['root'], r'$root');
        expect(request['target'], r'$child');
        expect(request['fallback'], !quote);
        upload.complete({'eventId': r'$file'});
        await tester.pumpAndSettle();
        expect(cancelTarget, findsNothing);
        expect(native.commands, isEmpty);
      },
    );
  }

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

  for (final replace in [false, true]) {
    testWidgets(
      'Matrix public room join uses the original login, replace=$replace',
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
        await tester.tap(find.byKey(const ValueKey('matrix-join-room')));
        await tester.pumpAndSettle();
        expect(tester.widget<TextField>(field).controller!.text, isEmpty);
        await tester.enterText(field, ' #room:test ');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
        expect(native.joins, isEmpty);
        final result = native.hold('join_address');
        final submit = tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, 'Join'))
            .onPressed!;
        submit();
        submit();
        await tester.pumpAndSettle();
        expect(native.joins, ['#room:test']);
        expect(native.ops, isNot(contains('create_dm')));
        if (replace) {
          await client.signOut();
          await _login(client);
          await tester.pumpAndSettle();
          expect(find.byType(AlertDialog), findsNothing);
        }
        final reads = native.ops.where((op) => op == 'rooms').length;
        result.complete({'roomId': _roomId});
        await tester.pumpAndSettle();
        expect(
          native.ops.where((op) => op == 'rooms').length,
          reads + (replace ? 0 : 1),
        );
        if (replace) {
          expect(find.byType(MatrixRoomScreen), findsNothing);
        } else {
          expect(find.byType(MatrixRoomScreen), findsOneWidget);
          await tester.binding.handlePopRoute();
          await tester.pumpAndSettle();
        }
        await started;
      },
    );
  }

  testWidgets('private Matrix invitations require review by the same login', (
    tester,
  ) async {
    final native = _Native()..privateRooms = true;
    final client = await _client(native);
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: Text('Home'))),
    );
    final context = tester.element(find.text('Home'));
    final started = startMatrixChat(context, client, ConestPalette());
    await tester.pumpAndSettle();
    Finder key(String value) => find.byKey(ValueKey(value));
    await tester.tap(key('matrix-create-room'));
    await tester.pumpAndSettle();
    await tester.enterText(key('matrix-start-target'), 'Room');
    await tester.enterText(key('matrix-start-invitees'), '@bob:test');
    await tester.tap(key('matrix-start-submit'));
    await tester.pumpAndSettle();
    expect(find.text('Create and invite'), findsOneWidget);
    expect(find.text('@bob:test'), findsOneWidget);
    expect(native.ops, isNot(contains('create_group')));
    final stale = tester
        .widget<FilledButton>(key('matrix-start-submit'))
        .onPressed!;
    await client.signOut();
    await _login(client);
    stale();
    await tester.pumpAndSettle();
    expect(native.ops, isNot(contains('create_group')));
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(MatrixRoomScreen), findsNothing);
    await started;
  });

  testWidgets('a failed room lookup keeps the address for another attempt', (
    tester,
  ) async {
    final native = _Native();
    final client = await _client(native);
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: Text('Home'))),
    );
    final context = tester.element(find.text('Home'));
    final started = startMatrixChat(context, client, ConestPalette());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('matrix-join-room')));
    await tester.pumpAndSettle();
    await tester.enterText(field, '#room:test');
    final result = native.hold('join_address');
    await tester.tap(find.text('Join'));
    await tester.pump();
    result.completeError(StateError('private server detail'));
    await tester.pumpAndSettle();
    expect(find.textContaining('private server detail'), findsNothing);
    expect(find.textContaining('Could not join'), findsOneWidget);
    expect(tester.widget<TextField>(field).controller!.text, '#room:test');
    final second = native.hold('join_address');
    await tester.tap(find.text('Join'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    second.complete({'roomId': _roomId});
    await tester.pumpAndSettle();
    expect(native.joins, ['#room:test', '#room:test']);
    expect(find.byType(MatrixRoomScreen), findsNothing);
    await started;
  });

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
        final reads = native.ops.where((op) => op == 'rooms').length;
        created.complete({'roomId': _roomId});
        await tester.pumpAndSettle();
        expect(native.ops.where((op) => op == 'rooms').length, reads);
        expect(find.byType(MatrixRoomScreen), findsNothing);
        if (stage == 'dialog') expect(native.ops, isNot(contains('create_dm')));
        await started;
      },
    );
  }
}
