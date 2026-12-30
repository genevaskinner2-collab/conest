import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:crypto/crypto.dart' as hashes;
import 'package:ffi/ffi.dart' show calloc;
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import 'app_storage.dart';
import 'conversation_json.dart';
import 'conversation_mutation.dart' show SeenLedger;
import 'envelope_stage_timing.dart';
import 'models.dart';
import 'group_history_journal.dart';
import 'posix_permissions.dart';
import 'ratchet.dart';
import 'transfer/file_providers/provider.dart' show ProviderDescriptor;
import 'transfer/file_providers/provider_coordinator.dart'
    show ProviderCoordinator, ProviderClaimAction;
import 'native_library.dart';
import 'vault_cipher.dart';
import 'vault_envelope.dart';
import 'sync/saved_recovery.dart';
import 'sync/quota.dart' show SyncQuota;
import 'sync/accounting.dart' show AccountingRecovery, NativeAccounting;
import 'sync/history_service.dart' show HistoryService;

part 'saved_deletion_store.dart';
part 'sync_accounting_store.dart';
part 'vault_validation.dart';
part 'transfer/file_providers/provider_reservations.dart';

List<int> _secureRandomBytes(int length) {
  final random = Random.secure();
  return List<int>.generate(length, (_) => random.nextInt(256));
}

/// Resolve the profile path and key on the caller. Only plain data goes to
/// the save worker, never the provider or the controller.
class _VaultEncryptRequest {
  _VaultEncryptRequest({
    required this.path,
    required this.snapshotJson,
    required this.previousRows,
    required this.append,
    required this.key,
    required this.nonce,
  });

  final String path;
  final Map<String, dynamic> snapshotJson;
  final Uint8List? previousRows;
  final _AppendPlan? append;
  // Written only on the serial commit worker and returned after publication.
  _AppendResult? encoded;
  final List<int> key;
  final List<int> nonce;
}

/// Serialize and encrypt on the commit worker. Return bytes ready for the
/// durable file write without a second full UTF-8 conversion on native.
Future<Uint8List> _encodeAndEncryptVault(
  _VaultEncryptRequest request,
  List<int>? previous,
) async {
  final clear = request.append == null
      ? utf8.encode(jsonEncode(request.snapshotJson))
      : _AppendRows.encode(request, previous);
  try {
    final envelope = await VaultEnvelope.encode(
      clear,
      key: request.key,
      nonce: request.nonce,
    );
    if (request.append != null) {
      _AppendRows.finish(request, clear, envelope.length);
    }
    return envelope;
  } finally {
    clear.fillRange(0, clear.length, 0);
  }
}

Future<void> _restrictOwnerOnly(File file) async {
  if (!Platform.isLinux && !Platform.isMacOS) {
    return;
  }
  final result = await setPosixMode(file.path, ownerReadWrite);
  if (result.exitCode != 0) {
    throw FileSystemException(
      'Could not restrict vault key file permissions: ${result.stderr}',
      file.path,
    );
  }
}

class AppInstanceLock {
  AppInstanceLock({Directory? directory, VaultStore? vaultStore})
    : _directory = directory,
      _vaultStore = vaultStore;

  final Directory? _directory;
  final VaultStore? _vaultStore;
  Future<void>? _releasing;
  RandomAccessFile? _lockFile;
  Future<bool>? _acquiring;
  String? _heldDirectory;

  // POSIX byte-range locks belong to the process. Even opening and closing
  // a second handle can release this process's first lock.
  static final _heldDirectories = <String>{};

  Future<bool> acquire() async {
    if (_releasing != null) await _releasing;
    if (_lockFile != null || _acquiring != null) return false;
    final acquiring = _acquiring = _acquire();
    try {
      return await acquiring;
    } finally {
      _acquiring = null;
    }
  }

  Future<bool> _acquire() async {
    final directory = _directory ?? await getApplicationSupportDirectory();
    await directory.create(recursive: true);
    final path = await directory.resolveSymbolicLinks();
    final key = Platform.isWindows ? path.toLowerCase() : path;
    if (!_heldDirectories.add(key)) return false;
    try {
      // The OS releases locks on process exit. Never unlink the path on
      // contention: the owner could be writing its PID or finishing a save.
      if (!await _tryAcquire(File('$path/conest.lock'))) return false;
      _heldDirectory = key;
      return true;
    } finally {
      if (_heldDirectory == null) _heldDirectories.remove(key);
    }
  }

  Future<bool> _tryAcquire(File file) async {
    final lockFile = await file.open(mode: FileMode.append);
    try {
      await lockFile.lock(FileLock.exclusive);
    } catch (_) {
      await lockFile.close();
      return false;
    }
    try {
      await lockFile.setPosition(0);
      await lockFile.truncate(0);
      await lockFile.writeString('$pid\n');
      _lockFile = lockFile;
      return true;
    } catch (_) {
      try {
        await lockFile.unlock();
      } catch (_) {}
      await lockFile.close();
      return false;
    }
  }

  /// Another start of Conest on this data, which found the lock taken:
  /// asks the running one to show its window (it may be in the tray).
  Future<void> requestShow() async {
    final directory = _directory ?? await getApplicationSupportDirectory();
    try {
      await File(
        '${directory.path}/$showRequestName',
      ).writeAsString(DateTime.now().toUtc().toIso8601String(), flush: true);
    } catch (_) {
      // The running one stays where it is.
    }
  }

