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
    if (mode != null) expect(SyncQuota.isNative, mode == '1');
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

  test('malformed, foreign and overfull ledgers cannot reset allowances', () {
    final row = [a, 1, 2, 3, 4];
    for (final record in [
      false,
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
