import 'dart:io';
import 'package:conest/src/conversation_exchange_plan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('contact exchange uses the installed ABI when available', () {
    final expected = Platform.environment['CONEST_EXCHANGE_NATIVE'];
    if (expected != null) expect(nativeExchangeAvailable, expected == '1');
  });
  test('an explicit reply belongs to a current pairing', () {
    for (final response in [null, 'accepted', 'declined']) {
      for (var bits = 0; bits < 2048; bits++) {
        bool has(int mask) => bits & mask == mask;
        final action = exchangePlan(
          response: response,
          current: has(1),
          authenticated: has(2),
          known: has(4),
          pinned: has(8),
          blocked: has(16),
          waiting: has(32),
          closed: has(64),
          matched: has(128),
          retired: has(256),
          fresh: has(512),
          replaced: has(1024),
        );
        final expected = switch (response) {
          _ when !has(1) || bits & 1296 != 0 || has(4) && !has(8) =>
            ContactExchange.ignore,
          null when !has(2) =>
            !has(4) || has(64)
                ? ContactExchange.request
                : ContactExchange.answer,
          _ when !has(6) || response != null && !has(128) =>
            ContactExchange.ignore,
          _ when !has(544) || has(64) => ContactExchange.profile,
          'accepted' => ContactExchange.accepted,
          'declined' => ContactExchange.declined,
          _ => ContactExchange.implied,
        };
        expect(action, expected, reason: '$response/$bits');
      }
    }
  });
  test('encrypted declines withhold optional addresses and account lists', () {
    for (final own in [true, false]) {
      final decline = exchangeFields(
        response: 'declined',
        known: true,
        own: own,
      );
      expect(decline, (profile: false, bare: false, capabilities: false));
      expect(
        exchangeFields(response: 'accepted', known: false, own: own),
        isNull,
      );
      expect(exchangeFields(response: 'accepted', known: true, own: own), (
        profile: true,
        bare: false,
        capabilities: true,
      ));
      expect(exchangeFields(response: null, known: false, own: own), (
        profile: false,
        bare: true,
        capabilities: !own,
      ));
    }
  });
  test(
    'pending requests keep stable order with bounded eviction and exact ids',
    () {
      expect(pendingRequestMask(20, 0), 0xffffe);
      expect(pendingRequestMask(20, 2 << (3 * 19)), 0x7ffff);
      expect(pendingRequestMask(20, 4 << (3 * 19)), isNull);
      expect(pendingRequestMask(3, 5 | (6 << 3)), 4);
      expect(pendingRequestMask(21, 0), isNull);
      expect(pendingRequestMask(2, 1 << 6), isNull);
    },
  );
}
