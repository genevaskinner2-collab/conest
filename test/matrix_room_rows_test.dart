import 'package:conest/src/conest_theme.dart';
import 'package:conest/src/matrix_service.dart';
import 'package:conest/src/matrix_timeline.dart';
import 'package:conest/src/ui/courier_chat.dart';
import 'package:conest/src/ui/matrix_room_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_matrix_native.dart';

const _roomId = '!room:test';

class _History extends MatrixTimeline {
  int copies = 0;

  @override
  List<MatrixTimelineItem> get items {
    copies++;
    return super.items;
  }
}

class _Client extends MatrixClientService {
  _Client()
    : super(
        api: FakeMatrixNative(FakeMatrixHub())
          ..rooms = [
            {'roomId': _roomId, 'name': 'Room'},
          ],
        store: () async => (path: '/store', passphrase: 'fixture'),
        onSession: (_) async {},
      );

  _History history = _History();
  final reads = <String>[];
  bool failRead = false;

  @override
  MatrixTimeline timeline(String roomId) => history;

  @override
  MatrixTimeline loadedTimeline(String roomId) => history;

  @override
  bool hasOlder(String roomId) => false;

  @override
  Future<void> markRead(String roomId, String eventId) async {
    reads.add(eventId);
    if (failRead) throw StateError('offline');
  }

  void changed() => notifyListeners();
}

Future<_Client> _client() async {
  final client = _Client();
  addTearDown(client.dispose);
  await client.signInWithPassword(
    homeserver: 'https://matrix.test',
    user: 'alice',
    password: 'fixture',
  );
  return client;
}

Map<String, dynamic> _event(
  int id, {
  String? member,
  String text = 'Message',
}) => {
  'event_id': 'e$id',
  'type': member == null ? 'm.room.message' : 'm.room.member',
  'sender': '@bob:test',
  'origin_server_ts': id,
  if (member != null) 'state_key': '@bob:test',
  'content': member == null
      ? {'msgtype': 'm.text', 'body': '$text $id'}
      : {'membership': 'join', 'displayname': member},
};

