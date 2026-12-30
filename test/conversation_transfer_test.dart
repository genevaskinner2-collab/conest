import 'dart:collection';
import 'dart:io';

import 'package:conest/src/conversation_receipts.dart';
import 'package:conest/src/conversation_transfer_plan.dart';
import 'package:conest/src/models.dart'
    show TransferState, TransferPhase, TransferPhaseX;
import 'package:flutter_test/flutter_test.dart';

TransferPhase _stored(TransferState state) => switch (state) {
  TransferState.preparing => TransferPhase.preparing,
  TransferState.queued => TransferPhase.queued,
  TransferState.transferring => TransferPhase.transferring,
  TransferState.reconnecting => TransferPhase.reconnecting,
  TransferState.paused => TransferPhase.paused,
  TransferState.completed => TransferPhase.completed,
  TransferState.failed => TransferPhase.failed,
  TransferState.canceled => TransferPhase.canceled,
  TransferState.waitingForLan ||
  TransferState.pending => TransferPhase.waitingForPeer,
  TransferState.waitingForStorage => TransferPhase.awaitingApproval,
};

typedef _Session = (String, TransferState);

final class _SparseFiles extends MapBase<String, String> {
  int reads = 0;
  @override
  String? operator [](Object? key) {
    reads++;
    return key == 'active' ? 'first offer' : null;
  }

  @override
  int get length => 100000;
  @override
  bool get isEmpty => false;
  @override
  Iterable<String> get keys => fail('visited every past file');
  @override
  void operator []=(String key, String value) => fail('modified a history');
  @override
  void clear() => fail('cleared a history');
  @override
  String? remove(Object? key) => fail('removed a file');
}

