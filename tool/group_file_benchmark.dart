// Offline Linux profile. Pin an absolute CONEST_NATIVE_LIBRARY and its
// CONEST_CHECK_DIGEST (optional CONEST_CHECK_ID). Run each mode separately.
//   dart tool/group_file_benchmark.dart schedule-native 512 11
//   dart tool/group_file_benchmark.dart schedule-dart   512 11
//   dart tool/group_file_benchmark.dart assemble         32 11
// Schedule counts pieces. Assembly counts MiB and adds a 23-byte tail.

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:conest/src/group_file_manifest.dart';
import 'package:conest/src/group_file_scheduler.dart';
import 'package:conest/src/group_file_store.dart';
import 'package:conest/src/group_schedule_core.dart';
import 'package:conest/src/native_attachment_crypto.dart';
import 'package:crypto/crypto.dart';

const _warmup = 2;
const _peers = 16;
const _block = GroupFileManifest.pieceSize;
const _tail = 23;

Future<String> _pinnedImage(String mode) async {
  final path = Platform.environment['CONEST_NATIVE_LIBRARY'];
  if (!Platform.isLinux || path == null || !path.startsWith('/')) {
    throw ArgumentError('Expected an absolute native library path on Linux.');
  }
  final file = File(path);
  final digest = (await sha256.bind(file.openRead()).single).toString();
  if (digest != Platform.environment['CONEST_CHECK_DIGEST']) {
    throw StateError('Native digest mismatch.');
  }
  final library = DynamicLibrary.open(path);
  if (mode == 'assemble' &&
      (NativeAttachmentCrypto.tryCreate() == null ||
          !library.providesSymbol('conest_attachment_hash_group_file'))) {
    throw StateError('Missing group verifier.');
  }
  final identity = Platform.environment['CONEST_CHECK_ID'];
  if (identity != null) {
    final read = library
        .lookupFunction<Uint8 Function(Uint32), int Function(int)>(
          'conest_build_identity_v1',
        );
    if (identity.length != 64 ||
        String.fromCharCodes(List.generate(64, read)) != identity) {
      throw StateError('Native identity mismatch.');
    }
  }
  _verifyMapping();
  return digest;
}

void _verifyMapping() {
  final paths = File('/proc/self/maps')
      .readAsLinesSync()
      .where((line) => line.contains('libconest_native.so'))
      .map((line) => line.split(RegExp(r'\s+')).skip(5).join(' '))
      .toSet();
  final file = File(Platform.environment['CONEST_NATIVE_LIBRARY']!);
  if (paths.length != 1 || paths.single != file.resolveSymbolicLinksSync()) {
    throw StateError('Unexpected native library mapping.');
  }
}

int _cpuTicks() {
  final stat = File('/proc/self/stat').readAsStringSync();
  final fields = stat.substring(stat.lastIndexOf(')') + 2).split(' ');
  return int.parse(fields[11]) + int.parse(fields[12]);
}

({int us, String proof}) _schedule(GroupFileManifest manifest, bool native) {
  final scheduler = GroupFileScheduler(manifest, useNativePlanner: native);
  final count = manifest.pieceHashes.length;
  final ordinals = <String, int>{};
  for (var p = _peers - 1; p >= 0; p--) {
    final peer = 'provider-$p';
    ordinals[peer] = p;
    scheduler.updateProvider(peer, [
      for (var i = 0; i < count; i++)
        if ((i + p * 7) % 11 != 0) i,
    ], lan: p % 3 == 0);
  }
  final transcript = ByteData(count * 3);
  var now = DateTime.utc(2026, 1);
  var index = 0;
  // Includes building the first window's masks, all reservations, speed
  // feedback and progress. No provider discovery, file or transport time.
  final watch = Stopwatch()..start();
  while (!scheduler.complete) {
    final window = scheduler.reserve(now, allowed: (_, _) => true);
    if (window.isEmpty) throw StateError('Incomplete selection.');
    for (final request in window) {
      transcript.setUint16(3 * index, request.piece);
      transcript.setUint8(3 * index + 2, ordinals[request.peer]!);
      index++;
      final time = now.add(Duration(milliseconds: 100 + request.piece % 7));
      if (!scheduler.markDurable(request, now: time)) {
        throw StateError('Repeated range selection.');
      }
    }
    now = now.add(const Duration(seconds: 1));
  }
  watch.stop();
  if (index != count || scheduler.verifiedBytes != manifest.sizeBytes) {
    throw StateError('Incomplete byte coverage.');
  }
  return (
    us: watch.elapsedMicroseconds,
    proof: sha256.convert(transcript.buffer.asUint8List()).toString(),
  );
}

typedef _Profile = ({int bytes, String proof, List<int> times, int ticks});

