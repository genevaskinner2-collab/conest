import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:conest/src/lan_direct.dart';
import 'package:conest/src/local_relay_node.dart';
import 'package:flutter_test/flutter_test.dart';

/// Measures only the shared HTTP listener. The fixture is already in memory,
/// so these samples exclude device networking, disk and encryption.
/// CONEST_RUN_LAN_INGRESS_BENCH=1 flutter test --no-pub -r expanded test/lan_shared_ingress_benchmark_test.dart
void main() {
  test(
    'shared LAN ingress with four concurrent 4 MiB blocks on loopback',
    () async {
      final outside = Zone.current;
      final loopback = InternetAddress.loopbackIPv4;
      await IOOverrides.runZoned(
        () async {
          final receiver = HttpLanDirectChannel();
          final sender = HttpLanDirectChannel();
          final relay = LocalRelayNode();
          addTearDown(relay.stop);
          addTearDown(receiver.stop);
          addTearDown(sender.stop);
          expect(await receiver.start(), isNotNull);
          relay.onAttachmentSocket = receiver.serveShared;
          final reservation = await ServerSocket.bind(loopback, 0);
          final port = reservation.port;
          await reservation.close();
          await relay.start(port);
          var received = 0;
          receiver.onAttachmentBlock = (block) async {
            if (block.ciphertext[42] == 79) received++;
          };
          final data = Uint8List(4 * 1024 * 1024 + 16)..[42] = 79;
          final blocks = [
            for (var index = 0; index < 4; index++)
              LanAttachmentBlock(
                attachmentId: 'bench',
                index: index,
                hash: Uint8List(32),
                ciphertext: data,
              ),
          ];
          final samples = <double>[];
          for (var lap = 0; lap < 5; lap++) {
            final timer = Stopwatch()..start();
            for (var window = 0; window < 4; window++) {
              final statuses = await Future.wait([
                for (final block in blocks)
                  sender.putAttachmentBlock(
                    host: '192.168.3.22',
                    port: port,
                    block: block,
                  ),
              ]);
              expect(
                statuses,
                everyElement(isTrue),
                reason: sender.lastPutFailure,
              );
            }
            samples.add(64e6 / timer.elapsedMicroseconds);
          }
          expect(received, 80);
          final ordered = [...samples]..sort();
          // ignore: avoid_print
          print(
            'Shared HTTP 64 MiB laps: '
            '${samples.map((rate) => rate.toStringAsFixed(1)).join(", ")} '
            'MiB/s, median ${ordered[2].toStringAsFixed(1)} MiB/s',
          );
        },
        serverSocketBind:
            (_, port, {backlog = 0, v6Only = false, shared = false}) =>
                outside.run(() => ServerSocket.bind(loopback, port)),
        socketStartConnect: (_, port, {sourceAddress, sourcePort = 0}) =>
            outside.run(() => Socket.startConnect(loopback, port)),
      );
    },
    skip: Platform.environment['CONEST_RUN_LAN_INGRESS_BENCH'] == '1'
        ? false
        : 'Opt in to the local HTTP throughput benchmark.',
  );
}
