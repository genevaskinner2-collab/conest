import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'group_file_manifest.dart';
import 'native_attachment_crypto.dart';

/// A durable range disappeared or was damaged after the last recovery.
/// A new download can ask for it again without discarding other pieces.
class MissingGroupPiece extends StateError {
  MissingGroupPiece(this.index) : super('Waiting for missing file pieces.');
  final int index;
}

/// App-owned piece cache. Authorization and receive/storage policy belong to
/// the caller and must be rechecked before every read/write. Never use a remote
/// filename as a path. Completed pieces are published by atomic rename only
/// after hash verification and flush; recovery derives availability from bytes.
class GroupFileStore {
  GroupFileStore({required Directory root, required this.manifest})
    : directory = Directory(
        '${root.path}/${sha256.convert(utf8.encode(jsonEncode(manifest.toPayload())))}',
      );

  final Directory directory;
  final GroupFileManifest manifest;
  Future<void> _tail = Future.value();
  Future<Set<int>>? _recovering;
  final _reads = <Future<Uint8List?>>{};
  Object _generation = Object();
  int _queuedWrites = 0;

  /// Writes waiting at most: the four pieces of a download window and the
  /// pieces asked of a second provider (hedged) alongside them.
  static const int maxQueuedWrites = 8;

  Future<T> _serialize<T>(Future<T> Function() action) {
    final result = _tail.then((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  /// Returns only verified durable piece indices. Incomplete staging files are
  /// ignored. A damaged piece is treated as missing and can be replaced.
  Future<Set<int>> recover() {
    final active = _recovering;
    if (active != null) return active;
    final result = _serialize(() async {
      if (!await directory.exists()) return const <int>{};
      return Set<int>.unmodifiable(await _recover(directory.path, manifest));
    });
    late final Future<Set<int>> checked;
    checked = result.whenComplete(() {
      if (identical(_recovering, checked)) _recovering = null;
    });
    return _recovering = checked;
  }

  Future<void> writePiece(
    int index,
    Uint8List bytes, {
    bool Function()? stillWanted,
  }) {
    if (bytes.length != manifest.lengthOf(index)) {
      return Future.error(const FormatException('Invalid group piece length.'));
    }
    if (_queuedWrites >= maxQueuedWrites) {
      return Future.error(StateError('Group file write queue is full.'));
    }
    // Own the buffer before yielding; transport buffers may be reused.
    final owned = TransferableTypedData.fromList([bytes]);
    _queuedWrites++;
    _recovering = null;
    return _serialize(() {
      return _writeGuarded(index, owned, stillWanted);
    }).whenComplete(() => _queuedWrites--);
  }

  // The write queue and the worker's verification and flush can both
  // outlive the request. Recovery sees only pieces published by rename.
  Future<void> _writeGuarded(
    int index,
    TransferableTypedData bytes,
    bool Function()? stillWanted,
  ) async {
    if (stillWanted?.call() == false) {
      throw StateError('Group piece request retired.');
    }
    final staged = File('${directory.path}/$index.pending');
    try {
      await _stage(directory.path, index, manifest.pieceHashes[index], bytes);
      if (stillWanted?.call() == false) {
        throw StateError('Group piece request retired.');
      }
      await staged.rename('${directory.path}/$index.piece');
    } catch (_) {
      await _discard(staged);
      rethrow;
    }
  }

  /// Verify again before serving: cached files may have been evicted or damaged
  /// since their last availability announcement.
  Future<Uint8List?> readPiece(int index) {
    final length = manifest.lengthOf(index);
    // Reads use independent file handles inside their worker isolates. Wait
    // for writes already queued, then allow verified pieces to be served in
    // parallel; routing every read through [_serialize] serialized the
    // provider's four-piece window and throttled group transfers.
    final turn = _generation;
    late final Future<Uint8List?> read;
    read = _tail
        .then((_) async {
          if (!identical(turn, _generation)) return null;
          final bytes = await _read(
            directory.path,
            index,
            length,
            manifest.pieceHashes[index],
          );
          return identical(turn, _generation) ? bytes : null;
        })
        .whenComplete(() => _reads.remove(read));
    _reads.add(read);
    return read;
  }

  /// Assemble only into an app-owned path, and publish only after a separate
  /// whole-file hash check. Inconsistent signed manifests never produce a file.
  Future<File> assemble() =>
      _serialize(() async => File(await _assemble(directory.path, manifest)));

  /// Remove all locally cached pieces and the assembled copy while retaining
  /// the signed manifest held by the conversation. Availability therefore
  /// becomes empty until this device downloads the file again.
  Future<void> evict() {
    _generation = Object();
    _recovering = null;
    final reads = _reads.toList();
    return _serialize(() async {
      // Join only reads that preceded eviction. A later one waits on us.
      await Future.wait(reads.map((read) => read.catchError((_) => null)));
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    });
  }
}

Future<void> _discard(File staged) async {
  try {
    await staged.delete();
  } on FileSystemException {
    // Missing or interrupted staging files never contribute to recovery.
  }
}

Future<Set<int>> _recover(String path, GroupFileManifest description) =>
    Isolate.run(() async {
      final verified = <int>{};
      // Sparse caches can have a single durable range out of 512. List
      // once, ignore staging files and links, then verify only signed names.
      final present = <int>{};
      final count = description.pieceHashes.length;
      try {
        await for (final entity in Directory(path).list(followLinks: false)) {
          if (entity is! File) continue;
          final name = entity.uri.pathSegments.last;
          if (name.length > 9 || !name.endsWith('.piece')) continue;
          final index = int.tryParse(name.substring(0, name.length - 6));
          if (index != null &&
              index >= 0 &&
              index < count &&
              name == '$index.piece') {
            present.add(index);
            if (present.length == count) break;
          }
        }
      } on FileSystemException {
        // The OS may purge all or part of an app cache during the listing.
      }
      for (var piece = 0; piece < description.pieceHashes.length; piece++) {
        if (!present.contains(piece)) continue;
        if (await _readVerified(
              path,
              piece,
              description.lengthOf(piece),
              description.pieceHashes[piece],
            ) !=
            null) {
          verified.add(piece);
        }
      }
      return verified;
    });

Future<void> _stage(
  String path,
  int index,
  String hash,
  TransferableTypedData owned,
) => Isolate.run(() async {
  final bytes = owned.materialize().asUint8List();
  if (!_verifyPiece(hash, bytes)) {
    throw const FormatException('Group file piece failed verification.');
  }
  await Directory(path).create(recursive: true);
  final staged = File('$path/$index.pending');
  await staged.writeAsBytes(bytes, flush: true);
});

Future<Uint8List?> _read(String path, int index, int length, String hash) =>
    Isolate.run(() => _readVerified(path, index, length, hash));

Future<String> _assemble(String path, GroupFileManifest description) =>
    Isolate.run(() async {
      await Directory(path).create(recursive: true);
      final staged = File('$path/complete.pending');
      try {
        final output = await staged.open(mode: FileMode.writeOnly);
        try {
          for (var i = 0; i < description.pieceHashes.length; i++) {
            final body = await _readExact(path, i, description.lengthOf(i));
            if (body == null) throw MissingGroupPiece(i);
            await output.writeFrom(body);
          }
          await output.flush();
        } finally {
          await output.close();
        }
        await _checkStagedFile(staged, description);
        return (await staged.rename('$path/complete')).path;
      } catch (_) {
        await _discard(staged);
        rethrow;
      }
    });

/// Verify every signed range and the whole digest from the same flushed
/// file. The native reader receives one path for the entire assembly.
Future<void> _checkStagedFile(File file, GroupFileManifest manifest) async {
  final result = manifest.sizeBytes >= _nativeThreshold
      ? _workerCrypto?.hashGroupFile(file.path)
      : null;
  final String? hash;
  if (result != null) {
    if (result.sizeBytes != manifest.sizeBytes ||
        result.pieceHashes.length != manifest.pieceHashes.length) {
      throw const FormatException('Group file size mismatch.');
    }
    for (var i = 0; i < result.pieceHashes.length; i++) {
      if (result.pieceHashes[i] != manifest.pieceHashes[i]) {
        throw MissingGroupPiece(i);
      }
    }
    hash = result.fileHash;
  } else {
    String? digest;
    final whole = sha256.startChunkedConversion(
      ChunkedConversionSink<Digest>.withCallback(
        (values) => digest = values.single.toString(),
      ),
    );
    final input = await file.open();
    try {
      for (var i = 0; i < manifest.pieceHashes.length; i++) {
        final bytes = await input.read(manifest.lengthOf(i));
        if (!manifest.verifyPiece(i, bytes)) throw MissingGroupPiece(i);
        whole.add(bytes);
      }
      if (await input.length() != manifest.sizeBytes) {
        throw const FormatException('Group file size mismatch.');
      }
    } finally {
      whole.close();
      await input.close();
    }
    hash = digest;
  }
  if (hash != manifest.fileHash) {
    throw const FormatException('Group file failed whole-file verification.');
  }
}

Future<Uint8List?> _readVerified(
  String path,
  int index,
  int length,
  String hash,
) async {
  final bytes = await _readExact(path, index, length);
  return bytes != null && _verifyPiece(hash, bytes) ? bytes : null;
}

Future<Uint8List?> _readExact(String path, int index, int length) async {
  final file = File('$path/$index.piece');
  try {
    final input = await file.open();
    try {
      if (await input.length() != length) return null;
      final bytes = await input.read(length);
      if (bytes.length != length || await input.length() != length) return null;
      return bytes;
    } finally {
      await input.close();
    }
  } on FileSystemException {
    return null;
  }
}

// Lazily loaded once per worker. Avoid crossing the FFI for small pieces.
const _nativeThreshold = 64 * 1024;
final _workerCrypto = NativeAttachmentCrypto.tryCreate();

bool _verifyPiece(String hash, Uint8List bytes) {
  final digest = bytes.length >= _nativeThreshold
      ? _workerCrypto?.hashPiece(bytes)
      : null;
  return (digest == null ? sha256.convert(bytes) : Digest(digest)).toString() ==
      hash;
}
