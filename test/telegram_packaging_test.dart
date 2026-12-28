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
  late File notices;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('conest-tdlib ');
    output = File('${root.path}/libtdjson.so');
    notices = File('${root.path}/tdjson-NOTICES.txt');
  });
  tearDown(() => root.delete(recursive: true));

  // Use real staging, hashing and promotion. Source and build tools are
  // replaced even on a cache miss, so these tests cannot fetch or compile.
  Future<int> run({
    bool cached = false,
    String target = 'linux-x64',
    bool damageCopy = false,
    bool withNotices = false,
    bool forbidBuild = false,
    bool failPromotion = false,
    String licenseText = 'fixture TDLib license\n',
    File? build,
  }) async {
    final result = await Process.run(
      'bash',
      [
        '-c',
        r'''
readelf() { cat "${!#}"; }
git() {
  [[ -n $TD_FIXTURE ]] || exit 90
  if [[ $1 == init ]]; then
    mkdir -p "$3"
    printf '%s' "$TD_LICENSE" > "$3/LICENSE_1_0.txt"
  fi
  if [[ ${!#} == HEAD ]]; then echo "$COMMIT"; fi
}
cmake() {
  [[ -n $TD_FIXTURE && $TD_FORBID_BUILD == false ]] || exit 90
  if [[ $1 == --build ]]; then
    mkdir -p "$2"
    command cp "$TD_FIXTURE" "$2/libtdjson.so"
  fi
}
strip() { [[ $2 == -o ]] && command cp "$4" "$3"; }
cp() {
  command cp "$@" || return 1
  if [[ $TD_DAMAGE == true ]]; then printf '\nextra bytes' >> "${!#}"; fi
}
mv() {
  if [[ $TD_FAIL_PROMOTION == true && ${!#} == */libtdjson.so ]]; then return 1; fi
  command mv "$@"
}
mktemp() {
  if [[ $# == 1 && -z $TD_FIXTURE ]]; then exit 91; fi
  command mktemp "$@"
}
source "$0" "$@"
''',
        _script,
        if (!cached && build == null) '--verify-only',
        target,
        output.path,
        if (withNotices) '--notices',
      ],
      environment: {
        'CONEST_TDLIB_CACHE': root.path,
        'TMPDIR': root.path,
        'TD_FIXTURE': build?.path ?? '',
        'TD_DAMAGE': damageCopy.toString(),
        'TD_LICENSE': licenseText,
        'TD_FORBID_BUILD': forbidBuild.toString(),
        'TD_FAIL_PROMOTION': failPromotion.toString(),
      },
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
    // The exported symbols still look correct after this mutation.
    expect(await run(cached: true, damageCopy: true), 91);
    expect(await output.readAsString(), 'keep prior bundle');
    await sign('libtdjson.so');
    expect(await run(cached: true), 91);
    await cached.writeAsString(_report(_symbols.skip(1)));
    await sign(name);
    expect(await run(cached: true), 91);
    expect(await output.readAsString(), 'keep prior bundle');
  });

  test('M30 only a verified fresh build replaces the bundle', () async {
    final built = File('${root.path}/synthetic.so');
    await output.writeAsString('keep prior bundle');
    await built.writeAsString(_report(_symbols.skip(1)));
    expect(await run(build: built), 1);
    expect(await output.readAsString(), 'keep prior bundle');
    expect(await root.list().toList(), hasLength(2));

    final valid = _report(_symbols);
    await built.writeAsString(valid);
    expect(await run(build: built), 0);
    expect(await output.readAsString(), valid);
    await output.delete();
    expect(await run(cached: true), 0);
    expect(await output.readAsString(), valid);
    expect(await root.list().where((e) => e is Directory).toList(), isEmpty);
  });

  test('M30 Linux Debug ships the pinned license and binary digest', () async {
    final built = File('${root.path}/synthetic.so');
    await built.writeAsString(_report(_symbols));
    await output.writeAsString('keep prior bundle');
    await notices.writeAsString('keep prior notice');
    expect(await run(build: built, withNotices: true, licenseText: '  '), 1);
    expect(await output.readAsString(), 'keep prior bundle');
    expect(await notices.readAsString(), 'keep prior notice');
    expect(await run(build: built, withNotices: true), 0);
    final revision = RegExp(
      r'^COMMIT=([0-9a-f]{40})$',
      multiLine: true,
    ).firstMatch(await File(_script).readAsString())!.group(1)!;
    final valid = await notices.readAsString();
    expect(
      valid,
      contains('TDLib https://github.com/tdlib/td/tree/$revision\n'),
    );
    expect(valid, endsWith('\n[TDLib]\nfixture TDLib license\n'));
    expect(await run(withNotices: true), 0);
    await notices.writeAsString('${valid}stale');
    expect(await run(withNotices: true), 1);
    await notices.writeAsString(valid);
    await output.writeAsString('${_report(_symbols)}\nmodified');
    expect(await run(withNotices: true), 1);
    await notices.delete();
    expect(await run(cached: true, withNotices: true), 0);
    expect(await notices.readAsString(), valid);
    expect(await run(withNotices: true), 0);
  });

  test('M30 older caches recover just the license before promotion', () async {
    final built = File('${root.path}/synthetic.so');
    final valid = _report(_symbols);
    await built.writeAsString(valid);
    expect(await run(build: built), 0);
    expect(notices.existsSync(), isFalse);
    await notices.writeAsString('prior');
    await output.writeAsString('prior bundle');
    expect(
      await run(
        build: built,
        withNotices: true,
        forbidBuild: true,
        failPromotion: true,
      ),
      1,
    );
    expect(await notices.readAsString(), 'prior');
    expect(await output.readAsString(), 'prior bundle');
    expect(await run(cached: true, withNotices: true), 0);
    expect(await output.readAsString(), valid);
    expect(await run(withNotices: true), 0);
    final cache = await root
        .list()
        .where((e) => e.path.endsWith('.notice'))
        .single;
    await File(cache.path).writeAsString('invalid');
    expect(await run(cached: true, withNotices: true), 91);
    expect(await run(build: built, withNotices: true, forbidBuild: true), 0);
    expect(await run(withNotices: true), 0);
    expect(await root.list().where((e) => e is Directory).toList(), isEmpty);
  });
}
