import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import '../models.dart' show AttachmentDescriptor, PeerEndpoint;
import 'file_providers/provider_coordinator.dart';
import 'file_providers/provider_digest.dart';

/// What a sender tells the receiver after leaving a file's encrypted blocks
/// on relays as blobs (`attachment_blobs`): the relays (by route key, the
/// receiver uses only relays it has configured itself), and per block the
/// SHA-256 of the encrypted block (its name on the relay) and of its
/// plaintext (what the block check wants). [readSecret] is what the relays
/// want to see before they serve a blob; only the receiver learns it (this
/// announcement is end-to-end encrypted), so a hash alone reads nothing.
class BlobAnnouncement {
  const BlobAnnouncement({
    required this.attachmentId,
    required this.relays,
    required this.blobHashes,
    required this.plainHashes,
    required this.readSecret,
    this.relayExpiryMs = const {},
  });

  final String attachmentId;
  final List<String> relays;
  final List<String> blobHashes;
  final List<Uint8List> plainHashes;
  final String readSecret;

  /// Earliest signed PUT expiry among the blocks at each relay. Older
  /// offers carry no deadline. Expiry can only remove a candidate.
  final Map<String, int> relayExpiryMs;

  bool expired(String route, int nowMs) =>
      relayExpiryMs[route] != null && relayExpiryMs[route]! <= nowMs;

  /// Apply the provider's hard request limit to a single relay lease. A
  /// deadline may narrow that window but can never prolong a pending GET.
  int? readTimeoutMs(String route, int sealedBytes, int nowMs) {
    final expiry = relayExpiryMs[route];
    if (expiry != null && expiry <= nowMs) return null;
    return ProviderCoordinator.plan(
      sealedBytes: sealedBytes,
      remainingMs: expiry == null ? 60000 : min(60000, expiry - nowMs),
    )?.timeoutMs;
  }

  /// Only for a locally saved outbound spool. Received announcements,
  /// including legacy peers using a random secret, never prove ownership.
  bool matchesSavedUpload(
    AttachmentDescriptor descriptor, {
    required int blockBytes,
  }) {
    if (attachmentId != descriptor.id ||
        descriptor.protocolVersion != 2 ||
        descriptor.chunkHashes.isNotEmpty ||
        descriptor.sizeBytes <= 0 ||
        blockBytes <= 0 ||
        descriptor.chunkSize != blockBytes ||
        descriptor.chunkCount != blobHashes.length ||
        (descriptor.sizeBytes - 1) ~/ blockBytes + 1 != blobHashes.length ||
        descriptor.encryptionKeyBase64.length > 64) {
      return false;
    }
    try {
      final key = base64Decode(descriptor.encryptionKeyBase64);
      return key.length == 32 &&
          readSecret == deriveReadSecret(key, attachmentId);
    } on FormatException {
      return false;
    }
  }

  /// Route keys exclude hidden addresses. A vault-only tag lets a
  /// restarted transfer recognize the original path without storing it
  /// in a transfer record, diagnostic or recipient announcement.
  String _pathTag(PeerEndpoint relay, String pin) {
    final fields = jsonEncode([
      'conest-relay-file-path-v1',
      attachmentId,
      relay.routeKey,
      pin,
      relay.path,
    ]);
    final mac = crypto.Hmac(crypto.sha256, utf8.encode(readSecret));
    return base64Url.encode(mac.convert(utf8.encode(fields)).bytes);
  }

  Map<String, dynamic> localBindings(Map<PeerEndpoint, String> endpoints) {
    final pins = <String, String>{};
    final paths = <String, String>{};
    for (final entry in endpoints.entries) {
      final relay = entry.key;
      final route = relay.routeKey;
      if (!relays.contains(route) || entry.value.isEmpty) continue;
      pins[route] = entry.value;
      if (relay.path != null) paths[route] = _pathTag(relay, entry.value);
    }
    return {'pins': pins, if (paths.isNotEmpty) 'localPathTags': paths};
  }

  // A replaced replica can still be in use by the reader. Retain only
  // its local ownership commitment until terminal cleanup. No extra
  // grants, paths or hashes are transmitted or stored for this purpose.
  String _cleanupTag(String peer, PeerEndpoint relay, String pin, int expiry) {
    final mac = crypto.Hmac(crypto.sha256, utf8.encode(readSecret));
    final fields = jsonEncode([
      'conest-relay-file-cleanup-v1',
      attachmentId,
      peer,
      relay.routeKey,
      pin,
      relay.path,
      expiry,
      blobHashes,
    ]);
    return base64Url.encode(mac.convert(utf8.encode(fields)).bytes);
  }

