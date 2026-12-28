import 'dart:async';

import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../matrix_service.dart';
import 'matrix_verification_dialog.dart';

/// Incoming requests belong to one login. A replacement login may receive a
/// request while a previous client's accept command is still outstanding.
class MatrixVerificationRequests {
  MatrixVerificationRequests(this._context);

  final BuildContext _context;
  final _seen = <(String, String)>{};
  MatrixClientService? _client;
  Object? _session;
  Object _binding = Object();
  StreamSubscription<Map<String, dynamic>>? _events;
  DialogRoute<dynamic>? _dialog;
  bool _busy = false;
  bool _disposed = false;

  bool _current(Object binding) =>
      !_disposed &&
      identical(_binding, binding) &&
      _session != null &&
      identical(_client?.sessionIncarnation, _session) &&
      _context.mounted;

  void _changed() => bind(_client);

  void bind(MatrixClientService? client) {
    if (_disposed) return;
    final session = client?.sessionIncarnation;
    if (identical(client, _client) && identical(session, _session)) return;

    _retire();
    if (!identical(client, _client)) {
      _client?.removeListener(_changed);
      _client = client;
      client?.addListener(_changed);
    }
    _session = session;
    if (client == null || session == null) return;
    final binding = _binding;
    _events = client.verificationEvents.listen(
      (event) => unawaited(_handle(binding, client, session, event)),
      onDone: () {
        if (identical(binding, _binding)) bind(null);
      },
    );
  }

  void _retire() {
    _binding = Object();
    _busy = false;
    _seen.clear();
    unawaited(_events?.cancel());
    _events = null;
    final dialog = _dialog;
    _dialog = null;
    if (dialog == null) return;
    // Binding may change during build or disposal. Never pop an unrelated
    // route that happened to cover our request in the meantime.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (dialog.isActive) dialog.navigator?.removeRoute(dialog);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _retire();
    _client?.removeListener(_changed);
    _client = null;
    _session = null;
  }

  Future<T?> _prompt<T>(
    Object binding, {
    required WidgetBuilder builder,
    bool barrierDismissible = true,
  }) async {
    if (!_current(binding)) return null;
    final route = DialogRoute<T>(
      context: _context,
      barrierDismissible: barrierDismissible,
      builder: (context) =>
          _current(binding) ? builder(context) : const SizedBox.shrink(),
    );
    _dialog = route;
    try {
      return await Navigator.of(_context, rootNavigator: true).push(route);
    } finally {
      if (identical(_dialog, route)) _dialog = null;
    }
  }

  void _answer(Object binding, BuildContext dialog, bool accept) {
    if (!_current(binding) ||
        !dialog.mounted ||
        _dialog?.isCurrent != true ||
        !identical(ModalRoute.of(dialog), _dialog)) {
      return;
    }
    Navigator.pop(dialog, accept);
  }

  Future<void> _handle(
    Object binding,
    MatrixClientService client,
    Object session,
    Map<String, dynamic> event,
  ) async {
    final userId = event['userId'];
    final flowId = event['flowId'];
    if (!_current(binding) ||
        _busy ||
        event['type'] != 'verification_request' ||
        userId is! String ||
        userId.isEmpty ||
        flowId is! String ||
        flowId.isEmpty ||
        !_seen.add((userId, flowId))) {
      return;
    }
    if (_seen.length > 64) _seen.remove(_seen.first);
    _busy = true;
    try {
      final own = userId == client.userId;
      final accept = await _prompt<bool>(
        binding,
        builder: (context) => AlertDialog(
          title: Text(l10nOf(context).uiVerificationRequestDA06F9),
          content: Text(
            own
                ? l10nOf(context).uiYourMatrixSessionValueWants580E45(
                    (event['fromDevice'] ?? '').toString(),
                  )
                : l10nOf(context).uiValueWantsToVerifyYou61FD9D(userId),
          ),
          actions: [
            TextButton(
              onPressed: () => _answer(binding, context, false),
              child: Text(l10nOf(context).uiIgnore98F55D),
            ),
            FilledButton(
              onPressed: () => _answer(binding, context, true),
              child: Text(l10nOf(context).uiVerifyDDA6AC),
            ),
          ],
        ),
      );
      if (!_current(binding)) return;
      if (accept != true) {
        unawaited(
          client.cancelVerification(userId, flowId).catchError((Object _) {}),
        );
        return;
      }
      try {
        await client.acceptVerification(userId, flowId);
      } catch (error) {
        if (_current(binding) && _context.mounted) {
          ScaffoldMessenger.of(_context).showSnackBar(
            SnackBar(
              content: Text(
                l10nOf(_context).uiCouldNotVerifyValue3AE1C4('$error'),
              ),
            ),
          );
        }
        return;
      }
      await _prompt<void>(
        binding,
        barrierDismissible: false,
        builder: (_) => MatrixVerificationDialog(
          client: client,
          expectedSession: session,
          ownerCurrent: () => _current(binding),
          userId: userId,
          flowId: flowId,
          weStarted: false,
          otherName: own ? null : userId,
        ),
      );
    } finally {
      if (identical(binding, _binding)) _busy = false;
    }
  }
}