_Profile _scheduleBatch(int count, int samples, bool native) {
  if (native && !GroupScheduleCore.supports(count, _peers)) {
    throw StateError('Native planner unavailable for this window.');
  }
  final manifest = GroupFileManifest(
    fileName: 'profile.bin',
    mimeType: 'application/octet-stream',
    sizeBytes: (count - 1) * _block + _tail,
    fileHash: 'a' * 64,
    pieceHashes: List.filled(count, 'b' * 64),
  );
  final reference = _schedule(manifest, false).proof;
  final times = <int>[];
  var cpuStart = 0;
  for (var trial = -_warmup; trial < samples; trial++) {
    if (trial == 0) cpuStart = _cpuTicks();
    final result = _schedule(manifest, native);
    if (result.proof != reference) throw StateError('Changed selection.');
    if (trial >= 0) times.add(result.us);
  }
  return (
    bytes: manifest.sizeBytes,
    proof: reference,
    times: times,
    ticks: _cpuTicks() - cpuStart,
  );
}

Future<GroupFileStore> _stage(Directory scratch, int bytes) async {
  final source = File('${scratch.path}/source');
  final writer = await source.open(mode: FileMode.writeOnly);
  try {
    final block = Uint8List(_block);
    for (var i = 0; i < block.length; i++) {
      block[i] = i % 251;
    }
    for (var offset = 0; offset < bytes; offset += _block) {
      block[0] = offset ~/ _block;
      await writer.writeFrom(block, 0, min(_block, bytes - offset));
    }
    await writer.flush();
  } finally {
    await writer.close();
  }
  final manifest = await hashGroupFile(
    path: source.path,
    fileName: 'profile.bin',
    mimeType: 'application/octet-stream',
  );
  final store = GroupFileStore(root: scratch, manifest: manifest);
  final input = await source.open();
  try {
    for (var i = 0; i < manifest.pieceHashes.length; i++) {
      await store.writePiece(i, await input.read(manifest.lengthOf(i)));
    }
  } finally {
    await input.close();
  }
  await source.delete();
  return store;
}

Future<_Profile> _assembleBatch(int mib, int samples) async {
  final scratch = await Directory.systemTemp.createTemp('conest-group-');
  try {
    final bytes = mib * 1024 * 1024 + _tail;
    final store = await _stage(scratch, bytes);
    final times = <int>[];
    var cpuStart = 0;
    late File output;
    for (var trial = -_warmup; trial < samples; trial++) {
      if (trial == 0) cpuStart = _cpuTicks();
      // Includes worker start, copying, flush, range and file verification,
      // and rename. Reuse the same durable pieces for every warm-cache run.
      final watch = Stopwatch()..start();
      output = await store.assemble();
      watch.stop();
      if (trial >= 0) times.add(watch.elapsedMicroseconds);
    }
    final ticks = _cpuTicks() - cpuStart;
    final proof = (await sha256.bind(output.openRead()).single).toString();
    if (proof != store.manifest.fileHash || await output.length() != bytes) {
      throw StateError('Incorrect assembled bytes.');
    }
    return (bytes: bytes, proof: proof, times: times, ticks: ticks);
  } finally {
    await scratch.delete(recursive: true);
  }
}

Future<void> main(List<String> args) async {
  if (args.length != 3) throw ArgumentError('Expected mode, size, samples.');
  final mode = args[0];
  final size = int.parse(args[1]);
  final samples = int.parse(args[2]);
  final assemble = mode == 'assemble';
  if (!['assemble', 'schedule-native', 'schedule-dart'].contains(mode) ||
      (assemble ? size < 1 || size > 256 : size < 16 || size > 512) ||
      samples < 3 ||
      samples > 100) {
    throw ArgumentError('Expected bounded mode, fixture size and samples.');
  }
  final image = await _pinnedImage(mode);
  final profile = assemble
      ? await _assembleBatch(size, samples)
      : _scheduleBatch(size, samples, mode == 'schedule-native');
  _verifyMapping();
  final sorted = [...profile.times]..sort();
  stdout.writeln(
    jsonEncode({
      'mode': mode,
      'nativeSha256': image,
      'dart': Platform.version.split(' ').first,
      'sizeBytes': profile.bytes,
      'pieces': (profile.bytes + _block - 1) ~/ _block,
      if (!assemble) 'providers': _peers,
      'proofSha256': profile.proof,
      'warmup': _warmup,
      'wallUs': profile.times,
      'medianUs': sorted[samples ~/ 2],
      'p95Us': sorted[(samples * 0.95).ceil() - 1],
      // CPU covers the full measured batch including per-trial setup.
      'batchCpuTicks': profile.ticks,
      'rssBytes': ProcessInfo.currentRss,
      'peakRssBytes': ProcessInfo.maxRss,
    }),
  );
}
