/// Groups by account (M29): pure rules for device lists pinned in a group.
///
/// Two stores, kept apart on purpose:
/// - [PinnedListStore] holds device lists by content digest. A signed
///   membership record names the digest of the list it admits; nothing here
///   decides whether a record is accepted except that the content behind a
///   digest is fixed.
/// - [DeviceListView] is a local, per group view of the lists seen so far.
///   It depends on what has arrived, so it is used only to decide message
///   events and to build the resolved group the UI and delivery read. It
///   never decides whether a membership record is accepted.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart' as hashes;

import 'account/account_model.dart';
import 'group_account_member.dart';
import 'group_authority_core.dart';
import 'models.dart';
import 'native_ed25519.dart';

String _canonical(Object? value) {
  if (value is Map) {
    final keys = value.keys.map((key) => key as String).toList()..sort();
    return '{${[for (final key in keys) '${jsonEncode(key)}:${_canonical(value[key])}'].join(',')}}';
  }
  if (value is List) return '[${value.map(_canonical).join(',')}]';
  return jsonEncode(value);
}

/// Canonical JSON of [value] (sorted keys), as group records sign it.
String canonicalGroupJson(Object? value) => _canonical(value);

/// The content address of a device list: sha256 of its canonical JSON,
/// signature included.
String deviceListDigest(AccountDeviceList list) =>
    hashes.sha256.convert(utf8.encode(_canonical(list.toJson()))).toString();

String signingKeyHex(String signingKeyBase64) => base64Decode(
  signingKeyBase64,
).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

/// What the device lists seen for one account say about its devices.
///
/// "Compromised" is the fork signal: some list lists a device that another
/// list revokes although the revoking list is not newer than the listing
/// one (an honest chain always revokes with a higher version than any list
/// that still listed the device), or the revoked set reached its cap. Every
/// linked device holds the account key, so a fork means that someone else
/// holds it too; the account then has no effective device (fail closed).
class AccountFacts {
  const AccountFacts._(
    this.listed,
    this.revokeMin,
    this.revoked,
    this.compromised,
  );

  static const AccountFacts empty = AccountFacts._({}, {}, {}, false);

  /// Device -> highest version of a list that lists it.
  final Map<String, int> listed;

  /// Device -> lowest version of a list that revokes it.
  final Map<String, int> revokeMin;
  final Set<String> revoked;
  final bool compromised;

  static bool _violates(Map<String, int> listed, Map<String, int> revokeMin) {
    for (final entry in revokeMin.entries) {
      final listing = listed[entry.key];
      if (listing != null && entry.value <= listing) return true;
    }
    return false;
  }

  /// Local admission also recognizes a saturated list when all its
  /// revocations arrived earlier through other, smaller lists. Keep this
  /// separate from the signed DAG's established import rules.
  AccountFacts _observed(AccountDeviceList list) {
    final combined = withList(list);
    if (combined.compromised || list.revoked.length < maxRevokedDevices) {
      return combined;
    }
    return AccountFacts._(
      combined.listed,
      combined.revokeMin,
      combined.revoked,
      true,
    );
  }

  AccountFacts withList(AccountDeviceList list) {
    var changed = false;
    final nextListed = Map<String, int>.of(listed);
    final nextRevokeMin = Map<String, int>.of(revokeMin);
    final nextRevoked = Set<String>.of(revoked);
    for (final device in list.devices) {
      final known = nextListed[device.deviceId];
      if (known == null || known < list.version) {
        nextListed[device.deviceId] = list.version;
        changed = true;
      }
    }
    for (final id in list.revoked.keys) {
      final known = nextRevokeMin[id];
      if (known == null || known > list.version) {
        nextRevokeMin[id] = list.version;
        changed = true;
      }
      if (nextRevoked.add(id)) changed = true;
    }
    if (!changed) return this;
    return AccountFacts._(
      nextListed,
      nextRevokeMin,
      nextRevoked,
      compromised ||
          list.revoked.length >= maxRevokedDevices ||
          _violates(nextListed, nextRevokeMin),
    );
  }

