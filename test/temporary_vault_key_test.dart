import 'dart:io';

import 'package:conest/src/models.dart';
import 'package:conest/src/storage.dart';
import 'package:conest/src/temporary_vault_key.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('concurrent reads return separate copies of one key', () async {
    final provider = TemporaryVaultKey();
    addTearDown(provider.clear);
    final copies = await Future.wait([
      provider.readOrCreateKey(),
      provider.readOrCreateKey(),
    ]);
    expect(copies.first, hasLength(32));
    expect(copies.first, copies.last);
    copies.first[0] ^= 1;
    expect(copies.first, isNot(copies.last));
    expect(await provider.readOrCreateKey(), copies.last);
  });

  test('closing before first use is terminal and idempotent', () async {
    final provider = TemporaryVaultKey();
    final closing = provider.clear();
    await expectLater(provider.readOrCreateKey(), throwsStateError);
    await closing;
    await provider.clear();
    await expectLater(provider.readOrCreateKey(), throwsStateError);
  });

  test('closing one session leaves the other usable', () async {
    final first = TemporaryVaultKey();
    final second = TemporaryVaultKey();
    addTearDown(second.clear);
    final other = await second.readOrCreateKey();
    expect(await first.readOrCreateKey(), isNot(other));
    await first.clear();
    await expectLater(first.readOrCreateKey(), throwsStateError);
    expect(await second.readOrCreateKey(), other);
  });

  test('a fresh session cannot reopen the previous encrypted vault', () async {
    final root = await Directory.systemTemp.createTemp('conest-session-');
    addTearDown(() => root.delete(recursive: true));
    final file = File('${root.path}/temporary.vault');
    final sibling = File('${root.path}/keep')..writeAsStringSync('keep');
    VaultStore vault(TemporaryVaultKey provider) => VaultStore(
      vaultFileProvider: () async => file,
      keyProvider: provider,
    );

    final key = TemporaryVaultKey();
    addTearDown(key.clear);
    final store = vault(key);
    await store.save(VaultSnapshot.empty());
    expect(await file.exists(), isTrue);
    expect(await vault(key).load(), isA<VaultSnapshot>());
    final next = TemporaryVaultKey();
    addTearDown(next.clear);
    await expectLater(
      vault(next).load(),
      throwsA(isA<SecretBoxAuthenticationError>()),
    );
    expect(await store.load(), isA<VaultSnapshot>());

    await store.clear();
    expect(await file.exists(), isFalse);
    await expectLater(store.save(VaultSnapshot.empty()), throwsStateError);
    expect(await file.exists(), isFalse);
    expect(await sibling.readAsString(), 'keep');
  });
}
