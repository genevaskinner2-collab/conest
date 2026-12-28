import 'dart:async';
import 'dart:io';

import 'package:conest/src/xmpp/xmpp_chat_client.dart';
import 'package:conest/src/xmpp/xmpp_chats.dart';
import 'package:conest/src/xmpp/xmpp_session.dart';
import 'package:conest/src/xmpp/xmpp_xml.dart';
import 'package:flutter_test/flutter_test.dart';

/// Real discovery and client lifecycle over an in-memory chat resource.
class SlotSession extends XmppSession {
  SlotSession({
    super.jid = 'sender@example.org',
    super.resource = 'desktop',
    this.limit = 3,
  }) : super(password: 'synthetic', endpoints: const []);

  int? limit;
  String formType = XmppNs.httpUpload;
  int slots = 0;
  Completer<void>? wait;
  final entered = Completer<void>();
  static const origin = 'https://files.example.org';
  static final get = Uri.parse('$origin/get/part?ticket=test');

  void Function(bool)? _connected;

  @override
  void addListener({
    void Function(XmppElement stanza)? onStanza,
    void Function(bool resumed)? onConnected,
  }) {
    super.addListener(onStanza: onStanza, onConnected: onConnected);
    _connected = onConnected;
  }

  void resume() => _connected!(true);

  @override
  XmppSessionState get state => XmppSessionState.connected;

  late final client = XmppChatClient(
    session: this,
    ownsSession: false,
    chats: () => const XmppChats(),
    save: (_) {},
    sendReadMarkers: () => false,
  );

  Future<void> discover() async {
    await client.stop();
    client.start();
    await Future<void>.delayed(Duration.zero);
    expect(client.canSendFiles, isTrue);
  }

  @override
  Future<void> send(XmppElement stanza) =>
      throw UnsupportedError('Unexpected public message');

  @override
  Future<XmppElement> request(
    XmppElement iq, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final id = iq.attributes['id'] ??= newId();
    final slot = iq.child('request', XmppNs.httpUpload);
    if (slot != null) {
      slots++;
      if (!entered.isCompleted) entered.complete();
      if (wait case final gate?) await gate.future;
    }
    return XmppElement(
      'iq',
      attributes: {'type': 'result', 'from': domain, 'id': id},
      children: [
        if (iq.child('query', XmppNs.discoInfo) != null)
          XmppElement(
            'query',
            xmlns: XmppNs.discoInfo,
            children: [
              XmppElement('feature', attributes: {'var': XmppNs.httpUpload}),
              if (limit case final size?)
                XmppElement(
                  'x',
                  xmlns: XmppNs.dataForms,
                  attributes: {'type': 'result'},
                  children: [
                    XmppElement(
                      'field',
                      xmlns: XmppNs.dataForms,
                      attributes: {'var': 'FORM_TYPE', 'type': 'hidden'},
                      children: [
                        XmppElement(
                          'value',
                          xmlns: XmppNs.dataForms,
                          text: formType,
                        ),
                      ],
                    ),
                    XmppElement(
                      'field',
                      xmlns: XmppNs.dataForms,
                      attributes: {'var': 'max-file-size'},
                      children: [
                        XmppElement(
                          'value',
                          xmlns: XmppNs.dataForms,
                          text: '$size',
                        ),
                      ],
                    ),
                  ],
                ),
            ],
          ),
        if (slot != null)
          XmppElement(
            'slot',
            xmlns: XmppNs.httpUpload,
            children: [
              XmppElement(
                'put',
                xmlns: XmppNs.httpUpload,
                attributes: {'url': '$origin/upload?uploadonly=1'},
              ),
              XmppElement(
                'get',
                xmlns: XmppNs.httpUpload,
                attributes: {'url': get.toString()},
              ),
            ],
          ),
      ],
    );
  }
}

class SlotResponse extends Fake implements HttpClientResponse {
  @override
  int statusCode = 200;
  @override
  int contentLength = -1;
  Stream<List<int>> body = Stream.fromIterable([
    [1, 2],
    [3],
  ]);
  bool read = false;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    read = true;
    return body.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }
}

class SlotRequest extends Fake implements HttpClientRequest {
  final response = SlotResponse();
  void Function()? onConfigure;
  bool _followRedirects = true;

  @override
  bool get followRedirects => _followRedirects;

  @override
  set followRedirects(bool value) {
    _followRedirects = value;
    onConfigure?.call();
  }

  Completer<void>? wait;
  bool sent = false;

  @override
  Future<HttpClientResponse> close() async {
    sent = true;
    if (followRedirects) throw StateError('redirects enabled');
    if (wait != null) await wait!.future;
    return response;
  }
}

class SlotClient extends Fake implements HttpClient {
  final request = SlotRequest();
  Completer<void>? wait;
  int opens = 0;
  bool closed = false;
  @override
  bool autoUncompress = true;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    if (url != SlotSession.get) throw StateError('wrong slot');
    if (autoUncompress) throw StateError('compression enabled');
    if (++opens != 1) throw StateError('unexpected retry');
    if (wait != null) await wait!.future;
    return request;
  }

  @override
  void close({bool force = false}) {
    if (!force) throw StateError('expected forced close');
    if (closed) throw StateError('duplicate close');
    closed = true;
  }
}
