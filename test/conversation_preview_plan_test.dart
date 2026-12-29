import 'dart:io';
import 'package:conest/src/conversation_preview_plan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('link preview policy uses the installed ABI when available', () {
    final expected = Platform.environment['CONEST_PREVIEW_NATIVE'];
    if (expected != null) expect(nativePreviewAvailable, expected == '1');
  });
  test(
    'redirects belong to the sender and large receiver pictures are omitted',
    () {
      for (var flags = 0; flags < 64; flags++) {
        bool has(int bit) => flags & bit == bit;
        for (final bytes in [null, 0, 16384, 16385]) {
          final action = attachedPreview(
            current: has(1),
            enabled: has(2),
            sending: has(4),
            attach: has(8),
            link: has(16),
            same: has(32),
            imageBytes: bytes,
          );
          final allowed = has(19) && (has(4) ? has(8) : has(32));
          final wanted = !allowed
              ? AttachedPreview.omit
              : bytes == null || !has(4) && bytes > 16384
              ? AttachedPreview.text
              : AttachedPreview.thumbnail;
          expect(action, wanted);
        }
      }
    },
  );
  test('a full queue can join or reuse a preview but cannot start another', () {
    final week = const Duration(days: 7).inMicroseconds;
    final hour = const Duration(hours: 1).inMicroseconds;
    for (final current in [false, true]) {
      for (final loading in [false, true]) {
        for (final age in [null, week, week + 1]) {
          for (final failure in [null, -1, 0, hour - 1, hour]) {
            for (final count in [0, 199, 200]) {
              final plan = previewRequest(
                active: current,
                age: age,
                failedAge: failure,
                loading: loading,
                outstanding: count,
              );
              final expected = switch (current) {
                false => PreviewRequest.skip,
                true when age == week => PreviewRequest.cached,
                true when failure != null && failure >= 0 && failure < hour =>
                  PreviewRequest.skip,
                true when loading => PreviewRequest.join,
                true when count >= 200 => PreviewRequest.skip,
                _ => PreviewRequest.start,
              };
              expect(plan, expected);
            }
          }
        }
      }
    }
  });
}