  Map<String, dynamic> replacedCopies(
    RelayUploadResume? resume,
    Map<PeerEndpoint, String> destinations,
    int nowMs,
    bool Function(String route) authorized,
  ) {
    if (resume == null) return const {};
    final previous = resume.previous;
    if (previous.announcement?.sameObjects(this) != true) return const {};
    final pins = {
      for (final entry in destinations.entries)
        if (relays.contains(entry.key.routeKey)) entry.value,
    };
    final proofs = <String, dynamic>{};
    for (final route in previous.uploads.keys) {
      if (proofs.length == maxRelays) break;
      final binding = previous.relays[route];
      final expiry = previous.expiryOf(route);
      if (binding == null ||
          relays.contains(route) ||
          pins.contains(binding.key) ||
          expiry == null ||
          expiry <= nowMs ||
          !authorized(route) ||
          (!previous._cleanupOnly.contains(route) &&
              !resume.canProbe(binding.endpoint, binding.key, nowMs))) {
        continue;
      }
      pins.add(binding.key);
      proofs[route] = {
        'until': expiry,
        'tag': _cleanupTag(
          previous.peerDeviceId,
          binding.endpoint,
          binding.key,
          expiry,
        ),
      };
    }
    return {if (proofs.isNotEmpty) 'replacedCopies': proofs};
  }

  /// Only for a locally owned, detached upload record. No restored route
  /// is part of the current announcement or eligible for reads or resume.
  void restoreReplacedCopies(
    LeftBlobs detached,
    Map saved,
    Iterable<PeerEndpoint> configured,
    String? Function(PeerEndpoint) registeredPin,
    int nowMs,
  ) {
    final proofs = saved['replacedCopies'];
    if (proofs is! Map || proofs.isEmpty || proofs.length > maxRelays) return;
    final pins = {
      for (final key in detached.uploads.keys) detached.relays[key]?.key,
    };
    for (final relay in configured) {
      final route = relay.routeKey;
      final record = proofs[route];
      if (record is! Map ||
          relays.contains(route) ||
          detached.uploads.containsKey(route)) {
        continue;
      }
      final expiry = record['until'];
      final tag = record['tag'];
      if (expiry is! int ||
          expiry <= nowMs ||
          expiry > 9007199254740991 ||
          tag is! String ||
          tag.length != 44) {
        continue;
      }
      final pin = registeredPin(relay);
      if (pin == null ||
          pin.isEmpty ||
          pins.contains(pin) ||
          _cleanupTag(detached.peerDeviceId, relay, pin, expiry) != tag) {
        continue;
      }
      pins.add(pin);
      detached.relays[route] = (endpoint: relay, key: pin);
      detached.noteExpiry(route, expiry);
      detached.uploads[route] = blobHashes.toSet();
      detached._cleanupOnly.add(route);
    }
  }

  /// Legacy offers retain pin-only recovery. They cannot establish
  /// path equality for skipping a fresh PUT on a hidden route.
  bool matchesLocalPath(
    PeerEndpoint relay,
    String pin,
    Map saved, {
    bool requireTag = false,
  }) {
    if (!saved.containsKey('localPathTags')) return !requireTag;
    final tags = saved['localPathTags'];
    if (tags is! Map || tags.length > maxRelays) return false;
    if (relay.path == null) return !tags.containsKey(relay.routeKey);
    return tags[relay.routeKey] == _pathTag(relay, pin);
  }

  /// Resolve only locally configured destinations pinned when this copy
  /// was made. Reordering the preferred upload pair cannot strand an
  /// existing copy on a third configured relay.
  List<PeerEndpoint> savedEndpoints(
    Iterable<PeerEndpoint> configured,
    Map<dynamic, dynamic> pins,
    String? Function(PeerEndpoint) registeredPin, {
    Map? saved,
  }) {
    final found = <String, PeerEndpoint>{};
    for (final relay in configured) {
      final route = relay.routeKey;
      if (!relays.contains(route) || found.containsKey(route)) continue;
      final pin = pins[route];
      if (pin is! String || pin.isEmpty || registeredPin(relay) != pin) {
        continue;
      }
      if (saved != null && !matchesLocalPath(relay, pin, saved)) continue;
      found[route] = relay;
      if (found.length == relays.length) break;
    }
    return found.values.toList();
  }

  static const int maxRelays = 2;
  static const int maxBlocks = 16384;

  /// An exact replay is harmless while a GET is active. Include both
  /// hash lists and the secret so a genuine replacement still retires it.
  bool sameOffer(BlobAnnouncement other) =>
      sameDestinations(other) && sameObjects(other);

