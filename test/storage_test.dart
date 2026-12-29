import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:conest/src/app_storage.dart';
import 'package:conest/src/models.dart';
import 'package:conest/src/ratchet.dart';
import 'package:conest/src/storage.dart';
import 'package:conest/src/vault_envelope.dart';
import 'package:conest/src/sync/sync_prefs.dart';

class _HeldClearKey extends FileVaultKeyProvider {
  _HeldClearKey({required super.fileProvider});
  final clearing = Completer<void>();
  final resume = Completer<void>();

  @override
  Future<void> clear() async {
    clearing.complete();
    await resume.future;
    await super.clear();
  }
}

void main() {
  test('a directory still being written to is deleted after retries', () async {
    final root = await Directory.systemTemp.createTemp('conest-delete-');
    final busy = Directory(p.join(root.path, 'tor'));
    await Directory(
      p.join(busy.path, 'state', 'keystore'),
    ).create(recursive: true);
    // Like Tor shutting down: files keep appearing for a moment.
    var writing = true;
    final writer = () async {
      var count = 0;
      while (writing) {
        try {
          await File(
            p.join(busy.path, 'state', 'keystore', 'k${count++}'),
          ).create(recursive: true);
        } on FileSystemException {
          // The directory went away under us.
        }
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }();
    Future<void>.delayed(
      const Duration(milliseconds: 300),
      () => writing = false,
    );
    await deleteDirectoryWithRetries(
      busy,
      pause: const Duration(milliseconds: 100),
    );
    await writer;
    // A last file written after deletion is cleaned up by a final pass.
    await deleteDirectoryWithRetries(busy);
    expect(await busy.exists(), isFalse);
    await root.delete(recursive: true);
  });

  Future<Directory> createTempRoot(String prefix) async {
    final directory = await Directory.systemTemp.createTemp(prefix);
    addTearDown(() async {
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    });
    return directory;
  }

  test('own-device choices survive an encrypted vault upgrade', () async {
    final root = await createTempRoot('conest_sync_prefs_');
    VaultStore open() => VaultStore(
      vaultFileProvider: () async => File(p.join(root.path, 'vault')),
      keyProvider: FileVaultKeyProvider(
        fileProvider: () async => File(p.join(root.path, 'key')),
      ),
    );
    final old = IdentityRecord.fromJson({
      'accountId': 'account',
      'deviceId': 'device',
      'displayName': 'Laptop',
      'createdAt': '2026-01-01T12:00:00Z',
      'publicKeyBase64': '',
      'privateKeyBase64': '',
      'safetyNumber': '',
      'connectivity': <String, dynamic>{'shareSettings': true},
    });
    await open().save(VaultSnapshot.empty().copyWith(identity: old));
    final saved = await open().load();
    final prefs = saved.identity!.connectivity;
    expect(prefs.toJson(), isNot(contains('ownDeviceSync')));
    expect(prefs.ownDeviceSync, OwnDeviceSyncPrefs.legacy);
    expect(prefs.sharesOwnDeviceSettings, isTrue);
    final restricted = OwnDeviceSyncPrefs.legacy
        .withCategory(SyncCategory.settings, SyncAmount.off)
        .withWindowDays(7);
    final edited = GlobalConnectivityPreferences.fromJson({
      ...prefs.toJson(),
      'ownDeviceSync': restricted.toWire(),
    });
    await open().save(
      saved.copyWith(
        identity: saved.identity!.copyWith(
          connectivity: edited.copyWith(storageReserveEnabled: false),
        ),
      ),
    );
    final restored = (await open().load()).identity!.connectivity;
    expect(restored.toJson()['ownDeviceSync'], restricted.toWire());
    expect(restored.shareSettings, isTrue);
    expect(restored.sharesOwnDeviceSettings, isFalse);
    expect(restored.ownDeviceSync, restricted);
    expect(
      restored.copyWith(ownDeviceSync: OwnDeviceSyncPrefs.legacy).toJson(),
      isNot(contains('ownDeviceSync')),
    );
    expect(restored.storageReserveEnabled, isFalse);
  });

  test('an unreadable sync choice does not permit settings sharing', () {
    for (final raw in [
      false,
      {'cats': 'unknown'},
      {
        'cats': {'settings': 'new'},
      },
    ]) {
      final prefs = GlobalConnectivityPreferences.fromJson({
        'shareSettings': true,
        'ownDeviceSync': raw,
      });
      expect(prefs.sharesOwnDeviceSettings, isFalse);
      expect(
        GlobalConnectivityPreferences.fromJson(
          prefs.toJson(),
        ).sharesOwnDeviceSettings,
        isFalse,
      );
    }
    expect(
      const GlobalConnectivityPreferences().sharesOwnDeviceSettings,
      isFalse,
    );
  });

  test(
    'secure-storage vault key provider preserves existing behavior',
    () async {
      final secureStorageValues = <String, String>{};
      FlutterSecureStorage.setMockInitialValues(secureStorageValues);

      final provider = SecureStorageVaultKeyProvider(
        secureStorage: const FlutterSecureStorage(),
      );
      final first = await provider.readOrCreateKey();
      final second = await provider.readOrCreateKey();

      expect(first, hasLength(32));
      expect(second, first);
      expect(secureStorageValues['conest.vault_key'], base64Encode(first));

      await provider.clear();

      expect(secureStorageValues, isEmpty);
    },
  );

  test('file vault key provider creates and reloads key material', () async {
    final root = await createTempRoot('conest_file_key_');
    final keyFile = File(p.join(root.path, 'conest_vault_key.json'));
    final provider = FileVaultKeyProvider(fileProvider: () async => keyFile);

    final first = await provider.readOrCreateKey();
    final reloaded = await FileVaultKeyProvider(
      fileProvider: () async => keyFile,
    ).readOrCreateKey();

    expect(first, hasLength(32));
    expect(reloaded, first);
    expect(await keyFile.exists(), isTrue);

    await provider.clear();

    expect(await keyFile.exists(), isFalse);
  });

  test(
    'file vault key provider creates POSIX key files with 0600 mode',
    () async {
      if (Platform.isWindows) {
        return;
      }
      final root = await createTempRoot('conest_file_key_mode_');
      final keyFile = File(p.join(root.path, 'conest_vault_key.json'));
      final provider = FileVaultKeyProvider(fileProvider: () async => keyFile);

      await provider.readOrCreateKey();

      final mode = (await keyFile.stat()).mode & 0x1ff;
      expect(mode, 0x180);
    },
  );

  test(
    'passphrase vault provider decrypts only with the correct passphrase',
    () async {
      final root = await createTempRoot('conest_passphrase_vault_');
      final vaultFile = File(p.join(root.path, 'conest.vault'));
      final kdf = PassphraseKdfConfig(
        saltBase64: base64Encode(List<int>.generate(16, (index) => index + 1)),
        memory: 64,
        iterations: 1,
        parallelism: 1,
      );
      final snapshot = VaultSnapshot.empty().copyWith(
        seenEnvelopeIds: const ['seen-a'],
        conversations: [
          ConversationRecord(
            id: 'draft-chat',
            kind: ConversationKind.direct,
            peerDeviceId: 'peer',
            messages: [],
            draft: 'private unfinished text',
          ),
        ],
      );

      await VaultStore(
        vaultFileProvider: () async => vaultFile,
        keyProvider: PassphraseVaultKeyProvider(
          passphrase: 'correct horse battery staple',
          config: kdf,
        ),
      ).save(snapshot);

      final loaded = await VaultStore(
        vaultFileProvider: () async => vaultFile,
        keyProvider: PassphraseVaultKeyProvider(
          passphrase: 'correct horse battery staple',
          config: kdf,
        ),
      ).load();
      expect(loaded.seenEnvelopeIds, const ['seen-a']);
      expect(loaded.conversations.single.draft, 'private unfinished text');
      expect(
        utf8.decode(await vaultFile.readAsBytes(), allowMalformed: true),
        isNot(contains('private unfinished text')),
      );
      final legacy = loaded.conversations.single.toJson()..remove('draft');
      expect(ConversationRecord.fromJson(legacy).draft, isEmpty);

      expect(
        () => VaultStore(
          vaultFileProvider: () async => vaultFile,
          keyProvider: PassphraseVaultKeyProvider(
            passphrase: 'wrong passphrase',
            config: kdf,
          ),
        ).load(),
        throwsA(anything),
      );
    },
  );

  test(
    'a reset leaves no session state behind, even with writes under way',
    () async {
      final root = await createTempRoot('conest_vault_ratchet_clear_');
      final vaultFile = File(p.join(root.path, 'conest.vault'));
      final keyFile = File(p.join(root.path, 'conest.key'));
      final store = VaultStore(
        vaultFileProvider: () async => vaultFile,
        keyProvider: FileVaultKeyProvider(fileProvider: () async => keyFile),
      );
      final sessions = await store.openRatchetStore();
      await sessions.writeAccount('account pickle');
      final underWay = [
        for (var i = 0; i < 20; i++)
          sessions.writePeer('peer-$i', const RatchetPeerState()),
      ];
      await store.clear();
      await Future.wait(underWay);
      // A late write from the old store (a reset bundle landing after it).
      await sessions.writePeer('late', const RatchetPeerState());
      await sessions.writeAccount('late pickle');
      expect(Directory('${vaultFile.path}.ratchet').existsSync(), isFalse);
    },
  );

  test(
    'concurrent vault saves serialize and preserve the newest snapshot',
    () async {
      final root = await createTempRoot('conest_vault_concurrent_');
      final vaultFile = File(p.join(root.path, 'conest.vault'));
      final keyFile = File(p.join(root.path, 'conest.key'));
      final store = VaultStore(
        vaultFileProvider: () async => vaultFile,
        keyProvider: FileVaultKeyProvider(fileProvider: () async => keyFile),
      );

      final saves = <Future<void>>[];
      for (var index = 0; index < 12; index++) {
        saves.add(
          store.save(
            VaultSnapshot.empty().copyWith(
              seenEnvelopeIds: <String>['snapshot-$index'],
            ),
          ),
        );
      }
      await Future.wait(saves);

      final loaded = await store.load();
      expect(loaded.seenEnvelopeIds, const <String>['snapshot-11']);
    },
  );

  test(
    'vault worker commits exact backups and preserves control metadata',
    () async {
      final root = await createTempRoot('conest_commit_');
      final file = File(p.join(root.path, 'vault'));
      final backup = File('${file.path}.bak');
      final key = File(p.join(root.path, 'key'));
      final ui = Isolate.current;
      final store = VaultStore(
        vaultFileProvider: () async {
          expect(Isolate.current, ui);
          return file;
        },
        keyProvider: FileVaultKeyProvider(
          fileProvider: () async {
            expect(Isolate.current, ui);
            return key;
          },
        ),
      );
      final now = DateTime.utc(2026, 12, 26);
      final original = VaultSnapshot.empty().copyWith(
        seenEnvelopeIds: ['first', 'second'],
        pendingAckDeliveries: [
          PendingAckDelivery(
            targetDeviceId: 'target',
            acknowledgedMessageId: 'second',
            conversationId: 'thread',
            kind: PendingAckKind.delivered,
            lastAttemptedAt: now,
            attempts: 3,
            requiresPeerUpdate: true,
          ),
        ],
        contactRemovalTombstones: {
          'gone': ContactRemovalTombstone(
            deviceId: 'gone',
            pairingRequestId: 'old',
            removedAt: now,
          ),
        },
      );
      await store.save(original);
      final exact = await file.readAsBytes();
      // The test zone belongs to the caller. A commit must not come back to
      // this isolate to create temporary files or run backup validation.
      await IOOverrides.runZoned(
        () => store.save(original.copyWith(seenEnvelopeIds: ['next'])),
        createFile: (path) {
          if (path == file.path) return file; // Resolve the absolute path.
          throw StateError('Caller opened a vault temporary');
        },
      );
      expect(await backup.readAsBytes(), orderedEquals(exact));
      if (Platform.isLinux || Platform.isMacOS) {
        for (final target in [file, backup]) {
          expect((await target.stat()).mode & 0x1ff, 0x180);
        }
      }
      final damaged = jsonDecode(await file.readAsString()) as Map;
      damaged['macBase64'] = base64Encode(List.filled(16, 0));
      for (final broken in ['not-json', '{}', jsonEncode(damaged)]) {
        await file.writeAsString(broken, flush: true);
        await store.save(VaultSnapshot.empty());
        expect(await backup.readAsBytes(), orderedEquals(exact));
      }
      await file.writeAsString('interrupted', flush: true);
      final recovered = await store.load();
      expect(recovered.seenEnvelopeIds, original.seenEnvelopeIds);
      expect(
        recovered.pendingAckDeliveries.single.toJson(),
        original.pendingAckDeliveries.single.toJson(),
      );
      expect(
        recovered.contactRemovalTombstones['gone']!.toJson(),
        original.contactRemovalTombstones['gone']!.toJson(),
      );
      expect(await file.readAsBytes(), orderedEquals(exact));
    },
  );

  for (final when in ['queued', 'prepared', 'rotated', 'current']) {
    test('contact decision rechecks live authority when $when', () async {
      final root = await createTempRoot('conest_review_');
      final file = File(p.join(root.path, 'vault'));
      final backup = File('${file.path}.bak');
      final next = File('${file.path}.tmp');
      final previous = File('${file.path}.bak.tmp');
      VaultStore open() => VaultStore(
        vaultFileProvider: () async => file,
        keyProvider: FileVaultKeyProvider(
          fileProvider: () async => File(p.join(root.path, 'key')),
        ),
      );
      final store = open();
      final first = VaultSnapshot.empty().copyWith(seenEnvelopeIds: ['first']);
      final pending = first.copyWith(seenEnvelopeIds: ['pending']);
      final decision = first.copyWith(seenEnvelopeIds: ['decided']);
      await store.save(first);
      final original = await file.readAsBytes();
      await store.save(pending);
      final held = await file.readAsBytes();
      var prepared = false;
      var rotated = false;
      final write = store.saveContactDecision(decision, () {
        if (when == 'queued') return false;
        if (!next.existsSync()) return true;
        prepared = true;
        if (when == 'prepared') return false;
        if (previous.existsSync()) return true;
        rotated = true;
        return when != 'rotated';
      });
      if (when == 'current') {
        await write;
        expect((await open().load()).seenEnvelopeIds, ['decided']);
      } else {
        await expectLater(write, throwsStateError);
        expect(await file.readAsBytes(), orderedEquals(held));
        expect((await open().load()).seenEnvelopeIds, ['pending']);
      }
      expect(prepared, when != 'queued');
      expect(rotated, when == 'rotated' || when == 'current');
      expect(await backup.readAsBytes(), orderedEquals(rotated ? held : original));
      expect(await next.exists(), isFalse);
      expect(await previous.exists(), isFalse);
      await store.save(first);
      expect((await open().load()).seenEnvelopeIds, ['first']);
    });
  }

  test('only two finished preparations can replace either vault copy', () async {
    final root = await createTempRoot('conest_prepare_');
    final file = File(p.join(root.path, 'vault'));
    final backup = File('${file.path}.bak');
    final keys = FileVaultKeyProvider(
      fileProvider: () async => File(p.join(root.path, 'key')),
    );
    final store = VaultStore(vaultFileProvider: () async => file, keyProvider: keys);
    final first = VaultSnapshot.empty().copyWith(seenEnvelopeIds: ['first']);
    final current = first.copyWith(
      seenEnvelopeIds: ['current'],
      networkHistory: ['large row' * 32768],
    );
    await store.save(first);
    final oldest = await file.readAsBytes();
    await store.save(current);
    final prior = await file.readAsBytes();
    expect(prior.length, inInclusiveRange(256 * 1024, 1024 * 1024));
    for (final suffix in ['.bak.tmp', '.tmp']) {
      final temporary = File('${file.path}$suffix');
      if (await temporary.exists()) await temporary.delete();
      final blocked = await Directory(temporary.path).create();
      await expectLater(store.save(first), throwsA(isA<FileSystemException>()));
      expect(await file.readAsBytes(), orderedEquals(prior));
      expect(await backup.readAsBytes(), orderedEquals(oldest));
      await blocked.delete();
    }
    await store.save(first);
    expect(await backup.readAsBytes(), orderedEquals(prior));

    // Its tag is correct but the snapshot is unreadable. It must not
    // displace the valid backup even after both preparations succeeded.
    final broken = current.toJson()..['conversations'] = [0];
    final encoded = await VaultEnvelope.encode(
      utf8.encode(jsonEncode(broken)),
      key: await keys.readOrCreateKey(),
      nonce: List.generate(12, (i) => i),
    );
    await file.writeAsBytes(encoded, flush: true);
    await store.save(first);
    expect(await backup.readAsBytes(), orderedEquals(prior));
    await file.writeAsString('interrupted', flush: true);
    expect((await store.load()).seenEnvelopeIds, ['current']);
    expect(await file.readAsBytes(), orderedEquals(prior));
  });

  test('backup validation matches the selected library', () {
    final mode = Platform.environment['CONEST_VALIDATION_NATIVE'];
    if (mode != null) {
      expect(VaultStore.nativeRowValidationAvailable, mode == '1');
    }
  });

  group('vault append encoder', () {
    late File file;
    late FileVaultKeyProvider keys;
    late VaultStore store;
    late IdentityRecord me;
    late List<ChatMessage> rows;

    VaultStore open({bool protected = false}) => VaultStore(
      vaultFileProvider: () async => file,
      keyProvider: keys,
      enableSavedDeletionTrial: protected,
    );

    ChatMessage row(int i) => ChatMessage(
      id: 'm$i',
      conversationId: 'self',
      senderDeviceId: me.deviceId,
      recipientDeviceId: me.deviceId,
      body: 'ع☕🌍\n\u0000 },] "messages":[{}] \\ $i',
      outbound: true,
      state: DeliveryState.delivered,
      createdAt: me.createdAt.add(Duration(seconds: i)),
    );

    VaultSnapshot image({IdentityRecord? owner}) =>
        VaultSnapshot.empty().copyWith(
          identity: owner ?? me,
          conversations: [
            ConversationRecord(
              id: 'other',
              kind: ConversationKind.direct,
              peerDeviceId: 'other',
              messages: [row(10000)],
            ),
            ConversationRecord(
              id: 'self',
              kind: ConversationKind.direct,
              peerDeviceId: me.deviceId,
              messages: rows,
              draft: 'new draft ${rows.length}',
            ),
          ],
        );

    Future<String> read() async => utf8.decode(
      await VaultEnvelope.decode(
        await file.readAsBytes(),
        key: await keys.readOrCreateKey(),
      ),
    );

    void checkReuse(bool expected) {
      final eligible = VaultStore.appendRowsEnabled &&
          VaultStore.nativeAppendAvailable;
      expect(store.reusedEncodeBytes, expected && eligible ? greaterThan(60000) : 0);
    }

    Future<void> check({bool reuse = false, IdentityRecord? owner}) async {
      final snapshot = image(owner: owner);
      final expected = jsonEncode(snapshot.toJson());
      await store.save(snapshot);
      expect(await read(), expected);
      checkReuse(reuse);
    }

    setUp(() async {
      final root = await createTempRoot('conest_append_');
      file = File(p.join(root.path, 'vault'));
      keys = FileVaultKeyProvider(
        fileProvider: () async => File(p.join(root.path, 'key')),
      );
      me = IdentityRecord.fromJson({
        'accountId': 'account',
        'deviceId': 'device',
        'displayName': 'Laptop',
        'createdAt': '2026-01-02T03:04:05Z',
        'publicKeyBase64': 'key',
        'privateKeyBase64': '',
        'safetyNumber': '',
      });
      rows = List.generate(200, row);
      store = open();
    });

    test('matches the selected library', () {
      final mode = Platform.environment['CONEST_APPEND_NATIVE'];
      if (mode != null) expect(VaultStore.nativeAppendAvailable, mode == '1');
    });

    test('keeps Unicode and legacy bytes exact across queued mutations', () async {
      rows[2] = ChatMessage.fromJson(row(2).toJson()..remove('editedAt'));
      rows[3] = row(3).copyWith(reactions: {'a': {'🕯️', '☕'}});
      rows.removeLast();
      await check();
      rows.add(row(199));
      await check();
      rows.add(row(200));
      final next = image().copyWith(localeCode: 'ru');
      final exact = jsonEncode(next.toJson());
      final writing = store.save(next);
      rows[0] = rows[0].copyWith(body: 'edited in the same list');
      rows.add(row(201));
      await writing;
      expect(await read(), exact);
      checkReuse(true);
      await check();
      rows.add(row(202));
      await check(reuse: true);
      rows[5] = rows[5].copyWith(recipientReadAt: {'d': me.createdAt});
      rows.add(row(203));
      await check();
      rows.add(row(204));
      await check();
    });

    test('rejects a replaced authenticated primary and resets on failure', () async {
      await check();
      final original = rows[1];
      rows[1] = row(1).copyWith(body: 'different authenticated image');
      final replaced = await VaultEnvelope.encode(
        utf8.encode(jsonEncode(image().toJson())),
        key: await keys.readOrCreateKey(),
        nonce: List.generate(12, (i) => i),
      );
      rows[1] = original;
      await file.writeAsBytes(replaced, flush: true);
      rows.add(row(200));
      await check();
      final backup = File('${file.path}.bak');
      expect(await backup.readAsBytes(), orderedEquals(replaced));
      final held = await file.readAsBytes();
      rows.add(row(201));
      final block = await Directory('${file.path}.bak.tmp').create();
      await expectLater(store.save(image()), throwsA(isA<FileSystemException>()));
      checkReuse(false);
      expect(await file.readAsBytes(), orderedEquals(held));
      expect(await backup.readAsBytes(), orderedEquals(replaced));
      await block.delete();
      await check();
      rows.add(row(202));
      await check(reuse: true);
      final prior = await backup.readAsBytes();
      await file.writeAsString('interrupted', flush: true);
      final restored = await store.load();
      checkReuse(false);
      expect(restored.conversations.last.messages, hasLength(202));
      expect(await file.readAsBytes(), orderedEquals(prior));
      rows.add(row(203));
      await check();
      rows.add(row(204));
      final other = IdentityRecord.fromJson({...me.toJson(), 'deviceId': 'other'});
      await check(owner: other);
    });

    test('applies Saved omissions before comparing the prefix', () async {
      store = open(protected: true);
      await store.load();
      rows.add(row(200));
      await store.save(image());
      store.stageSavedDeletion(me, ['m1']);
      for (final i in [201, 202]) {
        rows.add(row(i));
        final snapshot = image();
        await store.save(snapshot);
        final reopened = await open().load();
        final expected = snapshot.toJson(excludeSaved: {'m1'})
          ..['savedDeletionV2'] = reopened.savedDeletionMarker!;
        expect(await read(), jsonEncode(expected));
        expect(reopened.conversations.last.messages.any((r) => r.id == 'm1'), isFalse);
        checkReuse(i == 202);
      }
    });
  });

  test('backup validation never projects the stored copy or a restore', () async {
    final root = await createTempRoot('conest_backup_rows_');
    final file = File(p.join(root.path, 'vault'));
    final backup = File('${file.path}.bak');
    final keys = FileVaultKeyProvider(
      fileProvider: () async => File(p.join(root.path, 'key')),
    );
    final store = VaultStore(vaultFileProvider: () async => file, keyProvider: keys);
    final at = DateTime.utc(2026, 12, 27);
    final contact = ContactRecord.fromJson({
      'deviceId': 'other',
      'accountId': 'account',
      'alias': 'Friend',
      'displayName': 'Peer',
      'safetyNumber': '123',
      'trustedAt': at.toIso8601String(),
      'publicKeyBase64': 'public',
    });
    final messages = [
      for (var i = 0; i < 53; i++)
        ChatMessage(
          id: 'm$i',
          conversationId: 'room',
          senderDeviceId: 'other',
          recipientDeviceId: 'me',
          body: '📨 },] $i ' * 450,
          outbound: false,
          state: DeliveryState.delivered,
          createdAt: at.add(Duration(seconds: i)),
        ),
    ];
    final chat = ConversationRecord.fromJson({
      'id': 'room',
      'peerDeviceId': 'other',
      'kind': ConversationKind.direct.name,
      'messages': [for (final m in messages) m.toJson()],
    });
    final snapshot = VaultSnapshot.empty().copyWith(
      contacts: [contact],
      conversations: [chat],
    );
    final changed = snapshot.copyWith(
      conversations: [
        chat.copyWith(messages: [
          ...messages.take(12),
          messages[12].copyWith(body: 'retained edit'),
          ...messages.skip(13),
        ]),
      ],
    );
    final reuse = VaultStore.rowChecksEnabled &&
        VaultStore.nativeRowValidationAvailable;
    await store.save(snapshot);
    await store.save(changed);
    expect(store.reusedBackupBytes, 0);
    final exact = await file.readAsBytes();
    await store.save(snapshot);
    if (reuse) {
      expect(store.reusedBackupBytes, greaterThan(150000));
      expect(store.reusedBackupBytes, lessThan(utf8.encode(jsonEncode(changed.toJson())).length));
    } else {
      expect(store.reusedBackupBytes, 0);
    }
    expect(await backup.readAsBytes(), orderedEquals(exact));
    final key = await keys.readOrCreateKey();
    // Even authenticated invalid content in a changed block, its enclosing
    // chat, a contact or unrelated metadata cannot replace the last backup.
    for (var i = 0; i < 4; i++) {
      if (i > 0) {
        await store.save(changed);
        await store.save(snapshot);
      }
      final before = await backup.readAsBytes();
      final data = changed.toJson();
      final room = (data['conversations'] as List).single as Map;
      switch (i) {
        case 0:
          (room['messages'] as List)[52]['createdAt'] = 'unparseable';
        case 1:
          room['kind'] = 'unknown';
        case 2:
          (data['contacts'] as List).single['trustedAt'] = 'bad';
        case 3:
          data['defaultRelayDefaultsVersion'] = {};
      }
      await file.writeAsBytes(
        await VaultEnvelope.encode(
          utf8.encode(jsonEncode(data)),
          key: key,
          nonce: List.generate(12, (j) => i * 12 + j),
        ),
        flush: true,
      );
      await store.save(snapshot);
      expect(store.reusedBackupBytes, 0);
      expect(await backup.readAsBytes(), orderedEquals(before));
    }
    await store.save(changed);
    await store.save(snapshot);
    await file.writeAsString('interrupted', flush: true);
    final restored = await store.load();
    expect(store.reusedBackupBytes, 0);
    expect(restored.contacts.single.alias, 'Friend');
    expect(restored.conversations.single.messages, hasLength(53));
    expect(restored.conversations.single.messages[12].body, 'retained edit');
    expect(restored.conversations.single.messages.last.body, messages.last.body);
    await store.save(snapshot);
    expect(store.reusedBackupBytes, 0);
  });

  test('backup validation restarts after a failed write or profile switch', () async {
    final root = await createTempRoot('conest_backup_reset_');
    final first = File(p.join(root.path, 'first'));
    final second = File(p.join(root.path, 'second'));
    var file = first;
    final store = VaultStore(
      vaultFileProvider: () async => file,
      keyProvider: FileVaultKeyProvider(
        fileProvider: () async => File(p.join(root.path, 'key')),
      ),
    );
    final body = 'unchanged' * 8192;
    final snapshot = VaultSnapshot.empty().copyWith(
      conversations: [
        ConversationRecord(
          id: 'room',
          kind: ConversationKind.direct,
          peerDeviceId: 'other',
          messages: [
            ChatMessage(
              id: 'row',
              conversationId: 'room',
              senderDeviceId: 'other',
              recipientDeviceId: 'me',
              body: body,
              outbound: false,
              state: DeliveryState.delivered,
              createdAt: DateTime.utc(2026, 12, 27),
            ),
          ],
        ),
      ],
    );
    final reuse = VaultStore.rowChecksEnabled &&
        VaultStore.nativeRowValidationAvailable;
    Future<void> checkRotation() async {
      await store.save(snapshot);
      expect(store.reusedBackupBytes, 0);
      await store.save(snapshot);
      expect(store.reusedBackupBytes, reuse ? greaterThan(body.length) : 0);
    }

    await store.save(snapshot);
    await checkRotation();
    final primary = await first.readAsBytes();
    final blocked = await Directory('${first.path}.bak.tmp').create();
    await expectLater(
      store.save(VaultSnapshot.empty()),
      throwsA(isA<FileSystemException>()),
    );
    expect(store.reusedBackupBytes, 0);
    expect(await first.readAsBytes(), orderedEquals(primary));
    await blocked.delete();
    await checkRotation();

    // Identical, fully authenticated bytes must still be checked in full
    // the first time the writer encounters a different profile path.
    await first.copy(second.path);
    file = second;
    await checkRotation();
    await second.delete();
    final restored = await store.load();
    expect(store.reusedBackupBytes, 0);
    expect(restored.conversations.single.messages.single.body, body);
  });

  test('backup buffering stops at the selected encrypted byte limit', () {
    const mib = 1024 * 1024;
    const parallel = bool.fromEnvironment('CONEST_VAULT_PARALLEL');
    final append = !parallel &&
        const bool.fromEnvironment('CONEST_VAULT_APPEND_ROWS', defaultValue: true) &&
        VaultStore.nativeAppendAvailable;
    expect(VaultStore.appendRowsEnabled, append);
    final extended = !parallel &&
        (const bool.hasEnvironment('CONEST_VAULT_ROTATE_2M')
            ? const bool.fromEnvironment('CONEST_VAULT_ROTATE_2M')
            : append);
    expect(VaultStore.buffersBackup(-1), isFalse);
    expect(VaultStore.buffersBackup(mib - 1), isTrue);
    expect(VaultStore.buffersBackup(mib), isTrue);
    expect(VaultStore.buffersBackup(mib + 1), extended);
    expect(VaultStore.buffersBackup(2 * mib), extended);
    expect(VaultStore.buffersBackup(2 * mib + 1), isFalse);
    expect(VaultStore.buffersBackup(4 * mib), isFalse);
  });

  test('serial backup trial preserves exact bytes across retry and tamper', () async {
    final root = await createTempRoot('conest_backup_trial_');
    final file = File(p.join(root.path, 'vault'));
    final backup = File('${file.path}.bak');
    VaultStore open() => VaultStore(
      vaultFileProvider: () async => file,
      keyProvider: FileVaultKeyProvider(
        fileProvider: () async => File(p.join(root.path, 'key')),
      ),
    );
    final store = open();
    final initial = VaultSnapshot.empty().copyWith(seenEnvelopeIds: ['first']);
    await store.save(initial);
    final oldest = await file.readAsBytes();
    final history = 'history' * (140 * 1024);
    await store.save(initial.copyWith(networkHistory: [history]));
    final prior = await file.readAsBytes();
    expect(prior.length, inInclusiveRange(1024 * 1024 + 1, 2 * 1024 * 1024));

    final blocked = await Directory('${backup.path}.tmp').create();
    await expectLater(store.save(initial), throwsA(isA<FileSystemException>()));
    expect(listEquals(await file.readAsBytes(), prior), isTrue);
    expect(listEquals(await backup.readAsBytes(), oldest), isTrue);
    await blocked.delete();
    await store.save(initial);
    expect(listEquals(await backup.readAsBytes(), prior), isTrue);

    // The middle of this envelope is ciphertext. Keep the Base64 valid
    // so the authentication check, rather than JSON parsing, rejects it.
    final damaged = prior.sublist(0);
    final middle = damaged.length ~/ 2;
    damaged[middle] = damaged[middle] == 65 ? 66 : 65;
    await file.writeAsBytes(damaged, flush: true);
    await store.save(initial);
    expect(listEquals(await backup.readAsBytes(), prior), isTrue);
    await file.writeAsString('interrupted', flush: true);
    expect((await open().load()).networkHistory.single, history);
    expect(listEquals(await file.readAsBytes(), prior), isTrue);
  });

  test('large previous vaults still stream to a recoverable backup', () async {
    final root = await createTempRoot('conest_large_commit_');
    final file = File(p.join(root.path, 'vault'));
    final store = VaultStore(
      vaultFileProvider: () async => file,
      keyProvider: FileVaultKeyProvider(
        fileProvider: () async => File(p.join(root.path, 'key')),
      ),
    );
    final history = 'history' * (240 * 1024);
    await store.save(VaultSnapshot.empty().copyWith(networkHistory: [history]));
    final bytes = await file.length();
    expect(bytes, greaterThan(2 * 1024 * 1024));
    await store.save(VaultSnapshot.empty());
    expect(await File('${file.path}.bak').length(), bytes);
    await file.delete();
    expect((await store.load()).networkHistory.single, history);
  });

  test(
    'failed worker does not claim a save or poison the next commit',
    () async {
      final root = await createTempRoot('conest_commit_retry_');
      final file = File(p.join(root.path, 'vault'));
      final store = VaultStore(
        vaultFileProvider: () async => file,
        keyProvider: FileVaultKeyProvider(
          fileProvider: () async => File(p.join(root.path, 'key')),
        ),
      );
      final old = VaultSnapshot.empty().copyWith(seenEnvelopeIds: ['old']);
      final next = old.copyWith(seenEnvelopeIds: ['next']);
      await store.save(old);
      for (final suffix in ['.tmp', '.bak.tmp']) {
        final blocker = Directory('${file.path}$suffix');
        await blocker.create();
        await expectLater(
          store.save(next),
          throwsA(isA<FileSystemException>()),
        );
        expect((await store.load()).seenEnvelopeIds, ['old']);
        await blocker.delete();
      }
      await store.save(next);
      expect((await store.load()).seenEnvelopeIds, ['next']);
    },
  );

  test('recovery cannot overwrite a later save or read past it', () async {
    final root = await createTempRoot('conest_commit_recovery_');
    final file = File(p.join(root.path, 'vault'));
    final started = Completer<void>();
    final resume = Completer<void>();
    var block = false;
    var opens = 0;
    final store = VaultStore(
      vaultFileProvider: () async {
        opens++;
        if (block) {
          block = false;
          started.complete();
          await resume.future;
        }
        return file;
      },
      keyProvider: FileVaultKeyProvider(
        fileProvider: () async => File(p.join(root.path, 'key')),
      ),
    );
    final old = VaultSnapshot.empty().copyWith(seenEnvelopeIds: ['old']);
    await store.save(old);
    await store.save(old.copyWith(seenEnvelopeIds: ['corrupt']));
    await file.writeAsString('broken', flush: true);
    block = true;
    final recovery = store.load();
    await started.future;
    final before = opens;
    final saving = store.save(old.copyWith(seenEnvelopeIds: ['new']));
    final after = store.load();
    await Future<void>.delayed(Duration.zero);
    final during = opens;
    resume.complete();
    final recovered = await recovery;
    await saving;
    expect(during, before);
    expect(recovered.seenEnvelopeIds, ['old']);
    expect((await after).seenEnvelopeIds, ['new']);
  });

  test(
    'a reset refuses overlapping writes until the old key is gone',
    () async {
      final root = await createTempRoot('conest_commit_reset_');
      final file = File(p.join(root.path, 'vault'));
      final keys = _HeldClearKey(
        fileProvider: () async => File(p.join(root.path, 'key')),
      );
      final store = VaultStore(
        vaultFileProvider: () async => file,
        keyProvider: keys,
      );
      final prior = VaultSnapshot.empty().copyWith(seenEnvelopeIds: ['old']);
      final writing = store.save(prior);
      final resetting = store.clear();
      await keys.clearing.future;
      await writing;
      try {
        await expectLater(store.save(prior), throwsStateError);
      } finally {
        keys.resume.complete();
        await resetting;
      }
      expect(await file.exists(), isFalse);
      expect((await store.load()).seenEnvelopeIds, isEmpty);
      await store.save(prior.copyWith(seenEnvelopeIds: ['fresh']));
      expect((await store.load()).seenEnvelopeIds, ['fresh']);
      expect(await File('${file.path}.bak').exists(), isFalse);
    },
  );

  test(
    'vault recovers the last-good backup after primary corruption',
    () async {
      final root = await createTempRoot('conest_vault_recovery_');
      final vaultFile = File(p.join(root.path, 'conest.vault'));
      final keyFile = File(p.join(root.path, 'conest.key'));
      VaultStore createStore() => VaultStore(
        vaultFileProvider: () async => vaultFile,
        keyProvider: FileVaultKeyProvider(fileProvider: () async => keyFile),
      );
      final store = createStore();
      await store.save(
        VaultSnapshot.empty().copyWith(
          seenEnvelopeIds: const <String>['last-good'],
        ),
      );
      await store.save(
        VaultSnapshot.empty().copyWith(
          seenEnvelopeIds: const <String>['new-primary'],
        ),
      );
      expect(await File('${vaultFile.path}.bak').exists(), isTrue);

      await vaultFile.writeAsString('interrupted write', flush: true);
      final recovered = await createStore().load();

      expect(recovered.seenEnvelopeIds, const <String>['last-good']);
      expect(
        (await createStore().load()).seenEnvelopeIds,
        const <String>['last-good'],
        reason: 'recovery must restore a readable primary atomically',
      );
    },
  );

  test('a corrupt backup never replaces a readable primary', () async {
    final root = await createTempRoot('conest_vault_bad_backup_');
    final vaultFile = File(p.join(root.path, 'conest.vault'));
    final keyFile = File(p.join(root.path, 'conest.key'));
    final store = VaultStore(
      vaultFileProvider: () async => vaultFile,
      keyProvider: FileVaultKeyProvider(fileProvider: () async => keyFile),
    );
    await store.save(
      VaultSnapshot.empty().copyWith(
        seenEnvelopeIds: const <String>['primary'],
      ),
    );
    await File('${vaultFile.path}.bak').writeAsString('corrupt', flush: true);

    expect((await store.load()).seenEnvelopeIds, const <String>['primary']);
  });

  test(
    'group journals reopen with the vault and clear with its identity',
    () async {
      final root = await createTempRoot('conest_group_vault_');
      final vault = File(p.join(root.path, 'identity.vault'));
      final key = File(p.join(root.path, 'identity.key'));
      final store = VaultStore(
        vaultFileProvider: () async => vault,
        keyProvider: FileVaultKeyProvider(fileProvider: () async => key),
      );
      addTearDown(store.closeGroupHistory);
      final journal = await store.openGroupHistory('group');
      expect(identical(journal, await store.openGroupHistory('group')), isTrue);
      await journal.saveSyncProgress('peer', {
        'phase': 'inventory',
        'sequence': 42,
      });
      await store.closeGroupHistory();
      final reopened = await store.openGroupHistory('group');
      expect(await reopened.syncProgress('peer'), {
        'phase': 'inventory',
        'sequence': 42,
      });
      await store.clear();
      expect(await Directory('${vault.path}.groups').exists(), isFalse);
      expect(await key.exists(), isFalse);
      await expectLater(reopened.readPage(), throwsStateError);
    },
  );

  test(
    'closing a pending journal open does not deadlock the next open',
    () async {
      final root = await createTempRoot('conest_group_vault_race_');
      final store = VaultStore(
        vaultFileProvider: () async => File(p.join(root.path, 'vault')),
        keyProvider: FileVaultKeyProvider(
          fileProvider: () async => File(p.join(root.path, 'key')),
        ),
      );
      addTearDown(store.closeGroupHistory);
      final opening = store.openGroupHistory('group');
      final closing = store.closeGroupHistory();
      final reopening = store.openGroupHistory('group');
      await closing.timeout(const Duration(seconds: 5));
      final old = await opening;
      final next = await reopening.timeout(const Duration(seconds: 5));
      expect(identical(old, next), isFalse);
      await expectLater(old.readPage(), throwsStateError);
      expect(await next.readPage(), isEmpty);
    },
  );

  group('AppInstanceLock handoff', () {
    test('a leftover PID never prevents acquiring an unlocked file', () async {
      final dir = await createTempRoot('conest_lock_test_');
      final lockFile = File(p.join(dir.path, 'conest.lock'));
      await lockFile.writeAsString('999999\n');
      final lock = AppInstanceLock(directory: dir);
      expect(await lock.acquire(), isTrue);
      await lock.release();
      expect(await lockFile.readAsString(), '$pid\n');
    });

    test('two starts cannot own a profile even via a directory alias', () async {
      final dir = await createTempRoot('conest_lock_test2_');
      final first = AppInstanceLock(directory: dir);
      final second = AppInstanceLock(directory: Directory('${dir.path}/.'));
      final starts = await Future.wait([first.acquire(), second.acquire()]);
      expect(starts, unorderedEquals([true, false]));
      final (owner, other) = starts.first ? (first, second) : (second, first);
      expect(await owner.acquire(), isFalse);
      await other.release();
      expect(await other.acquire(), isFalse);
      await owner.release();
      expect(await File(p.join(dir.path, 'conest.lock')).exists(), isTrue);
      expect(await other.acquire(), isTrue);
      await other.release();
    });

    test('release during acquisition drains that start', () async {
      final dir = await createTempRoot('conest_lock_test3_');
      final lock = AppInstanceLock(directory: dir);
      final start = lock.acquire();
      final stop = lock.release();
      expect(await start, isTrue);
      await stop;
      final next = AppInstanceLock(directory: dir);
      expect(await next.acquire(), isTrue);
      await next.release();
    });
  });
}
