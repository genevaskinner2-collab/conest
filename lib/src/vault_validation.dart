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
typedef _AppendBinding = ({_AppendCall invoke, int width});
typedef _AppendResult = ({Uint8List? digest, int reusedBytes});
typedef _AppendPlan = ({int chat, int count, int prefix, Uint8List? digest});
typedef _HeldRows = ({
  WeakReference<IdentityRecord> owner,
  int chat,
  List<WeakReference<ChatMessage>> messages,
});
typedef _PublishedRows = ({_HeldRows? rows, _AppendResult encoded});

// Bound the speculative encoding itself. A single new message or unrelated
// metadata can be larger than the entire prior vault. Keep the chunks for
// one copy directly into the native allocation, without joining them first.
final class _SparseJson implements Sink<List<int>> {
  _SparseJson(this.limit);

  final int limit;
  final chunks = <List<int>>[];
  int length = 0;
  bool _retryFull = false;

  // Both JSON encoders read Lists and Maps directly, bypassing toEncodable.
  // Admit concrete SDK containers and the two private immutable envelope
  // collections. An arbitrary view, even a read-only one, can forward every
  // access to caller code and stays on the ordinary encoder.
  static final _plain = _containerTypes();
  static Set<Type> _containerTypes() {
    final types = <Type>{};
    void add<T>(List<T> list, Map<String, T> map) {
      types.addAll([
        map.runtimeType,
        <String, T>{}.runtimeType,
        list.runtimeType,
        <T>[].runtimeType,
        List<T>.empty().runtimeType,
      ]);
    }

    add<dynamic>(const [], const {});
    add<Object?>(const [], const {});
    add<Object>(const [], const {});
    add<String>(const [], const {});
    add<int>(const [], const {});
    add<double>(const [], const {});
    add<bool>(const [], const {});
    add<Map<String, dynamic>>(const [], const {});
    add<Map<String, Object?>>(const [], const {});
    add<Map<String, Object>>(const [], const {});
    add<List<Object>>(const [], const {});
    add<List<Object?>>(const [], const {});
    add<List<String>>(const [], const {});
    add<List<int>>(const [], const {});
    return types;
  }

  // Check only the sparse graph, without copying it. Cap both wide and
  // cyclic metadata before descending or allocating any output chunks.
  int _remaining = 32768;
  final _messageLists = Set<List>.identity();
  bool _canRetry(Object? value, int depth, {bool row = false}) {
    if (--_remaining < 0 || depth > 64) return false;
    if (value == null || value is String || value is num || value is bool) {
      return true;
    }
    if (row && value is ChatMessage && value.runtimeType == ChatMessage) {
      return true;
    }
    if (value is! List && value is! Map) return false;
    if (!_plain.contains(value.runtimeType) && !SeenLedger.owns(value)) {
      return false;
    }
    if (value is List) {
      if (value.length > _remaining) return false;
      final messages = _messageLists.remove(value);
      for (final item in value) {
        if (!_canRetry(item, depth + 1, row: messages)) return false;
      }
    } else {
      final map = value as Map;
      if (map.length > _remaining) return false;
      for (final item in map.values) {
        if (!_canRetry(item, depth + 1)) return false;
      }
    }
    return true;
  }

  bool encode(Map<String, dynamic> snapshot) {
    // The worker owns these detached lists (at most one per chat). The
    // same message object elsewhere in metadata is not a deferred row.
    for (final chat in snapshot['conversations'] as List) {
      _messageLists.add((chat as Map)['messages'] as List);
    }
    if (!_canRetry(snapshot, 0)) return false;
    Object? encodeRow(Object? value) {
      if (value is ChatMessage) return value.toJson();
      _retryFull = true;
      throw const FormatException('Vault field needs the full encoder.');
    }

    try {
      JsonUtf8Encoder(null, encodeRow, 16384).startChunkedConversion(this)
        ..add(snapshot)
        ..close();
      return true;
    } catch (_) {
      // The encoder can wrap either rejection in a toJson error. Preserve
      // errors from the actual message conversion.
      if (!_retryFull) rethrow;
      return false;
    }
  }

