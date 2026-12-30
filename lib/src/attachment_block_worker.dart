import 'dart:async';
import 'dart:collection';
import 'dart:isolate';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';

import 'native_attachment_crypto.dart';

typedef EncryptedAttachmentBlock = ({Uint8List ciphertext, Uint8List hash});

/// Local backpressure. A dropped block can use the normal transfer retry
/// without recording a corrupt peer or a failed source.
final class AttachmentBlockBusy extends StateError {
  AttachmentBlockBusy() : super('Attachment workers are busy.');
}

enum _BlockOperation { crypto, cachePrepare, cacheRead }

typedef CacheFileRequest = ({String path, int size, int block, Uint8List hash});

typedef _BlockRequest = ({
  _BlockOperation operation,
  CacheFileRequest? cacheFile,
  int id,
  bool encrypt,
  bool nameSealed,
  Uint8List key,
  Uint8List nonce,
  Uint8List aad,
  TransferableTypedData? input,
  Uint8List? hash,
  String? blobHash,
  int sourceId,
  int outputId,
  int index,
  int length,
});

/// Reuses two worker isolates for bounded blocks. Native FFI is synchronous,
/// so even the accelerated path must stay off Flutter's rendering isolate.
class AttachmentBlockWorker {
  AttachmentBlockWorker({
    this.useOwnedOutput = const bool.fromEnvironment(
      'CONEST_ATTACHMENT_OWNED_OUTPUT',
    ),
  });

  /// Opt-in private-spool trial. Older libraries and exhausted output
  /// budgets retain the existing transferable data path.
  final bool useOwnedOutput;
  late final _nativeOutputs = useOwnedOutput
      ? NativeAttachmentCrypto.tryCreate()
      : null;
  int _ownedOutputs = 0;
  int get ownedOutputBlocks => _ownedOutputs;

  final _events = ReceivePort();
  final _isolates = <Isolate>[];
  final _ports = <SendPort>[];
  final _available = Queue<SendPort>();
  final _waiting = Queue<Completer<SendPort>>();
  final _pending =
      <
        int,
        ({
          SendPort port,
          Completer<List<Object?>> result,
          NativeSealedOutput? output,
        })
      >{};
  final _ready = Completer<void>();
  Future<void>? _starting;
  bool _closed = false;
  int _sequence = 0;
  // Includes startup, queued and active calls. Streaming sends retain only
  // metadata. Other calls retain caller data until a worker becomes free.
  static const _maxRequests = 128;
  static const _maxInput = 64 * 1024 * 1024;
  int _admitted = 0;
  int _heldInput = 0;

  Future<void> _start() async {
    _ready.future.ignore();
    _events.listen((event) {
      if (event is SendPort) {
        _ports.add(event);
        _available.addLast(event);
        if (_ports.length == 2 && !_ready.isCompleted) _ready.complete();
      } else if (event is List && event.firstOrNull is int) {
        final result = List<Object?>.from(event);
        final pending = _pending.remove(result[0]);
        if (pending == null) return;
        _release(pending.port);
        if (result[1] is String) {
          pending.result.completeError(StateError(result[1] as String));
        } else {
          pending.result.complete(result);
        }
      } else {
        close();
      }
    });
    try {
      for (var i = 0; i < 2; i++) {
        final isolate = await Isolate.spawn(
          _runBlockWorker,
          _events.sendPort,
          onError: _events.sendPort,
          onExit: _events.sendPort,
        );
        if (_closed) {
          isolate.kill(priority: Isolate.immediate);
          throw StateError('Attachment worker closed.');
        }
        _isolates.add(isolate);
      }
      await _ready.future;
    } catch (_) {
      close();
      rethrow;
    }
  }

  Future<SendPort> _waitForPort() {
    final slot = Completer<SendPort>();
    _waiting.addLast(slot);
    return slot.future;
  }

  void _release(SendPort port) {
    if (_waiting.isEmpty) {
      _available.addLast(port);
    } else {
      _waiting.removeFirst().complete(port);
    }
  }

