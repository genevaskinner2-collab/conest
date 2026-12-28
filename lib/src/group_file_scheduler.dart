import 'dart:typed_data';

import 'group_file_manifest.dart';
import 'group_schedule_core.dart';

/// Scheduling only: callers supply authenticated, currently authorized peers
/// and recheck transport/storage policy before dispatching each reservation.
class GroupFileScheduler {
  GroupFileScheduler(
    this.manifest, {
    this.minHedgeDelay = const Duration(seconds: 3),
    this.maxHedgeShare = 0.2,
    this.maxHedgesInFlight = 2,
    this.useNativePlanner = true,
  });
  final GroupFileManifest manifest;
  final bool useNativePlanner;

  /// A piece that is late may also be asked of a second provider, but not
  /// sooner than this, and only within a share of the bytes already fetched.
  final Duration minHedgeDelay;
  final double maxHedgeShare;
  final int maxHedgesInFlight;
  final _providers = <String, _Provider>{};
  final _requests = <int, GroupPieceRequest>{};
  final _hedges = <int, GroupPieceRequest>{};
  int _deliveredBytes = 0;
  int _hedgedBytes = 0;

  /// Speeds assumed until a provider has delivered a piece: a provider on
  /// the local network is expected to be faster than one over the internet.
  static const double _lanPriorBytesPerSecond = 8 * 1024 * 1024;
  static const double _netPriorBytesPerSecond = 1024 * 1024;
  final _verified = <int>{};
  int _verifiedBytes = 0;
  final _blockedRequests = <(String, int), DateTime>{};
  int _generation = 0;

  static const Duration _failedPieceCooldown = Duration(seconds: 30);

  int get verifiedBytes => _verifiedBytes;
  bool isVerified(int piece) => _verified.contains(piece);
  bool get complete => _verified.length == manifest.pieceHashes.length;
  Set<int> get verifiedPieces => Set.unmodifiable(_verified);

  /// Drop runtime availability after a deliberate local cache eviction. The
  /// signed manifest remains owned by the session and can be downloaded again.
  void reset({bool keepProviders = false}) {
    if (!keepProviders) _providers.clear();
    _requests.clear();
    _hedges.clear();
    _verified.clear();
    _verifiedBytes = 0;
    _blockedRequests.clear();
    _deliveredBytes = 0;
    _hedgedBytes = 0;
    _generation++;
  }

  bool stillAllowed(
    GroupPieceRequest request,
    bool Function(String peer, bool lan) allowed,
  ) {
    final provider = _providers[request.peer];
    return _isCurrent(request) &&
        provider != null &&
        allowed(request.peer, provider.lan);
  }

  void updateProvider(String peer, Iterable<int> pieces, {required bool lan}) {
    final available = pieces.toSet();
    for (final piece in available) {
      manifest.lengthOf(piece);
    }
    final before = _providers[peer];
    _providers[peer] = _Provider(available, lan)
      ..bytesPerSecond = before?.bytesPerSecond
      ..samples = before?.samples ?? 0;
    // A fresh authenticated availability response means the peer is back;
    // do not keep a transient piece failure quarantined across rediscovery.
    _blockedRequests.removeWhere((key, _) => key.$1 == peer);
    _dropRequests(
      (request) => request.peer == peer && !available.contains(request.piece),
    );
  }

  void removeProvider(String peer) {
    _providers.remove(peer);
    _dropRequests((request) => request.peer == peer);
    _blockedRequests.removeWhere((key, _) => key.$1 == peer);
  }

