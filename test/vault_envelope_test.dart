import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conest/src/models.dart';
import 'package:conest/src/storage.dart';
import 'package:conest/src/sync/history_service.dart';
import 'package:conest/src/sync/quota.dart';
import 'package:conest/src/vault_cipher.dart';
import 'package:conest/src/vault_envelope.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final key = Uint8List.fromList(List.generate(32, (i) => 255 - i));

  test('envelope engine matches the selected library', () {
    final mode = Platform.environment['CONEST_ENVELOPE_NATIVE'];
    if (mode != null) expect(VaultEnvelope.isNative, mode == '1');
  });

  for (final n in [0, 1, 2, 3, 65537, 1024 * 1024 + 17]) {
    test('V1 matches a portable writer byte for byte at $n bytes', () async {
      final nonce = Uint8List(12)..buffer.asByteData().setUint32(0, n);
      final clear = Uint8List(n);
      for (var i = 0; i < n; i++) {
        clear[i] = (i * 13 + (i >> 7)) & 255;
      }
      final box = await VaultCipher.portable.encrypt(
        clear,
        key: key,
        nonce: nonce,
      );
      final old = utf8.encode(
        jsonEncode({
          'version': 1,
          'nonceBase64': base64Encode(nonce),
          'ciphertextBase64': base64Encode(box.cipherText),
          'macBase64': base64Encode(box.mac.bytes),
        }),
      );
      final actual = await VaultEnvelope.encode(clear, key: key, nonce: nonce);
      expect(actual, orderedEquals(old));
      expect(await VaultEnvelope.decode(old, key: key), orderedEquals(clear));
    });
  }

  test(
    'legacy spelling is accepted and invalid authentication is final',
    () async {
      final data = utf8.encode('{"fixture":"🕯️音乐"}');
      final file = await VaultEnvelope.encode(
        data,
        key: key,
        nonce: Uint8List(12)..last = 123,
      );
      final fields = jsonDecode(utf8.decode(file)) as Map<String, dynamic>;
      final alternate = utf8.encode(
        jsonEncode({
          ...fields,
          'macBase64': base64UrlEncode(base64Decode(fields['macBase64'])),
          'marker': 'extra',
        }),
      );
      expect(await VaultEnvelope.decode(alternate, key: key), data);
      for (final field in ['nonceBase64', 'ciphertextBase64', 'macBase64']) {
        final damaged = base64Decode(fields[field])..[0] ^= 1;
        final broken = utf8.encode(
          jsonEncode({...fields, field: base64Encode(damaged)}),
        );
        await expectLater(
          VaultEnvelope.decode(broken, key: key),
          throwsA(isA<SecretBoxAuthenticationError>()),
        );
      }
      await expectLater(
        VaultEnvelope.decode(file, key: key.reversed.toList()),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );
      await expectLater(
        VaultEnvelope.decode(file.sublist(1), key: key),
        throwsFormatException,
      );
      await expectLater(
        VaultEnvelope.encode(data, key: key, nonce: [1]),
        throwsFormatException,
      );
    },
  );

  test(
    'real unrelated save and backup preserve hourly and daily debits, contacts and ranges',
    () async {
      final dir = await Directory.systemTemp.createTemp('vault-wire-');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/data');
      VaultStore store() => VaultStore(
        vaultFileProvider: () async => file,
        keyProvider: FileVaultKeyProvider(
          fileProvider: () async => File('${dir.path}/key'),
        ),
      );
      final now = DateTime.utc(2026, 12, 27);
      final service = HistoryService('owner', null);
      expect(service.offer('sibling', now, 1, 1)!.take(), isTrue);
      final quota = SyncQuota('owner', null);
      final ticket = quota.reserve(
        'a' * 64,
        QuotaFlow.sentHistory,
        QuotaRate.steady,
        123,
        now,
      )!;
      ticket.commit();
      final original = VaultSnapshot.empty().copyWith(
        localeCode: 'en',
        syncQuota: quota.snapshot,
        historyService: service.snapshot,
        contactRepair: const {
          'sibling': {'cursor': 'contact'},
        },
        contactProposals: {'a' * 24: 'holder'},
        historyRecovery: const [
          {'sibling': 'fixture', 'cursor': 2},
        ],
      );
      await store().save(original);
      final opened = await store().load();
      await store().save(opened.copyWith(localeCode: 'fr'));
      Future<void> check(String locale) async {
        final saved = await store().load();
        expect(saved.localeCode, locale);
        expect(saved.historyRecovery, original.historyRecovery);
        expect(saved.contactRepair, original.contactRepair);
        expect(saved.contactProposals, original.contactProposals);
        final restored = HistoryService('owner', saved.historyService);
        expect(restored.count('sibling'), 1);
        expect(restored.offer('sibling', now, 1, 1)!.take(), isFalse);
        final bytes = SyncQuota('owner', saved.syncQuota);
        expect(bytes.locked, isFalse);
        expect(bytes.snapshot, quota.snapshot);
      }

      await check('fr');
      await file.writeAsBytes([1, 2], flush: true);
      await check('en');
      await check('en');
    },
  );
}
