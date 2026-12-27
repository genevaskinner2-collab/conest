import 'account/notification_routes.dart';

/// Local action names match the desktop notification handlers.
enum WindowsNotificationAction { open, markRead, reply }

/// Trusted snapshot captured when the notification was shown.
typedef WindowsNotificationTarget = ({
  String accountId,
  String chat,
  String? throughMessageId,
});

/// A local registry must atomically consume a live, single-use notification
/// ID only if the issuing session is still valid, the notification has not
/// been replaced and the requested action was offered. Never reuse IDs
/// across logins. A missing registry after restart must fail closed.
abstract interface class WindowsNotificationRegistry {
  WindowsNotificationTarget? takeIfCurrent(
    String notificationId,
    WindowsNotificationAction action,
  );
}

typedef WindowsNotificationIntent = ({
  WindowsNotificationTarget target,
  WindowsNotificationAction action,
  String? text,
});

typedef BoundWindowsNotification<T extends Object> = ({
  T handle,
  WindowsNotificationIntent intent,
});

/// Keeps the parsed reply and its one-use authorization together. The
/// runtime must recheck chat permissions after any waits, then dispatch
/// synchronously with its own login. Never send from the preview alone.
final class WindowsAccountAction {
  WindowsAccountAction._(this._bound);

  final BoundWindowsNotification<NotificationDispatch> _bound;

  static WindowsAccountAction? resolve(
    Object? payload,
    NotificationRoutes routes,
  ) {
    final bound = resolveBoundWindowsNotification(
      payload,
      routes.takeIfCurrent,
      (handle) => handle.target,
    );
    return bound == null ? null : WindowsAccountAction._(bound);
  }

  WindowsNotificationIntent? get preview =>
      _bound.handle.target == null ? null : _bound.intent;

  bool dispatchIfCurrent(
    NotificationSession session,
    void Function(WindowsNotificationIntent intent) dispatch,
  ) => _bound.handle.dispatchIfCurrent(session, (_, _) {
    dispatch(_bound.intent);
  });
}

// Dart exposes an unpaired UTF-16 code unit as a surrogate rune. Reject it
// before consuming the ID so encoding cannot silently change the reply.
bool _hasUnpairedSurrogate(String value) =>
    value.runes.any((rune) => rune >= 0xd800 && rune <= 0xdfff);

final _idControls = RegExp(r'[\x00-\x1f\x7f-\x9f]');

/// Parse a structured platform callback without using the foreground account.
/// The platform supplies an opaque ID and action, never routing authority.
/// This produces an intent only. The caller must recheck access on dispatch.
/// Legacy tray clicks continue through DesktopNotifications unchanged.
WindowsNotificationIntent? resolveWindowsNotification(
  Object? payload,
  WindowsNotificationRegistry registry,
) => _resolve(payload, registry.takeIfCurrent, (target) => target)?.intent;

/// Pass NotificationRoutes.takeIfCurrent and (handle) => handle.target.
/// Keep the returned handle with this intent until dispatchIfCurrent runs.
/// The target snapshot alone cannot authorize an action after a login change.
BoundWindowsNotification<T>? resolveBoundWindowsNotification<T extends Object>(
  Object? payload,
  T? Function(String id, String action) takeIfCurrent,
  WindowsNotificationTarget? Function(T handle) targetOf,
) =>
    _resolve(payload, (id, action) => takeIfCurrent(id, action.name), targetOf);

BoundWindowsNotification<T>? _resolve<T extends Object>(
  Object? payload,
  T? Function(String id, WindowsNotificationAction action) takeIfCurrent,
  WindowsNotificationTarget? Function(T handle) targetOf,
) {
  if (payload is! Map || payload.length < 2 || payload.length > 3) return null;
  final id = payload['notificationId'];
  final name = payload['action'];
  if (id is! String ||
      id.isEmpty ||
      id.length > 128 ||
      id.trim() != id ||
      _idControls.hasMatch(id) ||
      _hasUnpairedSurrogate(id)) {
    return null;
  }
  if (name is! String || name.length > 8) return null;
  final action = switch (name) {
    'open' => WindowsNotificationAction.open,
    'markRead' => WindowsNotificationAction.markRead,
    'reply' => WindowsNotificationAction.reply,
    _ => null,
  };
  if (action == null) return null;

  String? text;
  if (action == WindowsNotificationAction.reply) {
    final value = payload['text'];
    if (value is! String ||
        value.length > 4096 ||
        value.trim().isEmpty ||
        value.contains('\u0000') ||
        _hasUnpairedSurrogate(value)) {
      return null;
    }
    text = value;
  } else if (payload.length != 2) {
    return null;
  }

  // Never repair a consumed route. UTF-8 replacement could redirect it
  // to a different account, chat or message.
  final handle = takeIfCurrent(id, action);
  if (handle == null) return null;
  final target = targetOf(handle);
  if (target == null ||
      target.accountId.trim().isEmpty ||
      target.chat.trim().isEmpty ||
      _hasUnpairedSurrogate(target.accountId) ||
      _hasUnpairedSurrogate(target.chat)) {
    return null;
  }
  final boundary = target.throughMessageId;
  if (boundary != null && _hasUnpairedSurrogate(boundary)) return null;
  if (action == WindowsNotificationAction.markRead &&
      (boundary?.trim().isEmpty ?? true)) {
    return null;
  }
  return (handle: handle, intent: (target: target, action: action, text: text));
}
