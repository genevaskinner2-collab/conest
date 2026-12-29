import 'dart:convert';
import 'dart:io';
import 'package:conest/src/conversation_lobby_wire.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('lobby preserves signed Dart v1 bytes and limits wire size', () {
    final expected = Platform.environment['CONEST_LOBBY_NATIVE'];
    if (expected != null) expect(nativeLobbyAvailable, expected == '1');
    final at = DateTime.utc(2026, 12, 29);
    for (final body in [
      'hello\n🪁\ud800\\',
      'x' * 66000,
      '\u0001' * 18000,
      '🚦' * 26000,
    ]) {
      for (final signature in [null, 'sig']) {
        final bytes = lobbyJson(
          id: 'm',
          account: 'a',
          device: 'd',
          displayName: '',
          created: at,
          body: body,
          publicKey: 'k',
          signature: signature,
        );
        final wire = utf8.encode(
          jsonEncode({
            'version': 1,
            'messageId': 'm',
            'senderAccountId': 'a',
            'senderDeviceId': 'd',
            'senderDisplayName': '',
            'createdAt': at.toIso8601String(),
            'body': body,
            'publicKeyBase64': 'k',
            'signatureBase64': ?signature,
          }),
        );
        if (wire.length > lobbyPayloadLimit) {
          expect(bytes, isNull);
        } else {
          expect(bytes, wire);
        }
      }
    }
  });

  test('only live LAN messages reach publication after verification', () {
    for (var flags = 0; flags < 64; flags++) {
      for (final phase in LobbyPhase.values) {
        final required = switch (phase) {
          LobbyPhase.prepare => 3,
          LobbyPhase.send => 7,
          LobbyPhase.inspect => 31,
          LobbyPhase.publish => 63,
        };
        for (final bytes in [0, 1, lobbyPayloadLimit, lobbyPayloadLimit + 1]) {
          final allowed = lobbyAccept(
            phase,
            current: flags & 1 != 0,
            enabled: flags & 2 != 0,
            local: flags & 4 != 0,
            fresh: flags & 8 != 0,
            matched: flags & 16 != 0,
            verified: flags & 32 != 0,
            bytes: bytes,
          );
          expect(
            allowed,
            flags & required == required &&
                bytes <= lobbyPayloadLimit &&
                (phase == LobbyPhase.prepare || bytes > 0),
          );
        }
      }
    }
  });
}
