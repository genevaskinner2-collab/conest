part of 'native_attachment_crypto.dart';

typedef _OutputReserveNative = UintPtr Function(UintPtr);
typedef _OutputReserveDart = int Function(int);
typedef _OutputSealNative =
    Bool Function(UintPtr, UintPtr, Uint32, Pointer<Uint8>, UintPtr);
typedef _OutputSealDart = bool Function(int, int, int, Pointer<Uint8>, int);
typedef _OutputTakeNative =
    Pointer<Uint8> Function(UintPtr, UintPtr, Pointer<Uint8>);
typedef _OutputTakeDart = Pointer<Uint8> Function(int, int, Pointer<Uint8>);

final class _OutputBindings {
  _OutputBindings(DynamicLibrary library)
    : reserve = library
          .lookupFunction<_OutputReserveNative, _OutputReserveDart>(
            'conest_sealed_output_reserve_v1',
          ),
      seal = library.lookupFunction<_OutputSealNative, _OutputSealDart>(
        'conest_sealed_output_apply_v1',
      ),
      take = library.lookupFunction<_OutputTakeNative, _OutputTakeDart>(
        'conest_sealed_output_take_v1',
      ),
      release = library.lookup<NativeFinalizerFunction>(
        'conest_sealed_output_release_v1',
      );

  final _OutputReserveDart reserve;
  final _OutputSealDart seal;
  final _OutputTakeDart take;
  final Pointer<NativeFinalizerFunction> release;
  late final free = release.asFunction<void Function(Pointer<Void>)>();
  static final _finalizers = <int, NativeFinalizer>{};
  NativeFinalizer get abandoned =>
      _finalizers[release.address] ??= NativeFinalizer(release);

  static _OutputBindings? lookup(DynamicLibrary library) {
    try {
      return _OutputBindings(library);
    } on ArgumentError {
      return null;
    }
  }
}

/// One caller-owned private-spool ticket. Only its integer id goes to the
/// worker. The caller cancels even on worker death or a dropped response.
/// After a successful claim only the returned ciphertext owns the memory.
final class NativeSealedOutput implements Finalizable {
  NativeSealedOutput._(this._bindings, this.id, this._length);

  final _OutputBindings _bindings;
  final int id;
  final int _length;
  bool _live = true;

  static NativeSealedOutput? _reserve(_OutputBindings bindings, int length) {
    final id = bindings.reserve(length);
    if (id == 0) return null;
    final token = Pointer<Void>.fromAddress(id);
    try {
      final result = NativeSealedOutput._(bindings, id, length);
      // Backup for the death of the owner isolate itself. Ordinary shutdown
      // and worker termination both explicitly close every active ticket.
      bindings.abandoned.attach(result, token, detach: result);
      return result;
    } catch (_) {
      bindings.free(token);
      rethrow;
    }
  }

  ({Uint8List ciphertext, Uint8List hash}) take() {
    if (!_live) throw StateError('Attachment output retired.');
    Pointer<Uint8> digest = nullptr;
    try {
      digest = calloc<Uint8>(NativeAttachmentCrypto._hashLength);
      final output = _bindings.take(id, _length, digest);
      if (output == nullptr) throw StateError('No verified attachment output.');
      final hash = Uint8List.fromList(
        digest.asTypedList(NativeAttachmentCrypto._hashLength),
      );
      // No await or callback between the native claim and the handoff.
      // If creating the external view fails, the finally block retires it.
      _bindings.abandoned.detach(this);
      final ciphertext = output.asTypedList(
        _length + NativeAttachmentCrypto._tagLength,
        finalizer: _bindings.release,
        token: Pointer<Void>.fromAddress(id),
      );
      _live = false;
      return (ciphertext: ciphertext, hash: hash);
    } finally {
      if (digest != nullptr) calloc.free(digest);
      close();
    }
  }

  void close() {
    if (!_live) return;
    _live = false;
    _bindings.abandoned.detach(this);
    _bindings.free(Pointer<Void>.fromAddress(id));
  }
}

extension NativeSealedOutputSupport on NativeAttachmentCrypto {
  bool get supportsOwnedOutput =>
      supportsPrivateSources && _bindings.outputs != null;

  NativeSealedOutput? reserveSealedOutput(int length) {
    if (length < 1 || length > NativeAttachmentCrypto._maximumBlockLength) {
      throw const FormatException('Invalid native attachment output length.');
    }
    if (!supportsOwnedOutput) return null;
    return NativeSealedOutput._reserve(_bindings.outputs!, length);
  }

  /// Worker-only. Preserve the deployed UTF-8 JSON bytes and the original
  /// nonce. The registry admits only an exact range of a private spool.
  void sealIntoOutput({
    required int id,
    required int sourceId,
    required int index,
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List aad,
  }) {
    NativeAttachmentCrypto._validateCommon(key: key, nonce: nonce, aad: aad);
    if (!supportsOwnedOutput ||
        id <= 0 ||
        sourceId <= 0 ||
        index < 0 ||
        index > 0xffffffff ||
        aad.length > 4096) {
      throw const FormatException('Invalid native attachment source.');
    }
    final size = key.length + nonce.length + aad.length;
    final pointer = calloc<Uint8>(size);
    final header = pointer.asTypedList(size);
    try {
      header
        ..setAll(0, key)
        ..setAll(key.length, nonce)
        ..setAll(key.length + nonce.length, aad);
      if (!_bindings.outputs!.seal(id, sourceId, index, pointer, size)) {
        throw StateError('Attachment block read or encryption failed.');
      }
    } finally {
      header.fillRange(0, size, 0);
      calloc.free(pointer);
    }
  }
}