  bool sameDestinations(BlobAnnouncement other) {
    if (relays.length != other.relays.length) return false;
    for (var i = 0; i < relays.length; i++) {
      if (relays[i] != other.relays[i]) return false;
      if (relayExpiryMs[relays[i]] != other.relayExpiryMs[relays[i]]) {
        return false;
      }
    }
    return true;
  }

  /// An additional replica can change without replacing any object on
  /// an existing destination. The read grant still binds both hash lists.
  bool sameObjects(BlobAnnouncement other) {
    if (attachmentId != other.attachmentId ||
        readSecret != other.readSecret ||
        blobHashes.length != other.blobHashes.length ||
        plainHashes.length != other.plainHashes.length ||
        blobHashes.length != plainHashes.length) {
      return false;
    }
    for (var i = 0; i < blobHashes.length; i++) {
      if (blobHashes[i] != other.blobHashes[i]) return false;
      final a = plainHashes[i];
      final b = other.plainHashes[i];
      if (a.length != b.length) return false;
      for (var j = 0; j < a.length; j++) {
        if (a[j] != b[j]) return false;
      }
    }
    return true;
  }

  Map<String, dynamic> toJson() => {
    'attachmentId': attachmentId,
    'relays': relays,
    'blobs': blobHashes,
    'plain': [for (final hash in plainHashes) base64Encode(hash)],
    'secret': readSecret,
    if (relayExpiryMs.isNotEmpty) 'relayExpiryMs': {...relayExpiryMs},
  };

  /// Parses [json] for a file of [blocks] blocks; null when anything is
  /// out of range (a hostile or broken sender gets nothing taken).
  static BlobAnnouncement? parse(Object? json, {required int blocks}) {
    if (json is! Map) return null;
    final id = json['attachmentId'];
    final relays = json['relays'];
    final blobs = json['blobs'];
    final plain = json['plain'];
    final secret = json['secret'];
    if (id is! String ||
        id.isEmpty ||
        id.length > 160 ||
        relays is! List ||
        relays.isEmpty ||
        relays.length > maxRelays ||
        blobs is! List ||
        plain is! List ||
        !isReadSecret(secret) ||
        blocks <= 0 ||
        blocks > maxBlocks ||
        blobs.length != blocks ||
        plain.length != blocks) {
      return null;
    }
    final relayKeys = <String>[];
    for (final relay in relays) {
      if (relay is! String || relay.isEmpty || relay.length > 300) return null;
      relayKeys.add(relay);
    }
    final deadlines = <String, int>{};
    if (json.containsKey('relayExpiryMs')) {
      final raw = json['relayExpiryMs'];
      if (raw is! Map || raw.length > relayKeys.length) return null;
      for (final entry in raw.entries) {
        final key = entry.key;
        final value = entry.value;
        if (key is! String ||
            !relayKeys.contains(key) ||
            value is! int ||
            value <= 0 ||
            value > 9007199254740991) {
          return null;
        }
        deadlines[key] = value;
      }
    }
    final blobHashes = <String>[];
    for (final blob in blobs) {
      if (blob is! String || !isBlobHash(blob)) return null;
      blobHashes.add(blob);
    }
    final plainHashes = <Uint8List>[];
    for (final entry in plain) {
      if (entry is! String || entry.length > 64) return null;
      final Uint8List bytes;
      try {
        bytes = base64Decode(entry);
      } on FormatException {
        return null;
      }
      if (bytes.length != 32) return null;
      plainHashes.add(bytes);
    }
    return BlobAnnouncement(
      attachmentId: id,
      relays: relayKeys,
      blobHashes: blobHashes,
      plainHashes: plainHashes,
      readSecret: secret as String,
      relayExpiryMs: deadlines,
    );
  }
}

/// A blob's name: 64 lowercase hex digits.
final _blobName = RegExp(r'^[0-9a-f]{64}$');

bool isBlobHash(String text) => text.length == 64 && _blobName.hasMatch(text);

String blobHashOf(Uint8List encryptedBlock) =>
    ProviderDigest.name(encryptedBlock);

/// A blob read secret: 16 to 128 printable ASCII characters.
bool isReadSecret(Object? text) =>
    text is String &&
    text.length >= 16 &&
    text.length <= 128 &&
    RegExp(r'^[\x21-\x7e]+$').hasMatch(text);

/// The read secret of one file: derived from its key, so a sender that
/// restarts and uploads again keeps the secret the receiver was told.
String deriveReadSecret(Uint8List fileKey, String attachmentId) {
  final mac = crypto.Hmac(
    crypto.sha256,
    fileKey,
  ).convert(utf8.encode('conest-blob-read-secret|$attachmentId'));
  return base64Url.encode(mac.bytes).replaceAll('=', '');
}

