part of '../messenger_controller.dart';

typedef _RelayAttemptCallback =
    void Function({
      required String host,
      required int port,
      required PeerRouteProtocol protocol,
      required bool success,
      Duration? latency,
      required DateTime at,
    });

/// Wraps a [RelayClient] and records the outcome of every call so the
/// controller can maintain a [RelayHealthScore] per endpoint without
/// touching the eight individual call sites.
/// The relay client wrapper that waits out rate limits, for tests: the
/// client, and until when a relay is left alone.
@visibleForTesting
({RelayClient client, DateTime? Function(String, int, [String?]) pausedUntil})
scoringRelayClientForTesting(
  RelayClient inner,
  DateTime Function() now, {
  Object? Function()? owner,
}) {
  final client = _ScoringRelayClient(
    inner: inner,
    owner: owner,
    onAttempt:
        ({
          required String host,
          required int port,
          required PeerRouteProtocol protocol,
          required bool success,
          Duration? latency,
          required DateTime at,
        }) {},
    nowProvider: now,
  );
  return (client: client, pausedUntil: client.rateLimitedUntil);
}

class _ScoringRelayClient implements RelayClient {
  _ScoringRelayClient({
    required this.inner,
    required this.onAttempt,
    required this.nowProvider,
    this.owner,
  });

  @override
  Future<String> register({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String expectedIdentityPublicKeyBase64,
    required List<int> accountSecret,
    String? invite,
    String? password,
    bool Function()? stillAllowed,
    Duration timeout = const Duration(seconds: 8),
  }) => inner.register(
    stillAllowed: stillAllowed,
    host: host,
    port: port,
    protocol: protocol,
    expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
    accountSecret: accountSecret,
    invite: invite,
    password: password,
    timeout: timeout,
  );

  @override
  bool supportsSubscribe({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    String? expectedIdentityPublicKeyBase64,
  }) => inner.supportsSubscribe(
    host: host,
    port: port,
    protocol: protocol,
    expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
  );

  @override
  Stream<RelayFetchBatch> subscribeEnvelopes({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String recipientDeviceId,
    int limit = 64,
    Duration leaseFor = const Duration(seconds: 60),
    Duration timeout = const Duration(seconds: 8),
    Duration heartbeat = const Duration(seconds: 30),
    String? expectedIdentityPublicKeyBase64,
  }) => inner.subscribeEnvelopes(
    host: host,
    port: port,
    protocol: protocol,
    recipientDeviceId: recipientDeviceId,
    limit: limit,
    leaseFor: leaseFor,
    timeout: timeout,
    heartbeat: heartbeat,
    expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
  );

  final RelayClient inner;
  final _RelayAttemptCallback onAttempt;
  final Object? Function()? owner;
  final DateTime Function() nowProvider;

  /// Relays that answered "rate limit exceeded" (by their pinned identity,
  /// so every address of one relay pauses together; by host and port when
  /// none is pinned, so unrelated relays behind one tunnel host do not):
  /// until when nothing more is sent to them, and how long the last wait
  /// was. Asking again at once would only count more violations (and a
  /// relay bans a peer after a few); many users share one address behind
  /// a carrier's NAT.
  final Map<String, ({DateTime until, Duration wait})> _rateLimited = {};

  static const _longestRateLimitWait = Duration(minutes: 2);

  /// The key each address was last used under (its relay's identity).
  final Map<String, String> _pauseKeys = {};

  String _pauseKey(String host, int port, String? identity) {
    final address = '$host:$port';
    if (identity == null || identity.isEmpty) {
      return _pauseKeys[address] ?? address;
    }
    if (_pauseKeys.length >= 256 && !_pauseKeys.containsKey(address)) {
      _pauseKeys.remove(_pauseKeys.keys.first);
    }
    return _pauseKeys[address] = 'id:$identity';
  }