  AccountFacts merge(AccountFacts other) {
    if (identical(this, other) || other == empty) return this;
    if (this == empty) return other;
    final nextListed = Map<String, int>.of(listed);
    for (final entry in other.listed.entries) {
      final known = nextListed[entry.key];
      if (known == null || known < entry.value) {
        nextListed[entry.key] = entry.value;
      }
    }
    final nextRevokeMin = Map<String, int>.of(revokeMin);
    for (final entry in other.revokeMin.entries) {
      final known = nextRevokeMin[entry.key];
      if (known == null || known > entry.value) {
        nextRevokeMin[entry.key] = entry.value;
      }
    }
    return AccountFacts._(
      nextListed,
      nextRevokeMin,
      {...revoked, ...other.revoked},
      compromised || other.compromised || _violates(nextListed, nextRevokeMin),
    );
  }
}

/// Lists by content digest. A list becomes *pinned* when an accepted
/// membership record names its digest; pinned lists are kept unconditionally:
/// a local byte cap must never be the reason a signed record cannot be
/// rebuilt or accepted (it would split this member off). The cap evicts only
/// lists no accepted record pins (offered but never used), oldest first.
class PinnedListStore {
  PinnedListStore();

  final _lists = <String, AccountDeviceList>{};
  final _sizes = <String, int>{};
  final _pinned = <String>{};
  final _saved = <String>{};
  final _verified = <String>{};
  int _bytes = 0;

  /// Bounds what unpinned lists may take (pinned ones are exempt).
  static const int defaultMaxUnpinnedBytes = 1024 * 1024;

  int get bytes => _bytes;
  int get length => _lists.length;
  Iterable<String> get digests => _lists.keys;
  Set<String> get pinnedDigests => Set.unmodifiable(_pinned);
  bool isPinned(String digest) => _pinned.contains(digest);

  AccountDeviceList? get(String digest) => _lists[digest];

  /// The list the signed account entry names. Never infer an approval
  /// from the first or most recent list that happened to arrive.
  AccountDeviceList? pinnedListFor(GroupAccountMember entry) {
    final list = _lists[entry.listDigest];
    if (list == null ||
        list.accountId != entry.accountId ||
        list.version != entry.listVersion ||
        !isPinned(entry.listDigest)) {
      return null;
    }
    return list;
  }

  /// Stores [list] and returns its digest. Never refuses.
  String put(AccountDeviceList list) {
    final digest = deviceListDigest(list);
    if (!_lists.containsKey(digest)) {
      final size = jsonEncode(list.toJson()).length;
      _lists[digest] = list;
      _sizes[digest] = size;
      _bytes += size;
    }
    return digest;
  }

  /// Keeps the list at [digest] for good: an accepted record pins it.
  void markPinned(String digest) {
    if (_lists.containsKey(digest)) _pinned.add(digest);
  }

  /// Whether the list at [digest] is in the last vault save.
  bool isSaved(String digest) => _saved.contains(digest);

  /// Notes that the vault now holds the lists at [digests] (call it after a
  /// save that included them).
  void markSaved(Iterable<String> digests) {
    for (final digest in digests) {
      if (_lists.containsKey(digest)) _saved.add(digest);
    }
  }

  /// Whether the list at [digest] was checked against [accountKeyBase64].
  bool isVerified(String digest, String accountKeyBase64) =>
      _verified.contains('$digest|$accountKeyBase64');

  void markVerified(String digest, String accountKeyBase64) {
    if (_verified.length > 4096) _verified.clear();
    _verified.add('$digest|$accountKeyBase64');
  }

  /// Drops unpinned lists, oldest first, until they fit
  /// [maxUnpinnedBytes]. Pinned lists are never touched.
  int evictUnpinned({int maxUnpinnedBytes = defaultMaxUnpinnedBytes}) {
    var unpinned = 0;
    for (final entry in _sizes.entries) {
      if (!_pinned.contains(entry.key)) unpinned += entry.value;
    }
    var dropped = 0;
    for (final digest in _lists.keys.toList()) {
      if (unpinned <= maxUnpinnedBytes) break;
      if (_pinned.contains(digest)) continue;
      unpinned -= _sizes[digest]!;
      _bytes -= _sizes[digest]!;
      _lists.remove(digest);
      _sizes.remove(digest);
      _saved.remove(digest);
      dropped++;
    }
    return dropped;
  }

  void clear() {
    _lists.clear();
    _sizes.clear();
    _pinned.clear();
    _saved.clear();
    _verified.clear();
    _bytes = 0;
  }

  List<Map<String, Object?>> toJson() => [
    for (final entry in _lists.entries)
      {
        'list': entry.value.toJson(),
        if (_pinned.contains(entry.key)) 'pinned': true,
      },
  ];

