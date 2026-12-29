part of 'storage.dart';

/// The vault remains untouched until a matching recovery set is available.
/// This is distinct from a corrupt main file: rotating an older backup must
/// never be used to bypass a missing deletion record.
class SavedRecoveryRequired extends StateError {
  SavedRecoveryRequired() : super('A matching Saved recovery set is required.');
}

/// A new file picker attempt rebuilds the key provider and vault store.
/// Keep verified lower bounds for this unlock only, without retaining keys,
/// receipt files, message IDs or an application-wide profile registry.
final class SavedRecoverySession {
  String? _path;
  int? _profile;
  bool _needsReceipt = false;
  Set<String>? _markers;
  // Include generation one, before the first deletion.
  static const _limit = _SavedIndex.maxIds + 1;

  void _check(File vault, int? profile, {required bool receipt}) {
    if (_path != null &&
        (_path != vault.absolute.path ||
            _profile != profile ||
            (_needsReceipt && !receipt))) {
      throw SavedRecoveryRequired();
    }
  }

  void _remember(File vault, int profile, String marker, {required bool receipt}) {
    _check(vault, profile, receipt: receipt);
    _path = vault.absolute.path;
    _profile = profile;
    _needsReceipt |= receipt;
    // Each advance adds at least one id. One extra slot detects an
    // impossible history without an unbounded allocation on failed opens.
    final pending = _markers ??= {};
    if (pending.length <= _limit) pending.add(marker);
  }

  void _verified(_SavedIndex? loaded) {
    // Primary recovery or controller startup may still fail after the
    // evidence check. The verified set now covers every previous marker.
    if (_markers != null && loaded != null) _markers = {loaded.marker};
  }

  void _reset(File vault) {
    if (_path != vault.absolute.path) return;
    _path = null;
    _profile = null;
    _needsReceipt = false;
    _markers = null;
  }
}

class _SavedIndex {
  _SavedIndex(this.owner, this.lineage, this.generation, this.ids, this.bytes);

  final String owner;
  final String lineage;
  final int generation;
  final Set<String> ids;
  final int bytes;
  static const maxBytes = 96 * 1024;
  static const maxIds = 2048;
  static const maxGeneration = 0x1fffffffffffff;
  static final _id = RegExp(r'^[a-f0-9]{32}$');

  // Retain the v1 lookup so an existing deployment cannot lose its markers.
  static String scope(IdentityRecord me, {bool beforeUpgrade = false}) => hashes
      .sha256
      .convert(
        utf8.encode(
          jsonEncode([
            me.deviceId,
            me.publicKeyBase64,
            me.signingPublicKeyBase64,
            me.accountId,
            beforeUpgrade ? null : me.accountKeyPublicBase64,
          ]),
        ),
      )
      .toString();

  static _SavedIndex empty(String owner) => _SavedIndex(
    owner,
    _secureRandomBytes(
      16,
    ).map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
    1,
    const {},
    2,
  );

  String digest(int count) => hashes.sha256
      .convert(utf8.encode(jsonEncode(ids.take(count).toList())))
      .toString();

  List<Object> get body => [2, owner, lineage, generation, ids.toList()];

  // At most one bounded V2 encoding for the committed index. A successful
  // open must still authenticate the current file before using these bytes.
  late final Uint8List encoded = utf8.encode(jsonEncode(body));

  late final String marker = jsonEncode([
    2,
    owner,
    lineage,
    generation,
    digest(ids.length),
    ids.length,
  ]);

  static final _hash = RegExp(r'^[a-f0-9]{64}$');

  static ({String lineage, int generation, String digest, int count}) _witness(
    String owner,
    Object? raw,
  ) {
    if (raw is! String || raw.length > 256) throw SavedRecoveryRequired();
    final data = jsonDecode(raw);
    if (data is! List ||
        data.length != 6 ||
        data.first != 2 ||
        data[1] != owner ||
        data[2] is! String ||
        !_id.hasMatch(data[2]) ||
        data[3] is! int ||
        data[4] is! String ||
        !_hash.hasMatch(data[4]) ||
        data[5] is! int) {
      throw SavedRecoveryRequired();
    }
    return (
      lineage: data[2] as String,
      generation: data[3] as int,
      digest: data[4] as String,
      count: data[5] as int,
    );
  }

  void requireMarker(Object? raw, {void Function(String)? onAhead}) {
    final witness = _witness(owner, raw);
    if (witness.lineage != lineage) throw SavedRecoveryRequired();
    switch (SavedRevision.compare(
      generation, ids.length, witness.generation, witness.count,
    )) {
      case SavedRevision.conflict:
        throw SavedRecoveryRequired();
      case SavedRevision.ahead:
        onAhead?.call(raw as String);
        throw SavedRecoveryRequired();
      case SavedRevision.exact:
        if (raw != marker) throw SavedRecoveryRequired();
      case SavedRevision.prefix:
        if (witness.digest != digest(witness.count)) throw SavedRecoveryRequired();
    }
  }

  _SavedIndex add(Iterable<String> values) {
    final result = Set.of(ids);
    var size = bytes;
    for (final id in values) {
      if (id.isEmpty || id.length > 160) {
        throw const FormatException('Invalid Saved id');
      }
      if (!result.add(id)) continue;
      size += utf8.encode(jsonEncode(id)).length + (result.length > 1 ? 1 : 0);
      if (result.length > maxIds ||
          size > maxBytes ||
          generation >= maxGeneration) {
        throw StateError('Saved deletion index is full.');
      }
    }
    return result.length == ids.length
        ? this
        : _SavedIndex(
            owner,
            lineage,
            generation + 1,
            Set.unmodifiable(result),
            size,
          );
  }

  static _SavedIndex decode(
    String owner,
    Object? record, {
    required bool legacy,
  }) {
    final String lineage;
    final int generation;
    final List ids;
    if (legacy && record is List && record.isNotEmpty) {
      lineage = empty(owner).lineage;
      generation = 1;
      ids = record;
    } else if (!legacy &&
        record is List &&
        record.length == 5 &&
        record[0] == 2 &&
        record[1] == owner &&
        record[2] is String &&
        _id.hasMatch(record[2]) &&
        record[3] is int &&
        record[3] >= 1 &&
        record[3] <= maxGeneration &&
        record[4] is List) {
      lineage = record[2];
      generation = record[3];
      ids = record[4];
    } else {
      throw SavedRecoveryRequired();
    }
    if (ids.length > maxIds) throw SavedRecoveryRequired();
    final checked = _SavedIndex(
      owner,
      lineage,
      0,
      const {},
      2,
    ).add(ids.cast<String>());
    if (checked.ids.length != ids.length) throw SavedRecoveryRequired();
    return _SavedIndex(owner, lineage, generation, checked.ids, checked.bytes);
  }

