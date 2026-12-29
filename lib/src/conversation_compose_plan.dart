import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;

enum ComposeStep { stage, dispatch, failed, cancel }

enum ComposeAction {
  ignore,
  reject,
  save,
  hold,
  send,
  retry,
  cancel,
  cancelFile,
  notPending,
}

typedef _Native = Int32 Function(Uint8, Uint16);
typedef _Compose = int Function(int, int);
final _compose = _load();

_Compose? _load() {
  const name = 'conest_conversation_compose_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final call = library.lookupFunction<_Native, _Compose>(name, isLeaf: true);
    if (call(0, 7) != 2 ||
        call(0, 11) != 3 ||
        call(0, 43) != 1 ||
        call(1, 219) != 4 ||
        call(2, 219) != 5 ||
        call(2, 91) != 0 ||
        call(3, 475) != 7 ||
        call(3, 91) != 8 ||
        call(4, 0) != -1) {
      throw StateError('Text composition ABI mismatch.');
    }
    return call;
  }
  return null;
}

bool get nativeComposeAvailable => _compose != null;

ComposeAction composeAction(
  ComposeStep step, {
  required bool owner,
  required bool matching,
  required bool saved,
  required bool eligible,
  required bool accepted,
  bool explicit = false,
  bool current = false,
  bool pending = false,
  bool file = false,
}) {
  final native = _compose;
  if (native != null) {
    final flags =
        (owner ? 1 : 0) |
        (matching ? 2 : 0) |
        (saved ? 4 : 0) |
        (eligible ? 8 : 0) |
        (accepted ? 16 : 0) |
        (explicit ? 32 : 0) |
        (current ? 64 : 0) |
        (pending ? 128 : 0) |
        (file ? 256 : 0);
    return ComposeAction.values[native(step.index, flags)];
  }
  if (step == ComposeStep.stage) {
    if (!owner || !matching || file) return ComposeAction.reject;
    if (saved) return ComposeAction.save;
    if (!eligible || (explicit && !accepted)) return ComposeAction.reject;
    return accepted ? ComposeAction.send : ComposeAction.hold;
  }
  if (step == ComposeStep.cancel) {
    if (!owner || !matching || !current) return ComposeAction.reject;
    if (!pending) return ComposeAction.notPending;
    return file && eligible && accepted && !saved
        ? ComposeAction.cancelFile
        : ComposeAction.cancel;
  }
  if (!owner ||
      !matching ||
      !current ||
      saved ||
      file ||
      !eligible ||
      !accepted ||
      !pending) {
    return ComposeAction.ignore;
  }
  return step == ComposeStep.dispatch
      ? ComposeAction.send
      : ComposeAction.retry;
}