  static PinnedListStore fromJson(Object? json) {
    final store = PinnedListStore();
    if (json is List) {
      for (final raw in json) {
        if (raw is! Map) continue;
        final list = AccountDeviceList.fromJson(raw['list']);
        if (list == null) continue;
        final digest = store.put(list);
        if (raw['pinned'] == true) store.markPinned(digest);
      }
      // What was loaded is what the vault holds.
      store.markSaved(store.digests.toList());
    }
    return store;
  }
}

/// A sibling's statement of the last event of a revoked device that still
/// counts. Used only for devices no signed record ever projected; for the
/// others the record that removed the device carries the checkpoint.
class AccountCutoff {
  const AccountCutoff({
    required this.groupId,
    required this.accountId,
    required this.deviceId,
    required this.sequence,
    required this.eventId,
    required this.signerDeviceId,
    required this.signatureBase64,
  });

  final String groupId;
  final String accountId;
  final String deviceId;
  final int sequence;
  final String eventId;
  final String signerDeviceId;
  final String signatureBase64;

  static Map<String, Object?> _fields({
    required String groupId,
    required String accountId,
    required String deviceId,
    required int sequence,
    required String eventId,
    required String signerDeviceId,
  }) => {
    'groupId': groupId,
    'accountId': accountId,
    'deviceId': deviceId,
    'sequence': sequence,
    'eventId': eventId,
    'signerDeviceId': signerDeviceId,
  };

  List<int> get signingBytes => utf8.encode(
    'conest.group-device-cutoff.v1\n${_canonical(_fields(groupId: groupId, accountId: accountId, deviceId: deviceId, sequence: sequence, eventId: eventId, signerDeviceId: signerDeviceId))}',
  );

  static Future<AccountCutoff> sign({
    required String groupId,
    required String accountId,
    required String deviceId,
    required int sequence,
    required String eventId,
    required String signerDeviceId,
    required String signerPublicKeyBase64,
    required String signerPrivateKeyBase64,
  }) async {
    final draft = AccountCutoff(
      groupId: groupId,
      accountId: accountId,
      deviceId: deviceId,
      sequence: sequence,
      eventId: eventId,
      signerDeviceId: signerDeviceId,
      signatureBase64: '',
    );
    return AccountCutoff(
      groupId: groupId,
      accountId: accountId,
      deviceId: deviceId,
      sequence: sequence,
      eventId: eventId,
      signerDeviceId: signerDeviceId,
      signatureBase64: await signEd25519(
        draft.signingBytes,
        publicKeyBase64: signerPublicKeyBase64,
        privateKeyBase64: signerPrivateKeyBase64,
      ),
    );
  }

  Map<String, Object?> toJson() => {
    ..._fields(
      groupId: groupId,
      accountId: accountId,
      deviceId: deviceId,
      sequence: sequence,
      eventId: eventId,
      signerDeviceId: signerDeviceId,
    ),
    'signature': signatureBase64,
  };

  static AccountCutoff? fromJson(Object? json) {
    if (json is! Map) return null;
    String? text(String key) {
      final value = json[key];
      return value is String && value.isNotEmpty && value.length <= 128
          ? value
          : null;
    }

    final sequence = json['sequence'];
    final signature = json['signature'];
    final groupId = text('groupId');
    final accountId = text('accountId');
    final deviceId = text('deviceId');
    final eventId = text('eventId');
    final signer = text('signerDeviceId');
    if (groupId == null ||
        accountId == null ||
        deviceId == null ||
        eventId == null ||
        signer == null ||
        sequence is! int ||
        sequence < 1 ||
        signature is! String ||
        signature.length > 128) {
      return null;
    }
    return AccountCutoff(
      groupId: groupId,
      accountId: accountId,
      deviceId: deviceId,
      sequence: sequence,
      eventId: eventId,
      signerDeviceId: signer,
      signatureBase64: signature,
    );
  }
}

/// A device that is effective for an account: its certificate.
typedef EffectiveDevice = DeviceCert;

/// The device lists a device has seen for the accounts in one group, as a
/// deterministic function of the *set* of verified lists: highest version
/// is current (ties by smaller digest), revocations are unions. Arrival
/// order cannot change the outcome.
class DeviceListView {
  DeviceListView({required this.groupId});

  final String groupId;
  final _accounts = <String, _AccountState>{};

  /// Bumped whenever the view changes; authorization re-checks it after an
  /// await (a revocation may land while a signature is verified).
  int epoch = 0;

  /// Most accounts kept per group (the group itself allows 16).
  static const int maxAccounts = maxGroupAccounts;
  static const int maxCutoffsPerAccount = 64;