  /// Reserve at most four pieces / 16 MiB, using at most three providers.
  /// Offline or disallowed providers do not make a piece appear available.
  List<GroupPieceRequest> reserve(
    DateTime now, {
    required bool Function(String peer, bool lan) allowed,
    Duration timeout = const Duration(seconds: 15),
    int window = 4,
  }) {
    _blockedRequests.removeWhere((_, until) => !now.isBefore(until));
    final stalled = [
      ..._requests.values,
      ..._hedges.values,
    ].where((r) => !now.isBefore(r.deadline)).toList();
    for (final request in stalled) {
      _end(request);
      _block(request.peer, request.piece, now);
    }
    // Eligibility depends on the peer and route, not on the piece. Take one
    // snapshot for this synchronous reservation only. The download checks
    // live policy again before fetching and before storing each piece.
    final eligible = {
      for (final entry in _providers.entries)
        if (entry.value.pieces.isNotEmpty &&
            allowed(entry.key, entry.value.lan))
          entry.key: entry.value,
    };
    _dropRequests((r) => !eligible.containsKey(r.peer));
    final result = <GroupPieceRequest>[];
    final slots = window.clamp(0, 4) - _requests.length;
    if (slots <= 0 || eligible.isEmpty || complete) return result;
    void issue(int piece, String peer) {
      final request = GroupPieceRequest(
        piece,
        peer,
        ++_generation,
        now.add(timeout),
        issuedAt: now,
      );
      _requests[piece] = request;
      result.add(request);
    }

    final count = manifest.pieceHashes.length;
    if (useNativePlanner &&
        GroupScheduleCore.supports(count, eligible.length)) {
      final picks = GroupScheduleCore.reserve(
        count: count,
        slots: slots,
        providers: [
          for (final entry in eligible.entries)
            (id: entry.key, rate: entry.value.speed, pieces: entry.value.mask),
        ],
        durable: _verified,
        active: [
          for (final r in _requests.values) (r.peer, r.piece),
          for (final r in _hedges.values) (r.peer, r.piece),
        ],
        blocked: _blockedRequests.keys,
      );
      for (final pick in picks) {
        issue(pick.piece, pick.peer);
      }
      return result;
    }
    while (result.length < slots) {
      final active = _activePeers();
      // Scan in index order so the first equally scarce piece wins. A
      // single source is the rarest possible match, so stop there.
      int? piece;
      final peers = <String>[];
      final candidates = <String>[];
      for (var i = 0; i < count; i++) {
        if (_verified.contains(i) || _requests.containsKey(i)) continue;
        candidates.clear();
        for (final entry in eligible.entries) {
          final peer = entry.key;
          if ((active.length < 3 || active.contains(peer)) &&
              entry.value.pieces.contains(i) &&
              !_isBlocked(peer, i, now)) {
            candidates.add(peer);
            if (candidates.length == peers.length) break;
          }
        }
        if (candidates.isEmpty ||
            (peers.isNotEmpty && candidates.length >= peers.length)) {
          continue;
        }
        piece = i;
        peers
          ..clear()
          ..addAll(candidates);
        if (peers.length == 1) break;
      }
      if (piece == null) break;
      issue(piece, _bestPeer(peers));
    }
    return result;
  }

  /// Call only AFTER hash verification and durable write by the storage worker.
  /// Tokens prevent late replies from completing a replacement reservation.
  /// The first of a piece's requests (it and its hedge) to finish wins; the
  /// speed of its provider is learned from how long it took.
  bool markDurable(GroupPieceRequest request, {DateTime? now}) {
    if (!_isCurrent(request)) return false;
    final primary = _requests.remove(request.piece);
    final hedge = _hedges.remove(request.piece);
    for (final other in [primary, hedge]) {
      if (other != null) {
        _blockedRequests.remove((other.peer, other.piece));
      }
    }
    final length = manifest.lengthOf(request.piece);
    final issued = request.issuedAt;
    final provider = _providers[request.peer];
    if (provider != null && issued != null) {
      final seconds =
          (now ?? DateTime.now().toUtc()).difference(issued).inMicroseconds /
          1e6;
      if (seconds > 0) provider.learn(length / seconds);
    }
    if (_verified.add(request.piece)) {
      _verifiedBytes += length;
      _deliveredBytes += length;
      return true;
    }
    return false;
  }

  /// A deliberate local pause leaves a healthy provider ready for resume.
  void cancel(GroupPieceRequest request) => _end(request);

  void failed(GroupPieceRequest request) {
    if (!_isCurrent(request)) return;
    _end(request);
    _block(request.peer, request.piece, DateTime.now().toUtc());
  }

  /// A second request for a piece that [primary] is late with, to another
  /// provider that has it; null when [primary] is not outstanding, the piece
  /// was already hedged, the hedging budget is spent, or nobody else can.
  GroupPieceRequest? hedge(
    GroupPieceRequest primary,
    DateTime now, {
    required bool Function(String peer, bool lan) allowed,
    Duration timeout = const Duration(seconds: 15),
  }) {
    final piece = primary.piece;
    if (_requests[piece] != primary || _hedges.containsKey(piece)) return null;
    final length = manifest.lengthOf(piece);
    // The first hedge of a download is free (nothing is fetched yet to
    // take a share of); later ones stay within [maxHedgeShare].
    if (_hedges.length >= maxHedgesInFlight ||
        (_hedgedBytes > 0 &&
            _hedgedBytes + length >
                (_deliveredBytes + length) * maxHedgeShare)) {
      return null;
    }
    final active = _activePeers();
    final peers = _providers.keys
        .where(
          (peer) =>
              peer != primary.peer &&
              _providers[peer]!.pieces.contains(piece) &&
              !_isBlocked(peer, piece, now) &&
              allowed(peer, _providers[peer]!.lan) &&
              (active.length < 3 || active.contains(peer)),
        )
        .toList();
    if (peers.isEmpty) return null;
    final request = GroupPieceRequest(
      piece,
      _bestPeer(peers),
      ++_generation,
      now.add(timeout),
      issuedAt: now,
    );
    _hedges[piece] = request;
    _hedgedBytes += length;
    return request;
  }

