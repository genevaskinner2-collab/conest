import 'package:flutter/material.dart';

import '../messenger_controller.dart';
import '../network_errors.dart';
import 'route_visibility.dart';

typedef _Scope = ({
  MessengerController controller,
  Object? profile,
  bool active,
  Object? binding,
});

typedef BotCarrierActions = ({
  Future<void> Function(Future<void> Function() action) run,
  Future<void> Function() setup,
  Future<void> Function() remove,
  VoidCallback edit,
  VoidCallback cancel,
  VoidCallback save,
});

/// Keeps a bot's input and any outstanding confirmation on the profile and
/// saved bot that displayed the form. A token rotation also changes ownership,
/// even if the bot's public name and ID remain unchanged.
abstract class BotCarrierForm<T extends StatefulWidget> extends State<T> {
  MessengerController get controller;

  /// A value record of the saved settings. Retained callbacks capture only
  /// an opaque view identifier, never the saved credentials.
  Object? get botBinding;
  Future<void> saveBot(String token);
  Future<void> removeBot();
  void clearBotFields() {}

  final tokenController = TextEditingController();
  late _Scope _scope;
  Object _view = Object();
  bool _running = false;
  bool _editing = false;
  String? _error;

  bool get busy => _running || !_scope.active || _scope.profile == null;
  bool get editing => _editing;
  String? get error => _error;

  _Scope _read() => (
    controller: controller,
    profile: controller.appModeOwner,
    active: controller.conestActive,
    binding: botBinding,
  );

  @override
  void initState() {
    super.initState();
    _scope = _read();
    controller.addListener(_changed);
  }

  @override
  void didUpdateWidget(covariant T oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(_scope.controller, controller)) {
      _scope.controller.removeListener(_changed);
      controller.addListener(_changed);
    }
    _refresh();
  }

  @override
  void dispose() {
    _scope.controller.removeListener(_changed);
    tokenController.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(_refresh);
  }

  void _refresh() {
    final next = _read();
    if (next == _scope && identical(next.controller, _scope.controller)) return;
    _scope = next;
    _reset();
  }

  void _reset({bool edit = false}) {
    _view = Object();
    _running = false;
    _editing = edit;
    _error = null;
    tokenController.clear();
    clearBotFields();
  }

  bool _current(Object view) =>
      mounted && identical(view, _view) && _scope == _read();

  bool _visible(Object view) =>
      _current(view) && allContainingRoutesCurrent(context);

  Future<void> _run(Object view, Future<void> Function() action) async {
    if (!_visible(view) || busy) return;
    setState(() {
      _running = true;
      _error = null;
    });
    try {
      await action();
    } catch (failure) {
      if (!_current(view)) return;
      final message = describeActionError(failure);
      final token = tokenController.text.trim();
      _error = token.isEmpty ? message : message.replaceAll(token, '***');
    } finally {
      if (_current(view)) {
        setState(() {
          _running = false;
          _view = Object();
        });
      }
    }
  }

  /// Obtain once per build so even a delayed remove dialog or policy change
  /// can authorize only the operation the user originally chose.
  BotCarrierActions get botActions {
    final view = _view;
    Future<void> setup() async {
      // CarrierSwitch may have awaited a policy update before reaching here.
      if (!_visible(view) || !_running) return;
      await saveBot(tokenController.text);
      if (_current(view)) setState(_reset);
    }

    void edit(bool enable) {
      if (_visible(view) && !busy) setState(() => _reset(edit: enable));
    }

    return (
      run: (action) => _run(view, action),
      setup: setup,
      remove: () async {
        if (_visible(view) && _running) await removeBot();
      },
      edit: () => edit(true),
      cancel: () => edit(false),
      save: () => _run(view, setup),
    );
  }
}
