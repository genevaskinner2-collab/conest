import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'group_file_wire.dart';

/// A bounded protocol over an authenticated, encrypted binary channel.
///
/// [sendEncrypted] must encrypt the complete frame for [peer], and [receive]
/// must only be called after authenticating that peer and decrypting its frame.
/// [cancelAndDrain] must release and join underlying sends before returning;
/// TransportAdapter.cancel alone does not currently guarantee this on Iroh.
class GroupFileTransport {
  GroupFileTransport({
    required this.groupId,
    required this.eventId,
    required this.sendEncrypted,
    required this.cancelAndDrain,
    required this.authorized,
    this.sharingPermit,
    this.availablePieces,
    this.readPiece,
    this.timeout = const Duration(seconds: 30),
  }) {
    _wire = GroupFileWire(
      eventId: eventId,
      timeout: timeout,
      send: (peer, control) => _send(peer, control),
      cancel: cancelAndDrain,
    );
  }

  final String groupId;
  final String eventId;
  final Future<void> Function(String peer, String operationId, Uint8List frame)
  sendEncrypted;
  final Future<void> Function(String peer, String operationId) cancelAndDrain;
  final FutureOr<bool> Function(String peer) authorized;
  final bool Function() Function()? sharingPermit;
  final Future<Set<int>> Function(String peer)? availablePieces;
  final Future<Uint8List?> Function(String peer, int piece)? readPiece;
  final Duration timeout;
  static const int maxQueries = 4;
  late final GroupFileWire _wire;

  // The scheduler knows a provider's advertised routes, not which ones
  // carried a reply. Keep the actual route proof with the correlated bytes.
  final _ingress = Expando<bool Function()>();
  bool pieceAllowed(Uint8List bytes) => _ingress[bytes]?.call() ?? true;
  // Only an outgoing piece or a nonempty availability list needs a
  // sharing grant. Keep it local, scoped to this frame's send operation.
  final _replies = Expando<bool Function()>();
  bool Function()? replyPermit(Uint8List frame) => _replies[frame];
  final _queries = <String, _AvailabilityRequest>{};
  final _serving = <String>{};
  // Two recipients can each request a four-piece window at once. Queue
  // one window of control requests without reading more pieces into RAM.
  static const _window = 4;
  final _waiting = Queue<Completer<void>>();
  final _tasks = <Future<void>>{};
  final _sends = <String, String>{};
  final _random = Random.secure();
  bool _closed = false;
  Future<void>? _closing;
  Object _fetchTurn = Object();
  Object _availabilityTurn = Object();
  int _authorizingQueries = 0;

  Future<Uint8List> requestPiece(
    String peer,
    int index,
    int expectedLength,
  ) async {
    final turn = _fetchTurn;
    await _check(peer);
    if (!identical(turn, _fetchTurn)) {
      throw StateError('Group piece request retired.');
    }
    return _wire.requestPiece(peer, index, expectedLength);
  }

  void interruptPieces({String? peer}) {
    if (peer == null) _fetchTurn = Object();
    _wire.interrupt(peer: peer);
  }

