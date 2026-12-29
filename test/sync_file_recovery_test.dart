import 'dart:io';
import 'package:conest/src/sync/file_recovery.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('an omitted legacy tally permits a hash only on a complete journal', () {
    final mode = Platform.environment['CONEST_SYNC_FILE_RECOVERY_NATIVE'];
    if (mode != null) expect(FileRecovery.isNative, mode == '1');
    FileRecovery restore(
      int bytes,
      int count, {
      bool bound = true,
      bool sequential = true,
    }) => FileRecovery.restore(
      size: 511,
      recorded: bytes,
      total: 4,
      received: count,
      bound: bound,
      sequential: sequential,
    );
    expect(restore(0, 3), FileRecovery.partial);
    expect(restore(0, 4), FileRecovery.verify);
    expect(restore(511, 4), FileRecovery.verify);
    expect(restore(510, 4), FileRecovery.restart);
    expect(restore(511, 5), FileRecovery.restart);
    expect(restore(511, 4, sequential: false), FileRecovery.restart);
    expect(restore(511, 4, bound: false), FileRecovery.restart);
  });

  test('resume queues a successor only while authorized and unpaused', () {
    for (var mask = 0; mask < 32; mask++) {
      bool has(int bit) => mask & bit != 0;
      final step = FileRecovery.schedule(
        current: has(1),
        paused: has(2),
        active: has(4),
        resumed: has(8),
        allowed: has(16),
      );
      expect(
        step,
        const {17, 25, 29}.contains(mask)
            ? FileRecovery.queue
            : FileRecovery.hold,
      );
    }
  });

  test('stale hashes never publish a file or discard its progress', () {
    for (final cached in [false, true]) {
      FileRecovery finish(bool current, int read, bool matches) =>
          FileRecovery.finish(
            size: 511,
            read: read,
            current: current,
            cached: cached,
            matches: matches,
          );
      expect(finish(false, -1, false), FileRecovery.hold);
      expect(finish(false, 511, true), FileRecovery.hold);
      expect(finish(true, -1, false), FileRecovery.restart);
      expect(finish(true, 511, false), FileRecovery.restart);
      expect(finish(true, 510, true), FileRecovery.restart);
      expect(
        finish(true, 511, true),
        cached ? FileRecovery.publish : FileRecovery.promote,
      );
    }
  });
}
