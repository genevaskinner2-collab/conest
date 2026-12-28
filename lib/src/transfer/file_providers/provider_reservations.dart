part of '../../storage.dart';

typedef _ProviderAccount = ({
  String? owner,
  String? mailbox,
  ({String jid, String resource})? xmpp,
});

/// The ordinary vault and its rotating backup can predate a provider handoff.
/// Neither is allowed to supply an empty set of claims. Only an explicit
/// enrollment on the first opening of a fresh trial profile can do that.
final class _ProviderProfile {
  static const _suffixes = ['.provider-claims', '.provider-recovery'];
  static Iterable<File> files(File vault) sync* {
    for (final suffix in _suffixes) {
      for (final tail in ['', '.tmp', '.replace-old']) {
        yield File('${vault.path}$suffix$tail');
      }
    }
  }

  static String scope(IdentityRecord me) =>
      '${_SavedIndex.scope(me)}/${me.createdAt.microsecondsSinceEpoch}';

  Object epoch = Object();
  Object mailTurn = Object();
  Object xmppTurn = Object();
  String? owner;
  String? mailbox;
  ({String jid, String resource})? xmpp;
  String? freshPath;
  int pending = 0;

  void invalidate() {
    epoch = Object();
    mailTurn = Object();
    xmppTurn = Object();
    xmpp = null;
    owner = mailbox = freshPath = null;
  }

  _ProviderAccount _account(VaultSnapshot snapshot) {
    final me = snapshot.identity;
    final next = me == null ? null : scope(me);
    final raw = snapshot.carrierAccounts['deltaChat']?['mail'];
    final mail = raw is String && raw.isNotEmpty && raw.length <= 254
        ? raw.toLowerCase()
        : null;
    final chats = snapshot.carrierAccounts['xmppChats'];
    final jid = chats?['jid'];
    final resource = chats?['resource'];
    final xmpp =
        jid is String &&
            jid.isNotEmpty &&
            jid.length <= 1277 &&
            resource is String &&
            resource.isNotEmpty &&
            resource.length <= 64
        ? (jid: jid.toLowerCase(), resource: resource)
        : null;
    return (owner: next, mailbox: mail, xmpp: xmpp);
  }

  // The writer may wait behind another operation. Pin exactly the accounts
  // it will serialize, even if the caller mutates and reuses the maps.
  _ProviderAccount capture(VaultSnapshot snapshot, Map<String, dynamic> json) {
    final accounts = snapshot.carrierAccounts;
    if (accounts.isNotEmpty) {
      json['carrierAccounts'] = {
        ...accounts,
        if (accounts['deltaChat'] case final config?)
          'deltaChat': Map<String, dynamic>.of(config),
        if (accounts['xmppChats'] case final chats?)
          'xmppChats': Map<String, dynamic>.of(chats),
      };
    }
    return _account(snapshot);
  }

  // Observe only successfully opened or committed identities. An account
  // switch retires only that account's permits, even on a switch back.
  void observe(VaultSnapshot snapshot) => commit(_account(snapshot));

  void commit(_ProviderAccount next) {
    if (owner == next.owner && mailbox == next.mailbox && xmpp == next.xmpp) {
      return;
    }
    if (owner != next.owner || mailbox != next.mailbox) mailTurn = Object();
    if (owner != next.owner || xmpp != next.xmpp) xmppTurn = Object();
    if (owner != null && next.owner != owner) freshPath = null;
    epoch = Object();
    owner = next.owner;
    mailbox = next.mailbox;
    xmpp = next.xmpp;
  }
}

/// Access to the local submission owner. Opening or restoring a vault never
/// enables a route, grants retention, or initiates a remote operation.
extension ProviderReservationVault on VaultStore {
  /// Only for a freshly created trial profile, after saving its identity.
  /// A pre-existing or restored profile with missing evidence stays closed.
  Future<bool> initializeProviderReservations() async {
    final profile = _providerProfile;
    final owner = profile?.owner;
    final fresh = profile?.freshPath;
    if (profile == null ||
        owner == null ||
        fresh == null ||
        _snapshotsClosed ||
        _clearing != null ||
        _protectedRestore ||
        requiredProviderReceipt != null) {
      return false;
    }
    profile.freshPath = null;
    final epoch = profile.epoch;
    try {
      return await _ordered(() async {
        final vault = await _vaultFile();
        if (fresh != vault.absolute.path ||
            !await vault.exists() ||
            !identical(epoch, profile.epoch)) {
          return false;
        }
        for (final file in _ProviderProfile.files(vault)) {
          if (await file.exists()) return false;
        }
        final files = _ProviderFiles(
          vault,
          owner,
          await _readOrCreateVaultKey(),
        );
        // The random first element binds even an empty receipt to this
        // specific enrollment. It is never a claim for a submission.
        await files.publish([
          hashes.sha256.convert(_secureRandomBytes(32)).toString(),
        ]);
        return identical(epoch, profile.epoch) &&
            _clearing == null &&
            !_snapshotsClosed;
      });
    } catch (_) {
      // Any incomplete evidence remains in place. Never silently re-enroll.
      return false;
    }
  }

