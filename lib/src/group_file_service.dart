import 'dart:io';
import 'dart:typed_data';

import 'group_file_download.dart';
import 'group_file_manifest.dart';
import 'group_file_provider.dart';
import 'group_file_store.dart';
import 'group_file_transport.dart';
import 'models.dart';
import 'group_history_event.dart';

/// Owns one store and download per signed attachment identity. The enclosing
/// history replica must authenticate the author and membership in
/// [authorizeEvent]; the transport must authenticate every supplied peer ID.
/// Keep one service per account/root. Different events deliberately have
/// separate caches, even when their content hashes match.
class GroupFileService {
  GroupFileService({
    required this.root,
    required this.authorizeEvent,
    required this.authorizePeer,
    this.authorizeWrite,
    this.authorizeRecipient,
    required this.receiveAllowed,
    this.automaticDownloadAllowed,
    required this.loadPreferences,
    required this.savePreferences,
    required this.sendEncrypted,
    required this.cancelAndDrain,
    this.onChanged,
    this.onVerified,
  });

  final Directory root;
  final Future<bool> Function(GroupHistoryEvent event) authorizeEvent;
  final Future<bool> Function(GroupHistoryEvent event, String peer)
  authorizePeer;

  /// Rechecks both the local recipient and provider for a downloaded piece.
  final Future<bool Function()?> Function(GroupHistoryEvent event, String peer)?
  authorizeWrite;

  /// Capture the signed local admission, plus [peer]'s independent grant
  /// when supplied. A null result withholds publication until a fresh wake.
  final Future<bool Function()?> Function(
    GroupHistoryEvent event,
    String? peer,
  )?
  authorizeRecipient;

  /// Current route, reachability, receive settings and storage policy.
  final bool Function(GroupHistoryEvent event, String peer, bool lan)
  receiveAllowed;
  final bool Function(GroupFileManifest manifest, {required bool lan})?
  automaticDownloadAllowed;
  final Future<GroupFilePreference> Function(GroupHistoryEvent event)
  loadPreferences;
  final Future<void> Function(
    GroupHistoryEvent event,
    GroupFilePreference preferences,
  )
  savePreferences;
  final Future<void> Function(
    GroupHistoryEvent event,
    String peer,
    String operationId,
    Uint8List frame,
  )
  sendEncrypted;
  final Future<void> Function(
    GroupHistoryEvent event,
    String peer,
    String requestId,
  )
  cancelAndDrain;
  final void Function(String eventId)? onChanged;
  final void Function(String eventId, int piece, Uint8List bytes)? onVerified;
  final _sessions = <String, Future<GroupFileSession>>{};
  bool _closed = false;

  Future<GroupFileSession> register(GroupHistoryEvent event) {
    if (_closed) {
      return Future.error(StateError('Group file service is closed.'));
    }
    final existing = _sessions[event.eventId];
    if (existing != null) return existing;
    final result = _register(event);
    _sessions[event.eventId] = result;
    // A failed authorization or storage read can be retried later.
    result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {
        if (identical(_sessions[event.eventId], result)) {
          _sessions.remove(event.eventId);
        }
      },
    );
    return result;
  }

  Future<GroupFileSession> _register(GroupHistoryEvent event) async {
    final manifest = GroupFileManifest.fromEvent(event);
    if (!await authorizeEvent(event)) {
      throw StateError('Group attachment is not authorized.');
    }
    final preferences = await loadPreferences(event);
    if (_closed) throw StateError('Group file service is closed.');
    if (preferences.groupId != event.groupId ||
        preferences.eventId != event.eventId) {
      throw StateError('Group file preference identity mismatch.');
    }
    return GroupFileSession._(this, event, manifest, preferences);
  }

  Future<void> close() async {
    _closed = true;
    await Future.wait(
      _sessions.values.map((pending) async {
        GroupFileSession session;
        try {
          session = await pending;
        } catch (_) {
          return;
        }
        await session.close();
      }),
    );
  }
}

