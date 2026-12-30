import 'dart:io';

import 'package:conest/src/net/poll_policy.dart';
import 'package:conest/src/relay_v2/subscription_backoff.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('rapid empty replies belong to one selected endpoint', () {
    final required = Platform.environment['CONEST_RELAY_RETRY_NATIVE'];
    if (required != null) expect(nativeRelayRetryAvailable, required == '1');
    final first = Object();
    final second = Object();
    final backoff = RelayPollBackoff();
    const instant = Duration(microseconds: 999999);
    for (final seconds in [1, 2, 4, 8, 10, 10, 10]) {
      expect(backoff.empty(first, instant), Duration(seconds: seconds));
    }
    expect(backoff.empty(second, instant).inSeconds, 1);
    expect(backoff.empty(second, instant).inSeconds, 2);
    expect(backoff.empty(first, instant).inSeconds, 1);
    expect(backoff.empty(first, const Duration(seconds: 1)), Duration.zero);
    expect(backoff.empty(first, instant).inSeconds, 1);
    backoff.reset();
    expect(backoff.empty(first, instant).inSeconds, 1);
    expect(RelayPollBackoff.waitForCount(-7).inSeconds, 1);
    expect(RelayPollBackoff.waitForCount(10000000).inSeconds, 10);
  });

  test('a contended lease cannot reset slow-consumer pressure', () {
    final backoff = SubscriptionBackoff();
    for (final seconds in [2, 4, 8, 16, 32, 60, 60, 60]) {
      expect(backoff.cutOff('one'), Duration(seconds: seconds));
      backoff.delivered('one', acknowledged: false);
      backoff.delivered('other', acknowledged: true);
    }
    expect(backoff.cutOff('other').inSeconds, 2);
    backoff.delivered('one', acknowledged: true);
    expect(backoff.cutOff('one').inSeconds, 2);
    expect(backoff.cutOff('other').inSeconds, 4);
    backoff.clear();
    expect(backoff.cutOff('other').inSeconds, 2);
  });

  test('streaks stop growing and a real wait clears every empty streak', () {
    for (var prior = 0; prior <= 6; prior++) {
      for (final us in [0, 1, 999999, 1000000, 25000000]) {
        final next = relayRetry(RelayFeedback.empty, prior, elapsedUs: us);
        final seconds = us >= 1000000 ? 0 : [1, 2, 4, 8, 10, 10, 10][prior];
        expect(next.wait, Duration(seconds: seconds));
        expect(next.streak, seconds == 0 ? 0 : (prior + 1).clamp(1, 5));
      }
      final next = relayRetry(RelayFeedback.slowConsumer, prior);
      expect(next.wait.inSeconds, [2, 4, 8, 16, 32, 60, 60][prior]);
      expect(next.streak, (prior + 1).clamp(1, 6));
      expect(relayRetry(RelayFeedback.outstandingLease, prior), (
        streak: prior,
        wait: Duration.zero,
      ));
      expect(relayRetry(RelayFeedback.acknowledged, prior), (
        streak: 0,
        wait: Duration.zero,
      ));
    }
  });

  test('polling follows transfer delivery and background permissions', () {
    final native = Platform.environment['CONEST_POLL_NATIVE'];
    if (native != null) expect(nativePollPolicyAvailable, native == '1');
    for (final factor in [1, 2, 6, 8]) {
      for (final traffic in PollTraffic.values) {
        for (var flags = 0; flags < 64; flags++) {
          final foreground = flags & 1 != 0;
          final busy = flags & 2 != 0;
          final android = flags & 4 != 0;
          final background = flags & 8 != 0;
          final cold = flags & 16 != 0;
          final pending = flags & 32 != 0;
          final decision = pollCadence(
            foreground: foreground,
            busy: busy,
            android: android,
            backgroundAllowed: background,
            cold: cold,
            receiptDue: pending,
            factor: factor,
            traffic: traffic,
          );
          final seconds = foreground
              ? (busy ? 60 : 180)
              : (android ? 600 : 180) * factor;
          expect(decision.heartbeat, Duration(seconds: seconds));
          if (cold) {
            expect(decision.poll, isNull);
          } else if (traffic != PollTraffic.quiet) {
            expect(
              decision.poll?.inMilliseconds,
              traffic == PollTraffic.pushed ? 5000 : 250,
            );
          } else if (foreground) {
            expect(decision.poll?.inSeconds, busy ? 5 : 15);
          } else if (android) {
            expect(decision.poll?.inSeconds, background ? 30 * factor : null);
          } else {
            expect(decision.poll?.inSeconds, pending ? 5 : 15 * factor);
          }
        }
      }
    }
  });

  test('timeouts expand and recover independently for each relay', () {
    final timing = RelayTiming();
    expect(timing.timeout('a').inSeconds, 4);
    timing.timedOut('a');
    expect(timing.timeout('a').inSeconds, 12);
    timing.timedOut('a');
    expect(timing.timeout('a').inSeconds, 15);
    expect(timing.timeout('b').inSeconds, 4);
    timing.elapsed('b', const Duration(seconds: 2));
    expect(timing.timeout('b').inSeconds, 6);
    timing.elapsed('b', const Duration(milliseconds: 500));
    expect(timing.timeout('b').inSeconds, 4);
    timing.clear();
    expect(timing.timeout('a').inSeconds, 4);
  });
}