/// A fresh random read secret (256 bits, URL-safe).
String newReadSecret([Random? random]) {
  final source = random ?? Random.secure();
  final bytes = Uint8List.fromList([
    for (var i = 0; i < 32; i++) source.nextInt(256),
  ]);
  return base64Url.encode(bytes).replaceAll('=', '');
}

/// One copy per authenticated server, even when TCP, UDP or a hidden
/// address share the same registration. An alternate address is a fallback,
/// never evidence that an untried destination already holds a complete file.
final class RelayUploadPlan {
  RelayUploadPlan(
    Iterable<PeerEndpoint> configured,
    String? Function(PeerEndpoint) registeredPin, {
    required Iterable<PeerEndpoint> peerHints,
    required int priorFailures,
    bool Function(PeerEndpoint, String pin)? reusable,
  }) {
    final shared = {for (final hint in peerHints) hint.routeKey};
    final byPin = <String, List<PeerEndpoint>>{};
    final selected = <String>{};
    final saved = reusable == null ? null : <String>{};
    for (final relay in configured) {
      final pin = registeredPin(relay);
      if (pin == null || pin.isEmpty || !selected.add(relay.routeKey)) continue;
      (byPin[pin] ??= []).add(relay);
      if (reusable?.call(relay, pin) == true) saved!.add(relay.routeKey);
    }
    if (byPin.isEmpty) return;
    final servers = byPin.entries.toList(growable: false);
    bool known(PeerEndpoint route) => shared.contains(route.routeKey);
    bool prior(PeerEndpoint route) => saved!.contains(route.routeKey);
    bool savedServer(MapEntry<String, List<PeerEndpoint>> server) {
      // An old local-only address must not promote a different, untried
      // mutual address of the same relay over a shared saved copy.
      final mutual = server.value.any(known);
      return server.value.any(
        (route) => known(route) == mutual && prior(route),
      );
    }

    // Let another protocol retry a failed server. Without an alternate
    // endpoint the next attempt can use fresh pinned servers immediately.
    void select(RelayUploadPlan plan, int turn) {
      final (firstServer, secondServer) = ProviderCoordinator.sharedRelayPair(
        servers,
        (server) => server.value.any(known),
        turn,
        hasAlias: (server) => server.value.length > 1,
        reusable: saved == null ? null : savedServer,
      );
      for (final index in [firstServer, ?secondServer]) {
        final entry = servers[index];
        // A mutual destination may occur again in the second pair. It
        // has already refused this block and must observe normal backoff.
        if (!identical(plan, this) && pins.containsValue(entry.key)) continue;
        final routes = entry.value;
        final (first, alternate) = ProviderCoordinator.sharedRelayPair(
          routes,
          known,
          turn,
          reusable: saved == null ? null : prior,
        );
        final primary = routes[first];
        plan.pins[primary] = entry.key;
        plan.primaries.add(primary);
        if (alternate != null) {
          final spare = routes[alternate];
          plan.pins[spare] = entry.key;
          plan.fallback[primary] = spare;
        }
      }
    }

    select(this, priorFailures);
    // At most the next scheduled pair, on the initial probe only. If
    // either primary has another address the second turn retries it.
    if (priorFailures == 0 && servers.length > 2 && fallback.isEmpty) {
      final next = RelayUploadPlan._();
      select(next, 1);
      if (next.pins.isNotEmpty) _standby = next;
    }
  }

  RelayUploadPlan._();
  RelayUploadPlan? _standby;
  RelayUploadPlan? get standby => _standby;

  final primaries = <PeerEndpoint>{};
  final fallback = <PeerEndpoint, PeerEndpoint>{};
  final pins = <PeerEndpoint, String>{};
}

/// Where a sender left blobs for one file, so it can take them back when
/// the file is done another way or the receiver declines. [uploads] are
/// (relay route key, blob hash) pairs, as many as were tried.
class LeftBlobs {
  LeftBlobs({required this.peerDeviceId, required this.relays});

  final String peerDeviceId;

  /// Relay route key -> (endpoint, pinned identity key).
  final Map<String, ({PeerEndpoint endpoint, String key})> relays;
  final Map<String, Set<String>> uploads = {};
  final _cleanupOnly = <String>{};

  /// Metadata of a completed handoff, retained only while this sender
  /// owns the parked copy. A lost control envelope can be sent again
  /// without rereading the file or uploading any ciphertext.
  BlobAnnouncement? announcement;

  /// A receipt can arrive in the middle of a PUT. The uploader owns
  /// cleanup until its last in-flight operation has settled.
  bool uploading = false;

