import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conest/src/group_file_download.dart';
import 'package:conest/src/group_file_manifest.dart';
import 'package:conest/src/group_file_provider.dart';
import 'package:conest/src/group_file_service.dart';
import 'package:conest/src/group_file_store.dart';
import 'package:conest/src/group_file_transport.dart';
import 'package:conest/src/group_history_event.dart';
import 'package:conest/src/group_membership_history.dart';
import 'package:conest/src/models.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/group_accounts_fixture.dart';

class _HeldAssembly extends GroupFileStore {
  _HeldAssembly({required super.root, required super.manifest});
  final saved = Completer<void>();
  final release = Completer<void>();

  @override
  Future<File> assemble() async {
    final copy = await super.assemble();
    if (!saved.isCompleted) saved.complete();
    await release.future;
    return copy;
  }
}

Uint8List _query(String eventId, String type) {
  final metadata = utf8.encode(
    jsonEncode({
      'version': 1,
      'type': type,
      'groupId': 'group',
      'eventId': eventId,
      'requestId': 'a' * 32,
      if (type == 'piece_request') 'piece': 0,
    }),
  );
  final frame = Uint8List(metadata.length + 4)..setAll(4, metadata);
  ByteData.sublistView(frame).setUint32(0, metadata.length);
  return frame;
}

void _withheld(GroupFileDownload download) {
  expect(download.completedFile, isNull);
  expect(download.state, GroupFileDownloadState.waiting);
}

