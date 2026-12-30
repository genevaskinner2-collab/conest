import 'dart:ffi';

import 'conversation_attachment_cancel_plan.dart' show CanceledParent;
import 'native_library.dart' show conestNativeLibraryCandidates;

enum SendFileStep {
  journal,
  missing,
  changed,
  present,
  promoted,
  cancel,
  cancelPreparation,
}

enum SendFileAction {
  stop,
  keep,
  hold,
  linked,
  retire,
  pin,
  inspect,
  missing,
  recoverRelay,
  changed,
  queue,
  pause,
  reconnect,
  restorePause,
  cancelLocal,
  cancelQuiet,
  cancelPeer,
}

typedef _Native = Int32 Function(Uint8, Uint8, Uint16);
typedef _Call = int Function(int, int, int);
final _native = _load();
bool get nativeConversationAttachmentSendAvailable => _native != null;

_Call? _load() {
  const symbol = 'conest_conversation_attachment_send_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(symbol)) return null;
    final call = library.lookupFunction<_Native, _Call>(symbol, isLeaf: true);
    if (call(0, 5, 2119) != 5 ||
        call(3, 5, 2055) != 10 ||
        call(4, 5, 2439) != 13 ||
        call(5, 5, 3079) != 16 ||
        call(6, 5, 1) != 15 ||
        call(7, 5, 1) != -1 ||
        call(6, 5, 4096) != -1) {
      throw StateError('Outgoing file ABI mismatch.');
    }
    return call;
  }
  return null;
}

SendFileAction sendFileAction(
  SendFileStep step, {
  required CanceledParent parent,
  required bool live,
  required bool source,
  required bool recipient,
  required bool duplicate,
  required bool linked,
  required bool completed,
  required bool legacy,
  required bool paused,
  required bool failed,
  required bool relay,
  required bool send,
  required bool compose,
}) {
  final call = _native;
  if (call != null) {
    final flags =
        (live ? 1 : 0) |
        (source ? 2 : 0) |
        (recipient ? 4 : 0) |
        (duplicate ? 8 : 0) |
        (linked ? 16 : 0) |
        (completed ? 32 : 0) |
        (legacy ? 64 : 0) |
        (paused ? 128 : 0) |
        (failed ? 256 : 0) |
        (relay ? 512 : 0) |
        (send ? 1024 : 0) |
        (compose ? 2048 : 0);
    return SendFileAction.values[call(step.index, parent.index, flags)];
  }

  // Compatibility with libraries predating outbound recovery.
  if (!live) return SendFileAction.stop;
  final exact =
      parent == CanceledParent.cancelOutbound && !duplicate && !linked;
  if (step == SendFileStep.cancel || step == SendFileStep.cancelPreparation) {
    if (!exact || completed || (!source && step == SendFileStep.cancel)) {
      return SendFileAction.cancelLocal;
    }
    return recipient && send && step == SendFileStep.cancel
        ? SendFileAction.cancelPeer
        : SendFileAction.cancelQuiet;
  }
  if (completed) return SendFileAction.keep;
  if (linked) return SendFileAction.linked;
  if (!exact || !source) return SendFileAction.hold;
  if (!recipient) return SendFileAction.retire;
  if (!compose) return SendFileAction.hold;
  if (step == SendFileStep.journal) {
    return legacy ? SendFileAction.pin : SendFileAction.inspect;
  }
  if (step == SendFileStep.missing) {
    return relay ? SendFileAction.recoverRelay : SendFileAction.missing;
  }
  if (step == SendFileStep.changed) return SendFileAction.changed;
  if (step == SendFileStep.promoted && failed) {
    return paused ? SendFileAction.restorePause : SendFileAction.reconnect;
  }
  return paused ? SendFileAction.pause : SendFileAction.queue;
}
