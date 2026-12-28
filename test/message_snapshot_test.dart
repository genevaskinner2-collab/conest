import 'dart:convert';

import 'package:conest/src/models.dart';
import 'package:flutter_test/flutter_test.dart';

class _MutableUtc extends DateTime {
  _MutableUtc() : super.utc(2026, 1, 1);

  String text = '2026-01-01T00:00:00.000Z';

  @override
  String toIso8601String() => text;
}

void main() {
  final at = DateTime.utc(2026, 12, 27, 21, 43, 2, 1, 999);
  final basic = ChatMessage(
    id: 'm',
    conversationId: 'c',
    senderDeviceId: 's',
    recipientDeviceId: 'r',
    body: 'Hello 🌍',
    outbound: true,
    state: DeliveryState.delivered,
    createdAt: at,
  );

  test(
    'vault capture preserves identical JSON and takes ownership before waiting',
    () {
      final me = IdentityRecord.fromJson({
        'accountId': 'account',
        'deviceId': 'device',
        'displayName': 'Laptop',
        'createdAt': at.toIso8601String(),
        'publicKeyBase64': 'key',
        'privateKeyBase64': '',
        'safetyNumber': '',
      });
      final updated = basic.copyWith(
        body: 'Unicode ع🌎\n\u0000',
        editedAt: at,
        editClock: 'local',
        recipientStates: {'device': DeliveryState.read},
        reactions: {
          'device': {'☕'},
        },
      );
      final mutable = [
        updated,
        ChatMessage.fromJson({...basic.toJson(), 'id': 'omit'}),
        ChatMessage.fromJson({
          ...basic.toJson(),
          'id': 'time',
          'createdAt': '2026-12-27T09:00:00',
        }),
      ];
      final chats = [
        for (final peer in [me.deviceId, 'friend'])
          ConversationRecord(
            id: peer,
            kind: ConversationKind.direct,
            peerDeviceId: peer,
            messages: mutable,
          ),
      ];
      final input = VaultSnapshot.empty().copyWith(
        identity: me,
        conversations: chats,
      );
      final omitted = {'omit'};
      final expected = jsonEncode(input.toJson(excludeSaved: omitted));
      final captured = input.captureForVaultWorker(excludeSaved: omitted);
      final saved =
          (captured['conversations'] as List).first['messages'] as List;
      expect(saved.first, same(updated));
      expect(saved.last, isA<Map>());
      expect(saved, hasLength(2));
      mutable
        ..clear()
        ..add(basic);
      chats.clear();
      omitted.clear();
      expect(jsonEncode(captured), expected);
      final decoded = VaultSnapshot.fromJson(jsonDecode(expected));
      expect(decoded.conversations[0].messages.map((m) => m.id), ['m', 'time']);
      expect(decoded.conversations[1].messages.map((m) => m.id), [
        'm',
        'omit',
        'time',
      ]);
    },
  );

  VaultSnapshot snapshotWith(List<ChatMessage> rows) =>
      VaultSnapshot.empty().copyWith(
        conversations: [
          ConversationRecord(
            id: 'c',
            kind: ConversationKind.direct,
            peerDeviceId: 'r',
            messages: rows,
          ),
        ],
      );

  test('worker freezes custom UTC dates but defers ordinary UTC rows', () {
    final custom = _MutableUtc();
    final ordinary = basic.copyWith(
      editedAt: DateTime.parse(at.toIso8601String()),
      receivedAt: at.add(const Duration(seconds: 1)),
    );
    final input = snapshotWith([
      ordinary,
      ChatMessage(
        id: 'created',
        conversationId: 'c',
        senderDeviceId: 's',
        recipientDeviceId: 'r',
        body: 'sent',
        outbound: true,
        state: DeliveryState.delivered,
        createdAt: custom,
      ),
      basic.copyWith(editedAt: custom),
      basic.copyWith(receivedAt: custom),
    ]);
    final expected = jsonEncode(input.toJson());
    final captured = input.captureForVaultWorker();
    final rows = (captured['conversations'] as List).single['messages'] as List;
    expect(rows.first, same(ordinary));
    expect(rows.skip(1), everyElement(isA<Map>()));
    custom.text = '2026-01-02T00:00:00.000Z';
    expect(jsonEncode(input.toJson()), isNot(expected));
    expect(jsonEncode(captured), expected);
  });

  test('deferred rows own initially empty collections and nested reactions', () {
    final traces = <RouteTrace>[];
    final reads = <String, DateTime>{};
    final clocks = <String, DateTime>{};
    final states = <String, DeliveryState>{};
    final checkpoint = <String, String>{};
    final reactions = <String, Set<String>>{};
    final emoji = <String>{};
    final first = basic.copyWith(
      routeTrace: traces,
      recipientReadAt: reads,
      reactionClocks: clocks,
      recipientStates: states,
      pollClosedCheckpoint: checkpoint,
      reactions: reactions,
    );
    final second = basic.copyWith(reactions: {'d': emoji});
    final input = snapshotWith([first, second]);
    final expected = jsonEncode(input.toJson());
    final captured = input.captureForVaultWorker();
    final rows = (captured['conversations'] as List).single['messages'] as List;
    expect(rows.first, same(first));
    expect(rows.last, same(second));
    traces.add(RouteTrace(
      route: MessageRoute.lanDirect,
      mark: MessageRouteMark.sent,
      at: at,
    ));
    reads['d'] = at;
    clocks['d'] = at;
    states['d'] = DeliveryState.read;
    checkpoint['d'] = 'updated';
    reactions['d'] = emoji;
    emoji.add('☕');
    expect(jsonEncode(input.toJson()), expected);
    expect(jsonEncode(captured), expected);
  });

  test('equal receipt text reuses the parsed creation time exactly', () {
    for (final text in [
      '2026-01-02T03:04:05.123456Z',
      '2026-01-02T03:04:05.123456789+05:30',
      '2026-01-02T03:04:05.000001-0430',
      '2026-01-02T03:04:05.999999',
      '2026-01-02',
    ]) {
      final decoded = ChatMessage.fromJson({
        ...basic.toJson(),
        'createdAt': text,
        'receivedAt': String.fromCharCodes(text.codeUnits),
      });
      final expected = DateTime.parse(text);
      expect(decoded.receivedAt, same(decoded.createdAt));
      expect(decoded.receivedAt!.isUtc, expected.isUtc);
      expect(
        decoded.receivedAt!.microsecondsSinceEpoch,
        expected.microsecondsSinceEpoch,
      );
      expect(decoded.toJson()['receivedAt'], expected.toIso8601String());
    }
  });

  test('distinct receipt text retains its zone, precision and validation', () {
    const creation = '2026-01-02T03:04:05.123456Z';
    for (final receipt in [
      '2026-01-02T03:04:05.123457Z',
      '2026-01-02T03:04:05.123456',
      '2026-01-02T03:04:05.123456+05:30',
      '2026-01-02T04:04:05.123456+01:00',
    ]) {
      final decoded = ChatMessage.fromJson({
        ...basic.toJson(),
        'createdAt': creation,
        'receivedAt': receipt,
      });
      expect(decoded.createdAt.toIso8601String(), creation);
      expect(decoded.receivedAt!.isUtc, DateTime.parse(receipt).isUtc);
      expect(
        decoded.toJson()['receivedAt'],
        DateTime.parse(receipt).toIso8601String(),
      );
    }
    final malformed = {
      ...basic.toJson(),
      'createdAt': 'bad',
      'receivedAt': 'bad',
    };
    expect(() => ChatMessage.fromJson(malformed), throwsFormatException);
    expect(
      () => ChatMessage.fromJson({...malformed, 'id': null}),
      throwsA(isA<TypeError>()),
    );
    expect(
      () => ChatMessage.fromJson({...malformed, 'receivedAt': 7}),
      throwsA(isA<TypeError>()),
    );
    final absent = ChatMessage.fromJson(basic.toJson()..remove('receivedAt'));
    expect(absent.receivedAt, isNull);
  });

  test('legacy rows keep optional times absent and unknown routes unset', () {
    final row = basic.toJson();
    expect(ChatMessage.fromJson(row).toJson(), row);
    for (final missing in [null, '', 'not-a-time']) {
      final restored = ChatMessage.fromJson({
        ...row,
        'receivedAt': missing,
        'transportKind': 'new',
        'transportPath': ['other'],
        'route': 'future',
        'recipientReadAt': {'one': missing},
        'reactionClocks': {'other': missing},
      });
      expect(restored.toJson(), row);
    }
  });

  test('message delivery metadata round trips on every supported route', () {
    for (final route in MessageRoute.values) {
      final row = {
        ...basic.toJson(),
        'receivedAt': at.toIso8601String(),
        'transportKind': TransportKind.lan.name,
        'transportPath': TransportPathKind.local.name,
        'route': route.name,
        'recipientStates': {'one': DeliveryState.read.name},
        'recipientReadAt': {'one': at.toIso8601String()},
        'reactions': {
          'one': ['🍏'],
        },
        'reactionClocks': {'one': at.toIso8601String()},
      };
      final raw = jsonDecode(jsonEncode(row)) as Map<String, dynamic>;
      expect(ChatMessage.fromJson(raw).toJson(), row);
    }
  });

  test('bad typed fields still prevent rotating an unreadable snapshot', () {
    for (final invalid in [
      {'receivedAt': 7},
      {'reactionClocks': 'bad'},
      {
        'recipientStates': {'r': 3},
      },
      {
        'reactions': {'r': 'bad'},
      },
    ]) {
      expect(
        () => ChatMessage.fromJson({...basic.toJson(), ...invalid}),
        throwsA(isA<TypeError>()),
      );
    }
    expect(
      () => ChatMessage.fromJson({...basic.toJson(), 'createdAt': ''}),
      throwsFormatException,
    );
  });
}
