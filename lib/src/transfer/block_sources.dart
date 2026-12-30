import 'dart:async';

import 'block_schedule.dart';
import 'file_providers/provider_coordinator.dart';
import 'route_striper.dart';

/// How a source delivers blocks. Not persisted (a source only lives as long
/// as the transfer is running in this process), but only ever appended to.
enum SourceRoute {
  /// A device of a peer or of this account, asked for blocks over the
  /// ordinary file-block path (LAN, Iroh, relays).
  peer,

  /// A relay that holds the encrypted blocks as blobs (M27 tier 2).
  relayBlob,

  /// A locally selected, independently authorized retained object.
  retained,
}

/// One place a file's blocks can be fetched from: a device and the way its
/// blocks come, or a relay's blob store.
class BlockSource {
  const BlockSource(this.route, this.id);
  const BlockSource.peer(String deviceId) : this(SourceRoute.peer, deviceId);
  const BlockSource.relayBlob(String relayId)
    : this(SourceRoute.relayBlob, relayId);
  const BlockSource.retained(String providerId)
    : this(SourceRoute.retained, providerId);

  final SourceRoute route;

  /// The device id, or the relay's key.
  final String id;

  @override
  bool operator ==(Object other) =>
      other is BlockSource && other.route == route && other.id == id;

  @override
  int get hashCode => Object.hash(route, id);

  @override
  String toString() => '${route.name}:$id';
}

/// Bound concurrent peer paths independently of each path's block window.
/// A direct sender remains eligible when only linked devices are held.
typedef PeerPathLimit = ({String? direct, int maximum});

/// The places one file's blocks come from, and which block was asked of
/// which. Blocks go to the source that would deliver them soonest (shared
/// with what is already on it, by measured speed); a source that fails
/// rests; a block that is late is asked of a second source too, within the
/// hedging budget; a source that serves a bad block is dropped for this
/// file. Every block is verified by the caller (the AEAD under the file
/// key), whichever source it came from.
///
/// Pure bookkeeping with an injectable clock: the caller sends and
/// receives.
class BlockSourceSet {
  BlockSourceSet({
    required BlockSource primary,
    required this.blockBytes,
    DateTime Function()? now,
    this.maxSources = 4,
    this.windowPerSource = 8,
    this.useNativePlanner = true,
    Map<BlockSource, double> priorBytesPerSecond = const {},
  }) : _now = now ?? DateTime.now,
       striper = RouteStriper<BlockSource>(
         now: now,
         priorBytesPerSecond: priorBytesPerSecond,
       ) {
    _sources.add(primary);
    _primary = primary;
  }

  late final BlockSource _primary;

  final DateTime Function() _now;

  /// Bytes in one block, for the hedging budget.
  final int blockBytes;

  /// At most this many sources (dropped ones do not count, and do not come
  /// back for this file).
  final int maxSources;

  /// At most this many blocks asked of one source at a time.
  final int windowPerSource;

  // An account reader can have fewer allowed operations than either
  // the peer window or the aggregate provider budget.
  int? _retainedSlots;
  BlockSource? _localCache;
  void retainWithin(int? slots, {BlockSource? localCache}) {
    assert(
      localCache == null ||
          (slots != null &&
              slots > 0 &&
              localCache.route == SourceRoute.retained),
    );
    if (_retainedSlots == slots && _localCache == localCache) return;
    _retainedSlots = slots;
    _localCache = localCache;
    _revision++;
  }

  final bool useNativePlanner;
  final RouteStriper<BlockSource> striper;

  final List<BlockSource> _sources = [];
  Set<BlockSource>? _draining;
  final Set<BlockSource> _dropped = {};
  final Map<int, List<_Request>> _requests = {};
  final Map<BlockSource, int> _delivered = {};
  int _revision = 0;

  // The V2 tag is carried inside the sealed provider object. Peer-only
  // windows never need a provider lookup. Reuse this plan across retries.
  late final _providerWindow = ProviderCoordinator.plan(
    sealedBytes: blockBytes + 16,
    remainingMs: 60000,
    slots: windowPerSource,
  );

  static const Duration _minHedgeTick = Duration(seconds: 1);

  /// Most sources remembered as dropped (a hostile feed of devices cannot
  /// grow this).
  static const int _maxDropped = 64;

