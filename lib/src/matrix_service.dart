import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'matrix_oauth.dart';
import 'matrix_timeline.dart';
import 'posix_permissions.dart';

/// What [MatrixClientService] needs from the native client; tests supply a
/// fake.
abstract interface class MatrixNativeApi {
  Future<Map<String, dynamic>> request(
    String op, [
    Map<String, Object?> parameters,
    Duration timeout,
  ]);

  Stream<Map<String, dynamic>> get events;
}

/// A library-backed client has a process-wide event queue. A service
/// borrows a private connection to it for exactly one local profile.
abstract interface class MatrixProfileApi implements MatrixNativeApi {
  MatrixProfileApi forProfile();
  void dispose();
}

class MatrixRoom {
  MatrixRoom({
    required this.roomId,
    required this.name,
    required this.direct,
    required this.encrypted,
    required this.invited,
    required this.unread,
    required this.highlight,
    this.members = 0,
    this.directTargets = const [],
  });

  factory MatrixRoom.fromJson(Map<String, dynamic> json) => MatrixRoom(
    roomId: json['roomId'] as String,
    name: (json['name'] as String?)?.trim().isNotEmpty == true
        ? json['name'] as String
        : json['roomId'] as String,
    direct: json['direct'] == true,
    encrypted: json['encrypted'] == true,
    invited: json['invited'] == true,
    unread: (json['unread'] as num?)?.toInt() ?? 0,
    highlight: (json['highlight'] as num?)?.toInt() ?? 0,
    members: (json['members'] as num?)?.toInt() ?? 0,
    directTargets: [
      for (final target in json['directTargets'] as List? ?? const [])
        if (target is String) target,
    ],
  );

  final String roomId;
  final String name;
  final bool direct;
  final bool encrypted;
  final bool invited;
  final int unread;
  final int highlight;

  /// Joined members, as the homeserver last reported.
  final int members;

  /// Who a direct chat is with (Matrix user ids).
  final List<String> directTargets;
}

enum MatrixClientState { signedOut, signingIn, ready, error }

/// The server asks for the account password to continue.
class MatrixPasswordRequired implements Exception {
  const MatrixPasswordRequired();

  @override
  String toString() => 'The Matrix server asks for your account password.';
}

/// The full Matrix client for the app: session, rooms, timelines and
/// sending. The native client owns the only `/sync` for the Matrix device.
class MatrixClientService extends ChangeNotifier {
  MatrixClientService({
    required MatrixNativeApi api,
    required Future<({String path, String passphrase})> Function() store,
    required Future<void> Function(Map<String, dynamic>? session) onSession,
    void Function(Map<String, dynamic> event)? onToDevice,
  }) : _api = api is MatrixProfileApi ? api.forProfile() : api,
       _store = store,
       _onSession = onSession,
       _onToDevice = onToDevice {
    _events = _api.events.listen(_handleEvent);
  }

  MatrixNativeApi _api;
  final Future<({String path, String passphrase})> Function() _store;
  final Future<void> Function(Map<String, dynamic>? session) _onSession;
  final void Function(Map<String, dynamic> event)? _onToDevice;
  late StreamSubscription<Map<String, dynamic>> _events;

  MatrixClientState _state = MatrixClientState.signedOut;
  Map<String, dynamic>? _session;
  Object? _sessionIncarnation;
  Object? _writingSession;
  Object? _accountChange;
  Object? _revocationTurn;
  int _roomRequestSequence = 0;
  String? _lastError;
  final Map<String, MatrixRoom> _rooms = {};
  List<MatrixRoom>? _orderedRooms;
  final Map<String, Object> _roomIncarnations = {};
  final Map<String, MatrixTimeline> _timelines = {};
  final Map<String, String?> _olderFrom = {};
  final Set<String> _exhausted = {};
  final _pages = <String, ({bool preview, Future<bool> page})>{};
  Timer? _roomRefresh;
  bool _roomRefreshPending = false;
  MatrixOAuthLoopback? _browserSignIn;
  Object? _browserOwner;
  Object? _browserCancelled;
  final _verification = StreamController<Map<String, dynamic>>.broadcast();

