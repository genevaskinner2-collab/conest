import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'td_engine.dart';
import 'telegram_api_keys.dart';
import 'telegram_bridge.dart';
import 'telegram_client.dart';
import 'telegram_models.dart';
import 'telegram_mods.dart';
import 'telegram_notices.dart';

part 'telegram_accounts.dart';
part 'telegram_notifications.dart';
part 'telegram_relay_review.dart';

/// Apply just the selected account's notification choice to the latest
/// preferences at vault publication. Other settings may change meanwhile.
typedef TelegramNotificationCommit =
    Future<void> Function(
      Map<String, Object?> Function(Object? source) update,
      bool Function() current,
    );

/// Owns the Telegram client for the app: whether it is available in this
/// build, its on/off state and TDLib's database key (kept in the vault by
/// the caller), and the mod settings.
class TelegramService extends ChangeNotifier {
  TelegramService({
    required this.keys,
    required TdEngine? Function() engineFactory,
    required this.directory,
    required this.readAccount,
    required this.writeAccount,
    this.writeRemoval,
    required this.readMods,
    required this.writeMods,
    this.commitNotificationSetting,
    this.languageCode = 'en',
    this.log,
    this.readBridge,
    this.writeBridge,
    this.commitBridgeReview,
    this.bridgeOut,
    this.bridgeOwner,
    this.canBridge,
    this.onRetireBridge,
    this.onRevokeBridgeChoice,
    this.reviewLegacyBridge = false,
    this.notificationsAllowed,
    this.showNotification,
    this.dismissNotification,
    this.probe,
    this.canConnect,
    this.canAutoRecover,
  }) : _engineFactory = engineFactory;

  /// Conest's own api_id and api_hash; null in builds without them.
  final TelegramApiKeys? keys;
  final TdEngine? Function() _engineFactory;

  /// Whether TDLib can be loaded, asked without creating a client (a probe
  /// client would stay registered with the reader).
  final bool Function()? probe;
  final bool Function()? canConnect;
  final bool Function()? canAutoRecover;
  bool _disposed = false;

  bool _currentProfile(Object? profile) =>
      !_disposed && profile != null && identical(profile, _owner);

  bool _canStart(Object? profile) =>
      _currentProfile(profile) &&
      !_switching &&
      _disabling == 0 &&
      _stopping == 0 &&
      (canConnect?.call() ?? true);

  /// Where TDLib keeps its database and files.
  final Future<Directory> Function() directory;
  final Map<String, Object?>? Function() readAccount;
  final Future<void> Function(Map<String, Object?>? account) writeAccount;

  /// The app can commit account removal and settings cleanup in one vault
  /// write. Other embedders may store these preferences separately.
  final Future<void> Function(
    Map<String, Object?>? account,
    Map<String, Object?> mods,
    Map<String, Object?>? bridge,
  )?
  writeRemoval;
  final Object? Function() readMods;
  final void Function(Map<String, Object?> mods) writeMods;
  final TelegramNotificationCommit? commitNotificationSetting;
  final String languageCode;
  final void Function(String line)? log;

  /// Saved bridge settings, and where relayed messages go (the account's
  /// other devices). A host without a writer supplies its own policy at
  /// each verified login. The app persists its choices in the local vault.
  final Object? Function()? readBridge;
  final void Function(Map<String, Object?> settings)? writeBridge;
  final Future<void> Function(
    Map<String, Object?> settings,
    bool Function() current,
  )?
  commitBridgeReview;
  final void Function(Map<String, Object?> event)? bridgeOut;
  final bool Function()? canBridge;
  final void Function()? onRetireBridge;
  final void Function()? onRevokeBridgeChoice;

  /// Suspend old writable grants that have no verified user binding until
  /// the signed-in user chooses which destinations to enable.
  final bool reviewLegacyBridge;

  /// The platform receives only a one-use opaque token, silence and channel.
  final bool Function()? notificationsAllowed;
  final Future<void> Function(String id, bool silent, bool group)?
  showNotification;
  final Future<void> Function(String id)? dismissNotification;
  _TelegramNotifications? _notices;

  bool get supportsNotifications =>
      showNotification != null && dismissNotification != null;

