import 'package:conest/src/matrix_timeline.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> message(
  String id,
  String body, {
  String sender = '@a:x',
  int ts = 1,
  Map<String, dynamic> extra = const {},
}) => {
  'event_id': id,
  'type': 'm.room.message',
  'sender': sender,
  'origin_server_ts': ts,
  'content': {'msgtype': 'm.text', 'body': body, ...extra},
};

Map<String, dynamic> edit(
  String id,
  String target,
  String body, {
  String sender = '@a:x',
  int ts = 5,
}) => {
  'event_id': id,
  'type': 'm.room.message',
  'sender': sender,
  'origin_server_ts': ts,
  'content': {
    'msgtype': 'm.text',
    'body': '* $body',
    'm.new_content': <String, dynamic>{'msgtype': 'm.text', 'body': body},
    'm.relates_to': {'rel_type': 'm.replace', 'event_id': target},
  },
};

Map<String, dynamic> reaction(
  String id,
  String target,
  String key, {
  String sender = '@b:x',
}) => {
  'event_id': id,
  'type': 'm.reaction',
  'sender': sender,
  'origin_server_ts': 9,
  'content': {
    'm.relates_to': {
      'rel_type': 'm.annotation',
      'event_id': target,
      'key': key,
    },
  },
};

Map<String, dynamic> redaction(String id, String target) => {
  'event_id': id,
  'type': 'm.room.redaction',
  'sender': '@a:x',
  'origin_server_ts': 10,
  'redacts': target,
  'content': <String, dynamic>{},
};

