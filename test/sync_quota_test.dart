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

  group('outstanding file range budget', () {
    const cap = 1024 * mib;
    const block = 4 * mib;
    final date = DateTime.utc(2026, 12, 29, 12);
    const received = QuotaFlow.receivedFile;
    final midnight = DateTime.utc(2026, 12, 30);

    Future<void> spend(int bytes) async {
      final paid = quota.reserve(
        a,
        received,
        QuotaRate.file,
        bytes,
        date,
        batch: false,
      )!;
      expect(await paid.ensure(() async {}), isTrue);
      paid.commit();
    }

    test('a hedge counts once and cancellation wakes held requests', () async {
      final window = Platform.environment['CONEST_QUOTA_WINDOW_NATIVE'];
      if (window != null) expect(SyncQuota.nativePullWindow, window == '1');
      await spend(cap - block);
      final file = Object();
      final first = (file, 0);
      final second = (file, 1);
      expect(
        quota.filePullDelay(block, date, peer: a, range: first),
        Duration.zero,
      );
      final retire = quota.trackFilePull(first, block)!;
      expect(
        quota.filePullDelay(block, date, peer: a, range: first),
        Duration.zero,
      );
      final hedge = quota.trackFilePull(first, block)!;
      var wakes = 0;
      expect(
        quota.filePullDelay(
          block,
          date,
          peer: a,
          range: second,
          onRelease: () => wakes++,
        ),
        midnight.difference(date),
      );
      retire();
      await Future<void>.delayed(Duration.zero);
      expect(wakes, 0, reason: 'The other copy still owns the same range.');
      hedge();
      hedge();
      await Future<void>.delayed(Duration.zero);
      expect(wakes, 1);
      expect(
        quota.filePullDelay(block, date, peer: a, range: second),
        Duration.zero,
      );
    });

    test('a distinct file shares the same outstanding allowance', () async {
      await spend(cap - 2 * block);
      final one = (Object(), 0);
      final two = (Object(), 0);
      final three = (Object(), 0);
      final finishOne = quota.trackFilePull(one, block)!;
      expect(
        quota.filePullDelay(block, date, peer: b, range: two),
        Duration.zero,
      );
      final finishTwo = quota.trackFilePull(two, block)!;
      expect(
        quota.filePullDelay(block, date, peer: b, range: three),
        midnight.difference(date),
      );
      finishOne();
      expect(
        quota.filePullDelay(block, date, peer: b, range: three),
        Duration.zero,
      );
      finishTwo();
    });

    test(
      'a funded receipt replaces its in-flight occupancy until refund',
      () async {
        await spend(cap - 2 * block);
        final one = (Object(), 0);
        final two = (Object(), 0);
        final three = (Object(), 0);
        final finishOne = quota.trackFilePull(one, block)!;
        final finishTwo = quota.trackFilePull(two, block)!;
        final paid = quota.reserve(
          a,
          received,
          QuotaRate.file,
          block,
          date,
          batch: false,
          range: one,
        )!;
        expect(quota.receivingFileRange(one), isTrue);
        expect(
          quota.reserve(
            b,
            received,
            QuotaRate.file,
            block,
            date,
            batch: false,
            range: one,
          ),
          isNull,
        );
        expect(
          quota.filePullDelay(block, date, peer: a, range: three),
          midnight.difference(date),
        );
        expect(await paid.ensure(() async {}), isTrue);
        paid.refund();
        expect(quota.receivingFileRange(one), isFalse);
        expect(
          quota.filePullDelay(block, date, peer: a, range: three),
          midnight.difference(date),
        );
        finishOne();
        expect(
          quota.filePullDelay(block, date, peer: a, range: three),
          Duration.zero,
        );
        finishTwo();
      },
    );

    test(
      'committed bytes cannot be counted again through the live lease',
      () async {
        await spend(cap - 2 * block);
        final one = (Object(), 0);
        final two = (Object(), 0);
        final finishOne = quota.trackFilePull(one, block)!;
        final paid = quota.reserve(
          a,
          received,
          QuotaRate.file,
          block,
          date,
          batch: false,
          range: one,
        )!;
        expect(await paid.ensure(() async {}), isTrue);
        paid.commit();
        expect(
          quota.filePullDelay(block, date, peer: a, range: two),
          Duration.zero,
        );
        final finishTwo = quota.trackFilePull(two, block)!;
        expect(
          quota.filePullDelay(block, date, peer: a, range: (Object(), 0)),
          midnight.difference(date),
        );
        finishOne();
        expect(
          quota.filePullDelay(block, date, peer: a, range: (Object(), 0)),
          midnight.difference(date),
        );
        finishTwo();
      },
    );

    test(
      'a live request crosses midnight and a restored ledger forgets its lease',
      () async {
        await spend(cap - block);
        final old = (Object(), 0);
        final next = (Object(), 0);
        final retire = quota.trackFilePull(old, block)!;
        expect(
          quota.filePullDelay(cap, midnight, peer: b, range: next),
          const Duration(days: 1),
        );
        expect(
          quota.filePullDelay(cap - block, midnight, peer: b, range: next),
          Duration.zero,
        );
        final reopened = SyncQuota(
          'owner',
          jsonDecode(jsonEncode(quota.snapshot)),
        );
        expect(
          reopened.filePullDelay(cap, midnight, peer: b, range: next),
          Duration.zero,
        );
        retire();
        expect(
          quota.filePullDelay(cap, midnight, peer: b, range: next),
          Duration.zero,
        );
      },
    );

    test(
      'closing the account retires callbacks and pending receipts',
      () async {
        await spend(cap - block);
        final first = (Object(), 0);
        final release = quota.trackFilePull(first, block)!;
        var woke = false;
        quota.filePullDelay(
          block,
          date,
          peer: a,
          range: (Object(), 0),
          onRelease: () => woke = true,
        );
        final paid = quota.reserve(
          a,
          received,
          QuotaRate.file,
          block,
          date,
          batch: false,
          range: first,
        )!;
        quota.close();
        release();
        paid.refund();
        await Future<void>.delayed(Duration.zero);
        expect(woke, isFalse);
        expect(quota.filePullDelay(block, date, peer: a), isNull);
      },
    );
  });

  int used(QuotaFlow flow) =>
      ((quota.snapshot![3] as List).first as List)[flow.index + 1];

  Future<(VaultStore Function(), Future<void> Function())> openDisk() async {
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

    return (store, persist);
  }

  test('directional usage shows pending spends without consuming credit', () {
    final active = quota.reserve(a, incoming, QuotaRate.steady, 41, now)!;
    quota.reserve(b, incoming, QuotaRate.steady, 59, now)!.commit();
    quota.reserve(a, outgoing, QuotaRate.steady, 8 * mib, now)!.commit();
    quota.reserve(a, files, QuotaRate.file, 512, now)!.commit();
    quota.reserve(b, QuotaFlow.receivedFile, QuotaRate.file, 7, now)!.commit();
    final sealed = quota.snapshot;
    final sample = quota.usage(now, QuotaRate.metered)!;
    expect(sample.receivedHistory, 100);
    expect(sample.sentHistory, sample.historyLimit);
    expect(sample.fileLimit, 1024 * mib);
    expect(sample.sentFile, 512);
    expect(sample.receivedFile, 7);
    expect(quota.usage(now, QuotaRate.held)!.historyLimit, isNull);
    expect(quota.usage(now, QuotaRate.fast)!.historyLimit, 256 * mib);
    final tomorrow = now.add(const Duration(minutes: 1));
    expect(quota.usage(tomorrow, QuotaRate.steady)!.sentHistory, 0);
    expect(quota.snapshot, same(sealed));
    expect(active.current, isTrue);
    active.refund();
    expect(quota.usage(now, QuotaRate.steady)!.receivedHistory, 59);
    final restored = SyncQuota('owner', sealed);
    expect(
      restored.usage(now, QuotaRate.steady)!.receivedHistory,
      greaterThan(100),
    );
    expect(
      restored.usage(now.subtract(const Duration(days: 1)), QuotaRate.steady),
      isNull,
    );
    expect(SyncQuota('other', sealed).usage(now, QuotaRate.steady), isNull);
    quota.close();
    expect(quota.usage(now, QuotaRate.steady), isNull);
  });

  test('file pulls preview shared spending without touching the ledger', () {
    const receive = QuotaFlow.receivedFile;
    const rate = QuotaRate.file;
    const cap = 1024 * mib;
    const midnight = Duration(minutes: 1);
    final tomorrow = now.add(midnight);
    expect(quota.filePullDelay(0, now), isNull);
    expect(quota.filePullDelay(cap + 1, now), isNull);
    expect(quota.filePullDelay(cap, now), Duration.zero);
    expect(quota.snapshot, isNull);
    quota.reserve(a, files, rate, cap, now)!.commit();
    quota.reserve(a, receive, rate, cap - 64, now)!.commit();
    final sealed = quota.snapshot;
    // The final 64 bytes are usable, despite another peer's prepayment.
    expect(quota.filePullDelay(64, now), Duration.zero);
    expect(quota.filePullDelay(65, now), midnight);
    expect(quota.filePullDelay(cap, tomorrow), Duration.zero);
    expect(quota.snapshot, same(sealed));
    final restored = SyncQuota('owner', sealed);
    expect(restored.filePullDelay(1, now), midnight);
    expect(restored.filePullDelay(1, tomorrow), Duration.zero);
    expect(SyncQuota('other', sealed).filePullDelay(1, tomorrow), isNull);
    final pending = quota.reserve(b, receive, rate, 64, now)!;
    expect(quota.filePullDelay(64, now), const Duration(seconds: 30));
    pending.refund();
    pending.refund();
    expect(quota.filePullDelay(64, now), Duration.zero);
    quota.reserve(b, receive, rate, 64, now)!.commit();
    expect(quota.filePullDelay(1, now), midnight);
    quota.close();
    expect(quota.filePullDelay(1, tomorrow), isNull);
  });

  test('file preflight cannot spend a replacement peer’s occupied slot', () {
    const receive = QuotaFlow.receivedFile;
    final tomorrow = now.add(const Duration(minutes: 1));
    String key(int i) => i.toRadixString(16).padLeft(64, '0');
    for (var i = 0; i < 32; i++) {
      quota.reserve(key(i), outgoing, QuotaRate.steady, 1, now)!.commit();
    }
    final sealed = quota.snapshot;
    for (final ledger in [quota, SyncQuota('owner', sealed)]) {
      final image = ledger.snapshot;
      expect(ledger.needsFilePeer, isTrue);
      expect(ledger.hasFileSlot(key(6)), isTrue);
      expect(ledger.hasFileSlot(a), isFalse);
      expect(ledger.filePullDelay(1, now, peer: key(6)), Duration.zero);
      expect(ledger.filePullDelay(1, now, peer: a), const Duration(minutes: 1));
      expect(ledger.reserve(a, receive, QuotaRate.file, 1, now), isNull);
      expect(ledger.filePullDelay(1, tomorrow, peer: a), Duration.zero);
      expect(ledger.snapshot, same(image));
      final last = ledger.reserve(key(6), receive, QuotaRate.file, 1, now)!;
      last.commit();
      expect(ledger.filePullDelay(1, now, peer: a), const Duration(minutes: 1));
      final rollover = ledger.reserve(a, receive, QuotaRate.file, 1, tomorrow)!;
      rollover.refund();
      expect(ledger.filePullDelay(1, now, peer: a), const Duration(minutes: 1));
    }
  });

  test('any direction can refund the last provisional peer slot', () async {
    for (var i = 0; i < 31; i++) {
      final key = i.toRadixString(16).padLeft(64, '0');
      quota.reserve(key, incoming, QuotaRate.steady, 1, now)!.commit();
    }
    final paid = quota.reserve(b, files, QuotaRate.file, 1, now)!;
    expect(await paid.ensure(() async {}), isTrue);
    expect(quota.filePullDelay(1, now, peer: a), const Duration(seconds: 30));
    expect(quota.filePullDelay(1, now, peer: b), Duration.zero);
    final midnight = now.add(const Duration(minutes: 1));
    expect(
      quota.filePullDelay(
        1,
        midnight.subtract(const Duration(milliseconds: 1)),
        peer: a,
      ),
      const Duration(milliseconds: 1),
    );
    final restored = SyncQuota('owner', quota.snapshot);
    expect(restored.filePullDelay(1, now, peer: a), const Duration(minutes: 1));
    paid.refund();
    paid.refund();
    expect(quota.hasFileSlot(a), isTrue);
    final sealed = quota.snapshot;
    expect(quota.filePullDelay(1, now, peer: a), Duration.zero);
    expect(quota.snapshot, same(sealed));
    final fresh = quota.reserve(
      a,
      QuotaFlow.receivedFile,
      QuotaRate.file,
      1,
      now,
    )!;
    expect(fresh.durable, isFalse);
    fresh.commit();
    expect(quota.filePullDelay(1, now, peer: b), const Duration(minutes: 1));
  });

  test('retired file tickets cannot keep a later day on short retries', () {
    const cap = 1024 * mib;
    const receive = QuotaFlow.receivedFile;
    const rate = QuotaRate.file;
    final tomorrow = now.add(const Duration(days: 1));
    final old = quota.reserve(a, receive, rate, cap, now)!;
    final live = quota.reserve(b, receive, rate, cap, tomorrow)!;
    old.commit();
    old.refund();
    expect(quota.filePullDelay(1, tomorrow), const Duration(seconds: 30));
    live.commit();
    expect(quota.filePullDelay(1, tomorrow), const Duration(minutes: 1));
    expect(quota.filePullDelay(1, now), const Duration(minutes: 1));
  });

  test('native and compatibility quota boundaries', () {
    final preview = Platform.environment['CONEST_QUOTA_PULL_NATIVE'];
    if (preview != null) expect(SyncQuota.nativeFilePull, preview == '1');
    final mode = Platform.environment['CONEST_QUOTA_NATIVE'];
    if (mode != null) {
      final version = switch (mode) {
        '0' => 0,
        'v1' => 1,
        'v2' => 2,
        '1' => 3,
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
      final (store, persist) = await openDisk();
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

  test('vault serialization cannot change a captured byte allowance', () {
    const rate = QuotaRate.metered;
    quota.reserve(a, outgoing, rate, 8 * mib, now)!.commit();
    final captured = quota.snapshot;
    final vault = VaultSnapshot.empty().copyWith(syncQuota: captured);
    final record = vault.toJson()['syncQuotaV1'] as List;
    final rows = record[3] as List;
    final row = rows.single as List;
    expect(() => row[2] = 0, throwsUnsupportedError);
    expect(() => rows.clear(), throwsUnsupportedError);
    expect(() => record[2] = 0, throwsUnsupportedError);
    expect(quota.snapshot, same(captured));
    final saved = VaultSnapshot.fromJson(
      jsonDecode(jsonEncode(vault.toJson())),
    );
    final reopened = SyncQuota('owner', saved.syncQuota);
    expect(reopened.locked, isFalse);
    expect(reopened.reserve(b, outgoing, rate, 1, now), isNull);
  });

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
    expect(
      await retry.ensure(() async {
        writes++;
      }),
      isTrue,
    );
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

  for (final reason in ['cancelled', 'failed', 'late write']) {
    test(
      'a $reason rollover retains the prior allowance after correction',
      () async {
        const rate = QuotaRate.metered;
        final tomorrow = now.add(const Duration(minutes: 1));
        final full = quota.reserve(a, outgoing, rate, 8 * mib, now)!;
        expect(await full.ensure(() async {}), isTrue);
        full.commit();
        final old = quota.reserve(a, incoming, rate, 1, now)!;
        expect(await old.ensure(() async {}), isTrue);
        quota.saved(quota.snapshot);
        final next = quota.reserve(b, incoming, rate, 1, tomorrow)!;
        final record = quota.snapshot;
        final writing = Completer<void>();
        final waiting = reason == 'late write'
            ? next.ensure(() => writing.future)
            : null;
        if (reason == 'failed') {
          expect(
            await next.ensure(
              () async => throw const FileSystemException('full'),
            ),
            isFalse,
          );
        }
        next.refund();
        next.refund();
        quota.trim();
        expect(old.current, isFalse);
        expect(old.permits(rate, now), isFalse);
        if (waiting != null) {
          quota.saved(record);
          writing.complete();
          expect(await waiting, isFalse);
          expect(quota.dirty, isTrue);
        }
        final reopened = SyncQuota(
          'owner',
          jsonDecode(jsonEncode(quota.snapshot)),
        );
        for (final ledger in [quota, reopened]) {
          expect(ledger.reserve(b, outgoing, rate, 1, now), isNull);
          final retry = ledger.reserve(a, incoming, rate, 1, now)!;
          expect(retry.durable, isFalse);
          expect(await retry.ensure(() async {}), isTrue);
          expect(retry.permits(rate, now), isTrue);
          expect(
            ledger.reserve(b, outgoing, rate, 8 * mib, tomorrow),
            isNotNull,
          );
        }
      },
    );
  }

  test('a prepaid rollover must survive a correction before handoff', () async {
    const rate = QuotaRate.metered;
    quota.reserve(a, outgoing, rate, 8 * mib, now)!.commit();
    final tomorrow = now.add(const Duration(minutes: 1));
    final grant = quota.reserve(b, incoming, rate, 1, tomorrow)!;
    expect(await grant.ensure(() async => quota.saved(quota.snapshot)), isTrue);
    expect(grant.permits(rate, tomorrow), isTrue);
    expect(grant.permits(rate, now), isFalse);
    grant.refund();
    quota.trim();
    expect(quota.dirty, isTrue);
    expect(quota.reserve(a, outgoing, rate, 1, now), isNull);
    final reopened = SyncQuota('owner', jsonDecode(jsonEncode(quota.snapshot)));
    expect(reopened.reserve(b, outgoing, rate, 1, now), isNull);
    expect(reopened.reserve(b, incoming, rate, 8 * mib, now), isNotNull);
  });

  test('a paid pending handoff survives another abandoned day', () async {
    const rate = QuotaRate.metered;
    quota.reserve(a, outgoing, rate, 1, now)!.commit();
    final tomorrow = now.add(const Duration(minutes: 1));
    final grant = quota.reserve(b, outgoing, rate, 8 * mib, tomorrow)!;
    expect(await grant.ensure(() async {}), isTrue);
    expect(grant.permits(rate, tomorrow), isTrue);
    final later = tomorrow.add(const Duration(days: 1));
    final next = quota.reserve(a, incoming, rate, 1, later)!;
    grant.commit();
    next.refund();
    expect(quota.reserve(a, outgoing, rate, 1, tomorrow), isNull);
    expect(quota.reserve(b, outgoing, rate, 8 * mib, later), isNotNull);
  });

  test(
    'encrypted flush retains a spent day after prepaid cancellation',
    () async {
      final (store, persist) = await openDisk();
      const rate = QuotaRate.metered;
      final today = quota.reserve(a, outgoing, rate, 8 * mib, now)!;
      expect(await today.ensure(persist), isTrue);
      today.commit();
      final tomorrow = now.add(const Duration(minutes: 1));
      final next = quota.reserve(b, incoming, rate, 1, tomorrow)!;
      expect(await next.ensure(persist), isTrue);
      expect(quota.dirty, isFalse);
      next.refund();
      quota.trim();
      expect(quota.dirty, isTrue);
      await persist();
      final reopened = SyncQuota('owner', (await store().load()).syncQuota);
      expect(reopened.locked, isFalse);
      expect(reopened.reserve(b, outgoing, rate, 1, now), isNull);
      expect(reopened.reserve(b, incoming, rate, 8 * mib, now), isNotNull);
      expect(reopened.reserve(a, outgoing, rate, 8 * mib, tomorrow), isNotNull);
    },
  );

  group('metered recovery', () {
    const rate = QuotaRate.metered;
    const cap = 8 * mib;
    final c = 'c' * 64;
    final tomorrow = now.add(const Duration(minutes: 1));
    final later = tomorrow.add(const Duration(days: 1));

    for (final outcome in ['failed', 'late', 'prepaid']) {
      test('first unused $outcome grant allows a corrected day', () async {
        final (store, persist) = await openDisk();
        final grant = quota.reserve(a, outgoing, rate, 1, tomorrow)!;
        final before = quota.snapshot;
        final pending = Completer<void>();
        final waiting = outcome == 'late'
            ? grant.ensure(() => pending.future)
            : null;
        if (outcome == 'failed') {
          expect(
            await grant.ensure(() async => throw const FileSystemException()),
            isFalse,
          );
        } else if (outcome == 'prepaid') {
          expect(await grant.ensure(persist), isTrue);
        }
        expect(quota.reserve(a, outgoing, rate, 1, now), isNull);
        grant.refund();
        if (outcome == 'prepaid') {
          final sealed = SyncQuota('owner', (await store().load()).syncQuota);
          expect(sealed.reserve(a, outgoing, rate, 1, now), isNull);
          quota.trim();
        }
        expect(quota.snapshot, isNotNull);
        await persist();
        final reopened = SyncQuota('owner', (await store().load()).syncQuota);
        for (final ledger in [quota, reopened]) {
          final retry = ledger.reserve(a, outgoing, rate, cap, now)!;
          if (waiting != null && identical(ledger, quota)) {
            quota.saved(before);
            pending.complete();
            expect(await waiting, isFalse);
            expect(quota.dirty, isTrue);
          }
          expect(retry.durable, isFalse);
          expect(await retry.ensure(() async {}), isTrue);
          expect(retry.permits(rate, now), isTrue);
          retry.commit();
          expect(ledger.reserve(b, outgoing, rate, 1, now), isNull);
        }
      });
    }

    test('two abandoned first days cannot retain an unfunded grant', () async {
      final pending = Completer<void>();
      final first = quota.reserve(a, outgoing, rate, 128, tomorrow)!;
      final write = first.ensure(() => pending.future);
      final next = quota.reserve(b, incoming, rate, 1, later)!;
      first.refund();
      next.refund();
      quota.trim();
      pending.complete();
      expect(await write, isFalse);
      final reopened = SyncQuota(
        'owner',
        jsonDecode(jsonEncode(quota.snapshot)),
      );
      for (final ledger in [quota, reopened]) {
        expect(ledger.reserve(c, outgoing, rate, cap, now), isNotNull);
      }
    });

    test(
      'a possibly handed off first day survives repeated rollovers',
      () async {
        final first = quota.reserve(a, outgoing, rate, cap, tomorrow)!;
        expect(await first.ensure(() async {}), isTrue);
        expect(first.permits(rate, tomorrow), isTrue);
        quota.reserve(b, incoming, rate, 1, later)!.refund();
        first.commit();
        quota.reserve(b, incoming, rate, 1, later)!.refund();
        quota.trim();
        final reopened = SyncQuota(
          'owner',
          jsonDecode(jsonEncode(quota.snapshot)),
        );
        for (final ledger in [quota, reopened]) {
          expect(ledger.reserve(c, outgoing, rate, 1, tomorrow), isNull);
          expect(ledger.reserve(c, outgoing, rate, 1, now), isNull);
        }
      },
    );

    test('an empty epoch never inherits an abandoned write', () async {
      final first = quota.reserve(a, outgoing, rate, 1, tomorrow)!;
      final pending = Completer<void>();
      final saving = first.ensure(() => pending.future);
      first.refund();
      final epoch = DateTime.utc(1970);
      final next = quota.reserve(a, outgoing, rate, 1, epoch)!;
      var writes = 0;
      final retry = next.ensure(() async {
        writes++;
      });
      pending.complete();
      expect(await saving, isFalse);
      expect(await retry, isTrue);
      expect(writes, 1);
    });

    test('fresh correction preserves same-day prepaid reuse', () async {
      quota.reserve(a, outgoing, rate, 1, tomorrow)!.refund();
      final first = quota.reserve(a, outgoing, rate, 1, now)!;
      expect(await first.ensure(() async {}), isTrue);
      first.refund();
      expect(quota.reserve(a, outgoing, rate, 1, now)!.durable, isTrue);
    });

    test('a different pending flow still protects the first day', () {
      final one = quota.reserve(a, outgoing, rate, 1, tomorrow)!;
      final two = quota.reserve(b, files, QuotaRate.file, 1, tomorrow)!;
      one.refund();
      quota.trim();
      expect(quota.reserve(a, outgoing, rate, 1, now), isNull);
      expect(two.current, isTrue);
      two.refund();
      expect(quota.reserve(a, outgoing, rate, 1, now), isNotNull);
    });

    test('zero rows imported from older ledgers cannot prove freshness', () {
      final day =
          tomorrow.millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;
      for (final rows in [
        [],
        [
          [a, 0, 0, 0, 0],
        ],
      ]) {
        final ledger = SyncQuota('owner', [1, 'owner', day, rows]);
        expect(ledger.reserve(a, outgoing, rate, 1, now), isNull);
        ledger.reserve(b, outgoing, rate, 1, tomorrow)!.refund();
        ledger.trim();
        expect(ledger.reserve(a, outgoing, rate, 1, now), isNull);
      }
    });

    Future<QuotaTicket> prepay(Future<void> Function() persist) async {
      final full = quota.reserve(a, outgoing, rate, cap, now)!;
      expect(await full.ensure(persist), isTrue);
      full.commit();
      final grant = quota.reserve(b, outgoing, rate, 128, tomorrow)!;
      expect(await grant.ensure(persist), isTrue);
      expect(grant.permits(rate, now), isFalse);
      return grant;
    }

    for (final before in ['handoff', 'refund flush']) {
      test('restart before $before keeps the spent day closed', () async {
        final (store, persist) = await openDisk();
        final grant = await prepay(persist);
        if (before == 'refund flush') {
          grant.refund();
          expect(quota.dirty, isTrue);
        }
        // Reopen the last encrypted write, even if a refund changed memory.
        quota.close();
        quota = SyncQuota('owner', (await store().load()).syncQuota);
        expect(quota.reserve(c, outgoing, rate, 1, now), isNull);
        expect(quota.reserve(c, outgoing, rate, cap, tomorrow), isNull);
        final retry = quota.reserve(c, outgoing, rate, 128, tomorrow)!;
        expect(await retry.ensure(persist), isTrue);
        expect(retry.permits(rate, now), isFalse);
        expect(retry.permits(rate, tomorrow), isTrue);
        retry.commit();
        expect(quota.reserve(a, outgoing, rate, 1, now), isNotNull);
        expect(quota.reserve(c, outgoing, rate, cap, later), isNotNull);
      });
    }

    test('a second abandoned rollover keeps the spent day closed', () async {
      final pending = await prepay(() async => quota.saved(quota.snapshot));
      final next = quota.reserve(a, outgoing, rate, 128, later)!;
      expect(
        await next.ensure(() async => throw const FileSystemException('full')),
        isFalse,
      );
      pending.refund();
      next.refund();
      quota.trim();
      final reopened = SyncQuota(
        'owner',
        jsonDecode(jsonEncode(quota.snapshot)),
      );
      for (final ledger in [quota, reopened]) {
        expect(ledger.reserve(c, outgoing, rate, 1, now), isNull);
        expect(ledger.reserve(c, outgoing, rate, cap, tomorrow), isNull);
        expect(ledger.reserve(c, outgoing, rate, 128, tomorrow), isNotNull);
      }
    });
  });

  test('an old write cannot acknowledge a reissued same-day ticket', () async {
    const rate = QuotaRate.metered;
    final first = quota.reserve(a, incoming, rate, 1, now)!;
    final oldWrite = Completer<void>();
    final waiting = first.ensure(() => oldWrite.future);
    final tomorrow = now.add(const Duration(minutes: 1));
    quota.reserve(b, outgoing, rate, 1, tomorrow)!.refund();
    final retry = quota.reserve(a, incoming, rate, 1, now)!;
    final newWrite = Completer<void>();
    final saving = retry.ensure(() => newWrite.future);
    oldWrite.complete();
    expect(await waiting, isFalse);
    expect(first.current, isFalse);
    expect(retry.durable, isFalse);
    newWrite.complete();
    expect(await saving, isTrue);
    expect(retry.permits(rate, now), isTrue);
  });

  test('only the final unconfirmed refund can undo a rollover', () async {
    const rate = QuotaRate.metered;
    quota.reserve(a, outgoing, rate, 8 * mib, now)!.commit();
    final tomorrow = now.add(const Duration(minutes: 1));
    final next = quota.reserve(a, outgoing, rate, 1, tomorrow)!;
    final other = quota.reserve(b, files, QuotaRate.file, 1, tomorrow)!;
    next.refund();
    expect(other.current, isTrue);
    expect(quota.reserve(a, outgoing, rate, 1, now), isNull);
    other.refund();
    expect(quota.reserve(a, outgoing, rate, 1, now), isNull);
    final paid = quota.reserve(a, incoming, rate, 1, tomorrow)!;
    expect(await paid.ensure(() async {}), isTrue);
    paid.commit();
    next.refund();
    expect(quota.reserve(a, outgoing, rate, 8 * mib, now), isNotNull);
    expect(quota.reserve(b, outgoing, rate, 1, tomorrow), isNull);
  });

  test('several abandoned days retain only the last charged ledger', () {
    const rate = QuotaRate.metered;
    quota.reserve(a, outgoing, rate, 8 * mib, now)!.commit();
    final abandoned = <QuotaTicket>[];
    for (var days = 1; days <= 60; days++) {
      final then = now.add(Duration(days: days));
      abandoned.add(quota.reserve(a, incoming, rate, 1, then)!);
    }
    for (final grant in abandoned.reversed) {
      grant.refund();
      expect(grant.current, isFalse);
    }
    expect(quota.reserve(b, outgoing, rate, 1, now), isNull);
    final tomorrow = now.add(const Duration(days: 1));
    expect(quota.reserve(a, outgoing, rate, 8 * mib, tomorrow), isNotNull);
  });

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
      expect(await rest.ensure(() async => throw StateError('write')), isFalse);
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
