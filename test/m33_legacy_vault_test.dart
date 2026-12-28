// Storage characterization for Conest 07bdb353. No controller or network.
import 'dart:convert';
import 'dart:io';

import 'package:conest/src/models.dart';
import 'package:conest/src/storage.dart';
import 'package:conest/src/sync/sync_prefs.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

typedef _Json = Map<String, dynamic>;

const _self = 'dev-00000000000000000001';
const _peer = 'dev-00000000000000000002';
const _phone = 'dev-00000000000000000003';
final _time = DateTime.utc(2026, 12, 27, 12);
final _prefs = OwnDeviceSyncPrefs.legacy
    .withCategory(SyncCategory.settings, SyncAmount.off)
    .withWindowDays(7);
final _clocks = {
  'storageReserveEnabled': '${_time.millisecondsSinceEpoch}|$_self',
};

// Synthetic model values only. Vault encryption uses a fresh production key.
String _bytes(int value, [int count = 32]) =>
    base64Encode(List<int>.filled(count, value));

VaultSnapshot _seed() {
  final identity = IdentityRecord.fromJson({
    'accountId': 'account-a',
    'deviceId': _self,
    'displayName': 'Laptop',
    'createdAt': _time.toIso8601String(),
    'publicKeyBase64': _bytes(1),
    'privateKeyBase64': _bytes(2),
    'accountKeyPublic': _bytes(3),
    'safetyNumber': '1001',
  });
  ContactRecord contact(String id, String name, int key) => ContactRecord(
    accountId: id == _phone ? identity.accountId : 'account-b',
    deviceId: id,
    alias: name,
    displayName: name,
    bio: '',
    relayCapable: false,
    publicKeyBase64: _bytes(key),
    routeHints: const [],
    safetyNumber: '100$key',
    trustedAt: _time,
    ownDevice: id == _phone,
  );

  const chunk = 128 * 1024;
  final file = AttachmentDescriptor(
    id: 'attachment-1',
    fileName: 'fixture.bin',
    mimeType: 'application/octet-stream',
    sizeBytes: chunk + 1,
    chunkSize: chunk,
    chunkCount: 2,
    chunkHashes: const [],
    encryptionKeyBase64: _bytes(6),
    noncePrefixBase64: _bytes(7, 16),
    fileHashBase64: _bytes(8),
    createdAt: _time,
  );
  ChatMessage note(String id, String body) => ChatMessage(
    id: id,
    conversationId: 'notes',
    senderDeviceId: _self,
    recipientDeviceId: _self,
    body: body,
    outbound: true,
    state: DeliveryState.delivered,
    createdAt: _time,
  );

  return VaultSnapshot.empty().copyWith(
    localeCode: 'en',
    identity: identity.copyWith(
      connectivity: identity.connectivity.copyWith(
        ownDeviceSync: _prefs,
        settingsClocks: _clocks,
      ),
    ),
    contacts: [contact(_peer, 'Friend', 4), contact(_phone, 'Phone', 5)],
    conversations: [
      ConversationRecord(
        id: 'direct',
        kind: ConversationKind.direct,
        peerDeviceId: _peer,
        lastReadAt: _time,
        messages: [
          ChatMessage(
            id: 'offer',
            conversationId: 'direct',
            senderDeviceId: _peer,
            recipientDeviceId: _self,
            body: 'Direct file',
            outbound: false,
            state: DeliveryState.delivered,
            createdAt: _time,
            attachment: file,
          ),
        ],
      ),
      ConversationRecord(
        id: 'notes',
        kind: ConversationKind.direct,
        peerDeviceId: _self,
        lastReadAt: _time,
        messages: [
          note('keep', 'Saved note'),
          note('flagged', '').copyWith(deleted: true),
          note('prune', 'Remove this row'),
        ],
      ),
    ],
    seenEnvelopeIds: ['offer', 'keep', 'flagged', 'prune'],
    contactRemovalTombstones: {
      'former': ContactRemovalTombstone(deviceId: 'former', removedAt: _time),
    },
    pendingAckDeliveries: [
      PendingAckDelivery(
        targetDeviceId: _peer,
        acknowledgedMessageId: 'offer',
        conversationId: 'direct',
        kind: PendingAckKind.delivered,
        lastAttemptedAt: _time,
        attempts: 2,
      ),
      PendingAckDelivery(
        targetDeviceId: _phone,
        acknowledgedMessageId: 'sync-1',
        conversationId: 'sibling',
        kind: PendingAckKind.accountSync,
        lastAttemptedAt: _time,
        attempts: 1,
        payload: QueuedEnvelopePayload(
          kind: 'account_sync',
          messageId: 'sync-1',
          conversationId: 'sibling',
          plaintext:
              '{"events":[{"type":"history_req","chats":[{"chat":"saved"}]}]}',
          createdAt: _time,
        ),
      ),
    ],
    transferSessions: [
      TransferSession(
        id: file.id,
        attachment: file,
        peerDeviceIds: [_peer],
        state: TransferState.paused,
        direction: TransferDirection.inbound,
        messageId: 'offer',
        completedChunks: [0],
        bytesTransferred: chunk,
        pausedByMe: true,
        createdAt: _time,
        updatedAt: _time,
      ),
    ],
  );
}