  /// Interactive verification: `verification_request` (another session asks
  /// to verify this one) and `verification` with a `state` of `ready`,
  /// `emojis` (with the seven emojis to compare), `done` or `cancelled`.
  Stream<Map<String, dynamic>> get verificationEvents => _verification.stream;
  bool _disposed = false;

  MatrixClientState get state => _state;
  String? get userId => _session?['userId'] as String?;
  String? get deviceId => _session?['deviceId'] as String?;
  Map<String, dynamic>? get session =>
      _session == null ? null : Map.unmodifiable(_session!);
  String? get lastError => _lastError;
  bool get signedIn => _state == MatrixClientState.ready;

  bool get canRetryRestore =>
      !_disposed &&
      _revocationTurn == null &&
      _lastError != null &&
      (_state == MatrixClientState.signedOut || _state == MatrixClientState.error);

  /// Opaque identity for one locally active session, never credentials.
  Object? get sessionIncarnation => signedIn ? _sessionIncarnation : null;

  /// A carrier attachment may outlive the account behind the native client.
  /// Only a live matching sign-in can own new sends, even during revocation.
  Object? sessionIncarnationFor(String user, String device, Uri homeserver) {
    final current = _session;
    final server = current?['homeserver'];
    if (server is! String ||
        current?['userId'] != user ||
        current?['deviceId'] != device ||
        (server != homeserver.toString() && Uri.tryParse(server) != homeserver)) {
      return null;
    }
    return sessionIncarnation;
  }

  /// Preserve the independent, growable list used by existing callers.
  List<MatrixRoom> get rooms => orderedRooms.toList();

  /// Joined rooms first by unread count, then invites. Timeline notifications
  /// and filter edits reuse the order of the last accepted room summaries.
  List<MatrixRoom> get orderedRooms => _orderedRooms ??= List.unmodifiable(
    _rooms.values.toList()
      ..sort((left, right) {
        if (left.invited != right.invited) return left.invited ? 1 : -1;
        return right.unread.compareTo(left.unread);
      }),
  );

  MatrixRoom? room(String roomId) => _rooms[roomId];

  /// Stable across summary refreshes, retired on observed removal or invite change.
  Object? roomIncarnation(String roomId) => _roomIncarnations[roomId];

  /// Read an already loaded timeline without creating one as a side effect.
  MatrixTimeline? loadedTimeline(String roomId) => _timelines[roomId];

  MatrixTimeline timeline(String roomId) =>
      _timelines.putIfAbsent(roomId, MatrixTimeline.new);

  bool hasOlder(String roomId) => !_exhausted.contains(roomId);

  // An interrupted login might already have installed a native client.
  // Give the next attempt a fresh queue reader even if it is cancelled
  // before ever sending a command of its own.
  void _retirePendingConnection() {
    if (_api case final MatrixProfileApi api) {
      unawaited(_events.cancel());
      api.dispose();
      _api = api.forProfile();
      _events = _api.events.listen(_handleEvent);
    }
  }

  /// Called before resolving a new homeserver. A previous sign-in cannot
  /// publish its session during discovery or after a cancelled replacement.
  void supersedePendingSignIn() {
    if (_disposed || _state != MatrixClientState.signingIn) return;
    _accountChange = Object();
    _sessionIncarnation = null;
    _browserSignIn?.cancel();
    _retirePendingConnection();
    _setState(
      _session == null ? MatrixClientState.signedOut : MatrixClientState.error,
    );
  }

  Object _beginLogin() {
    if (_disposed) throw StateError('Matrix is closed.');
    if (_state == MatrixClientState.signingIn) _retirePendingConnection();
    final owner = _accountChange = Object();
    _browserSignIn?.cancel();
    _revocationTurn = null;
    _sessionIncarnation = null;
    _roomRefresh?.cancel();
    _setState(MatrixClientState.signingIn);
    return owner;
  }

  bool _owns(Object owner) => !_disposed && identical(_accountChange, owner);

  Future<void> signInWithPassword({
    required String homeserver,
    required String user,
    required String password,
    String? deviceId,
  }) async {
    final owner = _beginLogin();
    try {
      final store = await _store();
      if (!_owns(owner)) return;
      final session = await _api.request('login_password', {
        'storePath': store.path,
        'passphrase': store.passphrase,
        'homeserver': homeserver,
        'user': user,
        'password': password,
        'deviceId': ?deviceId,
      });
      if (_owns(owner)) await _started(owner, session);
    } catch (error) {
      if (!_owns(owner)) return;
      _fail(error);
      rethrow;
    }
  }

