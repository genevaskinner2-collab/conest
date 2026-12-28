"""Run under the shared Flutter lock. Import the verified reader by file URI.

Use --history for two-way authenticated pages instead of unrelated saves.
Both checks use synthetic profiles from shard 10.
The comparison checkout is never used as a build or test directory.
"""
from pathlib import Path
import argparse
import subprocess
import tempfile

BASE = '07bdb3536a3db7399124101b6cf9e7bdbfdd53a8'
WRAPPER = """
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'READER' as old;
import 'SUITE' as suite;

void main() {
  suite.legacySavedWriterForTesting = (Directory root, String id) async {
    for (final lang in ['de', 'ru', 'en', 'ru']) {
      final store = old.VaultStore(
        vaultFileProvider: () async => File('${root.path}/vault'),
        keyProvider: old.FileVaultKeyProvider(
          fileProvider: () async => File('${root.path}/key'),
        ),
      );
      final snapshot = await store.load();
      expect(snapshot.identity, isNotNull);
      expect(snapshot.conversations.expand((c) => c.messages)
          .where((m) => m.id == id), isEmpty);
      await store.save(snapshot.copyWith(localeCode: lang));
      expect((await store.load()).localeCode, lang);
    }
  };
  suite.registerMessengerControllerShard06();
  suite.registerMessengerControllerShard10();
}
"""


def main():
    root = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('checkout', type=Path)
    parser.add_argument('--history', action='store_true')
    args = parser.parse_args()
    old = args.checkout.resolve()

    def verify():
        def git(*args):
            return subprocess.check_output(['git', '-C', old, *args], text=True).strip()
        if git('rev-parse', 'HEAD') != BASE or git('status', '--porcelain', '--', 'lib'):
            raise RuntimeError('Expected the clean public canary library sources')

    verify()
    print('Legacy reader and writer', BASE, flush=True)
    if args.history:
        source = (root / 'tool/legacy_history_probe.dart.in').read_text()
        source = source.replace('PUBLIC/', (old / 'lib/src').as_uri() + '/')
        pattern = 'M33 public history|M33 loaded library identity'
    else:
        source = WRAPPER.replace('READER', (old / 'lib/src/storage.dart').as_uri())
        pattern = 'M33 Saved rewrite|contact quarantine restarts at the approval commit'
    source = source.replace('SUITE', (root / 'test/messenger_controller_test.dart').as_uri())
    with tempfile.NamedTemporaryFile(mode='w', suffix='_test.dart',
                                     dir=root / '.dart_tool') as wrapper:
        wrapper.write(source)
        wrapper.flush()
        command = ['flutter', '--no-version-check', 'test', '--no-pub', '-r', 'expanded']
        if args.history:
            command.extend(['--dart-define=CONEST_M33_HISTORY_IDS=true',
                            '--dart-define=CONEST_M33_CONTACT_TRIAL=true'])
        command.extend([wrapper.name, '--name', pattern])
        try:
            subprocess.run(command, check=True, cwd=root)
        finally:
            verify()


if __name__ == '__main__':
    main()