  /// For the running Conest: each time another start asks to be shown.
  Stream<void> showRequests() {
    StreamSubscription<FileSystemEvent>? watching;
    late final StreamController<void> requests;
    requests = StreamController<void>(
      onListen: () async {
        final directory = _directory ?? await getApplicationSupportDirectory();
        final request = File('${directory.path}/$showRequestName');
        watching = directory.watch().listen((event) async {
          if (event.type == FileSystemEvent.delete ||
              !event.path.endsWith(showRequestName) ||
              !await request.exists()) {
            return;
          }
          try {
            await request.delete();
          } catch (_) {}
          if (!requests.isClosed) requests.add(null);
        }, onError: (Object _) {});
      },
      onCancel: () async {
        await watching?.cancel();
        await requests.close();
      },
    );
    return requests.stream;
  }

  static const showRequestName = 'conest.show';

  Future<void> release() {
    return _releasing ??= _release().whenComplete(() {
      _releasing = null;
    });
  }

  Future<void> _release() async {
    if (_acquiring != null) await _acquiring;
    final lockFile = _lockFile;
    if (lockFile == null) {
      return;
    }
    // Disposal can enqueue a last debounced draft. Keep ownership until
    // all accepted commits and recovery writes have settled.
    await _vaultStore?._closeSnapshots();
    _lockFile = null;
    try {
      await lockFile.unlock();
    } catch (_) {}
    try {
      await lockFile.close();
    } catch (_) {}
    // A waiting updater may already hold this inode. Recreating the name
    // would let a second app bypass the updater's lock.
    _heldDirectories.remove(_heldDirectory);
    _heldDirectory = null;
  }
}

abstract class VaultKeyProvider {
  Future<List<int>> readOrCreateKey();

  Future<void> clear();
}

class SecureStorageVaultKeyProvider implements VaultKeyProvider {
  SecureStorageVaultKeyProvider({FlutterSecureStorage? secureStorage})
    : _secureStorage = secureStorage ?? const FlutterSecureStorage();

  static const vaultKeyName = bool.fromEnvironment('CONEST_RAW_CANARY')
      ? 'conest.raw_canary.vault_key'
      : 'conest.vault_key';

  final FlutterSecureStorage _secureStorage;

  @override
  Future<List<int>> readOrCreateKey() async {
    final existing = await _secureStorage.read(key: vaultKeyName);
    if (existing != null) {
      return base64Decode(existing);
    }
    final created = _secureRandomBytes(32);
    await _secureStorage.write(key: vaultKeyName, value: base64Encode(created));
    return created;
  }

  @override
  Future<void> clear() => _secureStorage.delete(key: vaultKeyName);
}

class FileVaultKeyProvider implements VaultKeyProvider {
  FileVaultKeyProvider({required Future<File> Function() fileProvider})
    : _fileProvider = fileProvider;

  final Future<File> Function() _fileProvider;

  @override
  Future<List<int>> readOrCreateKey() async {
    final file = await _fileProvider();
    if (await file.exists()) {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Vault key file must be a JSON object.');
      }
      final key = base64Decode(decoded['keyBase64'] as String);
      if (key.length != 32) {
        throw const FormatException('Vault key file has an invalid key.');
      }
      return key;
    }
    final created = _secureRandomBytes(32);
    await file.parent.create(recursive: true);
    await file.create();
    await _restrictOwnerOnly(file);
    await file.writeAsString(
      const JsonEncoder.withIndent(
        '  ',
      ).convert({'version': 1, 'keyBase64': base64Encode(created)}),
      flush: true,
    );
    await _restrictOwnerOnly(file);
    return created;
  }

  @override
  Future<void> clear() async {
    final file = await _fileProvider();
    if (await file.exists()) {
      await file.delete();
    }
  }
}

class PassphraseVaultKeyProvider implements VaultKeyProvider {
  PassphraseVaultKeyProvider({required String passphrase, required this.config})
    : _passphrase = passphrase {
    if (passphrase.isEmpty) {
      throw ArgumentError('Passphrase is required.');
    }
  }

  final String _passphrase;
  final PassphraseKdfConfig config;
  List<int>? _cachedKey;

  @override
  Future<List<int>> readOrCreateKey() async {
    final cached = _cachedKey;
    if (cached != null) {
      return cached;
    }
    final algorithm = Argon2id(
      parallelism: config.parallelism,
      memory: config.memory,
      iterations: config.iterations,
      hashLength: 32,
    );
    final key = await algorithm.deriveKey(
      secretKey: SecretKey(utf8.encode(_passphrase)),
      nonce: base64Decode(config.saltBase64),
    );
    final bytes = await key.extractBytes();
    _cachedKey = bytes;
    return bytes;
  }

  @override
  Future<void> clear() async {
    _cachedKey = null;
  }
}

class VaultStore {
  static const rowChecksEnabled = _BackupRows.enabled;
  // An older native library or an explicit rollback uses the ordinary
  // encoder and rotation budget. No persisted format or marker changes.
  static final appendRowsEnabled =
      !_parallelBackup &&
      const bool.fromEnvironment('CONEST_VAULT_APPEND_ROWS', defaultValue: true) &&
      _AppendRows.native != null;

  VaultStore({
    this.enableSyncAccountingTrial = true,
    this.enableSavedDeletionTrial = false,
    this.enrollFreshSavedProfiles = false,
    this.requiredSavedReceipt,
    SavedRecoverySession? savedRecovery,
    this.enableProviderReservationTrial = false,
    this.requiredProviderReceipt,
    FlutterSecureStorage? secureStorage,
    Future<File> Function()? vaultFileProvider,
    VaultKeyProvider? keyProvider,
  }) : _vaultFileProvider = vaultFileProvider,
       _savedRecovery = savedRecovery ?? SavedRecoverySession(),
       _keyProvider =
           keyProvider ??
           SecureStorageVaultKeyProvider(secureStorage: secureStorage);

