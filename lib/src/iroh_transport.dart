import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'transport.dart';
import 'transport_models.dart';

const List<int> _irohAttachmentRangeMagic = <int>[0x43, 0x49, 0x32, 0x00];
const int _irohAttachmentRangeHeaderBytes = 4 + 1 + 2 + 8 + 4 + 32;
const int _maxIrohAttachmentRangeBytes = 5 * 1024 * 1024;
// Signed direct hints can become unusable immediately after a network
// handoff. Do not let one such hint consume the whole route deadline before
// endpoint discovery gets a chance to select a current direct or relay path.
const Duration _irohDirectHintAttemptTimeout = Duration(seconds: 12);

class IrohAttachmentRangeFrame {
  const IrohAttachmentRangeFrame({
    required this.attachmentId,
    required this.offset,
    required this.bytes,
    required this.sha256,
  });

  final String attachmentId;
  final int offset;
  final Uint8List bytes;
  final Uint8List sha256;
}

/// Returns `null` for an ordinary Conest JSON envelope and throws for a frame
/// that claims to be a binary attachment range but is malformed.
IrohAttachmentRangeFrame? decodeIrohAttachmentRangeFrame(Uint8List frame) {
  if (frame.length < 4 ||
      frame[0] != _irohAttachmentRangeMagic[0] ||
      frame[1] != _irohAttachmentRangeMagic[1] ||
      frame[2] != _irohAttachmentRangeMagic[2] ||
      frame[3] != _irohAttachmentRangeMagic[3]) {
    return null;
  }
  if (frame.length < _irohAttachmentRangeHeaderBytes ||
      frame.length > _maxIrohAttachmentRangeBytes) {
    throw const FormatException('Invalid Iroh attachment range length.');
  }
  final data = ByteData.sublistView(frame);
  if (data.getUint8(4) != 1) {
    throw const FormatException('Unsupported Iroh attachment range version.');
  }
  final idLength = data.getUint16(5, Endian.big);
  final offset = data.getUint64(7, Endian.big);
  final bytesLength = data.getUint32(15, Endian.big);
  final expectedLength =
      _irohAttachmentRangeHeaderBytes + idLength + bytesLength;
  if (idLength <= 0 ||
      idLength > 160 ||
      bytesLength <= 0 ||
      expectedLength != frame.length) {
    throw const FormatException('Invalid Iroh attachment range geometry.');
  }
  final idStart = _irohAttachmentRangeHeaderBytes;
  final attachmentId = utf8.decode(
    Uint8List.sublistView(frame, idStart, idStart + idLength),
  );
  if (attachmentId.isEmpty ||
      RegExp(r'[\x00-\x1f\x7f]').hasMatch(attachmentId)) {
    throw const FormatException('Invalid Iroh attachment range identifier.');
  }
  return IrohAttachmentRangeFrame(
    attachmentId: attachmentId,
    offset: offset,
    // Keep the worker's digest independent of the full binary range.
    sha256: frame.sublist(19, 51),
    bytes: Uint8List.sublistView(frame, idStart + idLength),
  );
}

Uint8List _encodeIrohAttachmentRangeFrame(AttachmentRange range) {
  final id = utf8.encode(range.attachmentId);
  final hash = base64Decode(range.sha256Base64);
  final totalLength =
      _irohAttachmentRangeHeaderBytes + id.length + range.bytes.length;
  if (id.isEmpty ||
      id.length > 160 ||
      range.offset < 0 ||
      range.bytes.isEmpty ||
      hash.length != 32 ||
      totalLength > _maxIrohAttachmentRangeBytes) {
    throw const FormatException('Invalid Iroh attachment range.');
  }
  final frame = Uint8List(totalLength);
  frame.setRange(0, 4, _irohAttachmentRangeMagic);
  final data = ByteData.sublistView(frame);
  data.setUint8(4, 1);
  data.setUint16(5, id.length, Endian.big);
  data.setUint64(7, range.offset, Endian.big);
  data.setUint32(15, range.bytes.length, Endian.big);
  frame.setRange(19, 51, hash);
  frame.setRange(51, 51 + id.length, id);
  frame.setRange(51 + id.length, totalLength, range.bytes);
  return frame;
}