  bool get notificationsEnabled {
    final client = _client;
    return client != null &&
        supportsNotifications &&
        client.bridgeLogin != null &&
        client.mods.notificationActor == client.selfUserId;
  }

  Object? _notificationDecision;
  TelegramBridgeLogin? _silencedLogin;

  // The switch reflects the saved setting. A failed disable stays retryable,
  // but must not show any more alerts during this login.
  bool get _deliverNotifications =>
      notificationsEnabled && !identical(_silencedLogin, _client?.bridgeLogin);

  /// Whether this engine still belongs to the selected account. This can be
  /// checked before getMe confirms a login and during a profile replacement.
  bool ownsClient(TelegramClient client) =>
      identical(client, _client) &&
      _canStart(_ownerAtStart) &&
      _selectedDatabase();

  bool _selectedDatabase() {
    final account = readAccount();
    if (account?['enabled'] != true) return false;
    final active = _Sessions.read(account)?.active;
    return active != null &&
        active.id == _sessionAtStart &&
        active.key == _databaseAtStart;
  }

  bool _currentLogin(TelegramClient client, TelegramBridgeLogin login) =>
      identical(login, client.bridgeLogin) && ownsClient(client);

  Future<void> setNotificationsEnabled(
    TelegramBridgeLogin login,
    bool on,
  ) async {
    final client = _client;
    if (!supportsNotifications ||
        client == null ||
        !_currentLogin(client, login)) {
      return;
    }
    final session = _Sessions.read(readAccount())?.active;
    if (session == null) return;
    final actor = on ? client.selfUserId : null;
    final decision = _notificationDecision = Object();
    bool current() =>
        identical(decision, _notificationDecision) &&
        _currentLogin(client, login);
    if (!on) _silencedLogin = login;
    retireNotifications();
    try {
      final commit = commitNotificationSetting;
      if (commit == null) {
        // Standalone embedders retain their synchronous settings writer.
        final next = client.mods.toJson();
        _setNotificationActor(next, actor);
        writeMods(_updatedMods(session, next));
      } else {
        // A later actor's notification choice must win. Ignore edits to
        // unrelated preferences so the vault can rebase them at publication.
        final prior = _notificationRecord(
          readMods(),
          session,
        )?['notificationActor'];
        bool unchanged(Object? source) {
          final value = _notificationRecord(
            source,
            session,
          )?['notificationActor'];
          return value.runtimeType == prior.runtimeType && value == prior;
        }

        await commit((source) {
          if (!unchanged(source)) {
            throw StateError('Telegram notification setting changed.');
          }
          return _notificationSettings(source, session, actor);
        }, () => current() && unchanged(readMods()));
        if (!current()) return;
        final record = _notificationRecord(readMods(), session);
        if (record == null ||
            record['notificationActor'] != actor ||
            actor != null && record['notificationActor'] is! int) {
          throw StateError('Telegram notification setting not saved.');
        }
      }
      if (!current()) return;
      client.mods.notificationActor = actor;
      _silencedLogin = null;
      notifyListeners();
    } catch (_) {
      if (current()) rethrow;
    } finally {
      if (identical(_notificationDecision, decision)) {
        _notificationDecision = null;
      }
    }
  }

  void retireNotifications() => _notices?.dismissAll();

  ({TelegramClient client, int chatId, TelegramBridgeLogin login})?
  takeNotification(String id) => _notices?.take(id);

  // A standalone service owns its own lifetime. The application supplies
  // a profile generation that retires before reset, replacement or disposal.
  final Object? Function()? bridgeOwner;
  Object? get _owner => bridgeOwner == null ? this : bridgeOwner!();
  Object? _ownerAtStart;
  String? _databaseAtStart;
  String? _sessionAtStart;
  TelegramBridgeLogin? _pausedLogin;
  TelegramPausedDrafts? _pausedDrafts;
  int _disabling = 0;
  int _stopping = 0;
  bool _switching = false;
  bool get changingAccount => _switching || _disabling != 0;
  Object _selection = Object();
  _Sessions? _presented;

  static const int maxAccounts = 3;

  List<TelegramLocalAccount> get accounts {
    final raw = readAccount();
    if (_presented != null && !_presented!.matches(raw)) {
      _selection = Object();
      _presented = null;
    }
    final saved = _presented ??= _Sessions.read(raw);
    if (saved == null) return const [];
    final profile = _owner;
    return [
      for (final account in saved.all)
        TelegramLocalAccount._(
          account.number,
          account.id == saved.active.id,
          account.id,
          profile,
          _selection,
        ),
    ];
  }