class GroupFileSession {
  GroupFileSession._(
    this._service,
    this.event,
    this.manifest,
    this._preferences,
  ) {
    store = GroupFileStore(
      root: Directory('${_service.root.path}/${event.eventId}'),
      manifest: manifest,
    );
    final signed = _service.authorizeRecipient != null;
    provider = GroupFileProvider(
      store: store,
      authorize: _authorize,
      authorizeRecipient: signed ? _recipientPermit : null,
      sharing: _preferences.sharing,
      persistSharing: (sharing) => _save(sharing: sharing),
    );
    transport = GroupFileTransport(
      groupId: event.groupId,
      eventId: event.eventId,
      sendEncrypted: (peer, id, frame) =>
          _service.sendEncrypted(event, peer, id, frame),
      cancelAndDrain: (peer, id) => _service.cancelAndDrain(event, peer, id),
      authorized: _authorize,
      sharingPermit: () {
        final cache = _cache;
        final sharing = provider.sharingPermit();
        return () => _live(cache) && sharing();
      },
      availablePieces: provider.availability,
      readPiece: provider.readPiece,
      // A 4 MiB piece by relay is some 32 envelopes, each stored and then
      // fetched: it takes longer than one over LAN or Iroh.
      timeout: const Duration(seconds: 90),
    );
    final authorizeWrite = _service.authorizeWrite;
    download = GroupFileDownload(
      store: store,
      fetch: (request) => transport.requestPiece(
        request.peer,
        request.piece,
        manifest.lengthOf(request.piece),
      ),
      allowed: (peer, lan) =>
          !_closed &&
          !_service._closed &&
          !_pauseRequested &&
          !_preferences.paused &&
          (_preferences.accepted ||
              (_service.automaticDownloadAllowed?.call(manifest, lan: lan) ??
                  manifest.automaticallyDownload(lan: lan))) &&
          _service.receiveAllowed(event, peer, lan),
      authorize: _authorize,
      pieceAllowed: transport.pieceAllowed,
      authorizeWrite: authorizeWrite != null
          ? (peer) => authorizeWrite(event, peer)
          : signed
          ? _recipientPermit
          : null,
      authorizeCompletion: () => _recipientPermit(null),
      onChanged: _changed,
      onVerified: (piece, bytes) =>
          _service.onVerified?.call(event.eventId, piece, bytes),
    );
    if (_preferences.paused) download.pause();
  }

  final GroupFileService _service;
  final GroupHistoryEvent event;
  final GroupFileManifest manifest;
  late final GroupFileStore store;
  late final GroupFileTransport transport;
  late final GroupFileProvider provider;
  late final GroupFileDownload download;
  GroupFilePreference _preferences;
  GroupFilePreference get preferences => _preferences;
  Future<void> _settings = Future.value();
  Future<void>? _waking;
  bool _wakeRequested = false;
  bool _pauseRequested = false;
  bool _closed = false;
  int _pauseGeneration = 0;
  final _providerTurns = <String, Object>{};
  Object _cache = Object();
  Future<File>? _seeding;
  Future<void>? _evicting;
  Future<void>? _closing;

  // Concurrent windows can ask about one recipient at the same time.
  // Coalesce only outstanding reads. Never retain a completed proof.
  final _permits = <String?, Future<bool Function()?>>{};
  bool _live(Object cache) =>
      !_closed &&
      !_service._closed &&
      _evicting == null &&
      identical(_cache, cache);

  Future<bool Function()?> _recipientPermit(String? peer) {
    final existing = _permits[peer];
    if (existing != null) return existing;
    if (peer != null && _permits.length >= 16) return Future.value();
    late final Future<bool Function()?> result;
    result = _captureRecipient(peer, _cache).whenComplete(() {
      if (identical(_permits[peer], result)) _permits.remove(peer);
    });
    return _permits[peer] = result;
  }

  Future<bool Function()?> _captureRecipient(String? peer, Object cache) async {
    if (!_live(cache)) return null;
    final capture = _service.authorizeRecipient;
    if (capture == null) {
      if (peer != null || !await _service.authorizeEvent(event)) return null;
      return () => _live(cache);
    }
    final current = await capture(event, peer);
    if (current == null || !_live(cache)) return null;
    return () => _live(cache) && current();
  }

