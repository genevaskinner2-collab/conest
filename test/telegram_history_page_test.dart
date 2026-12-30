import 'dart:io';

import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final mode =
      Platform.environment['CONEST_TELEGRAM_HISTORY_PAGE_NATIVE'] ??
      Platform.environment['CONEST_TELEGRAM_NATIVE'];
  setUpAll(() {
    if (mode != null) expect(TelegramPolicy.nativeHistoryPage, mode == '1');
  });

  ({TelegramSelection window, bool valid})? plan(
    List<int> page, {
    List<int> cache = const [8, 10],
    int requested = 50,
    bool refresh = false,
  }) => TelegramPolicy.historyPage(
    [...cache, ...page],
    cached: cache.length,
    requested: requested,
    refresh: refresh,
  );

  test('M30 exhaustion requires an older page with room after its anchor', () {
    expect(plan([], cache: [])!.window.positions, isEmpty);
    expect(plan([])!.window.positions, isEmpty);
    expect(plan([8], requested: 2)!.window.positions, isEmpty);
    expect(plan([8], requested: 1), isNull);
    expect(plan([], refresh: true), isNull);
    for (final bad in [
      [8, 8],
      [10, 8],
      [0, 8],
      [8, 0],
      [1 << 53],
      [-1],
    ]) {
      expect(plan(bad), isNull, reason: '$bad');
    }
    expect(plan([8, 7], requested: 1), isNull);
    expect(plan([8], requested: 101), isNull);
    expect(plan([8], requested: 0), isNull);
    expect(plan([8], cache: [9, 8]), isNull);
  });

  test(
    'M30 overlap can fill gaps without certifying a read or replacing cached rows',
    () {
      final partial = plan([8, 10, 9, 9, 0, 7])!;
      expect(partial.valid, isFalse);
      expect(partial.window.positions, [7, 0, 5, 1]);
      expect(partial.window.more, isFalse);
      expect(plan([0, 8, 4])!.window.positions, [4, 0, 1]);
      final edited = plan([10, 8], refresh: true)!;
      expect(edited.valid, isTrue);
      expect(edited.window.positions, [3, 2]);
      final duplicate = plan([10, 10, 8], refresh: true)!;
      expect(duplicate.valid, isFalse);
      expect(duplicate.window.positions, [4, 3]);
      final invalid = plan([1 << 53, 7], refresh: true)!;
      expect(invalid.valid, isFalse);
      expect(invalid.window.positions, [3, 0, 1]);
    },
  );

  test(
    'M30 exact page caps retain the nearest older IDs across both cursor forms',
    () {
      const capacity = maxTelegramMessagesPerChat;
      for (final includeAnchor in [false, true]) {
        final page = [if (includeAnchor) 100, for (var i = 99; i > 0; i--) i];
        for (final count in [1, 200, 300, 301, 302, 399, capacity]) {
          final cache = [for (var i = 100; i < 100 + count; i++) i];
          final all = [...cache, ...page];
          final result = plan(page, cache: cache, requested: 100)!;
          final retained = (capacity - count).clamp(0, 99);
          expect(result.valid, isTrue);
          expect(result.window.more, retained < 99);
          expect(result.window.positions[retained], 0);
          expect(result.window.positions.map((i) => all[i]), [
            for (var i = 100 - retained; i < 100 + count; i++) i,
          ]);
        }
      }
    },
  );
}