  // The legacy bridge addresses a numeric chat without a Telegram account
  // namespace. Only the original session can own it. A relay-only device
  // without a local session still receives the account's existing inbox.
  bool get bridgeAvailable {
    if (_switching || _disabling != 0) return false;
    final raw = readAccount();
    return !_Sessions.extended(raw) ||
        _Sessions.read(raw)?.active.original == true;
  }

  /// Outbound controls can survive a restart and run before getMe. Require
  /// the actor's current grant even then. A plain temporary pause preserves
  /// this login, while relay-only receivers have no sending authority.
  bool get bridgeSendAllowed => _bridgeAllowed(null);

  bool bridgeEventAllowed(Map<String, Object?> event) => _bridgeAllowed(event);

  bool _bridgeAllowed(Map<String, Object?>? event) {
    _scopePreferences();
    if (_disposed || !bridgeAvailable || _pendingReview != null) return false;
    final grant = _bridge;
    if (event != null &&
        grant?.allowsDelivery(event, known: _client?.chats) != true) {
      return false;
    }
    if (!reviewLegacyBridge || writeBridge == null) return true;
    final actor = _bridgeActor;
    final login = _checkedBridgeLogin;
    final raw = readBridge?.call();
    return actor != null &&
        login != null &&
        _currentProfile(_ownerAtStart) &&
        _sameDatabase() &&
        identical(
          login,
          _client == null ? _pausedLogin : _client!.bridgeLogin,
        ) &&
        raw is Map &&
        raw['relayActor'] is int &&
        raw['relayActor'] == actor &&
        grant?.any == true &&
        (event == null ||
            TelegramBridgeSettings.fromJson(raw).allowsDelivery(event));
  }

  /// A choice can be revoked while a linked device's first send is pending.
  /// The calling controller separately guards the receiving account.
  bool Function() guardBridgeEvent(Map<String, Object?> event) {
    if (!bridgeEventAllowed(event)) return () => false;
    final grant = _bridge!;
    final login = _checkedBridgeLogin;
    final current = grant.guardDelivery(event);
    return () =>
        login != null &&
        login.sharesPendingBatch(_checkedBridgeLogin) &&
        identical(grant, _bridge) &&
        current() &&
        bridgeEventAllowed(event);
  }

  bool _sameDatabase() {
    final account = readAccount();
    return account?['enabled'] == true && account?['dbKey'] == _databaseAtStart;
  }

  TelegramBridgeSettings? _bridge;
  TelegramBridgeLogin? _checkedBridgeLogin;
  int? _bridgeActor;
  int? _firstBridgeActor;
  bool _legacyBridge = false;
  TelegramBridgeSettings? _pendingReview;
  bool _publishingRelay = false;
  Object? _settingsOwner;
  String? _settingsSlot;

  void _scopePreferences() {
    final profile = _owner;
    final selected = readAccount()?['selectedSession'];
    final id = selected is String ? selected : _Session.primary;
    if (identical(_settingsOwner, profile) && _settingsSlot == id) return;
    _settingsOwner = profile;
    _settingsSlot = id;
    _resetBridge();
    _mods = null;
  }

  void _resetBridge() {
    _bridge = null;
    _checkedBridgeLogin = null;
    _bridgeActor = null;
    _firstBridgeActor = null;
    _legacyBridge = false;
    _pendingReview = null;
  }

  void _clientChanged() {
    final client = _client;
    final login = client?.bridgeLogin;
    if (client != null &&
        login != null &&
        !identical(login, _checkedBridgeLogin) &&
        _currentLogin(client, login) &&
        bridgeAvailable) {
      _loadBridge(client, login);
    }
    if (!_disposed) notifyListeners();
  }