// Require known fields recursively, allowing additional candidate fields.
// List lengths and order matter, including the absence of a pruned row.
void _require(Object? actual, Object? expected, [String path = 'vault']) {
  if (expected is Map && actual is Map) {
    for (final key in expected.keys) {
      if (!actual.containsKey(key)) throw StateError('Missing $path.$key');
      _require(actual[key], expected[key], '$path.$key');
    }
    return;
  }
  if (expected is List && actual is List && actual.length == expected.length) {
    for (var i = 0; i < expected.length; i++) {
      _require(actual[i], expected[i], '$path[$i]');
    }
    return;
  }
  if (actual != expected) throw StateError('Mismatch at $path');
}

void _known(VaultSnapshot actual, VaultSnapshot expected) {
  final me = actual.identity!;
  expect(me.accountId, 'account-a');
  expect(me.deviceId, _self);
  expect(me.accountKeyPublicBase64, _bytes(3));
  expect(me.connectivity.ownDeviceSync, _prefs);
  expect(me.connectivity.settingsClocks, _clocks);
  expect(actual.contacts.last.ownDevice, isTrue);
  expect(actual.pendingAckDeliveries.last.payload!.kind, 'account_sync');
  expect(actual.transferSessions.single.completedChunks, [0]);
  expect(actual.conversations.last.messages[1].deleted, isTrue);
  _require(actual.toJson(), expected.toJson());
}

class _Disk {
  _Disk(this.root);
  final Directory root;
  File get primary => File('${root.path}/vault');
  File get backup => File('${primary.path}.bak');
  FileVaultKeyProvider get keys => FileVaultKeyProvider(
    fileProvider: () async => File('${root.path}/fixture.key'),
  );

  // VaultStore has no public snapshot close. Await every operation, close
  // its journal handles and discard the instance before the next operation.
  Future<T> use<T>(Future<T> Function(VaultStore) operation) async {
    final store = VaultStore(
      vaultFileProvider: () async => primary,
      keyProvider: keys,
    );
    try {
      return await operation(store);
    } finally {
      await store.closeGroupHistory();
    }
  }

  Future<void> save(VaultSnapshot value) => use((store) => store.save(value));
  Future<VaultSnapshot> load() => use((store) => store.load());

  // Read-only v1 envelope inspection before VaultSnapshot.fromJson can
  // discard fields. No fallback, alternate encryption or test writer.
  Future<_Json> inspect(File file) async {
    final box = jsonDecode(await file.readAsString()) as _Json;
    expect(box['version'], 1);
    final plain = await Chacha20.poly1305Aead().decrypt(
      SecretBox(
        base64Decode(box['ciphertextBase64'] as String),
        nonce: base64Decode(box['nonceBase64'] as String),
        mac: Mac(base64Decode(box['macBase64'] as String)),
      ),
      secretKey: SecretKey(await keys.readOrCreateKey()),
      aad: utf8.encode('conest.vault.v1'),
    );
    return jsonDecode(utf8.decode(plain)) as _Json;
  }
}

// These names are probes, not a proposed checkpoint schema.
const _markers = <String, Object>{
  'fixtureSnapshot': 'future-v1',
  'fixtureRecovery': {'peer': _phone, 'chat': 'saved', 'cursor': 'keep'},
  'fixtureDeletedIds': ['prune'],
  'fixtureConversation': 17,
  'fixtureMessage': 'future-note',
};

Map<String, _Json> _locations(_Json json) {
  final saved = (json['conversations'] as List).cast<_Json>().singleWhere(
    (row) => row['peerDeviceId'] == _self,
  );
  final note = (saved['messages'] as List).cast<_Json>().singleWhere(
    (row) => row['id'] == 'keep',
  );
  return {
    'fixtureSnapshot': json,
    'fixtureRecovery': json,
    'fixtureDeletedIds': json,
    'fixtureConversation': saved,
    'fixtureMessage': note,
  };
}

