import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:conest/src/sync/quota.dart';
import 'package:conest/src/models.dart';
import 'package:conest/src/storage.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const mib = 1 << 20;
  const incoming = QuotaFlow.receivedHistory;
  const outgoing = QuotaFlow.sentHistory;
  const files = QuotaFlow.sentFile;
  final a = 'a' * 64;
  final b = 'b' * 64;
  final now = DateTime.utc(2026, 12, 27, 23, 59);
  late SyncQuota quota;
  setUp(() => quota = SyncQuota('owner', null));
  int used(QuotaFlow flow) =>
      ((quota.snapshot![3] as List).first as List)[flow.index + 1];

  test('native and compatibility quota boundaries', () {
    final mode = Platform.environment['CONEST_QUOTA_NATIVE'];
    if (mode != null) {
      final version = switch (mode) {
        '0' => 0,
        'v1' => 1,
        '1' => 2,
        _ => throw StateError('Unknown quota test mode'),
      };
      expect(SyncQuota.isNative, version != 0);
      expect(SyncQuota.nativeVersion, version);
    }
    for (final invalid in ['z' * 64, 'A' * 64, a.substring(1), '$a\n']) {
      expect(quota.reserve(invalid, incoming, QuotaRate.fast, 1, now), isNull);
    }
    expect(quota.snapshot, isNull);
    expect(quota.reserve(a, incoming, QuotaRate.held, 1, now), isNull);
    expect(quota.reserve(a, files, QuotaRate.fast, 1, now), isNull);
    expect(quota.reserve(a, outgoing, QuotaRate.file, 1, now), isNull);
    expect(
      quota.reserve(a, incoming, QuotaRate.metered, 8 * mib + 1, now),
      isNull,
    );
    quota.reserve(a, incoming, QuotaRate.metered, 8 * mib, now)!.commit();
    expect(quota.reserve(b, incoming, QuotaRate.metered, 1, now), isNull);
    quota.reserve(b, incoming, QuotaRate.steady, 24 * mib, now)!.commit();
    expect(quota.reserve(a, incoming, QuotaRate.steady, 1, now), isNull);
    quota.reserve(a, incoming, QuotaRate.fast, 224 * mib, now)!.commit();
    expect(quota.reserve(a, incoming, QuotaRate.fast, 1, now), isNull);
    quota.reserve(a, outgoing, QuotaRate.fast, 256 * mib, now)!.commit();
    quota.reserve(a, files, QuotaRate.file, 1024 * mib, now)!.commit();
    expect(quota.reserve(b, files, QuotaRate.file, 1, now), isNull);
    expect(quota.reserve(b, outgoing, QuotaRate.steady, 1, now), isNull);
  });

  test(
    'clean flush returns unused credit and crash charges the sealed upper bound',
    () async {
      final dir = await Directory.systemTemp.createTemp('quota-');
      addTearDown(() => dir.delete(recursive: true));
      VaultStore store() => VaultStore(
        vaultFileProvider: () async => File('${dir.path}/vault'),
        keyProvider: FileVaultKeyProvider(
          fileProvider: () async => File('${dir.path}/key'),
        ),
      );
      final disk = store();
      Future<void> persist() async {
        final record = quota.snapshot;
        await disk.save(VaultSnapshot.empty().copyWith(syncQuota: record));
        quota.saved(record);
      }

      final turn = quota.reserve(a, files, QuotaRate.file, 1, now)!;
      expect(turn.durable, isFalse);
      expect(await turn.ensure(persist), isTrue);
      expect(quota.dirty, isFalse);
      turn.commit();
      turn.refund();
      final restored = SyncQuota('owner', (await store().load()).syncQuota);
      expect(
        restored.reserve(b, files, QuotaRate.file, 1016 * mib + 1, now),
        isNull,
      );
      final second = quota.reserve(a, files, QuotaRate.file, 2, now)!;
      expect(second.durable, isTrue);
      second.refund();
      second.refund();
      quota.trim();
      expect(used(files), 1);
      expect(quota.dirty, isTrue);
      await persist();
      final clean = SyncQuota('owner', (await store().load()).syncQuota);
      expect(
        clean.reserve(b, files, QuotaRate.file, 1024 * mib - 1, now),
        isNotNull,
      );
      expect(clean.reserve(a, files, QuotaRate.file, 1, now), isNull);
    },
  );

  test('a failed grant never allows a handoff, even during overlap', () async {
    final first = quota.reserve(a, files, QuotaRate.file, 30, now)!;
    final failed = Completer<void>();
    final waiting = first.ensure(() => failed.future);
    final second = quota.reserve(a, files, QuotaRate.file, 40, now)!;
    final other = second.ensure(() async => fail('duplicate write'));
    failed.completeError(const FileSystemException('blocked'));
    expect(await waiting, isFalse);
    expect(await other, isFalse);
    first.refund();
    second.refund();
    expect(used(files), 0);
    final retry = quota.reserve(a, files, QuotaRate.file, 30, now)!;
    expect(retry.durable, isFalse);
    quota.close();
    expect(retry.current, isFalse);
    expect(await retry.ensure(() async => fail('retired')), isFalse);
  });

  test('a reservation from inside save needs its own durable prefix', () async {
    QuotaTicket reserve(int bytes) =>
        quota.reserve(a, outgoing, QuotaRate.steady, bytes, now)!;
    final first = reserve(1);
    final writing = Completer<void>();
    final reached = Completer<void>();
    late Future<bool> nested;
    late QuotaTicket larger;
    late int captured;
    var overlapped = false;
    final outer = first.ensure(() async {
      captured = used(outgoing);
      var inCallback = true;
      larger = reserve(65536);
      nested = larger.ensure(() {
        overlapped = inCallback;
        reached.complete();
        return writing.future;
      });
      inCallback = false;
    });
    expect(await outer, isTrue);
    await reached.future.timeout(const Duration(seconds: 1));
    final probe = reserve(1);
    try {
      expect(captured, 65536);
      expect(first.permits(QuotaRate.steady, now), isTrue);
      expect(larger.permits(QuotaRate.steady, now), isFalse);
      expect(probe.durable, isFalse);
      expect(overlapped, isFalse);
    } finally {
      writing.completeError(const FileSystemException('not durable'));
      expect(await nested, isFalse);
    }
    probe.refund();
    larger.refund();
    first.commit();
    final retry = reserve(65536);
    expect(retry.durable, isFalse);
    var writes = 0;
    expect(await retry.ensure(() async { writes++; }), isTrue);
    expect(writes, 1);
    expect(retry.permits(QuotaRate.steady, now), isTrue);
  });

  test('a larger overlap must wait for its own durable coverage', () async {
    final one = quota.reserve(a, outgoing, QuotaRate.steady, 1, now)!;
    final writing = Completer<void>();
    final first = one.ensure(() => writing.future);
    final two = quota.reserve(a, outgoing, QuotaRate.steady, 65536, now)!;
    var writes = 0;
    Future<void> persist() async {
      writes++;
    }

    final second = two.ensure(persist);
    writing.complete();
    expect(await Future.wait([first, second]), [true, true]);
    expect(writes, 1);
    expect(used(outgoing), 131072);
  });

  for (final shrink in ['flush', 'refund']) {
    test(
      'a $shrink during a write cannot reauthorize regrown credit',
      () async {
        final one = quota.reserve(a, outgoing, QuotaRate.steady, 1, now)!;
        final writing = Completer<void>();
        final first = one.ensure(() => writing.future);
        expect(one.permits(QuotaRate.steady, now), isFalse);
        if (shrink == 'flush') {
          quota.trim();
        } else {
          one.refund();
        }
        final smaller = quota.snapshot;
        final two = quota.reserve(a, outgoing, QuotaRate.steady, 10, now)!;
        final started = Completer<void>();
        final second = Completer<void>();
        var writes = 0;
        final grant = two.ensure(() {
          started.complete();
          writes++;
          return second.future;
        });
        writing.complete();
        expect(await first, shrink == 'flush');
        expect(
          await Future.any([
            started.future.then((_) => true),
            grant.then((_) => false),
          ]),
          isTrue,
        );
        quota.saved(smaller);
        expect(quota.dirty, isTrue);
        expect(two.permits(QuotaRate.steady, now), isFalse);
        expect(writes, 1);
        second.complete();
        expect(await grant, isTrue);
        expect(two.permits(QuotaRate.steady, now), isTrue);
        expect(two.permits(QuotaRate.metered, now), isFalse);
        two.commit();
        expect(two.permits(QuotaRate.steady, now), isFalse);
      },
    );
  }

  test(
    'day rollover, timezone corrections and retirement never refund a newer day',
    () async {
      final late = quota.reserve(a, files, QuotaRate.file, 1024 * mib, now)!;
      expect(quota.reserve(a, files, QuotaRate.file, 1, now.toLocal()), isNull);
      final tomorrow = now.add(const Duration(minutes: 1));
      expect(late.permits(QuotaRate.file, tomorrow), isFalse);
      final current = quota.reserve(
        a,
        files,
        QuotaRate.file,
        1024 * mib,
        tomorrow,
      )!;
      late.refund();
      expect(used(files), 1024 * mib);
      expect(quota.reserve(b, files, QuotaRate.file, 1, now), isNull);
      expect(current.permits(QuotaRate.held, tomorrow), isFalse);
      final restored = SyncQuota(
        'owner',
        jsonDecode(jsonEncode(quota.snapshot)),
      );
      expect(restored.reserve(b, files, QuotaRate.file, 1, now), isNull);
      expect(restored.reserve(b, files, QuotaRate.file, 1, tomorrow), isNull);
      expect(
        restored.reserve(
          b,
          files,
          QuotaRate.file,
          1,
          tomorrow.add(const Duration(days: 1)),
        ),
        isNotNull,
      );
    },
  );

  test(
    'refused rollover preserves the shared budget and a pending grant',
    () async {
      const rate = QuotaRate.metered;
      final tomorrow = now.add(const Duration(minutes: 1));
      expect(quota.reserve(a, outgoing, rate, 8 * mib + 1, tomorrow), isNull);
      expect(quota.snapshot, isNull);
      expect(quota.dirty, isFalse);
      final grant = quota.reserve(a, outgoing, rate, 8 * mib, now)!;
      expect(await grant.ensure(() async {}), isTrue);
      final original = quota.snapshot;
      quota.saved(original);
      expect(quota.reserve(b, incoming, rate, 8 * mib + 1, tomorrow), isNull);
      expect(grant.permits(rate, tomorrow), isFalse);
      expect(grant.permits(rate, now), isTrue);
      expect(quota.reserve(b, outgoing, rate, 1, now), isNull);
      expect(quota.snapshot, same(original));
      expect(quota.dirty, isFalse);
      final reopened = SyncQuota('owner', jsonDecode(jsonEncode(original)));
      expect(reopened.reserve(a, outgoing, rate, 1, now), isNull);
      expect(quota.reserve(b, outgoing, rate, 1, tomorrow), isNotNull);
      expect(grant.current, isFalse);
      expect(grant.permits(rate, now), isFalse);
    },
  );

  test(
    'a waiting grant rechecks shared usage even after the rate returns',
    () async {
      const rate = QuotaRate.metered;
      final grant = quota.reserve(a, outgoing, rate, 1, now)!;
      final saving = Completer<void>();
      final waiting = grant.ensure(() => saving.future);
      final other = quota.reserve(b, outgoing, QuotaRate.fast, 8 * mib, now)!;
      saving.complete();
      expect(await waiting, isTrue);
      expect(grant.durable, isTrue);
      expect(grant.permits(rate, now), isFalse);
      expect(grant.permits(QuotaRate.fast, now), isFalse);
      other.refund();
      expect(grant.permits(rate, now), isTrue);
      quota.reserve(b, incoming, QuotaRate.fast, 9 * mib, now)!.commit();
      expect(grant.permits(rate, now), isTrue);
      quota.reserve(b, outgoing, QuotaRate.fast, 9 * mib, now)!.commit();
      expect(grant.permits(rate, now), isFalse);
    },
  );

  test(
    'only entirely unused peer slots can be reclaimed after refunds',
    () async {
      String key(int i) => i.toRadixString(16).padLeft(64, '0');
      final first = quota.reserve(key(0), files, QuotaRate.file, 1, now)!;
      final paid = quota.reserve(key(1), outgoing, QuotaRate.steady, 1, now)!;
      expect(await paid.ensure(() async {}), isTrue);
      paid.refund();
      for (var i = 2; i < 32; i++) {
        quota.reserve(key(i), incoming, QuotaRate.steady, 1, now)!.refund();
      }
      final original = quota.snapshot;
      quota.saved(original);
      expect(
        quota.reserve(a, outgoing, QuotaRate.metered, 8 * mib + 1, now),
        isNull,
      );
      expect(quota.snapshot, same(original));
      final next = quota.reserve(a, incoming, QuotaRate.steady, 1, now)!;
      expect(quota.dirty, isTrue);
      final rows = (quota.snapshot![3] as List).cast<List>();
      expect(rows, hasLength(32));
      expect(rows.map((row) => row.first), containsAll([key(0), key(1), a]));
      expect(rows.map((row) => row.first), isNot(contains(key(2))));
      expect(first.current, isTrue);
      expect(next.durable, isFalse);
      final restarted = SyncQuota(
        'owner',
        jsonDecode(jsonEncode(quota.snapshot)),
      );
      expect(restarted.locked, isFalse);
      expect(
        restarted.reserve(b, files, QuotaRate.file, 1024 * mib, now),
        isNull,
      );
      expect(
        restarted.reserve(b, incoming, QuotaRate.steady, 1, now),
        isNotNull,
      );
    },
  );

  test(
    'reclaiming a cancelled prepayment requires a fresh durable grant',
    () async {
      const rate = QuotaRate.metered;
      const cap = 8 * mib;
      final grant = quota.reserve(a, outgoing, rate, cap, now)!;
      expect(await grant.ensure(() async {}), isTrue);
      grant.refund();
      final sealed = quota.snapshot;
      quota.saved(sealed);
      expect(quota.reserve(b, outgoing, rate, cap + 1, now), isNull);
      expect(quota.snapshot, same(sealed));
      expect(quota.dirty, isFalse);
      final crash = SyncQuota('owner', jsonDecode(jsonEncode(sealed)));
      expect(crash.reserve(b, outgoing, rate, 1, now), isNull);
      final replacement = quota.reserve(b, outgoing, rate, cap, now)!;
      expect(used(outgoing), 0);
      expect(replacement.permits(rate, now), isFalse);
      quota.saved(sealed);
      expect(quota.dirty, isTrue);
      expect(
        await replacement.ensure(() async => throw StateError('write')),
        isFalse,
      );
      expect(replacement.permits(rate, now), isFalse);
      expect(await replacement.ensure(() async {}), isTrue);
      expect(replacement.permits(rate, now), isTrue);
      replacement.commit();
      expect(quota.reserve(a, outgoing, rate, 1, now), isNull);
    },
  );

  test(
    'a paid refund can free a slot without releasing other traffic',
    () async {
      for (var i = 0; i < 32; i++) {
        final key = i.toRadixString(16).padLeft(64, '0');
        final grant = quota.reserve(key, outgoing, QuotaRate.steady, 1, now)!;
        expect(await grant.ensure(() async {}), isTrue);
        grant.refund();
        if (i != 31) {
          quota.reserve(key, files, QuotaRate.file, 1, now)!.commit();
        }
      }
      final crash = SyncQuota('owner', quota.snapshot);
      expect(crash.reserve(a, incoming, QuotaRate.fast, 1, now), isNull);
      final admitted = quota.reserve(a, incoming, QuotaRate.fast, 1, now)!;
      final rows = (quota.snapshot![3] as List).cast<List>();
      expect(rows, hasLength(32));
      expect(rows.where((row) => row[files.index + 1] != 0), hasLength(31));
      expect(
        rows.map((row) => row.first),
        isNot(contains('1f'.padLeft(64, '0'))),
      );
      expect(quota.reserve(b, incoming, QuotaRate.fast, 1, now), isNull);
      expect(admitted.durable, isFalse);
      expect(
        quota.reserve(a, outgoing, QuotaRate.steady, 32 * mib, now),
        isNotNull,
      );
    },
  );

  for (final (flow, rate, cap) in [
    (outgoing, QuotaRate.metered, 8 * mib),
    (files, QuotaRate.file, 1024 * mib),
  ]) {
    test('only unused bytes can move between peers for ${flow.name}', () async {
      final first = quota.reserve(a, flow, rate, 1, now)!;
      expect(await first.ensure(() async {}), isTrue);
      final original = quota.snapshot;
      quota.saved(original);
      expect(quota.reserve(b, flow, rate, cap, now), isNull);
      expect(quota.snapshot, same(original));
      expect(quota.dirty, isFalse);
      final reopened = SyncQuota('owner', jsonDecode(jsonEncode(original)));
      expect(reopened.reserve(b, flow, rate, cap - 1, now), isNull);
      final rest = quota.reserve(b, flow, rate, cap - 1, now)!;
      expect(used(flow), 1);
      expect(first.permits(rate, now), isTrue);
      expect(rest.permits(rate, now), isFalse);
      expect(
        await rest.ensure(() async => throw StateError('write')),
        isFalse,
      );
      expect(rest.permits(rate, now), isFalse);
      expect(await rest.ensure(() async {}), isTrue);
      expect(rest.permits(rate, now), isTrue);
      expect(quota.reserve(a, flow, rate, 1, now), isNull);
      final full = SyncQuota('owner', jsonDecode(jsonEncode(quota.snapshot)));
      expect(full.reserve(a, flow, rate, 1, now), isNull);
      first.refund();
      expect(quota.reserve(a, flow, rate, 1, now), isNotNull);
      expect(quota.reserve(b, flow, rate, 1, now), isNull);
    });
  }

  test('a refund under fast mode can cover the same metered peer', () async {
    const rate = QuotaRate.metered;
    const cap = 8 * mib;
    final original = quota.reserve(a, outgoing, QuotaRate.fast, cap + 1, now)!;
    expect(await original.ensure(() async {}), isTrue);
    expect(quota.reserve(a, outgoing, rate, 1, now), isNull);
    original.refund();
    final sealed = quota.snapshot;
    expect(quota.reserve(a, outgoing, rate, cap + 1, now), isNull);
    expect(quota.snapshot, same(sealed));
    final next = quota.reserve(a, outgoing, rate, cap, now)!;
    expect(next.permits(rate, now), isTrue);
    expect(used(outgoing), cap);
    expect(quota.reserve(b, outgoing, rate, 1, now), isNull);
    final crash = SyncQuota('owner', sealed);
    expect(crash.reserve(a, outgoing, rate, 1, now), isNull);
  });

  test('malformed, foreign and overfull ledgers cannot reset allowances', () {
    final row = [a, 1, 2, 3, 4];
    for (final record in [
      false,
      [1.0, 'owner', 0, []],
      [2, 'owner', 0, []],
      [
        1,
        'other',
        0,
        [row],
      ],
      [1, 'owner', -1, []],
      [
        1,
        'owner',
        0,
        [row, row],
      ],
      [
        1,
        'owner',
        0,
        [
          [a, -1, 0, 0, 0],
        ],
      ],
      [
        1,
        'owner',
        0,
        [
          [a, 256 * mib, 0, 0, 0],
          [b, 1, 0, 0, 0],
        ],
      ],
      [1, 'owner', 0, List.filled(33, row)],
    ]) {
      final blocked = SyncQuota('owner', record);
      expect(blocked.locked, isTrue);
      expect(blocked.reserve(a, incoming, QuotaRate.fast, 1, now), isNull);
    }
    for (var i = 0; i < 32; i++) {
      quota
          .reserve(
            i.toRadixString(16).padLeft(64, '0'),
            incoming,
            QuotaRate.steady,
            1,
            now,
          )!
          .commit();
    }
    expect(quota.reserve(a, incoming, QuotaRate.steady, 1, now), isNull);
  });
}