  void _loadBridge(TelegramClient client, TelegramBridgeLogin login) {
    _scopePreferences();
    final raw = readBridge?.call();
    final actor = client.selfUserId;
    final saved = TelegramBridgeSettings.fromJson(raw);
    final bound = raw is Map && raw.containsKey('relayActor');
    final owner = bound ? raw['relayActor'] : null;
    final legacy = !bound && saved.any && writeBridge != null;
    // A resumed database is not proof of a user's identity. Only compare
    // after getMe. Never stamp old unbound choices with the first ID seen.
    final allowed = bound
        ? owner is int && owner == actor && owner > 0 && owner < 1 << 53
        : !legacy ||
              !reviewLegacyBridge &&
                  (_firstBridgeActor == null || _firstBridgeActor == actor);
    final prior = _bridge;
    final next = allowed ? saved : TelegramBridgeSettings();
    final unchanged =
        _bridgeActor == actor &&
        prior != null &&
        prior.savedMessages == next.savedMessages &&
        setEquals(prior.chats, next.chats);
    final retire = _bridgeActor != null && !unchanged || !allowed && saved.any;
    _checkedBridgeLogin = login;
    _bridgeActor = actor;
    _firstBridgeActor ??= actor;
    _legacyBridge = legacy && allowed;
    _pendingReview = legacy && reviewLegacyBridge ? saved : null;
    // Keep the grant object across a plain stop/start. Its revocation
    // tokens also cancel rows still waiting in the original batch.
    if (!unchanged) _bridge = next;
    if (retire) {
      retireBridgeBatches();
      onRetireBridge?.call();
    }
  }

  TelegramBridgeBatcher? _batcher;

  /// A link grant changed the receiving account. Detach first, so even a
  /// reentrant flush cannot consume an event destined for the new account.
  void retireBridgeBatches() {
    final prior = _batcher;
    _batcher = null;
    prior?.dispose();
  }

  /// What this device relays to the account's other devices.
  TelegramBridgeSettings get bridge {
    _scopePreferences();
    if (!bridgeAvailable || _pendingReview != null) {
      return TelegramBridgeSettings();
    }
    return _bridge ??= TelegramBridgeSettings();
  }

  bool get relayReviewPending => _pendingReview != null;

  TelegramRelayReview? reviewRelay() {
    final pending = _pendingReview;
    final client = _client;
    final login = _checkedBridgeLogin;
    if (pending == null ||
        client == null ||
        login == null ||
        !_currentLogin(client, login) ||
        !bridgeAvailable) {
      return null;
    }
    return TelegramRelayReview._(this, client, login, pending);
  }

  Future<bool> _confirmRelay(
    TelegramRelayReview review,
    TelegramBridgeSettings next,
  ) async {
    final write = writeBridge;
    if (write == null || _publishingRelay || !review.current) return false;
    final actor = review._client.selfUserId;
    bool matches(TelegramBridgeSettings expected, {required bool bound}) {
      if (!review.current) return false;
      final raw = readBridge?.call();
      if (raw is! Map || raw.containsKey('relayActor') != bound) return false;
      if (bound && (raw['relayActor'] is! int || raw['relayActor'] != actor)) {
        return false;
      }
      final latest = TelegramBridgeSettings.fromJson(raw);
      return expected.savedMessages == latest.savedMessages &&
          setEquals(expected.chats, latest.chats) &&
          review.current;
    }

    bool current() => matches(review._settings, bound: false);
    if (!current()) return false;
    _publishingRelay = true;
    try {
      final record = {...next.toJson(), 'relayActor': actor};
      final commit = commitBridgeReview;
      if (commit != null) {
        // A failed or superseded vault transaction must not publish the
        // grant in memory or let an unrelated save persist the proposal.
        await commit(record, current);
      } else {
        write(record);
      }
      if (!matches(next, bound: true)) return false;
    } catch (error) {
      log?.call('Telegram: relay settings not saved (${error.runtimeType}).');
      return false;
    } finally {
      _publishingRelay = false;
    }
    _pendingReview = null;
    _bridge = next;
    notifyListeners();
    return true;
  }

  void saveBridge() {
    final client = _client;
    final login = _checkedBridgeLogin;
    if (_pendingReview != null ||
        !bridgeAvailable ||
        client == null ||
        login == null ||
        !_currentLogin(client, login) ||
        _bridgeActor != client.selfUserId) {
      return;
    }
    final settings = bridge;
    final prior = TelegramBridgeSettings.fromJson(readBridge?.call());
    if (prior.savedMessages && !settings.savedMessages ||
        !settings.chats.containsAll(prior.chats)) {
      onRevokeBridgeChoice?.call();
    }
    if (!settings.any) _legacyBridge = false;
    writeBridge?.call({
      ...settings.toJson(),
      if (!_legacyBridge) 'relayActor': client.selfUserId,
    });
    notifyListeners();
  }