  bool covers(_SavedIndex older) {
    if (identical(this, older)) return true;
    if (owner != older.owner || lineage != older.lineage) return false;
    final relation = SavedRevision.compare(
      generation, ids.length, older.generation, older.ids.length,
    );
    if (relation != SavedRevision.exact && relation != SavedRevision.prefix) {
      return false;
    }
    // Both authenticated bodies are available. Compare the ordered prefix
    // directly. Only a marker without its body needs a digest.
    final current = ids.iterator;
    for (final id in older.ids) {
      if (!current.moveNext() || current.current != id) return false;
    }
    return true;
  }

  // The original device adds an account signing key on its first upgrade.
  // Never transfer an index between two already-signed accounts.
  bool upgradesTo(IdentityRecord me) =>
      me.accountKeyPublicBase64 != null &&
      me.accountUpgrade != null &&
      owner == scope(me, beforeUpgrade: true);

  // A founder can add the account key once. Keep the entire deletion
  // sequence and compare it under the new scope, never in reverse.
  _SavedIndex forProfile(IdentityRecord me) {
    if (matches(me)) return this;
    if (!upgradesTo(me)) throw SavedRecoveryRequired();
    return _SavedIndex(scope(me), lineage, generation, ids, bytes);
  }

  WeakReference<IdentityRecord>? _identity;
  bool matches(IdentityRecord me) {
    if (identical(_identity?.target, me)) return true;
    if (scope(me) != owner) return false;
    _identity = WeakReference(me);
    return true;
  }

  // The vault can be older than a committed deletion. A retry of its old
  // Saved copy would re-publish precisely the note suppressed on open.
  // Only a single, identified Saved send is safe to remove wholesale.
  bool _deletedCopy(PendingAckDelivery entry, String owner) {
    final payload = entry.payload;
    if (entry.kind != PendingAckKind.accountSync ||
        payload == null ||
        payload.kind != 'account_sync' ||
        payload.messageId != entry.acknowledgedMessageId ||
        payload.conversationId != entry.conversationId) {
      return false;
    }
    final text = payload.plaintext;
    if (!text.contains('"sent"')) return false;
    try {
      final bundle = jsonDecode(text);
      if (bundle is! Map || bundle.length != 1) return false;
      final events = bundle['events'];
      if (events is! List || events.length != 1) return false;
      final copy = events.single;
      return copy is Map &&
          copy['type'] == 'sent' &&
          (copy['chat'] == 'saved' || copy['chat'] == owner) &&
          copy['payload'] is String &&
          ids.contains(copy['id']);
    } on FormatException {
      return false;
    }
  }

  VaultSnapshot filter(VaultSnapshot snapshot) {
    if (ids.isEmpty) return snapshot;
    final me = snapshot.identity!;
    List<ConversationRecord>? changed;
    for (var i = 0; i < snapshot.conversations.length; i++) {
      final chat = snapshot.conversations[i];
      if (chat.kind != ConversationKind.direct ||
          chat.peerDeviceId != me.deviceId) {
        continue;
      }
      if (!chat.messages.any((m) => ids.contains(m.id))) {
        continue;
      }
      final kept = chat.messages.where((m) => !ids.contains(m.id)).toList();
      changed ??= snapshot.conversations.toList();
      changed[i] = chat.copyWith(messages: kept);
    }
    final pending = snapshot.pendingAckDeliveries;
    List<PendingAckDelivery>? kept;
    for (var i = 0; i < pending.length; i++) {
      if (_deletedCopy(pending[i], me.deviceId)) {
        kept ??= pending.sublist(0, i);
      } else {
        kept?.add(pending[i]);
      }
    }
    return changed == null && kept == null
        ? snapshot
        : snapshot.copyWith(conversations: changed, pendingAckDeliveries: kept);
  }
}

// All operations run under VaultStore._ordered. The two sealed copies
// contain the same cumulative set. The small independent floor and the
// encrypted vault contain a minimum generation and exact-set commitment.
// A legacy vault rewrite can drop only the latter. No clock decides order.
/// Only encrypted records cross the export boundary. An open picker must
/// not publish a stale deletion set after a profile change or another edit.
final class SavedRecoveryExport {
  SavedRecoveryExport._(this.bytes, this._profile, this._current);

  final Uint8List bytes;
  final Directory _profile;
  final bool Function() _current;

  bool get current => _current();

  /// Desktop pickers choose a destination. Reserve a new file, regardless
  /// of whether the native picker offered to replace an existing one.
  Future<void> saveNew(File destination) async {
    if (!current) throw SavedRecoveryRequired();
    final parent = Directory(await destination.parent.resolveSymbolicLinks());
    for (var dir = parent; ; dir = dir.parent) {
      if (await FileSystemEntity.identical(dir.path, _profile.path)) {
        throw SavedRecoveryRequired();
      }
      if (dir.path == dir.parent.path) break;
    }
    if (!current) throw SavedRecoveryRequired();
    await destination.create(exclusive: true);
    if (!current) throw SavedRecoveryRequired();
    await destination.writeAsBytes(bytes, flush: true);
    if (!current) throw SavedRecoveryRequired();
  }
}

typedef _SavedProof = ({String marker, _SavedIndex? set});

class _SavedFiles {
  _SavedFiles(this.file, this.owner, this.profile, this.key, {this.onMarker});
  final void Function(String)? onMarker;
  final File file;
  final String owner;
  final int profile;
  final SecretKey key;

  // During repair the only surviving newer intent may itself be a
  // temporary file. Publish to the opposite replica before touching it.
  bool _primaryFirst = false;

  File get primary => File('${file.path}.saved/$owner');
  File get mirror => File('${file.path}.saved/$owner.copy');
  File get floor => File('${file.path}.saved-bound/$owner');
  static const _prefix = [67, 83, 68, 2];
  late final _setCipher = VaultCipher.platform.forSavedSet(
    owner: owner,
    profile: profile,
  );
  List<int> _boundAad(bool recovery) => recovery
      ? utf8.encode('conest.saved.receipt.v2/$owner/$profile')
      : utf8.encode('conest.saved.local.v2/$owner/$profile/floor');

  Future<List<int>> seal(
    Object body, {
    bool bound = false,
    bool recovery = false,
  }) async {
    final bytes = utf8.encode(jsonEncode(body));
    final box = bound
        ? await Chacha20.poly1305Aead().encrypt(
            bytes,
            secretKey: key,
            aad: _boundAad(recovery),
          )
        : await _setCipher.encrypt(
            bytes,
            key: await key.extractBytes(),
            nonce: _secureRandomBytes(12),
          );
    return [..._prefix, ...box.concatenation()];
  }

  Future<(Object?, bool)> read(
    File source, {
    required bool bound,
    required bool allowV1,
    bool recovery = false,
  }) async {
    final (clear, old) = await _decrypt(
      await _readBytes(source, bound: bound),
      bound: bound,
      allowV1: allowV1,
      recovery: recovery,
    );
    return (jsonDecode(utf8.decode(clear)), old);
  }

