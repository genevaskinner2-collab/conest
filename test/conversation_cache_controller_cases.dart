part of 'messenger_controller_test.dart';

void _registerConversationCacheControllerTests() {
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
