import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';

import 'native_attachment_crypto.dart';

/// Routing metadata is untrusted until [decryptGroupFileBinary] succeeds.
/// Membership/admission must additionally authorize the group/event identity.
class GroupFileBinaryHeader {
  const GroupFileBinaryHeader({
    required this.groupId,
    required this.eventId,
    required this.requestId,
    required this.sender,
    required this.recipient,
    this.epoch,
  });
  final String groupId;
  final String eventId;
  final String requestId;
  final String sender;
  final String recipient;

  /// Version 2 frames name the sender's bulk epoch key (delivered over a
  /// forward-secret session) instead of using the static pairwise key.
  final String? epoch;

  Map<String, Object?> toJson() => {
    'version': epoch == null ? 1 : 2,
    'groupId': groupId,
    'eventId': eventId,
    'requestId': requestId,
    'sender': sender,
    'recipient': recipient,
    if (epoch != null) 'epoch': epoch,
  };

  static GroupFileBinaryHeader decode(Map<String, dynamic> json) {
    final epoch = json['epoch'];
    final versioned =
        (json.length == 6 && json['version'] == 1 && epoch == null) ||
        (json.length == 7 &&
            json['version'] == 2 &&
            epoch is String &&
            RegExp(r'^[0-9a-f]{32}$').hasMatch(epoch));
    if (!versioned ||
        !['groupId', 'sender', 'recipient'].every(
          (field) =>
              json[field] is String &&
              (json[field] as String).isNotEmpty &&
              (json[field] as String).length <= 128,
        ) ||
        json['eventId'] is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(json['eventId']) ||
        json['requestId'] is! String ||
        !RegExp(r'^[0-9a-f]{32}$').hasMatch(json['requestId'])) {
      throw const FormatException('Invalid group binary identity.');
    }
    return GroupFileBinaryHeader(
      groupId: json['groupId'],
      eventId: json['eventId'],
      requestId: json['requestId'],
      sender: json['sender'],
      recipient: json['recipient'],
      epoch: epoch as String?,
    );
  }
}

const _maxClearBytes = 4 * 1024 * 1024 + 8196;
const _maxHeaderBytes = 1024;
const _magic = [0x43, 0x47, 0x46, 0x01];

bool isGroupFileBinary(Uint8List bytes) =>
    bytes.length >= 4 &&
    List.generate(4, (i) => i).every((i) => bytes[i] == _magic[i]);

int _headerEnd(Uint8List bytes) {
  if (!isGroupFileBinary(bytes) ||
      bytes.length < 8 + 28 ||
      bytes.length > 8 + _maxHeaderBytes + 28 + _maxClearBytes) {
    throw const FormatException('Invalid group binary frame length.');
  }
  final length = ByteData.sublistView(bytes).getUint32(4);
  if (length == 0 ||
      length > _maxHeaderBytes ||
      length + 8 + 28 > bytes.length) {
    throw const FormatException('Invalid group binary header length.');
  }
  return 8 + length;
}

GroupFileBinaryHeader peekGroupFileBinary(Uint8List bytes) {
  final end = _headerEnd(bytes);
  final decoded = jsonDecode(utf8.decode(bytes.sublist(8, end)));
  if (decoded is! Map<String, dynamic>) {
    throw const FormatException('Invalid group binary header.');
  }
  return GroupFileBinaryHeader.decode(decoded);
}

/// Check the transport digest before looking up a sender or a file. Only
/// return the snapshot actually checked. The frame still needs membership
/// authorization and authenticated decryption.
Future<Uint8List?> verifyGroupFileTransportDigest(
  Uint8List frame,
  String expectedBase64,
) {
  if (expectedBase64.length != 44) return Future.value();
  try {
    _headerEnd(frame);
  } on FormatException {
    return Future.value();
  }
  if (frame.length <= 64 * 1024) {
    return Future.value(
      _checkedFrame(Uint8List.fromList(frame), expectedBase64),
    );
  }
  // Snapshot just the frame slice. The LAN block and its buffer may be
  // reused as soon as the handler yields.
  return _checkLargeFrame(
    TransferableTypedData.fromList([frame]),
    expectedBase64,
  );
}

Future<Uint8List?> _checkLargeFrame(
  TransferableTypedData data,
  String digest,
) => Isolate.run(() => _checkedFrame(data.materialize().asUint8List(), digest));

// Large frames always run on a worker isolate, including the digest.
final _nativeFrameCrypto = NativeAttachmentCrypto.tryCreate();

List<int> _frameDigest(Uint8List bytes) =>
    (bytes.length > 64 * 1024 ? _nativeFrameCrypto?.hashPiece(bytes) : null) ??
    crypto.sha256.convert(bytes).bytes;

Uint8List? _checkedFrame(Uint8List bytes, String digest) =>
    base64Encode(_frameDigest(bytes)) == digest
    ? bytes.asUnmodifiableView()
    : null;

