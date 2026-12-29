import 'dart:io';
import 'package:conest/src/conversation_heartbeat_plan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('heartbeat policy uses the installed ABI when available', () {
    final expected = Platform.environment['CONEST_HEARTBEAT_NATIVE'];
    if (expected != null) expect(nativeHeartbeatAvailable, expected == '1');
  });
  test('diagnostics never bypass retired peers or duplicate probes', () {
    for (var flags = 0; flags < 512; flags++) {
      bool has(int bit) => (flags & bit) != 0;
      final policy = HeartbeatPlan(
        cold: has(1),
        android: has(2),
        foreground: has(4),
        runtime: has(8),
        calls: has(16),
      );
      final automatic = !has(1) && (!has(2) || has(4 | 8 | 16));
      expect(policy.automatic, automatic);
      for (final success in [null, -1, 90, 91]) {
        for (final attempt in [null, 89, 90]) {
          final due = policy.due(
            sendable: has(32),
            busy: has(64),
            force: has(128),
            resume: has(256),
            interval: 90,
            success: success,
            attempt: attempt,
          );
          final permitted = has(32) && !has(64);
          final recent =
              attempt != null && attempt < 90 ||
              success != null && success <= (has(256) ? 90 : 89);
          expect(due, permitted && (has(128) || automatic && !recent));
        }
      }
    }
  });
  test('only authenticated signals and round trips affect visibility', () {
    final online = kOnlineReachabilityWindow.inMicroseconds;
    final seen = kSeenRecentlyReachabilityWindow.inMicroseconds;
    final known = kKnownReachabilityWindow.inMicroseconds;
    expect(peerPresence(success: null, signal: null), PeerPresence.unknown);
    expect(
      peerPresence(success: null, signal: seen),
      PeerPresence.seenRecently,
    );
    expect(peerPresence(success: online, signal: 0), PeerPresence.online);
    expect(
      peerPresence(success: online + 1, signal: seen),
      PeerPresence.seenRecently,
    );
    expect(peerPresence(success: known, signal: seen + 1), PeerPresence.known);
    expect(
      peerPresence(success: known + 1, signal: seen + 1),
      PeerPresence.unknown,
    );
  });
  test(
    'unknown digests back off while capability changes bypass stale carrier hints',
    () {
      const minute = Duration.microsecondsPerMinute;
      for (var flags = 0; flags < 32; flags++) {
        bool has(int bit) => (flags & bit) != 0;
        for (final age in [
          null,
          -1,
          minute * 10 - 1,
          minute * 10,
          minute * 360 - 1,
          minute * 360,
        ]) {
          final action = profileRefresh(
            sendable: has(1),
            carrier: has(2),
            superseded: has(4),
            capabilities: has(8),
            repeated: has(16),
            age: age,
          );
          final allowed =
              has(1) && (age == null || age >= minute * (has(16) ? 360 : 10));
          final expected = !allowed
              ? ProfileRefresh.skip
              : has(8)
              ? ProfileRefresh.capabilities
              : has(2) && !has(4)
              ? ProfileRefresh.carriers
              : ProfileRefresh.skip;
          expect(action, expected);
        }
      }
    },
  );
}
