import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'package:conest/src/conversation_flights.dart';
import 'package:flutter_test/flutter_test.dart';

const _priority = <String, int>{
  'contact_exchange': -2,
  'ratchet_bundle': -1,
  'ratchet_bulk_key': 0,
  'route_update': 0,
  'lan_lobby_message': 0,
  'group_membership': 0,
  'group_leave': 0,
  'contact_remove': 0,
  'message_edit': 3,
  'message_delete': 3,
  'message_reaction': 3,
  'ack': 1,
  'route_probe': 1,
  'route_probe_reply': 1,
  'debug_probe': 1,
  'debug_probe_ack': 1,
  'debug_two_way_message': 1,
  'debug_two_way_reply': 1,
  'debug_file_test_probe': 1,
  'debug_file_test_probe_ack': 1,
  'debug_file_test_result': 1,
  'direct_message': 2,
  'group_message': 2,
  'future_kind': 2,
};

List<int> _expected(List<String> kinds) {
  final setup = <int>[];
  final rest = <int>[];
  int priority(int index) => _priority[kinds[index]]!;
  int byKind(int a, int b) {
    final rank = priority(a).compareTo(priority(b));
    return rank == 0 ? a.compareTo(b) : rank;
  }

  for (var i = 0; i < kinds.length; i++) {
    (priority(i) < 0 ? setup : rest).add(i);
  }
  final result = setup..sort(byKind);
  for (var i = 0; i < rest.length; i += 12) {
    result.addAll(rest.sublist(i, min(i + 12, rest.length))..sort(byKind));
  }
  return result;
}

void main() {
  test('setup is global and consumes no session slots', () {
    final native = Platform.environment['CONEST_CONVERSATION_INGRESS_NATIVE'];
    if (native != null) {
      expect(nativeConversationIngressAvailable, native == '1');
    }
    void check(List<String> kinds) {
      final source = List.generate(kinds.length, (i) => i);
      final order = orderIngress(source, (i) => kinds[i]);
      expect(order, _expected(kinds));
      expect(source, List.generate(kinds.length, (i) => i));
    }

    check([
      ...List.filled(11, 'direct_message'),
      ...List.filled(71, 'ratchet_bundle'),
      ...List.filled(3, 'contact_exchange'),
      'ack',
      'route_update',
    ]);
    final kinds = _priority.keys.toList();
    final random = Random(107);
    for (var count = 0; count <= 300; count++) {
      check(
        List.generate(count, (i) {
          if (count.isEven && i.isEven) return kinds[random.nextInt(2)];
          return kinds[random.nextInt(kinds.length)];
        }),
      );
    }
  });

  EnvelopeScope scope({
    String sender = 'a',
    String account = 'account',
    String recipient = 'b',
    String chat = 'direct',
    String kind = 'direct_message',
  }) => (
    sender: sender,
    account: account,
    recipient: recipient,
    conversation: chat,
    kind: kind,
  );

  test('overlap replay uses the installed ABI', () {
    final native = Platform.environment['CONEST_CONVERSATION_FLIGHTS_NATIVE'];
    if (native != null) {
      expect(nativeConversationFlightsAvailable, native == '1');
    }
  });

  test(
    'only authorized copies with matching identities share a flight',
    () async {
      final flights = ConversationFlights<int>();
      expect(flights.begin('id', scope()), isTrue);
      expect(flights.begin('id', scope()), isFalse);
      for (final other in [
        scope(sender: 'new'),
        scope(account: 'new'),
        scope(recipient: 'new'),
        scope(chat: 'new'),
        scope(kind: 'group_message'),
      ]) {
        expect(flights.overlap('id', other, 50, 0), isFalse);
      }
      expect(flights.overlap('missing', scope(), 50, 0), isFalse);
      expect(flights.begin('control', null), isTrue);
      expect(flights.overlap('control', scope(), 50, 0), isFalse);
      for (var i = 0; i < 10; i++) {
        expect(flights.overlap('id', scope(), 50, i), i < 8);
      }
      final replayed = <int>[];
      await flights.finish('id', (item) async {
        if (item == 2) throw StateError('stale');
        replayed.add(item);
      });
      expect(replayed, [0, 1, 3, 4, 5, 6, 7]);
      expect(flights.contains('id'), isFalse);
      expect(flights.begin('id', scope()), isTrue);
    },
  );

  test(
    'detached replay still owns capacity and a refused copy can retry',
    () async {
      final flights = ConversationFlights<int>();
      const full = 2 * 1024 * 1024 - 128;
      final held = Completer<void>();
      flights.begin('x', scope());
      expect(flights.overlap('x', scope(), full + 1, 1), isFalse);
      expect(flights.overlap('x', scope(), full, 2), isTrue);
      final done = flights.finish('x', (_) => held.future);
      expect(flights.begin('x', scope()), isTrue);
      expect(flights.overlap('x', scope(), 0, 3), isFalse);
      held.complete();
      await done;
      expect(flights.overlap('x', scope(), full, 4), isTrue);
      expect(flights.finish('x', null), isNull);
      expect(flights.begin('x', scope()), isTrue);
      expect(flights.overlap('x', scope(), full, 5), isTrue);
      flights.retire();
      expect(flights.contains('x'), isFalse);
      expect(flights.begin('x', scope()), isFalse);
    },
  );

  test(
    'retirement cancels queued copies without releasing a new owner',
    () async {
      final previous = ConversationFlights<int>();
      final live = ConversationFlights<int>();
      final replayed = <int>[];
      final held = Completer<void>();
      for (var i = 0; i < 257; i++) {
        previous.begin('$i', scope());
        expect(previous.overlap('$i', scope(), 100, i), i < 256);
      }
      expect(previous.overlap('0', scope(), 10, 100), isTrue);
      final done = previous.finish('0', (item) async {
        replayed.add(item);
        await held.future;
      });
      previous.retire();
      expect(live.begin('0', scope()), isTrue);
      held.complete();
      await done;
      expect(replayed, [0]);
      expect(live.contains('0'), isTrue);
      expect(previous.contains('1'), isFalse);
    },
  );
}
