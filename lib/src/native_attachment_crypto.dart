import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart'
    show SecretBoxAuthenticationError;
import 'package:ffi/ffi.dart';

part 'native_attachment_output.dart';
part 'native_attachment_verified.dart';

typedef _EncryptNative =
    Bool Function(
      Pointer<Uint8>,
      Pointer<Uint8>,
      Pointer<Uint8>,
      UintPtr,
      Pointer<Uint8>,
      UintPtr,
      Pointer<Uint8>,
      UintPtr,
      Pointer<Uint8>,
    );
typedef _EncryptDart =
    bool Function(
      Pointer<Uint8>,
      Pointer<Uint8>,
      Pointer<Uint8>,
      int,
      Pointer<Uint8>,
      int,
      Pointer<Uint8>,
      int,
      Pointer<Uint8>,
    );
typedef _DecryptNative =
    Bool Function(
      Pointer<Uint8>,
      Pointer<Uint8>,
      Pointer<Uint8>,
      UintPtr,
      Pointer<Uint8>,
      UintPtr,
      Pointer<Uint8>,
      Pointer<Uint8>,
      UintPtr,
    );
typedef _DecryptDart =
    bool Function(
      Pointer<Uint8>,
      Pointer<Uint8>,
      Pointer<Uint8>,
      int,
      Pointer<Uint8>,
      int,
      Pointer<Uint8>,
      Pointer<Uint8>,
      int,
    );
typedef _ErrorNative = Pointer<Utf8> Function();
typedef _ErrorDart = Pointer<Utf8> Function();
typedef _FreeNative = Void Function(Pointer<Utf8>);
typedef _FreeDart = void Function(Pointer<Utf8>);
typedef _HashFileNative = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _HashFileDart = Pointer<Utf8> Function(Pointer<Utf8>);

typedef _FrameNative =
    Bool Function(Pointer<Uint8>, Pointer<Uint8>, UintPtr, UintPtr, Bool);
typedef _FrameDart =
    bool Function(Pointer<Uint8>, Pointer<Uint8>, int, int, bool);
typedef _HashPieceNative =
    Bool Function(Pointer<Uint8>, UintPtr, Pointer<Uint8>);
typedef _HashPieceDart = bool Function(Pointer<Uint8>, int, Pointer<Uint8>);
typedef _BlockNative =
    Bool Function(Pointer<Uint8>, UintPtr, UintPtr, Uint32, UintPtr, Uint32);
typedef _BlockDart = bool Function(Pointer<Uint8>, int, int, int, int, int);
typedef _ReserveNative =
    UintPtr Function(Pointer<Uint8>, UintPtr, Uint64, Uint32);
typedef _ReserveDart = int Function(Pointer<Uint8>, int, int, int);

final class _SourceBindings {
  _SourceBindings(DynamicLibrary library)
    : reserve = library.lookupFunction<_ReserveNative, _ReserveDart>(
        'conest_attachment_source_reserve_v2',
      ),
      release = library.lookup<NativeFinalizerFunction>(
        'conest_attachment_source_release_v2',
      );

  final _ReserveDart reserve;
  final Pointer<NativeFinalizerFunction> release;

  static _SourceBindings? lookup(DynamicLibrary library) {
    try {
      return _SourceBindings(library);
    } on ArgumentError {
      return null;
    }
  }
}

class _NativeAttachmentCryptoBindings {
  _NativeAttachmentCryptoBindings(DynamicLibrary library)
    : _library = library,
      hashFile = _lookupHashFile(library, 'conest_attachment_hash_file'),
      hashGroupFile = _lookupHashFile(
        library,
        'conest_attachment_hash_group_file',
      ),
      groupFrame = _lookupFrame(library),
      hashPiece = _lookupHashPiece(library),
      applyBlock = _lookupBlock(library),
      source = _SourceBindings.lookup(library),
      encrypt = library.lookupFunction<_EncryptNative, _EncryptDart>(
        'conest_attachment_encrypt_block',
      ),
      decrypt = library.lookupFunction<_DecryptNative, _DecryptDart>(
        'conest_attachment_decrypt_block',
      ),
      lastError = library.lookupFunction<_ErrorNative, _ErrorDart>(
        'conest_last_error',
      ),
      freeString = library.lookupFunction<_FreeNative, _FreeDart>(
        'conest_string_free',
      );

