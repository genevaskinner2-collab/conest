import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:conest/src/group_file_manifest.dart';
import 'package:conest/src/group_file_scheduler.dart';
import 'package:conest/src/group_file_store.dart';
import 'package:conest/src/group_file_download.dart';
import 'package:conest/src/group_file_provider.dart';
import 'package:conest/src/models.dart';

void main() {
  test(
    'group file metadata survives vault message copies without becoming direct attachment',
    () {
      final manifest = GroupFileManifest(
        fileName: 'group.bin',
        mimeType: 'application/octet-stream',
        sizeBytes: 1,
        fileHash: 'a' * 64,
        pieceHashes: ['b' * 64],
      );
      final message = ChatMessage(
        id: 'c' * 64,
        conversationId: 'group',
        senderDeviceId: 'author',
        recipientDeviceId: 'group',
        body: '',
        outbound: false,
        state: DeliveryState.delivered,
        createdAt: DateTime.utc(2026),
        groupFile: manifest,
        groupHistoryLamport: 7,
        groupHistoryAuthorDeviceId: 'author',
        groupHistorySequence: 3,
        groupHistoryEventId: 'd' * 64,
      );
      final restored = ChatMessage.fromJson(
        message.copyWith(state: DeliveryState.read).toJson(),
      );
      expect(restored.groupFile!.toPayload(), manifest.toPayload());
      expect(restored.attachment, isNull);
      expect(restored.senderDeviceId, 'author');
      expect(restored.groupHistoryLamport, 7);
      expect(restored.groupHistorySequence, 3);
      expect(restored.groupHistoryEventId, 'd' * 64);
    },
  );

  test('vault retains receive intent without changing legacy defaults', () {
    final legacy = VaultSnapshot.fromJson(
      VaultSnapshot.empty().toJson()..remove('groupFilePreferences'),
    );
    expect(legacy.groupFilePreferences, isEmpty);
    final preference = GroupFilePreference(
      groupId: 'group',
      eventId: 'a' * 64,
      accepted: true,
      sharing: false,
      paused: true,
      reserveOverride: true,
    );
    final snapshot = legacy.copyWith(groupFilePreferences: [preference]);
    final restored = VaultSnapshot.fromJson(
      snapshot.copyWith(contacts: []).toJson(),
    );
    expect(restored.groupFilePreferences.single.toJson(), preference.toJson());
    final changed = restored.groupFilePreferences.single.copyWith(
      paused: false,
    );
    expect(changed.accepted, isTrue);
    expect(changed.sharing, isFalse);
    expect(changed.reserveOverride, isTrue);
  });

  test(
    'partial providers combine verified pieces and stop sharing revokes reads',
    () async {
      final root = await Directory.systemTemp.createTemp('group-providers-');
      try {
        final first = Uint8List(GroupFileManifest.pieceSize)..[0] = 7;
        final last = Uint8List.fromList([9]);
        final source = await File(
          '${root.path}/source',
        ).writeAsBytes([...first, ...last]);
        final description = await hashGroupFile(
          path: source.path,
          fileName: 'data.bin',
          mimeType: 'application/octet-stream',
        );
        GroupFileStore store(String name) => GroupFileStore(
          root: Directory('${root.path}/$name'),
          manifest: description,
        );
        final a = store('a');
        final b = store('b');
        await a.writePiece(0, first);
        await b.writePiece(1, last);
        final persisted = <bool>[];
        final providers = {
          'a': GroupFileProvider(
            store: a,
            authorize: (peer) async => peer == 'recipient',
            persistSharing: (value) async => persisted.add(value),
            sharing: true,
          ),
          'b': GroupFileProvider(
            store: b,
            authorize: (peer) async => peer == 'recipient',
            persistSharing: (_) async {},
            sharing: true,
          ),
        };
        expect(await providers['a']!.availability('outsider'), isEmpty);
        expect(await providers['a']!.readPiece('outsider', 0), isNull);
        final requested = <String>{};
        final download = GroupFileDownload(
          store: store('recipient'),
          allowed: (_, _) => true,
          authorize: (_) async => true,
          fetch: (request) async {
            requested.add(request.peer);
            final bytes = await providers[request.peer]!.readPiece(
              'recipient',
              request.piece,
            );
            if (bytes == null) throw StateError('Provider unavailable');
            return bytes;
          },
        );
        for (final entry in providers.entries) {
          download.scheduler.updateProvider(
            entry.key,
            await entry.value.availability('recipient'),
            lan: true,
          );
        }
        await download.resume();
        expect(download.state, GroupFileDownloadState.complete);
        expect(requested, {'a', 'b'});
        expect(download.verifiedBytes, first.length + 1);
        await providers['a']!.setSharing(false);
        expect(persisted, [false]);
        expect(await providers['a']!.availability('recipient'), isEmpty);
        expect(await providers['a']!.readPiece('recipient', 0), isNull);
        expect(await a.recover(), {0});
      } finally {
        await root.delete(recursive: true);
      }
    },
  );

  test(
    'download replaces corrupt provider and resumes durable pieces',
    () async {
      final root = await Directory.systemTemp.createTemp('group-download-');
      try {
        final bytes = Uint8List.fromList([1, 2, 3]);
        final hash = sha256.convert(bytes).toString();
        final description = GroupFileManifest(
          fileName: 'data',
          mimeType: 'application/octet-stream',
          sizeBytes: 3,
          fileHash: hash,
          pieceHashes: [hash],
        );
        final requested = <String>[];
        final download = GroupFileDownload(
          store: GroupFileStore(root: root, manifest: description),
          allowed: (_, _) => true,
          authorize: (_) async => true,
          fetch: (request) async {
            requested.add(request.peer);
            return request.peer == 'bad' ? Uint8List(3) : bytes;
          },
        );
        download.scheduler.updateProvider('bad', [0], lan: true);
        download.scheduler.updateProvider('good', [0], lan: false);
        await download.resume();
        expect(requested, ['bad', 'good']);
        expect(download.state, GroupFileDownloadState.complete);
        expect(download.verifiedBytes, 3);
        final restarted = GroupFileDownload(
          store: GroupFileStore(root: root, manifest: description),
          allowed: (_, _) => true,
          authorize: (_) async => true,
          fetch: (_) async => throw StateError('Already cached'),
        );
        await restarted.resume();
        expect(restarted.state, GroupFileDownloadState.complete);
        expect(await restarted.completedFile!.readAsBytes(), bytes);
      } finally {
        await root.delete(recursive: true);
      }
    },
  );

  test(
    'in-flight removal prevents storage and leaves a waiting download',
    () async {
      final root = await Directory.systemTemp.createTemp('group-revocation-');
      try {
        final bytes = Uint8List.fromList([1]);
        final hash = sha256.convert(bytes).toString();
        final store = GroupFileStore(
          root: root,
          manifest: GroupFileManifest(
            fileName: 'data',
            mimeType: 'application/octet-stream',
            sizeBytes: 1,
            fileHash: hash,
            pieceHashes: [hash],
          ),
        );
        var authorized = true;
        final download = GroupFileDownload(
          store: store,
          allowed: (_, _) => true,
          authorize: (_) async => authorized,
          fetch: (_) async {
            authorized = false;
            return bytes;
          },
        );
        download.scheduler.updateProvider('peer', [0], lan: true);
        await download.resume();
        expect(download.state, GroupFileDownloadState.waiting);
        expect(download.verifiedBytes, 0);
        expect(await store.recover(), isEmpty);
      } finally {
        await root.delete(recursive: true);
      }
    },
  );

  test(
    'partial cache recovers verified bytes, rejects corruption and assembles',
    () async {
      final root = await Directory.systemTemp.createTemp('group-pieces-');
      try {
        final bytes = Uint8List.fromList([1, 2, 3, 4]);
        final hash = sha256.convert(bytes).toString();
        final description = GroupFileManifest(
          fileName: 'file.bin',
          mimeType: 'application/octet-stream',
          sizeBytes: bytes.length,
          fileHash: hash,
          pieceHashes: [hash],
        );
        final store = GroupFileStore(root: root, manifest: description);
        expect(await store.recover(), isEmpty);
        await expectLater(
          store.writePiece(0, Uint8List(4)),
          throwsFormatException,
        );
        await store.writePiece(0, bytes);
        final restarted = GroupFileStore(root: root, manifest: description);
        expect(await restarted.recover(), {0});
        expect(await restarted.readPiece(0), bytes);
        expect(await (await restarted.assemble()).readAsBytes(), bytes);
        await File(
          '${store.directory.path}/0.piece',
        ).writeAsBytes([4, 3, 2, 1]);
        expect(await restarted.recover(), isEmpty);
        expect(await restarted.readPiece(0), isNull);
        await expectLater(restarted.assemble(), throwsStateError);
        await restarted.writePiece(0, bytes);
        expect(await restarted.recover(), {0});
        final inconsistent = GroupFileStore(
          root: root,
          manifest: GroupFileManifest(
            fileName: 'file.bin',
            mimeType: 'application/octet-stream',
            sizeBytes: 4,
            fileHash: 'a' * 64,
            pieceHashes: [hash],
          ),
        );
        await inconsistent.writePiece(0, bytes);
        await expectLater(inconsistent.assemble(), throwsFormatException);
        final seed = GroupFileDownload(
          store: inconsistent,
          allowed: (_, _) => true,
          authorize: (_) async => true,
          fetch: (_) async => fail('Local seeding cannot request pieces.'),
        );
        expect(await seed.recoverLocal(seeded: true), isFalse);
        expect(seed.lastError, isA<FormatException>());
        expect(seed.completedFile, isNull);
        expect(seed.verifiedBytes, 0);
        expect(
          await File('${inconsistent.directory.path}/complete').exists(),
          isFalse,
        );
      } finally {
        await root.delete(recursive: true);
      }
    },
  );

  test(
    'group cache eviction removes pieces but keeps the manifest session',
    () async {
      final root = await Directory.systemTemp.createTemp('group-evict-');
      try {
        final bytes = Uint8List.fromList([8, 6, 7, 5, 3, 0, 9]);
        final hash = sha256.convert(bytes).toString();
        final description = GroupFileManifest(
          fileName: 'keep-message.bin',
          mimeType: 'application/octet-stream',
          sizeBytes: bytes.length,
          fileHash: hash,
          pieceHashes: [hash],
        );
        final store = GroupFileStore(root: root, manifest: description);
        await store.writePiece(0, bytes);
        final provider = GroupFileProvider(
          store: store,
          authorize: (_) async => true,
          persistSharing: (_) async {},
          sharing: true,
        );
        expect(await provider.availability('peer'), {0});
        final download = GroupFileDownload(
          store: store,
          allowed: (_, _) => true,
          authorize: (_) async => true,
          fetch: (_) async => bytes,
        );
        await download.resume();
        expect(download.state, GroupFileDownloadState.complete);
        expect(await store.recover(), {0});

        // The OS may purge the assembled copy, or the entire directory,
        // without the app explicitly evicting this session.
        await download.completedFile!.delete();
        await download.resume();
        expect(await download.completedFile!.readAsBytes(), bytes);
        await store.directory.delete(recursive: true);
        await download.resume();
        expect(download.completedFile, isNull);
        expect(download.verifiedBytes, 0);
        expect(download.state, GroupFileDownloadState.waiting);
        download.scheduler.updateProvider('peer', [0], lan: true);
        await download.resume();
        expect(await download.completedFile!.readAsBytes(), bytes);

        await download.evict();

        expect(download.state, GroupFileDownloadState.waiting);
        expect(download.verifiedBytes, 0);
        expect(download.completedFile, isNull);
        expect(await store.recover(), isEmpty);
        expect(await provider.availability('peer'), isEmpty);
        expect(description.fileName, 'keep-message.bin');
      } finally {
        await root.delete(recursive: true);
      }
    },
  );

  GroupFileManifest manifest(int size) => GroupFileManifest(
    fileName: 'file.bin',
    mimeType: 'application/octet-stream',
    sizeBytes: size,
    fileHash: 'a' * 64,
    pieceHashes: List.filled(
      (size + GroupFileManifest.pieceSize - 1) ~/ GroupFileManifest.pieceSize,
      'b' * 64,
    ),
  );

  test(
    'large group pieces stay immutable and detect damage before serving',
    () async {
      final root = await Directory.systemTemp.createTemp('group-piece-');
      addTearDown(() => root.delete(recursive: true));
      final bytes = Uint8List(512 * 1024 + 3)..[1] = 97;
      final file = await File('${root.path}/source').writeAsBytes(bytes);
      final manifest = await hashGroupFile(
        path: file.path,
        fileName: 'data.bin',
        mimeType: 'application/octet-stream',
      );
      expect(manifest.pieceHashes.single, sha256.convert(bytes).toString());
      final store = GroupFileStore(root: root, manifest: manifest);
      final write = store.writePiece(0, bytes);
      bytes[1] = 98;
      await write;
      expect((await store.readPiece(0))![1], 97);
      final destination = await store.assemble();
      expect((await destination.readAsBytes())[1], 97);
      await expectLater(store.writePiece(0, bytes), throwsFormatException);
      await File('${store.directory.path}/0.piece').writeAsBytes(bytes);
      expect(await store.readPiece(0), isNull);
      expect(await store.recover(), isEmpty);
      await expectLater(store.assemble(), throwsStateError);
      expect((await destination.readAsBytes())[1], 97);
    },
  );

  test(
    'one-pass file hashing verifies pieces and detects changed content',
    () async {
      final root = await Directory.systemTemp.createTemp('group-file-');
      try {
        final bytes = Uint8List(GroupFileManifest.pieceSize + 7)..[0] = 42;
        final file = await File('${root.path}/data').writeAsBytes(bytes);
        final result = await hashGroupFile(
          path: file.path,
          fileName: 'data.bin',
          mimeType: 'application/octet-stream',
        );
        expect(result.fileHash, sha256.convert(bytes).toString());
        expect(result.pieceHashes.length, 2);
        expect(
          result.verifyPiece(1, bytes.sublist(GroupFileManifest.pieceSize)),
          isTrue,
        );
        expect(result.verifyPiece(1, List.filled(7, 1)), isFalse);
        expect(
          GroupFileManifest.fromPayload(result.toPayload()).fileHash,
          result.fileHash,
        );
      } finally {
        await root.delete(recursive: true);
      }
    },
  );

  test('strict online auto-download boundary and unsafe manifests', () {
    expect(
      manifest(15 * 1024 * 1024 - 1).automaticallyDownload(lan: false),
      isTrue,
    );
    expect(
      manifest(15 * 1024 * 1024).automaticallyDownload(lan: false),
      isFalse,
    );
    expect(
      manifest(GroupFileManifest.maxSize).automaticallyDownload(lan: true),
      isTrue,
    );
    expect(
      () => GroupFileManifest.fromPayload({
        ...manifest(1).toPayload(),
        'fileName': '../file',
      }),
      throwsFormatException,
    );
    expect(
      () => manifest(GroupFileManifest.maxSize + 1),
      throwsFormatException,
    );
  });

  test('a reservation checks policy once per provider, never across calls', () {
    final scheduler = GroupFileScheduler(manifest(GroupFileManifest.maxSize));
    final pieces = Iterable<int>.generate(512);
    scheduler.updateProvider('a', pieces, lan: true);
    scheduler.updateProvider('b', pieces, lan: true);
    var checks = 0;
    var permitted = 'a';
    bool allowed(String peer, bool lan) {
      checks++;
      return peer == permitted;
    }

    final now = DateTime.utc(2026);
    final first = scheduler.reserve(now, allowed: allowed);
    expect(first.map((r) => r.peer), List.filled(4, 'a'));
    expect(checks, 2);
    permitted = 'b';
    expect(scheduler.stillAllowed(first.first, allowed), isFalse);
    checks = 0;
    final next = scheduler.reserve(now, allowed: allowed);
    expect(next.map((r) => r.peer), List.filled(4, 'b'));
    expect(checks, 2);
    expect(scheduler.markDurable(first.first), isFalse);
  });

  test('bounded scarce-first reservations and unique durable progress', () {
    final scheduler = GroupFileScheduler(
      manifest(8 * GroupFileManifest.pieceSize),
    );
    scheduler.updateProvider('a', [0, 1, 2, 3, 4, 5, 6, 7], lan: true);
    scheduler.updateProvider('b', [0, 1, 2, 3, 4, 5, 6], lan: true);
    scheduler.updateProvider('c', [0, 1, 2, 3, 4, 5, 6], lan: true);
    scheduler.updateProvider('d', [0, 1, 2, 3, 4, 5, 6], lan: true);
    final requests = scheduler.reserve(
      DateTime.utc(2026),
      allowed: (_, _) => true,
    );
    expect(requests.length, 4);
    expect(requests.map((request) => request.piece), [7, 0, 1, 2]);
    expect(requests.map((r) => r.peer).toSet().length, lessThanOrEqualTo(3));
    expect(
      scheduler.reserve(DateTime.utc(2026), allowed: (_, _) => true),
      isEmpty,
    );
    expect(scheduler.markDurable(requests.first), isTrue);
    expect(scheduler.markDurable(requests.first), isFalse);
    expect(scheduler.verifiedBytes, GroupFileManifest.pieceSize);
  });

  test(
    'stalls release reservations, late replies cannot complete replacements',
    () {
      final scheduler = GroupFileScheduler(manifest(1));
      scheduler.updateProvider('lan', [0], lan: true);
      scheduler.updateProvider('online', [0], lan: false);
      final now = DateTime.utc(2026);
      final first = scheduler.reserve(now, allowed: (_, _) => true).single;
      expect(first.peer, 'lan');
      final replacement = scheduler
          .reserve(
            now.add(const Duration(seconds: 16)),
            allowed: (_, _) => true,
          )
          .single;
      expect(replacement.peer, 'online');
      expect(scheduler.markDurable(first), isFalse);
      scheduler.removeProvider('online');
      expect(scheduler.reserve(now, allowed: (_, _) => true), isEmpty);
      scheduler.updateProvider('returned', [0], lan: false);
      expect(scheduler.reserve(now, allowed: (_, lan) => lan), isEmpty);
      scheduler.restoreVerified([0, 0]);
      expect(scheduler.complete, isTrue);
      expect(scheduler.verifiedBytes, 1);
    },
  );

  for (final pauseAfter in [false, true]) {
    test(
      pauseAfter
          ? 'a pause during local recovery holds'
          : 'a resume during local recovery downloads after it',
      () async {
        final root = await Directory.systemTemp.createTemp('group-recover-');
        try {
          final first = Uint8List(GroupFileManifest.pieceSize)..[0] = 7;
          final source = await File('${root.path}/source').writeAsBytes(first);
          final description = await hashGroupFile(
            path: source.path,
            fileName: 'data.bin',
            mimeType: 'application/octet-stream',
          );
          final provider = GroupFileStore(
            root: Directory('${root.path}/a'),
            manifest: description,
          );
          await provider.writePiece(0, first);
          final sharing = GroupFileProvider(
            store: provider,
            authorize: (_) async => true,
            persistSharing: (_) async {},
            sharing: true,
          );
          var fetched = 0;
          final download = GroupFileDownload(
            store: GroupFileStore(
              root: Directory('${root.path}/r'),
              manifest: description,
            ),
            allowed: (_, _) => true,
            authorize: (_) async => true,
            fetch: (request) async {
              fetched++;
              return (await sharing.readPiece('r', request.piece))!;
            },
          );
          download.scheduler.updateProvider(
            'a',
            await sharing.availability('r'),
            lan: true,
          );
          final recovering = download.recoverLocal();
          final resumed = download.resume();
          if (pauseAfter) download.pause();
          await recovering;
          await resumed;
          if (pauseAfter) {
            expect(fetched, 0);
            expect(download.state, GroupFileDownloadState.paused);
          } else {
            expect(fetched, 1);
            expect(download.state, GroupFileDownloadState.complete);
          }
        } finally {
          await root.delete(recursive: true);
        }
      },
    );
  }

  test(
    'the write queue takes a download window and its hedged pieces',
    () async {
      final root = await Directory.systemTemp.createTemp('group-queue-');
      try {
        final bytes = Uint8List.fromList([9]);
        final hash = sha256.convert(bytes).toString();
        final store = GroupFileStore(
          root: root,
          manifest: GroupFileManifest(
            fileName: 'data',
            mimeType: 'application/octet-stream',
            sizeBytes: 1,
            fileHash: hash,
            pieceHashes: [hash],
          ),
        );
        // Six at once (four pieces and two hedges) are taken.
        final writes = [for (var i = 0; i < 6; i++) store.writePiece(0, bytes)];
        await Future.wait(writes);
        // A flood beyond the cap is refused.
        final flood = [
          for (var i = 0; i < GroupFileStore.maxQueuedWrites + 3; i++)
            store.writePiece(0, bytes).then((_) => true, onError: (_) => false),
        ];
        expect((await Future.wait(flood)).where((ok) => !ok), isNotEmpty);
      } finally {
        await root.delete(recursive: true);
      }
    },
  );
}