  /// The independent SMTP owner must still verify the selected session
  /// and pinned descriptor at reservation and again at dispatch.
  ProviderReservations? providerReservationsFor(
    IdentityRecord identity,
    String mailbox,
  ) {
    final profile = _providerProfile;
    if (profile == null ||
        _snapshotsClosed ||
        _clearing != null ||
        (_protectedRestore && requiredProviderReceipt == null) ||
        profile.owner != _ProviderProfile.scope(identity) ||
        mailbox.isEmpty ||
        mailbox.length > 254 ||
        profile.mailbox != mailbox.toLowerCase()) {
      return null;
    }
    return ProviderReservations._(this, profile, 'email', profile.mailbox!);
  }

  /// Pin the saved chat login. A reconnect still needs live upload
  /// discovery. The resource is a lifetime guard, not a new account
  /// entitled to repeat an earlier PUT.
  ProviderReservations? xmppProviderReservationsFor(
    IdentityRecord identity,
    String jid,
    String resource,
  ) {
    final profile = _providerProfile;
    if (profile == null ||
        _snapshotsClosed ||
        _clearing != null ||
        (_protectedRestore && requiredProviderReceipt == null) ||
        profile.owner != _ProviderProfile.scope(identity) ||
        jid.length > 1277 ||
        profile.xmpp != (jid: jid.toLowerCase(), resource: resource)) {
      return null;
    }
    return ProviderReservations._(this, profile, 'xmpp', profile.xmpp!.jid);
  }
}

/// Evidence held by one encrypted, account-scoped outbox. An offer renewed
/// under another binding is still unsafe to send again, but does not confer
/// the proof required for the original object's delivery.
enum ProviderClaimState { available, uncertain, accepted, otherBinding }

/// Minted exclusively by the successful writer of the uncertain intent.
/// A provider acceptance can be recorded once, after its paced command.
/// Merely reopening the vault cannot mint another acknowledgement.
final class ProviderClaim {
  ProviderClaim._(this._reservations, this._descriptor, this._scope);
  final ProviderReservations _reservations;
  final ProviderDescriptor _descriptor;
  final String? _scope;
  bool _settled = false;

  Future<bool> acknowledge({required bool Function() permitted}) async {
    if (_settled) return false;
    _settled = true;
    final result = await _reservations._inspect(
      _descriptor,
      scope: _scope,
      allowed: permitted,
      confirm: true,
    );
    return result == ProviderClaimAction.appendAcceptance;
  }
}

/// A handle only authorizes inspection of its own saved account. Reservations
/// are permanent uncertainties, including after provider acceptance. They never
/// imply a recipient receipt, a retry right or permission to delete anything.
final class ProviderReservations {
  ProviderReservations._(
    this._vault,
    this._profile,
    this._provider,
    this._address,
  ) : _epoch = _provider == 'email' ? _profile.mailTurn : _profile.xmppTurn,
      _owner = _profile.owner!;

  // Digest rows. The enrollment nonce and optional trial marker are separate.
  static const capacity = 1024;
  final VaultStore _vault;
  final _ProviderProfile _profile;
  final Object _epoch;
  final String _owner;
  final String _provider;
  final String _address;

  bool get _current =>
      identical(
        _provider == 'email' ? _profile.mailTurn : _profile.xmppTurn,
        _epoch,
      ) &&
      !_vault._snapshotsClosed &&
      _vault._clearing == null;

  bool currentFor(String mailbox) =>
      _provider == 'email' &&
      _current &&
      mailbox.length <= 254 &&
      mailbox.toLowerCase() == _address;

  bool currentXmpp(String jid, String resource) =>
      _provider == 'xmpp' &&
      _current &&
      jid.length <= 1277 &&
      jid.toLowerCase() == _address &&
      resource == _profile.xmpp?.resource;

  /// Null means the proof could not be established. Even a negative lookup
  /// is never permission to send. Only [claim] can win an attempt.
  Future<bool?> hasClaim(ProviderDescriptor descriptor) async {
    final status = await inspect(descriptor);
    return status == null ? null : status != ProviderClaimState.available;
  }