  Future<List<Object?>> _run(
    bool encrypt,
    Uint8List key,
    Uint8List nonce,
    Uint8List aad,
    Uint8List? bytes,
    Uint8List? hash, {
    String? blobHash,
    void Function(String)? onBlobHash,
    int sourceId = 0,
    int index = 0,
    int? sourceLength,
    _BlockOperation operation = _BlockOperation.crypto,
    CacheFileRequest? cacheFile,
  }) async {
    if (_closed) throw StateError('Attachment worker closed.');
    final length = sourceLength ?? (bytes!.length - (encrypt ? 0 : 16));
    final cached = operation != _BlockOperation.crypto;
    if (cached) {
      if (cacheFile != null &&
          (cacheFile.path.isEmpty ||
              cacheFile.path.length > 32768 ||
              cacheFile.path.contains('\x00') ||
              cacheFile.hash.length != 32 ||
              cacheFile.size < 1 ||
              cacheFile.size > 30 * 1024 * 1024 ||
              !const [
                128 * 1024,
                1024 * 1024,
                4 * 1024 * 1024,
              ].contains(cacheFile.block))) {
        throw StateError('Invalid cache selection bounds.');
      }
      if (sourceId < 0 ||
          bytes != null ||
          (sourceId == 0 && cacheFile == null) ||
          (sourceId != 0 && cacheFile != null) ||
          index < 0 ||
          index > 0xffffffff ||
          (operation == _BlockOperation.cachePrepare
              ? length != 0
              : length < 1 || length > 4 * 1024 * 1024)) {
        throw StateError('Invalid verified cache request.');
      }
    } else if (length <= 0 ||
        length > 4 * 1024 * 1024 ||
        key.length != 32 ||
        nonce.length != 24 ||
        aad.isEmpty ||
        aad.length > 4096 ||
        (!encrypt && hash?.length != 32) ||
        (blobHash != null && blobHash.length != 64)) {
      throw StateError('Invalid attachment block.');
    }
    final retained = bytes?.length ?? 0;
    if (_admitted >= _maxRequests || _heldInput + retained > _maxInput) {
      throw AttachmentBlockBusy();
    }
    _admitted++;
    _heldInput += retained;
    NativeSealedOutput? output;
    try {
      await (_starting ??= _start());
      if (_closed) throw StateError('Attachment worker closed.');
      // Let the first free worker take the next request. Only the two active
      // jobs ever get a second, transferable copy of caller-owned bytes.
      final port = _available.isEmpty
          ? await _waitForPort()
          : _available.removeFirst();
      if (_closed) throw StateError('Attachment worker closed.');
      final id = _sequence++;
      final result = Completer<List<Object?>>();
      try {
        // The optional native output ticket has no relay hash slot.
        // Relay uploads use the worker-owned frame even during this trial.
        if (!cached && sourceId != 0 && onBlobHash == null) {
          output = _nativeOutputs?.reserveSealedOutput(length);
        }
        final _BlockRequest request = (
          operation: operation,
          cacheFile: cacheFile,
          id: id,
          encrypt: encrypt,
          nameSealed: onBlobHash != null,
          key: key,
          nonce: nonce,
          aad: aad,
          input: bytes == null ? null : TransferableTypedData.fromList([bytes]),
          hash: hash,
          blobHash: blobHash,
          sourceId: sourceId,
          outputId: output?.id ?? 0,
          index: index,
          length: length,
        );
        _pending[id] = (port: port, result: result, output: output);
        port.send(request);
      } catch (_) {
        _pending.remove(id);
        _release(port);
        rethrow;
      }
      final response = await result.future;
      if (onBlobHash != null) {
        if (_closed) throw StateError('Attachment worker closed.');
        onBlobHash(response[3] as String);
      }
      if (output == null) return response;
      if (_closed || response[1] != true) {
        throw StateError('Attachment output unavailable.');
      }
      final block = output.take();
      _ownedOutputs++;
      return [id, block.ciphertext, block.hash];
    } finally {
      output?.close();
      _admitted--;
      _heldInput -= retained;
    }
  }

  /// Native sources are registered and kept alive by their owner before
  /// either operation enters this existing bounded two-worker queue.
  Future<({bool verified, List<Uint8List>? hashes})> prepareCache({
    NativeVerifiedAttachmentSource? source,
    CacheFileRequest? file,
  }) async {
    Future<List<Object?>> prepare(int id) => _run(
      false,
      Uint8List(0),
      Uint8List(0),
      Uint8List(0),
      null,
      null,
      operation: _BlockOperation.cachePrepare,
      sourceId: id,
      sourceLength: 0,
      cacheFile: file,
    );
    final response = source == null
        ? await prepare(0)
        : await source.withHandle(prepare);
    return (
      verified: response[1] == true,
      hashes: response.length > 2
          ? (response[2] as List).cast<Uint8List>()
          : null,
    );
  }

