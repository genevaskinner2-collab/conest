import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:ffi/ffi.dart';

import 'native_library.dart';
import 'vault_cipher.dart';

typedef _Native =
    Int64 Function(Uint32, Pointer<Uint8>, UintPtr, Pointer<Uint8>, UintPtr);
typedef _Transform =
    int Function(int, Pointer<Uint8>, int, Pointer<Uint8>, int);

/// V1 envelope codec for the vault worker. Unrecognized JSON representations
/// use the existing reader. Authentication errors never select a second path.
abstract final class VaultEnvelope {
  static const _header = 32 + 12;
  static const maxClear = 64 * 1024 * 1024;
  static const _maxFile = ((maxClear + 2) ~/ 3) * 4 + 128;
  static final _native = _load();

  static bool get isNative => _native != null;

  static _Transform? _load() {
    if (!const bool.fromEnvironment(
      'CONEST_VAULT_ENVELOPE',
      defaultValue: true,
    )) {
      return null;
    }
    const name = 'conest_vault_envelope_v1';
    for (final candidate in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(candidate);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(name)) return null;
      final call = library.lookupFunction<_Native, _Transform>(name);
      if (call(0, nullptr, 0, nullptr, 0) != 1) {
        throw StateError('Vault envelope ABI mismatch.');
      }
      return call;
    }
    return null;
  }

  static Uint8List? _transform(
    List<int> data,
    List<int> key, {
    List<int>? nonce,
  }) {
    final seal = nonce != null;
    if (key.length != 32 || (seal && nonce.length != 12)) {
      throw const FormatException('Invalid vault key or nonce length.');
    }
    if (data.length > (seal ? maxClear : _maxFile)) return null;
    final transform = _native;
    if (transform == null) return null;
    final length = _header + data.length;
    final capacity = seal
        ? ((data.length + 2) ~/ 3) * 4 + 128
        : ((data.length ~/ 4) * 3).clamp(1, maxClear);
    final input = calloc<Uint8>(length);
    final source = input.asTypedList(length);
    try {
      source.setAll(0, key);
      if (seal) source.setAll(32, nonce);
      source.setAll(_header, data);
      final output = calloc<Uint8>(capacity);
      try {
        final n = transform(seal ? 1 : 2, input, length, output, capacity);
        if (!seal && n == -2) return null;
        if (!seal && n == -3) throw SecretBoxAuthenticationError();
        if (n < 0 || n > capacity || (seal && n == 0)) {
          throw StateError('Vault envelope operation failed.');
        }
        return Uint8List.fromList(output.asTypedList(n));
      } finally {
        if (!seal) output.asTypedList(capacity).fillRange(0, capacity, 0);
        calloc.free(output);
      }
    } finally {
      source.fillRange(0, seal ? length : _header, 0);
      calloc.free(input);
    }
  }

  static Future<Uint8List> encode(
    Uint8List clear, {
    required List<int> key,
    required List<int> nonce,
  }) async {
    final fast = _transform(clear, key, nonce: nonce);
    if (fast != null) return fast;
    final box = await VaultCipher.platform.encrypt(
      clear,
      key: key,
      nonce: nonce,
    );
    return utf8.encode(
      jsonEncode(<String, dynamic>{
        'version': 1,
        'nonceBase64': base64Encode(box.nonce),
        'ciphertextBase64': base64Encode(box.cipherText),
        'macBase64': base64Encode(box.mac.bytes),
      }),
    );
  }

  static Future<List<int>> decode(
    List<int> file, {
    required List<int> key,
  }) async {
    final fast = _transform(file, key);
    if (fast != null) return fast;
    final fields = jsonDecode(utf8.decode(file));
    if (fields is! Map<String, dynamic>) {
      throw const FormatException('Vault envelope must be a JSON object.');
    }
    final box = SecretBox(
      base64Decode(fields['ciphertextBase64'] as String),
      nonce: base64Decode(fields['nonceBase64'] as String),
      mac: Mac(base64Decode(fields['macBase64'] as String)),
    );
    return VaultCipher.platform.decrypt(box, key: key);
  }
}
