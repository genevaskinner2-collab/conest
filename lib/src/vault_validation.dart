part of 'storage.dart';

// No file or persistent index. A successful validation can retain digests
// of complete, typed row blocks for this one store until the next rotation.
// Opening or recovering a snapshot always decodes every row.
typedef _CheckedRows = ({Uint8List? proofs, int reusedBytes});
typedef _ProjectNative =
    ffi.Int64 Function(
      ffi.Uint32,
      ffi.Pointer<ffi.Uint8>,
      ffi.UintPtr,
      ffi.UintPtr,
      ffi.UintPtr,
    );
typedef _ProjectRows = int Function(int, ffi.Pointer<ffi.Uint8>, int, int, int);

abstract final class _BackupRows {
  static const enabled = bool.fromEnvironment(
    'CONEST_VAULT_ROW_CHECKS',
    defaultValue: true,
  );
  // This optimization takes a second plaintext buffer on the commit worker.
  // Keep the existing full reader for larger vaults and small snapshots.
  static const _maxScratchInput = 4 * 1024 * 1024;
  static const _limit = 16384;
  static const _width = 32;
  static final _ProjectRows? _project = _load();

  static _ProjectRows? _load() {
    if (!VaultEnvelope.isNative) return null;
    const name = 'conest_vault_validation_v1';
    for (final candidate in conestNativeLibraryCandidates()) {
      final ffi.DynamicLibrary library;
      try {
        library = ffi.DynamicLibrary.open(candidate);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(name)) return null;
      final call = library.lookupFunction<_ProjectNative, _ProjectRows>(name);
      if (call(0, ffi.nullptr, 0, 0, 0) != 1) {
        throw StateError('Unexpected vault validation ABI.');
      }
      return call;
    }
    return null;
  }

  /// The envelope has already been authenticated in full. Only this
  /// disposable parse may omit rows. Any unsupported layout falls back to
  /// the complete V1 reader. Discard new proofs if that reader throws.
  static _CheckedRows validate(List<int> clear, Uint8List? prior) {
    if (enabled &&
        clear.length >= 64 * 1024 &&
        clear.length <= _maxScratchInput) {
      final project = _project;
      if (project != null) {
        final known = prior?.length ?? 0;
        final capacity = min(_limit, 1 + clear.length ~/ 512);
        final offset = clear.length + known;
        final size = offset + capacity * _width;
        final ptr = calloc<ffi.Uint8>(size);
        final work = ptr.asTypedList(size);
        try {
          work.setAll(0, clear);
          if (prior != null) work.setAll(clear.length, prior);
          final result = project(
            1,
            ptr,
            clear.length,
            known ~/ _width,
            capacity,
          );
          if (result > 0) {
            final end = result >> 32;
            final count = result & 0xffffffff;
            if (end < 1 || end > clear.length || count > capacity) {
              throw StateError('Invalid vault validation output.');
            }
            VaultStore._parseSnapshot(Uint8List.sublistView(work, 0, end));
            return (
              proofs: count == 0
                  ? null
                  : work.sublist(offset, offset + count * _width),
              reusedBytes: clear.length - end,
            );
          }
        } finally {
          work.fillRange(0, size, 0);
          calloc.free(ptr);
        }
      }
    }
    VaultStore._parseSnapshot(clear);
    return (proofs: null, reusedBytes: 0);
  }
}
