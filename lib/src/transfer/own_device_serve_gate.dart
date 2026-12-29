import '../sync/policy_core.dart';
import 'own_device_sync_policy.dart';

/// Whether something noted at [at] still counts at [now] for [lifetime]. A
/// time ahead of [now] (a clock that was set back) does not count: it would
/// otherwise never run out.
bool isFresh(DateTime at, DateTime now, Duration lifetime) {
  final age = now.difference(at);
  return !age.isNegative && age <= lifetime;
}

/// One paid reservation keeps only the two boundary identities. Returning
/// adjacent deferred blocks can unwind a suffix without keeping a journal.
final class OwnServeReservation {
  OwnServeReservation._(this.delay, this._start, this._end);
  final Duration delay;
  final DateTime? _start;
  DateTime? _end;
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
  Duration? admit(String deviceId, int bytes, SyncPermission permission) =>
      reserve(deviceId, bytes, permission)?.delay;

  OwnServeReservation? reserve(
    String deviceId,
    int bytes,
    SyncPermission permission,
  ) {
    if (!permission.allowed || bytes <= 0 || deviceId.isEmpty) return null;
    final rate = permission.bytesPerSecond;
    if (rate == null) {
      return OwnServeReservation._(Duration.zero, null, null);
    }
    if (rate <= 0) return null;
    final now = _readClock();
    final prior = _freeAt[deviceId];
    final previous = prior?.end;
    final busy = _busy(previous, now);
    final next = SyncPolicyCore.pacedMicros(
      busy,
      bytes,
      rate,
      maxWait.inMicroseconds,
    );
    if (next == null ||
        now.microsecondsSinceEpoch > 8640000000000000000 - next) {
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
    return OwnServeReservation._(
      Duration(microseconds: busy),
      busy > 0 ? previous : null,
      end,
    );
  }

  /// Pass the original [reservation], or the exact [busyUntil] object as
  /// [reservedUntil] for a single admission. Only the last turn can be
  /// unwound without moving a later scheduled block.
  void refund(
    String deviceId,
    int bytes,
    SyncPermission permission, {
    DateTime? reservedUntil,
    OwnServeReservation? reservation,
  }) {
    final rate = permission.bytesPerSecond;
    if (!permission.allowed || bytes <= 0 || rate == null || rate <= 0) return;
    final slot = _freeAt[deviceId];
    final end = reservation == null ? reservedUntil : reservation._end;
    // Spend this cancellation even when too late to move the boundary.
    // A later unwind must not revive an already cancelled reservation.
    if (reservation != null) reservation._end = null;
    if (slot == null || !identical(slot.end, end)) return;
    // A stale or reentrant refund must never reset other devices' pacing.
    // Only a new admission can restart a clock that moved backwards.
    final now = _now();
    if (!identical(slot, _freeAt[deviceId]) ||
        !identical(slot.end, end) ||
        (_lastNow != null && now.isBefore(_lastNow!))) {
      return;
    }
    final next = SyncPolicyCore.pacedMicros(
      _busy(slot.end, now),
      bytes,
      rate,
      maxWait.inMicroseconds,
      refund: true,
    );
    if (next != null) {
      _lastNow = now;
      final previous = reservation?._start;
      slot.end =
          previous != null &&
              next > 0 &&
              previous.microsecondsSinceEpoch - now.microsecondsSinceEpoch ==
                  next
          ? previous
          : now.add(Duration(microseconds: next));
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
