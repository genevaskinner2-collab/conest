part of 'storage.dart';

// The metered history allowance is shared across routes. A route change
// never creates a second allowance. The owner includes the account, device
// and their public keys. Neither the carrier nor the counters leave the vault.
final class _UsageMarker {
  const _UsageMarker(this.generation, this.day, this.lineage, this.digest);

  static const carrier = 'own-device-history/shared-metered';
  static const absent = _UsageMarker(0, -1, '', '');
  static const invalid = _UsageMarker(-1, -1, '', '');
  static const maximum = 0x1fffffffffffff;
  static final _id = RegExp(r'^[a-f0-9]{32}$');
  static final _digest = RegExp(r'^[a-f0-9]{64}$');

  final int generation;
  final int day;
  final String lineage;
  final String digest;

  bool get valid => generation > 0;
  List<Object> encode(String owner) => [
    2,
    owner,
    carrier,
    day,
    generation,
    lineage,
    digest,
  ];

  static _UsageMarker decode(String owner, Object? raw) {
    if (raw == null) return absent;
    if (raw is! List ||
        raw.length != 7 ||
        raw.first is! int ||
        raw.first != 2 ||
        raw[1] != owner ||
        raw[2] != carrier ||
        raw[3] is! int ||
        raw[3] < 0 ||
        raw[3] > 100000000 ||
        raw[4] is! int ||
        raw[4] < 1 ||
        raw[4] > maximum ||
        raw[5] is! String ||
        !_id.hasMatch(raw[5]) ||
        raw[6] is! String ||
        !_digest.hasMatch(raw[6])) {
      return invalid;
    }
    return _UsageMarker(raw[4], raw[3], raw[5], raw[6]);
  }

  int matches(_UsageMarker other) => !valid || !other.valid
      ? 0
      : (lineage == other.lineage ? 1 : 0) | (digest == other.digest ? 2 : 0);
}

// A checkpoint and its independently authenticated receipt are published
// before the primary snapshot. A legacy writer may strip the primary marker.
// The receipt stays outside the checkpoint directory so losing either copy
// is detectable. Rolling back all copies together has no freshness proof.
final class _SyncAccounting {
  static const _maxBytes = 256 * 1024;
  static const _maxProfiles = 32;
  static const _header = <int>[67, 78, 83, 89, 78, 67, 48, 49]; // CNSYNC01
  static final _name = RegExp(r'^[a-f0-9]{64}(\.tmp|\.replace-old)?$');
  String? _path;
  String? _scope;
  Object? _quota;
  Object? _service;
  String? _digest;
  _UsageMarker _marker = _UsageMarker.absent;
  int? _heldThrough;
  bool _rewrite = false;
  bool _invalidPrimary = false;

  // Only an immutable revision of the live reservation owner can lower an
  // enrolled high-water mark. A replay of an older save is not a refund.
  final _issued = Expando<int>();
  int _revision = 0;
  int _published = 0;
  WeakReference<SyncQuota>? _live;

  SyncQuota open(String scope, Object? saved) {
    _live?.target?.close();
    final authenticated =
        (_scope == null || scope == _scope) && identical(saved, _quota);
    _published = _revision;
    final ledger = SyncQuota(
      scope,
      saved,
      meteredHold: () => _scope == scope ? _heldThrough : null,
      captured: (record) {
        if (authenticated) _issued[record] = ++_revision;
      },
    );
    _live = WeakReference(ledger);
    return ledger;
  }

  static String owner(IdentityRecord me) => hashes.sha256
      .convert(
        utf8.encode(
          jsonEncode([
            me.accountId,
            me.accountKeyPublicBase64,
            me.deviceId,
            me.publicKeyBase64,
            me.signingPublicKeyBase64,
          ]),
        ),
      )
      .toString();

  static File target(File vault, String owner) =>
      File('${vault.path}.sync-usage/$owner');
  static File receipt(File vault, String owner) =>
      File('${vault.path}.sync-bound/$owner');

  void reset() {
    _path = null;
    _scope = null;
    _quota = null;
    _service = null;
    _digest = null;
    _marker = _UsageMarker.absent;
    _heldThrough = null;
    _live?.target?.close();
    _live = null;
    _invalidPrimary = false;
    _published = _revision;
  }

