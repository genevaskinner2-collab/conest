import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:conest/src/group_file_download.dart';
import 'package:conest/src/group_file_manifest.dart';
import 'package:conest/src/group_file_scheduler.dart';
import 'package:conest/src/group_file_store.dart';
import 'package:conest/src/native_attachment_crypto.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

/// Simulates cache cleanup between the initial scan and assembly.
class _DamagedStore extends GroupFileStore {
  _DamagedStore({required super.root, required super.manifest});
  int attempts = 0;
  bool repeat = false;

  @override
  Future<File> assemble() async {
    if (++attempts == 1 || repeat) {
      final index = manifest.pieceHashes.length - 1;
      final damaged = File('${directory.path}/$index.piece');
      await damaged.writeAsBytes(Uint8List(manifest.lengthOf(index)));
    }
    return super.assemble();
  }
}

void main() {
  late Directory root;
  final bytes = Uint8List(65543)..[3] = 42;
  final hash = sha256.convert(bytes).toString();
  final manifest = GroupFileManifest(
    fileName: 'payload',
    mimeType: 'application/octet-stream',
    sizeBytes: bytes.length,
    fileHash: hash,
    pieceHashes: [hash],
  );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('group-recovery-');
    addTearDown(() => root.delete(recursive: true));
  });

  test(
    'a signed tail damaged after recovery is the only range retried',
    () async {
      final size = GroupFileManifest.pieceSize + 23;
      final body = Uint8List(size)..[size - 1] = 19;
      final source = await File('${root.path}/source').writeAsBytes(body);
      final description = await hashGroupFile(
        path: source.path,
        fileName: 'range',
        mimeType: 'application/octet-stream',
      );
      final store = _DamagedStore(root: root, manifest: description);
      Uint8List piece(int i) => Uint8List.sublistView(
        body,
        i * GroupFileManifest.pieceSize,
        i * GroupFileManifest.pieceSize + description.lengthOf(i),
      );
      await store.writePiece(0, piece(0));
      await store.writePiece(1, piece(1));
      final requests = <int>[];
      final verified = <int>[];
      final download = GroupFileDownload(
        store: store,
        fetch: (request) async {
          requests.add(request.piece);
          return piece(request.piece);
        },
        authorize: (_) async => true,
        allowed: (_, _) => true,
        onVerified: (i, _) => verified.add(i),
      );
      download.scheduler.updateProvider('peer', [0, 1], lan: true);
      final watch = Stopwatch()..start();
      await download.resume();
      watch.stop();
      expect(store.attempts, 2);
      expect(requests, [1]);
      expect(verified, [1]);
      expect(download.state, GroupFileDownloadState.complete);
      expect(download.verifiedBytes, size);
      final file = download.completedFile!;
      expect(
        (await sha256.bind(file.openRead()).first).toString(),
        description.fileHash,
      );
      expect(
        await File('${store.directory.path}/complete.pending').exists(),
        isFalse,
      );
      final native =
          NativeAttachmentCrypto.tryCreate()?.hashGroupFile(file.path) != null;
      final expected = Platform.environment['CONEST_GROUP_NATIVE'];
      if (expected != null) {
        expect(native, expected == '1');
      }
      // ignore: avoid_print
      print(
        'M61_RANGE native=$native bytes=$size retry=23 us=${watch.elapsedMicroseconds}',
      );
    },
  );

  test('repeated damage cannot spin or leave a pending assembly', () async {
    final store = _DamagedStore(root: root, manifest: manifest)..repeat = true;
    await store.writePiece(0, bytes);
    final download = GroupFileDownload(
      store: store,
      fetch: (_) async => bytes,
      authorize: (_) async => true,
      allowed: (_, _) => true,
    );
    download.scheduler.updateProvider('peer', [0], lan: true);
    await download.resume();
    expect(store.attempts, 2);
    expect(download.state, GroupFileDownloadState.failed);
    expect(download.verifiedBytes, 0);
    expect(download.completedFile, isNull);
    expect(
      await File('${store.directory.path}/complete.pending').exists(),
      isFalse,
    );
    expect(await store.recover(), isEmpty);
    store.repeat = false;
    await download.resume();
    expect(download.state, GroupFileDownloadState.complete);
    expect(download.verifiedBytes, bytes.length);
  });

  test(
    'pause followed by immediate resume retires the earlier request',
    () async {
      final started = Completer<void>();
      final held = Completer<void>();
      var fetched = 0;
      var verified = 0;
      final store = GroupFileStore(root: root, manifest: manifest);
      final download = GroupFileDownload(
        store: store,
        fetch: (_) async {
          if (++fetched == 1) {
            started.complete();
            await held.future;
          }
          return bytes;
        },
        authorize: (_) async => true,
        allowed: (_, _) => true,
        onVerified: (_, _) => verified++,
      );
      download.scheduler.updateProvider('peer', [0], lan: true);
      final first = download.resume();
      await started.future;
      download.pause();
      final next = download.resume();
      expect(download.resume(), same(next));
      held.complete();
      await Future.wait([first, next]);
      expect(fetched, 2);
      expect(verified, 1);
      expect(download.state, GroupFileDownloadState.complete);
      final eviction = download.evict();
      expect(download.evict(), same(eviction));
      expect(download.resume(), same(eviction));
      await eviction;
      expect(download.verifiedBytes, 0);
      expect(download.state, GroupFileDownloadState.waiting);
    },
  );

  test('recovery coalesces only up to the next queued write', () async {
    final store = GroupFileStore(root: root, manifest: manifest);
    final before = store.recover();
    expect(store.recover(), same(before));
    final write = store.writePiece(0, bytes);
    final after = store.recover();
    expect(after, isNot(same(before)));
    expect(await before, isEmpty);
    await write;
    expect(await after, {0});
    final reading = store.readPiece(0);
    final eviction = store.evict();
    final later = store.readPiece(0);
    expect(await reading, isNull);
    await eviction;
    expect(await later, isNull);
  });

  test('restored byte counts are unique and track exact signed boundaries', () {
    final size = GroupFileManifest.pieceSize + 23;
    final scheduler = GroupFileScheduler(
      GroupFileManifest(
        fileName: 'payload',
        mimeType: 'application/octet-stream',
        sizeBytes: size,
        fileHash: hash,
        pieceHashes: [hash, hash],
      ),
    );
    scheduler.restoreVerified([0, 1, 0, 1]);
    expect(scheduler.verifiedBytes, size);
    scheduler.discardVerified(1);
    scheduler.discardVerified(1);
    expect(scheduler.verifiedBytes, GroupFileManifest.pieceSize);
    expect(() => scheduler.restoreVerified([1, 2]), throwsRangeError);
    expect(scheduler.verifiedBytes, GroupFileManifest.pieceSize);
    scheduler.reset();
    expect(scheduler.verifiedBytes, 0);
  });
}
