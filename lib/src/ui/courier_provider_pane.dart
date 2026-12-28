import 'package:flutter/material.dart';

import 'route_visibility.dart';

/// Open a provider's existing route in the conversation column. Keeping a real
/// route preserves its account checks, read visibility and nested history pages.
/// Each selection owns a navigator so switching chats disposes the old session.
class CourierProviderPane extends StatefulWidget {
  CourierProviderPane({
    required this.navigatorKey,
    required this.open,
    required this.onClose,
  }) : super(key: GlobalObjectKey(navigatorKey));

  final GlobalKey<NavigatorState> navigatorKey;

  final ValueChanged<BuildContext> open;
  final VoidCallback onClose;

  @override
  State<CourierProviderPane> createState() => _CourierProviderPaneState();
}

class _CourierProviderPaneState extends State<CourierProviderPane> {
  final _landing = GlobalKey();
  late final _observer = _ProviderObserver(() {
    if (mounted) widget.onClose();
  });

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final context = _landing.currentContext;
      if (context == null || !allContainingRoutesCurrent(context)) {
        widget.onClose();
        return;
      }
      widget.open(context);
      // A stale row may have been rejected by the provider's admission checks.
      if (!widget.navigatorKey.currentState!.canPop()) widget.onClose();
    });
  }

  @override
  Widget build(BuildContext context) => Navigator(
    key: widget.navigatorKey,
    observers: [_observer],
    onGenerateRoute: (settings) => PageRouteBuilder<void>(
      settings: settings,
      pageBuilder: (context, _, _) => SizedBox.expand(key: _landing),
    ),
  );
}

class _ProviderObserver extends NavigatorObserver {
  _ProviderObserver(this.onClose);
  final VoidCallback onClose;

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (previousRoute?.isFirst == true) onClose();
  }
}
