import 'package:conest/src/matrix_history_search.dart';
import 'package:conest/src/matrix_timeline.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _message(String id, String body, {String? file}) => {
  'event_id': id,
  'type': 'm.room.message',
  'sender': '@author:x',
  'origin_server_ts': 123,
  'content': {
    'msgtype': file == null ? 'm.text' : 'm.file',
    'body': body,
    if (file != null) ...{'filename': file, 'url': 'mxc://x/file'},
  },
};

Map<String, dynamic> _redact(String id) => {
  'event_id': 'delete-$id',
  'type': 'm.room.redaction',
  'sender': '@author:x',
  'origin_server_ts': 456,
  'redacts': id,
  'content': <String, dynamic>{},
};

Future<MatrixHistorySearch> _scan(
  MatrixTimeline timeline,
  String query, {
  MatrixHistorySearch? previous,
  int limit = 80,
}) async => (await MatrixHistorySearch.scan(
  timeline,
  query,
  previous: previous,
  limit: limit,
  current: () => true,
  yieldFrame: () async {},
))!;

Iterable<String> _ids(MatrixHistorySearch scan) =>
    scan.hits.map((hit) => hit.item.eventId);

void main() {
  test(
    'matches terms within one field, once per item across native batches',
    () async {
      final room = MatrixTimeline()
        ..appendAll([
          for (var i = 0; i < 120; i++)
            _message('$i', 'Δelta Привет', file: 'ПРИВЕТ Δelta.pdf'),
        ]);
      final page = await _scan(room, '  ПРИВЕТ  ΔELTA ');
      expect(page.more, isTrue);
      expect(_ids(page), [for (var i = 119; i >= 40; i--) '$i']);
      expect(_ids(await _scan(room, 'author Δelta')), isEmpty);
      expect((await _scan(room, '@author:x')).hits, hasLength(80));
      expect((await _scan(room, '.pdf')).hits, hasLength(80));
    },
  );

  test(
    'incremental history preserves context and newest-first limits',
    () async {
      final room = MatrixTimeline()..appendAll([_message('m', 'hello')]);
      final first = await _scan(room, 'hello', limit: 3);
      final hit = first.hits.single;
      room.prependPage([_message('b', 'hello'), _message('a', 'hello')]);
      room.appendAll([_message('n', 'hello'), _message('z', 'bye')]);
      expect(first.upToDate, isFalse);
      final next = await _scan(room, 'hello', previous: first, limit: 3);
      expect(_ids(next), ['n', 'm', 'b']);
      expect(next.more, isTrue);
      expect(hit.context(room).map((item) => item.eventId), [
        'a',
        'b',
        'm',
        'n',
        'z',
      ]);
      expect(await _scan(room, 'hello', previous: next, limit: 3), same(next));
      final more = await _scan(room, 'hello', previous: next, limit: 10);
      expect(_ids(more), ['n', 'm', 'b', 'a']);
      expect(more.more, isFalse);
    },
  );

  test(
    'edits, reversals, redactions and timeline changes retire old results',
    () async {
      final room = MatrixTimeline()..appendAll([_message('m', 'original')]);
      final first = await _scan(room, 'original');
      final hit = first.hits.single;
      final replacement = MatrixTimeline()..appendAll([_message('m', 'other')]);
      expect(hit.current(replacement), isFalse);
      expect(hit.context(replacement), isEmpty);
      room.appendAll([
        {
          ..._message('edit', '* revised'),
          'content': {
            'msgtype': 'm.text',
            'body': '* revised',
            'm.new_content': {'msgtype': 'm.text', 'body': 'revised'},
            'm.relates_to': {'rel_type': 'm.replace', 'event_id': 'm'},
          },
        },
      ]);
      expect(hit.current(room), isFalse);
      final changed = await _scan(room, 'original', previous: first);
      expect(changed.hits, isEmpty);
      room.appendAll([_redact('edit')]);
      final reverted = await _scan(room, 'original', previous: changed);
      expect(_ids(reverted), ['m']);
      expect(hit.current(room), isFalse);
      room.appendAll([_redact('m')]);
      expect(reverted.hits.single.current(room), isFalse);
      expect((await _scan(room, 'author')).hits, isEmpty);
    },
  );

  test(
    'hidden membership and undecryptable events never expose search text',
    () async {
      final room = MatrixTimeline()
        ..appendAll([
          {
            'event_id': 'member',
            'sender': '@author:x',
            'state_key': '@author:x',
            'origin_server_ts': 10,
            'type': 'm.room.member',
            'content': {'membership': 'join', 'displayname': 'private'},
          },
          {
            'event_id': 'sealed',
            'sender': '@author:x',
            'origin_server_ts': 11,
            'type': 'm.room.encrypted',
            'content': {'body': 'private'},
          },
        ]);
      expect(room.items, hasLength(2));
      expect((await _scan(room, 'author')).hits, isEmpty);
      expect((await _scan(room, 'private')).hits, isEmpty);
    },
  );

  test('newer matches displace earlier hits even in full windows', () async {
    final room = MatrixTimeline()
      ..appendAll([for (var i = 0; i < 80; i++) _message('$i', 'x')]);
    final prior = await _scan(room, 'x', limit: 4);
    room.appendAll([_message('new', 'x')]);
    final current = await _scan(room, 'x', limit: 4, previous: prior);
    expect(_ids(current), ['new', '79', '78', '77']);
    expect(current.more, isTrue);
  });

  test(
    'cancelled searches and empty queries keep no partial results',
    () async {
      final room = MatrixTimeline()..appendAll([_message('m', 'private')]);
      for (final query in ['', '   ', 'private']) {
        expect(
          await MatrixHistorySearch.scan(
            room,
            query,
            current: () => query != 'private',
            yieldFrame: () async {},
          ),
          isNull,
        );
      }
    },
  );
}
