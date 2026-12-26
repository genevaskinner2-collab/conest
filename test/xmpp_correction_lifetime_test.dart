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

  @override
  String get jid => 'me@example.test';

  @override
  String newId() => 'correction';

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
    started.complete();
    return pending.future;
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
