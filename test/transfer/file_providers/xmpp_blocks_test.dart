import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conest/src/attachment_block_worker.dart';
import 'package:conest/src/models.dart' show AttachmentDescriptor;
import 'package:conest/src/transfer/attachment_block_header.dart';
import 'package:conest/src/transfer/attachment_policy.dart';
import 'package:conest/src/transfer/file_providers/provider.dart';
import 'package:conest/src/transfer/file_providers/provider_session.dart';
import 'package:conest/src/transfer/file_providers/xmpp_slot_owner.dart';
import 'package:conest/src/verified_cache_file.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_xmpp_slot.dart';

const _block = 128 << 10;

class _Access implements ProviderAccess {
  _Access(this.object);

  final ProviderDescriptor object;
  bool allowed = true;

  @override
  String get recipientId => object.recipientId;
  @override
  bool authenticates(ProviderDescriptor descriptor) =>
      allowed && identical(object, descriptor);
  @override
  bool allowsRetention(ProviderDescriptor descriptor) =>
      authenticates(descriptor);
  @override
  bool isMember(String groupId, String membershipId, String recipientId) =>
      false;
}

void main() {
  test('XMPP slot length includes a tag on every exact and partial block', () {
    final mode = Platform.environment['CONEST_CACHE_NATIVE'];
    if (mode != null) expect(AttachmentPolicy.nativePiece, mode == '1');
    for (var count = 2; count <= 32; count++) {
      for (final tail in [1, _block - 512, _block - 511, _block]) {
        final size = _block * (count - 1) + tail;
        final length = size + count * 16;
        expect(
          XmppBlocks.wireBytes(size, _block, count),
          length > ProviderDescriptor.maxBytes ? 0 : length,
        );
        expect(XmppBlocks.wireBytes(size, _block, count + 1), 0);
        expect(XmppBlocks.wireBytes(size, _block * 2, count), 0);
      }
    }
    expect(XmppBlocks.wireBytes(_block, _block, 1), 0);
    expect(XmppBlocks.wireBytes(32 * _block + 1, _block, 33), 0);
  });

  test('XMPP rejects malformed, repeated and out-of-order hash rows', () {
    final hash = base64Encode(Uint8List(32));
    final a = [0, hash, 'a' * 64];
    final b = [1, hash, 'b' * 64];
    expect(XmppBlocks.parse([a, b], 2), hasLength(2));
    for (final input in [
      null,
      2,
      [a],
      [b, a],
      [a, a],
      [a, b, b],
      [
        a,
        [1.0, hash, 'b' * 64],
      ],
      [
        a,
        [1, hash, 'a' * 64],
      ],
      [
        a,
        [1, hash, 'z' * 64],
      ],
      [
        a,
        [1, hash, 'b' * 64, null],
      ],
      [
        a,
        [1, '=' * 44, 'b' * 64],
      ],
      [
        a,
        [1, base64Encode(Uint8List(33)), 'b' * 64],
      ],
      [
        a,
        [1, '${hash.substring(0, 42)}B=', 'b' * 64],
      ],
    ]) {
      expect(XmppBlocks.parse(input, 2), isNull);
    }
  });

  test(
    'a verified private source is sealed in its original block framing',
    () async {
      final root = await Directory.systemTemp.createTemp('xmpp-blocks-');
      addTearDown(() => root.delete(recursive: true));
      final data = Uint8List(_block * 2 + 3)..last = 29;
      final path = await File('${root.path}/cached').writeAsBytes(data);
      final fileHash = Uint8List.fromList(sha256.convert(data).bytes);
      final key = Uint8List(32);
      final header = AttachmentBlockHeader(
        AttachmentDescriptor(
          id: 'verified',
          fileName: 'file.bin',
          mimeType: 'application/octet-stream',
          sizeBytes: data.length,
          chunkSize: _block,
          chunkCount: 3,
          fileHashBase64: base64Encode(fileHash),
          chunkHashes: const [],
          encryptionKeyBase64: base64Encode(key),
          noncePrefixBase64: base64Encode(Uint8List(16)),
          createdAt: DateTime.utc(2026, 12, 30),
        ),
      );
      final worker = AttachmentBlockWorker();
      addTearDown(worker.close);
      final selected = (await VerifiedCacheFile.open(
        file: path,
        size: data.length,
        block: _block,
        expectedHash: fileHash,
        worker: worker,
        allowed: () => true,
      ))!;
      addTearDown(selected.close);
      final mode = Platform.environment['CONEST_CACHE_NATIVE'];
      if (mode != null) expect(selected.isNative, mode == '1');
      final result = (await XmppBlocks.prepare(
        file: selected,
        worker: worker,
        key: key,
        header: header,
      ))!;
      final rows = XmppBlocks.parse(result.hashes, 3)!;
      expect(result.bytes.length, data.length + 48);
      expect(result.digest, sha256.convert(result.bytes).toString());
      for (var index = 0; index < 3; index++) {
        final length = index == 2 ? 3 : _block;
        final start = index * (_block + 16);
        final chunk = Uint8List.sublistView(
          result.bytes,
          start,
          start + length + 16,
        );
        expect(sha256.convert(chunk).toString(), rows[index].sealed);
        final plain = await worker.decrypt(
          key: key,
          nonce: header.nonce(index),
          aad: header.associatedData(index, length),
          ciphertext: chunk,
          expectedHash: base64Decode(rows[index].plain),
        );
        expect(
          plain,
          Uint8List.sublistView(data, index * _block, index * _block + length),
        );
      }
      await path.writeAsBytes(data..last ^= 1);
      expect(
        await XmppBlocks.prepare(
          file: selected,
          worker: worker,
          key: key,
          header: header,
        ),
        isNull,
      );
    },
  );

  group('XMPP shared GET', () {
    final bytes = Uint8List(_block + 32 + 3)..last = 9;
    final hash = base64Encode(Uint8List(32));
    final rows = [
      [0, hash, sha256.convert(bytes.sublist(0, _block + 16)).toString()],
      [1, hash, sha256.convert(bytes.sublist(_block + 16)).toString()],
    ];
    final descriptor = ProviderDescriptor(
      providerId: 'xmpp',
      transferId: 'transfer',
      recipientId: 'recipient',
      objectId: XmppBlocks.object,
      length: bytes.length,
      digest: sha256.convert(bytes).toString(),
      expiresAtMs: 120000,
    );
    late SlotClient client;
    late SlotSession login;
    late _Access access;
    late RetainedProviderSource source;

    setUp(() async {
      client = SlotClient();
      client.request.response.body = Stream.value(bytes);
      login = SlotSession(limit: bytes.length);
      addTearDown(login.client.stop);
      await login.discover();
      access = _Access(descriptor);
      source = RetainedProviderSource.xmpp(
        owner: XmppSlotOwner.pin(login.client)!,
        slot: SlotSession.get,
        authenticatesSlot: (url, object) =>
            url == SlotSession.get && access.authenticates(object),
        newClient: () => client,
      );
    });

    XmppBlockRead open({Object? hashes}) {
      final result = XmppBlockRead.bind(
        descriptor: descriptor,
        source: source,
        access: access,
        fileHash: hash,
        size: _block + 3,
        block: _block,
        count: 2,
        hashes: hashes ?? rows,
        nowMs: () => 0,
      )!;
      addTearDown(result.cancel);
      return result;
    }

    ProviderSession part(XmppBlockRead bound, int index) {
      final piece = bound.pieces[index];
      return ProviderSession.retained(
        descriptor: piece.descriptor,
        source: piece.source,
        access: bound,
        nowMs: () => 0,
      );
    }

    test(
      'reversed overlapping leases use one GET and release together',
      () async {
        final read = open();
        final first = part(read, 0);
        final tail = part(read, 1);
        final results = await Future.wait([tail.fetch(), first.fetch()]);
        expect(results.first, bytes.sublist(_block + 16));
        expect(results.last, bytes.sublist(0, _block + 16));
        expect(() => results.last![0] = 9, throwsUnsupportedError);
        expect(first.receipt, isNotNull);
        expect(tail.receipt, isNotNull);
        expect(client.opens, 1);
        expect(read.authenticatesPosition(read.pieces.first, hash), isTrue);
        expect(read.authenticatesPosition(read.pieces.first, 'other'), isFalse);
        expect(read.authenticatesPosition(open().pieces.first, hash), isFalse);
        read.cancel();
        expect(first.receipt, isNull);
        expect(tail.receipt, isNull);
        expect(await part(read, 0).fetch(), isNull);
        expect(client.opens, 1);
      },
    );

    test('a bad tail digest withholds every position', () async {
      final read = open(
        hashes: [
          rows.first,
          [1, hash, 'b' * 64],
        ],
      );
      final first = part(read, 0);
      expect(await first.fetch(), isNull);
      expect(await part(read, 1).fetch(), isNull);
      expect(first.receipt, isNull);
      expect(client.opens, 1);
    });

    test('matching positions never replace the whole sealed digest', () async {
      final damaged = Uint8List.fromList(bytes)..last ^= 1;
      client.request.response.body = Stream.value(damaged);
      final read = open(
        hashes: [
          rows.first,
          [1, hash, sha256.convert(damaged.sublist(_block + 16)).toString()],
        ],
      );
      final first = part(read, 0);
      expect(await first.fetch(), isNull);
      expect(await part(read, 1).fetch(), isNull);
      expect(first.receipt, isNull);
      expect(client.opens, 1);
    });

    for (final mode in ['one lease', 'whole file', 'reconnect']) {
      test('$mode withdraws only the corresponding grant', () async {
        final read = open();
        final gate = client.request.wait = Completer<void>();
        final tail = part(read, 1);
        final a = tail.fetch();
        final b = part(read, 0).fetch();
        await Future<void>.delayed(Duration.zero);
        expect(client.request.sent, isTrue);
        if (mode == 'one lease') tail.cancel();
        if (mode == 'whole file') read.cancel();
        if (mode == 'reconnect') await login.discover();
        if (mode == 'whole file') {
          expect(await a.timeout(const Duration(seconds: 1)), isNull);
          expect(client.closed, isTrue);
        }
        gate.complete();
        expect(await a, isNull);
        expect(
          await b,
          mode == 'one lease' ? bytes.sublist(0, _block + 16) : isNull,
        );
        expect(client.opens, 1);
      });
    }
  });
}