// Supply an extended JSON input only. VaultStore still owns serialization
// to bytes, encryption, key creation, validation and backup rotation.
class _ExtendedInput extends VaultSnapshot {
  _ExtendedInput(VaultSnapshot source)
    : super(
        identity: source.identity,
        contacts: source.contacts,
        reachabilityRecords: source.reachabilityRecords,
        conversations: source.conversations,
        groups: source.groups,
        seenEnvelopeIds: source.seenEnvelopeIds,
        pendingAckDeliveries: source.pendingAckDeliveries,
        transferSessions: source.transferSessions,
        contactRemovalTombstones: source.contactRemovalTombstones,
        localeCode: source.localeCode,
      );

  @override
  _Json toJson({Set<String>? excludeSaved}) {
    final json = super.toJson(excludeSaved: excludeSaved);
    _locations(json).forEach((key, row) => row[key] = _markers[key]);
    return json;
  }
}

void _checkMarkers(_Json json, String stage, {required bool retained}) {
  _locations(json).forEach((key, row) {
    if (row.containsKey(key) != retained) {
      throw StateError('$stage: unexpected presence or absence of $key');
    }
    if (retained) _require(row[key], _markers[key], '$stage.$key');
  });
}

VaultSnapshot _pruned(VaultSnapshot source) {
  final saved = source.conversations.last;
  return source.copyWith(
    conversations: [
      source.conversations.first,
      saved.copyWith(
        messages: saved.messages.where((row) => row.id != 'prune').toList(),
      ),
    ],
  );
}

Future<void> _damageMac(File file) async {
  final box = jsonDecode(await file.readAsString()) as _Json;
  final mac = base64Decode(box['macBase64'] as String);
  mac[0] ^= 1;
  box['macBase64'] = base64Encode(mac);
  await file.writeAsString(jsonEncode(box), flush: true);
}

