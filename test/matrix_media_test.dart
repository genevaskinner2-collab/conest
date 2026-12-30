import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:conest/src/conest_theme.dart';
import 'package:conest/src/external_attachment.dart';
import 'package:conest/src/external_photo.dart';
import 'package:conest/src/file_metadata_consent.dart';
import 'package:conest/src/matrix_media.dart';
import 'package:conest/src/matrix_service.dart';
import 'package:conest/src/ui/courier_chat.dart';
import 'package:conest/src/ui/matrix_room_screen.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'support/fake_matrix_native.dart';

// Minimal header sample for the shared MP4 inspector, not a decoder fixture.
List<int> _movie() {
  List<int> box(String name, List<int> content) => [
    ...(ByteData(4)..setUint32(0, content.length + 8)).buffer.asUint8List(),
    ...name.codeUnits,
    ...content,
  ];
  final time = ByteData(100)
    ..setUint32(12, 1000)
    ..setUint32(16, 1500);
  final track = ByteData(84)
    ..setUint8(3, 1)
    ..setUint32(40, 65536)
    ..setUint32(56, 65536)
    ..setUint32(72, 1 << 30)
    ..setUint16(76, 720)
    ..setUint16(80, 480);
  return [
    ...box('ftyp', [...'mp42'.codeUnits, 0, 0, 0, 0]),
    ...box('moov', [
      ...box('mvhd', time.buffer.asUint8List()),
      ...box('trak', [
        ...box('tkhd', track.buffer.asUint8List()),
        ...box(
          'mdia',
          box('hdlr', [...List.filled(8, 0), ...'vide'.codeUnits]),
        ),
      ]),
    ]),
    ...box('mdat', [0, 0, 0, 1]),
  ];
}

class _MediaApi extends FakeMatrixNative {
  _MediaApi() : super(FakeMatrixHub()) {
    rooms = [
      {'roomId': '!a:x', 'name': 'A'},
      {'roomId': '!b:x', 'name': 'B'},
    ];
  }
  final entered = Completer<void>();
  final release = Completer<void>();
  final downloads = <String>[];
  final requests = <Map<String, Object?>>[];
  final sent = <String>[];
  bool fail = false;
  List<int>? payload;

  @override
  Future<Map<String, dynamic>> request(
    String op, [
    Map<String, Object?> parameters = const {},
    Duration timeout = const Duration(minutes: 2),
  ]) async {
    if (op == 'send_file') {
      sent.add(parameters['roomId'] as String);
      return {'eventId': 'sent'};
    }
    if (op == 'download') {
      final path = parameters['path'] as String;
      downloads.add(path);
      requests.add(parameters);
      if (!entered.isCompleted) entered.complete();
      await release.future;
      await File(path).writeAsBytes(payload ?? 'complete'.codeUnits);
      if (fail) throw StateError('download interrupted');
      return {'bytes': 8};
    }
    return super.request(op, parameters, timeout);
  }
}