  List<BlockSource> get sources => List.unmodifiable(_sources);
  bool get hasSecondaryPeer =>
      _sources.length > 1 &&
      _sources.any((s) => s.route == SourceRoute.peer && s != _primary);

  bool contains(BlockSource source) => _sources.contains(source);
  bool wasDropped(BlockSource source) => _dropped.contains(source);

  /// An authorized provider is a file route in its own right. An offer
  /// outside the shared window or a dropped source cannot resume a file.
  bool get hasProviderRoute =>
      _sources.any((source) => source.route != SourceRoute.peer) &&
      _providerWindow != null;

  /// Blocks [source] delivered for this file.
  int deliveredBy(BlockSource source) => _delivered[source] ?? 0;

  /// Blocks asked of [source] and not delivered yet.
  int inFlightOn(BlockSource source) => striper.inFlightOn(source);

  /// Whether any block is asked and not delivered.
  bool get hasRequests => _requests.isNotEmpty;
  bool hasRequest(int index) => _requests.containsKey(index);

  /// A connectivity change retires even an in-progress provider read,
  /// without dropping an authorized source or forgetting a corruption ban.
  void resetRoutes() {
    reconcile(const {});
    _revision++;
    striper.resetRoutes();
  }

  /// A cable changed for one device only. Retire that device's old
  /// attempts without interrupting an independent relay GET, another
  /// device or a surviving hedge for the same index.
  List<int> peerRouteChanged(String deviceId) {
    final peer = BlockSource.peer(deviceId);
    if (!contains(peer)) return const [];
    final released = _release(peer);
    striper.forgetIdle(peer);
    return released;
  }

  /// Identity of this exact send attempt. A route change may reissue the
  /// same index to the same source before an old send completes.
  Object? requestTurn(int index, BlockSource source) {
    for (final request in _requests[index] ?? const <_Request>[]) {
      if (request.source == source) return request;
    }
    return null;
  }

  /// A linked device reserves room for this exact request, including
  /// during decryption. Retire that hold with its lease on every exit.
  bool bindPeerRetirement(
    int index,
    BlockSource source,
    Object turn,
    void Function() release,
  ) {
    if (source.route != SourceRoute.peer ||
        turn is! _Request ||
        turn.release != null ||
        !identical(turn, requestTurn(index, source))) {
      return false;
    }
    turn.release = release;
    return true;
  }

  /// Withdraw exactly one attempt without charging a failure. Only the
  /// caller that retires the last live turn may free the shared index.
  /// A delayed authorization result can outlive a reissue to the same peer.
  bool cancelRequest(int index, BlockSource source, Object? turn) {
    final requests = _requests[index];
    if (turn is! _Request ||
        turn.source != source ||
        requests == null ||
        !requests.remove(turn)) {
      return false;
    }
    _revision++;
    turn.retire();
    striper.cancelled(turn.lease);
    if (requests.isNotEmpty) return false;
    _requests.remove(index);
    return true;
  }

  /// One claim on the exact in-flight lease. Retiring a lease closes
  /// outstanding callbacks even if the same source and index are reissued.
  ProviderLease? claimProvider(int index, BlockSource source) {
    if (source.route == SourceRoute.peer || !contains(source)) return null;
    for (final request in _requests[index] ?? const <_Request>[]) {
      if (request.source != source || request.provider != null) continue;
      final window = _providerWindow;
      if (window == null) return null;
      return request.provider = ProviderLease._(window.timeoutMs);
    }
    return null;
  }

  /// Pause, replace the offer or close the file. Preserve peer requests
  /// and return only indices that now have no outstanding hedge.
  List<int> cancelProviders() => [
    for (final source in _sources)
      if (source.route != SourceRoute.peer) ..._release(source),
  ];

  /// Suspend temporary policy and network exclusions without recording
  /// a failed read. A corrupt provider remains dropped even after a later
  /// network change. A surviving peer hedge still owns its shared index.
  List<int> updateRelayAvailability(
    String route, {
    required bool allowed,
    bool draining = false,
  }) {
    final source = BlockSource.relayBlob(route);
    if (allowed) {
      if (draining) {
        if (contains(source) && (_draining ??= {}).add(source)) _revision++;
        return const [];
      }
      if (_draining?.remove(source) == true) _revision++;
      add(source);
      return const [];
    }
    return contains(source) ? remove(source) : const [];
  }

