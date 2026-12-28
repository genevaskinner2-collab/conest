import 'dart:io';

import 'package:conest/src/telegram/td_engine.dart';
import 'package:flutter_test/flutter_test.dart';

const _script = 'tool/build_tdlib.sh';
const _symbols = {'td_create_client_id', 'td_send', 'td_receive', 'td_execute'};

// Keep the smoke test independent of a native build, API keys and a live
// client. The fixture has the same columns as GNU readelf -W --dyn-syms.
String _report(Iterable<String> symbols) => [
  'Class: ELF64',
  'Type: DYN (Shared object file)',
  'Machine: Advanced Micro Devices X86-64',
  'DYNAMIC 0x001000 0x001000',
  for (final (i, symbol) in symbols.indexed)
    '${i + 1}: 0000000000010000 32 FUNC GLOBAL DEFAULT 12 $symbol',
].join('\n');

void main() {
  if (!Platform.isLinux) return;

  late Directory root;
  late File output;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('conest-tdlib ');
    output = File('${root.path}/libtdjson.so');
  });
  tearDown(() => root.delete(recursive: true));

  // Only the report reader is simulated. Even a regression in the script
  // cannot fetch source or start a build during these tests.
  Future<int> run({bool cached = false, String target = 'linux-x64'}) async {
    final result = await Process.run(
      'bash',
      [
        '-c',
        r'''
readelf() { cat "${!#}"; }
git() { exit 90; }
mktemp() { exit 91; }
source "$0" "$@"
''',
        _script,
        if (!cached) '--verify-only',
        target,
        output.path,
      ],
      environment: {'CONEST_TDLIB_CACHE': root.path},
    );
    return result.exitCode;
  }

  test('M30 the Linux package needs all runtime JSON functions', () async {
    final valid = _report(_symbols);
    await output.writeAsString(valid);
    expect(await run(), 0);
    expect(await run(target: 'windows-x64'), 1);
    expect(NativeTdEngine.supportsJsonApi(_symbols.contains), isTrue);
    for (final missing in _symbols) {
      final remaining = {..._symbols}..remove(missing);
      await output.writeAsString(_report(remaining));
      expect(await run(), 1, reason: missing);
      expect(NativeTdEngine.supportsJsonApi(remaining.contains), isFalse);
    }
    for (final broken in [
      valid.replaceFirst('X86-64', 'AArch64'),
      valid.replaceFirst('ELF64', 'ELF32'),
      valid.replaceFirst('DYNAMIC', 'INTERP'),
      valid.replaceFirst('FUNC', 'OBJECT'),
      valid.replaceFirst('DEFAULT', 'HIDDEN'),
      valid.replaceFirst('12 td_send', 'UND td_send'),
      valid.replaceFirst('td_send', 'td_send_extra'),
    ]) {
      await output.writeAsString(broken);
      expect(await run(), 1);
      expect(await output.readAsString(), broken);
    }
  });

  test('M30 a cache hit verifies the exact staged file and its API', () async {
    final script = await File(_script).readAsString();
    final revision = RegExp(
      r'^COMMIT=([0-9a-f]{40})$',
      multiLine: true,
    ).firstMatch(script)!.group(1)!;
    final name = 'linux-x64-$revision';
    final cached = File('${root.path}/$name');
    final hash = File('${cached.path}.sha256');
    Future<void> sign(String file) async {
      final digest = await Process.run('sha256sum', [
        file,
      ], workingDirectory: root.path);
      expect(digest.exitCode, 0);
      await hash.writeAsString(digest.stdout as String);
    }

    final valid = _report(_symbols);
    await cached.writeAsString(valid);
    await sign(name);
    expect(await run(cached: true), 0);
    expect(await output.readAsString(), valid);
    await output.writeAsString('keep prior bundle');
    await sign('libtdjson.so');
    expect(await run(cached: true), 91);
    await cached.writeAsString(_report(_symbols.skip(1)));
    await sign(name);
    expect(await run(cached: true), 91);
    expect(await output.readAsString(), 'keep prior bundle');
  });
}