void main() {
  const room = '!a:x';
  late Directory root;
  late _MediaApi api;
  late MatrixClientService client;
  late MatrixRoomMedia media;
  ExternalAttachmentPolicy? uploads;
  Future<void> start({bool Function()? canPlay}) async {
    root = await Directory.systemTemp.createTemp('conest-matrix-media-');
    api = _MediaApi();
    client = MatrixClientService(
      api: api,
      uploadPolicy: uploads,
      canPlayMedia: canPlay,
      store: () async => (path: root.path, passphrase: 'fake'),
      onSession: (_) async {},
    );
    await client.signInWithPassword(
      homeserver: 'https://x',
      user: 'alice',
      password: 'fake',
    );
    await client.refreshRooms();
    final timeline = client.timeline(room);
    timeline.appendAll([
      {
        'type': 'm.room.message',
        'event_id': 'm',
        'sender': '@bob:x',
        'origin_server_ts': 1,
        'content': {
          'msgtype': 'm.file',
          'body': '../file.txt',
          'url': 'mxc://x/file',
        },
      },
    ]);
    media = MatrixRoomMedia(client, room, timeline['m']!);
  }

  tearDown(() async {
    uploads = null;
    client.dispose();
    await root.delete(recursive: true);
  });

  MatrixRoomMedia picture({bool encrypted = false, int? size}) {
    final timeline = client.timeline(room);
    timeline.appendAll([
      {
        'type': 'm.room.message',
        'event_id': 'pic',
        'sender': '@bob:x',
        'origin_server_ts': 2,
        'content': {
          'msgtype': 'm.image',
          'body': 'map.jpg',
          if (encrypted)
            'file': {'url': 'mxc://x/photo'}
          else
            'url': 'mxc://x/photo',
          'info': {'size': ?size},
        },
      },
    ]);
    return MatrixRoomMedia(client, room, timeline['pic']!);
  }

  test(
    'an encrypted Matrix photo shares its one private download with zoom and explicit save',
    () async {
      await start();
      final selected = picture(encrypted: true);
      final preview = selected.photo(thumbnail: true);
      final full = selected.photo();
      await api.entered.future;
      expect(api.requests.single['photoPreview'], isTrue);
      expect(api.requests.single['width'], isNull);
      api.release.complete();
      final local = await preview;
      expect((await full).path, local.path);
      expect((await selected.cachedOnly())?.path, local.path);
      expect(await File(p.join(root.path, 'map.jpg')).exists(), isFalse);
      final saved = await selected.save(() async => root, visible: () => true);
      expect(await saved!.readAsString(), 'complete');
      expect(api.downloads, hasLength(1));
    },
  );

  test(
    'a plain Matrix preview waits for a tap before fetching the original',
    () async {
      await start();
      api.release.complete();
      final selected = picture();
      final preview = await selected.photo(thumbnail: true);
      expect(api.requests.single['width'], 640);
      expect(api.requests.single['height'], 640);
      expect(await selected.cachedOnly(), isNull);
      expect((await selected.photo()).path, isNot(preview.path));
      expect(api.requests.last['width'], isNull);
      expect(api.downloads, hasLength(2));
      await expectLater(media.photo(), throwsFormatException);
    },
  );

  test(
    'oversize encrypted photos avoid automatic retrieval without blocking a manual save',
    () async {
      await start();
      final selected = picture(encrypted: true, size: ExternalPhoto.bytes + 1);
      await expectLater(selected.photo(thumbnail: true), throwsFormatException);
      await expectLater(selected.photo(), throwsFormatException);
      expect(api.requests, isEmpty);
      api.release.complete();
      expect(
        await selected.save(() async => root, visible: () => true),
        isNotNull,
      );
      expect(api.requests.single['photoPreview'], isNull);
    },
  );

  test('empty or superseded cache entries never become photos', () async {
    await start();
    api.release.complete();
    final selected = picture();
    final local = await selected.photo();
    await local.writeAsBytes([]);
    await expectLater(selected.photo(), throwsFormatException);
    client.timeline(room).appendAll([
      {'type': 'm.room.redaction', 'event_id': 'r', 'redacts': 'pic'},
    ]);
    await expectLater(selected.photo(), throwsStateError);
    expect(api.downloads, hasLength(1));
  });

  MatrixRoomMedia video({int? size, String mime = 'video/mp4'}) {
    final timeline = client.timeline(room);
    final id = 'video-$size-$mime';
    timeline.appendAll([
      {
        'type': 'm.room.message',
        'event_id': id,
        'sender': '@bob:x',
        'origin_server_ts': 3,
        'content': {
          'msgtype': 'm.video',
          'body': '../clip.mp4',
          'file': {'url': 'mxc://x/video'},
          'info': {'size': ?size, 'mimetype': mime},
        },
      },
    ]);
    return MatrixRoomMedia(client, room, timeline[id]!);
  }

  test(
    'Matrix playback verifies MP4 contents in a private cache and retires on redaction',
    () async {
      await start();
      api.payload = _movie();
      api.release.complete();
      final selected = video(size: api.payload!.length);
      expect(api.requests, isEmpty);
      final local = await selected.video(() => true);
      expect(api.requests.single['videoPreviewBytes'], api.payload!.length);
      expect(
        await selected.cachedOnly().then((file) => file?.path),
        local.path,
      );
      expect(p.isWithin(root.path, local.path), isTrue);
      expect(local.path, isNot(contains('clip.mp4')));
      await local.writeAsBytes(List.filled(api.payload!.length, 0));
      await expectLater(selected.video(() => true), throwsFormatException);
      await local.writeAsBytes(api.payload!);
      client.timeline(room).appendAll([
        {
          'type': 'm.room.redaction',
          'event_id': 'r',
          'redacts': selected.item.eventId,
        },
      ]);
      await expectLater(selected.video(() => true), throwsStateError);
      expect(api.downloads, hasLength(1));
    },
  );

  test(
    'Matrix playback rejects unknown, oversize and misleading lengths without exporting files',
    () async {
      await start();
      for (final selected in [
        media,
        video(),
        video(size: 0),
        video(size: 10, mime: 'video/webm'),
        video(size: MatrixRoomMedia.videoLimit + 1),
      ]) {
        await expectLater(selected.video(() => true), throwsFormatException);
      }
      final sample = video(size: 7);
      await expectLater(sample.video(() => false), throwsFormatException);
      expect(api.downloads, isEmpty);
      api.release.complete();
      await expectLater(sample.video(() => true), throwsFormatException);
      expect(await sample.cachedOnly(), isNull);
      final saved = await sample.save(() async => root, visible: () => true);
      expect(await saved!.readAsString(), 'complete');
      expect(api.requests.last['videoPreviewBytes'], isNull);
      await expectLater(sample.video(() => true), throwsFormatException);
    },
  );

  test(
    'Matrix video cannot surface after leaving while a private download is pending',
    () async {
      await start();
      api.payload = _movie();
      final selected = video(size: api.payload!.length);
      var visible = true;
      final result = selected.video(() => visible);
      await api.entered.future;
      visible = false;
      api.release.complete();
      await expectLater(result, throwsFormatException);
      expect(api.downloads, hasLength(1));
    },
  );

  MatrixRoomMedia audio(int size, {String mime = 'audio/ogg; codecs=opus'}) {
    final timeline = client.timeline(room);
    final id = 'audio-$size-$mime';
    timeline.appendAll([
      {
        'type': 'm.room.message',
        'event_id': id,
        'sender': '@bob:x',
        'origin_server_ts': 4,
        'content': {
          'msgtype': 'm.audio',
          'body': '../track.ogg',
          'file': {'url': 'mxc://x/audio'},
          'info': {'size': size, 'mimetype': mime},
        },
      },
    ]);
    return MatrixRoomMedia(client, room, timeline[id]!);
  }

  test(
    'Matrix audio checks actual stream, current account and metadata before playback',
    () async {
      await start();
      api.payload = Uint8List(47)
        ..setRange(0, 4, 'OggS'.codeUnits)
        ..[5] = 2
        ..[26] = 1
        ..[27] = 19
        ..setRange(28, 36, 'OpusHead'.codeUnits)
        ..[36] = 1
        ..[37] = 1;
      final selected = audio(47);
      await expectLater(
        audio(MatrixRoomMedia.audioLimit + 1).audio(() => true),
        throwsFormatException,
      );
      await expectLater(
        audio(47, mime: 'audio/x-mpegurl').audio(() => true),
        throwsFormatException,
      );
      await expectLater(selected.video(() => true), throwsFormatException);
      expect(api.requests, isEmpty);
      api.release.complete();
      final local = await selected.audio(() => true);
      expect(api.requests.single['audioPreviewBytes'], 47);
      expect(api.requests.single['videoPreviewBytes'], isNull);
      expect(p.isWithin(root.path, local.path), isTrue);
      await expectLater(
        audio(47, mime: 'audio/mpeg').audio(() => true),
        throwsFormatException,
      );
      await local.writeAsBytes(List.filled(47, 0));
      await expectLater(selected.audio(() => true), throwsFormatException);
      expect(api.requests, hasLength(1));
    },
  );

  test(
    'an incoming call interrupts pending Matrix audio and blocks video as well',
    () async {
      var allowed = true;
      await start(canPlay: () => allowed);
      final pending = audio(8).audio(() => true);
      await api.entered.future;
      allowed = false;
      api.release.complete();
      await expectLater(pending, throwsFormatException);
      await expectLater(
        video(size: 8).video(() => true),
        throwsFormatException,
      );
      expect(api.requests, hasLength(1));
    },
  );

  test(
    'one private download, separate thumbnail and safe manual saves',
    () async {
      await start();
      final first = media.cached();
      final second = MatrixRoomMedia(client, room, media.item).cached();
      await api.entered.future;
      expect(api.downloads, hasLength(1));
      expect(api.downloads.single, startsWith('${root.path}/media-cache'));
      api.release.complete();
      final cached = await first;
      expect((await second).path, cached.path);
      expect((await media.cached()).path, cached.path);
      expect(api.downloads, hasLength(1));
      expect((await media.cached(thumbnail: true)).path, isNot(cached.path));
      expect(api.downloads, hasLength(2));
      if (Platform.isLinux || Platform.isMacOS) {
        expect((await cached.stat()).mode & 0x1ff, 0x180);
        expect((await cached.parent.stat()).mode & 0x1ff, 0x1c0);
      }
      final original = File('${root.path}/_file.txt');
      await original.writeAsString('original');
      final saves = await Future.wait([
        for (var n = 0; n < 2; n++)
          media.save(() async => root, visible: () => true),
      ]);
      expect(saves.map((s) => s!.path).toSet(), {
        p.join(root.path, '_file (1).txt'),
        p.join(root.path, '_file (2).txt'),
      });
      expect(await original.readAsString(), 'original');
      for (final file in saves) {
        expect(await file!.readAsString(), 'complete');
      }
      expect(api.downloads, hasLength(2));
    },
  );

  test(
    'a redirected private cache cannot receive an SDK download',
    () async {
      await start();
      api.release.complete();
      final other = await Directory(p.join(root.path, 'other')).create();
      await Link(p.join(root.path, 'media-cache')).create(other.path);
      await expectLater(media.cached(), throwsA(isA<FileSystemException>()));
      expect(await other.list().isEmpty, isTrue);
      expect(api.downloads, isEmpty);
    },
    skip: Platform.isWindows,
  );

  test('a stale view drops its reserved file during a streamed copy', () async {
    await start();
    api.release.complete();
    final file = await media.cached();
    await file.writeAsBytes(List.filled(256 * 1024, 1));
    final target = File(p.join(root.path, '_file.txt'));
    final saved = await media.save(
      () async => root,
      visible: () => !target.existsSync() || target.lengthSync() == 0,
    );
    expect(saved, isNull);
    expect(await target.exists(), isFalse);
    expect(await file.exists(), isTrue);
  });

  for (final change in ['redaction', 'room', 'session', 'failure']) {
    test('late Matrix download does not publish on $change', () async {
      await start();
      var exported = false;
      final save = media.save(() async {
        exported = true;
        return root;
      }, visible: () => true);
      final result = expectLater(save, throwsStateError);
      await api.entered.future;
      switch (change) {
        case 'redaction':
          client.timeline(room).appendAll([
            {'type': 'm.room.redaction', 'event_id': 'r', 'redacts': 'm'},
          ]);
        case 'room':
          final rooms = api.rooms;
          api.rooms = [];
          await client.refreshRooms();
          api.rooms = rooms;
          await client.refreshRooms();
        case 'session':
          await client.signOut();
        case 'failure':
          api.fail = true;
      }
      api.release.complete();
      await result;
      expect(exported, isFalse);
      expect(
        await Directory('${root.path}/media-cache').list().isEmpty,
        isTrue,
      );
      if (change == 'failure') {
        api.fail = false;
        expect(await (await media.cached()).readAsString(), 'complete');
        expect(api.downloads, hasLength(2));
      }
    });
  }

  test(
    'changing view during the destination lookup cancels a cached save',
    () async {
      await start();
      api.release.complete();
      var current = true;
      final result = await media.save(() async {
        current = false;
        return root;
      }, visible: () => current);
      expect(result, isNull);
      expect(await root.list().where((e) => e is File).isEmpty, isTrue);
    },
  );

  testWidgets('a Matrix image viewer discards controls on sign-out', (
    tester,
  ) async {
    await tester.runAsync(start);
    picture(encrypted: true, size: ExternalPhoto.bytes + 1);
    await tester.pumpWidget(
      MaterialApp(
        home: MatrixRoomScreen(
          client: client,
          roomId: room,
          palette: ConestPalette(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey(('matrix-photo', 'pic'))));
    await tester.pumpAndSettle();
    final action = find.byKey(const ValueKey('external-photo-save'));
    final stale = tester.widget<IconButton>(action).onPressed!;
    expect(api.downloads, isEmpty);
    await tester.runAsync(() => client.signOut());
    await tester.pumpAndSettle();
    expect(action, findsNothing);
    stale();
    await tester.pumpAndSettle();
    expect(api.downloads, isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  for (final consent in ['accept', 'decline', 'sign out', 'switch rooms']) {
    testWidgets('Matrix upload metadata prompt handles $consent', (
      tester,
    ) async {
      uploads = ExternalAttachmentPolicy(
        clean: (_, name, {acceptPartial = false}) async =>
            throw FileMetadataException(name),
        rename: (_) => 'alias.txt',
      );
      await tester.runAsync(start);
      Widget app(String id) => MaterialApp(
        home: MatrixRoomScreen(
          client: client,
          roomId: id,
          palette: ConestPalette(),
          pickAttachment: () async => FilePickerResult([
            PlatformFile(
              name: 'private.txt',
              size: 1,
              path: '/fake/private.txt',
            ),
          ]),
        ),
      );
      await tester.pumpWidget(app(room));
      await tester.tap(find.byIcon(Icons.attach_file));
      await tester.pumpAndSettle();
      expect(find.textContaining('private.txt'), findsOneWidget);
      final composer = tester.widget<CourierComposer>(
        find.byType(CourierComposer),
      );
      expect(composer.onSend, isNull);
      expect(composer.busy, isFalse);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      if (consent == 'sign out') {
        await tester.runAsync(() => client.signOut());
      } else if (consent == 'switch rooms') {
        await tester.pumpWidget(app('!b:x'));
      } else {
        await tester.tap(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: consent == 'accept'
                ? find.byType(FilledButton)
                : find.byType(TextButton),
          ),
        );
      }
      await tester.pumpAndSettle();
      expect(find.textContaining('private.txt'), findsNothing);
      expect(api.sent, consent == 'accept' ? [room] : isEmpty);
      await tester.pumpWidget(const SizedBox());
    });
  }

  for (final change in ['same room', 'other room', 'signed out']) {
    testWidgets('a late Matrix file picker returns to $change', (tester) async {
      await tester.runAsync(start);
      final picker = Completer<FilePickerResult?>();
      Widget app(String id) => MaterialApp(
        home: MatrixRoomScreen(
          client: client,
          roomId: id,
          palette: ConestPalette(),
          pickAttachment: () => picker.future,
        ),
      );
      await tester.pumpWidget(app(room));
      await tester.tap(find.byIcon(Icons.attach_file));
      await tester.pump();
      if (change == 'other room') await tester.pumpWidget(app('!b:x'));
      if (change == 'signed out') await tester.runAsync(() => client.signOut());
      picker.complete(
        FilePickerResult([
          PlatformFile(name: 'file.txt', size: 1, path: '/fake/file.txt'),
        ]),
      );
      await tester.pump();
      expect(api.sent, change == 'same room' ? [room] : isEmpty);
      await tester.pumpWidget(const SizedBox());
    });
  }
}