  /// Until when the relay at [host]:[port] is left alone, or null. A wait
  /// longer than the longest one means the clock went back: it is over.
  DateTime? rateLimitedUntil(String host, int port, [String? identity]) {
    return _limitedUntil(_pauseKey(host, port, identity));
  }

  Duration? _filePause(String pin) {
    final until = _limitedUntil('id:$pin');
    if (until == null) return null;
    final wait = until.difference(nowProvider());
    return wait > Duration.zero ? wait : null;
  }

  DateTime? _limitedUntil(String key) {
    final limited = _rateLimited[key];
    if (limited == null) return null;
    final now = nowProvider();
    if (!now.isBefore(limited.until)) return null;
    if (limited.until.difference(now) > _longestRateLimitWait) {
      _rateLimited.remove(key);
      return null;
    }
    return limited.until;
  }

  void _recordRefusal(
    String key,
    ({DateTime until, Duration wait})? startedWith,
    Object error,
  ) {
    if (!'$error'.contains('rate limit exceeded')) return;
    final last = _rateLimited[key];
    final now = nowProvider();
    final wait = DeliveryRoutes.refusal(
      last?.wait,
      overlapping:
          last != null && (last != startedWith || now.isBefore(last.until)),
    );
    if (wait != null) {
      _rateLimited[key] = (until: now.add(wait), wait: wait);
    }
  }

  /// Blob calls use the same server-wide refusal window as mailbox
  /// operations. The block scheduler owns throughput and verification,
  /// so do not publish a separate health sample for every piece.
  Future<T> _blob<T>(
    String host,
    int port,
    String? pin,
    bool Function()? stillAllowed,
    Future<T> Function(bool Function()) issue,
  ) async {
    final profile = owner?.call();
    bool current() =>
        (owner == null || (profile != null && identical(profile, owner!()))) &&
        (stillAllowed == null || stillAllowed());
    if (!current()) throw StateError('Relay file operation retired.');
    final key = _pauseKey(host, port, pin);
    if (_limitedUntil(key) != null) {
      throw StateError('Relay is waiting out its rate limit.');
    }
    final startedWith = _rateLimited[key];
    try {
      final result = await issue(() => current() && _limitedUntil(key) == null);
      if (startedWith != null &&
          _rateLimited[key] == startedWith &&
          result != false &&
          current()) {
        _rateLimited.remove(key);
      }
      return result;
    } catch (error) {
      if (current()) _recordRefusal(key, startedWith, error);
      rethrow;
    }
  }

  Future<T> _track<T>({
    required String host,
    required int port,
    required PeerRouteProtocol protocol,
    required Future<T> Function() action,
    String? identity,
    bool provisionalHealth = false,
    bool Function(T)? accepted,
  }) async {
    // An installer candidate cannot replace the address's known identity
    // or bypass its pause. Its own identity may already be paused elsewhere.
    final key = provisionalHealth && identity != null
        ? 'id:$identity'
        : _pauseKey(host, port, identity);
    final until =
        _limitedUntil(key) ??
        (provisionalHealth ? rateLimitedUntil(host, port) : null);
    if (until != null) {
      throw StateError(
        'Relay $host waits out its rate limit (until '
        '${until.toUtc().toIso8601String()}).',
      );
    }
    final startedWith = _rateLimited[key];
    final profile = owner?.call();
    bool mayRecord() =>
        !provisionalHealth &&
        (owner == null || (profile != null && identical(profile, owner!())));
    final stopwatch = Stopwatch()..start();
    try {
      final result = await action();
      stopwatch.stop();
      if (!mayRecord()) return result;
      // A late success from an earlier request cannot cancel a refusal
      // already observed by another request to the same relay.
      final success = accepted?.call(result) ?? true;
      if (success && _rateLimited[key] == startedWith) _rateLimited.remove(key);
      onAttempt(
        host: host,
        port: port,
        protocol: protocol,
        success: success,
        latency: success ? stopwatch.elapsed : null,
        at: nowProvider(),
      );
      return result;
    } catch (error) {
      stopwatch.stop();
      if (owner == null || (profile != null && identical(profile, owner!()))) {
        _recordRefusal(key, startedWith, error);
      }
      if (!mayRecord()) rethrow;
      onAttempt(
        host: host,
        port: port,
        protocol: protocol,
        success: false,
        latency: null,
        at: nowProvider(),
      );
      rethrow;
    }
  }

