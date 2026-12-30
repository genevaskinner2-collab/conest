import 'dart:io';
import 'package:conest/src/contact_core.dart';
import 'package:conest/src/contact_inbox.dart';
import 'package:conest/src/models.dart'
    show ContactRemovalTombstone, HeldEnvelope, VaultSnapshot;
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('live contact slots precede bounded withdrawal windows', () {
    final expected = Platform.environment['CONEST_CONTACT_PROJECTION_NATIVE'];
    if (expected != null) expect(ContactCore.nativeProjection, expected == '1');
    expect(
      ContactCore.project(0, 20, false),
      (live: 20, skip: 0, take: 0, terminal: true),
    );
    expect(
      ContactCore.project(0, 20, true),
      (live: 20, skip: 0, take: 0, terminal: null),
    );
    expect(
      ContactCore.project(20, 25, true),
      (live: 5, skip: 0, take: 15, terminal: null),
    );
    expect(
      ContactCore.project(40, 25, true),
      (live: 0, skip: 15, take: 20, terminal: null),
    );
    expect(
      ContactCore.project(8180, 4097, true),
      (live: 0, skip: 4084, take: 12, terminal: true),
    );
    for (final (offset, count) in [(0, -1), (-1, 1), (4100, 1), (19, 20)]) {
      expect(() => ContactCore.project(offset, count, false), throwsArgumentError);
    }
  });

  test('contact refusal snapshots retain only an owned immutable map', () {
    final marker = ContactRemovalTombstone(
      deviceId: 'old',
      removedAt: DateTime.utc(2026, 12, 29),
    );
    final source = {'old': marker};
    final image = VaultSnapshot.empty().copyWith(contactRemovalTombstones: source);
    final held = image.contactRemovalTombstones;
    source.clear();
    expect(held['old'], same(marker));
    expect(held.clear, throwsUnsupportedError);
    expect(image.copyWith().contactRemovalTombstones, same(held));
    source['new'] = ContactRemovalTombstone(
      deviceId: 'new',
      removedAt: marker.removedAt,
    );
    final replacement = image.copyWith(contactRemovalTombstones: source);
    expect(replacement.contactRemovalTombstones, isNot(same(held)));
    expect(held.keys, ['old']);
    expect(VaultSnapshot.fromJson(replacement.toJson()).contactRemovalTombstones.keys,
        ['new']);
  });

  test('negotiated contacts leave spare rows to visible withdrawals', () {
    final expected = Platform.environment['CONEST_CONTACT_WITHDRAWALS_NATIVE'];
    if (expected != null) expect(ContactCore.nativeWithdrawals, expected == '1');
    expect(ContactCore.project(0, 19, true, withdrawals: 2),
        (live: 19, skip: 0, take: 1, terminal: false));
    expect(ContactCore.project(20, 19, true, withdrawals: 2),
        (live: 0, skip: 1, take: 1, terminal: true));
    expect(ContactCore.project(4100, 4, true, withdrawals: 4097),
        (live: 0, skip: 4096, take: 1, terminal: true));
    expect(ContactCore.project(8180, 0, true, withdrawals: 10000),
        (live: 0, skip: 8180, take: 12, terminal: true));
    expect(ContactCore.project(8180, 4097, true, withdrawals: 4100),
        (live: 0, skip: 4084, take: 12, terminal: true));
    expect(() => ContactCore.project(0, 1, false, withdrawals: 2), throwsArgumentError);
    expect(() => ContactCore.project(0, 1, true, withdrawals: -1), throwsArgumentError);
  });

  test('partial contact repair requires matching receipts and rate debits', () {
    final expected = Platform.environment['CONEST_CONTACT_WAKE_NATIVE'];
    if (expected != null) expect(ContactCore.nativeWake, expected == '1');
    const window = 5 * Duration.millisecondsPerHour;
    Duration? next(
      Object? offset,
      Object? ask,
      Object? page, {
      int now = window + 100,
      bool pending = false,
      bool mutations = false,
    }) => ContactCore.wake(
      now: now,
      request: ask,
      receipt: page,
      offset: offset,
      pending: pending,
      mutations: mutations,
    );
    expect(next(0, 100, null), isNull);
    expect(next(0, 100, null, pending: true), Duration.zero);
    expect(next(0, 101, null, pending: true), const Duration(milliseconds: 1));
    expect(next(0, window, null, pending: true, now: window - 1), isNull);
    expect(next(0, window, 0, pending: true),
        const Duration(milliseconds: window - 100));
    for (final invalid in ['0', -1, 1, window, window + 1]) {
      expect(next(0, window, invalid, pending: true), isNull);
    }
    expect(next(20, 50, 100), Duration.zero);
    expect(next(20, 50, 101), const Duration(milliseconds: 1));
    expect(next(20, 50, 101, now: 100), isNull);
    expect(next(20, 50, 49), isNull);
    expect(next(20, 50, window + 50), isNull);
    expect(next(20, 50, 100, pending: true), isNull);
    expect(
      next(20, window, 0, pending: true),
      const Duration(milliseconds: window - 100),
    );
    expect(next(4100, 50, 100, mutations: true), Duration.zero);
    for (final value in [null, '0', -1, 0, 1, 4100, 8192, 65556]) {
      expect(next(value, 50, 100), isNull);
    }
    expect(next(20, '10', 100), isNull);
    expect(next(20, 10, null), isNull);
  });

  test('contact conflicts require an untouched draft and a live author', () {
    final expected = Platform.environment['CONEST_CONTACT_SOURCE_NATIVE'];
    if (expected != null) expect(ContactCore.nativeSource, expected == '1');
    ProposalState select(int local, int proof, int order) => ContactCore.source(
      present: local & 1 != 0,
      pending: local & 2 != 0,
      archived: local & 4 != 0,
      conflictingKeys: local & 8 != 0,
      hidden: local & 16 != 0,
      trustedKey: local & 32 != 0,
      replacement: local & 64 != 0,
      verified: local & 128 != 0,
      accountDevice: proof & 1 != 0,
      removed: proof & 2 != 0,
      withdrawn: proof & 4 != 0,
      invited: proof & 8 != 0,
      sameIdentity: proof & 16 != 0,
      unedited: proof & 32 != 0,
      authorized: proof & 64 != 0,
      sourceOrder: order,
    );
    for (final (order, winner) in [
      (-22, ProposalState.incomingPreferred),
      (0, ProposalState.sameSource),
      (42, ProposalState.currentPreferred),
    ]) {
      expect(select(0, 0, order), ProposalState.vacant);
      expect(select(3, 112, order), winner);
      for (var bit = 1; bit < 128; bit <<= 1) {
        expect(select(3, 112 ^ bit, order), ProposalState.protected);
        if (bit < 16) expect(select(0, bit, order), ProposalState.protected);
      }
      for (var bit = 1; bit < 256; bit <<= 1) {
        expect(select(3 ^ bit, 112, order), ProposalState.protected);
      }
    }
  });

  test('unchanged contact receipts preserve the page boundary', () {
    final expected = Platform.environment['CONEST_CONTACT_RECEIPT_NATIVE'];
    if (expected != null) expect(ContactCore.nativeReceipt, expected == '1');
    for (final end in [true, false]) {
      bool known(int count, bool? prior) => ContactCore.receipt(
        offset: 20,
        count: count,
        mutations: true,
        stamped: true,
        same: true,
        end: end,
        rememberedEnd: prior,
      );
      expect(known(0, end), isTrue);
      expect(known(0, !end), isFalse);
      expect(known(0, null), isFalse);
      expect(known(1, end), isFalse);
    }
    for (final extended in [true, false]) {
      final limit = extended ? 8192 : 4096;
      final count = limit % 20;
      bool last(int n, bool end) => ContactCore.receipt(
        offset: limit - count,
        count: n,
        mutations: extended,
        stamped: extended,
        same: false,
        end: end,
      );
      expect(last(count, true), isTrue);
      expect(last(count + 1, true), isFalse);
      expect(last(count, false), isFalse);
    }
  });

  test('contact handoffs and page receipts use only the reserved turn', () {
    final expected = Platform.environment['CONEST_CONTACT_TURN_NATIVE'];
    if (expected != null) expect(ContactCore.nativeFinish, expected == '1');
    const window = 5 * 60 * 60 * 1000;
    for (final offset in [0, 20, 4080, 4100, 8180]) {
      for (final mutations in [false, true]) {
        final limit = mutations ? 8192 : 4096;
        for (final end in [null, true, false]) {
          for (final age in [-1, 0, window - 1, window]) {
            final plan = ContactCore.finish(
              now: 1 + age,
              debit: 1,
              offset: offset,
              reserved: offset,
              mutations: mutations,
              end: end,
            );
            if (offset >= limit || age < 0 || age >= window) {
              expect(plan, isNull);
            } else {
              expect(plan!.remember, mutations && end != null);
              expect(plan.offset, end == null ? offset :
                  end || offset + 20 >= limit ? 0 : offset + 20);
            }
          }
        }
      }
    }
    expect(ContactCore.finish(now: 0, debit: 0, offset: 0,
        reserved: 20, mutations: true), isNull);
    expect(ContactCore.finish(now: 0, debit: 0, offset: 0, reserved: 0,
        mutations: true, end: false, deferred: true),
        (offset: 20, remember: false));
  });

  test('contact roster decisions use the selected backend', () {
    final expected = Platform.environment['CONEST_CONTACT_ROSTER_NATIVE'];
    if (expected != null) expect(ContactCore.nativeRoster, expected == '1');
    const limit = 1 << 30;
    for (final known in [-1, 0, 1, 10, limit, limit + 1]) {
      for (final next in [0, 1, 10, 11, 26, 27, limit, limit + 1]) {
        for (var flags = 0; flags < 8; flags++) {
          final actual = ContactCore.roster(
            current: known,
            offered: next,
            pinned: flags & 1 != 0,
            newRevocation: flags & 2 != 0,
            restricted: flags & 4 != 0,
          );
          var want = ContactRosterAction.ignore;
          if (known >= 0 && known <= limit && next >= 1 && next <= limit) {
            if (flags < 4 &&
                next > known &&
                (known == 0 || next <= known + 16)) {
              want = ContactRosterAction.update;
            } else if (flags & 3 == 3) {
              want = ContactRosterAction.revokeOnly;
            }
          }
          expect(actual, want, reason: 'known=$known next=$next flags=$flags');
        }
      }
    }
  });

  test('contact inbox capacity is checked by the selected backend', () {
    final expected = Platform.environment['CONEST_CONTACT_SPACE_NATIVE'];
    if (expected != null) expect(ContactCore.nativeInboxSpace, expected == '1');
    for (final total in [0, 63, 64, 255, 256, 257]) {
      for (final sender in [0, 1, 63, 64, 65]) {
        for (final pending in [0, 1, 63, 192, 193, 256]) {
          for (final own in [0, 1, 63, 64]) {
            final valid = total <= 256 && sender <= 64 &&
                sender <= total && own <= sender && own <= pending &&
                pending - own <= total - sender;
            final expected = !valid
                ? InboxSpace.defer
                : sender == 64
                ? own > 0 ? InboxSpace.replaceSender : InboxSpace.defer
                : total == 256
                ? pending > 0 ? InboxSpace.replacePending : InboxSpace.defer
                : InboxSpace.append;
            expect(ContactCore.inboxSpace(total, sender, pending, own), expected,
                reason: 'rows=$total sender=$sender pending=$pending own=$own');
          }
        }
      }
    }
  });

  test('approved inbox entries survive a burst before replay', () {
    final now = DateTime.utc(2026, 12, 28);
    HeldEnvelope entry(int n, {bool approved = false, int age = 0}) => HeldEnvelope(
      senderDeviceId: 'sender-${n ~/ 64}',
      conversationId: 'conversation',
      envelopeJson: 'row-$n',
      receivedAt: now.subtract(Duration(days: age)),
      peerKey: approved ? 'approved:proof' : 'pending:draft',
    );
    final held = List.generate(256, (i) => entry(i, approved: true));
    expect(admitPendingEnvelope(held, entry(300)), isNull);
    expect(admitPendingEnvelope(held, entry(0)), same(held));
    held[1] = entry(1);
    held[69] = entry(69);
    final fresh = entry(300);
    final after = admitPendingEnvelope(held, fresh)!;
    expect(after.length, 256);
    expect(after.last, same(fresh));
    expect(after.first, same(held.first));
    expect(after, isNot(contains(held[1])));
    expect(after, contains(held[69]));
    expect(admitPendingEnvelope(after, fresh), same(after));
    final next = entry(65);
    final replacement = HeldEnvelope(
      senderDeviceId: next.senderDeviceId,
      conversationId: next.conversationId,
      envelopeJson: 'replacement',
      receivedAt: now,
      peerKey: next.peerKey,
    );
    final own = admitPendingEnvelope(held, replacement)!;
    expect(own.length, 256);
    expect(own, contains(held[1]));
    expect(own, isNot(contains(held[69])));
    expect(own.last, same(replacement));
    held[69] = entry(69, approved: true);
    expect(admitPendingEnvelope(held, replacement), isNull);
    held[69] = entry(69, approved: true, age: 7);
    expect(admitPendingEnvelope(held, replacement)!.last, same(replacement));
  });

  test('only an explicitly approved local inbox binding can replay', () {
    final expected = Platform.environment['CONEST_CONTACT_HELD_NATIVE'];
    if (expected != null) expect(ContactCore.nativeHeld, expected == '1');
    const week = 604800000;
    const table = [
      [0, 0, 0, 0],
      [1, 1, 0, 0],
      [2, 2, 0, 0],
      [0, 0, 3, 0],
    ];
    for (final review in InboxReview.values) {
      for (final binding in InboxBinding.values) {
        final action = HeldAction.values[table[review.index][binding.index]];
        for (final now in [1, week]) {
          expect(ContactCore.held(review, binding, 1, now), action);
        }
        for (final (at, now) in [(0, week), (100, 99), (-1, 0), (0, -1)]) {
          expect(ContactCore.held(review, binding, at, now), HeldAction.discard);
        }
      }
    }
  });

  test('a grant cannot replace a removal or an unapproved pair', () {
    final expected = Platform.environment['CONEST_CONTACT_LINK_NATIVE'];
    if (expected != null) expect(ContactCore.nativeLink, expected == '1');
    for (var flags = 0; flags < 64; flags++) {
      final result = ContactCore.link(
        granted: flags & 1 != 0,
        removed: flags & 2 != 0,
        known: flags & 4 != 0,
        protected: flags & 8 != 0,
        sameIdentity: flags & 16 != 0,
        replace: flags & 32 != 0,
      );
      final expected = switch (flags) {
        1 || 17 || 33 || 49 => LinkContactAction.importNew,
        5 || 37 => LinkContactAction.conflict,
        21 => LinkContactAction.merge,
        53 => LinkContactAction.replace,
        _ => LinkContactAction.keepLocal,
      };
      expect(result, expected, reason: 'link evidence $flags');
    }
  });

  test('sibling protocols resolve stale, equal and current exchanges', () {
    final expected =
        Platform.environment['CONEST_PROTOCOLS_NATIVE'] ??
        Platform.environment['CONEST_CONTACT_NATIVE'];
    if (expected != null) expect(ContactCore.nativeProtocols, expected == '1');
    for (final invalid in [-1, 8, 256]) {
      expect(() => ContactCore.protocols(invalid, 0, 1), throwsArgumentError);
      expect(() => ContactCore.protocols(0, invalid, 0), throwsArgumentError);
    }
    for (final order in [-2, 2]) {
      expect(() => ContactCore.protocols(0, 0, order), throwsArgumentError);
    }
    for (var prior = 0; prior <= 7; prior++) {
      for (var offered = 0; offered <= 7; offered++) {
        for (final order in [-1, 0, 1]) {
          var expected = [prior, prior & offered, offered][order + 1];
          if (expected & 1 == 0) expected &= ~2;
          final lost = prior & ~expected;
          final result = ContactCore.protocols(prior, offered, order);
          expect(result.accepted, expected);
          expect(result.retireRepair, lost & 3 != 0);
          expect(result.retireHistory, lost & 4 != 0);
        }
      }
    }
  });

  test('only a current tagged profile can offer a shorter history window', () {
    final mode = Platform.environment['CONEST_SIBLING_WINDOW_NATIVE'];
    if (mode != null) expect(ContactCore.nativeWindowProtocols, mode == '1');
    for (final (prior, offered, order, accepted, retire) in [
      (0, 8, 1, 0, false),
      (0, 12, 1, 12, false),
      (12, 4, -1, 12, false),
      (12, 4, 0, 4, true),
      (4, 12, 0, 4, false),
      (15, 11, 1, 3, true),
    ]) {
      final result = ContactCore.protocolsWithWindow(prior, offered, order);
      expect(result.accepted, accepted);
      expect(result.retireHistory, retire);
      expect(result.retireRepair, isFalse);
    }
    expect(() => ContactCore.protocolsWithWindow(16, 0, 0), throwsArgumentError);
  });

  test('a sibling exchange resolves both protocols in one call', () {
    const samples = 100000;
    var check = 0;
    for (var i = 0; i < 5000; i++) {
      ContactCore.protocols(7, i & 7, 1);
    }
    final watch = Stopwatch()..start();
    for (var i = 0; i < samples; i++) {
      final result = ContactCore.protocols(7, i & 7, 1);
      if (result.retireHistory) check++;
      if (result.retireRepair) check++;
    }
    watch.stop();
    expect(check, samples * 5 ~/ 4);
    // ignore: avoid_print
    print(
      'M33_PROTOCOLS native=${ContactCore.nativeProtocols} calls=$samples us=${watch.elapsedMicroseconds}',
    );
  });

  test('contact page decisions respect local authority and capacity', () {
    final expected = Platform.environment['CONEST_CONTACT_NATIVE'];
    if (expected != null) expect(ContactCore.isNative, expected == '1');
    const keep = ProposalAction.keep;
    const add = ProposalAction.propose;
    const revise = ProposalAction.revise;
    const withdraw = ProposalAction.withdraw;
    const remember = ProposalAction.remember;
    final states = ProposalState.values;
    expect(ContactCore.decide(states, 0, 1), [keep, add, revise, revise, keep]);
    expect(ContactCore.decide(states, 0, 0), [
      keep,
      keep,
      revise,
      revise,
      keep,
    ]);
    expect(ContactCore.decide(states, 31, 0), [
      keep,
      remember,
      withdraw,
      withdraw,
      withdraw,
    ]);
    expect(ContactCore.decide([], 0, 4096), isEmpty);
    final full = List.filled(20, ProposalState.vacant);
    expect(ContactCore.decide(full, 1 << 19, 2), [
      add,
      add,
      ...List.filled(17, keep),
      remember,
    ]);
    for (final (mask, room) in [(-1, 0), (1 << 20, 1), (0, -1), (0, 4097)]) {
      expect(() => ContactCore.decide(full, mask, room), throwsArgumentError);
    }
    expect(
      () => ContactCore.decide([...full, ProposalState.protected], 0, 1),
      throwsArgumentError,
    );
  });

  test('contact admission reserves withdrawals before draft evidence', () {
    final expected = Platform.environment['CONEST_CONTACT_ADMISSION_NATIVE'];
    if (expected != null) expect(ContactCore.nativeAdmission, expected == '1');
    const keep = ProposalAction.keep;
    const add = ProposalAction.propose;
    const remember = ProposalAction.remember;
    const revise = ProposalAction.revise;
    const withdraw = ProposalAction.withdraw;
    final vacant = List.filled(20, ProposalState.vacant);
    expect(ContactCore.decide(vacant, 1 << 19, 20, evidenceRoom: 1), [
      ...List.filled(19, keep),
      remember,
    ]);
    const rows = [
      ProposalState.vacant,
      ProposalState.sameSource,
      ProposalState.vacant,
      ProposalState.vacant,
      ProposalState.incomingPreferred,
    ];
    expect(
      ContactCore.decide(rows, 20, 3, evidenceRoom: 1),
      [keep, revise, remember, keep, withdraw],
    );
    expect(
      ContactCore.decide(rows, 28, 1, evidenceRoom: 1, recorded: 9),
      [add, revise, remember, remember, withdraw],
    );
    expect(
      ContactCore.decide(rows, 28, 0, evidenceRoom: 0, recorded: 9),
      [keep, revise, keep, remember, withdraw],
    );
    expect(
      ContactCore.decide(rows, 13, 0, evidenceRoom: 1),
      [remember, revise, keep, keep, revise],
    );
    for (final (free, used) in [(-1, 0), (4097, 0), (1, -1), (2, 32)]) {
      expect(
        () => ContactCore.decide(rows, 0, 0, evidenceRoom: free, recorded: used),
        throwsArgumentError,
      );
    }
  });

  test('a complete contact page takes one bounded decision batch', () {
    final states = List.generate(20, (i) => ProposalState.values[i % 5]);
    const samples = 20000;
    var check = 0;
    for (var i = 0; i < 1000; i++) {
      ContactCore.decide(states, i, 8);
    }
    final timer = Stopwatch()..start();
    for (var i = 0; i < samples; i++) {
      check += ContactCore.decide(states, i, 8).last.index;
    }
    timer.stop();
    expect(check, 0);
    // ignore: avoid_print
    print(
      'M33_CONTACT_BATCH native=${ContactCore.isNative} pages=$samples '
      'rows=${samples * 20} us=${timer.elapsedMicroseconds}',
    );
  });

  test(
    'contact windows survive clock reversal, restart and capability loss',
    () {
      final expected = Platform.environment['CONEST_CONTACT_NATIVE'];
      if (expected != null) expect(ContactCore.nativeCursor, expected == '1');
      const window = 18000000;
      for (final age in [-1, 0, 1, window - 1, window, window + 1]) {
        final now = 100 + age;
        for (final turn in ContactTurn.values) {
          final due = turn == ContactTurn.pull || turn == ContactTurn.serve;
          final valid = due ? age >= window : age >= 0 && age < window;
          expect(
            ContactCore.cursor(turn, now, 100, null, 40, false),
            valid ? 40 : null,
          );
        }
      }
      for (final invalid in [-1, -2, '0', 0.1, true, 101]) {
        expect(
          ContactCore.cursor(ContactTurn.pull, 100, invalid, null, 40, true),
          isNull,
        );
        expect(
          ContactCore.cursor(ContactTurn.pull, 100, null, invalid, 40, true),
          isNull,
        );
      }
      expect(
        ContactCore.cursor(ContactTurn.accept, 100, 90, 85, 20, true),
        isNull,
      );
      expect(
        ContactCore.cursor(ContactTurn.pull, 100, null, 85, 20, true),
        isNull,
      );
      for (var offset = -20; offset <= 8220; offset += 20) {
        final valid = offset >= 0 && offset < 8192;
        expect(
          ContactCore.cursor(ContactTurn.pull, 0, null, null, offset, false),
          valid ? (offset < 4096 ? offset : 0) : null,
        );
        expect(
          ContactCore.cursor(ContactTurn.serve, 0, null, null, offset, false),
          valid && offset < 4096 ? offset : null,
        );
        expect(
          ContactCore.cursor(ContactTurn.retry, 0, 0, null, offset, true),
          valid ? offset : null,
        );
        expect(
          ContactCore.cursor(ContactTurn.accept, 0, 0, null, offset + 1, true),
          isNull,
        );
      }
    },
  );

  test('contact cursor timing across restart boundaries', () {
    var count = 0;
    const samples = 100000;
    for (var i = 0; i < 5000; i++) {
      ContactCore.cursor(ContactTurn.accept, i, 0, null, 20, true);
    }
    final timer = Stopwatch()..start();
    for (var i = 0; i < samples; i++) {
      if (ContactCore.cursor(
            ContactTurn.accept,
            i,
            i.isEven ? 0 : null,
            null,
            20,
            true,
          ) !=
          null) {
        count++;
      }
    }
    timer.stop();
    expect(count, samples ~/ 2);
    // ignore: avoid_print
    print(
      'M33_CONTACT_CURSOR native=${ContactCore.nativeCursor} calls=$samples us=${timer.elapsedMicroseconds}',
    );
  });
}
