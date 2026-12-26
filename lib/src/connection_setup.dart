import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import 'bitchat_carrier.dart';
import 'messenger_controller.dart';
import 'transport_models.dart';
import 'xmpp/xmpp_carrier.dart';
import 'xmpp/xmpp_registration.dart';

enum SetupResult { pending, working, configured, needsInput, failed }

const automaticRoutes = [
  TransportKind.lan,
  TransportKind.iroh,
  TransportKind.conestRelay,
  TransportKind.nostr,
  TransportKind.bitchat,
  TransportKind.tor,
  TransportKind.deltaChat,
  TransportKind.xmpp,
];

typedef SetupAttempt =
    Future<SetupResult> Function(
      TransportKind kind, {
      required bool background,
      required XmppCaptchaSolver solve,
    });

/// A short-lived queue scoped to one unlocked identity. At most two routes
/// can probe concurrently, including when a user taps several retry buttons.
class ConnectionSetup extends ChangeNotifier {
  ConnectionSetup({
    required this.current,
    required this.attempt,
    this.stillConfigured,
  });

  static final _sessions = Expando<ConnectionSetup>();
  static ConnectionSetup? existing(MessengerController controller) {
    final session = _sessions[controller];
    return session != null && session.current() ? session : null;
  }

  static ConnectionSetup forProfile(MessengerController controller) {
    final existingSession = existing(controller);
    if (existingSession != null) return existingSession;
    final owner = controller.nostrSettingsOwner;
    bool current() =>
        identical(owner, controller.nostrSettingsOwner) &&
        controller.identity != null &&
        controller.conestActive;
    return _sessions[controller] = ConnectionSetup(
      current: current,
      attempt: _Actions(controller, current).run,
      stillConfigured: (kind) => switch (kind) {
        TransportKind.nostr => controller.nostrCarrierConfig != null,
        TransportKind.tor => controller.torCarrierConfig != null,
        TransportKind.bitchat =>
          controller.bitchatChannel?.state == BitchatCarrierState.running,
        TransportKind.xmpp => controller.xmppCarrierConfig != null,
        TransportKind.deltaChat => controller.emailCarrierConfig != null,
        TransportKind.conestRelay =>
          controller.identity?.configuredRelays.isNotEmpty == true,
        _ => true,
      },
    );
  }

  final bool Function() current;
  final SetupAttempt attempt;
  final bool Function(TransportKind)? stillConfigured;
  final _queue =
      Queue<
        ({
          TransportKind kind,
          bool background,
          XmppCaptchaSolver solve,
          bool hadAccount,
        })
      >();
  final _states = <TransportKind, SetupResult>{};
  int _workers = 0;
  bool dismissed = false;
  Map<TransportKind, SetupResult> get states {
    if (stillConfigured == null || !current()) {
      return UnmodifiableMapView(_states);
    }
    return Map.unmodifiable({
      for (final entry in _states.entries)
        entry.key:
            entry.value == SetupResult.configured &&
                !stillConfigured!(entry.key)
            ? SetupResult.needsInput
            : entry.value,
    });
  }

  // Opening Settings projects current configuration without inventing
  // attempts, re-registering removed accounts or changing the retry budget.
  Map<TransportKind, SetupResult> report({
    required bool showSaved,
    required bool bluetoothStarting,
  }) {
    if (!current()) return const {};
    SetupResult status(TransportKind kind) {
      final result = _states[kind];
      if (result == SetupResult.pending || result == SetupResult.working) {
        return result!;
      }
      if (kind == TransportKind.bitchat &&
          bluetoothStarting &&
          result == null) {
        return SetupResult.working;
      }
      if (stillConfigured?.call(kind) == true) return SetupResult.configured;
      if (result == SetupResult.configured && stillConfigured != null) {
        return SetupResult.needsInput;
      }
      return result ?? SetupResult.needsInput;
    }

    return {
      for (final kind in showSaved ? automaticRoutes : _states.keys)
        kind: status(kind),
    };
  }

  bool get hasAttempts => _states.isNotEmpty;
  bool get busy => _workers > 0 || _queue.isNotEmpty;

  // A manual panel can satisfy these setup checks without another attempt.
  // Never start a registration or change transport policy on panel close.
  void refreshConfigured(MessengerController controller, TransportKind kind) {
    if (!identical(existing(controller), this)) return;
    if (kind != TransportKind.xmpp &&
        kind != TransportKind.deltaChat &&
        kind != TransportKind.conestRelay) {
      return;
    }
    final status = _states[kind];
    if (status == null ||
        status == SetupResult.pending ||
        status == SetupResult.working) {
      return;
    }
    final policy = controller.identity?.connectivity.policyFor(kind);
    if (policy != TransportPolicy.automatic &&
        policy != TransportPolicy.preferred) {
      return;
    }
    if (stillConfigured?.call(kind) != true) return;
    _states[kind] = SetupResult.configured;
    notifyListeners();
  }

  void dismiss() {
    dismissed = true;
    notifyListeners();
  }

