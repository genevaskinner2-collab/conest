import 'dart:io';
import 'dart:math';

import 'package:conest/src/conversation_receipts.dart';
import 'package:flutter_test/flutter_test.dart';

ReceiptReadFact? _fact(int word) {
  final state = word & 7;
  if (state == 7 || word & 8 == 0) return null;
  return (
    state: ReceiptState.values[state],
    file: word & 16 != 0,
    target: word & 32 != 0,
    later: word & 64 != 0,
  );
}

List<int> _project(List<int> words, bool group) =>
    selectReceiptReads(words, group: group, facts: _fact);

// Independent statement of the deployed per-row rules. In a group the
// target has precedence over the date comparison for legacy duplicates.
List<int> _reference(List<int> words, bool group) {
  final result = <int>[];
  for (final (i, word) in words.indexed) {
    final row = _fact(word);
    if (row == null || row.state == ReceiptState.read) continue;
    if (!group &&
        (row.state == ReceiptState.canceled ||
            row.state == ReceiptState.failed)) {
      continue;
    }
    if (row.later && (!group || !row.target)) continue;
    if ((!row.target || row.file) && row.state != ReceiptState.delivered) {
      continue;
    }
    result.add(i);
  }
  return result;
}

void main() {
  test('read rows use the requested library', () {
    final mode = Platform.environment['CONEST_CONVERSATION_READ_ROWS_NATIVE'];
    if (mode != null) expect(nativeReadRowsAvailable, mode == '1');
  });

  test('read rows preserve every direct and group state combination', () {
    final words = List<int>.generate(128, (i) => i);
    for (final group in [false, true]) {
      expect(_project(words, group), _reference(words, group));
    }
  });

  test(
    'read rows keep sparse and dense ordinals in immutable source order',
    () {
      final random = Random(301299);
      for (final size in [0, 1, 127, 128, 511, 512, 513, 1024, 1025, 8195]) {
        for (final words in [
          List<int>.filled(size, 11),
          List<int>.generate(size, (i) => i % 512 == 511 ? 43 : 12),
          List<int>.generate(size, (_) => random.nextInt(128)),
        ]) {
          final source = List<int>.unmodifiable(words);
          for (final group in [false, true]) {
            expect(
              _project(source, group),
              _reference(source, group),
              reason: 'rows=$size group=$group',
            );
          }
        }
      }
    },
  );

  test('read rows never select unaccepted files or other recipients', () {
    final words = [11, 8, 40, 56, 59, 35, 44, 47, 75, 43, 107, 45, 46, 11];
    expect(_project(words, false), [0, 2, 4, 9, 13]);
    expect(_project(words, true), [0, 2, 4, 9, 10, 11, 12, 13]);
  });
}
