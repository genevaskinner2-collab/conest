import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;

export 'conversation_cache_candidates.dart';

enum CacheRetention { keep, evict, pinned, archived, active, partial }

typedef _Native = Int32 Function(Uint8, Int64, Int64, Int64, Int64);
typedef _Plan = int Function(int, int, int, int, int);
typedef _StartupNative = Int32 Function(Uint8, Int64, Int64);
typedef _Startup = int Function(int, int, int);
typedef _Calls = ({_Plan retention, _Startup? startup});
final _calls = _load();
final _plan = _calls?.retention;

_Calls? _load() {
  const startup = 'conest_cache_startup_v1';
  const name = 'conest_cache_retention_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final call = library.lookupFunction<_Native, _Plan>(name, isLeaf: true);
    if (call(0, 0, 3 << 30, 0, 0) != 0 ||
        call(1, 0, 3 << 30, 0, 0) != 1 ||
        call(6, 0, 0, 0, 1) != 2 ||
        call(10, 0, 0, 0, 1) != 3 ||
        call(18, 0, 0, 0, 1) != 4 ||
        call(34, 0, 0, 0, 1) != 5 ||
        call(64, 0, 0, 0, 0) != -1) {
      throw StateError('Cache retention ABI mismatch.');
    }
    final action = library.providesSymbol(startup)
        ? library.lookupFunction<_StartupNative, _Startup>(
            startup,
            isLeaf: true,
          )
        : null;
    if (action != null &&
        (action(0, 0, 0) != 0 ||
            action(7, 0, 0) != 1 ||
            action(1, 0, 0) != 2 ||
            action(65, 1, 1) != 3 ||
            action(128, 0, 0) != -1)) {
      throw StateError('Cache startup ABI mismatch.');
    }
    return (retention: call, startup: action);
  }
  return null;
}

bool get nativeCacheRetentionAvailable => _plan != null;

CacheRetention cacheRetention({
  bool android = false,
  bool manual = false,
  bool pinned = false,
  bool archived = false,
  bool active = false,
  bool incomplete = false,
  Duration age = Duration.zero,
  int used = 0,
  int free = 0,
  int reserve = 0,
}) {
  final native = _plan;
  if (native != null) {
    final flags =
        (android ? 1 : 0) |
        (manual ? 2 : 0) |
        (pinned ? 4 : 0) |
        (archived ? 8 : 0) |
        (active ? 16 : 0) |
        (incomplete ? 32 : 0);
    return CacheRetention.values[native(
      flags,
      age.inMicroseconds,
      used,
      free,
      reserve,
    )];
  }
  if (pinned) return CacheRetention.pinned;
  if (archived) return CacheRetention.archived;
  if (active) return CacheRetention.active;
  if (incomplete) return CacheRetention.partial;
  if (used < 0 || free < 0 || reserve < 0) return CacheRetention.keep;
  final maxAge = android ? const Duration(days: 30) : const Duration(days: 90);
  return manual ||
          age > maxAge ||
          used > ((android ? 2 : 10) << 30) ||
          free < reserve
      ? CacheRetention.evict
      : CacheRetention.keep;
}

enum CacheStartup { keep, verify, inspect, purge }

bool get nativeCacheStartupAvailable => _calls?.startup != null;

CacheStartup cacheStartup({
  required bool managed,
  required bool cache,
  required bool claimed,
  required bool reserved,
  required bool temporary,
  required bool retired,
  required DateTime graceStart,
  DateTime? modified,
}) {
  final startup = _calls?.startup;
  if (startup != null) {
    final flags =
        (managed ? 1 : 0) |
        (cache ? 2 : 0) |
        (claimed ? 4 : 0) |
        (reserved ? 8 : 0) |
        (temporary ? 16 : 0) |
        (retired ? 32 : 0) |
        (modified != null ? 64 : 0);
    return CacheStartup.values[startup(
      flags,
      modified?.microsecondsSinceEpoch ?? 0,
      graceStart.microsecondsSinceEpoch,
    )];
  }
  if (!managed) return CacheStartup.keep;
  if (claimed) {
    return cache && !temporary ? CacheStartup.verify : CacheStartup.keep;
  }
  if (reserved) return CacheStartup.keep;
  if (modified == null) return CacheStartup.inspect;
  return temporary || retired || !modified.isAfter(graceStart)
      ? CacheStartup.purge
      : CacheStartup.keep;
}
