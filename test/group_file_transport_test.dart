import 'dart:convert';
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:conest/src/group_file_transport.dart';

void main() {
  test(
    'withdrawn requests cannot dispatch after a pending access check',
    () async {
      final gate = Completer<bool>();
      var sends = 0;
      final transport = GroupFileTransport(
        groupId: 'group',
        eventId: 'event',
        authorized: (_) => gate.future,
        sendEncrypted: (_, _, _) async => sends++,
        cancelAndDrain: (_, _) async {},
      );
      final piece = expectLater(
        transport.requestPiece('peer', 0, 1),
        throwsStateError,
      );
      final query = expectLater(
        transport.queryAvailability('peer'),
        throwsStateError,
      );
      transport.interruptPieces();
      expect(transport.interruptAvailability(), isTrue);
      gate.complete(true);
      await Future.wait([piece, query]);
      expect(sends, 0);
      await transport.close();
    },
  );

  test('retiring one provider cancels exactly its pending piece', () async {
    final ready = Completer<void>();
    final sent = <String>[];
    final cancelled = <String>[];
    final transport = GroupFileTransport(
      groupId: 'group',
      eventId: 'event',
      authorized: (_) => true,
      sendEncrypted: (peer, _, _) async {
        sent.add(peer);
        if (sent.length == 2) ready.complete();
      },
      cancelAndDrain: (peer, _) async => cancelled.add(peer),
    );
    final a = expectLater(transport.requestPiece('a', 0, 1), throwsStateError);
    final b = expectLater(transport.requestPiece('b', 1, 1), throwsStateError);
    await ready.future;
    transport.interruptPieces(peer: 'a');
    await a;
    expect(cancelled, ['a']);
    await transport.close();
    await b;
    expect(cancelled, ['a', 'b']);
  });

  test(
    'an expired piece request cannot send after authorization resumes',
    () async {
      final permitted = Completer<bool>();
      var checks = 0;
      var sends = 0;
      var drains = 0;
      final transport = GroupFileTransport(
        groupId: 'group',
        eventId: 'event',
        authorized: (_) => ++checks == 2 ? permitted.future : true,
        timeout: const Duration(milliseconds: 20),
        sendEncrypted: (_, _, _) async => sends++,
        cancelAndDrain: (_, _) async => drains++,
      );
      await expectLater(
        transport.requestPiece('peer', 0, 1),
        throwsA(isA<TimeoutException>()),
      );
      expect(checks, 2);
      permitted.complete(true);
      await Future<void>.delayed(Duration.zero);
      expect(sends, 0);
      expect(drains, 1);
      await transport.close();
    },
  );

  test(
    'concurrent close waits for piece and availability drains once',
    () async {
      final gate = Completer<void>();
      final ready = Completer<void>();
      final ids = <String>[];
      final drained = <String>[];
      final transport = GroupFileTransport(
        groupId: 'group',
        eventId: 'event',
        authorized: (_) => true,
        sendEncrypted: (_, id, _) async {
          ids.add(id);
          if (ids.length == 2) ready.complete();
          await gate.future;
        },
        cancelAndDrain: (_, id) async {
          drained.add(id);
          await gate.future;
        },
      );
      final piece = expectLater(
        transport.requestPiece('peer', 0, 1),
        throwsStateError,
      );
      final query = expectLater(
        transport.queryAvailability('peer'),
        throwsStateError,
      );
      await ready.future;
      final stop = transport.close();
      expect(transport.close(), same(stop));
      var closed = false;
      unawaited(stop.then((_) => closed = true));
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      expect(drained, unorderedEquals(ids));
      gate.complete();
      await Future.wait([stop, piece, query]);
      expect(closed, isTrue);
      expect(drained, unorderedEquals(ids));
    },
  );

  test(
    'provider queue is bounded and rechecks access before reading',
    () async {
      final release = Completer<void>();
      final reads = <String>[];
      var revoked = false;
      final server = GroupFileTransport(
        groupId: 'group',
        eventId: 'event',
        authorized: (peer) => !revoked || peer != 'removed',
        availablePieces: (peer) async {
          reads.add(peer);
          await release.future;
          return {0};
        },
        sendEncrypted: (_, _, _) async {},
        cancelAndDrain: (_, _) async {},
      );
      Future<bool> ask(String peer, int index) {
        final metadata = utf8.encode(
          jsonEncode({
            'version': 1,
            'groupId': 'group',
            'eventId': 'event',
            'requestId': index.toString().padLeft(32, '0'),
            'type': 'availability_request',
          }),
        );
        final frame = Uint8List(4 + metadata.length)..setAll(4, metadata);
        ByteData.sublistView(frame).setUint32(0, metadata.length);
        return server.receive(peer, frame);
      }

      final requests = [
        for (var i = 0; i < 4; i++) ask('first', i),
        ask('removed', 4),
        for (var i = 5; i < 8; i++) ask('second', i),
      ];
      expect(await ask('overflow', 8), isFalse);
      expect(reads, List.filled(4, 'first'));
      revoked = true;
      release.complete();
      await Future.wait(requests);
      expect(reads.where((peer) => peer == 'second'), hasLength(3));
      expect(reads, isNot(contains('removed')));
      await server.close();
    },
  );

  test('two full receiver windows share four provider slots', () async {
    final clients = <String, GroupFileTransport>{};
    final release = Completer<void>();
    final full = Completer<void>();
    var reading = 0;
    var peak = 0;
    final server = GroupFileTransport(
      groupId: 'group',
      eventId: 'event',
      authorized: clients.containsKey,
      readPiece: (peer, piece) async {
        reading++;
        if (reading > peak) peak = reading;
        if (reading == 4 && !full.isCompleted) full.complete();
        await release.future;
        reading--;
        return Uint8List.fromList([piece]);
      },
      sendEncrypted: (peer, id, frame) async {
        await clients[peer]!.receive('server', frame);
      },
      cancelAndDrain: (_, _) async {},
    );
    Future<List<Uint8List>> requestWindow(String peer) {
      final client = clients[peer] = GroupFileTransport(
        groupId: 'group',
        eventId: 'event',
        authorized: (peer) => peer == 'server',
        timeout: const Duration(seconds: 2),
        sendEncrypted: (_, _, frame) async {
          if (!await server.receive(peer, frame)) {
            throw StateError('Provider dropped a request.');
          }
        },
        cancelAndDrain: (_, _) async {},
      );
      return Future.wait([
        for (var i = 0; i < 4; i++) client.requestPiece('server', i, 1),
      ]);
    }

    final first = requestWindow('first');
    await full.future;
    final windows = Future.wait([first, requestWindow('second')]);
    // Let both clients dispatch before any read can finish.
    await Future<void>.delayed(Duration.zero);
    release.complete();
    try {
      for (final pieces in await windows) {
        expect(pieces.map((piece) => piece.single), [0, 1, 2, 3]);
      }
      expect(peak, 4);
    } finally {
      await server.close();
      for (final client in clients.values) {
        await client.close();
      }
    }
  });

  test('route change drains old probes before reusing their slots', () async {
    final drain = Completer<void>();
    final sent = Completer<void>();
    var sends = 0;
    var drains = 0;
    final client = GroupFileTransport(
      groupId: 'group',
      eventId: 'event',
      authorized: (_) => true,
      sendEncrypted: (_, _, _) async {
        if (++sends == GroupFileTransport.maxQueries) sent.complete();
      },
      cancelAndDrain: (_, _) async {
        drains++;
        await drain.future;
      },
    );
    final checks = List.generate(
      GroupFileTransport.maxQueries,
      (i) => expectLater(client.queryAvailability('peer-$i'), throwsStateError),
    );
    await sent.future;
    expect(client.interruptAvailability(), isTrue);
    expect(client.interruptAvailability(), isFalse);
    await expectLater(client.queryAvailability('another'), throwsStateError);
    expect(sends, GroupFileTransport.maxQueries);
    drain.complete();
    await Future.wait(checks);
    expect(drains, GroupFileTransport.maxQueries);
    await client.close();
  });

  test(
    'availability window includes requests still draining after timeout',
    () async {
      final drain = Completer<void>();
      final allDraining = Completer<void>();
      var cancellations = 0;
      final client = GroupFileTransport(
        groupId: 'group',
        eventId: 'event',
        authorized: (_) => true,
        timeout: const Duration(milliseconds: 20),
        sendEncrypted: (_, _, _) async {},
        cancelAndDrain: (_, _) async {
          if (++cancellations == 4) allDraining.complete();
          await drain.future;
        },
      );
      final checks = List.generate(
        4,
        (_) => expectLater(
          client.queryAvailability('peer'),
          throwsA(isA<TimeoutException>()),
        ),
      );
      await allDraining.future;
      await expectLater(client.queryAvailability('peer'), throwsStateError);
      drain.complete();
      await Future.wait(checks);
      await client.close();
    },
  );

  test('closing while a request is still being answered is no error', () async {
    // The answer fails once the connection closes under it.
    final answering = Completer<void>();
    final cut = Completer<void>();
    late GroupFileTransport client;
    late GroupFileTransport server;
    client = GroupFileTransport(
      groupId: 'group',
      eventId: 'event',
      authorized: (peer) => peer == 'server',
      timeout: const Duration(seconds: 5),
      sendEncrypted: (peer, id, frame) async {
        // As the app's receivers do: the answer's failure is reported there.
        unawaited(
          server.receive('client', frame).catchError((Object _) => false),
        );
      },
      cancelAndDrain: (peer, id) async {},
    );
    server = GroupFileTransport(
      groupId: 'group',
      eventId: 'event',
      authorized: (peer) => peer == 'client',
      sendEncrypted: (peer, id, frame) async {
        answering.complete();
        await cut.future;
        throw StateError('Group file connection closed.');
      },
      // Cut a moment later: closing is already waiting for the answer.
      cancelAndDrain: (peer, id) async {
        Timer(const Duration(milliseconds: 10), () {
          if (!cut.isCompleted) cut.complete();
        });
      },
      availablePieces: (peer) async => {0},
    );
    final asked = expectLater(
      client.queryAvailability('server'),
      throwsA(anything),
    );
    await answering.future;
    await server.close();
    await client.close();
    await asked;
  });

  test(
    'availability and binary pieces cross a bound authenticated channel',
    () async {
      late GroupFileTransport client;
      late GroupFileTransport server;
      final cancelled = <String>[];
      client = GroupFileTransport(
        groupId: 'group',
        eventId: 'event',
        authorized: (peer) => peer == 'server',
        sendEncrypted: (peer, id, frame) async {
          await server.receive('client', frame);
        },
        cancelAndDrain: (peer, id) async {
          cancelled.add(id);
        },
      );
      server = GroupFileTransport(
        groupId: 'group',
        eventId: 'event',
        authorized: (peer) => peer == 'client',
        sendEncrypted: (peer, id, frame) async {
          await client.receive('server', frame);
        },
        cancelAndDrain: (peer, id) async {},
        availablePieces: (peer) async => {0, 2},
        readPiece: (peer, piece) async =>
            piece == 0 ? Uint8List.fromList([0, 255, 7]) : null,
      );
      expect(await client.queryAvailability('server'), {0, 2});
      expect(await client.requestPiece('server', 0, 3), [0, 255, 7]);
      await expectLater(client.requestPiece('server', 1, 3), throwsStateError);
      expect(cancelled, hasLength(3));
      await client.close();
      await server.close();
    },
  );

  test(
    'wrong event and wrong authenticated peer cannot satisfy a request',
    () async {
      late GroupFileTransport client;
      client = GroupFileTransport(
        groupId: 'group',
        eventId: 'event',
        authorized: (_) => true,
        timeout: const Duration(milliseconds: 20),
        sendEncrypted: (peer, id, frame) async {
          Uint8List reply(String event) {
            final json = utf8.encode(
              jsonEncode({
                'version': 1,
                'groupId': 'group',
                'eventId': event,
                'requestId': id,
                'type': 'piece',
                'piece': 0,
              }),
            );
            final output = Uint8List(4 + json.length + 1);
            ByteData.sublistView(output).setUint32(0, json.length);
            output.setRange(4, 4 + json.length, json);
            return output;
          }

          expect(await client.receive('server', reply('other')), isFalse);
          expect(await client.receive('impostor', reply('event')), isFalse);
        },
        cancelAndDrain: (_, _) async {},
      );
      await expectLater(
        client.requestPiece('server', 0, 1),
        throwsA(isA<Exception>()),
      );
      await client.close();
    },
  );
}
