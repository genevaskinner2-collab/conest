import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'group_file_scheduler.dart';
import 'group_file_store.dart';

enum GroupFileDownloadState {
  checking,
  waiting,
  downloading,
  paused,
  complete,
  failed,
}

typedef _GroupAssembly = ({File file, FileStat stat, bool Function() current});

/// One bounded download session. The transport callback must return only after
/// releasing its request resources, including on timeout/cancellation. Policy
/// combines current membership, explicit acceptance, route limits and storage.
class GroupFileDownload {
  GroupFileDownload({
    required this.store,
    required this.fetch,
    required this.allowed,
    required this.authorize,
    this.authorizeWrite,
    this.authorizeCompletion,
    this.pieceAllowed,
    this.onChanged,
    this.onVerified,
    Duration? hedgeMinDelay,
  }) : scheduler = GroupFileScheduler(
         store.manifest,
         minHedgeDelay: hedgeMinDelay ?? const Duration(seconds: 3),
       );

  final GroupFileStore store;
  final GroupFileScheduler scheduler;
  final Future<Uint8List> Function(GroupPieceRequest request) fetch;
  final bool Function(String peer, bool lan) allowed;
  final Future<bool> Function(String peer) authorize;

  /// When provided this is the post-fetch authorization. Its proof remains
  /// usable synchronously across disk queueing, verification and flush.
  final Future<bool Function()?> Function(String peer)? authorizeWrite;

  /// The local recipient's live admission across assembly and publication.
  /// A completed download may have used several independent providers.
  final Future<bool Function()?> Function()? authorizeCompletion;
  final bool Function(Uint8List bytes)? pieceAllowed;
  final void Function()? onChanged;
  final void Function(int piece, Uint8List bytes)? onVerified;
  GroupFileDownloadState state = GroupFileDownloadState.checking;
  Object? lastError;
  File? completedFile;
  FileStat? _assembledStat;
  Future<void>? _running;
  Future<void>? _resumeAfter;
  Future<void>? _evicting;
  Object _turn = Object();
  Object? _runningTurn;
  bool _recovered = false;
  bool _recovering = false;
  bool _paused = false;
  bool Function()? _confirming;

  int get verifiedBytes => scheduler.verifiedBytes;

  /// Available only while notifying the owner of verified completion.
  /// Avoid keeping a history view or a receipt grant in the file cache.
  bool get confirmingRecipient =>
      state == GroupFileDownloadState.complete &&
      completedFile != null &&
      (_confirming?.call() ?? false);

  /// Surface a storage/policy failure without discarding verified partial
  /// pieces. The caller can change policy and resume the same session.
  void fail(Object error) {
    lastError = error;
    state = GroupFileDownloadState.failed;
    onChanged?.call();
  }

  void pause() {
    _turn = Object();
    _paused = true;
    state = GroupFileDownloadState.paused;
    onChanged?.call();
  }

  /// Caller invokes again when a provider appears or accepted policy changes.
  /// Simultaneous wakeups share one pump, preserving the four-request cap.
  Future<void> resume() {
    final eviction = _evicting;
    if (eviction != null) return eviction;
    _paused = false;
    final active = _running;
    if (active != null) {
      if (!_recovering && identical(_runningTurn, _turn)) return active;
      // One trailing wake, even if a provider sent several advertisements
      // while an old request was draining.
      return _resumeAfter ??= active.then(
        (_) {
          _resumeAfter = null;
          if (!_paused && state != GroupFileDownloadState.complete) {
            return resume();
          }
        },
        onError: (Object error, StackTrace stack) {
          _resumeAfter = null;
          Error.throwWithStackTrace(error, stack);
        },
      );
    }
    _runningTurn = _turn;
    return _running = _resume(_turn).whenComplete(() => _running = null);
  }

  Future<void> _resume(Object turn) async {
    // A late availability reply can wake a finished session. Check the
    // published copy once per wake, never while rendering progress.
    final file = completedFile;
    if (file != null) {
      final publish = state != GroupFileDownloadState.complete;
      final proof = publish ? await _completionPermit() : null;
      if (!identical(turn, _turn)) return;
      final stat = await file.stat();
      if (!identical(turn, _turn)) return;
      if (stat.type == FileSystemEntityType.file &&
          stat.size == store.manifest.sizeBytes &&
          stat.modified == _assembledStat?.modified &&
          stat.changed == _assembledStat?.changed) {
        if (publish) {
          _publish(
            turn,
            proof == null ? null : (file: file, stat: stat, current: proof),
          );
        }
        return;
      }
      // Cache cleanup can remove pieces too. Verify what remains on disk
      // and request only missing pieces under the current receive policy.
      completedFile = null;
      _assembledStat = null;
      scheduler.reset(keepProviders: true);
      _recovered = false;
      state = GroupFileDownloadState.checking;
      onChanged?.call();
    }
    await _pump(turn);
  }

