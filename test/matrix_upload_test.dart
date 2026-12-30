import 'dart:async';
import 'dart:io';

import 'package:conest/src/external_attachment.dart';
import 'package:conest/src/file_metadata_consent.dart';
import 'package:conest/src/matrix_service.dart';
import 'package:conest/src/matrix_timeline.dart';
import 'package:flutter_test/flutter_test.dart';

class _UploadApi implements MatrixNativeApi {
  final uploads = <Map<String, Object?>>[];
  final operations = <String>[];
  bool replies = false;
  bool captions = false;
  final entered = Completer<void>();
  Completer<void>? release;
  bool fail = false;

  @override
  Stream<Map<String, dynamic>> get events => const Stream.empty();

  @override
  Future<Map<String, dynamic>> request(
    String op, [
    Map<String, Object?> parameters = const {},
    Duration timeout = const Duration(minutes: 2),
  ]) async {
    switch (op) {
      case 'login_password':
        return {'userId': '@me:x', 'deviceId': 'd', 'accessToken': 't'};
      case 'start_sync':
        return {
          'messageCommands': 1,
          'threads': 1,
          if (replies) 'attachmentReplies': 1,
          if (captions) 'attachmentCaptions': 1,
        };
      case 'rooms':
        return {
          'rooms': [
            {'roomId': '!r:x', 'name': 'Room'},
          ],
        };
      case 'send_file':
      case 'send_file_reply':
      case 'send_file_caption':
      case 'send_file_caption_reply':
        operations.add(op);
        uploads.add(parameters);
        entered.complete();
        await release?.future;
        if (fail) throw StateError('upload failed');
        return {'eventId': r'$sent'};
      default:
        return {};
    }
  }
}