void main() {
  late _Disk disk;
  late VaultSnapshot original;
  late VaultSnapshot edited;

  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('conest-m33-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    disk = _Disk(dir);
    original = _seed();
    edited = original.copyWith(localeCode: 'ru');
  });

  test('encrypted snapshot reopens with Saved and pending work', () async {
    await disk.save(original);
    expect(await disk.backup.exists(), isFalse);
    _require(await disk.inspect(disk.primary), original.toJson());
    _known(await disk.load(), original);
  });

  test('locale rewrite keeps data and rotates the prior primary', () async {
    await disk.save(original);
    final before = await disk.primary.readAsBytes();
    final loaded = await disk.load();
    await disk.save(loaded.copyWith(localeCode: 'ru'));
    expect(await disk.backup.readAsBytes(), orderedEquals(before));
    _require(await disk.inspect(disk.primary), edited.toJson());
    _known(await disk.load(), edited);
  });

  // Canary characterization only. Opt into the stronger preservation
  // contract with --dart-define=M33_REQUIRE_PRESERVATION=true.
  const preserve = bool.fromEnvironment('M33_REQUIRE_PRESERVATION');
  final mode = preserve ? 'candidate retention' : '07bdb353 field loss';
  test('optional fields across a legacy rewrite: $mode', () async {
    final source = _pruned(original);
    await disk.save(_ExtendedInput(source));
    expect(await disk.backup.exists(), isFalse);
    final before = await disk.primary.readAsBytes();
    final raw = await disk.inspect(disk.primary);
    _require(raw, source.toJson());
    _checkMarkers(raw, 'seed', retained: true);

    final read = await disk.load();
    _known(read, source);
    expect(await disk.primary.readAsBytes(), orderedEquals(before));
    final memory = read.toJson();
    final next = read.copyWith(localeCode: 'ru');
    final pending = next.toJson();
    await disk.save(next);
    expect(await disk.backup.readAsBytes(), orderedEquals(before));
    _checkMarkers(await disk.inspect(disk.backup), 'backup', retained: true);

    final written = await disk.inspect(disk.primary);
    final expected = source.copyWith(localeCode: 'ru');
    _require(written, expected.toJson());
    final reopened = await disk.load();
    _known(reopened, expected);
    _checkMarkers(memory, 'read model', retained: preserve);
    _checkMarkers(pending, 'edited model', retained: preserve);
    _checkMarkers(written, 'new primary', retained: preserve);
    _checkMarkers(reopened.toJson(), 'fresh model', retained: preserve);

    // One further rotation displaces the original extended backup.
    await disk.save(reopened.copyWith(localeCode: 'de'));
    expect((await disk.inspect(disk.primary))['localeCode'], 'de');
    final rotated = await disk.inspect(disk.backup);
    _require(rotated, expected.toJson());
    _checkMarkers(rotated, 'rotated backup', retained: preserve);
  });

  test('Saved removal and flag survive a post-removal backup', () async {
    await disk.save(original);
    final pruned = _pruned(await disk.load());
    await disk.save(pruned);
    _known(await disk.load(), _pruned(original));
    // The first backup still holds the old live row.
    _require(await disk.inspect(disk.backup), original.toJson());
    await disk.save((await disk.load()).copyWith(localeCode: 'ru'));
    _known(await disk.load(), _pruned(edited));
    await _damageMac(disk.primary);
    final recovered = await disk.load();
    _known(recovered, _pruned(original));
    expect(recovered.seenEnvelopeIds, contains('prune'));
    expect(recovered.conversations.last.messages.map((m) => m.id), [
      'keep',
      'flagged',
    ]);
    _require(await disk.inspect(disk.primary), _pruned(original).toJson());
  });

  test('pre-removal backup can restore the earlier Saved row', () async {
    await disk.save(original);
    await disk.save(_pruned(edited));
    _known(await disk.load(), _pruned(edited));
    await _damageMac(disk.primary);
    _known(await disk.load(), original);
    expect((await disk.load()).conversations.last.messages.last.id, 'prune');
  });

  for (final missing in [false, true]) {
    final damage = missing ? 'missing' : 'truncated';
    test('$damage primary restores exact backup bytes on disk', () async {
      await disk.save(original);
      await disk.save(edited);
      final previous = await disk.backup.readAsBytes();
      if (missing) {
        await disk.primary.delete();
      } else {
        await disk.primary.writeAsString('{', flush: true);
      }
      _known(await disk.load(), original);
      expect(await disk.primary.readAsBytes(), orderedEquals(previous));
      await disk.backup.delete();
      _known(await disk.load(), original);
    });
  }

  test('valid primary wins over corrupt backup and incomplete files', () async {
    await disk.save(original);
    await disk.save(edited);
    await _damageMac(disk.backup);
    for (final suffix in ['.tmp', '.bak.tmp', '.recover.tmp']) {
      await File('${disk.primary.path}$suffix').writeAsString('{', flush: true);
    }
    _known(await disk.load(), edited);
    await disk.primary.delete();
    await expectLater(disk.load(), throwsA(isA<FormatException>()));
    expect(await disk.primary.exists(), isFalse);
  });

  test('a corrupt primary cannot displace a valid backup on save', () async {
    await disk.save(original);
    await disk.save(edited);
    final old = await disk.backup.readAsBytes();
    await _damageMac(disk.primary);
    final newest = edited.copyWith(localeCode: 'de');
    await disk.save(newest);
    _known(await disk.load(), newest);
    expect(await disk.backup.readAsBytes(), orderedEquals(old));
    await _damageMac(disk.primary);
    _known(await disk.load(), original);
  });

  test('invalid copies fail closed, absent copies open empty', () async {
    await disk.save(original);
    await disk.save(edited);
    await _damageMac(disk.primary);
    await disk.backup.writeAsString('{', flush: true);
    final damaged = await disk.primary.readAsBytes();
    await expectLater(
      disk.load(),
      throwsA(isA<SecretBoxAuthenticationError>()),
    );
    expect(await disk.primary.readAsBytes(), orderedEquals(damaged));
    await disk.primary.delete();
    await disk.backup.delete();
    final empty = await disk.load();
    expect(empty.identity, isNull);
    expect(empty.conversations, isEmpty);
    expect(empty.pendingAckDeliveries, isEmpty);
  });

  for (final suffix in ['.tmp', '.bak.tmp']) {
    test('failed $suffix write leaves the committed generation', () async {
      await disk.save(original);
      await disk.save(edited);
      final committed = await disk.primary.readAsBytes();
      final backup = await disk.backup.readAsBytes();
      final block = Directory('${disk.primary.path}$suffix');
      await block.create();
      final next = edited.copyWith(localeCode: 'de');
      await expectLater(disk.save(next), throwsA(isA<FileSystemException>()));
      await block.delete();
      expect(await disk.primary.readAsBytes(), orderedEquals(committed));
      expect(await disk.backup.readAsBytes(), orderedEquals(backup));
      _known(await disk.load(), edited);
      await disk.save(next);
      _known(await disk.load(), next);
    });
  }

  test('controls reject missing work, lost probes and wrong generations', () {
    final missing = original.toJson()..remove('pendingAckDeliveries');
    expect(() => _require(missing, original.toJson()), throwsStateError);
    final incomplete = edited.toJson()..remove('localeCode');
    expect(() => _require(incomplete, edited.toJson()), throwsStateError);
    expect(
      () => _require(original.toJson(), edited.toJson()),
      throwsStateError,
    );
    for (final key in _markers.keys) {
      final raw = _ExtendedInput(_pruned(original)).toJson();
      _checkMarkers(raw, 'control', retained: true);
      _locations(raw)[key]!.remove(key);
      expect(
        () => _checkMarkers(raw, 'control', retained: true),
        throwsStateError,
      );
    }
  });
}