  Future<Uint8List> _readBytes(File source, {required bool bound}) async {
    final limit = bound ? 512 : _SavedIndex.maxBytes + 512;
    if (await source.length() > limit) throw SavedRecoveryRequired();
    final bytes = await source.readAsBytes();
    if (bytes.length > limit) throw SavedRecoveryRequired();
    return bytes;
  }

  Future<(List<int>, bool)> _decrypt(
    Uint8List bytes, {
    required bool bound,
    required bool allowV1,
    bool recovery = false,
  }) async {
    final v2 = bytes.length > 4 && listEquals(bytes.sublist(0, 4), _prefix);
    if (!v2 &&
        bytes.length >= 4 &&
        listEquals(bytes.sublist(0, 3), _prefix.sublist(0, 3))) {
      throw SavedRecoveryRequired();
    }
    if (!v2 && !allowV1) throw SavedRecoveryRequired();
    final box = SecretBox.fromConcatenation(
      v2 ? bytes.sublist(4) : bytes,
      nonceLength: 12,
      macLength: 16,
    );
    final clear = v2 && !bound
        ? await _setCipher.decrypt(box, key: await key.extractBytes())
        : await Chacha20.poly1305Aead().decrypt(
            box,
            secretKey: key,
            aad: v2
                ? _boundAad(recovery)
                : utf8.encode('conest.saved.local.v1/$owner'),
          );
    return (clear, !v2);
  }

  // This small receipt belongs to the profile, separately from the vault
  // backup and its companions. A declared restore must retain it. It is
  // bound to its own role, account and profile. A copy of the floor
  // cannot substitute for a separately retained receipt.
  File get receipt => File('${file.path}.saved-recovery');

  // A phone can start with its own unsigned account id. On its first
  // verified link the old id cannot be derived from the signed account.
  // Remember only the empty marker, sealed under the destination's scope.
  // This is a recovery hint, never a substitute for the replicas or floor.
  File get join => File('${floor.path}.join');

  Future<_SavedIndex?> priorJoin(_SavedIndex index) async {
    if (!await join.exists()) return null;
    final (raw, _) = await read(join, bound: true, allowV1: false);
    if (raw is! List ||
        raw.length != 3 ||
        raw[0] != 'join-v2' ||
        raw[1] is! String ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(raw[1]) ||
        raw[1] == owner) {
      throw SavedRecoveryRequired();
    }
    final before = _SavedIndex(raw[1], index.lineage, 1, const {}, 2);
    if (raw[2] != before.marker) throw SavedRecoveryRequired();
    return before;
  }

  // CSR1 frames a separately sealed V2 receipt and its exact V2 set.
  // Both roles authenticate owner and profile. The receipt commits the
  // ordered set, generation and lineage. No vault or keys are included.
  static const _package = [67, 83, 82, 1];
  static const _limit = 6 + 512 + _SavedIndex.maxBytes + 512;

  Future<Uint8List> package(_SavedIndex index) async {
    final proof = await seal(index.marker, bound: true, recovery: true);
    final set = await seal(index.body);
    if (proof.length > 512 || set.length > _SavedIndex.maxBytes + 512) {
      throw SavedRecoveryRequired();
    }
    final result = Uint8List(6 + proof.length + set.length)
      ..setAll(0, _package)
      ..[4] = proof.length >> 8
      ..[5] = proof.length & 255
      ..setAll(6, proof)
      ..setAll(6 + proof.length, set);
    return result.asUnmodifiableView();
  }

  Future<_SavedProof> readRetained(File retained) async {
    if (!await retained.exists()) throw SavedRecoveryRequired();
    // A file from the active receipt rotation rolls back with this vault.
    // Resolve aliases before any repair can replace a local witness.
    final external = File(await retained.resolveSymbolicLinks());
    for (final suffix in ['', '.tmp', '.replace-old']) {
      final local = File('${receipt.path}$suffix');
      if (await local.exists() &&
          await FileSystemEntity.identical(
            external.path,
            await local.resolveSymbolicLinks(),
          )) {
        throw SavedRecoveryRequired();
      }
    }
    final input = await external.open();
    final Uint8List bytes;
    try {
      final length = await input.length();
      if (length > _limit) throw SavedRecoveryRequired();
      bytes = await input.read(length + 1);
      if (bytes.length != length) throw SavedRecoveryRequired();
    } finally {
      await input.close();
    }
    Uint8List proof = bytes;
    _SavedIndex? set;
    if (bytes.length >= 6 && listEquals(bytes.sublist(0, 4), _package)) {
      final size = bytes[4] << 8 | bytes[5];
      final split = 6 + size;
      if (size > 512 || split >= bytes.length ||
          bytes.length - split > _SavedIndex.maxBytes + 512) {
        throw SavedRecoveryRequired();
      }
      proof = Uint8List.sublistView(bytes, 6, split);
      final (body, _) = await _decrypt(
        Uint8List.sublistView(bytes, split), bound: false, allowV1: false,
      );
      set = _SavedIndex.decode(owner, jsonDecode(utf8.decode(body)), legacy: false);
    }
    if (proof.length > 512) throw SavedRecoveryRequired();
    final (clear, _) = await _decrypt(
      proof, bound: true, allowV1: false, recovery: true,
    );
    final expected = jsonDecode(utf8.decode(clear));
    if (expected is! String || (set != null && set.marker != expected)) {
      throw SavedRecoveryRequired();
    }
    return (marker: expected, set: set);
  }

  bool _needExactReceipt = false;

  Future<bool> verifyReceipt(
    _SavedIndex index,
    IdentityRecord me, {
    required bool requireLocal,
    String? retained,
  }) async {
    if (retained != null) {
      index.requireMarker(retained, onAhead: onMarker);
      // A receipt-only anchor must be independently present here before
      // any selected lineage can bind future attempts in this session.
      if (!_needExactReceipt) onMarker?.call(retained);
    }
    var current = false;
    var pending = false;
    var found = false;
    for (final suffix in ['', '.tmp', '.replace-old']) {
      final path = File('${receipt.path}$suffix');
      if (!await path.exists()) continue;
      found = true;
      if (suffix.isNotEmpty) pending = true;
      try {
        final (sealed, _) = await read(
          path,
          bound: true,
          allowV1: false,
          recovery: true,
        );
        index.requireMarker(sealed, onAhead: onMarker);
        if (suffix.isEmpty && sealed == index.marker) current = true;
      } on SecretBoxAuthenticationError {
        // A crash between publishing the upgraded vault and retiring the
        // old scope can leave its authenticated founder receipt in place.
        if (me.accountKeyPublicBase64 == null) throw SavedRecoveryRequired();
        final joined = await priorJoin(index);
        if (joined == null && me.accountUpgrade == null) {
          throw SavedRecoveryRequired();
        }
        final old = joined?.owner ?? _SavedIndex.scope(me, beforeUpgrade: true);
        final founder = _SavedFiles(file, old, profile, key);
        final (raw, _) = await founder.read(
          path,
          bound: true,
          allowV1: false,
          recovery: true,
        );
        if (joined != null) {
          joined.requireMarker(raw);
          continue;
        }
        if (raw is! String || raw.length > 256) throw SavedRecoveryRequired();
        final fields = jsonDecode(raw);
        if (fields is! List || fields.length != 6 || fields[1] != old) {
          throw SavedRecoveryRequired();
        }
        fields[1] = owner;
        index.requireMarker(jsonEncode(fields));
      }
    }
    if (!found && requireLocal) throw SavedRecoveryRequired();
    if (_needExactReceipt) {
      if (!current || retained == null) throw SavedRecoveryRequired();
      onMarker?.call(retained);
    }
    return current && !pending;
  }