  final _EncryptDart encrypt;
  final _HashFileDart? hashFile;
  final _HashFileDart? hashGroupFile;
  final _HashPieceDart? hashPiece;
  final _FrameDart? groupFrame;
  final _BlockDart? applyBlock;
  final _SourceBindings? source;
  final DynamicLibrary _library;
  late final _OutputBindings? outputs = _OutputBindings.lookup(_library);
  late final _VerifiedSourceBindings? verified = _VerifiedSourceBindings.lookup(_library);

  static _BlockDart? _lookupBlock(DynamicLibrary library) {
    try {
      return library.lookupFunction<_BlockNative, _BlockDart>(
        'conest_attachment_block_apply_v2',
      );
    } on ArgumentError {
      return null;
    }
  }

  static _FrameDart? _lookupFrame(DynamicLibrary library) {
    try {
      return library.lookupFunction<_FrameNative, _FrameDart>(
        'conest_group_frame_apply',
      );
    } on ArgumentError {
      return null;
    }
  }

  static _HashPieceDart? _lookupHashPiece(DynamicLibrary library) {
    try {
      return library.lookupFunction<_HashPieceNative, _HashPieceDart>(
        'conest_attachment_hash_piece',
      );
    } on ArgumentError {
      return null;
    }
  }

  static _HashFileDart? _lookupHashFile(DynamicLibrary library, String symbol) {
    try {
      return library.lookupFunction<_HashFileNative, _HashFileDart>(symbol);
    } catch (_) {
      return null;
    }
  }

  final _DecryptDart decrypt;
  final _ErrorDart lastError;
  final _FreeDart freeString;

  String takeLastError() {
    final pointer = lastError();
    if (pointer == nullptr) return 'Unknown native attachment error.';
    try {
      final value = pointer.toDartString();
      return value.isEmpty ? 'Unknown native attachment error.' : value;
    } finally {
      freeString(pointer);
    }
  }
}

class NativeEncryptedAttachmentBlock {
  const NativeEncryptedAttachmentBlock({
    required this.ciphertext,
    required this.plaintextSha256,
  });

  final Uint8List ciphertext;
  final Uint8List plaintextSha256;
}

/// One registered private spool. Only its opaque ID crosses isolates.
/// Closing waits for already admitted reads. A later reopen gets a new ID.
final class NativeAttachmentSource implements Finalizable {
  NativeAttachmentSource._(this._id, this._release) {
    _finalizer.attach(this, Pointer<Void>.fromAddress(_id), detach: this);
  }

  final int _id;
  final Pointer<NativeFinalizerFunction> _release;
  static final _finalizers = <int, NativeFinalizer>{};
  NativeFinalizer get _finalizer =>
      _finalizers[_release.address] ??= NativeFinalizer(_release);
  int _active = 0;
  Completer<void>? _drained;
  Future<void>? _closing;

  Future<T> withHandle<T>(Future<T> Function(int id) operation) async {
    if (_closing != null) {
      throw StateError('Attachment source closed.');
    }
    _active++;
    try {
      return await operation(_id);
    } finally {
      if (--_active == 0) _drained?.complete();
    }
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    if (_active != 0) await (_drained = Completer<void>()).future;
    _finalizer.detach(this);
    _release.asFunction<void Function(Pointer<Void>)>()(
      Pointer<Void>.fromAddress(_id),
    );
  }
}

/// Zero-JSON binary bridge to the Rust XChaCha20-Poly1305/SHA-256 block
/// implementation. A missing native library is normal in pure-Dart tests;
/// production builds bundle it for Android, Linux, and Windows and the
/// controller retains a protocol-compatible Dart fallback.
class NativeAttachmentCrypto {
  NativeAttachmentCrypto._(this._bindings);

  static const int _keyLength = 32;
  static const int _nonceLength = 24;
  static const int _hashLength = 32;
  static const int _tagLength = 16;
  static const int _maximumBlockLength = 4 * 1024 * 1024;

  final _NativeAttachmentCryptoBindings _bindings;

  bool get supportsInPlaceBlocks => _bindings.applyBlock != null;
  bool get supportsPrivateSources =>
      supportsInPlaceBlocks && _bindings.source != null;

  /// Registers a locally selected path. Filesystem access starts on the
  /// worker when the first block arrives. Older libraries retain Dart I/O.
  NativeAttachmentSource? reservePrivateSource({
    required String path,
    required int sizeBytes,
    required int blockSize,
  }) {
    final source = _bindings.source;
    if (source == null || !supportsInPlaceBlocks) return null;
    if (path.isEmpty ||
        path.contains('\x00') ||
        path.length > 32 * 1024 ||
        sizeBytes <= 0 ||
        sizeBytes > 2 * 1024 * 1024 * 1024 ||
        blockSize <= 0 ||
        blockSize > _maximumBlockLength) {
      throw const FormatException('Invalid private attachment source.');
    }
    final bytes = utf8.encode(path);
    final pointer = malloc<Uint8>(bytes.length);
    try {
      pointer.asTypedList(bytes.length).setAll(0, bytes);
      final id = source.reserve(pointer, bytes.length, sizeBytes, blockSize);
      if (id == 0) throw StateError('Cannot register attachment source.');
      return NativeAttachmentSource._(id, source.release);
    } finally {
      malloc.free(pointer);
    }
  }

