import 'dart:typed_data';

import 'package:conest/src/transfer/file_providers/xmpp_slot_request.dart';
import 'package:conest/src/xmpp/xmpp_xml.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

const _service = 'upload.example.org';
const _origin = 'https://files.example.org';
const _ns = XmppNs.httpUpload;

XmppElement _header(String name, String value) =>
    XmppElement('header', xmlns: _ns, attributes: {'name': name}, text: value);

void main() {
  final piece = Uint8List.fromList([1, 2, 3]);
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

  Future<void> put(
    Uri url,
    Map<String, String> headers,
    Uint8List bytes,
  ) async {
    expect(bytes, [1, 2, 3]);
    expect(() => bytes[0] = 9, throwsUnsupportedError);
    puts++;
    expect(url.toString(), '$_origin/write');
    expect(headers, {'authorization': 'fixture'});
    expect(() => headers.clear(), throwsUnsupportedError);
  }

  XmppSlotRequest start({
    bool Function()? check,
    bool Function(String)? originCheck,
  }) => XmppSlotRequest(
    service: _service,
    advertisedLimit: 3,
    digest: sha256.convert(piece).toString(),
    request: request,
    allowed: check ?? () => allowed,
    allowsOrigin: originCheck ?? (origin) => origin == _origin,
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
    final pending = attempt.upload(piece, put);
    expect(await attempt.upload(piece, put), isNull);
    expect(await pending, Uri.parse('$_origin/read'));
    expect(requests, 1);
    expect(puts, 1);
  });

  test('same-size substitution fails before negotiation', () async {
    final changed = Uint8List.fromList([1, 2, 4]);
    expect(await attempt.upload(changed, put), isNull);
    expect(requests, 0);
    expect(puts, 0);
    expect(await attempt.upload(piece, put), isNull);
  });

  test('mutation while awaiting the slot cannot change the PUT', () async {
    final input = Uint8List.fromList(piece);
    final pending = attempt.upload(input, put);
    input.fillRange(0, input.length, 0);
    expect(await pending, Uri.parse('$_origin/read'));
    expect(puts, 1);
  });

  test('cancellation during background hashing prevents negotiation', () async {
    final input = Uint8List(65537);
    final large = XmppSlotRequest(
      service: _service,
      advertisedLimit: input.length,
      digest: sha256.convert(input).toString(),
      request: request,
      allowed: () => true,
      allowsOrigin: (_) => true,
    );
    final pending = large.upload(input, put);
    large.cancel();
    expect(await pending, isNull);
    expect(requests, 0);
    expect(puts, 0);
  });

  test('limits and authorization apply before requesting a slot', () async {
    expect(await start().upload(Uint8List(0), put), isNull);
    expect(await start().upload(Uint8List(4), put), isNull);
    allowed = false;
    expect(await attempt.upload(piece, put), isNull);
    expect(requests, 0);
    expect(puts, 0);
  });

  for (final key in ['from', 'type', 'id']) {
    test('rejects mismatched $key', () async {
      reply.attributes[key] = 'other';
      expect(await attempt.upload(piece, put), isNull);
      expect(puts, 0);
    });
  }

  test('rejects ambiguous slots', () async {
    reply.children.add(reply.children.single);
    expect(await attempt.upload(piece, put), isNull);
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
        expect(await start().upload(piece, put), isNull);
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
      expect(await start().upload(piece, put), isNull);
      target.children.removeLast();
    }
    expect(puts, 0);
  });

  test('cancellation while waiting prevents PUT', () async {
    final pending = attempt.upload(piece, put);
    attempt.cancel();
    expect(await pending, isNull);
    expect(puts, 0);
  });

  test('cancellation inside the final preflight check blocks PUT', () async {
    var checkedOrigin = false;
    attempt = start(
      originCheck: (origin) {
        checkedOrigin = true;
        return origin == _origin;
      },
      check: () {
        if (checkedOrigin) attempt.cancel();
        return true;
      },
    );
    expect(await attempt.upload(piece, put), isNull);
    expect(requests, 1);
    expect(puts, 0);
  });

  test('cancellation in the publication check suppresses GET', () async {
    attempt = start(
      check: () {
        if (puts > 0) attempt.cancel();
        return true;
      },
    );
    expect(await attempt.upload(piece, put), isNull);
    expect(puts, 1);
  });

  for (final revoked in [_origin, 'https://read.example.org']) {
    test('revoking $revoked during PUT suppresses GET', () async {
      const readOrigin = 'https://read.example.org';
      source.attributes['url'] = '$readOrigin/read';
      final origins = {_origin, readOrigin};
      attempt = start(originCheck: origins.contains);
      final result = await attempt.upload(piece, (url, headers, bytes) async {
        await put(url, headers, bytes);
        origins.remove(revoked);
      });
      expect(result, isNull);
      expect(puts, 1);
      expect(await attempt.upload(piece, put), isNull);
      expect(requests, 1);
    });
  }

  test('revocation during PUT suppresses the GET URL', () async {
    final result = await attempt.upload(piece, (url, headers, bytes) async {
      await put(url, headers, bytes);
      allowed = false;
    });
    expect(result, isNull);
    expect(puts, 1);
  });

  test('interrupted PUT requires fresh negotiation', () async {
    final result = await attempt.upload(piece, (url, headers, bytes) async {
      throw Exception('interrupted');
    });
    expect(result, isNull);
    expect(await attempt.upload(piece, put), isNull);
    source.attributes['url'] = '$_origin/new';
    expect(await start().upload(piece, put), Uri.parse('$_origin/new'));
    expect(requests, 2);
    expect(puts, 1);
  });
}