  /// Signs in through the account server's own page in the browser: the
  /// only way into accounts that use single sign-on or the Matrix
  /// Authentication Service. [openUrl] shows the page; the browser comes
  /// back to a loopback listener.
  Future<void> signInWithBrowser({
    required String homeserver,
    required Future<void> Function(Uri url) openUrl,
    String? deviceId,
    Duration timeout = const Duration(minutes: 10),
  }) async {
    final owner = _beginLogin();
    _browserOwner = owner;
    bool current() {
      if (!_owns(owner)) return false;
      if (identical(_browserCancelled, owner)) {
        throw StateError('The browser sign-in was cancelled.');
      }
      return true;
    }

    MatrixOAuthLoopback? loopback;
    try {
      loopback = await MatrixOAuthLoopback.bind();
      if (!current()) return;
      _browserSignIn = loopback;
      final store = await _store();
      if (!current()) return;
      final started = await _api.request('oauth_start', {
        'storePath': store.path,
        'passphrase': store.passphrase,
        'homeserver': homeserver,
        'redirectUri': loopback.redirectUri.toString(),
        'deviceId': ?deviceId,
      });
      if (!current()) return;
      final url = Uri.parse(started['url'] as String);
      loopback.expectStateOf(url);
      await openUrl(url);
      final callback = await loopback.callback.timeout(
        timeout,
        onTimeout: () =>
            throw TimeoutException('The browser sign-in timed out.'),
      );
      if (!current()) return;
      final session = await _api.request('oauth_finish', {
        'callbackUrl': callback.toString(),
      });
      if (!current()) return;
      _browserOwner = null;
      await _started(owner, session);
    } catch (error) {
      if (!_owns(owner)) return;
      if (_api is! MatrixProfileApi || !identical(_browserCancelled, owner)) {
        unawaited(
          _api
              .request('oauth_abort')
              .catchError((Object _) => <String, dynamic>{}),
        );
      }
      if (identical(_browserCancelled, owner)) {
        final cancelled = StateError('The browser sign-in was cancelled.');
        _fail(cancelled);
        throw cancelled;
      }
      _fail(error);
      rethrow;
    } finally {
      if (identical(_browserOwner, owner)) _browserOwner = null;
      if (identical(_browserCancelled, owner)) _browserCancelled = null;
      if (identical(_browserSignIn, loopback)) _browserSignIn = null;
      unawaited(loopback?.close());
    }
  }

  /// Stops waiting for the browser.
  void cancelBrowserSignIn() {
    final owner = _browserOwner;
    if (owner == null || !_owns(owner) || identical(_browserCancelled, owner)) {
      return;
    }
    _browserCancelled = owner;
    _browserSignIn?.cancel();
    _retirePendingConnection();
  }

  bool get browserSignInPending =>
      _browserOwner != null && identical(_browserOwner, _accountChange);

  /// Resumes a stored session (startup, or migrating the carrier's device).
  Future<void> restore(Map<String, dynamic> session) async {
    final owner = _beginLogin();
    try {
      final store = await _store();
      if (!_owns(owner)) return;
      final restored = await _api.request('restore', {
        'storePath': store.path,
        'passphrase': store.passphrase,
        'session': session,
      });
      if (_owns(owner)) await _started(owner, restored);
    } catch (error) {
      if (!_owns(owner)) return;
      _fail(error);
      rethrow;
    }
  }

  // A refresh can arrive while the very first vault write is pending.
  // Keep one writer for this login and only its newest pending value.
  Future<void> _persistSession(Object incarnation) async {
    if (identical(_writingSession, incarnation)) return;
    _writingSession = incarnation;
    try {
      while (identical(incarnation, _sessionIncarnation)) {
        final value = _session!;
        try {
          await _onSession(value);
        } catch (_) {
          if (identical(value, _session)) rethrow;
        }
        if (identical(value, _session)) break;
      }
    } finally {
      if (identical(_writingSession, incarnation)) _writingSession = null;
    }
  }

