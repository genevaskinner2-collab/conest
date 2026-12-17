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

/// Parse a structured platform callback without using the foreground account.
/// The platform supplies an opaque ID and action, never routing authority.
/// This produces an intent only. The caller must recheck access on dispatch.
/// Legacy tray clicks continue through DesktopNotifications unchanged.
WindowsNotificationIntent? resolveWindowsNotification(
  Object? payload,
  WindowsNotificationRegistry registry,
) {
  if (payload is! Map || payload.length < 2 || payload.length > 3) return null;
  final id = payload['notificationId'];
  final name = payload['action'];
  if (id is! String || id.isEmpty || id.length > 128 || id.trim() != id) {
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
        value.contains('\u0000')) {
      return null;
    }
    text = value;
  } else if (payload.length != 2) {
    return null;
  }

  final target = registry.takeIfCurrent(id, action);
  if (target == null || target.accountId.isEmpty || target.chat.isEmpty) {
    return null;
  }
  if (action == WindowsNotificationAction.markRead &&
      (target.throughMessageId?.isEmpty ?? true)) {
    return null;
  }
  return (target: target, action: action, text: text);
}
