import 'dart:io';

import 'package:conest/src/conversation_revision.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  DateTime us(int value) =>
      DateTime.fromMicrosecondsSinceEpoch(value, isUtc: true);
  BodyRevision revision({
    int? previous,
    bool outbound = true,
    bool saved = false,
    bool pending = false,
    bool canceled = false,
    bool deleted = false,
    bool sameBody = true,
    bool bound = true,
    bool blank = false,
  }) => BodyRevision(
    present: true,
    outbound: outbound,
    deleted: deleted,
    bound: bound,
    blank: blank,
    previous: previous == null ? null : us(previous),
    canceled: canceled,
    saved: saved,
    pending: pending,
    sameBody: sameBody,
  );

  test(
    'local monotonic clock uses only corroborated stamps after a rollback',
    () {
      final native = Platform.environment['CONEST_CONVERSATION_EDIT_NATIVE'];
      if (native != null) expect(nativeEditsAvailable, native == '1');
      int next(int? previous, [String? stamp]) => revision(previous: previous)
          .local(now: us(1000), deviceId: 'owner', stored: stamp)
          .clock
          .milliseconds;
      expect(next(null), 1);
      expect(next(1234), 2);
      expect(next(300001999), 300002);
      expect(next(300002000), 1);
      expect(next(300002000, '300002|owner'), 300003);
      expect(next(300002000, '300002|other'), 1);
      expect(next(300002001, '300002|owner'), 1);
      expect(next(8640000000000000000, '8640000000000000|owner'), 1);
      expect(next(-1), 1);
    },
  );

  test(
    'local publication observes saved, pending, cancellation and ownership',
    () {
      bool publish(BodyRevision row) =>
          row.local(now: us(1000), deviceId: 'owner', stored: null).publish;
      expect(publish(revision()), isTrue);
      expect(publish(revision(saved: true)), isFalse);
      expect(publish(revision(pending: true)), isFalse);
      for (final invalid in [
        revision(canceled: true),
        revision(blank: true),
        revision(deleted: true),
        revision(outbound: false),
        revision(bound: false),
      ]) {
        var rejected = false;
        try {
          publish(invalid);
        } on ArgumentError {
          rejected = true;
        }
        expect(rejected, isTrue);
      }
    },
  );

  test('only authorized incoming edits advance past an observed revision', () {
    final row = revision(previous: 1234, outbound: false);
    expect(row.incoming(us(1233)), isFalse);
    expect(row.incoming(us(1234)), isFalse);
    expect(row.incoming(us(1235)), isTrue);
    expect(revision().incoming(us(1235)), isFalse);
    expect(
      revision(outbound: false, deleted: true).incoming(us(1235)),
      isFalse,
    );
    expect(revision(outbound: false, bound: false).incoming(us(1235)), isFalse);
  });

  test(
    'stale forwards and queued edits cannot substitute a different body',
    () {
      for (final publish in [true, false]) {
        final row = revision(previous: 1000);
        expect(row.current(us(1000), publish: publish), isTrue);
        expect(row.current(us(1001), publish: publish), isFalse);
        expect(
          revision(
            previous: 1000,
            sameBody: false,
          ).current(us(1000), publish: publish),
          isFalse,
        );
        expect(
          revision(
            previous: 1000,
            bound: false,
          ).current(us(1000), publish: publish),
          isFalse,
        );
        expect(
          revision(
            previous: 1000,
            deleted: true,
          ).current(us(1000), publish: publish),
          isFalse,
        );
      }
      expect(revision(outbound: false).current(null, publish: false), isTrue);
      expect(revision(outbound: false).current(null, publish: true), isFalse);
    },
  );
}
