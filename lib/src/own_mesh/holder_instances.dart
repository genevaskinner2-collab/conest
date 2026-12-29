part of '../transport.dart';

/// Opaque local markers only. A carrier may restart under the same adapter
/// and registration, or change its signed-in account without restarting.
typedef HolderConnection = ({Object generation, Object owner});

/// The record may be reconstructed on every observation. Its markers must
/// still be the same objects even when an SDK compares sessions by value.
bool sameHolderConnection(HolderConnection? old, HolderConnection? current) =>
    identical(old?.generation, current?.generation) &&
    identical(old?.owner, current?.owner);

abstract interface class HolderTransport {
  /// Absent while stopped or after the underlying owner signs out.
  HolderConnection? get holderConnection;
}

/// An already authorized local account. Only the session owner can open,
/// replace or shut down its adapter. An observation never grants a session.
final class LocalHolderAccount {
  const LocalHolderAccount({
    required this.id,
    required this.adapter,
    required this.session,
    required this.authorized,
    this.reachable = true,
    this.cooldownUntil,
  });

  final String id;
  final TransportAdapter adapter;
  final Object session;
  final bool Function() authorized;
  final bool reachable;
  final DateTime? cooldownUntil;
}

final class _HeldAccount {
  _HeldAccount(this.account, this.registration, this.limiter, this.connection);
  final LocalHolderAccount account;
  final TransportRegistration registration;
  final NetworkLimiter limiter;
  final HolderConnection? connection;
  TransportAdapter get adapter => account.adapter;
}

extension HolderInstances on TransportRegistry {
  static const maxActivePerKind = 3;
  static const maxConfigured = 64;
  static final _id = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$');

  /// Withdraw private access synchronously on profile turnover, before
  /// any asynchronous carrier shutdown. Session disposal stays local.
  void clearLocalHolders() => _retireHeldAccounts();

  /// Target only unspent private turns for this link. A second grant
  /// issued while an older decision was being saved remains independent.
  void withdrawQueuedHolders(
    bool Function(String peer) removed, {
    bool destinations = false,
    Object? previousChoice,
  }) {
    bool affected(HolderTurn holder) {
      final route = holder._route;
      if (route == null ||
          (previousChoice != null &&
              !identical(previousChoice, route.choice))) {
        return false;
      }
      return removed(route.peer) || (destinations && removed(route.recipient));
    }

    for (final registration in _registrations.values) {
      registration._withdraw(affected);
    }
    for (final instance in _heldAccounts?.values ?? const <_HeldAccount>[]) {
      instance.registration._withdraw(affected);
    }
  }

  void _retireHeldAccounts([TransportKind? kind]) {
    _holderTurn++;
    if (kind == null) {
      _holderScope = Object();
      for (final registration in _registrations.values) {
        registration._withdraw((_) => true);
      }
    }
    _heldAccounts?.removeWhere((key, entry) {
      if (kind != null && kind != key.$1) return false;
      entry.registration._retired = true;
      return true;
    });
  }

