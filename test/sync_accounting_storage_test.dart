import 'dart:convert';
import 'dart:io';

import 'package:conest/src/models.dart';
import 'package:conest/src/storage.dart';
import 'package:conest/src/sync/quota.dart';
import 'package:conest/src/sync/history_service.dart';
import 'package:conest/src/vault_cipher.dart';
import 'package:conest/src/vault_envelope.dart';
import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const cap = 1024 << 20;
  final a = 'a' * 64;
  final b = 'b' * 64;
  final now = DateTime.utc(2026, 12, 30, 12);
  final day = now.millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;
  late Directory root;
  late File vault;
  late FileVaultKeyProvider keys;
  late IdentityRecord identity;
  late String owner;

  String scope(IdentityRecord me) => sha256
      .convert(
        utf8.encode(
          jsonEncode([
            me.accountId,
            me.accountKeyPublicBase64,
            me.deviceId,
            me.publicKeyBase64,
            me.signingPublicKeyBase64,
          ]),
        ),
      )
      .toString();

  VaultStore store({bool trial = true}) => VaultStore(
    enableSyncAccountingTrial: trial,
    vaultFileProvider: () async => vault,
    keyProvider: keys,
  );

  File checkpoint([String? other]) =>
      File('${vault.path}.sync-usage/${other ?? owner}');
  Object quota(int bytes, {String? peer, int? at}) => [
    1,
    owner,
    at ?? day,
    [
      [peer ?? a, 0, 0, bytes, 0],
    ],
  ];
  Object service(List<int> stamps, {String peer = 'peer'}) => [
    1,
    owner,
    {peer: stamps},
  ];
  VaultSnapshot image({Object? q, Object? h, IdentityRecord? me}) =>
      VaultSnapshot.empty()
          .copyWith(identity: me ?? identity)
          .copyWith(syncQuota: q, historyService: h);

  Future<Map<String, dynamic>> readRoot() async =>
      jsonDecode(
            utf8.decode(
              await VaultEnvelope.decode(
                await vault.readAsBytes(),
                key: await keys.readOrCreateKey(),
              ),
            ),
          )
          as Map<String, dynamic>;

  Future<void> legacyRewrite() async {
    final body = await readRoot();
    body.remove('syncQuotaV1');
    body.remove('historyServiceV1');
    body['localeCode'] = 'ru';
    await vault.writeAsBytes(
      await VaultEnvelope.encode(
        utf8.encode(jsonEncode(body)),
        key: await keys.readOrCreateKey(),
        nonce: List.generate(12, (i) => i + 1),
      ),
      flush: true,
    );
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('conest-sync-accounting-');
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
    owner = scope(identity);
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });

  test('a legacy writer does not create an accounting checkpoint', () async {
    await store(trial: false).save(image(q: quota(1)));
    expect(await checkpoint().parent.exists(), isFalse);
  });

  test(
    'seven legacy rewrites retain spent bytes and charged page slots',
    () async {
      final stamp = now.microsecondsSinceEpoch;
      final original = image(q: quota(cap), h: service([stamp, stamp]));
      await store().save(original);
      for (var i = 0; i < 7; i++) {
        await legacyRewrite();
        expect((await readRoot()).containsKey('syncQuotaV1'), isFalse);
        final loaded = await store().load();
        final ledger = SyncQuota(owner, loaded.syncQuota);
        expect(
          ledger.reserve(a, QuotaFlow.receivedFile, QuotaRate.file, 1, now),
          isNull,
        );
        final pages = HistoryService(owner, loaded.historyService);
        expect(pages.offer('peer', now, 2, 1)!.take(), isFalse);
        expect(loaded.localeCode, 'ru');
        await store().save(loaded);
      }
    },
  );

  test('unchanged accounting does not rewrite encrypted checkpoint', () async {
    final writer = store();
    await writer.save(image(q: quota(65536)));
    final before = await checkpoint().readAsBytes();
    await writer.save(image(q: quota(65536)).copyWith(localeCode: 'ru'));
    expect(await checkpoint().readAsBytes(), before);
  });

  test(
    'successful refund and UTC rollover replace prior checkpoints',
    () async {
      await store().save(image(q: quota(100)));
      await store().save(image(q: quota(25)));
      final refunded = await store().load();
      expect((refunded.syncQuota as List)[3], [
        [a, 0, 0, 25, 0],
      ]);
      await store().save(image(q: quota(1, at: day + 1)));
      expect(((await store().load()).syncQuota as List)[2], day + 1);
    },
  );

  test(
    'failed primary publication retains its conservative prepayment',
    () async {
      await store().save(image(q: quota(1)));
      final blocker = await Directory('${vault.path}.tmp').create();
      await expectLater(
        store().save(image(q: quota(cap))),
        throwsA(isA<FileSystemException>()),
      );
      await blocker.delete();
      expect(((await readRoot())['syncQuotaV1'] as List)[3], [
        [a, 0, 0, 1, 0],
      ]);
      final loaded = await store().load();
      expect((loaded.syncQuota as List)[3], [
        [a, 0, 0, cap, 0],
      ]);
    },
  );

  test('backup recovery cannot restore spent quota credit', () async {
    await store().save(image(q: quota(10)));
    final old = await vault.readAsBytes();
    await store().save(image(q: quota(cap)));
    await File('${vault.path}.bak').writeAsBytes(old, flush: true);
    await vault.writeAsString('corrupt', flush: true);
    final loaded = await store().load();
    expect((loaded.syncQuota as List)[3], [
      [a, 0, 0, cap, 0],
    ]);
  });

  test(
    'a corrupt checkpoint isolates metered history and retains unmetered usage',
    () async {
      await store().save(image(q: quota(100)));
      await checkpoint().writeAsBytes([1, 2, 3], flush: true);
      final reader = store();
      final loaded = await reader.load();
      expect(loaded.identity!.deviceId, identity.deviceId);
      expect(loaded.syncQuota, quota(100));
      final ledger = reader.openSyncQuota(owner, loaded.syncQuota);
      expect(ledger.meteredHeld(now), isTrue);
      expect(
        ledger.reserve(a, QuotaFlow.sentHistory, QuotaRate.metered, 1, now),
        isNull,
      );
      expect(
        ledger.reserve(a, QuotaFlow.sentHistory, QuotaRate.steady, 1, now),
        isNotNull,
      );
      expect(
        ledger.reserve(
          a,
          QuotaFlow.receivedFile,
          QuotaRate.file,
          cap - 99,
          now,
        ),
        isNull,
      );
      expect(
        ledger.reserve(
          a,
          QuotaFlow.receivedFile,
          QuotaRate.file,
          cap - 100,
          now,
        ),
        isNotNull,
      );
      expect(
        HistoryService(
          owner,
          loaded.historyService,
        ).offer('peer', now, 2, 1)!.take(),
        isTrue,
      );
    },
  );

  test(
    'oversized checkpoint is refused before allocating its contents',
    () async {
      await store().save(image(q: quota(100)));
      final handle = await checkpoint().open(mode: FileMode.write);
      await handle.truncate(256 * 1024 + 37);
      await handle.close();
      final reader = store();
      final loaded = await reader.load();
      expect(loaded.syncQuota, quota(100));
      expect(
        reader.openSyncQuota(owner, loaded.syncQuota).meteredHeld(now),
        isTrue,
      );
    },
  );

  test('checkpoint encryption uses a distinct authenticated role', () async {
    await store().save(image(q: quota(100)));
    final bytes = await checkpoint().readAsBytes();
    final box = SecretBox(
      bytes.sublist(36),
      nonce: bytes.sublist(8, 20),
      mac: Mac(bytes.sublist(20, 36)),
    );
    final key = await keys.readOrCreateKey();
    await expectLater(
      VaultCipher.platform.decrypt(box, key: key),
      throwsA(isA<SecretBoxAuthenticationError>()),
    );
    await expectLater(
      VaultCipher.platform.forSyncAccounting(b).decrypt(box, key: key),
      throwsA(isA<SecretBoxAuthenticationError>()),
    );
  });

  test(
    'profile keys partition checkpoints and failed account switches',
    () async {
      await store().save(image(q: quota(cap)));
      final other = IdentityRecord.fromJson({
        ...identity.toJson(),
        'publicKeyBase64': 'replacement',
      });
      final next = scope(other);
      expect(next, isNot(owner));
      final blocker = await Directory('${vault.path}.tmp').create();
      await expectLater(
        store().save(image(me: other)),
        throwsA(isA<FileSystemException>()),
      );
      await blocker.delete();
      final original = await store().load();
      expect((original.syncQuota as List)[3], [
        [a, 0, 0, cap, 0],
      ]);
      await store().save(image(me: other));
      final switched = await store().load();
      expect(switched.syncQuota, isNull);
      expect(
        await checkpoint(next).exists(),
        isFalse,
        reason: 'An idle account should not consume a profile slot.',
      );
      final used = [
        1,
        next,
        day,
        [
          [b, 1, 0, 0, 0],
        ],
      ];
      await store().save(switched.copyWith(syncQuota: used));
      expect(await checkpoint(next).exists(), isTrue);
      expect((await store().load()).syncQuota, used);
      expect(await checkpoint().exists(), isTrue);
      await store().save(image());
      expect((await store().load()).syncQuota, quota(cap));
    },
  );

  test(
    'Windows interrupted replacement uses the last published record',
    () async {
      await store().save(image(q: quota(cap)));
      await checkpoint().rename('${checkpoint().path}.replace-old');
      await File('${checkpoint().path}.tmp').writeAsString('unpublished');
      await legacyRewrite();
      expect(((await store().load()).syncQuota as List)[3], [
        [a, 0, 0, cap, 0],
      ]);
      await store().save(await store().load());
      expect(await checkpoint().exists(), isTrue);
      expect(await File('${checkpoint().path}.replace-old').exists(), isFalse);
    },
  );

  test('an unpublished temporary checkpoint cannot mint credit', () async {
    await store().save(image(q: quota(cap)));
    await File('${checkpoint().path}.tmp').writeAsString('unpublished');
    await legacyRewrite();
    expect(((await store().load()).syncQuota as List)[3], [
      [a, 0, 0, cap, 0],
    ]);
  });

  test('save without load preserves omitted accounting fields', () async {
    await store().save(image(q: quota(cap)));
    await legacyRewrite();
    await store().save(image().copyWith(localeCode: 'ru'));
    expect(((await store().load()).syncQuota as List)[3], [
      [a, 0, 0, cap, 0],
    ]);
  });

  test('explicit reset removes only this vault accounting directory', () async {
    await store().save(image(q: quota(cap)));
    await store().clear();
    expect(await checkpoint().parent.exists(), isFalse);
    expect(await vault.exists(), isFalse);
  });

  test(
    'profile capacity bounds companions without blocking the primary',
    () async {
      await store(trial: false).save(image(q: quota(1)));
      final before = await vault.readAsBytes();
      final directory = await checkpoint().parent.create();
      for (var i = 0; i < 32; i++) {
        final name = i.toRadixString(16).padLeft(64, '0');
        await File('${directory.path}/$name').writeAsString('occupied');
      }
      final reader = store();
      await reader.save(image(q: quota(cap)).copyWith(localeCode: 'ru'));
      expect(await File('${vault.path}.bak').readAsBytes(), before);
      expect(await directory.list().length, 32);
      expect(await checkpoint().exists(), isFalse);
      final loaded = await reader.load();
      expect(loaded.localeCode, 'ru');
      expect(loaded.syncQuota, quota(cap));
      final ledger = reader.openSyncQuota(owner, loaded.syncQuota);
      expect(ledger.meteredHeld(now), isTrue);
      expect(
        ledger.reserve(a, QuotaFlow.receivedFile, QuotaRate.file, 1, now),
        isNull,
      );
      expect(
        ledger.reserve(a, QuotaFlow.sentHistory, QuotaRate.steady, 1, now),
        isNotNull,
      );
    },
  );

  test(
    'an interrupted last enrollment can reuse its bounded profile slot',
    () async {
      final directory = await checkpoint().parent.create();
      for (var i = 0; i < 31; i++) {
        final name = i.toRadixString(16).padLeft(64, '0');
        await File('${directory.path}/$name').writeAsString('occupied');
      }
      await File('${checkpoint().path}.tmp').writeAsString('unpublished');
      await store().save(image(q: quota(cap)));
      expect((await store().load()).syncQuota, isNotNull);
    },
  );

  test(
    'an explicit malformed primary ledger cannot be repaired into credit',
    () async {
      await store().save(image(q: quota(cap)));
      final json = await readRoot();
      json['syncQuotaV1'] = null;
      await vault.writeAsBytes(
        await VaultEnvelope.encode(
          utf8.encode(jsonEncode(json)),
          key: await keys.readOrCreateKey(),
          nonce: List.filled(12, 9),
        ),
        flush: true,
      );
      final reader = store();
      final loaded = await reader.load();
      final ledger = reader.openSyncQuota(owner, loaded.syncQuota);
      expect(ledger.meteredHeld(now), isTrue);
      expect(loaded.syncQuota, quota(cap));
      expect(
        ledger.reserve(a, QuotaFlow.receivedFile, QuotaRate.file, 1, now),
        isNull,
      );
    },
  );

  test('quota merge keeps per-peer upper bounds without double charging', () {
    final merged =
        SyncQuota.reconcile(
              owner,
              [
                1,
                owner,
                day,
                [
                  [a, 10, 20, 30, 40],
                  [b, 2, 3, 4, 5],
                ],
              ],
              [
                1,
                owner,
                day,
                [
                  [a, 11, 19, 31, 39],
                ],
              ],
            )
            as List;
    expect(merged[3], [
      [a, 11, 20, 31, 40],
      [b, 2, 3, 4, 5],
    ]);
    expect(
      SyncQuota.reconcile(owner, quota(1), quota(2, at: day + 1)),
      quota(2, at: day + 1),
    );
    expect(SyncQuota.reconcile(owner, quota(cap), quota(1, peer: b)), isFalse);
    expect(
      SyncQuota.reconcile(owner, quota(1), [1, 'foreign', day, []]),
      isFalse,
    );
  });

  for (final metered in [false, true]) {
    test(
      'delayed settings preserve current service debits metered=$metered',
      () async {
        final storage = store();
        await storage.save(image(q: metered ? quota(1) : null));
        final loaded = await storage.load();
        final meter = storage.openHistoryService(owner, loaded.historyService);
        final pages = meter.offer('peer', now, 2, 2)!;
        expect(pages.take(), isTrue);
        final earlier = loaded.copyWith(historyService: meter.snapshot);
        await storage.save(earlier);
        expect(pages.take(), isTrue);
        await storage.save(loaded.copyWith(historyService: meter.snapshot));
        await storage.save(earlier.copyWith(localeCode: 'ru'));
        final reopened = await store().load();
        expect(reopened.localeCode, 'ru');
        final restored = HistoryService(owner, reopened.historyService);
        expect(restored.count('peer'), 2);
        expect(restored.offer('peer', now, 2, 1)!.take(), isFalse);
      },
    );

    test(
      'live service expiry survives delayed settings metered=$metered',
      () async {
        final storage = store();
        await storage.save(image(q: metered ? quota(1) : null));
        final loaded = await storage.load();
        final meter = storage.openHistoryService(owner, loaded.historyService);
        for (var batch = 0; batch < 10; batch++) {
          final pages = meter.offer('peer', now, 300, 30)!;
          for (var i = 0; i < 30; i++) {
            expect(pages.take(), isTrue);
          }
        }
        final earlier = loaded.copyWith(historyService: meter.snapshot);
        await storage.save(earlier);
        final later = now.add(const Duration(hours: 1));
        expect(meter.offer('peer', later, 300, 1)!.take(), isTrue);
        await storage.save(loaded.copyWith(historyService: meter.snapshot));
        await storage.save(earlier.copyWith(localeCode: 'ru'));
        final reopened = await store().load();
        final restored = HistoryService(owner, reopened.historyService);
        expect(restored.count('peer'), 1);
        expect(restored.offer('peer', later, 1, 1)!.take(), isFalse);
      },
    );
  }

  test(
    'current service owner can replace an expired peer at the bound',
    () async {
      final storage = store();
      await storage.save(image());
      final loaded = await storage.load();
      final meter = storage.openHistoryService(owner, loaded.historyService);
      for (var i = 0; i < 32; i++) {
        expect(meter.offer('peer-$i', now, 1, 1)!.take(), isTrue);
      }
      final earlier = loaded.copyWith(historyService: meter.snapshot);
      await storage.save(earlier);
      final later = now.add(const Duration(hours: 1));
      expect(meter.offer('replacement', later, 1, 1)!.take(), isTrue);
      await storage.save(loaded.copyWith(historyService: meter.snapshot));
      await storage.save(earlier);
      final reopened = await store().load();
      final restored = HistoryService(owner, reopened.historyService);
      expect(restored.count('replacement'), 1);
      expect(restored.count('peer-0'), 0);
      expect(restored.offer('replacement', later, 1, 1)!.take(), isFalse);
    },
  );

  test('service merge preserves duplicate timestamp multiplicity', () {
    final merged =
        HistoryService.reconcile(
              owner,
              service([1, 1, 3]),
              service([1, 2, 2, 3]),
            )
            as List;
    expect(merged[2], {
      'peer': [1, 1, 2, 2, 3],
    });
    expect(
      HistoryService.reconcile(
        owner,
        service(List.filled(300, 1)),
        service([2]),
      ),
      isFalse,
    );
    expect(
      HistoryService.reconcile(owner, service([1]), [1, 'foreign', {}]),
      isFalse,
    );
  });
}
