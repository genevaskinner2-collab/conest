import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../../xmpp/xmpp_xml.dart';

/// Disabled XEP-0363 negotiation for one sealed piece. Supply the current
/// XmppSession.request and the service and limit from account discovery.
/// The owner supplies the authenticated digest of the sealed piece and
/// checks both origins against local policy. No chat message is sent.
final class XmppSlotRequest {
  XmppSlotRequest({
    required this.service,
    required this.advertisedLimit,
    required this.digest,
    required this.request,
    required this.allowed,
    required this.allowsOrigin,
  });

  final String service;
  final int advertisedLimit;
  final String digest;
  final Future<XmppElement> Function(XmppElement) request;
  final bool Function() allowed;
  final bool Function(String origin) allowsOrigin;
  bool _started = false;
  bool _cancelled = false;

  /// Cannot recall an issued PUT. Never publish its URL after cancellation.
  void cancel() => _cancelled = true;

  bool get _active => !_cancelled && allowed() && !_cancelled;

  static String _hash(Uint8List bytes) => sha256.convert(bytes).toString();

  static Future<String> _backgroundHash(Uint8List bytes) =>
      Isolate.run(() => _hash(bytes));

  /// Use the account's non-redirecting PUT bound to the verified piece.
  /// Only the GET URL may leave this operation. Restart with a fresh slot.
  Future<Uri?> upload(
    Uint8List sealed,
    Future<void> Function(Uri, Map<String, String>, Uint8List) put,
  ) async {
    if (_started) return null;
    _started = true;
    final length = sealed.length;
    if (service.trim().isEmpty ||
        digest.length != 64 ||
        length < 1 ||
        length > advertisedLimit ||
        length > 4 * 1024 * 1024 ||
        !_active) {
      return null;
    }

    try {
      // Never reopen the source or read mutable caller bytes after a wait.
      final bytes = Uint8List.fromList(sealed).asUnmodifiableView();
      final actual = length <= 64 * 1024
          ? _hash(bytes)
          : await _backgroundHash(bytes);
      if (actual != digest || !_active) return null;
      final iq = XmppElement(
        'iq',
        attributes: {'type': 'get', 'to': service},
        children: [
          XmppElement(
            'request',
            xmlns: XmppNs.httpUpload,
            attributes: {
              'filename': 'piece.bin',
              'size': '$length',
              'content-type': 'application/octet-stream',
            },
          ),
        ],
      );
      final reply = await request(iq);
      if (!_active ||
          reply.name != 'iq' ||
          reply.attr('type') != 'result' ||
          reply.attr('from')?.toLowerCase() != service.toLowerCase() ||
          iq.attr('id') == null ||
          reply.attr('id') != iq.attr('id')) {
        return null;
      }

      final slot = reply.all('slot', XmppNs.httpUpload).singleOrNull;
      final target = slot?.all('put', XmppNs.httpUpload).singleOrNull;
      final source = slot?.all('get', XmppNs.httpUpload).singleOrNull;
      final write = _endpoint(target);
      final read = _endpoint(source);
      if (target == null || write == null || read == null) return null;
      final headers = <String, String>{};
      for (final header in target.all('header', XmppNs.httpUpload)) {
        final name = header.attr('name')?.toLowerCase();
        if (name == null ||
            !const {'authorization', 'cookie', 'expires'}.contains(name) ||
            headers.containsKey(name) ||
            header.children.isNotEmpty ||
            header.text.contains(RegExp(r'[\x00-\x1f\x7f]'))) {
          return null;
        }
        headers[name] = header.text;
      }
      if (!_active) return null;
      await put(write, Map.unmodifiable(headers), bytes);
      // The upload cannot be recalled, but either endpoint may have lost
      // approval while the PUT was in flight. Check cancellation last too.
      if (_cancelled ||
          !allowsOrigin(write.origin) ||
          !allowsOrigin(read.origin) ||
          !_active) {
        return null;
      }
      return read;
    } on Exception {
      // Transport failures can contain slot URLs. Do not propagate them.
      return null;
    }
  }

  Uri? _endpoint(XmppElement? element) {
    final uri = Uri.tryParse(element?.attr('url') ?? '');
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        !allowsOrigin(uri.origin)) {
      return null;
    }
    return uri;
  }
}
