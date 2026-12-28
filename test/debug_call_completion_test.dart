import 'package:conest/src/debug_auto_run.dart';
import 'package:conest/src/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final start = DateTime.utc(2026, 12, 1);
  final joined = start.add(const Duration(minutes: 3));
  final finished = joined.add(const Duration(minutes: 1));
  final old = start.subtract(const Duration(seconds: 1));
  const cohort = {'caller', 'answerer'};

  test('the caller cannot rejoin its own idle room after leaving', () {
    final attempts = <String>{};
    // The automatic watcher never added the originating call to attempts.
    // A short call can also end before the first joined-room poll.
    for (final joinedBefore in [true, false]) {
      expect(
        debugClaimGroupInvitation(
          localDeviceId: 'caller',
          startedBy: 'caller',
          callId: 'original',
          joinedBefore: joinedBefore,
          leaving: false,
          attempts: attempts,
        ),
        isFalse,
      );
    }
    expect(attempts, isEmpty);
  });

  test('only fresh peer invitations can be claimed, once per call', () {
    final attempts = <String>{};
    bool claim(
      String id, {
      String? local = 'answerer',
      bool joinedBefore = false,
      bool leaving = false,
    }) => debugClaimGroupInvitation(
      localDeviceId: local,
      startedBy: 'caller',
      callId: id,
      joinedBefore: joinedBefore,
      leaving: leaving,
      attempts: attempts,
    );
    expect(claim('first', local: null), isFalse);
    expect(claim('completed', joinedBefore: true), isFalse);
    expect(claim('closing', leaving: true), isFalse);
    expect(claim('first'), isTrue);
    expect(claim('first'), isFalse);
    expect(claim('next'), isTrue);
    expect(attempts, {'first', 'next'});
  });

  ChatMessage marker(
    String peer,
    DateTime? received, {
    String body = 'lab-done',
    bool outbound = false,
    bool untrusted = false,
  }) => ChatMessage(
    id: 'marker',
    conversationId: peer,
    senderDeviceId: peer,
    recipientDeviceId: 'local',
    body: body,
    outbound: outbound,
    state: DeliveryState.delivered,
    // The sender's clock can be ahead. Only local observations qualify.
    createdAt: finished.add(const Duration(hours: 1)),
    receivedAt: received,
    untrusted: untrusted,
  );

  bool complete({
    Set<String> initial = cohort,
    Set<String> current = cohort,
    String? owner = 'caller',
    bool present = false,
    bool joinedRoom = true,
    DateTime? joinTime,
    ChatMessage? caller,
    ChatMessage? answerer,
    String body = 'lab-done',
  }) => debugCallPeersDone(
    initialPeers: initial,
    currentPeers: current,
    expected: 2,
    messagesFor: (peer) => [
      marker(peer, old),
      if (peer == 'caller')
        caller ?? marker(peer, finished)
      else
        answerer ?? marker(peer, start),
    ],
    doneBody: body,
    phaseStarted: start,
    owner: owner,
    joinedAt: joinedRoom ? joinTime ?? joined : null,
    ownerPresent: present,
  );

  test('only the caller must finish after group joining', () {
    expect(complete(), isTrue);
    expect(complete(joinedRoom: false), isFalse);
    expect(complete(joinTime: old), isFalse);
    expect(complete(present: true), isFalse);
    expect(complete(caller: marker('caller', start)), isFalse);
    expect(complete(answerer: marker('answerer', old)), isFalse);
    // The initiating device has already awaited all calls itself.
    expect(complete(owner: null, joinedRoom: false), isTrue);
  });

  test('stale or unrelated done markers cannot end a calls phase', () {
    for (final m in [
      marker('caller', old),
      marker('caller', null),
      marker('caller', finished, outbound: true),
      marker('caller', finished, untrusted: true),
      marker('answerer', finished),
      marker('caller', finished, body: 'lab-done previous'),
    ]) {
      expect(complete(caller: m), isFalse);
    }
    const phase = 'lab-done p2';
    expect(complete(body: phase), isFalse);
    expect(
      complete(
        body: phase,
        caller: marker('caller', finished, body: phase),
        answerer: marker('answerer', start, body: phase),
      ),
      isTrue,
    );
  });

  test('missing or replaced peers keep the cohort waiting', () {
    expect(complete(current: {'caller'}), isFalse);
    expect(complete(current: {'caller', 'replacement'}), isFalse);
    expect(complete(owner: 'missing'), isFalse);
    expect(complete(initial: {}, current: {}, owner: null), isFalse);
    expect(complete(initial: {'caller'}, current: {'caller'}), isFalse);
  });
}