  /// Contiguous plaintext prefix accepted by all remaining destinations.
  /// Retries or a second destination never add to the byte count.
  int uploadedBytes = 0;
  final Map<String, int> _deadlines = {};

  void noteExpiry(String route, int expiresMs) {
    if (!relays.containsKey(route)) return;
    final prior = _deadlines[route];
    if (prior == null || expiresMs < prior) _deadlines[route] = expiresMs;
  }

  bool expired(String route, int nowMs) =>
      _deadlines[route] != null && _deadlines[route]! <= nowMs;

  int? expiryOf(String route) => _deadlines[route];

  Map<String, int> expiryFor(Iterable<String> routes) => {
    for (final route in routes) route: ?_deadlines[route],
  };

  bool hasCandidate(int nowMs) =>
      uploads.keys.any((route) => !expired(route, nowMs));

  /// Keep the uploaded status while at least one complete route has
  /// time left. A legacy relay without a deadline keeps the old behavior.
  int? get finalExpiry => finalExpiryWhere(null);

  int? finalExpiryWhere(bool Function(String)? permitted) {
    int? last;
    for (final route in uploads.keys) {
      if (permitted != null && !permitted(route)) continue;
      final value = _deadlines[route];
      if (value == null) return null;
      if (last == null || value > last) last = value;
    }
    return last;
  }

  void note(String routeKey, String hash) =>
      (uploads[routeKey] ??= <String>{}).add(hash);

  /// Move failed destinations out of the active receipt record. A relay
  /// that accepted only a prefix must never appear in the announcement.
  LeftBlobs takePartial(Set<String> complete) {
    final partial = LeftBlobs(
      peerDeviceId: peerDeviceId,
      relays: Map.of(relays),
    );
    for (final route in uploads.keys.toList()) {
      if (!complete.contains(route)) {
        partial.uploads[route] = uploads.remove(route)!;
        final expiry = _deadlines.remove(route);
        if (expiry != null) partial.noteExpiry(route, expiry);
      }
    }
    // Two addresses can terminate at the same pinned relay. A failed
    // alias must not delete content just announced over the other one.
    partial.preserve(this);
    return partial;
  }

  /// A retry from a recovered spool reuses the same encrypted blocks.
  /// A failed retry must not take down the earlier advertised copy.
  void preserve(LeftBlobs? advertised) {
    if (advertised == null || advertised.peerDeviceId != peerDeviceId) return;
    for (final candidate in uploads.entries) {
      final pin = relays[candidate.key]?.key;
      if (pin == null || pin.isEmpty) continue;
      for (final entry in advertised.uploads.entries) {
        if (pin == advertised.relays[entry.key]?.key) {
          candidate.value.removeAll(entry.value);
        }
      }
    }
    uploads.removeWhere((_, hashes) => hashes.isEmpty);
  }

  /// Terminal cancellation can settle a recovered transfer in the middle
  /// of a replacement upload, before all original blocks have been retried.
  void include(LeftBlobs? advertised) {
    if (advertised == null || advertised.peerDeviceId != peerDeviceId) return;
    for (final entry in advertised.uploads.entries) {
      final relay = advertised.relays[entry.key];
      final here = relays[entry.key];
      if (relay == null ||
          relay.key != here?.key ||
          relay.endpoint.path != here?.endpoint.path) {
        continue;
      }
      final target = uploads[entry.key] ??= <String>{};
      final before = target.length;
      target.addAll(entry.value);
      final expiry = advertised.expiryOf(entry.key);
      if (expiry != null && target.length > before) {
        noteExpiry(entry.key, expiry);
      }
    }
  }
}

/// An interrupted upload has no announcement. Keep only a prefix length and
/// at most two local route commitments. The sealed names are regenerated
/// from the original spool and checked against the live relay after restart.
/// No paths, read secrets, or per-block lists enter the progress record.
final class RelayUploadProgress {
  RelayUploadProgress._(this._file, this._scope, this._mac, this._next);

  final AttachmentDescriptor _file;
  final String _scope;
  final crypto.Hmac _mac;
  int _next;
  int _saved = 0;
  final _stamps = <({String tag, int expiry})>[];
  final _routes = <String, ({String? path, String pin, int expiry})>{};
  final _noDeadline = <String>{};
  final _reused = <String, int>{};
  final _probes = _RelayProbes();

