import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:conest/src/iroh_ffi_bridge.dart';
import 'package:conest/src/iroh_transport.dart';
import 'package:flutter_test/flutter_test.dart';

Future<IrohBridgeStatus> _open(FfiNativeIrohBridge bridge) {
  final rng = Random.secure();
  return bridge.start(
    secretKeySeed: Uint8List.fromList(
      List.generate(32, (_) => rng.nextInt(256)),
    ),
    relayEnabled: false,
    relayUrls: const [],
  );
}

List<String> _loopback(IrohBridgeStatus status) => {
  for (final address in status.directAddresses)
    if (address.startsWith('['))
      '[::1]:${address.split(':').last}'
    else
      '127.0.0.1:${address.split(':').last}',
}.toList();

void main() {
  final native = Platform.environment['CONEST_IROH_LOOPBACK'] == '1';
  test(
    'Iroh native stop drains an interrupted start before reopen',
    () async {
      final bridge = FfiNativeIrohBridge.tryCreate()!;
      addTearDown(bridge.close);
      final opening = _open(bridge);
      final cancelled = expectLater(opening, throwsA(isA<StateError>()));
      final stop = bridge.close();
      await Future.wait([stop, cancelled]);
      final status = await _open(bridge);
      expect(status.relayEnabled, isFalse);
    },
    skip: native ? null : 'Requires local native Iroh loopback',
  );
  test(
    'Iroh native stop releases paused media and retires envelope listeners',
    () async {
      final bridge = FfiNativeIrohBridge.tryCreate()!;
      final closed = Completer<void>();
      final inbound = bridge.inbound.listen((_) {}, onDone: closed.complete);
      final media = bridge.datagrams.listen((_) {})..pause();
      final stopping = bridge.close();
      try {
        await stopping.timeout(const Duration(seconds: 1));
        await closed.future.timeout(const Duration(seconds: 1));
      } finally {
        await media.cancel();
        await inbound.cancel();
        await stopping;
      }
    },
    skip: native ? null : 'Requires the native Iroh bridge',
  );
  test(
    'Iroh native stop and reopen receives direct envelopes and media twice',
    () async {
      final a = FfiNativeIrohBridge.tryCreate()!;
      final b = FfiNativeIrohBridge.tryCreate()!;
      final source = await _open(a);
      addTearDown(a.close);
      expect(source.relayEnabled, isFalse);
      for (var round = 1; round <= 2; round++) {
        final destination = await _open(b);
        final inbound = StreamIterator(b.inbound);
        final media = StreamIterator(b.datagrams);
        try {
          expect(destination.relayEnabled, isFalse);
          final hints = _loopback(destination);
          expect(hints, isNotEmpty);
          final data = Uint8List.fromList([round, 17, 255]);
          final received = inbound.moveNext();
          final receipt = await a.sendEnvelope(
            remoteEndpointId: destination.endpointId,
            bytes: data,
            directAddresses: hints,
            allowRelay: false,
          );
          expect(receipt.accepted, isTrue);
          expect(receipt.relayed, isFalse);
          expect(await received.timeout(const Duration(seconds: 3)), isTrue);
          expect(inbound.current.senderEndpointId, source.endpointId);
          expect(inbound.current.bytes, data);
          expect(inbound.current.relayed, isFalse);
          final heard = media.moveNext();
          final sent = await a.sendDatagram(
            remoteEndpointId: destination.endpointId,
            bytes: data,
            allowRelay: false,
          );
          expect(sent.accepted, isTrue);
          expect(sent.relayed, isFalse);
          expect(
            await heard.timeout(const Duration(seconds: 3)),
            isTrue,
            reason: 'Missing media in endpoint lifetime $round',
          );
          expect(media.current.senderEndpointId, source.endpointId);
          expect(media.current.bytes, data);
          expect(media.current.relayed, isFalse);
        } finally {
          await inbound.cancel();
          await media.cancel();
          await b.close();
        }
      }
    },
    skip: native ? null : 'Requires local native Iroh loopback',
  );
}
