import 'dart:async';
import 'dart:convert';

import 'package:conest/src/matrix_native.dart';
import 'package:conest/src/matrix_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_matrix_native.dart';

typedef _Command = Map<String, dynamic>;

Future<void> _turn() => Future<void>.delayed(Duration.zero);

class _Bridge {
  int starts = 0;
  int stops = 0;
  bool automaticExit = true;
  bool legacy = false;
  bool failStartup = false;
  Completer<void>? starting;
  late void Function(String) emit;
  late void Function() exit;
  final commands = <_Command>[];
  Iterable<String> get ops => commands.map((item) => item['op'] as String);

  NativeMatrixClient create() {
    final client = NativeMatrixClient.forTesting(
      send: (text) {
        final command = jsonDecode(text) as _Command;
        commands.add(command);
        if (command['retireClient'] == true) reply(command);
      },
      openReader: (onMessage, onExit) async {
        starts++;
        if (failStartup) throw StateError('reader unavailable');
        emit = onMessage;
        exit = onExit;
        await starting?.future;
        return () {
          stops++;
          if (automaticExit) onExit();
        };
      },
    );
    addTearDown(client.dispose);
    return client;
  }

  void reply(_Command command, [_Command value = const {}]) {
    emit(
      jsonEncode({
        'type': 'result',
        'ok': true,
        'requestId': command['requestId'],
        if (!legacy) 'clientScope': command['clientScope'],
        'value': value,
      }),
    );
  }

  void event(_Command? command, String kind) {
    emit(
      jsonEncode({
        'type': kind,
        if (command != null) 'clientScope': command['clientScope'],
      }),
    );
  }
}

const _session = {
  'userId': '@person:example.test',
  'deviceId': 'one',
  'accessToken': 'fixture',
  'homeserver': 'https://example.test',
};

