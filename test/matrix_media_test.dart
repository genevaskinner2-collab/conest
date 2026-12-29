import 'dart:async';
import 'dart:io';

import 'package:conest/src/conest_theme.dart';
import 'package:conest/src/external_attachment.dart';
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
  final sent = <String>[];
  bool fail = false;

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
      if (!entered.isCompleted) entered.complete();
      await release.future;
      await File(path).writeAsString('complete');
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
  Future<void> start() async {
    root = await Directory.systemTemp.createTemp('conest-matrix-media-');
    api = _MediaApi();
    client = MatrixClientService(
      api: api,
      uploadPolicy: uploads,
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