  Future<({Uint8List bytes, Uint8List hash})> readCache({
    required int index,
    required int length,
    NativeVerifiedAttachmentSource? source,
    CacheFileRequest? file,
  }) async {
    Future<List<Object?>> read(int id) => _run(
      false,
      Uint8List(0),
      Uint8List(0),
      Uint8List(0),
      null,
      null,
      operation: _BlockOperation.cacheRead,
      sourceId: id,
      index: index,
      sourceLength: length,
      cacheFile: file,
    );
    final response = source == null
        ? await read(0)
        : await source.withHandle(read);
    return (
      bytes: (response[1] as TransferableTypedData).materialize().asUint8List(),
      hash: response[2] as Uint8List,
    );
  }

  Future<EncryptedAttachmentBlock> encrypt({
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List aad,
    required Uint8List plaintext,
    void Function(String)? onBlobHash,
  }) async {
    return _encrypted(
      await _run(
        true,
        key,
        nonce,
        aad,
        plaintext,
        null,
        onBlobHash: onBlobHash,
      ),
    );
  }

  /// No plaintext crosses the UI isolate for an immutable private spool.
  Future<EncryptedAttachmentBlock> encryptSource({
    required NativeAttachmentSource source,
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List aad,
    required int index,
    required int length,
    void Function(String)? onBlobHash,
  }) => source.withHandle((id) async {
    return _encrypted(
      await _run(
        true,
        key,
        nonce,
        aad,
        null,
        null,
        sourceId: id,
        index: index,
        sourceLength: length,
        onBlobHash: onBlobHash,
      ),
    );
  });

  static EncryptedAttachmentBlock _encrypted(List<Object?> result) => (
    ciphertext: result[1] is Uint8List
        ? result[1] as Uint8List
        : (result[1] as TransferableTypedData).materialize().asUint8List(),
    hash: result[2] as Uint8List,
  );

  Future<Uint8List> decrypt({
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List aad,
    required Uint8List ciphertext,
    required Uint8List expectedHash,
  }) async {
    final result = await _run(false, key, nonce, aad, ciphertext, expectedHash);
    return (result[1] as TransferableTypedData).materialize().asUint8List();
  }

  /// A relay blob is named by SHA-256 of ciphertext and tag. Check that
  /// address as well as AEAD and plaintext SHA-256 before returning bytes.
  Future<Uint8List> decryptRelay({
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List aad,
    required Uint8List ciphertext,
    required Uint8List expectedHash,
    required String expectedBlobHash,
  }) async {
    final result = await _run(
      false,
      key,
      nonce,
      aad,
      ciphertext,
      expectedHash,
      blobHash: expectedBlobHash,
    );
    return (result[1] as TransferableTypedData).materialize().asUint8List();
  }

