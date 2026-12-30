import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import '../../storage.dart' show ProviderClaim, ProviderReservations;
import '../../xmpp/xmpp_xml.dart';
import 'provider.dart';
import 'provider_coordinator.dart';
import 'provider_digest.dart';
import 'xmpp_slot_owner.dart';

/// No redirects, retries or credential forwarding. After any wait,
/// call authorize exactly once immediately before sending, without yielding.
/// Abort on cancellation or denial. Complete normally only on acceptance.
typedef SlotPut =
    Future<void> Function(
      Uri url,
      Map<String, String> headers,
      Uint8List bytes,
      Future<void> cancelled,
      bool Function() authorize,
    );

/// XEP-0363 negotiation for one sealed piece. Supply the current
/// XmppSession.request and the service and limit from account discovery.
/// The owner supplies the authenticated digest of the sealed piece and
/// checks both origins against local policy. No chat message is sent.
final class XmppSlotRequest {
  XmppSlotRequest({
    required this.service,
    required this.advertisedLimit,
    required this.descriptor,
    required this.nowMs,
    required this.request,
    required this.allowed,
    required this.allowsOrigin,
  });

  /// A trial upload must win the existing vault's durable claim before
  /// requesting its slot. A timeout, restart or newly discovered service
  /// cannot justify sending a second copy of this object.
  factory XmppSlotRequest.vault({
    required ProviderDescriptor descriptor,
    required ProviderAccess access,
    required ProviderReservations reservations,
    required XmppSlotOwner owner,
    required int Function() nowMs,
    required bool Function(String origin) allowsOrigin,
    String? transferScope,
  }) {
    bool current() =>
        owner.current && reservations.currentXmpp(owner.jid, owner.resource);
    return XmppSlotRequest(
        service: owner.service,
        advertisedLimit: owner.limit,
        descriptor: descriptor,
        nowMs: nowMs,
        request: owner.request,
        allowed: (object) =>
            current() &&
            access.recipientId == object.recipientId &&
            access.authenticates(object) &&
            access.allowsRetention(object) &&
            current(),
        allowsOrigin: allowsOrigin,
      )
      .._reservations = reservations
      .._scope = transferScope;
  }

  final String service;
  final int advertisedLimit;
  final ProviderDescriptor descriptor;
  final int Function() nowMs;
  final Future<XmppElement> Function(XmppElement) request;

  /// Match the exact sealed descriptor, account incarnation, recipient,
  /// retention, membership and current discovered service and limit.
  final bool Function(ProviderDescriptor) allowed;
  final bool Function(String origin) allowsOrigin;
  bool _started = false;
  ProviderReservations? _reservations;
  String? _scope;
  final _stop = Completer<void>();
  bool _uncertain = false;

  /// After handing off to PUT, absence of an approved result does not
  /// mean absence of remote content. Never retry based on this state.
  bool get uncertain => _uncertain;
  bool get _cancelled => _stop.isCompleted;

  /// Cannot recall an issued PUT. Never publish its URL after cancellation.
  void cancel() {
    if (!_cancelled) _stop.complete();
  }

  bool get _active =>
      !_cancelled &&
      allowed(descriptor) &&
      nowMs() < descriptor.expiresAtMs &&
      !_cancelled;

  /// Only a live, vault-bound account may submit a retained copy. Use a
  /// dedicated HTTPS client so no chat cookies or headers reach the slot.
  /// The sealed block is already in memory. Never stage another file.
  Future<Uri?> submit(Uint8List sealed) {
    if (_reservations == null) return Future.value();
    return upload(sealed, _put);
  }

  static Future<void> _put(
    Uri url,
    Map<String, String> headers,
    Uint8List bytes,
    Future<void> cancelled,
    bool Function() authorize,
  ) async {
    final client = HttpClient();
    var closed = false;
    void stop() {
      if (closed) return;
      closed = true;
      client.close(force: true);
    }

    unawaited(cancelled.then((_) => stop()));
    try {
      client.autoUncompress = false;
      final request = await client.putUrl(url);
      if (closed) return;
      request
        ..followRedirects = false
        ..persistentConnection = false
        ..contentLength = bytes.length;
      headers.forEach(request.headers.set);
      request.headers.contentType = ContentType.binary;
      if (closed || !authorize()) return;
      request.add(bytes);
      final response = await request.close();
      if (closed ||
          (response.statusCode != HttpStatus.created &&
              response.statusCode != HttpStatus.ok &&
              response.statusCode != HttpStatus.noContent)) {
        throw const HttpException('File service did not accept the piece.');
      }
      // The response body conveys no authority. Close it even if the
      // service attempts to stream an unbounded or compressed reply.
    } finally {
      stop();
    }
  }