  final Future<File> Function()? _vaultFileProvider;
  final VaultKeyProvider _keyProvider;
  final bool enableSyncAccountingTrial;
  final _SyncAccounting _syncAccounting = _SyncAccounting();

  /// The same accounting owner authorizes both booking and final handoff.
  SyncQuota openSyncQuota(String owner, Object? saved) => enableSyncAccountingTrial
      ? _syncAccounting.open(owner, saved)
      : SyncQuota(owner, saved);

  HistoryService openHistoryService(String owner, Object? saved) =>
      enableSyncAccountingTrial
      ? _syncAccounting.openService(owner, saved)
      : HistoryService(owner, saved);

  final bool enableSavedDeletionTrial;
  final bool enrollFreshSavedProfiles;
  final bool enableProviderReservationTrial;
  final File? requiredProviderReceipt;
  late final _ProviderProfile? _providerProfile =
      enableProviderReservationTrial ? _ProviderProfile() : null;

  /// A protected backup requires the separately retained profile receipt.
  /// This option never authorizes fresh enrollment, even for an empty vault.
  final File? requiredSavedReceipt;
  bool get _protectedRestore => requiredSavedReceipt != null;
  _SavedIndex? _savedIndex;
  _SavedIndex? _storedSavedIndex;
  _SavedIndex? _joiningSavedFrom;
  final SavedRecoverySession _savedRecovery;
  bool _savedLocked = false;
  int? _savedProfile;
  String? _checkedVaultPath;
  String? _founderMarker;
  String? _retiredFor;
  String? _savedEnrollmentPath;
  bool _canEnrollSaved = false;
  static const _vaultFileName = 'conest.vault';

  /// Bumped by [clear]: a session store opened before it writes nothing
  /// more, so a reset never leaves session state behind.
  int _ratchetEpoch = 0;
  final Set<Future<void>> _ratchetWrites = <Future<void>>{};
  Future<void> _snapshotTail = Future<void>.value();
  Future<void>? _clearing;
  bool _snapshotsClosed = false;
  _CheckedRows? _lastValidated;
  _PublishedRows? _lastEncoded;
  @visibleForTesting
  static bool get nativeAppendAvailable => _AppendRows.native != null;
  @visibleForTesting
  int get reusedEncodeBytes => _lastEncoded?.encoded.reusedBytes ?? 0;
  @visibleForTesting
  bool get hasAppendWitness => _lastEncoded?.rows != null;
  @visibleForTesting
  static bool get nativeRowValidationAvailable => _BackupRows._project != null;
  @visibleForTesting
  int get reusedBackupBytes => _lastValidated?.reusedBytes ?? 0;
  final _groupJournals = <String, Future<GroupHistoryJournal>>{};
  Future<void> _groupCloseTail = Future<void>.value();

  /// History belongs to this vault, not to the evictable attachment cache.
  Future<GroupHistoryJournal> openGroupHistory(String groupId) {
    if (groupId.isEmpty || groupId.length > 128) {
      return Future.error(ArgumentError('Invalid group identity.'));
    }
    return _groupJournals.putIfAbsent(groupId, () {
      late final Future<GroupHistoryJournal> opened;
      opened = () async {
        await _groupCloseTail;
        final vault = await _vaultFile();
        final name = hashes.sha256.convert(utf8.encode(groupId)).toString();
        return GroupHistoryJournal.open(
          file: File('${vault.path}.groups/$name.journal'),
          key: await _readOrCreateVaultKey(),
          groupId: groupId,
        );
      }();
      // Failed opens must be retryable without replacing other pending opens.
      unawaited(
        opened.then<void>(
          (_) {},
          onError: (Object _, StackTrace _) {
            if (identical(_groupJournals[groupId], opened)) {
              _groupJournals.remove(groupId);
            }
          },
        ),
      );
      return opened;
    });
  }

  Future<void> closeGroupHistory() {
    final journals = _groupJournals.values.toList();
    _groupJournals.clear();
    final previousClose = _groupCloseTail;
    return _groupCloseTail = () async {
      await previousClose;
      for (final journal in journals) {
        GroupHistoryJournal opened;
        try {
          opened = await journal;
        } catch (_) {
          continue;
        }
        await opened.close();
      }
    }();
  }

  /// Forward-secrecy session state beside the vault. vodozemac encrypts the
  /// pickles with a key derived from the vault key; every write is flushed
  /// and atomically replaced before its future completes.
  Future<RatchetStore> openRatchetStore() async {
    final vault = await _vaultFile();
    final pickleKey = await Hkdf(hmac: Hmac.sha256(), outputLength: 32)
        .deriveKey(
          secretKey: SecretKey(await _readOrCreateVaultKey()),
          nonce: const <int>[],
          info: utf8.encode('conest.ratchet.pickle.v1'),
        );
    return _FileRatchetStore(
      this,
      Directory('${vault.path}.ratchet'),
      await pickleKey.extractBytes(),
      _ratchetEpoch,
    );
  }