class IrohBridgeStatus {
  const IrohBridgeStatus({
    required this.endpointId,
    required this.directAddresses,
    required this.relayEnabled,
    this.relayUrl,
  });

  final String endpointId;
  final List<String> directAddresses;
  final String? relayUrl;
  final bool relayEnabled;
}

class IrohBridgeReceipt {
  const IrohBridgeReceipt({
    required this.endpointId,
    required this.relayed,
    required this.accepted,
  });

  final String endpointId;
  final bool relayed;
  final bool accepted;
}

class IrohBridgeInbound {
  const IrohBridgeInbound({
    required this.senderEndpointId,
    required this.bytes,
    required this.relayed,
  });

  final String senderEndpointId;
  final Uint8List bytes;
  final bool relayed;
}

class IrohBridgeDatagram {
  const IrohBridgeDatagram({
    required this.senderEndpointId,
    required this.bytes,
    required this.relayed,
  });

  final String senderEndpointId;
  final Uint8List bytes;
  final bool relayed;
}

class IrohMediaDatagram {
  const IrohMediaDatagram({
    required this.senderEndpointId,
    required this.bytes,
    required this.path,
    required this.receivedAt,
  });

  final String senderEndpointId;
  final Uint8List bytes;
  final TransportPathKind path;
  final DateTime receivedAt;
}

/// Narrow seam around generated flutter_rust_bridge bindings. Keeping this
/// interface hand-written makes routing and identity tests deterministic and
/// isolates generated-code churn from the rest of the application.
abstract interface class NativeIrohBridge {
  Future<IrohBridgeStatus> start({
    required Uint8List secretKeySeed,
    required bool relayEnabled,
    required List<String> relayUrls,
  });
  Future<IrohBridgeReceipt> sendEnvelope({
    required String remoteEndpointId,
    required Uint8List bytes,
    required bool allowRelay,
    List<String> directAddresses = const <String>[],
  });
  Stream<IrohBridgeInbound> get inbound;
  Future<void> close();
}

/// Optional media extension. Existing bridges remain valid for messaging and
/// attachments; native builds that expose Iroh datagrams can opt in without
/// changing the reliable envelope contract.
/// A bridge that can tell Iroh the network changed. Older native builds
/// lack it; the adapter then only forgets its own dial failures.
abstract interface class NativeIrohNetworkAware {
  Future<void> networkChanged();
}

/// A bridge whose polling of the native endpoint can be kept quick (a call
/// is on: media may arrive any moment) instead of slowing down when idle.
abstract interface class IrohPollHold {
  set holdActive(bool value);
}

abstract interface class NativeIrohDatagramBridge implements NativeIrohBridge {
  Future<IrohBridgeReceipt> sendDatagram({
    required String remoteEndpointId,
    required Uint8List bytes,
    required bool allowRelay,
  });
  Stream<IrohBridgeDatagram> get datagrams;
}

abstract interface class IrohCallMediaAdapter implements TransportAdapter {
  Stream<IrohMediaDatagram> get inboundCallDatagrams;
  Future<DeliveryReceipt> sendCallDatagram({
    required TransportPeer peer,
    required Uint8List bytes,
    bool Function()? stillWanted,
  });
}

class IrohTransportAdapter implements IrohCallMediaAdapter {
  IrohTransportAdapter({
    required NativeIrohBridge bridge,
    required Uint8List secretKeySeed,
    required bool relayEnabled,
    this.relayUrls = const [],
    this.expectedEndpointId,
    DateTime Function()? now,
  }) : _bridge = bridge,
       _now = now ?? DateTime.now,
       _secretKeySeed = Uint8List.fromList(secretKeySeed),
       _relayEnabled = relayEnabled;

  final NativeIrohBridge _bridge;
  final DateTime Function() _now;

  /// Keeps the bridge polling quickly while a call is on.
  void holdFastPolling(bool hold) {
    if (_bridge case final IrohPollHold bridge) bridge.holdActive = hold;
  }

