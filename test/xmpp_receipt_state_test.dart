import 'dart:async';

import 'package:conest/src/xmpp/xmpp_chat_client.dart';
import 'package:conest/src/xmpp/xmpp_chats.dart';
import 'package:conest/src/xmpp/xmpp_session.dart';
import 'package:conest/src/xmpp/xmpp_xml.dart';
import 'package:flutter_test/flutter_test.dart';

const _peer = 'peer@example.test';

class _Session implements XmppSession {
  late void Function(XmppElement) receive;
  final started = Completer<void>();
  final pending = Completer<void>();

  @override
  String get jid => 'me@example.test';

  @override
  String newId() => 'm';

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
    expect(stanza.attr('to'), _peer);
    expect(stanza.attr('id'), 'm');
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
    chats = const XmppChats().withChat(const XmppChat(jid: _peer));
    client = XmppChatClient(
      session: session,
      ownsSession: true,
      chats: () => chats,
      save: (next) => chats = next,
      sendReadMarkers: () => fail('Unexpected read marker'),
      log: (line) => fail(line),
    )..start();
  });

  void confirm(XmppMessageState state) {
    final read = state == XmppMessageState.read;
    session.receive(
      XmppElement(
        'message',
        attributes: {'type': 'chat', 'from': _peer},
        children: [
          XmppElement(
            read ? 'displayed' : 'received',
            xmlns: read ? XmppNs.markers : XmppNs.receipts,
            attributes: {'id': 'm'},
          ),
        ],
      ),
    );
    expect(current().state, state);
  }

  void stanzaError() {
    session.receive(
      XmppElement(
        'message',
        attributes: {'type': 'error', 'from': _peer, 'id': 'm'},
      ),
    );
  }

  for (final state in [XmppMessageState.delivered, XmppMessageState.read]) {
    test('late stanza error preserves ${state.name} across restart', () async {
      session.pending.complete();
      await client.sendText(_peer, 'hello');
      confirm(state);
      stanzaError();
      chats = XmppChats.fromJson(chats.toJson());
      expect(current().state, state);
      expect(chats.chats[_peer]!.unread, 0);
    });

    test('late send failure preserves ${state.name} and propagates', () async {
      final sending = client.sendText(_peer, 'hello');
      await session.started.future;
      confirm(state);
      session.pending.completeError(StateError('Disconnected'));
      await expectLater(sending, throwsStateError);
      expect(current().state, state);
    });
  }

  test('a stanza error still fails an unconfirmed sent message', () async {
    session.pending.complete();
    await client.sendText(_peer, 'hello');
    expect(current().state, XmppMessageState.sent);
    stanzaError();
    expect(current().state, XmppMessageState.failed);
    confirm(XmppMessageState.delivered);
  });

  test('an unconfirmed send failure still marks the message failed', () async {
    final sending = client.sendText(_peer, 'hello');
    await session.started.future;
    session.pending.completeError(StateError('Disconnected'));
    await expectLater(sending, throwsStateError);
    expect(current().state, XmppMessageState.failed);
  });
}