  Future<Object?> _read(
    File file,
    List<int> key,
    String domain, {
    int limit = _maxBytes,
  }) async {
    try {
      var source = file;
      if (!await source.exists()) {
        // Windows can be interrupted between the two rename operations.
        source = File('${file.path}.replace-old');
        if (!await source.exists()) return null;
        _rewrite = true;
      }
      final handle = await source.open();
      final Uint8List bytes;
      try {
        final length = await handle.length();
        if (length < 38 || length > limit + 36) return false;
        bytes = await handle.read(length + 1);
        if (bytes.length != length) return false;
      } finally {
        await handle.close();
      }
      if (!listEquals(bytes.sublist(0, 8), _header)) return false;
      final clear = await VaultCipher.platform
          .forSyncAccounting(domain)
          .decrypt(
            SecretBox(
              bytes.sublist(36),
              nonce: bytes.sublist(8, 20),
              mac: Mac(bytes.sublist(20, 36)),
            ),
            key: key,
          );
      try {
        return jsonDecode(utf8.decode(clear)) ?? false;
      } finally {
        clear.fillRange(0, clear.length, 0);
      }
    } catch (_) {
      // A damaged record is distinct from absence, including on downgrade.
      return false;
    }
  }

  static String _hash(Object? quota, Object? service) => hashes.sha256
      .convert(utf8.encode(jsonEncode([quota, service])))
      .toString();

  static int _day(Object? quota) => quota is List ? quota[2] as int : -1;
  static int _today() =>
      DateTime.now().millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;

  Object? get _witness {
    final marker = _marker.valid ? _marker.encode(_scope!) : null;
    // A routine save must not promote a valid companion into proof that
    // an inconsistent primary belonged to this account and carrier.
    return _heldThrough == null
        ? marker
        : [0, _heldThrough, _invalidPrimary ? false : marker];
  }

  Future<void> recover(
    File vault,
    List<int> key,
    String scope, {
    Object? quota,
    Object? service,
    Object? marker,
    bool opening = true,
  }) async {
    final file = target(vault, scope);
    _rewrite = false;
    final records = await Future.wait([
      _read(file, key, scope),
      _read(receipt(vault, scope), key, '$scope/receipt', limit: 1024),
    ]);
    final body = records.first;
    final bound = _UsageMarker.decode(scope, records.last);
    var checkpoint = _UsageMarker.absent;
    Object? paid;
    Object? debits;
    if (body != null) {
      if (body is List &&
          body.isNotEmpty &&
          body[0] is int &&
          ((body[0] == 1 && body.length == 4) ||
              (body[0] == 2 && body.length == 5)) &&
          body[1] == scope) {
        paid = SyncQuota.reconcile(scope, body[2], null);
        debits = HistoryService.reconcile(scope, body[3], null);
        if (body[0] == 2) {
          checkpoint = _UsageMarker.decode(scope, body[4]);
          if (!checkpoint.valid ||
              _day(paid) != checkpoint.day ||
              checkpoint.digest != _hash(paid, debits)) {
            checkpoint = _UsageMarker.invalid;
          }
        }
        if (paid == false || debits == false) checkpoint = _UsageMarker.invalid;
      } else {
        checkpoint = _UsageMarker.invalid;
      }
    }
    final local = SyncQuota.reconcile(scope, quota, null);
    final pages = HistoryService.reconcile(scope, service, null);
    int? priorHold;
    if (marker is List &&
        marker.length == 3 &&
        marker[0] is int &&
        marker[0] == 0 &&
        marker[1] is int &&
        marker[1] >= 0 &&
        marker[1] <= 100000000) {
      priorHold = marker[1];
      marker = marker[2];
    }
    final witness = _UsageMarker.decode(scope, marker);
    var primary = witness;
    if (opening &&
        priorHold == null &&
        witness.valid &&
        (witness.day != _day(local) || witness.digest != _hash(local, pages))) {
      primary = _UsageMarker.invalid;
    }
    if (local == false || pages == false) primary = _UsageMarker.invalid;
    _invalidPrimary = primary == _UsageMarker.invalid;
    final decision = NativeAccounting.recover(
      primary.generation,
      primary.day,
      checkpoint.generation,
      checkpoint.day,
      bound.generation,
      bound.day,
      checkpoint.matches(primary) | (checkpoint.matches(bound) << 2),
    );
    final advanced =
        decision == AccountingRecovery.advanced && priorHold == null;
    final merged = advanced
        ? paid
        : SyncQuota.reconcile(
            scope,
            local == false ? null : local,
            paid == false ? null : paid,
          );
    final mergedPages = advanced
        ? debits
        : HistoryService.reconcile(
            scope,
            pages == false ? null : pages,
            debits == false ? null : debits,
          );
    _scope = scope;
    _path = file.absolute.path;
    _marker = witness.valid ? witness : _UsageMarker.absent;
    for (final other in [bound, checkpoint]) {
      // A higher generation from an independent enrollment cannot replace
      // this primary's lineage during an unrelated save.
      if (other.generation > _marker.generation &&
          (!_marker.valid || _marker.lineage == other.lineage)) {
        _marker = other;
      }
    }
    _heldThrough = null;
    if (decision == AccountingRecovery.holdMetered ||
        (decision == AccountingRecovery.legacy && priorHold != null) ||
        merged == false ||
        mergedPages == false) {
      final period = [
        priorHold ?? -1,
        witness.day,
        bound.day,
        checkpoint.day,
        _day(local),
        _day(paid),
      ].reduce(max);
      _heldThrough = period < 0 ? _today() : period;
    }
    // A conflicting pair cannot create more peers or exceed the local caps.
    // Keep a valid primary or authenticated journal for unmetered traffic.
    _quota = merged == false ? (local ?? paid) : merged;
    _service = mergedPages == false ? (pages ?? debits) : mergedPages;
    if (_quota == null && quota != null) {
      _quota = [1, scope, _heldThrough ?? 0, []];
    }
    if (_service == null && service != null) {
      _service = [1, scope, <String, Object>{}];
    }
    _digest = body == null || _rewrite || _heldThrough != null
        ? null
        : _hash(paid, debits);
  }