void main() {
  final bytes = Uint8List.fromList([7, 11, 12, 14]);
  final digest = sha256.convert(bytes).toString();
  final manifest = GroupFileManifest(
    fileName: 'fixture.bin',
    mimeType: 'application/octet-stream',
    sizeBytes: bytes.length,
    pieceHashes: [digest],
    fileHash: digest,
  );
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('group-recipient-');
    addTearDown(() => root.delete(recursive: true));
  });

  test(
    'M53 a replaced admission cannot publish an assembled group file',
    () async {
      final store = _HeldAssembly(root: root, manifest: manifest);
      var admission = Object();
      var reads = 0;
      var receipts = 0;
      late GroupFileDownload download;
      download = GroupFileDownload(
        store: store,
        fetch: (_) async {
          reads++;
          return bytes;
        },
        authorize: (_) async => true,
        allowed: (_, _) => true,
        authorizeCompletion: () async {
          final captured = admission;
          return () => identical(captured, admission);
        },
        onChanged: () {
          if (download.confirmingRecipient) receipts++;
        },
      );
      download.scheduler.updateProvider('sender', [0], lan: true);
      final first = download.resume();
      try {
        await store.saved.future.timeout(const Duration(seconds: 5));
        // The same recipient was removed and readmitted under a new grant.
        admission = Object();
      } finally {
        store.release.complete();
      }
      await first;
      _withheld(download);
      expect(await store.recover(), {0});
      expect(download.verifiedBytes, bytes.length);
      expect(receipts, 0);
      await download.resume();
      await download.resume();
      expect(reads, 1);
      expect(receipts, 1);
      expect(download.confirmingRecipient, isFalse);
      expect(await download.completedFile!.readAsBytes(), bytes);
    },
  );

  test(
    'M53 interrupted group recovery retries only the missing signed tail',
    () async {
      final content = Uint8List(GroupFileManifest.pieceSize + 7)..last = 29;
      final path = await File('${root.path}/full').writeAsBytes(content);
      final description = await hashGroupFile(
        path: path.path,
        fileName: 'partial.bin',
        mimeType: manifest.mimeType,
      );
      final store = GroupFileStore(root: root, manifest: description);
      await store.writePiece(
        0,
        Uint8List.sublistView(content, 0, GroupFileManifest.pieceSize),
      );
      final fetched = <int>[];
      var permitted = false;
      GroupFileDownload reopen() => GroupFileDownload(
        store: GroupFileStore(root: root, manifest: description),
        fetch: (request) async {
          fetched.add(request.piece);
          return Uint8List.sublistView(content, GroupFileManifest.pieceSize);
        },
        authorize: (_) async => true,
        allowed: (_, _) => true,
        authorizeCompletion: () async => permitted ? () => permitted : null,
      );
      final partial = reopen();
      partial.scheduler.updateProvider('sender', [0, 1], lan: true);
      await partial.resume();
      expect(fetched, [1]);
      _withheld(partial);
      expect(await store.recover(), {0, 1});
      final restored = reopen();
      expect(await restored.recoverLocal(), isFalse);
      _withheld(restored);
      permitted = true;
      expect(await restored.recoverLocal(), isTrue);
      expect(fetched, [1]);
      final hash = await sha256.bind(restored.completedFile!.openRead()).first;
      expect(hash.toString(), description.fileHash);
    },
  );

  test(
    'M53 a shared signed copy grants each group recipient separately',
    () async {
      final fixture = GroupFixture();
      final sender = await TestDevice.create('sender', 'owner');
      final laptop = await TestDevice.create('laptop', 'laptop-account');
      final phone = await TestDevice.create('phone', 'phone-account');
      final history = fixture.history(owner: sender);
      final members = await fixture.record(
        owner: sender,
        author: sender,
        deviceOnly: [laptop, phone],
      );
      expect(await history.import(members), GroupMembershipImport.accepted);
      final event = await fixture.sign(
        author: sender,
        membershipId: members.id,
        kind: GroupEventKind.attachment,
        payload: manifest.toPayload(),
      );
      final gate = Completer<void>();
      final reached = Completer<void>();
      var requests = 0;
      final service = GroupFileService(
        root: root,
        authorizeEvent: (candidate) async => candidate == event,
        authorizePeer: (_, peer) async => history.activeInEveryHead(peer),
        authorizeRecipient: (candidate, peer) async {
          final grant = history.current!.id;
          final target = peer ?? sender.id;
          if (!await history.canForward(
            candidate,
            carrierDeviceId: sender.id,
            recipientDeviceId: target,
          )) {
            return null;
          }
          if (target == phone.id) {
            requests++;
            if (!reached.isCompleted) reached.complete();
            await gate.future;
          }
          return () => history.current!.id == grant;
        },
        receiveAllowed: (_, _, _) => true,
        loadPreferences: (_) async =>
            GroupFilePreference(groupId: event.groupId, eventId: event.eventId),
        savePreferences: (_, _) async {},
        sendEncrypted: (_, _, _, _) async =>
            fail('local access started a network operation'),
        cancelAndDrain: (_, _, _) async {},
      );
      addTearDown(service.close);
      final session = await service.register(event);
      final staged = await File('${root.path}/source').writeAsBytes(bytes);
      await session.seedExisting(staged.path);
      expect(await session.provider.readPiece(laptop.id, 0), bytes);
      final reads = List.generate(
        4,
        (_) => session.provider.readPiece(phone.id, 0),
      );
      try {
        await reached.future.timeout(const Duration(seconds: 5));
        await expectLater(
          session.provider.readPiece(phone.id, 0),
          throwsStateError,
        );
        final revoked = await fixture.record(
          owner: sender,
          author: sender,
          deviceOnly: [laptop],
          parents: [members],
          removed: [phone.id],
        );
        expect(await history.import(revoked), GroupMembershipImport.accepted);
      } finally {
        gate.complete();
      }
      expect(await Future.wait(reads), everyElement(isNull));
      expect(requests, 1);
      expect(await session.provider.availability(phone.id), isEmpty);
      expect(await session.provider.readPiece(laptop.id, 0), bytes);
      expect(await session.provider.availability(laptop.id), {0});
      expect(await session.store.recover(), {0});
    },
  );

  for (final listing in [false, true]) {
    final kind = listing ? 'availability' : 'piece';
    test(
      'M53 withdrawing sharing during the last $kind check retires that read',
      () async {
        final store = GroupFileStore(root: root, manifest: manifest);
        await store.writePiece(0, bytes);
        var checks = 0;
        final gate = Completer<void>();
        final reached = Completer<void>();
        final provider = GroupFileProvider(
          store: store,
          sharing: true,
          authorize: (_) async {
            if (++checks == 2) {
              reached.complete();
              await gate.future;
            }
            return true;
          },
          persistSharing: (_) async {},
        );
        final requested = listing
            ? provider.availability('peer')
            : provider.readPiece('peer', 0);
        try {
          await reached.future.timeout(const Duration(seconds: 5));
          await provider.setSharing(false);
          await provider.setSharing(true);
        } finally {
          gate.complete();
        }
        expect(await requested, listing ? isEmpty : isNull);
        expect(await provider.readPiece('peer', 0), bytes);
      },
    );

    test(
      'M53 $kind replies retain the exact sharing grant through transport waits',
      () async {
        final store = GroupFileStore(root: root, manifest: manifest);
        final provider = GroupFileProvider(
          store: store,
          sharing: true,
          authorize: (_) async => true,
          persistSharing: (_) async {},
        );
        final gate = Completer<void>();
        final reached = Completer<void>();
        var observed = false;
        final replies = <Uint8List>[];
        final transport = GroupFileTransport(
          groupId: 'group',
          eventId: digest,
          sharingPermit: provider.sharingPermit,
          authorized: (_) async {
            if (observed && !reached.isCompleted) {
              reached.complete();
              await gate.future;
            }
            return true;
          },
          availablePieces: (_) async {
            observed = true;
            return {0};
          },
          readPiece: (_, _) async {
            observed = true;
            return bytes;
          },
          sendEncrypted: (_, _, frame) async => replies.add(frame),
          cancelAndDrain: (_, _) async {},
        );
        addTearDown(transport.close);
        final query = _query(digest, '${kind}_request');
        final reply = transport.receive('peer', query);
        try {
          await reached.future.timeout(const Duration(seconds: 5));
          await provider.setSharing(false);
          await provider.setSharing(true);
        } finally {
          gate.complete();
        }
        expect(await reply, isTrue);
        final first = replies.single;
        final header =
            jsonDecode(utf8.decode(first.sublist(4))) as Map<String, dynamic>;
        if (listing) {
          expect(header['pieces'], isEmpty);
        } else {
          expect(header['type'], 'unavailable');
        }
        expect(transport.replyPermit(first), isNull);
        expect(await transport.receive('peer', query), isTrue);
        final live = transport.replyPermit(replies.last)!;
        expect(live(), isTrue);
        await provider.setSharing(false);
        await provider.setSharing(true);
        expect(live(), isFalse);
      },
    );
  }
}
