import 'dart:async';

import 'package:conest/src/transfer/block_sources.dart';
import 'package:flutter_test/flutter_test.dart';

const _sender = BlockSource.peer('sender');
const _holder = BlockSource.peer('another linked device');
const _relay = BlockSource.relayBlob('relay');
const _retained = BlockSource.retained('retained');

BlockSourceSet _set() =>
    BlockSourceSet(primary: _sender, blockBytes: 128 * 1024)
      ..add(_holder)
      ..add(_relay)
      ..add(_retained);

void main() {
  test('a corrupt holder releases only the orphaned requests', () {
    final set = _set()
      ..begin(3, _holder)
      ..begin(3, _sender, hedge: true)
      ..begin(4, _holder)
      ..begin(5, _relay)
      ..begin(5, _holder, hedge: true);
    final asked = {3, 4, 5};
    final peer = set.requestTurn(3, _sender)!;
    final provider = set.claimProvider(5, _relay)!;
    asked.removeAll(set.corrupt(3, _holder));
    set.reconcile(asked);
    expect(asked, {3, 5});
    expect(set.requestTurn(3, _sender), same(peer));
    expect(set.inFlightOn(_holder), 0);
    expect(set.inFlightOn(_sender), 1);
    expect(provider.current, isTrue);
    expect(set.wasDropped(_holder), isTrue);
    expect(set.add(_holder), isFalse);
    expect(set.delivered(3, _sender), isTrue);
    expect(set.delivered(5, _relay), isTrue);
    expect(provider.current, isFalse);
    expect(set.hasRequests, isFalse);
  });

  test('a late corrupt hedge cannot requeue another source’s index', () {
    final set = _set()
      ..begin(0, _sender)
      ..begin(0, _holder, hedge: true);
    final peer = set.requestTurn(0, _sender)!;
    expect(set.corrupt(0, _holder), isEmpty);
    expect(set.wasDropped(_holder), isTrue);
    expect(set.requestTurn(0, _sender), same(peer));
    expect(set.corrupt(0, _holder), isEmpty);
    expect(set.delivered(0, _sender), isTrue);
    expect(set.deliveredBy(_holder), 0);
  });

  test('a bad primary rests while the retained read stays current', () {
    final set = _set()
      ..begin(8, _sender)
      ..begin(8, _retained, hedge: true);
    final lease = set.claimProvider(8, _retained)!;
    expect(set.corrupt(8, _sender), isEmpty);
    expect(set.hasRequest(8), isTrue);
    expect(set.contains(_sender), isTrue);
    expect(set.striper.isResting(_sender), isTrue);
    expect(lease.current, isTrue);
    expect(set.delivered(8, _retained), isTrue);
    expect(lease.current, isFalse);
    expect(set.deliveredBy(_sender), 0);
  });

  test('dropping a bad provider wakes only its own pending reads', () async {
    final set = _set()
      ..begin(3, _relay)
      ..begin(3, _sender, hedge: true)
      ..begin(4, _relay)
      ..begin(5, _retained);
    final first = set.claimProvider(3, _relay)!;
    final second = set.claimProvider(4, _relay)!;
    final other = set.claimProvider(5, _retained)!;
    final blocked = Completer<int>();
    final reads = [first.wait(blocked.future), second.wait(blocked.future)];
    final unaffected = other.wait(blocked.future);
    expect(set.corrupt(3, _relay), [4]);
    expect(await Future.wait(reads), [null, null]);
    expect(other.current, isTrue);
    expect(set.delivered(3, _sender), isTrue);
    blocked.complete(19);
    expect(await unaffected, 19);
    expect(set.delivered(5, _retained), isTrue);
    expect(set.hasRequests, isFalse);
  });

  test('an expired grant cannot withdraw a reissued holder request', () {
    final set = _set()..begin(2, _holder);
    final expired = set.requestTurn(2, _holder)!;
    set
      ..resetRoutes()
      ..begin(2, _holder)
      ..begin(2, _relay, hedge: true);
    final fresh = set.requestTurn(2, _holder)!;
    final lease = set.claimProvider(2, _relay)!;
    expect(set.cancelRequest(2, _holder, expired), isFalse);
    expect(set.cancelRequest(2, _holder, null), isFalse);
    expect(set.cancelRequest(2, _sender, fresh), isFalse);
    expect(set.cancelRequest(1, _holder, fresh), isFalse);
    expect(set.requestTurn(2, _holder), same(fresh));
    expect(set.cancelRequest(2, _holder, fresh), isFalse);
    expect(set.requestTurn(2, _holder), isNull);
    expect(set.striper.isResting(_holder), isFalse);
    expect(set.hasRequest(2), isTrue);
    expect(lease.current, isTrue);
    final provider = set.requestTurn(2, _relay)!;
    expect(set.cancelRequest(2, _relay, provider), isTrue);
    expect(set.cancelRequest(2, _relay, provider), isFalse);
    expect(lease.current, isFalse);
    expect(set.hasRequests, isFalse);
  });

  test('a stale cancellation with no sibling cannot release a fresh slot', () {
    final set = _set()..begin(8, _holder);
    final expired = set.requestTurn(8, _holder)!;
    expect(set.cancelRequest(8, _holder, expired), isTrue);
    set.begin(8, _holder);
    final current = set.requestTurn(8, _holder)!;
    expect(set.cancelRequest(8, _holder, expired), isFalse);
    expect(set.requestTurn(8, _holder), same(current));
    expect(set.inFlightOn(_holder), 1);
    expect(set.delivered(8, _holder), isTrue);
    expect(set.inFlightOn(_holder), 0);
  });
}