  /// Worker-only. Pack the owned native view straight into the isolate
  /// response, avoiding a second output buffer and an intermediate Dart copy.
  ({TransferableTypedData output, Uint8List? hash, String? sealedHash})
  applyWorkerBlock({
    required bool seal,
    bool nameSealed = false,
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List aad,
    required int plaintextLength,
    Uint8List? input,
    Uint8List? expectedHash,
    Uint8List? expectedBlobHash,
    int sourceId = 0,
    int index = 0,
  }) {
    final apply = _bindings.applyBlock;
    if (apply == null) throw StateError('Missing native attachment support.');
    _validateCommon(key: key, nonce: nonce, aad: aad);
    if (aad.length > 4096 ||
        (nameSealed && !seal) ||
        plaintextLength <= 0 ||
        plaintextLength > _maximumBlockLength ||
        index < 0 ||
        index > 0xffffffff ||
        (sourceId == 0
            ? input?.length != plaintextLength + (seal ? 0 : _tagLength)
            : !seal || input != null) ||
        (!seal && expectedHash?.length != _hashLength) ||
        (seal && expectedHash != null) ||
        (expectedBlobHash != null &&
            (seal || expectedBlobHash.length != _hashLength))) {
      throw const FormatException('Invalid native attachment block.');
    }
    // Must match transfer/deployed.rs. calloc also initializes the source
    // read area and the output-only hash and tag before Rust borrows them.
    const hashStart = _keyLength + _nonceLength;
    const blobStart = hashStart + _hashLength;
    const aadStart = blobStart + _hashLength;
    final dataStart = aadStart + aad.length;
    final size = dataStart + plaintextLength + _tagLength;
    final pointer = calloc<Uint8>(size);
    final frame = pointer.asTypedList(size);
    try {
      frame.setAll(0, key);
      frame.setAll(_keyLength, nonce);
      if (expectedHash != null) frame.setAll(hashStart, expectedHash);
      if (expectedBlobHash != null) frame.setAll(blobStart, expectedBlobHash);
      frame.setAll(aadStart, aad);
      if (input != null) frame.setAll(dataStart, input);
      final mode = seal
          ? 1
          : expectedBlobHash == null
          ? 0
          : 2;
      if (!apply(pointer, size, aad.length, mode, sourceId, index)) {
        throw StateError(
          seal
              ? 'Attachment block read or encryption failed.'
              : 'Attachment block authentication failed.',
        );
      }
      String? sealedHash;
      if (nameSealed) {
        // The sealed frame already includes its tag. Hash it directly,
        // writing the 32-byte result into its disjoint relay hash slot.
        final hash = _bindings.hashPiece;
        if (hash == null) {
          sealedHash = crypto.sha256
              .convert(Uint8List.sublistView(frame, dataStart, size))
              .toString();
        } else {
          if (!hash(
            pointer + dataStart,
            size - dataStart,
            pointer + blobStart,
          )) {
            throw StateError('Native relay block hashing failed.');
          }
          sealedHash = crypto.Digest(
            frame.sublist(blobStart, aadStart),
          ).toString();
        }
      }
      return (
        sealedHash: sealedHash,
        output: TransferableTypedData.fromList([
          Uint8List.sublistView(
            frame,
            dataStart,
            seal ? size : size - _tagLength,
          ),
        ]),
        hash: seal ? frame.sublist(hashStart, blobStart) : null,
      );
    } finally {
      frame.fillRange(0, size, 0);
      calloc.free(pointer);
    }
  }

  ({int sizeBytes, String sha256Base64})? hashFile(String path) {
    final value = _hashPath(path, _bindings.hashFile);
    return value == null
        ? null
        : (
            sizeBytes: value['sizeBytes'] as int,
            sha256Base64: value['sha256Base64'] as String,
          );
  }

  /// Optional on earlier native libraries. Only call from a worker isolate.
  ({int sizeBytes, String fileHash, List<String> pieceHashes})? hashGroupFile(
    String path,
  ) {
    final value = _hashPath(path, _bindings.hashGroupFile);
    return value == null
        ? null
        : (
            sizeBytes: value['sizeBytes'] as int,
            fileHash: value['fileHash'] as String,
            pieceHashes: (value['pieceHashes'] as List).cast<String>(),
          );
  }

