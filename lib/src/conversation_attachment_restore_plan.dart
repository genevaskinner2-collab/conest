import 'dart:ffi';

import 'conversation_attachment_cancel_plan.dart' show CanceledParent;
import 'native_library.dart' show conestNativeLibraryCandidates;

enum PartialObservation {
  noPartial,
  unbound,
  canonical,
  missing,
  wrongLength,
  ready,
  finalBitmap,
  invalidBitmap,
  cancel,
}

enum PartialAction {
  stop,
  prompt,
  inspect,
  reset,
  retireInvalid,
  hold,
  resume,
  pause,
  verify,
  restart,
  cancelLocal,
  cancelOwn,
  cancelDirect,
}

typedef _Native = Int32 Function(Uint8, Uint8, Uint8);
typedef _Call = int Function(int, int, int);
final _native = _load();
bool get nativeConversationAttachmentRestoreAvailable => _native != null;

_Call? _load() {
  const symbol = 'conest_conversation_attachment_restore_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(symbol)) return null;
    final call = library.lookupFunction<_Native, _Call>(symbol, isLeaf: true);
    if (call(2, 3, 3) != 2 ||
        call(4, 1, 3) != 5 ||
        call(5, 4, 3) != 6 ||
        call(8, 3, 3) != 12 ||
        call(9, 3, 3) != -1 ||
        call(5, 3, 64) != -1) {
      throw StateError('Attachment recovery ABI mismatch.');
    }
    return call;
  }
  return null;
}

PartialAction partialAction(
  PartialObservation observation, {
  required CanceledParent parent,
  required bool live,
  required bool authorized,
  required bool own,
  required bool duplicate,
  required bool paused,
  required bool waiting,
}) {
  final call = _native;
  if (call != null) {
    final flags =
        (live ? 1 : 0) |
        (authorized ? 2 : 0) |
        (own ? 4 : 0) |
        (duplicate ? 8 : 0) |
        (paused ? 16 : 0) |
        (waiting ? 32 : 0);
    return PartialAction.values[call(observation.index, parent.index, flags)];
  }

  // Compatibility with libraries predating partial recovery.
  if (!live) return PartialAction.stop;
  final matches =
      authorized &&
      (own ||
          parent == CanceledParent.remove ||
          parent == CanceledParent.caption);
  return switch (observation) {
    PartialObservation.cancel when !matches => PartialAction.cancelLocal,
    PartialObservation.cancel when own => PartialAction.cancelOwn,
    PartialObservation.cancel => PartialAction.cancelDirect,
    PartialObservation.finalBitmap => PartialAction.verify,
    PartialObservation.invalidBitmap => PartialAction.restart,
    PartialObservation.noPartial => PartialAction.prompt,
    PartialObservation.unbound => PartialAction.reset,
    _ when !matches || duplicate => PartialAction.hold,
    PartialObservation.canonical => PartialAction.inspect,
    PartialObservation.missing => PartialAction.reset,
    PartialObservation.wrongLength => PartialAction.retireInvalid,
    PartialObservation.ready when waiting => PartialAction.hold,
    PartialObservation.ready when paused => PartialAction.pause,
    PartialObservation.ready => PartialAction.resume,
  };
}
