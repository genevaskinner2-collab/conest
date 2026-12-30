import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'native_library.dart' show conestNativeLibraryCandidates;

enum NotificationContent { skip, generic, sender, full }

typedef _QuietNative = Int32 Function(Uint8, Uint8, Uint16, Uint16, Uint16);
typedef _Quiet = int Function(int, int, int, int, int);
typedef _NoticeNative = Int32 Function(Uint8, Uint8);
typedef _Notice = int Function(int, int);
typedef _TailNative = Int32 Function(Pointer<Int64>, UintPtr, Pointer<Int64>);
typedef _Tail = int Function(Pointer<Int64>, int, Pointer<Int64>);
typedef _Calls = ({_Notice notice, _Quiet quiet, _Tail tail, bool tied});

const _batch = 512;
const _fields = 15;
final _native = _load();
bool get nativeNotificationWindowAvailable => _native?.tied ?? false;

_Calls? _load() {
  const quiet = 'conest_quiet_hours_v1';
  const notice = 'conest_notification_v1';
  const tail = 'conest_notification_tail_v1';
  const window = 'conest_notification_tail_v2';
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
    final tied = library.providesSymbol(window);
    final calls = (
      notice: library.lookupFunction<_NoticeNative, _Notice>(
        notice,
        isLeaf: true,
      ),
      quiet: library.lookupFunction<_QuietNative, _Quiet>(quiet, isLeaf: true),
      tail: library.lookupFunction<_TailNative, _Tail>(
        tied ? window : tail,
        isLeaf: true,
      ),
      tied: tied,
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
          state[8] != 1 ||
          (tied &&
              (calls.tail(rows, 1, state) != 2 ||
                  state[0] != 4 ||
                  state[8] != 0))) {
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

typedef _Window = ({bool group, Int64List? state, bool tied});
// Below one immutable page a fresh native summary costs less than
// retaining and transferring its state.
const _indexedRows = 128;

/// One profile's five-line summaries. No message, body or callback is
/// retained. A branch borrows only a read-only copy of its proven prefix.
final class NotificationTailIndex {
  final _windows = Expando<_Window>();

  /// The caller has published a single row after an immutable prefix.
  void appended(List<Object?> previous, List<Object?> next) {
    if (next.length == previous.length + 1) _inherit(previous, next);
  }

  /// Only delivery fields have changed. Resolve ordinal hits against the
  /// new rows even when the summary is shared with another snapshot.
  void receipted(List<Object?> previous, List<Object?> next) {
    if (next.length == previous.length) _inherit(previous, next);
  }

  void _inherit(List<Object?> previous, List<Object?> next) {
    if (previous.length < _indexedRows) return;
    final prior = _windows[previous];
    if (prior != null) _windows[next] = prior;
  }
}

/// Keep only five inbound rows, in the same order as the visible timeline.
/// A mixed journal or a retained tie needs the full deployed comparator.
/// Supply [index] only for immutable rows within a single profile.
NotificationTail<T>? notificationTail<T>(
  List<T> messages,
  NotificationFact Function(T) facts, {
  NotificationTailIndex? index,
  bool group = false,
}) {
  final native = _native;
  final n = messages.length;
  if (native == null || n > 0x7fffffff) return null;
  if (n == 0) return (rows: <T>[], through: null);
  final windows = n < _indexedRows ? null : index?._windows;
  final hit = windows?[messages];
  final prior = hit != null && hit.group == group ? hit : null;
  final held = prior?.state;
  if (prior != null && held == null) return null;
  final start = held?[0] ?? 0;
  if (start == n) return prior!.tied ? null : _select(messages, held!);
  final capacity = (n - start).clamp(1, _batch);
  final state = calloc<Int64>(_fields + capacity * 3);
  try {
    final summary = state.asTypedList(_fields);
    if (held != null) summary.setAll(0, held);
    final input = state + _fields;
    final words = input.asTypedList(capacity * 3);
    var tied = false;
    for (var base = start; base < n; base += capacity) {
      final count = (n - base).clamp(1, capacity);
      for (var i = 0; i < count; i++) {
        final fact = facts(messages[base + i]);
        final pos = i * 3;
        words[pos] = fact.created;
        words[pos + 1] = fact.lamport ?? fact.created;
        words[pos + 2] =
            (fact.outbound ? 1 : 0) |
            (fact.visible ? 2 : 0) |
            (fact.lamport != null ? 4 : 0);
      }
      final code = native.tail(input, count, state);
      if (code == 0) {
        // A mixed journal remains mixed. Prior native libraries also
        // delegate permanently after the first visible tie.
        windows?[messages] = (group: group, state: null, tied: false);
        return null;
      }
      tied = native.tied && code == 2;
      if ((!tied && code != 1) || summary[0] != base + count) {
        throw StateError('Invalid notification summary.');
      }
    }
    final result = tied ? null : _select(messages, summary);
    windows?[messages] = (
      group: group,
      state: Int64List.fromList(summary),
      tied: tied,
    );
    return result;
  } finally {
    calloc.free(state);
  }
}

NotificationTail<T> _select<T>(List<T> messages, Int64List state) {
  final through = state[1];
  final used = state[4];
  if (used < 0 ||
      used > 5 ||
      through < 0 ||
      through > messages.length ||
      (used > 0 && through == 0)) {
    throw StateError('Invalid notification ordinals.');
  }
  final rows = <T>[];
  for (var i = 0; i < used; i++) {
    final ordinal = state[6 + i * 2];
    if (ordinal <= 0 ||
        ordinal > messages.length ||
        (i > 0 && state[5 + i * 2] <= state[3 + i * 2])) {
      throw StateError('Invalid notification order.');
    }
    rows.add(messages[ordinal - 1]);
  }
  return (through: through == 0 ? null : messages[through - 1], rows: rows);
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