/// One encryption operation owns both values. Route retries can share
/// these immutable bytes without recomputing the transport digest.
final class SealedGroupFileFrame {
  SealedGroupFileFrame._(Uint8List frame)
    : bytes = frame.asUnmodifiableView(),
      hash = Uint8List.fromList(_frameDigest(frame)).asUnmodifiableView();

  final Uint8List bytes;
  final Uint8List hash;
}

/// Domain-separated key and authenticated routing header prevent substituting
/// another file/group/recipient or reinterpreting a direct-message ciphertext.
Future<Uint8List> encryptGroupFileBinary({
  required List<int> pairwiseKey,
  required GroupFileBinaryHeader header,
  required Uint8List cleartext,
}) => sealGroupFileBinary(
  pairwiseKey: pairwiseKey,
  header: header,
  cleartext: cleartext,
).then((frame) => frame.bytes);

Future<SealedGroupFileFrame> sealGroupFileBinary({
  required List<int> pairwiseKey,
  required GroupFileBinaryHeader header,
  required Uint8List cleartext,
}) {
  GroupFileBinaryHeader.decode(header.toJson());
  if (cleartext.isEmpty || cleartext.length > _maxClearBytes) {
    throw const FormatException('Invalid group file payload length.');
  }
  return _encrypt(
    pairwiseKey,
    header,
    TransferableTypedData.fromList([cleartext]),
  );
}

Future<SecretKey> _key(List<int> pairwiseKey, {required bool epoch}) =>
    Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: SecretKey(pairwiseKey),
      nonce: const [],
      info: utf8.encode(
        epoch ? 'conest.group-file.binary.v2' : 'conest.group-file.binary.v1',
      ),
    );

Future<SealedGroupFileFrame> _encrypt(
  List<int> pairwiseKey,
  GroupFileBinaryHeader header,
  TransferableTypedData data,
) => Isolate.run(() async {
  final cleartext = data.materialize().asUint8List();
  final metadata = utf8.encode(jsonEncode(header.toJson()));
  final aad = Uint8List(8 + metadata.length)..setRange(0, 4, _magic);
  ByteData.sublistView(aad).setUint32(4, metadata.length);
  aad.setRange(8, aad.length, metadata);
  final key = await _key(pairwiseKey, epoch: header.epoch != null);
  final cipher = Chacha20.poly1305Aead();
  final native = cleartext.length > 64 * 1024 ? _nativeFrameCrypto : null;
  if (native != null && native.supportsChaChaFrames) {
    final frame = Uint8List(aad.length + 12 + cleartext.length + 16)
      ..setAll(0, aad)
      ..setAll(aad.length, cipher.newNonce())
      ..setAll(aad.length + 12, cleartext);
    return SealedGroupFileFrame._(
      native.applyChaChaFrame(
        key: await key.extractBytes(),
        frame: frame,
        aadLength: aad.length,
        seal: true,
      ),
    );
  }
  final box = await cipher.encrypt(cleartext, secretKey: key, aad: aad);
  final result = Uint8List(aad.length + 12 + box.cipherText.length + 16);
  result.setRange(0, aad.length, aad);
  result.setRange(aad.length, aad.length + 12, box.nonce);
  result.setRange(aad.length + 12, result.length - 16, box.cipherText);
  result.setRange(result.length - 16, result.length, box.mac.bytes);
  return SealedGroupFileFrame._(result);
});

Future<Uint8List> decryptGroupFileBinary({
  required List<int> pairwiseKey,
  required GroupFileBinaryHeader expected,
  required Uint8List frame,
}) {
  final header = peekGroupFileBinary(frame);
  if (jsonEncode(header.toJson()) != jsonEncode(expected.toJson())) {
    throw const FormatException('Group binary identity mismatch.');
  }
  return _decrypt(
    pairwiseKey,
    TransferableTypedData.fromList([frame]),
    epoch: header.epoch != null,
  );
}

Future<Uint8List> _decrypt(
  List<int> pairwiseKey,
  TransferableTypedData data, {
  required bool epoch,
}) => Isolate.run(() async {
  final frame = data.materialize().asUint8List();
  final end = _headerEnd(frame);
  final length = frame.length - end - 28;
  if (length <= 0 || length > _maxClearBytes) {
    throw const FormatException('Invalid decrypted group file length.');
  }
  final key = await _key(pairwiseKey, epoch: epoch);
  final native = length > 64 * 1024 ? _nativeFrameCrypto : null;
  if (native != null && native.supportsChaChaFrames) {
    return native.applyChaChaFrame(
      key: await key.extractBytes(),
      frame: frame,
      aadLength: end,
      seal: false,
    );
  }
  final clear = await Chacha20.poly1305Aead().decrypt(
    SecretBox(
      Uint8List.sublistView(frame, end + 12, frame.length - 16),
      nonce: Uint8List.sublistView(frame, end, end + 12),
      mac: Mac(Uint8List.sublistView(frame, frame.length - 16)),
    ),
    secretKey: key,
    aad: Uint8List.sublistView(frame, 0, end),
  );
  return Uint8List.fromList(clear);
});