  void _relay(TelegramClient client, TgMessage message, TgChat chat) {
    final login = client.bridgeLogin;
    final profile = _ownerAtStart;
    final send = bridgeOut;
    if (send == null ||
        _pendingReview != null ||
        !(canBridge?.call() ?? true) ||
        !bridgeAvailable ||
        login == null ||
        !identical(login, _checkedBridgeLogin) ||
        profile == null ||
        !identical(client, _client) ||
        !identical(profile, _owner) ||
        !_sameDatabase() ||
        !bridge.any) {
      return;
    }
    // What the user hid with mods stays hidden everywhere.
    if (mods.hidden(message)) return;
    final event = bridgeEventFor(
      message: message,
      chat: chat,
      chatTitle: chat.kind == TgChatKind.saved ? 'Saved Messages' : chat.title,
      from: message.outgoing
          ? client.selfName
          : client.nameOf(message.senderId),
      settings: bridge,
    );
    if (event == null) return;
    final batcher = _batcher ??= TelegramBridgeBatcher(send: send);
    batcher.add(
      event,
      settings: bridge,
      ownerCurrent: () =>
          identical(batcher, _batcher) &&
          bridgeAvailable &&
          (canBridge?.call() ?? true) &&
          identical(profile, _owner) &&
          identical(profile, _ownerAtStart) &&
          _sameDatabase() &&
          login.sharesPendingBatch(
            _client == null ? _pausedLogin : _client!.bridgeLogin,
          ) &&
          chat.access(message).bridge &&
          !mods.hidden(message),
    );
  }

  TelegramClient? _client;
  TelegramClient? _retiring;
  TelegramMods? _mods;
  bool? _engineAvailable;
  TdEngine? _probe;

  /// Whether this build can run a Telegram client: it has Conest's keys and
  /// TDLib. Without them the client is hidden.
  bool get supported {
    if (_disposed || keys == null) return false;
    if (_client != null || _retiring != null) return true;
    return _engineAvailable ??= probe != null
        ? probe!()
        : (_probe = _engineFactory()) != null;
  }

  TelegramClient? get client => _client;

  /// The user turned the client on.
  bool get enabled => readAccount()?['enabled'] == true;

  TelegramMods get mods {
    _scopePreferences();
    final cached = _mods;
    if (cached != null) return cached;
    final active = _Sessions.read(readAccount())?.active;
    final saved = readMods();
    final local = saved is Map ? saved['localMods'] : null;
    return _mods = TelegramMods.fromJson(
      active == null || active.original
          ? saved
          : local is Map
          ? local[active.id]
          : null,
    );
  }

  Map<String, Object?> _updatedMods(
    _Session? active,
    Map<String, Object?>? value,
  ) {
    final saved = readMods();
    final old = saved is Map<String, Object?>
        ? {...saved}
        : <String, Object?>{};
    final extra = old.remove('localMods');
    final others = extra is Map<String, Object?>
        ? {...extra}
        : <String, Object?>{};
    final primary = active == null || active.original;
    if (active != null && !primary) {
      if (value == null) {
        others.remove(active.id);
      } else {
        others[active.id] = value;
      }
    }
    return {
      if (primary) ...?value else ...old,
      if (others.isNotEmpty) 'localMods': others,
    };
  }

  Future<void> saveMods() async {
    if (_switching || _disabling != 0) return;
    // A changed filter may hide a row with an outstanding notification.
    retireNotifications();
    writeMods(
      _updatedMods(_Sessions.read(readAccount())?.active, mods.toJson()),
    );
  }

  Future<void> addAccount() => _switch(null);
  Future<void> selectAccount(TelegramLocalAccount choice) => _switch(choice);

  Future<void> removeAccount(TelegramLocalAccount choice) async {
    if (!choice.selected ||
        !identical(choice._profile, _owner) ||
        !identical(choice._turn, _selection) ||
        _presented?.active.id != choice._id ||
        _presented?.matches(readAccount()) != true) {
      throw StateError('Telegram accounts changed. Please retry.');
    }
    await disable();
  }

