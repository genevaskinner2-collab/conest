import 'package:conest/src/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('edit clocks are optional and survive vault message round-trips', () {
    final message = ChatMessage(
      id: 'm',
      conversationId: 'c',
      senderDeviceId: 'a',
      recipientDeviceId: 'b',
      body: 'edited',
      outbound: true,
      state: DeliveryState.delivered,
      createdAt: DateTime.utc(2026),
      editedAt: DateTime.utc(2026, 1, 2),
    );
    expect(message.toJson().containsKey('editClock'), isFalse);
    expect(ChatMessage.fromJson(message.toJson()).editClock, isNull);
    final stamped = message.copyWith(editClock: '1767312000000|phone');
    expect(
      ChatMessage.fromJson(stamped.toJson()).editClock,
      '1767312000000|phone',
    );
    expect(
      stamped.copyWith(body: 'same revision').editClock,
      stamped.editClock,
    );
  });

  final original = ChatMessage(
    id: 'm',
    conversationId: 'c',
    senderDeviceId: 'a',
    recipientDeviceId: 'b',
    body: 'first edit',
    outbound: true,
    state: DeliveryState.delivered,
    createdAt: DateTime.utc(2026),
    editedAt: DateTime.utc(2026, 1, 2),
    editClock: '1767312000000|phone',
  );

  test('a later unstamped edit cannot inherit an old device tie-break', () {
    final later = DateTime.utc(2026, 1, 3);
    final edited = original.copyWith(body: 'second edit', editedAt: later);
    expect(edited.editClock, isNull);
    expect(edited.toJson(), isNot(contains('editClock')));
    expect(ChatMessage.fromJson(edited.toJson()).editedAt, later);
    expect(original.editClock, '1767312000000|phone');
  });

  test('the same instant keeps its clock across time zones', () {
    final copy = original.copyWith(editedAt: original.editedAt!.toLocal());
    expect(copy.editClock, original.editClock);
  });

  test('a new device stamp replaces the previous stamp on restart', () {
    final updated = original.copyWith(editClock: '1767312000000|tablet');
    final restored = ChatMessage.fromJson(updated.toJson());
    expect(restored.editClock, '1767312000000|tablet');
    expect(restored.body, original.body);
    expect(restored.editedAt, original.editedAt);
  });

  test('malformed or oversized metadata leaves the message readable', () {
    for (final bad in <Object?>[null, 7, [], 'x' * 201]) {
      final json = original.toJson()..['editClock'] = bad;
      final restored = ChatMessage.fromJson(json);
      expect(restored.editClock, isNull);
      expect(restored.body, original.body);
      expect(restored.editedAt, original.editedAt);
    }
  });
}