  static RelayUploadProgress? open({
    required AttachmentDescriptor file,
    required String messageId,
    required String recipientBinding,
    required String signingKey,
    required String secret,
    required Map<String, dynamic>? saved,
  }) {
    if (file.protocolVersion != 2 ||
        file.chunkHashes.isNotEmpty ||
        file.id.isEmpty ||
        messageId.isEmpty ||
        recipientBinding.isEmpty ||
        signingKey.isEmpty ||
        !isReadSecret(secret)) {
      return null;
    }
    final initial = ProviderCoordinator.uploadPrefix(
      bytes: file.sizeBytes,
      block: file.chunkSize,
      count: file.chunkCount,
      index: 0,
      saved: 0,
    );
    if (initial == null || initial.next == 0) return null;
    final result = RelayUploadProgress._(
      file,
      jsonEncode([
        'conest-relay-upload-prefix-v1',
        file.id,
        messageId,
        recipientBinding,
        signingKey,
        file.fileHashBase64,
        file.noncePrefixBase64,
        file.sizeBytes,
        file.chunkSize,
        file.chunkCount,
      ]),
      crypto.Hmac(crypto.sha256, utf8.encode(secret)),
      initial.next,
    );
    final through = saved?['through'];
    final stamps = saved?['routes'];
    if (saved?.length != 2 ||
        through is! int ||
        through <= 0 ||
        stamps is! List ||
        stamps.isEmpty ||
        stamps.length > BlobAnnouncement.maxRelays ||
        result._plan(0, through) == null) {
      return result;
    }
    for (final item in stamps) {
      if (item is! List || item.length != 2) continue;
      final expiry = item.first;
      final tag = item.last;
      if (expiry is int &&
          expiry > 0 &&
          expiry <= 9007199254740991 &&
          tag is String &&
          tag.length == 44) {
        result._stamps.add((expiry: expiry, tag: tag));
      }
    }
    result._saved = through;
    return result;
  }

  ({int next, int batch})? _plan(int index, int saved) =>
      ProviderCoordinator.uploadPrefix(
        bytes: _file.sizeBytes,
        block: _file.chunkSize,
        count: _file.chunkCount,
        index: index,
        saved: saved,
      );

  String _tag(PeerEndpoint relay, String pin, int count, int expiry) {
    final fields = jsonEncode([
      _scope,
      relay.routeKey,
      relay.path,
      pin,
      count,
      expiry,
    ]);
    return base64Url.encode(_mac.convert(utf8.encode(fields)).bytes);
  }

  /// Called only for registered routes. A tag ranks a candidate, while
  /// only an authenticated response can save a PUT.
  bool canProbe(PeerEndpoint relay, String pin, int nowMs) {
    if (pin.isEmpty) return false;
    for (final stamp in _stamps) {
      if (stamp.expiry > nowMs &&
          stamp.tag == _tag(relay, pin, _saved, stamp.expiry)) {
        _routes[relay.routeKey] = (
          path: relay.path,
          pin: pin,
          expiry: stamp.expiry,
        );
        _next = _plan(0, _saved)!.next;
        return true;
      }
    }
    return false;
  }

  int get nextCheckpoint => _next;
  bool get hasStamps => _stamps.isNotEmpty;

  /// An old relay might not return the expiry of a deduplicated PUT.
  /// Never infer a deadline from another accepted block on that route.
  void withoutExpiry(String route) => _noDeadline.add(route);

  // Availability alone never adds a name to a partial attempt's cleanup
  // list. Keep the count for the next checkpoint, even on a second crash.
  void noteReused(String route) => _reused[route] = (_reused[route] ?? 0) + 1;

  void announced(LeftBlobs left, BlobAnnouncement offer) {
    for (final route in offer.relays) {
      if (_reused.containsKey(route)) {
        left.uploads[route] = offer.blobHashes.toSet();
      }
    }
  }

  Map<String, dynamic>? checkpoint(
    int count,
    Iterable<PeerEndpoint> active,
    LeftBlobs accepted,
    int nowMs,
  ) {
    if (count != _next || _next == 0) return null;
    _next = _plan(count, 0)!.next;
    final stamps = <List<Object>>[];
    for (final relay in active) {
      final route = relay.routeKey;
      final source = accepted.relays[route];
      final expiry = accepted.expiryOf(route);
      if (source == null ||
          source.key.isEmpty ||
          source.endpoint.path != relay.path ||
          expiry == null ||
          expiry <= nowMs ||
          expiry > 9007199254740991 ||
          _noDeadline.contains(route) ||
          (accepted.uploads[route]?.length ?? 0) + (_reused[route] ?? 0) <
              count) {
        continue;
      }
      stamps.add([expiry, _tag(relay, source.key, count, expiry)]);
    }
    return stamps.isEmpty || stamps.length > BlobAnnouncement.maxRelays
        ? null
        : {'through': count, 'routes': stamps};
  }

