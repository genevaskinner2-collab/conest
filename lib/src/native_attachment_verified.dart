part of 'native_attachment_crypto.dart';

typedef _VerifiedReserveNative =
    UintPtr Function(Pointer<Uint8>, UintPtr, Uint64, Uint32, Pointer<Uint8>);
typedef _VerifiedReserve =
    int Function(Pointer<Uint8>, int, int, int, Pointer<Uint8>);
typedef _VerifiedPrepareNative = Bool Function(UintPtr);
typedef _VerifiedPrepare = bool Function(int);
typedef _VerifiedReadNative =
    Bool Function(UintPtr, Uint32, Pointer<Uint8>, UintPtr);
typedef _VerifiedRead = bool Function(int, int, Pointer<Uint8>, int);

final class _VerifiedSourceBindings {
  _VerifiedSourceBindings(DynamicLibrary library)
    : reserve = library
          .lookupFunction<_VerifiedReserveNative, _VerifiedReserve>(
            'conest_attachment_verified_source_v1',
          ),
      prepare = library
          .lookupFunction<_VerifiedPrepareNative, _VerifiedPrepare>(
            'conest_attachment_verified_prepare_v1',
          ),
      read = library.lookupFunction<_VerifiedReadNative, _VerifiedRead>(
        'conest_attachment_verified_read_v1',
      );
  final _VerifiedReserve reserve;
  final _VerifiedPrepare prepare;
  final _VerifiedRead read;

  static _VerifiedSourceBindings? lookup(DynamicLibrary library) {
    final names = [
      'conest_attachment_verified_source_v1',
      'conest_attachment_verified_prepare_v1',
      'conest_attachment_verified_read_v1',
    ];
    final count = names.where(library.providesSymbol).length;
    if (count == 0) return null;
    if (count != names.length ||
        !library.providesSymbol('conest_attachment_source_release_v2')) {
      throw StateError('Incomplete verified cache source ABI.');
    }
    return _VerifiedSourceBindings(library);
  }
}

/// One local cache selection, tied to the original offer's size, geometry and
/// whole-file hash. Registration owns the token before worker IO begins.
/// Reading still verifies the file and block; possession is not source consent.
final class NativeVerifiedAttachmentSource {
  NativeVerifiedAttachmentSource._(
    this._source,
    this.sizeBytes,
    this.blockSize,
    this.fileHashBase64,
  );
  final NativeAttachmentSource _source;
  final int sizeBytes;
  final int blockSize;
  final String fileHashBase64;
  int get count => (sizeBytes + blockSize - 1) ~/ blockSize;
  int bytesAt(int index) {
    RangeError.checkValueInInterval(index, 0, count - 1, 'index');
    final remaining = sizeBytes - index * blockSize;
    return remaining < blockSize ? remaining : blockSize;
  }

  Future<T> withHandle<T>(Future<T> Function(int) operation) =>
      _source.withHandle(operation);
  Future<void> close() => _source.close();
}

extension VerifiedAttachmentCrypto on NativeAttachmentCrypto {
  bool get supportsVerifiedSources =>
      _bindings.verified != null && _bindings.source != null;

  /// No filesystem IO on the rendering isolate. A worker prepares and reads
  /// using this owner's existing finalizable token.
  NativeVerifiedAttachmentSource? reserveVerifiedSource({
    required String path,
    required int sizeBytes,
    required int blockSize,
    required Uint8List expectedHash,
  }) {
    final verified = _bindings.verified;
    final release = _bindings.source?.release;
    if (verified == null || release == null) return null;
    final bytes = utf8.encode(path);
    if (bytes.isEmpty ||
        bytes.length > 32 * 1024 ||
        path.contains('\x00') ||
        sizeBytes <= 0 ||
        sizeBytes > 30 * 1024 * 1024 ||
        !const [128 * 1024, 1024 * 1024, 4 * 1024 * 1024].contains(blockSize) ||
        expectedHash.length != 32) {
      throw const FormatException('Invalid verified cache source.');
    }
    final input = malloc<Uint8>(bytes.length);
    final hash = malloc<Uint8>(32);
    try {
      input.asTypedList(bytes.length).setAll(0, bytes);
      hash.asTypedList(32).setAll(0, expectedHash);
      final id = verified.reserve(
        input,
        bytes.length,
        sizeBytes,
        blockSize,
        hash,
      );
      if (id == 0) throw StateError('Cannot register verified cache source.');
      return NativeVerifiedAttachmentSource._(
        NativeAttachmentSource._(id, release),
        sizeBytes,
        blockSize,
        base64Encode(expectedHash),
      );
    } finally {
      malloc.free(input);
      malloc.free(hash);
    }
  }

  /// Worker only. Failure stays a failed verification on this backend.
  bool prepareWorkerVerifiedSource(int id) =>
      id > 0 && _bindings.verified?.prepare(id) == true;

  /// Worker only. Native code publishes hash[32] + one verified block. Pack
  /// its view directly into the isolate response, then clear the native frame.
  ({TransferableTypedData output, Uint8List hash}) readWorkerVerifiedSource({
    required int id,
    required int index,
    required int length,
  }) {
    final read = _bindings.verified?.read;
    if (read == null ||
        id <= 0 ||
        index < 0 ||
        index > 0xffffffff ||
        length < 1 ||
        length > 4 * 1024 * 1024) {
      throw const FormatException('Invalid verified cache read.');
    }
    final frame = calloc<Uint8>(32 + length);
    final bytes = frame.asTypedList(32 + length);
    try {
      if (!read(id, index, frame, bytes.length)) {
        throw StateError('The selected cache file could not be verified.');
      }
      return (
        output: TransferableTypedData.fromList([
          Uint8List.sublistView(bytes, 32),
        ]),
        hash: Uint8List.fromList(Uint8List.sublistView(bytes, 0, 32)),
      );
    } finally {
      bytes.fillRange(0, bytes.length, 0);
      calloc.free(frame);
    }
  }
}
