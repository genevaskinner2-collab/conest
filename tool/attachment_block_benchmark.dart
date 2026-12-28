// Offline Linux send-path comparison. Run once per mode, e.g.
// dart tool/attachment_block_benchmark.dart source 4096 32 9
// dart tool/attachment_block_benchmark.dart owned 4096 32 9
// Native modes require CONEST_NATIVE_LIBRARY and CONEST_CHECK_DIGEST.
// The same Dart worker runs in every mode. No transport or recipient time.

import 'dart:collection';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:conest/src/attachment_block_worker.dart';
import 'package:conest/src/native_attachment_crypto.dart';
import 'package:crypto/crypto.dart';

Future<String?> _verify(String mode, NativeAttachmentCrypto? native) async {
  final paths = File('/proc/self/maps')
      .readAsLinesSync()
      .where((line) => line.contains('/libconest_native'))
      .map((line) => line.split(RegExp(r'\s+')).skip(5).join(' '))
      .toSet();
  if (mode == 'fallback') {
    if (native != null || paths.isNotEmpty) throw StateError('Expected Dart.');
    return null;
  }
  final file = File(Platform.environment['CONEST_NATIVE_LIBRARY']!);
  if (native == null ||
      paths.length != 1 ||
      paths.single != file.resolveSymbolicLinksSync() ||
      native.supportsInPlaceBlocks != (mode != 'legacy') ||
      (mode == 'source' && !native.supportsPrivateSources) ||
      (mode == 'owned' && !native.supportsOwnedOutput)) {
    throw StateError('Unexpected library or capabilities.');
  }
  final digest = (await sha256.bind(file.openRead()).single).toString();
  if (digest != Platform.environment['CONEST_CHECK_DIGEST']) {
    throw StateError('Native digest mismatch.');
  }
  final stamp = Platform.environment['CONEST_CHECK_ID'];
  if (stamp != null) {
    final library = DynamicLibrary.open(paths.single);
    final read = library
        .lookupFunction<Uint8 Function(Uint32), int Function(int)>(
          'conest_build_identity_v1',
        );
    if (stamp.length != 64 ||
        String.fromCharCodes(List.generate(64, read)) != stamp) {
      throw StateError('Native identity mismatch.');
    }
  }
  return digest;
}

int _cpuTicks() {
  final stat = File('/proc/self/stat').readAsStringSync();
  final fields = stat.substring(stat.lastIndexOf(')') + 2).split(' ');
  return int.parse(fields[11]) + int.parse(fields[12]);
}

Future<void> main(List<String> args) async {
  final mode = args[0];
  final block = int.parse(args[1]) * 1024;
  final size = int.parse(args[2]) * 1024 * 1024 + 23;
  final samples = int.parse(args[3]);
  const warmup = 3;
  if (!['fallback', 'legacy', 'buffer', 'source', 'owned'].contains(mode) ||
      ![128, 1024, 4096].contains(block ~/ 1024) ||
      size <= 23 ||
      size > 256 * 1024 * 1024 + 23 ||
      samples < 3 ||
      samples > 100) {
    throw ArgumentError('Expected mode, block KiB, fixture MiB, sample count.');
  }
  final native = NativeAttachmentCrypto.tryCreate();
  final image = await _verify(mode, native);
  final dir = await Directory.systemTemp.createTemp('conest-worker-bench-');
  final worker = AttachmentBlockWorker(useOwnedOutput: mode == 'owned');
  try {
    final file = File('${dir.path}/spool.bin');
    final writer = await file.open(mode: FileMode.writeOnly);
    try {
      final data = Uint8List(block);
      for (var i = 0; i < data.length; i++) {
        data[i] = i % 251;
      }
      for (var i = 0; i < size; i += block) {
        await writer.writeFrom(data, 0, min(block, size - i));
      }
      await writer.flush();
    } finally {
      await writer.close();
    }
    final fileHash = base64Encode(
      (await sha256.bind(file.openRead()).single).bytes,
    );
    final key = Uint8List(32);
    ByteData.sublistView(key)
      ..setUint32(0, block)
      ..setUint32(4, size);
    final count = (size + block - 1) ~/ block;
    final window = block == 4194304
        ? 4
        : block == 1048576
        ? 6
        : 8;
    final times = <int>[];
    var cpuStart = 0;
    var beforeOwned = 0;
    String? proof;
    for (var trial = -warmup; trial < samples; trial++) {
      if (trial == 0) {
        cpuStart = _cpuTicks();
        beforeOwned = worker.ownedOutputBlocks;
      }
      final transcript = Uint8List(count * 48);
      final pending = Queue<Future<EncryptedAttachmentBlock>>();
      final clock = Stopwatch()..start();
      final source = mode == 'source' || mode == 'owned'
          ? native!.reservePrivateSource(
              path: file.path,
              sizeBytes: size,
              blockSize: block,
            )!
          : null;
      final reader = source == null ? await file.open() : null;
      var index = 0;
      try {
        for (var i = 0; i < count; i++) {
          while (index < count && pending.length < window) {
            final n = index++;
            final length = min(block, size - n * block);
            final nonce = Uint8List(24);
            ByteData.sublistView(nonce).setUint64(16, n, Endian.big);
            final aad = utf8.encode(
              jsonEncode({
                'version': 2,
                'attachmentId': 'bench',
                'fileHashBase64': fileHash,
                'sizeBytes': size,
                'blockSize': block,
                'index': n,
                'plaintextLength': length,
              }),
            );
            pending.add(
              source == null
                  ? worker.encrypt(
                      key: key,
                      nonce: nonce,
                      aad: aad,
                      plaintext: await reader!.read(length),
                    )
                  : worker.encryptSource(
                      source: source,
                      key: key,
                      nonce: nonce,
                      aad: aad,
                      index: n,
                      length: length,
                    ),
            );
          }
          final result = await pending.removeFirst();
          final length = min(block, size - i * block);
          if (result.ciphertext.length != length + 16 ||
              result.hash.length != 32) {
            throw StateError('Invalid block length.');
          }
          transcript.setAll(i * 48, result.hash);
          transcript.setRange(
            i * 48 + 32,
            (i + 1) * 48,
            result.ciphertext,
            length,
          );
        }
      } finally {
        await source?.close();
        await reader?.close();
      }
      clock.stop();
      final signature = sha256.convert(transcript).toString();
      proof ??= signature;
      if (signature != proof) throw StateError('Digest or tag changed.');
      if (trial >= 0) times.add(clock.elapsedMicroseconds);
    }
    final cpuTicks = _cpuTicks() - cpuStart;
    final owned = worker.ownedOutputBlocks - beforeOwned;
    if (mode == 'owned' && owned == 0) {
      throw StateError('No measured block used native output.');
    }
    final sorted = [...times]..sort();
    stdout.writeln(
      jsonEncode({
        'mode': mode,
        'nativeSha256': image,
        'dart': Platform.version.split(' ').first,
        'sizeBytes': size,
        'blockBytes': block,
        'window': window,
        'fixture': fileHash,
        'hashesAndTags': proof,
        'warmup': warmup,
        'ownedBlocks': owned,
        'measuredBlocks': samples * count,
        'wallUs': times,
        'medianUs': sorted[samples ~/ 2],
        'p95Us': sorted[(samples * 0.95).ceil() - 1],
        'cpuTicks': cpuTicks,
        'peakRssBytes': ProcessInfo.maxRss,
      }),
    );
  } finally {
    worker.close();
    await dir.delete(recursive: true);
  }
}
