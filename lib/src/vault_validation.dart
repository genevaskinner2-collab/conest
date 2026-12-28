part of 'storage.dart';

// No file or persistent index. A successful validation can retain digests
// of complete, typed row blocks for this one store until the next rotation.
// Opening or recovering a snapshot always decodes every row.
typedef _CheckedRows = ({Uint8List? proofs, int reusedBytes});
typedef _ProjectNative =
    ffi.Int64 Function(
      ffi.Uint32,
      ffi.Pointer<ffi.Uint8>,
      ffi.UintPtr,
      ffi.UintPtr,
      ffi.UintPtr,
    );
typedef _ProjectRows = int Function(int, ffi.Pointer<ffi.Uint8>, int, int, int);

abstract final class _BackupRows {
  static const enabled = bool.fromEnvironment(
    'CONEST_VAULT_ROW_CHECKS',
    defaultValue: true,
  );
  // This optimization takes a second plaintext buffer on the commit worker.
  // Keep the existing full reader for larger vaults and small snapshots.
  static const _maxScratchInput = 4 * 1024 * 1024;
  static const _limit = 16384;
  static const _width = 32;
  static final _ProjectRows? _project = _load();

  static _ProjectRows? _load() {
    if (!VaultEnvelope.isNative) return null;
    const name = 'conest_vault_validation_v1';
    for (final candidate in conestNativeLibraryCandidates()) {
      final ffi.DynamicLibrary library;
      try {
        library = ffi.DynamicLibrary.open(candidate);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(name)) return null;
      final call = library.lookupFunction<_ProjectNative, _ProjectRows>(name);
      if (call(0, ffi.nullptr, 0, 0, 0) != 1) {
        throw StateError('Unexpected vault validation ABI.');
      }
      return call;
    }
    return null;
  }

  /// The envelope has already been authenticated in full. Only this
  /// disposable parse may omit rows. Any unsupported layout falls back to
  /// the complete V1 reader. Discard new proofs if that reader throws.
  static _CheckedRows validate(List<int> clear, Uint8List? prior) {
    if (enabled &&
        clear.length >= 64 * 1024 &&
        clear.length <= _maxScratchInput) {
      final project = _project;
      if (project != null) {
        final known = prior?.length ?? 0;
        final capacity = min(_limit, 1 + clear.length ~/ 512);
        final offset = clear.length + known;
        final size = offset + capacity * _width;
        final ptr = calloc<ffi.Uint8>(size);
        final work = ptr.asTypedList(size);
        try {
          work.setAll(0, clear);
          if (prior != null) work.setAll(clear.length, prior);
          final result = project(
            1,
            ptr,
            clear.length,
            known ~/ _width,
            capacity,
          );
          if (result > 0) {
            final end = result >> 32;
            final count = result & 0xffffffff;
            if (end < 1 || end > clear.length || count > capacity) {
              throw StateError('Invalid vault validation output.');
            }
            VaultStore._parseSnapshot(Uint8List.sublistView(work, 0, end));
            return (
              proofs: count == 0
                  ? null
                  : work.sublist(offset, offset + count * _width),
              reusedBytes: clear.length - end,
            );
          }
        } finally {
          work.fillRange(0, size, 0);
          calloc.free(ptr);
        }
      }
    }
    VaultStore._parseSnapshot(clear);
    return (proofs: null, reusedBytes: 0);
  }
}

typedef _AppendNative =
    ffi.Int64 Function(
      ffi.Pointer<ffi.Uint8>,
      ffi.UintPtr,
      ffi.UintPtr,
      ffi.UintPtr,
      ffi.UintPtr,
      ffi.UintPtr,
    );
typedef _AppendCall =
    int Function(ffi.Pointer<ffi.Uint8>, int, int, int, int, int);
typedef _AppendResult = ({Uint8List digest, int reusedBytes});
typedef _AppendPlan = ({int chat, int count, int prefix, Uint8List? digest});
typedef _HeldRows = ({
  WeakReference<IdentityRecord> owner,
  int chat,
  List<WeakReference<ChatMessage>> messages,
});
typedef _PublishedRows = ({_HeldRows rows, _AppendResult encoded});

// Bound the speculative encoding itself. A single new message or unrelated
// metadata can be larger than the entire prior vault. Keep the chunks for
// one copy directly into the native allocation, without joining them first.
final class _SparseJson implements Sink<List<int>> {
  _SparseJson(this.limit);

  final int limit;
  final chunks = <List<int>>[];
  int length = 0;
  bool _overflow = false;

  bool encode(Map<String, dynamic> snapshot) {
    try {
      JsonUtf8Encoder(null, null, 16384).startChunkedConversion(this)
        ..add(snapshot)
        ..close();
      return true;
    } catch (_) {
      // The encoder can wrap a sink exception inside a toJson error.
      // Only a rejection by our own byte counter permits a retry.
      if (!_overflow) rethrow;
      return false;
    }
  }

  @override
  void add(List<int> chunk) {
    if (chunk.length > limit - length) {
      chunk.fillRange(0, chunk.length, 0);
      _overflow = true;
      throw StateError('Vault append budget exceeded.');
    }
    chunks.add(chunk);
    length += chunk.length;
  }

  @override
  void close() {}

  void wipe() {
    for (final chunk in chunks) {
      chunk.fillRange(0, chunk.length, 0);
    }
    chunks.clear();
  }
}

// This evidence describes the last primary, not the backup validation
// proofs. Only weak references and a digest survive on the owning isolate.
abstract final class _AppendRows {
  static const _limit = 2 * 1024 * 1024;
  static const _minRows = 200;
  static const _maxRows = 4096;
  static const _maxChats = 64;
  static final _AppendCall? native = _load();

