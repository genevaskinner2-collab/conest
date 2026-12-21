import 'dart:io';

import 'package:conest/src/temporary_vault_files.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

// Use real entries and fail only the final non-recursive removal.
class _TestDirectory extends Fake implements Directory {
  _TestDirectory(this.real, this.child, this.prefix);

  final Directory real;
  final Directory child;
  final String prefix;
  final failure = const FileSystemException('Directory busy');
  int attempts = 0;

  @override
  String get path => real.path;

  @override
  Future<Directory> createTemp([String? prefix]) async {
    expect(prefix, this.prefix);
    return child;
  }

  @override
  Future<String> resolveSymbolicLinks() => real.resolveSymbolicLinks();

  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) {
    expect(recursive, isFalse);
    expect(followLinks, isFalse);
    return real.list(followLinks: false);
  }

  @override
  Future<Directory> delete({bool recursive = false}) async {
    expect(recursive, isFalse);
    expect(++attempts, 1);
    throw failure;
  }
}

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
    expect(first.rootRemovalFailed, isFalse);
    expect(await vault.parent.exists(), isFalse);
    expect(await profile.readAsString(), 'permanent');
    expect(await other.readAsString(), 'second');
    await second.close();
  });

  test('rejects linked vault files and sidecars before use', () async {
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
  }, skip: Platform.isWindows);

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

  test('final removal failure never authorizes another delete', () async {
    final base = Directory(await parent.resolveSymbolicLinks());
    final root = await base.createTemp('conest-session-');
    final marker = await root.createTemp('.owner-');
    final locked = _TestDirectory(root, marker, '.owner-');
    final files = await IOOverrides.runZoned(
      () => TemporaryVaultFiles.create(base),
      createDirectory: (path) {
        expect(path, base.path);
        return _TestDirectory(base, locked, 'conest-session-');
      },
    );
    final vault = await files.vaultFile();
    await vault.writeAsString('temporary');
    final closing = files.close();
    await expectLater(closing, throwsA(same(locked.failure)));
    expect(files.rootRemovalFailed, isTrue);
    expect(await root.list().toList(), isEmpty);
    await expectLater(files.vaultFile(), throwsStateError);

    await root.delete();
    await root.create();
    await marker.create();
    await vault.writeAsString('replacement');
    final retry = files.close();
    await expectLater(retry, throwsA(same(locked.failure)));
    expect(retry, same(closing));
    expect(locked.attempts, 1);
    expect(await vault.readAsString(), 'replacement');
    expect(await marker.exists(), isTrue);
  });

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
    expect(files.rootRemovalFailed, isFalse);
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