void main() {
  group('conversation transfers', () {
    test('published transfer phases agree with every persisted session', () {
      final expected =
          Platform.environment['CONEST_CONVERSATION_TRANSFERS_NATIVE'];
      if (expected != null) {
        expect(nativeConversationTransfersAvailable, expected == '1');
      }
      for (final session in TransferState.values) {
        for (final delivery in ReceiptState.values) {
          for (final live in [false, true]) {
            final result = projectTransfer(
              session: session.index,
              delivery: delivery,
              live: live,
              available: true,
            );
            final received =
                delivery == ReceiptState.read ||
                delivery == ReceiptState.delivered;
            final phase = !live && received
                ? TransferPhase.completed
                : _stored(session);
            expect(TransferPhase.values[result.phase], phase);
            expect(
              result.counted,
              phase.isActive || phase == TransferPhase.paused,
            );
          }
        }
      }
      for (final invalid in [-1, 11]) {
        expect(
          () =>
              projectTransfer(session: invalid, delivery: ReceiptState.pending),
          throwsRangeError,
        );
      }
    });

    test(
      'preparation and verification precede the stored phase and zero progress survives',
      () {
        TransferPhase phase({
          bool recovering = false,
          bool paused = false,
          bool finalizing = false,
          bool verifying = false,
          bool delivered = false,
        }) {
          final result = projectTransfer(
            session: TransferState.failed.index,
            delivery: delivered ? ReceiptState.read : ReceiptState.local,
            recovering: recovering,
            live: true,
            paused: paused,
            finalizing: finalizing,
            verifying: verifying,
            awaiting: true,
          );
          return TransferPhase.values[result.phase];
        }

        expect(phase(recovering: true, paused: true), TransferPhase.preparing);
        expect(phase(paused: true, finalizing: true), TransferPhase.paused);
        expect(
          phase(finalizing: true, delivered: true),
          TransferPhase.verifying,
        );
        expect(phase(verifying: true), TransferPhase.verifying);
        expect(
          phase(verifying: true, delivered: true),
          TransferPhase.awaitingApproval,
        );
        for (var mask = 0; mask < 32; mask++) {
          final session = mask & 1 != 0 ? 11 : null;
          final received = mask & 2 != 0 ? 22 : null;
          final peer = mask & 4 != 0 ? 0 : null;
          final preparing = mask & 8 != 0 ? 44 : null;
          final available = mask & 16 != 0;
          final plan = projectTransfer(
            session: session == null ? null : TransferState.transferring.index,
            delivery: ReceiptState.failed,
            available: available,
            preparingBytes: preparing != null,
            peerBytes: peer != null,
            receivedBytes: received != null,
          );
          expect(
            plan.bytes(
              local: 55,
              session: session,
              received: received,
              peer: peer,
              preparing: preparing,
            ),
            preparing ?? peer ?? received ?? session ?? (available ? 55 : 0),
          );
        }
      },
    );

    test(
      'first session, Saved source and dismissal survive duplicate rows',
      () {
        for (final badge in [true, false]) {
          final selection = TransferSelection<String, _Session>(
            badge: badge,
            sessions: const [
              ('finished', TransferState.completed),
              ('finished', TransferState.paused),
              ('prior', TransferState.queued),
              ('prior', TransferState.failed),
              ('saved', TransferState.paused),
              ('hidden', TransferState.pending),
              ('live', TransferState.failed),
            ],
            id: (row) => row.$1,
            state: (row) => row.$2.index,
            inbound: const {'incoming': true},
            outbound: const {'live': true},
            dismissed: const {'hidden'},
          );
          final chosen = <(String, TransferState?)>[];
          void add(String row, _Session? session) =>
              chosen.add((row, session?.$2));
          selection.indexed(
            {'prior': 'saved first', 'saved': 'saved only', 'hidden': 'hidden'},
            true,
            add,
          );
          selection.indexed({'prior': 'saved second'}, true, add);
          selection.indexed(
            {
              'prior': 'direct',
              'finished': 'completed',
              'hidden': 'dismissed',
              'live': 'live row',
              'incoming': 'new offer',
            },
            false,
            add,
          );
          selection.indexed(
            {'prior': 'late duplicate', 'incoming': 'repeat'},
            false,
            add,
            last: true,
          );
          expect(
            chosen,
            unorderedEquals([
              ('saved first', TransferState.queued),
              ('live row', TransferState.failed),
              ('new offer', null),
              if (!badge) ('completed', TransferState.completed),
            ]),
          );
          if (!badge) {
            expect(chosen.map((entry) => entry.$1), [
              'new offer',
              'live row',
              'completed',
              'saved first',
            ]);
          }
        }
      },
    );

    test(
      'a sparse badge only probes active IDs and stops when they are found',
      () {
        final selection = TransferSelection<String, _Session>(
          badge: true,
          sessions: const [
            ('past', TransferState.completed),
            ('other', TransferState.canceled),
          ],
          id: (row) => row.$1,
          state: (row) => row.$2.index,
          inbound: const {},
          outbound: const {'active': true},
          dismissed: const {},
        );
        final files = _SparseFiles();
        final chosen = <String>[];
        void add(String row, _Session? session) => chosen.add(row);
        selection.indexed(files, false, add);
        expect(selection.complete, isTrue);
        selection.indexed(files, false, add);
        selection.offerBadge('active', 'another chat', false, add);
        expect(chosen, ['first offer']);
        expect(files.reads, 1);
      },
    );

    test(
      'startup stores only exact first positions and bounded missing IDs',
      () {
        final index = TransferBadgeIndex();
        final files = List<String>.unmodifiable([
          for (var i = 0; i < 2048; i++) 'file-$i',
          'file-2/duplicate',
        ]);
        var visits = 0;
        final selected = <String>[];
        bool scan(
          List<String> rows,
          Set<String> keys, {
          TransferBadgeIndex? owner,
        }) {
          final selection = TransferSelection<String, _Session>(
            badge: true,
            sessions: const [],
            id: (row) => row.$1,
            state: (row) => row.$2.index,
            inbound: {for (final key in keys) key: true},
            outbound: const {},
            dismissed: const {},
          );
          return selection.startup(owner ?? index, rows, false, (file) {
            visits++;
            return file.split('/').first;
          }, (row, _) => selected.add(row));
        }

        expect(scan(files, {'file-2', 'file-11'}), isTrue);
        expect(selected, ['file-2', 'file-11']);
        expect(visits, 12);
        expect(scan(files, {'file-2', 'gone'}), isTrue);
        expect(visits, 12 + files.length);
        selected.clear();
        expect(scan(files, {'file-2', 'gone', 'file-11'}), isTrue);
        expect(selected, ['file-2', 'file-11']);
        expect(visits, 12 + files.length);
        expect(scan(files, {'file-2'}, owner: TransferBadgeIndex()), isTrue);
        expect(visits, 15 + files.length);
        expect(
          scan(List<String>.unmodifiable(['gone', ...files]), {'gone'}),
          isTrue,
        );
        expect(selected.last, 'gone');
        expect(scan(files, {for (var i = 0; i < 65; i++) 'file-$i'}), isFalse);
        expect(visits, 16 + files.length);
      },
    );
  });
}
