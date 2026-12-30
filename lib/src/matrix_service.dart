import 'dart:async';
import 'dart:io';
import 'dart:math' show Random;

import 'package:flutter/foundation.dart';

import 'attachment_safety.dart';
import 'external_attachment.dart';
import 'matrix_account_policy.dart';
import 'matrix_oauth.dart';
import 'matrix_timeline.dart';
import 'posix_permissions.dart';

part 'matrix_accounts.dart';
part 'matrix_draft.dart';
part 'matrix_notifications.dart';
part 'matrix_pins.dart';
part 'matrix_roster.dart';
part 'matrix_recent.dart';
part 'matrix_typing_share.dart';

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

/// A retry is the same submission only while the text, target and active
/// membership are unchanged. Keep one local command ID across timeouts.
final class MatrixTextAttempt {
  MatrixTextAttempt._(
    this._client,
    this._session,
    this._membership,
    this._roomId,
    this.body,
    this._replyTo,
    this._editing,
    this._thread,
    this._draftId,
  );

  final MatrixClientService _client;
  final Object _session;
  final Object _membership;
  final String _roomId;
  final String body;
  final String? _replyTo;
  final String? _editing;
  final MatrixThreadReply? _thread;
  bool _busy = false;
  bool _delivered = false;

  final String? _draftId;
  late final _id = _draftId ?? _transactionId();

  bool get _current =>
      identical(_session, _client.sessionIncarnation) &&
      identical(_membership, _client.roomIncarnation(_roomId)) &&
      _thread?.current(_client.loadedTimeline(_roomId)) != false;

  Future<String> send() async {
    if (_busy || _delivered || !_current) {
      throw StateError('This Matrix message is no longer pending.');
    }
    _busy = true;
    try {
      final result = await _client._sendText(
        _roomId,
        body,
        replyTo: _replyTo,
        editing: _editing,
        thread: _thread,
        transaction: _client._messageCommands ? _id : null,
      );
      _delivered = true;
      return result;
    } finally {
      _busy = false;
    }
  }
}

/// An edit belongs to one visible version of a file. The SDK looks up the
/// original attachment so the editor never sends its path, URL or key.
final class MatrixCaptionEdit {
  MatrixCaptionEdit._(this._client, this._roomId, this._item)
    : _session = _client.sessionIncarnation!,
      _membership = _client.roomIncarnation(_roomId)!,
      _revision = _item.contentRevision,
      fileName = _item.fileName!,
      caption = _item.attachmentCaption;

  final MatrixClientService _client;
  final String _roomId;
  final MatrixTimelineItem _item;
  final Object _session;
  final Object _membership;
  final int _revision;
  final String fileName;
  final String? caption;
  bool _sending = false;
  bool _sent = false;
  String? _lastCaption;
  String? _transaction;

  bool get current =>
      !_sent &&
      identical(_session, _client.sessionIncarnation) &&
      identical(_membership, _client.roomIncarnation(_roomId)) &&
      identical(_client.loadedTimeline(_roomId)?[_item.eventId], _item) &&
      _revision == _item.contentRevision;

  bool canSave(String? next) =>
      current &&
      !_sending &&
      next != caption &&
      next != fileName &&
      (next == null || next.trim().isNotEmpty);

  Future<void> save(String? next) async {
    if (!canSave(next) || !_client.canEditCaption(_roomId, _item)) {
      throw StateError('This Matrix caption is no longer editable.');
    }
    // Reuse the transaction after a lost response only for the same edit.
    if (_transaction == null || next != _lastCaption) {
      _transaction = _transactionId();
      _lastCaption = next;
    }
    _sending = true;
    try {
      final result = await _client._api.request('edit_attachment_caption', {
        'roomId': _roomId,
        'eventId': _item.eventId,
        'caption': next, // Explicit null removes an existing caption.
        'transaction': _transaction,
      });
      final eventId = result['eventId'];
      if (eventId is! String || eventId.isEmpty) {
        throw StateError('Missing Matrix edit confirmation.');
      }
      _sent = true;
    } finally {
      _sending = false;
    }
  }
}

/// A single-use confirmation tied to one Matrix login. A lost response
/// cannot be retried by resubmitting the same review.
final class MatrixRoomPlan {
  MatrixRoomPlan._(this._session, this.owner, this.name, this.invitees);

  final Object _session;
  final String owner;
  final String name;
  final List<String> invitees;
  bool _submitted = false;
}

/// A single, explicit Conest handoff. No generic room-send fallback may
/// consume this text if the target or membership can no longer be verified.
final class MatrixDirectHandoff {
  MatrixDirectHandoff._(
    this._client,
    this._session,
    this._membership,
    this._roomId,
    this._target,
  );

  final MatrixClientService _client;
  final Object _session;
  final Object _membership;
  final String _roomId;
  final String _target;
  bool _submitted = false;

  bool get _current {
    final room = _client.room(_roomId);
    return identical(_session, _client.sessionIncarnation) &&
        identical(_membership, _client.roomIncarnation(_roomId)) &&
        room != null &&
        room.encrypted &&
        room.directPartner == _target;
  }

  Future<void> send(String body) async {
    if (_submitted || !_current || body.trim().isEmpty) {
      throw StateError('The Matrix direct chat changed.');
    }
    _submitted = true;
    final result = await _client._api.request('send_direct', {
      'roomId': _roomId,
      'userId': _target,
      'body': body,
    });
    if (result['eventId'] is! String || (result['eventId'] as String).isEmpty) {
      throw StateError('The Matrix message was not confirmed.');
    }
  }
}

/// One reviewed departure. The SDK also checks the server membership
/// event, including when a leave and rejoin fit within a single sync.
final class MatrixLeaveReview {
  MatrixLeaveReview._(this._session, this._membership, this._review);

