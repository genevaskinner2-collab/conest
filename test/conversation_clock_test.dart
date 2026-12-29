import 'dart:io';
import 'package:conest/src/conversation_clock.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'only canonical historical controls with independent evidence are suppressed',
    () {
      final expected = Platform.environment['CONEST_CLOCK_NATIVE'];
      if (expected != null) {
        expect(nativeLegacyTransferAvailable, expected == '1');
      }
      const progress = 'aprog-0123456789abcdef0123';
      const pause = 'apause-0123456789abcdef0123';
      const id = 'att-0123456789abcdef0123';
      const body = '{"attachmentId":"$id","received":1,"total":2}';
      const paused = '{"attachmentId":"$id","paused":true}';
      final transfer = legacyControl(progress, body)!;
      final control = legacyControl(pause, paused)!;
      expect(legacyControl('msg-leak-1', body), isNull);
      expect(legacyControl(progress, paused), isNull);
      expect(legacyControl(pause, body), isNull);
      expect(
        legacyControl(pause, paused.replaceFirst('paused', 'pausedByMe')),
        isNull,
      );
      expect(legacyControl(progress, ' $body'), isNull);
      expect(legacyControl(progress, '$body '), isNull);
      expect(
        legacyControl(progress, body.replaceFirst('1,"total"', '01,"total"')),
        isNull,
      );
      bool decide(LegacyTransfer value, int flags) => suppressLegacyControl(
        value,
        direct: flags & 1 != 0,
        paired: flags & 2 != 0,
        own: flags & 4 != 0,
        incoming: flags & 8 != 0,
        seen: flags & 16 != 0,
        plain: flags & 32 != 0,
        legacyFile: flags & 64 != 0,
        sendingFile: flags & 128 != 0,
        blocks: 2,
      );
      for (var flags = 0; flags < 256; flags++) {
        expect(decide(transfer, flags), flags == 251);
        expect(decide(control, flags), flags == 251 || flags == 123);
      }
      expect(decide((attachment: id, received: 3, total: 2), 251), isFalse);
      expect(decide((attachment: id, received: 1, total: 3), 251), isFalse);
    },
  );

  DateTime stamp(int value) =>
      DateTime.fromMicrosecondsSinceEpoch(value, isUtc: true);
  test('future arrivals retain read status after rollback', () {
    final expected = Platform.environment['CONEST_CLOCK_NATIVE'];
    if (expected != null) expect(nativeReadClockAvailable, expected == '1');
    final mark = stamp(15);
    final now = stamp(8);
    expect(adjustReadClock(ReadClock.restoreMark, mark, now), now);
    expect(adjustReadClock(ReadClock.restoreMark, null, now), isNull);
    expect(
      adjustReadClock(ReadClock.restoreArrival, mark, mark, edge: now),
      now,
    );
    expect(
      adjustReadClock(ReadClock.restoreArrival, mark, stamp(16), edge: now),
      stamp(9),
    );
    expect(
      adjustReadClock(ReadClock.restoreArrival, null, mark, edge: now),
      stamp(9),
    );
    expect(
      adjustReadClock(ReadClock.restoreArrival, null, now, edge: now),
      isNull,
    );
    final end = stamp(8640000000000000000);
    expect(
      adjustReadClock(ReadClock.restoreArrival, null, end, edge: end),
      isNull,
    );
  });
  test(
    'import stays below the first live unread arrival at either date limit',
    () {
      final first = stamp(-8640000000000000000);
      final edge = stamp(6).toLocal();
      final selected = adjustReadClock(
        ReadClock.importHistory,
        stamp(2),
        stamp(40),
        edge: edge,
      );
      expect(selected?.microsecondsSinceEpoch, 5);
      expect(selected?.isUtc, isFalse);
      expect(
        adjustReadClock(ReadClock.importHistory, null, stamp(40), edge: first),
        isNull,
      );
      expect(
        adjustReadClock(
          ReadClock.importHistory,
          stamp(5),
          stamp(40),
          edge: edge,
        ),
        isNull,
      );
      expect(
        adjustReadClock(ReadClock.importHistory, stamp(5), stamp(40)),
        stamp(40),
      );
      expect(
        adjustReadClock(ReadClock.importHistory, stamp(5), stamp(5)),
        isNull,
      );
    },
  );
}