  Future<void> _started(Object owner, Map<String, dynamic> session) async {
    // A successful new login must not expose the preceding account's rooms.
    _clearLocal();
    final incarnation = Object();
    _sessionIncarnation = incarnation;
    _session = session;
    try {
      await _persistSession(incarnation);
      if (!_owns(owner) || !identical(_sessionIncarnation, incarnation)) return;
      await _api.request('start_sync');
    } catch (_) {
      if (!_owns(owner) || !identical(_sessionIncarnation, incarnation)) return;
      rethrow;
    }
    if (!_owns(owner) || !identical(_sessionIncarnation, incarnation)) return;
    _lastError = null;
    _setState(MatrixClientState.ready);
    try {
      await refreshRooms();
    } catch (_) {
      if (!_owns(owner) || !identical(_sessionIncarnation, incarnation)) return;
      rethrow;
    }
  }

  /// Revokes this device on the server, then drops it locally. When the
  /// server cannot be reached the session is kept (it is still valid there)
  /// and the error is thrown; [force] drops it locally regardless.
  Future<void> signOut({bool force = false}) async {
    if (_disposed) return;
    final owner = _accountChange = Object();
    _browserSignIn?.cancel();
    final store = await _store();
    if (!_owns(owner)) return;
    final root = {'storePath': store.path};
    if (force) {
      await _api.request('forget', root).catchError((Object _) => _none);
    } else {
      try {
        await _api.request('logout', root);
      } catch (error) {
        if (!_owns(owner)) return;
        final text = '$error';
        if (text.contains('M_UNKNOWN_TOKEN')) {
          // Already revoked: nothing left to do on the server.
          await _api.request('forget', root).catchError((Object _) => _none);
        } else if (text.contains('not signed in to Matrix') &&
            _session != null) {
          // The native side never resumed (for example the restore at
          // startup failed); resume it to revoke the token.
          await _api.request('restore', {
            ...root,
            'passphrase': store.passphrase,
            'session': _session,
          });
          if (!_owns(owner)) return;
          await _api.request('logout', root);
        } else {
          _lastError = text;
          _notify();
          rethrow;
        }
      }
    }
    if (!_owns(owner)) return;
    _clearLocal();
    await _onSession(null);
    if (!_owns(owner)) return;
    _setState(MatrixClientState.signedOut);
  }

  static const Map<String, dynamic> _none = {};

  void _clearLocal() {
    _roomRefresh?.cancel();
    _roomRefresh = null;
    _roomRefreshPending = false;
    _revocationTurn = null;
    _sessionIncarnation = null;
    _roomRequestSequence++;
    _previewed.clear();
    _pages.clear();
    _session = null;
    _orderedRooms = null;
    _rooms.clear();
    _roomIncarnations.clear();
    _timelines.clear();
    _olderFrom.clear();
    _exhausted.clear();
  }

  /// Where decrypted media is cached: inside this login's store, so it goes
  /// with the store at sign-out and never sits in a shared temp directory.
  Future<Directory?> mediaCacheDirectory() async {
    final owner = sessionIncarnation;
    if (owner == null) return null;
    final name = _session?['store'] as String? ?? '';
    if (name.isNotEmpty && !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(name)) {
      throw const FileSystemException('Invalid Matrix store.');
    }
    final store = await _store();
    if (!identical(owner, sessionIncarnation)) return null;
    final login = name.isEmpty ? store.path : '${store.path}/$name';
    final directory = Directory('$login/media-cache');
    for (final path in {store.path, login, directory.path}) {
      final type = await FileSystemEntity.type(path, followLinks: false);
      if (!identical(owner, sessionIncarnation)) return null;
      if (type == FileSystemEntityType.notFound) {
        await Directory(path).create();
      } else if (type != FileSystemEntityType.directory) {
        throw const FileSystemException('Invalid Matrix media directory.');
      }
    }
    if (!identical(owner, sessionIncarnation)) return null;
    if ((Platform.isLinux || Platform.isMacOS) &&
        (await setPosixMode(directory.path, 0x1c0)).exitCode != 0) {
      throw const FileSystemException('Cannot protect Matrix media.');
    }
    return identical(owner, sessionIncarnation) ? directory : null;
  }

