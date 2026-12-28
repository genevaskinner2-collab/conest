import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:conest/src/group_file_download.dart';
import 'package:conest/src/group_file_manifest.dart';
import 'package:conest/src/group_file_service.dart';
import 'package:conest/src/group_history_event.dart';
import 'package:conest/src/models.dart';
import 'package:conest/src/ui/bulk_attachment_state.dart';

void main() {
  for (final stop in ['close', 'pause', 'route withdrawal']) {
    test(
      'a $stop while a group piece is queued prevents publication',
      () async {
        final root = await Directory.systemTemp.createTemp('group-queue-stop-');
        addTearDown(() => root.delete(recursive: true));
        final bytes = Uint8List.fromList([7, 8, 9]);
        final digest = sha256.convert(bytes).toString();
        final event = await GroupHistoryEvent.sign(
          groupId: 'group',
          authorAccountId: 'author',
          authorDeviceId: 'sender',
          keyPair: await Ed25519().newKeyPair(),
          sequence: 1,
          previousEventId: null,
          lamport: 1,
          membershipId: 'a' * 64,
          kind: GroupEventKind.attachment,
          payload: GroupFileManifest(
            fileName: 'queued.bin',
            mimeType: 'application/octet-stream',
            sizeBytes: bytes.length,
            fileHash: digest,
            pieceHashes: [digest],
          ).toPayload(),
        );
        final sessions = <String, GroupFileSession>{};
        late GroupFileService receiver;
        var permitted = true;
        Future<void>? stopping;
        GroupFileService service(String name) => GroupFileService(
          root: Directory('${root.path}/$name'),
          authorizeEvent: (candidate) async => candidate == event,
          authorizePeer: (_, _) async => true,
          authorizeWrite: (_, _) async => () {
            // The first proof check precedes enqueue. Retire on the very
            // next turn, before the queued worker can publish the piece.
            stopping ??= Future.microtask(
              () async {
                if (stop == 'route withdrawal') {
                  permitted = false;
                } else if (stop == 'close') {
                  await receiver.close();
                } else {
                  await sessions['receiver']!.setPaused(true);
                }
              },
            );
            return true;
          },
          receiveAllowed: (_, _, _) => true,
          loadPreferences: (_) async => GroupFilePreference(
            groupId: event.groupId,
            eventId: event.eventId,
          ),
          savePreferences: (_, _) async {},
          sendEncrypted: (_, peer, _, frame) async {
            await sessions[peer]!.transport.receive(
              name,
              frame,
              ingressAllowed: () => permitted,
            );
          },
          cancelAndDrain: (_, _, _) async {},
        );
        final sender = service('sender');
        addTearDown(sender.close);
        receiver = service('receiver');
        addTearDown(receiver.close);
        final source = sessions['sender'] = await sender.register(event);
        final target = sessions['receiver'] = await receiver.register(event);
        final file = await File('${root.path}/source').writeAsBytes(bytes);
        await source.seedExisting(file.path);
        await target.discoverProvider('sender', lan: true);
        expect(stopping, isNotNull);
        await stopping;
        expect(target.download.verifiedBytes, 0);
        expect(await target.store.recover(), isEmpty);
        if (stop == 'pause') {
          expect(target.download.state, GroupFileDownloadState.paused);
          await target.setPaused(false);
          expect(target.download.state, GroupFileDownloadState.complete);
          expect(await target.download.completedFile!.readAsBytes(), bytes);
        }
      },
    );
  }

  test('silent members do not delay discovery of a newly seeded file', () async {
    final root = await Directory.systemTemp.createTemp('group-discovery-');
    final bytes = Uint8List.fromList([7, 8, 9]);
    final digest = sha256.convert(bytes).toString();
    final event = await GroupHistoryEvent.sign(
      groupId: 'group',
      authorAccountId: 'author',
      authorDeviceId: 'sender',
      keyPair: await Ed25519().newKeyPair(),
      sequence: 1,
      previousEventId: null,
      lamport: 1,
      membershipId: 'a' * 64,
      kind: GroupEventKind.attachment,
      payload: GroupFileManifest(
        fileName: 'data.bin',
        mimeType: 'application/octet-stream',
        sizeBytes: bytes.length,
        fileHash: digest,
        pieceHashes: [digest],
      ).toPayload(),
    );
    final sessions = <String, GroupFileSession>{};
    final silent = <String>[];
    GroupFileService service(String name) => GroupFileService(
      root: Directory('${root.path}/$name'),
      authorizeEvent: (candidate) async => candidate == event,
      authorizePeer: (_, _) async => true,
      receiveAllowed: (_, _, _) => true,
      loadPreferences: (_) async => GroupFilePreference(
        groupId: event.groupId,
        eventId: event.eventId,
      ),
      savePreferences: (_, _) async {},
      sendEncrypted: (_, peer, _, frame) async {
        final target = sessions[peer];
        if (target == null) {
          silent.add(peer);
          return;
        }
        await target.transport.receive(name, frame);
      },
      cancelAndDrain: (_, _, _) async {},
    );
    final sender = service('sender');
    final receiver = service('receiver');
    try {
      final source = sessions['sender'] = await sender.register(event);
      final target = sessions['receiver'] = await receiver.register(event);
      final errors = <Object>[];
      Future<void> discover() => target.discoverProviders(
        ['a', 'b', 'c', 'd', 'sender'],
        lanFor: (_) => true,
        onError: errors.add,
      ).timeout(const Duration(seconds: 3));
      await discover();
      expect(silent, ['a', 'b', 'c']);
      expect(target.download.state, GroupFileDownloadState.waiting);
      final staged = await File('${root.path}/source').writeAsBytes(bytes);
      await source.seedExisting(staged.path);
      await discover();
      expect(errors, isEmpty);
      expect(silent, ['a', 'b', 'c'], reason: 'One live probe per peer.');
      expect(await target.download.completedFile!.readAsBytes(), bytes);
    } finally {
      await sender.close();
      await receiver.close();
      await root.delete(recursive: true);
    }
  });

  test('signed identity has one store; discovery downloads and honors sharing', () async {
    final root = await Directory.systemTemp.createTemp('group-service-');
    final bytes = Uint8List.fromList([1, 2, 3]);
    final digest = sha256.convert(bytes).toString();
    final manifest = GroupFileManifest(
      fileName: 'sample.bin', mimeType: 'application/octet-stream',
      sizeBytes: bytes.length, fileHash: digest, pieceHashes: [digest],
    );
    final event = await GroupHistoryEvent.sign(
      groupId: 'group', authorAccountId: 'author', authorDeviceId: 'device',
      keyPair: await Ed25519().newKeyPair(), sequence: 1,
      previousEventId: null, lamport: 1, membershipId: 'a' * 64,
      kind: GroupEventKind.attachment, payload: manifest.toPayload(),
    );
    final sessions = <String, GroupFileSession>{};
    final saved = <String, GroupFilePreference>{};
    GroupFileService service(String name) => GroupFileService(
      root: Directory('${root.path}/$name'),
      authorizeEvent: (candidate) => candidate.verify(
        expectedGroupId: 'group', expectedAccountId: 'author',
        expectedDeviceId: 'device',
        expectedSigningKeyBase64: event.signingPublicKeyBase64,
      ),
      authorizePeer: (_, peer) async => peer == 'sender' || peer == 'receiver',
      receiveAllowed: (_, _, _) => true,
      loadPreferences: (_) async => GroupFilePreference(
        groupId: event.groupId, eventId: event.eventId,
      ),
      savePreferences: (_, value) async { saved[name] = value; },
      sendEncrypted: (_, peer, _, frame) async {
        await sessions[peer]!.transport.receive(name, frame);
      },
      cancelAndDrain: (_, _, _) async {},
    );
    final sender = service('sender');
    final receiver = service('receiver');
    try {
      sessions['sender'] = await sender.register(event);
      sessions['receiver'] = await receiver.register(event);
      final source = sessions['sender']!;
      final target = sessions['receiver']!;
      expect(identical(await receiver.register(event), target), isTrue);
      final staged = await File('${root.path}/source').writeAsBytes(bytes);
      final seeded = await source.seedExisting(staged.path);
      expect(source.download.state, GroupFileDownloadState.complete);
      expect(source.download.verifiedBytes, bytes.length);
      expect(await seeded.readAsBytes(), bytes);
      await source.setAccepted(true);
      expect(source.download.completedFile, same(seeded));
      await target.setPaused(true);
      await target.updateProvider('sender', [0], lan: true);
      expect(target.download.verifiedBytes, 0);
      final action = classifyGroupFile(
        cached: false,
        eligible: true,
        hasSession: true,
        failed: false,
        paused: target.preferences.paused,
      );
      expect(action, BulkGroupAction.resume);
      final wasAccepted = target.preferences.accepted;
      final wasSharing = target.preferences.sharing;
      if (action == BulkGroupAction.resume) await target.setPaused(false);
      expect(target.preferences.accepted, wasAccepted);
      expect(target.preferences.sharing, wasSharing);
      expect(target.download.state, GroupFileDownloadState.complete);
      expect(await target.download.completedFile!.readAsBytes(), bytes);
      final received = target.download.completedFile!;
      await target.updateProvider('sender', [0], lan: true);
      expect(target.download.completedFile, same(received));
      await source.evict();
      expect(source.download.completedFile, isNull);
      final reseeded = await source.seedExisting(staged.path);
      expect(await reseeded.readAsBytes(), bytes);
      expect(source.download.completedFile, same(reseeded));
      expect(saved['receiver']!.paused, isFalse);
      await source.setSharing(false);
      expect(await target.transport.queryAvailability('sender'), isEmpty);
      expect(await source.provider.readPiece('receiver', 0), isNull);
    } finally {
      await sender.close();
      await receiver.close();
      await root.delete(recursive: true);
    }
  });
}