  _AccountState _state(String accountId) =>
      _accounts[accountId] ??= _AccountState();

  Iterable<String> get accountIds => _accounts.keys;

  /// Offers a list whose signature the caller already checked against the
  /// key the group's signed record holds for the account. Returns whether
  /// the view changed.
  bool offerVerified(AccountDeviceList list, {required String accountKey}) {
    if (!_accounts.containsKey(list.accountId) &&
        _accounts.length >= maxAccounts) {
      return false;
    }
    var state = _state(list.accountId);
    if (state.key != null && state.key != accountKey) {
      // The group admitted another key under this id: nothing carries over.
      _accounts[list.accountId] = state = _AccountState();
    }
    state.key = accountKey;
    if (identical(state.current, list)) return false;
    for (final cert in list.devices) {
      if (state.certs.length < 256 || state.certs.containsKey(cert.deviceId)) {
        state.certs.putIfAbsent(cert.deviceId, () => cert);
      }
    }
    var changed = false;
    final facts = state.facts._observed(list);
    if (!identical(facts, state.facts)) {
      state.facts = facts;
      state.checkedPin = null;
      changed = true;
    }
    final current = state.current;
    if (current == null ||
        list.version > current.version ||
        (list.version == current.version &&
            deviceListDigest(list).compareTo(deviceListDigest(current)) < 0)) {
      state.current = list;
      changed = true;
    }
    if (changed) {
      state.cutoffs.removeWhere(
        (_, cutoff) => !state.canVouch(cutoff.signerDeviceId),
      );
      epoch++;
    }
    return changed;
  }

  /// Revocations pinned by the signed DAG count whether or not this view
  /// saw the list. Feeds the same facts.
  bool absorbPinned(AccountDeviceList list, {required String accountKey}) =>
      offerVerified(list, accountKey: accountKey);

  /// The certificate of [deviceId] in any verified list seen (also a revoked
  /// device's, so its old events can still be checked up to its cutoff).
  DeviceCert? certFor(String accountId, String deviceId, {String? accountKey}) {
    final state = _accounts[accountId];
    if (state == null || (accountKey != null && state.key != accountKey)) {
      return null;
    }
    return state.certs[deviceId];
  }

  /// Whether a list checked against [entry]'s key has been seen.
  bool knows(GroupAccountMember entry) {
    final state = _accounts[entry.accountId];
    return state != null &&
        state.key == entry.accountKeyBase64 &&
        state.current != null;
  }

  /// A local writer must not pin a replacement identity or forget a
  /// revocation that arrived in another verified list. These checks are
  /// deliberately separate from signed-record import, which sees only
  /// evidence in the DAG and must not depend on local arrival order.
  bool canPinCurrent(GroupAccountMember entry, PinnedListStore pins) {
    final state = _accounts[entry.accountId];
    final current = state?.current;
    final pinned = pins.pinnedListFor(entry);
    if (state == null ||
        state.key != entry.accountKeyBase64 ||
        current == null ||
        pinned == null ||
        current.version < pinned.version ||
        (current.version == pinned.version &&
            !identical(current, pinned) &&
            deviceListDigest(current) != entry.listDigest) ||
        state.compromisedWith(pinned) ||
        !state.facts.revoked.every(current.revoked.containsKey) ||
        !pinned.revoked.keys.every(current.revoked.containsKey)) {
      return false;
    }
    for (final cert in current.devices) {
      final old = pinned.deviceFor(cert.deviceId);
      if (!matchesGroupDevicePin(cert, state.certs[cert.deviceId]) ||
          (old != null && !matchesGroupDevicePin(cert, old))) {
        return false;
      }
    }
    return true;
  }

  /// The facts about the account [entry] admits: none when the lists seen
  /// were checked against another key than the signed record holds.
  AccountFacts factsFor(GroupAccountMember entry) {
    final state = _accounts[entry.accountId];
    return state == null || state.key != entry.accountKeyBase64
        ? AccountFacts.empty
        : state.facts;
  }

  AccountDeviceList? current(String accountId) => _accounts[accountId]?.current;
  AccountFacts facts(String accountId) =>
      _accounts[accountId]?.facts ?? AccountFacts.empty;
  Set<String> revoked(String accountId) => facts(accountId).revoked;
  bool compromised(String accountId) => facts(accountId).compromised;