  Future<void> refreshRooms() async {
    final session = sessionIncarnation;
    if (session == null || _disposed) return;
    final sequence = ++_roomRequestSequence;
    final result = await _api.request('rooms');
    if (_disposed || !identical(sessionIncarnation, session) ||
        sequence != _roomRequestSequence) {
      return;
    }
    final next = {
      for (final room in (result['rooms'] as List? ?? const [])
          .whereType<Map<String, dynamic>>().map(MatrixRoom.fromJson))
        room.roomId: room,
    };
    final incarnations = <String, Object>{
      for (final entry in next.entries)
        entry.key: _rooms[entry.key]?.invited == entry.value.invited
            ? (_roomIncarnations[entry.key] ?? Object())
            : Object(),
    };
    // A room ID can be reused after leaving, or switch between invited
    // and joined. Its cursor and local contents belong to one membership.
    for (final entry in _roomIncarnations.entries) {
      if (identical(incarnations[entry.key], entry.value)) continue;
      _pages.remove(entry.key);
      _timelines.remove(entry.key);
      _olderFrom.remove(entry.key);
      _exhausted.remove(entry.key);
      _previewed.remove(entry.key);
    }
    _orderedRooms = null;
    _rooms..clear()..addAll(next);
    _roomIncarnations..clear()..addAll(incarnations);
    _notify();
    unawaited(_prefetchPreviews());
  }

  final Set<String> _previewed = {};
  bool _prefetching = false;
  bool _previewsPending = false;

  /// Loads a short first page for rooms nothing has been seen in yet, a few
  /// at a time, so the chat list shows each room's latest message instead
  /// of a placeholder.
  Future<void> _prefetchPreviews() async {
    if (_prefetching) {
      _previewsPending = true;
      return;
    }
    _previewsPending = false;
    _prefetching = true;
    final session = sessionIncarnation;
    try {
      final pending = [
        for (final room in _rooms.values)
          if (!room.invited &&
              (loadedTimeline(room.roomId)?.isEmpty ?? true) &&
              _previewed.add(room.roomId))
            (room.roomId, _roomIncarnations[room.roomId]),
      ];
      const parallel = 4;
      for (var start = 0; start < pending.length; start += parallel) {
        if (_disposed || session == null || !identical(sessionIncarnation, session)) return;
        await Future.wait([
          for (final entry in pending.skip(start).take(parallel))
            if (_rooms[entry.$1]?.invited == false &&
                identical(_roomIncarnations[entry.$1], entry.$2))
              _page(entry.$1, 10, preview: true).catchError((Object _) {
                if (identical(_roomIncarnations[entry.$1], entry.$2)) {
                  _previewed.remove(entry.$1);
                }
                return false;
              }),
        ]);
      }
    } finally {
      _prefetching = false;
      if (!_disposed && _previewsPending && sessionIncarnation != null) {
        unawaited(_prefetchPreviews());
      }
    }
  }

  /// Whether join, leave and profile-change events show in rooms.
  bool get showMembershipEvents => _showMembershipEvents;
  bool _showMembershipEvents = false;
  set showMembershipEvents(bool value) {
    if (value == _showMembershipEvents) return;
    _showMembershipEvents = value;
    _notify();
  }

  /// The newest item the room screen would show, for previews.
  MatrixTimelineItem? lastVisible(String roomId) =>
      loadedTimeline(roomId)?.lastVisible(showMembership: _showMembershipEvents);

  /// Loads the next page of older events; returns false at the start of
  /// the room's history.
  Future<bool> loadOlder(String roomId, {int limit = 30}) =>
      _page(roomId, limit, preview: false);