void main() {
  late Directory root;
  late File clean;
  late File original;
  late _UploadApi api;
  late MatrixClientService client;
  var partial = true;
  var noCopy = false;
  void Function()? cleaned;

  Future<void> start({bool replies = false, bool captions = false}) async {
    root = await Directory.systemTemp.createTemp('conest-matrix-upload-');
    addTearDown(() => root.delete(recursive: true));
    clean = File('${root.path}/clean.tmp');
    original = await File('${root.path}/private.jpg').writeAsString('original');
    api = _UploadApi()
      ..replies = replies
      ..captions = captions;
    cleaned = null;
    partial = true;
    noCopy = false;
    client = MatrixClientService(
      api: api,
      store: () async => (path: root.path, passphrase: 'fixture'),
      onSession: (_) async {},
      uploadPolicy: ExternalAttachmentPolicy(
        clean: (path, name, {acceptPartial = false}) async {
          if (!acceptPartial) {
            throw FileMetadataException(name, partial: partial);
          }
          if (noCopy) return null;
          await clean.writeAsString('redacted');
          cleaned?.call();
          return clean.path;
        },
        rename: (_) => 'alias.jpg',
      ),
    );
    addTearDown(client.dispose);
    await client.signInWithPassword(
      homeserver: 'https://x',
      user: 'a',
      password: 'p',
    );
  }

  Future<String?> send(
    Future<bool> Function(bool partial) confirm, {
    String? caption,
    MatrixTimelineItem? replyTo,
    MatrixThreadReply? thread,
  }) => client.sendFile(
    '!r:x',
    path: original.path,
    name: 'private.jpg',
    mimeType: 'image/jpeg',
    caption: caption,
    replyTo: replyTo,
    thread: thread,
    visible: () => true,
    confirm: confirm,
  );

  MatrixTimelineItem message(String id, {String? thread}) {
    final timeline = client.timeline('!r:x');
    timeline.appendAll([
      {
        'event_id': id,
        'sender': '@other:x',
        'type': 'm.room.message',
        'origin_server_ts': 1,
        'content': {
          'body': 'original',
          'msgtype': 'm.text',
          if (thread != null)
            'm.relates_to': {'rel_type': 'm.thread', 'event_id': thread},
        },
      },
    ]);
    return timeline[id]!;
  }

  for (final inThread in [false, true]) {
    test('Matrix caption uses the reviewed copy, thread=$inThread', () async {
      await start(captions: true, replies: inThread);
      MatrixThreadReply? thread;
      if (inThread) {
        final root = message(r'$root');
        final child = message(r'$child', thread: root.eventId);
        thread = MatrixThreadReply.select(client.timeline('!r:x'), child)!;
      }
      const caption = 'First line\n<plain text> 👋';
      expect(
        await send((_) async => false, caption: caption, thread: thread),
        isNull,
      );
      expect(api.uploads, isEmpty);
      expect(
        await send(
          (partial) async => partial,
          caption: caption,
          thread: thread,
        ),
        r'$sent',
      );
      expect(
        api.operations.single,
        inThread ? 'send_file_caption_reply' : 'send_file_caption',
      );
      expect(api.uploads.single, {
        'roomId': '!r:x',
        'path': clean.path,
        'name': 'alias.jpg',
        'mimeType': 'image/jpeg',
        'caption': caption,
        if (inThread) ...{
          'kind': 'thread',
          'root': r'$root',
          'target': r'$child',
          'fallback': false,
        },
      });
      expect(await clean.exists(), isFalse);
      expect(await original.readAsString(), 'original');
    });
  }

  test(
    'Matrix caption cannot silently fall back to a plain attachment',
    () async {
      await start(replies: true);
      final target = message(r'$parent');
      expect(client.supportsAttachmentCaptions, isFalse);
      for (final reply in [null, target]) {
        final result = await send(
          (_) async => fail('unsupported caption reached metadata consent'),
          caption: 'Do not drop',
          replyTo: reply,
        );
        expect(result, isNull);
      }
      expect(api.uploads, isEmpty);
    },
  );

  test(
    'Matrix attachment reply sends only the approved partial copy',
    () async {
      await start(replies: true);
      final target = message(r'$parent');
      final sent = await send((partial) async => partial, replyTo: target);
      expect(sent, r'$sent');
      expect(api.operations, ['send_file_reply']);
      expect(api.uploads.single, {
        'roomId': '!r:x',
        'kind': 'reply',
        'target': r'$parent',
        'path': clean.path,
        'name': 'alias.jpg',
        'mimeType': 'image/jpeg',
      });
      expect(await clean.exists(), isFalse);
      expect(await original.readAsString(), 'original');
    },
  );

  test('Matrix attachment reply capability cannot cross a login', () async {
    await start(replies: true);
    final old = message(r'$parent');
    expect(client.canReplyWithAttachment('!r:x', replyTo: old), isTrue);
    await client.signOut();
    api.replies = false;
    await client.signInWithPassword(
      homeserver: 'https://x',
      user: 'a',
      password: 'p',
    );
    final next = message(r'$parent');
    for (final target in [old, next]) {
      expect(client.canReplyWithAttachment('!r:x', replyTo: target), isFalse);
      expect(
        await send((_) async => fail('unavailable target'), replyTo: target),
        isNull,
      );
    }
    expect(api.operations, isEmpty);
    await send((_) async => true);
    expect(api.operations, ['send_file']);
  });

  for (final changed in ['edit', 'copy', 'thread root', 'thread child']) {
    test(
      'Matrix attachment retires a changed target during $changed',
      () async {
        await start(replies: true);
        final parent = message(r'$parent');
        final timeline = client.timeline('!r:x');
        final thread = changed.startsWith('thread')
            ? MatrixThreadReply.select(
                timeline,
                message(r'$child', thread: parent.eventId),
              )!
            : null;
        void update() => timeline.appendAll([
          {
            'event_id': r'$edit',
            'sender': '@other:x',
            'type': 'm.room.message',
            'origin_server_ts': 2,
            'content': {
              'm.new_content': {'msgtype': 'm.text', 'body': 'changed'},
              'm.relates_to': {
                'rel_type': 'm.replace',
                'event_id': changed == 'thread child'
                    ? r'$child'
                    : parent.eventId,
              },
            },
          },
        ]);
        var reviews = 0;
        final result = await send(
          (_) async {
            reviews++;
            if (changed == 'copy') {
              cleaned = update;
            } else {
              update();
            }
            return true;
          },
          replyTo: thread == null ? parent : null,
          thread: thread,
        );
        expect(reviews, 1);
        expect(result, isNull);
        expect(api.uploads, isEmpty);
        expect(await clean.exists(), isFalse);
        expect(await original.readAsString(), 'original');
      },
    );
  }

  for (final fail in [true, false]) {
    test(
      'Matrix upload keeps only the approved copy until completion, fail=$fail',
      () async {
        await start();
        api.fail = fail;
        final release = api.release = Completer<void>();
        final sent = send((partial) async => partial);
        await api.entered.future;
        expect(api.uploads.single, {
          'roomId': '!r:x',
          'path': clean.path,
          'name': 'alias.jpg',
          'mimeType': 'image/jpeg',
        });
        expect(await clean.readAsString(), 'redacted');
        release.complete();
        if (fail) {
          await expectLater(sent, throwsStateError);
        } else {
          expect(await sent, r'$sent');
        }
        expect(await clean.exists(), isFalse);
        expect(await original.readAsString(), 'original');
      },
    );
  }

  test('Matrix upload never uses the original after partial consent', () async {
    await start();
    noCopy = true;
    await expectLater(send((_) async => true), throwsStateError);
    expect(await send((_) async => false), isNull);
    expect(api.uploads, isEmpty);
    partial = false;
    await send((partial) async => !partial);
    expect(api.uploads.single['name'], 'alias.jpg');
    expect(api.uploads.single['path'], original.path);
    expect(await original.readAsString(), 'original');
  });

  test('Matrix upload consent does not transfer to a new login', () async {
    await start();
    final sent = await send((_) async {
      await client.signOut();
      await client.signInWithPassword(
        homeserver: 'https://x',
        user: 'a',
        password: 'p',
      );
      return true;
    });
    expect(sent, isNull);
    expect(api.uploads, isEmpty);
    expect(await clean.exists(), isFalse);
  });
}
