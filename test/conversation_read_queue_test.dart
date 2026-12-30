import 'dart:io';
import 'dart:math';

import 'package:conest/src/conversation_read_queue.dart';
import 'package:flutter_test/flutter_test.dart';

ReadRecipient _recipient(
  String device, {
  bool known = true,
  bool primary = false,
  bool linked = false,
  String message = 'm',
}) => (
  device: device,
  chat: 'source-$device',
  message: message,
  known: known,
  primary: primary,
  linked: linked,
);

QueuedRead _entry(
  String device, [
  String chat = 'current',
  String message = 'm',
]) => (device: device, chat: chat, message: message);

ReadQueuePlan _plan(
  List<ReadRecipient> recipients,
  List<QueuedRead?> pending, {
  bool group = false,
}) => planReadQueue(
  recipients,
  pending,
  conversation: 'current',
  group: group,
  // Null stands for a delivered receipt or a queued control.
  read: (row) => row,
);

// Independently perform the old per-sender filter and enqueue. Preserve
// row ordinals so duplicate persisted keys remain distinguishable.
ReadQueuePlan _sequential(
  List<ReadRecipient> recipients,
  List<QueuedRead?> pending,
  bool group,
) {
  final retire = <int>[];
  final append = <ReadInsertion>[];
  void enqueue(int i, bool source) {
    final target = recipients[i];
    if (!target.known || target.message.isEmpty) return;
    final key = _entry(
      target.device,
      source ? target.chat : 'current',
      target.message,
    );
    final before = retire.length;
    for (var j = 0; j < pending.length; j++) {
      if (pending[j] == key) retire.add(j);
    }
    append.add((
      slot: i,
      sourceChat: source,
      replacing: before != retire.length,
    ));
  }

  for (final (i, sender) in recipients.indexed) {
    if (group) {
      enqueue(i, false);
    } else if (!sender.primary && sender.linked) {
      enqueue(i, true);
    }
  }
  if (!group) {
    for (final (i, sender) in recipients.indexed) {
      if (sender.primary) enqueue(i, false);
    }
  }
  return (retire: retire..sort(), append: append);
}

void main() {
  test('read queue uses the requested library', () {
    final expected =
        Platform.environment['CONEST_CONVERSATION_READ_QUEUE_NATIVE'];
    if (expected != null) expect(nativeReadQueueAvailable, expected == '1');
  });

  test(
    'read queue replaces exact keys across chunks and sends to primary last',
    () {
      final targets = [
        _recipient('primary', primary: true),
        _recipient('unbound'),
        _recipient('second', linked: true),
        _recipient('third', linked: true),
        _recipient('removed', known: false, linked: true),
        _recipient('invalid', message: '', linked: true),
      ];
      final rows = List<QueuedRead?>.filled(1025, null);
      rows[0] = _entry('second', 'source-second');
      rows[1] = _entry('second');
      rows[2] = _entry('unbound');
      rows[3] = _entry('primary', 'source-primary');
      rows[4] = _entry('removed', 'source-removed');
      rows[5] = _entry('primary', 'current', 'older');
      rows[511] = _entry('second', 'source-second');
      rows[512] = _entry('primary');
      rows.last = _entry('primary');
      final plan = _plan(targets, rows);
      expect(plan.retire, [0, 511, 512, 1024]);
      expect(plan.append, [
        (slot: 2, sourceChat: true, replacing: true),
        (slot: 3, sourceChat: true, replacing: false),
        (slot: 0, sourceChat: false, replacing: true),
      ]);
    },
  );

  test('read queue starts empty and groups preserve sender order', () {
    final targets = [
      _recipient('one'),
      _recipient('former', known: false),
      _recipient('two', linked: true),
      _recipient('empty', message: ''),
    ];
    final plan = _plan(targets, const [], group: true);
    expect(plan.retire, isEmpty);
    expect(plan.append, [
      (slot: 0, sourceChat: false, replacing: false),
      (slot: 2, sourceChat: false, replacing: false),
    ]);
    expect(_plan([], [_entry('one')]).retire, isEmpty);
    expect(
      () => _plan([targets.first, targets.first], []),
      throwsArgumentError,
    );
    expect(
      () => _plan([
        _recipient('a', primary: true),
        _recipient('b', primary: true),
      ], []),
      throwsStateError,
    );
  });

  test('read queue matches sequential upserts for mixed stored rows', () {
    final random = Random(301211);
    const sizes = [0, 1, 511, 512, 513, 1024, 1025, 1600];
    for (var i = 0; i < 160; i++) {
      final targets = List.generate(
        random.nextInt(16) + 1,
        (slot) => _recipient(
          'peer-$slot',
          known: random.nextInt(4) != 0,
          primary: slot == 0,
          linked: random.nextBool(),
          message: random.nextInt(5) == 0 ? '' : 'm${random.nextInt(3)}',
        ),
      )..shuffle(random);
      final rows = List<QueuedRead?>.generate(sizes[i % sizes.length], (_) {
        if (random.nextInt(3) == 0) return null;
        final sender = targets[random.nextInt(targets.length)];
        return _entry(
          random.nextInt(5) == 0 ? 'outsider' : sender.device,
          ['current', sender.chat, 'different'][random.nextInt(3)],
          random.nextBool() ? sender.message : 'older',
        );
      });
      for (final group in [false, true]) {
        final expected = _sequential(targets, rows, group);
        final actual = _plan(targets, rows, group: group);
        expect(
          actual.append,
          expected.append,
          reason: 'sample $i group=$group',
        );
        expect(
          actual.retire,
          expected.retire,
          reason: 'sample $i group=$group',
        );
      }
    }
  });
}