void main() {
  for (final legacy in [false, true]) {
    for (final revoked in [false, true]) {
      test(
        'Matrix startup accepts adjacent notice legacy=$legacy revoked=$revoked',
        () async {
          final bridge = _Bridge()..legacy = legacy;
          final saved = <_Command?>[];
          final service = MatrixClientService(
            api: bridge.create(),
            store: () async => (path: '/unused', passphrase: 'fixture'),
            onSession: (value) async => saved.add(value),
          );
          addTearDown(service.dispose);
          final login = service.restore(_session);
          await _turn();
          final command = bridge.commands.single;
          bridge.reply(command, _session);
          // No event-loop turn between the login result and the first
          // change from the SDK observer.
          bridge.emit(jsonEncode({
            'type': revoked ? 'session_revoked' : 'session',
            if (!legacy) 'clientScope': command['clientScope'],
            if (!revoked) 'session': {..._session, 'accessToken': 'latest'},
          }));
          await _turn();
          if (revoked) {
            expect(bridge.ops.last, 'forget');
            for (final pending in bridge.commands.skip(1)) {
              bridge.reply(pending);
            }
            await _turn();
            expect(service.session, isNull);
            expect(saved.last, isNull);
            expect(service.signedIn, isFalse);
          } else {
            expect(bridge.ops.last, 'start_sync');
            expect(saved.last?['accessToken'], 'latest');
            bridge.reply(bridge.commands.last);
            await _turn();
            expect(bridge.ops.last, 'rooms');
            bridge.reply(bridge.commands.last);
          }
          await login;
          expect(service.signedIn, !revoked);
        },
      );
    }
  }

  test(
    'one reader serves concurrent requests and rejects foreign replies',
    () async {
      final bridge = _Bridge()..starting = Completer<void>();
      final first = bridge.create();
      final other = bridge.create();
      final rooms = first.request('rooms');
      final page = first.request('messages');
      await _turn();
      expect(bridge.starts, 1);
      expect(bridge.commands, isEmpty);
      await expectLater(
        other.request('restore'),
        throwsA(isA<MatrixClientException>()),
      );
      bridge.starting!.complete();
      await _turn();
      final a = bridge.commands.first;
      final b = bridge.commands.last;
      expect(bridge.ops, ['rooms', 'messages']);
      expect(a['requestId'], isNot(b['requestId']));
      expect(a['clientScope'], b['clientScope']);
      bridge.reply({...a, 'clientScope': 'foreign'}, {'name': 'stale'});
      bridge.reply(b, {'name': 'page'});
      bridge.reply(a, {'name': 'current'});
      expect((await rooms)['name'], 'current');
      expect((await page)['name'], 'page');
      first.dispose();
      await _turn();
      expect(bridge.stops, 1);
      expect(bridge.ops, ['rooms', 'messages', 'stop_sync']);
      expect(bridge.commands.last['clientScope'], a['clientScope']);
      expect(bridge.commands.last['retireClient'], isTrue);
    },
  );

  test(
    'same-device restore retires queued work and stale notifications',
    () async {
      final bridge = _Bridge();
      final client = bridge.create();
      final events = <_Command>[];
      final listening = client.events.listen(events.add);
      addTearDown(listening.cancel);
      final first = client.request('restore');
      await _turn();
      final old = bridge.commands.single;
      bridge.reply(old, _session);
      await first;
      final pending = expectLater(
        client.request('rooms'),
        throwsA(isA<MatrixClientException>()),
      );
      await _turn();
      final stale = bridge.commands.last;
      final second = client.request('restore');
      await _turn();
      await pending;
      final current = bridge.commands.last;
      expect(current['previousScope'], old['clientScope']);
      expect(current['clientScope'], isNot(old['clientScope']));
      bridge.reply(stale);
      bridge.reply(current, _session);
      await second;
      bridge.event(old, 'session_revoked');
      bridge.event(old, 'to_device');
      bridge.event(null, 'session_revoked');
      bridge.event(current, 'sync');
      await _turn();
      expect(events.map((event) => event['type']), ['sync']);
      final forget = client.request('forget');
      await _turn();
      bridge.reply(bridge.commands.last);
      await forget;
      bridge.event(current, 'to_device');
      await _turn();
      expect(events, hasLength(1));
    },
  );

  test(
    'reader replacement waits for exit even when disposed during spawn',
    () async {
      final bridge = _Bridge()
        ..starting = Completer<void>()
        ..automaticExit = false;
      final first = bridge.create();
      final next = bridge.create();
      final old = expectLater(
        first.request('restore'),
        throwsA(isA<MatrixClientException>()),
      );
      await _turn();
      first.dispose();
      final login = next.request('restore');
      bridge.starting!.complete();
      await old;
      await _turn();
      expect(bridge.starts, 1);
      expect(bridge.stops, 1);
      expect(bridge.commands, isEmpty);
      bridge.automaticExit = true;
      bridge.exit();
      await _turn();
      expect(bridge.starts, 2);
      bridge.reply(bridge.commands.single, _session);
      expect(await login, _session);
    },
  );

  test(
    'an unexpected exit fails commands and still retires the native login',
    () async {
      final bridge = _Bridge()..failStartup = true;
      final client = bridge.create();
      await expectLater(client.request('restore'), throwsStateError);
      bridge.failStartup = false;
      final login = expectLater(
        client.request('restore'),
        throwsA(isA<MatrixClientException>()),
      );
      await _turn();
      expect(bridge.starts, 2);
      bridge.exit();
      await login;
      client.dispose();
      await _turn();
      expect(bridge.ops, ['restore', 'stop_sync']);
      expect(
        bridge.commands.last['clientScope'],
        bridge.commands.first['clientScope'],
      );
      expect(bridge.commands.last['retireClient'], isTrue);
    },
  );

  test(
    'legacy result negotiates untagged events only after a matching reply',
    () async {
      final bridge = _Bridge()..legacy = true;
      final client = bridge.create();
      final events = <_Command>[];
      final listening = client.events.listen(events.add);
      addTearDown(listening.cancel);
      for (var attempt = 0; attempt < 2; attempt++) {
        final login = client.request('restore');
        await _turn();
        bridge.reply({'requestId': 'old'});
        bridge.event(null, 'session_revoked');
        bridge.reply(bridge.commands.last, _session);
        await login;
        bridge.event(null, 'sync');
        await _turn();
      }
      expect(events.map((event) => event['type']), ['sync', 'sync']);
      client.dispose();
      await _turn();
      expect(bridge.ops.last, 'stop_sync');
      expect(bridge.stops, 1);
    },
  );

  test('pending command limit recovers a place after completion', () async {
    final bridge = _Bridge();
    final client = bridge.create();
    final pending = List.generate(256, (_) => client.request('rooms'));
    await _turn();
    await expectLater(
      client.request('rooms'),
      throwsA(isA<MatrixClientException>()),
    );
    expect(bridge.commands, hasLength(256));
    bridge.reply(bridge.commands.first);
    await pending.first;
    final another = client.request('rooms');
    await _turn();
    expect(bridge.commands, hasLength(257));
    for (final request in bridge.commands.skip(1)) {
      bridge.reply(request);
    }
    await Future.wait([...pending, another]);
  });

  test(
    'a reused native library lends one private reader to each service',
    () async {
      final bridge = _Bridge();
      final library = bridge.create();
      final saved = <_Command?>[];
      MatrixClientService profile() => MatrixClientService(
        api: library,
        store: () async => (path: '/unused', passphrase: 'fixture'),
        onSession: (value) async => saved.add(value),
      );

      final first = profile();
      final oldLogin = first.restore(_session);
      await _turn();
      final old = bridge.commands.single;
      first.dispose();
      final second = profile();
      addTearDown(second.dispose);
      final newLogin = second.restore(_session);
      await oldLogin;
      await _turn();
      expect(bridge.ops, ['restore', 'stop_sync', 'restore']);
      expect(bridge.starts, 2);
      expect(bridge.stops, 1);
      final current = bridge.commands.last;
      expect(current.containsKey('previousScope'), isFalse);
      expect(current['clientScope'], isNot(old['clientScope']));
      bridge.reply(old, {..._session, 'accessToken': 'stale'});
      bridge.reply(current, _session);
      await _turn();
      expect(bridge.ops.last, 'start_sync');
      bridge.reply(bridge.commands.last);
      await _turn();
      expect(bridge.ops.last, 'rooms');
      bridge.reply(bridge.commands.last);
      await newLogin;
      bridge.event(old, 'session_revoked');
      await _turn();
      expect(first.session, isNull);
      expect(second.signedIn, isTrue);
      expect(saved, [_session]);
    },
  );

  test(
    'delayed store access cannot start an older login or sign out its replacement',
    () async {
      final api = FakeMatrixNative(FakeMatrixHub());
      final saved = <_Command?>[];
      final gate = Completer<void>();
      var reads = 0;
      final service = MatrixClientService(
        api: api,
        store: () async {
          if ((++reads).isOdd) await gate.future;
          return (path: '/unused', passphrase: 'fixture');
        },
        onSession: (value) async => saved.add(value),
      );
      addTearDown(service.dispose);
      final stale = service.restore({..._session, 'accessToken': 'stale'});
      await service.restore(_session);
      final staleLogout = service.signOut(force: true);
      await service.restore({..._session, 'accessToken': 'current'});
      gate.complete();
      await Future.wait([stale, staleLogout]);
      expect(api.ops, [
        'restore',
        'start_sync',
        'rooms',
        'restore',
        'start_sync',
        'rooms',
      ]);
      expect(service.session?['accessToken'], 'current');
      expect(saved, hasLength(2));
    },
  );

  test(
    'cancelling while the browser listener binds cannot resume an older login',
    () async {
      final bridge = _Bridge();
      final saved = <_Command?>[];
      final service = MatrixClientService(
        api: bridge.create(),
        store: () async => (path: '/unused', passphrase: 'fixture'),
        onSession: (value) async => saved.add(value),
      );
      addTearDown(service.dispose);
      final stale = service.restore(_session);
      await _turn();
      final old = bridge.commands.single;
      final newest = service.signInWithBrowser(
        homeserver: 'https://example.test',
        openUrl: (_) async => fail('cancelled browser flow opened'),
      );
      service.cancelBrowserSignIn();
      await expectLater(newest, throwsStateError);
      bridge.reply(old, _session);
      await stale;
      expect(service.signedIn, isFalse);
      expect(service.session, isNull);
      expect(saved, isEmpty);
      expect(bridge.ops, ['restore', 'stop_sync']);
    },
  );
}