  // The room screen may supersede a short background preview at the same
  // cursor. Repeated foreground requests share the outstanding operation.
  Future<bool> _page(String roomId, int limit, {required bool preview}) {
    if (_disposed || _exhausted.contains(roomId)) return Future.value(false);
    final active = _pages[roomId];
    if (active != null && (preview || !active.preview)) return active.page;

    final before = timeline(roomId);
    final session = sessionIncarnation;
    final result = Completer<bool>();
    _pages[roomId] = (preview: preview, page: result.future);
    bool ownsPage() => identical(_pages[roomId]?.page, result.future);
    bool current() =>
        !_disposed &&
        ownsPage() &&
        identical(sessionIncarnation, session) &&
        identical(before, _timelines[roomId]);

    Future<bool> fetch() async {
      try {
        final page = await _api.request('messages', {
          'roomId': roomId,
          'limit': limit,
          'from': ?_olderFrom[roomId],
        });
        if (!current()) return hasOlder(roomId);
        final events = (page['events'] as List? ?? const [])
            .whereType<Map<String, dynamic>>()
            .toList();
        final end = page['end'] as String?;
        before.prependPage(events);
        // A filtered /messages page can be empty before history ends.
        // Leave the next request to the caller, but never repeat a cursor.
        final more = end != null && end != _olderFrom[roomId];
        _olderFrom[roomId] = end;
        if (!more) _exhausted.add(roomId);
        _pages.remove(roomId);
        _notify();
        return more;
      } catch (_) {
        if (!current()) return hasOlder(roomId);
        rethrow;
      } finally {
        if (ownsPage()) _pages.remove(roomId);
      }
    }

    result.complete(fetch());
    return result.future;
  }

  Future<String> sendText(String roomId, String body, {String? replyTo}) =>
      _sendMessage(roomId, {
        'msgtype': 'm.text',
        'body': body,
        if (replyTo != null)
          'm.relates_to': {
            'm.in_reply_to': {'event_id': replyTo},
          },
      });

  Future<String> edit(String roomId, String eventId, String body) =>
      _sendMessage(roomId, {
        'msgtype': 'm.text',
        'body': '* $body',
        'm.new_content': {'msgtype': 'm.text', 'body': body},
        'm.relates_to': {'rel_type': 'm.replace', 'event_id': eventId},
      });

  /// Adds [key] to [eventId], or takes this user's reaction back when it is
  /// already there.
  Future<void> toggleReaction(String roomId, String eventId, String key) async {
    final own = userId == null
        ? null
        : timeline(roomId).reactionEventId(eventId, key, userId!);
    if (own != null) {
      await redact(roomId, own);
    } else {
      await react(roomId, eventId, key);
    }
  }

  Future<String> react(String roomId, String eventId, String key) async {
    final sent = await _api.request('send_raw', {
      'roomId': roomId,
      'type': 'm.reaction',
      'content': {
        'm.relates_to': {
          'rel_type': 'm.annotation',
          'event_id': eventId,
          'key': key,
        },
      },
    });
    return sent['eventId'] as String;
  }

  Future<void> redact(String roomId, String eventId, {String? reason}) =>
      _api.request('redact', {
        'roomId': roomId,
        'eventId': eventId,
        'reason': ?reason,
      });

  Future<String> sendFile(
    String roomId, {
    required String path,
    required String name,
    String? mimeType,
  }) async {
    final sent = await _api.request('send_file', {
      'roomId': roomId,
      'path': path,
      'name': name,
      'mimeType': ?mimeType,
    }, const Duration(minutes: 10));
    return sent['eventId'] as String;
  }

  /// Downloads (and decrypts) media to [path]; with a size, a thumbnail.
  Future<void> download(
    Map<String, dynamic> media,
    String path, {
    int? width,
    int? height,
  }) => _api.request('download', {
    'source': media,
    'path': path,
    'width': ?width,
    'height': ?height,
  }, const Duration(minutes: 10));

  Future<void> markRead(String roomId, String eventId) =>
      _api.request('read_receipt', {'roomId': roomId, 'eventId': eventId});

  Future<void> join(String roomId) async {
    await _api.request('join', {'roomId': roomId});
    await refreshRooms();
  }

  Future<void> leave(String roomId) async {
    await _api.request('leave', {'roomId': roomId});
    await refreshRooms();
  }

  Future<String> createDirectMessage(String userId) async {
    final created = await _api.request('create_dm', {'userId': userId});
    await refreshRooms();
    return created['roomId'] as String;
  }

  Future<String?> displayName(String roomId, String userId) async {
    final member = await _api.request('member', {
      'roomId': roomId,
      'userId': userId,
    });
    return member['displayName'] as String?;
  }

