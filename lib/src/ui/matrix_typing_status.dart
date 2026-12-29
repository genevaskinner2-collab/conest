import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../matrix_service.dart';
import 'route_visibility.dart';

/// Lives only in the open room header. A missed stop event expires locally.
class MatrixTypingStatus extends StatefulWidget {
  const MatrixTypingStatus({
    super.key,
    required this.client,
    required this.membership,
    required this.roomId,
  });

  final MatrixClientService client;
  final Object membership;
  final String roomId;

  @override
  State<MatrixTypingStatus> createState() => _MatrixTypingStatusState();
}

class _MatrixTypingStatusState extends State<MatrixTypingStatus>
    with WidgetsBindingObserver {
  late final StreamSubscription<List<String>> _subscription;
  Timer? _expiry;
  List<String> _senders = const [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _subscription = widget.client
        .typingNotifications(widget.roomId, widget.membership)
        .listen(_update);
  }

  bool get _visible =>
      mounted &&
      identical(
        widget.membership,
        widget.client.roomIncarnation(widget.roomId),
      ) &&
      (WidgetsBinding.instance.lifecycleState == null ||
          WidgetsBinding.instance.lifecycleState ==
              AppLifecycleState.resumed) &&
      TickerMode.valuesOf(context).enabled &&
      allContainingRoutesCurrent(context);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_visible) {
      _expiry?.cancel();
      _senders = const [];
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _update(const []);
  }

  void _update(List<String> users) {
    if (!mounted) return;
    _expiry?.cancel();
    final next = users.isNotEmpty && _visible ? users : const <String>[];
    if (next.isNotEmpty) {
      _expiry = Timer(const Duration(seconds: 8), () => _update(const []));
    }
    if (!listEquals(next, _senders)) setState(() => _senders = next);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _expiry?.cancel();
    unawaited(_subscription.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Text(switch (_senders) {
    [] => l10nOf(context).uiMatrix58947E,
    [final one] => '$one is typing…',
    [final one, final two] => '$one and $two are typing…',
    _ => 'Several people are typing…',
  }, key: const ValueKey('matrix-typing-status'));
}
