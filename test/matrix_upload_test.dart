import 'dart:async';
import 'dart:io';

import 'package:conest/src/external_attachment.dart';
import 'package:conest/src/file_metadata_consent.dart';
import 'package:conest/src/matrix_service.dart';
import 'package:flutter_test/flutter_test.dart';

class _UploadApi implements MatrixNativeApi {
  final uploads = <Map<String, Object?>>[];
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
      case 'rooms':
        return {
          'rooms': [
            {'roomId': '!r:x', 'name': 'Room'},
          ],
        };
      case 'send_file':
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

  Future<void> start() async {
    root = await Directory.systemTemp.createTemp('conest-matrix-upload-');
    addTearDown(() => root.delete(recursive: true));
    clean = File('${root.path}/clean.tmp');
    original = await File('${root.path}/private.jpg').writeAsString('original');
    api = _UploadApi();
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
          return (await clean.writeAsString('redacted')).path;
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

  Future<String?> send(Future<bool> Function(bool partial) confirm) =>
      client.sendFile(
        '!r:x',
        path: original.path,
        name: 'private.jpg',
        mimeType: 'image/jpeg',
        visible: () => true,
        confirm: confirm,
      );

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
