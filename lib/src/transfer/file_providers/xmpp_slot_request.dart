import '../../xmpp/xmpp_xml.dart';

/// Disabled XEP-0363 negotiation for one sealed piece. Supply the current
/// XmppSession.request and the service and limit from account discovery.
/// The owner pins an immutable, digest-checked piece to the HTTPS PUT and
/// checks both origins against local policy. No chat message is sent.
final class XmppSlotRequest {
  XmppSlotRequest({
    required this.service,
    required this.advertisedLimit,
    required this.request,
    required this.allowed,
    required this.allowsOrigin,
  });

  final String service;
  final int advertisedLimit;
  final Future<XmppElement> Function(XmppElement) request;
  final bool Function() allowed;
  final bool Function(String origin) allowsOrigin;
  bool _started = false;
  bool _cancelled = false;

  /// Cannot recall an issued PUT. Never publish its URL after cancellation.
  void cancel() => _cancelled = true;

  bool get _active => !_cancelled && allowed();

  /// Use the account's non-redirecting PUT bound to the verified piece.
  /// Only the GET URL may leave this operation. Restart with a fresh slot.
  Future<Uri?> upload(
    int length,
    Future<void> Function(Uri, Map<String, String>) put,
  ) async {
    if (_started) return null;
    _started = true;
    if (service.trim().isEmpty ||
        length < 1 ||
        length > advertisedLimit ||
        length > 4 * 1024 * 1024 ||
        !_active) {
      return null;
    }

    try {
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
      await put(write, Map.unmodifiable(headers));
      return _active ? read : null;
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