  /// Takes [source] in, unless it is one already, was dropped for this
  /// file, or there are enough. True when added.
  bool add(BlockSource source, {bool preferred = false}) {
    if (_sources.contains(source) || _dropped.contains(source)) return false;
    if (_sources.length >= maxSources) return false;
    _revision++;
    // An explicit grant breaks an initial tie. Measured speed, cooldown,
    // shared windows and hedge budgets still control later choices.
    if (preferred) {
      _sources.insert(0, source);
    } else {
      _sources.add(source);
    }
    return true;
  }

  /// Takes [source] out for good (for this file): its asked blocks are
  /// released, and the indices that no other source was asked for are
  /// returned (to be asked again).
  List<int> drop(BlockSource source) {
    _draining?.remove(source);
    final released = _release(source);
    if (_sources.remove(source) && _dropped.length < _maxDropped) {
      _dropped.add(source);
    }
    return released;
  }

  /// Takes [source] out because it is gone for now (not blamed): it may be
  /// added again. Returns the indices to be asked again, as [drop].
  List<int> remove(BlockSource source) {
    _draining?.remove(source);
    final released = _release(source);
    _sources.remove(source);
    return released;
  }

  List<int> _release(BlockSource source) {
    _revision++;
    final orphaned = <int>[];
    for (final index in _requests.keys.toList()) {
      final requests = _requests[index]!;
      for (final request in requests.where((r) => r.source == source)) {
        request.retire();
        striper.cancelled(request.lease);
      }
      requests.removeWhere((r) => r.source == source);
      if (requests.isEmpty) {
        _requests.remove(index);
        orphaned.add(index);
      }
    }
    return orphaned;
  }

  /// Forgets asked blocks that are no longer outstanding in [stillAsked]
  /// (the caller keeps that set; whatever left it without being delivered
  /// is cancelled here, without blame).
  void reconcile(Set<int> stillAsked) {
    List<int>? retired;
    for (final index in _requests.keys) {
      if (!stillAsked.contains(index)) (retired ??= []).add(index);
    }
    if (retired == null) return;
    _revision++;
    for (final index in retired) {
      for (final request in _requests.remove(index)!) {
        request.retire();
        striper.cancelled(request.lease);
      }
    }
  }

  /// Existing work can drain after a downgrade. Never start a new peer
  /// while the live set already fills the path budget.
  bool allowsPath(BlockSource source, PeerPathLimit? paths) {
    if (_draining?.contains(source) == true) return false;
    // A selected, verified local copy needs no competing network requests.
    // Existing requests can drain. Removal immediately restores other paths.
    final local = _localCache;
    if (local != null && source != local && contains(local)) return false;
    if (source.route == SourceRoute.retained &&
        _retainedSlots != null &&
        inFlightOn(source) >= _retainedSlots!) {
      return false;
    }
    if (paths == null ||
        source.route != SourceRoute.peer ||
        source.id == paths.direct) {
      return true;
    }
    if (paths.maximum <= 0) return false;
    if (_sources.length <= paths.maximum) return true;
    var active = 0;
    for (final peer in _sources) {
      if (peer.route == SourceRoute.peer &&
          peer.id != paths.direct &&
          inFlightOn(peer) > 0) {
        active++;
      }
    }
    return active < paths.maximum ||
        (active == paths.maximum && inFlightOn(source) > 0);
  }