  /// Exercise onExit independently of normal shutdown.
  void terminateWorkersForTesting() {
    for (final isolate in _isolates) {
      isolate.kill(priority: Isolate.immediate);
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    final error = StateError('Attachment worker closed.');
    if (!_ready.isCompleted && _starting != null) _ready.completeError(error);
    for (final waiter in _waiting) {
      waiter.completeError(error);
    }
    _waiting.clear();
    for (final pending in _pending.values) {
      pending.output?.close();
      pending.result.completeError(error);
    }
    _pending.clear();
    if (_ports.length == 2) {
      // Finish the one current call and its native buffer cleanup before
      // exiting. The closed reply port drops any stale completion.
      for (final port in _ports) {
        port.send(null);
      }
    } else {
      for (final isolate in _isolates) {
        isolate.kill(priority: Isolate.immediate);
      }
    }
    _ports.clear();
    _available.clear();
    _isolates.clear();
    _events.close();
  }
}

Future<void> _runBlockWorker(SendPort replies) async {
  final requests = ReceivePort();
  final native = NativeAttachmentCrypto.tryCreate();
  final cipher = Xchacha20.poly1305Aead();
  replies.send(requests.sendPort);
  await for (final event in requests) {
    if (event == null) {
      requests.close();
      break;
    }
    final request = event as _BlockRequest;
    final id = request.id;
    try {
      if (request.operation != _BlockOperation.crypto) {
        if (request.cacheFile case final file?) {
          final result = await _readCacheFile(
            file,
            request.index,
            request.length,
            prepare: request.operation == _BlockOperation.cachePrepare,
          );
          replies.send([id, ...result]);
        } else {
          if (native == null || !native.supportsVerifiedSources) {
            throw StateError('Missing verified cache source support.');
          }
          if (request.operation == _BlockOperation.cachePrepare) {
            replies.send([
              id,
              native.prepareWorkerVerifiedSource(request.sourceId),
            ]);
          } else {
            final result = native.readWorkerVerifiedSource(
              id: request.sourceId,
              index: request.index,
              length: request.length,
            );
            replies.send([id, result.output, result.hash]);
          }
        }
        continue;
      }
      final encrypt = request.encrypt;
      final key = request.key;
      final nonce = request.nonce;
      final aad = request.aad;
      final input = request.input?.materialize().asUint8List();
      final blobHash = _decodeBlobHash(request.blobHash);
      if (request.outputId != 0) {
        if (native == null ||
            request.sourceId == 0 ||
            !encrypt ||
            input != null) {
          throw StateError('Missing native attachment output support.');
        }
        native.sealIntoOutput(
          id: request.outputId,
          sourceId: request.sourceId,
          index: request.index,
          key: key,
          nonce: nonce,
          aad: aad,
        );
        replies.send([id, true]);
        continue;
      }
      if (native != null && native.supportsInPlaceBlocks) {
        final result = native.applyWorkerBlock(
          seal: encrypt,
          nameSealed: request.nameSealed,
          key: key,
          nonce: nonce,
          aad: aad,
          plaintextLength: request.length,
          input: input,
          expectedHash: request.hash,
          expectedBlobHash: blobHash,
          sourceId: request.sourceId,
          index: request.index,
        );
        replies.send([
          id,
          result.output,
          if (encrypt) result.hash,
          if (request.nameSealed) result.sealedHash,
        ]);
        continue;
      }
      if (input == null || request.sourceId != 0) {
        throw StateError('Missing native attachment source support.');
      }
      final bytes = input;
      if (blobHash != null) {
        final actual =
            native?.hashPiece(bytes) ?? (await Sha256().hash(bytes)).bytes;
        if (!_sameDigest(actual, blobHash)) {
          throw const FormatException('Attachment blob digest mismatch.');
        }
      }
      final List<TypedData> output;
      final Uint8List hash;
      if (encrypt) {
        if (native != null) {
          final result = native.encrypt(
            key: key,
            nonce: nonce,
            aad: aad,
            plaintext: bytes,
          );
          output = [result.ciphertext];
          hash = result.plaintextSha256;
        } else {
          final result = await cipher.encrypt(
            bytes,
            secretKey: SecretKey(key),
            nonce: nonce,
            aad: aad,
          );
          // TransferableTypedData packs the segments into one buffer.
          // Avoid expanding a 4 MiB block into millions of List<int> slots,
          // then allocating another complete Uint8List just to send it.
          output = [_typed(result.cipherText), _typed(result.mac.bytes)];
          hash = Uint8List.fromList((await Sha256().hash(bytes)).bytes);
        }
      } else {
        hash = request.hash!;
        if (native != null) {
          final plaintext = native.decrypt(
            key: key,
            nonce: nonce,
            aad: aad,
            ciphertext: bytes,
            expectedPlaintextSha256: hash,
          );
          output = [plaintext];
        } else {
          final tagStart = bytes.length - 16;
          final plaintext = _typed(
            await cipher.decrypt(
              SecretBox(
                Uint8List.sublistView(bytes, 0, tagStart),
                nonce: nonce,
                mac: Mac(Uint8List.sublistView(bytes, tagStart)),
              ),
              secretKey: SecretKey(key),
              aad: aad,
            ),
          );
          final actual = (await Sha256().hash(plaintext)).bytes;
          if (!_sameDigest(actual, hash)) {
            throw const FormatException('Attachment block digest mismatch.');
          }
          output = [plaintext];
        }
      }
      String? sealedHash;
      if (request.nameSealed) {
        // Older libraries and pure Dart may produce a separate tag.
        // Stream both segments in wire order without joining the payload.
        final sink = Sha256().newHashSink();
        for (final part in output) {
          sink.add(Uint8List.sublistView(part));
        }
        sink.close();
        sealedHash = crypto.Digest((await sink.hash()).bytes).toString();
      }
      replies.send([
        id,
        TransferableTypedData.fromList(output),
        if (encrypt) hash,
        if (request.nameSealed) sealedHash,
      ]);
    } catch (error) {
      replies.send([id, error.toString()]);
    }
  }
}

Uint8List? _decodeBlobHash(String? text) {
  if (text == null) return null;
  const invalid = FormatException('Invalid attachment blob address.');
  if (text.length != 64) throw invalid;
  int digit(int code) {
    if (code >= 0x30 && code <= 0x39) return code - 0x30;
    if (code >= 0x61 && code <= 0x66) return code - 0x61 + 10;
    throw invalid;
  }

  final bytes = Uint8List(32);
  for (var i = 0; i < bytes.length; i++) {
    bytes[i] =
        (digit(text.codeUnitAt(i * 2)) << 4) |
        digit(text.codeUnitAt(i * 2 + 1));
  }
  return bytes;
}

bool _sameDigest(List<int> actual, Uint8List expected) {
  if (actual.length != expected.length) return false;
  var difference = 0;
  for (var i = 0; i < actual.length; i++) {
    difference |= actual[i] ^ expected[i];
  }
  return difference == 0;
}

Uint8List _typed(List<int> bytes) =>
    bytes is Uint8List ? bytes : Uint8List.fromList(bytes);

final class _CacheDigest implements Sink<crypto.Digest> {
  crypto.Digest? value;
  @override
  void add(crypto.Digest data) {
    value = data;
  }

