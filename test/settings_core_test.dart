import 'dart:io';

import 'package:conest/src/sync/hybrid_clock.dart';
import 'package:conest/src/sync/settings_core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  DateTime us(int n) => DateTime.fromMicrosecondsSinceEpoch(n, isUtc: true);

  test('shared settings use the selected backend and the same wire keys', () {
    final expected = Platform.environment['CONEST_SETTINGS_NATIVE'];
    if (expected != null) expect(SettingsCore.isNative, expected == '1');
    expect(SettingsCore.keys, [
      'autoDownloadPreset',
      'storageReserveEnabled',
      'irohTransferLimitEnabled',
    ]);
  });

  test('settings projection keeps only unchanged local fields on retry', () {
    final expected = Platform.environment['CONEST_SETTINGS_PROJECTION_NATIVE'];
    if (expected != null) {
      expect(SettingsCore.nativeProjection, expected == '1');
    }
    int select(
      Map<String, String> clocks, {
      int at = 2000,
      int last = 3000,
      int unchanged = 7,
      bool renew = false,
    }) => SettingsCore.projection(
      offered: us(at),
      last: us(last),
      deviceId: 'mine',
      clocks: clocks,
      unchanged: unchanged,
      renew: renew,
    );
    const edited = {
      SettingsCore.downloads: '3|other',
      SettingsCore.reserve: '2|mine',
      SettingsCore.limit: '2|other',
    };
    expect(select(edited), 2);
    expect(select(edited, renew: true), 2);
    expect(select(edited, unchanged: 5), 0);
    expect(select(edited, at: 2001), 0);
    expect(select({}, at: 2999), 0);
    expect(select({}, at: 3001, last: 3001), 7);
    expect(select({}, at: 3001, last: 3001, renew: true), 0);
    expect(select({SettingsCore.limit: '02|mine'}, last: 2000), 0);
    expect(select({SettingsCore.limit: '2|mine'}, last: 2000), 4);
  });

  test(
    'legacy timestamps retain precision and attributed fields use writer order',
    () {
      const clocks = {
        SettingsCore.downloads: '23|a',
        SettingsCore.reserve: '023|b',
        SettingsCore.limit: '23|z',
      };
      int select(int offered, String writer) => SettingsCore.winningMask(
        offered: us(offered),
        writer: writer,
        now: 22,
        last: us(23060),
        clocks: clocks,
      );
      expect(select(23060, 'a'), 0);
      expect(select(23060, 'b'), 1);
      expect(select(23061, 'b'), 3);
      expect(select(23061, 'z'), 3);
      expect(select(23061, 'zz'), 7);
      expect(select(22999, 'zz'), 0);
      expect(select(24000, 'a'), 7);
      expect(select(24000, ''), 0);
      expect(select(24000, 'z' * 161), 0);
      expect(select(300022999, 'a'), 7);
      expect(select(300023000, 'a'), 0);
      expect(select(-1, 'a'), 0);
    },
  );

  test(
    'a local bundle advances past restored edits after clock correction',
    () {
      HybridClock write(int? last, String stamp, {int now = 5}) =>
          SettingsCore.next(
            now: now,
            deviceId: 'mine',
            last: last == null ? null : us(last * 1000),
            clocks: {SettingsCore.limit: stamp, 'private': '300004|other'},
          );
      expect(write(null, '6|peer'), const HybridClock(7, 'mine'));
      expect(write(null, '300005|peer').milliseconds, 300006);
      expect(write(null, '300006|peer').milliseconds, 5);
      expect(write(300006, '300006|peer').milliseconds, 300007);
      expect(write(300006, '300007|peer').milliseconds, 5);
      expect(write(300006, '0300006|peer').milliseconds, 5);
      expect(write(300006, '300006|').milliseconds, 5);
      expect(write(0, '', now: 0).milliseconds, 1);
      const max = 8640000000000000;
      expect(write(max, '$max|peer').milliseconds, 5);
      expect(() => write(max, '$max|peer', now: max), throwsStateError);
    },
  );
}