  // Group frames include the inner piece header, AAD, nonce and tag.
  static const _maxGroupFrame = _maximumBlockLength + 8196 + 1032 + 28;
  static const maxFramePayload = _maximumBlockLength + 8196;
  bool get supportsChaChaFrames => _bindings.groupFrame != null;

  /// Runs on an isolate. The existing protocol supplies the derived key,
  /// AAD and random nonce. A failed authentication never falls back to Dart.
  Uint8List applyChaChaFrame({
    required List<int> key,
    required Uint8List frame,
    required int aadLength,
    required bool seal,
  }) {
    final apply = _bindings.groupFrame;
    if (apply == null) {
      throw StateError('Missing native ChaCha20-Poly1305 support.');
    }
    if (key.length != _keyLength ||
        aadLength < 9 ||
        aadLength > 1032 ||
        frame.length <= aadLength + 28 ||
        frame.length > aadLength + 28 + maxFramePayload) {
      throw const FormatException('Invalid ChaCha20-Poly1305 buffers.');
    }
    final k = malloc<Uint8>(_keyLength);
    final data = malloc<Uint8>(frame.length);
    final view = data.asTypedList(frame.length);
    try {
      k.asTypedList(_keyLength).setAll(0, key);
      view.setAll(0, frame);
      if (!apply(k, data, frame.length, aadLength, seal)) {
        if (!seal) throw SecretBoxAuthenticationError();
        throw StateError('Native ChaCha20-Poly1305 encryption failed.');
      }
      return Uint8List.fromList(
        seal
            ? view
            : Uint8List.sublistView(view, aadLength + 12, frame.length - 16),
      );
    } finally {
      k.asTypedList(_keyLength).fillRange(0, _keyLength, 0);
      view.fillRange(0, view.length, 0);
      malloc.free(k);
      malloc.free(data);
    }
  }

  Uint8List? hashPiece(Uint8List bytes) {
    final hash = _bindings.hashPiece;
    if (hash == null) return null;
    if (bytes.isEmpty || bytes.length > _maxGroupFrame) {
      throw const FormatException('Invalid native group piece length.');
    }
    final input = malloc<Uint8>(bytes.length);
    final output = malloc<Uint8>(_hashLength);
    try {
      input.asTypedList(bytes.length).setAll(0, bytes);
      if (!hash(input, bytes.length, output)) {
        throw StateError('Native group piece hashing failed.');
      }
      return Uint8List.fromList(output.asTypedList(_hashLength));
    } finally {
      input.asTypedList(bytes.length).fillRange(0, bytes.length, 0);
      malloc.free(output);
      malloc.free(input);
    }
  }

  Map<String, dynamic>? _hashPath(String path, _HashFileDart? hash) {
    if (hash == null) return null;
    if (path.contains('\x00')) {
      throw const FormatException('Invalid file path.');
    }
    final input = path.toNativeUtf8();
    try {
      final output = hash(input);
      if (output == nullptr) throw StateError(_bindings.takeLastError());
      try {
        return jsonDecode(output.toDartString()) as Map<String, dynamic>;
      } finally {
        _bindings.freeString(output);
      }
    } finally {
      malloc.free(input);
    }
  }

  static NativeAttachmentCrypto? tryCreate() {
    for (final candidate in _candidateLibraryPaths()) {
      try {
        return NativeAttachmentCrypto._(
          _NativeAttachmentCryptoBindings(DynamicLibrary.open(candidate)),
        );
      } catch (_) {
        // Native acceleration is optional for source/tests and mandatory only
        // in packaged builds, where the same library also provides Iroh.
      }
    }
    return null;
  }