  /// Plan fresh requests for one synchronous top-up. The caller still checks
  /// each target and begins each request individually. If a delegate cancels,
  /// removes or replaces a source during dispatch, discard the unstarted
  /// choices. A hedge always uses the live, index-specific [choose] path.
  BlockSource? Function(int) planWindow({
    PeerPathLimit? paths,
    Set<BlockSource>? held,
  }) {
    // A delegate may add a sibling during dispatch. Even a plan that began
    // below the path limit must retain the limit on every live fallback.
    BlockSource? live(int index) => choose(index, paths: paths, held: held);
    final count = _sources.length;
    final capPaths = paths != null && count > paths.maximum;
    final restricted =
        capPaths ||
        held != null ||
        _retainedSlots != null ||
        _draining?.isNotEmpty == true;
    if (!useNativePlanner ||
        count < 2 ||
        count > 4 ||
        windowPerSource < 1 ||
        windowPerSource > 8 ||
        !BlockSchedule.isNative ||
        (restricted && !BlockSchedule.hasNativeLimits)) {
      return paths == null && held == null ? choose : live;
    }
    var linked = 0;
    var retained = 0;
    var excluded = 0;
    final cache = _localCache;
    final local = cache != null && contains(cache) ? cache : null;
    var peers = 0;
    var providers = 0;
    var providerLimit = 0;
    var rows = 0;
    for (var i = 0; i < count; i++) {
      final source = _sources[i];
      final load = inFlightOn(source);
      if (load > windowPerSource) return live;
      var row = load;
      if (restricted) {
        final mask = 1 << i;
        if ((local != null && source != local) ||
            _draining?.contains(source) == true ||
            held?.contains(source) == true) {
          excluded |= mask;
        }
        if (capPaths &&
            source.route == SourceRoute.peer &&
            source.id != paths.direct) {
          linked |= mask;
        }
        if (_retainedSlots != null && source.route == SourceRoute.retained) {
          retained |= mask;
        }
      }
      if (source.route == SourceRoute.peer) {
        peers += windowPerSource - load;
      } else {
        row |= 128;
        providers += load;
        providerLimit = _providerWindow?.pieces ?? 0;
      }
      rows |= row << (8 * i);
    }
    // Steady state usually frees just one slot. Avoid a boundary crossing
    // then and on full windows, including every provider's shared budget.
    if (peers + providerLimit - providers < 2) return live;
    for (var i = 0; i < count; i++) {
      final source = _sources[i];
      var flags = striper.unmeasured(source) ? 0 : 16;
      if (striper.isResting(source)) {
        if (striper.probeFailed(source)) excluded |= 1 << i;
        flags |= 32;
      }
      if (striper.isLate(source)) flags |= 64;
      rows |= flags << (8 * i);
    }
    var picks = BlockSchedule.refill(
      rows,
      count,
      windowPerSource,
      providerLimit,
      striper.speedOf(_sources[0]),
      striper.speedOf(_sources[1]),
      count > 2 ? striper.speedOf(_sources[2]) : 0,
      count > 3 ? striper.speedOf(_sources[3]) : 0,
      held: excluded,
      linked: linked,
      maxPaths: capPaths ? paths.maximum.clamp(0, 4) : 0,
      retained: retained,
      readsPerAccount: _retainedSlots?.clamp(0, windowPerSource) ?? 0,
    );
    if (picks <= 0) return live;
    var expected = _revision;
    int? previous;
    BlockSource? selected;
    return (int index) {
      if (picks == 0) return live(index);
      final last = previous == null ? null : _requests[previous];
      final ordinal = (picks & 7) - 1;
      if (_revision != expected ||
          hasRequest(index) ||
          (previous != null &&
              (last == null ||
                  last.length != 1 ||
                  last.single.hedge ||
                  last.single.source != selected)) ||
          ordinal < 0 ||
          ordinal >= count) {
        picks = 0;
        return live(index);
      }
      final source = _sources[ordinal];
      // Recheck the hard limits even if a loaded library were to return
      // an invalid preference. The Dart caller still owns each real lease.
      final row = rows >> (8 * ordinal);
      final load = row & 15;
      final provider = source.route != SourceRoute.peer;
      if (excluded & (1 << ordinal) != 0 ||
          (restricted &&
              (!allowsPath(source, paths) || held?.contains(source) == true)) ||
          load >= windowPerSource ||
          ((load != 0 || provider) && row & 32 != 0) ||
          (provider && providers >= providerLimit)) {
        picks = 0;
        return live(index);
      }
      rows += 1 << (8 * ordinal);
      if (provider) providers++;
      picks >>= 3;
      expected++;
      previous = index;
      selected = source;
      return source;
    };
  }

