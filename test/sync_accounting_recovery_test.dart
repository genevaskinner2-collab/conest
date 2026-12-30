import 'dart:convert';
import 'dart:io';

import 'package:conest/src/models.dart';
import 'package:conest/src/storage.dart';
import 'package:conest/src/sync/quota.dart';
import 'package:conest/src/vault_envelope.dart';
import 'package:conest/src/vault_cipher.dart';
import 'package:cryptography/cryptography.dart'
    show Mac, SecretBox, SecretBoxAuthenticationError;
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

// The compatibility harness injects the pinned public canary's VaultStore.
// Ordinary test runs emulate the fields its locale edit omits.
Future<void> Function(Directory)? legacyWriter;

final class _CountedKey implements VaultKeyProvider {
  _CountedKey(this.provider);
  final VaultKeyProvider provider;
  int reads = 0;
  @override
  Future<List<int>> readOrCreateKey() {
    reads++;
    return provider.readOrCreateKey();
  }

  @override
  Future<void> clear() => provider.clear();
}

void main() {
  const mib = 1 << 20;
  const cap = 8 * mib;
  const metered = QuotaRate.metered;
  const outgoing = QuotaFlow.sentHistory;
  final first = 'a' * 64;
  final other = 'b' * 64;
  final now = DateTime.utc(2026, 12, 30, 12);
  final tomorrow = now.add(const Duration(days: 1));
  late Directory root;
  late File vault;
  late FileVaultKeyProvider keys;
  late IdentityRecord identity;
  late String owner;
  late VaultSnapshot original;
  late VaultStore writer;
  late SyncQuota quota;

  VaultStore store() =>
      VaultStore(vaultFileProvider: () async => vault, keyProvider: keys);

  Future<Map<String, dynamic>> body() async =>
      jsonDecode(
            utf8.decode(
              await VaultEnvelope.decode(
                await vault.readAsBytes(),
                key: await keys.readOrCreateKey(),
              ),
            ),
          )
          as Map<String, dynamic>;

  File usage() => File('${vault.path}.sync-usage/$owner');
  File receipt() => File('${vault.path}.sync-bound/$owner');
  var nonce = 0;
  Future<void> writeBody(Map<String, dynamic> image) async {
    await vault.writeAsBytes(
      await VaultEnvelope.encode(
        utf8.encode(jsonEncode(image)),
        key: await keys.readOrCreateKey(),
        nonce: List.filled(12, ++nonce),
      ),
      flush: true,
    );
  }

  Future<void> legacySave() async {
    final write = legacyWriter;
    if (write != null) {
      await write(root);
    } else {
      final image = await body();
      image.remove('syncQuotaV1');
      image.remove('syncAccountingV2');
      image.remove('historyServiceV1');
      image['localeCode'] = 'ru';
      await writeBody(image);
    }
    final edited = await body();
    expect(edited['localeCode'], 'ru');
    expect(edited.containsKey('syncQuotaV1'), isFalse);
    expect(edited.containsKey('syncAccountingV2'), isFalse);
  }

  Future<void> persist() async {
    final snapshot = quota.snapshot;
    await writer.save(original.copyWith(syncQuota: snapshot));
    quota.saved(snapshot);
  }

  Future<QuotaTicket> fund(int bytes, {DateTime? at}) async {
    final grant = quota.reserve(first, outgoing, metered, bytes, at ?? now)!;
    expect(await grant.ensure(persist), isTrue);
    expect(grant.permits(metered, at ?? now), isTrue);
    return grant;
  }

  Future<SyncQuota> reopen() async {
    final disk = store();
    final restored = await disk.load();
    expect(restored.identity!.deviceId, identity.deviceId);
    return disk.openSyncQuota(owner, restored.syncQuota);
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('m33-metered-recovery-');
    vault = File('${root.path}/vault');
    keys = FileVaultKeyProvider(
      fileProvider: () async => File('${root.path}/key'),
    );
    identity = IdentityRecord.fromJson({
      'accountId': 'account',
      'deviceId': 'device',
      'displayName': 'Desktop',
      'createdAt': '2026-01-01T12:00:00Z',
      'publicKeyBase64': 'key',
      'privateKeyBase64': 'private',
      'safetyNumber': '',
    });
    owner = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              identity.accountId,
              identity.accountKeyPublicBase64,
              identity.deviceId,
              identity.publicKeyBase64,
              identity.signingPublicKeyBase64,
            ]),
          ),
        )
        .toString();
    original = VaultSnapshot.empty().copyWith(identity: identity);
    writer = store();
    quota = writer.openSyncQuota(owner, null);
    await writer.save(original);
  });
  tearDown(() => root.delete(recursive: true));

  test('7 MiB committed after backup rotation survives primary loss', () async {
    (await fund(7 * mib)).commit();
    expect(await File('${vault.path}.bak').exists(), isTrue);
    await vault.writeAsString('corrupt', flush: true);
    for (var i = 0; i < 2; i++) {
      final recovered = await reopen();
      expect(recovered.usage(now, metered)!.sentHistory, 7 * mib);
      expect(recovered.reserve(other, outgoing, metered, mib + 1, now), isNull);
      expect(recovered.reserve(other, outgoing, metered, mib, now), isNotNull);
    }
  });

  test('8 MiB spent before downgrade survives three legacy saves', () async {
    (await fund(cap)).commit();
    for (var i = 0; i < 3; i++) {
      await legacySave();
      final recovered = await reopen();
      expect(recovered.usage(now, metered)!.sentHistory, cap);
      expect(recovered.reserve(other, outgoing, metered, 1, now), isNull);
      expect(
        recovered.reserve(other, outgoing, metered, cap, tomorrow),
        isNotNull,
      );
    }
  });

  test('interrupted prepayment keeps charged and outstanding bytes', () async {
    (await fund(7 * mib)).commit();
    final pending = await fund(1);
    expect(pending.durable, isTrue);
    quota.close();
    pending.refund();
    await vault.writeAsString('corrupt', flush: true);
    final recovered = await reopen();
    const remaining = mib - 65536;
    expect(recovered.usage(now, metered)!.sentHistory, cap - remaining);
    expect(
      recovered.reserve(other, outgoing, metered, remaining + 1, now),
      isNull,
    );
    expect(
      recovered.reserve(other, outgoing, metered, remaining, now),
      isNotNull,
    );
  });

  test('only an acknowledged unused grant is refunded once', () async {
    (await fund(7 * mib)).commit();
    final pending = await fund(mib);
    pending.refund();
    pending.refund();
    pending.commit();
    quota.trim();
    expect((await reopen()).usage(now, metered)!.sentHistory, cap);
    await persist();
    final recovered = await reopen();
    expect(recovered.usage(now, metered)!.sentHistory, 7 * mib);
    expect(recovered.reserve(other, outgoing, metered, mib + 1, now), isNull);
    expect(recovered.reserve(other, outgoing, metered, mib, now), isNotNull);
  });

  test(
    'a refund remains committed after falling back to an older full grant',
    () async {
      (await fund(7 * mib)).commit();
      final pending = await fund(mib);
      pending.refund();
      quota.trim();
      await persist();
      await vault.writeAsString('corrupt', flush: true);
      for (var n = 0; n < 2; n++) {
        final restored = await reopen();
        expect(restored.usage(now, metered)!.sentHistory, 7 * mib);
        expect(
          restored.reserve(other, outgoing, metered, mib + 1, now),
          isNull,
        );
        expect(restored.reserve(other, outgoing, metered, mib, now), isNotNull);
      }
    },
  );

  test(
    'replaying an older save cannot refund newer committed traffic',
    () async {
      (await fund(7 * mib)).commit();
      final earlier = original.copyWith(syncQuota: quota.snapshot);
      (await fund(mib)).commit();
      await writer.save(earlier.copyWith(localeCode: 'ru'));
      expect((await reopen()).usage(now, metered)!.sentHistory, cap);
      await store().save(earlier.copyWith(localeCode: 'en'));
      expect((await reopen()).usage(now, metered)!.sentHistory, cap);
    },
  );

  for (final recharge in [true, false]) {
    test(
      'an unchanged accounting snapshot retires older saves, recharge=$recharge',
      () async {
        (await fund(7 * mib)).commit();
        final pending = recharge
            ? await fund(mib)
            : quota.reserve(first, outgoing, metered, mib, now)!;
        final before = await receipt().readAsBytes();
        final staleGrant = quota.snapshot;
        pending.refund();
        quota.trim();
        final staleRefund = quota.snapshot;
        if (recharge) {
          (await fund(mib)).commit();
        } else {
          await persist();
        }
        expect(await receipt().readAsBytes(), before);
        final expected = recharge ? cap : 7 * mib;
        expect((await reopen()).usage(now, metered)!.sentHistory, expected);
        await writer.save(
          original.copyWith(
            syncQuota: recharge ? staleRefund : staleGrant,
            localeCode: 'ru',
          ),
        );
        final restored = await reopen();
        expect(restored.usage(now, metered)!.sentHistory, expected);
        expect(
          restored.reserve(other, outgoing, metered, cap - expected + 1, now),
          isNull,
        );
        expect(await receipt().readAsBytes(), before);
      },
    );
  }

  test(
    'an unchanged receipt follows the latest live ledger on reopen',
    () async {
      (await fund(7 * mib)).commit();
      final abandoned = quota.reserve(first, outgoing, metered, mib, now)!;
      abandoned.refund();
      quota.trim();
      await persist();
      quota = writer.openSyncQuota(owner, quota.snapshot);
      final next = await fund(mib);
      next.refund();
      quota.trim();
      await persist();
      expect((await reopen()).usage(now, metered)!.sentHistory, 7 * mib);
    },
  );

  for (final serialized in [false, true]) {
    test(
      'a stale revision cannot undo a verified refund, serialized=$serialized',
      () async {
        (await fund(7 * mib)).commit();
        final pending = await fund(mib);
        final stale = serialized
            ? await store().load()
            : original.copyWith(syncQuota: quota.snapshot);
        pending.refund();
        quota.trim();
        await persist();
        expect((await reopen()).usage(now, metered)!.sentHistory, 7 * mib);
        await (serialized ? store() : writer).save(
          stale.copyWith(localeCode: 'ru'),
        );
        expect((await reopen()).usage(now, metered)!.sentHistory, 7 * mib);
      },
    );
  }

  test(
    'the independently retained receipt has its own authenticated role',
    () async {
      expect(await usage().exists(), isFalse);
      expect(await receipt().exists(), isFalse);
      (await fund(mib)).commit();
      final witness = (await body())['syncAccountingV2'] as List;
      expect(witness[1], owner);
      expect(witness[2], 'own-device-history/shared-metered');
      expect(
        witness[3],
        now.millisecondsSinceEpoch ~/ Duration.millisecondsPerDay,
      );
      expect(witness[4], 1);
      final before = await receipt().readAsBytes();
      final checkpoint = await usage().readAsBytes();
      await writer.save(
        original.copyWith(syncQuota: quota.snapshot, localeCode: 'ru'),
      );
      expect(await receipt().readAsBytes(), before);
      expect(await usage().readAsBytes(), checkpoint);
      final box = SecretBox(
        before.sublist(36),
        nonce: before.sublist(8, 20),
        mac: Mac(before.sublist(20, 36)),
      );
      final key = await keys.readOrCreateKey();
      for (final domain in [owner, '$other/receipt']) {
        await expectLater(
          VaultCipher.platform.forSyncAccounting(domain).decrypt(box, key: key),
          throwsA(isA<SecretBoxAuthenticationError>()),
        );
      }
      await writer.clear();
      expect(await receipt().parent.exists(), isFalse);
      expect(await usage().parent.exists(), isFalse);
    },
  );

  for (final fault in [
    'receipt',
    'checkpoint',
    'both',
    'damaged',
    'substitution',
  ]) {
    test(
      'missing or inconsistent $fault only holds automatic metered history',
      () async {
        (await fund(7 * mib)).commit();
        final right = await receipt().readAsBytes();
        final paid = await usage().readAsBytes();
        switch (fault) {
          case 'receipt':
            await receipt().delete();
          case 'checkpoint':
            await usage().delete();
          case 'both':
            await usage().delete();
            await receipt().delete();
          case 'damaged':
            await receipt().writeAsString('corrupt', flush: true);
          case 'substitution':
            await receipt().writeAsBytes(paid, flush: true);
        }
        final disk = store();
        final snapshot = await disk.load();
        final held = disk.openSyncQuota(owner, snapshot.syncQuota);
        expect(held.locked, isFalse);
        expect(held.meteredHeld(now), isTrue);
        expect(held.usage(now, metered)!.sentHistory, 7 * mib);
        expect(held.usage(now, metered)!.historyLimit, isNull);
        expect(held.reserve(other, outgoing, metered, 1, now), isNull);
        expect(
          held.reserve(other, QuotaFlow.receivedHistory, metered, 1, now),
          isNull,
        );
        expect(
          held.reserve(other, outgoing, QuotaRate.steady, 1, now),
          isNotNull,
        );
        expect(
          held.reserve(other, QuotaFlow.sentFile, QuotaRate.file, 1, now),
          isNotNull,
        );
        await disk.save(snapshot.copyWith(localeCode: 'ru'));
        expect((await store().load()).localeCode, 'ru');
        expect((await reopen()).meteredHeld(now), isTrue);
        await usage().writeAsBytes(paid, flush: true);
        await receipt().writeAsBytes(right, flush: true);
        final recovered = await reopen();
        expect(recovered.meteredHeld(now), isFalse);
        expect(
          recovered.reserve(other, outgoing, metered, mib + 1, now),
          isNull,
        );
        expect(
          recovered.reserve(other, outgoing, metered, mib, now),
          isNotNull,
        );
      },
    );
  }

  for (final field in [1, 2, 3, 4, 5, 6]) {
    test(
      'the authenticated primary cannot substitute binding field $field',
      () async {
        (await fund(7 * mib)).commit();
        final image = await body();
        final marker = image['syncAccountingV2'] as List;
        marker[field] = switch (field) {
          1 => other,
          2 => 'another-carrier',
          3 || 4 => (marker[field] as int) + 1,
          5 => 'f' * 32,
          _ => 'c' * 64,
        };
        await writeBody(image);
        final disk = store();
        final stale = await disk.load();
        await disk.save(stale.copyWith(localeCode: 'ru'));
        final restored = await reopen();
        expect(restored.meteredHeld(now), isTrue);
        expect(restored.reserve(other, outgoing, metered, 1, now), isNull);
        expect(
          restored.reserve(other, outgoing, QuotaRate.steady, 1, now),
          isNotNull,
        );
      },
    );
  }

  for (final fault in ['receipt', 'checkpoint', 'generation']) {
    test('a legacy rewrite cannot hide missing $fault evidence', () async {
      (await fund(6 * mib)).commit();
      final stale = await receipt().readAsBytes();
      (await fund(mib)).commit();
      await legacySave();
      switch (fault) {
        case 'receipt':
          await receipt().delete();
        case 'checkpoint':
          await usage().delete();
        case 'generation':
          await receipt().writeAsBytes(stale, flush: true);
      }
      final held = await reopen();
      expect(held.meteredHeld(now), isTrue);
      expect(held.reserve(other, outgoing, metered, 1, now), isNull);
      expect(
        held.reserve(other, outgoing, QuotaRate.steady, 1, now),
        isNotNull,
      );
    });
  }

  test('a matching but superseded pair cannot outrank the primary', () async {
    (await fund(6 * mib)).commit();
    final oldUsage = await usage().readAsBytes();
    final oldReceipt = await receipt().readAsBytes();
    (await fund(mib)).commit();
    await usage().writeAsBytes(oldUsage, flush: true);
    await receipt().writeAsBytes(oldReceipt, flush: true);
    final disk = store();
    final snapshot = await disk.load();
    final held = disk.openSyncQuota(owner, snapshot.syncQuota);
    expect(held.usage(now, metered)!.sentHistory, 7 * mib);
    expect(held.meteredHeld(now), isTrue);
    await disk.save(snapshot.copyWith(localeCode: 'ru'));
    expect((await reopen()).meteredHeld(now), isTrue);
  });

  test('a verified new period can enroll after missing evidence', () async {
    (await fund(7 * mib)).commit();
    await receipt().delete();
    writer = store();
    original = await writer.load();
    quota = writer.openSyncQuota(owner, original.syncQuota);
    expect(quota.meteredHeld(now), isTrue);
    expect(quota.reserve(other, outgoing, metered, cap + 1, tomorrow), isNull);
    expect(quota.meteredHeld(now), isTrue);
    (await fund(mib, at: tomorrow)).commit();
    expect(await receipt().exists(), isTrue);
    final restored = await reopen();
    expect(restored.meteredHeld(tomorrow), isFalse);
    expect(restored.usage(tomorrow, metered)!.sentHistory, mib);
    expect(restored.reserve(other, outgoing, metered, 1, now), isNull);
  });

  test(
    'receipt write failure holds an in-flight grant but permits ordinary saves',
    () async {
      (await fund(7 * mib)).commit();
      final before = (await body())['syncAccountingV2'];
      final blocker = await Directory('${receipt().path}.tmp').create();
      final grant = quota.reserve(other, outgoing, metered, mib, now)!;
      expect(await grant.ensure(persist), isFalse);
      expect(grant.permits(metered, now), isFalse);
      // Discard any optimistic primary prepared alongside the failed write.
      // Only a hold referencing the prior verified generation can be opened.
      expect((await body())['syncAccountingV2'], [
        0,
        now.millisecondsSinceEpoch ~/ Duration.millisecondsPerDay,
        before,
      ]);
      expect((await reopen()).meteredHeld(now), isTrue);
      grant.refund();
      grant.refund();
      quota.trim();
      await writer.save(
        original.copyWith(syncQuota: quota.snapshot, localeCode: 'ru'),
      );
      expect((await store().load()).localeCode, 'ru');
      expect(quota.meteredHeld(now), isTrue);
      expect(
        quota.reserve(other, outgoing, QuotaRate.steady, 1, now),
        isNotNull,
      );
      await blocker.delete();
    },
  );

  test('an unopened writer cannot clear a prior metered hold', () async {
    (await fund(7 * mib)).commit();
    final before = (await body())['syncAccountingV2'];
    final blocker = await Directory('${receipt().path}.tmp').create();
    final grant = quota.reserve(other, outgoing, metered, mib, now)!;
    expect(await grant.ensure(persist), isFalse);
    await blocker.delete();
    final held = await store().load();
    await store().save(held.copyWith(localeCode: 'ru'));
    expect((await body())['syncAccountingV2'], [
      0,
      now.millisecondsSinceEpoch ~/ Duration.millisecondsPerDay,
      before,
    ]);
    final disk = store();
    final restored = await disk.load();
    expect(restored.localeCode, 'ru');
    final ledger = disk.openSyncQuota(owner, restored.syncQuota);
    expect(ledger.meteredHeld(now), isTrue);
    expect(ledger.usage(now, metered)!.sentHistory, cap);
  });

  test(
    'contact review rechecks the owner after accounting, before staging',
    () async {
      (await fund(7 * mib)).commit();
      final prior = await vault.readAsBytes();
      final bound = base64Encode(await receipt().readAsBytes());
      final grant = quota.reserve(other, outgoing, metered, mib, now)!;
      var changed = false;
      var prepared = false;
      final accepted = await grant.ensure(() {
        return writer.saveContactDecision(
          original.copyWith(syncQuota: quota.snapshot, localeCode: 'ru'),
          () {
            if (base64Encode(receipt().readAsBytesSync()) == bound) return true;
            changed = true;
            prepared = File('${vault.path}.tmp').existsSync();
            return false;
          },
        );
      });
      expect(changed, isTrue);
      expect(prepared, isFalse);
      expect(accepted, isFalse);
      expect(grant.permits(metered, now), isFalse);
      expect(await vault.readAsBytes(), prior);
      expect((await reopen()).usage(now, metered)!.sentHistory, cap);
    },
  );

  for (final suffix in ['.tmp', '.bak.tmp']) {
    test(
      'a failed $suffix cannot acknowledge or undo a durable grant',
      () async {
        (await fund(7 * mib)).commit();
        final prior = await vault.readAsBytes();
        final blocker = await Directory('${vault.path}$suffix').create();
        final grant = quota.reserve(other, outgoing, metered, mib, now)!;
        expect(await grant.ensure(persist), isFalse);
        expect(grant.permits(metered, now), isFalse);
        await blocker.delete();
        expect(await vault.readAsBytes(), prior);
        final recovered = await reopen();
        expect(recovered.usage(now, metered)!.sentHistory, cap);
        expect(recovered.reserve(first, outgoing, metered, 1, now), isNull);
        // The serialized save cannot return while a companion still runs.
        // A retry may settle the same grant, never a second reservation.
        expect(await grant.ensure(persist), isTrue);
        grant.commit();
        expect((await reopen()).usage(now, metered)!.sentHistory, cap);
      },
    );
  }

  test(
    'one secure key lookup covers the primary and both companions',
    () async {
      final counted = _CountedKey(keys);
      var paths = 0;
      writer = VaultStore(
        vaultFileProvider: () async {
          paths++;
          return vault;
        },
        keyProvider: counted,
      );
      quota = writer.openSyncQuota(owner, null);
      (await fund(mib)).commit();
      expect(counted.reads, 1);
      expect(paths, 1);
      expect(await usage().exists(), isTrue);
      expect(await receipt().exists(), isTrue);
      expect((await reopen()).usage(now, metered)!.sentHistory, mib);
    },
  );

  test(
    'replacement and reset retire outstanding handoffs and late refunds',
    () async {
      final earlier = await fund(mib);
      final data = await writer.load();
      final live = writer.openSyncQuota(owner, data.syncQuota);
      expect(earlier.current, isFalse);
      expect(earlier.permits(metered, now), isFalse);
      earlier.refund();
      expect(live.usage(now, metered)!.sentHistory, mib);
      quota = live;
      final next = await fund(mib);
      expect(next.permits(metered, now), isTrue);
      await writer.clear();
      expect(next.current, isFalse);
      expect(next.permits(metered, now), isFalse);
      next.refund();
      expect(await usage().exists(), isFalse);
      expect(await receipt().exists(), isFalse);
    },
  );

  test(
    'a newer generation from a different enrollment stays isolated',
    () async {
      (await fund(7 * mib)).commit();
      final branch = File('${root.path}/other-vault');
      final otherStore = VaultStore(
        vaultFileProvider: () async => branch,
        keyProvider: keys,
      );
      final rows = otherStore.openSyncQuota(owner, null);
      for (var i = 0; i < 2; i++) {
        final reservation = rows.reserve(first, outgoing, metered, mib, now)!;
        expect(
          await reservation.ensure(
            () => otherStore.save(original.copyWith(syncQuota: rows.snapshot)),
          ),
          isTrue,
        );
        reservation.commit();
      }
      await File('${branch.path}.sync-usage/$owner').copy(usage().path);
      await File('${branch.path}.sync-bound/$owner').copy(receipt().path);
      final disk = store();
      final snapshot = await disk.load();
      final held = disk.openSyncQuota(owner, snapshot.syncQuota);
      expect(held.meteredHeld(now), isTrue);
      await disk.save(snapshot.copyWith(localeCode: 'ru'));
      final again = await reopen();
      expect(again.meteredHeld(now), isTrue);
      expect(again.usage(now, metered)!.sentHistory, 7 * mib);
      expect(again.reserve(other, outgoing, metered, 1, now), isNull);
    },
  );
}