  @override
  void close() {}
}

/// Compatibility for an image predating verified source handles. The whole
/// file is scanned once, then every requested block must match that scan.
Future<List<Object?>> _readCacheFile(
  CacheFileRequest input,
  int index,
  int length, {
  required bool prepare,
}) async {
  final file = File(input.path);
  if (!file.isAbsolute ||
      input.path.contains('\x00') ||
      input.path.length > 32768 ||
      file.uri.pathSegments.contains('..') ||
      input.size < 1 ||
      input.size > 30 * 1024 * 1024 ||
      !const [128 * 1024, 1024 * 1024, 4 * 1024 * 1024].contains(input.block) ||
      input.hash.length != 32 ||
      await FileSystemEntity.type(input.path, followLinks: false) !=
          FileSystemEntityType.file) {
    throw StateError('Invalid local cache selection.');
  }
  final reader = await file.open();
  try {
    if (await reader.length() != input.size) {
      throw StateError('Cache size changed.');
    }
    if (prepare) {
      final hashes = <Uint8List>[];
      final digest = _CacheDigest();
      final whole = crypto.sha256.startChunkedConversion(digest);
      var left = input.size;
      final buffer = Uint8List(input.block < left ? input.block : left);
      while (left > 0) {
        final count = left < buffer.length ? left : buffer.length;
        var got = 0;
        while (got < count) {
          final n = await reader.readInto(buffer, got, count);
          if (n <= 0) throw StateError('Incomplete cache file.');
          got += n;
        }
        final block = Uint8List.sublistView(buffer, 0, count);
        whole.add(block);
        hashes.add(Uint8List.fromList(crypto.sha256.convert(block).bytes));
        left -= count;
      }
      whole.close();
      if (await reader.readByte() != -1 ||
          await reader.length() != input.size ||
          !_sameDigest(digest.value!.bytes, input.hash)) {
        return [false];
      }
      return [true, hashes];
    }
    final count = (input.size + input.block - 1) ~/ input.block;
    if (index < 0 || index >= count) {
      throw StateError('Invalid cache position.');
    }
    final offset = index * input.block;
    final expected = (input.size - offset).clamp(0, input.block);
    if (length != expected) throw StateError('Invalid cache block length.');
    await reader.setPosition(offset);
    final bytes = Uint8List(length);
    var got = 0;
    while (got < length) {
      final n = await reader.readInto(bytes, got, length);
      if (n <= 0) throw StateError('Incomplete cache block.');
      got += n;
    }
    if (await reader.length() != input.size) {
      throw StateError('Cache size changed.');
    }
    final actual = Uint8List.fromList(crypto.sha256.convert(bytes).bytes);
    if (!_sameDigest(actual, input.hash)) {
      throw StateError('The selected cache file could not be verified.');
    }
    return [
      TransferableTypedData.fromList([bytes]),
      actual,
    ];
  } finally {
    await reader.close();
  }
}
