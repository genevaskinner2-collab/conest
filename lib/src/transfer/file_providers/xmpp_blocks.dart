part of 'provider_session.dart';

/// One advertised XMPP object can contain several existing sealed Conest
/// blocks. Only the encrypted attachment notice carries their hash list.
/// The service receives the ciphertext, in file order, without a manifest.
abstract final class XmppBlocks {
  static const object = 'blocks';

  static int wireBytes(int size, int block, int count) {
    if (count < 2 || count > 32) return 0;
    final last = AttachmentPolicy.retainedPieceBytes(
      size,
      block,
      count,
      count - 1,
    );
    if (last <= 0) return 0;
    final total = (count - 1) * (block + 16) + last;
    return total <= ProviderDescriptor.maxBytes ? total : 0;
  }

  /// Never trust a count or offset from the service. Positions and digest
  /// sizes must agree with the locally admitted direct file.
  static List<({String plain, String sealed})>? parse(Object? rows, int count) {
    if (count < 2 || count > 32 || rows is! List || rows.length != count) {
      return null;
    }
    final result = <({String plain, String sealed})>[];
    final names = <String>{};
    final digest = RegExp(r'^[0-9a-f]{64}$');
    for (final row in rows) {
      if (row is! List ||
          row.length != 3 ||
          row[0] is! int ||
          row[0] != result.length ||
          row[1] is! String ||
          row[2] is! String) {
        return null;
      }
      final plain = row[1] as String;
      final sealed = row[2] as String;
      if (plain.length != 44 ||
          sealed.length != 64 ||
          !digest.hasMatch(sealed) ||
          !names.add(sealed)) {
        return null;
      }
      try {
        final hash = base64Decode(plain);
        if (hash.length != 32 || base64Encode(hash) != plain) return null;
      } on FormatException {
        return null;
      }
      result.add((plain: plain, sealed: sealed));
    }
    return List.unmodifiable(result);
  }

  /// The existing verified reader pins the complete source before reading
  /// any position. Read and encrypt at most one plaintext block at a time.
  static Future<({Uint8List bytes, String digest, List<List<Object>> hashes})?>
  prepare({
    required VerifiedCacheFile file,
    required AttachmentBlockWorker worker,
    required Uint8List key,
    required AttachmentBlockHeader header,
  }) async {
    final length = wireBytes(file.size, file.block, file.count);
    if (length == 0 || !file.current) return null;
    final bytes = Uint8List(length);
    final hashes = <List<Object>>[];
    var offset = 0;
    for (var index = 0; index < file.count; index++) {
      final VerifiedCacheChunk? chunk;
      try {
        chunk = await file.read(index);
      } on StateError {
        // The source changed after the initial whole-file check, or the
        // worker was retired. No part of this selection can be submitted.
        return null;
      }
      if (chunk == null || !chunk.current) return null;
      late final String sealed;
      final encrypted = await worker.encrypt(
        key: key,
        nonce: header.nonce(index),
        aad: header.associatedData(index, chunk.bytes.length),
        plaintext: chunk.bytes,
        onBlobHash: (name) => sealed = name,
      );
      final end = offset + encrypted.ciphertext.length;
      final plain = base64Encode(chunk.hash);
      if (!chunk.current ||
          end > length ||
          encrypted.ciphertext.length != chunk.bytes.length + 16 ||
          base64Encode(encrypted.hash) != plain) {
        return null;
      }
      hashes.add([index, plain, sealed]);
      bytes.setRange(offset, end, encrypted.ciphertext);
      offset = end;
    }
    if (offset != length || !file.current) return null;
    final digest = await ProviderDigest.onWorker(bytes);
    if (!file.current) return null;
    return (bytes: bytes.asUnmodifiableView(), digest: digest, hashes: hashes);
  }
}

/// One GET shared by the scheduler's independent position leases. A lease
/// can lose a race to a peer without reopening or cancelling the other
/// positions. Retiring the whole offer closes the actual HTTP request.
final class XmppBlockRead implements ProviderAccess {
  XmppBlockRead._(this._reader, this._source, this._access, this._fileHash);

