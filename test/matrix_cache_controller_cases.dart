part of 'messenger_controller_test.dart';

class _GatedMatrixCache extends MatrixRoomMedia {
  _GatedMatrixCache(MatrixRoomMedia original)
    : super(original.client, original.roomId, original.item);
  final waiting = Completer<void>();
  final proceed = Completer<void>();
  @override
  Future<File?> cachedOnly() async {
    if (!waiting.isCompleted) waiting.complete();
    await proceed.future;
    return super.cachedOnly();
  }
}

final class _PinnedMatrixPieces implements ProviderAccess {
  _PinnedMatrixPieces(this.recipientId, this.pieces);
  @override
  final String recipientId;
  final List<RetainedPiece> pieces;
  @override
  bool authenticates(ProviderDescriptor descriptor) =>
      pieces.any((piece) => identical(piece.descriptor, descriptor));
  @override
  bool allowsRetention(ProviderDescriptor descriptor) =>
      authenticates(descriptor);
  @override
  bool isMember(String groupId, String membershipId, String recipientId) =>
      false;
}

void registerMatrixCacheControllerCases() {
  Future<void Function()?> stage(_TrialTransfer f, {MatrixRoomMedia? media}) =>
      f.receiver.offerCachedMatrixFile(
        senderDeviceId: f.senderId,
        messageId: f.message.id,
        media: media ?? f.media,
        consent: () => f.consent,
      );

  group('M53 verified Matrix cache controller', () {
    test(
      'ordered sealed cache pieces retain their exact tail and position',
      () async {
        final original = Uint8List.fromList(
          List.generate(2 * 128 * 1024 + 3, (i) => i % 251),
        );
        final f = _TrialTransfer(bytes: original);
        await f.start(cachedOriginal: true);
        final file = f.message.attachment!;
        final header = AttachmentBlockHeader(file);
        final worker = AttachmentBlockWorker();
        addTearDown(worker.close);
        final client = f.receiver.matrixClient!;
        const room = _StoredPieceMedia.room;
        final pieces = <RetainedPiece>[];
        for (var index = 0; index < file.chunkCount; index++) {
          final start = index * file.chunkSize;
          final plain = Uint8List.sublistView(
            original,
            start,
            (start + file.chunkSize).clamp(0, original.length),
          );
          final sealed = await worker.encrypt(
            key: base64Decode(file.encryptionKeyBase64),
            nonce: header.nonce(index),
            aad: header.associatedData(index, plain.length),
            plaintext: plain,
          );
          final event = 'sealed-$index';
          client.timeline(room).appendAll([
            {
              'type': 'm.room.message',
              'event_id': event,
              'sender': '@peer:example.org',
              'origin_server_ts': 123 + index,
              'content': {
                'msgtype': 'm.file',
                'body': event,
                'url': 'mxc://example.org/$event',
              },
            },
          ]);
          final media = MatrixRoomMedia(
            client,
            room,
            client.timeline(room)[event]!,
          );
          f.api.bytes = Uint8List.fromList(sealed.ciphertext);
          await media.cached();
          final descriptor = ProviderDescriptor(
            providerId: 'matrix',
            transferId: file.id,
            objectId: event,
            recipientId: f.recipientId,
            length: sealed.ciphertext.length,
            digest: hashes.sha256.convert(sealed.ciphertext).toString(),
            expiresAtMs: DateTime.now()
                .add(const Duration(minutes: 5))
                .millisecondsSinceEpoch,
          );
          pieces.add(
            RetainedPiece(
              index: index,
              plainHashBase64: base64Encode(hashes.sha256.convert(plain).bytes),
              descriptor: descriptor,
              source: RetainedProviderSource.matrixCache(
                media: media,
                authenticatesMedia: (view, object) =>
                    identical(view, media) && identical(object, descriptor),
              ),
            ),
          );
        }
        final access = _PinnedMatrixPieces(f.recipientId, pieces);
        void Function()? stagePieces(List<RetainedPiece> selected) =>
            f.receiver.offerRetainedBlocks(
              senderDeviceId: f.senderId,
              messageId: f.message.id,
              pieces: selected,
              access: access,
              authenticatesPiece: (piece, hash) =>
                  hash == file.fileHashBase64 &&
                  identical(pieces[piece.index], piece),
            );
        expect(stagePieces(pieces.reversed.toList()), isNull);
        expect(stagePieces([pieces[0], pieces[0], pieces[2]]), isNull);
        expect(stagePieces(pieces), isNotNull);
        final sources = f.receiver.blockSourcesForTesting(f.id)!;
        await f.receiver.acceptIncomingAttachment(f.id);
        await _waitForIroh(() => f.receiver.attachmentAvailableLocally(f.id));
        expect(f.receiver.attachmentBytesFor(f.id), original);
        expect(sources.deliveredBy(const BlockSource.retained('matrix')), 3);
        expect(sources.hasRequests, isFalse);
        expect(f.requests, 0);
        expect(f.api.downloads, 4, reason: 'Only explicit fixture cache fills');
      },
    );

    test(
      'loaded cached choices reach the real review action without downloads',
      () async {
        final f = _TrialTransfer();
        await f.start(cachedOriginal: true);
        final review = f.receiver.reviewMatrixCopy(f.id)!;
        final commands = f.api.ops.length;
        final choices = await review.choices().toList();
        expect(choices, hasLength(1));
        expect(choices.single.available, isTrue);
        expect(f.api.ops.length, commands);
        expect(await review.download(choices.single), isTrue);
        review.close();
        await _waitForIroh(() => f.receiver.attachmentAvailableLocally(f.id));
        expect(f.receiver.attachmentBytesFor(f.id), f.bytes);
        expect(f.api.downloads, 1);
        expect(f.requests, 0);
      },
    );

    test('closing the review revokes its choice before admission', () async {
      final f = _TrialTransfer();
      await f.start(cachedOriginal: true);
      final review = f.receiver.reviewMatrixCopy(f.id)!;
      final choice = (await review.choices().toList()).single;
      review.close();
      expect(choice.available, isFalse);
      expect(await review.download(choice), isFalse);
      expect(f.receiver.attachmentAwaitingAcceptance(f.id), isTrue);
      expect(f.api.downloads, 1);
    });

    for (final change in ['room', 'login']) {
      test(
        '$change replacement retires the original cached selection',
        () async {
          final f = _TrialTransfer();
          await f.start(cachedOriginal: true);
          expect(await stage(f), isNotNull);
          final client = f.receiver.matrixClient!;
          if (change == 'room') {
            f.api.rooms = [];
            await client.refreshRooms();
            f.api.rooms = [
              {'roomId': _StoredPieceMedia.room, 'name': 'Room'},
            ];
            await client.refreshRooms();
          } else {
            await client.signOut();
            await client.signInWithPassword(
              homeserver: 'https://example.org',
              user: 'receiver',
              password: 'synthetic',
            );
            await client.refreshRooms();
          }
          expect(f.media.current, isFalse);
          await f.receiver.acceptIncomingAttachment(f.id);
          await _waitForIroh(() => f.requests > 0);
          expect(f.receiver.attachmentAvailableLocally(f.id), isFalse);
          expect(f.api.downloads, 1);
        },
      );
    }

    const source = BlockSource.retained('matrix');

    test(
      'a selected whole file uses normal block progress and completion',
      () async {
        final original = Uint8List.fromList(
          List.generate(2 * 128 * 1024 + 3, (i) => i % 251),
        );
        final f = _TrialTransfer(bytes: original);
        await f.start(cachedOriginal: true);
        expect(
          f.receiver.canReuseCachedMatrixFile(
            senderDeviceId: f.senderId,
            messageId: f.message.id,
          ),
          isTrue,
        );
        final sources = f.receiver.blockSourcesForTesting(f.id)!;
        final stale = (await stage(f))!;
        final live = (await stage(f))!;
        stale();
        expect(f.receiver.attachmentAwaitingAcceptance(f.id), isTrue);
        await f.receiver.acceptIncomingAttachment(f.id);
        await _waitForIroh(() => f.receiver.attachmentAvailableLocally(f.id));
        live();
        expect(f.receiver.attachmentBytesFor(f.id), original);
        expect(sources.deliveredBy(source), 3);
        expect(sources.hasRequests, isFalse);
        expect(f.requests, 0);
        expect(
          f.api.downloads,
          1,
          reason: 'Only the explicit fixture cache fill',
        );
        expect(await stage(f), isNull);
      },
    );

    test('a same-size different original cannot authorize plaintext', () async {
      final f = _TrialTransfer();
      await f.start(cachedOriginal: true);
      final cached = (await f.media.cachedOnly())!;
      await cached.writeAsBytes(
        Uint8List(f.bytes.length)..last = 5,
        flush: true,
      );
      expect(await stage(f), isNull);
      expect(f.receiver.attachmentAwaitingAcceptance(f.id), isTrue);
      expect(f.receiver.attachmentAvailableLocally(f.id), isFalse);
      expect(f.api.downloads, 1);
    });

    test('a disabled vault cannot enable local cache reuse', () async {
      final f = _TrialTransfer();
      await f.start(enabled: false, cachedOriginal: true);
      expect(await stage(f), isNull);
      expect(
        f.receiver.canReuseCachedMatrixFile(
          senderDeviceId: f.senderId,
          messageId: f.message.id,
        ),
        isFalse,
      );
    });

    for (final change in ['consent', 'cancel', 'pause', 'contact policy']) {
      test(
        '$change retires a verified selection before block delivery',
        () async {
          final f = _TrialTransfer();
          await f.start(cachedOriginal: true);
          final stop = (await stage(f))!;
          if (change == 'consent') {
            f.consent = false;
          } else if (change == 'cancel') {
            stop();
          } else if (change == 'pause') {
            await f.receiver.pauseAttachment(f.id);
            await f.receiver.resumeAttachment(f.id);
          } else {
            final before = f.receiver.contacts.single.routing;
            await f.receiver.updateContactRoutingPreferences(
              f.senderId,
              before.copyWith(
                contentRefusals: before.contentRefusals.withRefused(
                  TransportKind.matrix,
                  ContentClass.fileSmall,
                  true,
                ),
              ),
            );
            await f.receiver.updateContactRoutingPreferences(
              f.senderId,
              before,
            );
          }
          await f.receiver.acceptIncomingAttachment(f.id);
          await _waitForIroh(() => f.requests > 0);
          expect(f.receiver.attachmentAvailableLocally(f.id), isFalse);
          expect(
            f.receiver.blockSourcesForTesting(f.id)!.deliveredBy(source),
            0,
          );
          expect(f.api.downloads, 1);
        },
      );
    }

    test(
      'post-verification mutation falls back without marking the block',
      () async {
        final f = _TrialTransfer();
        await f.start(cachedOriginal: true);
        expect(await stage(f), isNotNull);
        final cached = (await f.media.cachedOnly())!;
        final changed = Uint8List.fromList(f.bytes)..[0] ^= 1;
        await cached.writeAsBytes(changed, flush: true);
        await f.receiver.acceptIncomingAttachment(f.id);
        await _waitForIroh(() => f.requests > 0);
        final sources = f.receiver.blockSourcesForTesting(f.id)!;
        expect(sources.deliveredBy(source), 0);
        expect(sources.inFlightOn(source), 0);
        expect(f.receiver.attachmentTransferProgress(f.id), 0);
        expect(f.receiver.attachmentAvailableLocally(f.id), isFalse);
      },
    );

    for (final change in ['policy', 'profile']) {
      test('$change while checking cannot publish a stale grant', () async {
        final f = _TrialTransfer();
        await f.start(cachedOriginal: true);
        final media = _GatedMatrixCache(f.media);
        addTearDown(() {
          if (!media.proceed.isCompleted) media.proceed.complete();
        });
        final checking = stage(f, media: media);
        await media.waiting.future.timeout(const Duration(seconds: 5));
        if (change == 'policy') {
          final before = f.receiver.contacts.single.routing;
          await f.receiver.updateContactRoutingPreferences(
            f.senderId,
            before.copyWith(
              contentRefusals: before.contentRefusals.withRefused(
                TransportKind.matrix,
                ContentClass.fileSmall,
                true,
              ),
            ),
          );
          await f.receiver.updateContactRoutingPreferences(f.senderId, before);
        } else {
          await f.receiver.resetIdentity();
        }
        media.proceed.complete();
        expect(await checking.timeout(const Duration(seconds: 5)), isNull);
        expect(f.api.downloads, 1);
      });
    }
  });
}