  Future<Set<int>> queryAvailability(String peer) async {
    if (_authorizingQueries + _queries.length >= maxQueries) {
      throw StateError('Availability window is full.');
    }
    final turn = _availabilityTurn;
    _authorizingQueries++;
    try {
      await _check(peer);
    } finally {
      _authorizingQueries--;
    }
    if (!identical(turn, _availabilityTurn)) {
      throw StateError('Group file route changed.');
    }
    final id = List.generate(
      16,
      (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final query = _AvailabilityRequest(peer);
    _queries[id] = query;
    final result = query.result.future.timeout(timeout);
    // Handle the result before any asynchronous channel work can fail.
    unawaited(
      _send(peer, {
        'type': 'availability_request',
        'requestId': id,
      }).catchError((Object error, StackTrace stack) {
        if (!query.result.isCompleted) query.result.completeError(error, stack);
      }),
    );
    try {
      return await result;
    } finally {
      query.accepting = false;
      try {
        await cancelAndDrain(peer, id);
      } finally {
        _queries.remove(id);
        query.drained.complete();
      }
    }
  }

  /// Forget unanswered probes from a previous interface. Their existing
  /// finally blocks keep the slots until sends drain. Piece requests continue.
  bool interruptAvailability({String? peer}) {
    var interrupted = false;
    if (peer == null) {
      _availabilityTurn = Object();
      interrupted = _authorizingQueries != 0;
    }
    for (final query in _queries.values) {
      if (peer != null && query.peer != peer) continue;
      if (!query.accepting || query.result.isCompleted) continue;
      query.accepting = false;
      query.result.completeError(StateError('Group file route changed.'));
      interrupted = true;
    }
    return interrupted;
  }

  Future<void> _check(String peer) async {
    if (!await authorized(peer) || _closed) {
      throw StateError('Group file peer is unavailable or unauthorized.');
    }
  }

  Future<void> _send(
    String peer,
    Map<String, Object?> header, [
    Uint8List? bytes,
    bool Function()? sharing,
  ]) async {
    await _check(peer);
    if (sharing != null && !sharing()) {
      if (header['type'] == 'piece') {
        header = {...header, 'type': 'unavailable'};
        bytes = null;
      } else {
        header = {...header, 'pieces': const <int>[]};
      }
      sharing = null;
    }
    final id = header['requestId']! as String;
    final type = header['type'];
    if (type == 'availability_request') {
      final query = _queries[id];
      if (query == null || !query.accepting || query.result.isCompleted) return;
    }
    if (type == 'piece_request' && !_wire.pending(peer, id)) return;
    final metadata = utf8.encode(
      jsonEncode({
        ...header,
        'version': 1,
        'groupId': groupId,
        'eventId': eventId,
      }),
    );
    if (metadata.length > 8192 || (bytes?.length ?? 0) > 4 * 1024 * 1024) {
      throw const FormatException('Group file frame is too large.');
    }
    final frame = Uint8List(4 + metadata.length + (bytes?.length ?? 0));
    ByteData.sublistView(frame).setUint32(0, metadata.length);
    frame.setRange(4, 4 + metadata.length, metadata);
    if (bytes != null) frame.setRange(4 + metadata.length, frame.length, bytes);
    final key = '$peer:$id';
    // Outgoing queries own cancellation in their finally blocks. Only
    // provider replies need an explicit cancellation from close().
    final reply = type != 'availability_request' && type != 'piece_request';
    if (reply) _sends[key] = peer;
    if (sharing != null) _replies[frame] = sharing;
    try {
      await sendEncrypted(peer, id, frame);
    } finally {
      if (reply) _sends.remove(key);
    }
  }

  /// Returns false for malformed, unrelated, unauthorized, or stale frames.
  Future<bool> receive(
    String peer,
    Uint8List frame, {
    void Function(Uint8List)? tagPiece,
    bool Function()? ingressAllowed,
  }) async {
    final sharing = sharingPermit?.call();
    if (!await authorized(peer) ||
        ingressAllowed?.call() == false ||
        _closed ||
        frame.length < 4 ||
        frame.length > 4 * 1024 * 1024 + 8196) {
      return false;
    }
    try {
      final size = ByteData.sublistView(frame).getUint32(0);
      if (size > 8192 || size + 4 > frame.length) return false;
      final header = jsonDecode(
        utf8.decode(Uint8List.sublistView(frame, 4, size + 4)),
      );
      if (header is! Map<String, dynamic> ||
          header['version'] != 1 ||
          header['groupId'] != groupId ||
          header['eventId'] != eventId) {
        return false;
      }
      final id = header['requestId'];
      if (id is! String || !RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) {
        return false;
      }
      final bytes = Uint8List.sublistView(frame, size + 4);
      switch (header['type']) {
        case 'piece':
          final piece = header['piece'];
          return piece is int &&
              _wire.receive(
                peer: peer,
                attachmentEventId: eventId,
                requestId: id,
                piece: piece,
                bytes: bytes,
                tagPiece: (bytes) {
                  if (ingressAllowed != null) _ingress[bytes] = ingressAllowed;
                  tagPiece?.call(bytes);
                },
              );
        case 'unavailable':
          if (bytes.isNotEmpty) return false;
          return _wire.unavailable(peer: peer, requestId: id);
        case 'availability':
          final query = _queries[id];
          final pieces = header['pieces'];
          if (bytes.isNotEmpty ||
              query == null ||
              !query.accepting ||
              query.peer != peer ||
              query.result.isCompleted ||
              pieces is! List ||
              pieces.length > 512 ||
              pieces.any((p) => p is! int || p < 0 || p >= 512)) {
            return false;
          }
          query.result.complete(Set<int>.unmodifiable(pieces.cast<int>()));
          return true;
        case 'availability_request':
        case 'piece_request':
          if (bytes.isNotEmpty || _serving.length >= 2 * _window) return false;
          final piece = header['piece'];
          if (header['type'] == 'piece_request' &&
              (piece is! int || piece < 0 || piece >= 512)) {
            return false;
          }
          final key = '$peer:$id';
          if (!_serving.add(key)) return false;
          final task = _serveWhenReady(
            peer,
            id,
            header['type'] as String,
            piece is int ? piece : null,
            sharing,
          );
          _tasks.add(task);
          try {
            await task;
          } finally {
            _tasks.remove(task);
            _serving.remove(key);
            if (_waiting.isNotEmpty) _waiting.removeFirst().complete();
          }
          return true;
        default:
          return false;
      }
    } on FormatException {
      return false;
    }
  }

  Future<void> _serveWhenReady(
    String peer,
    String id,
    String type,
    int? piece,
    bool Function()? sharing,
  ) async {
    if (_serving.length > _window) {
      final ready = Completer<void>();
      _waiting.add(ready);
      await ready.future;
      if (_closed || !await authorized(peer) || _closed) return;
    }
    if (type == 'availability_request') {
      final pieces = sharing?.call() == false
          ? <int>{}
          : await availablePieces?.call(peer) ?? <int>{};
      if (pieces.length > 512 || pieces.any((p) => p < 0 || p >= 512)) {
        throw StateError('Invalid local piece availability.');
      }
      if (!await authorized(peer) || _closed) return;
      await _send(
        peer,
        {
          'type': 'availability',
          'requestId': id,
          'pieces': pieces.toList()..sort(),
        },
        null,
        pieces.isEmpty ? null : sharing,
      );
    } else {
      final bytes = sharing?.call() == false
          ? null
          : await readPiece?.call(peer, piece!);
      if (!await authorized(peer) || _closed) return;
      await _send(
        peer,
        {
          'type': bytes == null ? 'unavailable' : 'piece',
          'requestId': id,
          'piece': piece,
        },
        bytes,
        bytes == null ? null : sharing,
      );
    }
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    final wire = _wire.close();
    for (final query in _queries.values) {
      if (!query.result.isCompleted) {
        query.result.completeError(StateError('Group file connection closed.'));
      }
    }
    await Future.wait([
      wire,
      for (final query in _queries.values) query.drained.future,
      for (final entry in _sends.entries.toList())
        cancelAndDrain(
          entry.value,
          entry.key.substring(entry.value.length + 1),
        ),
      // The receiver reports each answer's own failure.
      for (final task in _tasks.toList()) task.catchError((Object _) {}),
    ]);
  }
}

class _AvailabilityRequest {
  _AvailabilityRequest(this.peer);
  final String peer;
  final result = Completer<Set<int>>();
  final drained = Completer<void>();
  bool accepting = true;
}