  Future<void> publishReceipt(_SavedIndex index) async {
    await put(receipt, await seal(index.marker, bound: true, recovery: true));
    final rollback = File('${receipt.path}.replace-old');
    if (await rollback.exists()) await rollback.delete();
  }

  // An unsuccessful picker attempt can fail before both replicas or
  // even a receipt can be read. Remember only authenticated evidence for
  // this profile. Do not repair anything, follow a picker path, or treat
  // an unreadable record as proof. Preserve the original open error.
  Future<void> rememberFailedOpen(List<String> observed) async {
    String? lineage;
    void remember(Object? raw) {
      final witness = _SavedIndex._witness(owner, raw);
      if (SavedRevision.compare(0, 0, witness.generation, witness.count) !=
          SavedRevision.ahead) {
        return;
      }
      lineage ??= witness.lineage;
      if (lineage == witness.lineage) onMarker?.call(raw as String);
    }

    for (final raw in observed) {
      try {
        remember(raw);
      } on SavedRecoveryRequired {
        continue;
      } on FormatException {
        continue;
      }
    }
    // A broken primary can prevent even the floor from being visited.
    // These six small local slots have distinct, owner-bound authentication.
    for (final recovery in [false, true]) {
      final target = recovery ? receipt : floor;
      for (final suffix in ['', '.tmp', '.replace-old']) {
        final source = File('${target.path}$suffix');
        try {
          if (!await source.exists()) continue;
          final (raw, _) = await read(
            source,
            bound: true,
            allowV1: false,
            recovery: recovery,
          );
          remember(raw);
        } catch (_) {
          continue;
        }
      }
    }
  }

  // Include a completely flushed intent even if rename never ran.
  // Never publish an older floor after a partial replacement.
  Future<(_SavedIndex?, bool)> resolve(
    String? marker, {
    _SavedIndex? committed,
    List<String>? observed,
    _SavedIndex? supplement,
  }) async {
    final slots = List.filled(10, SavedEvidence.missing);
    final sets = <int, _SavedIndex>{};
    final markers = <int, String>{9: ?marker};
    _SavedIndex? legacy;
    _SavedIndex? newest;
    // The writer seals once for both roles. Reuse authentication only for
    // byte-identical V2 sets under this key, profile and set AAD, within
    // this resolution. Every path still contributes independent evidence.
    (Uint8List, _SavedIndex)? verified;
    var slot = -1;
    for (final target in [primary, mirror, floor]) {
      for (final suffix in ['', '.tmp', '.replace-old']) {
        slot++;
        final source = File('${target.path}$suffix');
        if (!await source.exists()) continue;
        final bound = target.path == floor.path;
        try {
          final bytes = await _readBytes(source, bound: bound);
          if (!bound && verified != null && listEquals(bytes, verified.$1)) {
            sets[slot] = verified.$2;
            continue;
          }
          final (clear, old) = await _decrypt(
            bytes,
            bound: bound,
            allowV1: target.path == primary.path,
          );
          if (bound) {
            final value = jsonDecode(utf8.decode(clear));
            if (value is! String) throw SavedRecoveryRequired();
            markers[slot] = value;
            observed?.add(value);
          } else {
            final parsed = !old &&
                    committed != null &&
                    listEquals(clear, committed.encoded)
                ? committed
                : _SavedIndex.decode(
                    owner,
                    jsonDecode(utf8.decode(clear)),
                    legacy: old,
                  );
            if (old) {
              if (legacy != null && !parsed.ids.containsAll(legacy.ids)) {
                throw SavedRecoveryRequired();
              }
              legacy = parsed;
              slots[slot] = SavedEvidence.legacy;
              continue;
            }
            verified = (bytes, parsed);
            sets[slot] = parsed;
            if (newest == null || parsed.generation > newest.generation) {
              newest = parsed;
            }
          }
        } on FileSystemException {
          rethrow;
        } on SavedRecoveryRequired {
          rethrow;
        } catch (_) {
          slots[slot] = SavedEvidence.damaged;
        }
      }
    }
    var paired = SavedSupplement.none;
    if (supplement != null) {
      if (newest == null || supplement.generation >= newest.generation) {
        newest = supplement;
        paired = SavedSupplement.current;
      } else {
        if (!newest.covers(supplement)) throw SavedRecoveryRequired();
        paired = SavedSupplement.older;
      }
    }
    if (newest == null) {
      if (markers.isNotEmpty) throw SavedRecoveryRequired();
    } else {
      if (legacy != null && !newest.ids.containsAll(legacy.ids)) {
        throw SavedRecoveryRequired();
      }
      for (final entry in sets.entries) {
        if (!newest.covers(entry.value)) throw SavedRecoveryRequired();
        slots[entry.key] = entry.value.generation == newest.generation
            ? SavedEvidence.current
            : SavedEvidence.older;
      }
      for (final entry in markers.entries) {
        newest.requireMarker(entry.value, onAhead: onMarker);
        slots[entry.key] = entry.value == newest.marker
            ? SavedEvidence.current
            : SavedEvidence.older;
      }
    }
    final plan = SavedReplicaPlan.resolve(slots, supplement: paired);
    _needExactReceipt = plan == SavedRecovery.verifyLocalReceipt;
    _primaryFirst = plan == SavedRecovery.primaryFirst;
    switch (plan) {
      case SavedRecovery.lock:
        throw SavedRecoveryRequired();
      case SavedRecovery.absent:
        if (newest != null || legacy != null) throw SavedRecoveryRequired();
        return (null, false);
      case SavedRecovery.migrate:
        if (newest != null || legacy == null) throw SavedRecoveryRequired();
        return (legacy, true);
      case SavedRecovery.verifyLocalReceipt:
        if (newest == null || paired != SavedSupplement.current) {
          throw SavedRecoveryRequired();
        }
        return (newest, true);
      case SavedRecovery.intact:
      case SavedRecovery.primaryFirst:
      case SavedRecovery.mirrorFirst:
        if (newest == null) throw SavedRecoveryRequired();
        // Only a verified cumulative V2 body is a durable witness. A V1
        // migration's provisional lineage can still change after a crash.
        observed?.add(newest.marker);
        return (newest, plan != SavedRecovery.intact);
    }
  }

