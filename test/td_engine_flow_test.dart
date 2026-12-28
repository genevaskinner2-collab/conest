import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:conest/src/telegram/td_engine.dart';
import 'package:flutter_test/flutter_test.dart';

/// Synthetic receiver with exactly the same owner, port and exit handshake
/// as the packaged library. Exhaustion simulates a failed native read.
void _scriptedReader((String, SendPort) args) {
  final rows = (jsonDecode(args.$1) as List).cast<String>().iterator;
  startTdReads(args.$2, () {
    if (!rows.moveNext()) throw StateError('reader stopped');
    return rows.current;
  });
}

void _busyReader((String, SendPort) args) {
  var n = 0;
  startTdReads(args.$2, () => 'row-${++n}');
}

void _closingReader((String, SendPort) args) {
  startTdReads(args.$2, () => args.$1);
}

Future<(SendPort, StreamIterator<dynamic>)> _start(
  String? Function() next,
) async {
  final destination = ReceivePort();
  addTearDown(destination.close);
  final events = StreamIterator<dynamic>(destination);
  addTearDown(events.cancel);
  final reader = startTdReads(destination.sendPort, next);
  addTearDown(reader.close);
  expect(await events.moveNext(), isTrue);
  return (events.current as SendPort, events);
}

void main() {
  test('TDLib demand bounds pending updates and refills one slot', () async {
    var count = 0;
    final (control, events) = await _start(() {
      if (++count > 9) throw StateError('read beyond the window');
      return 'row-$count';
    });
    expect(count, 0);
    control.send(true);
    for (var i = 1; i <= 8; i++) {
      expect(await events.moveNext(), isTrue);
      expect(events.current, 'row-$i');
    }
    await pumpEventQueue();
    expect(count, 8);
    control.send(true);
    expect(await events.moveNext(), isTrue);
    expect(events.current, 'row-9');
    await pumpEventQueue();
    expect(count, 9);
  });

  test(
    'TDLib demand accounts for Unicode and indivisible large objects',
    () async {
      final part = '🌍' * 8192;
      final large = 'L' * 64000;
      final rows = [part, part, large, large];
      var count = 0;
      final (control, events) = await _start(() => rows[count++]);
      control.send(true);
      for (var i = 0; i < 2; i++) {
        expect(await events.moveNext(), isTrue);
        expect(events.current, part);
      }
      await pumpEventQueue();
      expect(count, 2);
      control.send(true);
      expect(await events.moveNext(), isTrue);
      expect(events.current, large);
      control.send(true);
      await pumpEventQueue();
      // Acknowledging only the second small frame leaves the large one.
      expect(count, 3);
      control.send(true);
      expect(await events.moveNext(), isTrue);
      expect(events.current, large);
      await pumpEventQueue();
      expect(count, 4);
    },
  );

  test(
    'TDLib idle timeouts stay local and the next answer is immediate',
    () async {
      var reads = 0;
      final answer = 'x' * 32768;
      final (control, events) = await _start(
        () => ++reads <= 2 ? null : answer,
      );
      control.send(true);
      expect(await events.moveNext(), isTrue);
      expect(events.current, answer);
      expect(reads, 3);
    },
  );

  for (final started in [false, true]) {
    test(
      'TDLib can stop without an acknowledgement, started=$started',
      () async {
        final destination = ReceivePort();
        addTearDown(destination.close);
        final events = StreamIterator<dynamic>(destination);
        addTearDown(events.cancel);
        final reader = await Isolate.spawn(_busyReader, (
          '',
          destination.sendPort,
        ), onExit: destination.sendPort);
        addTearDown(() => reader.kill(priority: Isolate.immediate));
        expect(await events.moveNext(), isTrue);
        final control = events.current as SendPort;
        if (started) {
          control.send(true);
          for (var i = 1; i <= 8; i++) {
            expect(await events.moveNext(), isTrue);
            expect(events.current, 'row-$i');
          }
        }
        control.send(false);
        expect(
          await events.moveNext().timeout(const Duration(seconds: 5)),
          isTrue,
        );
        expect(events.current, isNull);
      },
    );
  }

  test(
    'TDLib stops on the last close while updates remain available',
    () async {
      final router = TdRouter();
      final stopped = Completer<void>();
      var losses = 0;
      final closed = jsonEncode({
        '@client_id': 1,
        '@type': 'updateAuthorizationState',
        'authorization_state': {'@type': 'authorizationStateClosed'},
      });
      final supervisor = TdReaderSupervisor(
        () => TdReaderHandle.spawn(closed, router, reader: _closingReader),
        onDied: () => losses++,
      );
      addTearDown(() => supervisor.stopIfIdle(0));
      router.register(1, (row) {
        router.unregister(1);
        stopped.complete(supervisor.stopIfIdle(router.clients));
      });
      await supervisor.ensure();
      await stopped.future.timeout(const Duration(seconds: 5));
      expect(supervisor.running, isFalse);
      expect(losses, 0);
    },
  );

  test(
    'TDLib file progress, replies and closes arrive in order before exit',
    () async {
      final router = TdRouter();
      final order = <String>[];
      router.register(1, (row) {
        order.add('first-${row['seq']}');
        if (row['@type'] == 'updateAuthorizationState') router.unregister(1);
      }, onLost: () => order.add('lost-1'));
      router.register(2, (row) {
        order.add('second-${row['@extra'] ?? row['seq']}');
      }, onLost: () => order.add('lost-2'));
      final script = [
        for (var i = 0; i < 9; i++) 'malformed',
        for (var i = 0; i < 9; i++) '{"@client_id":99}',
        for (var i = 0; i < 33; i++)
          jsonEncode({
            '@client_id': i.isEven ? 1 : 2,
            '@type': 'updateFile',
            'seq': i,
            'file': {'id': 42, 'downloaded_size': i},
          }),
        jsonEncode({
          '@client_id': 2,
          '@type': 'error',
          '@extra': 'reply',
          'message': 'x' * 65536,
        }),
        jsonEncode({
          '@client_id': 1,
          '@type': 'updateAuthorizationState',
          'seq': 'closed',
          'authorization_state': {'@type': 'authorizationStateClosed'},
        }),
        '{"@client_id":1,"seq":"late"}',
        '{"@client_id":2,"seq":"last"}',
      ];
      final lost = Completer<void>();
      final supervisor = TdReaderSupervisor(
        () => TdReaderHandle.spawn(
          jsonEncode(script),
          router,
          reader: _scriptedReader,
        ),
        onDied: () {
          router.readerDied();
          lost.complete();
        },
      );
      addTearDown(() => supervisor.stopIfIdle(0));
      await supervisor.ensure();
      await lost.future.timeout(const Duration(seconds: 5));
      expect(supervisor.running, isFalse);
      expect(order, [
        for (var i = 0; i < 33; i++) '${i.isEven ? 'first' : 'second'}-$i',
        'second-reply',
        'first-closed',
        'second-last',
        'lost-2',
      ]);
    },
  );
}
