import 'package:conest/src/feature_models.dart';
import 'package:conest/src/scheduled_core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  DateTime at(int t) => DateTime.fromMicrosecondsSinceEpoch(t, isUtc: true);
  ScheduledMessage row(
    String id,
    int t, {
    ScheduledMessageState state = ScheduledMessageState.waiting,
    String? path,
  }) => ScheduledMessage(
    id: id,
    body: 'sample',
    conversationId: 'peer',
    conversationKind: 'direct',
    scheduledAtUtc: at(t),
    createdAt: at(0),
    state: state,
    attachmentPath: path,
  );

  test(
    'only due waiting rows can run automatically and one owner may finish',
    () {
      for (final state in ScheduledMessageState.values) {
        expect(
          scheduledAction(state, ScheduleEvent.automatic, due: true),
          state == ScheduledMessageState.waiting
              ? ScheduleDecision.dispatch
              : ScheduleDecision.skip,
        );
        expect(
          scheduledAction(
            state,
            ScheduleEvent.automatic,
            due: true,
            busy: true,
          ),
          ScheduleDecision.skip,
        );
        expect(
          scheduledAction(
            state,
            ScheduleEvent.automatic,
            due: true,
            active: false,
          ),
          ScheduleDecision.skip,
        );
        expect(
          scheduledAction(state, ScheduleEvent.edit, busy: true),
          ScheduleDecision.locked,
        );
        expect(
          scheduledAction(state, ScheduleEvent.complete),
          ScheduleDecision.skip,
        );
        expect(
          scheduledAction(state, ScheduleEvent.cleanup),
          state == ScheduledMessageState.sent ||
                  state == ScheduledMessageState.canceled
              ? ScheduleDecision.cleanup
              : ScheduleDecision.skip,
        );
      }
      const blocked = ScheduledMessageState.blocked;
      const sending = ScheduledMessageState.sending;
      expect(
        scheduledAction(blocked, ScheduleEvent.manual),
        ScheduleDecision.dispatch,
      );
      expect(
        scheduledAction(blocked, ScheduleEvent.cancel),
        ScheduleDecision.cancel,
      );
      expect(
        scheduledAction(sending, ScheduleEvent.suspend, busy: true),
        ScheduleDecision.defer,
      );
      expect(
        scheduledAction(sending, ScheduleEvent.complete, busy: true),
        ScheduleDecision.sent,
      );
      expect(
        scheduledAction(
          ScheduledMessageState.sent,
          ScheduleEvent.fail,
          busy: true,
        ),
        ScheduleDecision.skip,
      );
    },
  );

  test(
    'one due sweep keeps durable order and scans past the bounded prefix',
    () {
      final rows = [
        row('early', -120, state: ScheduledMessageState.blocked),
        row('busy', -120),
        for (var i = 0; i < 510; i++) row('$i', i),
        row('last', -10),
      ];
      final batch = scheduledWindow(rows, at(55), busy: (id) => id == 'busy');
      expect(batch.next, at(-10));
      expect(batch.due.map((item) => item.id).toList(), [
        for (var i = 0; i < 32; i++) '$i',
      ]);
      final rest = scheduledWindow(rows, at(0), busy: (id) => id == 'busy');
      expect(rest.due.map((item) => item.id).toList(), ['0', 'last']);
      expect(scheduledWindow(rows, at(0), busy: (_) => true).next, isNull);
      expect(
        scheduledWindow(rows, at(0), busy: (_) => false, limit: 0).due,
        isEmpty,
      );
    },
  );

  test('a staged file is always bound to its own operation', () {
    expect(scheduledCopyMatches(row('x', 0, path: 'scheduled/x.bin')), isTrue);
    expect(scheduledCopyMatches(row('x', 0, path: r'scheduled\x.bin')), isTrue);
    for (final path in [
      'scheduled/y.bin',
      'cache/x.bin',
      '/scheduled/x.bin',
      'scheduled/../x.bin',
    ]) {
      expect(scheduledCopyMatches(row('x', 0, path: path)), isFalse);
    }
    expect(
      scheduledCopyMatches(row('../x', 0, path: 'scheduled/../x.bin')),
      isFalse,
    );
  });
}