  /// The source the next request for [index] goes to: the best of those
  /// with room, not asked for [index] already. Sources that failed lately
  /// are used only when no other works, and then one peer block at a
  /// time. A failed probe waits for this cooldown to end. A provider in
  /// cooldown never takes an early probe.
  /// Null when every source is full (or none is left).
  BlockSource? choose(
    int index, {
    PeerPathLimit? paths,
    Set<BlockSource>? held,
  }) {
    final asked = _requests[index];
    final count = _sources.length;
    if (useNativePlanner &&
        count >= 2 &&
        count <= 4 &&
        windowPerSource >= 1 &&
        windowPerSource <= 8 &&
        BlockSchedule.hasNativeChoice) {
      var rows = 0;
      var excluded = 0;
      var occupied = 0;
      var limit = 0;
      for (var i = 0; i < count; i++) {
        final source = _sources[i];
        final load = inFlightOn(source);
        if (load > windowPerSource) return _chooseLegacy(asked, paths, held);
        var row = load;
        if (!allowsPath(source, paths) || held?.contains(source) == true) {
          excluded |= 1 << i;
        }
        if (source.route != SourceRoute.peer) {
          row |= 128;
          occupied += load;
          limit = _providerWindow?.pieces ?? 0;
        }
        if (asked != null) {
          for (final request in asked) {
            if (request.source == source) excluded |= 1 << i;
          }
        }
        if (!striper.unmeasured(source)) row |= 16;
        if (striper.isResting(source)) {
          row |= 32;
          if (striper.probeFailed(source)) excluded |= 1 << i;
        }
        if (striper.isLate(source)) row |= 64;
        rows |= row << (8 * i);
      }
      if (occupied > limit) return _chooseLegacy(asked, paths, held);
      final pick = BlockSchedule.choice(
        rows,
        count,
        windowPerSource,
        limit,
        excluded,
        striper.speedOf(_sources[0]),
        striper.speedOf(_sources[1]),
        count > 2 ? striper.speedOf(_sources[2]) : 0,
        count > 3 ? striper.speedOf(_sources[3]) : 0,
      );
      if (pick == 0) return null;
      final ordinal = pick - 1;
      // The scheduler has no authority to resurrect a cancelled request
      // or overrun the shared provider limit.
      if (ordinal >= 0 && ordinal < count && excluded & (1 << ordinal) == 0) {
        final row = rows >> (8 * ordinal);
        final load = row & 15;
        if (load < windowPerSource &&
            (row & 32 == 0 || (load == 0 && row & 128 == 0)) &&
            (row & 128 == 0 || occupied < limit)) {
          return _sources[ordinal];
        }
      }
    }
    return _chooseLegacy(asked, paths, held);
  }

  BlockSource? _chooseLegacy(
    List<_Request>? asked,
    PeerPathLimit? paths,
    Set<BlockSource>? held,
  ) {
    var providerRequests = 0;
    for (final source in _sources) {
      if (source.route != SourceRoute.peer) {
        providerRequests += inFlightOn(source);
      }
    }
    BlockSource? first;
    List<BlockSource>? multiple;
    for (final source in _sources) {
      if (inFlightOn(source) >= windowPerSource ||
          !allowsPath(source, paths) ||
          held?.contains(source) == true ||
          striper.probeFailed(source) ||
          (source.route != SourceRoute.peer &&
              (providerRequests >= (_providerWindow?.pieces ?? 0) ||
                  striper.isResting(source))) ||
          asked?.any((r) => r.source == source) == true) {
        continue;
      }
      if (first == null) {
        first = source;
      } else {
        (multiple ??= [first]).add(source);
      }
    }
    if (first == null) return null;
    final withRoom = multiple;
    if (withRoom == null) {
      return inFlightOn(first) == 0 || !striper.isResting(first) ? first : null;
    }
    final resting = withRoom.where(striper.isResting).toList();
    var working = withRoom.where((s) => !striper.isResting(s)).toList();
    // A source whose blocks were late is left alone while another works
    // (until a block lands on it again).
    final timely = working.where((s) => !striper.isLate(s)).toList();
    if (timely.isNotEmpty) working = timely;
    if (working.isNotEmpty) return striper.order(working).first;
    // Only sources that failed lately: one block at a time, to find out
    // whether they are back.
    final idle = resting.where((s) => inFlightOn(s) == 0).toList();
    return idle.isEmpty ? null : striper.order(idle).first;
  }

  /// A transport failure can switch immediately to a ready alternative.
  /// Never let local backpressure, a stale failure, or another live
  /// request for the same index trigger a zero-delay retry.
  Duration? refillAfterFailure(BlockSource failed, int index) {
    if (hasRequest(index) || !striper.isResting(failed)) return null;
    final next = choose(index);
    if (next != null) {
      return striper.isResting(next) ? null : Duration.zero;
    }
    // All alternatives are busy or resting. Wake once at the first
    // provider retry or the end of a failed peer probe's cooldown.
    final now = _now();
    Duration? first;
    for (final source in _sources) {
      if (source.route == SourceRoute.peer && !striper.probeFailed(source)) {
        continue;
      }
      final until = striper.statsOf(source).cooldownUntil;
      if (until == null || !until.isAfter(now)) continue;
      final wait = until.difference(now);
      if (first == null || wait < first) first = wait;
    }
    return first;
  }

