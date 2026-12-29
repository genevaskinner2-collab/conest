import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'native_library.dart' show conestNativeLibraryCandidates;

enum NotificationContent { skip, generic, sender, full }

typedef _QuietNative = Int32 Function(Uint8, Uint8, Uint16, Uint16, Uint16);
typedef _Quiet = int Function(int, int, int, int, int);
typedef _NoticeNative = Int32 Function(Uint8, Uint8);
typedef _Notice = int Function(int, int);
typedef _TailNative = Int32 Function(Pointer<Int64>, UintPtr, Pointer<Int64>);
typedef _Tail = int Function(Pointer<Int64>, int, Pointer<Int64>);
typedef _Calls = ({_Notice notice, _Quiet quiet, _Tail tail});

const _batch = 512;
const _fields = 15;
final _native = _load();

_Calls? _load() {
  const quiet = 'conest_quiet_hours_v1';
  const notice = 'conest_notification_v1';
  const tail = 'conest_notification_tail_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(quiet) ||
        !library.providesSymbol(notice) ||
        !library.providesSymbol(tail)) {
      return null;
    }
    final calls = (
      notice: library.lookupFunction<_NoticeNative, _Notice>(
        notice,
        isLeaf: true,
      ),
      quiet: library.lookupFunction<_QuietNative, _Quiet>(quiet, isLeaf: true),
      tail: library.lookupFunction<_TailNative, _Tail>(tail, isLeaf: true),
    );
    final state = calloc<Int64>(_fields + 9);
    try {
      final rows = state + _fields;
      rows.asTypedList(9).setAll(0, [10, 4, 6, 12, 2, 6, 13, 8, 7]);
      if (calls.notice(1, 2) != 1 ||
          calls.notice(25, 0) != 0 ||
          calls.notice(57, 0) != 3 ||
          calls.quiet(64, 1, 359, 1320, 360) != 1 ||
          calls.quiet(64, 1, 360, 1320, 360) != 0 ||
          calls.tail(rows, 3, state) != 1 ||
          state[1] != 2 ||
          state[4] != 2 ||
          state[6] != 2 ||
          state[8] != 1) {
        throw StateError('Notification policy ABI mismatch.');
      }
    } finally {
      calloc.free(state);
    }
    return calls;
  }
  return null;
}

bool inQuietHours(Set<int> days, DateTime local, int start, int end) {
  final weekday = local.weekday;
  final minute = local.hour * 60 + local.minute;
  final native = _native;
  if (native != null && start >= 0 && start < 1440 && end >= 0 && end < 1440) {
    var mask = 0;
    for (final day in days) {
      if (day >= 1 && day <= 7) mask |= 1 << (day - 1);
    }
    return native.quiet(mask, weekday, minute, start, end) == 1;
  }
  if (start <= end) {
    return days.contains(weekday) && minute >= start && minute < end;
  }
  // Previous calendar day, even across a daylight-saving transition.
  return (minute >= start && days.contains(weekday)) ||
      (minute < end && days.contains(weekday == 1 ? 7 : weekday - 1));
}

NotificationContent notificationContent({
  required bool enabled,
  required bool muted,
  required bool focused,
  required bool group,
  required bool mentionsOnly,
  required bool mentioned,
  required int preview,
}) {
  if (preview < 0 || preview > 2) return NotificationContent.skip;
  final native = _native;
  if (native != null) {
    final flags =
        (enabled ? 1 : 0) |
        (muted ? 2 : 0) |
        (focused ? 4 : 0) |
        (group ? 8 : 0) |
        (mentionsOnly ? 16 : 0) |
        (mentioned ? 32 : 0);
    return NotificationContent.values[native.notice(flags, preview)];
  }
  if (!enabled || muted || focused || (group && mentionsOnly && !mentioned)) {
    return NotificationContent.skip;
  }
  return switch (preview) {
    0 => NotificationContent.full,
    1 => NotificationContent.sender,
    _ => NotificationContent.generic,
  };
}

typedef NotificationFact = ({
  int created,
  int? lamport,
  bool outbound,
  bool visible,
});
typedef NotificationTail<T> = ({List<T> rows, T? through});

