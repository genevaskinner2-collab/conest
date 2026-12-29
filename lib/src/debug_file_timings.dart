import 'dart:collection';
import 'dart:typed_data';

typedef _Confirmation = ({int ms, String? ackIngress});

/// Bounded, run-local observations used only by the debug file reports.
class DebugFileTimings {
  static const int maxMessages = 128;
  static const int maxRecipientsPerMessage = 32;
  static const int maxPiecesPerMessage = 512;

  bool _capturing = false;
  final LinkedHashMap<String, int> _completionMs = LinkedHashMap();
  final LinkedHashMap<String, LinkedHashMap<String, _Confirmation>>
  _confirmationsMs = LinkedHashMap();
  final _shared = <String, Set<String>>{};
  final _pieces = <String, Map<int, String?>>{};
  Expando<String>? _paths;

  bool get capturing => _capturing;

  void begin() {
    clear();
    _capturing = true;
    _paths = Expando<String>();
  }

  void end() => _capturing = false;

  void clear() {
    _capturing = false;
    _completionMs.clear();
    _confirmationsMs.clear();
    _shared.clear();
    _pieces.clear();
    _paths = null;
  }

  int? completionMs(String messageId) => _completionMs[messageId];

  List<int> confirmationMs(String messageId) => List<int>.unmodifiable(
    _confirmationsMs[messageId]?.values.map((entry) => entry.ms) ??
        const <int>[],
  );

  /// Tie the route to this exact request's returned buffer, without keeping
  /// the buffer alive. A rejected or losing hedge never commits its tag.
  void Function(Uint8List)? tagPiece(String? route) {
    final paths = _paths;
    if (!_capturing || paths == null || route == null) return null;
    return (bytes) => paths[bytes] = route;
  }

  /// Use the exact buffers selected for reassembly. A replaced part, a
  /// previous capture or a missing ingress cannot supply another part's tag.
  void Function(Uint8List)? tagAssembledPiece(Iterable<Uint8List> parts) {
    final paths = _paths;
    if (!_capturing || paths == null) return null;
    String? route;
    for (final part in parts) {
      final path = paths[part];
      if (path == null || (route != null && route != path)) return null;
      route = path;
    }
    return tagPiece(route);
  }

  void verifiedPiece(String id, int index, Uint8List bytes) {
    if (!_capturing ||
        index < 0 ||
        index >= maxPiecesPerMessage ||
        _completionMs.containsKey(id)) {
      return;
    }
    if (!_pieces.containsKey(id) && _pieces.length >= maxMessages) {
      _pieces.remove(_pieces.keys.first);
    }
    (_pieces[id] ??= {})[index] = _paths?[bytes];
  }

  /// A single file route is provable only with full, uniform coverage.
  String? verifiedRoute(String id, int count) {
    final pieces = _pieces[id];
    if (pieces == null ||
        pieces.length != count ||
        !_completionMs.containsKey(id)) {
      return null;
    }
    final route = pieces[0];
    if (route == null) return null;
    for (var index = 1; index < count; index++) {
      if (pieces[index] != route) return null;
    }
    return route;
  }

  /// Only files published during this capture and their original audience.
  void shared(String id, Iterable<String> recipients) {
    if (!_capturing || _shared.containsKey(id)) return;
    if (_shared.length >= maxMessages) _shared.remove(_shared.keys.first);
    _shared[id] = recipients.take(maxRecipientsPerMessage).toSet();
  }

  void groupAcknowledged(String id, String peer, int ms, String? ackIngress) {
    if (!_capturing || _shared[id]?.remove(peer) != true) return;
    recordConfirmation(id, peer, ms, ackIngress: ackIngress);
  }

  /// Only a live captured audience can hold the debug runner open.
  bool groupPending(String id) => _capturing && _shared[id]?.isNotEmpty == true;

  Map<String, Object> groupConfirmations(String id) => {
    for (final entry
        in _confirmationsMs[id]?.entries ??
            const <MapEntry<String, _Confirmation>>[])
      entry.key: {
        'senderReceiptMs': entry.value.ms,
        'ackIngress': ?entry.value.ackIngress,
      },
  };

  void recordCompletion(String messageId, int? elapsedMs) {
    if (!_capturing ||
        elapsedMs == null ||
        _completionMs.containsKey(messageId)) {
      return;
    }
    if (_completionMs.length >= maxMessages) {
      final oldest = _completionMs.keys.first;
      _completionMs.remove(oldest);
      _pieces.remove(oldest);
    }
    _completionMs[messageId] = elapsedMs;
  }

  void recordConfirmation(
    String messageId,
    String recipientDeviceId,
    int? elapsedMs, {
    String? ackIngress,
  }) {
    if (!_capturing || elapsedMs == null) return;
    if (!_confirmationsMs.containsKey(messageId) &&
        _confirmationsMs.length >= maxMessages) {
      _confirmationsMs.remove(_confirmationsMs.keys.first);
    }
    final recipients = _confirmationsMs.putIfAbsent(
      messageId,
      LinkedHashMap<String, _Confirmation>.new,
    );
    if (recipients.containsKey(recipientDeviceId) ||
        recipients.length >= maxRecipientsPerMessage) {
      return;
    }
    recipients[recipientDeviceId] = (ms: elapsedMs, ackIngress: ackIngress);
  }
}