  @override
  void add(List<int> chunk) {
    if (chunk.length > limit - length) {
      chunk.fillRange(0, chunk.length, 0);
      _retryFull = true;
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
// proofs. Keep only weak references, a digest and an optional native ticket.
abstract final class _AppendRows {
  static const _limit = 2 * 1024 * 1024;
  static const _minRows = 200;
  static const _maxRows = 4096;
  static const _maxChats = 64;
  static final _AppendBinding? native = _load();

  static _AppendBinding? _load() {
    if (!VaultEnvelope.isNative) return null;
    const name = 'conest_vault_append_rows_v1';
    const cached = 'conest_vault_append_rows_v2';
    for (final candidate in conestNativeLibraryCandidates()) {
      final ffi.DynamicLibrary library;
      try {
        library = ffi.DynamicLibrary.open(candidate);
      } on ArgumentError {
        continue;
      }
      if (const bool.fromEnvironment('CONEST_VAULT_APPEND_V2') &&
          library.providesSymbol(cached)) {
        final call = library.lookupFunction<_AppendNative, _AppendCall>(cached);
        if (call(ffi.nullptr, 0, 0, 0, 0, 0) == 2) {
          return (invoke: call, width: 40);
        }
      }
      if (!library.providesSymbol(name)) return null;
      final call = library.lookupFunction<_AppendNative, _AppendCall>(name);
      return call(ffi.nullptr, 0, 0, 0, 0, 0) == 1
          ? (invoke: call, width: 32)
          : null;
    }
    return null;
  }

  // Eligibility looks at membership before the one authoritative capture.
  // Caller-defined lists and views can run arbitrary getters on that pass.
  static final _membershipLists = <Type>{
    <ConversationRecord>[].runtimeType,
    List<ConversationRecord>.empty().runtimeType,
    const <ConversationRecord>[].runtimeType,
    <ChatMessage>[].runtimeType,
    List<ChatMessage>.empty().runtimeType,
    const <ChatMessage>[].runtimeType,
  };

  static bool supports(VaultSnapshot snapshot) {
    if (snapshot.runtimeType != VaultSnapshot ||
        snapshot.identity?.runtimeType != IdentityRecord ||
        !_membershipLists.contains(snapshot.conversations.runtimeType) ||
        snapshot.conversations.length > _maxChats) {
      return false;
    }
    var possible = false;
    var total = 0;
    for (final chat in snapshot.conversations) {
      if (chat.runtimeType != ConversationRecord) return false;
      if (!_membershipLists.contains(chat.messages.runtimeType) &&
          !chat.hasDecodedHistory) {
        // Controller-owned views and arbitrary getters look alike here.
        // Defer this length check until the rows have been detached.
        if (chat.kind == ConversationKind.direct) possible = true;
        continue;
      }
      final count = chat.messages.length;
      total += count;
      if (total > _maxRows) return false;
      if (chat.kind == ConversationKind.direct && count >= _minRows) {
        possible = true;
      }
    }
    return possible;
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
    var total = 0;
    List? messages;
    for (var i = 0; i < chats.length; i++) {
      final chat = chats[i] as Map;
      final rows = chat['messages'] as List;
      total += rows.length;
      if (total > _maxRows) return null;
      if (chat['kind'] != ConversationKind.direct.name) continue;
      if (rows.length >= _minRows && rows.length > (messages?.length ?? 0)) {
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
    return ConversationJson.snapshot(snapshot, plan.chat);
  }

  // Only an encrypted primary admitted by the next rotation can serve as
  // a witness. Wait for its actual length before copying and hashing a full
  // encoding. An append which crosses the limit still reused this prefix.
  static void finish(
    _VaultEncryptRequest request,
    Uint8List clear,
    int sealedLength,
  ) {
    final assembled = request.encoded;
    if (VaultStore.buffersBackup(sealedLength)) {
      if (assembled == null) _apply(request, [clear], clear.length, null);
    } else if (assembled != null) {
      request.encoded = (digest: null, reusedBytes: assembled.reusedBytes);
    }
  }

  static Uint8List? _apply(
    _VaultEncryptRequest request,
    List<List<int>> chunks,
    int fresh,
    List<int>? previous,
  ) {
    final binding = native;
    final old = previous?.length ?? 0;
    if (binding == null || fresh + old > _limit) return null;
    final plan = request.append!;
    final width = binding.width;
    if (previous != null && plan.digest?.length != width) return null;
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
      final n = binding.invoke(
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
