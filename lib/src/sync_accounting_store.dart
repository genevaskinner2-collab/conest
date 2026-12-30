part of 'storage.dart';

// Experimental additive journal. The public V1 vault remains readable by
// older installations. VaultStore is the only persistence owner.
//
// Flush and publish a conservative accounting checkpoint before publishing
// the corresponding snapshot. A failed second write cannot fund a handoff.
// On restart, reconcile both authenticated images by their upper bounds.
// Legacy rewrites may remove the snapshot fields but leave this journal.
//
// This protects retained local checkpoints, not rollback or deletion of every
// copy. No optional marker can detect an older client removing all evidence.
final class _SyncAccounting {
  static const _maxBytes = 256 * 1024;
  static const _maxProfiles = 32;
  static const _header = <int>[67, 78, 83, 89, 78, 67, 48, 49]; // CNSYNC01
  static final _name = RegExp(r'^[a-f0-9]{64}(\.tmp|\.replace-old)?$');
  String? _path;
  List<Object?>? _record;
  String? _digest;

  static String owner(IdentityRecord me) => hashes.sha256
      .convert(
        utf8.encode(
          jsonEncode([
            me.accountId,
            me.accountKeyPublicBase64,
            me.deviceId,
            me.publicKeyBase64,
            me.signingPublicKeyBase64,
          ]),
        ),
      )
      .toString();

  static File target(File vault, String owner) =>
      File('${vault.path}.sync-usage/$owner');

  void reset() {
    _path = null;
    _record = null;
    _digest = null;
  }

  Future<List<Object?>?> read(
    File vault,
    List<int> key,
    String scope, {
    bool refresh = false,
  }) async {
    final file = target(vault, scope);
    if (!refresh && _path == file.absolute.path) return _record;
    reset();
    _path = file.absolute.path;
    var source = file;
    if (!await source.exists()) {
      // Windows can be interrupted between the two rename operations.
      source = File('${file.path}.replace-old');
      if (!await source.exists()) return null;
    }
    try {
      final handle = await source.open();
      final Uint8List bytes;
      try {
        final length = await handle.length();
        if (length < 38 || length > _maxBytes + 36) {
          throw const FormatException('Invalid accounting checkpoint length.');
        }
        bytes = await handle.read(length + 1);
        if (bytes.length != length) {
          throw const FormatException(
            'Accounting checkpoint changed while reading.',
          );
        }
      } finally {
        await handle.close();
      }
      if (!listEquals(bytes.sublist(0, 8), _header)) {
        throw const FormatException('Invalid accounting checkpoint.');
      }
      final clear = await VaultCipher.platform
          .forSyncAccounting(scope)
          .decrypt(
            SecretBox(
              bytes.sublist(36),
              nonce: bytes.sublist(8, 20),
              mac: Mac(bytes.sublist(20, 36)),
            ),
            key: key,
          );
      try {
        final body = jsonDecode(utf8.decode(clear));
        if (body is! List ||
            body.length != 4 ||
            body[0] is! int ||
            body[0] != 1 ||
            body[1] != scope) {
          throw const FormatException('Invalid accounting checkpoint version.');
        }
        _record = List<Object?>.of(body);
        if (source.path == file.path) {
          _digest = hashes.sha256.convert(clear).toString();
        }
      } finally {
        clear.fillRange(0, clear.length, 0);
      }
    } catch (_) {
      // A damaged retained checkpoint may be ahead of the primary. Keep
      // unrelated vault content available while closing both traffic ledgers.
      _record = [1, scope, false, false];
    }
    return _record;
  }

  Future<void> prepare(
    File vault,
    List<int> key,
    IdentityRecord identity,
    Map<String, dynamic> snapshot,
  ) async {
    final scope = owner(identity);
    final existing = await read(vault, key, scope);
    // A caller which loaded through an older encoder cannot erase the
    // retained journal merely by omitting an optional field.
    final quota = SyncQuota.reconcile(
      scope,
      snapshot.containsKey('syncQuotaV1')
          ? snapshot['syncQuotaV1'] ?? false
          : existing?[2],
      null,
    );
    final service = HistoryService.reconcile(
      scope,
      snapshot.containsKey('historyServiceV1')
          ? snapshot['historyServiceV1'] ?? false
          : existing?[3],
      null,
    );
    if (quota != null) snapshot['syncQuotaV1'] = quota;
    if (service != null) snapshot['historyServiceV1'] = service;
    final clear = utf8.encode(jsonEncode([1, scope, quota, service]));
    if (clear.length > _maxBytes) {
      throw StateError('The accounting checkpoint exceeds its storage bound.');
    }
    final file = target(vault, scope);
    final digest = hashes.sha256.convert(clear).toString();
    if (_digest == digest && await file.exists()) {
      clear.fillRange(0, clear.length, 0);
      await _removeRollback(file);
      return;
    }
    if (!await file.exists()) await _checkCapacity(file.parent, scope);
    final nonce = _secureRandomBytes(12);
    final box = await VaultCipher.platform
        .forSyncAccounting(scope)
        .encrypt(clear, key: key, nonce: nonce);
    clear.fillRange(0, clear.length, 0);
    final encoded = Uint8List.fromList([
      ..._header,
      ...nonce,
      ...box.mac.bytes,
      ...box.cipherText,
    ]);
    final temporary = File('${file.path}.tmp');
    await VaultStore._writeBytesFlushed(temporary, encoded);
    await VaultStore._atomicReplace(temporary, file);
    await _removeRollback(file);
    _path = file.absolute.path;
    _digest = digest;
    _record = [1, scope, quota, service];
  }

  Future<void> _removeRollback(File file) async {
    final rollback = File('${file.path}.replace-old');
    if (await rollback.exists()) await rollback.delete();
  }

  Future<void> _checkCapacity(Directory directory, String scope) async {
    if (!await directory.exists()) return;
    final profiles = <String>{};
    var visited = 0;
    await for (final entry in directory.list(followLinks: false)) {
      if (++visited > _maxProfiles * 3) {
        throw StateError('The accounting directory exceeds its storage bound.');
      }
      final name = entry.uri.pathSegments.last;
      if (_name.hasMatch(name)) profiles.add(name.substring(0, 64));
      if (profiles.length > _maxProfiles) {
        throw StateError('The accounting profile limit has been reached.');
      }
    }
    if (profiles.length >= _maxProfiles && !profiles.contains(scope)) {
      throw StateError('The accounting profile limit has been reached.');
    }
  }
}

extension _SyncAccountingStorage on VaultStore {
  Future<VaultSnapshot> _restoreSyncAccounting(
    VaultSnapshot snapshot,
    File file,
    List<int> key,
  ) async {
    final identity = snapshot.identity;
    if (!enableSyncAccountingTrial || identity == null) return snapshot;
    final owner = _SyncAccounting.owner(identity);
    final record = await _syncAccounting.read(file, key, owner, refresh: true);
    if (record == null) return snapshot;
    final quota = SyncQuota.reconcile(owner, snapshot.syncQuota, record[2]);
    final service = HistoryService.reconcile(
      owner,
      snapshot.historyService,
      record[3],
    );
    return snapshot.copyWith(syncQuota: quota, historyService: service);
  }
}