  Future<void> put(File target, List<int> sealed) async {
    final tmp = File('${target.path}.tmp');
    await VaultStore._copyFlushed(target, tmp, validated: sealed);
    await VaultStore._atomicReplace(tmp, target);
  }

  Future<void> persist(_SavedIndex index) async {
    final sealed = await seal(index.body);
    // A prepared set is a one-way suppression intent. Even if the main
    // save fails, recovery never drops a deletion that reached this point.
    await put(_primaryFirst ? primary : mirror, sealed);
    await put(floor, await seal(index.marker, bound: true));
    await put(_primaryFirst ? mirror : primary, sealed);
    for (final target in [primary, mirror, floor]) {
      final rollback = File('${target.path}.replace-old');
      if (await rollback.exists()) await rollback.delete();
    }
  }
}

extension SavedDeletionStore on VaultStore {
  // Check before accepting the offer, before sending the user's choice
  // and at the verified grant. Replacing an enrolled account or moving a
  // deletion set between accounts is never a first link.
  void checkSavedLink(IdentityRecord me, String account, String signingKey) {
    final current = _savedIndex;
    if (_savedLocked) throw SavedRecoveryRequired();
    if (current == null) return;
    if (!current.matches(me) ||
        _savedProfile != me.createdAt.microsecondsSinceEpoch) {
      throw SavedRecoveryRequired();
    }
    if (me.accountId == account && me.accountKeyPublicBase64 == signingKey) {
      return;
    }
    if (me.accountKeyPublicBase64 != null ||
        _protectedRestore ||
        current.ids.isNotEmpty ||
        current.generation != 1 ||
        !identical(current, _storedSavedIndex)) {
      throw SavedRecoveryRequired();
    }
  }

  /// Called synchronously after verifying both device certificates and
  /// the signed grant. The ordered writer must recheck the disk generation.
  void bindSavedLink(IdentityRecord before, VaultSnapshot linked) {
    final current = _savedIndex;
    if (_savedLocked) throw SavedRecoveryRequired();
    if (current == null) return;
    final me = linked.identity;
    if (me == null ||
        me.accountKeyPublicBase64 == null ||
        me.accountDeviceList == null ||
        me.deviceId != before.deviceId ||
        me.signingPublicKeyBase64 != before.signingPublicKeyBase64 ||
        me.publicKeyBase64 != before.publicKeyBase64 ||
        me.createdAt.microsecondsSinceEpoch != _savedProfile) {
      throw SavedRecoveryRequired();
    }
    checkSavedLink(before, me.accountId, me.accountKeyPublicBase64!);
    if (current.matches(me)) return;
    final marker = linked.savedDeletionMarker;
    if (marker != null) current.requireMarker(marker);
    _founderMarker = marker;
    _joiningSavedFrom = current;
    _savedIndex = _SavedIndex(
      _SavedIndex.scope(me), current.lineage, 1, const {}, 2,
    );
  }

  /// Old queued ciphertext cannot identify which Saved rows it carries.
  /// Preserve it, but only replay when no deletion needs enforcement.
  bool get canReplayOpaqueSync =>
      !_savedLocked && (_savedIndex?.ids.isEmpty ?? true);

  bool hasSavedRecovery(IdentityRecord me) =>
      !_snapshotsClosed &&
      _clearing == null &&
      !_savedLocked &&
      _joiningSavedFrom == null &&
      _savedProfile == me.createdAt.microsecondsSinceEpoch &&
      (_savedIndex?.matches(me) ?? false);

  Future<SavedRecoveryExport> exportSavedRecovery(
    IdentityRecord me, {
    bool Function()? active,
  }) => _ordered(() async {
    final index = _savedIndex;
    bool current() =>
        (active == null || active()) &&
        hasSavedRecovery(me) &&
        identical(index, _savedIndex) &&
        identical(index, _storedSavedIndex);
    if (index == null || !current()) throw SavedRecoveryRequired();
    final files = await _savedFiles(me, index.owner);
    if (_checkedVaultPath != files.file.absolute.path ||
        !await files.file.exists() || !current()) {
      throw SavedRecoveryRequired();
    }
    // Validation only. Never publish or repair a replica on export.
    try {
      final (disk, repair) = await files.resolve(null, committed: index);
      if (repair || disk?.marker != index.marker ||
          !await files.verifyReceipt(index, me, requireLocal: true)) {
        if (disk != null && disk.covers(index)) files.onMarker?.call(disk.marker);
        throw SavedRecoveryRequired();
      }
      await _checkedFounder(index, me, files);
    } catch (_) {
      _savedLocked = true;
      throw SavedRecoveryRequired();
    }
    final bytes = await files.package(index);
    if (!current()) throw SavedRecoveryRequired();
    return SavedRecoveryExport._(bytes, files.file.parent, current);
  });

  bool suppressSaved(IdentityRecord me, String id) {
    final index = _savedIndex;
    return _savedLocked ||
        (index != null &&
            _savedProfile == me.createdAt.microsecondsSinceEpoch &&
            index.ids.contains(id) &&
            index.matches(me));
  }

  void stageSavedDeletion(
    IdentityRecord me,
    Iterable<String> ids, {
    bool validateOnly = false,
  }) {
    if (_savedLocked) throw SavedRecoveryRequired();
    final index = _savedIndex;
    if (index == null && !enableSavedDeletionTrial) return;
    if (index == null ||
        !index.matches(me) ||
        _savedProfile != me.createdAt.microsecondsSinceEpoch) {
      throw SavedRecoveryRequired();
    }
    final next = index.add(ids);
    if (!validateOnly) _savedIndex = next;
  }

  Future<_SavedFiles> _savedFiles(IdentityRecord me, String owner) async {
    final vault = await _vaultFile();
    final profile = me.createdAt.microsecondsSinceEpoch;
    _savedRecovery._check(vault, profile, receipt: _protectedRestore);
    return _SavedFiles(
      vault,
      owner,
      profile,
      SecretKey(await _readOrCreateVaultKey()),
      onMarker: (marker) => _savedRecovery._remember(
        vault,
        profile,
        marker,
        receipt: _protectedRestore,
      ),
    );
  }

  Future<bool> _hasSavedReceipt(File file) async {
    for (final suffix in ['', '.tmp', '.replace-old']) {
      if (await File('${file.path}.saved-recovery$suffix').exists()) {
        return true;
      }
    }
    return false;
  }

