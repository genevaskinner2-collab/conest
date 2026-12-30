// The native Matrix client handoff tests run offline. The live test needs
// CONEST_MATRIX_HOMESERVER (open registration) and a conest_native build
// with the Matrix client. The debug workflow provides both.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:conest/src/matrix_native.dart';
import 'package:flutter_test/flutter_test.dart';

typedef _Wire = Map<String, dynamic>;
typedef _Reader = ({void Function(String) emit, void Function() exit});

class _ReaderHarness {
  final readers = <_Reader>[];
  final commands = <_Wire>[];
  int starts = 0;
  int stops = 0;
  bool failOpen = false;
  bool hold = false;
  bool rejectRestore = false;
  bool exitOnResult = false;
  Completer<void>? opening;

  Iterable<String> get ops => commands.map((c) => c['op'] as String);

  NativeMatrixClient create() {
    final client = NativeMatrixClient.forTesting(
      openReader: (emit, exit) async {
        starts++;
        if (failOpen) throw StateError('reader unavailable');
        readers.add((emit: emit, exit: exit));
        await opening?.future;
        return () {
          stops++;
          exit();
        };
      },
      send: (text) {
        final command = jsonDecode(text) as _Wire;
        if (rejectRestore && command['op'] == 'restore') {
          throw const MatrixClientException('rejected');
        }
        commands.add(command);
        if (!hold || command['retireClient'] == true) {
          reply(readers.last, command, 'live');
          if (exitOnResult) readers.last.exit();
        }
      },
    );
    addTearDown(client.dispose);
    return client;
  }

  void reply(_Reader reader, _Wire command, String value) {
    reader.emit(
      jsonEncode({
        'type': 'result',
        'ok': true,
        'clientScope': command['clientScope'],
        'requestId': command['requestId'],
        'value': {'source': value},
      }),
    );
  }
}

Future<void> _turn() => Future<void>.delayed(Duration.zero);