  static _AppendCall? _load() {
    if (!VaultEnvelope.isNative) return null;
    const name = 'conest_vault_append_rows_v1';
    for (final candidate in conestNativeLibraryCandidates()) {
      final ffi.DynamicLibrary library;
      try {
        library = ffi.DynamicLibrary.open(candidate);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(name)) return null;
      final call = library.lookupFunction<_AppendNative, _AppendCall>(name);
      return call(ffi.nullptr, 0, 0, 0, 0, 0) == 1 ? call : null;
    }
    return null;
  }

  static bool supports(VaultSnapshot snapshot) {
    if (snapshot.runtimeType != VaultSnapshot ||
        snapshot.identity?.runtimeType != IdentityRecord ||
        snapshot.conversations.length > _maxChats) {
      return false;
    }
    var possible = false;
    var total = 0;
    for (final chat in snapshot.conversations) {
      if (chat.runtimeType != ConversationRecord) return false;
      total += chat.messages.length;
      if (total > _maxRows) return false;
      if (chat.kind == ConversationKind.direct &&
          chat.messages.length >= _minRows) {
        possible = true;
      }
    }
    return possible && native != null;
  }

  // The detached worker capture has already applied Saved exclusions and
  // converted every unsupported message to a Map. Never identify content by
  // message ID or by the identity of a possibly caller-owned list.
  static ({_HeldRows rows, _AppendPlan plan})? select(
    IdentityRecord owner,
    Map<String, dynamic> snapshot,
    _PublishedRows? previous,
  ) {
    final chats = snapshot['conversations'] as List;
    if (chats.length > _maxChats) return null;
    var index = -1;
    List? messages;
    for (var i = 0; i < chats.length; i++) {
      final chat = chats[i] as Map;
      if (chat['kind'] != ConversationKind.direct.name) continue;
      final rows = chat['messages'] as List;
      if (rows.length >= _minRows &&
          rows.length <= _maxRows &&
          rows.length > (messages?.length ?? 0)) {
        index = i;
        messages = rows;
      }
    }
    if (messages == null) return null;
    final prior = previous?.rows;
    var extendsPrior =
        prior != null &&
        identical(prior.owner.target, owner) &&
        prior.chat == index &&
        messages.length > prior.messages.length &&
        messages.length - prior.messages.length <= 100;
    final refs = <WeakReference<ChatMessage>>[];
    for (var i = 0; i < messages.length; i++) {
      final row = messages[i];
      if (row is! ChatMessage ||
          row.runtimeType != ChatMessage ||
          row.createdAt.runtimeType != DateTime ||
          row.receivedAt != null && row.receivedAt.runtimeType != DateTime ||
          row.editedAt != null && row.editedAt.runtimeType != DateTime) {
        return null;
      }
      if (extendsPrior && i < prior!.messages.length) {
        final held = prior.messages[i];
        if (identical(held.target, row)) {
          refs.add(held);
          continue;
        }
        extendsPrior = false;
      }
      refs.add(WeakReference(row));
    }
    return (
      rows: (owner: WeakReference(owner), chat: index, messages: refs),
      plan: (
        chat: index,
        count: refs.length,
        prefix: extendsPrior ? prior!.messages.length : 0,
        digest: extendsPrior ? previous!.encoded.digest : null,
      ),
    );
  }

  static Uint8List encode(_VaultEncryptRequest request, List<int>? previous) {
    final plan = request.append!;
    final snapshot = request.snapshotJson;
    // The full membership was frozen once on the caller. On this private
    // worker temporarily expose only the at most 100 appended rows. Keep
    // the original list available for a full encode if any check fails.
    if (previous != null && plan.digest != null) {
      final chat = snapshot['conversations'][plan.chat] as Map;
      final rows = chat['messages'] as List;
      final sparse = _SparseJson(_limit - previous.length);
      chat['messages'] = rows.sublist(plan.prefix);
      try {
        if (sparse.limit > 0 && sparse.encode(snapshot)) {
          final joined = _apply(
            request,
            sparse.chunks,
            sparse.length,
            previous,
          );
          if (joined != null) return joined;
        }
      } finally {
        chat['messages'] = rows;
        sparse.wipe();
        if (previous is Uint8List) previous.fillRange(0, previous.length, 0);
      }
    }
    final full = utf8.encode(jsonEncode(snapshot));
    try {
      _apply(request, [full], full.length, null);
      return full;
    } catch (_) {
      full.fillRange(0, full.length, 0);
      rethrow;
    }
  }

  static Uint8List? _apply(
    _VaultEncryptRequest request,
    List<List<int>> chunks,
    int fresh,
    List<int>? previous,
  ) {
    final call = native;
    final old = previous?.length ?? 0;
    if (call == null || fresh + old > _limit) return null;
    final plan = request.append!;
    const width = 32;
    final size = width + old + fresh;
    final ptr = calloc<ffi.Uint8>(size);
    final bytes = ptr.asTypedList(size);
    try {
      if (previous != null) {
        bytes.setAll(0, plan.digest!);
        bytes.setAll(width, previous);
      }
      var offset = width + old;
      for (final chunk in chunks) {
        bytes.setAll(offset, chunk);
        offset += chunk.length;
      }
      final n = call(
        ptr,
        old,
        fresh,
        plan.chat,
        previous == null ? 0 : plan.prefix,
        plan.count,
      );
      if (n <= 0 ||
          n > size - width ||
          (previous == null ? n != fresh : n <= fresh + 1)) {
        return null;
      }
      request.encoded = (
        digest: bytes.sublist(0, width),
        reusedBytes: previous == null ? 0 : n - fresh - 1,
      );
      return previous == null ? null : bytes.sublist(width, width + n);
    } finally {
      bytes.fillRange(0, size, 0);
      calloc.free(ptr);
    }
  }
}
