import 'dart:ffi';

import 'conversation_attachment_cancel_plan.dart' show CanceledParent;
import 'native_library.dart' show conestNativeLibraryCandidates;

enum LiveFileStep { copy, discard, enqueue, retry, offer, accepted, failed }

enum LiveFileAction {
  stop,
  prepare,
  dropRow,
  dropJournal,
  detach,
  release,
  retire,
  queue,
  send,
  rebuild,
  confirm,
  correct,
  backoff,
}

typedef _Native = Int32 Function(Uint8, Uint8, Uint16);
typedef _Call = int Function(int, int, int);
final _native = _load();
bool get nativeConversationAttachmentLiveAvailable => _native != null;

_Call? _load() {
  const symbol = 'conest_conversation_attachment_live_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(symbol)) return null;
    final call = library.lookupFunction<_Native, _Call>(symbol, isLeaf: true);
    if (call(0, 5, 519) != 1 ||
        call(1, 0, 515) != 3 ||
        call(2, 5, 7) != 7 ||
        call(4, 5, 31) != 8 ||
        call(4, 5, 159) != 9 ||
        call(5, 5, 415) != 11 ||
        call(6, 5, 31) != 12 ||
        call(7, 5, 1) != -1 ||
        call(0, 6, 1) != -1 ||
        call(0, 0, 1024) != -1) {
      throw StateError('File offer lifetime ABI mismatch.');
    }
    return call;
  }
  return null;
}

LiveFileAction liveFileAction(
  LiveFileStep step, {
  required CanceledParent parent,
  required bool live,
  required bool session,
  required bool recipient,
  required bool accepted,
  required bool active,
  required bool paused,
  required bool duplicate,
  required bool changed,
  required bool edited,
  required bool preparing,
}) {
  final call = _native;
  if (call != null) {
    final flags =
        (live ? 1 : 0) |
        (session ? 2 : 0) |
        (recipient ? 4 : 0) |
        (accepted ? 8 : 0) |
        (active ? 16 : 0) |
        (paused ? 32 : 0) |
        (duplicate ? 64 : 0) |
        (changed ? 128 : 0) |
        (edited ? 256 : 0) |
        (preparing ? 512 : 0);
    return LiveFileAction.values[call(step.index, parent.index, flags)];
  }

  // Compatibility with images predating ownership of live offers.
  if (!live) return LiveFileAction.stop;
  final exact = parent == CanceledParent.cancelOutbound && !duplicate;
  if (step == LiveFileStep.copy || step == LiveFileStep.discard) {
    if (!session || !preparing) return LiveFileAction.stop;
    if (step == LiveFileStep.discard) {
      return exact ? LiveFileAction.dropRow : LiveFileAction.dropJournal;
    }
    return exact && recipient ? LiveFileAction.prepare : LiveFileAction.stop;
  }
  if (!session || preparing) return LiveFileAction.detach;
  if (!exact) return LiveFileAction.release;
  if (!recipient) return LiveFileAction.retire;
  if (paused) return LiveFileAction.stop;
  if (step == LiveFileStep.enqueue || step == LiveFileStep.retry) {
    return LiveFileAction.queue;
  }
  if (!accepted || !active) return LiveFileAction.stop;
  if (step == LiveFileStep.accepted) {
    return changed && edited ? LiveFileAction.correct : LiveFileAction.confirm;
  }
  if (changed) return LiveFileAction.rebuild;
  return step == LiveFileStep.failed
      ? LiveFileAction.backoff
      : LiveFileAction.send;
}