  void _forgetSelection() {
    _selection = Object();
    _presented = null;
    _ownerAtStart = null;
    _databaseAtStart = null;
    _sessionAtStart = null;
    _pausedLogin = null;
    _pausedDrafts = null;
    _mods = null;
    _resetBridge();
    retireBridgeBatches();
  }

  Future<void> _switch(TelegramLocalAccount? choice) async {
    final profile = _owner;
    final saved = _Sessions.read(readAccount());
    if (!_currentProfile(profile) ||
        !enabled ||
        !supported ||
        _switching ||
        _disabling != 0 ||
        saved == null ||
        (choice != null &&
            (!identical(choice._profile, profile) ||
                !identical(choice._turn, _selection) ||
                _presented?.matches(readAccount()) != true ||
                !saved.all.any((row) => row.id == choice._id)))) {
      throw StateError('Telegram accounts changed. Please retry.');
    }
    if (choice?._id == saved.active.id) return;
    final next = choice == null ? saved.add() : saved.select(choice._id);
    _switching = true;
    _client?.retireSession();
    retireNotifications();
    retireBridgeBatches();
    // Withdraw the previous account's controls while its engine closes.
    if (!_disposed) notifyListeners();
    await _locked(() async {
      bool current() =>
          _currentProfile(profile) && enabled && saved.matches(readAccount());
      var restoring = false;
      try {
        if (!current()) return;
        onRetireBridge?.call();
        await _stop();
        if (!current()) return;
        if (_retiring != null) {
          throw StateError('Telegram is still closing. Please retry.');
        }
        _forgetSelection();
        restoring = true;
        await writeAccount(next.toJson());
        restoring = false;
      } finally {
        _switching = false;
        if (!_disposed) notifyListeners();
        if (restoring && current()) {
          // The prior engine is retired. Reopen only the still-committed
          // selection, preserving the original write failure for the caller.
          try {
            await _start(profile, bridgeRetired: true);
          } catch (error) {
            log?.call('Telegram: resume failed (${error.runtimeType}).');
          }
        }
      }
      if (_currentProfile(profile) && next.matches(readAccount())) {
        await _start(profile, bridgeRetired: true);
      }
    });
  }

  /// Turns the client on (making TDLib's database key the first time) and
  /// starts it.
  Future<void> enable() async {
    if (!supported) {
      throw StateError('Telegram is not available in this build.');
    }
    final profile = _owner;
    await _locked(() async {
      // The vault write belongs to the same turn as opening the database.
      // Two concurrent enables must not install two different keys.
      if (!_currentProfile(profile)) return;
      final existing = readAccount();
      if (_Sessions.extended(existing)) {
        final saved = _Sessions.read(existing);
        if (saved == null) {
          throw StateError('Telegram accounts could not be restored.');
        }
        if (!enabled) await writeAccount(saved.toJson());
        if (_currentProfile(profile)) await _start(profile);
        return;
      }
      final key = existing?['dbKey'];
      if (existing?['enabled'] != true || key is! String || key.isEmpty) {
        await writeAccount({
          'enabled': true,
          'dbKey': key is String && key.isNotEmpty ? key : _newKey(),
        });
      }
      if (!_currentProfile(profile)) return;
      notifyListeners();
      await _start(profile);
    });
  }

  static String _newKey() {
    final random = Random.secure();
    return base64.encode(List.generate(32, (_) => random.nextInt(256)));
  }

  Future<void> _serial = Future.value();