  /// Secret storage and key backup state, e.g. `Enabled`, `Disabled`,
  /// `Incomplete`, plus whether cross-signing is fully set up.
  Future<({String recovery, bool crossSigning})> recoveryState() async {
    final state = await _api.request('recovery_state');
    return (
      recovery: state['recovery'] as String? ?? 'Unknown',
      crossSigning: state['crossSigning'] == true,
    );
  }

  /// Sets up cross-signing, secret storage and key backup; returns the
  /// recovery key the user must keep.
  /// Throws a [MatrixPasswordRequired] when the server wants the account
  /// password before accepting the first cross-signing keys.
  Future<String> enableRecovery({String? password}) async {
    try {
      final result = await _api.request('enable_recovery', {
        'password': ?password,
      });
      return result['recoveryKey'] as String;
    } catch (error) {
      if ('$error'.contains('M_CONEST_NEEDS_PASSWORD')) {
        throw const MatrixPasswordRequired();
      }
      rethrow;
    }
  }

  /// Unlocks secret storage with a recovery key, restoring encrypted
  /// history keys on this device.
  Future<void> recover(String recoveryKey) async {
    final session = sessionIncarnation;
    await _api.request('recover', {'recoveryKey': recoveryKey.trim()});
    if (!_disposed && identical(session, sessionIncarnation)) resetTimelines();
  }

  /// Drops loaded timelines so they reload: messages that could not be
  /// decrypted before recovery or verification can be now.
  void resetTimelines() {
    _previewed.clear();
    _pages.clear();
    _timelines.clear();
    _olderFrom.clear();
    _exhausted.clear();
    _notify();
  }

  /// Asks another signed-in session of this account to verify this one;
  /// returns the flow id to follow on [verificationEvents].
  Future<String> verifyOwnSession() async {
    final result = await _api.request('verify_own_session');
    return result['flowId'] as String;
  }

  /// Starts verifying another user [userId] (in a direct chat with them,
  /// as Element does); returns the flow id to follow on
  /// [verificationEvents].
  Future<String> verifyUser(String userId) async {
    final reply = await _api.request('verify_user', {'userId': userId});
    return reply['flowId'] as String;
  }

  /// Whether [userId] is verified, and whether they can be (they have set
  /// up cross-signing).
  Future<({bool verified, bool crossSigning})> userVerification(
    String userId,
  ) async {
    final reply = await _api.request('user_verified', {'userId': userId});
    return (
      verified: reply['verified'] == true,
      crossSigning: reply['crossSigning'] == true,
    );
  }

  Future<void> acceptVerification(String userId, String flowId) =>
      _api.request('verification_accept', {'userId': userId, 'flowId': flowId});

  Future<void> startEmojiVerification(String userId, String flowId) => _api
      .request('verification_start_sas', {'userId': userId, 'flowId': flowId});

  Future<void> confirmVerification(
    String userId,
    String flowId, {
    required bool match,
  }) => _api.request(match ? 'verification_confirm' : 'verification_mismatch', {
    'userId': userId,
    'flowId': flowId,
  });

  Future<void> cancelVerification(String userId, String flowId) =>
      _api.request('verification_cancel', {'userId': userId, 'flowId': flowId});

  /// Plain to-device message (used by the Conest carrier).
  Future<void> sendToDevice({
    required String type,
    required String userId,
    required String deviceId,
    required Map<String, Object?> content,
    String? transactionId,
  }) => _api.request('send_to_device', {
    'type': type,
    'userId': userId,
    'deviceId': deviceId,
    'content': content,
    'transactionId': ?transactionId,
  });

  Future<String> _sendMessage(
    String roomId,
    Map<String, Object?> content,
  ) async {
    final sent = await _api.request('send_raw', {
      'roomId': roomId,
      'type': 'm.room.message',
      'content': content,
    });
    return sent['eventId'] as String;
  }

  // A busy sync stream must not keep pushing the first refresh back.
  // While a read is running, collapse later changes into one follow-up.
  void _queueRoomRefresh() {
    final session = sessionIncarnation;
    if (_disposed || session == null) return;
    if (_roomRefresh != null) {
      if (!_roomRefresh!.isActive) _roomRefreshPending = true;
      return;
    }
    _roomRefresh = Timer(const Duration(milliseconds: 300), () async {
      if (!identical(sessionIncarnation, session)) return;
      await refreshRooms().catchError((Object _) {});
      if (!identical(sessionIncarnation, session)) return;
      _roomRefresh = null;
      if (_roomRefreshPending) {
        _roomRefreshPending = false;
        _queueRoomRefresh();
      }
    });
  }