  /// A signed head can move before its verified list reaches this local
  /// view. Combine their fork evidence without changing either source.
  bool compromisedWith(GroupAccountMember entry, PinnedListStore pins) {
    final state = _accounts[entry.accountId];
    return state != null &&
        state.key == entry.accountKeyBase64 &&
        state.compromisedWith(pins.pinnedListFor(entry));
  }

  /// The certificates that are effective for [entry] now. Presence comes
  /// from the newest list. An identity already pinned or seen cannot be
  /// replaced by a later certificate with different keys.
  List<DeviceCert> effectiveCerts(
    GroupAccountMember entry, {
    required bool confirmNewDevices,
    PinnedListStore? pins,
  }) => _admission(entry, confirmNewDevices, pins).effective;

  List<DeviceCert> pendingCerts(
    GroupAccountMember entry, {
    PinnedListStore? pins,
  }) => _admission(entry, true, pins).pending;

  ({List<DeviceCert> effective, List<DeviceCert> pending, bool compromised})
  _admission(GroupAccountMember entry, bool confirm, PinnedListStore? pins) {
    final state = _accounts[entry.accountId];
    final local = state?.current;
    if (local == null || state!.key != entry.accountKeyBase64) {
      return (effective: const [], pending: const [], compromised: false);
    }
    final pinned = pins?.pinnedListFor(entry);
    final stale = pinned != null && pinned.version > local.version;
    final list = stale ? pinned : local;
    final compromised = state.compromisedWith(pinned);
    var listed = 0;
    var revoked = 0;
    var excluded = 0;
    var approved = 0;
    var known = 0;
    var matching = 0;
    DeviceCert? prior(String id) => pinned?.deviceFor(id) ?? state.certs[id];
    for (final (i, cert) in list.devices.indexed) {
      if (cert.accountId != entry.accountId) continue;
      final id = cert.deviceId;
      final bit = 1 << i;
      listed |= bit;
      if (state.facts.revoked.contains(id) ||
          (pinned?.revoked.containsKey(id) ?? false)) {
        revoked |= bit;
      }
      if (entry.excludedDeviceIds.contains(id)) excluded |= bit;
      if (confirm) {
        if (entry.approvedDeviceIds.contains(id)) approved |= bit;
      } else {
        final pin = prior(id);
        if (pin == null) continue;
        known |= bit;
        if (matchesGroupDevicePin(cert, pin)) matching |= bit;
      }
    }
    final admission = GroupAuthorityCore.deviceAdmission(
      listed: listed,
      revoked: revoked,
      excluded: excluded,
      approved: approved,
      known: known,
      matching: matching,
      confirm: confirm,
      compromised: compromised,
    );
    final effective = <DeviceCert>[];
    final pending = <DeviceCert>[];
    for (final (i, cert) in list.devices.indexed) {
      final bit = 1 << i;
      if (admission.current & bit != 0) effective.add(cert);
      if (admission.retained & bit != 0) effective.add(prior(cert.deviceId)!);
      // A review is bound to the exact live list. Do not offer a stale
      // review while the local view still trails the signed membership.
      if (!stale && admission.pending & bit != 0) pending.add(cert);
    }
    return (effective: effective, pending: pending, compromised: compromised);
  }

  /// Verifies and merges a cutoff for a revoked device. The signer must be a
  /// non-revoked device in the account's current list. The provisional
  /// value is the minimum over such cutoffs (a DAG checkpoint replaces it).
  Future<bool> offerCutoff(AccountCutoff cutoff) async {
    if (cutoff.groupId != groupId) return false;
    final state = _accounts[cutoff.accountId];
    final list = state?.current;
    if (list == null ||
        !state!.facts.revoked.contains(cutoff.deviceId) ||
        !state.canVouch(cutoff.signerDeviceId)) {
      return false;
    }
    final signer = list.deviceFor(cutoff.signerDeviceId);
    if (signer == null ||
        !await verifyEd25519Signature(
          publicKey: base64Decode(signer.signingKeyBase64),
          message: cutoff.signingBytes,
          signature: base64Decode(cutoff.signatureBase64),
        ) ||
        !identical(state, _accounts[cutoff.accountId]) ||
        !identical(list, state.current) ||
        !state.canVouch(cutoff.signerDeviceId)) {
      return false;
    }
    final known = state.cutoffs[cutoff.deviceId];
    if (known != null &&
        (known.sequence < cutoff.sequence ||
            (known.sequence == cutoff.sequence &&
                known.eventId.compareTo(cutoff.eventId) <= 0))) {
      return false;
    }
    if (known == null && state.cutoffs.length >= maxCutoffsPerAccount) {
      return false;
    }
    state.cutoffs[cutoff.deviceId] = cutoff;
    epoch++;
    return true;
  }

