import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;

enum DirectStage { decoded, previewed, published, acknowledged }

enum DirectAction {
  discard,
  retry,
  preview,
  append,
  acknowledge,
  notify,
  record,
}

typedef _Native = Int32 Function(Uint8, Uint8);
typedef _Call = int Function(int, int);
final _native = _load();
bool get nativeConversationDirectAvailable => _native != null;

_Call? _load() {
  const symbol = 'conest_conversation_direct_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(symbol)) return null;
    final call = library.lookupFunction<_Native, _Call>(symbol, isLeaf: true);
    if (call(0, 0) != 1 ||
        call(0, 35) != 2 ||
        call(1, 3) != 3 ||
        call(1, 11) != 4 ||
        call(2, 11) != 5 ||
        call(3, 11) != 6 ||
        call(3, 27) != 0 ||
        call(4, 3) != -1 ||
        call(0, 64) != -1) {
      throw StateError('Direct publication ABI mismatch.');
    }
    return call;
  }
  return null;
}

DirectAction planDirectCopy(
  DirectStage stage, {
  required bool current,
  required bool sender,
  required bool deleted,
  required bool known,
  required bool conflict,
  required bool preview,
}) {
  final call = _native;
  if (call != null) {
    return DirectAction.values[call(
      stage.index,
      (current ? 1 : 0) |
          (sender ? 2 : 0) |
          (deleted ? 4 : 0) |
          (known ? 8 : 0) |
          (conflict ? 16 : 0) |
          (preview ? 32 : 0),
    )];
  }
  // Libraries predating the direct projection.
  if (!current) return DirectAction.retry;
  if (deleted || conflict) return DirectAction.discard;
  if (!sender) {
    return stage == DirectStage.previewed
        ? DirectAction.retry
        : DirectAction.discard;
  }
  return switch (stage) {
    DirectStage.published => known ? DirectAction.notify : DirectAction.retry,
    DirectStage.acknowledged =>
      known ? DirectAction.record : DirectAction.retry,
    _ when known => DirectAction.acknowledge,
    DirectStage.decoded when preview => DirectAction.preview,
    _ => DirectAction.append,
  };
}