  final ProviderSession _reader;
  final RetainedProviderSource _source;
  final ProviderAccess _access;
  final String _fileHash;
  final _descriptors = Set<ProviderDescriptor>.identity();
  late final List<RetainedPiece> pieces;
  Future<Uint8List?>? _loading;
  bool _cancelled = false;

  static XmppBlockRead? bind({
    required ProviderDescriptor descriptor,
    required RetainedProviderSource source,
    required ProviderAccess access,
    required String fileHash,
    required int size,
    required int block,
    required int count,
    required Object? hashes,
    required int Function() nowMs,
  }) {
    if (descriptor.providerId != 'xmpp' ||
        descriptor.objectId != XmppBlocks.object ||
        descriptor.groupId != null ||
        source._id != 'xmpp' ||
        XmppBlocks.wireBytes(size, block, count) != descriptor.length) {
      return null;
    }
    final rows = XmppBlocks.parse(hashes, count);
    if (rows == null) return null;
    final read = XmppBlockRead._(
      ProviderSession.retained(
        descriptor: descriptor,
        source: source,
        access: access,
        nowMs: nowMs,
      ),
      source,
      access,
      fileHash,
    );
    final pieces = <RetainedPiece>[];
    var offset = 0;
    for (final row in rows) {
      final index = pieces.length;
      final length = AttachmentPolicy.retainedPieceBytes(
        size,
        block,
        count,
        index,
      );
      if (length <= 0 || offset + length > descriptor.length) return null;
      final part = ProviderDescriptor(
        providerId: descriptor.providerId,
        transferId: descriptor.transferId,
        recipientId: descriptor.recipientId,
        objectId: 'block$index',
        length: length,
        digest: row.sealed,
        expiresAtMs: descriptor.expiresAtMs,
      );
      read._descriptors.add(part);
      pieces.add(
        RetainedPiece(
          index: index,
          plainHashBase64: row.plain,
          descriptor: part,
          source: read._slice(part, offset),
        ),
      );
      offset += length;
    }
    if (offset != descriptor.length) return null;
    read.pieces = List.unmodifiable(pieces);
    return read;
  }

  bool authenticatesPosition(RetainedPiece piece, String fileHash) =>
      !_cancelled &&
      fileHash == _fileHash &&
      piece.index >= 0 &&
      piece.index < pieces.length &&
      identical(piece, pieces[piece.index]);

  @override
  String get recipientId => _access.recipientId;

  @override
  bool authenticates(ProviderDescriptor descriptor) =>
      !_cancelled &&
      _descriptors.contains(descriptor) &&
      _access.authenticates(_reader.descriptor);

  @override
  bool allowsRetention(ProviderDescriptor descriptor) =>
      !_cancelled &&
      _descriptors.contains(descriptor) &&
      _access.allowsRetention(_reader.descriptor);

  @override
  bool isMember(String groupId, String membershipId, String recipientId) =>
      false;

  RetainedProviderSource _slice(ProviderDescriptor part, int offset) =>
      RetainedProviderSource._(
        'xmpp',
        (owner) => !_cancelled && _source.ownedBy(owner, 'xmpp'),
        (requested) =>
            !_cancelled &&
            identical(requested, part) &&
            _source._permits(_reader.descriptor),
        (_, _, _, current) async {
          if (_cancelled || !current()) return null;
          final bytes = await (_loading ??= _fetch());
          if (bytes == null ||
              _cancelled ||
              _reader.receipt == null ||
              !current()) {
            return null;
          }
          return Uint8List.sublistView(bytes, offset, offset + part.length);
        },
      );

  Future<Uint8List?> _fetch() async {
    final bytes = await _reader._fetch([
      for (final piece in pieces)
        (length: piece.descriptor.length, digest: piece.descriptor.digest),
    ]);
    if (bytes == null || _cancelled || _reader.receipt == null) return null;
    return bytes.asUnmodifiableView();
  }

  void cancel() {
    _cancelled = true;
    _reader.cancel();
    _loading = null;
  }
}
