import 'dart:async';
import 'dart:typed_data';

import 'package:conest/src/transfer/file_providers/provider.dart';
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
  late int now;
  ProviderDescriptor descriptor(Uint8List bytes, {String recipient = 'peer'}) =>
      ProviderDescriptor(
        providerId: 'xmpp',
        transferId: 'transfer',
        objectId: 'piece',
        recipientId: recipient,
        length: bytes.length,
        digest: sha256.convert(bytes).toString(),
        expiresAtMs: 90000,
      );
  final expected = descriptor(piece);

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
    Future<void> cancelled,
    bool Function() authorize,
  ) async {
    expect(authorize(), isTrue);
    expect(authorize(), isFalse);
    expect(bytes, [1, 2, 3]);
    expect(() => bytes[0] = 9, throwsUnsupportedError);
    puts++;
    expect(url.toString(), '$_origin/write');
    expect(headers, {'authorization': 'fixture'});
    expect(() => headers.clear(), throwsUnsupportedError);
  }

  XmppSlotRequest start({
    bool Function()? check,
    ProviderDescriptor? offer,
    Future<XmppElement> Function(XmppElement)? negotiate,
    int limit = 3,
    bool Function(String)? originCheck,
  }) => XmppSlotRequest(
    service: _service,
    advertisedLimit: limit,
    descriptor: offer ?? expected,
    nowMs: () => now,
    request: negotiate ?? request,
    allowed: (d) => d.binding == expected.binding && (check?.call() ?? allowed),
    allowsOrigin: originCheck ?? (origin) => origin == _origin,
  );

  setUp(() {
    now = 0;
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
    expect(attempt.uncertain, isFalse);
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
      descriptor: descriptor(input),
      nowMs: () => now,
      request: request,
      allowed: (_) => true,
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
      final result = await attempt.upload(piece, (
        url,
        headers,
        bytes,
        cancelled,
        authorize,
      ) async {
        await put(url, headers, bytes, cancelled, authorize);
        origins.remove(revoked);
      });
      expect(result, isNull);
      expect(puts, 1);
      expect(await attempt.upload(piece, put), isNull);
      expect(requests, 1);
    });
  }

  test('revocation during PUT suppresses the GET URL', () async {
    final result = await attempt.upload(piece, (
      url,
      headers,
      bytes,
      cancelled,
      authorize,
    ) async {
      await put(url, headers, bytes, cancelled, authorize);
      allowed = false;
    });
    expect(result, isNull);
    expect(puts, 1);
  });

  test('interrupted PUT requires fresh negotiation', () async {
    final result = await attempt.upload(piece, (
      url,
      headers,
      bytes,
      cancelled,
      authorize,
    ) async {
      expect(authorize(), isTrue);
      throw Exception('interrupted');
    });
    expect(result, isNull);
    expect(await attempt.upload(piece, put), isNull);
    expect(attempt.uncertain, isTrue);
    source.attributes['url'] = '$_origin/new';
    expect(await start().upload(piece, put), Uri.parse('$_origin/new'));
    expect(requests, 2);
    expect(puts, 1);
  });

  test(
    'wrong recipient, expired descriptor or absent limit refuses IQ',
    () async {
      expect(
        await start(
          offer: descriptor(piece, recipient: 'other'),
        ).upload(piece, put),
        isNull,
      );
      expect(await start(limit: 0).upload(piece, put), isNull);
      now = 90000;
      expect(await attempt.upload(piece, put), isNull);
      expect(requests, 0);
    },
  );

  test('queued PUT cannot reuse a denied login check', () async {
    final original = Object();
    var login = original;
    attempt = start(check: () => identical(login, original));
    final queued = Completer<void>();
    final resume = Completer<void>();
    final pending = attempt.upload(piece, (
      url,
      headers,
      bytes,
      cancelled,
      authorize,
    ) async {
      queued.complete();
      await resume.future;
      if (authorize()) puts++;
      login = original;
      if (authorize()) puts++;
    });
    await queued.future;
    login = Object();
    resume.complete();
    expect(await pending, isNull);
    expect(puts, 0);
    expect(requests, 1);
  });

  test('success without authorization cannot publish a URL', () async {
    late bool Function() stale;
    final result = await attempt.upload(piece, (
      url,
      headers,
      bytes,
      cancelled,
      authorize,
    ) async {
      stale = authorize;
    });
    expect(result, isNull);
    expect(stale(), isFalse);
    expect(attempt.uncertain, isTrue);
  });

  test('membership replacement retires a queued group PUT', () async {
    ProviderDescriptor groupOffer(String membership) => ProviderDescriptor(
      providerId: 'xmpp',
      transferId: 'transfer',
      objectId: 'piece',
      recipientId: 'peer',
      length: piece.length,
      digest: expected.digest,
      expiresAtMs: 90000,
      groupId: 'group',
      membershipId: membership,
    );

    final original = groupOffer('first');
    var current = original;
    attempt = XmppSlotRequest(
      service: _service,
      advertisedLimit: piece.length,
      descriptor: original,
      nowMs: () => now,
      request: request,
      allowed: (offer) => offer.binding == current.binding,
      allowsOrigin: (origin) => origin == _origin,
    );
    final result = await attempt.upload(piece, (
      url,
      headers,
      bytes,
      cancelled,
      authorize,
    ) async {
      await Future<void>.value();
      current = groupOffer('replacement');
      if (authorize()) puts++;
      current = original;
      if (authorize()) puts++;
    });
    expect(requests, 1);
    expect(puts, 0);
    expect(result, isNull);
    expect(attempt.uncertain, isTrue);
  });

  test('expiry while waiting for PUT refuses its final grant', () async {
    final result = await attempt.upload(piece, (
      url,
      headers,
      bytes,
      cancelled,
      authorize,
    ) async {
      await Future<void>.value();
      now = 90000;
      expect(authorize(), isFalse);
    });
    expect(result, isNull);
    expect(attempt.uncertain, isTrue);
  });

  test(
    'oversized slot fields and missing request identity fail closed',
    () async {
      target.children.single.text = 'x' * 4097;
      expect(await start().upload(piece, put), isNull);
      target.children.clear();
      source.attributes['url'] = '$_origin/${'x' * 8192}';
      expect(await start().upload(piece, put), isNull);
      source.attributes['url'] = '$_origin/read';
      reply.attributes['id'] = '';
      expect(
        await start(
          negotiate: (iq) async {
            iq.attributes['id'] = '';
            return reply;
          },
        ).upload(piece, put),
        isNull,
      );
      expect(puts, 0);
    },
  );

  for (final phase in ['IQ', 'approval', 'reply']) {
    testWidgets('deadline retires stalled $phase and any late grant', (
      tester,
    ) async {
      final gate = Completer<void>();
      bool Function()? lateGrant;
      bool? granted;
      var finished = false;
      attempt = start(
        negotiate: (iq) async {
          iq.attributes['id'] = 'id';
          if (phase == 'IQ') await gate.future;
          return reply;
        },
      );
      final pending = attempt.upload(piece, (
        url,
        headers,
        bytes,
        cancelled,
        authorize,
      ) async {
        lateGrant = authorize;
        if (phase == 'reply') granted = authorize();
        await gate.future;
      });
      pending.then((_) => finished = true);
      await tester.pump();
      expect(finished, isFalse);
      await tester.pump(const Duration(seconds: 60));
      expect(finished, isTrue);
      expect(await pending, isNull);
      expect(attempt.uncertain, phase != 'IQ');
      if (phase == 'reply') expect(granted, isTrue);
      if (phase != 'IQ') expect(lateGrant!(), isFalse);
      gate.complete();
      await tester.pump();
      if (phase == 'IQ') expect(lateGrant, isNull);
      expect(await attempt.upload(piece, put), isNull);
    });
  }
}