  final Object _session;
  final Object _membership;
  final Map<String, dynamic> _review;
  bool _submitted = false;

  String get roomId => _review['roomId'] as String;
  String get owner => _review['owner'] as String;
  bool get public => _review['public'] == true;
  bool get lastMember => _review['lastMember'] == true;
}

enum MatrixRoomPriority { favorite, normal, low }

class MatrixRoom {
  MatrixRoom({
    required this.roomId,
    required this.name,
    required this.direct,
    required this.encrypted,
    required this.invited,
    required this.unread,
    required this.highlight,
    this.readThrough,
    this.members = 0,
    this.directTargets = const [],
    this.priority,
    this.alias,
    this.public,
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
    readThrough: switch (json) {
      {'unread': int count, 'readThrough': String event}
          when count > 0 &&
              json['invited'] != true &&
              event.startsWith(r'$') &&
              event.length > 1 &&
              event.length <= 255 =>
        event,
      _ => null,
    },
    members: (json['members'] as num?)?.toInt() ?? 0,
    priority: _priorities[json['priority']],
    alias: json['alias'] is String ? json['alias'] as String : null,
    public: json['public'] is bool ? json['public'] as bool : null,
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

  /// The SDK's last active receipt for this account, when known. A
  /// notification count on its own does not locate a message.
  final String? readThrough;
  static final _priorities = MatrixRoomPriority.values.asNameMap();
  final MatrixRoomPriority? priority;
  final String? alias;
  final bool? public;
  late final _name = name.toLowerCase();
  late final _alias = alias?.toLowerCase();
  late final _id = roomId.toLowerCase();

  bool matches(String query) =>
      query.isEmpty ||
      _name.contains(query) ||
      (_alias?.contains(query) ?? false) ||
      (query.startsWith('!') && _id.contains(query));

  /// Joined members, as the homeserver last reported.
  final int members;

  /// Who a direct chat is with (Matrix user ids).
  final List<String> directTargets;

  String? get directPartner =>
      direct &&
          !invited &&
          public != true &&
          members <= 2 &&
          directTargets.length == 1
      ? directTargets.single
      : null;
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
    this.uploadPolicy,
    this.readPrimary,
    this.readAccounts,
    this.writeAccounts,
    this.canSwitchAccounts,
    this.notificationsAllowed,
    this.playbackChanges,
    this.canPlayMedia,
    this.showNotification,
    this.dismissNotification,
    void Function(Map<String, dynamic> event)? onToDevice,
  }) : _api = api is MatrixProfileApi ? api.forProfile() : api,
       _baseStore = store,
       _onSession = onSession,
       _onToDevice = onToDevice {
    _events = _api.events.listen(_handleEvent);
  }

  MatrixNativeApi _api;
  final ExternalAttachmentPolicy? uploadPolicy;
  final Future<({String path, String passphrase})> Function() _baseStore;
  final Map<String, dynamic>? Function()? readPrimary;
  final Map<String, dynamic>? Function()? readAccounts;
  final MatrixAccountsWriter? writeAccounts;
  final bool Function()? canSwitchAccounts;

  late final _accounts = _MatrixAccounts(this);
  _Selection? _personal;
  Object _selectionOwner = Object();
  bool _switching = false;
  bool _suspended = false;
  bool get switchingAccount => _switching;
  bool get personalMatrixAccount => _personal != null;
  bool get personalLoginPending =>
      _personal != null && _personal!.saved == null;
  Object? get selectionIdentity => _personal;
  bool get supportsAccounts => !_disposed && _accounts.available;
  bool get accountListDamaged => supportsAccounts && _accounts.damaged;
  bool get hasInactiveAccounts => readAccounts?.call() != null;
  String? get primaryUserId {
    final id = readPrimary?.call()?['userId'];
    return id is String ? id : null;
  }

  List<MatrixSavedAccount> get personalAccounts =>
      supportsAccounts ? _accounts.saved : const [];
  MatrixSavedAccount? get activePersonalLogin => _personal?.saved;
  Object? get selectionOwner =>
      supportsAccounts &&
          !_switching &&
          _state != MatrixClientState.signingIn &&
          (_revocationTurn == null || _state == MatrixClientState.signedOut) &&
          _notificationStop == null &&
          _notificationChange == null &&
          canSwitchAccounts?.call() == true
      ? _selectionOwner
      : null;

  Future<({String path, String passphrase})> _store() async {
    final personal = personalMatrixAccount;
    final value = await _baseStore();
    // Sibling root: pre-switching binaries only clean the legacy .matrix tree.
    return personal
        ? (path: '${value.path}-personal', passphrase: value.passphrase)
        : value;
  }

  Future<void> _recordSession(
    Map<String, dynamic>? value,
    bool Function() current,
  ) {
    final personal = _personal;
    if (personal == null) return _onSession(value);
    return _accounts.publish(
      personal,
      value,
      () => !_disposed && identical(personal, _personal) && current(),
    );
  }

  Future<void> addPersonalAccount(Object owner) =>
      _changeAccount(owner, _Selection());

  Future<void> resumePersonalAccount(Object owner, MatrixSavedAccount saved) =>
      _changeAccount(owner, _Selection(saved));

  Future<void> leavePersonalAccount() async {
    if (_switching) throw StateError('A Matrix account change is in progress.');
    if (!personalMatrixAccount) return;
    if (selectionOwner == null) throw StateError('Matrix is busy.');
    await _changeAccount(_selectionOwner, null);
  }

  static bool _sameDevice(Map<String, dynamic> a, Map<String, dynamic> b) =>
      const [
        'userId',
        'deviceId',
        'homeserver',
        'store',
        'oauthClientId',
      ].every((field) => a[field] == b[field]);

