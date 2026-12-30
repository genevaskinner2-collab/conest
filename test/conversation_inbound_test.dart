import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:conest/src/conversation_inbound.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('inbound plans retain protocol and field requirements', () {
    final native = Platform.environment['CONEST_CONVERSATION_INBOUND_NATIVE'];
    if (native != null) {
      expect(nativeConversationInboundAvailable, native == '1');
    }
    for (final kind in [
      'lan_lobby_message',
      'account_link',
      'contact_exchange',
      'direct_message',
    ]) {
      for (final protocol in [0, 1, 2, 3, 4]) {
        for (var mask = 0; mask < 1024; mask++) {
          bool bit(int n) => mask & (1 << n) != 0;
          final type = bit(5) ? mask & 1 : (bit(2) ? 2 : null);
          final actual = inboundPlan(
            protocol: protocol,
            kind: kind,
            ageMicros: 0,
            addressed: bit(0),
            linkOpen: bit(1),
            pairKind: bit(2),
            sessionKind: bit(3),
            sessionReady: bit(4),
            sessionType: type,
            payload: bit(6),
            nonce: bit(7),
            encrypted: bit(8),
            mac: bit(9),
          );
          var expected = EnvelopePlan.drop;
          if (kind == 'lan_lobby_message') {
            if (protocol == 1) expected = EnvelopePlan.lobby;
          } else if (bit(0)) {
            if (protocol == 1 && bit(6)) {
              if (kind == 'account_link' && bit(1)) {
                expected = EnvelopePlan.link;
              }
              if (kind == 'contact_exchange') expected = EnvelopePlan.exchange;
            }
            if (protocol == 2 &&
                bit(2) &&
                !bit(6) &&
                bit(7) &&
                bit(8) &&
                bit(9)) {
              expected = EnvelopePlan.pair;
            }
            if (protocol == 3 &&
                bit(3) &&
                bit(4) &&
                bit(5) &&
                !bit(6) &&
                !bit(7) &&
                bit(8) &&
                !bit(9)) {
              expected = EnvelopePlan.session;
            }
          }
          expect(actual, expected);
        }
      }
    }
  });

  test('clock limits retain exact microsecond boundaries', () {
    EnvelopePlan at(int micros) => inboundPlan(
      ageMicros: micros,
      protocol: 1,
      kind: 'contact_exchange',
      addressed: true,
      linkOpen: false,
      pairKind: false,
      sessionKind: false,
      sessionReady: false,
      sessionType: null,
      payload: true,
      nonce: false,
      encrypted: false,
      mac: false,
    );
    const day = Duration.microsecondsPerDay;
    expect(at(-day), EnvelopePlan.exchange);
    expect(at(-day - 1), EnvelopePlan.drop);
    expect(at(30 * day), EnvelopePlan.exchange);
    expect(at(30 * day + 1), EnvelopePlan.drop);
  });

  test('bounded field lengths retain SDK wire semantics', () {
    void compare(String value, int limit) {
      var expected = -1;
      try {
        final size = base64Decode(value).length;
        if (size <= limit) expected = size;
      } on FormatException {
        // Rejected by the same SDK that the handler will use.
      }
      expect(
        inboundBase64Bytes(value, limit),
        expected,
        reason: 'wire length ${value.length}, limit $limit',
      );
    }

    final random = Random(23);
    for (var n = 0; n <= 160; n++) {
      final bytes = List.generate(n, (i) => random.nextInt(256));
      final encoded = base64Encode(bytes);
      final url = base64UrlEncode(bytes);
      for (final wire in [
        encoded,
        url,
        url.replaceAll('=', ''),
        url.replaceAll('=', '%3d'),
        encoded.replaceFirst('=', '%3D'),
        encoded.replaceAll('=', '%3D'),
        '$encoded=',
        '$encoded%3d',
        '$encoded ',
        '$encoded\n',
      ]) {
        compare(wire, n);
        compare(wire, n - 1);
        compare(wire, n + 16);
      }
      if (encoded.isEmpty) continue;
      for (final char in [
        '@',
        '=',
        '%',
        '\u0000',
        '\u0080',
        '\u0141',
        'A',
        '_',
        '-',
        '/',
        '+',
      ]) {
        final index = random.nextInt(encoded.length);
        compare(encoded.replaceRange(index, index + 1, char), n + 4);
      }
    }
    for (final prefix in ['', 'AAAA' * 16, '____' * 17]) {
      for (final tail in [
        'AA==',
        'AB==',
        'AQI=',
        'AQJ=',
        'AA=%3D',
        'AA%3d=',
        'AA%3d%3D',
        'AA%3',
        'AA%2B%2F',
        'AA%3e%3D',
        'AQI',
        'AQ',
        'AAA==',
        'AA==AAAA',
      ]) {
        compare('$prefix$tail', 1024);
      }
    }
  });
}