  void _handleEvent(Map<String, dynamic> event) {
    if (_disposed || (_accountChange != null && _sessionIncarnation == null)) {
      return;
    }
    switch (event['type']) {
      case 'sync':
        _lastError = null;
        _queueRoomRefresh();
      case 'timeline':
        final roomId = event['roomId'];
        if (roomId is! String) return;
        final events = (event['events'] as List? ?? const [])
            .whereType<Map<String, dynamic>>();
        if (event['limited'] == true) {
          // A gap: start over from the newest events; older history
          // reloads on demand.
          _pages.remove(roomId);
          _timelines[roomId] = MatrixTimeline();
          _olderFrom[roomId] = event['prevBatch'] as String?;
          _exhausted.remove(roomId);
        }
        timeline(roomId).appendAll(events);
        _notify();
      case 'sync_error':
        final error = event['error'] as String? ?? '';
        _lastError = error;
        if (_sessionIncarnation != null && error.contains('M_UNKNOWN_TOKEN')) {
          // Signed out elsewhere: stop syncing and drop the session.
          unawaited(_sessionRevoked());
          return;
        }
        _notify();
      case 'session':
        // The SDK may rotate tokens before start_sync returns. Sign-in is
        // still private to the installed session until sync is ready.
        final incarnation = _sessionIncarnation;
        final session = event['session'];
        if (incarnation == null ||
            (!signedIn && _state != MatrixClientState.signingIn) ||
            session is! Map<String, dynamic>) {
          return;
        }
        final token = session['accessToken'];
        if (userId == null ||
            deviceId == null ||
            session['userId'] != userId ||
            session['deviceId'] != deviceId ||
            token is! String ||
            token.isEmpty) {
          return;
        }
        if (session['homeserver'] != _session?['homeserver'] ||
            session['store'] != _session?['store'] ||
            session['oauthClientId'] != _session?['oauthClientId']) {
          // The installed client no longer agrees with our vault. Retire
          // pending sends too, without replacing the saved sign-in.
          _sessionIncarnation = null;
          _roomRequestSequence++;
          _roomRefresh?.cancel();
          _retirePendingConnection();
          _fail('The Matrix account changed. Sign in again.');
          return;
        }
        _session = session;
        unawaited(_persistSession(incarnation).catchError((Object _) {}));
      case 'session_revoked':
        if (_sessionIncarnation != null) unawaited(_sessionRevoked());
      case 'verification_request' || 'verification':
        _verification.add(event);
        if (event['state'] == 'done') resetTimelines();
      case 'to_device':
        final payload = event['event'];
        if (payload is Map<String, dynamic>) _onToDevice?.call(payload);
    }
  }

  Future<void> _sessionRevoked() async {
    if (_sessionIncarnation == null) return;
    final turn = Object();
    _revocationTurn = turn;
    _sessionIncarnation = null;
    _roomRequestSequence++;
    _notify();
    try {
      final store = await _store();
      if (!identical(_revocationTurn, turn)) return;
      await _api.request('forget', {'storePath': store.path});
    } catch (_) {}
    if (!identical(_revocationTurn, turn)) return;
    _clearLocal();
    _revocationTurn = turn;
    await _onSession(null);
    if (!identical(_revocationTurn, turn)) return;
    _lastError = 'The Matrix sign-in expired. Sign in again.';
    _setState(MatrixClientState.signedOut);
  }

  void _fail(Object error) {
    _lastError = '$error';
    _setState(
      _session == null ? MatrixClientState.signedOut : MatrixClientState.error,
    );
  }

  void _setState(MatrixClientState state) {
    _state = state;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _accountChange = null;
    _clearLocal();
    _state = MatrixClientState.signedOut;
    _lastError = null;
    _roomRefresh?.cancel();
    _browserSignIn?.cancel();
    unawaited(_events.cancel());
    if (_api case final MatrixProfileApi api) api.dispose();
    unawaited(_verification.close());
    super.dispose();
  }
}
