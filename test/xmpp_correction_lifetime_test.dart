import 'dart:async';

import 'package:conest/src/xmpp/xmpp_chat_client.dart';
import 'package:conest/src/xmpp/xmpp_chats.dart';
import 'package:conest/src/xmpp/xmpp_session.dart';
import 'package:conest/src/xmpp/xmpp_xml.dart';
import 'package:flutter_test/flutter_test.dart';

const _peer = 'peer@example.test';

class _Session implements XmppSession {
  final started = Completer<void>();
  final sent = <XmppElement>[];
  final pending = Completer<void>();
  final second = Completer<void>();
  int ids = 0;

  @override
  String get jid => 'me@example.test';

  @override
  String newId() => 'correction-${++ids}';

  @override
  void addListener({
    void Function(XmppElement stanza)? onStanza,
    void Function(bool resumed)? onConnected,
  }) {}

  @override
  void start() {}

  @override
  void removeListener({
    void Function(XmppElement stanza)? onStanza,
    void Function(bool resumed)? onConnected,
  }) {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> send(XmppElement stanza) {
    sent.add(stanza);
    if (sent.length == 1) {
      started.complete();
      return pending.future;
    }
    if (sent.length != 2) fail('Unexpected correction');
    return second.future;
  }

  @override
  Never noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected session call: ${invocation.memberName}');
}

void main() {
  late _Session session;
  late XmppChats chats;
  late XmppChatClient client;
  XmppChatMessage current() => chats.chats[_peer]!.messages.single;

  setUp(() {
    session = _Session();
    chats = const XmppChats().addMessage(
      _peer,
      XmppChatMessage(
        id: 'm',
        from: session.jid,
        text: 'hello',
        at: DateTime.utc(2026),
        outgoing: true,
      ),
    );
    client = XmppChatClient(
      session: session,
      ownsSession: true,
      chats: () => chats,
      save: (next) => chats = next,
      sendReadMarkers: () => fail('Unexpected read marker'),
      log: (line) => fail(line),
    )..start();
  });

  void retract() {
    chats = chats.updateMessage(
      _peer,
      (m) => m.id == 'm',
      (m) => m.copyWith(retracted: true, text: ''),
    );
  }

  test('a retraction during preparation prevents sending', () async {
    final sending = client.correct(_peer, 'm', 'edited');
    retract();
    session.pending.complete();
    await expectLater(sending, throwsStateError);
    expect(session.sent, isEmpty);
    expect(current().text, isEmpty);
  });

  test('a completed send cannot restore retracted text', () async {
    final sending = client.correct(_peer, 'm', 'edited');
    await session.started.future;
    retract();
    session.pending.complete();
    await sending;
    expect(current().retracted, isTrue);
    expect(current().text, isEmpty);
    expect(current().editedAt, isNull);
  });

  test('a removed chat is not recreated during preparation', () async {
    final sending = client.correct(_peer, 'm', 'edited');
    chats = chats.withoutChat(_peer);
    session.pending.complete();
    await expectLater(sending, throwsStateError);
    expect(session.sent, isEmpty);
    expect(chats.chats, isEmpty);
  });

  test('a policy change blocks a prepared plaintext correction', () async {
    final sending = client.correct(_peer, 'm', 'edited');
    final chat = chats.chats[_peer]!;
    chats = chats.withChat(chat.copyWith(encryption: XmppChatEncryption.on));
    session.pending.complete();
    await expectLater(sending, throwsStateError);
    expect(session.sent, isEmpty);
    expect(current().text, 'hello');
  });

  test('a reopened chat can reuse an id without inheriting an edit', () async {
    final sending = client.correct(_peer, 'm', 'edited');
    await session.started.future;
    chats = const XmppChats().addMessage(
      _peer,
      XmppChatMessage(
        id: 'm',
        from: session.jid,
        text: 'different',
        at: DateTime.utc(2026, 2),
        outgoing: true,
      ),
    );
    session.pending.complete();
    await sending;
    expect(current().text, 'different');
    expect(current().editedAt, isNull);
  });

  test('a newer correction wins even with a matching timestamp', () async {
    final sending = client.correct(_peer, 'm', 'older');
    await session.started.future;
    chats = chats.updateMessage(
      _peer,
      (m) => m.id == 'm',
      (m) => m.copyWith(text: 'newer', editedAt: m.at),
    );
    session.pending.complete();
    await sending;
    expect(current().text, 'newer');
  });

  test('reopening with the same row invalidates an edit', () async {
    final sending = client.correct(_peer, 'm', 'edited');
    await session.started.future;
    chats = const XmppChats().addMessage(_peer, current());
    session.pending.complete();
    await sending;
    expect(current().text, 'hello');
  });

  test('a policy change while sending invalidates the edit', () async {
    final sending = client.correct(_peer, 'm', 'edited');
    await session.started.future;
    final chat = chats.chats[_peer]!;
    chats = chats.withChat(chat.copyWith(encryption: XmppChatEncryption.on));
    session.pending.complete();
    await sending;
    expect(current().text, 'hello');
  });

  test('a restarted client ignores the earlier send completion', () async {
    final sending = client.correct(_peer, 'm', 'edited');
    await session.started.future;
    await client.stop();
    client.start();
    session.pending.complete();
    await sending;
    expect(current().text, 'hello');
  });

  test('a delivery receipt preserves the pending edit', () async {
    final sending = client.correct(_peer, 'm', 'edited');
    await session.started.future;
    chats = chats.updateMessage(
      _peer,
      (m) => m.id == 'm',
      (m) => m.copyWith(state: XmppMessageState.delivered),
    );
    session.pending.complete();
    await sending;
    expect(current().text, 'edited');
    expect(current().state, XmppMessageState.delivered);
  });

  test('only one edit can wait while a send is offline', () async {
    final first = client.correct(_peer, 'm', 'first');
    await session.started.future;
    final next = client.correct(_peer, 'm', 'second');
    var refused = 0;
    for (var i = 0; i < 32; i++) {
      final extra = client.correct(_peer, 'm', 'extra $i');
      unawaited(
        extra.onError<StateError>((error, stack) {
          refused++;
        }),
      );
    }
    await Future<void>.delayed(Duration.zero);
    expect(refused, 32);
    expect(session.ids, 1);
    expect(session.sent, hasLength(1));
    expect(current().text, 'hello');

    session.pending.complete();
    await first;
    session.second.complete();
    await next;
    expect(session.sent, hasLength(2));
    expect(current().text, 'second');
  });

  test('a changed revision stays busy until stale work drains', () async {
    final first = client.correct(_peer, 'm', 'first');
    await session.started.future;
    chats = chats.updateMessage(
      _peer,
      (m) => m.id == 'm',
      (m) => m.copyWith(text: 'external'),
    );
    await expectLater(client.correct(_peer, 'm', 'busy'), throwsStateError);
    expect(session.ids, 1);
    session.pending.complete();
    await first;
    expect(current().text, 'external');

    session.second.complete();
    await client.correct(_peer, 'm', 'retry');
    expect(current().text, 'retry');
    expect(session.sent, hasLength(2));
  });

  test('two edits apply in order to the same message', () async {
    final first = client.correct(_peer, 'm', 'first');
    await session.started.future;
    final next = client.correct(_peer, 'm', 'second');
    await Future<void>.delayed(Duration.zero);
    session.pending.complete();
    await first;
    expect(current().text, 'first');
    session.second.complete();
    await next;
    final bodies = session.sent.map((s) => s.child('body')?.text);
    expect(bodies, ['first', 'second']);
    expect(current().text, 'second');
  });

  test('a refused second edit preserves the acknowledged text', () async {
    final first = client.correct(_peer, 'm', 'first');
    await session.started.future;
    final next = client.correct(_peer, 'm', 'second');
    await Future<void>.delayed(Duration.zero);
    expect(session.sent, hasLength(1));
    session.pending.complete();
    await first;
    final failed = expectLater(next, throwsStateError);
    await Future<void>.delayed(Duration.zero);
    expect(session.sent, hasLength(2));
    session.second.completeError(StateError('queue full'));
    await failed;
    expect(current().text, 'first');
  });

  test('a failed first edit releases the waiting correction', () async {
    final first = client.correct(_peer, 'm', 'first');
    await session.started.future;
    final next = client.correct(_peer, 'm', 'second');
    final failed = expectLater(first, throwsStateError);
    session.pending.completeError(StateError('offline'));
    await failed;
    session.second.complete();
    await next;
    expect(current().text, 'second');
  });

  test('a queued correction cannot cross an external edit', () async {
    final first = client.correct(_peer, 'm', 'first');
    await session.started.future;
    final next = client.correct(_peer, 'm', 'second');
    final rejected = expectLater(next, throwsStateError);
    await Future<void>.delayed(Duration.zero);
    chats = chats.updateMessage(
      _peer,
      (m) => m.id == 'm',
      (m) => m.copyWith(text: 'external'),
    );
    session.pending.complete();
    session.second.complete();
    await first;
    await rejected;
    expect(session.sent, hasLength(1));
    expect(current().text, 'external');
  });

  test('another message can finish while the first is pending', () async {
    chats = chats.addMessage(
      _peer,
      XmppChatMessage(
        id: 'other',
        from: session.jid,
        text: 'original',
        at: DateTime.utc(2026, 2),
        outgoing: true,
      ),
    );
    final first = client.correct(_peer, 'm', 'first');
    await session.started.future;
    session.second.complete();
    await client.correct(_peer, 'other', 'independent');
    expect(chats.chats[_peer]!.messages.last.text, 'independent');
    session.pending.complete();
    await first;
  });

  test('a live correction sends once and updates the original', () async {
    session.pending.complete();
    await client.correct(_peer, 'm', ' edited ');
    final stanza = session.sent.single;
    expect(stanza.attr('to'), _peer);
    expect(stanza.child('body')?.text, 'edited');
    expect(stanza.child('replace', XmppNs.correction)?.attr('id'), 'm');
    expect(current().text, 'edited');
    expect(current().editedAt, isNotNull);
    expect(chats.chats[_peer]!.unread, 0);
  });
}