  /// How long [request] may take before it is worth asking a second
  /// provider: twice what its provider's speed predicts, at least
  /// [minHedgeDelay].
  Duration hedgeDelayFor(GroupPieceRequest request) {
    final provider = _providers[request.peer];
    final speed = provider?.speed ?? _netPriorBytesPerSecond;
    final expected = Duration(
      microseconds: (manifest.lengthOf(request.piece) / speed * 2e6).round(),
    );
    return expected > minHedgeDelay ? expected : minHedgeDelay;
  }

  /// Whether [request] is still wanted: not finished, failed or replaced.
  bool isCurrent(GroupPieceRequest request) => _isCurrent(request);

  /// Measured speed of [peer] in bytes a second, or its assumed one.
  double speedOf(String peer) =>
      _providers[peer]?.speed ?? _netPriorBytesPerSecond;

  bool _isCurrent(GroupPieceRequest request) =>
      _requests[request.piece] == request || _hedges[request.piece] == request;

  /// [request] is over (failed or stalled). A failed primary hands its
  /// piece to its hedge, if there is one.
  void _end(GroupPieceRequest request) {
    if (_hedges[request.piece] == request) {
      _hedges.remove(request.piece);
    } else if (_requests[request.piece] == request) {
      final hedge = _hedges.remove(request.piece);
      if (hedge != null) {
        _requests[request.piece] = hedge;
      } else {
        _requests.remove(request.piece);
      }
    }
  }

  void _dropRequests(bool Function(GroupPieceRequest request) test) {
    for (final request in [
      ..._hedges.values,
      ..._requests.values,
    ].where(test).toList()) {
      _end(request);
    }
  }

  Set<String> _activePeers() => {
    for (final request in _requests.values) request.peer,
    for (final request in _hedges.values) request.peer,
  };

  /// One comparison per eligible peer. Include hedges in the load and
  /// retain the deterministic device-id tie break.
  String _bestPeer(List<String> peers) {
    if (peers.length == 1) return peers.first;
    var best = peers.first;
    var bestScore = -1.0;
    for (final peer in peers) {
      var load = 1;
      for (final request in _requests.values) {
        if (request.peer == peer) load++;
      }
      for (final request in _hedges.values) {
        if (request.peer == peer) load++;
      }
      final score = _providers[peer]!.speed / load;
      if (score > bestScore ||
          (score == bestScore && peer.compareTo(best) < 0)) {
        bestScore = score;
        best = peer;
      }
    }
    return best;
  }

  /// Recovery must verify retained bytes against the manifest before calling.
  void restoreVerified(Iterable<int> pieces) {
    final checked = pieces.toSet();
    for (final piece in checked) {
      manifest.lengthOf(piece);
    }
    for (final piece in checked) {
      if (_verified.add(piece)) _verifiedBytes += manifest.lengthOf(piece);
    }
    for (final request in [..._requests.values, ..._hedges.values]) {
      if (!checked.contains(request.piece)) continue;
      _blockedRequests.remove((request.peer, request.piece));
    }
    _requests.removeWhere((piece, _) => checked.contains(piece));
    _hedges.removeWhere((piece, _) => checked.contains(piece));
  }

  /// A later disk check found a damaged or missing file. Only that range
  /// becomes eligible for retry, retaining all other durable progress.
  void discardVerified(int piece) {
    if (_verified.remove(piece)) _verifiedBytes -= manifest.lengthOf(piece);
  }

  bool _isBlocked(String peer, int piece, DateTime now) {
    if (_blockedRequests.isEmpty) return false;
    final until = _blockedRequests[(peer, piece)];
    return until != null && now.isBefore(until);
  }

  void _block(String peer, int piece, DateTime now) {
    _blockedRequests[(peer, piece)] = now.add(_failedPieceCooldown);
  }
}

class GroupPieceRequest {
  const GroupPieceRequest(
    this.piece,
    this.peer,
    this.generation,
    this.deadline, {
    this.issuedAt,
  });
  final int piece;
  final String peer;
  final int generation;
  final DateTime deadline;
  final DateTime? issuedAt;
}

class _Provider {
  _Provider(this.pieces, this.lan);
  final Set<int> pieces;
  late final Uint64List mask = GroupScheduleCore.mask(pieces);
  final bool lan;
  double? bytesPerSecond;
  int samples = 0;

  double get speed =>
      bytesPerSecond ??
      (lan
          ? GroupFileScheduler._lanPriorBytesPerSecond
          : GroupFileScheduler._netPriorBytesPerSecond);

  void learn(double sample) {
    final before = bytesPerSecond;
    bytesPerSecond = before == null ? sample : before * 0.7 + sample * 0.3;
    samples++;
  }
}