  Future<bool Function()?> _completionPermit() async {
    final capture = authorizeCompletion;
    if (capture == null) return () => true;
    return capture();
  }

  Future<_GroupAssembly?> _assemble(Object turn) async {
    final proof = await _completionPermit();
    if (proof == null || !proof() || !identical(turn, _turn)) return null;
    final File file;
    try {
      file = await store.assemble();
    } on MissingGroupPiece catch (error) {
      scheduler.discardVerified(error.index);
      rethrow;
    }
    if (!identical(turn, _turn) || !proof()) return null;
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file ||
        stat.size != store.manifest.sizeBytes) {
      throw StateError('Assembled group file is missing or incomplete.');
    }
    return (file: file, stat: stat, current: proof);
  }

  // The final proof check and owner notification share one synchronous
  // turn. A changed grant leaves verified pieces for a later authorized
  // resume, even when the private assembled copy is already on disk.
  void _publish(Object turn, _GroupAssembly? result, {bool seeded = false}) {
    if (!identical(turn, _turn)) return;
    if (result == null || !result.current()) {
      if (!identical(turn, _turn)) return;
      completedFile = null;
      _assembledStat = null;
      state = _paused
          ? GroupFileDownloadState.paused
          : GroupFileDownloadState.waiting;
      onChanged?.call();
      return;
    }
    if (!identical(turn, _turn)) return;
    if (seeded) {
      scheduler.restoreVerified(
        Iterable<int>.generate(store.manifest.pieceHashes.length),
      );
      _recovered = true;
    }
    _assembledStat = result.stat;
    completedFile = result.file;
    state = GroupFileDownloadState.complete;
    lastError = null;
    _confirming = result.current;
    try {
      onChanged?.call();
    } finally {
      _confirming = null;
    }
  }

  /// Reads back the pieces already verified on disk, without asking anyone:
  /// a file this device has whole (its own, or one finished before a
  /// restart) completes here. After seeding every piece, go straight to
  /// assembly, which itself verifies every piece and the final file.
  Future<bool> recoverLocal({bool seeded = false}) async {
    if (_evicting != null) return false;
    final turn = _turn;
    final active = _running;
    if (active != null) {
      await active;
      if (!identical(turn, _turn)) return false;
      if (seeded) return recoverLocal(seeded: true);
      return state == GroupFileDownloadState.complete;
    }
    // Holds the same slot as the pump, so the two never overlap.
    _recovering = true;
    _runningTurn = turn;
    final result = _running = _recoverLocal(turn, seeded: seeded).whenComplete(
      () {
        _running = null;
        _recovering = false;
      },
    );
    await result;
    return state == GroupFileDownloadState.complete;
  }

  Future<void> _recoverLocal(Object turn, {required bool seeded}) async {
    try {
      if (!seeded && !_recovered) {
        final verified = await store.recover();
        if (!identical(turn, _turn)) return;
        scheduler.restoreVerified(verified);
        _recovered = true;
      }
      if (seeded ||
          (scheduler.complete && state != GroupFileDownloadState.complete)) {
        if (seeded) _recovered = false;
        _publish(turn, await _assemble(turn), seeded: seeded);
      } else if (state == GroupFileDownloadState.checking) {
        state = GroupFileDownloadState.waiting;
        onChanged?.call();
      }
    } catch (error) {
      if (!identical(turn, _turn)) return;
      lastError = error;
      state = GroupFileDownloadState.failed;
      onChanged?.call();
    }
  }

  /// Stop current requests and remove this device's verified cache. The
  /// conversation metadata is deliberately preserved by the caller.
  Future<void> evict() {
    final active = _evicting;
    if (active != null) return active;
    final done = Completer<void>();
    _evicting = done.future;
    done.complete(_evict().whenComplete(() => _evicting = null));
    return done.future;
  }

  Future<void> _evict() async {
    pause();
    final turn = _turn;
    final running = _running;
    if (running != null) {
      try {
        await running;
      } catch (_) {
        // The session is being reset; a request failure is not destructive.
      }
    }
    await store.evict();
    scheduler.reset();
    completedFile = null;
    _assembledStat = null;
    lastError = null;
    _recovered = true;
    if (identical(turn, _turn)) {
      _paused = false;
      state = GroupFileDownloadState.waiting;
    }
    onChanged?.call();
  }

  Future<void> _pump(Object turn) async {
    bool current() => !_paused && identical(turn, _turn);
    var notified = false;
    try {
      if (!_recovered) {
        final verified = await store.recover();
        if (!current()) return;
        scheduler.restoreVerified(verified);
        _recovered = true;
      }
      var retried = false;
      while (current()) {
        if (scheduler.complete) {
          try {
            _publish(turn, await _assemble(turn));
            notified = true;
          } on MissingGroupPiece {
            // Retry a lost range in this turn, but never spin on a cache
            // being deleted or damaged repeatedly.
            if (retried) rethrow;
            retried = true;
            final retained = await store.recover();
            if (!current()) return;
            for (final piece in scheduler.verifiedPieces) {
              if (!retained.contains(piece)) scheduler.discardVerified(piece);
            }
            scheduler.restoreVerified(retained);
            continue;
          }
          return;
        }
        final requests = scheduler.reserve(
          DateTime.now().toUtc(),
          allowed: allowed,
          window: _window - _fetching,
        );
        if (requests.isEmpty) {
          state = GroupFileDownloadState.waiting;
          onChanged?.call();
          return;
        }
        state = GroupFileDownloadState.downloading;
        onChanged?.call();
        // Await the full bounded batch before reserving replacements. A timeout
        // must not accumulate unbounded, still-live transport operations.
        await Future.wait(
          requests.map((request) => _receiveHedged(request, turn)),
        );
      }
    } catch (error) {
      if (!current()) return;
      lastError = error;
      state = GroupFileDownloadState.failed;
    } finally {
      if (_paused) state = GroupFileDownloadState.paused;
      if (!notified) onChanged?.call();
      // Requests that lost to another provider end before the session does.
      await Future.wait(_stragglers.toList());
    }
  }

  /// [request], and a second request for the same piece to another provider
  /// if the first is late: whichever finishes first counts. Returns once the
  /// piece is done, or both requests are over. A request that lost the race
  /// is not waited for here but by the pump when it ends, so no transport
  /// operation outlives the download (at most [_maxStragglers] run on).
  Future<void> _receiveHedged(GroupPieceRequest request, Object turn) {
    final settled = Completer<void>();
    var primaryDone = false;
    var secondDone = true;
    Timer? timer;
    final live = <Future<void>>[];
    void check() {
      if (settled.isCompleted) return;
      if (scheduler.isVerified(request.piece) || (primaryDone && secondDone)) {
        timer?.cancel();
        settled.complete();
        for (final loser in live) {
          _stragglers.add(loser);
          loser.whenComplete(() => _stragglers.remove(loser));
        }
      }
    }

    final primary = _receive(request, turn);
    live.add(primary);
    primary.whenComplete(() {
      primaryDone = true;
      live.remove(primary);
      // Nothing left to wait for the hedge on.
      if (secondDone) timer?.cancel();
      check();
    });
    timer = Timer(scheduler.hedgeDelayFor(request), () {
      if (_paused ||
          !identical(turn, _turn) ||
          settled.isCompleted ||
          _fetching >= _window ||
          _stragglers.length >= _maxStragglers) {
        return;
      }
      final hedge = scheduler.hedge(
        request,
        DateTime.now().toUtc(),
        allowed: allowed,
      );
      if (hedge == null) return;
      secondDone = false;
      final second = _receive(hedge, turn);
      live.add(second);
      second.whenComplete(() {
        secondDone = true;
        live.remove(second);
        check();
      });
    });
    return settled.future;
  }

  final Set<Future<void>> _stragglers = {};
  static const int _maxStragglers = 2;
  static const int _window = 4;
  int _fetching = 0;

  Future<void> _receive(GroupPieceRequest request, Object turn) async {
    var paused = false;
    bool wanted() {
      if (_paused || !identical(turn, _turn)) paused = true;
      return !paused && scheduler.stillAllowed(request, allowed);
    }

    void retire() {
      if (paused) {
        scheduler.cancel(request);
      } else {
        scheduler.failed(request);
      }
    }

    try {
      // The wire has four slots including a hedge or a losing request
      // awaiting cancellation. A full local window is no provider failure.
      _fetching++;
      final Uint8List bytes;
      try {
        if (!wanted() || !await authorize(request.peer) || !wanted()) {
          retire();
          return;
        }
        bytes = await fetch(request);
      } finally {
        _fetching--;
      }
      bool admitted() => wanted() && (pieceAllowed?.call(bytes) ?? true);
      if (!admitted()) {
        retire();
        return;
      }
      final capture = authorizeWrite;
      final bool Function() current;
      if (capture != null) {
        final proof = await capture(request.peer);
        if (proof == null) {
          retire();
          return;
        }
        current = () => admitted() && proof();
      } else {
        if (!await authorize(request.peer)) {
          retire();
          return;
        }
        current = admitted;
      }
      if (!current()) {
        retire();
        return;
      }
      await store.writePiece(request.piece, bytes, stillWanted: current);
      if (!current()) {
        retire();
        return;
      }
      if (scheduler.markDurable(request)) {
        onVerified?.call(request.piece, bytes);
      }
      onChanged?.call();
    } catch (error) {
      if (!identical(turn, _turn)) paused = true;
      if (!paused && scheduler.isCurrent(request)) lastError = error;
      retire();
    }
  }
}
