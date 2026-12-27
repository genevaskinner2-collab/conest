/// Orders updates to one shared setting by time, then by device ID.
/// A local write advances past the last observed update even if the device
/// clock runs slow. Callers must authenticate peers before comparing edits.
class HybridClock implements Comparable<HybridClock> {
  const HybridClock(this.milliseconds, this.deviceId);

  final int milliseconds;
  final String deviceId;

  /// Reject remote timestamps beyond this skew instead of clamping them.
  static const Duration maxAhead = Duration(minutes: 5);

  static const int _maxDeviceIdLength = 160;

  // Dart DateTime supports up to 100 million days from the epoch.
  static const int _maxMillis = 100000000 * Duration.millisecondsPerDay;

  /// Whether a later millisecond still fits in a Dart DateTime.
  bool get canAdvance => milliseconds < _maxMillis;

  /// Create a local write strictly after [lastSeen].
  factory HybridClock.next({
    required int nowMilliseconds,
    required String deviceId,
    HybridClock? lastSeen,
  }) {
    if (deviceId.isEmpty || deviceId.length > _maxDeviceIdLength) {
      throw ArgumentError.value(deviceId, 'deviceId');
    }
    if (nowMilliseconds < 0 || nowMilliseconds > _maxMillis) {
      throw RangeError.value(nowMilliseconds, 'nowMilliseconds');
    }
    if (lastSeen != null && !lastSeen.canAdvance) {
      throw StateError('Cannot advance past the last representable time');
    }
    final after = lastSeen == null ? 0 : lastSeen.milliseconds + 1;
    return HybridClock(
      nowMilliseconds > after ? nowMilliseconds : after,
      deviceId,
    );
  }

  /// `milliseconds|deviceId`.
  String encode() => '$milliseconds|$deviceId';

  /// Null for anything that is not an encoded clock.
  static HybridClock? parse(Object? text) {
    if (text is! String || text.length > 200) return null;
    final cut = text.indexOf('|');
    if (cut <= 0 || cut == text.length - 1) return null;
    final id = text.substring(cut + 1);
    if (id.length > _maxDeviceIdLength) return null;
    final raw = text.substring(0, cut);
    final milliseconds = int.tryParse(raw, radix: 10);
    if (milliseconds == null ||
        milliseconds < 0 ||
        milliseconds.toString() != raw ||
        milliseconds > _maxMillis) {
      return null;
    }
    return HybridClock(milliseconds, id);
  }

  /// Reject malformed or implausibly future-dated peer updates.
  static HybridClock? fromPeer({
    required Object? milliseconds,
    required Object? deviceId,
    required int nowMilliseconds,
  }) {
    if (milliseconds is! int ||
        milliseconds < 0 ||
        milliseconds > _maxMillis ||
        deviceId is! String ||
        deviceId.isEmpty ||
        deviceId.length > _maxDeviceIdLength ||
        milliseconds > nowMilliseconds + maxAhead.inMilliseconds) {
      return null;
    }
    return HybridClock(milliseconds, deviceId);
  }

  @override
  int compareTo(HybridClock other) {
    final byTime = milliseconds.compareTo(other.milliseconds);
    return byTime != 0 ? byTime : deviceId.compareTo(other.deviceId);
  }

  bool isAfter(HybridClock other) => compareTo(other) > 0;

  @override
  bool operator ==(Object other) =>
      other is HybridClock &&
      other.milliseconds == milliseconds &&
      other.deviceId == deviceId;

  @override
  int get hashCode => Object.hash(milliseconds, deviceId);

  @override
  String toString() => encode();
}
