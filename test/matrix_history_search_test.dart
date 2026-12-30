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
  MatrixHistoryFilter filter = MatrixHistoryFilter.all,
  Set<String>? pinned,
  int limit = 80,
}) async => (await MatrixHistorySearch.scan(
  timeline,
  query,
  previous: previous,
  filter: filter,
  pinnedEventIds: pinned,
  limit: limit,
  current: () => true,
  yieldFrame: () async {},
))!;

Iterable<String> _ids(MatrixHistorySearch scan) =>
    scan.hits.map((hit) => hit.item.eventId);

void main() {
  test('quote navigation requires the exact loaded unredacted row', () {
    final original = _message('id', 'body');
    final first = MatrixTimeline()..prependPage([original]);
    final other = MatrixTimeline()..appendAll([original]);
    final item = first['id']!;
    final match = MatrixHistoryMatch.loaded(first, item)!;
    expect(match.position, -1);
    expect(MatrixHistoryMatch.loaded(other, item), isNull);
    first.appendAll([_redact('id')]);
    expect(match.current(first), isFalse);
    expect(MatrixHistoryMatch.loaded(first, item), isNull);
  });

  test(
    'pin search resolves stable mixed pages and ignores other events',
    () async {
      final room = MatrixTimeline()
        ..appendAll([
          _message('one', 'Reminder'),
          _message('two', 'not pinned'),
          _message('three', 'Hi', file: 'Reminder.txt'),
        ]);
      final pins = {'before', 'three', 'later', 'one', 'missing', 'removed'};
      Future<MatrixHistorySearch> scan({
        MatrixHistorySearch? previous,
        int limit = 80,
        String query = '',
      }) => _scan(
        room,
        query,
        filter: MatrixHistoryFilter.pinned,
        pinned: pins,
        previous: previous,
        limit: limit,
      );
      final first = await scan(limit: 1);
      expect(_ids(first), ['three']);
      expect(first.more, isTrue);
      room.prependPage([
        _message('two', 'overlap'),
        _message('skip', 'skip'),
        _message('before', 'Reminder'),
        _message('removed', 'Reminder'),
      ]);
      room.appendAll([_message('later', 'Hi'), _redact('removed')]);
      final all = await scan(previous: first);
      expect(_ids(all), ['later', 'three', 'one', 'before']);
      expect(all.hits.map((hit) => hit.position), [3, 2, 0, -2]);
      for (final hit in all.hits) {
        expect(room.atPosition(hit.position), same(hit.item));
      }
      expect(_ids(await scan(query: 'reminder')), ['three', 'one', 'before']);
      room.prependPage([_message('beginning', 'h')].map((e) => e));
      expect(room.positionOf('beginning'), -4);
      expect(room.positionOf('before'), -2);
      final refreshed = await _scan(
        room,
        '',
        filter: MatrixHistoryFilter.pinned,
        pinned: {'two'},
        previous: all,
      );
      expect(_ids(refreshed), ['two']);
    },
  );

  test(
    'missing pins never widen an empty filter to the whole timeline',
    () async {
      final room = MatrixTimeline()..appendAll([_message('one', 'private')]);
      expect(
        await MatrixHistorySearch.scan(
          room,
          'private',
          filter: MatrixHistoryFilter.pinned,
          current: () => true,
          yieldFrame: () async {},
        ),
        isNull,
      );
      expect(
        _ids(
          await _scan(
            room,
            '',
            filter: MatrixHistoryFilter.pinned,
            pinned: const {},
          ),
        ),
        isEmpty,
      );
    },
  );

  test(
    'media filters browse eligible attachments, then narrow by filename',
    () async {
      Map<String, dynamic> media(String type) => {
        ..._message(type, 'Holiday'),
        'content': {
          'msgtype': 'm.$type',
          'body': 'Holiday',
          'filename': 'Evening.$type',
          if (type == 'audio')
            'file': {'url': 'mxc://x/opaque'}
          else
            'url': 'mxc://x/public',
        },
      };
      final room = MatrixTimeline()
        ..appendAll([
          for (final type in ['audio', 'image', 'video', 'file', 'text'])
            media(type),
          {
            ..._message('plain', 'Evening.file'),
            'content': {'msgtype': 'm.file', 'body': 'Evening.file'},
          },
        ]);
      MatrixHistorySearch? previous;
      for (final (filter, id) in [
        (MatrixHistoryFilter.files, 'file'),
        (MatrixHistoryFilter.photos, 'image'),
        (MatrixHistoryFilter.videos, 'video'),
        (MatrixHistoryFilter.audio, 'audio'),
      ]) {
        final result = await _scan(
          room,
          '',
          filter: filter,
          previous: previous,
        );
        expect(_ids(result), [id]);
        expect(result.length, 1);
        expect(result[0], same(result.hits.single));
        expect(_ids(await _scan(room, ' EVENING ', filter: filter)), [id]);
        expect(_ids(await _scan(room, 'holiday', filter: filter)), [id]);
        expect(_ids(await _scan(room, 'unrelated', filter: filter)), isEmpty);
        previous = result;
      }
    },
  );

  test(
    'filtered media history extends incrementally until a redaction',
    () async {
      Map<String, dynamic> attachment(int index) =>
          _message('$index', 'body', file: '$index.txt');
      final room = MatrixTimeline()..appendAll([attachment(2), attachment(3)]);
      const filter = MatrixHistoryFilter.files;
      final initial = await _scan(room, '', filter: filter, limit: 1);
      expect(initial.more, isTrue);
      expect(initial.length, 1);
      final hit = initial[0];
      room.prependPage([attachment(1)]);
      room.appendAll([attachment(4)]);
      final next = await _scan(room, '', filter: filter, previous: initial);
      expect(next[1], same(hit));
      expect(_ids(next), ['4', '3', '2', '1']);
      expect(next.contentCurrent, isTrue);
      room.appendAll([_redact('3')]);
      expect(hit.current(room), isFalse);
      expect(next.contentCurrent, isFalse);
      final clean = await _scan(room, '', filter: filter, previous: next);
      expect(_ids(clean), ['4', '2', '1']);
    },
  );

  test(
    'signed search targets resolve exactly with collapsed membership',
    () async {
      Map<String, dynamic> joined(String id) => {
        'event_id': id,
        'sender': '@author:x',
        'state_key': '@author:x',
        'origin_server_ts': 10,
        'type': 'm.room.member',
        'content': {'membership': 'join', 'displayname': id},
      };
      final room = MatrixTimeline()..appendAll([_message('m', 'found')]);
      room.prependPage([_message('b', 'found'), _message('a', 'older')]);
      final hit = (await _scan(room, 'found')).hits.last;
      expect(hit.position, -1);
      var rows = room.displayRows(showMembership: true);
      expect(rows.rowForPosition(-3), isNull);
      expect(rows.rowForPosition(1), isNull);
      expect(rows.rowForPosition(hit.position), 1);
      room.prependPage([
        joined('near'),
        joined('far'),
        _message('z', 'oldest'),
      ]);
      room.appendAll([
        joined('newer'),
        joined('last'),
        _message('end', 'latest'),
      ]);
      rows = room.displayRows(showMembership: true, reuse: rows);
      expect(rows.rowForPosition(-4), isNull);
      expect(rows.rowForPosition(-3), 1);
      expect(rows.rowForPosition(hit.position), 3);
      expect(rows[rows.rowForPosition(hit.position)!], same(hit.item));
      expect(rows.rowForPosition(1), isNull);
      expect(rows.rowForPosition(2), 5);
      expect(rows.rowForPosition(3), 6);
      rows = room.displayRows(showMembership: false, reuse: rows);
      expect(rows.rowForPosition(-3), isNull);
      expect(rows.rowForPosition(hit.position), 2);
      expect(rows.rowForPosition(2), isNull);
      expect(rows.rowForPosition(3), 4);
      room.prependPage([_message('previous', 'earlier')]);
      rows = room.displayRows(showMembership: false, reuse: rows);
      expect(rows.rowForPosition(hit.position), 3);
      expect(rows[rows.rowForPosition(hit.position)!], same(hit.item));
    },
  );

  test(
    'expanding a full result window resumes after the retained lookahead',
    () async {
      final room = MatrixTimeline()
        ..appendAll([
          for (var i = 0; i < 300; i++) _message('$i', 'match', file: 'match'),
        ]);
      final before = await _scan(room, 'match', limit: 80);
      room.prependPage([_message('older', 'match')]);
      room.appendAll([_message('new', 'match')]);
      final after = await _scan(room, 'match', limit: 160, previous: before);
      expect(after.hits.elementAt(1), same(before.hits.first));
      expect(_ids(after), ['new', for (var i = 299; i >= 141; i--) '$i']);
      expect(after.more, isTrue);
      final all = await _scan(room, 'match', limit: 302, previous: after);
      expect(_ids(all), ['new', for (var i = 299; i >= 0; i--) '$i', 'older']);
      expect(all.more, isFalse);
    },
  );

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
