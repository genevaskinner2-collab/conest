import 'dart:io';

import 'package:conest/src/conversation_cache_plan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('age, size and free space pressure respect exact platform limits', () {
    final expected = Platform.environment['CONEST_CACHE_RETENTION_NATIVE'];
    if (expected != null) {
      expect(nativeCacheRetentionAvailable, expected == '1');
    }
    for (final android in [true, false]) {
      final limit = (android ? 2 : 10) << 30;
      final age = Duration(days: android ? 30 : 90);
      CacheRetention decide(int size, Duration last, {int free = 8}) =>
          cacheRetention(
            android: android,
            used: size,
            age: last,
            free: free,
            reserve: 8,
          );
      expect(decide(limit, age), CacheRetention.keep);
      expect(decide(limit + 1, age), CacheRetention.evict);
      expect(
        decide(limit, age + const Duration(microseconds: 1)),
        CacheRetention.evict,
      );
      expect(decide(limit, age, free: 7), CacheRetention.evict);
      expect(decide(limit, age, free: -1), CacheRetention.keep);
    }
  });

  test('startup rechecks obsolete spools and never removes a live claim', () {
    final expected = Platform.environment['CONEST_CACHE_RETENTION_NATIVE'];
    if (expected != null) {
      expect(nativeCacheStartupAvailable, expected == '1');
    }
    final start = DateTime.utc(2020);
    final recent = start.add(const Duration(microseconds: 1));
    CacheStartup plan({
      bool cache = true,
      bool managed = true,
      bool claimed = false,
      bool reserved = false,
      bool temporary = false,
      bool retired = false,
      DateTime? modified,
    }) => cacheStartup(
      cache: cache,
      managed: managed,
      claimed: claimed,
      reserved: reserved,
      temporary: temporary,
      retired: retired,
      modified: modified,
      graceStart: start,
    );
    expect(plan(), CacheStartup.inspect);
    expect(plan(retired: true), CacheStartup.inspect);
    expect(plan(temporary: true), CacheStartup.inspect);
    expect(plan(modified: start), CacheStartup.purge);
    expect(plan(modified: recent), CacheStartup.keep);
    expect(plan(modified: recent, temporary: true), CacheStartup.purge);
    expect(plan(modified: recent, retired: true), CacheStartup.purge);
    expect(plan(modified: start, claimed: true), CacheStartup.verify);
    expect(
      plan(modified: start, claimed: true, cache: false),
      CacheStartup.keep,
    );
    expect(
      plan(modified: start, temporary: true, reserved: true),
      CacheStartup.keep,
    );
    expect(
      plan(modified: start, reserved: true, retired: true),
      CacheStartup.keep,
    );
    expect(
      plan(modified: start, managed: false, retired: true),
      CacheStartup.keep,
    );
  });

  test('archive, active transfer and pin guards beat even manual eviction', () {
    expect(cacheRetention(manual: true), CacheRetention.evict);
    expect(cacheRetention(manual: true, pinned: true), CacheRetention.pinned);
    expect(
      cacheRetention(manual: true, archived: true),
      CacheRetention.archived,
    );
    expect(cacheRetention(manual: true, active: true), CacheRetention.active);
    expect(
      cacheRetention(manual: true, incomplete: true),
      CacheRetention.partial,
    );
    expect(
      cacheRetention(free: 0, reserve: 100, pinned: true),
      CacheRetention.pinned,
    );
  });
}
