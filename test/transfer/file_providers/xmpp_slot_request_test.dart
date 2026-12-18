import 'package:conest/src/transfer/file_providers/xmpp_slot_request.dart';
import 'package:conest/src/xmpp/xmpp_xml.dart';
import 'package:flutter_test/flutter_test.dart';

const _service = 'upload.example.org';
const _origin = 'https://files.example.org';
const _ns = XmppNs.httpUpload;

XmppElement _header(String name, String value) =>
    XmppElement('header', xmlns: _ns, attributes: {'name': name}, text: value);

void main() {
  late XmppElement reply;
  late XmppElement target;
  late XmppElement source;
  late XmppSlotRequest attempt;
  late bool allowed;
  late int requests;
  late int puts;

  Future<XmppElement> request(XmppElement iq) async {
    requests++;
    expect(iq.name, 'iq');
    expect(iq.attributes, {'type': 'get', 'to': _service});
    expect(iq.children.single.name, 'request');
    expect(iq.children.single.xmlns, _ns);
    expect(iq.children.single.attributes, {
      'filename': 'piece.bin',
      'size': '3',
      'content-type': 'application/octet-stream',
    });
    iq.attributes['id'] = 'id';
    return reply;
  }

  Future<void> put(Uri url, Map<String, String> headers) async {
    puts++;
    expect(url.toString(), '$_origin/write');
    expect(headers, {'authorization': 'fixture'});
    expect(() => headers.clear(), throwsUnsupportedError);
  }

  XmppSlotRequest start() => XmppSlotRequest(
    service: _service,
    advertisedLimit: 3,
    request: request,
    allowed: () => allowed,
    allowsOrigin: (origin) => origin == _origin,
  );

  setUp(() {
    allowed = true;
    requests = puts = 0;
    target = XmppElement(
      'put',
      xmlns: _ns,
      attributes: {'url': '$_origin/write'},
      children: [_header('Authorization', 'fixture')],
    );
    source = XmppElement(
      'get',
      xmlns: _ns,
      attributes: {'url': '$_origin/read'},
    );
    reply = XmppElement(
      'iq',
      attributes: {'type': 'result', 'from': _service, 'id': 'id'},
      children: [
        XmppElement('slot', xmlns: _ns, children: [target, source]),
      ],
    );
    attempt = start();
  });

  test('only publishes GET after a single PUT', () async {
    final pending = attempt.upload(3, put);
    expect(await attempt.upload(3, put), isNull);
    expect(await pending, Uri.parse('$_origin/read'));
    expect(requests, 1);
    expect(puts, 1);
  });

  test('limits and authorization apply before requesting a slot', () async {
    expect(await start().upload(0, put), isNull);
    expect(await start().upload(4, put), isNull);
    allowed = false;
    expect(await attempt.upload(3, put), isNull);
    expect(requests, 0);
    expect(puts, 0);
  });

  for (final key in ['from', 'type', 'id']) {
    test('rejects mismatched $key', () async {
      reply.attributes[key] = 'other';
      expect(await attempt.upload(3, put), isNull);
      expect(puts, 0);
    });
  }

  test('rejects ambiguous slots', () async {
    reply.children.add(reply.children.single);
    expect(await attempt.upload(3, put), isNull);
    expect(puts, 0);
  });

  test('checks both endpoints before forwarding PUT headers', () async {
    for (final element in [target, source]) {
      final original = element.attr('url')!;
      for (final url in [
        'http://files.example.org/x',
        'https://other.example.org/x',
        'https://user@files.example.org/x',
        '$_origin/x#fragment',
      ]) {
        element.attributes['url'] = url;
        expect(await start().upload(3, put), isNull);
      }
      element.attributes['url'] = original;
    }
    expect(puts, 0);
  });

  test('rejects unapproved, duplicate and multiline headers', () async {
    for (final header in [
      _header('Host', 'other'),
      _header('AUTHORIZATION', 'duplicate'),
      _header('Cookie', 'a\rb'),
      _header('Expires', 'a\nb'),
    ]) {
      target.children.add(header);
      expect(await start().upload(3, put), isNull);
      target.children.removeLast();
    }
    expect(puts, 0);
  });

  test('cancellation while waiting prevents PUT', () async {
    final pending = attempt.upload(3, put);
    attempt.cancel();
    expect(await pending, isNull);
    expect(puts, 0);
  });

  test('revocation during PUT suppresses the GET URL', () async {
    final result = await attempt.upload(3, (url, headers) async {
      await put(url, headers);
      allowed = false;
    });
    expect(result, isNull);
    expect(puts, 1);
  });

  test('interrupted PUT requires fresh negotiation', () async {
    final result = await attempt.upload(3, (url, headers) async {
      throw Exception('interrupted');
    });
    expect(result, isNull);
    expect(await attempt.upload(3, put), isNull);
    source.attributes['url'] = '$_origin/new';
    expect(await start().upload(3, put), Uri.parse('$_origin/new'));
    expect(requests, 2);
    expect(puts, 1);
  });
}
