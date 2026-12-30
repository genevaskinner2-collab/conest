import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:conest/src/native_queue.dart';
import 'package:conest/src/net/tor_frame.dart';
import 'package:conest/src/tor_carrier.dart' show NativeTorApi;
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'the Tor worker takes one frame per grant and survives bad input',
    () async {
      final host = '${'a' * 56}.onion';
      final packet = TorFrame.pack(host, Uint8List.fromList([0, 7, 255]));
      final raw = base64Encode(packet);
      final input = [
        'invalid',
        'null',
        '{"type":"frame","data":"!"}',
        '{"type":"frame","data":"$raw"}',
        '{"type":"result","requestId":"ok","ok":true}',
      ];
      var reads = 0;
      final destination = ReceivePort();
      final messages = StreamIterator<dynamic>(destination);
      final requests = startNativeReads(
        destination.sendPort,
        () => input[reads++],
        torFrames: true,
      );
      addTearDown(() async {
        requests.close();
        await messages.cancel();
        destination.close();
      });
      expect(await messages.moveNext(), isTrue);
      final grant = messages.current as SendPort;
      expect(reads, 0);
      for (var i = 0; i < input.length; i++) {
        grant.send(null);
        expect(await messages.moveNext(), isTrue);
        if (i < 3) {
          expect(messages.current, isFalse);
        } else if (i == 3) {
          final bytes = (messages.current as TransferableTypedData)
              .materialize()
              .asUint8List();
          final payload = TorFrame.unpack(bytes)!;
          expect(payload.$1, host);
          expect(payload.$2, [0, 7, 255]);
          expect(TorFrame.unpack(raw)!.$2, payload.$2);
        } else {
          expect(messages.current, {
            'type': 'result',
            'requestId': 'ok',
            'ok': true,
          });
        }
        await Future<void>.delayed(Duration.zero);
        expect(reads, i + 1);
      }
    },
  );

  test(
    'a typed packet and a legacy event enforce the same Tor frame limit',
    () {
      final header = TorFrame.pack('${'b' * 56}.onion', Uint8List(0));
      for (final size in [
        header.length,
        TorFrame.maxBytes,
        TorFrame.maxBytes + 1,
      ]) {
        final packet = Uint8List(size)..setAll(0, header);
        for (final data in [packet, base64Encode(packet)]) {
          expect(TorFrame.unpack(data) != null, size == TorFrame.maxBytes);
        }
      }
    },
  );

  // Only process-local status commands. No bootstrap, directories or
  // outside network connections are needed to exercise the real queue.
  final native = Platform.environment['CONEST_TOR_QUEUE_NATIVE'] == '1';
  test(
    'the selected Tor frame bridge reports the stopped service once',
    () async {
      final queue = NativeCommandQueue.tryOpen('tor')!;
      addTearDown(queue.dispose);
      final expected = Platform.environment['CONEST_TOR_FRAME_NATIVE'];
      if (expected != null) expect(queue.supportsTorFrames, expected == '1');
      expect(await queue.request('status'), {'running': false});
      final api = NativeTorApi.tryCreate()!;
      final host = '${'a' * 56}.onion';
      for (final size in [1, TorFrame.maxBytes]) {
        final storage = Uint8List(size + 6)..last = 123;
        await expectLater(
          api.send(host, Uint8List.sublistView(storage, 3, 3 + size)),
          throwsA(
            isA<NativeQueueException>().having(
              (error) => error.message,
              'message',
              'Tor is not running',
            ),
          ),
        );
      }
      await expectLater(api.send('bad', Uint8List(1)), throwsArgumentError);
      await expectLater(api.send(host, Uint8List(0)), throwsArgumentError);
      await expectLater(
        api.send(host, Uint8List(TorFrame.maxBytes + 1)),
        throwsArgumentError,
      );
      await queue.requestAndPark('status');
    },
    skip: native ? null : 'Requires the native Tor command queue',
    timeout: const Timeout(Duration(seconds: 10)),
  );
  test(
    'disposing during worker startup closes all pending callers',
    () async {
      final queue = NativeCommandQueue.tryOpen('tor')!;
      final closed = throwsA(
        isA<NativeQueueException>().having(
          (error) => error.message,
          'message',
          'Closed.',
        ),
      );
      final callers = [
        for (var i = 0; i < 8; i++)
          expectLater(queue.request('status'), closed),
      ];
      queue.dispose();
      await Future.wait(callers).timeout(const Duration(seconds: 3));
      await expectLater(queue.request('status'), closed);
    },
    skip: native ? null : 'Requires the native Tor command queue',
  );

  test(
    'native status survives shared startup, idle and reader replacement',
    () async {
      for (var round = 0; round < 2; round++) {
        final queue = NativeCommandQueue.tryOpen('tor')!;
        try {
          expect(NativeCommandQueue.tryOpen('tor'), same(queue));
          final calls = [for (var i = 0; i < 24; i++) queue.request('status')];
          await queue.requestAndPark('status');
          final replies = await Future.wait(
            calls,
          ).timeout(const Duration(seconds: 3));
          expect(replies, everyElement({'running': false}));
          expect(await queue.request('status'), {'running': false});
        } finally {
          queue.dispose();
        }
      }
    },
    skip: native ? null : 'Requires the native Tor command queue',
    timeout: const Timeout(Duration(seconds: 10)),
  );
}
