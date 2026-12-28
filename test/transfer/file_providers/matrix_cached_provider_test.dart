import 'dart:io';
import 'dart:typed_data';

import 'package:conest/src/matrix_media.dart';
import 'package:conest/src/matrix_service.dart';
import 'package:conest/src/transfer/file_providers/provider.dart';
import 'package:conest/src/transfer/file_providers/provider_session.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/fake_matrix_native.dart';

const _room = '!known:example.org';
final _bytes = Uint8List(131075)..last = 33;

class _Media extends FakeMatrixNative {
  _Media() : super(FakeMatrixHub()) {
    rooms = [
      {'roomId': _room, 'name': 'Room'},
    ];
  }

  int downloads = 0;

  @override
  Future<Map<String, dynamic>> request(
    String op, [
    Map<String, Object?> parameters = const {},
    Duration timeout = const Duration(minutes: 2),
  ]) async {
    if (op == 'download') {
      downloads++;
      await File(parameters['path'] as String).writeAsBytes(_bytes);
      return {'bytes': _bytes.length};
    }
    if (op == 'send_file') throw UnsupportedError('Unexpected public message');
    return super.request(op, parameters, timeout);
  }
}

class _Access implements ProviderAccess {
  _Access(this.binding);
  final String binding;
  bool retained = true;
  @override
  String recipientId = 'local';
  @override
  bool authenticates(ProviderDescriptor descriptor) =>
      descriptor.binding == binding;
  @override
  bool isMember(String groupId, String membershipId, String recipientId) =>
      false;
  @override
  bool allowsRetention(ProviderDescriptor descriptor) => retained;
}

void main() {
  late Directory root;
  late _Media api;
  late MatrixClientService client;
  late MatrixRoomMedia media;
  late _Access access;
  late bool authenticated;
  late void Function()? onCheck;
  final descriptor = ProviderDescriptor(
    providerId: 'matrix',
    transferId: 'transfer',
    objectId: 'opaque',
    recipientId: 'local',
    length: _bytes.length,
    digest: sha256.convert(_bytes).toString(),
    expiresAtMs: 120000,
  );

  ProviderSession attempt([ProviderCheckpoint? prior]) =>
      ProviderSession.retained(
        descriptor: descriptor,
        source: RetainedProviderSource.matrixCache(
          media: media,
          authenticatesMedia: (view, offer) {
            onCheck?.call();
            return authenticated &&
                identical(offer, descriptor) &&
                identical(view, media) &&
                view.roomId == _room &&
                view.item.eventId == 'piece' &&
                view.item.sender == '@peer:example.org' &&
                view.item.media?['url'] == 'mxc://example.org/object';
          },
        ),
        access: access,
        nowMs: () => 10,
        resume: prior,
      );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('conest-media-provider-');
    api = _Media();
    client = MatrixClientService(
      api: api,
      store: () async => (path: root.path, passphrase: 'fixture'),
      onSession: (_) async {},
    );
    await client.signInWithPassword(
      homeserver: 'https://example.org',
      user: 'alice',
      password: 'synthetic',
    );
    await client.refreshRooms();
    client.timeline(_room).appendAll([
      {
        'type': 'm.room.message',
        'event_id': 'piece',
        'sender': '@peer:example.org',
        'origin_server_ts': 123,
        'content': {
          'msgtype': 'm.file',
          'body': 'piece.bin',
          'url': 'mxc://example.org/object',
        },
      },
    ]);
    media = MatrixRoomMedia(client, _room, client.timeline(_room)['piece']!);
    access = _Access(descriptor.binding);
    authenticated = true;
    onCheck = null;
  });

  tearDown(() async {
    client.dispose();
    await root.delete(recursive: true);
  });

  group('M53 cached Matrix file', () {
    test('a cache miss never starts a download or uses a thumbnail', () async {
      final missing = attempt();
      expect(await missing.fetch(), isNull);
      expect(missing.checkpoint.progress, ProviderProgress.pending);
      expect(missing.receipt, isNull);
      expect(api.downloads, 0);
      await media.cached(thumbnail: true);
      expect(await attempt(missing.checkpoint).fetch(), isNull);
      expect(api.downloads, 1);
      expect(api.sentMessages, isEmpty);
    });

    test('fresh admission verifies a previously cached full object', () async {
      final first = attempt();
      expect(await first.fetch(), isNull);
      final file = await media.cached();
      final restarted = attempt(first.checkpoint);
      final pending = restarted.fetch();
      expect(await restarted.fetch(), isNull);
      expect(await pending, _bytes);
      expect(await restarted.fetch(), isNull);
      expect(restarted.receipt, descriptor.binding);
      access.retained = false;
      expect(restarted.receipt, isNull);
      expect(await attempt().fetch(), isNull);
      expect(await file.exists(), isTrue);
      expect(api.downloads, 1);
    });

    test(
      'truncation, trailing data and equal-length substitution fail',
      () async {
        final file = await media.cached();
        for (final damaged in [
          Uint8List(_bytes.length - 1),
          Uint8List(_bytes.length + 1),
          Uint8List(_bytes.length),
        ]) {
          await file.writeAsBytes(damaged);
          final current = attempt();
          expect(await current.fetch(), isNull);
          expect(current.receipt, isNull);
          expect(await file.length(), damaged.length);
        }
        expect(api.downloads, 1);
      },
    );

    for (final cause in ['cancel', 'membership', 'redaction', 'revocation']) {
      test('no receipt when $cause interrupts the cached read', () async {
        await media.cached();
        final pending = attempt();
        var checks = 0;
        onCheck = () {
          if (++checks != 4) return;
          switch (cause) {
            case 'cancel':
              pending.cancel();
            case 'membership':
              access.recipientId = 'other';
            case 'redaction':
              client.timeline(_room).appendAll([
                {
                  'type': 'm.room.redaction',
                  'event_id': 'gone',
                  'redacts': 'piece',
                  'content': <String, dynamic>{},
                },
              ]);
            case 'revocation':
              authenticated = false;
          }
        };
        expect(await pending.fetch(), isNull);
        expect(checks, greaterThanOrEqualTo(4));
        expect(pending.receipt, isNull);
        expect(api.downloads, 1);
      });
    }

    test('leaving and rejoining retires the captured event', () async {
      await media.cached();
      final selected = attempt();
      api.rooms = [];
      await client.refreshRooms();
      api.rooms = [
        {'roomId': _room, 'name': 'Again'},
      ];
      await client.refreshRooms();
      expect(media.current, isFalse);
      expect(await selected.fetch(), isNull);
      expect(api.downloads, 1);
    });

    test('a linked cache entry never opens another file', () async {
      final file = await media.cached();
      final other = await file.rename('${root.path}/other');
      await Link(file.path).create(other.path);
      expect(await attempt().fetch(), isNull);
      expect(await other.exists(), isTrue);
      expect(api.downloads, 1);
    }, skip: Platform.isWindows);
  });
}