  final Uint8List _secretKeySeed;
  final bool _relayEnabled;
  final List<String> relayUrls;
  final String? expectedEndpointId;
  final StreamController<RouteCandidate> _pathChanges =
      StreamController<RouteCandidate>.broadcast();
  final StreamController<TransportInboundEnvelope> _inbound =
      StreamController<TransportInboundEnvelope>.broadcast();
  final StreamController<IrohMediaDatagram> _callDatagrams =
      StreamController<IrohMediaDatagram>.broadcast();
  StreamSubscription<IrohBridgeInbound>? _inboundSubscription;
  StreamSubscription<IrohBridgeDatagram>? _datagramSubscription;
  IrohBridgeStatus? _status;
  Object _lifetime = Object();
  Object _interface = Object();
  Future<void>? _starting;
  Future<void>? _stopping;
  Completer<void>? _refresh;
  static const _maxPaths = 512;
  static const _freshFor = Duration(minutes: 10);
  final _lastPathByEndpoint = <String, (TransportPathKind, DateTime)>{};

  void _remember(String endpoint, TransportPathKind path, DateTime at) {
    _lastPathByEndpoint.remove(endpoint);
    _lastPathByEndpoint[endpoint] = (path, at);
    if (_lastPathByEndpoint.length > _maxPaths) {
      _lastPathByEndpoint.remove(_lastPathByEndpoint.keys.first);
    }
  }

  TransportPathKind? _lastPath(String endpoint) {
    final last = _lastPathByEndpoint[endpoint];
    if (last == null) return null;
    final age = _now().difference(last.$2);
    if (!age.isNegative && age <= _freshFor) return last.$1;
    _lastPathByEndpoint.remove(endpoint);
    return null;
  }

  /// Invalidate route hints immediately. A burst while native is busy
  /// requires just one catch-up call on the latest interface.
  Future<void> networkChanged() {
    _interface = Object();
    _lastPathByEndpoint.clear();
    final current = _refresh;
    if (current != null) return current.future;
    if (_stopping != null || (_status == null && _starting == null)) {
      return Future.value();
    }
    if (_bridge case final NativeIrohNetworkAware aware) {
      final done = _refresh = Completer<void>();
      unawaited(_refreshRoutes(aware, done));
      return done.future;
    }
    return Future.value();
  }

  /// Link callbacks don't wait for a native refresh. Share its completion
  /// handler as well, even when both OS event sources report a transition.
  void noteNetworkChange(void Function(Object error) onError) {
    final joining = _refresh != null;
    final pending = networkChanged();
    if (!joining) unawaited(pending.catchError(onError));
  }

  Future<void> _refreshRoutes(
    NativeIrohNetworkAware bridge,
    Completer<void> done,
  ) async {
    try {
      if (_status == null) await _starting;
      while (identical(_refresh, done) && _status != null) {
        final turn = _interface;
        try {
          await bridge.networkChanged();
        } catch (_) {
          if (identical(turn, _interface)) rethrow;
        }
        if (identical(turn, _interface)) break;
      }
    } catch (error, stack) {
      if (identical(_refresh, done)) done.completeError(error, stack);
    } finally {
      if (identical(_refresh, done)) {
        _refresh = null;
        if (!done.isCompleted) done.complete();
      }
    }
  }

  IrohBridgeStatus? get status => _status;

  bool _relayPermitted(TransportPeer peer) =>
      _relayEnabled && _status?.relayEnabled == true && peer.allowRelay;

  @override
  TransportKind get kind => TransportKind.iroh;

  @override
  TransportCapabilities get capabilities => const TransportCapabilities(
    requiresPeerOnline: true,
    supportsStoreForward: false,
    duplex: true,
    requiresUserAction: false,
    supportsAttachmentStreaming: true,
    reportsPath: true,
  );

  @override
  Stream<RouteCandidate> get pathChanges => _pathChanges.stream;

  @override
  Stream<TransportInboundEnvelope> get inboundEnvelopes => _inbound.stream;

  @override
  Stream<IrohMediaDatagram> get inboundCallDatagrams => _callDatagrams.stream;

  @override
  Future<void> start() {
    final closing = _stopping;
    final turn = _lifetime;
    if (closing != null) {
      return closing.then((_) async {
        if (identical(_lifetime, turn)) await start();
      });
    }
    if (_status != null) return Future.value();
    return _starting ??= _open(turn).whenComplete(() => _starting = null);
  }

