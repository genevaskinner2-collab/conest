import 'package:conest/src/group_history_pages.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('M29 older pages keep retry cursors until catch-up brings history', () {
    final session = Object();
    final owner = (session, 'group-1', 1, null);
    final pages = GroupHistoryPages();
    final first = pages.start(owner)!;
    expect(first.before, isNull);
    expect(pages.start(owner), isNull);
    expect(pages.finish(first, owner, next: 'old'), isTrue);
    final failed = pages.start(owner)!;
    expect(failed.before, 'old');
    expect(pages.finish(failed, owner, next: null, failed: true), isTrue);
    final retry = pages.start(owner)!;
    expect(retry.before, 'old');
    expect(pages.finish(retry, owner, next: null), isTrue);
    expect(pages.exhausted, isTrue);
    pages.bind((session, 'group-1', 1, null));
    expect(pages.start(owner), isNull);
    final resumed = (session, 'group-1', 1, Object());
    pages.bind(resumed);
    expect(pages.exhausted, isFalse);
    expect(pages.start(resumed)!.before, isNull);
    expect(pages.current(retry, resumed), isFalse);
  });

  test('M29 the same group after switching profiles retires an older load', () {
    final pages = GroupHistoryPages();
    final previous = (Object(), 'g');
    final active = (Object(), 'g');
    final late = pages.start(previous)!;
    final current = pages.start(active)!;
    expect(pages.finish(late, active, next: null), isFalse);
    expect(pages.loading, isTrue);
    expect(pages.current(current, active), isTrue);
    expect(pages.finish(current, active, next: 'new'), isTrue);
    expect(pages.start(active)!.before, 'new');
  });

  test(
    'M29 preserve the keyed row in a reversed chat unless the reader moved',
    () {
      double? reposition(double top, {double pixels = 100}) =>
          groupHistoryAnchor(
            top: top,
            previousTop: 30,
            startPixels: 100,
            pixels: pixels,
            min: 0,
            max: 180,
          );
      expect(reposition(50), 80);
      expect(reposition(10), 120);
      expect(reposition(10, pixels: 98), isNull);
      expect(reposition(30.3), isNull);
      expect(reposition(-300), 180);
      expect(reposition(300), 0);
      expect(reposition(double.nan), isNull);
    },
  );
}