  void start(
    Iterable<TransportKind> routes, {
    required bool background,
    required XmppCaptchaSolver solve,
  }) {
    if (!current()) return;
    for (final kind in routes) {
      final state = _states[kind];
      final createsAccount =
          kind == TransportKind.xmpp || kind == TransportKind.deltaChat;
      if (state == SetupResult.pending ||
          state == SetupResult.working ||
          (background && createsAccount && state == SetupResult.needsInput) ||
          // A removed account must never be recreated in the background.
          // Only a new guided choice or an explicit retry can replace it.
          (state == SetupResult.configured &&
              (background || stillConfigured?.call(kind) != false))) {
        continue;
      }
      _states[kind] = SetupResult.pending;
      _queue.addLast((
        kind: kind,
        background: background,
        solve: solve,
        hadAccount: createsAccount && stillConfigured?.call(kind) == true,
      ));
    }
    dismissed = false;
    while (_workers < 2 && _queue.isNotEmpty) {
      _workers++;
      unawaited(_work());
    }
    notifyListeners();
  }

  Future<void> _work() async {
    try {
      while (_queue.isNotEmpty && current()) {
        final (:kind, :background, :solve, :hadAccount) = _queue.removeFirst();
        _states[kind] = SetupResult.working;
        notifyListeners();
        // Registration has its own two-attempt limit so it can reuse the
        // same mailbox and stop on ambiguous or user-cancelled submissions.
        final tries =
            kind == TransportKind.deltaChat || kind == TransportKind.xmpp
            ? 1
            : 2;
        var outcome = SetupResult.failed;
        for (var i = 0; i < tries && current(); i++) {
          // An account that existed when this route was queued could have
          // been removed while both setup workers were busy. Checking an
          // existing account does not authorize creating a replacement.
          if (hadAccount && stillConfigured?.call(kind) != true) {
            outcome = SetupResult.needsInput;
            break;
          }
          try {
            outcome = await attempt(kind, background: background, solve: solve);
          } on XmppRegistrationCancelled {
            outcome = SetupResult.needsInput;
          } on XmppAccountCreationException catch (error) {
            outcome =
                error.outcomes.any(
                  (o) =>
                      !o.fromList &&
                      {
                        XmppServerStatus.webSignup,
                        XmppServerStatus.needsMore,
                        XmppServerStatus.captcha,
                      }.contains(o.status),
                )
                ? SetupResult.needsInput
                : SetupResult.failed;
          } catch (_) {
            outcome = SetupResult.failed;
          }
          if (outcome != SetupResult.failed) break;
        }
        if (!current()) break;
        _states[kind] = outcome;
        notifyListeners();
      }
    } finally {
      _workers--;
      if (!current()) _queue.clear();
      notifyListeners();
    }
  }
}

class _Actions {
  _Actions(this.controller, this.current);
  final MessengerController controller;
  final bool Function() current;

  Future<SetupResult> run(
    TransportKind kind, {
    required bool background,
    required XmppCaptchaSolver solve,
  }) async {
    final c = controller;
    bool allowed() {
      final policy = c.identity?.connectivity.policyFor(kind);
      return current() &&
          (policy == TransportPolicy.automatic ||
              policy == TransportPolicy.preferred);
    }

    if (!allowed()) return SetupResult.needsInput;
    // Configured means setup has completed. Reachability is independently
    // observed by the connection screen and by delivery receipts.
    switch (kind) {
      case TransportKind.lan:
      case TransportKind.iroh:
        return SetupResult.configured;
      case TransportKind.conestRelay:
        if (c.configuredRelays.isEmpty) return SetupResult.needsInput;
      case TransportKind.nostr:
        if (c.nostrCarrierConfig == null && !await c.enableNostrCarrier()) {
          return SetupResult.failed;
        }
      case TransportKind.bitchat:
        final mesh = c.bitchatChannel?.state;
        if (!c.bitchatAvailable) return SetupResult.needsInput;
        if (mesh != BitchatCarrierState.running &&
            mesh != BitchatCarrierState.starting) {
          // A denied prompt can leave a saved config. Only an explicit
          // foreground choice may ask for access again.
          if (background) return SetupResult.needsInput;
          await c.enableBitchatCarrier();
        }
        if (!allowed()) return SetupResult.needsInput;
        return _bluetooth();
      case TransportKind.tor:
        if (!c.torAvailable) return SetupResult.needsInput;
        if (c.torCarrierConfig == null) await c.enableTorCarrier();
      case TransportKind.deltaChat:
        if (c.emailCarrierConfig == null) await c.setUpAutomaticChatmail();
        if (c.emailCarrierConfig == null) return SetupResult.failed;
      case TransportKind.xmpp:
        if (c.xmppCarrierConfig == null) {
          final jid = await c.enableXmppCarrier(
            automaticSetup: true,
            captchaSolver: (challenge) async =>
                allowed() ? await solve(challenge) : null,
          );
          if (jid == null) return SetupResult.needsInput;
        }
      default:
        return SetupResult.needsInput;
    }
    return allowed() ? SetupResult.configured : SetupResult.needsInput;
  }

  Future<SetupResult> _bluetooth() async {
    final result = Completer<SetupResult>();
    void observe() {
      if (result.isCompleted) return;
      final state = controller.bitchatChannel?.state;
      if (!current() || state == BitchatCarrierState.failed) {
        result.complete(SetupResult.needsInput);
      } else if (state == BitchatCarrierState.running) {
        result.complete(SetupResult.configured);
      }
    }

    controller.addListener(observe);
    try {
      observe();
      return await result.future.timeout(
        const Duration(seconds: 45),
        onTimeout: () => SetupResult.needsInput,
      );
    } finally {
      controller.removeListener(observe);
    }
  }
}