void main() {
  group('Matrix timeline rows', () {
    Map<String, dynamic> joined(String id) => {
      'event_id': id,
      'type': 'm.room.member',
      'sender': '@a:x',
      'state_key': '@a:x',
      'origin_server_ts': 1,
      'content': {'membership': 'join', 'displayname': id},
    };

    List<String> ids(MatrixTimelineRows rows) => [
      for (var index = 0; index < rows.length; index++) rows[index].eventId,
    ];

    test(
      'direct indexing survives both ends growing and live message edits',
      () {
        final timeline = MatrixTimeline()..appendAll([message('m', 'hello')]);
        final rows = timeline.displayRows(showMembership: false);
        expect(ids(rows), ['m']);
        final frozen = timeline.items;
        timeline
          ..prependPage([
            message('older', 'earlier'),
            message('first', 'first'),
          ])
          ..appendAll([
            edit('edit', 'm', 'changed'),
            message('later', 'later'),
          ]);
        // A lazy builder reading its prior index before the next build still
        // addresses the same item, even after history was inserted before it.
        expect(ids(rows), ['m']);
        expect(rows[0], same(frozen.single));
        expect(rows[0].body, 'changed');
        expect(
          timeline.displayRows(showMembership: false, reuse: rows),
          same(rows),
        );
        expect(ids(rows), ['first', 'older', 'm', 'later']);
        expect(() => rows[-1], throwsRangeError);
        expect(() => rows[rows.length], throwsRangeError);
        expect(frozen, hasLength(1));
      },
    );

    test(
      'merge runs across page boundaries and skip duplicates on both sides',
      () {
        final timeline = MatrixTimeline()..appendAll([joined('middle')]);
        final shown = timeline.displayRows(showMembership: true);
        final hidden = timeline.displayRows(showMembership: false);
        expect(ids(hidden), isEmpty);
        timeline
          ..prependPage([joined('middle'), joined('before')])
          ..appendAll([joined('after'), message('tail', 'tail')]);
        expect(
          timeline.displayRows(showMembership: true, reuse: shown),
          same(shown),
        );
        expect(ids(shown), ['after', 'tail']);
        final group = shown.membershipAt(0);
        expect(group.items.map((m) => m.eventId), [
          'before',
          'middle',
          'after',
        ]);
        timeline
          ..prependPage(
            [joined('first'), message('head', 'head')].where((_) => true),
          )
          ..appendAll([joined('last')]);
        expect(
          timeline.displayRows(showMembership: true, reuse: shown),
          same(shown),
        );
        expect(
          timeline.displayRows(showMembership: false, reuse: hidden),
          same(hidden),
        );
        expect(ids(shown), ['head', 'after', 'tail', 'last']);
        expect(ids(hidden), ['head', 'tail']);
        expect(shown.membershipAt(1).anchor, same(group.anchor));
        expect(shown.membershipAt(1).items.map((m) => m.eventId), [
          'first',
          'before',
          'middle',
          'after',
        ]);
        expect(group.items.map((m) => m.eventId), [
          'before',
          'middle',
          'after',
        ]);
        expect(shown.membershipAt(3).items.single.eventId, 'last');
        expect(
          ids(timeline.displayRows(showMembership: false, reuse: shown)),
          ids(hidden),
        );
      },
    );

    test(
      'a redacted or edited join becomes a bubble, including parked changes',
      () {
        final timeline = MatrixTimeline()
          ..appendAll([joined('a'), joined('b'), joined('c')]);
        final shown = timeline.displayRows(showMembership: true);
        final hidden = timeline.displayRows(showMembership: false);
        expect(ids(shown), ['c']);
        expect(ids(hidden), isEmpty);
        timeline.appendAll([redaction('delete', 'b')]);
        final split = timeline.displayRows(showMembership: true, reuse: shown);
        expect(ids(split), ['a', 'b', 'c']);
        expect(
          ids(timeline.displayRows(showMembership: false, reuse: hidden)),
          ['b'],
        );
        timeline.prependPage([
          edit('change', 'a', 'updated'),
          redaction('parked', 'old'),
          joined('old'),
        ]);
        final refreshed = timeline.displayRows(
          showMembership: false,
          reuse: hidden,
        );
        expect(ids(refreshed), ['old', 'a', 'b']);
        expect(refreshed[0].kind, MatrixItemKind.redacted);
        expect(refreshed[1].body, 'updated');
        final replacement = MatrixTimeline()
          ..appendAll([message('a', 'other')]);
        final next = replacement.displayRows(
          showMembership: false,
          reuse: refreshed,
        );
        expect(ids(next), ['a']);
        expect(next[0].body, 'other');
      },
    );
  });

  group('attachment metadata', () {
    final attachment = message(
      'original',
      'caption',
      extra: {
        'msgtype': 'm.file',
        'url': 'mxc://x/original',
        'filename': 'notes.pdf',
        'info': {'mimetype': 'application/pdf', 'size': 42},
      },
    );

    void expectRedacted(MatrixTimelineItem item) {
      expect(item.kind, MatrixItemKind.redacted);
      expect(item.media, isNull);
      expect(item.fileName, isNull);
      expect(item.mimeType, isNull);
      expect(item.sizeBytes, isNull);
    }

    test('redaction clears the existing item in place', () {
      final timeline = MatrixTimeline()..appendAll([attachment]);
      final item = timeline.items.single;
      expect(item.fileName, 'notes.pdf');
      expect(item.mimeType, 'application/pdf');
      expect(item.sizeBytes, 42);
      timeline.appendAll([redaction('delete', 'original')]);
      expectRedacted(item);
    });

    test('history redaction wins over a pending edit', () {
      final timeline = MatrixTimeline()
        ..prependPage([
          redaction('delete', 'original'),
          edit('change', 'original', 'replacement'),
          attachment,
        ]);
      expectRedacted(timeline.items.single);
    });

    test('a text edit drops the previous attachment details', () {
      final timeline = MatrixTimeline()
        ..appendAll([attachment, edit('change', 'original', 'text')]);
      final item = timeline.items.single;
      expect(item.kind, MatrixItemKind.text);
      expect(item.body, 'text');
      expect(item.media, isNull);
      expect(item.fileName, isNull);
      expect(item.mimeType, isNull);
      expect(item.sizeBytes, isNull);
    });

    test('sync keeps the file and next message after a non-string MIME', () {
      final file = message(
        'file',
        'notes',
        extra: {
          'msgtype': 'm.file',
          'url': 'mxc://x/notes',
          'info': {'mimetype': 7, 'size': 42},
        },
      );
      final timeline = MatrixTimeline()
        ..appendAll([file, message('b', 'next')]);
      final item = timeline.items.first;
      expect(item.media, {'url': 'mxc://x/notes'});
      expect(item.mimeType, isNull);
      expect(item.sizeBytes, 42);
      expect(timeline.items.last.body, 'next');
    });

    test('history keeps the page and MIME after a text size', () {
      final file = message(
        'file',
        'notes',
        extra: {
          'msgtype': 'm.file',
          'url': 'mxc://x/notes',
          'info': {'mimetype': 'text/plain', 'size': '42'},
        },
      );
      final timeline = MatrixTimeline()
        ..appendAll([message('c', 'current')])
        ..prependPage([file, message('a', 'older')]);
      expect(timeline.items.map((item) => item.eventId), ['a', 'file', 'c']);
      expect(timeline['file']!.mimeType, 'text/plain');
      expect(timeline['file']!.sizeBytes, isNull);
    });

    test('invalid edit metadata cannot leave stale attachment details', () {
      final change = edit('change', 'original', 'new');
      change['content']['m.new_content'] = {
        'msgtype': 'm.image',
        'body': 'new.png',
        'url': 'mxc://x/new',
        'info': {'mimetype': false, 'size': -1},
      };
      final timeline = MatrixTimeline()..appendAll([attachment, change]);
      final item = timeline.items.single;
      expect(item.edited, isTrue);
      expect(item.fileName, 'new.png');
      expect(item.media, {'url': 'mxc://x/new'});
      expect(item.mimeType, isNull);
      expect(item.sizeBytes, isNull);
    });

    test('replacement media without info keeps only its own details', () {
      final change = edit('change', 'original', 'new');
      change['content']['m.new_content'] = {
        'msgtype': 'm.image',
        'body': 'new.png',
        'url': 'mxc://x/new',
      };
      final timeline = MatrixTimeline()..appendAll([attachment, change]);
      final item = timeline.items.single;
      expect(item.media, {'url': 'mxc://x/new'});
      expect(item.fileName, 'new.png');
      expect(item.mimeType, isNull);
      expect(item.sizeBytes, isNull);
    });
  });

  test('edits replace content, keep the reply and ignore other senders', () {
    final timeline = MatrixTimeline()
      ..appendAll([
        message(
          '\$1',
          '> <@b:x> original\n\nhello',
          extra: {
            'm.relates_to': {
              'm.in_reply_to': {'event_id': '\$0'},
            },
          },
        ),
        edit('\$2', '\$1', 'hello there'),
        edit('\$3', '\$1', 'hijacked', sender: '@evil:x', ts: 6),
      ]);
    final item = timeline.items.single;
    expect(item.body, 'hello there');
    expect(item.edited, isTrue);
    expect(item.replyToEventId, '\$0');
  });

  group('reply metadata', () {
    const quote = '> <@b:x> quoted\n\nmy text';

    for (final (label, relation) in <(String, Object)>[
      ('non-map relation', 'bad'),
      ('non-map reply', {'m.in_reply_to': true}),
      ('missing id', {'m.in_reply_to': <String, dynamic>{}}),
      (
        'numeric id',
        {
          'm.in_reply_to': {'event_id': 1},
        },
      ),
      (
        'empty id',
        {
          'm.in_reply_to': {'event_id': ''},
        },
      ),
      ('blank id', {'m.in_reply_to': {'event_id': '   '}}),
    ]) {
      test('$label keeps quoted text and allows later events', () {
        final timeline = MatrixTimeline()
          ..appendAll([
            message('a', quote, extra: {'m.relates_to': relation}),
            message('b', 'next'),
          ]);
        expect(timeline['a']!.body, quote);
        expect(timeline['a']!.replyToEventId, isNull);
        expect(timeline['b']!.body, 'next');
      });
    }

    test('a parked edit with bad metadata keeps the original target', () {
      final change = edit('e', 'm', quote);
      change['content']['m.new_content']['m.relates_to'] = false;
      final timeline = MatrixTimeline()
        ..prependPage([
          change,
          message(
            'm',
            'before',
            extra: {
              'm.relates_to': {
                'm.in_reply_to': {'event_id': 'original'},
              },
            },
          ),
        ]);
      expect(timeline.items.single.replyToEventId, 'original');
      expect(timeline.items.single.body, quote);
    });
  });

  test('history loaded newest first keeps the newest edit', () {
    final timeline = MatrixTimeline()
      ..prependPage([
        edit('\$3', '\$1', 'second edit', ts: 7),
        edit('\$2', '\$1', 'first edit', ts: 5),
        message('\$1', 'original'),
      ]);
    expect(timeline.items.single.body, 'second edit');
  });

  test('batched history preserves live items and relationship order', () {
    final sync = [
      for (var i = 0; i < 2048; i++) message('live$i', 'current'),
      edit('pending', 'old', 'from sync', ts: 12),
    ];
    final batch = MatrixTimeline()..appendAll(sync);
    final streamed = MatrixTimeline()..appendAll(sync);
    final prior = batch.items;
    final page = [
      message('live0', 'overlap'),
      edit('update', 'live0', 'updated in place'),
      for (var i = 84; i >= 0; i--) message('page$i', 'older'),
      reaction('keep', 'page2', 'yes'),
      redaction('drop', 'gone'),
      reaction('gone', 'old', 'no'),
      edit('older', 'old', 'stale edit', ts: 8),
      message('old', 'original'),
      message('old', 'duplicate'),
      edit('tie1', 'first', 'earlier in delivery'),
      edit('tie2', 'first', 'later in delivery'),
      message('first', 'initial'),
      redaction('delete', 'page3'),
      reaction('pending-reaction', 'previous', 'earlier'),
    ];
    batch.prependPage(page);
    streamed.prependPage(page.where((_) => true));
    for (final timeline in [batch, streamed]) {
      timeline
        ..prependPage([message('previous', 'another page')])
        ..appendAll([message('next', 'next sync')]);
    }

    expect(batch.items.map((row) => row.eventId), [
      'previous',
      'first',
      'old',
      for (var i = 0; i < 85; i++) 'page$i',
      for (var i = 0; i < 2048; i++) 'live$i',
      'next',
    ]);
    expect(prior, hasLength(2048));
    expect(batch['live0'], same(prior.first));
    expect(prior.first.body, 'updated in place');
    expect(batch['first']!.body, 'later in delivery');
    expect(batch['old']!.body, 'from sync');
    expect(batch['old']!.reactions, isEmpty);
    expect(batch['page3']!.kind, MatrixItemKind.redacted);
    expect(batch.reactionEventId('page2', 'yes', '@b:x'), 'keep');
    expect(
      batch.reactionEventId('previous', 'earlier', '@b:x'),
      'pending-reaction',
    );
    expect(batch.reactionEventId('old', 'no', '@b:x'), isNull);
    expect(
      batch.visibleBodies(showMembership: true),
      orderedEquals(streamed.visibleBodies(showMembership: true)),
    );
    for (final id in ['live0', 'first', 'old', 'page2', 'page3', 'previous']) {
      expect(batch[id]!.contentRevision, streamed[id]!.contentRevision);
      expect(batch[id]!.reactions, streamed[id]!.reactions);
    }
  });

  test('partial and lazy pages keep the ID index and visible list in sync', () {
    final timeline = MatrixTimeline()..appendAll([message('now', 'new')]);
    final broken = <Object>[
      message('older', 'old'),
      message('oldest', 'first'),
      42,
    ].cast<Map<String, dynamic>>();
    expect(() => timeline.prependPage(broken), throwsA(isA<TypeError>()));
    expect(timeline.items.first, same(timeline['oldest']));
    Iterable<Map<String, dynamic>> history() sync* {
      yield message('before', 'before');
      expect(timeline.items.first, same(timeline['before']));
      yield message('older', 'duplicate');
    }

    timeline.prependPage(history());
    expect(timeline.items.map((row) => row.eventId), [
      'before',
      'oldest',
      'older',
      'now',
    ]);
  });

  const limit = 8640000000000000;

  test('sync skips invalid dates without consuming the event id', () {
    final timeline = MatrixTimeline()
      ..appendAll([
        message('bad', 'invalid', ts: limit + 1),
        message('next', 'valid', ts: limit),
        message('bad', 'recovered'),
      ]);
    expect(timeline.items.map((item) => item.body), ['valid', 'recovered']);
    expect(timeline['next']!.timestamp.millisecondsSinceEpoch, limit);
  });

  test('history continues past dates below the DateTime range', () {
    final timeline = MatrixTimeline()
      ..prependPage([
        message('bad', 'invalid', ts: -limit - 1),
        message('first', 'valid', ts: -limit),
      ]);
    expect(timeline.items.single.timestamp.millisecondsSinceEpoch, -limit);
  });

  test('missing message and edit dates do not consume later valid IDs', () {
    final missingMessage = message('m', 'bad')..remove('origin_server_ts');
    final missingEdit = edit('e', 'm', 'bad')..remove('origin_server_ts');
    final timeline = MatrixTimeline()
      ..appendAll([missingMessage, missingEdit, message('m', 'good')])
      ..prependPage([edit('e', 'm', 'updated')]);
    expect(timeline['m']!.body, 'updated');
  });

  test('invalid edit clocks cannot block valid edits or redactions', () {
    final timeline = MatrixTimeline()
      ..appendAll([
        edit('invalid', 'target', 'bad', ts: limit + 1),
        message('target', 'original'),
        edit('valid', 'target', 'updated'),
      ]);
    expect(timeline.items.single.body, 'updated');
    timeline.appendAll([
      redaction('remove', 'target')..['origin_server_ts'] = limit + 1,
    ]);
    expect(timeline.items.single.kind, MatrixItemKind.redacted);
  });

  test('reactions attach and a redacted reaction is removed', () {
    final timeline = MatrixTimeline()
      ..appendAll([
        message('\$1', 'hi'),
        reaction('\$r1', '\$1', '👍'),
        reaction('\$r2', '\$1', '👍', sender: '@c:x'),
      ]);
    expect(timeline['\$1']!.reactions['👍'], {'@b:x', '@c:x'});
    timeline.appendAll([redaction('\$x', '\$r1')]);
    expect(timeline['\$1']!.reactions['👍'], {'@c:x'});
  });

  test('a redacted message loses its content and reactions', () {
    final timeline = MatrixTimeline()
      ..appendAll([
        message('\$1', 'secret'),
        reaction('\$r', '\$1', '❤'),
        redaction('\$x', '\$1'),
      ]);
    final item = timeline['\$1']!;
    expect(item.kind, MatrixItemKind.redacted);
    expect(item.body, isEmpty);
    expect(item.reactions, isEmpty);
  });

  test('media and undecryptable events become items', () {
    final timeline = MatrixTimeline()
      ..appendAll([
        {
          'event_id': '\$img',
          'type': 'm.room.message',
          'sender': '@a:x',
          'origin_server_ts': 1,
          'content': {
            'msgtype': 'm.image',
            'body': 'cat.png',
            'file': {'url': 'mxc://x/abc', 'v': 'v2'},
            'info': {'mimetype': 'image/png', 'size': 123},
          },
        },
        {
          'event_id': '\$enc',
          'type': 'm.room.encrypted',
          'sender': '@a:x',
          'origin_server_ts': 2,
          'content': {'algorithm': 'm.megolm.v1.aes-sha2'},
        },
        {
          'event_id': '\$state',
          'type': 'm.room.member',
          'sender': '@a:x',
          'origin_server_ts': 3,
          'content': {'membership': 'join'},
        },
      ]);
    expect(timeline.items.map((item) => item.kind), [
      MatrixItemKind.image,
      MatrixItemKind.undecryptable,
    ]);
    final image = timeline['\$img']!;
    expect(image.media, {
      'file': {'url': 'mxc://x/abc', 'v': 'v2'},
    });
    expect(image.mimeType, 'image/png');
    expect(image.sizeBytes, 123);
    expect(image.fileName, 'cat.png');
  });

  test('duplicates are ignored and order is kept', () {
    final timeline = MatrixTimeline()
      ..appendAll([message('\$2', 'b', ts: 2)])
      ..prependPage([message('\$1', 'a')])
      ..appendAll([message('\$2', 'b', ts: 2), message('\$3', 'c', ts: 3)]);
    expect(timeline.items.map((item) => item.body), ['a', 'b', 'c']);
  });

  test('a message that starts with a quote keeps it; replies drop theirs', () {
    final timeline = MatrixTimeline()
      ..appendAll([
        message('\$q', '> Turkish authorities ordered access blocked'),
        edit(
          '\$e',
          '\$q',
          '> Turkish authorities ordered access blocked\n\nsee',
        ),
        message(
          '\$r',
          '> <@b:x> original text\n\nmy answer',
          ts: 6,
          extra: {
            'm.relates_to': {
              'm.in_reply_to': {'event_id': '\$q'},
            },
          },
        ),
      ]);
    expect(timeline['\$q']!.body, startsWith('> Turkish'));
    expect(timeline['\$q']!.body, endsWith('see'));
    expect(timeline['\$q']!.edited, isTrue);
    expect(timeline['\$r']!.body, 'my answer');
    expect(timeline.items, hasLength(2));
  });

  test('membership changes read like other Matrix apps', () {
    Map<String, dynamic> member(
      String id,
      String target,
      Map<String, dynamic> content, {
      Map<String, dynamic>? before,
      String? sender,
    }) => {
      'event_id': id,
      'type': 'm.room.member',
      'sender': sender ?? target,
      'state_key': target,
      'origin_server_ts': 1,
      'content': content,
      if (before != null) 'unsigned': {'prev_content': before},
    };
    final timeline = MatrixTimeline()
      ..appendAll([
        member('\$1', '@n:x', {'membership': 'join', 'displayname': 'Nate'}),
        member(
          '\$2',
          '@n:x',
          {'membership': 'join', 'displayname': 'Nathan'},
          before: {'membership': 'join', 'displayname': 'Nate'},
        ),
        member(
          '\$3',
          '@n:x',
          {
            'membership': 'join',
            'displayname': 'Nathan',
            'avatar_url': 'mxc://x/2',
          },
          before: {'membership': 'join', 'displayname': 'Nathan'},
        ),
        member(
          '\$4',
          '@n:x',
          {'membership': 'leave'},
          before: {'membership': 'join', 'displayname': 'Nathan'},
        ),
        member(
          '\$5',
          '@z:x',
          {'membership': 'leave'},
          before: {'membership': 'join', 'displayname': 'Az'},
          sender: '@mod:x',
        ),
        // Nothing visible changed: no line.
        member(
          '\$6',
          '@q:x',
          {'membership': 'join', 'displayname': 'Q'},
          before: {'membership': 'join', 'displayname': 'Q'},
        ),
      ]);
    expect(timeline.items.map((item) => item.kind).toSet(), {
      MatrixItemKind.membership,
    });
    expect(timeline.items.map((item) => item.body), [
      'Nate joined',
      'Nate changed their name to Nathan',
      'Nathan changed their profile picture',
      'Nathan left',
      'Az was removed',
    ]);
  });

  group('reaction redactions across history pages', () {
    final original = message('m', 'hello');
    final annotation = reaction('r', 'm', 'yes');
    final removal = redaction('d', 'r');

    void expectRemoved(MatrixTimeline timeline) {
      expect(timeline.items.single.body, 'hello');
      expect(timeline['m']!.reactions, isEmpty);
      expect(timeline.reactionEventId('m', 'yes', '@b:x'), isNull);
    }

    test('newest-first history does not restore a removed reaction', () {
      final timeline = MatrixTimeline()
        ..prependPage([removal, annotation, original])
        ..appendAll([annotation]);
      expectRemoved(timeline);
    });

    test('removal while the reaction awaits its message wins', () {
      final timeline = MatrixTimeline()
        ..appendAll([annotation, removal])
        ..prependPage([original]);
      expectRemoved(timeline);
    });

    test('content redacts works when the message is already visible', () {
      final timeline = MatrixTimeline()
        ..appendAll([
          original,
          {
            'type': 'm.room.redaction',
            'event_id': 'd',
            'content': {'redacts': 'r'},
          },
        ])
        ..prependPage([annotation]);
      expectRemoved(timeline);
    });

    test('removing an older reaction preserves a new one by its sender', () {
      final timeline = MatrixTimeline()
        ..prependPage([reaction('new', 'm', 'yes'), removal])
        ..prependPage([annotation, original]);
      expect(timeline['m']!.reactions['yes'], {'@b:x'});
      expect(timeline.reactionEventId('m', 'yes', '@b:x'), 'new');
    });

    test('reactions never attach to an already redacted message', () {
      final timeline = MatrixTimeline()
        ..appendAll([original, redaction('remove-message', 'm'), annotation]);
      expect(timeline['m']!.kind, MatrixItemKind.redacted);
      expect(timeline['m']!.reactions, isEmpty);
      expect(timeline.reactionEventId('m', 'yes', '@b:x'), isNull);
    });
  });
}
