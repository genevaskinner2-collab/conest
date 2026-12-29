import 'dart:io';
import 'package:conest/src/net/poll_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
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
