// Run in a fresh Dart process after verifying the package and notices.
// CONEST_TDJSON_LIBRARY must point to the extracted Linux or Windows binary.
// No TDLib parameters, API credentials, login requests or data directories.
import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:conest/src/telegram/td_engine.dart';

const _timeout = Duration(seconds: 10);
const _version = {'@type': 'getOption', 'name': 'version'};

Future<void> _retireRequests(TdEngine engine) async {
  // More simultaneous requests than the reader's in-flight window. A
  // zero timeout abandons answers already en route from the native client.
  var expired = 0;
  await Future.wait(
    List.generate(24, (_) async {
      try {
        await engine.send(_version, timeout: Duration.zero);
      } on TdError catch (error) {
        if (error.code != 0 || error.message != 'getOption timed out') rethrow;
        expired++;
      }
    }),
  );
  if (expired == 0) throw StateError('Expected a retired TDLib request');
}

Future<void> main() async {
  final path = Platform.environment['CONEST_TDJSON_LIBRARY'];
  if (path == null ||
      !File(path).isAbsolute ||
      !File(path).existsSync() ||
      tdjsonLibraryCandidates().first != path ||
      !NativeTdEngine.supportsJsonApi(
        DynamicLibrary.open(path).providesSymbol,
      )) {
    throw StateError('Expected the verified TDLib package library');
  }
  final source = await File('tool/build_tdlib.sh').readAsString();
  final version = RegExp(
    r'^VERSION=(\d+\.\d+\.\d+)\r?$',
    multiLine: true,
  ).firstMatch(source)!.group(1)!;
  final ids = <int>{};
  Future<void> check({Future<void> Function()? whileOpen}) async {
    final engine = NativeTdEngine.tryCreate();
    if (engine == null) throw StateError('Cannot create a TDLib client');
    var strayAnswers = 0;
    final states = engine.updates
        .where((event) {
          if (event['@extra'] != null) strayAnswers++;
          return event['@type'] == 'updateAuthorizationState';
        })
        .map(
          (event) =>
              (event['@client_id'], event['authorization_state']['@type']),
        )
        .toList();
    late final int id;
    try {
      final answer = await engine.send(_version, timeout: _timeout);
      id = answer['@client_id'] as int;
      if (answer['value'] != version || id <= 0 || !ids.add(id)) {
        throw StateError('Unexpected TDLib version or client identity');
      }
      if (whileOpen != null) {
        await _retireRequests(engine);
        await whileOpen();
      }
      final auth = await engine.send({
        '@type': 'getAuthorizationState',
      }, timeout: _timeout);
      if (auth['@client_id'] != id ||
          auth['@type'] != 'authorizationStateWaitTdlibParameters') {
        throw StateError('Client lost its pre-login state');
      }
    } finally {
      await Future.wait([engine.close(), engine.close()]).timeout(_timeout);
    }
    final events = await states.timeout(_timeout);
    if (strayAnswers != 0) {
      throw StateError('A TDLib request answer appeared as an update');
    }
    if (events.isEmpty ||
        events.any((event) => event.$1 != id) ||
        events.last.$2 != 'authorizationStateClosed') {
      throw StateError('Missing or misrouted TDLib shutdown confirmation');
    }
  }

  await check(whileOpen: () => check());
  await check();
  stdout.writeln(
    'TDLib $version passed pre-login, timeouts, shutdown and restart',
  );
}