  AccountCutoff? cutoffFor(String accountId, String deviceId) =>
      _accounts[accountId]?.cutoffs[deviceId];

  Iterable<AccountCutoff> get allCutoffs sync* {
    for (final state in _accounts.values) {
      yield* state.cutoffs.values;
    }
  }

  void clear() {
    _accounts.clear();
    epoch++;
  }
}

class _AccountState {
  String? key;
  final certs = <String, DeviceCert>{};
  AccountDeviceList? current;
  AccountFacts facts = AccountFacts.empty;
  final cutoffs = <String, AccountCutoff>{};

  // One cached union per account. A new fact set clears the check and
  // switching pinned lists recomputes it, including on historical reads.
  AccountDeviceList? checkedPin;
  bool _forked = false;

  bool compromisedWith(AccountDeviceList? pin) {
    if (facts.compromised) return true;
    if (pin == null || identical(pin, current)) return false;
    if (!identical(pin, checkedPin)) {
      _forked =
          pin.revoked.length >= maxRevokedDevices ||
          pin.devices.any((cert) {
            final version = facts.revokeMin[cert.deviceId];
            return version != null && version <= pin.version;
          }) ||
          pin.revoked.keys.any((id) {
            final version = facts.listed[id];
            return version != null && version >= pin.version;
          });
      checkedPin = pin;
    }
    return _forked;
  }

  bool canVouch(String deviceId) {
    final cert = current?.deviceFor(deviceId);
    return cert != null &&
        !facts.compromised &&
        !facts.revoked.contains(deviceId) &&
        matchesGroupDevicePin(cert, certs[deviceId]);
  }
}

/// Same identity fields as membership validation. Names and link times
/// may change without replacing the device that was approved.
bool matchesGroupDevicePin(DeviceCert current, DeviceCert? pinned) =>
    identical(current, pinned) ||
    pinned != null &&
    current.deviceId == pinned.deviceId &&
    current.accountId == pinned.accountId &&
    current.signingKeyBase64 == pinned.signingKeyBase64 &&
    current.encryptionKeyBase64 == pinned.encryptionKeyBase64 &&
    (current.irohEndpointId ?? signingKeyHex(current.signingKeyBase64)) ==
        (pinned.irohEndpointId ?? signingKeyHex(pinned.signingKeyBase64));

/// The group profile of a device as its certificate vouches for it; routes
/// and capabilities come from [announced] when its keys are the certificate's.
/// Null when the certificate's Iroh endpoint is not the hex of its signing key
/// (a membership profile must pin both).
GroupMemberProfile? profileFromCert(
  DeviceCert cert, {
  GroupMemberProfile? announced,
}) {
  final signingKey = cert.signingKeyBase64;
  final iroh = cert.irohEndpointId ?? signingKeyHex(signingKey);
  if (iroh != signingKeyHex(signingKey)) return null;
  final base =
      announced != null &&
          announced.accountId == cert.accountId &&
          announced.deviceId == cert.deviceId &&
          announced.publicKeyBase64 == cert.encryptionKeyBase64 &&
          announced.signingPublicKeyBase64 == signingKey
      ? announced
      : null;
  return GroupMemberProfile(
    accountId: cert.accountId,
    deviceId: cert.deviceId,
    displayName: base?.displayName ?? cert.name,
    bio: base?.bio ?? '',
    relayCapable: base?.relayCapable ?? true,
    publicKeyBase64: cert.encryptionKeyBase64,
    signingPublicKeyBase64: signingKey,
    irohEndpointId: iroh,
    routeHints: base?.routeHints ?? const [],
    capabilities: base?.capabilities ?? const [],
    featureCapabilities: base?.featureCapabilities ?? const [],
    featureCapabilityVersion: base?.featureCapabilityVersion ?? 0,
    carrierAddresses: base?.carrierAddresses ?? const {},
    carrierAddressesKnown: base?.carrierAddressesKnown ?? false,
  );
}

/// A group with the devices of its member accounts resolved.
class GroupResolution {
  const GroupResolution({
    required this.group,
    required this.unverifiedDeviceIds,
    required this.pendingDeviceIds,
    required this.compromisedAccountIds,
    this.unverifiedAccountIds = const [],
    this.membershipConflict = false,
  });