  NativeEncryptedAttachmentBlock encrypt({
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List aad,
    required Uint8List plaintext,
  }) {
    _validateCommon(key: key, nonce: nonce, aad: aad);
    if (plaintext.isEmpty || plaintext.length > _maximumBlockLength) {
      throw const FormatException('Native attachment block size is invalid.');
    }
    final keyPointer = calloc<Uint8>(_keyLength);
    final noncePointer = calloc<Uint8>(_nonceLength);
    final aadPointer = calloc<Uint8>(aad.length);
    final plaintextPointer = calloc<Uint8>(plaintext.length);
    final ciphertextPointer = calloc<Uint8>(plaintext.length + _tagLength);
    final hashPointer = calloc<Uint8>(_hashLength);
    try {
      keyPointer.asTypedList(_keyLength).setAll(0, key);
      noncePointer.asTypedList(_nonceLength).setAll(0, nonce);
      aadPointer.asTypedList(aad.length).setAll(0, aad);
      plaintextPointer.asTypedList(plaintext.length).setAll(0, plaintext);
      final succeeded = _bindings.encrypt(
        keyPointer,
        noncePointer,
        aadPointer,
        aad.length,
        plaintextPointer,
        plaintext.length,
        ciphertextPointer,
        plaintext.length + _tagLength,
        hashPointer,
      );
      if (!succeeded) throw StateError(_bindings.takeLastError());
      return NativeEncryptedAttachmentBlock(
        ciphertext: Uint8List.fromList(
          ciphertextPointer.asTypedList(plaintext.length + _tagLength),
        ),
        plaintextSha256: Uint8List.fromList(
          hashPointer.asTypedList(_hashLength),
        ),
      );
    } finally {
      keyPointer.asTypedList(_keyLength).fillRange(0, _keyLength, 0);
      plaintextPointer
          .asTypedList(plaintext.length)
          .fillRange(0, plaintext.length, 0);
      calloc.free(keyPointer);
      calloc.free(noncePointer);
      calloc.free(aadPointer);
      calloc.free(plaintextPointer);
      calloc.free(ciphertextPointer);
      calloc.free(hashPointer);
    }
  }

  Uint8List decrypt({
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List aad,
    required Uint8List ciphertext,
    required Uint8List expectedPlaintextSha256,
  }) {
    _validateCommon(key: key, nonce: nonce, aad: aad);
    if (expectedPlaintextSha256.length != _hashLength ||
        ciphertext.length <= _tagLength ||
        ciphertext.length > _maximumBlockLength + _tagLength) {
      throw const FormatException('Native attachment ciphertext is invalid.');
    }
    final plaintextLength = ciphertext.length - _tagLength;
    final keyPointer = calloc<Uint8>(_keyLength);
    final noncePointer = calloc<Uint8>(_nonceLength);
    final aadPointer = calloc<Uint8>(aad.length);
    final ciphertextPointer = calloc<Uint8>(ciphertext.length);
    final hashPointer = calloc<Uint8>(_hashLength);
    final plaintextPointer = calloc<Uint8>(plaintextLength);
    try {
      keyPointer.asTypedList(_keyLength).setAll(0, key);
      noncePointer.asTypedList(_nonceLength).setAll(0, nonce);
      aadPointer.asTypedList(aad.length).setAll(0, aad);
      ciphertextPointer.asTypedList(ciphertext.length).setAll(0, ciphertext);
      hashPointer.asTypedList(_hashLength).setAll(0, expectedPlaintextSha256);
      final succeeded = _bindings.decrypt(
        keyPointer,
        noncePointer,
        aadPointer,
        aad.length,
        ciphertextPointer,
        ciphertext.length,
        hashPointer,
        plaintextPointer,
        plaintextLength,
      );
      if (!succeeded) throw StateError(_bindings.takeLastError());
      return Uint8List.fromList(plaintextPointer.asTypedList(plaintextLength));
    } finally {
      keyPointer.asTypedList(_keyLength).fillRange(0, _keyLength, 0);
      plaintextPointer
          .asTypedList(plaintextLength)
          .fillRange(0, plaintextLength, 0);
      calloc.free(keyPointer);
      calloc.free(noncePointer);
      calloc.free(aadPointer);
      calloc.free(ciphertextPointer);
      calloc.free(hashPointer);
      calloc.free(plaintextPointer);
    }
  }

  static void _validateCommon({
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List aad,
  }) {
    if (key.length != _keyLength ||
        nonce.length != _nonceLength ||
        aad.isEmpty) {
      throw const FormatException('Native attachment crypto input is invalid.');
    }
  }

  static Iterable<String> _candidateLibraryPaths() sync* {
    final override = Platform.environment['CONEST_NATIVE_LIBRARY'];
    if (override != null && override.trim().isNotEmpty) {
      yield override.trim();
    }
    final name = Platform.isWindows
        ? 'conest_native.dll'
        : Platform.isMacOS
        ? 'libconest_native.dylib'
        : 'libconest_native.so';
    if (Platform.isLinux || Platform.isWindows || Platform.isMacOS) {
      final executableDirectory = File(Platform.resolvedExecutable).parent.path;
      yield '$executableDirectory${Platform.pathSeparator}$name';
      yield '$executableDirectory${Platform.pathSeparator}lib${Platform.pathSeparator}$name';
    }
    yield name;
  }
}