/// Keep only five inbound rows, in the same order as the visible timeline.
/// A mixed or tied group needs the full deployed comparator.
NotificationTail<T>? notificationTail<T>(
  List<T> messages,
  NotificationFact Function(T) facts,
) {
  final native = _native;
  if (native == null || messages.length > 0x7fffffff) return null;
  if (messages.isEmpty) return (rows: <T>[], through: null);
  final capacity = messages.length.clamp(1, _batch);
  final state = calloc<Int64>(_fields + capacity * 3);
  try {
    final input = state + _fields;
    final words = input.asTypedList(capacity * 3);
    var count = 0;
    for (final message in messages) {
      final fact = facts(message);
      final pos = (count % capacity) * 3;
      words[pos] = fact.created;
      words[pos + 1] = fact.lamport ?? fact.created;
      words[pos + 2] =
          (fact.outbound ? 1 : 0) |
          (fact.visible ? 2 : 0) |
          (fact.lamport != null ? 4 : 0);
      count++;
      if (count < messages.length && count % capacity != 0) continue;
      final code = native.tail(input, pos ~/ 3 + 1, state);
      if (code == 0) return null;
      if (code != 1 || state[0] != count) {
        throw StateError('Invalid notification summary.');
      }
    }
    final through = state[1];
    final used = state[4];
    if (used < 0 ||
        used > 5 ||
        through < 0 ||
        through > messages.length ||
        (used > 0 && through == 0)) {
      throw StateError('Invalid notification ordinals.');
    }
    return (
      through: through == 0 ? null : messages[through - 1],
      rows: [for (var i = 0; i < used; i++) messages[state[6 + i * 2] - 1]],
    );
  } finally {
    calloc.free(state);
  }
}

enum NoticeRequest { unknown, mark, reply, answer, decline }

enum NoticeAction {
  ignore,
  queue,
  mark,
  reply,
  answer,
  decline,
  failedHidden,
  failedSender,
  failedFull,
}

typedef _ActionNative = Int32 Function(Uint8, Uint16, Uint8, Uint8);
typedef _Action = int Function(int, int, int, int);
final _action = _loadAction();

_Action? _loadAction() {
  const name = 'conest_notification_action_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final action = library.lookupFunction<_ActionNative, _Action>(
      name,
      isLeaf: true,
    );
    if (action(0, 0, 0, 0) != 0 ||
        action(1, 2, 31, 0) != 1 ||
        action(1, 25, 32, 0) != 2 ||
        action(2, 41, 0, 0) != 3 ||
        action(3, 65, 0, 0) != 4 ||
        action(4, 65, 0, 0) != 5 ||
        action(2, 553, 0, 2) != 6 ||
        action(2, 33, 0, 1) != 7 ||
        action(2, 33, 0, 0) != 8 ||
        action(1, 1024, 0, 0) != -1) {
      throw StateError('Notification action ABI mismatch.');
    }
    return action;
  }
  return null;
}

bool get nativeNoticeActionAvailable => _action != null;

NoticeAction noticeAction(
  NoticeRequest request, {
  required bool current,
  required int preview,
  bool opening = false,
  bool replay = false,
  int queued = 0,
  bool target = false,
  bool visible = false,
  bool typed = false,
  bool ringing = false,
  bool failed = false,
  bool sent = false,
  bool bounded = false,
}) {
  if (preview < 0 || preview > 2 || queued < 0) return NoticeAction.ignore;
  final native = _action;
  if (native != null) {
    final bits =
        (current ? 1 : 0) |
        (opening ? 2 : 0) |
        (replay ? 4 : 0) |
        (target ? 8 : 0) |
        (visible ? 16 : 0) |
        (typed ? 32 : 0) |
        (ringing ? 64 : 0) |
        (failed ? 128 : 0) |
        (sent ? 256 : 0) |
        (bounded ? 512 : 0);
    return NoticeAction.values[native(
      request.index,
      bits,
      queued.clamp(0, 255),
      preview,
    )];
  }
  if (request == NoticeRequest.unknown) return NoticeAction.ignore;
  if (opening && !replay && !sent && !failed && queued < 32) {
    return NoticeAction.queue;
  }
  if (!current || opening) return NoticeAction.ignore;
  if (request == NoticeRequest.reply &&
      typed &&
      !sent &&
      (failed || !target || bounded && !visible)) {
    return switch (preview) {
      0 => NoticeAction.failedFull,
      1 => NoticeAction.failedSender,
      _ => NoticeAction.failedHidden,
    };
  }
  if (failed) return NoticeAction.ignore;
  return switch (request) {
    NoticeRequest.mark when target && visible => NoticeAction.mark,
    NoticeRequest.reply when typed && !sent => NoticeAction.reply,
    NoticeRequest.reply when sent && target && visible => NoticeAction.mark,
    NoticeRequest.answer when ringing => NoticeAction.answer,
    NoticeRequest.decline when ringing => NoticeAction.decline,
    _ => NoticeAction.ignore,
  };
}
