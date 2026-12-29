import 'dart:convert';
import 'dart:io';

import 'package:conest/src/models.dart';
import 'package:conest/src/storage.dart';
import 'package:conest/src/sync/saved_recovery.dart';
import 'package:crypto/crypto.dart' as hashes;
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root;
  late File vault;
  late File primary;
  late File mirror;
  late File floor;
  late File receipt;
  late File retained;
  late FileVaultKeyProvider keys;
  late VaultStore store;
  late VaultSnapshot original;
  late IdentityRecord me;
  late List<int> oldVault;
  late List<int> oldSet;

  VaultStore open({bool trial = false, bool restore = false}) => VaultStore(
    vaultFileProvider: () async => vault,
    keyProvider: keys,
    enableSavedDeletionTrial: trial,
    requiredSavedReceipt: restore ? retained : null,
  );

  Future<void> put(File file, List<int> bytes) async {
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes, flush: true);
  }

  Future<void> legacySave(VaultSnapshot image) async {
    final json = image.toJson()..remove('savedDeletionV2');
    final box = await Chacha20.poly1305Aead().encrypt(
      utf8.encode(jsonEncode(json)),
      secretKey: SecretKey(await keys.readOrCreateKey()),
      aad: utf8.encode('conest.vault.v1'),
    );
    await vault.writeAsString(
      jsonEncode({
        'version': 1,
        'nonceBase64': base64Encode(box.nonce),
        'ciphertextBase64': base64Encode(box.cipherText),
        'macBase64': base64Encode(box.mac.bytes),
      }),
      flush: true,
    );
  }

  Future<void> removeRow([String id = 'forgotten']) async {
    store.stageSavedDeletion(me, [id]);
    await store.save(original.copyWith(localeCode: 'en'));
  }

  test('Saved replica decision uses the requested backend', () {
    final expected = Platform.environment['CONEST_SAVED_RECOVERY_NATIVE'];
    if (expected != null) expect(SavedReplicaPlan.isNative, expected == '1');
    expect(SavedReplicaPlan.resolve(const []), SavedRecovery.lock);
    final slots = List.filled(10, SavedEvidence.missing);
    expect(SavedReplicaPlan.resolve(slots), SavedRecovery.absent);
    slots[0] = SavedEvidence.current;
    slots[2] = SavedEvidence.current;
    expect(SavedReplicaPlan.resolve(slots), SavedRecovery.lock);
    slots[4] = SavedEvidence.current;
    expect(SavedReplicaPlan.resolve(slots), SavedRecovery.primaryFirst);
  });

  final blocked = throwsA(isA<SavedRecoveryRequired>());
  Future<void> checkRecovery({bool deleted = true}) async {
    final fresh = open();
    final image = await fresh.load();
    final ids = image.conversations.single.messages.map((e) => e.id);
    expect(ids, deleted ? ['retained'] : ['forgotten', 'retained']);
    expect(fresh.suppressSaved(me, 'forgotten'), deleted);
    expect(fresh.suppressSaved(me, 'retained'), isFalse);
    await fresh.save(image);
    expect(
      (await open().load()).conversations.single.messages.map((e) => e.id),
      ids,
    );
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('saved-set-');
    vault = File('${root.path}/vault');
    keys = FileVaultKeyProvider(
      fileProvider: () async => File('${root.path}/key'),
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
    original = VaultSnapshot.empty().copyWith(
      identity: me,
      conversations: [
        ConversationRecord(
          id: 'self',
          kind: ConversationKind.direct,
          peerDeviceId: me.deviceId,
          messages: [
            for (final id in ['forgotten', 'retained'])
              ChatMessage(
                id: id,
                conversationId: 'self',
                senderDeviceId: me.deviceId,
                recipientDeviceId: me.deviceId,
                body: id,
                outbound: true,
                state: DeliveryState.delivered,
                createdAt: me.createdAt,
              ),
          ],
        ),
      ],
    );
    store = open(trial: true);
    await store.load();
    await store.save(original);
    oldVault = await vault.readAsBytes();
    final marker = (await store.load()).savedDeletionMarker!;
    final scope = (jsonDecode(marker) as List)[1];
    primary = File('${vault.path}.saved/$scope');
    mirror = File('${primary.path}.copy');
    floor = File('${vault.path}.saved-bound/$scope');
    receipt = File('${vault.path}.saved-recovery');
    retained = File('${root.path}/retained');
    oldSet = await primary.readAsBytes();
  });
  tearDown(() async => root.delete(recursive: true));

  test(
    'stale incoming history cannot put a staged deletion back into the primary',
    () async {
      store.stageSavedDeletion(me, ['forgotten']);
      final first = store.save(original);
      final second = store.save(original.copyWith(localeCode: 'de'));
      await Future.wait([first, second]);
      expect((await open().load()).localeCode, 'de');
      await checkRecovery();
      expect(
        utf8.decode(await primary.readAsBytes(), allowMalformed: true),
        isNot(contains('forgotten')),
      );
    },
  );

  test(
    'a reused mutable message list cannot leak a deletion to a legacy reader',
    () async {
      await removeRow();
      final saved = await store.load();
      final messages = saved.conversations.single.messages.toList();
      final mutable = saved.copyWith(
        conversations: [
          saved.conversations.single.copyWith(messages: messages),
        ],
      );
      await store.save(mutable);
      messages[0] = original.conversations.single.messages.first;
      await store.save(mutable);
      // Inspect the authenticated V1 plaintext without applying the index.
      final raw = jsonDecode(await vault.readAsString());
      final clear = await Chacha20.poly1305Aead().decrypt(
        SecretBox(
          base64Decode(raw['ciphertextBase64']),
          nonce: base64Decode(raw['nonceBase64']),
          mac: Mac(base64Decode(raw['macBase64'])),
        ),
        secretKey: SecretKey(await keys.readOrCreateKey()),
        aad: utf8.encode('conest.vault.v1'),
      );
      expect(
        jsonDecode(utf8.decode(clear))['conversations'].single['messages'],
        isEmpty,
      );
    },
  );

  for (final item in [
    'primary',
    'mirror',
    'floor',
    'older primary',
    'legacy primary',
    'rotation',
  ]) {
    test('a valid matching set repairs $item', () async {
      await removeRow();
      switch (item) {
        case 'primary':
          await primary.delete();
        case 'mirror':
          await mirror.delete();
        case 'floor':
          await floor.delete();
        case 'older primary':
          await put(vault, oldVault);
        case 'legacy primary':
          await legacySave(original);
        case 'rotation':
          await put(vault, [0, 1, 2]);
      }
      await checkRecovery();
      expect(await primary.readAsBytes(), await mirror.readAsBytes());
      expect(await floor.exists(), isTrue);
    });
  }

  for (final item in [
    'missing',
    'damaged',
    'stale',
    'old snapshot and old sets',
    'corrupt main',
    'legacy save',
  ]) {
    test('refuse $item without a matching recovery generation', () async {
      await removeRow();
      switch (item) {
        case 'missing':
          await primary.delete();
          await mirror.delete();
          await floor.delete();
        case 'damaged':
          await put(primary, [1, 2, 3]);
          await put(mirror, [4, 5, 6]);
        case 'stale':
          await put(primary, oldSet);
          await put(mirror, oldSet);
        case 'old snapshot and old sets':
          await put(vault, oldVault);
          await put(primary, oldSet);
          await put(mirror, oldSet);
        case 'corrupt main':
          await put(vault, [77]);
          await primary.delete();
          await mirror.delete();
        case 'legacy save':
          await legacySave(original);
          await primary.delete();
          await mirror.delete();
      }
      final bytes = await vault.readAsBytes();
      final locked = open();
      await expectLater(locked.load(), blocked);
      await expectLater(locked.save(original), blocked);
      expect(locked.suppressSaved(me, 'anything'), isTrue);
      expect(await vault.readAsBytes(), orderedEquals(bytes));
    });
  }

  for (final point in [
    'mirror',
    'floor',
    'primary',
    'receipt',
    'vault',
    'backup',
  ]) {
    test(
      'failed $point write cannot publish an unprotected omission',
      () async {
        final blockedFile = switch (point) {
          'mirror' => mirror,
          'floor' => floor,
          'primary' => primary,
          'receipt' => receipt,
          'backup' => File('${vault.path}.bak'),
          _ => vault,
        };
        final stop = await Directory('${blockedFile.path}.tmp').create();
        await expectLater(removeRow(), throwsA(isA<FileSystemException>()));
        expect(await vault.readAsBytes(), orderedEquals(oldVault));
        await stop.delete();
        await checkRecovery(deleted: point != 'mirror');
      },
    );
  }

  for (final suffix in ['.tmp', '.replace-old']) {
    for (final keepPrimary in [true, false]) {
      test('one Saved replica and its $suffix cannot prove a restore '
          '(primary=$keepPrimary)', () async {
        await removeRow();
        final latest = await primary.readAsBytes();
        await legacySave(original);
        final remaining = keepPrimary ? primary : mirror;
        final missing = keepPrimary ? mirror : primary;
        final sibling = File('${remaining.path}$suffix');
        await put(remaining, oldSet);
        await put(sibling, oldSet);
        await missing.delete();
        await floor.delete();
        await receipt.delete();
        final locked = open();
        final before = await vault.readAsBytes();
        await expectLater(locked.load(), blocked);
        await expectLater(locked.save(original), blocked);
        expect(await vault.readAsBytes(), orderedEquals(before));
        expect(await sibling.readAsBytes(), orderedEquals(oldSet));
        expect(await missing.exists(), isFalse);
        expect(await floor.exists(), isFalse);
        expect(await receipt.exists(), isFalse);

        // A cumulative newer set on the other replica can finish repair.
        await put(missing, latest);
        final image = await locked.load();
        expect(image.conversations.single.messages.single.id, 'retained');
        await checkRecovery();
      });
    }
  }

  test('flushed intent survives interruption before any rename', () async {
    final oldFloor = await floor.readAsBytes();
    await removeRow();
    final pending = await mirror.readAsBytes();
    await put(vault, oldVault);
    await put(floor, oldFloor);
    await put(primary, oldSet);
    await put(mirror, oldSet);
    await put(File('${mirror.path}.tmp'), pending);
    await checkRecovery();
  });

  test(
    'repair keeps the only new intent until another copy is durable',
    () async {
      final oldFloor = await floor.readAsBytes();
      await removeRow();
      final pending = await mirror.readAsBytes();
      await put(vault, oldVault);
      await put(floor, oldFloor);
      await put(primary, oldSet);
      await put(mirror, oldSet);
      final intent = File('${mirror.path}.tmp');
      await put(intent, pending);
      final stop = await Directory('${primary.path}.tmp').create();
      await expectLater(open().load(), throwsA(isA<FileSystemException>()));
      expect(await intent.readAsBytes(), orderedEquals(pending));
      await stop.delete();
      await checkRecovery();
    },
  );

  test(
    'a retired founder snapshot cannot bypass later signed deletions',
    () async {
      final signed = me.copyWith(
        accountKeyPublicBase64: 'signed',
        accountUpgrade: {'proof': 'upgrade'},
      );
      final upgraded = (await store.load()).copyWith(identity: signed);
      await store.save(upgraded);
      store.stageSavedDeletion(signed, ['forgotten']);
      await store.save(upgraded);
      final restored = open();
      final image = await restored.load();
      expect(image.conversations.single.messages.single.id, 'retained');
      expect(restored.suppressSaved(signed, 'forgotten'), isTrue);
      await put(vault, oldVault);
      await expectLater(open().load(), blocked);
      await floor.delete();
      await expectLater(open().load(), blocked);
    },
  );

  test(
    'unsupported record formats and excess bytes never truncate the set',
    () async {
      expect(
        () => store.stageSavedDeletion(me, [
          for (var i = 0; i < 1000; i++) '$i-${'x' * 120}',
        ]),
        throwsStateError,
      );
      expect(store.suppressSaved(me, 'anything'), isFalse);
      await removeRow();
      await put(mirror, [67, 83, 68, 3, 0]);
      await expectLater(open().load(), blocked);
    },
  );

  for (final broken in ['missing', 'corrupt', 'write failure']) {
    test('backup recovery publishes staged deletion evidence first ($broken)', () async {
      await store.save(original.copyWith(localeCode: 'en'));
      store.stageSavedDeletion(me, ['forgotten']);
      if (broken == 'missing') {
        await vault.delete();
      } else {
        await put(vault, [0, 1, 2]);
      }
      final backup = File('${vault.path}.bak');
      final previous = await backup.readAsBytes();
      if (broken == 'write failure') {
        final stop = await Directory('${mirror.path}.tmp').create();
        await expectLater(store.load(), throwsA(isA<FileSystemException>()));
        expect(await vault.readAsBytes(), [0, 1, 2]);
        expect(await backup.readAsBytes(), previous);
        await stop.delete();
      }
      final loaded = await store.load();
      expect(loaded.conversations.single.messages.single.id, 'retained');
      expect(await backup.readAsBytes(), previous);
      await receipt.copy(retained.path);
      final fresh = open(restore: true);
      final latest = await fresh.load();
      expect(latest.conversations.single.messages.single.id, 'retained');
      expect(fresh.suppressSaved(me, 'forgotten'), isTrue);
      await legacySave(original);
      await checkRecovery();
    });
  }

  for (final review in [false, true]) {
    test('a save queued behind protected open cannot restore an unfiltered row (review=$review)', () async {
      await removeRow();
      final before = await vault.readAsBytes();
      final backup = File('${vault.path}.bak');
      final prior = await backup.readAsBytes();
      final reader = open();
      final restoring = reader.load();
      final stale = review
          ? reader.saveContactDecision(original, () => true)
          : reader.save(original);
      final rejected = expectLater(stale, blocked);
      final opened = await restoring;
      expect(opened.conversations.single.messages.single.id, 'retained');
      await rejected;
      expect(await vault.readAsBytes(), orderedEquals(before));
      expect(await backup.readAsBytes(), orderedEquals(prior));
      await reader.save(opened.copyWith(localeCode: 'de'));
      expect((await open().load()).localeCode, 'de');
      await checkRecovery();
    });
  }

  test('a save queued behind an ordinary open still commits', () async {
    final path = File('${root.path}/ordinary');
    final reader = VaultStore(vaultFileProvider: () async => path, keyProvider: keys);
    await reader.save(original);
    final opening = reader.load();
    final pending = reader.save(original.copyWith(localeCode: 'de'));
    expect((await opening).localeCode, original.localeCode);
    await pending;
    final updated = await reader.load();
    expect(updated.localeCode, 'de');
    expect(updated.conversations.single.messages.length, 2);
    expect(updated.savedDeletionMarker, isNull);
  });

  test('live Saved recovery remembers a committed generation after disk rollback', () async {
    final oldFloor = await floor.readAsBytes();
    final oldReceipt = await receipt.readAsBytes();
    await removeRow();
    final fresh = {
      for (final item in [primary, mirror, floor, receipt, vault])
        item: await item.readAsBytes(),
    };
    await put(vault, oldVault);
    await put(primary, oldSet);
    await put(mirror, oldSet);
    await put(floor, oldFloor);
    await put(receipt, oldReceipt);
    // A session which saw the deletion still has an independent witness.
    await expectLater(store.load(), blocked);
    await expectLater(store.save(original), blocked);
    expect(await vault.readAsBytes(), orderedEquals(oldVault));
    expect(await receipt.readAsBytes(), orderedEquals(oldReceipt));
    for (final entry in fresh.entries) {
      await put(entry.key, entry.value);
    }
    final image = await store.load();
    expect(image.conversations.single.messages.single.id, 'retained');
    expect(store.suppressSaved(me, 'forgotten'), isTrue);
    await store.save(image);
    await checkRecovery();
  });

  test('live Saved recovery keeps a staged deletion but never regresses a committed one', () async {
    final oldFloor = await floor.readAsBytes();
    final oldReceipt = await receipt.readAsBytes();
    await removeRow();
    store.stageSavedDeletion(me, ['retained']);
    final loaded = await store.load();
    expect(loaded.conversations.single.messages, isEmpty);
    await put(vault, oldVault);
    await put(primary, oldSet);
    await put(mirror, oldSet);
    await put(floor, oldFloor);
    await put(receipt, oldReceipt);
    await expectLater(store.load(), blocked);
    await expectLater(store.save(loaded), blocked);
  });

  test('live Saved recovery cannot reenroll after every file disappears', () async {
    await removeRow();
    final backup = File('${vault.path}.bak');
    final fresh = {
      for (final item in [primary, mirror, floor, receipt, vault, backup])
        item: await item.readAsBytes(),
    };
    for (final file in fresh.keys) {
      await file.delete();
    }
    await primary.parent.delete();
    await floor.parent.delete();
    await expectLater(store.load(), blocked);
    await expectLater(store.save(original), blocked);
    expect(await vault.exists(), isFalse);
    for (final entry in fresh.entries) {
      await put(entry.key, entry.value);
    }
    expect((await store.load()).conversations.single.messages.single.id, 'retained');
  });

  test('live Saved recovery accepts a newer cumulative set for the same profile', () async {
    final reader = open();
    await reader.load();
    await removeRow();
    final current = await reader.load();
    expect(current.conversations.single.messages.single.id, 'retained');
    expect(reader.suppressSaved(me, 'forgotten'), isTrue);
    await reader.save(current);
    await checkRecovery();
  });

  test('a failed live recovery stays locked if the evidence disappears', () async {
    await removeRow();
    await legacySave(original);
    final current = {
      for (final item in [primary, mirror, floor, receipt])
        item: await item.readAsBytes(),
    };
    final observer = open();
    await primary.delete();
    await mirror.delete();
    await expectLater(observer.load(), blocked);
    await floor.delete();
    await receipt.delete();
    await primary.parent.delete();
    await floor.parent.delete();
    await expectLater(observer.load(), blocked);
    await expectLater(observer.save(original), blocked);
    for (final entry in current.entries) {
      await put(entry.key, entry.value);
    }
    final image = await observer.load();
    expect(image.conversations.single.messages.single.id, 'retained');
    expect(observer.suppressSaved(me, 'forgotten'), isTrue);
  });

  test('a live reader accepts a cumulative founder upgrade only forwards', () async {
    await removeRow();
    final observer = open();
    await observer.load();
    final earlier = {
      for (final item in [primary, mirror, floor, receipt, vault])
        item: await item.readAsBytes(),
    };
    final signed = me.copyWith(
      accountKeyPublicBase64: 'signed',
      accountUpgrade: {'proof': 'upgrade'},
    );
    final upgraded = (await store.load()).copyWith(identity: signed);
    await store.save(upgraded);
    store.stageSavedDeletion(signed, ['retained']);
    await store.save(upgraded);
    final image = await observer.load();
    expect(image.conversations.single.messages, isEmpty);
    for (final entry in earlier.entries) {
      await put(entry.key, entry.value);
    }
    await expectLater(observer.load(), blocked);
    await expectLater(observer.save(original), blocked);
  });

  IdentityRecord linkedPhone() => me.copyWith(
    accountId: 'joined-account',
    accountKeyPublicBase64: 'signed-on-another-device',
    accountDeviceList: {'verified': true},
  );

  IdentityRecord upgradedFounder() => me.copyWith(
    accountKeyPublicBase64: 'signed',
    accountUpgrade: {'proof': 'upgrade'},
  );

  Future<Map<String, List<int>>> recoveryFiles() async => {
    await for (final entity in root.list(recursive: true))
      if (entity is File) entity.path: await entity.readAsBytes(),
  };

  test('a founder upgrade respects an intent ahead of the receipt', () async {
    final stale = open();
    final pending = (await stale.load()).copyWith(identity: upgradedFounder());
    final oldFloor = await floor.readAsBytes();
    final oldReceipt = await receipt.readAsBytes();
    await removeRow();
    final latest = await mirror.readAsBytes();
    await put(vault, oldVault);
    await put(primary, oldSet);
    await put(mirror, oldSet);
    await put(floor, oldFloor);
    await put(receipt, oldReceipt);
    await put(File('${mirror.path}.tmp'), latest);
    final before = await recoveryFiles();
    await expectLater(stale.save(pending), blocked);
    expect(await recoveryFiles(), before);
    await checkRecovery();
  });

  test('retrying a founder upgrade rechecks the previous account', () async {
    final stale = open();
    final pending = (await stale.load()).copyWith(identity: upgradedFounder());
    final barrier = await Directory('${vault.path}.tmp').create();
    await expectLater(stale.save(pending), throwsA(isA<FileSystemException>()));
    await barrier.delete();
    final oldReceipt = await receipt.readAsBytes();
    await removeRow();
    await put(receipt, oldReceipt);
    final before = await recoveryFiles();
    await expectLater(stale.save(pending), blocked);
    expect(await recoveryFiles(), before);
    await checkRecovery();
  });

  for (final firstLink in [false, true]) {
    test('retirement checks prior replicas before repair link=$firstLink', () async {
      final originalFiles = await recoveryFiles();
      await removeRow();
      final newerSet = await primary.readAsBytes();
      final newerFloor = await floor.readAsBytes();
      for (final entry in originalFiles.entries) {
        await put(File(entry.key), entry.value);
      }
      final upgrading = open();
      final meNext = firstLink ? linkedPhone() : upgradedFounder();
      final image = (await upgrading.load()).copyWith(identity: meNext);
      if (firstLink) upgrading.bindSavedLink(me, image);
      // The signed image exists but its receipt and retirement are pending.
      final barrier = await Directory('${receipt.path}.tmp').create();
      await expectLater(upgrading.save(image), throwsA(isA<FileSystemException>()));
      await barrier.delete();
      for (final target in [primary, mirror, floor]) {
        for (final suffix in ['', '.tmp', '.replace-old']) {
          final path = File('${target.path}$suffix');
          final saved = await path.exists() ? await path.readAsBytes() : null;
          await put(path, target == floor ? newerFloor : newerSet);
          final before = await recoveryFiles();
          final reader = open();
          await expectLater(reader.load(), blocked);
          await expectLater(reader.save(image), blocked);
          expect(await recoveryFiles(), before);
          if (saved == null) {
            await path.delete();
          } else {
            await put(path, saved);
          }
        }
      }
      final fresh = open();
      final restored = await fresh.load();
      expect(restored.identity!.accountId, meNext.accountId);
      expect(restored.conversations.single.messages, hasLength(2));
      await fresh.save(restored);
      expect((await open().load()).identity!.accountId, meNext.accountId);
    });
  }

  test('a partial retirement accepts a verified cumulative successor', () async {
    await removeRow();
    final upgrade = (await store.load()).copyWith(identity: upgradedFounder());
    final stop = await Directory('${primary.path}.tmp').create();
    await expectLater(store.save(upgrade), throwsA(isA<FileSystemException>()));
    await stop.delete();
    final restored = await open().load();
    expect(restored.conversations.single.messages.single.id, 'retained');
    expect((await open().load()).conversations.single.messages.single.id, 'retained');
  });

  for (final stopAt in ['none', 'primary', 'receipt', 'retirement']) {
    test('first Saved link resumes on the correct side of $stopAt', () async {
      final linked = linkedPhone();
      final image = (await store.load()).copyWith(identity: linked);
      final previous = await receipt.readAsBytes();
      store.bindSavedLink(me, image);
      if (stopAt != 'none') {
        final stop = switch (stopAt) {
          'primary' => vault,
          'receipt' => receipt,
          _ => mirror,
        };
        final hold = await Directory('${stop.path}.tmp').create();
        await expectLater(store.save(image), throwsA(isA<FileSystemException>()));
        await hold.delete();
        if (stopAt == 'primary') {
          expect(await receipt.readAsBytes(), previous);
          expect(await vault.readAsBytes(), oldVault);
          final resumed = open();
          final original = await resumed.load();
          expect(original.identity!.accountId, me.accountId);
          resumed.bindSavedLink(me, image);
          await resumed.save(image);
        } else if (stopAt == 'receipt') {
          expect(await receipt.readAsBytes(), previous);
        }
      } else {
        await store.save(image);
      }
      final fresh = open();
      final reopened = await fresh.load();
      expect(reopened.identity!.accountId, linked.accountId);
      expect(reopened.conversations.single.messages, hasLength(2));
      expect(await receipt.readAsBytes(), isNot(orderedEquals(previous)));
      fresh.stageSavedDeletion(linked, ['forgotten']);
      await fresh.save(reopened);
      await receipt.copy(retained.path);
      final again = open(restore: true);
      final restored = await again.load();
      expect(restored.conversations.single.messages.single.id, 'retained');
      expect(again.suppressSaved(linked, 'forgotten'), isTrue);
      expect(again.suppressSaved(me, 'forgotten'), isFalse);
      await put(vault, oldVault);
      await put(receipt, previous);
      await expectLater(open().load(), blocked);
    });
  }

  test('a first link cannot inherit staged, durable or intervening removals', () async {
    final stale = open();
    final linked = linkedPhone();
    final image = (await stale.load()).copyWith(identity: linked);
    stale.bindSavedLink(me, image);
    store.stageSavedDeletion(me, ['forgotten']);
    expect(() => store.bindSavedLink(me, image), throwsA(isA<SavedRecoveryRequired>()));
    await store.save(original);
    expect(() => store.bindSavedLink(me, image), throwsA(isA<SavedRecoveryRequired>()));
    final latest = await vault.readAsBytes();
    await expectLater(stale.save(image), blocked);
    expect(await vault.readAsBytes(), latest);
    await checkRecovery();
  });

  test('a first link requires unchanged installation keys and profile', () async {
    final linked = linkedPhone();
    for (final change in [
      {'deviceId': 'other'},
      {'publicKeyBase64': 'other-key'},
      {'createdAt': '2026-03-01T00:00:00Z'},
    ]) {
      final other = IdentityRecord.fromJson({...linked.toJson(), ...change});
      expect(
        () => store.bindSavedLink(me, original.copyWith(identity: other)),
        throwsA(isA<SavedRecoveryRequired>()),
      );
    }
    await expectLater(store.save(original.copyWith(identity: linked)), blocked);
    await checkRecovery(deleted: false);
  });

  test('a failed primary followed by an old deletion blocks a first-link retry', () async {
    final joining = open();
    final pending = (await joining.load()).copyWith(identity: linkedPhone());
    joining.bindSavedLink(me, pending);
    final stop = await Directory('${vault.path}.tmp').create();
    await expectLater(joining.save(pending), throwsA(isA<FileSystemException>()));
    await stop.delete();
    await removeRow();
    final latest = await vault.readAsBytes();
    await expectLater(joining.save(pending), blocked);
    expect(await vault.readAsBytes(), latest);
    await checkRecovery();
  });

  test('signed replacements cannot pass as a first link, even when empty', () async {
    final linked = linkedPhone();
    final image = original.copyWith(identity: linked);
    store.bindSavedLink(me, image);
    await store.save(image);
    store.checkSavedLink(linked, linked.accountId, linked.accountKeyPublicBase64!);
    expect(
      () => store.checkSavedLink(linked, 'another', 'another-key'),
      throwsA(isA<SavedRecoveryRequired>()),
    );
    final latest = await open().load();
    expect(latest.identity!.accountId, linked.accountId);
  });

  for (final extend in [false, true]) {
    test('Saved rejects a reordered prefix (extended=$extend)', () async {
      final originalFloor = await floor.readAsBytes();
      final originalReceipt = await receipt.readAsBytes();
      store.stageSavedDeletion(me, ['first', 'second']);
      await store.save(original);
      final divergent = await mirror.readAsBytes();

      await put(primary, oldSet);
      await put(mirror, oldSet);
      await put(floor, originalFloor);
      await put(receipt, originalReceipt);
      await put(vault, oldVault);
      final other = open();
      final before = await other.load();
      other.stageSavedDeletion(me, ['second', 'first']);
      await other.save(before);
      if (extend) {
        other.stageSavedDeletion(me, ['third']);
        await other.save(before);
      }
      await put(mirror, divergent);
      await expectLater(open().load(), blocked);
      expect(await mirror.readAsBytes(), orderedEquals(divergent));
    });
  }

  for (final point in ['mirror.tmp', 'mirror', 'receipt.tmp']) {
    test('an unchanged Saved writer must respect a newer $point', () async {
      final older = open();
      final reviewer = open();
      final stale = (await older.load()).copyWith(localeCode: 'de');
      final reviewed = await reviewer.load();
      final oldFloor = await floor.readAsBytes();
      final oldReceipt = await receipt.readAsBytes();
      await removeRow();
      final newerSet = await mirror.readAsBytes();
      final newerReceipt = await receipt.readAsBytes();
      // The vault, floor and live receipt still describe the previous set.
      await put(vault, oldVault);
      await put(primary, oldSet);
      await put(mirror, oldSet);
      await put(floor, oldFloor);
      await put(receipt, oldReceipt);
      final intent = switch (point) {
        'mirror.tmp' => File('${mirror.path}.tmp'),
        'receipt.tmp' => File('${receipt.path}.tmp'),
        _ => mirror,
      };
      final receiptOnly = point == 'receipt.tmp';
      final evidence = receiptOnly ? newerReceipt : newerSet;
      await put(intent, evidence);
      final backup = File('${vault.path}.bak');
      final before = await backup.readAsBytes();

      await expectLater(older.save(stale), blocked);
      expect(older.suppressSaved(me, 'forgotten'), isTrue);
      await expectLater(
        reviewer.saveContactDecision(reviewed, () => true),
        blocked,
      );
      expect(reviewer.suppressSaved(me, 'forgotten'), isTrue);
      expect(await vault.readAsBytes(), orderedEquals(oldVault));
      expect(await backup.readAsBytes(), orderedEquals(before));
      expect(await intent.readAsBytes(), orderedEquals(evidence));
      if (receiptOnly) {
        await expectLater(older.load(), blocked);
        await put(mirror, newerSet);
      }
      final reopened = await older.load();
      expect(reopened.conversations.single.messages.single.id, 'retained');
      await older.save(reopened);
      await checkRecovery();
    });
  }

  for (final copy in ['primary', 'mirror']) {
    test('an unchanged Saved writer rechecks a changed $copy', () async {
      await removeRow();
      final opened = await store.load();
      await store.save(opened);
      final before = await vault.readAsBytes();
      final target = copy == 'primary' ? primary : mirror;
      final broken = await target.readAsBytes();
      broken[broken.length - 1] ^= 1;
      await put(target, broken);

      await expectLater(store.save(opened), blocked);
      expect(await vault.readAsBytes(), orderedEquals(before));
      expect(await target.readAsBytes(), orderedEquals(broken));
      final recovered = await store.load();
      expect(recovered.conversations.single.messages.single.id, 'retained');
      expect(await primary.readAsBytes(), await mirror.readAsBytes());
      await store.save(recovered);
      await checkRecovery();
    });
  }

  for (final review in [false, true]) {
    test(
      'a staged Saved writer blocks replay until a verified reload review=$review',
      () async {
        final stale = open();
        final image = await stale.load();
        stale.stageSavedDeletion(me, ['forgotten']);
        await removeRow();
        await removeRow('retained');
        final current = await vault.readAsBytes();
        final proof = await receipt.readAsBytes();
        final write = review
            ? stale.saveContactDecision(image, () => true)
            : stale.save(image);
        await expectLater(write, blocked);
        expect(stale.suppressSaved(me, 'retained'), isTrue);
        expect(stale.suppressSaved(me, 'unrelated'), isTrue);
        expect(() => stale.stageSavedDeletion(me, ['next']), blocked);
        await expectLater(stale.save(image), blocked);
        expect(await vault.readAsBytes(), orderedEquals(current));
        expect(await receipt.readAsBytes(), orderedEquals(proof));
        final verified = await stale.load();
        expect(verified.conversations.single.messages, isEmpty);
        expect(stale.suppressSaved(me, 'unrelated'), isFalse);
        expect(stale.suppressSaved(me, 'retained'), isTrue);
        await stale.save(verified);
      },
    );
  }

  for (final staged in [false, true]) {
    test(
      'a rejected Saved write remembers newer disk evidence staged=$staged',
      () async {
        final stale = open();
        final image = await stale.load();
        final files = [primary, mirror, floor, receipt, vault];
        final earlier = {
          for (final file in files) file: await file.readAsBytes(),
        };
        if (staged) stale.stageSavedDeletion(me, ['forgotten']);
        await removeRow();
        await removeRow('retained');
        final latest = {
          for (final file in files) file: await file.readAsBytes(),
        };
        await expectLater(stale.save(image), blocked);
        // A retry must respect even a generation first seen during a failed save.
        for (final entry in earlier.entries) {
          await put(entry.key, entry.value);
        }
        await expectLater(stale.load(), blocked);
        await expectLater(stale.save(image), blocked);
        for (final entry in earlier.entries) {
          expect(await entry.key.readAsBytes(), orderedEquals(entry.value));
        }
        for (final entry in latest.entries) {
          await put(entry.key, entry.value);
        }
        final verified = await stale.load();
        expect(verified.conversations.single.messages, isEmpty);
        expect(stale.suppressSaved(me, 'unrelated'), isFalse);
        await stale.save(verified);
      },
    );
  }

  for (final evidence in ['receipt', 'floor', 'vault']) {
    for (final write in [false, true]) {
      if (evidence == 'vault' && write) continue;
      test(
        'Saved keeps a newer authenticated $evidence after interruption write=$write',
        () async {
          final stale = open();
          final image = await stale.load();
          final files = [primary, mirror, floor, receipt, vault];
          final earlier = {
            for (final file in files) file: await file.readAsBytes(),
          };
          await removeRow();
          final latest = {
            for (final file in files) file: await file.readAsBytes(),
          };
          final witness = switch (evidence) {
            'receipt' => receipt,
            'floor' => floor,
            _ => vault,
          };
          for (final entry in earlier.entries) {
            if (entry.key != witness) await put(entry.key, entry.value);
          }
          if (write) {
            await expectLater(stale.save(image), blocked);
          } else {
            await expectLater(stale.load(), blocked);
          }
          // Losing the only surviving marker cannot make the older set current.
          await put(witness, earlier[witness]!);
          await expectLater(stale.load(), blocked);
          expect(stale.suppressSaved(me, 'forgotten'), isTrue);
          await expectLater(stale.save(image), blocked);
          for (final entry in earlier.entries) {
            expect(await entry.key.readAsBytes(), orderedEquals(entry.value));
          }
          for (final entry in latest.entries) {
            await put(entry.key, entry.value);
          }
          final verified = await stale.load();
          expect(verified.conversations.single.messages.single.id, 'retained');
          expect(stale.suppressSaved(me, 'retained'), isFalse);
          await stale.save(verified);
        },
      );
    }
  }

  for (final covers in [false, true]) {
    test(
      'a signed upgrade must cover the observed founder marker covers=$covers',
      () async {
        final observer = open();
        await observer.load();
        final files = [primary, mirror, floor, receipt, vault];
        final earlier = {
          for (final file in files) file: await file.readAsBytes(),
        };
        await removeRow();
        final latest = {
          for (final file in files) file: await file.readAsBytes(),
        };
        for (final entry in earlier.entries) {
          if (entry.key != receipt) await put(entry.key, entry.value);
        }
        await expectLater(observer.load(), blocked);
        for (final entry in (covers ? latest : earlier).entries) {
          await put(entry.key, entry.value);
        }
        final upgrading = open();
        final image = await upgrading.load();
        if (!covers) {
          // Same owner, lineage and generation, different deletion.
          upgrading.stageSavedDeletion(me, ['retained']);
          await upgrading.save(image);
        }
        final signed = upgradedFounder();
        await upgrading.save(
          (await upgrading.load()).copyWith(identity: signed),
        );
        final expected = await vault.readAsBytes();
        if (covers) {
          final verified = await observer.load();
          expect(verified.conversations.single.messages.single.id, 'retained');
          expect(observer.suppressSaved(signed, 'forgotten'), isTrue);
          expect(observer.suppressSaved(signed, 'retained'), isFalse);
        } else {
          await expectLater(observer.load(), blocked);
          expect(observer.suppressSaved(signed, 'anything'), isTrue);
        }
        expect(await vault.readAsBytes(), orderedEquals(expected));
      },
    );
  }

  test('a stale second writer cannot discard a newer generation', () async {
    final older = open();
    final image = await older.load();
    await removeRow();
    older.stageSavedDeletion(me, ['retained']);
    await expectLater(older.save(image), blocked);
    await checkRecovery();
  });

  test(
    'replacing account or device keys cannot inherit or overwrite evidence',
    () async {
      await removeRow();
      for (final change in [
        {'accountId': 'another'},
        {'deviceId': 'other'},
        {'publicKeyBase64': 'other-key'},
        {'accountKeyPublic': 'replacement'},
      ]) {
        final replacement = IdentityRecord.fromJson({
          ...me.toJson(),
          ...change,
        });
        expect(store.suppressSaved(replacement, 'forgotten'), isFalse);
        await expectLater(
          store.save(original.copyWith(identity: replacement)),
          blocked,
        );
      }
      await checkRecovery();
    },
  );

  test(
    'same key and profile cannot import a different vault lineage',
    () async {
      await removeRow();
      final held = await vault.readAsBytes();
      await primary.delete();
      await mirror.delete();
      await floor.delete();
      await vault.delete();
      await File('${vault.path}.bak').delete();
      await expectLater(open().load(), blocked);
      await primary.parent.delete();
      await floor.parent.delete();
      await receipt.delete();
      final another = open(trial: true);
      await another.load();
      await another.save(original);
      await put(vault, held);
      await expectLater(open().load(), blocked);
    },
  );

  test('legacy V1 keeps every id and interrupted migration resumes', () async {
    final owner = hashes.sha256
        .convert(
          utf8.encode(
            jsonEncode([
              me.deviceId,
              me.publicKeyBase64,
              me.signingPublicKeyBase64,
              me.accountId,
              me.accountKeyPublicBase64,
            ]),
          ),
        )
        .toString();
    final box = await Chacha20.poly1305Aead().encrypt(
      utf8.encode(jsonEncode(['forgotten'])),
      secretKey: SecretKey(await keys.readOrCreateKey()),
      aad: utf8.encode('conest.saved.local.v1/$owner'),
    );
    await legacySave(original);
    await receipt.delete();
    await put(primary, box.concatenation());
    await mirror.delete();
    await floor.delete();
    final stop = await Directory('${floor.path}.tmp').create();
    await expectLater(open().load(), throwsA(isA<FileSystemException>()));
    await stop.delete();
    await checkRecovery();
    expect(await floor.exists(), isTrue);
  });

  test(
    'an unmarked existing profile must never implicitly enroll empty',
    () async {
      await legacySave(original);
      await primary.delete();
      await mirror.delete();
      await floor.delete();
      await expectLater(open(trial: true).load(), blocked);
      await expectLater(open().load(), blocked);
      await primary.parent.delete();
      await floor.parent.delete();
      await expectLater(open().load(), blocked);
      await expectLater(open().save(original), blocked);
      await receipt.delete();
      await expectLater(open(restore: true).load(), blocked);
      // Without any local enrollment evidence the ordinary legacy open
      // is indistinguishable from a never-enrolled installation.
      expect((await open().load()).identity?.deviceId, me.deviceId);
    },
  );

  test(
    'a fresh or stale store cannot write over an enrolled profile',
    () async {
      final stale = open();
      final earlier = await stale.load();
      await removeRow();
      await expectLater(open().save(original), blocked);
      await expectLater(stale.save(earlier), blocked);
      final other = IdentityRecord.fromJson({
        ...me.toJson(),
        'createdAt': '2026-03-04T00:00:00Z',
      });
      await expectLater(
        store.save(original.copyWith(identity: other)),
        blocked,
      );
      expect(store.suppressSaved(other, 'forgotten'), isFalse);
      await checkRecovery();
    },
  );

  for (final problem in [
    'missing',
    'damaged',
    'set',
    'floor',
    'other lineage',
  ]) {
    for (final external in [false, true]) {
      test('protected restore verifies both receipts ($problem, external=$external)', () async {
        await removeRow();
        await receipt.copy(retained.path);
        final target = external ? retained : receipt;
        final current = await receipt.readAsBytes();
        await legacySave(original);
        final unchanged = await vault.readAsBytes();
        switch (problem) {
          case 'missing':
            await target.delete();
          case 'damaged':
            await put(target, [...current]..last ^= 1);
          case 'floor':
            await put(target, await floor.readAsBytes());
          case 'set':
            await put(target, await primary.readAsBytes());
          case 'other lineage':
            final other = VaultStore(
              vaultFileProvider: () async => File('${root.path}/other'),
              keyProvider: keys,
              enableSavedDeletionTrial: true,
            );
            await other.load();
            await other.save(original);
            await put(
              target,
              await File('${root.path}/other.saved-recovery').readAsBytes(),
            );
        }
        final locked = open(restore: true);
        if (!external && problem == 'missing') {
          // A separately verified copy can restore a missing local receipt.
          final image = await locked.load();
          expect(image.conversations.single.messages.single.id, 'retained');
          expect(await receipt.exists(), isTrue);
          return;
        }
        await expectLater(locked.load(), blocked);
        await expectLater(locked.save(original), blocked);
        expect(locked.suppressSaved(me, 'anything'), isTrue);
        expect(await vault.readAsBytes(), orderedEquals(unchanged));
        await put(target, current);
        final restored = await locked.load();
        expect(restored.conversations.single.messages.single.id, 'retained');
        expect(locked.suppressSaved(me, 'forgotten'), isTrue);
      });
    }
  }

  test('Saved package export is explicit and never replaces an existing backup', () async {
    final destination = await Directory.systemTemp.createTemp('saved-external-');
    addTearDown(() => destination.delete(recursive: true));
    final backup = File('${destination.path}/backup');
    final path = File('${destination.path}/recovery');
    await put(backup, [1, 2, 3]);
    await removeRow();
    final proof = await store.exportSavedRecovery(me);
    expect(proof.current, isTrue);
    await expectLater(proof.saveNew(retained), blocked);
    expect(await retained.exists(), isFalse);
    await expectLater(proof.saveNew(backup), throwsA(isA<FileSystemException>()));
    expect(await backup.readAsBytes(), [1, 2, 3]);
    if (!Platform.isWindows) {
      final linked = await Link('${destination.path}/profile').create(root.path);
      await expectLater(proof.saveNew(File('${linked.path}/new')), blocked);
      expect(await File('${root.path}/new').exists(), isFalse);
    }
    await proof.saveNew(path);
    expect(await path.readAsBytes(), orderedEquals(proof.bytes));
    final text = utf8.decode(proof.bytes, allowMalformed: true);
    for (final sensitive in ['forgotten', 'retained', 'Laptop', root.path, 'account']) {
      expect(text, isNot(contains(sensitive)));
    }
    final late = File('${destination.path}/late');
    store.stageSavedDeletion(me, ['retained']);
    expect(proof.current, isFalse);
    await expectLater(proof.saveNew(late), blocked);
    await expectLater(store.exportSavedRecovery(me), blocked);
    expect(await late.exists(), isFalse);
    await store.save(original);
    expect((await store.exportSavedRecovery(me)).current, isTrue);
  });

  test('a withdrawn owner or lost local witness prevents export', () async {
    var active = true;
    final proof = await store.exportSavedRecovery(me, active: () => active);
    active = false;
    expect(proof.current, isFalse);
    await expectLater(store.exportSavedRecovery(me, active: () => active), blocked);
    await receipt.delete();
    await expectLater(store.exportSavedRecovery(me), blocked);
    expect(await receipt.exists(), isFalse);
    expect(store.hasSavedRecovery(me), isFalse);
    expect(store.suppressSaved(me, 'retained'), isTrue);
  });

  for (final anchor in ['vault', 'older vault', 'floor', 'receipt', 'replica', 'none']) {
    test('Saved package restores missing companions with $anchor evidence', () async {
      await removeRow();
      await put(retained, (await store.exportSavedRecovery(me)).bytes);
      if (anchor == 'older vault') {
        await put(vault, oldVault);
      } else if (anchor != 'vault') {
        await legacySave(original);
      }
      if (anchor != 'replica') await primary.delete();
      await mirror.delete();
      if (anchor != 'floor') await floor.delete();
      if (anchor != 'receipt') await receipt.delete();
      final before = await vault.readAsBytes();
      final recovery = open(restore: true);
      if (anchor == 'none') {
        await expectLater(recovery.load(), blocked);
        for (final file in [primary, mirror, floor, receipt]) {
          expect(await file.exists(), isFalse);
        }
        expect(await vault.readAsBytes(), orderedEquals(before));
        expect(recovery.suppressSaved(me, 'retained'), isTrue);
        return;
      }
      final image = await recovery.load();
      expect(image.conversations.single.messages.single.id, 'retained');
      expect(await vault.readAsBytes(), orderedEquals(before));
      for (final file in [primary, mirror, floor, receipt]) {
        expect(await file.exists(), isTrue);
      }
      await checkRecovery();
    });
  }

  test('Saved package rejects tampering, foreign pairs and trailing bytes before repair', () async {
    final earlier = (await store.exportSavedRecovery(me)).bytes;
    await removeRow();
    final packet = (await store.exportSavedRecovery(me)).bytes;
    final before = await vault.readAsBytes();
    final cut = 6 + (packet[4] << 8 | packet[5]);
    final oldCut = 6 + (earlier[4] << 8 | earlier[5]);
    await primary.delete();
    await mirror.delete();
    await floor.delete();
    await receipt.delete();
    for (final invalid in [
      packet.sublist(0, packet.length - 1),
      [...packet, 0],
      [...packet]..[4] = 4,
      [...packet]..[3] = 2,
      [...packet]..[cut - 1] ^= 1,
      [...packet]..[cut + 5] ^= 1,
      [...earlier.take(oldCut), ...packet.skip(cut)],
      [...packet.take(cut), ...earlier.skip(oldCut)],
      earlier,
      List.filled(100 * 1024, 0),
    ]) {
      await put(retained, invalid);
      await expectLater(open(restore: true).load(), blocked);
      for (final file in [primary, mirror, floor, receipt]) {
        expect(await file.exists(), isFalse);
      }
      expect(await vault.readAsBytes(), orderedEquals(before));
    }
    await put(retained, packet);
    final verified = await open(restore: true).load();
    expect(verified.conversations.single.messages.single.id, 'retained');
  });

  test('Saved package cannot replace damaged evidence or lower a picker floor', () async {
    final earlier = (await store.exportSavedRecovery(me)).bytes;
    await removeRow();
    final packet = (await store.exportSavedRecovery(me)).bytes;
    final session = SavedRecoverySession();
    VaultStore retry() => VaultStore(
      vaultFileProvider: () async => vault, keyProvider: keys,
      requiredSavedReceipt: retained, savedRecovery: session,
    );
    await put(retained, packet);
    await put(primary, [2, 3, 4]);
    await mirror.delete();
    await expectLater(retry().load(), blocked);
    expect(await primary.readAsBytes(), [2, 3, 4]);
    expect(await mirror.exists(), isFalse);
    await primary.delete();
    await receipt.delete();
    await floor.delete();
    await put(vault, oldVault);
    await put(retained, earlier);
    await expectLater(retry().load(), blocked);
    expect(await primary.exists(), isFalse);
    expect(await mirror.exists(), isFalse);
    await put(retained, packet);
    final image = await retry().load();
    expect(image.conversations.single.messages.single.id, 'retained');
    await checkRecovery();
  });

  test('an older Saved package cannot erase independently verified local deletions', () async {
    await put(retained, (await store.exportSavedRecovery(me)).bytes);
    await removeRow();
    final before = await primary.readAsBytes();
    final image = await open(restore: true).load();
    expect(image.conversations.single.messages.single.id, 'retained');
    expect(await primary.readAsBytes(), orderedEquals(before));
  });

  test('protected recovery stays locked with both receipts missing', () async {
    await removeRow();
    await legacySave(original);
    await receipt.delete();
    final before = await vault.readAsBytes();
    final locked = open(restore: true);
    await expectLater(locked.load(), blocked);
    await expectLater(locked.save(original), blocked);
    expect(await receipt.exists(), isFalse);
    expect(await vault.readAsBytes(), orderedEquals(before));
  });

  test('a protected restore cannot use its own receipt or staging files as independent proof', () async {
    await removeRow();
    final confirmed = await receipt.readAsBytes();
    final before = await vault.readAsBytes();
    for (final suffix in ['', '.replace-old', '.tmp']) {
      final local = File('${receipt.path}$suffix');
      if (suffix.isNotEmpty) await put(local, confirmed);
      final locked = VaultStore(
        vaultFileProvider: () async => vault,
        keyProvider: keys,
        requiredSavedReceipt: local,
      );
      await expectLater(locked.load(), blocked);
      expect(await local.readAsBytes(), orderedEquals(confirmed));
      expect(await vault.readAsBytes(), orderedEquals(before));
    }
    await receipt.copy(retained.path);
    expect((await open(restore: true).load()).conversations.single.messages.single.id, 'retained');
  });

  test('a link to local proof does not provide an independent lower bound', () async {
    await removeRow();
    await Link(retained.path).create(receipt.path);
    await expectLater(open(restore: true).load(), blocked);
    await Link(retained.path).delete();
    await receipt.copy(retained.path);
    await open(restore: true).load();
  }, skip: Platform.isWindows);

  test(
    'a separately retained receipt stops rollback of all vault copies',
    () async {
      final earlierReceipt = await receipt.readAsBytes();
      final earlierFloor = await floor.readAsBytes();
      await removeRow();
      final latest = await primary.readAsBytes();
      await receipt.copy(retained.path);
      final locked = VaultStore(
        vaultFileProvider: () async => vault,
        keyProvider: keys,
        requiredSavedReceipt: retained,
      );
      await legacySave(original);
      await put(receipt, earlierReceipt);
      await put(floor, earlierFloor);
      await put(primary, oldSet);
      await put(mirror, oldSet);
      await expectLater(locked.load(), blocked);
      await expectLater(locked.save(original), blocked);
      // A retry with an earlier copy of the retained file cannot erase
      // the newer, independently authenticated receipt already observed.
      final current = await retained.readAsBytes();
      await put(retained, earlierReceipt);
      await expectLater(locked.load(), blocked);
      await put(retained, current);
      expect(await receipt.readAsBytes(), earlierReceipt);
      expect(await primary.readAsBytes(), oldSet);
      await put(primary, latest);
      await put(mirror, latest);
      await receipt.delete();
      final verified = await locked.load();
      expect(verified.conversations.single.messages.single.id, 'retained');
      expect(await receipt.exists(), isTrue);
      await checkRecovery();
    },
  );

  test('Saved revisions distinguish cumulative coverage and unknown bodies', () {
    final expected = Platform.environment['CONEST_SAVED_REVISION_NATIVE'];
    if (expected != null) expect(SavedRevision.isNative, expected == '1');
    final compare = SavedRevision.compare;
    expect(compare(0, 0, 1, 0), SavedRevision.ahead);
    expect(compare(0, 0, 1, 2048), SavedRevision.ahead);
    expect(compare(0, 1, 1, 0), SavedRevision.conflict);
    expect(compare(1, 10, 1, 10), SavedRevision.exact);
    expect(compare(1, 10, 1, 8), SavedRevision.conflict);
    expect(compare(3, 12, 1, 10), SavedRevision.prefix);
    expect(compare(3, 11, 1, 10), SavedRevision.conflict);
    expect(compare(2, 11, 3, 10), SavedRevision.ahead);
    for (final invalid in [-1, 0, 1 << 53]) {
      expect(compare(0, 0, invalid, 1), SavedRevision.conflict);
    }
    for (final invalid in [-1, 2049]) {
      expect(compare(0, 0, 1, invalid), SavedRevision.conflict);
    }
  });

  for (final first in [
    'picker ahead',
    'local ahead',
    'damaged local',
    'vault alone',
    'floor alone',
    'receipt alone',
    'verified body',
  ]) {
    test('Saved picker retries preserve a verified floor after $first', () async {
      final earlierFloor = await floor.readAsBytes();
      final earlierReceipt = await receipt.readAsBytes();
      final prior = File('${root.path}/prior');
      await put(prior, earlierReceipt);
      await removeRow();
      final latest = await primary.readAsBytes();
      await receipt.copy(retained.path);
      final session = SavedRecoverySession();
      // The bootstrap creates a new key provider and store on every attempt.
      VaultStore attempt(File? selected, {File? profile}) => VaultStore(
        vaultFileProvider: () async => profile ?? vault,
        keyProvider: FileVaultKeyProvider(
          fileProvider: () async => File('${root.path}/key'),
        ),
        requiredSavedReceipt: selected,
        savedRecovery: session,
      );
      Future<void> staleSet() async {
        await legacySave(original);
        await put(floor, earlierFloor);
        await put(primary, oldSet);
        await put(mirror, oldSet);
      }

      if (first.endsWith(' alone')) {
        // A missing set fails before the ordinary receipt verification.
        // Leave exactly one authenticated local witness of the new deletion.
        await primary.delete();
        await mirror.delete();
        if (first != 'vault alone') await legacySave(original);
        if (first != 'floor alone') await floor.delete();
        if (first != 'receipt alone') await receipt.delete();
        await expectLater(attempt(prior).load(), blocked);
        await staleSet();
      } else if (first == 'verified body') {
        // Both replicas cover an older vault and proof. The damaged local
        // receipt prevents publication. A later retry cannot unsee the set.
        await legacySave(original);
        await put(floor, earlierFloor);
        await put(receipt, [1, 2, 3]);
        await expectLater(attempt(prior).load(), blocked);
        await staleSet();
      } else if (first == 'damaged local') {
        // The selected proof agrees, then the active receipt fails.
        await put(receipt, [1, 2, 3]);
        await expectLater(attempt(retained).load(), blocked);
        await staleSet();
      } else {
        await staleSet();
        if (first == 'picker ahead') await put(receipt, earlierReceipt);
        await expectLater(
          attempt(first == 'local ahead' ? null : retained).load(),
          blocked,
        );
      }
      await put(receipt, earlierReceipt);
      await expectLater(attempt(prior).load(), blocked);
      await expectLater(attempt(null).load(), blocked);
      expect(await receipt.readAsBytes(), orderedEquals(earlierReceipt));
      expect(await primary.readAsBytes(), orderedEquals(oldSet));

      // A different path cannot silently discard this attempt's bound.
      final other = File('${root.path}/other');
      await expectLater(attempt(prior, profile: other).load(), blocked);
      await expectLater(attempt(prior).load(), blocked);

      await put(primary, latest);
      await put(mirror, latest);
      final verified = await attempt(retained).load();
      expect(verified.conversations.single.messages.single.id, 'retained');
      // Opening the vault can succeed before a later bootstrap step fails.
      await staleSet();
      await put(receipt, earlierReceipt);
      await expectLater(attempt(prior).load(), blocked);
      await put(primary, latest);
      await put(mirror, latest);
      await attempt(retained).load();
      await checkRecovery();
    });
  }

  test('a damaged picker receipt cannot bind a later attempt', () async {
    final session = SavedRecoverySession();
    Future<VaultSnapshot> attempt() => VaultStore(
      vaultFileProvider: () async => vault,
      keyProvider: keys,
      requiredSavedReceipt: retained,
      savedRecovery: session,
    ).load();
    await put(retained, [1, 2, 3]);
    await expectLater(attempt(), blocked);
    await receipt.copy(retained.path);
    expect((await attempt()).conversations.single.messages, hasLength(2));
  });

  test('replacement cannot hide a newer pending receipt', () async {
    final initial = await receipt.readAsBytes();
    final previous = await floor.readAsBytes();
    await removeRow();
    final current = await receipt.readAsBytes();
    await put(receipt, initial);
    await put(File('${receipt.path}.tmp'), current);
    await put(floor, previous);
    await put(primary, oldSet);
    await put(mirror, oldSet);
    await put(vault, oldVault);
    await expectLater(open().load(), blocked);
    expect(await File('${receipt.path}.tmp').readAsBytes(), current);
  });

  test('an older outbox cannot restore a queued copy of a deleted Saved note', () async {
    await removeRow();
    PendingAckDelivery copy(String key, String chat, String id) => PendingAckDelivery(
      targetDeviceId: 'peer',
      acknowledgedMessageId: key,
      conversationId: 'sibling',
      kind: PendingAckKind.accountSync,
      lastAttemptedAt: me.createdAt,
      attempts: 1,
      payload: QueuedEnvelopePayload(
        kind: 'account_sync',
        messageId: key,
        conversationId: 'sibling',
        createdAt: me.createdAt,
        plaintext: jsonEncode({
          'events': [
            {'type': 'sent', 'chat': chat, 'id': id, 'payload': 'note'},
          ],
        }),
      ),
    );
    await legacySave(original.copyWith(pendingAckDeliveries: [
      copy('a', 'saved', 'forgotten'),
      copy('b', 'direct', 'forgotten'),
      copy('c', me.deviceId, 'forgotten'),
      copy('d', 'saved', 'retained'),
    ]));
    final current = open();
    final filtered = await current.load();
    expect(current.canReplayOpaqueSync, isFalse);
    expect(filtered.pendingAckDeliveries.map((e) => e.acknowledgedMessageId), ['b', 'd']);
    await current.save(filtered);
    expect((await open().load()).pendingAckDeliveries.map((e) => e.acknowledgedMessageId), ['b', 'd']);
  });

  VaultStore sandbox(File file, {bool restore = false}) => VaultStore(
    vaultFileProvider: () async => file,
    keyProvider: keys,
    enrollFreshSavedProfiles: true,
    requiredSavedReceipt: restore ? retained : null,
  );

  test(
    'fresh canary creates one protected identity and keeps older profiles unchanged',
    () async {
      final expected = Platform.environment['CONEST_SAVED_CREATION_NATIVE'];
      if (expected != null) expect(SavedCreationPlan.isNative, expected == '1');
      final path = File('${root.path}/sandbox');
      final fresh = sandbox(path);
      expect((await fresh.load()).identity, isNull);
      await fresh.save(original);
      expect(fresh.canReplayOpaqueSync, isTrue);
      expect(await File('${path.path}.saved-opening').exists(), isFalse);
      expect(await File('${path.path}.saved-recovery').exists(), isTrue);
      fresh.stageSavedDeletion(me, ['forgotten']);
      await fresh.save(original);
      final image = await sandbox(path).load();
      expect(image.savedDeletionMarker, isNotNull);
      expect(image.conversations.single.messages.single.id, 'retained');

      final existing = File('${root.path}/existing');
      await VaultStore(
        vaultFileProvider: () async => existing,
        keyProvider: keys,
      ).save(original);
      final old = sandbox(existing);
      final unmarked = await old.load();
      expect(old.canReplayOpaqueSync, isTrue);
      expect(unmarked.savedDeletionMarker, isNull);
      await old.save(unmarked.copyWith(localeCode: 'ru'));
      expect((await sandbox(existing).load()).localeCode, 'ru');
      expect(await File('${existing.path}.saved-recovery').exists(), isFalse);
    },
  );

  for (final stop in [
    'initial',
    'mirror',
    'complete',
    'damaged',
    'other',
    'stale',
  ]) {
    test('fresh canary interrupted before vault publication: $stop', () async {
      final path = File('${root.path}/sandbox');
      final fresh = sandbox(path);
      await fresh.load();
      final barrier = await Directory('${path.path}.tmp').create();
      await expectLater(
        fresh.save(original),
        throwsA(isA<FileSystemException>()),
      );
      await barrier.delete();
      final intent = File('${path.path}.saved-opening');
      expect(await path.exists(), isFalse);
      expect(await intent.exists(), isTrue);
      final current = File(
        '${path.path}.saved/${primary.uri.pathSegments.last}',
      );
      final second = File('${current.path}.copy');
      final anchor = File(
        '${path.path}.saved-bound/${primary.uri.pathSegments.last}',
      );
      final proof = File('${path.path}.saved-recovery');
      if (stop == 'initial' || stop == 'mirror') {
        await proof.delete();
        await anchor.delete();
        await current.delete();
        if (stop == 'initial') await second.delete();
      }
      if (stop == 'initial') {
        // Both profiles use the same test key. The pending ciphertext is
        // authentic, but only the original path may finish enrollment.
        final other = File('${root.path}/other');
        await intent.copy('${other.path}.saved-opening');
        await expectLater(sandbox(other).load(), blocked);
        expect(await other.exists(), isFalse);
        expect(await File('${other.path}.saved-recovery').exists(), isFalse);
        await intent.rename('${intent.path}.tmp');
      }
      if (stop == 'damaged') await put(intent, [1]);
      if (stop == 'other') await put(second, oldSet);
      if (stop == 'stale') await put(path, oldVault);
      await expectLater(sandbox(path, restore: true).load(), blocked);
      if (stop == 'damaged' || stop == 'other' || stop == 'stale') {
        await expectLater(sandbox(path).load(), blocked);
        expect(await intent.exists(), isTrue);
        expect(await path.exists(), stop == 'stale');
        return;
      }
      final image = await sandbox(path).load();
      expect(image.identity?.deviceId, me.deviceId);
      expect(image.savedDeletionMarker, isNotNull);
      for (final item in [current, second, anchor, proof, path]) {
        expect(await item.exists(), isTrue);
      }
      expect(await intent.exists(), isFalse);
      expect(await File('${intent.path}.tmp').exists(), isFalse);
      expect(
        (await sandbox(path).load()).savedDeletionMarker,
        image.savedDeletionMarker,
      );
    });
  }

  test('fresh canary preserves an unclaimed staged vault', () async {
    final path = File('${root.path}/sandbox');
    final staged = File('${path.path}.tmp');
    final fresh = sandbox(path);
    await fresh.load();
    await put(staged, oldVault);
    await expectLater(fresh.save(original), blocked);
    await expectLater(sandbox(path).load(), blocked);
    expect(await staged.readAsBytes(), oldVault);
    expect(await File('${path.path}.saved-opening').exists(), isFalse);
    expect(await File('${path.path}.saved-recovery').exists(), isFalse);
  });

  test(
    'fresh canary refuses an intervening vault and never claims an old writer',
    () async {
      final path = File('${root.path}/sandbox');
      final fresh = sandbox(path);
      await fresh.load();
      await put(path, oldVault);
      await expectLater(fresh.save(original), blocked);
      expect(await path.readAsBytes(), orderedEquals(oldVault));
      expect(await File('${path.path}.saved-opening').exists(), isFalse);
    },
  );

  test('a protected restore cannot initialize an empty profile', () async {
    await store.clear();
    final locked = open(trial: true, restore: true);
    await expectLater(locked.load(), blocked);
    await expectLater(locked.save(original), blocked);
    expect(await vault.exists(), isFalse);
  });

  test(
    'an exact rollback of every local copy cannot be identified locally',
    () async {
      final oldFloor = await floor.readAsBytes();
      final oldReceipt = await receipt.readAsBytes();
      await removeRow();
      await receipt.copy(retained.path);
      await put(vault, oldVault);
      await put(primary, oldSet);
      await put(mirror, oldSet);
      await put(floor, oldFloor);
      await expectLater(open().load(), blocked);
      await expectLater(open(restore: true).load(), blocked);
      await put(receipt, oldReceipt);
      await expectLater(open(restore: true).load(), blocked);
      await checkRecovery(deleted: false);
    },
  );

  test(
    'clear removes the vault and both protected records before reuse',
    () async {
      await removeRow();
      await store.clear();
      for (final path in [primary, mirror, floor, receipt, vault]) {
        expect(await path.exists(), isFalse);
      }
      await store.save(original);
      await checkRecovery(deleted: false);
    },
  );
}