  Future<VaultSnapshot> _loadSavedIndex(VaultSnapshot snapshot) async {
    final unverified = _savedLocked || _savedRecovery._markers != null;
    _savedLocked = true;
    final me = snapshot.identity;
    final file = await _vaultFile();
    _savedRecovery._check(
      file,
      me?.createdAt.microsecondsSinceEpoch,
      receipt: _protectedRestore,
    );
    final marker = snapshot.savedDeletionMarker;
    final found =
        unverified ||
        _savedIndex != null ||
        _storedSavedIndex != null ||
        _protectedRestore ||
        marker != null ||
        await _hasSavedReceipt(file) ||
        await Directory('${file.path}.saved').exists() ||
        await Directory('${file.path}.saved-bound').exists();
    final opening = await _SavedCreation.pending(file);
    if (enrollFreshSavedProfiles && me == null && opening == null) {
      await _SavedCreation.requireUnclaimed(file);
    }
    final creation = SavedCreationPlan.resolve(
      sandbox: enrollFreshSavedProfiles,
      protected: _protectedRestore,
      hasVault: me != null || await _savedVaultPresent(file),
      identity: me != null,
      evidence: found,
      pending: opening != null,
      live: unverified || _savedIndex != null || _storedSavedIndex != null,
    );
    if (creation == SavedCreation.lock) throw SavedRecoveryRequired();
    if (creation == SavedCreation.resume) {
      return _resumeSavedCreation(file, opening!);
    }
    _savedEnrollmentPath = creation == SavedCreation.eligible ? file.absolute.path : null;
    if (me == null) {
      if (found) throw SavedRecoveryRequired();
      _canEnrollSaved = _savedEnrollmentPath != null || enableSavedDeletionTrial;
      _savedLocked = false;
      _savedIndex = _storedSavedIndex = null;
      _savedProfile = null;
      _checkedVaultPath = enrollFreshSavedProfiles && !_canEnrollSaved
          ? file.absolute.path
          : null;
      return snapshot;
    }
    final owner = _SavedIndex.scope(me);
    // Unenrolled installations continue to use their existing vault. An
    // explicit trial opening an old unmarked profile cannot assume an empty
    // deletion history. Enrollment starts only with a new empty profile.
    final pending = _savedIndex;
    _canEnrollSaved = false;
    _SavedFiles? files;
    final observed = <String>[?marker];
    try {
      files = found ? await _savedFiles(me, owner) : null;
      _SavedProof? proof;
      if (requiredSavedReceipt case final retained?) {
        try {
          proof = await files!.readRetained(retained);
        } catch (_) {
          // A malformed selection must not hide a newer authenticated
          // local body from the lower bound retained across picker retries.
          await files?.resolve(marker, observed: observed);
          rethrow;
        }
      }
      final (loaded, repair) = files != null
          ? await files.resolve(marker, observed: observed, supplement: proof?.set)
          : (null, false);
      if (loaded == null &&
          (found || enableSavedDeletionTrial || pending != null)) {
        throw SavedRecoveryRequired();
      }
      var index = loaded;
      // A live writer remembers a lower bound even if every disk file
      // was restored together. Check it before repairing *any* replica.
      // Only clear() releases the live binding. A new process still
      // needs the independently retained receipt for a declared restore.
      if (pending != null) {
        if (loaded == null ||
            _savedProfile != me.createdAt.microsecondsSinceEpoch) {
          throw SavedRecoveryRequired();
        }
        final committed = _storedSavedIndex;
        if (committed != null &&
            !loaded.covers(committed.forProfile(me))) {
          throw SavedRecoveryRequired();
        }
        if (!identical(pending, committed)) {
          final staged = pending.forProfile(me);
          if (staged.covers(loaded)) {
            index = staged;
          } else if (!loaded.covers(staged)) {
            throw SavedRecoveryRequired();
          }
        }
      }
      if (opening != null) {
        final (initial, empty) = await _readSavedCreation(opening);
        if (loaded == null || marker == null ||
            me.createdAt != initial.identity!.createdAt ||
            !loaded.covers(empty)) {
          throw SavedRecoveryRequired();
        }
      }
      if (loaded != null) {
        final current = await files!.verifyReceipt(
          loaded,
          me,
          requireLocal: false,
          retained: proof?.marker,
        );
        _retiredFor = null;
        final predecessor = await _checkedFounder(loaded, me, files);
        if (predecessor == null) _retiredFor = loaded.owner;
        if (repair) await files.persist(loaded);
        if (!current) await files.publishReceipt(loaded);
        await _retireFounderIndex(loaded, me);
        if (opening != null) await opening.delete();
      }
      _founderMarker = null;
      _joiningSavedFrom = null;
      _savedIndex = index;
      _savedProfile = index == null
          ? null
          : me.createdAt.microsecondsSinceEpoch;
      _checkedVaultPath = file.absolute.path;
      _storedSavedIndex = loaded;
      final filtered = index?.filter(snapshot) ?? snapshot;
      _savedRecovery._verified(loaded);
      _savedLocked = false;
      return filtered;
    } catch (e) {
      _savedLocked = true;
      await files?.rememberFailedOpen(observed);
      if (e is FileSystemException || e is SavedRecoveryRequired) rethrow;
      throw SavedRecoveryRequired();
    }
  }

  _SavedIndex? _indexForWrite(VaultSnapshot snapshot) {
    if (_savedLocked) throw SavedRecoveryRequired();
    final me = snapshot.identity;
    if (me == null) {
      if (snapshot.savedDeletionMarker != null || _savedIndex != null) {
        throw SavedRecoveryRequired();
      }
      return null;
    }
    var index = _savedIndex;
    if (index != null && _savedProfile != me.createdAt.microsecondsSinceEpoch) {
      throw SavedRecoveryRequired();
    }
    if (index == null &&
        !_protectedRestore &&
        (enableSavedDeletionTrial || _savedEnrollmentPath != null) &&
        _canEnrollSaved) {
      index = _SavedIndex.empty(_SavedIndex.scope(me));
      _savedIndex = index;
      _savedProfile = me.createdAt.microsecondsSinceEpoch;
      _canEnrollSaved = false;
    }
    if (index != null && !index.matches(me) && index.upgradesTo(me)) {
      if (snapshot.savedDeletionMarker != null) {
        index.requireMarker(snapshot.savedDeletionMarker);
      }
      _founderMarker = snapshot.savedDeletionMarker;
      return _savedIndex = index.forProfile(me);
    }
    if ((index == null &&
            (_protectedRestore ||
                enableSavedDeletionTrial ||
                (enrollFreshSavedProfiles && _checkedVaultPath == null) ||
                snapshot.savedDeletionMarker != null)) ||
        (index != null && !index.matches(me))) {
      throw SavedRecoveryRequired();
    }
    if (snapshot.savedDeletionMarker != null &&
        snapshot.savedDeletionMarker != _founderMarker) {
      index!.requireMarker(snapshot.savedDeletionMarker);
    }
    return index;
  }