  @override
  Future<Duration> probe({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    Duration timeout = const Duration(seconds: 4),
    String? expectedIdentityPublicKeyBase64,
  }) {
    return _track(
      identity: expectedIdentityPublicKeyBase64,
      host: host,
      port: port,
      protocol: protocol,
      action: () => inner.probe(
        host: host,
        port: port,
        protocol: protocol,
        timeout: timeout,
        expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
      ),
    );
  }

  @override
  Future<Set<String>> hasBlobs({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required List<String> hashes,
    required String secret,
    Duration timeout = const Duration(seconds: 6),
    String? expectedIdentityPublicKeyBase64,
    bool Function()? stillAllowed,
  }) => _blob(
    host,
    port,
    expectedIdentityPublicKeyBase64,
    stillAllowed,
    (current) => inner.hasBlobs(
      stillAllowed: current,
      host: host,
      port: port,
      protocol: protocol,
      hashes: hashes,
      secret: secret,
      timeout: timeout,
      expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
    ),
  );

  @override
  Future<Set<String>> deleteBlobs({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required List<String> hashes,
    Duration timeout = const Duration(seconds: 6),
    String? expectedIdentityPublicKeyBase64,
    String? ownerToken,
    bool Function()? stillAllowed,
  }) => _blob(
    host,
    port,
    expectedIdentityPublicKeyBase64,
    stillAllowed,
    (current) => inner.deleteBlobs(
      ownerToken: ownerToken,
      stillAllowed: current,
      host: host,
      port: port,
      protocol: protocol,
      hashes: hashes,
      timeout: timeout,
      expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
    ),
  );

  @override
  Future<bool> putBlob({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String hash,
    required Uint8List bytes,
    required String secret,
    void Function(int)? onExpiry,
    Duration ttl = const Duration(hours: 24),
    Duration timeout = const Duration(seconds: 10),
    String? expectedIdentityPublicKeyBase64,
    String? ownerToken,
    bool Function()? stillAllowed,
  }) => _blob(
    host,
    port,
    expectedIdentityPublicKeyBase64,
    stillAllowed,
    (current) => inner.putBlob(
      ownerToken: ownerToken,
      stillAllowed: current,
      host: host,
      port: port,
      protocol: protocol,
      hash: hash,
      bytes: bytes,
      secret: secret,
      onExpiry: onExpiry,
      ttl: ttl,
      timeout: timeout,
      expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
    ),
  );

  @override
  Future<Uint8List> getBlob({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String hash,
    required int size,
    required String secret,
    Duration timeout = const Duration(seconds: 10),
    String? expectedIdentityPublicKeyBase64,
    Future<void>? cancelled,
    bool Function()? stillAllowed,
  }) => _blob(
    host,
    port,
    expectedIdentityPublicKeyBase64,
    stillAllowed,
    (current) => inner.getBlob(
      cancelled: cancelled,
      stillAllowed: current,
      host: host,
      port: port,
      protocol: protocol,
      hash: hash,
      size: size,
      secret: secret,
      timeout: timeout,
      expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
    ),
  );

  @override
  Future<bool> storeEnvelope({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String recipientDeviceId,
    required RelayEnvelope envelope,
    Duration timeout = const Duration(seconds: 4),
    String? expectedIdentityPublicKeyBase64,
  }) {
    return _track(
      identity: expectedIdentityPublicKeyBase64,
      host: host,
      port: port,
      protocol: protocol,
      action: () => inner.storeEnvelope(
        host: host,
        port: port,
        protocol: protocol,
        recipientDeviceId: recipientDeviceId,
        envelope: envelope,
        timeout: timeout,
        expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
      ),
    );
  }