  /// Where the error history (debug and nightly builds) is kept, and its
  /// key, derived from the vault key.
  Future<({File file, List<int> key})> errorHistoryStore() async {
    final vault = await _vaultFile();
    final key = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: SecretKey(await _readOrCreateVaultKey()),
      nonce: const <int>[],
      info: utf8.encode('conest.errors.v1'),
    );
    return (file: File('${vault.path}.errors'), key: await key.extractBytes());
  }

  /// The encrypted side file for kept link previews, and its key (derived
  /// from the vault key).
  Future<({File file, List<int> key})> linkPreviewStore() async {
    final vault = await _vaultFile();
    final key = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: SecretKey(await _readOrCreateVaultKey()),
      nonce: const <int>[],
      info: utf8.encode('conest.previews.v1'),
    );
    return (
      file: File('${vault.path}.previews'),
      key: await key.extractBytes(),
    );
  }

  /// Where the native Matrix client keeps its SQLite store (sync state and
  /// encryption keys), and the store passphrase derived from the vault key.
  Future<({String path, String passphrase})> matrixClientStore() async {
    final vault = await _vaultFile();
    final directory = Directory('${vault.path}.matrix');
    await directory.create(recursive: true);
    final key = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: SecretKey(await _readOrCreateVaultKey()),
      nonce: const <int>[],
      info: utf8.encode('conest.matrix.store.v1'),
    );
    return (
      path: directory.path,
      passphrase: base64UrlEncode(await key.extractBytes()),
    );
  }

  /// Where Arti keeps Tor state (including the onion service's keys) and
  /// its directory cache.
  ///
  /// Only the private parent is made here: Arti refuses state that others
  /// can read and creates its own directories with the right permissions.
  Future<({String state, String cache})> torDirectories() async {
    final vault = await _vaultFile();
    final root = Directory('${vault.path}.tor');
    await root.create(recursive: true);
    if (!Platform.isWindows) {
      final result = await Process.run('chmod', ['700', root.path]);
      if (result.exitCode != 0) {
        throw FileSystemException(
          'Could not restrict Tor state permissions: ${result.stderr}',
          root.path,
        );
      }
    }
    return (state: '${root.path}/state', cache: '${root.path}/cache');
  }

  /// Forgets the onion service's keys and Tor's cache.
  /// Arti's background work can still write for a moment after Tor stops,
  /// so deleting retries briefly.
  Future<void> deleteTorDirectories() async {
    final vault = await _vaultFile();
    await deleteDirectoryWithRetries(Directory('${vault.path}.tor'));
  }

  // Loading can repair a corrupt primary. Serialize it with saves and
  // reset. The barrier tracks completion only, leaving the full result
  // (including any error) on the future returned to each caller.
  Future<T> _ordered<T>(Future<T> Function() work) {
    final before = _snapshotTail;
    final done = Completer<void>();
    _snapshotTail = done.future;
    return before.then((_) => work()).whenComplete(done.complete);
  }

  Future<void> _closeSnapshots() {
    _snapshotsClosed = true;
    return _snapshotTail.whenComplete(() {
      _lastValidated = null;
      _lastEncoded = null;
    });
  }

  Future<VaultSnapshot> load() {
    if (_snapshotsClosed) return Future.error(StateError('Vault is closed.'));
    if (!enableProviderReservationTrial) return _ordered(_load);
    return _ordered(() async {
      _providerProfile?.invalidate();
      final loaded = await _load();
      _providerProfile?.observe(loaded);
      return loaded;
    });
  }

  Future<VaultSnapshot> _load() async {
    _lastValidated = null;
    _lastEncoded = null;
    final file = await _vaultFile();
    final backup = File('${file.path}.bak');
    if (!await file.exists() && !await backup.exists()) {
      _providerProfile?.freshPath = file.absolute.path;
      return _loadSavedIndex(VaultSnapshot.empty());
    }
    final key = await _readOrCreateVaultKey();
    Object? primaryError;
    VaultSnapshot? opened;
    if (await file.exists()) {
      try {
        opened = await _openVault(file, key);
      } catch (error) {
        primaryError = error;
      }
    }
    // A readable vault with an unverifiable deletion record is locked.
    // Trying a different snapshot must never bypass that decision.
    if (opened != null) {
      final restored = await _restoreSyncAccounting(opened, file, key);
      return _loadSavedIndex(restored);
    }
    if (await backup.exists()) {
      try {
        opened = await _openVault(backup, key);
      } catch (_) {
        // Surface the original primary failure below.
      }
    }
    if (opened == null) {
      throw primaryError ?? const FormatException('Vault backup is corrupt.');
    }
    final accounted = await _restoreSyncAccounting(opened, file, key);
    final recovered = await _loadSavedIndex(accounted);
    final index = _savedIndex;
    if (index != null &&
        (!identical(recovered, opened) || opened.savedDeletionMarker != index.marker)) {
      // A live reload can overlay a staged deletion on the backup. Commit
      // that intent first, just as on save. Otherwise the repaired marker
      // can point past every durable replica on the next open.
      if (!identical(index, _storedSavedIndex)) {
        await _commitSavedIndex(index, recovered.identity!);
      }
      await _saveSnapshotJson(
        recovered.toJson()..['savedDeletionV2'] = index.marker,
      );
    } else {
      final temporary = File('${file.path}.recover.tmp');
      await _copyFlushed(backup, temporary);
      await _atomicReplace(temporary, file);
    }
    return recovered;
  }

  // Keep the native call and full JSON reconstruction off the UI isolate.
  // Validation during a save already runs on the commit worker.
  static Future<VaultSnapshot> _openVault(File file, List<int> key) =>
      compute(
        _readVault,
        (file.absolute.path, key),
        debugLabel: 'conest-vault-open',
      );

  static Future<VaultSnapshot> _readVault((String, List<int>) input) =>
      _decodeVaultFile(File(input.$1), input.$2);

  static Future<VaultSnapshot> _decodeVaultFile(
    File file,
    List<int> key,
  ) async {
    final cleartext = await VaultEnvelope.decode(
      await file.readAsBytes(),
      key: key,
    );
    return _parseSnapshot(cleartext);
  }

  static VaultSnapshot _parseSnapshot(List<int> cleartext) {
    final snapshotJson =
        jsonDecode(utf8.decode(cleartext)) as Map<String, dynamic>;
    return VaultSnapshot.fromJson(snapshotJson);
  }

  Future<void> save(VaultSnapshot snapshot) => _save(snapshot);

  /// Keep an identity under review until the last publication boundary.
  /// Only the prepared bytes go through the worker. The current roster and
  /// displayed rows must be checked on the controller's isolate.
  Future<void> saveContactDecision(
    VaultSnapshot snapshot,
    bool Function() current,
  ) => _save(snapshot, current: current);

  Future<void> _save(
    VaultSnapshot snapshot, {
    bool Function()? current,
  }) {
    if (_snapshotsClosed || _clearing != null) {
      return Future.error(StateError('Vault is closed or resetting.'));
    }
    final _SavedIndex? index;
    try {
      index = _indexForWrite(snapshot);
    } catch (error, stack) {
      return Future.error(error, stack);
    }
    // Check the rows actually serialized, even when a caller reuses and
    // mutates a previously checked list. No extra scan on a normal save.
    final appendOwner = appendRowsEnabled && current == null &&
            _AppendRows.supports(snapshot)
        ? snapshot.identity
        : null;
    final snapshotJson = appendOwner != null ||
            const bool.fromEnvironment('CONEST_VAULT_WORKER_ROWS')
        ? snapshot.captureForVaultWorker(excludeSaved: index?.ids)
        : snapshot.toJson(excludeSaved: index?.ids);
    final provider = _providerProfile?.capture(snapshot, snapshotJson);
    if (index != null) snapshotJson['savedDeletionV2'] = index.marker;
    return _ordered(() async {
      final previous = _lastEncoded;
      _lastEncoded = null;
      _requireCurrent(current);
      // Serialization precedes the queue. An earlier open may have found
      // protected rows after this writer captured an unfiltered snapshot.
      // Let the caller retry from the verified image, including on review.
      if (index == null && _savedIndex != null) {
        throw SavedRecoveryRequired();
      }
      File? creation;
      if (_savedEnrollmentPath != null && index != null) {
        if (current != null) throw SavedRecoveryRequired();
        creation = await _stageSavedCreation(index, snapshotJson);
      }
      // Never publish the omission of a Saved row before its local marker.
      if (index != null) await _commitSavedIndex(index, snapshot.identity!);
      final saved = await _saveSnapshotJson(
        snapshotJson,
        current: current,
        accountingOwner: enableSyncAccountingTrial ? snapshot.identity : null,
        appendOwner: appendOwner,
        previous: previous,
      );
      if (creation != null) {
        await creation.delete();
        _savedEnrollmentPath = null;
      }
      // A prepared set alone cannot authorize a retry if the previous
      // account advanced while replacing the primary failed.
      final source = _joiningSavedFrom;
      if (source != null && index != null && source.owner != index.owner) {
        _joiningSavedFrom = null;
      }
      if (provider != null) _providerProfile?.commit(provider);
      if (index != null) await _retireFounderIndex(index, snapshot.identity!);
      _lastEncoded = saved;
    });
  }

  static void _requireCurrent(bool Function()? current) {
    if (current != null && !current()) {
      throw StateError('The contact changed. Review it again.');
    }
  }

  Future<_PublishedRows?> _saveSnapshotJson(
    Map<String, dynamic> snapshotJson, {
    bool Function()? current,
    IdentityRecord? accountingOwner,
    IdentityRecord? appendOwner,
    _PublishedRows? previous,
  }) async {
    final file = await _vaultFile();
    if (_savedLocked) throw SavedRecoveryRequired();
    if (_savedEnrollmentPath != null && _savedEnrollmentPath != file.absolute.path) {
      throw SavedRecoveryRequired();
    }
    if (_checkedVaultPath != file.absolute.path) {
      _lastValidated = null;
      previous = null;
      // A caller which never opened this vault cannot replace its index
      // with the absence of an optional field from an old snapshot.
      if (_savedIndex == null &&
          (_protectedRestore ||
              await _SavedCreation.pending(file) != null ||
              await _hasSavedReceipt(file) ||
              await Directory('${file.path}.saved').exists() ||
              await Directory('${file.path}.saved-bound').exists())) {
        throw SavedRecoveryRequired();
      }
      _checkedVaultPath = file.absolute.path;
    }
    await file.parent.create(recursive: true);
    final key = await _readOrCreateVaultKey();
    _AccountingCommit? accounting;
    if (accountingOwner != null) {
      // Use this publication's path and key once, including hardware-backed
      // storage. An unrelated protected-restore refusal must precede any debit.
      _requireCurrent(current);
      accounting = await _syncAccounting.prepare(
        file, key, accountingOwner, snapshotJson,
      );
      // Contact reviews keep their ordered checks around the durable debit.
      if (current != null && accounting != null && !await accounting()) {
        snapshotJson['syncAccountingV2'] = _syncAccounting._witness;
      }
      _requireCurrent(current);
    }
    final selected = appendOwner == null
        ? null
        : _AppendRows.select(appendOwner, snapshotJson, previous);
    final request = _VaultEncryptRequest(
      path: file.absolute.path,
      snapshotJson: snapshotJson,
      previousRows: _lastValidated?.proofs,
      append: selected?.plan,
      key: key,
      nonce: _secureRandomBytes(Chacha20.poly1305Aead().nonceLength),
    );
    _lastValidated = null;
    if (current == null) {
      final (validated, encoded) = accounting == null
          ? await compute(
              _commitVault, request, debugLabel: 'conest-vault-save',
            )
          : await _commitWithAccounting(request, accounting);
      _lastValidated = validated;
      if (encoded == null || selected == null) return null;
      return (
        rows: encoded.digest == null ? null : selected.rows,
        encoded: encoded,
      );
    }
    _requireCurrent(current);
    try {
      final ready = await compute(
        _prepareVault, request, debugLabel: 'conest-vault-review',
      );
      await _publishVault(request.path, ready, current: current);
      _lastValidated = ready;
      return null;
    } catch (_) {
      // The writer is still serialized. Never leave a retired decision
      // staged, even if the primary or backup replacement was interrupted.
      for (final suffix in ['.tmp', '.bak.tmp']) {
        final staged = File('${request.path}$suffix');
        try {
          if (await staged.exists()) await staged.delete();
        } on FileSystemException {
          // Unpublished files are ignored on open and overwritten on retry.
        }
      }
      rethrow;
    }
  }

  static Future<void> _stageVault(
    _VaultEncryptRequest request, {
    List<int>? previous,
  }) async {
    final envelope = await _encodeAndEncryptVault(request, previous);
    await _writeBytesFlushed(File('${request.path}.tmp'), envelope);
  }

  static Future<_CheckedRows?> _stageBackup(
    (String, List<int>, int, Uint8List?) input, {
    _VaultEncryptRequest? append,
  }) async {
    final (path, key, size, prior) = input;
    final file = File(path);
    // Rotate exactly the authenticated bytes for bounded vaults. Above
    // this limit keep the streaming copy to avoid retaining two buffers.
    final Uint8List? bytes;
    if (append != null) {
      bytes = await readRotationBytes(file, size);
    } else if (!buffersBackup(size)) {
      bytes = null;
    } else if (size <= _mib) {
      bytes = await file.readAsBytes();
    } else {
      bytes = await readRotationBytes(file, size);
    }
    final checked = await _validPrimary(
      file, key, bytes, prior, keepClear: append != null,
    );
    // Validate before encoding on the append path. Stage and flush the
    // new primary first, even when the previous image cannot be reused.
    if (append != null) await _stageVault(append, previous: checked?.clear);
    if (checked == null) return null;
    await _copyFlushed(file, File('$path.bak.tmp'), validated: bytes);
    return checked.rows;
  }

  static const _mib = 1024 * 1024;
  static const _parallelBackup = bool.fromEnvironment('CONEST_VAULT_PARALLEL');
  static final _largerRotation =
      const bool.hasEnvironment('CONEST_VAULT_ROTATE_2M')
          ? const bool.fromEnvironment('CONEST_VAULT_ROTATE_2M')
          : appendRowsEnabled;

  // The serial writer retains larger encrypted inputs only until the
  // backup has been written. Never expand the parallel window.
  @visibleForTesting
  static bool buffersBackup(int length) =>
      length >= 0 &&
      length <= (_largerRotation && !_parallelBackup ? 2 * _mib : _mib);

  @visibleForTesting
  static Future<Uint8List> readRotationBytes(File file, int size) async {
    // The primary may have grown since stat(). Bound the actual read as
    // well as the admission check. Never authenticate a truncated prefix.
    if (!buffersBackup(size)) throw RangeError.value(size, 'size');
    final handle = await file.open();
    try {
      var bytes = await handle.read(size);
      var filled = bytes.length;
      if (filled > 0 && filled < size) {
        // A short read can make progress without reaching EOF. Keep the
        // same handle, filling only the remainder of the admitted size.
        bytes = Uint8List(size)..setAll(0, bytes);
        while (filled < size) {
          final n = await handle.readInto(bytes, filled, size);
          if (n <= 0 || n > size - filled) break;
          filled += n;
        }
      }
      if (filled != size || await handle.length() != size) {
        throw FileSystemException('Vault size changed during backup.', file.path);
      }
      return bytes;
    } finally {
      await handle.close();
    }
  }

  // Prepare the encrypted primary and its rotation on the same worker as
  // a normal save. No canonical vault names change until both accounting
  // records have committed. Join both jobs on failure before the next save.
  Future<(_CheckedRows?, _AppendResult?)> _commitWithAccounting(
    _VaultEncryptRequest request,
    _AccountingCommit commit,
  ) async {
    late (_CheckedRows?, _AppendResult?) staged;
    late bool committed;
    await Future.wait<void>([
      compute(_stageCommit, request, debugLabel: 'conest-vault-save')
          .then<void>((result) {
            staged = result;
          }),
      commit().then<void>((ok) {
        committed = ok;
      }),
    ]);
    if (committed) {
      await _publishVault(request.path, staged.$1);
      return staged;
    }

    // The optimistic generation was never authorized. Prepare new bytes
    // with an explicit hold and a fresh nonce, including the append proof.
    final nonce = _secureRandomBytes(request.nonce.length);
    if (listEquals(nonce, request.nonce)) {
      throw StateError('Cannot safely restage this vault.');
    }
    request.snapshotJson['syncAccountingV2'] = _syncAccounting._witness;
    final held = _VaultEncryptRequest(
      path: request.path,
      snapshotJson: request.snapshotJson,
      previousRows: request.previousRows,
      append: request.append,
      key: request.key,
      nonce: nonce,
    );
    return compute(_commitVault, held, debugLabel: 'conest-vault-held');
  }

  static Future<(_CheckedRows?, _AppendResult?)> _stageCommit(
    _VaultEncryptRequest request,
  ) async {
    final ready = await _prepareVault(request);
    return (ready, request.encoded);
  }

  static Future<(_CheckedRows?, _AppendResult?)> _commitVault(
    _VaultEncryptRequest request,
  ) async {
    final staged = await _stageCommit(request);
    await _publishVault(request.path, staged.$1);
    return staged;
  }

  static Future<_CheckedRows?> _prepareVault(_VaultEncryptRequest request) async {
    final path = request.path;
    final file = File(path);
    final previous = await file.stat();
    final rotate = previous.type == FileSystemEntityType.file;
    final input = (path, request.key, previous.size, request.previousRows);
    if (rotate && request.append?.digest != null &&
        previous.size > 0 && buffersBackup(previous.size)) {
      return _stageBackup(input, append: request);
    }
    _CheckedRows? ready;
    if (rotate &&
        _parallelBackup &&
        previous.size >= 256 * 1024 &&
        previous.size <= 4 * _mib &&
        Platform.numberOfProcessors >= 4 &&
        VaultEnvelope.isNative) {
      // Only prepare independent temporary files concurrently. Neither
      // name can be published until both jobs have stopped, even on failure.
      // No controller state or full history goes to the validation worker.
      await Future.wait<void>([
        compute(_stageBackup, input, debugLabel: 'conest-vault-backup')
            .then<void>((valid) {
              ready = valid;
            }),
        _stageVault(request),
      ]);
    } else {
      await _stageVault(request);
      if (rotate) ready = await _stageBackup(input);
    }
    return ready;
  }

  static Future<void> _publishVault(
    String path,
    _CheckedRows? ready, {
    bool Function()? current,
  }) async {
    _requireCurrent(current);
    if (ready != null) {
      await _atomicReplace(File('$path.bak.tmp'), File('$path.bak'));
    }
    await _atomicReplace(File('$path.tmp'), File(path), current: current);
  }

  // Only bad content can skip rotation. Propagate I/O and worker failures
  // so a failed backup or validation cannot acknowledge a new commit.
  static Future<({_CheckedRows rows, List<int>? clear})?> _validPrimary(
    File file,
    List<int> key,
    List<int>? bytes,
    Uint8List? prior, {
    required bool keepClear,
  }) async {
    try {
      final clear = await VaultEnvelope.decode(
        bytes ?? await file.readAsBytes(),
        key: key,
      );
      final rows = _BackupRows.validate(clear, prior);
      return (rows: rows, clear: keepClear ? clear : null);
    } on SecretBoxAuthenticationError {
      return null;
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    } on ArgumentError {
      return null;
    }
  }

  /// Deletes [directory] with everything in it. A write that was already
  /// under way (a session saved in the background) can add a file while the
  /// delete runs: "Directory not empty"; the delete then runs again.
  static Future<void> _deleteTree(Directory directory) async {
    for (var attempt = 0; await directory.exists(); attempt++) {
      try {
        await directory.delete(recursive: true);
      } on FileSystemException {
        if (attempt >= 10) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  }

  Future<void> clear() {
    if (_snapshotsClosed) return Future.error(StateError('Vault is closed.'));
    return _clearing ??= _ordered(_clear).whenComplete(() {
      _clearing = null;
    });
  }

  Future<void> _clear() async {
    _lastValidated = null;
    _lastEncoded = null;
    _providerProfile?.invalidate();
    await closeGroupHistory();
    // Session writes already under way finish first; any later one is
    // refused (a write landing mid-delete failed it, or brought it back).
    _ratchetEpoch++;
    await Future.wait([
      for (final write in _ratchetWrites.toList())
        write.catchError((Object _) {}),
    ]);
    final file = await _vaultFile();
    await _deleteTree(Directory('${file.path}.sync-usage'));
    await _deleteTree(Directory('${file.path}.sync-bound'));
    _syncAccounting.reset();
    await _deleteTree(Directory('${file.path}.groups'));
    await _deleteTree(Directory('${file.path}.ratchet'));
    await _deleteTree(Directory('${file.path}.matrix'));
    await _deleteTree(Directory('${file.path}.matrix-personal'));
    for (final candidate in <File>[
      _SavedCreation.target(file),
      File('${_SavedCreation.target(file).path}.tmp'),
      file,
      ..._ProviderProfile.files(file),
      File('${file.path}.tmp'),
      File('${file.path}.bak'),
      File('${file.path}.bak.tmp'),
      File('${file.path}.recover.tmp'),
      for (final suffix in ['', '.tmp', '.replace-old'])
        File('${file.path}.saved-recovery$suffix'),
      File('${file.path}.replace-old'),
      File('${file.path}.errors'),
      File('${file.path}.errors.tmp'),
      File('${file.path}.previews'),
      File('${file.path}.previews.tmp'),
    ]) {
      if (await candidate.exists()) await candidate.delete();
    }
    await _deleteTree(Directory('${file.path}.saved'));
    await _deleteTree(Directory('${file.path}.saved-bound'));
    await _keyProvider.clear();
    _savedIndex = _storedSavedIndex = _joiningSavedFrom = null;
    _savedRecovery._reset(file);
    _savedLocked = false;
    _savedProfile = null;
    _checkedVaultPath = null;
    _founderMarker = _retiredFor = null;
    _savedEnrollmentPath = enrollFreshSavedProfiles && !_protectedRestore
        ? file.absolute.path
        : null;
    _canEnrollSaved = true;
  }

  static Future<void> _writeFlushed(File file, String contents) =>
      _writeBytesFlushed(file, utf8.encode(contents));

  static Future<void> _writeBytesFlushed(File file, Uint8List contents) async {
    await file.parent.create(recursive: true);
    await file.create();
    await _restrictOwnerOnly(file);
    final handle = await file.open(mode: FileMode.write);
    try {
      await handle.writeFrom(contents);
      await handle.flush();
    } finally {
      await handle.close();
    }
    await _restrictOwnerOnly(file);
  }

  // Diagnostic runs only. Keep the same permissions, durable flush, close
  // and replacement ordering as the ordinary write above.
  Future<void> _writeFlushedMeasured(
    File file,
    String contents,
    EnvelopeStageTimings timings,
  ) async {
    await timings.measure(EnvelopeStage.ratchetFilePrepare, () async {
      await file.parent.create(recursive: true);
      await file.create();
      await _restrictOwnerOnly(file);
    });
    final handle = await timings.measure(
      EnvelopeStage.ratchetFileOpen,
      () => file.open(mode: FileMode.write),
    );
    try {
      await timings.measure(
        EnvelopeStage.ratchetFileWrite,
        () => handle.writeString(contents),
      );
      await timings.measure(EnvelopeStage.ratchetFileFlush, handle.flush);
    } finally {
      await timings.measure(EnvelopeStage.ratchetFileClose, handle.close);
    }
    await timings.measure(
      EnvelopeStage.ratchetFileRestrict,
      () => _restrictOwnerOnly(file),
    );
  }

  static Future<void> _copyFlushed(
    File source,
    File target, {
    List<int>? validated,
  }) async {
    await target.create(recursive: true);
    await _restrictOwnerOnly(target);
    final handle = await target.open(mode: FileMode.write);
    try {
      if (validated != null) {
        await handle.writeFrom(validated);
      } else {
        await for (final chunk in source.openRead()) {
          await handle.writeFrom(chunk);
        }
      }
      await handle.flush();
    } finally {
      await handle.close();
    }
    await _restrictOwnerOnly(target);
  }

  static Future<void> _atomicReplace(
    File source,
    File target, {
    bool Function()? current,
  }) async {
    _requireCurrent(current);
    try {
      await source.rename(target.path);
      return;
    } on FileSystemException {
      // Windows may refuse rename-over-existing. Keep a rollback name until
      // the new same-directory file has taken the canonical path.
    }
    final rollback = File('${target.path}.replace-old');
    _requireCurrent(current);
    if (await rollback.exists()) {
      _requireCurrent(current);
      await rollback.delete();
    }
    if (await target.exists()) {
      _requireCurrent(current);
      await target.rename(rollback.path);
    }
    try {
      _requireCurrent(current);
      await source.rename(target.path);
      if (await rollback.exists()) await rollback.delete();
    } catch (_) {
      if (await rollback.exists() && !await target.exists()) {
        await rollback.rename(target.path);
      }
      rethrow;
    }
  }

  Future<List<int>> _readOrCreateVaultKey() async {
    return _keyProvider.readOrCreateKey();
  }

  Future<File> _vaultFile() async {
    final provider = _vaultFileProvider;
    if (provider != null) {
      return provider();
    }
    final directory = await getApplicationSupportDirectory();
    return File('${directory.path}/$_vaultFileName');
  }
}

class _FileRatchetStore implements RatchetStore {
  _FileRatchetStore(this._vault, this._directory, this.pickleKey, this._epoch);

  final VaultStore _vault;
  final Directory _directory;
  final int _epoch;
  @override
  final List<int> pickleKey;

  File get _accountFile => File('${_directory.path}/account');

  File _peerFile(String deviceId) => File(
    '${_directory.path}/${hashes.sha256.convert(utf8.encode(deviceId))}.peer',
  );

  @override
  Future<String?> readAccount() async =>
      await _accountFile.exists() ? _accountFile.readAsString() : null;

  @override
  Future<void> writeAccount(String pickle) => _write(_accountFile, pickle);

  @override
  Future<RatchetPeerState?> readPeer(String deviceId) async {
    final file = _peerFile(deviceId);
    if (!await file.exists()) return null;
    return RatchetPeerState.fromJson(
      jsonDecode(await file.readAsString()) as Map<String, dynamic>,
    );
  }

  @override
  Future<void> writePeer(String deviceId, RatchetPeerState state) =>
      _write(_peerFile(deviceId), jsonEncode(state.toJson()));

  @override
  Future<void> deletePeer(String deviceId) async {
    final file = _peerFile(deviceId);
    if (await file.exists()) await file.delete();
  }

  Future<void> _write(File file, String contents) {
    // After a reset this store is gone: a late write must not bring it back.
    if (_vault._ratchetEpoch != _epoch) return Future<void>.value();
    final write = () async {
      final temporary = File('${file.path}.tmp');
      final timings = EnvelopeStageTimings.currentOperation;
      if (timings == null) {
        await VaultStore._writeFlushed(temporary, contents);
        await VaultStore._atomicReplace(temporary, file);
      } else {
        await _vault._writeFlushedMeasured(temporary, contents, timings);
        await timings.measure(
          EnvelopeStage.ratchetFileCommit,
          () => VaultStore._atomicReplace(temporary, file),
        );
      }
    }();
    _vault._ratchetWrites.add(write);
    return write.whenComplete(() => _vault._ratchetWrites.remove(write));
  }
}

/// Deletes [directory] and everything in it, retrying while another writer
/// (such as Tor shutting down) briefly keeps adding files.
Future<void> deleteDirectoryWithRetries(
  Directory directory, {
  int attempts = 10,
  Duration pause = const Duration(milliseconds: 500),
}) async {
  for (var attempt = 1; ; attempt++) {
    try {
      if (await directory.exists()) await directory.delete(recursive: true);
      return;
    } on FileSystemException {
      if (attempt >= attempts) rethrow;
      await Future<void>.delayed(pause);
    }
  }
}
