import 'package:conest/src/chat/matrix_message_actions.dart';
import 'package:conest/src/chat/message_action.dart';
import 'package:conest/src/matrix_service.dart';
import 'package:conest/src/matrix_timeline.dart';
import 'package:flutter_test/flutter_test.dart';

class _Api implements MatrixNativeApi {
  final calls = <String>[];

  @override
  Stream<Map<String, dynamic>> get events => const Stream.empty();

  @override
  Future<Map<String, dynamic>> request(
    String op, [
    Map<String, Object?> parameters = const {},
    Duration timeout = const Duration(minutes: 2),
  ]) async {
    calls.add(op);
    return switch (op) {
      'restore' => {'userId': '@me:x', 'deviceId': 'D'},
      'start_sync' => {'attachmentCaptionEdits': 1},
      'rooms' => {
        'rooms': [
          {'roomId': '!r:x', 'unread': 3, 'encrypted': true},
          {'roomId': '!inv:x', 'invited': true},
        ],
      },
      'messages' => {'events': <Object>[], 'end': null},
      _ => throw StateError('Unexpected operation: $op'),
    };
  }
}

void main() {
  late MatrixClientService client;
  late MatrixTimeline timeline;
  late _Api api;
  late List<String> callsAtReady;

  MatrixTimelineItem add(
    String id, {
    String sender = '@me:x',
    String type = 'm.room.message',
    String kind = 'm.text',
    String? url,
    String body = 'hello',
  }) {
    timeline.appendAll([
      {
        'event_id': id,
        'sender': sender,
        'origin_server_ts': 1,
        'type': type,
        'content': {'msgtype': kind, 'body': body, 'url': ?url},
      },
    ]);
    return timeline[id]!;
  }

  Set<MessageAction> actions(
    MatrixTimelineItem item, {
    bool forward = false,
    String room = '!r:x',
  }) => matrixMessageActions(client, room, item, canForwardToConest: forward);

  setUp(() async {
    api = _Api();
    client = MatrixClientService(
      api: api,
      store: () async => (path: '/unused', passphrase: ''),
      onSession: (_) async {},
    );
    addTearDown(client.dispose);
    await client.restore({});
    await Future<void>.delayed(Duration.zero);
    timeline = client.timeline('!r:x');
    add('first');
    callsAtReady = List.of(api.calls);
  });

  tearDown(() {
    expect(api.calls, callsAtReady);
  });

  test('own text and peer text have different actions', () {
    final own = actions(timeline['first']!);
    expect(own, {
      MessageAction.reply,
      MessageAction.react,
      MessageAction.copyText,
      MessageAction.edit,
      MessageAction.deleteForEveryone,
    });
    expect(own.clear, throwsUnsupportedError);
    expect(actions(add('peer', sender: '@other:x'), forward: true), {
      MessageAction.reply,
      MessageAction.react,
      MessageAction.copyText,
      MessageAction.forwardTextToConest,
    });
    expect(client.room('!r:x')!.unread, 3);
    expect(client.room('!r:x')!.encrypted, isTrue);
  });

  test('no text actions for empty bodies or undecryptable events', () {
    expect(actions(add('empty', body: '', sender: '@other:x'), forward: true), {
      MessageAction.reply,
      MessageAction.react,
    });
    expect(actions(add('locked', type: 'm.room.encrypted')), {
      MessageAction.deleteForEveryone,
    });
    final peer = add('hidden', type: 'm.room.encrypted', sender: '@other:x');
    expect(actions(peer, forward: true), isEmpty);
  });

  test('offer only the media control available in the room', () {
    for (final kind in ['m.file', 'm.audio', 'm.video']) {
      final item = add(kind, kind: kind, url: 'mxc://x/file');
      expect(actions(item), contains(MessageAction.downloadFile));
      expect(actions(item), isNot(contains(MessageAction.edit)));
      expect(actions(item), isNot(contains(MessageAction.previewImage)));
    }
    final image = add('pic', kind: 'm.image', url: 'mxc://x/pic');
    expect(actions(image), contains(MessageAction.previewImage));
    expect(actions(image), isNot(contains(MessageAction.downloadFile)));
    final missing = add('missing', kind: 'm.file');
    expect(actions(missing), isNot(contains(MessageAction.downloadFile)));
  });

  test('caption edit requires an owned original media message', () {
    for (final kind in ['m.image', 'm.file', 'm.audio', 'm.video']) {
      final item = add('\$$kind', kind: kind, url: 'mxc://x/file');
      expect(actions(item), contains(MessageAction.edit));
      expect(client.prepareCaptionEdit('!r:x', item)!.caption, isNull);
    }
    for (final other in [
      add(r'$peer', sender: '@other:x', kind: 'm.image', url: 'mxc://x/peer'),
      add(r'$sticker', type: 'm.sticker', url: 'mxc://x/sticker'),
      add(r'$no-url', kind: 'm.audio'),
      add(r'$link', kind: 'm.video', url: 'https://x/different'),
      add(r'$empty', kind: 'm.file', url: 'mxc://x/file', body: ' '),
      add('local', kind: 'm.file', url: 'mxc://x/file'),
    ]) {
      expect(actions(other), isNot(contains(MessageAction.edit)));
      expect(client.prepareCaptionEdit('!r:x', other), isNull);
    }
  });

  test(
    'caption edits preserve thread, metadata and source across sync and rollback',
    () {
      const file = {
        'msgtype': 'm.video',
        'filename': 'clip.mp4',
        'file': {
          'url': 'mxc://x/video',
          'key': {
            'k': 'fixture',
            'key_ops': ['encrypt', 'decrypt'],
          },
        },
        'info': {'mimetype': 'video/mp4', 'size': 2829},
      };
      const original = {
        'type': 'm.room.message',
        'sender': '@me:x',
        'origin_server_ts': 1,
        'event_id': r'$media',
        'content': {
          ...file,
          'body': 'First',
          'm.relates_to': {
            'rel_type': 'm.thread',
            'event_id': r'$root',
            'm.in_reply_to': {'event_id': r'$child'},
          },
        },
      };
      Map<String, dynamic> replace(
        String id,
        int ts,
        String url, {
        String k = 'fixture',
      }) => {
        ...original,
        'event_id': id,
        'origin_server_ts': ts,
        'content': {
          'm.relates_to': {'rel_type': 'm.replace', 'event_id': r'$media'},
          'm.new_content': {
            ...file,
            'body': 'Revised',
            'file': {
              'key': {
                'k': k,
                'key_ops': ['decrypt', 'encrypt'],
              },
              'url': url,
            },
          },
        },
      };
      timeline.appendAll([original]);
      final item = timeline[r'$media']!;
      final before = client.prepareCaptionEdit('!r:x', item)!;
      expect(before.caption, 'First');
      timeline.appendAll([replace(r'$caption', 2, 'mxc://x/video')]);
      expect(before.current, isFalse);
      expect(item.threadRoot, r'$root');
      expect(item.replyToEventId, r'$child');
      expect(item.sizeBytes, 2829);
      expect(item.mimeType, 'video/mp4');
      expect(item.media?['file']['url'], 'mxc://x/video');
      expect(client.prepareCaptionEdit('!r:x', item)!.caption, 'Revised');
      timeline.appendAll([replace(r'$different', 3, 'mxc://x/new-file')]);
      expect(actions(item), isNot(contains(MessageAction.edit)));
      timeline.appendAll([
        {
          'event_id': r'$discard',
          'type': 'm.room.redaction',
          'redacts': r'$different',
        },
      ]);
      expect(client.prepareCaptionEdit('!r:x', item)!.caption, 'Revised');
      expect(before.current, isFalse);
      timeline.appendAll([replace(r'$newkey', 4, 'mxc://x/video', k: 'other')]);
      expect(actions(item), isNot(contains(MessageAction.edit)));
    },
  );

  test('membership rows are informational only', () {
    timeline.appendAll([
      {
        'event_id': 'join',
        'type': 'm.room.member',
        'state_key': '@other:x',
        'sender': '@other:x',
        'origin_server_ts': 1,
        'content': {'membership': 'join'},
      },
    ]);
    expect(actions(timeline['join']!, forward: true), isEmpty);
  });

  test('redaction removes actions even for a retained item', () {
    final item = timeline['first']!;
    timeline.appendAll([
      {'event_id': 'delete', 'type': 'm.room.redaction', 'redacts': 'first'},
    ]);
    expect(actions(item, forward: true), isEmpty);
  });

  test('reject unknown rooms, invites and same IDs from other timelines', () {
    final item = timeline['first']!;
    expect(actions(item, room: '!missing:x'), isEmpty);
    timeline = client.timeline('!inv:x');
    final invite = add('first');
    expect(actions(invite, room: '!inv:x'), isEmpty);
    expect(actions(invite), isEmpty);
    expect(actions(item), contains(MessageAction.edit));
  });
}
