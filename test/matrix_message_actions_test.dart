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
      'start_sync' => {},
      'rooms' => {
        'rooms': [
          {'roomId': '!r:x', 'unread': 3, 'encrypted': true},
          {'roomId': '!inv:x', 'invited': true},
        ],
      },
      _ => throw StateError('Unexpected operation: $op'),
    };
  }
}

void main() {
  late MatrixClientService client;
  late MatrixTimeline timeline;
  late _Api api;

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
    timeline = client.timeline('!r:x');
    add('first');
    await client.restore({});
  });

  tearDown(() {
    expect(api.calls, ['restore', 'start_sync', 'rooms']);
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

  test('a stale menu leaves a reset timeline unloaded', () {
    final old = timeline['first']!;
    expect(client.loadedTimeline('!r:x'), same(timeline));
    client.resetTimelines();
    expect(client.loadedTimeline('!r:x'), isNull);
    expect(actions(old, forward: true), isEmpty);
    expect(client.loadedTimeline('!r:x'), isNull);
    expect(client.room('!r:x')!.unread, 3);

    timeline = client.timeline('!r:x');
    final replacement = add('first');
    expect(actions(old), isEmpty);
    expect(actions(replacement), contains(MessageAction.edit));
  });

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
