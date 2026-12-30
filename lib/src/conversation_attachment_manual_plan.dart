import 'dart:ffi';

import 'conversation_attachment_cancel_plan.dart' show CanceledParent;
import 'native_library.dart' show conestNativeLibraryCandidates;

enum ManualFileStep { approve, reject, prepared, saved }

enum ManualFileAction {
  stop,
  allocate,
  resume,
  waitForStorage,
  save,
  saveForDirect,
  request,
  forget,
  decline,
  declineOwn,
}

typedef _Native = Int32 Function(Uint8, Uint8, Uint8);
typedef _Call = int Function(int, int, int);
final _native = _load();
bool get nativeConversationAttachmentManualAvailable => _native != null;

_Call? _load() {
  const symbol = 'conest_conversation_attachment_manual_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(symbol)) return null;
    final call = library.lookupFunction<_Native, _Call>(symbol, isLeaf: true);
    if (call(0, 3, 7) != 1 ||
        call(1, 0, 7) != 7 ||
        call(1, 0, 15) != 9 ||
        call(2, 4, 103) != 5 ||
        call(3, 4, 229) != 6 ||
        call(4, 3, 7) != -1) {
      throw StateError('Manual attachment ABI mismatch.');
    }
    return call;
  }
  return null;
}

ManualFileAction manualFileAction(
  ManualFileStep step, {
  required CanceledParent parent,
  required bool live,
  required bool waiting,
  required bool authorized,
  required bool own,
  required bool duplicate,
  required bool partial,
  required bool large,
  required bool direct,
}) {
  final call = _native;
  if (call != null) {
    final flags =
        (live ? 1 : 0) |
        (waiting ? 2 : 0) |
        (authorized ? 4 : 0) |
        (own ? 8 : 0) |
        (duplicate ? 16 : 0) |
        (partial ? 32 : 0) |
        (large ? 64 : 0) |
        (direct ? 128 : 0);
    return ManualFileAction.values[call(step.index, parent.index, flags)];
  }

  // Compatibility with prior native libraries.
  if (!live || waiting == (step == ManualFileStep.saved)) {
    return ManualFileAction.stop;
  }
  final allowed =
      authorized &&
      (own ||
          parent == CanceledParent.remove ||
          parent == CanceledParent.caption);
  if (step == ManualFileStep.reject) {
    if (!allowed) return ManualFileAction.forget;
    return own ? ManualFileAction.declineOwn : ManualFileAction.decline;
  }
  if (!allowed || duplicate) return ManualFileAction.stop;
  if (step == ManualFileStep.approve) {
    return partial ? ManualFileAction.resume : ManualFileAction.allocate;
  }
  if (step == ManualFileStep.prepared) {
    if (!partial) return ManualFileAction.waitForStorage;
    return large && !direct
        ? ManualFileAction.saveForDirect
        : ManualFileAction.save;
  }
  return partial && (!large || direct)
      ? ManualFileAction.request
      : ManualFileAction.stop;
}