  /// [index] is asked of [source].
  void begin(int index, BlockSource source, {bool hedge = false}) {
    final requests = _requests.putIfAbsent(index, () => []);
    if (requests.any((r) => r.source == source)) return;
    _revision++;
    final probing = striper.unmeasured(source);
    requests.add(
      _Request(
        source,
        striper.begin(source, blockBytes, hedge: hedge, probing: probing),
        _now(),
        hedge,
      ),
    );
  }

  /// [index] arrived from [source] (verified by the caller). Other asks
  /// for it are cancelled without blame. Returns whether it had been asked
  /// of [source].
  bool delivered(int index, BlockSource source) {
    _revision++;
    final requests = _requests.remove(index);
    var asked = false;
    for (final request in requests ?? const <_Request>[]) {
      request.retire();
      if (request.source == source) {
        asked = true;
        striper.succeeded(request.lease);
      } else {
        striper.cancelled(request.lease);
      }
    }
    _delivered[source] = (_delivered[source] ?? 0) + 1;
    // A block that came after its ask was forgotten (a stall that ended):
    // the source works after all.
    if (!asked && _sources.contains(source)) striper.heardFrom(source);
    return asked;
  }

  /// The ask for [index] on [source] did not go through (or got no
  /// answer): [source] rests.
  void failed(int index, BlockSource source) {
    final requests = _requests[index];
    if (requests == null) return;
    _revision++;
    for (final request in requests.where((r) => r.source == source).toList()) {
      request.retire();
      striper.failed(request.lease);
      requests.remove(request);
    }
    if (requests.isEmpty) _requests.remove(index);
  }

  /// Nothing arrived in time: every asked block counts as failed on its
  /// source, and all are forgotten (to be asked again).
  void timedOut() {
    _revision++;
    for (final requests in _requests.values) {
      for (final request in requests) {
        request.retire();
        striper.failed(request.lease);
      }
    }
    _requests.clear();
  }

  /// A bad secondary source is dropped for this file. Return only indices
  /// that have lost their last request. An empty result can mean a healthy
  /// hedge survived the drop. The primary or sole source rests instead.
  List<int> corrupt(int index, BlockSource source) {
    if (!_sources.contains(source)) return const [];
    // The sender is never dropped (it rests instead): a wrong block may
    // come from a route that truncates, and the file has no one else.
    if (_sources.length <= 1 || source == _primary) {
      failed(index, source);
      return const [];
    }
    return drop(source);
  }

  /// How long until a block asked of one source only is late enough to be
  /// asked of a second too; null when nothing can be hedged.
  Duration? nextHedgeIn({bool allowed = true, PeerPathLimit? paths}) {
    if (!allowed || _sources.length < 2) return null;
    final now = _now();
    Duration? soonest;
    Set<BlockSource>? blocked;
    for (final entry in _requests.entries) {
      final requests = entry.value;
      if (requests.length != 1 || requests.single.hedge) continue;
      final request = requests.single;
      final source = request.source;
      if (blocked?.contains(source) == true) continue;
      final wait = striper.hedgeDelay(source) - now.difference(request.at);
      if (wait <= Duration.zero &&
          (request.deadlineReached || striper.isLate(source))) {
        // This block may be late even when a newer one has proved that
        // the route is healthy. The next delivery,
        // retry, route change or cooldown expiry can make room. Rechecking
        // the same full window once a second cannot.
        if (_backup(entry.key, source, paths) == null) {
          (blocked ??= {}).add(source);
          continue;
        }
      }
      final clamped = wait < _minHedgeTick ? _minHedgeTick : wait;
      if (soonest == null || clamped < soonest) soonest = clamped;
      if (soonest == _minHedgeTick) return soonest;
    }
    if (blocked != null) {
      for (final source in _sources) {
        final change = striper.nextChangeIn(source, now);
        if (change != null && (soonest == null || change < soonest)) {
          soonest = change < _minHedgeTick ? _minHedgeTick : change;
        }
      }
    }
    return soonest;
  }

  BlockSource? _backup(int index, BlockSource primary, PeerPathLimit? paths) {
    if (!striper.mayHedge(blockBytes, probing: true)) return null;
    final backup = choose(index, paths: paths);
    if (backup == null ||
        !striper.mayHedge(
          blockBytes,
          probing: striper.unmeasured(primary) || striper.unmeasured(backup),
        )) {
      return null;
    }
    return backup;
  }

