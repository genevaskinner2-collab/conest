import 'dart:ffi';

import '../native_library.dart';
import 'hybrid_clock.dart';

typedef _Next = int Function(int, int, int, int, int);
typedef _Merge = int Function(int, int, int, int, int, int);
typedef _Backend = ({_Next next, _Merge merge, _Merge? projection});

_Backend? _loadSettings() {
  const local = 'conest_settings_next_v1';
  const remote = 'conest_settings_merge_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(local) || !library.providesSymbol(remote)) {
      return null;
    }
    final next = library
        .lookupFunction<
          Int64 Function(Int64, Int64, Int64, Int64, Int64),
          _Next
        >(local, isLeaf: true);
    final merge = library
        .lookupFunction<
          Int64 Function(Int64, Int64, Int64, Int64, Int64, Int64),
          _Merge
        >(remote, isLeaf: true);
    if (next(5, 300006, -1, 300006, -1) != 300007 ||
        next(5, 300006, -1, -1, -1) != 5 ||
        merge(23060, 23060, 23, -1, 24, 1) != 1 ||
        merge(23061, 23060, 23, -1, 24, 1) != 3 ||
        merge(0, -1, 0, 0, 0, 8) != -1) {
      throw StateError('Settings clock ABI mismatch');
    }
    const projectionName = 'conest_settings_projection_v1';
    final projection = library.providesSymbol(projectionName)
        ? library.lookupFunction<
            Int64 Function(Int64, Int64, Int64, Int64, Int64, Int64),
            _Merge
          >(projectionName, isLeaf: true)
        : null;
    if (projection != null &&
        (projection(2000, 3000, 2, 3, 2, 63) != 5 ||
            projection(2000, 3000, 2, 3, 2, 31) != 1 ||
            projection(2001, 2001, -1, -1, -1, 7) != 7 ||
            projection(2001, 2001, -1, -1, -1, 71) != 0 ||
            projection(0, -1, 0, 0, 0, 128) != -1)) {
      throw StateError('Settings projection ABI mismatch');
    }
    return (next: next, merge: merge, projection: projection);
  }
  return null;
}

/// Exactly the preferences shared by the legacy bundle. Only scalar
/// timestamps and tie ordering cross the native boundary.
abstract final class SettingsCore {
  static const downloads = 'autoDownloadPreset';
  static const reserve = 'storageReserveEnabled';
  static const limit = 'irohTransferLimitEnabled';
  static const keys = [downloads, reserve, limit];

  static final _backend = _loadSettings();
  static bool get isNative => _backend != null;

  static bool get nativeProjection => _backend?.projection != null;

  /// Limit an existing local offer to fields still attributable to its
  /// original author and revision. Never advance the edit on reconnect.
  static int projection({
    required DateTime offered,
    required String deviceId,
    required DateTime? last,
    required Map<String, String> clocks,
    required int unchanged,
    required bool renew,
  }) {
    final at = offered.microsecondsSinceEpoch;
    final bundle = last?.microsecondsSinceEpoch;
    if (deviceId.isEmpty ||
        deviceId.length > 160 ||
        unchanged < 1 ||
        unchanged > 7 ||
        at < 0 ||
        (bundle != null && bundle < 0)) {
      return 0;
    }
    final fields = [for (final key in keys) HybridClock.parse(clocks[key])];
    final absent = fields.every((stamp) => stamp == null);
    // A corrupted clock is not evidence that the vault predates clocks.
    if (absent && keys.any(clocks.containsKey)) return 0;
    var mine = 0;
    for (var i = 0; i < fields.length; i++) {
      if (fields[i]?.deviceId == deviceId) mine |= 1 << i;
    }
    final project = _backend?.projection;
    if (project != null) {
      final code = project(
        at,
        bundle ?? -1,
        fields[0]?.milliseconds ?? -1,
        fields[1]?.milliseconds ?? -1,
        fields[2]?.milliseconds ?? -1,
        unchanged | (mine << 3) | (renew ? 64 : 0),
      );
      return code < 0 || code & ~unchanged != 0 ? 0 : code;
    }
    if (!renew && absent && at == bundle) return unchanged;
    var mask = 0;
    for (var i = 0; i < fields.length; i++) {
      if (fields[i]?.milliseconds == offered.millisecondsSinceEpoch &&
          offered.microsecond == 0) {
        mask |= unchanged & mine & (1 << i);
      }
    }
    return mask;
  }

  static HybridClock next({
    required int now,
    required String deviceId,
    required DateTime? last,
    required Map<String, String> clocks,
  }) {
    final previous = last?.millisecondsSinceEpoch;
    final fields = [for (final key in keys) HybridClock.parse(clocks[key])];
    final native = _backend;
    if (native != null) {
      final time = native.next(
        now,
        previous != null && previous >= 0 ? previous : -1,
        fields[0]?.milliseconds ?? -1,
        fields[1]?.milliseconds ?? -1,
        fields[2]?.milliseconds ?? -1,
      );
      if (time < 0 || time < now) {
        throw StateError('Cannot advance the shared settings clock');
      }
      return HybridClock.next(nowMilliseconds: time, deviceId: deviceId);
    }
    // Older native libraries have no settings entry points.
    var seen = HybridClock.fromPeer(
      milliseconds: previous,
      deviceId: deviceId,
      nowMilliseconds: now,
    );
    for (final clock in fields) {
      if (clock == null ||
          (seen != null && clock.milliseconds <= seen.milliseconds)) {
        continue;
      }
      if (clock.milliseconds > now + HybridClock.maxAhead.inMilliseconds &&
          (clock.milliseconds != previous || !clock.canAdvance)) {
        continue;
      }
      seen = clock;
    }
    return HybridClock.next(
      nowMilliseconds: now,
      deviceId: deviceId,
      lastSeen: seen,
    );
  }

  /// Call only after authentication. The writer is the linked device,
  /// never a field from the wire. Retain the precision of legacy stamps.
  static int winningMask({
    required DateTime offered,
    required String writer,
    required int now,
    required DateTime? last,
    required Map<String, String> clocks,
  }) {
    final remote = HybridClock.fromPeer(
      milliseconds: offered.millisecondsSinceEpoch,
      deviceId: writer,
      nowMilliseconds: now,
    );
    if (remote == null || offered.microsecondsSinceEpoch < 0) return 0;
    final native = _backend;
    final fields = [for (final key in keys) HybridClock.parse(clocks[key])];
    if (native == null) {
      var wins = 0;
      for (var i = 0; i < fields.length; i++) {
        final field = fields[i];
        if (field == null
            ? last == null || offered.isAfter(last)
            : remote.isAfter(field)) {
          wins |= 1 << i;
        }
      }
      return wins;
    }
    var later = 0;
    for (var i = 0; i < fields.length; i++) {
      final field = fields[i];
      if (field != null && writer.compareTo(field.deviceId) > 0) {
        later |= 1 << i;
      }
    }
    final previous = last?.microsecondsSinceEpoch;
    final mask = native.merge(
      offered.microsecondsSinceEpoch,
      previous != null && previous >= 0 ? previous : -1,
      fields[0]?.milliseconds ?? -1,
      fields[1]?.milliseconds ?? -1,
      fields[2]?.milliseconds ?? -1,
      later,
    );
    if (mask < 0 || mask > 7) throw StateError('Invalid shared settings mask');
    return mask;
  }
}
