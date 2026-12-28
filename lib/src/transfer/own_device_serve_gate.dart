import '../sync/policy_core.dart';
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
  final Map<String, _ServeSlot> _freeAt = {};
  int _admissions = 0;
  DateTime? _lastNow;

  int get length => _freeAt.length;

  DateTime? busyUntil(String deviceId) => _freeAt[deviceId]?.end;

  DateTime _readClock() {
    final now = _now();
    final seen = _lastNow;
    if (seen != null && now.isBefore(seen)) _freeAt.clear();
    _lastNow = now;
    return now;
  }

  int _busy(DateTime? end, DateTime now) {
    if (end == null) return 0;
    final remaining = end.microsecondsSinceEpoch - now.microsecondsSinceEpoch;
    return remaining > 0 ? remaining : 0;
  }

  /// Returns the delay before sending one block, or null to refuse it.
  Duration? admit(String deviceId, int bytes, SyncPermission permission) {
    if (!permission.allowed || bytes <= 0 || deviceId.isEmpty) return null;
    final rate = permission.bytesPerSecond;
    if (rate == null) return Duration.zero;
    if (rate <= 0) return null;
    final now = _readClock();
    final prior = _freeAt[deviceId];
    final busy = _busy(prior?.end, now);
    final next = SyncPolicyCore.pacedMicros(
      busy,
      bytes,
      rate,
      maxWait.inMicroseconds,
    );
    if (next == null || now.microsecondsSinceEpoch > 8640000000000000000 - next) {
      return null;
    }
    final end = now.add(Duration(microseconds: next));
    // Update the existing slot in place. Only search for the oldest
    // admission when adding a new device to a full table.
    if (prior != null) {
      prior.end = end;
      prior.order = ++_admissions;
    } else {
      if (_freeAt.length >= maxDevices) {
        final oldest = _freeAt.entries.reduce(
          (a, b) => a.value.order < b.value.order ? a : b,
        );
        _freeAt.remove(oldest.key);
      }
      _freeAt[deviceId] = _ServeSlot(end, ++_admissions);
    }
    return Duration(microseconds: busy);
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
    final slot = _freeAt[deviceId];
    if (slot == null || !identical(slot.end, reservedUntil)) return;
    final next = SyncPolicyCore.pacedMicros(
      _busy(slot.end, now),
      bytes,
      rate,
      maxWait.inMicroseconds,
      refund: true,
    );
    if (next != null) {
      slot.end = now.add(Duration(microseconds: next));
    }
  }

  void forget(String deviceId) => _freeAt.remove(deviceId);

  void clear() {
    _freeAt.clear();
    _lastNow = null;
    _admissions = 0;
  }
}

final class _ServeSlot {
  _ServeSlot(this.end, this.order);
  DateTime end;
  int order;
}
