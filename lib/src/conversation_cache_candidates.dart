import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'native_library.dart' show conestNativeLibraryCandidates;

typedef CacheClaim = ({
  String alias,
  String content,
  DateTime accessed,
  bool pinned,
});

final class CacheObservation {
  const CacheObservation.file(String key, this.size)
    : name = key,
      modified = null;
  const CacheObservation.group(DateTime access, this.size)
    : name = null,
      modified = access;

  final String? name;
  final DateTime? modified;
  final int size;
}

typedef CacheCandidates = ({
  int used,
  List<({int index, int accessedUs})> oldest,
});

typedef _CandidatesNative =
    Int32 Function(Pointer<Int64>, Uint32, Uint32, Int64);
typedef _Candidates = int Function(Pointer<Int64>, int, int, int);
final _candidates = _bindCandidates();
bool get nativeCacheCandidatesAvailable => _candidates != null;

_Candidates? _bindCandidates() {
  const symbol = 'conest_cache_candidates_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(symbol)) return null;
    final call = library.lookupFunction<_CandidatesNative, _Candidates>(symbol);
    final rows = malloc<Int64>(12);
    try {
      rows.asTypedList(12).setAll(0, [1, 2, -30, 0, 2, 7, 0, 0, -1, 8, -31, 0]);
      if (call(nullptr, 0, 0, 0) != -1 ||
          call(rows, 1, 2, 4) != 2 ||
          rows[0] != 19 ||
          rows[1] != 1 ||
          rows[2] != -31 ||
          rows[5] != 0 ||
          rows[6] != -30) {
        throw StateError('Cache candidate ABI mismatch.');
      }
    } finally {
      malloc.free(rows);
    }
    return call;
  }
  return null;
}

/// One anonymous ordinal per local storage key, even when an imported
/// attachment ID happens to spell another file's content key. Never split
/// a sweep into independent chunks that could lose a pin on another alias.
/// The caller lends immutable inputs until the result is available.
Future<CacheCandidates?> cacheCandidates(
  List<CacheClaim> claims,
  List<CacheObservation> files, {
  required Set<String> reserved,
  required int unclaimed,
  bool Function()? current,
}) async {
  final count = claims.length + files.length;
  if (count > 1 << 20 || unclaimed < 0 || current?.call() == false) return null;
  if (files.isEmpty) {
    return (used: unclaimed, oldest: const <({int index, int accessedUs})>[]);
  }
  final data = Int64List(count * 4);
  final names = <String, int>{};
  int key(String value) => names.putIfAbsent(value, () => names.length + 1);
  // Large restored vaults can spend a frame interning names before the
  // worker even starts. Yield to events while packing, keeping one plan.
  final watch = count >= 4096 ? (Stopwatch()..start()) : null;
  var at = 0;
  bool pause() =>
      watch != null && at % 4096 == 0 && watch.elapsedMicroseconds >= 1500;
  for (final claim in claims) {
    data[at++] = key(claim.alias);
    data[at++] = key(claim.content);
    data[at++] = claim.accessed.microsecondsSinceEpoch;
    data[at++] =
        claim.pinned ||
            reserved.contains(claim.alias) ||
            reserved.contains(claim.content)
        ? 1
        : 0;
    if (pause()) {
      await Future<void>.delayed(Duration.zero);
      if (current?.call() == false) return null;
      watch!.reset();
    }
  }
  for (final file in files) {
    final name = file.name;
    if (file.size < 0) return null;
    data[at++] = name == null ? -1 : names[name] ?? 0;
    data[at++] = file.size;
    data[at++] = file.modified?.microsecondsSinceEpoch ?? 0;
    data[at++] = reserved.contains(name) ? 1 : 0;
    if (pause()) {
      await Future<void>.delayed(Duration.zero);
      if (current?.call() == false) return null;
      watch!.reset();
    }
  }
  final result = await _planCandidates(
    data,
    claims.length,
    files.length,
    unclaimed,
  );
  return current?.call() == false ? null : result;
}

// Keep the worker's closure free of the vault, sessions and file names.
Future<CacheCandidates?> _planCandidates(
  Int64List data,
  int claims,
  int files,
  int unclaimed,
) async {
  CacheCandidates? run() {
    final call = _candidates;
    if (call == null) return _legacyCandidates(data, claims, unclaimed);
    final rows = malloc<Int64>(data.length);
    try {
      final words = rows.asTypedList(data.length)..setAll(0, data);
      final count = call(rows, claims, files, unclaimed);
      if (count == -1) return null; // Invalid or overflowing size observation.
      if (count < 0 || count > files || words[0] < unclaimed) {
        throw StateError('Invalid native cache candidate count.');
      }
      final seen = Uint8List(files);
      final oldest = <({int index, int accessedUs})>[];
      for (var i = 0; i < count; i++) {
        final index = words[i * 4 + 1];
        final accessedUs = words[i * 4 + 2];
        if (index < 0 ||
            index >= files ||
            seen[index] != 0 ||
            data[(claims + index) * 4 + 3] != 0 ||
            (oldest.isNotEmpty && accessedUs < oldest.last.accessedUs)) {
          throw StateError('Invalid native cache candidate.');
        }
        seen[index] = 1;
        oldest.add((index: index, accessedUs: accessedUs));
      }
      return (used: words[0], oldest: oldest);
    } finally {
      malloc.free(rows);
    }
  }

  if (claims + files < 4096) return run();
  return Isolate.run(run, debugName: 'cache-candidates');
}

/// Compatibility for libraries predating conest_cache_candidates_v1.
CacheCandidates? _legacyCandidates(Int64List rows, int claims, int unclaimed) {
  final targets = <int, int>{};
  final access = <int, int>{};
  final held = <int>{};
  final conflict = <int>{};
  final end = claims * 4;
  for (var i = 0; i < end; i += 4) {
    final alias = rows[i], key = rows[i + 1], stamp = rows[i + 2];
    if ((targets[alias] ?? key) != key) conflict.add(alias);
    targets[alias] = key;
    if (rows[i + 3] != 0) held.add(key);
    if ((access[key] ?? stamp) <= stamp) access[key] = stamp;
  }
  for (var i = 0; i < end; i += 4) {
    final alias = rows[i], key = rows[i + 1];
    if (conflict.contains(alias) ||
        (alias != key && access.containsKey(alias))) {
      held.add(alias);
      held.add(key);
    }
  }
  var used = unclaimed;
  final oldest = <({int index, int accessedUs})>[];
  for (var i = end; i < rows.length; i += 4) {
    final name = rows[i], bytes = rows[i + 1], reserved = rows[i + 3] != 0;
    if (name == -1 && (reserved || bytes == 0)) continue;
    used += bytes;
    if (used < 0) return null;
    final key = targets[name] ?? name;
    if (reserved || held.contains(name) || held.contains(key)) continue;
    final time = name == -1 ? rows[i + 2] : access[key];
    if (time != null) {
      oldest.add((index: (i - end) ~/ 4, accessedUs: time));
    }
  }
  oldest.sort((a, b) {
    final order = a.accessedUs.compareTo(b.accessedUs);
    return order == 0 ? a.index.compareTo(b.index) : order;
  });
  return (used: used, oldest: oldest);
}
