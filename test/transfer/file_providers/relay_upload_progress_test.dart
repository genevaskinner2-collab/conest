import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conest/src/models.dart';
import 'package:conest/src/transfer/file_providers/provider_coordinator.dart';
import 'package:conest/src/transfer/relay_blobs.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const block = 128 * 1024;
  final file = AttachmentDescriptor(
    id: 'file',
    fileName: 'resume.bin',
    mimeType: 'application/octet-stream',
    sizeBytes: 130 * block - 99,
    chunkSize: block,
    chunkCount: 130,
    chunkHashes: const [],
    fileHashBase64: base64Encode(Uint8List(32)),
    noncePrefixBase64: base64Encode(Uint8List(16)),
    encryptionKeyBase64: base64Encode(Uint8List(32)),
    createdAt: DateTime.utc(2026),
  );
  final secret = deriveReadSecret(Uint8List(32), file.id);
  PeerEndpoint destination(String path) => PeerEndpoint(
    kind: PeerRouteKind.relay,
    protocol: PeerRouteProtocol.wss,
    host: 'relay.example',
    port: 443,
    path: path,
  );
  final relay = destination('/private');
  final route = relay.routeKey;
  final names = List.generate(128, (i) => i.toRadixString(16).padLeft(64, '0'));
  LeftBlobs accepted() {
    final left = LeftBlobs(
      peerDeviceId: 'peer',
      relays: {route: (endpoint: relay, key: 'pin')},
    )..noteExpiry(route, 100);
    left.uploads[route] = names.toSet();
    return left;
  }

  RelayUploadProgress open({
    Map<String, dynamic>? saved,
    String? readSecret,
    String recipient = 'contact',
    String signing = 'signing-key',
    String message = 'message-id',
    AttachmentDescriptor? descriptor,
  }) => RelayUploadProgress.open(
    file: descriptor ?? file,
    messageId: message,
    recipientBinding: recipient,
    signingKey: signing,
    secret: readSecret ?? secret,
    saved: saved,
  )!;

  Map<String, dynamic> record() =>
      open().checkpoint(64, [relay], accepted(), 1)!;

  test('M53 upload progress uses bounded checkpoints and read-ahead', () {
    final mode = Platform.environment['CONEST_PROVIDER_PREFIX_NATIVE'];
    if (mode != null) expect(ProviderCoordinator.nativePrefix, mode == '1');
    ({int next, int batch})? plan(int n, int i, int saved, {int? bytes}) =>
        ProviderCoordinator.uploadPrefix(
          bytes: bytes ?? n * block,
          block: block,
          count: n,
          index: i,
          saved: saved,
        );
    expect(plan(64, 0, 0), (next: 0, batch: 0));
    expect(plan(65, 0, 0), (next: 64, batch: 0));
    expect(plan(65, 0, 64), (next: 0, batch: 8));
    expect(plan(65, 63, 64), (next: 0, batch: 1));
    expect(plan(65, 64, 64), (next: 0, batch: 0));
    for (final n in [65, 129, 800, 1024, 1025, 16384]) {
      var index = 0;
      var writes = 0;
      while (true) {
        final next = plan(n, index, 0, bytes: n * block - 101)!.next;
        if (next == 0) break;
        expect(next - index, greaterThanOrEqualTo(64));
        expect(next, lessThan(n));
        expect(plan(n, index, next)!.batch, 8);
        expect(plan(n, next - 1, next)!.batch, 1);
        expect(++writes, lessThan(16));
        index = next;
      }
    }
    for (final invalid in [-1, 63, 65, 66, 0x100000040]) {
      expect(plan(65, 0, invalid), isNull);
    }
    expect(plan(65, 65, 0), isNull);
    expect(plan(65, 0, 0, bytes: 64 * block), isNull);
    expect(plan(16385, 0, 0), isNull);
  });

  test(
    'M53 upload progress is optional and clears on completion, cancel or offer',
    () {
      final session = TransferSession(
        id: file.id,
        attachment: file,
        peerDeviceIds: const ['peer'],
        state: TransferState.transferring,
        completedChunks: const [],
        createdAt: file.createdAt,
        updatedAt: file.createdAt,
      );
      expect(session.toJson(), isNot(contains('relayUploadProgress')));
      final checkpoint = session.copyWith(relayUploadProgress: record());
      final stored = jsonDecode(jsonEncode(checkpoint.toJson()));
      final reopened = TransferSession.fromJson(stored);
      expect(reopened.relayUploadProgress, record());
      expect(reopened.relayBlobOffer, isNull);
      expect(reopened.completedChunks, isEmpty);
      expect(reopened.bytesTransferred, 0);
      for (final state in [TransferState.completed, TransferState.canceled]) {
        expect(reopened.copyWith(state: state).relayUploadProgress, isNull);
        expect(
          TransferSession.fromJson({
            ...stored,
            'state': state.name,
          }).relayUploadProgress,
          isNull,
        );
      }
      expect(reopened.copyWith(relayBlobOffer: {}).relayUploadProgress, isNull);
      expect(
        TransferSession.fromJson({
          ...stored,
          'direction': 'inbound',
        }).relayUploadProgress,
        isNull,
      );
      expect(
        TransferSession.fromJson({
          ...stored,
          'sourceKind': 'originalPath',
        }).relayUploadProgress,
        isNull,
      );
      stored.remove('relayUploadProgress');
      expect(TransferSession.fromJson(stored).relayUploadProgress, isNull);
    },
  );

  test(
    'M53 upload progress requires original file, recipient, path, pin and expiry',
    () {
      final saved = record();
      final text = jsonEncode(saved);
      expect(text.length, lessThan(128));
      for (final local in [
        secret,
        relay.host,
        relay.path!,
        names.first,
        'message-id',
      ]) {
        expect(text.contains(local), isFalse);
      }
      final resume = open(saved: saved);
      expect(resume.canProbe(relay, 'different', 1), isFalse);
      expect(resume.canProbe(destination('/changed'), 'pin', 1), isFalse);
      expect(resume.canProbe(relay, 'pin', 100), isFalse);
      expect(resume.canProbe(relay, 'pin', 99), isTrue);
      expect(resume.nextCheckpoint, 128);
      expect(resume.batch(0, [relay], 99), 8);
      expect(resume.batch(61, [relay], 99), 3);
      expect(resume.batch(64, [relay], 99), 0);
      expect(resume.batch(0, [relay], 100), 0);
      for (final stale in [
        open(saved: saved, readSecret: newReadSecret()),
        open(saved: saved, recipient: 'replacement'),
        open(saved: saved, signing: 'new-key'),
        open(saved: saved, message: 'new-id'),
        open(
          saved: saved,
          descriptor: AttachmentDescriptor.fromJson({
            ...file.toJson(),
            'fileHashBase64': base64Encode(List.filled(32, 1)),
          }),
        ),
        open(saved: {...saved, 'through': 128}),
        open(saved: {...saved, 'through': 63}),
        open(
          saved: {
            ...saved,
            'routes': [
              [101, saved['routes'].first.last],
            ],
          },
        ),
        open(
          saved: {
            ...saved,
            'routes': [null, 8],
          },
        ),
        open(
          saved: {
            ...saved,
            'routes': [[], [], []],
          },
        ),
      ]) {
        expect(stale.canProbe(relay, 'pin', 1), isFalse);
        expect(stale.batch(0, [relay], 1), 0);
      }
    },
  );

  test('M53 upload progress skips incomplete and undated acknowledgements', () {
    final left = accepted();
    expect(open().checkpoint(63, [relay], left, 1), isNull);
    expect(open().checkpoint(64, [relay], left, 100), isNull);
    expect(open().checkpoint(64, [destination('/other')], left, 1), isNull);
    expect(
      (open()..withoutExpiry(route)).checkpoint(64, [relay], left, 1),
      isNull,
    );
    left.uploads[route] = names.take(63).toSet();
    expect(open().checkpoint(64, [relay], left, 1), isNull);
  });

  test(
    'M53 upload progress shares one query and rejects delayed replies',
    () async {
      for (final change in [
        'held',
        'missing',
        'expired',
        'cancelled',
        'older',
      ]) {
        final resume = open(saved: record());
        expect(resume.canProbe(relay, 'pin', 1), isTrue);
        final result = Completer<Set<String>>();
        var calls = 0;
        var current = true;
        var time = 1;
        Future<int?> probe(int index, String hash) => resume.confirmed(
          relay: relay,
          pin: 'pin',
          index: index,
          hash: hash,
          start: 0,
          names: names.take(8).toList(),
          permitted: () => current,
          nowMs: () => time,
          lookup: (queried) {
            expect(queried, names.take(8));
            calls++;
            return result.future;
          },
        );
        expect(await probe(0, names[1]), isNull);
        expect(await probe(8, names[8]), isNull);
        expect(calls, 0);
        final replies = Future.wait([probe(0, names[0]), probe(1, names[1])]);
        expect(calls, 1);
        if (change == 'cancelled') current = false;
        if (change == 'expired') time = 100;
        if (change == 'older') {
          result.completeError(StateError('unsupported'));
        } else {
          result.complete(change == 'missing' ? {names[1]} : names.toSet());
        }
        if (!current) {
          await expectLater(replies, throwsStateError);
        } else {
          expect(await replies, switch (change) {
            'held' => [100, 100],
            'missing' => [null, 100],
            _ => [null, null],
          });
        }
        if (change == 'older') expect(resume.batch(8, [relay], 1), 0);
      }
    },
  );
}
