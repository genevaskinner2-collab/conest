part of 'messenger_controller_test.dart';

class _AlbumVault extends _MemoryVaultStore {
  var requireSavedIndex = false;

  @override
  bool get enableSavedDeletionTrial => requireSavedIndex;
}

void _registerConversationCacheControllerTests() {
  for (final scenario in [
    'caption',
    'empty',
    'group twin',
    'duplicate ID',
    'duplicate empty',
    'settled',
    'reused file ID',
    'replacement',
    'wrong author',
  ]) {
    test(
      'a restored file cancellation preserves $scenario ownership',
      () async {
        final vault = _MemoryVaultStore();
        final relay = _FakeRelayClient();
        final first = await _createController(
          relayClient: relay,
          displayName: 'Receiver',
          vaultStore: vault,
        );
        final sender = await _createController(
          relayClient: relay,
          displayName: 'Sender',
        );
        addTearDown(sender.dispose);
        await _pairControllers(first, sender);
        await first.saveForUpdate();
        final me = first.identity!.deviceId;
        final peer = sender.identity!;
        final id = peer.deviceId;
        final crypto = CryptoService(identityProvider: () => peer);
        final conversation = crypto.conversationIdFor(me);
        first.dispose();
        final at = DateTime.now().toUtc();
        AttachmentDescriptor file(String key, int byte) => AttachmentDescriptor(
          id: key,
          fileName: '$key.bin',
          mimeType: 'application/octet-stream',
          sizeBytes: 3,
          chunkSize: 128 * 1024,
          chunkCount: 1,
          chunkHashes: const [],
          fileHashBase64: base64Encode(List<int>.filled(32, byte)),
          encryptionKeyBase64: base64Encode(List<int>.filled(32, byte + 1)),
          noncePrefixBase64: base64Encode(List<int>.filled(16, byte + 2)),
          createdAt: at,
        );
        final offered = file('incoming-file', 7);
        final other = file('later-file', 17);
        const parent = 'shared-parent';
        const tag = 'incoming-album';
        final captioned = [
          'caption',
          'group twin',
          'duplicate ID',
        ].contains(scenario);
        final primary = ChatMessage(
          id: parent,
          conversationId: conversation,
          senderDeviceId: scenario == 'wrong author' ? 'different-author' : id,
          recipientDeviceId: me,
          body: captioned ? 'the caption' : '',
          outbound: false,
          state: scenario == 'settled'
              ? DeliveryState.delivered
              : DeliveryState.pending,
          createdAt: at,
          attachment: scenario == 'replacement'
              ? other
              : scenario == 'reused file ID'
              ? file(offered.id, 23)
              : AttachmentDescriptor.fromJson(offered.toJson()),
          albumId: tag,
        );
        final twin = primary.copyWith(body: 'other', attachment: other);
        vault._snapshot = vault._snapshot.copyWith(
          conversations: [
            if (scenario == 'group twin')
              ConversationRecord(
                id: id,
                peerDeviceId: id,
                kind: ConversationKind.group,
                messages: [twin],
              ),
            ConversationRecord(
              id: conversation,
              peerDeviceId: id,
              kind: ConversationKind.direct,
              messages: [primary, if (scenario.startsWith('duplicate')) twin],
            ),
          ],
          transferSessions: [
            TransferSession(
              id: offered.id,
              attachment: offered,
              peerDeviceIds: [id],
              state: TransferState.pending,
              completedChunks: const [],
              createdAt: at,
              updatedAt: at,
              direction: TransferDirection.inbound,
              messageId: parent,
              sourceKind: TransferSourceKind.partialFile,
            ),
          ],
        );
        final receiver = await _createController(
          relayClient: relay,
          displayName: 'Receiver',
          vaultStore: vault,
          createIdentity: false,
        );
        addTearDown(receiver.dispose);
        expect(receiver.attachmentAwaitingAcceptance(offered.id), isTrue);
        final cancel = await crypto.encryptPayloadEnvelope(
          kind: 'attachment_cancel',
          messageId: 'cancel-on-restore',
          conversationId: conversation,
          senderDeviceId: id,
          senderAccountId: peer.accountId,
          recipientDeviceId: me,
          contact: sender.contacts.single,
          plaintext: jsonEncode({'attachmentId': offered.id}),
        );
        await receiver.processEnvelopesForTesting([
          cancel,
        ], failOnProcessingError: true);
        await receiver.saveForUpdate();
        expect(
          vault._snapshot.transferSessions.where((s) => s.id == offered.id),
          isEmpty,
        );
        final chats = vault._snapshot.conversations;
        final direct = chats.singleWhere(
          (c) => c.kind == ConversationKind.direct && c.peerDeviceId == id,
        );
        if (scenario == 'group twin') {
          final group = chats.singleWhere(
            (c) => c.kind == ConversationKind.group && c.id == id,
          );
          expect(group.messages.single.attachment?.id, other.id);
        }
        if (scenario.startsWith('duplicate')) {
          expect(
            direct.messages
                .singleWhere((m) => m.body == 'other')
                .attachment
                ?.id,
            other.id,
          );
        }
        if (scenario == 'empty') {
          expect(direct.messages, isEmpty);
        } else if (scenario == 'duplicate empty') {
          expect(direct.messages.single.body, 'other');
        } else if (captioned) {
          final text = direct.messages.singleWhere(
            (m) => m.body == 'the caption',
          );
          expect(text.attachment, isNull);
          expect(text.albumId, isNull);
        } else {
          expect(direct.messages.single.attachment?.id, primary.attachment!.id);
          expect(
            direct.messages.single.attachment?.fileHashBase64,
            primary.attachment!.fileHashBase64,
          );
          expect(direct.messages.single.state, primary.state);
        }
      },
    );
  }

  test('saved album validates the displayed run before any deletion', () async {
    final vault = _AlbumVault();
    final alice = await _createController(
      relayClient: _FakeRelayClient(),
      vaultStore: vault,
      displayName: 'Alice',
    );
    addTearDown(alice.dispose);
    final saved = alice.savedMessagesContact!;
    const tag = 'saved-files';
    for (var i = 0; i < 3; i++) {
      if (i == 2) await alice.sendMessage(contact: saved, body: 'separate run');
      await alice.sendAttachment(
        contact: saved,
        bytes: Uint8List.fromList([1, 2, i]),
        fileName: 'kept-$i.bin',
        albumId: tag,
      );
    }
    List<ChatMessage> files() => [
      for (final m in alice.messagesFor(saved.deviceId))
        if (m.albumId == tag) m,
    ];
    final before = files();
    expect(before, hasLength(3));
    final selected = AlbumSelection(
      alice,
      chatId: saved.deviceId,
      group: false,
      members: before.take(2).toList(),
    );
    // This memory fixture has no authenticated Saved deletion index.
    vault.requireSavedIndex = true;
    await alice.cancelAlbum(tag, selection: selected);
    expect(files(), before);
    await expectLater(
      alice.deleteAlbum(tag, selection: selected),
      throwsA(isA<SavedRecoveryRequired>()),
    );
    expect(files(), before);
    for (final m in before) {
      expect(alice.attachmentAvailableLocally(m.attachment!.id), isTrue);
    }
    vault.requireSavedIndex = false;
    await alice.deleteAlbum(tag, selection: selected);
    expect(files().map((m) => m.id), [before.last.id]);
    expect(
      alice.attachmentAvailableLocally(before.last.attachment!.id),
      isTrue,
    );
  });

  for (final action in ['delete', 'cancel']) {
    test('album $action cannot use a tag shared by two chats', () async {
      final relay = _FakeRelayClient();
      Future<MessengerController> create(String name) async {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
        );
        addTearDown(controller.dispose);
        return controller;
      }

      final alice = await create('Alice');
      final bob = await create('Bob');
      final carla = await create('Carla');
      await _pairControllers(alice, bob);
      await _pairControllers(alice, carla);
      const album = 'shared-album-tag';
      relay.shouldFailStore = (_, _, _, _, envelope) =>
          envelope.kind == 'attachment_offer';
      final first = bob.identity!.deviceId;
      final second = carla.identity!.deviceId;
      for (final contact in alice.contacts) {
        for (var i = 0; i < 2; i++) {
          await alice.sendAttachment(
            contact: contact,
            bytes: Uint8List.fromList([i, 1, 2]),
            fileName: 'file-$i.bin',
            albumId: album,
          );
        }
      }
      List<ChatMessage> members(String chat) =>
          alice.messagesFor(chat).where((m) => m.albumId == album).toList();
      final selected = members(first);
      final untouched = members(second);
      expect(selected, hasLength(2));
      expect(untouched, hasLength(2));
      List<String> live(String chat) => [
        for (final row in members(chat))
          if (row.state.awaitsRecipientAck) row.id,
      ];
      expect(live(first), hasLength(2));
      expect(live(second), hasLength(2));
      // Legacy callers cannot distinguish these two albums.
      if (action == 'delete') {
        await alice.deleteAlbum(album);
      } else {
        await alice.cancelAlbum(album);
      }
      expect(live(first), selected.map((m) => m.id));
      expect(live(second), untouched.map((m) => m.id));

      AlbumSelection scope(
        List<ChatMessage> rows, {
        MessengerController? owner,
      }) => AlbumSelection(
        owner ?? alice,
        chatId: first,
        group: false,
        members: rows,
      );
      Future<void> apply(AlbumSelection selection) => action == 'delete'
          ? alice.deleteAlbum(album, selection: selection)
          : alice.cancelAlbum(album, selection: selection);

      // A stale final member must invalidate the entire request before the
      // first deletion. A selector obtained from a different owner is inert.
      await apply(scope([selected.first, untouched.last]));
      await apply(scope([selected.first, selected.first]));
      await apply(scope(selected, owner: bob));
      expect(live(first), selected.map((m) => m.id));
      expect(live(second), untouched.map((m) => m.id));
      final displayed = List<ChatMessage>.of(selected);
      final selection = scope(displayed);
      displayed.clear();

      // A new run can use the same tag before the menu result arrives.
      final peer = alice.contacts.singleWhere((c) => c.deviceId == first);
      await alice.sendMessage(contact: peer, body: 'separate run');
      await alice.sendAttachment(
        contact: peer,
        bytes: Uint8List.fromList([7, 8, 9]),
        fileName: 'later.bin',
        albumId: album,
      );
      final later = members(first).last.id;
      expect(live(first), hasLength(3));
      await apply(selection);
      expect(live(first), [later]);
      expect(live(second), untouched.map((m) => m.id));
      if (action == 'delete') {
        expect(members(first).map((m) => m.id), [later]);
      }
    });
  }

  for (final change in [
    'delete',
    'contact removal',
    'occupied ID',
    'automatic disabled',
    'smaller file limit',
    'exact file limit',
    'roaming',
    'none',
  ]) {
    test('an attachment storage check revalidates $change', () async {
      final relay = _FakeRelayClient();
      final vault = _MemoryVaultStore();
      const room = StorageCapacity(freeBytes: 800000, totalBytes: 1000000);
      final started = Completer<void>();
      final resume = Completer<StorageCapacity>();
      var hold = false;
      final root = _tempDirRemovedAfterTest('conest_direct_offer_');
      final receiver = await _createController(
        relayClient: relay,
        vaultStore: vault,
        displayName: 'Receiver',
        attachmentRootProvider: () async => root,
        storageCapacityProvider: (_) async {
          if (!hold) return room;
          hold = false;
          started.complete();
          return resume.future;
        },
      );
      final sender = await _createController(
        relayClient: relay,
        displayName: 'Sender',
      );
      addTearDown(receiver.dispose);
      addTearDown(sender.dispose);
      await _pairControllers(receiver, sender);
      final me = receiver.identity!.deviceId;
      final peer = sender.identity!;
      final crypto = CryptoService(identityProvider: () => peer);
      const id = 'checking-storage';
      final file = AttachmentDescriptor(
        id: 'temporary-offer',
        fileName: 'test.bin',
        mimeType: 'application/octet-stream',
        sizeBytes: 3,
        chunkSize: 128 * 1024,
        chunkCount: 1,
        chunkHashes: const [],
        fileHashBase64: base64Encode(List<int>.filled(32, 7)),
        encryptionKeyBase64: base64Encode(List<int>.filled(32, 8)),
        noncePrefixBase64: base64Encode(List<int>.filled(16, 9)),
        createdAt: DateTime.now().toUtc(),
      );
      if (change == 'occupied ID') {
        await receiver.sendMessage(
          contact: receiver.contacts.single,
          body: 'local text',
          outgoingMessageId: id,
        );
      }
      Future<RelayEnvelope> offer(String request) =>
          crypto.encryptPayloadEnvelope(
            kind: 'attachment_offer',
            messageId: request,
            conversationId: crypto.conversationIdFor(me),
            senderDeviceId: peer.deviceId,
            senderAccountId: peer.accountId,
            recipientDeviceId: me,
            contact: sender.contacts.single,
            plaintext: jsonEncode({
              'descriptor': file.toJson(),
              'parentMessageId': id,
              'caption': 'incoming file',
              'albumId': 'one-album',
            }),
          );
      final envelope = await offer('offer-with-storage-delay');
      hold = true;
      final delivery = receiver.processEnvelopesForTesting([
        envelope,
      ], failOnProcessingError: true);
      try {
        await started.future.timeout(const Duration(seconds: 3));
        final incoming = receiver.messageForAttachment(file.id)!;
        expect(incoming.body, 'incoming file');
        expect(incoming.albumId, 'one-album');
        if (change == 'occupied ID') {
          expect(incoming.id, isNot(id));
          expect(
            receiver
                .messagesFor(peer.deviceId)
                .singleWhere((m) => m.id == id)
                .body,
            'local text',
          );
        } else {
          expect(incoming.id, id);
        }
        if (change == 'delete') {
          await receiver.deleteMessage(
            contact: receiver.contacts.single,
            messageId: id,
          );
        } else if (change == 'contact removal') {
          await receiver.removeContact(peer.deviceId, notifyPeer: false);
        } else if (change == 'automatic disabled') {
          await receiver.updateAutomaticDownloads(
            AutomaticDownloads.desktop.withEnabled(false),
          );
        } else if (change == 'smaller file limit' ||
            change == 'exact file limit') {
          await receiver.updateAutomaticDownloads(
            AutomaticDownloads.desktop.withLimit(
              DownloadCategory.file,
              change == 'smaller file limit' ? 2 : 3,
              group: false,
            ),
          );
        } else if (change == 'roaming') {
          receiver.onConnectivityChanged(interfaceLabel: 'roaming');
        }
      } finally {
        if (!resume.isCompleted) resume.complete(room);
        await delivery;
      }
      if (change == 'delete') {
        // A newly encrypted retry carries a fresh envelope ID and the
        // same file parent. It must not recreate the deleted message.
        await receiver.processEnvelopesForTesting([
          await offer('retry-after-deletion'),
        ], failOnProcessingError: true);
        expect(receiver.messageForAttachment(file.id), isNull);
      }
      await receiver.saveForUpdate();
      final active =
          change == 'none' ||
          change == 'occupied ID' ||
          change == 'exact file limit';
      final manual =
          change == 'automatic disabled' ||
          change == 'smaller file limit' ||
          change == 'roaming';
      expect(
        vault._snapshot.transferSessions.any((s) => s.id == file.id),
        active || manual,
      );
      expect(
        receiver.transferSnapshots.any((s) => s.id == file.id),
        active || manual,
      );
      Iterable<File> partials() => root
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.part'));
      expect(partials(), hasLength(active ? 1 : 0));
      if (manual) {
        final saved = vault._snapshot.transferSessions.singleWhere(
          (s) => s.id == file.id,
        );
        expect(saved.state, TransferState.pending);
        expect(saved.relativePath, isEmpty);
        expect(saved.automaticAdmission, isFalse);
        expect(receiver.attachmentAwaitingAcceptance(file.id), isTrue);
        await receiver.acceptIncomingAttachment(file.id);
        expect(receiver.attachmentAwaitingAcceptance(file.id), isFalse);
        expect(partials(), hasLength(1));
      }
    });
  }

  Future<({Directory root, _MemoryVaultStore vault, _FakeRelayClient relay})>
  seed(
    Map<String, String> hashes, {
    Map<String, String> prior = const {},
  }) async {
    final root = _tempDirRemovedAfterTest('conest_cache_aliases_');
    final vault = _MemoryVaultStore();
    final relay = _FakeRelayClient();
    final owner = await _createController(
      relayClient: relay,
      displayName: 'Owner',
      vaultStore: vault,
      attachmentRootProvider: () async => root,
    );
    await owner.flushPendingChanges();
    owner.dispose();
    final now = DateTime.now().toUtc();
    final messages = [
      for (final entry in hashes.entries)
        ChatMessage(
          id: 'm-${entry.key}',
          conversationId: 'peer',
          senderDeviceId: 'peer',
          recipientDeviceId: vault._snapshot.identity!.deviceId,
          body: '',
          state: DeliveryState.delivered,
          outbound: false,
          createdAt: now,
          attachment: AttachmentDescriptor(
            id: entry.key,
            fileName: '${entry.key}.bin',
            mimeType: 'application/octet-stream',
            sizeBytes: 100,
            chunkSize: 64,
            chunkHashes: const [],
            encryptionKeyBase64: '',
            fileHashBase64: entry.value,
            createdAt: now,
          ),
        ),
    ];
    vault._snapshot = vault._snapshot.copyWith(
      conversations: [
        ConversationRecord(
          id: 'peer',
          peerDeviceId: 'peer',
          kind: ConversationKind.direct,
          messages: messages,
        ),
      ],
      attachmentCacheReferences: [
        for (final entry in hashes.entries)
          AttachmentCacheReference(
            attachmentId: entry.key,
            fileHashBase64: prior[entry.key] ?? entry.value,
            lastAccessedAt: now,
          ),
      ],
    );
    return (root: root, vault: vault, relay: relay);
  }

  File cache(Directory root, String key) =>
      File(p.join(root.path, 'cache', attachmentStorageKey(key)));

  // The ten percent reserve is exactly one copy. Each startup may delete
  // one file under pressure and must stop as soon as the reserve is met.
  Future<MessengerController> restore(
    ({Directory root, _MemoryVaultStore vault, _FakeRelayClient relay}) source,
  ) => _createController(
    relayClient: source.relay,
    displayName: 'Owner',
    vaultStore: source.vault,
    createIdentity: false,
    attachmentRootProvider: () async => source.root,
    storageCapacityProvider: (_) async =>
        const StorageCapacity(freeBytes: 0, totalBytes: 1000),
  );

  test(
    'startup retires availability only after the last verified copy',
    () async {
      final source = await seed({'photo': 'shared'});
      final legacy = cache(source.root, 'photo');
      final managed = cache(source.root, 'sha256:shared');
      await legacy.writeAsBytes(Uint8List(100));
      await managed.writeAsBytes(Uint8List(100));
      final first = await restore(source);
      try {
        expect(await legacy.exists(), isNot(await managed.exists()));
        expect(first.attachmentAvailableLocally('photo'), isTrue);
        await first.flushPendingChanges();
      } finally {
        first.dispose();
      }

      final second = await restore(source);
      addTearDown(second.dispose);
      expect(await legacy.exists(), isFalse);
      expect(await managed.exists(), isFalse);
      expect(second.attachmentAvailableLocally('photo'), isFalse);
    },
  );

  test(
    'a stale cache reference cannot evict current or prior shared content',
    () async {
      final source = await seed(
        {'changed': 'replacement', 'current': 'replacement', 'previous': 'old'},
        prior: {'changed': 'old'},
      );
      final files = [
        for (final key in ['changed', 'sha256:replacement', 'sha256:old'])
          cache(source.root, key),
      ];
      for (final file in files) {
        await file.writeAsBytes(Uint8List(100));
      }
      final owner = await restore(source);
      addTearDown(owner.dispose);
      for (final file in files) {
        expect(await file.exists(), isTrue);
      }
      for (final id in ['changed', 'current', 'previous']) {
        expect(owner.attachmentAvailableLocally(id), isTrue);
      }
    },
  );
}