  // A new signed account can be ahead of its own vault, but behind an
  // interrupted write by its unsigned predecessor. Check all surviving
  // evidence before repairing either account. A first link may inherit
  // only the exact empty sequence recorded by the signed join hint.
  Future<_SavedFiles?> _checkedFounder(
    _SavedIndex index,
    IdentityRecord me,
    _SavedFiles signed,
  ) async {
    _SavedIndex? covered;
    if (me.accountKeyPublicBase64 != null) {
      covered = await signed.priorJoin(index);
      if (covered == null && me.accountUpgrade != null) {
        covered = _SavedIndex(
          _SavedIndex.scope(me, beforeUpgrade: true),
          index.lineage,
          index.generation,
          index.ids,
          index.bytes,
        );
      }
    }
    // A live retry must also cover markers authenticated before a failed
    // open or write. Apply the same one-way scope change as for disk records.
    final missing = _savedRecovery._markers;
    if (missing != null) {
      if (missing.length > SavedRecoverySession._limit) throw SavedRecoveryRequired();
      for (final marker in missing) {
        final fromFounder =
            covered != null && jsonDecode(marker)[1] == covered.owner;
        (fromFounder ? covered : index).requireMarker(marker);
      }
    }
    if (covered == null) return null;
    final owner = covered.owner;
    final old = _SavedFiles(signed.file, owner, signed.profile, signed.key);
    var present = false;
    var retired = 0;
    for (final target in [old.primary, old.mirror, old.floor]) {
      final bound = target.path == old.floor.path;
      for (final suffix in ['', '.tmp', '.replace-old']) {
        final file = File('${target.path}$suffix');
        if (!await file.exists()) continue;
        present = true;
        final (raw, legacy) = await old.read(
          file, bound: bound, allowV1: target.path == old.primary.path,
        );
        // Retirement writes a signed marker into each old slot. A crash
        // can leave any prefix retired alongside ordinary founder rows.
        if (bound) {
          if (raw is! String || raw.length > 256) throw SavedRecoveryRequired();
          final fields = jsonDecode(raw);
          if (fields is List && fields.length == 6 && fields[1] == index.owner) {
            index.requireMarker(raw);
            if (suffix.isEmpty) retired++;
          } else {
            covered.requireMarker(raw);
          }
        } else if (!legacy && raw is List && raw.length == 3 &&
            raw[0] == 2 && raw[1] == 'retired') {
          index.requireMarker(raw[2]);
          if (suffix.isEmpty) retired++;
        } else {
          final recorded = _SavedIndex.decode(owner, raw, legacy: legacy);
          if (legacy
              ? !covered.ids.containsAll(recorded.ids)
              : !covered.covers(recorded)) {
            throw SavedRecoveryRequired();
          }
        }
      }
    }
    return present && retired < 3 ? old : null;
  }

  // Only after the signed vault is durable may retirement replace old
  // evidence. Recheck following any queued vault write or interrupted save.
  Future<void> _retireFounderIndex(_SavedIndex index, IdentityRecord me) async {
    if (me.accountKeyPublicBase64 == null || _retiredFor == index.owner) return;
    final signed = await _savedFiles(me, index.owner);
    final old = await _checkedFounder(index, me, signed);
    if (old != null) {
      if (!await signed.verifyReceipt(index, me, requireLocal: false)) {
        await signed.publishReceipt(index);
      }
      final retired = await old.seal([2, 'retired', index.marker]);
      await old.put(old.mirror, retired);
      await old.put(old.primary, retired);
      await old.put(old.floor, await old.seal(index.marker, bound: true));
    }
    _retiredFor = index.owner;
  }

  Future<void> _commitSavedIndex(_SavedIndex index, IdentityRecord me) async {
    if (_savedLocked) throw SavedRecoveryRequired();
    final files = await _savedFiles(me, index.owner);
    final joined = _joiningSavedFrom;
    final previous = _storedSavedIndex;
    final unchanged = identical(index, previous) && joined == null;
    final bool current;
    try {
      if (joined == null &&
          me.accountKeyPublicBase64 != null &&
          _retiredFor != index.owner) {
        if (previous != null && previous.upgradesTo(me)) {
          final source = await _savedFiles(me, previous.owner);
          final (prior, _) = await source.resolve(previous.marker);
          if (prior == null || !index.covers(prior.forProfile(me))) {
            throw SavedRecoveryRequired();
          }
        }
        // A retry can already have a durable signed set and an unsigned
        // vault. The previous account may have advanced in the meantime.
        await _checkedFounder(index, me, files);
      }

      final (disk, repair) = await files.resolve(
        null,
        committed: unchanged ? index : null,
      );
      if (disk == null && previous?.owner == index.owner) {
        throw SavedRecoveryRequired();
      }
      if (disk != null && !index.covers(disk)) {
        // A newer authenticated intent is a lower bound even when first
        // observed during a rejected save. Remember it across live reloads.
        if (previous != null && disk.covers(previous)) {
          _storedSavedIndex = disk;
        }
        throw SavedRecoveryRequired();
      }
      if (unchanged) {
        // Only a reload may repair evidence and refilter stale plaintext.
        if (repair ||
            disk?.marker != index.marker ||
            !await files.verifyReceipt(index, me, requireLocal: true)) {
          throw SavedRecoveryRequired();
        }
        return;
      }
      if (joined != null && joined.owner != index.owner) {
        // Out-of-date live writers and interrupted intents take precedence
        // over a proposed empty link. Never overwrite another lineage.
        final source = await _savedFiles(me, joined.owner);
        final (prior, _) = await source.resolve(joined.marker);
        if (prior?.marker != joined.marker || joined.lineage != index.lineage) {
          throw SavedRecoveryRequired();
        }
        final hint = await files.priorJoin(index);
        if (hint == null) {
          await files.put(
            files.join,
            await files.seal([
              'join-v2',
              joined.owner,
              joined.marker,
            ], bound: true),
          );
        } else if (hint.marker != joined.marker) {
          throw SavedRecoveryRequired();
        }
      }
      current = await files.verifyReceipt(
        index,
        me,
        requireLocal: previous != null || _protectedRestore,
      );
    } catch (error) {
      // Both staged and unchanged writers must stop admitting Saved history
      // once the evidence is uncertain. Only a verified open clears this.
      _savedLocked = true;
      if (error is FileSystemException || error is SavedRecoveryRequired) {
        rethrow;
      }
      throw SavedRecoveryRequired();
    }
    final upgrading = joined != null || (previous?.upgradesTo(me) ?? false);
    await files.persist(index);
    if (!current && !upgrading) await files.publishReceipt(index);
    _storedSavedIndex = index;
  }
}

// This intent is written once, before the first sidecar. It is not a
// vault backup. Its authenticated payload has a distinct top-level shape
// and includes the exact first empty sequence, never a later snapshot.
abstract final class _SavedCreation {
  static const _kind = 'conest.saved.creation.v1';
  static File target(File file) => File('${file.path}.saved-opening');

  // The key can also open a second profile path on the same host. Bind only
  // this short-lived creation intent, never the portable recovery set.
  static String _location(String path) {
    final target = path.endsWith('.tmp')
        ? path.substring(0, path.length - 4)
        : path;
    return hashes.sha256.convert(utf8.encode(target)).toString();
  }

