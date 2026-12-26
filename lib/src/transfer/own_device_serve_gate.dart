import 'own_device_sync_policy.dart';

/// Whether something noted at [at] still counts at [now] for [lifetime]. A
/// time ahead of [now] (a clock that was set back) does not count: it would
/// otherwise never run out.
bool isFresh(DateTime at, DateTime now, Duration lifetime) {
  final age = now.difference(at);
  return !age.isNegative && age <= lifetime;
}

/// A shared pacing budget across all routes to each authorized own device.
///
/// The caller checks authority and block bounds before admission and checks
/// authority again after waiting. Refused requests spend nothing. Only the
/// most recently active devices retain pacing state.
class OwnDeviceServeGate {
  OwnDeviceServeGate({
    DateTime Function()? now,
    this.maxDevices = 16,
    this.maxWait = const Duration(minutes: 3),
  }) : _now = now ?? DateTime.now {
    if (maxDevices < 1) throw RangeError.value(maxDevices, 'maxDevices');
    if (maxWait.isNegative) throw ArgumentError.value(maxWait, 'maxWait');
  }

  final DateTime Function() _now;
  final int maxDevices;
  final Duration maxWait;
  final Map<String, DateTime> _freeAt = {};
  DateTime? _lastNow;

  int get length => _freeAt.length;

  DateTime? busyUntil(String deviceId) => _freeAt[deviceId];

  DateTime _readClock() {
    final now = _now();
    final seen = _lastNow;
    if (seen != null && now.isBefore(seen)) _freeAt.clear();
    _lastNow = now;
    return now;
  }

  static Duration? _cost(int bytes, int rate) {
    // Keep microseconds exactly representable even on web targets.
    final micros = bytes * 1e6 / rate;
    if (micros > 9007199254740991) return null;
    return Duration(microseconds: micros.ceil());
  }

  /// Returns the delay before sending one block, or null to refuse it.
  Duration? admit(String deviceId, int bytes, SyncPermission permission) {
    if (!permission.allowed || bytes <= 0 || deviceId.isEmpty) return null;
    final rate = permission.bytesPerSecond;
    if (rate == null) return Duration.zero;
    if (rate <= 0) return null;
    final now = _readClock();
    final busyUntil = _freeAt[deviceId];
    final start = busyUntil != null && busyUntil.isAfter(now) ? busyUntil : now;
    final wait = start.difference(now);
    if (wait > maxWait) return null;
    final cost = _cost(bytes, rate);
    if (cost == null) return null;
    final end = start.add(cost);
    _freeAt.remove(deviceId);
    _freeAt[deviceId] = end;
    if (_freeAt.length > maxDevices) _freeAt.remove(_freeAt.keys.first);
    return wait;
  }

  /// Return the exact [busyUntil] object captured on admission. Only the
  /// last turn can be unwound without moving a later scheduled block.
  void refund(
    String deviceId,
    int bytes,
    SyncPermission permission, {
    required DateTime? reservedUntil,
  }) {
    final rate = permission.bytesPerSecond;
    if (!permission.allowed || bytes <= 0 || rate == null || rate <= 0) return;
    final now = _readClock();
    final busyUntil = _freeAt[deviceId];
    if (busyUntil == null || !identical(busyUntil, reservedUntil)) return;
    final cost = _cost(bytes, rate);
    if (cost == null) return;
    final back = busyUntil.subtract(cost);
    _freeAt[deviceId] = back.isBefore(now) ? now : back;
  }

  void forget(String deviceId) => _freeAt.remove(deviceId);

  void clear() {
    _freeAt.clear();
    _lastNow = null;
  }
}
