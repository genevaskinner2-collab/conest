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
  test('Matrix quote paging excludes unavailable and already indexed IDs', () {
    final timeline = MatrixTimeline()
      ..appendAll([
        message(r'$original', 'body'),
        edit(r'$edit', r'$original', 'corrected'),
        reaction(r'$reaction', r'$original', '👍'),
        redaction(r'$removed', r'$hidden'),
      ]);
    for (final id in [
      '',
      'bad',
      r'$',
      r'$trailing ',
      r'$' + 'x' * 255,
      r'$original',
      r'$edit',
      r'$reaction',
      r'$removed',
      r'$hidden',
    ]) {
      expect(timeline.mayLoadQuote(id), isFalse);
    }
    expect(timeline.mayLoadQuote(r'$older'), isTrue);
    timeline.prependPage([message(r'$older', 'earlier')]);
    expect(timeline.mayLoadQuote(r'$older'), isFalse);
  });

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

    test('previews follow the last visible event across both ends', () {
      final timeline = MatrixTimeline()..prependPage([joined('first')]);
      String? preview() => timeline.lastVisible(showMembership: false)?.eventId;
      expect(preview(), isNull);
      timeline
        ..prependPage([joined('older')])
        ..appendAll([joined('latest')]);
      expect(preview(), isNull);
      timeline.prependPage([
        joined('earlier'),
        message('previous', 'previous'),
        message('start', 'start'),
      ]);
      expect(preview(), 'previous');
      expect(timeline.lastVisible(showMembership: true)?.eventId, 'latest');
      timeline.appendAll([edit('update', 'older', 'changed')]);
      expect(preview(), 'older');
      timeline.appendAll([redaction('undo', 'update')]);
      expect(preview(), 'previous');
      timeline.appendAll([redaction('remove', 'first')]);
      expect(preview(), 'first');
      timeline.appendAll([message('live', 'live'), joined('next')]);
      expect(preview(), 'live');
      expect(timeline.lastVisible(showMembership: true)?.eventId, 'next');
      expect(timeline.visibleBodies(showMembership: false), [
        'start',
        'previous',
        '',
        'live',
      ]);
    });

    test('large overlapping history pages keep exact signed positions', () {
      final timeline = MatrixTimeline();
      final rows = timeline.displayRows(showMembership: false);
      for (var p = 0; p < 120; p++) {
        timeline
          ..prependPage([
            if (p > 0) message('-${p * 50}', 'overlap'),
            for (var i = 1; i <= 50; i++) message('-${p * 50 + i}', 'old'),
          ])
          ..appendAll([message('$p', 'live')]);
        expect(
          timeline.displayRows(showMembership: false, reuse: rows),
          same(rows),
        );
        expect(rows.length, (p + 1) * 51);
        expect(rows[0], same(timeline['-${(p + 1) * 50}']));
        expect(rows[rows.length - 1], same(timeline['$p']));
      }
      final snapshot = timeline.items;
      expect(snapshot, hasLength(6120));
      for (var position = -6000; position < 120; position++) {
        final item = timeline.atPosition(position);
        expect(item.eventId, '$position');
        expect(rows.rowForAnchor(item), position + 6000);
        expect(snapshot[position + 6000], same(item));
      }
      timeline.prependPage([message('-6001', 'older')]);
      expect(snapshot.first.eventId, '-6000');
      expect(() => snapshot.clear(), throwsUnsupportedError);
    });

    for (final membership in [true, false]) {
      test(
        'Matrix first unread resolves hidden receipts, membership=$membership',
        () {
          final timeline = MatrixTimeline()
            ..appendAll([
              message('a', 'original'),
              edit('edit', 'a', 'corrected'),
              reaction('reaction', 'a', '👍'),
              joined('join'),
              joined('join-2'),
              message('mine', 'my own', sender: '@me:x'),
              message('removed', 'old'),
              redaction('remove', 'removed'),
              message('first', 'after', ts: 100),
              message('second', 'later in sync', ts: 5),
            ]);
          final rows = timeline.displayRows(showMembership: membership);
          for (final receipt in [
            'a',
            'edit',
            'reaction',
            'join',
            'removed',
            'remove',
          ]) {
            expect(rows.firstUnreadAfter(receipt, '@me:x')?.eventId, 'first');
          }
          expect(rows.firstUnreadAfter('wrong', '@me:x'), isNull);
          expect(rows.firstUnreadAfter('first', '@me:x')?.eventId, 'second');
          expect(rows.firstUnreadAfter('second', '@me:x'), isNull);
          expect(timeline['reaction'], isNull);
          expect(timeline.positionOf('edit'), isNull);
          timeline.appendAll([redaction('later', 'first')]);
          expect(rows.firstUnreadAfter('edit', '@me:x')?.eventId, 'second');
        },
      );
    }

    for (final lazy in [true, false]) {
      test(
        'Matrix first unread keeps signed order across a page, lazy=$lazy',
        () {
          final timeline = MatrixTimeline()
            ..appendAll([message('new', 'latest')]);
          final page = [
            message('new', 'duplicate'),
            reaction('new reaction', 'middle', '👍'),
            message('middle', 'older'),
            edit('older edit', 'old', 'changed'),
            message('old', 'old'),
          ];
          timeline.prependPage(lazy ? page.map((event) => event) : page);
          timeline.prependPage([message('start', 'first')]);
          timeline.appendAll([message('extra', 'after')]);
          final rows = timeline.displayRows(showMembership: true);
          expect(
            rows.firstUnreadAfter('new reaction', '@me:x')?.eventId,
            'new',
          );
          expect(
            rows.firstUnreadAfter('older edit', '@me:x')?.eventId,
            'middle',
          );
          expect(rows.firstUnreadAfter('start', '@me:x')?.eventId, 'old');
          expect(rows.firstUnreadAfter('new', '@me:x')?.eventId, 'extra');
          expect(timeline['old']?.body, 'changed');
          expect(timeline['middle']?.reactions['👍'], {'@b:x'});
        },
      );
    }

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
        expect(shown.rowForAnchor(group.anchor), 0);
        expect(shown.rowForAnchor(timeline['after']!), isNull);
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
        expect(shown.rowForAnchor(group.anchor), 1);
        expect(hidden.rowForAnchor(group.anchor), isNull);
        final unrelated = MatrixTimeline()..appendAll([joined('middle')]);
        expect(shown.rowForAnchor(unrelated['middle']!), isNull);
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
      (
        'blank id',
        {
          'm.in_reply_to': {'event_id': '   '},
        },
      ),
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

  group('Matrix edit redactions', () {
    final original = message('m', 'original');
    final change = edit('e', 'm', 'removed');
    final deletion = redaction('d', 'e');

    for (final (label, live, page) in [
      ('live', [original, change, deletion], <Map<String, dynamic>>[]),
      ('newest first', <Map<String, dynamic>>[], [deletion, change, original]),
      ('edit before original', [change, deletion], [original]),
      ('edit in later page', [original, deletion], [change]),
    ]) {
      test('never revive a removed edit, $label', () {
        final timeline = MatrixTimeline()
          ..appendAll(live)
          ..prependPage(page)
          ..appendAll([change, deletion]);
        final item = timeline.items.single;
        expect(item.eventId, 'm');
        expect(item.body, 'original');
        expect(item.edited, isFalse);
        expect(timeline.visibleBodies(showMembership: false), ['original']);
        expect(timeline.lastVisible(showMembership: false), same(item));
      });
    }

    test('restore only eligible edits by server time then delivery order', () {
      final timeline = MatrixTimeline()
        ..appendAll([original, edit('latest', 'm', 'latest', ts: 9)])
        ..prependPage([
          edit('older', 'm', 'older'),
          edit('tie', 'm', 'tied'),
          edit('foreign', 'm', 'foreign', sender: '@other:x', ts: 8),
          edit('oldest', 'm', 'oldest', ts: 3),
        ]);
      final item = timeline['m']!;
      final before = item.contentRevision;
      timeline.appendAll([redaction('drop', 'oldest')]);
      expect(item.body, 'latest');
      expect(item.contentRevision, before);
      timeline.appendAll([
        {
          'type': 'm.room.redaction',
          'event_id': 'delete-latest',
          'content': {'redacts': 'latest'},
        },
      ]);
      expect(item.body, 'tied');
      expect(item.edited, isTrue);
      expect(item.contentRevision, before + 1);
      timeline.appendAll([redaction('delete-tie', 'tie')]);
      expect(item.body, 'older');
      expect(item.edited, isTrue);
      timeline.appendAll([redaction('delete-older', 'older')]);
      expect(item.body, 'original');
      expect(item.edited, isFalse);
      expect(item.contentRevision, before + 3);
      expect(timeline.items.single, same(item));
    });

    test(
      'restore reply and attachment details in place, keeping reactions',
      () {
        final attachment = message(
          'm',
          '> <@b:x> quoted\n\nnotes',
          extra: {
            'msgtype': 'm.file',
            'url': 'mxc://x/notes',
            'filename': 'notes.txt',
            'info': {'mimetype': 'text/plain', 'size': 42},
            'm.relates_to': {
              'm.in_reply_to': {'event_id': 'parent'},
            },
          },
        );
        final timeline = MatrixTimeline()..appendAll([attachment]);
        final rows = timeline.displayRows(showMembership: false);
        final item = rows[0];
        timeline.appendAll([change, reaction('r', 'm', 'yes')]);
        expect(item.kind, MatrixItemKind.text);
        expect(item.media, isNull);
        final revision = item.contentRevision;
        timeline.appendAll([deletion]);
        expect(rows[0], same(item));
        expect(item.contentRevision, revision + 1);
        expect(item.replyToEventId, 'parent');
        expect(item.kind, MatrixItemKind.file);
        expect(item.media, {'url': 'mxc://x/notes'});
        expect(item.body, 'notes');
        expect(item.fileName, 'notes.txt');
        expect(item.mimeType, 'text/plain');
        expect(item.sizeBytes, 42);
        expect(item.reactions['yes'], {'@b:x'});
        expect(timeline.reactionEventId('m', 'yes', '@b:x'), 'r');
      },
    );

    test('parked edits cannot take over identity or the reply target', () {
      final foreign = edit('foreign', 'm', 'forged', sender: '@other:x', ts: 8);
      final valid = edit('v', 'm', 'valid');
      final content = valid['content']['m.new_content'] as Map<String, dynamic>;
      content.addAll({
        'event_id': 'other',
        'sender': '@other:x',
        'origin_server_ts': 123,
        'm.relates_to': {
          'm.in_reply_to': {'event_id': 'other'},
        },
      });
      final timeline = MatrixTimeline()..appendAll([foreign, valid]);
      foreign['sender'] = '@a:x';
      valid['event_id'] = 'renamed';
      content['body'] = 'mutated';
      timeline.prependPage([
        edit('winner', 'm', 'latest', ts: 9),
        message(
          'm',
          'original',
          extra: {
            'm.relates_to': {
              'm.in_reply_to': {'event_id': 'parent'},
            },
          },
        ),
      ]);
      final item = timeline.items.single;
      expect(item.body, 'latest');
      timeline.appendAll([redaction('drop', 'winner')]);
      expect(item.body, 'valid');
      expect(item.eventId, 'm');
      expect(item.sender, '@a:x');
      expect(item.timestamp.millisecondsSinceEpoch, 1);
      expect(item.replyToEventId, 'parent');
      timeline.appendAll([redaction('drop-valid', 'v')]);
      expect(item.body, 'original');
      expect(item.edited, isFalse);
    });

    test('malformed or nested replacements cannot become the fallback', () {
      final missingBody = edit('a', 'm', 'bad', ts: 6);
      missingBody['content']['m.new_content'].remove('body');
      final wrongType = edit('b', 'm', 'bad', ts: 7);
      wrongType['content']['m.new_content']['msgtype'] = true;
      final timeline = MatrixTimeline()
        ..appendAll([
          missingBody,
          edit('nested', 'e', 'bad', ts: 8),
          original,
          change,
          wrongType,
          edit(' ', 'm', 'bad', ts: 9),
          edit('negative', 'm', 'bad', ts: -2),
        ]);
      expect(timeline.items.single.body, 'removed');
      timeline.appendAll([deletion]);
      expect(timeline.items.single.body, 'original');
      expect(timeline.items.single.edited, isFalse);
    });

    test('parked redactions and encrypted fallback media are snapshots', () {
      final early = redaction('d1', 'e');
      final file = {
        'url': 'mxc://x/old',
        'hashes': {'sha256': 'original'},
        'key': {
          'key_ops': ['decrypt'],
        },
      };
      final media = edit('media', 'm', 'attachment', ts: 4);
      media['content']['m.new_content'] = {
        'msgtype': 'm.file',
        'body': 'attachment',
        'file': file,
      };
      final timeline = MatrixTimeline()..appendAll([early, media]);
      early['type'] = 'changed';
      file['url'] = 'mxc://x/new';
      (file['hashes'] as Map)['sha256'] = 'changed';
      ((file['key'] as Map)['key_ops'] as List).clear();
      timeline.appendAll([
        change,
        original,
        edit('latest', 'm', 'latest', ts: 8),
      ]);
      timeline.appendAll([redaction('d2', 'latest')]);
      expect(timeline.items.single.media, {
        'file': {
          'url': 'mxc://x/old',
          'hashes': {'sha256': 'original'},
          'key': {
            'key_ops': ['decrypt'],
          },
        },
      });
    });

    Map<String, dynamic> removedCopy(
      Map<String, dynamic> event, {
      String targetAt = 'event',
    }) {
      final id = event['event_id'] as String;
      return {
        ...event,
        'content': <String, dynamic>{},
        'unsigned': {
          'redacted_because': {
            'type': 'm.room.redaction',
            'event_id': 'delete-$id',
            'origin_server_ts': 17,
            'sender': '@moderator:x',
            if (targetAt == 'event') 'redacts': id,
            'content': <String, dynamic>{
              if (targetAt == 'content') 'redacts': id,
            },
          },
        },
      };
    }

    for (final targetAt in ['event', 'content', 'implicit']) {
      test('overlapping page retires the visible edit, $targetAt', () {
        final timeline = MatrixTimeline()..appendAll([original, change]);
        final item = timeline['m']!;
        final revision = item.contentRevision;
        final display = timeline.displayRevision;
        final removed = removedCopy(change, targetAt: targetAt);
        timeline
          ..prependPage([removed])
          ..appendAll([removed, change]);
        expect(timeline.items.single, same(item));
        expect(item.body, 'original');
        expect(item.edited, isFalse);
        expect(item.contentRevision, revision + 1);
        expect(timeline.displayRevision, greaterThan(display));
      });
    }

    for (final parked in [false, true]) {
      test('overlapping page retires a hidden edit, parked=$parked', () {
        final winner = edit('winner', 'm', 'visible', ts: 8);
        final timeline = MatrixTimeline()
          ..appendAll([if (!parked) original, change, winner]);
        final revision = timeline['m']?.contentRevision;
        timeline.prependPage([removedCopy(change), if (parked) original]);
        final item = timeline['m']!;
        expect(item.body, 'visible');
        if (!parked) expect(item.contentRevision, revision);
        timeline.appendAll([redaction('delete-winner', 'winner')]);
        expect(item.body, 'original');
        expect(item.edited, isFalse);
      });
    }

    test('a removed original cannot be restored by unwinding edits', () {
      final timeline = MatrixTimeline()
        ..appendAll([original, change, reaction('r', 'm', 'yes')]);
      final item = timeline['m']!;
      timeline
        ..prependPage([removedCopy(original)])
        ..appendAll([deletion, original]);
      expect(timeline.items.single, same(item));
      expect(item.kind, MatrixItemKind.redacted);
      expect(item.reactions, isEmpty);
      expect(item.body, isEmpty);
      expect(item.edited, isFalse);
    });

    test('a first encrypted tombstone also retires parked edits', () {
      final removed = removedCopy(original)..['type'] = 'm.room.encrypted';
      final timeline = MatrixTimeline()
        ..appendAll([change])
        ..prependPage([removed])
        ..appendAll([original, edit('later', 'm', 'stale', ts: 9)]);
      expect(timeline.items.single.kind, MatrixItemKind.redacted);
      expect(timeline['m']!.body, isEmpty);
      expect(timeline['m']!.edited, isFalse);
    });

    test('overlap rejects malformed, mismatched and unrelated evidence', () {
      final timeline = MatrixTimeline()..appendAll([original, change]);
      final item = timeline['m']!;
      final revision = item.contentRevision;
      final other = removedCopy(change);
      other['unsigned']['redacted_because']['redacts'] = 'm';
      final conflict = removedCopy(change);
      conflict['unsigned']['redacted_because']['content']['redacts'] = 'm';
      final unrelated = removedCopy(change);
      unrelated['unsigned']['redacted_because']['type'] = 'm.reaction';
      final invalid = removedCopy(change);
      invalid['unsigned']['redacted_because']['event_id'] = ' ';
      timeline.prependPage([
        other,
        conflict,
        unrelated,
        invalid,
        removedCopy(change)..['unsigned'] = 1,
        removedCopy(change)..['sender'] = '@other:x',
        removedCopy(change)..['origin_server_ts'] = 6,
        removedCopy(change)..['content'] = change['content'],
        removedCopy(change)..remove('unsigned'),
      ]);
      expect(item.body, 'removed');
      expect(item.contentRevision, revision);
      timeline.appendAll([deletion]);
      expect(item.body, 'original');
    });

    test('successive winner removals unwind a long tied history in order', () {
      const count = 2048;
      final timeline = MatrixTimeline()
        ..prependPage([
          for (var i = 0; i < count; i++) edit('v$i', 'm', 'version $i'),
          original,
        ]);
      final item = timeline.items.single;
      for (var i = count - 1; i >= 0; i--) {
        expect(item.body, 'version $i');
        timeline.appendAll([redaction('drop$i', 'v$i')]);
      }
      expect(timeline.items.single, same(item));
      expect(item.body, 'original');
      expect(item.edited, isFalse);
    });

    test('restore the visible row grouping after a replacement is removed', () {
      final timeline = MatrixTimeline()
        ..appendAll([
          {
            'event_id': 'm',
            'type': 'm.room.member',
            'sender': '@a:x',
            'state_key': '@a:x',
            'origin_server_ts': 1,
            'content': {'membership': 'join'},
          },
          change,
        ]);
      final rows = timeline.displayRows(showMembership: false);
      expect(rows.length, 1);
      timeline.appendAll([deletion]);
      final refreshed = timeline.displayRows(
        showMembership: false,
        reuse: rows,
      );
      expect(refreshed.length, 0);
      expect(timeline.lastVisible(showMembership: false), isNull);
    });

    for (final parked in [true, false]) {
      test('deleting the original always wins, parked=$parked', () {
        final timeline = MatrixTimeline()
          ..appendAll([
            if (!parked) original,
            change,
            redaction('delete-message', 'm'),
            if (parked) original,
          ]);
        final item = timeline.items.single;
        final revision = item.contentRevision;
        timeline.appendAll([deletion, edit('later', 'm', 'more')]);
        expect(item.kind, MatrixItemKind.redacted);
        expect(item.body, isEmpty);
        expect(item.edited, isFalse);
        expect(item.contentRevision, revision);
      });
    }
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

    test('a non-annotation cannot become a reaction toggle target', () {
      final thread = reaction('thread', 'm', 'yes');
      thread['content']['m.relates_to']['rel_type'] = 'm.thread';
      final timeline = MatrixTimeline()..appendAll([original, thread]);
      expectRemoved(timeline);

      timeline.appendAll([annotation]);
      expect(timeline.reactionEventId('m', 'yes', '@b:x'), 'r');
      timeline.appendAll([removal]);
      expectRemoved(timeline);
    });

    test('history does not park reactions missing the annotation type', () {
      final missing = reaction('missing', 'm', 'yes');
      missing['content']['m.relates_to'].remove('rel_type');
      final invalid = reaction('invalid', 'm', 'yes');
      invalid['content']['m.relates_to']['rel_type'] = null;
      final timeline = MatrixTimeline()
        ..prependPage([missing, invalid, annotation])
        ..prependPage([original]);
      expect(timeline.reactionEventId('m', 'yes', '@b:x'), 'r');
      timeline.appendAll([removal]);
      expectRemoved(timeline);
    });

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

    for (final (label, removed, survivor) in [
      ('first', 'r', 'other'),
      ('last', 'other', 'r'),
    ]) {
      test('removing the $label equal reaction keeps the other', () {
        final duplicate = reaction('other', 'm', 'yes');
        final timeline = MatrixTimeline()
          ..appendAll([
            original,
            annotation,
            duplicate,
            duplicate,
            reaction('foreign', 'm', 'yes', sender: '@c:x'),
          ]);
        expect(timeline.reactionEventId('m', 'yes', '@b:x'), 'r');
        timeline.appendAll([redaction('drop', removed)]);
        expect(timeline['m']!.reactions['yes'], {'@b:x', '@c:x'});
        expect(timeline.reactionEventId('m', 'yes', '@b:x'), survivor);
        timeline.appendAll([redaction('last', survivor)]);
        expect(timeline['m']!.reactions['yes'], {'@c:x'});
        expect(timeline.reactionEventId('m', 'yes', '@b:x'), isNull);
        expect(timeline.reactionEventId('m', 'yes', '@c:x'), 'foreign');
      });
    }

    test('older equal reactions attach once and unwind independently', () {
      final timeline = MatrixTimeline()
        ..appendAll([reaction('latest', 'm', 'yes')])
        ..prependPage([reaction('middle', 'm', 'yes'), annotation])
        ..prependPage([original])
        ..appendAll([redaction('drop', 'middle'), removal]);
      expect(timeline['m']!.reactions['yes'], {'@b:x'});
      expect(timeline.reactionEventId('m', 'yes', '@b:x'), 'latest');
      timeline.appendAll([redaction('drop-last', 'latest')]);
      expectRemoved(timeline);
    });

    test('deleting a message clears only its reaction ids', () {
      final timeline = MatrixTimeline()
        ..appendAll([
          original,
          message('second', 'next'),
          annotation,
          reaction('duplicate', 'm', 'yes'),
          reaction('different-key', 'm', 'no'),
          reaction('elsewhere', 'second', 'yes'),
          redaction('delete-original', 'm'),
        ]);
      expect(timeline['m']!.reactions, isEmpty);
      expect(timeline.reactionEventId('m', 'yes', '@b:x'), isNull);
      expect(timeline.reactionEventId('m', 'no', '@b:x'), isNull);
      timeline.appendAll([removal, redaction('drop', 'duplicate')]);
      expect(timeline.reactionEventId('second', 'yes', '@b:x'), 'elsewhere');
      expect(timeline['second']!.reactions['yes'], {'@b:x'});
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
