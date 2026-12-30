import 'dart:async';
import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _Native = Int32 Function(Uint16);
typedef _Plan = int Function(int);
final _plan = _load();
bool get nativeConversationBatchesAvailable => _plan != null;

_Plan? _load() {
  const name = 'conest_conversation_batch_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final result = library.lookupFunction<_Native, _Plan>(name, isLeaf: true);
    if (result(512) != -1 ||
        result(510) != 16 ||
        result(13) != 0 ||
        result(15) != 3 ||
        result(81) != 4 ||
        result(113) != 0 ||
        result(401) != 12) {
      throw StateError('Envelope batch ABI mismatch.');
    }
    return result;
  }
  return null;
}

extension type BatchActions._(int _flags) {
  bool get publish => _flags & 1 != 0;
  bool get refresh => _flags & 2 != 0;
  bool get save => _flags & 4 != 0;
  bool get fail => _flags & 8 != 0;
  bool get retired => _flags & 16 != 0;
}

/// Each overlapping batch enters once and leaves its own profile in finally.
/// Profile retirement cancels the shared timer immediately. Old completions
/// can still release their own slots without delaying the next profile.
final class EnvelopeBatches {
  EnvelopeBatches(
    this._refresh, {
    Duration interval = const Duration(milliseconds: 250),
  }) : _interval = interval;

  final void Function() _refresh;
  final Duration _interval;
  int _depth = 0;
  bool _pending = false;
  bool _conversation = false;
  bool _retired = false;
  Timer? _timer;
  bool get pending => _pending;
  int get depth => _depth;

  void enter() {
    if (_retired) throw StateError('Inbox already retired.');
    _depth++;
  }

  void defer({bool conversation = false}) {
    if (_retired) return;
    _pending = true;
    if (conversation) _conversation = true;
    _timer ??= Timer(_interval, _pulse);
  }

  void _pulse() {
    _timer = null;
    if (_retired || !_pending) return;
    _pending = false;
    _conversation = false;
    // Large relay batches pulse only the chat revision stream.
    _refresh();
  }

  BatchActions leave({
    required bool parked,
    required bool durable,
    required bool callerSavesBeforeAck,
    required bool strict,
    required bool failed,
  }) {
    if (_depth == 0) throw StateError('Unbalanced inbox batch.');
    final last = --_depth == 0;
    final planner = _plan;
    final int actions;
    if (planner != null) {
      actions = planner(
        (_retired ? 0 : 1) |
            (last ? 2 : 0) |
            (_pending ? 4 : 0) |
            (_conversation ? 8 : 0) |
            (parked ? 16 : 0) |
            (durable ? 32 : 0) |
            (callerSavesBeforeAck ? 64 : 0) |
            (strict ? 128 : 0) |
            (failed ? 256 : 0),
      );
    } else if (_retired) {
      actions = 16;
    } else {
      final flush = last && _pending;
      final save = parked && !(callerSavesBeforeAck && durable);
      actions =
          (flush ? 1 : 0) |
          (flush && _conversation ? 2 : 0) |
          (save ? 4 : 0) |
          (strict && failed ? 8 : 0);
    }
    if (last && _pending) _clear();
    return BatchActions._(actions);
  }

  void _clear() {
    _timer?.cancel();
    _timer = null;
    _pending = false;
    _conversation = false;
  }

  void retire() {
    _retired = true;
    _clear();
  }
}
