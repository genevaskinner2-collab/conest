import 'dart:io';

import 'package:path/path.dart' as p;

/// Owns a fresh directory, including VaultStore backups and sidecars.
/// The parent must be private to the application and stable for the session.
/// This guards against accidental path reuse, not hostile filesystem races.
final class TemporaryVaultFiles {
  TemporaryVaultFiles._(this._root, this._marker);

  final Directory _root;
  final Directory _marker;
  Future<void>? _closing;
  bool _closed = false;
  bool _rootRemovalFailed = false;

  /// Vault data and the ownership marker were removed, but the final
  /// directory deletion failed. The path is no longer ours to retry.
  bool get rootRemovalFailed => _rootRemovalFailed;

  /// Never adopt an existing vault or infer ownership from a name prefix.
  static Future<TemporaryVaultFiles> create(Directory parent) async {
    final base = Directory(await parent.resolveSymbolicLinks());
    final root = await base.createTemp('conest-session-');
    try {
      final marker = await root.createTemp('.owner-');
      return TemporaryVaultFiles._(root, marker);
    } catch (_) {
      await root.delete();
      rethrow;
    }
  }

  /// Pass as VaultStore.vaultFileProvider only with a temporary key.
  Future<File> vaultFile() async {
    if (_closed) throw StateError('Temporary vault closed');
    await _checkOwner();
    // VaultStore derives backup, staging and directory names from this
    // path. Check direct children only, without walking session data.
    // Cleanup must still be able to unlink these entries.
    await for (final entry in _root.list(followLinks: false)) {
      if (entry is Link) {
        throw StateError('Unexpected link in temporary vault');
      }
    }
    if (_closed) throw StateError('Temporary vault closed');
    return File(p.join(_root.path, 'conest.vault'));
  }

  Future<void> _checkOwner() async {
    if (await FileSystemEntity.type(_root.path, followLinks: false) !=
            FileSystemEntityType.directory ||
        !p.equals(await _root.resolveSymbolicLinks(), _root.path) ||
        await FileSystemEntity.type(_marker.path, followLinks: false) !=
            FileSystemEntityType.directory) {
      throw StateError('Temporary vault directory changed');
    }
  }

  /// Drain writers first. Cleanup can be retried until the marker is gone.
  /// After that, every close returns the original result, including errors.
  /// Neither kind of failure reopens the vault.
  Future<void> close() {
    _closed = true;
    return _closing ??= _remove();
  }

  Future<void> _remove() async {
    try {
      await _checkOwner();
      // Keep the marker until all vault data has been removed. Dart's
      // recursive delete removes nested links without following them.
      await for (final entry in _root.list(followLinks: false)) {
        if (!p.equals(entry.path, _marker.path)) {
          await entry.delete(recursive: true);
        }
      }
      // Deleting entries while enumerating can leave a sidecar unseen.
      // Verify without mutating so a partial sweep remains retryable.
      await _checkOwner();
      await for (final entry in _root.list(followLinks: false)) {
        if (!p.equals(entry.path, _marker.path)) {
          throw StateError('Temporary vault cleanup incomplete');
        }
      }
      await _marker.delete();
    } catch (_) {
      _closing = null;
      rethrow;
    }

    // Keep _closing even on failure. A replacement could reuse both names.
    try {
      await _root.delete();
    } catch (_) {
      _rootRemovalFailed = true;
      rethrow;
    }
  }
}