  static Future<void> requireUnclaimed(File file) async {
    // A staged vault with no opening intent may belong to another writer.
    // Once our authenticated intent exists, a partial primary is expected.
    final temporary = File('${file.path}.tmp');
    if (await temporary.exists() ||
        await FileSystemEntity.isLink(temporary.path)) {
      throw SavedRecoveryRequired();
    }
  }

  static Future<File?> pending(File file) async {
    final path = target(file).path;
    File? result;
    for (final suffix in ['', '.tmp']) {
      final item = File('$path$suffix');
      final type = await FileSystemEntity.type(item.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) continue;
      if (type != FileSystemEntityType.file || result != null) {
        throw SavedRecoveryRequired();
      }
      result = item;
    }
    return result;
  }

  static Future<void> write(
    (String, List<int>, List<Object>, Map<String, dynamic>) args,
  ) async {
    final (path, key, initial, snapshot) = args;
    final clear = utf8.encode(
      jsonEncode([_kind, _location(path), initial, snapshot]),
    );
    try {
      if (clear.length > VaultEnvelope.maxClear) throw SavedRecoveryRequired();
      final sealed = await VaultEnvelope.encode(
        clear,
        key: key,
        nonce: _secureRandomBytes(12),
      );
      final tmp = File('$path.tmp');
      await VaultStore._writeBytesFlushed(tmp, sealed);
      await VaultStore._atomicReplace(tmp, File(path));
    } finally {
      clear.fillRange(0, clear.length, 0);
    }
  }

  static Future<(VaultSnapshot, _SavedIndex)> read(
    (String, List<int>) args,
  ) async {
    final file = File(args.$1);
    if (await file.length() > VaultEnvelope.maxClear * 2) {
      throw SavedRecoveryRequired();
    }
    final clear = await VaultEnvelope.decode(
      await file.readAsBytes(),
      key: args.$2,
    );
    final Object? raw;
    try {
      raw = jsonDecode(utf8.decode(clear));
    } finally {
      clear.fillRange(0, clear.length, 0);
    }
    if (raw is! List ||
        raw.length != 4 ||
        raw.first != _kind ||
        raw[1] != _location(file.absolute.path) ||
        raw[3] is! Map<String, dynamic>) {
      throw SavedRecoveryRequired();
    }
    final snapshot = VaultSnapshot.fromJson(raw[3]);
    final me = snapshot.identity;
    if (me == null) throw SavedRecoveryRequired();
    final index = _SavedIndex.decode(
      _SavedIndex.scope(me),
      raw[2],
      legacy: false,
    );
    if (index.generation != 1 ||
        index.ids.isNotEmpty ||
        snapshot.savedDeletionMarker != index.marker) {
      throw SavedRecoveryRequired();
    }
    return (snapshot, index);
  }

  // A fresh creation has no earlier authorizations. Reject all unrelated,
  // unreadable, advanced or extra evidence before publishing any repair.
  static Future<void> checkInitial(
    _SavedFiles files,
    _SavedIndex initial,
  ) async {
    final allowed = <String, bool>{
      for (final suffix in ['', '.tmp'])
        for (final f in [files.primary, files.mirror, files.floor])
          '${f.path}$suffix': f.path == files.floor.path,
    };
    for (final dir in [files.primary.parent, files.floor.parent]) {
      final type = await FileSystemEntity.type(dir.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) continue;
      if (type != FileSystemEntityType.directory) throw SavedRecoveryRequired();
      await for (final f in dir.list(followLinks: false)) {
        final bound = allowed[f.path];
        if (bound == null || f is! File) throw SavedRecoveryRequired();
        final (raw, _) = await files.read(f, bound: bound, allowV1: false);
        if (bound) {
          initial.requireMarker(raw);
        } else {
          final other = _SavedIndex.decode(initial.owner, raw, legacy: false);
          if (other.marker != initial.marker) throw SavedRecoveryRequired();
        }
      }
    }
  }
}

extension _SavedInstallation on VaultStore {
  Future<File> _stageSavedCreation(
    _SavedIndex index,
    Map<String, dynamic> snapshot,
  ) async {
    final file = await _vaultFile();
    if (file.absolute.path != _savedEnrollmentPath ||
        !enrollFreshSavedProfiles ||
        _protectedRestore ||
        index.generation != 1 ||
        index.ids.isNotEmpty ||
        _storedSavedIndex != null ||
        _savedLocked ||
        await _SavedCreation.pending(file) != null ||
        await _savedVaultPresent(file) ||
        await _hasSavedReceipt(file) ||
        await Directory('${file.path}.saved').exists() ||
        await Directory('${file.path}.saved-bound').exists()) {
      throw SavedRecoveryRequired();
    }
    await _SavedCreation.requireUnclaimed(file);
    final target = _SavedCreation.target(file);
    await compute(_SavedCreation.write, (
      target.absolute.path,
      await _readOrCreateVaultKey(),
      index.body,
      snapshot,
    ), debugLabel: 'conest-saved-new');
    return target;
  }

  Future<bool> _savedVaultPresent(File file) async {
    for (final suffix in [
      '',
      '.bak',
      '.replace-old',
      '.bak.tmp',
      '.recover.tmp',
    ]) {
      final kind = await FileSystemEntity.type(
        '${file.path}$suffix',
        followLinks: false,
      );
      if (kind != FileSystemEntityType.notFound) return true;
    }
    return false;
  }

  Future<(VaultSnapshot, _SavedIndex)> _readSavedCreation(File pending) async {
    try {
      return await compute(_SavedCreation.read, (
        pending.absolute.path,
        await _readOrCreateVaultKey(),
      ), debugLabel: 'conest-saved-resume');
    } catch (_) {
      throw SavedRecoveryRequired();
    }
  }

  Future<VaultSnapshot> _resumeSavedCreation(File file, File pending) async {
    final (image, index) = await _readSavedCreation(pending);
    final me = image.identity!;
    final files = await _savedFiles(me, index.owner);
    try {
      if (file.absolute.path != files.file.absolute.path ||
          await _savedVaultPresent(file)) {
        throw SavedRecoveryRequired();
      }
      await _SavedCreation.checkInitial(files, index);
      final current = await files.verifyReceipt(index, me, requireLocal: false);
      await files.persist(index);
      if (!current) await files.publishReceipt(index);
      if (await _savedVaultPresent(file)) throw SavedRecoveryRequired();
      await compute(
        VaultStore._commitVault,
        _VaultEncryptRequest(
          path: file.absolute.path,
          snapshotJson: image.toJson(),
          previousRows: null,
          append: null,
          key: await _readOrCreateVaultKey(),
          nonce: _secureRandomBytes(12),
        ),
        debugLabel: 'conest-saved-complete',
      );
    } catch (_) {
      throw SavedRecoveryRequired();
    }
    // Reopen through the same admission path as every existing vault.
    return _loadSavedIndex(image);
  }
}