  Future<void> _open(Object turn) async {
    final status = await _bridge.start(
      secretKeySeed: _secretKeySeed,
      relayEnabled: _relayEnabled,
      relayUrls: relayUrls,
    );
    if (!identical(_lifetime, turn)) {
      await _bridge.close();
      return;
    }
    if (expectedEndpointId != null && status.endpointId != expectedEndpointId) {
      await _bridge.close();
      throw StateError(
        'Native Iroh endpoint identity does not match the pinned installation key.',
      );
    }
    try {
      _listen(turn);
    } catch (_) {
      await _releaseBridge();
      rethrow;
    }
    if (!identical(_lifetime, turn)) {
      await _releaseBridge();
      return;
    }
    _status = status;
  }

  void _listen(Object turn) {
    _inboundSubscription = _bridge.inbound.listen((event) {
      if (!identical(_lifetime, turn)) return;
      final path = event.relayed
          ? TransportPathKind.relayed
          : TransportPathKind.direct;
      final now = _now().toUtc();
      _remember(event.senderEndpointId, path, now);
      _inbound.add(
        TransportInboundEnvelope(
          transport: TransportKind.iroh,
          path: path,
          senderTransportIdentity: event.senderEndpointId,
          bytes: event.bytes,
          receivedAt: now,
        ),
      );
    }, onError: (Object error, StackTrace stack) {
      if (identical(_lifetime, turn)) _inbound.addError(error, stack);
    });
    if (_bridge case final NativeIrohDatagramBridge datagramBridge) {
      _datagramSubscription = datagramBridge.datagrams.listen((event) {
        if (!identical(_lifetime, turn)) return;
        _callDatagrams.add(
          IrohMediaDatagram(
            senderEndpointId: event.senderEndpointId,
            bytes: event.bytes,
            path: event.relayed
                ? TransportPathKind.relayed
                : TransportPathKind.direct,
            receivedAt: _now().toUtc(),
          ),
        );
      }, onError: (Object error, StackTrace stack) {
        if (identical(_lifetime, turn)) _callDatagrams.addError(error, stack);
      });
    }
  }

  @override
  Future<void> stop() {
    _lifetime = Object();
    final closing = _stopping;
    if (closing != null) return closing;
    _interface = Object();
    _lastPathByEndpoint.clear();
    final refresh = _refresh;
    _refresh = null;
    refresh?.complete();
    final active = _status != null;
    _status = null;
    _datagramTail = Future<void>.value();
    _datagramsQueued = 0;
    return _stopping ??= _close(active).whenComplete(() => _stopping = null);
  }

  Future<void> _close(bool active) async {
    // An interrupted startup closes its own native handle before a
    // subsequent start can use the bridge again.
    await _starting?.catchError((Object _) {});
    if (active) await _releaseBridge();
  }

  Future<void> _releaseBridge() async {
    final inbound = _inboundSubscription;
    final datagrams = _datagramSubscription;
    _inboundSubscription = null;
    _datagramSubscription = null;
    try {
      await Future.wait([
        if (inbound != null) inbound.cancel(),
        if (datagrams != null) datagrams.cancel(),
      ]);
    } finally {
      await _bridge.close();
    }
  }

  Future<void> _datagramTail = Future<void>.value();
  int _datagramsQueued = 0;
  static const int _maxQueuedDatagrams = 16;