  static bool _hasHistory(Object? value) =>
      value is List &&
      (value[3] as List).any((row) => row[1] != 0 || row[2] != 0);

  Future<void> prepare(
    File vault,
    List<int> key,
    IdentityRecord identity,
    Map<String, dynamic> snapshot,
  ) async {
    final scope = owner(identity);
    final file = target(vault, scope);
    if (_path != file.absolute.path) {
      await recover(
        vault,
        key,
        scope,
        marker: snapshot['syncAccountingV2'],
        opening: false,
      );
    }
    final captured = snapshot['syncQuotaV1'];
    final revision = captured is List ? _issued[captured] : null;
    var quota = SyncQuota.reconcile(
      scope,
      snapshot.containsKey('syncQuotaV1') ? captured ?? false : _quota,
      null,
    );
    var service = HistoryService.reconcile(
      scope,
      snapshot.containsKey('historyServiceV1')
          ? snapshot['historyServiceV1'] ?? false
          : _service,
      null,
    );
    if (quota == null &&
        service == null &&
        _marker == _UsageMarker.absent &&
        _heldThrough == null) {
      return;
    }
    final freshRevision = revision != null && revision > _published;
    if (_marker.valid && !freshRevision && !identical(quota, _quota)) {
      final image = _UsageMarker.decode(scope, snapshot['syncAccountingV2']);
      // An old immutable revision or a byte-for-byte authenticated old
      // image may include a reservation subsequently returned. Neither
      // can replace or supplement a later committed generation.
      if ((revision != null && revision < _published) ||
          (image.valid &&
              image.lineage == _marker.lineage &&
              image.generation < _marker.generation &&
              image.digest == _hash(quota, service))) {
        quota = _quota;
        service = _service;
        if (service == null) snapshot.remove('historyServiceV1');
      } else {
        quota = SyncQuota.reconcile(scope, quota, _quota);
      }
    }
    if (quota != null) snapshot['syncQuotaV1'] = quota;
    if (service != null) snapshot['historyServiceV1'] = service;
    final day = _day(quota);
    final enrolled =
        _marker.valid || _heldThrough != null || _hasHistory(quota);
    if (quota == false ||
        service == false ||
        (_heldThrough != null && (day <= _heldThrough! || !freshRevision))) {
      _heldThrough ??= day < 0 ? _today() : day;
      snapshot['syncAccountingV2'] = _witness;
      return;
    }
    final digest = _hash(quota, service);
    if (_digest == digest && (!enrolled || _marker.valid)) {
      if (_marker.valid) snapshot['syncAccountingV2'] = _witness;
      return;
    }
    var marker = _UsageMarker.absent;
    if (enrolled) {
      final generation = _marker.generation + 1;
      if (generation > _UsageMarker.maximum || day < 0) {
        _heldThrough = day < 0 ? _today() : day;
        snapshot['syncAccountingV2'] = _witness;
        return;
      }
      final lineage = _marker.valid
          ? _marker.lineage
          : _secureRandomBytes(
              16,
            ).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      marker = _UsageMarker(generation, day, lineage, digest);
    }
    final bound = receipt(vault, scope);
    final record = marker.valid
        ? [2, scope, quota, service, marker.encode(scope)]
        : [1, scope, quota, service];
    try {
      final present = await Future.wait([
        file.exists(),
        if (marker.valid) bound.exists(),
      ]);
      if (_marker.valid &&
          _heldThrough == null &&
          !_rewrite &&
          present.contains(false)) {
        _heldThrough = max(day, _marker.day);
        snapshot['syncAccountingV2'] = _witness;
        return;
      }
      if (!present.first) await _checkCapacity(file.parent, scope);
      if (marker.valid && !present.last) {
        await _checkCapacity(bound.parent, scope);
      }
      // Stage both files together. Never publish a receipt for a checkpoint
      // whose durable write did not finish.
      await Future.wait([
        _stage(file, key, scope, record),
        if (marker.valid)
          _stage(bound, key, '$scope/receipt', marker.encode(scope)),
      ]);
      await _publish(file);
      if (marker.valid) await _publish(bound);
    } catch (error) {
      if (error is! IOException && error is! StateError) rethrow;
      _digest = null;
      // A companion storage fault must not prevent ordinary vault writes,
      // including while an idle profile first acquires its file allowance.
      // The live owner rechecks this hold before any metered handoff.
      _heldThrough = day < 0 ? _today() : day;
      snapshot['syncAccountingV2'] = _witness;
      return;
    }
    _marker = marker;
    _rewrite = false;
    _invalidPrimary = false;
    _digest = digest;
    _quota = quota;
    _service = service;
    _heldThrough = null;
    if (revision != null) _published = max(_published, revision);
    if (marker.valid) snapshot['syncAccountingV2'] = _witness;
  }