  /// Keep healthy incumbents before using another authorized account. The
  /// existing adapter owns the first slot and all ordinary discovery. Quiet
  /// or unavailable accounts do not acquire a registration or get polled.
  /// No account metadata, session or sharing mode is written into the vault.
  List<TransportRegistration> reconcileLocalHolders(
    TransportKind kind,
    List<LocalHolderAccount> accounts, {
    required int powerSlots,
  }) {
    final primary = _registrations[kind];
    final remaining = powerSlots.clamp(1, maxActivePerKind) - 1;
    if (primary == null ||
        !_supportedAccount(kind) ||
        remaining == 0 ||
        accounts.length > maxConfigured) {
      _retireHeldAccounts(kind);
      return const [];
    }
    final turn = ++_holderTurn;
    final now = _now();
    final selected = <TransportInstanceKey, _HeldAccount>{};
    final incoming = <TransportInstanceKey, _HeldAccount>{};
    final known = <String>{};
    final adapters = Set<TransportAdapter>.identity()..add(_adapters[kind]!);
    final budgets = Set<NetworkLimiter>.identity();
    final sessions = Set<Object>.identity();
    for (final held in _heldAccounts?.values ?? const <_HeldAccount>[]) {
      if (held.registration.instance.$1 == kind) continue;
      budgets.add(held.limiter);
      sessions.add(held.account.session);
    }
    for (final primary in _adapters.values) {
      if (primary case RateLimited(:final limiter?)) {
        budgets.add(limiter);
      }
    }
    try {
      for (final account in accounts) {
        final id = account.id;
        if (!_id.hasMatch(id) || !known.add(id)) {
          throw const FormatException('Ambiguous local instance');
        }
        if (!account.reachable ||
            (account.cooldownUntil?.isAfter(now) ?? false) ||
            !account.authorized()) {
          continue;
        }
        final adapter = account.adapter;
        final connection = switch (adapter) {
          HolderTransport(:final holderConnection) => holderConnection,
          _ => null,
        };
        if (adapter is HolderTransport && connection == null) continue;
        if (adapter.kind != kind || !adapters.add(adapter)) {
          throw const FormatException('Ambiguous local adapter');
        }
        final turns = switch (adapter) {
          RateLimited(:final limiter) => limiter,
          _ => null,
        };
        if (turns == null) continue;
        if (!budgets.add(turns) || !sessions.add(account.session)) {
          throw const FormatException('Ambiguous account owner');
        }
        final key = (kind, id);
        final old = _heldAccounts?[key];
        final incumbent =
            old != null &&
            identical(old.account.session, account.session) &&
            sameHolderConnection(old.connection, connection) &&
            identical(old.adapter, adapter) &&
            identical(old.limiter, turns);
        final target = incumbent ? selected : incoming;
        if (target.length < remaining) {
          target[key] = _HeldAccount(
            account,
            incumbent ? old.registration : TransportRegistration._(key),
            turns,
            connection,
          );
        }
      }
    } catch (_) {
      if (turn == _holderTurn) _retireHeldAccounts(kind);
      return const [];
    }
    // A policy callback can synchronously unregister, stop or reconcile.
    if (turn != _holderTurn || !identical(primary, _registrations[kind])) {
      return const [];
    }
    for (final entry in incoming.entries.take(remaining - selected.length)) {
      selected[entry.key] = entry.value;
    }
    final held = _heldAccounts ??= {};
    held.removeWhere((key, entry) {
      if (key.$1 != kind ||
          identical(selected[key]?.registration, entry.registration)) {
        return false;
      }
      entry.registration._retired = true;
      return true;
    });
    held.addAll(selected);
    return [for (final entry in selected.values) entry.registration];
  }

  static bool _supportedAccount(TransportKind kind) =>
      kind == TransportKind.xmpp ||
      kind == TransportKind.matrix ||
      kind == TransportKind.deltaChat;

  /// The calling controller supplies live authority for one confirmed link
  /// and one sealed operation. Authority is rechecked at each actual handoff.
  HolderTurn? holderTurn(
    TransportInstanceKey key, {
    required bool Function() authorized,
    ({String peer, String recipient, Object choice})? privateRoute,
  }) {
    final registration = registrationFor(key);
    if (registration == null ||
        (key.$1.isCarrier && !_supportedAccount(key.$1))) {
      return null;
    }
    final adapter = adapterForRegistration(registration);
    final budget = switch (adapter) {
      RateLimited(:final limiter) => limiter,
      _ => null,
    };
    if (key.$1.isCarrier && budget == null) return null;
    final connection = switch (adapter) {
      HolderTransport(:final holderConnection) => holderConnection,
      _ => null,
    };
    if (adapter is HolderTransport && connection == null) return null;
    final turn = HolderTurn._(
      this,
      _holderScope,
      registration,
      authorized,
      budget,
      connection,
      _heldAccounts?[key]?.account.authorized,
      privateRoute,
    );
    return turn.current ? turn : null;
  }
}

/// The account limiter checks this immediately before spending a queued
/// turn. A revoked device must not consume a healthy chat's next slot.
final class _HolderWait extends LimiterWaitProbe {
  _HolderWait(this.turn) : super(ownerWaits: turn.registration._pending);
  final HolderTurn turn;