  /// A confirmed provider handoff remains separate from the direct file
  /// receipt held by the transfer owner. A scoped lookup cannot inherit
  /// evidence from an unscoped submission or another pairing.
  Future<ProviderClaimState?> inspect(
    ProviderDescriptor descriptor, {
    String? scope,
  }) async => switch (await _inspect(descriptor, scope: scope)) {
    ProviderClaimAction.available => ProviderClaimState.available,
    ProviderClaimAction.uncertain => ProviderClaimState.uncertain,
    ProviderClaimAction.accepted => ProviderClaimState.accepted,
    ProviderClaimAction.otherBinding => ProviderClaimState.otherBinding,
    _ => null,
  };

  Future<bool> reserve(
    ProviderDescriptor descriptor,
    Future<void> cancelled, {
    required bool Function() permitted,
  }) async => await claim(descriptor, cancelled, permitted: permitted) != null;

  Future<ProviderClaim?> claim(
    ProviderDescriptor descriptor,
    Future<void> cancelled, {
    required bool Function() permitted,
    String? scope,
  }) async {
    var stopped = false;
    unawaited(
      cancelled.then<void>(
        (_) => stopped = true,
        onError: (Object _) {
          stopped = true;
        },
      ),
    );
    bool allowed() =>
        _current && !stopped && permitted() && !stopped && _current;
    final result = await _inspect(descriptor, scope: scope, allowed: allowed);
    return result == ProviderClaimAction.appendClaim && _current && !stopped
        ? ProviderClaim._(this, descriptor, scope)
        : null;
  }

  Future<ProviderClaimAction?> _inspect(
    ProviderDescriptor descriptor, {
    String? scope,
    bool Function()? allowed,
    bool confirm = false,
  }) async {
    if (!_current ||
        _profile.pending >= 8 ||
        descriptor.providerId != _provider ||
        descriptor.groupId != null ||
        (scope != null &&
            (scope.length != 64 || !_ProviderFiles._id.hasMatch(scope)))) {
      return null;
    }
    _profile.pending++;
    try {
      return await _vault._ordered(() async {
        bool authorized() =>
            _current && (allowed == null || allowed()) && _current;
        if (!authorized()) return null;
        final vault = await _vault._vaultFile();
        final files = _ProviderFiles(
          vault,
          _owner,
          await _vault._readOrCreateVaultKey(),
        );
        final rows = await files.open(_vault.requiredProviderReceipt);
        if (!_current) return null;
        String hash(List<String> values) =>
            hashes.sha256.convert(utf8.encode(jsonEncode(values))).toString();
        // Keep every v1 exact key. The additional stable key stops a re-signed
        // expiry or altered bytes from creating a second handoff to the same
        // account, object and recipient. It never authenticates the new bytes.
        final exact = hash([_address, descriptor.binding]);
        final known = rows.indexOf(exact) > 0;
        final indexed = _ProviderFiles.indexed(rows);
        // A nonempty v1 set has only opaque exact digests. Even one of
        // those might cover a renewed offer. Preserve exact uncertainty
        // and fail closed on other queries, without changing old evidence.
        if (!indexed && rows.length > 1 && (!known || allowed != null)) {
          return null;
        }
        final related = hash([
          'provider-object-v1',
          _address,
          _provider,
          descriptor.transferId,
          descriptor.objectId,
          descriptor.recipientId,
        ]);
        final owner = scope == null
            ? null
            : hash(['provider-owner-v1', exact, scope]);
        final accepted = hash(['provider-accepted-v1', exact]);
        final free = capacity + (indexed ? 2 : 1) - rows.length;
        final action = ProviderCoordinator.claimAction(
          exact: known,
          related: indexed && rows.contains(related),
          accepted: indexed && rows.contains(accepted),
          scoped: scope != null,
          ownerMatches: indexed && owner != null && rows.contains(owner),
          free: free,
          reserve: allowed != null && !confirm,
          confirm: confirm,
        );
        if (allowed == null) return action;
        final additions = switch (action) {
          ProviderClaimAction.appendClaim when !confirm => [
            exact,
            related,
            ?owner,
          ],
          ProviderClaimAction.appendAcceptance when confirm => [accepted],
          _ => null,
        };
        if (additions == null || additions.length > free || !authorized()) {
          return null;
        }
        await files.publish([
          ...rows,
          if (!indexed) _ProviderFiles.objectIndex,
          ...additions,
        ]);
        return authorized() ? action : null;
      });
    } catch (_) {
      return null;
    } finally {
      _profile.pending--;
    }
  }
}

/// A bounded, cumulative encrypted set plus an independently retainable
/// receipt. Every operation runs under the vault's existing ordered writer
/// and profile lock. A readable older main vault cannot roll this set back.
final class _ProviderFiles {
  _ProviderFiles(File vault, this.owner, List<int> key)
    : key = SecretKey(key),
      claims = File('${vault.path}${_ProviderProfile._suffixes.first}'),
      receipt = File('${vault.path}${_ProviderProfile._suffixes.last}');

