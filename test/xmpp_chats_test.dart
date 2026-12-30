import 'dart:async';
import 'dart:io';

import 'package:conest/src/xmpp/xmpp_carrier.dart';
import 'package:conest/src/xmpp/xmpp_chat_client.dart';
import 'package:conest/src/xmpp/xmpp_chats.dart';
import 'package:conest/src/xmpp/xmpp_session.dart';
import 'package:conest/src/xmpp/xmpp_xml.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_xmpp_server.dart';

Future<void> _until(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 10),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out${reason == null ? '' : ': $reason'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

class _Client {
  _Client(this.server, String local, {String resource = 'chat', XmppHttpPut? put}) {
    server.passwords.putIfAbsent(local, () => 'pw-$local');
    session = XmppSession(
      jid: '$local@${server.domain}',
      password: server.passwords[local]!,
      resource: resource,
      endpoints: xmppEndpointCandidates(server.domain),
      connector: server.connect,
    );
    client = XmppChatClient(
      session: session,
      ownsSession: true,
      chats: () => chats,
      save: (next) => chats = next,
      sendReadMarkers: () => markers,
      httpPut: put ?? (url, headers, file) async => puts.add((url, headers)),
    );
  }

  final FakeXmppServer server;
  late final XmppSession session;
  late final XmppChatClient client;
  XmppChats chats = const XmppChats();
  bool markers = true;
  final List<(Uri, Map<String, String>)> puts = [];

  String get jid => session.jid;

  Future<void> start() async {
    client.start();
    await _until(() => session.state == XmppSessionState.connected);
    // Setup after connecting (roster, carbons, history) settles.
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }

  XmppChat? chat(String jid) => chats.chats[jid];
  List<XmppChatMessage> messages(String jid) => chat(jid)?.messages ?? const [];
}

class _DiscoverySession extends XmppSession {
  _DiscoverySession() : super(jid: 'alice@xmpp.test', password: 'synthetic',
      resource: 'test', endpoints: const []);
  void Function(bool)? connectedListener;
  final List<Completer<XmppElement>> uploads = [];
  XmppSessionState currentState = XmppSessionState.connected;
  Completer<void>? stanzaGate;
  Completer<XmppElement>? slotGate;
  final slotEntered = Completer<void>();
  final stanzaEntered = Completer<void>();

  @override
  XmppSessionState get state => currentState;

  @override
  void addListener({void Function(XmppElement)? onStanza, void Function(bool)? onConnected}) {
    connectedListener = onConnected;
  }

  @override
  void removeListener({void Function(XmppElement)? onStanza, void Function(bool)? onConnected}) {
    connectedListener = null;
  }

  @override
  Future<void> send(XmppElement stanza) {
    final gate = stanzaGate;
    if (stanza.name == 'message' && gate != null) {
      if (!stanzaEntered.isCompleted) stanzaEntered.complete();
      return gate.future;
    }
    return Future.value();
  }

  @override
  Future<XmppElement> request(XmppElement iq, {Duration timeout = const Duration(seconds: 30)}) async {
    if (iq.child('request', XmppNs.httpUpload) != null) {
      if (slotGate case final gate?) {
        if (!slotEntered.isCompleted) slotEntered.complete();
        return gate.future;
      }
      return XmppElement('iq', children: [XmppElement('slot', xmlns: XmppNs.httpUpload,
        children: [XmppElement('put', attributes: {'url': 'https://upload.xmpp.test/put'}),
          XmppElement('get', attributes: {'url': 'https://upload.xmpp.test/get'})])]);
    }
    if (iq.child('query', XmppNs.discoItems) != null) {
      return XmppElement('iq', children: [XmppElement('query', xmlns: XmppNs.discoItems,
          children: [XmppElement('item', attributes: {'jid': 'upload.xmpp.test'})])]);
    }
    if (iq.child('query', XmppNs.discoInfo) != null) {
      if (iq.attr('to') == 'upload.xmpp.test') {
        final gate = Completer<XmppElement>();
        uploads.add(gate);
        return gate.future;
      }
      return XmppElement('iq', children: [XmppElement('query', xmlns: XmppNs.discoInfo)]);
    }
    return XmppElement('iq');
  }
}

void main() {
  late FakeXmppServer server;
  final clients = <_Client>[];
  setUp(() {
    server = FakeXmppServer();
    clients.clear();
  });
  tearDown(() async {
    for (final client in clients) {
      await client.client.stop();
    }
  });
  Future<_Client> person(String name, {String resource = 'chat'}) async {
    final client = _Client(server, name, resource: resource);
    clients.add(client);
    await client.start();
    return client;
  }

  test('a stranger\'s first message is a request until accepted', () async {
    final alice = await person('alice');
    final bob = await person('bob');
    bob.client.startChat(alice.jid);
    await bob.client.sendText(alice.jid, 'hello');
    await _until(() => alice.messages(bob.jid).isNotEmpty);
    expect(alice.chat(bob.jid)!.request, isTrue);
    // No delivery receipt goes to a stranger.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(bob.messages(alice.jid).single.state, XmppMessageState.sent);
    alice.client.acceptRequest(bob.jid);
    expect(alice.chat(bob.jid)!.request, isFalse);
    await bob.client.sendText(alice.jid, 'again');
    await _until(
      () => bob.messages(alice.jid).last.state == XmppMessageState.delivered,
      reason: 'a delivery receipt',
    );
    alice.client.markRead(bob.jid);
    await _until(
      () => bob.messages(alice.jid).last.state == XmppMessageState.read,
      reason: 'a read marker',
    );
    expect(alice.chat(bob.jid)!.unread, 0);
  });

  test('read markers follow the read-receipt setting', () async {
    final alice = await person('alice');
    final bob = await person('bob');
    alice.markers = false;
    alice.client.startChat(bob.jid);
    bob.client.startChat(alice.jid);
    await bob.client.sendText(alice.jid, 'hi');
    await _until(
      () => bob.messages(alice.jid).single.state == XmppMessageState.delivered,
    );
    alice.client.markRead(bob.jid);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(bob.messages(alice.jid).single.state, XmppMessageState.delivered);
    expect(
      server.received.where(
        (e) => e.child('displayed', XmppNs.markers) != null,
      ),
      isEmpty,
    );
  });

  test('only the sender corrects or retracts a message', () async {
    final alice = await person('alice');
    final bob = await person('bob');
    final mallory = await person('mallory');
    alice.client.startChat(bob.jid);
    alice.client.startChat(mallory.jid);
    bob.client.startChat(alice.jid);
    final id = await bob.client.sendText(alice.jid, 'original');
    await _until(() => alice.messages(bob.jid).isNotEmpty);
    // Mallory names Bob's message id in a correction and a retraction.
    for (final child in [
      XmppElement('replace', xmlns: XmppNs.correction, attributes: {'id': id}),
      XmppElement('retract', xmlns: XmppNs.retract, attributes: {'id': id}),
    ]) {
      server.inject(
        XmppElement(
          'message',
          attributes: {
            'from': '${mallory.jid}/x',
            'to': '${alice.jid}/chat',
            'type': 'chat',
            'id': 'm1',
          },
          children: [
            XmppElement('body', text: 'forged'),
            child,
          ],
        ),
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(alice.messages(bob.jid).single.text, 'original');
    expect(alice.messages(bob.jid).single.retracted, isFalse);
    // Bob's own correction and retraction count.
    await bob.client.correct(alice.jid, id, 'fixed');
    await _until(() => alice.messages(bob.jid).single.text == 'fixed');
    expect(alice.messages(bob.jid).single.editedAt, isNotNull);
    await bob.client.retract(alice.jid, id);
    await _until(() => alice.messages(bob.jid).single.retracted);
    // Someone else's message cannot be corrected here either.
    await expectLater(alice.client.correct(bob.jid, id, 'x'), throwsStateError);
  });

  test('replies and reactions', () async {
    final alice = await person('alice');
    final bob = await person('bob');
    alice.client.startChat(bob.jid);
    bob.client.startChat(alice.jid);
    final id = await bob.client.sendText(alice.jid, 'question?');
    await _until(() => alice.messages(bob.jid).isNotEmpty);
    await alice.client.sendText(bob.jid, 'answer', replyTo: id);
    await _until(() => bob.messages(alice.jid).length == 2);
    final answer = bob.messages(alice.jid).last;
    expect(answer.replyTo, id);
    expect(answer.replySnippet, 'question?');
    await alice.client.react(bob.jid, id, {'👍'});
    await _until(() => bob.messages(alice.jid).first.reactions.isNotEmpty);
    expect(bob.messages(alice.jid).first.reactions['👍'], {alice.jid});
    // A new set replaces the old one.
    await alice.client.react(bob.jid, id, {'🎉'});
    await _until(
      () => bob.messages(alice.jid).first.reactions.keys.single == '🎉',
    );
  });

  test(
    'copies of the account\'s other clients come in; forged ones do not',
    () async {
      final alice = await person('alice');
      final other = await person('alice', resource: 'phone');
      final bob = await person('bob');
      bob.client.startChat(alice.jid);
      alice.client.startChat(bob.jid);
      other.client.startChat(bob.jid);
      await other.client.sendText(bob.jid, 'from my phone');
      await _until(() => alice.messages(bob.jid).isNotEmpty);
      expect(alice.messages(bob.jid).single.outgoing, isTrue);
      expect(alice.messages(bob.jid).single.text, 'from my phone');
      // Bob pretends to send a carbon of a message "Alice" wrote to Carol.
      server.inject(
        XmppElement(
          'message',
          attributes: {'from': bob.jid, 'to': '${alice.jid}/chat'},
          children: [
            XmppElement(
              'sent',
              xmlns: XmppNs.carbons,
              children: [
                XmppElement(
                  'forwarded',
                  xmlns: XmppNs.forward,
                  children: [
                    XmppElement(
                      'message',
                      attributes: {
                        'from': '${alice.jid}/x',
                        'to': 'carol@xmpp.test',
                        'type': 'chat',
                        'id': 'f1',
                      },
                      children: [XmppElement('body', text: 'forged')],
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(alice.chat('carol@xmpp.test'), isNull);
    },
  );

  test(
    'history comes from the archive, and only from queries made here',
    () async {
      final bob = await person('bob');
      final alice = await person('alice');
      bob.client.startChat(alice.jid);
      alice.client.startChat(bob.jid);
      await bob.client.sendText(alice.jid, 'one');
      await _until(() => alice.messages(bob.jid).isNotEmpty);
      // Alice's app is reinstalled: nothing local, the archive has it.
      await alice.client.stop();
      clients.remove(alice);
      final again = _Client(server, 'alice');
      clients.add(again);
      await again.start();
      await _until(() => again.messages(bob.jid).isNotEmpty);
      expect(again.messages(bob.jid).single.text, 'one');
      // A result for a query nobody made is ignored.
      server.inject(
        XmppElement(
          'message',
          attributes: {'from': again.jid, 'to': '${again.jid}/chat'},
          children: [
            XmppElement(
              'result',
              xmlns: XmppNs.mam,
              attributes: {'queryid': 'nope', 'id': 'z'},
              children: [
                XmppElement(
                  'forwarded',
                  xmlns: XmppNs.forward,
                  children: [
                    XmppElement(
                      'message',
                      attributes: {
                        'from': 'eve@xmpp.test/x',
                        'to': again.jid,
                        'type': 'chat',
                        'id': 'e1',
                      },
                      children: [XmppElement('body', text: 'planted')],
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(again.chat('eve@xmpp.test'), isNull);
    },
  );

  test('group chats: messages, reactions, read markers and history', () async {
    final alice = await person('alice');
    final bob = await person('bob');
    const room = 'den@conference.xmpp.test';
    alice.client.joinRoom('xmpp:$room?join', nick: 'Alice');
    bob.client.joinRoom(room, nick: 'Bob');
    await _until(() => server.rooms[room]?.occupants.length == 2);
    final id = await alice.client.sendText(room, 'hi room');
    await _until(() => bob.messages(room).isNotEmpty);
    expect(bob.messages(room).single.from, 'Alice');
    expect(bob.chat(room)!.room, isTrue);
    // Alice's own copy came back with the room's id.
    await _until(() => alice.messages(room).single.stanzaId != null);
    expect(alice.messages(room).single.id, id);
    expect(alice.messages(room).single.outgoing, isTrue);
    await bob.client.react(room, bob.messages(room).single.id, {'❤'});
    await _until(() => alice.messages(room).single.reactions.isNotEmpty);
    expect(alice.messages(room).single.reactions['❤'], {'Bob'});
    bob.client.markRead(room);
    await _until(
      () => server.received.any(
        (e) =>
            e.child('displayed', XmppNs.markers)?.attr('id') ==
            alice.messages(room).single.stanzaId,
      ),
    );
    // Bob cannot correct or retract Alice's message in the room.
    server.inject(
      XmppElement(
        'message',
        attributes: {
          'from': '$room/Bob',
          'to': '${alice.jid}/chat',
          'type': 'groupchat',
          'id': 'c1',
        },
        children: [
          XmppElement('body', text: 'forged'),
          XmppElement(
            'replace',
            xmlns: XmppNs.correction,
            attributes: {'id': id},
          ),
        ],
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(alice.messages(room).single.text, 'hi room');
    // Carol joins later and gets the history from the room's archive.
    final carol = await person('carol');
    carol.client.joinRoom(room, nick: 'Carol');
    await _until(() => carol.messages(room).isNotEmpty);
    expect(carol.messages(room).single.text, 'hi room');
  });

  test('a group chat invitation waits for the user', () async {
    final alice = await person('alice');
    server.inject(
      XmppElement(
        'message',
        attributes: {
          'from': 'bob@xmpp.test/x',
          'to': '${alice.jid}/chat',
          'id': 'i1',
        },
        children: [
          XmppElement(
            'x',
            xmlns: 'jabber:x:conference',
            attributes: {'jid': 'den@conference.xmpp.test'},
          ),
        ],
      ),
    );
    await _until(() => alice.chat('den@conference.xmpp.test') != null);
    expect(alice.chat('den@conference.xmpp.test')!.request, isTrue);
    expect(server.rooms, isEmpty);
    alice.client.acceptRequest('den@conference.xmpp.test');
    await _until(() => server.rooms['den@conference.xmpp.test'] != null);
  });

  test(
    'blocking drops the chat and the server holds their messages back',
    () async {
      final alice = await person('alice');
      final bob = await person('bob');
      bob.client.startChat(alice.jid);
      await bob.client.sendText(alice.jid, 'spam');
      await _until(() => alice.chat(bob.jid) != null);
      await alice.client.block(bob.jid);
      expect(alice.chat(bob.jid), isNull);
      expect(server.blocklists[alice.jid], {bob.jid});
      await bob.client.sendText(alice.jid, 'more spam');
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(alice.chat(bob.jid), isNull);
    },
  );

  test('files go through HTTP upload with only allowed headers', () async {
    final alice = await person('alice');
    final bob = await person('bob');
    alice.client.startChat(bob.jid);
    bob.client.startChat(alice.jid);
    await _until(() => alice.client.canSendFiles);
    final dir = await Directory.systemTemp.createTemp('xmpp_upload');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/photo.jpg')..writeAsBytesSync([1, 2, 3]);
    await alice.client.sendFile(bob.jid, file, contentType: 'image/jpeg');
    final (url, headers) = alice.puts.single;
    expect(url.toString(), 'https://upload.xmpp.test/put/0');
    expect(headers, {'Authorization': 'Basic token0'});
    await _until(() => bob.messages(alice.jid).isNotEmpty);
    expect(
      bob.messages(alice.jid).single.fileUrl,
      'https://upload.xmpp.test/get/0/photo.jpg',
    );
  });

  test('upload capability is retired on stop and not inherited on reconnect', () async {
    final alice = await person('alice');
    await _until(() => alice.client.canSendFiles);
    await alice.client.stop();
    expect(alice.client.canSendFiles, isFalse);
    server.offerUpload = false;
    alice.client.start();
    await _until(() => alice.session.state == XmppSessionState.connected);
    await _until(() => server.received.where((iq) =>
        iq.attr('to') == server.uploadDomain &&
        iq.child('query', XmppNs.discoInfo) != null).length >= 2);
    expect(alice.client.canSendFiles, isFalse);
  });

  test('an older upload discovery cannot replace a newer absent capability', () async {
    final session = _DiscoverySession();
    var chats = const XmppChats();
    final client = XmppChatClient(session: session, ownsSession: false,
      chats: () => chats, save: (next) => chats = next, sendReadMarkers: () => true);
    addTearDown(client.stop);
    client.start();
    await _until(() => session.uploads.length == 1);
    session.connectedListener!(false);
    await _until(() => session.uploads.length == 2);
    XmppElement answer({required bool available}) => XmppElement('iq', children: [
      XmppElement('query', xmlns: XmppNs.discoInfo, children: [
        if (available) XmppElement('feature', attributes: {'var': XmppNs.httpUpload}),
      ]),
    ]);
    session.uploads[1].complete(answer(available: false));
    await Future<void>.delayed(Duration.zero);
    session.uploads[0].complete(answer(available: true));
    await Future<void>.delayed(Duration.zero);
    expect(client.canSendFiles, isFalse);
  });

  test('a retired connection callback cannot start another discovery', () async {
    final session = _DiscoverySession();
    var chats = const XmppChats();
    final client = XmppChatClient(session: session, ownsSession: false,
      chats: () => chats, save: (next) => chats = next, sendReadMarkers: () => true);
    client.start();
    await _until(() => session.uploads.length == 1);
    final retired = session.connectedListener!;
    await client.stop();
    retired(false);
    session.uploads[0].complete(XmppElement('iq', children: [
      XmppElement('query', xmlns: XmppNs.discoInfo, children: [
        XmppElement('feature', attributes: {'var': XmppNs.httpUpload}),
      ]),
    ]));
    await Future<void>.delayed(Duration.zero);
    expect(session.uploads, hasLength(1));
    expect(client.canSendFiles, isFalse);
  });

  test('a resumed connection rediscovers after an interrupted upload lookup', () async {
    final session = _DiscoverySession();
    var chats = const XmppChats();
    final client = XmppChatClient(session: session, ownsSession: false,
      chats: () => chats, save: (next) => chats = next, sendReadMarkers: () => true);
    addTearDown(client.stop);
    client.start();
    await _until(() => session.uploads.length == 1);
    session.currentState = XmppSessionState.connecting;
    session.uploads[0].complete(XmppElement('iq', children: [
      XmppElement('query', xmlns: XmppNs.discoInfo, children: [
        XmppElement('feature', attributes: {'var': XmppNs.httpUpload}),
      ]),
    ]));
    await Future<void>.delayed(Duration.zero);
    session.currentState = XmppSessionState.connected;
    session.connectedListener!(true);
    await _until(() => session.uploads.length == 2, timeout: const Duration(seconds: 1));
    session.uploads[1].complete(XmppElement('iq', children: [
      XmppElement('query', xmlns: XmppNs.discoInfo, children: [
        XmppElement('feature', attributes: {'var': XmppNs.httpUpload}),
      ]),
    ]));
    await _until(() => client.canSendFiles);
    expect(session.uploads, hasLength(2));
  });

  test('resume does not duplicate a pending or successful upload lookup', () async {
    final session = _DiscoverySession();
    var chats = const XmppChats();
    final client = XmppChatClient(session: session, ownsSession: false,
      chats: () => chats, save: (next) => chats = next, sendReadMarkers: () => true);
    addTearDown(client.stop);
    client.start();
    await _until(() => session.uploads.length == 1);
    session.connectedListener!(true);
    await Future<void>.delayed(Duration.zero);
    expect(session.uploads, hasLength(1));
    session.uploads[0].complete(XmppElement('iq', children: [
      XmppElement('query', xmlns: XmppNs.discoInfo, children: [
        XmppElement('feature', attributes: {'var': XmppNs.httpUpload}),
      ]),
    ]));
    await _until(() => client.canSendFiles);
    session.connectedListener!(true);
    await Future<void>.delayed(Duration.zero);
    expect(session.uploads, hasLength(1));
  });

  test('resume does not repeat a completed unsupported upload lookup', () async {
    final session = _DiscoverySession();
    var chats = const XmppChats();
    final client = XmppChatClient(session: session, ownsSession: false,
      chats: () => chats, save: (next) => chats = next, sendReadMarkers: () => true);
    addTearDown(client.stop);
    client.start();
    await _until(() => session.uploads.length == 1);
    session.uploads[0].complete(XmppElement('iq', children: [
      XmppElement('query', xmlns: XmppNs.discoInfo),
    ]));
    await Future<void>.delayed(Duration.zero);
    session.connectedListener!(true);
    await Future<void>.delayed(Duration.zero);
    expect(session.uploads, hasLength(1));
    expect(client.canSendFiles, isFalse);
  });

  for (final stage in ['slot', 'put', 'unrelated', 'encryption']) {
    test('file upload respects chat changes during $stage', () async {
      final session = _DiscoverySession();
      var chats = const XmppChats();
      var puts = 0;
      final entered = Completer<void>();
      final release = Completer<void>();
      final client = XmppChatClient(
        session: session,
        ownsSession: false,
        chats: () => chats,
        save: (next) => chats = next,
        sendReadMarkers: () => true,
        httpPut: (_, _, _) async {
          puts++;
          entered.complete();
          await release.future;
        },
      );
      addTearDown(client.stop);
      client.start();
      await _until(() => session.uploads.isNotEmpty);
      session.uploads.first.complete(
        XmppElement('iq', children: [
          XmppElement('query', xmlns: XmppNs.discoInfo, children: [
            XmppElement('feature', attributes: {'var': XmppNs.httpUpload}),
          ]),
        ]),
      );
      await _until(() => client.canSendFiles);
      final peer = client.startChat('bob@xmpp.test');
      final other = client.startChat('eve@xmpp.test');
      final dir = await Directory.systemTemp.createTemp('xmpp_chat_turn');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/test.bin')..writeAsBytesSync([1]);
      final slot = session.slotGate = Completer<XmppElement>();
      final stanza = session.stanzaGate = Completer<void>();
      stanza.complete();
      final sending = client.sendFile(peer, file);
      await session.slotEntered.future;
      if (stage == 'slot') {
        client.removeChat(peer);
        client.startChat(peer);
      }
      slot.complete(
        XmppElement('iq', children: [
          XmppElement('slot', xmlns: XmppNs.httpUpload, children: [
            XmppElement('put', attributes: {'url': 'https://xmpp.test/put'}),
            XmppElement('get', attributes: {'url': 'https://xmpp.test/get'}),
          ]),
        ]),
      );
      if (stage != 'slot') {
        await entered.future;
        if (stage == 'encryption') {
          client.setEncryption(peer, XmppChatEncryption.on);
          client.setEncryption(peer, XmppChatEncryption.off);
        } else {
          final removed = stage == 'put' ? peer : other;
          client.removeChat(removed);
          client.startChat(removed);
        }
      }
      release.complete();
      if (stage == 'unrelated') {
        await sending;
        expect(session.stanzaEntered.isCompleted, isTrue);
      } else {
        await expectLater(sending, throwsStateError);
        expect(session.stanzaEntered.isCompleted, isFalse);
      }
      expect(puts, stage == 'slot' ? 0 : 1);
    });
  }

  test('a held upload cannot announce a file through a replacement session', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    final alice = _Client(server, 'alice', put: (_, _, _) async {
      entered.complete();
      await release.future;
    });
    clients.add(alice);
    await alice.start();
    final bob = await person('bob');
    alice.client.startChat(bob.jid);
    await _until(() => alice.client.canSendFiles);
    final dir = await Directory.systemTemp.createTemp('xmpp_upload_turn');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/test.bin')..writeAsBytesSync([1, 2, 3]);
    final sending = alice.client.sendFile(bob.jid, file);
    final failed = expectLater(sending, throwsStateError);
    await entered.future;
    await alice.client.stop();
    await alice.start();
    await _until(() => alice.client.canSendFiles);
    release.complete();
    await failed;
    expect(alice.messages(bob.jid), isEmpty);
    expect(server.received.where((stanza) =>
        stanza.childText('body')?.contains('/get/') == true), isEmpty);
  });

  test('a stale upload slot cannot receive a file after reconnect', () async {
    final session = _DiscoverySession();
    var chats = const XmppChats();
    var puts = 0;
    final client = XmppChatClient(session: session, ownsSession: false,
      chats: () => chats, save: (next) => chats = next, sendReadMarkers: () => true,
      httpPut: (_, _, _) async { puts++; });
    addTearDown(client.stop);
    client.start();
    await _until(() => session.uploads.isNotEmpty);
    XmppElement available() => XmppElement('iq', children: [
      XmppElement('query', xmlns: XmppNs.discoInfo, children: [
        XmppElement('feature', attributes: {'var': XmppNs.httpUpload}),
      ]),
    ]);
    session.uploads[0].complete(available());
    await _until(() => client.canSendFiles);
    client.startChat('bob@xmpp.test');
    final dir = await Directory.systemTemp.createTemp('xmpp_upload_slot');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/test.bin')..writeAsBytesSync([1, 2, 3]);
    final gate = session.slotGate = Completer<XmppElement>();
    final sending = client.sendFile('bob@xmpp.test', file);
    final failed = expectLater(sending, throwsStateError);
    await session.slotEntered.future;
    session.connectedListener!(false);
    await _until(() => session.uploads.length == 2);
    session.uploads[1].complete(available());
    await _until(() => client.canSendFiles);
    gate.complete(XmppElement('iq', children: [XmppElement('slot', xmlns: XmppNs.httpUpload,
      children: [XmppElement('put', attributes: {'url': 'https://upload.xmpp.test/put'}),
        XmppElement('get', attributes: {'url': 'https://upload.xmpp.test/get'})])]));
    await failed;
    expect(puts, 0);
  });

  test('a late file stanza cannot update a replacement session cache', () async {
    final session = _DiscoverySession();
    var chats = const XmppChats();
    final client = XmppChatClient(session: session, ownsSession: false,
      chats: () => chats, save: (next) => chats = next, sendReadMarkers: () => true,
      httpPut: (_, _, _) async {});
    addTearDown(client.stop);
    client.start();
    await _until(() => session.uploads.isNotEmpty);
    XmppElement available() => XmppElement('iq', children: [
      XmppElement('query', xmlns: XmppNs.discoInfo, children: [
        XmppElement('feature', attributes: {'var': XmppNs.httpUpload}),
      ]),
    ]);
    session.uploads[0].complete(available());
    await _until(() => client.canSendFiles);
    client.startChat('bob@xmpp.test');
    final dir = await Directory.systemTemp.createTemp('xmpp_upload_stanza');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/test.bin')..writeAsBytesSync([1, 2, 3]);
    final gate = session.stanzaGate = Completer<void>();
    final sending = client.sendFile('bob@xmpp.test', file);
    final failed = expectLater(sending, throwsStateError);
    await session.stanzaEntered.future;
    session.connectedListener!(false);
    await _until(() => session.uploads.length == 2);
    session.uploads[1].complete(available());
    await _until(() => client.canSendFiles);
    gate.complete();
    await failed;
    expect(chats.chats['bob@xmpp.test']!.messages, isEmpty);
  });

  test('a reentrant clock cannot publish a file into a replacement session', () async {
    final session = _DiscoverySession();
    var chats = const XmppChats();
    var replaceAtClock = false;
    final client = XmppChatClient(session: session, ownsSession: false,
      chats: () => chats, save: (next) => chats = next, sendReadMarkers: () => true,
      httpPut: (_, _, _) async {}, now: () {
        if (replaceAtClock) {
          replaceAtClock = false;
          session.connectedListener!(false);
        }
        return DateTime.utc(2026);
      });
    addTearDown(client.stop);
    client.start();
    await _until(() => session.uploads.isNotEmpty);
    session.uploads[0].complete(XmppElement('iq', children: [
      XmppElement('query', xmlns: XmppNs.discoInfo, children: [
        XmppElement('feature', attributes: {'var': XmppNs.httpUpload}),
      ]),
    ]));
    await _until(() => client.canSendFiles);
    client.startChat('bob@xmpp.test');
    final dir = await Directory.systemTemp.createTemp('xmpp_upload_clock');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/test.bin')..writeAsBytesSync([1, 2, 3]);
    final gate = session.stanzaGate = Completer<void>();
    final sending = client.sendFile('bob@xmpp.test', file);
    final failed = expectLater(sending, throwsStateError);
    await session.stanzaEntered.future;
    replaceAtClock = true;
    gate.complete();
    await failed;
    expect(chats.chats['bob@xmpp.test']!.messages, isEmpty);
    await _until(() => session.uploads.length == 2);
    session.uploads[1].complete(XmppElement('iq'));
  });

  test('xmpp: links are read', () {
    expect(
      parseXmppUri('xmpp:den@conference.example.org?join')?.jid,
      'den@conference.example.org',
    );
    expect(
      parseXmppUri('xmpp:den@conference.example.org?join')?.action,
      'join',
    );
    expect(parseXmppUri('xmpp:alice@example.org')?.action, isNull);
    expect(parseXmppUri('https://example.org'), isNull);
  });

  test('the model is bounded and survives a round trip', () {
    var chats = const XmppChats();
    for (var i = 0; i < XmppChats.maxMessagesPerChat + 20; i++) {
      chats = chats.addMessage(
        'a@b.c',
        XmppChatMessage(
          id: 'm$i',
          from: 'a@b.c',
          text: 'x' * (i == 0 ? XmppChats.maxTextChars + 5 : 3),
          at: DateTime.utc(2026, 1, 1).add(Duration(seconds: i)),
          outgoing: false,
        ),
      );
    }
    expect(chats.chats['a@b.c']!.messages.length, XmppChats.maxMessagesPerChat);
    // The same message twice is kept once.
    final again = chats.addMessage(
      'a@b.c',
      chats.chats['a@b.c']!.messages.last,
    );
    expect(again.chats['a@b.c']!.messages.length, XmppChats.maxMessagesPerChat);
    final copy = XmppChats.fromJson(chats.toJson());
    expect(copy.chats['a@b.c']!.messages.length, XmppChats.maxMessagesPerChat);
    expect(copy.chats['a@b.c']!.unread, chats.chats['a@b.c']!.unread);
    expect(boundedXmppText('y' * 20000).length, XmppChats.maxTextChars + 1);
  });
}