  int batch(int index, Iterable<PeerEndpoint> working, int nowMs) {
    if (index >= _saved || _routes.isEmpty) return 0;
    for (final relay in working) {
      final route = relay.routeKey;
      final known = _routes[route];
      if (known != null &&
          known.path == relay.path &&
          known.expiry > nowMs &&
          !_probes.unsupported(route)) {
        return _plan(index, _saved)?.batch ?? 0;
      }
    }
    return 0;
  }

  Future<int?> confirmed({
    required PeerEndpoint relay,
    required String pin,
    required int index,
    required String hash,
    required int start,
    required List<String> names,
    required bool Function() permitted,
    required int Function() nowMs,
    required Future<Set<String>> Function(List<String>) lookup,
  }) async {
    final known = _routes[relay.routeKey];
    if (known == null ||
        known.path != relay.path ||
        known.pin != pin ||
        start < 0 ||
        index < start ||
        index - start >= names.length ||
        names.length > 8 ||
        names.length > _saved - start ||
        names[index - start] != hash) {
      return null;
    }
    return _probes.confirmed(
      key: relay.routeKey,
      expiry: known.expiry,
      index: index,
      hash: hash,
      matches: true,
      offset: start,
      names: names,
      permitted: permitted,
      nowMs: nowMs,
      lookup: lookup,
    );
  }
}

/// A restart may find blocks already stored under this sender's original
/// read secret. Cache only the current bounded query at each pinned server.
/// A confirmation cannot extend an earlier expiry or grant delete rights.
final class RelayUploadResume {
  RelayUploadResume(this.previous, {Map? saved}) {
    final prior = previous.announcement;
    if (prior == null || saved == null) return;
    for (final binding in previous.relays.values) {
      final relay = binding.endpoint;
      if (relay.path != null &&
          prior.matchesLocalPath(relay, binding.key, saved, requireTag: true)) {
        _verifiedPaths.add(relay.routeKey);
      }
    }
  }

  final LeftBlobs previous;
  final _verifiedPaths = <String>{};
  final _probes = _RelayProbes();

  int? _boundExpiry(PeerEndpoint relay, String pin) {
    final key = relay.routeKey;
    final binding = previous.relays[key];
    if (pin.isEmpty ||
        binding == null ||
        binding.key != pin ||
        binding.endpoint.path != relay.path ||
        (relay.path != null && !_verifiedPaths.contains(key)) ||
        _probes.unsupported(key) ||
        previous.announcement?.relays.contains(key) != true) {
      return null;
    }
    return previous.expiryOf(key);
  }

  /// A ranking hint only. Each block still needs an authenticated HAS
  /// result and an exact match to the ciphertext we would upload.
  bool canProbe(PeerEndpoint relay, String pin, int nowMs) {
    final expiry = _boundExpiry(relay, pin);
    return expiry != null && expiry > nowMs;
  }

  Future<int?> confirmed({
    required PeerEndpoint relay,
    required String pin,
    required int index,
    required String hash,
    required String secret,
    required bool Function() permitted,
    required int Function() nowMs,
    required Future<Set<String>> Function(List<String>) lookup,
  }) async {
    final key = relay.routeKey;
    final offer = previous.announcement;
    final expiry = _boundExpiry(relay, pin);
    if (offer == null || expiry == null) return null;
    final names = offer.blobHashes;
    final matches =
        offer.readSecret == secret &&
        previous.uploads[key]?.contains(hash) == true &&
        index >= 0 &&
        index < names.length &&
        names[index] == hash;
    return _probes.confirmed(
      key: key,
      expiry: expiry,
      index: index,
      hash: hash,
      matches: matches,
      offset: 0,
      names: names,
      permitted: permitted,
      nowMs: nowMs,
      lookup: lookup,
    );
  }
}

/// Only one outstanding availability window per pinned destination.
final class _RelayProbes {
  final _queries = <String, (int, Future<Set<String>>)>{};
  final _unsupported = <String>{};

  bool unsupported(String route) => _unsupported.contains(route);

