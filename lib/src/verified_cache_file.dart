import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'attachment_block_worker.dart';
import 'native_attachment_crypto.dart';

/// Bytes established by a whole-file verification and checked again at this
/// position. Only this library constructs receipts, and closing their owner
/// retires every outstanding receipt.
final class VerifiedCacheChunk {
  VerifiedCacheChunk._(this._owner, this.index, Uint8List bytes, Uint8List hash)
    : bytes = bytes.asUnmodifiableView(),
      hash = hash.asUnmodifiableView();
  final VerifiedCacheFile _owner;
  final int index;
  final Uint8List bytes;
  final Uint8List hash;
  bool get current => _owner.current;
  int get fileSize => _owner.size;
  int get blockSize => _owner.block;
  String get fileHashBase64 => _owner.fileHashBase64;
  bool belongsTo(VerifiedCacheFile owner) =>
      identical(owner, _owner) && current;
}

/// A revocable local selection. It owns no snapshots, transport, account or
/// worker pool. The transfer owner supplies the authenticated expected hash
/// and checks its profile, media session and consent through [allowed].
final class VerifiedCacheFile {
  VerifiedCacheFile._({
    required this.path,
    required this.size,
    required this.block,
    required this.fileHashBase64,
    required AttachmentBlockWorker worker,
    required bool Function() allowed,
  }) : _worker = worker,
       _allowed = allowed;
  static const maxSize = 30 * 1024 * 1024;
  static const maxSelections = 16;
  static int _selections = 0;
  final String path;
  final int size;
  final int block;
  final String fileHashBase64;
  final AttachmentBlockWorker _worker;
  final bool Function() _allowed;
  NativeVerifiedAttachmentSource? _native;
  List<Uint8List>? _hashes;
  bool _prepared = false;
  bool _closed = false;
  int _reading = 0;
  final _stop = Completer<void>();
  Future<void>? _closing;
  bool get isNative => _native != null;
  int get count => (size + block - 1) ~/ block;

  bool get current => _prepared && _permitted();

  bool _permitted() {
    if (_closed) return false;
    var allowed = false;
    try {
      allowed = _allowed();
    } catch (_) {}
    if (!allowed) unawaited(close());
    return allowed;
  }

  static Future<VerifiedCacheFile?> open({
    required File file,
    required int size,
    required int block,
    required Uint8List expectedHash,
    required AttachmentBlockWorker worker,
    required bool Function() allowed,
    bool useNative = true,
  }) async {
    if (size < 1 ||
        size > maxSize ||
        !const [128 * 1024, 1024 * 1024, 4 * 1024 * 1024].contains(block) ||
        expectedHash.length != 32 ||
        _selections >= maxSelections) {
      return null;
    }
    final path = file.absolute.path;
    if (path.length > 32768 ||
        path.contains('\x00') ||
        file.uri.pathSegments.contains('..')) {
      return null;
    }
    final hash = Uint8List.fromList(expectedHash);
    final native = useNative ? NativeAttachmentCrypto.tryCreate() : null;
    // Inspect optional ABI support before handling ordinary selection errors.
    final accelerated = native?.supportsVerifiedSources ?? false;
    final selected = VerifiedCacheFile._(
      path: path,
      size: size,
      block: block,
      fileHashBase64: base64Encode(hash),
      worker: worker,
      allowed: allowed,
    );
    _selections++;
    var accepted = false;
    try {
      if (!selected._permitted()) return null;
      if (accelerated) {
        selected._native = native!.reserveVerifiedSource(
          path: path,
          sizeBytes: size,
          blockSize: block,
          expectedHash: hash,
        );
        if (selected._native == null) return null;
      }
      final result = await worker.prepareCache(
        source: selected._native,
        file: selected._native != null
            ? null
            : (path: path, size: size, block: block, hash: hash),
      );
      if (!result.verified || !selected._permitted()) return null;
      if (selected._native == null) {
        final rows = result.hashes;
        if (rows == null ||
            rows.length != selected.count ||
            rows.any((row) => row.length != 32)) {
          return null;
        }
        selected._hashes = List.unmodifiable(
          rows.map((row) => Uint8List.fromList(row).asUnmodifiableView()),
        );
      }
      selected._prepared = true;
      accepted = true;
      return selected;
    } on StateError {
      return null;
    } on Exception {
      return null;
    } finally {
      if (!accepted) await selected.close();
    }
  }

  Future<VerifiedCacheChunk?> read(int index) async {
    if (!current || index < 0 || index >= count) return null;
    if (_reading >= 2) throw AttachmentBlockBusy();
    _reading++;
    try {
      final left = size - index * block;
      final length = left < block ? left : block;
      final result = await Future.any<({Uint8List bytes, Uint8List hash})?>([
        _worker.readCache(
          source: _native,
          index: index,
          length: length,
          file: _native != null
              ? null
              : (path: path, size: size, block: block, hash: _hashes![index]),
        ),
        _stop.future.then((_) => null),
      ]);
      if (result == null ||
          !current ||
          result.bytes.length != length ||
          result.hash.length != 32) {
        return null;
      }
      return VerifiedCacheChunk._(this, index, result.bytes, result.hash);
    } finally {
      _reading--;
    }
  }

  Future<void> close() => _closing ??= _close();
  Future<void> _close() async {
    if (_closed) return;
    _closed = true;
    _prepared = false;
    _hashes = null;
    _selections--;
    _stop.complete();
    await _native?.close();
  }
}
