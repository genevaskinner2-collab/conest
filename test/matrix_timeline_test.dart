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
    'm.new_content': {'msgtype': 'm.text', 'body': body},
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

  test('history loaded newest first keeps the newest edit', () {
    final timeline = MatrixTimeline()
      ..prependPage([
        edit('\$3', '\$1', 'second edit', ts: 7),
        edit('\$2', '\$1', 'first edit', ts: 5),
        message('\$1', 'original'),
      ]);
    expect(timeline.items.single.body, 'second edit');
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
}