Future<void> _show(WidgetTester tester, _Client client) async {
  await tester.pumpWidget(
    MaterialApp(
      home: MatrixRoomScreen(
        client: client,
        roomId: _roomId,
        palette: ConestPalette(),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

ScrollPosition _scroll(WidgetTester tester) =>
    tester.widget<ListView>(find.byType(ListView)).controller!.position;

Finder _readingRow(WidgetTester tester) {
  final anchor = tester
      .widgetList<CourierRoomBubble>(find.byType(CourierRoomBubble))
      .firstWhere((bubble) {
        final top = tester.getTopLeft(find.byWidget(bubble)).dy;
        return top > 130 && top < 400;
      });
  return find.byWidgetPredicate(
    (w) => w is CourierRoomBubble && w.time == anchor.time,
  );
}

void main() {
  testWidgets('Matrix room retries a failed receipt on unchanged sync', (
    tester,
  ) async {
    final client = await _client();
    client.history.appendAll([_event(1)]);
    client.failRead = true;
    await _show(tester, client);
    expect(client.reads, ['e1']);
    client.failRead = false;
    client.changed();
    await tester.pumpAndSettle();
    client.changed();
    await tester.pumpAndSettle();
    expect(client.reads, ['e1', 'e1']);
  });

  testWidgets('Matrix room ignores unrelated sync and keeps live reactions', (
    tester,
  ) async {
    final client = await _client();
    client.history.appendAll([for (var i = 1; i <= 4096; i++) _event(i)]);
    await _show(tester, client);
    final bubbles = find.byType(CourierRoomBubble);
    final before = tester.widgetList<CourierRoomBubble>(bubbles).toList();
    expect(before, isNotEmpty);
    for (var i = 0; i < 10; i++) {
      client.changed();
      await tester.pump();
    }
    expect(tester.widgetList<CourierRoomBubble>(bubbles), before);
    client.history.appendAll([
      {
        'event_id': 'reaction',
        'type': 'm.reaction',
        'sender': '@chris:test',
        'content': {
          'm.relates_to': {'event_id': 'e4096', 'key': '👍'},
        },
      },
    ]);
    client.changed();
    await tester.pumpAndSettle();
    expect(find.text('👍 1'), findsOneWidget);
    client.history.appendAll([
      {'event_id': 'remove', 'type': 'm.room.redaction', 'redacts': 'reaction'},
    ]);
    client.changed();
    await tester.pumpAndSettle();
    expect(find.text('👍 1'), findsNothing);
    expect(client.reads, ['e4096']);
    expect(client.history.copies, 0);
  });

  testWidgets('Matrix room holds expanded joins across incoming messages', (
    tester,
  ) async {
    final client = await _client();
    client.showMembershipEvents = true;
    client.history.appendAll([
      _event(1, member: 'A'),
      _event(2, member: 'B'),
      _event(3, member: 'C'),
    ]);
    await _show(tester, client);
    await tester.tap(find.text('A joined, B joined and 1 more'));
    await tester.pumpAndSettle();
    for (var i = 4; i <= 5; i++) {
      client.history.appendAll([_event(i)]);
      client.changed();
      await tester.pumpAndSettle();
      expect(find.text('A joined\nB joined\nC joined'), findsOneWidget);
    }
    expect(client.reads, ['e3', 'e4', 'e5']);
  });

  for (final retire in ['redaction', 'gap', 'latest']) {
    testWidgets('Matrix search jumps directly into history until $retire', (
      tester,
    ) async {
      final client = await _client();
      client.history.appendAll([
        for (var i = 1; i <= 4096; i++)
          _event(i, text: i == 87 ? 'Find this' : 'Message'),
      ]);
      await _show(tester, client);
      expect(client.reads, ['e4096']);
      Finder key(String value) => find.byKey(ValueKey(value));
      await tester.tap(key('matrix-room-search'));
      await tester.pumpAndSettle();
      await tester.enterText(key('matrix-history-query'), 'Find this');
      await tester.pump(const Duration(milliseconds: 180));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey(('matrix-history-hit', 'e87'))),
      );
      await tester.pumpAndSettle();
      final jump = key('matrix-history-jump');
      await tester.ensureVisible(jump);
      await tester.tap(jump);
      client.history.appendAll([_event(4097)]);
      client.changed();
      await tester.pumpAndSettle();
      final target = find.byKey(
        const ValueKey(('matrix-history-target', 'e87')),
      );
      expect(target.hitTestable(), findsOneWidget);
      expect(find.text('Find this 87'), findsOneWidget);
      expect(find.text('Message 4097'), findsNothing);
      final top = tester.getTopLeft(target);
      client.history.prependPage([for (var i = 0; i > -50; i--) _event(i)]);
      client.history.appendAll([_event(4098)]);
      client.changed();
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(target), top);
      expect(client.reads, ['e4096']);
      expect(client.history.copies, 0);
      if (retire == 'redaction') {
        client.history.appendAll([
          {
            'event_id': 'delete',
            'type': 'm.room.redaction',
            'sender': '@bob:test',
            'origin_server_ts': 4099,
            'redacts': 'e87',
            'content': <String, dynamic>{},
          },
        ]);
      } else if (retire == 'gap') {
        client.history = _History()..appendAll([_event(87), _event(4098)]);
      }
      client.changed();
      await tester.pumpAndSettle();
      if (retire != 'latest') {
        expect(target, findsNothing);
        expect(find.text('Find this 87'), findsNothing);
      }
      expect(client.reads, ['e4096']);
      await tester.tap(key('matrix-history-latest'));
      await tester.pumpAndSettle();
      expect(key('matrix-history-latest'), findsNothing);
      expect(find.text('Message 4098'), findsOneWidget);
      expect(client.reads, ['e4096', 'e4098']);
      expect(client.history.copies, 0);
    });
  }

  testWidgets(
    'Matrix room rows preserve a scrolled anchor without history copies',
    (tester) async {
      final client = await _client();
      client.history.appendAll([for (var i = 1; i <= 4096; i++) _event(i)]);
      await _show(tester, client);
      expect(client.reads, ['e4096']);
      _scroll(tester).jumpTo(500);
      await tester.pumpAndSettle();
      final sameEvent = _readingRow(tester);
      final position = tester.getTopLeft(sameEvent);
      for (var i = 0; i < 3; i++) {
        client.changed();
        await tester.pump();
      }
      client.history.prependPage([for (var i = 0; i > -50; i--) _event(i)]);
      client.changed();
      await tester.pumpAndSettle();
      expect(_scroll(tester).pixels, 500);
      expect(tester.getTopLeft(sameEvent), position);
      client.history.appendAll([_event(4097)]);
      client.changed();
      await tester.pumpAndSettle();
      expect(client.reads, ['e4096']);
      expect(tester.getTopLeft(sameEvent), position);
      _scroll(tester).jumpTo(0);
      await tester.pumpAndSettle();
      expect(client.reads, ['e4096', 'e4097']);
      expect(client.history.copies, 0);
    },
  );

  for (final count in [1, 200]) {
    testWidgets(
      'Matrix keeps the reading position for live batches of $count',
      (tester) async {
        final client = await _client();
        client.history.appendAll([for (var i = 1; i <= 4096; i++) _event(i)]);
        await _show(tester, client);
        _scroll(tester).jumpTo(500);
        await tester.pumpAndSettle();
        final row = _readingRow(tester);
        final top = tester.getTopLeft(row);
        final latest = find.byKey(const ValueKey('matrix-live-latest'));
        expect(latest, findsNothing);
        for (var n = 0; n < 2; n++) {
          if (n == 1) {
            client.history.prependPage([
              for (var i = 0; i > -50; i--) _event(i),
            ]);
          }
          client.history.appendAll([
            for (var i = 1; i <= count; i++)
              _event(4096 + n * count + i, text: 'New\nMessage'),
          ]);
          client.changed();
          await tester.pumpAndSettle();
          expect(tester.getTopLeft(row), top);
          expect(latest.hitTestable(), findsOneWidget);
          expect(client.reads, ['e4096']);
        }
        if (count == 1) {
          _scroll(tester).jumpTo(0);
        } else {
          await tester.tap(latest);
        }
        await tester.pumpAndSettle();
        expect(latest, findsNothing);
        expect(_scroll(tester).extentBefore, 0);
        expect(find.text('New\nMessage ${4096 + 2 * count}'), findsOneWidget);
        expect(client.reads, ['e4096', 'e${4096 + 2 * count}']);
        expect(client.history.copies, 0);
      },
    );
  }

  testWidgets(
    'Matrix room rows reset the scroll position for gaps and new clients',
    (tester) async {
      _History page(String text) =>
          _History()
            ..appendAll([for (var i = 0; i < 100; i++) _event(i, text: text)]);
      final client = await _client()
        ..history = page('First');
      await _show(tester, client);
      _scroll(tester).jumpTo(500);
      await tester.pumpAndSettle();
      client.history.appendAll([_event(100, text: 'First')]);
      client.changed();
      await tester.pumpAndSettle();
      final latest = find.byKey(const ValueKey('matrix-live-latest'));
      final oldLatest = tester.widget<IconButton>(latest).onPressed!;
      client.history = page('After gap');
      client.changed();
      await tester.pumpAndSettle();
      expect(latest, findsNothing);
      expect(_scroll(tester).pixels, 0);
      expect(find.text('After gap 99'), findsOneWidget);
      _scroll(tester).jumpTo(500);
      await tester.pumpAndSettle();
      client.history.appendAll([_event(100, text: 'After gap')]);
      client.changed();
      await tester.pumpAndSettle();
      oldLatest();
      await tester.pumpAndSettle();
      expect(_scroll(tester).pixels, 500);
      expect(latest, findsOneWidget);
      final other = await _client()
        ..history = page('Other');
      await _show(tester, other);
      expect(_scroll(tester).pixels, 0);
      expect(find.text('Other 99'), findsOneWidget);
      client.changed();
      await tester.pumpAndSettle();
      expect(other.reads, ['e99']);
    },
  );

  testWidgets(
    'Matrix room rows join membership pages and isolate expansion across gaps',
    (tester) async {
      final client = await _client();
      client.showMembershipEvents = true;
      client.history.appendAll([
        _event(3, member: 'A'),
        _event(4, member: 'B'),
        _event(5, member: 'C'),
      ]);
      await _show(tester, client);
      await tester.tap(find.text('A joined, B joined and 1 more'));
      await tester.pumpAndSettle();
      expect(find.text('A joined\nB joined\nC joined'), findsOneWidget);
      client.history.prependPage([_event(2, member: 'Z'), _event(1)]);
      client.changed();
      await tester.pumpAndSettle();
      expect(
        find.text('Z joined\nA joined\nB joined\nC joined'),
        findsOneWidget,
      );
      client.history = _History()
        ..appendAll([
          _event(3, member: 'D'),
          _event(4, member: 'E'),
          _event(5, member: 'F'),
        ]);
      client.changed();
      await tester.pumpAndSettle();
      expect(find.text('D joined, E joined and 1 more'), findsOneWidget);
    },
  );

  testWidgets(
    'Matrix room rows keep the expanded newest group when both ends grow',
    (tester) async {
      final client = await _client();
      client.showMembershipEvents = true;
      client.history.prependPage([
        _event(3, member: 'C'),
        _event(2, member: 'B'),
        _event(1, member: 'A'),
      ]);
      await _show(tester, client);
      await tester.tap(find.text('A joined, B joined and 1 more'));
      await tester.pumpAndSettle();
      client.history
        ..prependPage([_event(0, member: 'Z')])
        ..appendAll([_event(4, member: 'D')]);
      client.changed();
      await tester.pumpAndSettle();
      expect(
        find.text('Z joined\nA joined\nB joined\nC joined\nD joined'),
        findsOneWidget,
      );
      expect(client.reads, ['e3', 'e4']);
    },
  );

  testWidgets(
    'Matrix room rows preserve date and read boundaries when hiding joins',
    (tester) async {
      final client = await _client();
      client.history.appendAll([
        _event(1),
        _event(2, member: 'A'),
        _event(3, member: 'B'),
        _event(4),
        _event(5, member: 'C'),
      ]);
      await _show(tester, client);
      CourierRoomBubble atFour() => tester
          .widgetList<CourierRoomBubble>(find.byType(CourierRoomBubble))
          .singleWhere((b) => b.time.millisecondsSinceEpoch == 4);
      expect(client.reads, isEmpty);
      expect(atFour().previousTime, client.history['e1']!.timestamp);
      client.showMembershipEvents = true;
      await tester.pumpAndSettle();
      expect(find.text('A joined, B joined'), findsOneWidget);
      expect(atFour().previousTime, client.history['e3']!.timestamp);
      expect(client.reads, ['e5']);
      client.showMembershipEvents = false;
      client.history.appendAll([
        {'event_id': 'remove', 'type': 'm.room.redaction', 'redacts': 'e3'},
        _event(6),
      ]);
      client.changed();
      await tester.pumpAndSettle();
      expect(find.text('A joined, B joined'), findsNothing);
      expect(atFour().previousTime, client.history['e3']!.timestamp);
      expect(client.reads, ['e5', 'e6']);
    },
  );
}
