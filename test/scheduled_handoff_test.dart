import 'dart:collection';
import 'dart:io';

import 'package:conest/src/models.dart';
import 'package:conest/src/transfer/scheduled_handoff.dart';
import 'package:conest/src/transfer/scheduled_outbox.dart';
import 'package:flutter_test/flutter_test.dart';

final _epoch = DateTime.utc(2026, 12, 28);

ChatMessage _text(String id, {String target = 'peer', bool outbound = true}) =>
    ChatMessage(
      id: id,
      conversationId: 'conversation',
      senderDeviceId: 'me',
      recipientDeviceId: target,
      body: 'scheduled',
      outbound: outbound,
      state: DeliveryState.pending,
      createdAt: _epoch,
    );

ScheduledMessage _entry(String id) => ScheduledMessage(
  id: id,
  conversationId: 'peer',
  conversationKind: ConversationKind.direct.name,
  body: 'scheduled',
  scheduledAtUtc: _epoch,
  createdAt: _epoch,
  state: ScheduledMessageState.sending,
);

class _CountedRows extends ListBase<ChatMessage> {
  _CountedRows(this.rows);
  final List<ChatMessage> rows;
  int reads = 0;
  @override
  ChatMessage operator [](int index) {
    reads++;
    return rows[index];
  }

  @override
  void operator []=(int index, ChatMessage value) =>
      throw UnsupportedError('immutable');
  @override
  int get length => rows.length;
  @override
  set length(int value) => throw UnsupportedError('immutable');
}

void main() {
  test(
    'scheduled handoff verifies all evidence combinations on the selected backend',
    () {
      final expected = Platform.environment['CONEST_SCHEDULED_RECOVERY_NATIVE'];
      if (expected != null) expect(ScheduledHandoff.isNative, expected == '1');
      const committed = {
        (ScheduledPayload.text, ScheduledRow.text, ScheduledTransfer.absent),
        (
          ScheduledPayload.group,
          ScheduledRow.manifest,
          ScheduledTransfer.absent,
        ),
        (
          ScheduledPayload.saved,
          ScheduledRow.deliveredFile,
          ScheduledTransfer.absent,
        ),
        (ScheduledPayload.direct, ScheduledRow.file, ScheduledTransfer.queued),
        (
          ScheduledPayload.direct,
          ScheduledRow.deliveredFile,
          ScheduledTransfer.queued,
        ),
      };
      final counts = <ScheduledRecovery, int>{};
      for (final item in ScheduledPayload.values) {
        for (final row in ScheduledRow.values) {
          for (final queue in ScheduledTransfer.values) {
            final result = ScheduledHandoff.resolve(item, row, queue);
            counts[result] = (counts[result] ?? 0) + 1;
            expect(
              result == ScheduledRecovery.committed,
              committed.contains((item, row, queue)),
            );
            expect(
              result == ScheduledRecovery.waiting,
              row == ScheduledRow.absent && queue == ScheduledTransfer.absent,
            );
            expect(
              result == ScheduledRecovery.restartPreparation,
              (item, row, queue) ==
                  (
                    ScheduledPayload.direct,
                    ScheduledRow.file,
                    ScheduledTransfer.preparing,
                  ),
            );
          }
        }
      }
      expect(counts, {
        ScheduledRecovery.waiting: 4,
        ScheduledRecovery.committed: 5,
        ScheduledRecovery.restartPreparation: 1,
        ScheduledRecovery.blocked: 130,
      });
    },
  );

  test(
    'scheduled recovery scans only the relevant history once for 40 interruptions',
    () {
      final entries = List.generate(40, (i) => _entry('job-$i'));
      final rows = List.filled(100000, _text('old'));
      for (var i = 0; i < entries.length; i++) {
        rows[rows.length - 1 - i] = _text(entries[i].id);
      }
      final other = _CountedRows(rows);
      final target = _CountedRows(rows);
      final snapshot = VaultSnapshot.empty().copyWith(
        conversations: [
          for (final (peer, messages) in [('other', other), ('peer', target)])
            ConversationRecord(
              id: peer,
              kind: ConversationKind.direct,
              peerDeviceId: peer,
              messages: messages,
            ),
        ],
        scheduledMessages: entries,
      );
      expect(
        ScheduledEvidence.collect(
          snapshot.copyWith(scheduledMessages: const []),
        ),
        isEmpty,
      );
      expect(target.reads, 0);
      final pending = ScheduledEvidence.collect(snapshot);
      expect(pending.length, entries.length);
      expect(
        pending.values.map((e) => e.recovery),
        everyElement(ScheduledRecovery.committed),
      );
      expect(target.reads, rows.length);
      expect(other.reads, 0);
    },
  );

  test(
    'a collision, stopped message, or mismatched recipient cannot consume a schedule',
    () {
      for (final messages in [
        [_text('job'), _text('job')],
        [_text('job', outbound: false)],
        [_text('job', target: 'other')],
        [_text('job').copyWith(state: DeliveryState.canceled)],
      ]) {
        final source = VaultSnapshot.empty().copyWith(
          scheduledMessages: [_entry('job')],
          conversations: [
            ConversationRecord(
              id: 'conversation',
              kind: ConversationKind.direct,
              peerDeviceId: 'peer',
              messages: messages,
            ),
          ],
        );
        expect(
          ScheduledEvidence.collect(source).values.single.recovery,
          ScheduledRecovery.blocked,
        );
      }
    },
  );
}
