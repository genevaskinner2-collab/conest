import 'dart:convert';
import 'dart:io';

import 'package:conest/src/debug_auto_run.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:flutter_test/flutter_test.dart';

const strict = '--debug-existing-accounts-only';
const matrix = '--debug-existing-matrix';
const email = '--debug-existing-carriers=email';
const mail = [
  'lab@example.invalid',
  'SYNTHETIC, password',
  'imap.example.invalid',
  'smtp.example.invalid',
  true,
];

class _BeforeSetup {}

class _GateProbe extends Fake implements MessengerController {
  @override
  String? debugBuildId = 'debug@fixture';

  bool stale = false;

  @override
  bool get hasIdentity {
    if (stale) return true;
    // Stop at the first state check after accepting the fixture. Any
    // earlier identity creation or registration hits Fake.noSuchMethod.
    throw _BeforeSetup();
  }
}

void main() {
  test('gate flags are explicit and cannot fall back to registration', () {
    for (final platform in ['android', 'linux', 'windows']) {
      final base = ['--debug-run=burst', '--debug-name=lab-$platform'];
      for (final args in [
        [strict, email],
        [strict, matrix],
        [strict, email, matrix],
        [strict, '--debug-only-transport=iroh'],
      ]) {
        final request = DebugRunRequest.fromExtra(
          'args:${[...base, ...args].join(' ')}',
        )!;
        expect(request.existingAccountsOnly, isTrue);
        expect(request.existingMatrix, args.contains(matrix));
        expect(request.email, isNull);
        expect(request.matrix, isNull);
      }
      for (final args in [
        [matrix],
        ['$strict=0'],
        [strict, strict],
        [strict, '$matrix=1'],
        [strict, '--debug-email='],
        [strict, '--debug-email=bad'],
        [strict, '--debug-email=a,b,c,d'],
        [strict, '--debug-matrix=bad'],
        [strict, '--debug-chatmail=bad'],
        [strict, '--debug-link-new'],
        [strict, '--debug-name=lab-other'],
        [strict, '--debug-isolated-order=normal'],
        [strict, '--debug-only-transport=matrix'],
        [strict, '--debug-only-transport=deltaChat'],
        [strict, '--debug-only-transport=unknown'],
        [strict, matrix, '--debug-only-transport=nostr'],
        [strict, email, '--debug-only-transport=matrix'],
        [strict, '--debug-carriers=email'],
        [strict, '--debug-only-transport'],
        [strict, '--debug-existing-carriers'],
        [strict, '--debug-existing-carriers='],
        [strict, '--debug-existing-carriers=email,email'],
        [strict, '--debug-existing-carriers=emali'],
      ]) {
        expect(
          DebugRunRequest.fromArgs([...base, ...args]),
          isNull,
          reason: '$args',
        );
      }
    }
    expect(DebugRunRequest.fromArgs(['--debug-run=burst', strict]), isNull);
    expect(
      DebugRunRequest.fromArgs([
        '--debug-run=burst',
        '--debug-name=other',
        strict,
      ]),
      isNull,
    );
    final legacy = DebugRunRequest.fromArgs([
      '--debug-run=none',
      '--debug-carriers=email',
      '--debug-email=a,b,c,d',
    ])!;
    expect(legacy.existingAccountsOnly, isFalse);
    expect(legacy.email, 'a,b,c,d');
  });

  final name = 'lab-${Platform.operatingSystem}';
  final login = ['http://localhost:8008', name, 'SYNTHETIC,password'];
  late Directory root;
  late Directory profile;
  late File input;
  late File decoy;
  late _GateProbe probe;
  setUp(() {
    root = Directory.systemTemp.createTempSync('conest_gate_fixture_');
    final subdir = Platform.isAndroid ? 'files' : 'conest_data';
    profile = Directory('${root.path}/$subdir')..createSync();
    input = File('${profile.path}/conest-debug-accounts.json');
    decoy = File('${root.path}/conest-debug-accounts.json');
    probe = _GateProbe();
  });
  tearDown(() => root.deleteSync(recursive: true));

  Future<String> run(List<String> args, {String? participant}) =>
      runDebugRequest(
        probe,
        DebugRunRequest.fromArgs([
          '--debug-run=burst',
          '--debug-name=${participant ?? name}',
          '--debug-report=${root.path}/report.json',
          strict,
          ...args,
        ])!,
        defaultReportPath: () async =>
            '${profile.path}/conest-debug-report.json',
      );

  test(
    'only the fixed private profile input is consumed, once, on each leg',
    () async {
      decoy.writeAsStringSync(jsonEncode([name, mail, login]));
      await expectLater(run([email, matrix]), throwsStateError);
      for (final args in [
        [email],
        [matrix],
        [email, matrix],
        <String>[],
      ]) {
        if (args.isNotEmpty) {
          input.writeAsStringSync(
            jsonEncode([
              name,
              args.contains(email) ? mail : null,
              args.contains(matrix) ? login : null,
            ]),
          );
        }
        await expectLater(run(args), throwsA(isA<_BeforeSetup>()));
        expect(input.existsSync(), isFalse);
        if (args.isNotEmpty) await expectLater(run(args), throwsStateError);
      }
      expect(decoy.existsSync(), isTrue);
    },
  );

  test(
    'invalid input is discarded without logging or starting the account',
    () async {
      for (final bad in [
        'SYNTHETIC malformed',
        'x' * 4097,
        jsonEncode(['other', mail, login]),
        jsonEncode([name, mail, null]),
        jsonEncode([name, null, login]),
        jsonEncode([name, mail, login, true]),
        jsonEncode([
          name,
          ['bad', ...mail.skip(1)],
          login,
        ]),
        jsonEncode([
          name,
          [...mail]..[1] = ' ',
          login,
        ]),
        jsonEncode([
          name,
          [...mail]..[2] = 'bad/host',
          login,
        ]),
        jsonEncode([
          name,
          [...mail]..[4] = 'true',
          login,
        ]),
        jsonEncode([
          name,
          mail,
          [...login]..[0] = 'http://example.invalid',
        ]),
        jsonEncode([
          name,
          mail,
          [...login]..[0] = 'https://user@example.invalid',
        ]),
        jsonEncode([
          name,
          mail,
          [...login]..[1] = 'other',
        ]),
        jsonEncode([
          name,
          mail,
          [...login]..[2] = 'SYNTHETIC\n',
        ]),
      ]) {
        input.writeAsStringSync(bad);
        await expectLater(
          run([email, matrix]),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              isNot(contains('SYNTHETIC')),
            ),
          ),
        );
        expect(input.existsSync(), isFalse);
      }
      input.writeAsStringSync(jsonEncode([name, mail, login]));
      await expectLater(run([email]), throwsStateError);
      expect(input.existsSync(), isFalse);
      input.writeAsStringSync(jsonEncode([name, null, null]));
      await expectLater(run([]), throwsStateError);
      expect(input.existsSync(), isFalse);
    },
  );

  test(
    'unknown build and wrong device never read the file, stale profiles stop',
    () async {
      input.writeAsStringSync(jsonEncode([name, mail, null]));
      probe.debugBuildId = null;
      await expectLater(run([email]), throwsStateError);
      expect(input.existsSync(), isTrue);
      probe.debugBuildId = 'debug@fixture';
      await expectLater(
        run([
          email,
        ], participant: Platform.isLinux ? 'lab-windows' : 'lab-linux'),
        throwsStateError,
      );
      expect(input.existsSync(), isTrue);
      probe.stale = true;
      await expectLater(run([email]), throwsStateError);
      expect(input.existsSync(), isFalse);
    },
  );

  test(
    'symbolic links never redirect the private file or profile',
    () async {
      decoy.writeAsStringSync(jsonEncode([name, mail, null]));
      final link = Link(input.path)..createSync(decoy.path);
      await expectLater(run([email]), throwsStateError);
      expect(decoy.existsSync(), isTrue);
      link.deleteSync();
      profile.deleteSync();
      Link(profile.path).createSync(root.path);
      await expectLater(run([email]), throwsStateError);
      expect(decoy.existsSync(), isTrue);
    },
    skip: Platform.isWindows,
  );
}
