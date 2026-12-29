import 'package:conest/src/matrix_timeline.dart';
import 'package:flutter_test/flutter_test.dart';

const _root = r'$topic';

Map<String, dynamic> _message(
  String id, {
  String? root,
  String? reply,
  bool? fallback,
  String type = 'm.thread',
}) => {
  'event_id': id,
  'type': 'm.room.message',
  'sender': '@author:x',
  'origin_server_ts': 123,
  'content': {
    'msgtype': 'm.text',
    'body': reply == null ? id : '> <@author:x> quote\n\n$id',
    if (root != null || reply != null)
      'm.relates_to': {
        if (root != null) ...{'rel_type': type, 'event_id': root},
        if (reply != null) 'm.in_reply_to': {'event_id': reply},
        'is_falling_back': ?fallback,
      },
  },
};

Map<String, dynamic> _remove(String id) => {
  'event_id': 'delete-$id',
  'type': 'm.room.redaction',
  'redacts': id,
};

Iterable<String> _ids(MatrixThread thread) => [
  for (var i = 0; i < thread.slots; i++)
    if (thread.at(i) case final item?) item.eventId,
];

void main() {
  test('history can supply the root after sync and preserves order', () {
    final room = MatrixTimeline()
      ..appendAll([_message(r'$new', root: _root), _message(r'$outside')]);
    final thread = room.thread(_root)!;
    final newest = thread.latest!;
    expect(MatrixThreadReply.select(room, newest), isNull);
    room.prependPage([
      _message(r'$new', root: _root),
      _message(r'$old', root: _root),
      _message(r'$first', root: _root),
      _message(_root),
    ]);
    expect(thread.count, 3);
    expect(_ids(thread), [r'$first', r'$old', r'$new']);
    expect(MatrixThreadReply.select(room, newest)!.root, same(room[_root]));
    final send = MatrixThreadReply.select(room, room[_root]!)!;
    expect(send.fallback, isTrue);
    expect(send.target, same(newest));
    room.appendAll([_message(r'$later', root: _root)]);
    expect(send.current(room), isTrue);
    expect(send.target, same(newest));
    expect(thread.latest!.eventId, r'$later');
  });

  test(
    'explicit replies and ordinary replies keep the quote, fallbacks hide it',
    () {
      final room = MatrixTimeline()
        ..appendAll([
          _message(_root),
          _message(r'$first', root: _root, reply: _root, fallback: true),
          _message(r'$second', root: _root, reply: r'$first'),
          _message(r'$third', root: _root, reply: _root, fallback: false),
          _message(r'$outside', reply: r'$first', fallback: true),
        ]);
      final first = room[r'$first']!;
      expect(first.body, r'$first');
      expect(first.replyToEventId, isNull);
      expect(first.threadRoot, _root);
      expect(room[r'$second']!.replyToEventId, r'$first');
      expect(room[r'$third']!.replyToEventId, _root);
      expect(room[r'$outside']!.replyToEventId, r'$first');
      expect(room[r'$outside']!.threadRoot, isNull);
      final quote = MatrixThreadReply.select(room, first)!;
      expect(quote.fallback, isFalse);
      expect(quote.target, same(first));
    },
  );

  test(
    'malformed, unrelated and nested relations never authorize new sends',
    () {
      final room = MatrixTimeline()
        ..appendAll([
          _message(_root),
          _message(r'$first', root: _root),
          _message(r'$nested', root: r'$first'),
          _message(r'$other', root: _root, type: 'm.reference'),
          _message(r'$self', root: r'$self'),
          _message(r'$broken', root: '!room:h'),
        ]);
      for (final id in [r'$nested', r'$other', r'$self', r'$broken']) {
        expect(MatrixThreadReply.select(room, room[id]!), isNull);
      }
      expect(_ids(room.thread(_root)!), [r'$first']);
      expect(room.thread(r'$self'), isNull);
      expect(room.thread('!room:h'), isNull);
    },
  );

  test(
    'redactions before arrival, inside a thread and at its ends remove links',
    () {
      final room = MatrixTimeline()
        ..appendAll([
          _message(_root),
          _message(r'$first', root: _root),
          _remove(r'$never'),
          _message(r'$never', root: _root),
          _message(r'$middle', root: _root),
          _message(r'$last', root: _root),
        ]);
      final thread = room.thread(_root)!;
      final middle = room[r'$middle']!;
      final reply = MatrixThreadReply.select(room, middle)!;
      expect(thread.count, 3);
      expect(room[r'$never']!.threadRoot, isNull);
      room.appendAll([_remove(r'$middle')]);
      expect(reply.current(room), isFalse);
      expect(middle.threadRoot, isNull);
      expect(thread.count, 2);
      expect(_ids(thread), [r'$first', r'$last']);
      room.appendAll([_remove(r'$last')]);
      expect(thread.latest!.eventId, r'$first');
      room.appendAll([_remove(r'$first')]);
      expect(room.thread(_root), isNull);
      expect(thread.latest, isNull);
    },
  );

  test(
    'edited child retains the original relation and retires a pending reply',
    () {
      final room = MatrixTimeline()
        ..appendAll([_message(_root), _message(r'$child', root: _root)]);
      final child = room[r'$child']!;
      final pending = MatrixThreadReply.select(room, child)!;
      room.appendAll([
        {
          ..._message(r'$edit'),
          'content': {
            'm.relates_to': {
              'rel_type': 'm.replace',
              'event_id': child.eventId,
            },
            'm.new_content': {
              'msgtype': 'm.text',
              'body': 'changed',
              'm.relates_to': {
                'rel_type': 'm.thread',
                'event_id': r'$different',
              },
            },
          },
        },
      ]);
      expect(child.body, 'changed');
      expect(child.threadRoot, _root);
      expect(room.thread(r'$different'), isNull);
      expect(pending.current(room), isFalse);
      room.appendAll([_remove(r'$edit')]);
      expect(child.body, child.eventId);
      expect(pending.current(room), isFalse);
    },
  );

  test(
    'removed roots and replaced rooms cannot claim an existing selection',
    () {
      MatrixTimeline load() =>
          MatrixTimeline()
            ..appendAll([_message(_root), _message(r'$child', root: _root)]);
      final room = load();
      final pending = MatrixThreadReply.select(room, room[_root]!)!;
      expect(pending.current(load()), isFalse);
      expect(MatrixThreadReply.select(load(), pending.root), isNull);
      room.appendAll([_remove(_root)]);
      expect(pending.current(room), isFalse);
      expect(MatrixThreadReply.select(room, room[r'$child']!), isNull);
    },
  );
}
