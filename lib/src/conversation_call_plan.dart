import 'dart:async';
import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;

enum CallPlan {
  ignore,
  send,
  disabled,
  noMedia,
  refresh,
  busy,
  receive,
  answer,
  finish,
  acknowledge,
}

typedef _Native = Uint8 Function(Uint8, Uint16, Int64);
typedef _Plan = int Function(int, int, int);
final _plan = _load();
bool get nativeConversationCallsAvailable => _plan != null;

_Plan? _load() {
  const name = 'conest_conversation_call_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final result = library.lookupFunction<_Native, _Plan>(name, isLeaf: true);
    if (result(1, 510, 0) != 6 ||
        result(1, 511, 0) != 1 ||
        result(1, 511, 45000001) != 0 ||
        result(1, 510, 45000001) != 9 ||
        result(3, 3, 0) != 1 ||
        result(2, 6, 0) != 7 ||
        result(6, 6, 0) != 8 ||
        result(1, 510 ^ 32, 0) != 4 ||
        result(1, 510 ^ 64, 0) != 5 ||
        result(1, 510 ^ 8, 0) != 2 ||
        result(1, 510 ^ 16, 0) != 3) {
      throw StateError('Call signaling ABI mismatch.');
    }
    return result;
  }
  return null;
}

CallPlan planCall(
  String action, {
  required bool outbound,
  required bool authorized,
  required bool active,
  required bool enabled,
  required bool media,
  required bool capable,
  required bool foregroundAllowed,
  required bool originator,
  required bool ringing,
  required int ageMicros,
}) {
  final tag = switch (action) {
    'invite' => 1,
    'accept' => 2,
    'busy' => 3,
    'cancel' => 4,
    'reject' => 5,
    'hangup' => 6,
    'mute' => 7,
    'unmute' => 8,
    _ => 0,
  };
  final native = _plan;
  if (native != null) {
    final flags =
        (outbound ? 1 : 0) |
        (authorized ? 2 : 0) |
        (active ? 4 : 0) |
        (enabled ? 8 : 0) |
        (media ? 16 : 0) |
        (capable ? 32 : 0) |
        (foregroundAllowed ? 64 : 0) |
        (originator ? 128 : 0) |
        (ringing ? 256 : 0);
    return CallPlan.values[native(tag, flags, ageMicros)];
  }
  if (!authorized || tag == 0) return CallPlan.ignore;
  if (tag == 1) {
    if (outbound && !(active && originator && ringing)) return CallPlan.ignore;
    if (!enabled) return CallPlan.disabled;
    if (!media) return CallPlan.noMedia;
    if (!capable) return CallPlan.refresh;
    if (!outbound && !foregroundAllowed) return CallPlan.busy;
    if (ageMicros < -5000000 || ageMicros > 45000000) {
      return outbound ? CallPlan.ignore : CallPlan.acknowledge;
    }
    return outbound ? CallPlan.send : CallPlan.receive;
  }
  final terminal = tag >= 3 && tag <= 6;
  if (outbound) {
    return terminal || (active && (tag != 2 || !originator))
        ? CallPlan.send
        : CallPlan.ignore;
  }
  if (!active) return CallPlan.ignore;
  if (tag == 2) return CallPlan.answer;
  return terminal ? CallPlan.finish : CallPlan.acknowledge;
}

/// Retired workers retain their original admission counter until completion.
/// Their errors never become diagnostics for a replacement profile.
final class ConversationReplies {
  var _pending = 0;
  bool _retired = false;

  bool start(Future<void> Function() send, void Function(Object) failed) {
    if (_retired || _pending >= 64) return false;
    _pending++;
    unawaited(_run(send, failed));
    return true;
  }

  Future<void> _run(
    Future<void> Function() send,
    void Function(Object) failed,
  ) async {
    try {
      await send();
    } catch (error) {
      if (!_retired) failed(error);
    } finally {
      _pending--;
    }
  }

  void retire() => _retired = true;
}