  Future<bool> _authorize(String peer) async {
    final cache = _cache;
    if (!_live(cache)) return false;
    if (_service.authorizeRecipient == null) {
      return await _service.authorizeEvent(event) &&
          _live(cache) &&
          await _service.authorizePeer(event, peer) &&
          _live(cache);
    }
    // Both checks read one signed event. Start them together so concurrent
    // peers can share the journal read without sharing their admissions.
    final checks = await Future.wait([
      Future.sync(() => _service.authorizeEvent(event)),
      Future.sync(() => _service.authorizePeer(event, peer)),
    ]);
    return checks[0] && checks[1] && _live(cache);
  }

  void _changed() {
    if (!_closed && !_service._closed) _service.onChanged?.call(event.eventId);
  }

  Future<void> _save({
    bool? accepted,
    bool? paused,
    bool? sharing,
    bool? reserveOverride,
  }) {
    if (_closed || _service._closed) {
      return Future.error(StateError('Group file service is closed.'));
    }
    final result = _settings.then((_) async {
      final next = _preferences.copyWith(
        accepted: accepted ?? _preferences.accepted,
        paused: paused ?? _preferences.paused,
        sharing: sharing ?? _preferences.sharing,
        reserveOverride: reserveOverride,
      );
      await _service.savePreferences(event, next);
      _preferences = next;
      _changed();
    });
    _settings = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<void> setAccepted(bool accepted, {bool? reserveOverride}) async {
    await _save(accepted: accepted, reserveOverride: reserveOverride);
    await wake();
  }

  Future<void> setPaused(bool paused) async {
    final generation = ++_pauseGeneration;
    if (paused) {
      _pauseRequested = true;
      download.pause();
      _providerTurns.clear();
      transport.interruptAvailability();
      transport.interruptPieces();
    }
    await _save(paused: paused);
    if (generation != _pauseGeneration) return;
    _pauseRequested = paused;
    if (!paused) await wake();
  }

  Future<void> setSharing(bool sharing) async {
    await provider.setSharing(sharing);
    _changed();
  }

  /// Remove local pieces without removing the signed group attachment event.
  Future<void> evict() {
    _cache = Object();
    _permits.clear();
    _providerTurns.clear();
    transport.interruptAvailability();
    transport.interruptPieces();
    return _evicting ??= download.evict().whenComplete(() => _evicting = null);
  }

  /// Supply authenticated discovery advertisements only. Authorization is
  /// rechecked here and again before each fetch and durable write.
  Future<void> updateProvider(
    String peer,
    Iterable<int> pieces, {
    required bool lan,
  }) async {
    if (_closed || _service._closed || _evicting != null) return;
    final turn = _providerTurns[peer] = Object();
    try {
      await _updateProvider(peer, pieces.toList(growable: false), lan, turn);
    } finally {
      if (identical(turn, _providerTurns[peer])) _providerTurns.remove(peer);
    }
  }

  Future<void> _updateProvider(
    String peer,
    Iterable<int> pieces,
    bool lan,
    Object turn,
  ) async {
    final authorized = await _authorize(peer);
    if (!identical(turn, _providerTurns[peer])) return;
    if (!authorized) {
      removeProvider(peer);
      return;
    }
    download.scheduler.updateProvider(peer, pieces, lan: lan);
    await wake();
  }

  Future<void> discoverProvider(String peer, {required bool lan}) async {
    if (_closed || _service._closed || _evicting != null) return;
    final turn = _providerTurns[peer] = Object();
    try {
      if (!await _authorize(peer) || !identical(turn, _providerTurns[peer])) {
        return;
      }
      final pieces = await transport.queryAvailability(peer);
      if (!identical(turn, _providerTurns[peer])) return;
      await _updateProvider(peer, pieces, lan, turn);
    } finally {
      if (identical(turn, _providerTurns[peer])) _providerTurns.remove(peer);
    }
  }

  final _probes = <String, Future<void>>{};
  int _nextMember = 0;

  /// One member may not have received the announcement yet. Let the caller
  /// retry peers who answered without waiting out that member's full relay
  /// timeout. Keep unanswered queries in their slots until they drain.
  Future<void> discoverProviders(
    List<String> peers, {
    required bool Function(String peer) lanFor,
    required void Function(Object error) onError,
  }) async {
    if (_closed || _pauseRequested || _preferences.paused) return;
    Future<void> probe(String peer) async {
      try {
        await discoverProvider(peer, lan: lanFor(peer));
      } catch (error) {
        if (!_closed) onError(error);
      }
    }

    void start(String peer) {
      if (_probes.length == GroupFileTransport.maxQueries) return;
      _probes.putIfAbsent(
        peer,
        () => probe(peer).whenComplete(() {
          _probes.remove(peer);
        }),
      );
    }

    // Prefer the author, then rotate remaining slots through larger groups.
    final author = event.authorDeviceId;
    if (peers.contains(author)) start(author);
    for (var i = 0; i < peers.length; i++) {
      if (_probes.length == GroupFileTransport.maxQueries) break;
      _nextMember %= peers.length;
      start(peers[_nextMember++]);
    }
    if (_probes.isNotEmpty) await Future.any(_probes.values);
    // A different reply may already have started a download. Wait until it
    // settles before deciding whether another discovery round is needed.
    await _waking;
  }

  /// Import an app-owned staged copy; each piece and the complete file are
  /// verified against the signed manifest before reporting completion.
  Future<File> seedExisting(String path) {
    if (_seeding != null || _evicting != null) {
      return Future.error(StateError('Group file cache is busy.'));
    }
    return _seeding = _seedExisting(
      path,
      _cache,
    ).whenComplete(() => _seeding = null);
  }

  Future<File> _seedExisting(String path, Object cache) async {
    final signed = _service.authorizeRecipient != null;
    final proof = signed ? await _recipientPermit(null) : null;
    bool current() => _live(cache) && (!signed || proof?.call() == true);
    Future<bool> authorized() async =>
        current() &&
        (signed || await _service.authorizeEvent(event)) &&
        current();
    if (!await authorized()) {
      throw StateError('Group attachment is not authorized.');
    }
    final input = await File(path).open();
    try {
      if (await input.length() != manifest.sizeBytes) {
        throw const FormatException('Group file size mismatch.');
      }
      for (var piece = 0; piece < manifest.pieceHashes.length; piece++) {
        final bytes = await input.read(manifest.lengthOf(piece));
        if (!await authorized()) {
          throw StateError('Group attachment is not authorized.');
        }
        await store.writePiece(piece, bytes, stillWanted: current);
      }
      if (await input.length() != manifest.sizeBytes) {
        throw const FormatException('Group file size mismatch.');
      }
    } finally {
      await input.close();
    }
    if (!await authorized() ||
        !await download.recoverLocal(seeded: true) ||
        !current()) {
      throw download.lastError ?? StateError('Group file assembly failed.');
    }
    return download.completedFile!;
  }

  void removeProvider(String peer) {
    _providerTurns.remove(peer);
    download.scheduler.removeProvider(peer);
    transport.interruptAvailability(peer: peer);
    transport.interruptPieces(peer: peer);
  }

  /// Invoke after discovery, route, membership or storage policy changes.
  /// Remember wakeups arriving during an active batch to avoid lost resumes.
  Future<void> wake() {
    if (_closed ||
        _service._closed ||
        _evicting != null ||
        _pauseRequested ||
        _preferences.paused) {
      return Future.value();
    }
    _wakeRequested = true;
    return _waking ??= _pump().whenComplete(() => _waking = null);
  }

  Future<void> _pump() async {
    while (_wakeRequested &&
        !_closed &&
        !_pauseRequested &&
        !_preferences.paused) {
      _wakeRequested = false;
      await download.resume();
    }
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    _cache = Object();
    _permits.clear();
    _providerTurns.clear();
    download.pause();
    await Future.wait<void>([
      transport.close(),
      ..._probes.values,
      ?_waking,
      ?_evicting,
      if (_seeding case final seed?)
        seed.then<void>((_) {}, onError: (Object _) {}),
      _settings,
    ]);
  }
}
