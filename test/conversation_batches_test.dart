import 'dart:io';
import 'package:conest/src/conversation_batches.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  BatchActions leave(EnvelopeBatches owner, int mask) => owner.leave(
    parked: mask & 16 != 0,
    durable: mask & 32 != 0,
    callerSavesBeforeAck: mask & 64 != 0,
    strict: mask & 128 != 0,
    failed: mask & 256 != 0,
  );

  test('only live batches may publish, save parked work or report errors', () {
    final native = Platform.environment['CONEST_CONVERSATION_BATCH_NATIVE'];
    if (native != null) {
      expect(nativeConversationBatchesAvailable, native == '1');
    }
    for (var mask = 0; mask < 512; mask++) {
      bool has(int bit) => mask & bit != 0;
      final owner = EnvelopeBatches(() {});
      owner.enter();
      if (!has(2)) owner.enter();
      if (has(4)) owner.defer(conversation: has(8));
      if (!has(1)) owner.retire();
      final result = leave(owner, mask);
      expect(result.publish, has(1) && has(2) && has(4));
      expect(result.refresh, result.publish && has(8));
      expect(result.save, has(1) && has(16) && !(has(32) && has(64)));
      expect(result.fail, has(1) && has(128) && has(256));
      expect(result.retired, !has(1));
      if (!has(2)) leave(owner, 0);
      expect(owner.pending, isFalse);
      expect(owner.depth, 0);
      owner.retire();
    }
  });

  test('an overlapping outer completion cannot flush a later owner', () async {
    var pulses = 0;
    EnvelopeBatches start() =>
        EnvelopeBatches(() => pulses++, interval: Duration.zero);
    final old = start()
      ..enter()
      ..enter()
      ..defer(conversation: true);
    final overlap = leave(old, 0);
    expect(overlap.publish, isFalse);
    expect(old.pending, isTrue);
    old.retire();
    final live = start()
      ..enter()
      ..defer(conversation: true);
    expect(leave(old, 0).retired, isTrue);
    expect(live.pending, isTrue);
    expect(leave(live, 0).refresh, isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(pulses, 0);
  });

  test('long batches pulse once and subsequent updates still flush', () async {
    var pulses = 0;
    final owner = EnvelopeBatches(() => pulses++, interval: Duration.zero);
    owner.enter();
    owner.defer(conversation: true);
    owner.defer();
    await Future<void>.delayed(Duration.zero);
    expect(pulses, 1);
    expect(owner.pending, isFalse);
    owner.defer();
    final result = leave(owner, 0);
    expect(result.publish, isTrue);
    expect(result.refresh, isFalse);
    expect(owner.depth, 0);
    await Future<void>.delayed(Duration.zero);
    expect(pulses, 1);
  });
}