  /// Use the account's non-redirecting PUT bound to the verified piece.
  /// Only the GET URL may leave this operation. No automatic retry.
  Future<Uri?> upload(Uint8List sealed, SlotPut put) async {
    if (_started) return null;
    _started = true;
    final length = sealed.length;
    final remaining = descriptor.expiresAtMs - nowMs();
    if (descriptor.providerId != 'xmpp' ||
        descriptor.groupId != null ||
        service.isEmpty ||
        service.length > 1024 ||
        service.contains(RegExp(r'[\x00-\x20\x7f]')) ||
        length != descriptor.length ||
        length > advertisedLimit ||
        remaining <= 0 ||
        _cancelled) {
      return null;
    }

    final window = ProviderCoordinator.plan(
      sealedBytes: length,
      remainingMs: remaining,
    );
    if (window == null) return null;
    final deadline = Timer(Duration(milliseconds: window.timeoutMs), cancel);
    try {
      if (!_active) return null;
      // Never reopen the source or read mutable caller bytes after a wait.
      final bytes = Uint8List.fromList(sealed).asUnmodifiableView();
      final actual = length <= ProviderDigest.inlineLimit
          ? ProviderDigest.name(bytes)
          : await ProviderDigest.onWorker(bytes);
      if (actual != descriptor.digest || !_active) return null;
      ProviderClaim? claim;
      if (_reservations case final reservations?) {
        _uncertain = true;
        claim = await Future.any<ProviderClaim?>([
          reservations.claim(
            descriptor,
            _stop.future,
            permitted: () => _active,
            scope: _scope,
          ),
          _stop.future.then((_) => null),
        ]);
        if (claim == null || !_active) return null;
      }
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
      final reply = await Future.any<XmppElement?>([
        request(iq),
        _stop.future.then((_) => null),
      ]);
      if (reply == null ||
          !_active ||
          reply.name != 'iq' ||
          reply.attr('type') != 'result' ||
          reply.attr('from')?.toLowerCase() != service.toLowerCase() ||
          (iq.attr('id') ?? '').isEmpty ||
          reply.attr('id') != iq.attr('id')) {
        return null;
      }

      if (reply.children.length != 1) return null;
      final slot = reply.all('slot', XmppNs.httpUpload).singleOrNull;
      if (slot == null || slot.children.length != 2) return null;
      final target = slot.all('put', XmppNs.httpUpload).singleOrNull;
      final source = slot.all('get', XmppNs.httpUpload).singleOrNull;
      final write = _endpoint(target);
      final read = _endpoint(source);
      if (target == null ||
          source == null ||
          write == null ||
          read == null ||
          target.children.length > 3 ||
          source.children.isNotEmpty) {
        return null;
      }
      final headers = <String, String>{};
      for (final header in target.children) {
        if (header.name != 'header' ||
            header.xmlns != XmppNs.httpUpload ||
            header.text.length > 4096 ||
            (header.attr('name')?.length ?? 0) > 16) {
          return null;
        }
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
      bool current() =>
          !_cancelled &&
          allowsOrigin(write.origin) &&
          allowsOrigin(read.origin) &&
          _active;

      if (!current()) return null;
      var pending = true;
      var granted = false;
      bool authorize() {
        if (!pending) return false;
        pending = false;
        return granted = current();
      }

      _uncertain = true;
      try {
        final accepted = await Future.any<bool>([
          put(
            write,
            Map.unmodifiable(headers),
            bytes,
            _stop.future,
            authorize,
          ).then((_) => true),
          _stop.future.then((_) => false),
        ]);
        if (!accepted || !granted || !current()) return null;
        if (claim != null) {
          final recorded = await Future.any([
            claim.acknowledge(permitted: current),
            _stop.future.then((_) => false),
          ]);
          if (!recorded || !current()) return null;
        }
        _uncertain = false;
        return read;
      } finally {
        pending = false;
      }
    } on StateError {
      // Stopping the owning XMPP session rejects pending IQs this way.
      return null;
    } on Exception {
      // Transport failures can contain slot URLs. Do not propagate them.
      return null;
    } finally {
      deadline.cancel();
      cancel();
    }
  }

  Uri? _endpoint(XmppElement? element) {
    final url = element?.attr('url') ?? '';
    if (url.length > 8192 || url.contains(RegExp(r'[\x00-\x20\x7f]'))) {
      return null;
    }
    final uri = Uri.tryParse(url);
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
