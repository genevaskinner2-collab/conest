import 'dart:ffi';
import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _EditNative = Int32 Function(Uint8, Uint64, Uint64);
typedef _Edit = int Function(int, int, int);
typedef _RevisionNative = Int64 Function(Uint8, Int64, Int64, Int64);
typedef _Revision = int Function(int, int, int, int);
typedef _Calls = ({_Edit edit, _Revision revision});
final _calls = _load();
const _absent = -0x8000000000000000;
bool get nativeContactSettingsAvailable => _calls != null;

_Calls? _load() {
  const edit = 'conest_contact_route_edit_v1';
  const revision = 'conest_contact_refusal_time_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(edit) || !library.providesSymbol(revision)) {
      return null;
    }
    final calls = (
      edit: library.lookupFunction<_EditNative, _Edit>(edit, isLeaf: true),
      revision: library.lookupFunction<_RevisionNative, _Revision>(
        revision,
        isLeaf: true,
      ),
    );
    if (calls.edit(0, 0, 1) != 0 ||
        calls.edit(7, 0, 1) != 7 ||
        calls.edit(7, 1, 1) != 3 ||
        calls.edit(63, 1, 1) != 9 ||
        calls.edit(61, 1, 2) != 1 ||
        calls.edit(64, 0, 0) != -1 ||
        calls.revision(1, 1000000000, 0, 5) != 300000005 ||
        calls.revision(3, 10, 10, 0) != _absent ||
        calls.revision(3, 11, 10, 0) != 11) {
      throw StateError('Contact settings ABI mismatch.');
    }
    return calls;
  }
  return null;
}

final class RoutingChange {
  const RoutingChange._(this._flags);
  final int _flags;
  bool get apply => _flags & 1 != 0;
  bool get withdraw => _flags & 2 != 0;
  bool get advertise => _flags & 4 != 0;
  bool get announceRefusals => _flags & 8 != 0;
  static RoutingChange decide({
    required bool current,
    required bool sendable,
    required bool global,
    required bool carried,
    required bool carry,
    required bool refusals,
    required int before,
    required int after,
  }) {
    final native = _calls;
    if (native != null) {
      final flags =
          (current ? 1 : 0) |
          (sendable ? 2 : 0) |
          (global ? 4 : 0) |
          (carried ? 8 : 0) |
          (carry ? 16 : 0) |
          (refusals ? 32 : 0);
      return RoutingChange._(native.edit(flags, before, after));
    }
    if (!current) return const RoutingChange._(0);
    final exchange =
        sendable && global && (carried != carry || before != after);
    return RoutingChange._(
      1 |
          (!carry ? 2 : 0) |
          (exchange ? 4 : 0) |
          (sendable && refusals ? 8 : 0),
    );
  }
}

DateTime? refusalTime({
  required bool current,
  required DateTime sent,
  required DateTime? previous,
  required DateTime now,
}) {
  final native = _calls;
  if (native != null) {
    final flags = (current ? 1 : 0) | (previous != null ? 2 : 0);
    final result = native.revision(
      flags,
      sent.microsecondsSinceEpoch,
      previous?.microsecondsSinceEpoch ?? 0,
      now.microsecondsSinceEpoch,
    );
    return result == _absent
        ? null
        : DateTime.fromMicrosecondsSinceEpoch(result, isUtc: true);
  }
  if (!current) return null;
  final limit = now.microsecondsSinceEpoch + 5 * Duration.microsecondsPerMinute;
  final value = sent.microsecondsSinceEpoch > limit
      ? DateTime.fromMicrosecondsSinceEpoch(limit, isUtc: true)
      : sent.toUtc();
  return previous == null || value.isAfter(previous) ? value : null;
}