  /// Runs start/stop/disable one after another: a new TDLib client must not
  /// open the database while the old one is still closing.
  Future<T> _locked<T>(Future<T> Function() action) {
    final result = _serial.then((_) => action());
    _serial = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  /// Starts the client if it is enabled and not running.
  Future<void> start() {
    final profile = _owner;
    return _locked(() => _start(profile));
  }

  Future<void> _start(Object? profile, {bool bridgeRetired = false}) async {
    if (!_canStart(profile)) return;
    final account = readAccount();
    final keys = this.keys;
    if (keys == null || account?['enabled'] != true) {
      _pausedDrafts = null;
      return;
    }
    final saved = _Sessions.read(account);
    if (saved == null) {
      _pausedDrafts = null;
      await _stop();
      if (_Sessions.extended(account)) {
        throw StateError('Telegram accounts could not be restored.');
      }
      return;
    }
    final slot = saved.active;
    final key = slot.key;
    bool sameSession() =>
        identical(profile, _ownerAtStart) &&
        slot.id == _sessionAtStart &&
        key == _databaseAtStart;
    if (!bridgeRetired && !slot.original && !sameSession()) {
      retireBridgeBatches();
      onRetireBridge?.call();
    }
    if (probe != null && !supported) return;
    if (_retiring != null) {
      await _stop();
      if (_retiring != null || !_canStart(profile)) return;
    }
    final running = _client;
    if (running != null) {
      if (sameSession() &&
          running.auth != TgAuth.loggedOut &&
          running.auth != TgAuth.closed) {
        return;
      }
      await _stop();
      if (_retiring != null || !_canStart(profile)) return;
    }
    final root = await directory();
    // Online, the app mode or the active profile can change during lookup.
    // Allocate the native engine only after checking the current account.
    if (!_canStart(profile)) return;
    if (!enabled || !saved.matches(readAccount())) return;
    if (_ownerAtStart != null && !sameSession()) _forgetSelection();
    final engine = _probe ?? _engineFactory();
    _probe = null;
    if (engine == null) return;
    final folder = slot.folder(root);
    late final TelegramClient client;
    client = TelegramClient(
      canAuthenticate: () => ownsClient(client),
      canAutoRecover: () =>
          (canAutoRecover?.call() ?? true) && ownsClient(client),
      pausedBridgeLogin: sameSession() ? _pausedLogin : null,
      pausedDrafts: sameSession() ? _pausedDrafts : null,
      engine: engine,
      keys: keys,
      databaseDirectory: p.join(folder.path, 'db'),
      filesDirectory: p.join(folder.path, 'files'),
      databaseKey: key,
      mods: mods,
      languageCode: languageCode,
      log: log,
    )..addListener(_clientChanged);
    client.onLiveMessage = (message, chat) => _relay(client, message, chat);
    if (supportsNotifications) {
      final notices = _notices = _TelegramNotifications(this, client);
      client.onNotification = notices.update;
      client.onNotificationState = notices.recheck;
    }
    client.onWithdrawChat = (chat) {
      if (identical(client, _client)) _batcher?.withdrawChat(chat);
    };
    client.onWithdrawMessage = (chat, id) {
      if (identical(client, _client)) {
        _batcher?.withdraw(chat, id);
        _notices?.withdraw(chat, id);
      }
    };
    _ownerAtStart = profile;
    _databaseAtStart = key;
    _sessionAtStart = slot.id;
    _pausedLogin = null;
    _pausedDrafts = null;
    _client = client;
    try {
      await client.start();
    } catch (_) {
      // Do not leave a failed subscription occupying this database slot.
      if (identical(client, _client)) await _stop();
      rethrow;
    }
    if (!_disposed) notifyListeners();
  }

  TelegramPausedDrafts? _pauseDrafts(TelegramClient? client) {
    // Going offline already disables canConnect. Require every other
    // ownership check while the old engine still proves its login.
    if (client == null || changingAccount || !_currentProfile(_ownerAtStart)) {
      return null;
    }
    try {
      return _selectedDatabase() ? client.pauseDrafts(ownsClient) : null;
    } catch (_) {
      // Unavailable storage cannot establish continuity or prevent stop.
      return null;
    }
  }

  /// Stops the client but keeps the session (it signs in again at once on
  /// the next start).
  Future<void> stop() {
    // Cancel a queued open or a pending directory lookup immediately. A
    // later start still waits for the previous database owner to finish.
    _stopping++;
    final client = _client;
    final paused = client?.bridgeLogin;
    final drafts = paused == null ? null : _pauseDrafts(client);
    client?.retireSession();
    return _locked(() async {
      try {
        final same = identical(client, _client);
        await _stop(paused: same ? paused : null, drafts: same ? drafts : null);
      } finally {
        _stopping--;
      }
    });
  }

  Future<void> _stop({
    TelegramBridgeLogin? paused,
    TelegramPausedDrafts? drafts,
  }) async {
    final client = _client ?? _retiring;
    if (client == null) return;
    retireNotifications();
    _notices = null;
    _pausedLogin = _disabling == 0 && !_switching
        ? paused ?? client.bridgeLogin
        : null;
    _pausedDrafts = _pausedLogin != null && _currentProfile(_ownerAtStart)
        ? drafts
        : null;
    _client = null;
    _retiring = client;
    _engineAvailable = null;
    client.removeListener(_clientChanged);
    try {
      await client.close();
      _retiring = null;
    } catch (error) {
      _pausedLogin = null;
      _pausedDrafts = null;
      log?.call('Telegram: close failed (${error.runtimeType}).');
    }
    if (!_disposed) notifyListeners();
  }

  /// Sign out and erase only the selected account. A remaining account
  /// resumes through its own saved database after the close completes.
  Future<void> disable() async {
    if (_switching) {
      throw StateError('Telegram accounts changed. Please retry.');
    }
    // Retire pending work before waiting behind an in-flight start or stop.
    final profile = _owner;
    final raw = readAccount();
    final requested = _Sessions.read(raw);
    if (requested == null && raw != null) {
      throw StateError('Telegram accounts could not be restored.');
    }
    _disabling++;
    _client?.retireSession();
    retireNotifications();
    _pausedLogin = null;
    _pausedDrafts = null;
    retireBridgeBatches();
    if (!_disposed) notifyListeners();
    _Sessions? next;
    try {
      onRetireBridge?.call();
      next = await _locked(() => _disable(profile, requested));
    } finally {
      _disabling--;
      if (!_disposed && !changingAccount) notifyListeners();
    }
    if (next != null &&
        _currentProfile(profile) &&
        next.matches(readAccount())) {
      await start();
    }
  }

  Future<_Sessions?> _disable(Object? profile, _Sessions? requested) async {
    if (!_currentProfile(profile)) return null;
    final raw = readAccount();
    if (requested != null && !requested.matches(raw)) return null;
    final saved = _Sessions.read(raw);
    if (saved == null) {
      if (raw != null) {
        throw StateError('Telegram accounts could not be restored.');
      }
      return null;
    }
    final slot = saved.active;
    bool current() => _currentProfile(profile) && saved.matches(readAccount());
    final client = _client;
    if (client != null &&
        client.auth == TgAuth.ready &&
        identical(profile, _ownerAtStart) &&
        slot.id == _sessionAtStart &&
        slot.key == _databaseAtStart) {
      try {
        await client.logOut();
      } catch (error) {
        log?.call('Telegram: sign-out failed (${error.runtimeType}).');
        if (!current()) return null;
        throw StateError('Telegram sign-out failed. Please retry.');
      }
    }
    await _stop();
    if (!current()) return null;
    if (_retiring != null) {
      throw StateError('Telegram is still closing. Please retry.');
    }
    try {
      final root = await directory();
      if (!current()) return null;
      final folder = slot.folder(root);
      if (await folder.exists() && current()) {
        await folder.delete(recursive: true);
      }
    } catch (error) {
      log?.call('Telegram: database cleanup failed (${error.runtimeType}).');
      if (!current()) return null;
      throw StateError('Telegram data could not be removed. Please retry.');
    }
    if (!current()) return null;
    final next = saved.withoutActive();
    final nextMods = _updatedMods(slot, null);
    final nextBridge = slot.original ? TelegramBridgeSettings().toJson() : null;
    final remove = writeRemoval;
    if (remove != null) {
      await remove(next?.toJson(), nextMods, nextBridge);
    } else {
      await writeAccount(next?.toJson());
      if (!_currentProfile(profile)) return null;
      writeMods(nextMods);
      if (nextBridge != null) writeBridge?.call(nextBridge);
    }
    if (!_currentProfile(profile)) return null;
    _forgetSelection();
    if (!_disposed) notifyListeners();
    return next;
  }

  @override
  void dispose() {
    _disposed = true;
    _pausedDrafts = null;
    retireNotifications();
    _notices = null;
    final probe = _probe;
    _probe = null;
    if (probe != null) unawaited(probe.close().catchError((Object _) {}));
    _batcher?.flush();
    final client = _client ?? _retiring;
    _client = null;
    _retiring = null;
    if (client != null) {
      client.removeListener(_clientChanged);
      unawaited(client.close().catchError((Object _) {}));
    }
    super.dispose();
  }
}