  @override
  Object? get queueCancellation =>
      turn.current ? null : const TransportSendCancelled('Holder retired.');
}

/// A route plan can outlive the connection under which it was ranked,
/// even on the same adapter. Retain the local markers only. A matching
/// attempt still needs its own live authorization and account turn.
final class HolderObservation {
  HolderObservation(HolderTurn turn)
    : _profile = turn._profile,
      _registration = turn.registration,
      _connection = turn.connection,
      _budget = turn._budget;

  final Object _profile;
  final TransportRegistration _registration;
  final HolderConnection? _connection;
  final NetworkLimiter? _budget;

  bool matches(HolderTurn turn) =>
      identical(_profile, turn._profile) &&
      identical(_registration, turn.registration) &&
      identical(_budget, turn._budget) &&
      sameHolderConnection(_connection, turn.connection);
}

/// One operation on the exact locally owned transport. Reachability alone
/// cannot replace either account authorization or the confirmed peer check.
final class HolderTurn {
  HolderTurn._(
    this._registry,
    this._profile,
    this.registration,
    this._authorized,
    this._budget,
    this.connection,
    this._issuer,
    this._route,
  );
  final TransportRegistry _registry;
  final Object _profile;
  final TransportRegistration registration;
  final bool Function() _authorized;
  final NetworkLimiter? _budget;
  final HolderConnection? connection;
  final bool Function()? _issuer;
  final ({String peer, String recipient, Object choice})? _route;
  bool _queued = false;
  bool _cancelled = false;
  LimiterWaitProbe? _wait;

  bool get current {
    if (_valid()) return true;
    cancel();
    return false;
  }

  bool _valid() {
    if (_cancelled ||
        registration._retired ||
        !identical(_profile, _registry._holderScope)) {
      return false;
    }
    final key = registration.instance;
    try {
      final owner = _registry._heldAccounts?[key];
      if (key != defaultTransportInstance(key.$1)) {
        final issuer = _issuer;
        if (owner == null ||
            issuer == null ||
            !sameHolderConnection(owner.connection, connection) ||
            (!identical(issuer, owner.account.authorized) && !issuer()) ||
            !owner.account.authorized() ||
            !identical(_budget, owner.limiter)) {
          return false;
        }
      }
      if (!_authorized()) return false;
      final current = _registry.adapterForRegistration(registration);
      if (current == null ||
          (current is HolderTransport &&
              !sameHolderConnection(
                (current as HolderTransport).holderConnection,
                connection,
              )) ||
          (current is RateLimited &&
              !identical((current as RateLimited).limiter, _budget)) ||
          !identical(owner, _registry._heldAccounts?[key])) {
        return false;
      }
    } catch (_) {
      return false;
    }
    return !_cancelled &&
        !registration._retired &&
        identical(_profile, _registry._holderScope) &&
        _registry.adapterForRegistration(registration) != null;
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _wait?.abandoned = true;
    _wait = null;
  }

  void check() {
    if (!current) throw const TransportSendCancelled('Holder retired.');
  }

  bool _claimCarrier() {
    if (_queued) return false;
    _queued = true;
    return current;
  }

  /// Raw account commands take the existing account limiter. An adapter
  /// already pacing its frames uses [check] directly to avoid charging twice.
  Future<T> withAccountTurn<T>(
    Future<T> Function(void Function() beforeHandoff) send, {
    int cost = 1,
    Duration? maxWait,
  }) async {
    if (_queued) {
      throw const TransportSendCancelled('Holder turn already used.');
    }
    _queued = true;
    try {
      check();
      final turns = _budget;
      if (turns == null) {
        throw const TransportSendCancelled('No account budget.');
      }
      final wait = _wait = _HolderWait(this);
      return await runZoned(
        () => turns.run(
          () {
            check();
            return send(check);
          },
          cost: cost,
          maxWait: maxWait,
          priority: LimiterPriority.bulk,
        ),
        zoneValues: {LimiterWaitProbe.zoneKey: wait},
      );
    } finally {
      cancel();
    }
  }
}
