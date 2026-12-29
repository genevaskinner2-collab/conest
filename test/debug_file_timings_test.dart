import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:conest/src/debug_file_timings.dart';

void main() {
  test('multipart evidence needs the exact parts in a single capture', () {
    final timings = DebugFileTimings()..begin();
    final a = Uint8List(4);
    final b = Uint8List(4);
    final piece = Uint8List(8);
    final parts = [a, b];
    timings.tagPiece('conestRelay')!(a);
    expect(timings.tagAssembledPiece([]), isNull);
    expect(timings.tagAssembledPiece(parts), isNull);
    timings.tagPiece('torOnion')!(b);
    expect(timings.tagAssembledPiece(parts), isNull);
    timings.tagPiece('conestRelay')!(b);
    expect(timings.tagAssembledPiece([a, Uint8List.fromList(b)]), isNull);
    final tag = timings.tagAssembledPiece(parts)!;
    tag(piece);
    timings.verifiedPiece('file', 0, piece);
    timings.recordCompletion('file', 10);
    expect(timings.verifiedRoute('file', 1), 'conestRelay');
    timings.end();
    expect(timings.tagAssembledPiece(parts), isNull);
    timings.begin();
    expect(timings.tagAssembledPiece(parts), isNull);
    tag(piece);
    timings.verifiedPiece('next', 0, piece);
    timings.recordCompletion('next', 10);
    expect(timings.verifiedRoute('next', 1), isNull);
  });

  test('only verified buffers from one capture prove the whole data path', () {
    final timings = DebugFileTimings()..begin();
    final first = Uint8List(4);
    final second = Uint8List(4);
    final stale = timings.tagPiece('irohDirect')!;
    timings.begin();
    stale(first);
    timings.verifiedPiece('stale', 0, first);
    timings.recordCompletion('stale', 30);
    expect(timings.verifiedRoute('stale', 1), isNull);
    timings.tagPiece('lanDirect')!(first);
    timings.tagPiece('irohDirect')!(second);
    timings.verifiedPiece('mixed', 0, first);
    timings.verifiedPiece('mixed', 1, second);
    timings.recordCompletion('mixed', 30);
    expect(timings.verifiedRoute('mixed', 2), isNull);
    timings.verifiedPiece('file', 0, first);
    expect(timings.verifiedRoute('file', 1), isNull);
    timings.recordCompletion('file', 30);
    expect(timings.verifiedRoute('file', 2), isNull);
    expect(timings.verifiedRoute('file', 1), 'lanDirect');
    timings.verifiedPiece('file', 0, second);
    expect(timings.verifiedRoute('file', 1), 'lanDirect');
  });

  test('group observations bind the first ACK to the published audience', () {
    final timings = DebugFileTimings()..begin();
    timings.shared('file', ['alice', 'bob']);
    expect(timings.groupPending('file'), isTrue);
    expect(timings.groupPending('other'), isFalse);
    timings.groupAcknowledged('file', 'other', 3, 'lanDirect');
    timings.groupAcknowledged('file', 'bob', 13, 'irohRelay');
    timings.groupAcknowledged('file', 'bob', 14, 'lanDirect');
    expect(timings.groupPending('file'), isTrue);
    timings.groupAcknowledged('file', 'alice', 20, null);
    expect(timings.groupPending('file'), isFalse);
    expect(timings.groupConfirmations('file'), {
      'bob': {'senderReceiptMs': 13, 'ackIngress': 'irohRelay'},
      'alice': {'senderReceiptMs': 20},
    });
    expect(timings.confirmationMs('file'), [13, 20]);
    timings.begin();
    timings.groupAcknowledged('file', 'bob', 31, 'lanDirect');
    expect(timings.groupConfirmations('file'), isEmpty);
    timings.shared('next', List.generate(33, (i) => 'peer-$i'));
    timings.groupAcknowledged('next', 'peer-32', 22, 'lanDirect');
    expect(timings.groupConfirmations('next'), isEmpty);
    for (var i = 0; i < DebugFileTimings.maxMessages; i++) {
      timings.shared('file-$i', ['bob']);
    }
    timings.groupAcknowledged('next', 'peer-0', 33, 'lanDirect');
    expect(timings.groupConfirmations('next'), isEmpty);
    expect(timings.groupPending('next'), isFalse);
    timings.end();
    expect(timings.groupPending('file-0'), isFalse);
  });

  test('disabled timing capture stores no events', () {
    final timings = DebugFileTimings();
    timings.recordCompletion('message', 10);
    timings.recordConfirmation('message', 'peer', 12);
    expect(timings.completionMs('message'), isNull);
    expect(timings.confirmationMs('message'), isEmpty);
  });

  test('completion keeps first observation and evicts oldest at the cap', () {
    final timings = DebugFileTimings()..begin();
    final piece = Uint8List(1);
    timings.tagPiece('lanDirect')!(piece);
    timings.verifiedPiece('first', 0, piece);
    timings.recordCompletion('first', 10);
    timings.recordCompletion('first', 20);
    for (var index = 0; index < DebugFileTimings.maxMessages; index++) {
      timings.recordCompletion('message-$index', index);
    }
    expect(timings.completionMs('first'), isNull);
    expect(timings.completionMs('message-0'), isNotNull);
    expect(timings.completionMs('message-127'), 127);
    timings.recordCompletion('first', 30);
    expect(timings.verifiedRoute('first', 1), isNull);
  });

  test('recipient receipts keep first observation and are bounded', () {
    final timings = DebugFileTimings()..begin();
    timings.recordConfirmation('message', 'peer-0', 10);
    timings.recordConfirmation('message', 'peer-0', 20);
    for (
      var index = 1;
      index < DebugFileTimings.maxRecipientsPerMessage + 1;
      index++
    ) {
      timings.recordConfirmation('message', 'peer-$index', index);
    }
    expect(timings.confirmationMs('message'), hasLength(32));
    expect(timings.confirmationMs('message').first, 10);
  });

  test('new capture and clear reset observations and stop capture', () {
    final timings = DebugFileTimings()..begin();
    timings.recordCompletion('message', 10);
    timings.recordConfirmation('message', 'peer', 12);
    timings.begin();
    expect(timings.completionMs('message'), isNull);
    expect(timings.confirmationMs('message'), isEmpty);
    timings.recordCompletion('message', 30);
    expect(timings.completionMs('message'), 30);
    timings.clear();
    timings.recordCompletion('after-clear', 40);
    expect(timings.capturing, isFalse);
    expect(timings.completionMs('after-clear'), isNull);
  });
}
