import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'native_attachment_crypto.dart';

/// The vault V1 wire format is independent of the selected implementation.
/// Run on a worker isolate. No key, nonce or payload is retained by the adapter.
class VaultCipher {
  VaultCipher._(this._native, [Uint8List? aad]) : _aad = aad ?? _vault;

  static final platform = VaultCipher._(NativeAttachmentCrypto.tryCreate());
  static final portable = VaultCipher._(null);
  static final _vault = utf8.encode('conest.vault.v1');
  static const _nonceBytes = 12;
  static const _tagBytes = 16;
  final Uint8List _aad;
  int get _offset => _aad.length + _nonceBytes;

  final NativeAttachmentCrypto? _native;

  /// Same frame implementation, with the V2 set's original role binding.
  /// Floors, receipts and the vault use independent authenticated domains.
  VaultCipher forSavedSet({required String owner, required int profile}) =>
      VaultCipher._(
        _native,
        utf8.encode('conest.saved.local.v2/$owner/$profile/set'),
      );

  /// Accounting checkpoints cannot be substituted for vaults or Saved sets.
  VaultCipher forSyncAccounting(String owner) =>
      VaultCipher._(_native, utf8.encode('conest.sync.accounting.v1/$owner'));

  // Reuse the bounded ChaCha20-Poly1305 primitive with this vault's AAD.
  // Larger snapshots use the original unchunked algorithm. A native error
  // is final: never retry a failed authentication with another backend.
  bool accelerates(int bytes) =>
      bytes > 0 &&
      bytes <= NativeAttachmentCrypto.maxFramePayload &&
      _native?.supportsChaChaFrames == true;

  Uint8List _frame(
    List<int> key,
    List<int> nonce,
    List<int> data,
    List<int>? tag,
  ) {
    if (key.length != 32 ||
        nonce.length != _nonceBytes ||
        (tag != null && tag.length != _tagBytes)) {
      throw const FormatException('Invalid vault key, nonce or tag length.');
    }
    final end = _offset + data.length;
    final frame = Uint8List(end + _tagBytes)
      ..setAll(0, _aad)
      ..setAll(_aad.length, nonce)
      ..setAll(_offset, data);
    if (tag != null) frame.setAll(end, tag);
    try {
      return _native!.applyChaChaFrame(
        key: key,
        frame: frame,
        aadLength: _aad.length,
        seal: tag == null,
      );
    } finally {
      if (tag == null) frame.fillRange(_offset, end, 0);
    }
  }

  Future<SecretBox> encrypt(
    List<int> data, {
    required List<int> key,
    required List<int> nonce,
  }) async {
    if (!accelerates(data.length)) {
      return Chacha20.poly1305Aead().encrypt(
        data,
        secretKey: SecretKey(key),
        nonce: nonce,
        aad: _aad,
      );
    }
    final bytes = _frame(key, nonce, data, null);
    final end = bytes.length - _tagBytes;
    return SecretBox(
      Uint8List.sublistView(bytes, _offset, end),
      nonce: nonce,
      mac: Mac(Uint8List.sublistView(bytes, end)),
    );
  }

  Future<List<int>> decrypt(SecretBox box, {required List<int> key}) async {
    if (!accelerates(box.cipherText.length)) {
      return Chacha20.poly1305Aead().decrypt(
        box,
        secretKey: SecretKey(key),
        aad: _aad,
      );
    }
    return _frame(key, box.nonce, box.cipherText, box.mac.bytes);
  }
}