  /// The native media worker takes one datagram at a time and refuses an
  /// overlapping one. A group call sends one frame to every member in the
  /// same instant, so without this queue every member after the first lost
  /// every frame. At most [_maxQueuedDatagrams] wait; the rest are dropped.
  Future<T> _serializeDatagram<T>(
    Future<T> Function() job,
    bool Function()? stillWanted,
  ) {
    final session = _lifetime;
    final network = _interface;
    if (_datagramsQueued >= _maxQueuedDatagrams) {
      return Future<T>.error(StateError('Iroh media sends backed up.'));
    }
    _datagramsQueued++;
    final queuedAt = Stopwatch()..start();
    bool current() =>
        identical(session, _lifetime) && identical(network, _interface);
    final result = _datagramTail
        .then((_) {
          // A mute or hangup can overtake a packet waiting its turn.
          // The caller's guard can itself retire the current interface.
          if (!current() ||
              (stillWanted != null && (!stillWanted() || !current()))) {
            throw const TransportSendCancelled('Call frame retired.');
          }
          // Late audio is worse than lost audio.
          if (queuedAt.elapsed > maxDatagramQueueWait) {
            throw StateError('expired frame');
          }
          return job();
        })
        .whenComplete(() {
          if (identical(session, _lifetime)) _datagramsQueued--;
        });
    _datagramTail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  /// How long a call datagram may wait for the media worker before it is
  /// dropped unsent.
  static const Duration maxDatagramQueueWait = Duration(milliseconds: 50);

  @override
  Future<DeliveryReceipt> sendCallDatagram({
    required TransportPeer peer,
    required Uint8List bytes,
    bool Function()? stillWanted,
  }) => _serializeDatagram(
    () => _sendCallDatagramNow(peer, bytes),
    stillWanted,
  );

  Future<DeliveryReceipt> _sendCallDatagramNow(
    TransportPeer peer,
    Uint8List bytes,
  ) async {
    final endpoint = peer.transportIdentity;
    final bridge = _bridge;
    if (_status == null ||
        endpoint == null ||
        endpoint.isEmpty ||
        !peer.identityPinned) {
      throw StateError('Iroh call requires the pinned endpoint identity.');
    }
    if (bridge is! NativeIrohDatagramBridge) {
      throw StateError('Native Iroh datagrams are unavailable.');
    }
    final turn = _interface;
    final allowRelay = _relayPermitted(peer);
    final receipt = await bridge.sendDatagram(
      remoteEndpointId: endpoint,
      bytes: bytes,
      allowRelay: allowRelay,
    );
    if (receipt.endpointId != endpoint) {
      throw StateError('Iroh endpoint identity changed during call media.');
    }
    final path = receipt.relayed
        ? TransportPathKind.relayed
        : TransportPathKind.direct;
    if (receipt.relayed && !allowRelay) {
      throw StateError('Iroh call relay fallback is disabled.');
    }
    final candidate = RouteCandidate(
      transport: TransportKind.iroh,
      path: path,
      routeId: 'iroh:$endpoint',
      label: path == TransportPathKind.relayed ? 'Iroh relay' : 'Direct online',
      trust: TransportTrustState.pinnedTransport,
      detail: endpoint,
    );
    final now = _now().toUtc();
    if (receipt.accepted && identical(turn, _interface)) {
      _remember(endpoint, path, now);
      _pathChanges.add(candidate);
    }
    return DeliveryReceipt(
      state: receipt.accepted
          ? DeliveryReceiptState.deliveredToPeer
          : DeliveryReceiptState.failed,
      route: candidate,
      at: now,
      detail: 'Unreliable Iroh media datagram queued.',
    );
  }

  @override
  Future<List<RouteCandidate>> discoverRoutes(TransportPeer peer) async {
    if (_status == null ||
        !peer.identityPinned ||
        peer.transportIdentity?.isNotEmpty != true) {
      return const [];
    }
    final endpoint = peer.transportIdentity!;
    // A previous relay receipt is a hint, not proof that a direct route is
    // unavailable now. Let native policy enforce direct-only sends so a peer
    // can recover after LAN/NAT changes or after relay use is switched off.
    final lastPath = !_relayPermitted(peer)
        ? TransportPathKind.direct
        : _lastPath(endpoint) ?? TransportPathKind.direct;
    return [
      RouteCandidate(
        transport: TransportKind.iroh,
        path: lastPath,
        routeId: 'iroh:$endpoint',
        label: lastPath == TransportPathKind.relayed
            ? 'Iroh relay'
            : 'Direct online',
        trust: TransportTrustState.pinnedTransport,
        detail: endpoint,
      ),
    ];
  }

  @override
  Future<DeliveryReceipt> sendEnvelope({
    required TransportPeer peer,
    required RouteCandidate route,
    required TransportEnvelope envelope,
    bool Function()? mayRetry,
  }) async {
    final endpoint = peer.transportIdentity;
    if (!peer.identityPinned || endpoint == null || endpoint.isEmpty) {
      throw StateError('Iroh transport identity is not pinned.');
    }
    final session = _lifetime;
    final hintTurn = _interface;
    void active() {
      if (_status == null || !identical(session, _lifetime)) {
        throw const TransportSendCancelled('Iroh endpoint retired.');
      }
    }

    active();
    // Both attempts and their receipt belong to this endpoint. A later
    // endpoint may have different relay settings when a receipt arrives.
    final allowRelay = _relayPermitted(peer);
    IrohBridgeReceipt result;
    // No wait for a turn here: sealed (if it is not yet) right before the
    // send.
    final wire = await envelope.sealedBytes();
    active();
    envelope.beforeHandoff?.call();
    active();
    var turn = _interface;
    try {
      final hints = identical(turn, hintTurn)
          ? peer.directAddresses
          : const <String>[];
      final hintedAttempt = _bridge.sendEnvelope(
        remoteEndpointId: endpoint,
        bytes: wire,
        allowRelay: allowRelay,
        directAddresses: hints,
      );
      result = await (hints.isEmpty
          ? hintedAttempt
          : hintedAttempt.timeout(_irohDirectHintAttemptTimeout));
    } on TransportSendCancelled {
      rethrow;
    } catch (error) {
      active();
      if (mayRetry != null && !mayRetry()) rethrow;
      // The first attempt may have waited for its full deadline. Use
      // the envelope's existing cache to refresh a replaced seal only.
      final retry = envelope.seal == null ? wire : await envelope.sealedBytes();
      active();
      envelope.beforeHandoff?.call();
      active();
      turn = _interface;
      // A network handoff can leave signed direct hints stale, and endpoint
      // discovery itself can briefly race a relay/NAT update. Retry once
      // without hints so built-in discovery/relay fallback can select the
      // current path even when the first attempt had no hints. Envelope IDs
      // and attachment offsets are idempotent, so a late first attempt cannot
      // duplicate user-visible data.
      try {
        result = await _bridge.sendEnvelope(
          remoteEndpointId: endpoint,
          bytes: retry,
          allowRelay: allowRelay,
          directAddresses: const <String>[],
        );
      } on TransportSendCancelled {
        rethrow;
      } catch (_) {
        active();
        Error.throwWithStackTrace(error, StackTrace.current);
      }
    }
    if (result.endpointId != endpoint) {
      throw StateError('Iroh peer identity changed during delivery.');
    }
    final path = result.relayed
        ? TransportPathKind.relayed
        : TransportPathKind.direct;
    if (result.relayed && !allowRelay) {
      throw StateError('Iroh relay use is disabled for this contact.');
    }
    final actualRoute = RouteCandidate(
      transport: TransportKind.iroh,
      path: path,
      routeId: 'iroh:$endpoint',
      label: path == TransportPathKind.relayed ? 'Iroh relay' : 'Direct online',
      trust: TransportTrustState.pinnedTransport,
      detail: endpoint,
    );
    // A verified handoff can finish after a replacement. Preserve its
    // receipt without publishing an obsolete path on the new interface.
    final now = _now().toUtc();
    if (result.accepted && identical(turn, _interface)) {
      _remember(endpoint, path, now);
      _pathChanges.add(actualRoute);
    }
    return DeliveryReceipt(
      state: result.accepted
          ? DeliveryReceiptState.deliveredToPeer
          : DeliveryReceiptState.failed,
      route: actualRoute,
      at: now,
      detail: result.accepted ? 'Peer acknowledged Iroh stream.' : 'Rejected.',
    );
  }

  @override
  Future<DeliveryReceipt> sendAttachmentRange({
    required TransportPeer peer,
    required RouteCandidate route,
    required AttachmentRange range,
  }) {
    final operation = TransportEnvelope(
      id: '${range.attachmentId}:${range.offset}',
      beforeHandoff: range.beforeHandoff,
      recipientDeviceId: peer.deviceId,
      bytes: _encodeIrohAttachmentRangeFrame(range),
      createdAt: DateTime.now().toUtc(),
    );
    return sendEnvelope(
      peer: peer,
      route: route,
      envelope: operation,
      mayRetry: range.mayRetry,
    );
  }

  @override
  Future<void> cancel(String operationId) async {
    // QUIC stream cancellation is scoped to an in-flight generated bridge
    // call. The controller stops issuing ranges; already-acknowledged ranges
    // remain valid and resume safely on another transport.
  }
}