  Future<void> _changeAccount(Object selection, _Selection? next) async {
    if (!identical(selection, selectionOwner)) return;
    final saved = next?.saved;
    if (next != null &&
        (_accounts.damaged ||
            (saved == null && _accounts.saved.length >= 16) ||
            (saved != null && !_accounts.saved.contains(saved)))) {
      throw StateError('The selected Matrix account changed.');
    }
    _switching = true;
    _revocationTurn = null;
    final owner = _accountChange = Object();
    final live = _sessionIncarnation;
    void requireCurrent() {
      if (!_owns(owner) ||
          !identical(_sessionIncarnation, live) ||
          _revocationTurn != null ||
          canSwitchAccounts?.call() != true) {
        throw StateError('The Matrix account changed.');
      }
    }

    try {
      if (live != null) {
        retireNotifications();
        _setState(MatrixClientState.signingIn);
        requireCurrent();
        if (!_suspended) {
          final active = _session!;
          final suspended = await _api.request('suspend_account', {
            for (final field in const [
              'userId',
              'deviceId',
              'store',
              'homeserver',
            ])
              field: active[field],
          });
          requireCurrent();
          if (!_sameDevice(active, suspended)) {
            throw StateError('The Matrix account changed.');
          }
          _MatrixAccounts._credential(suspended);
          _suspended = true;
          _session = _withAlerts(suspended, _session!['localAlerts'] == true);
        }
        // A failed vault write leaves this login suspended in memory.
        // Another switch retries the same checkpoint before touching the target.
        final stored = personalMatrixAccount
            ? _personal!.saved?._data
            : readPrimary!();
        if (!personalMatrixAccount &&
            (stored == null || !_sameDevice(_session!, stored))) {
          throw StateError('The main Matrix account changed.');
        }
        if (_writingSession != null ||
            stored == null ||
            const [
              'accessToken',
              'refreshToken',
              'localAlerts',
            ].any((key) => _session![key] != stored[key])) {
          await _persistSession(live);
        }
      }
      requireCurrent();
      if (saved != null && !_accounts.saved.contains(saved)) {
        throw StateError('The saved Matrix session changed.');
      }
      _clearLocal();
      _personal = next;
      if (next != null && saved == null) next.atSelection = readAccounts!();
      _state = MatrixClientState.signedOut;
      _lastError = null;
      final data = next == null ? readPrimary!() : saved?._data;
      if (data != null) await _restore(data);
    } catch (error) {
      if (_owns(owner) && _revocationTurn == null) {
        if (!_suspended) {
          _sessionIncarnation = null;
          _retirePendingConnection();
        }
        _fail(error);
      }
      rethrow;
    } finally {
      _switching = false;
      _selectionOwner = Object();
      _notify();
    }
  }

  void _requireLoginTarget(String? deviceId) {
    if (_switching ||
        _suspended ||
        personalMatrixAccount && (!personalLoginPending || deviceId != null)) {
      throw StateError('Select a new Matrix account before signing in.');
    }
  }

  final Future<void> Function(Map<String, dynamic>? session) _onSession;
  final void Function(Map<String, dynamic> event)? _onToDevice;
  late StreamSubscription<Map<String, dynamic>> _events;

  MatrixClientState _state = MatrixClientState.signedOut;
  Map<String, dynamic>? _session;
  Object? _sessionIncarnation;
  ({Object login, Future<void> done})? _writingSession;
  Object? _accountChange;
  Object? _revocationTurn;
  int _roomRequestSequence = 0;
  bool _messageCommands = false;
  final bool Function()? notificationsAllowed;
  /// The media route alone observes call and profile changes. A call
  /// interrupting playback never causes an automatic restart on hangup.
  final Listenable? playbackChanges;
  final bool Function()? canPlayMedia;
  final Future<void> Function(String id, bool silent, bool group)?
  showNotification;
  final Future<void> Function(String id)? dismissNotification;
  bool _notificationSupport = false;
  bool _roomAlerts = false;
  bool _shareTyping = false;
  Object? _notificationChange;
  Object? _notificationStop;
  _MatrixNotifications? _notices;

  bool get supportsNotifications =>
      _notificationSupport &&
      notificationsAllowed != null &&
      showNotification != null &&
      dismissNotification != null;
  bool get notificationsEnabled =>
      supportsNotifications &&
      sessionIncarnation != null &&
      _notificationChange == null &&
      _notificationStop == null &&
      _session?['localAlerts'] == true;

  void retireNotifications() => _notices?.retire();

  MatrixNotificationTarget? takeNotification(String token) =>
      _notices?.take(token);

  Future<void> setNotificationsEnabled(Object login, bool enabled) async {
    if (!supportsNotifications ||
        _notificationChange != null ||
        _notificationStop != null ||
        !identical(sessionIncarnation, login) ||
        enabled == notificationsEnabled) {
      return;
    }
    _notificationChange = login;
    if (!enabled) retireNotifications();
    _session = _withAlerts(_session!, enabled);
    try {
      await _persistSession(login);
    } catch (_) {
      if (identical(login, sessionIncarnation)) {
        // A failed opt-in must not take effect. A failed opt-out stays
        // locally disabled even when the vault cannot yet be updated.
        _session = _withAlerts(_session!, false);
      }
      rethrow;
    } finally {
      if (identical(_notificationChange, login)) {
        _notificationChange = null;
        _notify();
      }
    }
  }

  static Map<String, dynamic> _withAlerts(
    Map<String, dynamic> session,
    bool enabled,
  ) {
    if (enabled) return {...session, 'localAlerts': true};
    if (!session.containsKey('localAlerts')) return session;
    return Map<String, dynamic>.of(session)..remove('localAlerts');
  }