  final String owner;
  final SecretKey key;
  final File claims;
  final File receipt;
  static final _id = RegExp(r'^[a-f0-9]{64}$');

  // Include this in the same encrypted, flushed write as the first claim.
  // It is intentionally not a 64-digit id. A downgraded v1 trial writer
  // must refuse the file before it can repeat an object with a new expiry.
  static const objectIndex = 'conest.provider.object-index.v2';

  static bool indexed(List rows) => rows.length > 1 && rows[1] == objectIndex;

  List<int> _aad(bool proof) => utf8.encode(
    'conest.provider.claims.v1/$owner/${proof ? "receipt" : "set"}',
  );

  static String _digest(List<String> rows, int count) =>
      hashes.sha256.convert(utf8.encode(rows.take(count).join())).toString();

  Future<void> _put(File target, Object data, {required bool proof}) async {
    final box = await Chacha20.poly1305Aead().encrypt(
      utf8.encode(jsonEncode(data)),
      secretKey: key,
      aad: _aad(proof),
    );
    final temp = File('${target.path}.tmp');
    await VaultStore._writeFlushed(temp, base64Encode(box.concatenation()));
    await VaultStore._atomicReplace(temp, target);
  }

  Future<void> publish(List<String> rows) async {
    await _put(claims, rows, proof: false);
    await _publishReceipt(rows);
  }

  Future<void> _publishReceipt(List<String> rows) =>
      _put(receipt, [rows.length, _digest(rows, rows.length)], proof: true);

  Future<List> _read(File file, {required bool proof}) async {
    final limit = proof ? 512 : 96 * 1024;
    final encoded = await file
        .openRead(0, limit + 1)
        .transform(utf8.decoder)
        .join();
    if (encoded.length > limit) throw const FormatException();
    final box = SecretBox.fromConcatenation(
      base64Decode(encoded),
      nonceLength: 12,
      macLength: 16,
    );
    final data = await Chacha20.poly1305Aead().decrypt(
      box,
      secretKey: key,
      aad: _aad(proof),
    );
    return jsonDecode(utf8.decode(data)) as List;
  }

  /// Check both sides of an interrupted same-directory replacement. A lone
  /// rollback copy may be stale. Missing or corrupt evidence fails closed.
  Future<bool> _versions(
    File file,
    void Function(List) check, {
    required bool proof,
  }) async {
    final old = File('${file.path}.replace-old');
    final temp = File('${file.path}.tmp');
    final rollback = await old.exists();
    final staged = await temp.exists();
    if (rollback) check(await _read(old, proof: proof));
    if (await file.exists()) {
      check(await _read(file, proof: proof));
    } else if (!rollback || !staged) {
      throw const FormatException();
    }
    if (staged) check(await _read(temp, proof: proof));
    return staged;
  }

  Future<List<String>> open(File? retained) async {
    var rows = <String>[];
    final staged = await _versions(claims, (raw) {
      final hasIndex = indexed(raw);
      if (raw.isEmpty ||
          (hasIndex && raw.length < 4) ||
          raw.length > ProviderReservations.capacity + (hasIndex ? 2 : 1) ||
          raw.length < rows.length) {
        throw const FormatException();
      }
      final next = raw.cast<String>();
      final unique = <String>{};
      for (var i = 0; i < next.length; i++) {
        final id = next[i];
        if ((!hasIndex || i != 1) && (id.length != 64 || !_id.hasMatch(id))) {
          throw const FormatException();
        }
        if (!unique.add(id) || (i < rows.length && rows[i] != id)) {
          throw const FormatException();
        }
      }
      rows = next;
    }, proof: false);

    int proofLength(List proof) {
      if (proof.length != 2) throw const FormatException();
      final count = proof[0] as int;
      if (count < 1 ||
          count > rows.length ||
          proof[1] != _digest(rows, count)) {
        throw const FormatException();
      }
      return count;
    }

    var floor = 0;
    final stagedReceipt = await _versions(receipt, (raw) {
      final count = proofLength(raw);
      if (count < floor) throw const FormatException();
      floor = count;
    }, proof: true);
    if (retained != null) {
      if (retained.absolute.path == receipt.absolute.path) {
        throw const FormatException();
      }
      proofLength(await _read(retained, proof: true));
    }
    // Never overwrite the sole newer intent before verifying all evidence.
    for (final file in [if (staged) claims, if (stagedReceipt) receipt]) {
      await VaultStore._atomicReplace(File('${file.path}.tmp'), file);
    }
    if (floor != rows.length) await _publishReceipt(rows);
    return rows;
  }
}
