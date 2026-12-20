import 'dart:io';

import 'package:conest/src/temporary_vault_files.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory parent;

  setUp(() async {
    parent = await Directory.systemTemp.createTemp('vault-files-test-');
  });

  tearDown(() async {
    await parent.delete(recursive: true);
  });

  test('close removes only this vault and its sidecars', () async {
    final profile = File(p.join(parent.path, 'conest.vault'));
    await profile.writeAsString('permanent');
    final first = await TemporaryVaultFiles.create(parent);
    final second = await TemporaryVaultFiles.create(parent);
    final vault = await first.vaultFile();
    final other = await second.vaultFile();
    await vault.writeAsString('first');
    await other.writeAsString('second');
    await File('${vault.path}.bak').writeAsString('backup');
    final groups = await Directory('${vault.path}.groups').create();
    await File(p.join(groups.path, 'a.journal')).writeAsString('entry');

    final closing = first.close();
    expect(first.close(), same(closing));
    await expectLater(first.vaultFile(), throwsStateError);
    await closing;
    expect(await vault.parent.exists(), isFalse);
    expect(await profile.readAsString(), 'permanent');
    expect(await other.readAsString(), 'second');
    await second.close();
  });

  test(
    'rejects linked vault files and sidecars before use',
    () async {
      final profile = File(p.join(parent.path, 'permanent'));
      await profile.writeAsString('keep');
      for (final suffix in ['', '.bak', '.tmp', '.groups']) {
        final files = await TemporaryVaultFiles.create(parent);
        final vault = await files.vaultFile();
        final target = suffix == '.groups' ? parent.path : profile.path;
        await Link('${vault.path}$suffix').create(target);
        await expectLater(files.vaultFile(), throwsStateError);
        await files.close();
        expect(await vault.parent.exists(), isFalse);
        expect(await profile.readAsString(), 'keep');
      }
    },
    skip: Platform.isWindows,
  );

  test(
    'refuses a dangling staging link without creating its target',
    () async {
      final files = await TemporaryVaultFiles.create(parent);
      final vault = await files.vaultFile();
      final target = File(p.join(parent.path, 'outside'));
      await Link('${vault.path}.recover.tmp').create(target.path);
      await expectLater(files.vaultFile(), throwsStateError);
      await files.close();
      expect(await target.exists(), isFalse);
    },
    skip: Platform.isWindows,
  );

  test('repeated close never deletes a reused path', () async {
    final files = await TemporaryVaultFiles.create(parent);
    final vault = await files.vaultFile();
    await files.close();
    await vault.parent.create();
    await vault.writeAsString('replacement');
    await files.close();
    expect(await vault.readAsString(), 'replacement');
    await expectLater(files.vaultFile(), throwsStateError);
  });

  test('refuses a replacement directory and can retry cleanup', () async {
    final files = await TemporaryVaultFiles.create(parent);
    final vault = await files.vaultFile();
    final root = vault.parent;
    final moved = await root.rename(p.join(parent.path, 'moved'));
    await root.create();
    await vault.writeAsString('replacement');
    await expectLater(files.vaultFile(), throwsStateError);
    await expectLater(files.close(), throwsStateError);
    expect(await vault.readAsString(), 'replacement');

    await vault.delete();
    await root.delete();
    await moved.rename(root.path);
    await expectLater(files.vaultFile(), throwsStateError);
    await files.close();
    expect(await root.exists(), isFalse);
  });

  test(
    'never follows a link to the original root or a sibling',
    () async {
      final files = await TemporaryVaultFiles.create(parent);
      final root = (await files.vaultFile()).parent;
      final moved = await root.rename(p.join(parent.path, 'moved'));
      final link = await Link(root.path).create(moved.path);
      await expectLater(files.close(), throwsStateError);
      await link.delete();
      await moved.rename(root.path);

      final sibling = await parent.createTemp('sibling-');
      await Link(p.join(root.path, 'external')).create(sibling.path);
      await files.close();
      expect(await sibling.exists(), isTrue);
      expect(await root.exists(), isFalse);
    },
    skip: Platform.isWindows,
  );
}