  /// Accounts whose id is one this device knows with another account key (a
  /// contact's). Shown as unverified, never merged with the contact.
  final List<String> unverifiedAccountIds;

  final GroupRecord group;

  /// Certificates ignored because their device id belongs to another
  /// identity this device knows.
  final List<String> unverifiedDeviceIds;

  /// Devices waiting for approval (confirm mode).
  final List<String> pendingDeviceIds;

  /// Accounts that have no effective device here (fork detected).
  final List<String> compromisedAccountIds;

  /// Competing signed group updates. Independent of a conflict between
  /// the device lists of a single member account.
  final bool membershipConflict;

  GroupResolution withMembershipConflict(bool value) =>
      membershipConflict == value
      ? this
      : GroupResolution(
          group: group,
          unverifiedDeviceIds: unverifiedDeviceIds,
          pendingDeviceIds: pendingDeviceIds,
          compromisedAccountIds: compromisedAccountIds,
          unverifiedAccountIds: unverifiedAccountIds,
          membershipConflict: value,
        );
}

/// Builds the group this device acts on: the signed record plus the effective
/// devices of its member accounts that the record does not project, minus
/// projected devices that are no longer effective (revoked, unlisted,
/// compromised). Pure given its inputs; never read by record validation.
///
/// [conflictsWithKnownIdentity] tells whether a device id belongs to an
/// identity this device already knows with other keys (a contact, itself):
/// such a certificate is ignored, never merged.
GroupResolution resolveGroup(
  GroupRecord signed,
  DeviceListView view, {
  PinnedListStore? pinnedLists,
  bool Function(String deviceId, DeviceCert cert)? conflictsWithKnownIdentity,
  bool Function(GroupAccountMember entry)? accountKeyConflicts,
  Map<String, GroupMemberProfile> announces = const {},
}) {
  if (signed.memberAccounts.isEmpty) {
    return GroupResolution(
      group:
          signed.siblingProfiles.isEmpty && signed.suppressedDeviceIds.isEmpty
          ? signed
          : signed.copyWith(
              siblingProfiles: const [],
              suppressedDeviceIds: const [],
            ),
      unverifiedDeviceIds: const [],
      pendingDeviceIds: const [],
      compromisedAccountIds: const [],
    );
  }
  final projected = signed.memberDeviceIds.toSet();
  // A device's own announcement brings its routes and capabilities to the
  // profile the record projects, when its keys are the record's.
  var profiles = signed.memberProfiles;
  if (announces.isNotEmpty) {
    profiles = [
      for (final profile in signed.memberProfiles)
        if (announces[profile.deviceId] case final announced?
            when announced.accountId == profile.accountId &&
                announced.publicKeyBase64 == profile.publicKeyBase64 &&
                announced.signingPublicKeyBase64 ==
                    profile.signingPublicKeyBase64 &&
                announced.irohEndpointId == profile.irohEndpointId &&
                signed.memberAccounts.any(
                  (entry) => entry.accountId == profile.accountId,
                ))
          announced
        else
          profile,
    ];
  }
  final unverifiedAccounts = [
    for (final entry in signed.memberAccounts)
      if (accountKeyConflicts?.call(entry) ?? false) entry.accountId,
  ];
  final siblings = <GroupMemberProfile>[];
  final suppressed = <String>[];
  final unverified = <String>[];
  final pending = <String>[];
  final compromised = <String>[];
  // A device id belongs to the member whose signed projection names it;
  // else to the first account (the record's order is the order of admission)
  // whose list holds it. A later claimant is ignored, never the rightful one.
  final claimed = <String, String>{
    for (final profile in signed.memberProfiles)
      profile.deviceId: profile.accountId,
  };
  for (final entry in signed.memberAccounts) {
    // Nothing known about this account yet: the signed projection stands.
    if (!view.knows(entry)) continue;
    final admission = view._admission(
      entry,
      signed.confirmNewDevices,
      pinnedLists,
    );
    if (admission.compromised) compromised.add(entry.accountId);
    final effective = admission.effective;
    final effectiveIds = {for (final cert in effective) cert.deviceId};
    // Projected devices of this account that stopped being effective.
    for (final profile in signed.memberProfiles) {
      if (profile.accountId == entry.accountId &&
          !effectiveIds.contains(profile.deviceId)) {
        suppressed.add(profile.deviceId);
      }
    }
    Map<String, DeviceCert>? pins;
    for (final cert in effective) {
      final owner = claimed[cert.deviceId];
      if (owner != null && owner != entry.accountId) continue;
      claimed[cert.deviceId] = entry.accountId;
      if (projected.contains(cert.deviceId)) continue;
      if (signed.confirmNewDevices) {
        pins ??= {
          for (final pin
              in pinnedLists?.pinnedListFor(entry)?.devices ??
                  const <DeviceCert>[])
            pin.deviceId: pin,
        };
        if (!matchesGroupDevicePin(cert, pins[cert.deviceId])) {
          unverified.add(cert.deviceId);
          continue;
        }
      }
      if (conflictsWithKnownIdentity?.call(cert.deviceId, cert) ?? false) {
        unverified.add(cert.deviceId);
        continue;
      }
      final profile = profileFromCert(
        cert,
        announced: announces[cert.deviceId],
      );
      if (profile == null) {
        unverified.add(cert.deviceId);
        continue;
      }
      siblings.add(profile);
    }
    if (signed.confirmNewDevices) {
      for (final cert in admission.pending) {
        if (!projected.contains(cert.deviceId)) pending.add(cert.deviceId);
      }
    }
  }
  return GroupResolution(
    group: signed.copyWith(
      memberProfiles: profiles,
      siblingProfiles: siblings,
      suppressedDeviceIds: suppressed,
    ),
    unverifiedDeviceIds: unverified,
    pendingDeviceIds: pending,
    compromisedAccountIds: compromised,
    unverifiedAccountIds: unverifiedAccounts,
  );
}

