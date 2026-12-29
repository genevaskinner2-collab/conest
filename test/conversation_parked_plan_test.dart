import 'dart:io';
import 'package:conest/src/conversation_parked_plan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('parked capacity and attempt boundaries are inclusive', () {
    final native = Platform.environment['CONEST_PARKED_NATIVE'];
    if (native != null) expect(nativeParkedAdmissionAvailable, native == '1');
    for (final bytes in [0, 1, 65536, 65537, 0x7fffffffffffffff]) {
      for (final attempts in [-1, 0, 2, 3]) {
        for (final age in [-1, 86399999999, 86400000000]) {
          for (final sender in [0, 196608, 196609, 262144]) {
            for (final total in [262144, 2031616, 2031617, 2097152]) {
              final decision = parkedAction(
                bytes,
                Duration(microseconds: age),
                attempts,
                senderBytes: sender,
                totalBytes: total,
              );
              final expected =
                  ![1, 65536].contains(bytes) ||
                      ![0, 2].contains(attempts) ||
                      age == 86400000000
                  ? ParkedAction.retire
                  : bytes > 262144 - sender
                  ? ParkedAction.senderFull
                  : bytes > 2097152 - total
                  ? ParkedAction.queueFull
                  : ParkedAction.retain;
              expect(decision, expected);
            }
          }
        }
      }
    }
  });
  test('inconsistent parked totals never admit a row', () {
    for (final (sender, total) in [
      (-1, 0),
      (1, 0),
      (0, 2097153),
      (262145, 262145),
    ]) {
      var rejected = false;
      try {
        parkedAction(
          1,
          Duration.zero,
          0,
          senderBytes: sender,
          totalBytes: total,
        );
      } on StateError {
        rejected = true;
      }
      expect(rejected, isTrue);
    }
  });
}
