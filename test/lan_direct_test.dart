import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:conest/src/lan_direct.dart';
import 'package:conest/src/local_relay_node.dart';
import 'package:conest/src/models.dart';

RelayEnvelope _envelope(int index) => RelayEnvelope(
  kind: 'attachment_chunk',
  messageId: 'chunk-$index',
  conversationId: 'conversation',
  senderAccountId: 'account-a',
  senderDeviceId: 'device-a',
  recipientDeviceId: 'device-b',
  createdAt: DateTime.utc(2026),
  payloadBase64: base64Encode(<int>[index & 0xff]),
);

Future<int> _putRaw(int port, RelayEnvelope envelope, HttpClient client) async {
  final request = await client.putUrl(
    Uri.parse('http://127.0.0.1:$port/v1/chunk'),
  );
  final body = utf8.encode(jsonEncode(envelope.toJson()));
  request.contentLength = body.length;
  request.add(body);
  final response = await request.close();
  await response.drain<void>();
  return response.statusCode;
}

void main() {
  test('clock correction never revives or extends a LAN endpoint', () {
    final sent = DateTime.utc(2026, 12, 30);
    const lifetime = Duration(minutes: 30);
    const tick = Duration(microseconds: 1);
    final endpoint = LanDirectEndpoint(
      host: '10.0.0.5',
      port: 7117,
      cachedAt: sent,
    );
    expect(endpoint.usableAt(sent.subtract(tick), lifetime), isFalse);
    expect(endpoint.usableAt(sent, lifetime), isTrue);
    final deadline = sent.add(lifetime);
    expect(endpoint.usableAt(deadline, lifetime), isTrue);
    expect(endpoint.usableAt(deadline.add(tick), lifetime), isFalse);
    endpoint.demotedUntil = deadline;
    expect(endpoint.usableAt(deadline.subtract(tick), lifetime), isFalse);
    expect(endpoint.usableAt(deadline, lifetime), isTrue);
    expect(endpoint.usableAt(deadline.add(tick), lifetime), isFalse);
    expect(endpoint.demotedUntil, deadline);
    expect(endpoint.cachedAt, sent);
  });

  test(
    'an authenticated cable keeps its numeric zone only on the socket',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final port = server.port;
      final received = <String?>[];
      server.listen((request) async {
        received.add(request.headers.value(HttpHeaders.hostHeader));
        await request.drain<void>();
        await request.response.close();
      });
      final channel = HttpLanDirectChannel();
      addTearDown(() async {
        await channel.stop();
        await server.close(force: true);
      });
      final opened = <String>[];
      final outside = Zone.current;
      Future<bool> put(String host) =>
          channel.putEnvelope(host: host, port: port, envelope: _envelope(1));
      await IOOverrides.runZoned(
        () async {
          expect(isValidLanDirectHost('fe80::2%3'), isFalse);
          expect(await put('fe80::2%3'), isFalse);
          expect(opened, isEmpty);
          final allowed = {'fe80::2%3', 'fe80::2%25', 'fe80::2%253'};
          channel.allowCableEndpoint = (host, p) =>
              p == port && allowed.contains(host);
          for (final host in allowed) {
            expect(await put(host), isTrue, reason: channel.lastPutFailure);
          }
          expect(opened, allowed.toList());
          expect(received, hasLength(3));
          expect(
            received.every((host) => host != null && !host.contains('%')),
            isTrue,
          );
          allowed.remove('fe80::2%3');
          expect(await put('fe80::2%3'), isFalse);
          expect(received, hasLength(3));
          channel.retireCableHost('fe80::2%3');
          allowed.add('fe80::2%3');
          expect(await put('fe80::2%3'), isTrue);
          expect(opened.last, 'fe80::2%3');
          expect(opened, hasLength(4));
        },
        socketStartConnect: (host, p, {sourceAddress, int sourcePort = 0}) {
          opened.add((host as InternetAddress).address);
          return outside.run(
            () => Socket.startConnect(InternetAddress.loopbackIPv4, p),
          );
        },
      );
    },
  );

  test('LAN block digests carry only 32 bytes into worker isolates', () async {
    final outside = Zone.current;
    final channel = HttpLanDirectChannel();
    addTearDown(channel.stop);
    final received = Completer<LanAttachmentBlock>();
    channel.onAttachmentBlock = (block) async => received.complete(block);
    final digest = Uint8List.fromList(List.generate(32, (i) => 255 - i));
    final payload = Uint8List(4 * 1024 * 1024 + 16)..[42] = 79;
    // Exercise the real binary encoder and decoder on loopback only.
    final loopback = InternetAddress.loopbackIPv4;
    await IOOverrides.runZoned(
      () async {
        final port = await channel.start();
        expect(port, isNotNull);
        expect(
          await channel.putAttachmentBlock(
            host: '192.168.0.10',
            port: port!,
            block: LanAttachmentBlock(
              attachmentId: 'test',
              index: 1,
              hash: digest,
              ciphertext: payload,
            ),
          ),
          isTrue,
          reason: channel.lastPutFailure,
        );
      },
      serverSocketBind:
          (_, port, {backlog = 0, v6Only = false, shared = false}) =>
              outside.run(() => ServerSocket.bind(loopback, port)),
      socketStartConnect: (_, port, {sourceAddress, sourcePort = 0}) =>
          outside.run(() => Socket.startConnect(loopback, port)),
    );
    final block = await received.future;
    expect(block.hash, digest);
    expect(block.ciphertext.length, payload.length);
    expect(block.ciphertext[42], 79);
    expect(await _workerDigestBufferBytes(block.hash), 32);
  });

  test(
    'direct binary files share the messaging port without relay storage',
    () async {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      );
      final host = interfaces
          .expand((entry) => entry.addresses)
          .map((address) => address.address)
          .firstWhere(isValidLanDirectHost);
      final direct = HttpLanDirectChannel();
      addTearDown(direct.stop);
      final directPort = await direct.start();
      final blocks = <LanAttachmentBlock>[];
      direct.onAttachmentBlock = (block) async {
        blocks.add(block);
      };
      final reserved = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final ingressPort = reserved.port;
      await reserved.close();
      expect(directPort, isNotNull);
      final node = LocalRelayNode()..onAttachmentSocket = direct.serveShared;
      var relayStores = 0;
      node.onEnvelopeStored = (_, _) => relayStores++;
      addTearDown(node.stop);
      await node.start(ingressPort);
      final client = HttpLanDirectChannel();
      addTearDown(client.stop);
      final bytes = Uint8List(4 * 1024 * 1024 + 16)..[42] = 79;
      for (var index = 0; index < 3; index++) {
        expect(
          await client.putAttachmentBlock(
            host: host,
            port: ingressPort,
            block: LanAttachmentBlock(
              attachmentId: 'test',
              index: index,
              hash: Uint8List(32),
              ciphertext: bytes,
            ),
          ),
          isTrue,
          reason: client.lastPutFailure,
        );
      }
      for (var i = 0; i < 100 && blocks.length < 3; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(blocks, hasLength(3));
      expect(blocks.last.ciphertext, bytes);
      expect(relayStores, 0);
      expect(node.attachmentIngressPort, ingressPort);
    },
  );

  test(
    'shared HTTP keeps the client socket and closes interrupted PUTs',
    () async {
      final channel = HttpLanDirectChannel()..onEnvelope = (_) async {};
      addTearDown(channel.stop);
      expect(await channel.start(), isNotNull);
      final relay = LocalRelayNode();
      addTearDown(relay.stop);
      final accepted = Completer<int>();
      var connections = 0;
      relay.onAttachmentSocket = (socket, input) {
        connections++;
        if (!accepted.isCompleted) accepted.complete(socket.remotePort);
        return channel.serveShared(socket, input);
      };
      final loopback = InternetAddress.loopbackIPv4;
      final reserved = await ServerSocket.bind(loopback, 0);
      final port = reserved.port;
      await reserved.close();
      await relay.start(port);
      final socket = await Socket.connect(loopback, port);
      addTearDown(socket.destroy);
      final done = socket.drain<void>();
      socket.write('PU');
      await socket.flush();
      socket.write(
        'T /v1/chunk HTTP/1.1\r\nHost: localhost\r\n'
        'Content-Length: 1048576\r\n\r\n{}',
      );
      await socket.flush();
      expect(await accepted.future, socket.port);
      await channel.stop();
      await done.timeout(const Duration(seconds: 2));
      expect(channel.acceptedEnvelopeCount, 0);

      // Rebinding the direct listener must not strand the shared port.
      expect(await channel.start(), isNotNull);
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      expect(await _putRaw(port, _envelope(1), client), HttpStatus.accepted);
      final request = await client.putUrl(
        Uri.parse('http://127.0.0.1:$port/v1/chunk'),
      );
      request.headers.chunkedTransferEncoding = true;
      final body = utf8.encode(jsonEncode(_envelope(2).toJson()));
      request.add(body.sublist(0, 3));
      await request.flush();
      request.add(body.sublist(3));
      final response = await request.close();
      await response.drain<void>();
      expect(response.statusCode, HttpStatus.accepted);
      expect(channel.acceptedEnvelopeCount, 2);
      expect(connections, 2, reason: 'Reuse the shared HTTP connection');
    },
  );

  test(
    'timed-out LAN uploads release pooled connections for the next block',
    () async {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      );
      final host = interfaces
          .expand((entry) => entry.addresses)
          .map((address) => address.address)
          .firstWhere(isValidLanDirectHost);
      final server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
      addTearDown(() => server.close(force: true));
      var hang = true;
      server.listen((request) async {
        try {
          await request.drain<void>();
          if (hang) return;
          request.response.statusCode = HttpStatus.accepted;
          await request.response.close();
        } catch (_) {}
      });
      final channel = HttpLanDirectChannel();
      addTearDown(channel.stop);
      final failed = await Future.wait([
        for (var i = 0; i < 20; i++)
          channel.putEnvelope(
            host: host,
            port: server.port,
            envelope: _envelope(i),
            timeout: const Duration(milliseconds: 300),
          ),
      ]);
      expect(failed, everyElement(isFalse));
      hang = false;
      expect(
        await channel.putEnvelope(
          host: host,
          port: server.port,
          envelope: _envelope(21),
          timeout: const Duration(seconds: 2),
        ),
        isTrue,
        reason: channel.lastPutFailure,
      );
    },
  );

  test('LAN-direct accepts only private or link-local literal addresses', () {
    for (final host in const <String>[
      '10.0.0.1',
      '172.16.0.1',
      '172.31.255.254',
      '192.168.1.5',
      '169.254.1.5',
      'fd00::1',
      'fe80::1',
    ]) {
      expect(isValidLanDirectHost(host), isTrue, reason: host);
    }
    for (final host in const <String>[
      '127.0.0.1',
      '0.0.0.0',
      '8.8.8.8',
      'example.com',
      '::',
      '::1',
      '192.168.1.1.evil',
    ]) {
      expect(isValidLanDirectHost(host), isFalse, reason: host);
    }
  });

  test(
    'LAN-direct server rejects oversized requests before reading a body',
    () async {
      final channel = HttpLanDirectChannel();
      addTearDown(channel.stop);
      final port = await channel.start();
      expect(port, isNotNull);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final request = await client.putUrl(
        Uri.parse('http://127.0.0.1:$port/v1/chunk'),
      );
      final oversizedLength = 5 * 1024 * 1024 + 1;
      request.contentLength = oversizedLength;
      request.add(Uint8List(oversizedLength));
      final response = await request.close().timeout(
        const Duration(seconds: 5),
      );
      await response.drain<void>();

      expect(response.statusCode, HttpStatus.requestEntityTooLarge);
    },
  );

  test(
    'LAN-direct accepts a pipelined block window without handler starvation',
    () async {
      final channel = HttpLanDirectChannel();
      addTearDown(channel.stop);
      channel.onEnvelope = (_) async {
        await Future<void>.delayed(const Duration(milliseconds: 150));
      };
      final port = await channel.start();
      expect(port, isNotNull);

      final client = HttpClient()..maxConnectionsPerHost = 64;
      addTearDown(() => client.close(force: true));
      final statuses = await Future.wait(<Future<int>>[
        for (var index = 0; index < 32; index++)
          _putRaw(port!, _envelope(index), client),
      ]).timeout(const Duration(seconds: 5));

      expect(statuses, everyElement(HttpStatus.accepted));
    },
  );

  test(
    'LAN-direct rate ceiling does not cut off a normal block stream',
    () async {
      final channel = HttpLanDirectChannel();
      addTearDown(channel.stop);
      channel.onEnvelope = (_) async {};
      final port = await channel.start();
      expect(port, isNotNull);

      final client = HttpClient()..maxConnectionsPerHost = 32;
      addTearDown(() => client.close(force: true));
      for (var start = 0; start < 256; start += 32) {
        final statuses = await Future.wait(<Future<int>>[
          for (var index = start; index < start + 32; index++)
            _putRaw(port!, _envelope(index), client),
        ]);
        expect(statuses, everyElement(HttpStatus.accepted));
      }
    },
  );
}

Future<int> _workerDigestBufferBytes(Uint8List hash) =>
    Isolate.run(() => hash.buffer.lengthInBytes);