  Future<void> _stage(
    File file,
    List<int> key,
    String domain,
    List<Object?> record,
  ) async {
    final clear = utf8.encode(jsonEncode(record));
    try {
      if (clear.length > _maxBytes) {
        throw StateError(
          'The accounting checkpoint exceeds its storage bound.',
        );
      }
      final nonce = _secureRandomBytes(12);
      final box = await VaultCipher.platform
          .forSyncAccounting(domain)
          .encrypt(clear, key: key, nonce: nonce);
      final encoded = Uint8List.fromList([
        ..._header,
        ...nonce,
        ...box.mac.bytes,
        ...box.cipherText,
      ]);
      await VaultStore._writeBytesFlushed(File('${file.path}.tmp'), encoded);
    } finally {
      clear.fillRange(0, clear.length, 0);
    }
  }

  Future<void> _publish(File file) async {
    await VaultStore._atomicReplace(File('${file.path}.tmp'), file);
    final rollback = File('${file.path}.replace-old');
    if (await rollback.exists()) await rollback.delete();
  }

  Future<void> _checkCapacity(Directory directory, String scope) async {
    if (!await directory.exists()) return;
    final profiles = <String>{};
    var visited = 0;
    await for (final entry in directory.list(followLinks: false)) {
      if (++visited > _maxProfiles * 3) {
        throw StateError('The accounting directory exceeds its storage bound.');
      }
      final name = entry.uri.pathSegments.last;
      if (_name.hasMatch(name)) profiles.add(name.substring(0, 64));
      if (profiles.length > _maxProfiles) {
        throw StateError('The accounting profile limit has been reached.');
      }
    }
    if (profiles.length >= _maxProfiles && !profiles.contains(scope)) {
      throw StateError('The accounting profile limit has been reached.');
    }
  }
}

extension _SyncAccountingStorage on VaultStore {
  Future<VaultSnapshot> _restoreSyncAccounting(
    VaultSnapshot snapshot,
    File file,
    List<int> key,
  ) async {
    final identity = snapshot.identity;
    if (!enableSyncAccountingTrial || identity == null) return snapshot;
    final owner = _SyncAccounting.owner(identity);
    await _syncAccounting.recover(
      file,
      key,
      owner,
      quota: snapshot.syncQuota,
      service: snapshot.historyService,
      marker: snapshot.syncAccountingMarker,
    );
    return snapshot.copyWith(
      syncQuota: _syncAccounting._quota,
      historyService: _syncAccounting._service,
      syncAccountingMarker: _syncAccounting._witness,
    );
  }
}