  @override
  Future<List<RelayEnvelope>> fetchEnvelopes({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String recipientDeviceId,
    int limit = 64,
    Duration timeout = const Duration(seconds: 4),
    Duration waitFor = Duration.zero,
    String? expectedIdentityPublicKeyBase64,
  }) {
    return _track(
      identity: expectedIdentityPublicKeyBase64,
      host: host,
      port: port,
      protocol: protocol,
      action: () => inner.fetchEnvelopes(
        host: host,
        port: port,
        protocol: protocol,
        recipientDeviceId: recipientDeviceId,
        limit: limit,
        timeout: timeout,
        waitFor: waitFor,
        expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
      ),
    );
  }

  @override
  Future<RelayFetchBatch> fetchLeasedEnvelopes({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String recipientDeviceId,
    int limit = 64,
    Duration timeout = const Duration(seconds: 4),
    Duration waitFor = Duration.zero,
    Duration leaseFor = const Duration(seconds: 60),
    String? expectedIdentityPublicKeyBase64,
  }) {
    return _track(
      identity: expectedIdentityPublicKeyBase64,
      host: host,
      port: port,
      protocol: protocol,
      action: () => inner.fetchLeasedEnvelopes(
        host: host,
        port: port,
        protocol: protocol,
        recipientDeviceId: recipientDeviceId,
        limit: limit,
        timeout: timeout,
        waitFor: waitFor,
        leaseFor: leaseFor,
        expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
      ),
    );
  }

  @override
  Future<String?> mailboxVouch({
    required String host,
    required int port,
    required String recipientDeviceId,
    required String expectedSigningKeyBase64,
    Duration timeout = const Duration(seconds: 4),
    required String expectedIdentityPublicKeyBase64,
  }) => inner.mailboxVouch(
    host: host,
    port: port,
    recipientDeviceId: recipientDeviceId,
    expectedSigningKeyBase64: expectedSigningKeyBase64,
    timeout: timeout,
    expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
  );

  @override
  Future<void> acknowledgeLease({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String recipientDeviceId,
    required String leaseId,
    Duration timeout = const Duration(seconds: 4),
    String? expectedIdentityPublicKeyBase64,
  }) {
    return _track(
      identity: expectedIdentityPublicKeyBase64,
      host: host,
      port: port,
      protocol: protocol,
      action: () => inner.acknowledgeLease(
        host: host,
        port: port,
        protocol: protocol,
        recipientDeviceId: recipientDeviceId,
        leaseId: leaseId,
        timeout: timeout,
        expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
      ),
    );
  }

  @override
  Future<bool> health({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    Duration timeout = const Duration(seconds: 4),
    String? expectedIdentityPublicKeyBase64,
  }) {
    return _track(
      identity: expectedIdentityPublicKeyBase64,
      host: host,
      port: port,
      protocol: protocol,
      action: () => inner.health(
        host: host,
        port: port,
        protocol: protocol,
        timeout: timeout,
        expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
      ),
    );
  }

  @override
  Future<RelayHealthInfo> inspectHealth({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    Duration timeout = const Duration(seconds: 4),
    String? expectedIdentityPublicKeyBase64,
    void Function(void Function())? stageHealth,
    bool Function(RelayHealthInfo)? accepted,
  }) {
    // Deferring session hints is independent of performance sampling.
    // Installer discovery and identity-only checks have no score policy.
    return _track(
      accepted: accepted,
      provisionalHealth: stageHealth != null && accepted == null,
      identity: expectedIdentityPublicKeyBase64,
      host: host,
      port: port,
      protocol: protocol,
      action: () => inner.inspectHealth(
        stageHealth: stageHealth,
        host: host,
        port: port,
        protocol: protocol,
        timeout: timeout,
        expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
      ),
    );
  }
}