  Future<int?> confirmed({
    required String key,
    required int expiry,
    required int index,
    required String hash,
    required bool matches,
    required int offset,
    required List<String> names,
    required bool Function() permitted,
    required int Function() nowMs,
    required Future<Set<String>> Function(List<String>) lookup,
  }) async {
    if (unsupported(key)) return null;
    (RelayResume, int, int) plan(bool? held) => ProviderCoordinator.resume(
      count: names.length,
      index: index - offset,
      remainingMs: expiry - nowMs(),
      authorized: permitted(),
      sameObject: matches,
      held: held,
    );
    final (action, start, end) = plan(null);
    if (action == RelayResume.stop) throw StateError('Relay copy retired.');
    if (action != RelayResume.query) return null;
    var pending = _queries[key];
    if (pending == null || pending.$1 != start + offset) {
      pending = (
        start + offset,
        Future<Set<String>>.sync(() => lookup(names.sublist(start, end))),
      );
      _queries[key] = pending;
    }
    final Set<String> held;
    try {
      held = await pending.$2;
    } catch (_) {
      // Older relays may not answer availability queries. Do not retry
      // this optional command on every piece.
      _unsupported.add(key);
      return null;
    }
    final result = plan(held.contains(hash)).$1;
    if (result == RelayResume.stop) throw StateError('Relay copy retired.');
    return result == RelayResume.reuse ? expiry : null;
  }
}

/// One UI wakeup for all active relay copies, regardless of block count.
/// A deadline invalidates availability only. It never schedules a PUT or
/// authorizes deletion.
final class RelayExpiryQueue {
  RelayExpiryQueue(
    this._nowMs,
    this._changed, {
    Timer Function(Duration, void Function())? timer,
  }) : _timer = timer ?? Timer.new;
  final int Function() _nowMs;
  final void Function() _changed;
  final Timer Function(Duration, void Function()) _timer;
  final _byFile = <String, int>{};
  final _byTime = SplayTreeMap<int, Set<String>>();
  Timer? _active;
  int? _armed;

  void schedule(String id, int? expiry) {
    final old = _byFile.remove(id);
    if (old != null) {
      final bucket = _byTime[old]!..remove(id);
      if (bucket.isEmpty) _byTime.remove(old);
    }
    if (expiry != null) {
      _byFile[id] = expiry;
      (_byTime[expiry] ??= {}).add(id);
    }
    _arm();
  }

  void clear() {
    _byFile.clear();
    _byTime.clear();
    _active?.cancel();
    _armed = null;
    _active = null;
  }

  void _arm() {
    final next = _byTime.firstKey();
    if (next == _armed) return;
    _active?.cancel();
    _active = null;
    _armed = next;
    if (next == null) return;
    final delay = (next - _nowMs()).clamp(
      0,
      const Duration(days: 1).inMilliseconds,
    );
    late final Timer timer;
    _active = timer = _timer(Duration(milliseconds: delay), () {
      if (!identical(_active, timer)) return;
      _active = null;
      _armed = null;
      final now = _nowMs();
      var expired = false;
      while (_byTime.isNotEmpty && _byTime.firstKey()! <= now) {
        final ids = _byTime.remove(_byTime.firstKey())!;
        for (final id in ids) {
          _byFile.remove(id);
        }
        expired = true;
      }
      _arm();
      if (expired) _changed();
    });
  }
}

/// Content-addressed relay PUTs reuse the same names. Before a replacement
/// starts, cancel pending cleanup retries and drain DELETEs already on the
/// wire. Other attachments proceed independently. Idle files retain no state.
final class RelayCleanupBarrier {
  final _active = <String, Set<_Cleanup>>{};

  Future<void> clean(
    String id,
    Future<void> Function(
      bool Function() current,
      Future<bool> Function(Duration) retryAfter,
    )
    run,
  ) async {
    final lease = _Cleanup();
    final active = _active[id] ??= {};
    active.add(lease);
    try {
      await run(() => !lease.retired, lease.retryAfter);
    } finally {
      lease.retire();
      active.remove(lease);
      if (active.isEmpty) _active.remove(id);
      lease.done.complete();
    }
  }

  bool pending(String id) => _active.containsKey(id);

  /// Cancel sleeping retries now. Keep on-wire DELETEs visible to a new
  /// upload of the same file until the transport actually returns.
  void retireAll() {
    for (final leases in _active.values) {
      for (final lease in leases) {
        lease.retire();
      }
    }
  }

  Future<void> drain(String id) async {
    while (_active.containsKey(id)) {
      final leases = _active[id]!.toList();
      for (final lease in leases) {
        lease.retire();
      }
      await Future.wait([for (final lease in leases) lease.done.future]);
    }
  }
}

final class _Cleanup {
  final done = Completer<void>();
  bool retired = false;
  Timer? _timer;
  Completer<bool>? _retry;

  Future<bool> retryAfter(Duration delay) {
    if (retired || _retry != null) return Future.value(false);
    final retry = _retry = Completer<bool>();
    _timer = Timer(delay, () => retry.complete(!retired));
    return retry.future;
  }

  void retire() {
    retired = true;
    _timer?.cancel();
    final retry = _retry;
    if (retry != null && !retry.isCompleted) retry.complete(false);
  }
}