  bool _threads = false;
  bool get supportsThreads => _threads;
  bool _attachmentReplies = false;
  bool _attachmentCaptions = false;
  bool _attachmentCaptionEdits = false;
  bool get supportsAttachmentCaptions => signedIn && _attachmentCaptions;
  bool _directHandoffs = false;
  bool _reviewedLeave = false;
  bool _roomMembers = false;
  bool _roomPins = false;
  final _pinViews = <MatrixRoomPins>{};
  bool _recentHistory = false;
  ({String roomId, Object ticket})? _openHistory;
  bool get canLeaveRoom => _reviewedLeave && sessionIncarnation != null;
  bool _privateRooms = false;
  bool _localDrafts = false;
  Future<void> _draftTail = Future.value();
  bool get canCreatePrivateRoom => _privateRooms && sessionIncarnation != null;
  String? _lastError;
  final Map<String, MatrixRoom> _rooms = {};
  List<MatrixRoom>? _orderedRooms;
  final Map<String, Object> _roomIncarnations = {};
  final _changingPriority = <Object>{};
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
  final _typing = StreamController<Map>.broadcast(sync: true);

  /// No replay and no global redraw. An old subscription cannot follow a
  /// new login or another membership in the same room.
  Stream<List<String>> typingNotifications(String roomId, Object membership) =>
      _typing.stream
          .where((rooms) =>
              sessionIncarnation != null &&
              identical(membership, roomIncarnation(roomId)) &&
              room(roomId)?.invited == false &&
              rooms[roomId] is List)
          .map((rooms) => List.unmodifiable(
                (rooms[roomId] as List).whereType<String>().take(3),
              ));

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
    if (personalMatrixAccount || _switching || server is! String ||
        current?['userId'] != user ||
        current?['deviceId'] != device ||
        (server != homeserver.toString() && Uri.tryParse(server) != homeserver)) {
      return null;
    }
    return sessionIncarnation;
  }

  /// Preserve the independent, growable list used by existing callers.
  List<MatrixRoom> get rooms => orderedRooms.toList();

  /// The SDK bridge orders by priority and then unread count, invites last.
  /// Older builds send an unordered list without tag information.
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
    if (_disposed || _switching || _state != MatrixClientState.signingIn) {
      return;
    }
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
    _selectionOwner = Object();
    retireNotifications();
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
    _requireLoginTarget(deviceId);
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
    _requireLoginTarget(deviceId);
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

  static String _storeName(Object? field) {
    if (field == null || field == '') return '';
    if (field is! String || field.length > 255 ||
        !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(field)) {
      throw const FileSystemException('Invalid Matrix store.');
    }
    return field;
  }

  /// Resumes a stored session (startup, or migrating the carrier's device).
  Future<void> restore(Map<String, dynamic> session) async {
    if (_switching ||
        _suspended ||
        personalMatrixAccount ||
        (readPrimary != null && !identical(session, readPrimary!()))) {
      throw StateError('Select the saved Matrix account before restoring.');
    }
    await _restore(session);
  }

  Future<void> _restore(Map<String, dynamic> session) async {
    // Older libraries use this path directly. Refuse an invalid destination
    // before retiring any live login or dispatching a native request.
    _storeName(session['store']);
    final owner = _beginLogin();
    try {
      final store = await _store();
      if (!_owns(owner)) return;
      final restored = await _api.request('restore', {
        'storePath': store.path,
        'passphrase': store.passphrase,
        'session': session,
      });
      if (!_owns(owner)) return;
      final sameDevice =
          session['userId'] is String &&
          session['deviceId'] is String &&
          session['homeserver'] is String &&
          _sameDevice(session, restored);
      if (personalMatrixAccount && !sameDevice) {
        _retirePendingConnection();
        throw StateError('The Matrix account changed.');
      }
      final alerts = session['localAlerts'] == true && sameDevice;
      await _started(owner, restored, alerts: alerts);
    } catch (error) {
      if (!_owns(owner)) return;
      _fail(error);
      rethrow;
    }
  }

  // A refresh can arrive while the very first vault write is pending.
  // Keep one writer for this login and only its newest pending value.
  Future<void> _persistSession(Object incarnation) {
    final active = _writingSession;
    if (active != null && identical(active.login, incarnation)) {
      return active.done;
    }
    final result = Completer<void>();
    _writingSession = (login: incarnation, done: result.future);
    result.complete(_drainSession(incarnation));
    return result.future;
  }

  Future<void> _drainSession(Object incarnation) async {
    try {
      while (identical(incarnation, _sessionIncarnation)) {
        final value = _session!;
        try {
          await _recordSession(
            value,
            () => identical(incarnation, _sessionIncarnation),
          );
        } catch (_) {
          if (identical(value, _session)) rethrow;
        }
        if (identical(value, _session)) break;
      }
    } finally {
      if (identical(_writingSession?.login, incarnation)) {
        _writingSession = null;
      }
    }
  }

  Future<void> _started(Object owner, Map<String, dynamic> session, {
    bool alerts = false,
  }) async {
    // A successful new login must not expose the preceding account's rooms.
    _clearLocal();
    final incarnation = Object();
    _sessionIncarnation = incarnation;
    _session = _withAlerts(session, alerts);
    try {
      await _persistSession(incarnation);
      if (!_owns(owner) || !identical(_sessionIncarnation, incarnation)) return;
      final started = await _api.request('start_sync');
      if (!_owns(owner) || !identical(_sessionIncarnation, incarnation)) return;
      _messageCommands = started['messageCommands'] == 1;
      _threads = _messageCommands && started['threads'] == 1;
      _attachmentReplies = started['attachmentReplies'] == 1;
      _attachmentCaptions = started['attachmentCaptions'] == 1;
      _attachmentCaptionEdits = started['attachmentCaptionEdits'] == 1;
      _notificationSupport = started['notifications'] == 1;
      _roomAlerts = started['roomAlerts'] == 1;
      _shareTyping = started['shareTyping'] == 1;
      if (supportsNotifications) _notices = _MatrixNotifications(this);
      _directHandoffs = started['directHandoffs'] == 1;
      _reviewedLeave = started['reviewedLeave'] == 1;
      _roomMembers = started['roomMembers'] == 1;
      _roomPins = started['roomPins'] == 1;
      _recentHistory = started['recentHistory'] == 1;
      _privateRooms = started['privateRooms'] == 1;
      _localDrafts = started['localDrafts'] == 1;
    } catch (error) {
      if (!_owns(owner) || !identical(_sessionIncarnation, incarnation)) return;
      if (personalMatrixAccount && error is FormatException) {
        // An ambiguous login must never become a logout or carrier target.
        _retirePendingConnection();
        _clearLocal();
      }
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
    if (_switching) throw StateError('A Matrix account change is in progress.');
    if (personalLoginPending && _session == null) return;
    final owner = _notificationStop = _accountChange = Object();
    retireNotifications();
    try {
      await _signOut(owner, force);
    } finally {
      if (identical(_notificationStop, owner)) _notificationStop = null;
    }
  }

  Future<void> _signOut(Object owner, bool force) async {
    _browserSignIn?.cancel();
    final store = await _store();
    if (!_owns(owner)) return;
    final root = {'storePath': store.path};
    final saved = _personal?.saved;
    if (saved != null && !_accounts.saved.contains(saved)) {
      throw StateError('The saved Matrix session changed.');
    }
    final session = _session ?? saved?._data;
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
            session != null) {
          // The native side never resumed (for example the restore at
          // startup failed); resume it to revoke the token.
          final restored = await _api.request('restore', {
            ...root,
            'passphrase': store.passphrase,
            'session': session,
          });
          if (!_owns(owner)) return;
          if (personalMatrixAccount && !_sameDevice(session, restored)) {
            _retirePendingConnection();
            throw StateError('The Matrix account changed.');
          }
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
    try {
      await _recordSession(null, () => _owns(owner));
    } finally {
      if (_owns(owner)) _setState(MatrixClientState.signedOut);
    }
  }

  static const Map<String, dynamic> _none = {};

  void _clearLocal() {
    _suspended = false;
    _selectionOwner = Object();
    retireNotifications();
    _notices = null;
    _notificationSupport = false;
    _roomAlerts = false;
    _shareTyping = false;
    _notificationStop = null;
    _notificationChange = null;
    _roomRefresh?.cancel();
    _roomRefresh = null;
    _roomRefreshPending = false;
    _revocationTurn = null;
    _sessionIncarnation = null;
    _roomRequestSequence++;
    _previewed.clear();
    _pages.clear();
    _session = null;
    _messageCommands = false;
    _threads = false;
    _attachmentReplies = false;
    _attachmentCaptions = false;
    _attachmentCaptionEdits = false;
    _directHandoffs = false;
    _reviewedLeave = false;
    _roomMembers = false;
    _roomPins = false;
    _pinViews.clear();
    _recentHistory = false;
    _openHistory = null;
    _privateRooms = false;
    _localDrafts = false;
    _draftTail = Future.value();
    _orderedRooms = null;
    _rooms.clear();
    _roomIncarnations.clear();
    _changingPriority.clear();
    _timelines.clear();
    _olderFrom.clear();
    _exhausted.clear();
  }

  /// Where decrypted media is cached: inside this login's store, so it goes
  /// with the store at sign-out and never sits in a shared temp directory.
  Future<Directory?> mediaCacheDirectory() async {
    final owner = sessionIncarnation;
    if (owner == null) return null;
    final name = _storeName(_session?['store']);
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

  void _forgetRoomHistory(String id) {
    _pages.remove(id);
    _timelines.remove(id);
    _olderFrom.remove(id);
    _exhausted.remove(id);
    _previewed.remove(id);
    if (_openHistory?.roomId == id) _openHistory = null;
  }

  // SDK leaves include bans. Waiting for the room list alone misses
  // a complete leave and rejoin between two coalesced refreshes.
  void _leftRooms(Object? ids) {
    if (ids is! List || ids.isEmpty) return;
    var changed = false;
    for (final id in ids.whereType<String>()) {
      _forgetRoomHistory(id);
      _roomIncarnations.remove(id);
      if (_rooms.remove(id) != null) changed = true;
    }
    // A reply already on its way may still name the old membership.
    final request = ++_roomRequestSequence;
    if (!changed) return;
    if (_orderedRooms != null) _orderedRooms = List.unmodifiable(_rooms.values);
    _notices?.refresh(request, checkUnread: false);
    _notify();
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
      _forgetRoomHistory(entry.key);
    }
    _orderedRooms = result['roomOrder'] == 1
        ? List.unmodifiable(next.values)
        : null;
    _rooms..clear()..addAll(next);
    _roomIncarnations..clear()..addAll(incarnations);
    _notices?.refresh(sequence);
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
        if (events.isNotEmpty && _openHistory?.roomId == roomId) {
          _openHistory = null;
        }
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

  Future<T> _draftTurn<T>(Future<T> Function() work) {
    final result = _draftTail.then((_) => work());
    _draftTail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  MatrixRoomDraft? openDraft(String roomId, void Function(bool) onProblem) {
    final membership = roomIncarnation(roomId);
    if (!_localDrafts ||
        sessionIncarnation == null ||
        membership == null ||
        room(roomId)?.invited != false) {
      return null;
    }
    final draft = MatrixRoomDraft._(this, roomId, membership, onProblem);
    unawaited(draft.initial);
    return draft;
  }

  MatrixTextAttempt prepareText(
    String roomId,
    String body, {
    String? replyTo,
    String? editing,
    MatrixThreadReply? thread,
    MatrixTextAttempt? retry,
    MatrixRoomDraft? draft,
  }) {
    final session = sessionIncarnation;
    final membership = roomIncarnation(roomId);
    if (session == null ||
        membership == null ||
        room(roomId)?.invited != false ||
        (replyTo != null && editing != null) ||
        (thread != null && (!supportsThreads ||
            editing != null ||
            replyTo != null ||
            !thread.current(loadedTimeline(roomId))))) {
      throw StateError('This Matrix room is unavailable.');
    }
    if (retry != null &&
        identical(retry._client, this) &&
        retry._current &&
        !retry._delivered &&
        retry._roomId == roomId &&
        retry.body == body &&
        retry._replyTo == replyTo &&
        identical(retry._thread, thread) &&
        retry._editing == editing) {
      return retry;
    }
    final draftId = draft != null &&
            identical(draft._client, this) &&
            draft._roomId == roomId &&
            replyTo == null &&
            thread == null &&
            editing == null
        ? draft._retryId(body)
        : null;
    return MatrixTextAttempt._(
      this, session, membership, roomId, body, replyTo, editing, thread, draftId,
    );
  }

  Future<String> sendText(String roomId, String body, {String? replyTo}) =>
      _sendText(roomId, body, replyTo: replyTo);

  Future<String> edit(String roomId, String eventId, String body) =>
      _sendText(roomId, body, editing: eventId);

  Future<String> _sendText(
    String roomId,
    String body, {
    String? replyTo,
    String? editing,
    MatrixThreadReply? thread,
    String? transaction,
  }) {
    if (thread != null) {
      if (!supportsThreads || !thread.current(loadedTimeline(roomId))) {
        throw StateError('This Matrix thread is unavailable.');
      }
      return _sendCommand({
        'roomId': roomId,
        'kind': 'thread',
        'root': thread.root.eventId,
        'target': thread.target.eventId,
        'fallback': thread.fallback,
        'body': body,
        'transaction': ?transaction,
      });
    }
    if (_messageCommands) {
      return _sendCommand({
        'roomId': roomId,
        'kind': editing != null ? 'edit' : replyTo != null ? 'reply' : 'text',
        'target': ?(editing ?? replyTo),
        'body': body,
        'transaction': ?transaction,
      });
    }
    // Older native libraries only understand raw message-like events.
    if (editing != null) {
      return _sendMessage(roomId, {
        'msgtype': 'm.text',
        'body': '* $body',
        'm.new_content': {'msgtype': 'm.text', 'body': body},
        'm.relates_to': {'rel_type': 'm.replace', 'event_id': editing},
      });
    }
    return _sendMessage(roomId, {
      'msgtype': 'm.text',
      'body': body,
      if (replyTo != null)
        'm.relates_to': {
          'm.in_reply_to': {'event_id': replyTo},
        },
    });
  }

  Future<String> _sendCommand(Map<String, Object?> intent) async {
    final sent = await _api.request('send_message', intent);
    return sent['eventId'] as String;
  }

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
    if (_messageCommands) {
      return _sendCommand({
        'roomId': roomId,
        'kind': 'reaction',
        'target': eventId,
        'key': key,
      });
    }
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

  bool canEditCaption(String roomId, MatrixTimelineItem item) =>
      _attachmentCaptionEdits &&
      signedIn &&
      sessionIncarnation != null &&
      roomIncarnation(roomId) != null &&
      room(roomId)?.invited == false &&
      userId == item.sender &&
      item.sender.isNotEmpty &&
      loadedTimeline(roomId)?.canEditAttachment(item) == true;

  MatrixCaptionEdit? prepareCaptionEdit(
    String roomId,
    MatrixTimelineItem item,
  ) => canEditCaption(roomId, item)
      ? MatrixCaptionEdit._(this, roomId, item)
      : null;

  bool canReplyWithAttachment(
    String roomId, {
    MatrixTimelineItem? replyTo,
    MatrixThreadReply? thread,
  }) {
    if (!_attachmentReplies ||
        sessionIncarnation == null ||
        room(roomId)?.invited != false) {
      return false;
    }
    final timeline = loadedTimeline(roomId);
    if (thread != null) {
      return replyTo == null && supportsThreads && thread.current(timeline);
    }
    return replyTo != null &&
        replyTo.eventId.startsWith(r'$') &&
        identical(timeline?[replyTo.eventId], replyTo) &&
        replyTo.kind != MatrixItemKind.redacted &&
        replyTo.kind != MatrixItemKind.membership &&
        replyTo.kind != MatrixItemKind.undecryptable;
  }

  /// Returns null if consent was declined or the original view or reply
  /// target retired. The SDK receives only the approved file, name and
  /// explicitly supplied attachment caption.
  Future<String?> sendFile(
    String roomId, {
    required String path,
    required String name,
    String? mimeType,
    String? caption,
    MatrixTimelineItem? replyTo,
    MatrixThreadReply? thread,
    required bool Function() visible,
    required Future<bool> Function(bool partial) confirm,
  }) async {
    final session = sessionIncarnation;
    final membership = roomIncarnation(roomId);
    final targeted = replyTo != null || thread != null;
    if (caption != null && caption.trim().isEmpty) return null;
    final revision = replyTo?.contentRevision;
    bool current() =>
        session != null &&
        membership != null &&
        identical(session, sessionIncarnation) &&
        identical(membership, roomIncarnation(roomId)) &&
        room(roomId)?.invited == false &&
        (caption == null || supportsAttachmentCaptions) &&
        (!targeted ||
            (revision == replyTo?.contentRevision &&
                canReplyWithAttachment(
                  roomId,
                  replyTo: replyTo,
                  thread: thread,
                ))) &&
        visible();

    String? eventId;
    Future<void> upload(String source, String outgoing) async {
      if (!current()) return;
      // Older libraries ignore unknown fields on send_file. Use distinct
      // commands so neither a caption nor a reply can be discarded.
      final sent = await _api.request(
        switch ((caption != null, targeted)) {
          (false, false) => 'send_file',
          (false, true) => 'send_file_reply',
          (true, false) => 'send_file_caption',
          (true, true) => 'send_file_caption_reply',
        },
        {
          'roomId': roomId,
          'path': source,
          'name': sanitizeAttachmentFileName(outgoing),
          'mimeType': ?mimeType,
          'caption': ?caption,
          if (thread != null) ...{
            'kind': 'thread',
            'root': thread.root.eventId,
            'target': thread.target.eventId,
            'fallback': thread.fallback,
          } else if (replyTo != null) ...{
            'kind': 'reply',
            'target': replyTo.eventId,
          },
        },
        const Duration(minutes: 10),
      );
      eventId = sent['eventId'] as String;
    }

    final policy = uploadPolicy;
    if (policy == null) {
      await upload(path, name);
    } else {
      await policy.send(
        path: path,
        name: name,
        current: current,
        confirm: confirm,
        upload: upload,
      );
    }
    return eventId;
  }

  /// Downloads (and decrypts) media to [path]; with a size, a thumbnail.
  Future<void> download(
    Map<String, dynamic> media,
    String path, {
    int? width,
    int? height,
    bool photoPreview = false,
    int? videoPreviewBytes,
    int? audioPreviewBytes,
  }) => _api.request('download', {
    'source': media,
    'path': path,
    'width': ?width,
    'height': ?height,
    if (photoPreview) 'photoPreview': true,
    'videoPreviewBytes': ?videoPreviewBytes,
    'audioPreviewBytes': ?audioPreviewBytes,
  }, const Duration(minutes: 10));

  Future<void> markRead(String roomId, String eventId) {
    _notices?.read(roomId, eventId);
    return _api.request('read_receipt', {'roomId': roomId, 'eventId': eventId});
  }

  Future<void> setRoomPriority(
    String roomId,
    Object membership,
    MatrixRoomPriority expected,
    MatrixRoomPriority priority,
  ) async {
    final current = room(roomId);
    if (current == null ||
        current.invited ||
        current.priority != expected ||
        !identical(roomIncarnation(roomId), membership) ||
        !_changingPriority.add(membership)) {
      throw StateError('The Matrix room changed.');
    }
    try {
      if (expected == priority) return;
      await _changeRoom('room_priority', {
        'roomId': roomId,
        'expected': expected.name,
        'priority': priority.name,
      });
    } finally {
      _changingPriority.remove(membership);
    }
  }

  Future<void> join(String roomId) async {
    await _changeRoom('join', {'roomId': roomId});
  }

  /// Existing invitation declines have their own operation. A joined room
  /// requires a separate review even when the room ID has not changed.
  Future<void> leave(String roomId) async {
    if (room(roomId)?.invited != true) {
      throw StateError('The Matrix invitation changed.');
    }
    await _changeRoom('leave', {'roomId': roomId});
  }

  Future<MatrixLeaveReview> reviewLeave(String id, Object membership) async {
    final session = sessionIncarnation;
    bool current() =>
        canLeaveRoom &&
        identical(session, sessionIncarnation) &&
        identical(membership, roomIncarnation(id)) &&
        room(id)?.invited == false;
    if (session == null || !current()) throw StateError('Matrix room changed.');
    final review = await _api.request('review_leave', {'roomId': id});
    if (!current() ||
        review['roomId'] != id ||
        review['owner'] != userId ||
        userId == null ||
        review['membership'] is! String ||
        review['lastMember'] is! bool) {
      throw StateError('Matrix room changed.');
    }
    return MatrixLeaveReview._(session, membership, Map.unmodifiable(review));
  }

  Future<void> leaveJoinedRoom(MatrixLeaveReview plan) async {
    if (!canLeaveRoom ||
        plan._submitted ||
        !identical(plan._session, sessionIncarnation) ||
        !identical(plan._membership, roomIncarnation(plan.roomId)) ||
        room(plan.roomId)?.invited != false ||
        plan.owner != userId) {
      throw StateError('Matrix room changed.');
    }
    plan._submitted = true;
    await _changeRoom('leave_joined', {
      'roomId': plan.roomId,
      'review': plan._review,
    });
  }

  Future<MatrixRoomPlan> reviewPrivateRoom(String name, String invitees) async {
    final session = sessionIncarnation;
    final owner = userId;
    if (!canCreatePrivateRoom || session == null || owner == null) {
      throw StateError('The Matrix account is unavailable.');
    }
    final result = await _api.request('review_group', {
      'owner': owner,
      'name': name.trim(),
      'invite': invitees
          .split('\n')
          .map((id) => id.trim())
          .where((id) => id.isNotEmpty)
          .toList(),
    });
    if (!identical(session, sessionIncarnation) || result['owner'] != owner) {
      throw StateError('The Matrix account changed.');
    }
    return MatrixRoomPlan._(
      session,
      owner,
      result['name'] as String,
      List.unmodifiable((result['invite'] as List).cast<String>()),
    );
  }

  Future<String> createPrivateRoom(MatrixRoomPlan plan) async {
    if (!canCreatePrivateRoom ||
        plan._submitted ||
        !identical(plan._session, sessionIncarnation) ||
        plan.owner != userId) {
      throw StateError('Review the Matrix room details again.');
    }
    plan._submitted = true;
    final result = await _changeRoom('create_group', {
      'owner': plan.owner,
      'name': plan.name,
      'invite': plan.invitees,
    });
    final id = result['roomId'] as String;
    final created = room(id);
    if (created == null || !created.encrypted || created.invited) {
      throw StateError('The encrypted Matrix room is not ready.');
    }
    return id;
  }

  Future<MatrixDirectHandoff> prepareDirectHandoff(String target) async {
    final session = sessionIncarnation;
    if (personalMatrixAccount ||
        _switching ||
        session == null ||
        target.isEmpty ||
        target == userId) {
      throw StateError('The Matrix account or recipient changed.');
    }
    if (!_directHandoffs) {
      throw StateError(
        'Update Conest and its native Matrix client before forwarding messages.',
      );
    }
    final result = await _changeRoom('prepare_direct', {'userId': target});
    final id = result['roomId'] as String;
    final membership = roomIncarnation(id);
    if (membership == null) {
      throw StateError('The Matrix direct chat is unavailable.');
    }
    final handoff = MatrixDirectHandoff._(this, session, membership, id, target);
    if (!handoff._current) {
      throw StateError('The Matrix direct chat changed.');
    }
    return handoff;
  }

  Future<String> createDirectMessage(String userId) async {
    final result = await _changeRoom('create_dm', {'userId': userId});
    return result['roomId'] as String;
  }

  /// Resolve an explicitly entered room ID or alias with this login's SDK.
  /// Joining by address never uses the direct-message creation path.
  Future<String> joinRoomAddress(String address) async {
    final result = await _changeRoom('join_address', {'address': address});
    return result['roomId'] as String;
  }

  Future<Map<String, dynamic>> _changeRoom(
    String op,
    Map<String, Object?> arguments,
  ) async {
    final session = sessionIncarnation;
    void requireSession() {
      if (session == null || !identical(session, sessionIncarnation)) {
        throw StateError('The Matrix account changed.');
      }
    }

    requireSession();
    final result = await _api.request(op, arguments);
    requireSession();
    await refreshRooms();
    requireSession();
    return result;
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
    retireNotifications();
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
  Future<String> verifyUser(String userId, {required String roomId}) async {
    if (sessionIncarnation == null ||
        userId == this.userId ||
        room(roomId)?.directPartner != userId) {
      throw StateError('The Matrix direct chat changed.');
    }
    final reply = await _api.request('verify_user', {
      'userId': userId,
      'roomId': roomId,
    });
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
  }) async {
    if (personalMatrixAccount || _switching || _suspended) {
      throw StateError(
        'Only the main Matrix account can carry Conest messages.',
      );
    }
    await _api.request('send_to_device', {
      'type': type,
      'userId': userId,
      'deviceId': deviceId,
      'content': content,
      'transactionId': ?transactionId,
    });
  }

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
    if (_disposed ||
        _suspended ||
        (_accountChange != null && _sessionIncarnation == null)) {
      return;
    }
    switch (event['type']) {
      case 'sync':
        _lastError = null;
        _leftRooms(event['leftRooms']);
        _invalidateRoomPins(event['roomPinsChanged']);
        final typing = event['typing'];
        if (_typing.hasListener && typing is Map) _typing.add(typing);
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
        final room = timeline(roomId);
        final notice = event['notice'];
        final eligible =
            event['limited'] != true &&
            notice is Map &&
            notice['eventId'] is String &&
            room[notice['eventId'] as String] == null;
        if (_openHistory?.roomId == roomId) _openHistory = null;
        room.appendAll(events);
        _notices?.update(roomId, eligible ? notice : null);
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
          retireNotifications();
          _retirePendingConnection();
          _fail('The Matrix account changed. Sign in again.');
          return;
        }
        _session = _withAlerts(session, _session?['localAlerts'] == true);
        unawaited(_persistSession(incarnation).catchError((Object _) {}));
      case 'session_revoked':
        if (_sessionIncarnation != null) unawaited(_sessionRevoked());
      case 'verification_request' || 'verification':
        _verification.add(event);
        if (event['state'] == 'done') resetTimelines();
      case 'to_device':
        final payload = event['event'];
        if (!personalMatrixAccount &&
            !_switching &&
            payload is Map<String, dynamic>) {
          _onToDevice?.call(payload);
        }
    }
  }

  Future<void> _sessionRevoked() async {
    if (_sessionIncarnation == null) return;
    final turn = Object();
    _revocationTurn = turn;
    _sessionIncarnation = null;
    retireNotifications();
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
    try {
      await _recordSession(null, () => identical(_revocationTurn, turn));
    } catch (_) {
      if (!identical(_revocationTurn, turn)) return;
      _lastError = 'The expired Matrix login could not be removed.';
      _revocationTurn = null;
      _setState(MatrixClientState.signedOut);
      return;
    }
    if (!identical(_revocationTurn, turn)) return;
    _lastError = 'The Matrix sign-in expired. Sign in again.';
    if (personalMatrixAccount) _revocationTurn = null;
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
    _accounts.release();
    _personal = null;
    _accountChange = null;
    _clearLocal();
    _state = MatrixClientState.signedOut;
    _lastError = null;
    _roomRefresh?.cancel();
    _browserSignIn?.cancel();
    unawaited(_events.cancel());
    if (_api case final MatrixProfileApi api) api.dispose();
    unawaited(_verification.close());
    unawaited(_typing.close());
    super.dispose();
  }
}