/// Only original recipients still active in this account can pass the text
/// on. Prefer a confirmed copy during the grace period. A late joiner has
/// no live offer, even when it happens to have the strongest route today.
List<String> groupAccountGateways(
  GroupRecord group,
  String accountId,
  Map<String, DeliveryState> states,
) {
  final devices = <String>[];
  var receipts = 0;
  for (final id in group.activeMemberDeviceIds) {
    final state = states[id];
    if (state == null || group.memberProfileFor(id)?.accountId != accountId) {
      continue;
    }
    devices.add(id);
    receipts |= GroupAuthorityCore.deliveryBit(state);
  }
  if (devices.isEmpty) return devices;
  final eligible = GroupAuthorityCore.accountDelivery(receipts).gateways;
  if (receipts == eligible) return devices;
  devices.removeWhere(
    (id) => eligible & GroupAuthorityCore.deliveryBit(states[id]) == 0,
  );
  return devices;
}

/// Folds the delivery states of a member account's devices into one: the
/// furthest any of them got. The account is delivered when any device has the
/// message, read when any device has read it. Device-only members and groups
/// without accounts are returned as they are.
Map<String, DeliveryState> foldAccountDeliveryStates(
  GroupRecord? group,
  Map<String, DeliveryState> states,
) {
  if (group == null || group.memberAccounts.isEmpty) return states;
  final accounts = {for (final entry in group.memberAccounts) entry.accountId};
  // Match memberProfileFor's preference for signed profiles, without
  // scanning the whole group for each recipient in the bubble.
  final accountByDevice = {
    for (final profile in group.siblingProfiles)
      profile.deviceId: profile.accountId,
    for (final profile in group.memberProfiles)
      profile.deviceId: profile.accountId,
  };
  final result = <String, DeliveryState>{};
  final byAccount = <String, int>{};
  for (final entry in states.entries) {
    final accountId = accountByDevice[entry.key];
    if (accountId == null || !accounts.contains(accountId)) {
      result[entry.key] = entry.value;
      continue;
    }
    byAccount[accountId] =
        (byAccount[accountId] ?? 0) |
        GroupAuthorityCore.deliveryBit(entry.value);
  }
  for (final entry in byAccount.entries) {
    result['account:${entry.key}'] = GroupAuthorityCore.accountDelivery(
      entry.value,
    ).best!;
  }
  return result;
}

/// Whether some device of the member account that [deviceId] belongs to has
/// read the message ([states] are its per device states).
bool accountHasRead(
  GroupRecord group,
  String deviceId,
  Map<String, DeliveryState> states,
) {
  if (group.memberAccounts.isEmpty) return false;
  final accountId = group.memberProfileFor(deviceId)?.accountId;
  if (accountId == null ||
      !group.memberAccounts.any((entry) => entry.accountId == accountId)) {
    return false;
  }
  for (final entry in states.entries) {
    if (entry.value == DeliveryState.read &&
        group.memberProfileFor(entry.key)?.accountId == accountId) {
      return true;
    }
  }
  return false;
}
