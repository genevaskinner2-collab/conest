import 'dart:async';
import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;

enum _Event { debounce, explicit, staged, lifecycle, finish }

enum _Action { retired, join, schedule, write, drain, wait, publish, retry }

typedef _Native = Int32 Function(Uint8, Uint8, Uint64, Uint64, Uint64);
typedef _Plan = int Function(int, int, int, int, int);
final _plan = _load();
bool get nativeConversationSavesAvailable => _plan != null;

_Plan? _load() {
  const name = 'conest_conversation_save_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final result = library.lookupFunction<_Native, _Plan>(name, isLeaf: true);
    if (result(0, 0, 0, 0, 0) != 0 ||
        result(0, 3, 0, 0, 0) != 1 ||
        result(0, 1, 0, 0, 0) != 2 ||
        result(1, 3, 0, 0, 0) != 4 ||
        result(2, 3, 0, 0, 0) != 3 ||
        result(3, 1, 0, 0, 1) != 3 ||
        result(3, 1, 0, 2, 1) != 5 ||
        result(4, 9, 2, 0, 1) != 6 ||
        result(4, 17, 1, 0, 0) != 7 ||
        result(4, 1, 0, 0, 0) != -1) {
      throw StateError('Snapshot admission ABI mismatch.');
    }
    return result;
  }
  return null;
}

final class _Deferred {
  _Deferred(this.notify) {
    // Background requests may deliberately detach. Awaiters on this same
    // future still get the write error and original stack.
    done.future.ignore();
  }

  final done = Completer<void>();
  Timer? timer;
  bool notify;
}

/// The queue holds no snapshot. Every attempt asks its owner for the latest
/// rows, including lifecycle retries of deferred writes and explicitly
/// retained changes. A staged decision is never retried this way.
final class SnapshotSaves {
  SnapshotSaves(this.window);

  final Duration window;
  _Deferred? _pending;
  bool _retired = false;
  int _next = 0;
  int _published = 0;
  int _failed = 0;

  bool get pending => _pending != null;

  _Action _action(
    _Event event, {
    bool external = false,
    int ticket = 0,
    bool success = false,
    bool claimed = false,
    bool staged = false,
  }) {
    final native = _plan;
    if (native != null) {
      final flags =
          (_retired ? 0 : 1) |
          (pending ? 2 : 0) |
          (external ? 4 : 0) |
          (success ? 8 : 0) |
          (claimed ? 16 : 0) |
          (staged ? 32 : 0);
      return _Action.values[native(
        event.index,
        flags,
        ticket,
        _published,
        _failed,
      )];
    }
    if (_retired) return _Action.retired;
    switch (event) {
      case _Event.debounce:
        return pending ? _Action.join : _Action.schedule;
      case _Event.explicit:
        return pending ? _Action.drain : _Action.write;
      case _Event.staged:
        return _Action.write;
      case _Event.lifecycle:
        if (pending) return _Action.drain;
        return external || _failed > _published ? _Action.write : _Action.wait;
      case _Event.finish:
        if (staged || ticket <= _published) return _Action.wait;
        if (success) return _Action.publish;
        return claimed && ticket > _failed ? _Action.retry : _Action.wait;
    }
  }

  bool needsWrite({bool external = false}) {
    final action = _action(_Event.lifecycle, external: external);
    return action == _Action.drain || action == _Action.write;
  }

  _Deferred _take() {
    final batch = _pending!;
    _pending = null;
    batch.timer?.cancel();
    batch.timer = null;
    return batch;
  }

  StateError _interrupted() =>
      StateError('The profile changed before the deferred save completed.');

  void retire() {
    _retired = true;
    if (pending) _take().done.completeError(_interrupted(), StackTrace.current);
  }

  Future<void> request({
    required bool debounce,
    required bool staged,
    required bool notify,
    bool retryOnFlush = false,
    required Future<void> Function() write,
    required void Function() committed,
    required void Function() changed,
    required void Function(Object error) delayedFailure,
  }) {
    assert(!debounce || !staged);
    final event = debounce
        ? _Event.debounce
        : staged
        ? _Event.staged
        : _Event.explicit;
    final action = _action(event);
    Future<void> execute(_Deferred? batch, {bool timer = false}) async {
      final ticket = ++_next;
      try {
        await write();
        final result = _action(
          _Event.finish,
          ticket: ticket,
          staged: staged,
          success: true,
        );
        if (result == _Action.retired) {
          if (batch != null) throw _interrupted();
          return;
        }
        if (result == _Action.publish) _published = ticket;
        committed();
        batch?.done.complete();
      } catch (error, stack) {
        final result = _action(
          _Event.finish,
          ticket: ticket,
          staged: staged,
          // Explicit callers opt in only for changes that remain in
          // memory on failure. The failed ticket retains no callback.
          claimed: batch != null || retryOnFlush,
        );
        if (result == _Action.retry) _failed = ticket;
        batch?.done.completeError(error, stack);
        if (!timer) rethrow;
        if (!_retired) delayedFailure(error);
      } finally {
        if (timer && !_retired && batch!.notify) changed();
      }
      if (!timer && !_retired && notify) changed();
    }

    switch (action) {
      case _Action.join:
      case _Action.schedule:
        final batch = _pending ??= _Deferred(notify);
        if (action == _Action.schedule) {
          batch.timer = Timer(window, () {
            if (!identical(batch, _pending)) return;
            unawaited(execute(_take(), timer: true));
          });
        }
        if (notify) {
          batch.notify = true;
          changed();
        }
        return batch.done.future;
      case _Action.write:
        return execute(null);
      case _Action.drain:
        return execute(_take());
      case _Action.retired:
        return Future<void>.error(_interrupted())..ignore();
      default:
        throw StateError('Unexpected save admission.');
    }
  }
}
