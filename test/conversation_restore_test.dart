import 'dart:io';

import 'package:conest/src/conversation_clock.dart';
import 'package:flutter_test/flutter_test.dart';

const _file = 'att-0123456789abcdef0123';
const _progress = (attachment: _file, received: 2, total: 3);
const _pause = (attachment: _file, received: null, total: null);
const _valid = (legacy: true, sending: true, blocks: 3);

DateTime _at(int value) =>
    DateTime.fromMicrosecondsSinceEpoch(value, isUtc: true);

RestoreControlFacts _evidence(int bits) => (
  direct: bits & 1 != 0,
  paired: bits & 2 != 0,
  own: bits & 4 != 0,
  incoming: bits & 8 != 0,
  seen: bits & 16 != 0,
  plain: bits & 32 != 0,
);

Map<int, (DateTime?, bool)> _project(
  int count, {
  Map<int, LegacyTransfer>? controls,
  List<int>? files,
  String Function(int)? fileId,
  RestoreFileFacts Function(int)? transfer,
  RestoreRowFacts Function(int)? metadata,
  RestoreControlFacts Function(int)? proof,
  DateTime? now,
  DateTime? read,
}) {
  final changes = <int, (DateTime?, bool)>{};
  final positions = List.generate(count, (i) => i);
  restoreConversationRows<int>(
    positions,
    positions,
    controls: controls,
    files: files,
    read: read,
    now: now ?? _at(10),
    metadata:
        metadata ?? (i) => (arrival: _at(11), outbound: false, legacy: false),
    fileId: fileId ?? (_) => _file,
    transfer: transfer ?? (_) => _valid,
    proof: proof ?? (_) => _evidence(59),
    change: (index, arrival, hidden) {
      expect(changes.containsKey(index), isFalse);
      changes[index] = (arrival, hidden);
    },
  );
  return changes;
}

void main() {
  group('startup conversation repair', () {
    test('only exact historical UTF-16 spelling is recognized', () {
      final expected =
          Platform.environment['CONEST_CONVERSATION_RESTORE_NATIVE'];
      if (expected != null) {
        expect(nativeConversationRestoreAvailable, expected == '1');
      }
      const progress = 'aprog-0123456789abcdef0123';
      const pause = 'apause-0123456789abcdef0123';
      const json = '{"attachmentId":"$_file","received":2,"total":3}';
      const resume = '{"attachmentId":"$_file","paused":false}';
      expect(legacyControl(progress, json), _progress);
      expect(legacyControl(pause, resume), _pause);
      expect(
        legacyControl(progress, json.replaceAll(':2,', ':0,'))?.received,
        0,
      );
      for (final body in [
        json.replaceAll(':2,', ':02,'),
        json.replaceAll(':2,', ':+2,'),
        json.replaceAll(':3}', ':0}'),
        json.replaceAll(':3}', ':1000000000}'),
        json.replaceAll('att-', 'att-\ud800'),
        json.replaceAll('att-', 'štt-'),
        json.replaceAll('att-', 'ATT-'),
        '$json\n',
        '$json\u0000',
        json.replaceAll('"total"', '"total" '),
        resume,
        'a' * 129,
      ]) {
        expect(legacyControl(progress, body), isNull);
      }
      expect(legacyControl(progress.replaceFirst('0', 'İ'), json), isNull);
      expect(
        legacyControl(pause, resume.replaceFirst('false', 'FALSE')),
        isNull,
      );
    });

    test(
      'a duplicate file invalidates all candidates across batch boundaries',
      () {
        const n = 1041;
        final controls = {
          for (var i = 0; i < n; i++)
            i: (attachment: 'file-$i', received: 3, total: 3),
        };
        final files = List.generate(n, (i) => i);
        final adjusted = _project(
          n + 1,
          controls: controls,
          files: [...files, n],
          fileId: (i) => 'file-${i == n ? 2 : i}',
          transfer: (i) =>
              i == n ? (legacy: false, sending: false, blocks: 0) : _valid,
        );
        for (var i = 0; i < n; i++) {
          expect(adjusted[i], i == 2 ? (_at(11), false) : (null, true));
        }
        expect(adjusted[n], (_at(11), false));
        final unique = _project(
          n,
          controls: controls,
          files: files,
          fileId: (i) => 'file-$i',
        );
        expect(unique[2], (null, true));
        expect(unique.length, n);
      },
    );

    test('independent authority, direction and block counts are required', () {
      final controls = <int, LegacyTransfer>{
        for (var i = 0; i < 128; i++) i: i < 64 ? _progress : _pause,
        128: (attachment: _file, received: 4, total: 3),
        129: (attachment: _file, received: 2, total: 2),
        130: (attachment: _file, received: null, total: 3),
        131: (attachment: _file, received: 1, total: 0),
      };
      for (final sending in [false, true]) {
        final adjusted = _project(
          132,
          controls: controls,
          files: [0],
          proof: (i) => _evidence(i < 128 ? i : 59),
          transfer: (_) => (legacy: true, sending: sending, blocks: 3),
          metadata: (i) => (arrival: _at(15), outbound: false, legacy: i.isOdd),
          read: _at(16),
        );
        for (var i = 0; i < 132; i++) {
          final hidden = i == 123 || sending && i == 59;
          expect(adjusted[i], hidden ? null : (_at(10), false));
        }
      }
      expect(_project(1, controls: {0: _pause}, files: [0]), {0: (null, true)});
      expect(_project(1, controls: {0: _pause}, files: null), {
        0: (_at(11), false),
      });
    });

    test('rollback preserves the unread edge and clears stale local bits', () {
      final now = _at(10).toLocal();
      final adjusted = _project(
        6,
        read: _at(20),
        now: now,
        metadata: (i) => (
          arrival: _at([20, 21, 22, 10, 9, 23][i]),
          outbound: i == 2 || i == 5,
          legacy: i == 2 || i == 3,
        ),
      );
      expect(adjusted.keys, [0, 1, 2, 3]);
      expect(adjusted[0]!.$1, same(now));
      expect(adjusted[1]!.$1?.isUtc, isFalse);
      expect(adjusted[1]!.$1?.microsecondsSinceEpoch, 11);
      expect(adjusted[2], (null, false));
      expect(adjusted[3], (null, false));
      final end = _at(8640000000000000000);
      expect(
        _project(
          1,
          now: end,
          metadata: (_) => (arrival: end, outbound: false, legacy: false),
        ),
        isEmpty,
      );
    });

    test(
      'an interrupted repair never leaks a file slot into the next chat',
      () {
        expect(
          () => _project(
            520,
            files: [1],
            controls: {518: _progress},
            metadata: (i) {
              if (i == 515) throw StateError('interrupted');
              return (arrival: _at(8), outbound: false, legacy: false);
            },
          ),
          throwsStateError,
        );
        expect(_project(1, controls: {0: _progress}, files: []), {
          0: (_at(11), false),
        });
        expect(_project(1, controls: {0: _progress}, files: [0]), {
          0: (null, true),
        });
        expect(
          _project(0, metadata: (_) => throw StateError('empty')),
          isEmpty,
        );
      },
    );
  });
}