void main() {
  test('Matrix reader opts in only for displayable event streams', () async {
    final bridge = _ReaderHarness();
    final client = bridge.create();
    for (final op in [
      'restore',
      'start_sync',
      'rooms',
      'messages',
      'recent_history',
      'send_raw',
      'download',
      'stop_sync',
    ]) {
      await client.request(op);
    }
    expect(
      bridge.commands
          .where((command) => command.containsKey('displayEvents'))
          .map((command) => (command['op'], command['displayEvents'])),
      [('start_sync', 1), ('messages', 1), ('recent_history', 1)],
    );
    expect(
      bridge.commands
          .where((command) => command.containsKey('readPosition'))
          .map((command) => (command['op'], command['readPosition'])),
      [('rooms', 1)],
    );
    // Older clients ignore this flag. Their full events still reach the
    // service unchanged, with the normal reader ownership checks.
    final next = client.events.first;
    final event = {
      'type': 'timeline',
      'clientScope': bridge.commands.first['clientScope'],
      'events': [
        {
          'type': 'm.room.message',
          'content': {'body': 'hello', 'formatted_body': '<b>hello</b>'},
        },
      ],
    };
    bridge.readers.single.emit(jsonEncode(event));
    expect(await next, event);
  });

  test(
    'Matrix reader resumes idle sync only once per confirmed command',
    () async {
      final bridge = _ReaderHarness()..exitOnResult = true;
      final client = bridge.create();
      final events = <_Wire>[];
      final listening = client.events.listen(events.add);
      addTearDown(listening.cancel);
      await client.request('restore');
      await _turn();
      expect(bridge.starts, 2);
      expect(bridge.ops, ['restore']);
      final old = bridge.readers.first;
      final current = bridge.readers.last;
      final scope = bridge.commands.single['clientScope'];
      String event(String id) =>
          jsonEncode({'type': 'timeline', 'clientScope': scope, 'roomId': id});
      old.emit(event('retired reader'));
      old.exit();
      current.emit(event('current reader'));
      await _turn();
      expect(events.map((e) => e['roomId']), ['current reader']);
      current.exit();
      await _turn();
      expect(bridge.starts, 2);
      // An explicit successful request can rearm the next recovery.
      await client.request('rooms');
      await _turn();
      expect(bridge.starts, 4);
      expect(bridge.ops, ['restore', 'rooms']);
    },
  );

  test(
    'Matrix reader shares recovery and drains pending commands without replay',
    () async {
      final bridge = _ReaderHarness();
      final client = bridge.create();
      await client.request('login_password');
      bridge.hold = true;
      final sent = client.request('send_raw');
      await _turn();
      final command = bridge.commands.last;
      final old = bridge.readers.single;
      final gate = bridge.opening = Completer<void>();
      old.exit();
      final rooms = client.request('rooms');
      await _turn();
      expect(bridge.starts, 2);
      expect(bridge.ops, ['login_password', 'send_raw']);
      bridge.reply(old, command, 'late');
      gate.complete();
      await _turn();
      expect(bridge.ops, ['login_password', 'send_raw', 'rooms']);
      final current = bridge.readers.last;
      bridge.reply(current, bridge.commands.last, 'rooms');
      bridge.reply(current, command, 'accepted');
      expect((await sent)['source'], 'accepted');
      expect((await rooms)['source'], 'rooms');
      expect(bridge.starts, 2);
    },
  );

  for (final startupFailure in [true, false]) {
    test(
      'Matrix reader fails pending work when recovery ${startupFailure ? 'cannot open' : 'exits again'}',
      () async {
        final bridge = _ReaderHarness();
        final client = bridge.create();
        await client.request('oauth_finish');
        bridge.hold = true;
        final dropped = expectLater(
          client.request('messages'),
          throwsA(isA<MatrixClientException>()),
        );
        await _turn();
        bridge.failOpen = startupFailure;
        bridge.readers.single.exit();
        await _turn();
        expect(bridge.starts, 2);
        if (!startupFailure) bridge.readers.last.exit();
        await dropped;
        await _turn();
        expect(bridge.starts, 2);
        expect(bridge.ops, ['oauth_finish', 'messages']);
        bridge.failOpen = bridge.hold = false;
        expect((await client.request('rooms'))['source'], 'live');
        expect(bridge.starts, 3);
      },
    );
  }

  for (final op in [
    'forget',
    'logout',
    'suspend_account',
    'stop_sync',
    'rooms',
    'oauth_start',
  ]) {
    test('Matrix reader stays idle after $op without an active sync', () async {
      final bridge = _ReaderHarness();
      final client = bridge.create();
      if (op != 'rooms' && op != 'oauth_start') await client.request('restore');
      bridge.exitOnResult = true;
      await client.request(op);
      await _turn();
      expect(bridge.starts, 1);
    });
  }

  for (final reject in [false, true]) {
    test(
      'reader startup binds pending sends to the prior login, reject=$reject',
      () async {
        final bridge = _ReaderHarness();
        final client = bridge.create();
        await client.request('restore');
        final previous = bridge.commands.single['clientScope'];
        final gate = bridge.opening = Completer<void>();
        bridge.readers.single.exit();
        await _turn();
        expect(bridge.starts, 2);
        bridge.rejectRestore = reject;
        final replacing = client.request('restore');
        final sending = client.request('send_raw');
        final dropped = expectLater(
          reject ? replacing : sending,
          throwsA(isA<MatrixClientException>()),
        );
        gate.complete();
        await dropped;
        expect((await (reject ? sending : replacing))['source'], 'live');
        expect(bridge.ops, ['restore', reject ? 'send_raw' : 'restore']);
        expect(
          bridge.commands.last['clientScope'],
          reject ? previous : isNot(previous),
        );
      },
    );
  }

  test('Matrix reader retirement wins over an immediate replacement', () async {
    final bridge = _ReaderHarness();
    final first = bridge.create();
    final next = bridge.create();
    await first.request('restore');
    bridge.readers.single.exit();
    first.dispose();
    await next.request('restore');
    expect(bridge.starts, 2);
    expect(bridge.ops, ['restore', 'stop_sync', 'restore']);
    expect(
      bridge.commands.last['clientScope'],
      isNot(bridge.commands.first['clientScope']),
    );
  });

  test(
    'Matrix reader handoff waits for a recovering isolate to retire',
    () async {
      final bridge = _ReaderHarness();
      final first = bridge.create();
      final next = bridge.create();
      await first.request('restore');
      bridge.rejectRestore = true;
      await expectLater(
        first.request('restore'),
        throwsA(isA<MatrixClientException>()),
      );
      bridge.rejectRestore = false;
      final gate = bridge.opening = Completer<void>();
      bridge.readers.single.exit();
      await _turn();
      expect(bridge.starts, 2);
      first.dispose();
      final login = next.request('restore');
      await _turn();
      expect(bridge.starts, 2);
      gate.complete();
      await login;
      expect(bridge.starts, 3);
      expect(bridge.stops, 1);
      expect(bridge.ops, ['restore', 'stop_sync', 'restore']);
    },
  );

  test('Matrix reader waits for demand between native events', () async {
    final events = ReceivePort();
    addTearDown(events.close);
    final incoming = StreamIterator<dynamic>(events);
    addTearDown(incoming.cancel);
    var reads = 0;
    final requests = startMatrixReads(events.sendPort, () => 'row-${++reads}');
    addTearDown(requests.close);
    expect(await incoming.moveNext(), isTrue);
    final demand = incoming.current as SendPort;
    expect(reads, 0);
    for (var i = 1; i <= 3; i++) {
      demand.send(null);
      expect(await incoming.moveNext(), isTrue);
      expect(incoming.current, 'row-$i');
      await Future<void>.delayed(Duration.zero);
      expect(reads, i);
    }
  });

  test('rejected Matrix replacement keeps the active request', () async {
    late void Function(String) emit;
    final first = Completer<Map<String, dynamic>>();
    final client = NativeMatrixClient.forTesting(
      openReader: (receive, exit) async {
        emit = receive;
        return exit;
      },
      send: (text) {
        final cmd = jsonDecode(text) as Map<String, dynamic>;
        if (cmd['retireClient'] == true) {
          emit(jsonEncode({...cmd, 'type': 'result', 'ok': true}));
        } else if (cmd['op'] == 'restore') {
          throw const MatrixClientException('Matrix command queue is full');
        } else {
          first.complete(cmd);
        }
      },
    );
    addTearDown(client.dispose);
    final rooms = client.request('rooms');
    final request = await first.future;
    await expectLater(
      client.request('restore'),
      throwsA(isA<MatrixClientException>()),
    );
    emit(
      jsonEncode({
        'type': 'result',
        'ok': true,
        'requestId': request['requestId'],
        'clientScope': request['clientScope'],
        'value': {
          'rooms': ['active'],
        },
      }),
    );
    expect((await rooms)['rooms'], ['active']);
  });

  for (final operation in ['logout', 'forget', 'suspend_account']) {
    test('Matrix reader drains a pending $operation once after exit', () async {
      final bridge = _ReaderHarness();
      final client = bridge.create();
      await client.request('restore');
      bridge.hold = true;
      final signingOut = client.request(operation);
      await _turn();
      final command = bridge.commands.last;
      bridge.readers.single.exit();
      await _turn();
      expect(bridge.starts, 2);
      final recovered = bridge.readers.last;
      bridge.reply(recovered, command, 'confirmed');
      recovered.exit();
      await signingOut;
      await _turn();
      expect(bridge.ops, ['restore', operation]);
      expect(bridge.starts, 2);
    });

    test('Matrix $operation rejects late success on the same client', () async {
      late void Function(String) emit;
      final commands = StreamController<Map<String, dynamic>>();
      addTearDown(commands.close);
      final incoming = StreamIterator<Map<String, dynamic>>(commands.stream);
      addTearDown(incoming.cancel);
      void succeed(Map<String, dynamic> command) {
        emit(
          jsonEncode({...command, 'type': 'result', 'ok': true, 'value': {}}),
        );
      }

      final client = NativeMatrixClient.forTesting(
        openReader: (receive, exit) async {
          emit = receive;
          return exit;
        },
        send: (text) {
          final command = jsonDecode(text) as Map<String, dynamic>;
          if (command['retireClient'] == true) {
            succeed(command);
          } else {
            commands.add(command);
          }
        },
      );
      addTearDown(client.dispose);
      final prior = expectLater(
        client.request('rooms'),
        throwsA(isA<MatrixClientException>()),
      );
      expect(await incoming.moveNext(), isTrue);
      final old = incoming.current;
      final end = client.request(operation);
      expect(await incoming.moveNext(), isTrue);
      expect(incoming.current['clientScope'], old['clientScope']);
      succeed(incoming.current);
      await end;
      succeed(old);
      await prior;
    });
  }

  final homeserverUrl = Platform.environment['CONEST_MATRIX_HOMESERVER'];
  final native = NativeMatrixClient.tryCreate();
  if (homeserverUrl == null || homeserverUrl.isEmpty || native == null) {
    test(
      'native Matrix client',
      () {},
      skip: 'Needs CONEST_MATRIX_HOMESERVER and a native Matrix client build.',
    );
    return;
  }
  final homeserver = Uri.parse(homeserverUrl);
  final suffix = Random.secure().nextInt(1 << 30).toRadixString(36);

  Future<Map<String, dynamic>> http(
    String method,
    String path, {
    Object? body,
    String? token,
  }) async {
    final client = HttpClient();
    try {
      final request = await client.openUrl(method, homeserver.resolve(path));
      request.headers.contentType = ContentType.json;
      if (token != null) {
        request.headers.set('authorization', 'Bearer $token');
      }
      if (body != null) request.write(jsonEncode(body));
      final response = await request.close();
      final text = await utf8.decoder.bind(response).join();
      expect(response.statusCode, 200, reason: '$method $path: $text');
      return jsonDecode(text) as Map<String, dynamic>;
    } finally {
      client.close();
    }
  }

  Future<String> register(String name) async {
    final response = await http(
      'POST',
      '/_matrix/client/v3/register',
      body: {
        'username': '$name$suffix',
        'password': 'pw-$name',
        'auth': {'type': 'm.login.dummy'},
      },
    );
    return response['access_token'] as String;
  }

  Future<void> waitFor(Future<bool> Function() ready, String reason) async {
    final deadline = DateTime.now().add(const Duration(seconds: 60));
    while (DateTime.now().isBefore(deadline)) {
      if (await ready()) return;
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    fail(reason);
  }

  test(
    'sign in, sync, DM both ways, restore and log out',
    () async {
      await register('alice');
      final bobToken = await register('bob');
      final store = await Directory.systemTemp.createTemp('conest-matrix-');
      addTearDown(() => store.delete(recursive: true));
      final storeParameters = {
        'storePath': store.path,
        'passphrase': 'test-store-passphrase',
      };

      // A homeserver without OAuth 2.0 refuses the browser sign-in cleanly
      // before any page opens.
      final oauthStore = await Directory.systemTemp.createTemp('conest-oauth-');
      addTearDown(() => oauthStore.delete(recursive: true));
      await expectLater(
        native.request('oauth_start', {
          'storePath': oauthStore.path,
          'passphrase': 'test-store-passphrase',
          'homeserver': homeserverUrl,
          'redirectUri': 'http://127.0.0.1:9/callback',
        }),
        throwsA(isA<MatrixClientException>()),
      );
      await native.request('oauth_abort');

      final legacy = await File('${store.path}/legacy').writeAsString('legacy');
      final sibling = await Directory('${store.path}/older').create();
      final parked = await File('${sibling.path}/draft').writeAsString('draft');
      final session = await native.request('login_password', {
        ...storeParameters,
        'homeserver': homeserverUrl,
        'user': 'alice$suffix',
        'password': 'pw-alice',
        'deviceId': 'CONEST_TEST',
      });
      expect(session['userId'], startsWith('@alice$suffix:'));
      expect(session['deviceId'], 'CONEST_TEST');
      expect(session['accessToken'], isNotEmpty);

      final syncs = <Map<String, dynamic>>[];
      final subscription = native.events.listen(syncs.add);
      addTearDown(subscription.cancel);
      final capabilities = await native.request('start_sync');
      if (capabilities['isolatedStores'] == 1) {
        expect(await legacy.readAsString(), 'legacy');
        expect(await parked.readAsString(), 'draft');
      }

      final bobId =
          '@bob$suffix:${session['userId'].toString().split(':').last}';
      final dm = await native.request('create_dm', {'userId': bobId});
      final roomId = dm['roomId'] as String;
      await http(
        'POST',
        '/_matrix/client/v3/join/${Uri.encodeComponent(roomId)}',
        body: const {},
        token: bobToken,
      );
      await http(
        'PUT',
        '/_matrix/client/v3/rooms/${Uri.encodeComponent(roomId)}/send/'
            'm.room.message/t$suffix',
        body: {'msgtype': 'm.text', 'body': 'hello alice'},
        token: bobToken,
      );

      await waitFor(() async {
        final page = await native.request('messages', {
          'roomId': roomId,
          'limit': 20,
        });
        return (page['events'] as List).any(
          (event) => (event as Map)['content']?['body'] == 'hello alice',
        );
      }, 'Bob\'s message never arrived');
      expect(syncs.where((event) => event['type'] == 'sync'), isNotEmpty);

      final sent = await native.request('send_text', {
        'roomId': roomId,
        'body': 'hi bob',
      });
      expect(sent['eventId'], startsWith('\$'));

      // Live timeline events arrive from the sync loop.
      final timelineEvents = syncs
          .where(
            (event) => event['type'] == 'timeline' && event['roomId'] == roomId,
          )
          .expand((event) => event['events'] as List)
          .cast<Map>();
      expect(
        timelineEvents.any(
          (event) => event['content']?['body'] == 'hello alice',
        ),
        isTrue,
      );

      // Reply, edit, reaction and redaction through the generic send.
      final reply = await native.request('send_raw', {
        'roomId': roomId,
        'type': 'm.room.message',
        'content': {
          'msgtype': 'm.text',
          'body': 'a reply',
          'm.relates_to': {
            'm.in_reply_to': {'event_id': sent['eventId']},
          },
        },
      });
      await native.request('send_raw', {
        'roomId': roomId,
        'type': 'm.room.message',
        'content': {
          'msgtype': 'm.text',
          'body': '* edited',
          'm.new_content': {'msgtype': 'm.text', 'body': 'edited'},
          'm.relates_to': {
            'rel_type': 'm.replace',
            'event_id': reply['eventId'],
          },
        },
      });
      final reaction = await native.request('send_raw', {
        'roomId': roomId,
        'type': 'm.reaction',
        'content': {
          'm.relates_to': {
            'rel_type': 'm.annotation',
            'event_id': sent['eventId'],
            'key': '👍',
          },
        },
      });
      await native.request('redact', {
        'roomId': roomId,
        'eventId': reaction['eventId'],
      });
      await native.request('read_receipt', {
        'roomId': roomId,
        'eventId': sent['eventId'],
      });
      final member = await native.request('member', {
        'roomId': roomId,
        'userId': bobId,
      });
      expect(member['displayName'], 'bob$suffix');

      // A file round-trips through (encrypted) upload and download.
      final source = File('${store.path}/upload.txt')
        ..writeAsStringSync('conest file $suffix');
      final file = await native.request('send_file', {
        'roomId': roomId,
        'path': source.path,
        'name': 'upload.txt',
        'mimeType': 'text/plain',
      });
      expect(file['eventId'], startsWith('\$'));
      Map? fileEvent;
      await waitFor(() async {
        final page = await native.request('messages', {
          'roomId': roomId,
          'limit': 30,
        });
        fileEvent = (page['events'] as List)
            .cast<Map>()
            .where((event) => event['event_id'] == file['eventId'])
            .firstOrNull;
        return fileEvent != null;
      }, 'The file event never appeared');
      final content = fileEvent!['content'] as Map;
      final downloaded = File('${store.path}/download.txt');
      await native.request('download', {
        'source': {
          if (content['file'] != null) 'file': content['file'],
          if (content['url'] != null) 'url': content['url'],
        },
        'path': downloaded.path,
      });
      expect(downloaded.readAsStringSync(), 'conest file $suffix');

      // A plain to-device message reaches the other account.
      final bobSync = await http(
        'GET',
        '/_matrix/client/v3/sync?timeout=0',
        token: bobToken,
      );
      final bobDevice =
          (await http(
                'GET',
                '/_matrix/client/v3/account/whoami',
                token: bobToken,
              ))['device_id']
              as String;
      await native.request('send_to_device', {
        'type': 'dev.conest.carrier.v1',
        'userId': bobId,
        'deviceId': bobDevice,
        'content': {'v': 1, 'probe': suffix},
      });
      await waitFor(() async {
        final next = await http(
          'GET',
          '/_matrix/client/v3/sync?timeout=1000&since=${bobSync['next_batch']}',
          token: bobToken,
        );
        final events = (next['to_device']?['events'] as List?) ?? const [];
        return events.cast<Map>().any(
          (event) => event['content']?['probe'] == suffix,
        );
      }, 'The to-device message never arrived');

      // Recovery: secret storage, backup and cross-signing.
      final recovery = await native.request('enable_recovery', {
        'password': 'pw-alice',
      });
      expect(recovery['recoveryKey'], isNotEmpty);
      final state = await native.request('recovery_state');
      expect(state['recovery'], 'Enabled');
      expect(state['crossSigning'], isTrue);

      final rooms = (await native.request('rooms'))['rooms'] as List;
      final room = rooms.cast<Map<String, dynamic>>().singleWhere(
        (room) => room['roomId'] == roomId,
      );
      expect(room['direct'], isTrue);
      expect(room['invited'], isFalse);
      // Starting a chat with the same person again reuses the DM.
      final again = await native.request('create_dm', {'userId': bobId});
      expect(again['roomId'], roomId);

      if (capabilities['directHandoffs'] == 1) {
        final prepared = await native.request('prepare_direct', {
          'userId': bobId,
        });
        expect(prepared['roomId'], roomId);
        final recipient = {'roomId': roomId, 'userId': bobId};
        final direct = await native.request('send_direct', {
          ...recipient,
          'body': 'just for bob',
        });
        expect(direct['eventId'], startsWith(r'$'));

        // Inviting a third person changes the audience before they join.
        // Do not wait for Alice's cached sync to catch up with Bob's invite.
        await register('third');
        final thirdId = '@third$suffix:${bobId.split(':').last}';
        await http(
          'POST',
          '/_matrix/client/v3/rooms/${Uri.encodeComponent(roomId)}/invite',
          body: {'user_id': thirdId},
          token: bobToken,
        );
        await expectLater(
          native.request('send_direct', {...recipient, 'body': 'must refuse'}),
          throwsA(isA<MatrixClientException>()),
        );
      }

      var resume = session;
      if (capabilities['accounts'] == 1) {
        final binding = {
          for (final field in const [
            'userId',
            'deviceId',
            'store',
            'homeserver',
          ])
            field: session[field],
        };
        await expectLater(
          native.request('suspend_account', {...binding, 'deviceId': 'other'}),
          throwsA(isA<MatrixClientException>()),
        );
        resume = await native.request('suspend_account', binding);
        expect(resume['userId'], session['userId']);
        expect(resume['store'], session['store']);
        await expectLater(
          native.request('rooms'),
          throwsA(isA<MatrixClientException>()),
        );
      }
      await native.request('restore', {...storeParameters, 'session': resume});
      final restoredRooms = (await native.request('rooms'))['rooms'] as List;
      expect(
        restoredRooms.cast<Map<String, dynamic>>().map(
          (room) => room['roomId'],
        ),
        contains(roomId),
      );

      await native.request('logout', {'storePath': store.path});
      if (capabilities['isolatedStores'] == 1) {
        expect(await legacy.readAsString(), 'legacy');
        expect(await parked.readAsString(), 'draft');
      }
      await expectLater(
        native.request('rooms'),
        throwsA(isA<MatrixClientException>()),
      );
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
