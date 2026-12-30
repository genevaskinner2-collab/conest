import '../net/poll_policy.dart';

/// How long to wait before resubscribing after a subscription was cut off
/// for being slow: 2 s, doubling to a minute, back to 2 s only after a
/// batch with envelopes was processed and acknowledged (an empty "in
/// place" batch or a heartbeat proves nothing).
class SubscriptionBackoff {
  final Map<String, int> _cutOffs = {};

  /// Notes one more cut-off for [route] and returns how long to wait.
  Duration cutOff(String route) {
    if (_cutOffs.length >= 64 && !_cutOffs.containsKey(route)) {
      _cutOffs.remove(_cutOffs.keys.first);
    }
    final decision = relayRetry(
      RelayFeedback.slowConsumer,
      _cutOffs[route] ?? 0,
    );
    _cutOffs[route] = decision.streak;
    return decision.wait;
  }

  /// A contended or unacknowledged lease is still outstanding. It does
  /// not demonstrate that this device can keep up with the producer.
  void delivered(String route, {bool acknowledged = true}) {
    final previous = _cutOffs[route];
    if (previous == null) return;
    final decision = relayRetry(
      acknowledged
          ? RelayFeedback.acknowledged
          : RelayFeedback.outstandingLease,
      previous,
    );
    if (decision.streak == 0) _cutOffs.remove(route);
  }

  void clear() => _cutOffs.clear();
}
