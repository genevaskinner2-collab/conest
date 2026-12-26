import 'dart:async';

import 'package:conest/src/xmpp/xmpp_chat_client.dart';
import 'package:conest/src/xmpp/xmpp_chats.dart';
import 'package:conest/src/xmpp/xmpp_session.dart';
import 'package:conest/src/xmpp/xmpp_xml.dart';
import 'package:flutter_test/flutter_test.dart';

const _peer = 'peer@example.test';

class _Session implements XmppSession {
  late void Function(XmppElement) receive;
  final sent = <XmppElement>[];
  final pending = Completer<void>();
  final second = Completer<void>();
  bool refuseSecond = false;

  @override
  String get jid => 'me@example.test';

  @override
  String newId() => 'reaction-${sent.length}';

  @override
  void addListener({
    void Function(XmppElement stanza)? onStanza,
    void Function(bool resumed)? onConnected,
  }) {
    receive = onStanza!;
  }

  @override
  void start() {}

  @override
  Future<void> send(XmppElement stanza) {
    sent.add(stanza);
    if (sent.length > 2) fail('Unexpected extra reaction');
    if (sent.length == 2 && refuseSecond) throw StateError('queue full');
    return sent.length == 1 ? pending.future : second.future;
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
        from: _peer,
        text: 'hello',
        at: DateTime.utc(2026),
        outgoing: false,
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

  void incoming(XmppElement child) {
    session.receive(
      XmppElement(
        'message',
        attributes: {'type': 'chat', 'from': _peer},
        children: [child],
      ),
    );
  }

  void retract() {
    incoming(
      XmppElement('retract', xmlns: XmppNs.retract, attributes: {'id': 'm'}),
    );
    expect(current().retracted, isTrue);
  }

  void react() {
    incoming(
      XmppElement(
        'reactions',
        xmlns: XmppNs.reactions,
        attributes: {'id': 'm'},
        children: [XmppElement('reaction', text: '👍')],
      ),
    );
  }

  test('a stale action sends nothing after retraction', () async {
    retract();
    session.pending.complete();
    await client.react(_peer, 'm', {'👍'});
    expect(session.sent, isEmpty);
    expect(current().reactions, isEmpty);
  });

  test('a pending send cannot restore reactions after retraction', () async {
    final sending = client.react(_peer, 'm', {'👍'});
    expect(session.sent, hasLength(1));
    retract();
    session.pending.complete();
    await sending;
    expect(current().reactions, isEmpty);
    expect(chats.chats[_peer]!.unread, 1);
  });

  test('ignore incoming reactions after retraction', () {
    retract();
    react();
    expect(current().reactions, isEmpty);
  });

  test('a replacement with the same sender and id gets no reaction', () async {
    final sending = client.react(_peer, 'm', {'👍'});
    expect(session.sent, hasLength(1));
    chats = chats.updateMessage(
      _peer,
      (m) => m.id == 'm',
      (m) => XmppChatMessage(
        id: m.id,
        from: m.from,
        at: m.at,
        outgoing: m.outgoing,
        text: m.text,
      ),
    );
    session.pending.complete();
    await sending;
    expect(current().reactions, isEmpty);
  });

  test('a reopened chat cannot inherit a pending reaction', () async {
    final sending = client.react(_peer, 'm', {'👍'});
    chats = const XmppChats().addMessage(_peer, current());
    session.pending.complete();
    await sending;
    expect(current().reactions, isEmpty);
  });

  test('a correction invalidates a pending reaction', () async {
    final sending = client.react(_peer, 'm', {'👍'});
    chats = chats.updateMessage(
      _peer,
      (m) => m.id == 'm',
      (m) => m.copyWith(text: 'edited'),
    );
    session.pending.complete();
    await sending;
    expect(current().reactions, isEmpty);
  });

  test('a newer choice from this account wins over a late send', () async {
    final sending = client.react(_peer, 'm', {'👍'});
    chats = chats.updateMessage(
      _peer,
      (m) => m.id == 'm',
      (m) => m.copyWith(
        reactions: {
          '🎉': {session.jid},
        },
      ),
    );
    session.pending.complete();
    await sending;
    expect(current().reactions, {
      '🎉': {session.jid},
    });
  });

  test('a peer reaction during send survives alongside our choice', () async {
    final sending = client.react(_peer, 'm', {'👍'});
    react();
    session.pending.complete();
    await sending;
    expect(current().reactions['👍'], {_peer, session.jid});
  });

  test('local reactions match the bounded selection sent on wire', () async {
    final choices = {
      for (var i = 0; i < 17; i++) String.fromCharCode(0x1f600 + i),
    };
    final sending = client.react(_peer, 'm', choices);
    final wire = session.sent.single.child('reactions', XmppNs.reactions)!;
    final sent = wire.children.map((child) => child.text).toList();
    expect(sent, choices.take(16));
    choices.clear();
    session.pending.complete();
    await sending;
    expect(current().reactions.keys, sent);
  });

  test('in-order completions keep the latest selection and peer', () async {
    final first = client.react(_peer, 'm', {'👍'});
    final last = client.react(_peer, 'm', {'🎉'});
    expect(session.sent, hasLength(2));
    react();
    session.pending.complete();
    await first;
    session.second.complete();
    await last;
    expect(current().reactions, {
      '👍': {_peer},
      '🎉': {session.jid},
    });
  });

  test('a late completion cannot undo a newer empty selection', () async {
    final first = client.react(_peer, 'm', {'👍'});
    final clear = client.react(_peer, 'm', {});
    expect(session.sent, hasLength(2));
    session.second.complete();
    await clear;
    session.pending.complete();
    await first;
    expect(current().reactions, isEmpty);
  });

  test('a full queue preserves the last accepted reaction', () async {
    session.refuseSecond = true;
    final first = client.react(_peer, 'm', {'👍'});
    await expectLater(client.react(_peer, 'm', {'🎉'}), throwsStateError);
    expect(session.sent, hasLength(2));
    react();
    session.pending.complete();
    await first;
    expect(current().reactions, {
      '👍': {_peer, session.jid},
    });
  });

  test('a later refusal leaves the acknowledged selection intact', () async {
    final first = client.react(_peer, 'm', {'👍'});
    final last = client.react(_peer, 'm', {'🎉'});
    session.pending.complete();
    await first;
    final failed = expectLater(last, throwsStateError);
    session.second.completeError(StateError('offline'));
    await failed;
    expect(current().reactions, {
      '👍': {session.jid},
    });
  });

  test('a refused clear does not discard a successful reaction', () async {
    final first = client.react(_peer, 'm', {'👍'});
    final clear = client.react(_peer, 'm', {});
    final failed = expectLater(clear, throwsStateError);
    session.second.completeError(StateError('offline'));
    await failed;
    session.pending.complete();
    await first;
    expect(current().reactions['👍'], {session.jid});
  });

  test('a refused replacement cannot override an external change', () async {
    session.refuseSecond = true;
    final first = client.react(_peer, 'm', {'👍'});
    await expectLater(client.react(_peer, 'm', {'🎉'}), throwsStateError);
    retract();
    session.pending.complete();
    await first;
    expect(current().reactions, isEmpty);
  });

  test('independent messages can complete in either order', () async {
    chats = chats.addMessage(
      _peer,
      XmppChatMessage(
        id: 'other',
        from: _peer,
        text: 'second',
        at: DateTime.utc(2026, 2),
        outgoing: false,
      ),
    );
    final first = client.react(_peer, 'm', {'👍'});
    final other = client.react(_peer, 'other', {'🎉'});
    session.second.complete();
    await other;
    session.pending.complete();
    await first;
    final messages = chats.chats[_peer]!.messages;
    final byId = {for (final m in messages) m.id: m.reactions};
    expect(byId['m']!['👍'], {session.jid});
    expect(byId['other']!['🎉'], {session.jid});
  });

  test('live reactions from both participants preserve unread state', () async {
    react();
    expect(current().reactions['👍'], {_peer});
    session.pending.complete();
    await client.react(_peer, 'm', {'👍'});
    expect(current().reactions['👍'], {_peer, session.jid});
    expect(chats.chats[_peer]!.unread, 1);
  });
}