  /// Blocks that are late on their only source, each paired with the
  /// second source it is now also asked of (the asks are recorded; the
  /// caller sends them), within the hedging budget.
  List<(int, BlockSource)> takeHedges({
    bool allowed = true,
    PeerPathLimit? paths,
    bool Function(int, BlockSource)? admit,
  }) {
    if (!allowed || _sources.length < 2) return const [];
    final now = _now();
    final due = <int>[];
    for (final entry in _requests.entries) {
      final requests = entry.value;
      if (requests.length != 1 || requests.single.hedge) continue;
      final request = requests.single;
      if (now.difference(request.at) >= striper.hedgeDelay(request.source)) {
        due.add(entry.key);
      }
    }
    if (due.isEmpty) return const [];
    due.sort();
    _revision++;
    final taken = <(int, _Request)>[];
    for (final index in due) {
      final request = _requests[index]!.single;
      final primary = request.source;
      request.deadlineReached = true;
      striper.noteLate(primary, lease: request.lease);
      final backup = _backup(index, primary, paths);
      if (backup == null) continue;
      if (admit != null) {
        // Admission can retire the file, release an earlier hedge or
        // replace a route. Never issue the rest of that stale sweep.
        final revision = _revision;
        final approved = admit(index, backup);
        if (_revision != revision) break;
        if (!approved) continue;
      }
      begin(index, backup, hedge: true);
      taken.add((index, _requests[index]!.last));
    }
    return [
      for (final (index, request) in taken)
        if (identical(request, requestTurn(index, request.source)))
          (index, request.source),
    ];
  }
}

class _Request {
  _Request(this.source, this.lease, this.at, this.hedge);
  bool deadlineReached = false;
  ProviderLease? provider;
  void Function()? release;

  void retire() {
    provider?._retire();
    final onRetire = release;
    release = null;
    onRetire?.call();
  }

  final BlockSource source;
  final StripeLease<BlockSource> lease;
  final DateTime at;
  final bool hedge;
}

/// Lifetime of a provider read, including decryption and the partial write.
/// The request table is the only owner allowed to retire a lease.
final class ProviderLease {
  ProviderLease._(this._timeoutMs);
  final int _timeoutMs;
  final _stop = Completer<void>();
  bool get current => !_stop.isCompleted;
  Future<void> get cancelled => _stop.future;

  void _retire() {
    if (current) _stop.complete();
  }

  Future<T?> wait<T>(Future<T> read, {int? timeoutMs}) =>
      Future.any<T?>([read, _stop.future.then<T?>((_) => null)]).timeout(
        Duration(
          milliseconds: timeoutMs != null && timeoutMs < _timeoutMs
              ? timeoutMs
              : _timeoutMs,
        ),
      );
}

/// Which of the account's other devices said they hold which file (bounded:
/// a hostile or buggy device cannot grow it). Process-local; devices say it
/// again when asked.
class OwnDeviceFileIndex {
  OwnDeviceFileIndex({this.maxFiles = 256, this.maxDevicesPerFile = 8});

  final int maxFiles;
  final int maxDevicesPerFile;
  final Map<String, Set<String>> _byFile = {};

  /// [deviceId] holds [attachmentId]. False when it was refused (too many
  /// devices for the file) or known already.
  bool note(String attachmentId, String deviceId) {
    final existing = _byFile.remove(attachmentId);
    final devices = existing ?? <String>{};
    // Most recently noted files stay.
    _byFile[attachmentId] = devices;
    while (_byFile.length > maxFiles) {
      _byFile.remove(_byFile.keys.first);
    }
    if (devices.contains(deviceId) || devices.length >= maxDevicesPerFile) {
      return false;
    }
    devices.add(deviceId);
    return true;
  }

  Set<String> devicesWith(String attachmentId) =>
      Set.unmodifiable(_byFile[attachmentId] ?? const <String>{});

  /// [deviceId] no longer counts (unlinked, or it lost the file).
  void forgetDevice(String deviceId) {
    for (final devices in _byFile.values) {
      devices.remove(deviceId);
    }
  }

  void forgetFile(String attachmentId) => _byFile.remove(attachmentId);

  int get fileCount => _byFile.length;
}
