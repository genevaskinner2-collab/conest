import 'group_account_member.dart';
import 'dart:collection' show UnmodifiableListView, UnmodifiableMapView;
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';

import 'automatic_downloads.dart';
import 'circumvention/circumvention.dart';
import 'links/link_preview_data.dart';
import 'net/link_scope.dart';
import 'own_mesh/forward_usage.dart';
import 'own_mesh/mesh_owner.dart';
import 'transport_models.dart';
import 'group_file_manifest.dart';
import 'cold_mode.dart'
    show ColdTransportMode, defaultColdWakeMinutes, normalizeColdWakeMinutes;
import 'energy_budget_setting.dart';
import 'feature_models.dart';
import 'group_call/group_call_models.dart';
import 'content_routing.dart';
import 'conversation_receipts.dart' show routeTraceChange;
import 'sync/sync_prefs.dart';
import 'transfer/own_device_sync_policy.dart' show SyncSpeed;
import 'voice_settings.dart';
import 'notification_rules.dart';

export 'feature_models.dart';
export 'own_mesh/forward_usage.dart' show ForwardUsage;
export 'group_call/group_call_models.dart' show GroupCallSummary;

export 'transport_models.dart';

part 'own_mesh/holder_settings.dart';
part 'group_admission_pull.dart';

enum ConversationKind { direct, group, lanLobby }

enum ContactPairingState { queued, sending, awaitingAcceptance, accepted, declined, cancelled }

enum GroupMemberRole {
  owner('Owner'),
  admin('Admin'),
  moderator('Moderator'),
  member('Member');

  const GroupMemberRole(this.label);

  final String label;
}

enum DeliveryState {
  pending(Icons.schedule, 'Waiting for a reachable path'),
  local(Icons.lan_outlined, 'Sent over LAN; waiting for delivery receipt'),
  relayed(
    Icons.cloud_upload_outlined,
    'Queued on a relay; waiting for delivery receipt',
  ),
  delivered(Icons.done, 'Delivered'),
  read(Icons.done_all, 'Read'),
  canceled(Icons.cancel_outlined, 'Canceled'),
  failed(Icons.error_outline, 'Failed');

  const DeliveryState(this.icon, this.label);

  final IconData icon;
  final String label;

  bool get awaitsRecipientAck => switch (this) {
    DeliveryState.pending ||
    DeliveryState.local ||
    DeliveryState.relayed => true,
    DeliveryState.read ||
    DeliveryState.delivered ||
    DeliveryState.canceled ||
    DeliveryState.failed => false,
  };
}

enum ContactReachabilityState {
  online('online', Icons.radio_button_checked),
  seenRecently('seen recently', Icons.schedule_outlined),
  known('known', Icons.history_toggle_off),
  unknown('unknown', Icons.help_outline);

  const ContactReachabilityState(this.label, this.icon);

  final String label;
  final IconData icon;
}

enum PeerRouteKind { lan, directInternet, relay }

/// `wss`: a relay's hidden address, TLS and a WebSocket on a secret path
/// ([PeerEndpoint.path]); relay v2 runs inside (M26).
///
/// `borrowed`: a relay that plays a real site's TLS handshake (M38-D); the
/// site's name ([PeerEndpoint.path]) goes in the SNI, and the relay's
/// pinned identity is the only key needed.
enum PeerRouteProtocol { tcp, udp, http, https, wss, borrowed }

/// A hidden address kind (it carries a [PeerEndpoint.path]).
bool isHiddenRouteProtocol(PeerRouteProtocol protocol) =>
    protocol == PeerRouteProtocol.wss || protocol == PeerRouteProtocol.borrowed;

/// Whether [path] suits a hidden [protocol]: a secret path for `wss`, a
/// host name for `borrowed`.
bool isValidHiddenRoutePath(PeerRouteProtocol protocol, String? path) =>
    switch (protocol) {
      PeerRouteProtocol.wss => isValidRelaySecretPath(path),
      PeerRouteProtocol.borrowed => isValidBorrowedSni(path),
      _ => false,
    };

/// The name a borrowed handshake puts in the SNI.
bool isValidBorrowedSni(String? name) =>
    name != null &&
    name.length <= 253 &&
    RegExp(
      r'^[A-Za-z0-9]([A-Za-z0-9-]{0,62}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,62}[A-Za-z0-9])?)+$',
    ).hasMatch(name);

class PeerEndpoint {
  const PeerEndpoint({
    required this.kind,
    required this.host,
    required this.port,
    this.protocol = PeerRouteProtocol.tcp,
    this.path,
  });

  factory PeerEndpoint.normalized({
    required PeerRouteKind kind,
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    String? path,
  }) {
    final parsed = parsePeerEndpointInput(
      host: host,
      fallbackPort: port,
      defaultProtocol: protocol,
    );
    validatePeerEndpointHostAndPort(parsed.host, parsed.port);
    final secretPath = parsed.path ?? path;
    if (isHiddenRouteProtocol(parsed.protocol) &&
        !isValidHiddenRoutePath(parsed.protocol, secretPath)) {
      throw ArgumentError('A hidden relay address needs its path or name.');
    }
    return PeerEndpoint(
      kind: kind,
      host: parsed.host,
      port: parsed.port,
      protocol: parsed.protocol,
      path: isHiddenRouteProtocol(parsed.protocol) ? secretPath : null,
    );
  }

  final PeerRouteKind kind;
  final String host;
  final int port;
  final PeerRouteProtocol protocol;

  /// A `wss` relay's secret WebSocket path (null for the others). Kept out
  /// of [label] and [routeKey]: it is a secret.
  final String? path;

  String get routeKey => '${kind.name}:${protocol.name}:$host:$port';
  String get label => '${protocol.name}://$host:$port';

  Map<String, dynamic> toJson() {
    return {
      'kind': kind.name,
      'host': host,
      'port': port,
      'protocol': protocol.name,
      'path': ?path,
    };
  }

  factory PeerEndpoint.fromJson(Map<String, dynamic> json) {
    return PeerEndpoint.normalized(
      kind: PeerRouteKind.values.byName(json['kind'] as String),
      host: json['host'] as String,
      port: json['port'] as int,
      protocol: peerRouteProtocolFromString(json['protocol'] as String?),
      path: json['path'] is String ? json['path'] as String : null,
    );
  }
}

void validatePeerEndpointHostAndPort(String host, int port) {
  if (!isValidPeerEndpointPort(port)) {
    throw ArgumentError('Relay port must be between 1 and 65535.');
  }
  if (!isValidPeerEndpointHost(host)) {
    throw ArgumentError('Relay host contains unsupported characters.');
  }
}

bool isValidPeerEndpointPort(int port) => port >= 1 && port <= 65535;

/// A relay's secret WebSocket path: `/` and 8..64 letters, digits, `-`
/// or `_`.
bool isValidRelaySecretPath(String? path) =>
    path != null && RegExp(r'^/[A-Za-z0-9_-]{8,64}$').hasMatch(path);

bool isValidPeerEndpointHost(String host) {
  if (host.isEmpty || host.trim() != host) {
    return false;
  }
  for (final codeUnit in host.codeUnits) {
    if (codeUnit <= 32 || codeUnit == 127) {
      return false;
    }
    if (codeUnit == 47 || codeUnit == 92 || codeUnit == 35 || codeUnit == 63) {
      return false;
    }
  }
  return true;
}

class ParsedPeerEndpointInput {
  const ParsedPeerEndpointInput({
    required this.host,
    required this.port,
    required this.protocol,
    required this.hasExplicitProtocol,
    required this.hasExplicitPort,
    this.path,
  });

  final String host;

  /// The path of a `wss://` address (its secret).
  final String? path;
  final int port;
  final PeerRouteProtocol protocol;
  final bool hasExplicitProtocol;
  final bool hasExplicitPort;
}

PeerRouteProtocol peerRouteProtocolFromString(String? value) {
  return switch (value?.trim().toLowerCase()) {
    'udp' || 'conest+udp' => PeerRouteProtocol.udp,
    'http' || 'conest+http' => PeerRouteProtocol.http,
    'https' || 'conest+https' => PeerRouteProtocol.https,
    'wss' || 'conest+wss' => PeerRouteProtocol.wss,
    'borrowed' || 'conest+borrowed' => PeerRouteProtocol.borrowed,
    _ => PeerRouteProtocol.tcp,
  };
}

ParsedPeerEndpointInput parsePeerEndpointInput({
  required String host,
  required int fallbackPort,
  PeerRouteProtocol defaultProtocol = PeerRouteProtocol.tcp,
}) {
  var value = host.trim();
  var parsedHost = value;
  var parsedPort = fallbackPort;
  var parsedProtocol = defaultProtocol;
  var hasExplicitProtocol = false;
  var hasExplicitPort = false;
  String? parsedPath;

  final schemeIndex = value.indexOf('://');
  if (schemeIndex > 0) {
    final uri = Uri.tryParse(value);
    if (uri != null && uri.host.isNotEmpty) {
      hasExplicitProtocol = _isExplicitRouteProtocolScheme(uri.scheme);
      parsedProtocol = hasExplicitProtocol
          ? peerRouteProtocolFromString(uri.scheme)
          : defaultProtocol;
      parsedHost = uri.host;
      if (parsedProtocol == PeerRouteProtocol.wss && uri.path.isNotEmpty) {
        parsedPath = uri.path;
      }
      if (parsedProtocol == PeerRouteProtocol.borrowed && uri.path.length > 1) {
        parsedPath = uri.path.substring(1);
      }
      if (uri.hasPort) {
        parsedPort = uri.port;
        hasExplicitPort = true;
      } else if (hasExplicitProtocol) {
        parsedPort = _defaultPortForProtocol(parsedProtocol) ?? fallbackPort;
      }
    } else {
      value = value.substring(schemeIndex + 3);
      parsedHost = value;
    }
  } else {
    final colonCount = ':'.allMatches(value).length;
    final lastColon = value.lastIndexOf(':');
    if (colonCount == 1 && lastColon > 0 && lastColon < value.length - 1) {
      final maybePort = int.tryParse(value.substring(lastColon + 1));
      if (maybePort != null) {
        parsedHost = value.substring(0, lastColon);
        parsedPort = maybePort;
        hasExplicitPort = true;
      }
    }
  }

  parsedHost = parsedHost.trim();
  while (parsedHost.endsWith('/')) {
    parsedHost = parsedHost.substring(0, parsedHost.length - 1);
  }
  if (parsedHost.startsWith('[') && parsedHost.endsWith(']')) {
    parsedHost = parsedHost.substring(1, parsedHost.length - 1);
  }
  return ParsedPeerEndpointInput(
    host: parsedHost,
    port: parsedPort,
    protocol: parsedProtocol,
    hasExplicitProtocol: hasExplicitProtocol,
    hasExplicitPort: hasExplicitPort,
    path: parsedPath,
  );
}

bool _isExplicitRouteProtocolScheme(String scheme) {
  return switch (scheme.trim().toLowerCase()) {
    'tcp' ||
    'udp' ||
    'http' ||
    'https' ||
    'conest+tcp' ||
    'conest+udp' ||
    'conest+http' ||
    'conest+https' ||
    'wss' ||
    'conest+wss' ||
    'borrowed' ||
    'conest+borrowed' => true,
    _ => false,
  };
}

int? _defaultPortForProtocol(PeerRouteProtocol protocol) {
  return switch (protocol) {
    PeerRouteProtocol.http => 80,
    PeerRouteProtocol.https ||
    PeerRouteProtocol.wss ||
    PeerRouteProtocol.borrowed => 443,
    PeerRouteProtocol.tcp || PeerRouteProtocol.udp => null,
  };
}

class PeerRouteHealth {
  const PeerRouteHealth({
    required this.route,
    required this.available,
    required this.latency,
    required this.checkedAt,
    this.relayInstanceId,
    this.error,
  });

  final PeerEndpoint route;
  final bool available;
  final Duration? latency;
  final DateTime checkedAt;
  final String? relayInstanceId;
  final String? error;

  String get summary {
    if (!available) {
      return '${route.label} unavailable';
    }
    final latencyValue = latency;
    if (latencyValue == null) {
      return '${route.label} available';
    }
    return '${route.label} ${latencyValue.inMilliseconds}ms';
  }
}

/// Per-endpoint relay health summary, persisted into the vault. Tracks a
/// sliding window of the most recent attempts (capped at [windowSize]) plus
/// a rolling median of recent observed latencies, so route ranking can
/// down-rank relays that fail consistently or have high tail latency.
class RelayHealthScore {
  RelayHealthScore({
    required this.endpointKey,
    List<RelayAttemptSample> recentSamples = const <RelayAttemptSample>[],
    this.lastSuccessAt,
    this.lastFailureAt,
  }) : recentSamples = List<RelayAttemptSample>.unmodifiable(recentSamples);

  /// Sliding window cap. Keep small so the score reacts to recent reality.
  static const int windowSize = 50;

  /// Number of samples used for the rolling median latency.
  static const int latencyWindowSize = 11;

  final String endpointKey;
  final List<RelayAttemptSample> recentSamples;
  final DateTime? lastSuccessAt;
  final DateTime? lastFailureAt;

  int get recentAttempts => recentSamples.length;
  int get recentSuccesses =>
      recentSamples.where((sample) => sample.succeeded).length;

  double get successRate =>
      recentAttempts == 0 ? 0.0 : recentSuccesses / recentAttempts;

  Duration? get recentMedianLatency {
    final latencies =
        recentSamples.reversed
            .take(latencyWindowSize)
            .map((sample) => sample.latency)
            .whereType<Duration>()
            .map((d) => d.inMicroseconds)
            .toList()
          ..sort();
    if (latencies.isEmpty) {
      return null;
    }
    final mid = latencies.length ~/ 2;
    if (latencies.length.isOdd) {
      return Duration(microseconds: latencies[mid]);
    }
    return Duration(microseconds: (latencies[mid - 1] + latencies[mid]) ~/ 2);
  }

  RelayHealthScore recordAttempt({
    required bool success,
    Duration? latency,
    required DateTime at,
  }) {
    final next = <RelayAttemptSample>[
      ...recentSamples,
      RelayAttemptSample(at: at, succeeded: success, latency: latency),
    ];
    while (next.length > windowSize) {
      next.removeAt(0);
    }
    return RelayHealthScore(
      endpointKey: endpointKey,
      recentSamples: next,
      lastSuccessAt: success ? at : lastSuccessAt,
      lastFailureAt: success ? lastFailureAt : at,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'endpointKey': endpointKey,
      'recentSamples': recentSamples.map((sample) => sample.toJson()).toList(),
      'lastSuccessAt': lastSuccessAt?.toIso8601String(),
      'lastFailureAt': lastFailureAt?.toIso8601String(),
    };
  }

  factory RelayHealthScore.fromJson(Map<String, dynamic> json) {
    final samples = (json['recentSamples'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(RelayAttemptSample.fromJson)
        .toList();
    return RelayHealthScore(
      endpointKey: json['endpointKey'] as String? ?? '',
      recentSamples: samples,
      lastSuccessAt: DateTime.tryParse(json['lastSuccessAt'] as String? ?? ''),
      lastFailureAt: DateTime.tryParse(json['lastFailureAt'] as String? ?? ''),
    );
  }
}

class RelayAttemptSample {
  const RelayAttemptSample({
    required this.at,
    required this.succeeded,
    this.latency,
  });

  final DateTime at;
  final bool succeeded;
  final Duration? latency;

  Map<String, dynamic> toJson() {
    return {
      'at': at.toIso8601String(),
      'succeeded': succeeded,
      if (latency != null) 'latencyMicros': latency!.inMicroseconds,
    };
  }

  factory RelayAttemptSample.fromJson(Map<String, dynamic> json) {
    final micros = json['latencyMicros'];
    return RelayAttemptSample(
      at:
          DateTime.tryParse(json['at'] as String? ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      succeeded: json['succeeded'] as bool? ?? false,
      latency: micros is int ? Duration(microseconds: micros) : null,
    );
  }
}

/// Derives the stable key used to store a [RelayHealthScore] for a given
/// endpoint. Host + port + protocol uniquely identifies a relay route.
String relayHealthEndpointKey(PeerEndpoint endpoint) =>
    '${endpoint.host}:${endpoint.port}:${endpoint.protocol.name}';

List<PeerEndpoint> dedupePeerEndpoints(Iterable<PeerEndpoint> routes) {
  final seen = <String>{};
  final deduped = <PeerEndpoint>[];
  for (final route in routes) {
    if (seen.add(route.routeKey)) {
      deduped.add(route);
    }
  }
  return deduped;
}

/// Keeps at most [maxLan], [maxDirectInternet] and [maxRelay] routes of each
/// kind. With [dropLinkScoped] link-local hosts and zones (169.254, fe80,
/// `%`) are left out: those mean something on one cable only, so they are
/// never saved or taken from a contact. The flag is off for what is read
/// from the vault, which is never trimmed of what it already holds.
List<PeerEndpoint> prunePeerEndpointsByKind(
  Iterable<PeerEndpoint> routes, {
  int maxLan = 6,
  int maxDirectInternet = 4,
  int maxRelay = 4,
  bool dropLinkScoped = false,
}) {
  final deduped = dedupePeerEndpoints(
    dropLinkScoped
        ? routes.where((route) => !isLinkScopedHost(route.host))
        : routes,
  );
  final pruned = <PeerEndpoint>[];
  var lanCount = 0;
  var directInternetCount = 0;
  var relayCount = 0;
  for (final route in deduped) {
    switch (route.kind) {
      case PeerRouteKind.lan:
        if (lanCount >= maxLan) {
          continue;
        }
        lanCount++;
      case PeerRouteKind.directInternet:
        if (directInternetCount >= maxDirectInternet) {
          continue;
        }
        directInternetCount++;
      case PeerRouteKind.relay:
        if (relayCount >= maxRelay) {
          continue;
        }
        relayCount++;
    }
    pruned.add(route);
  }
  return pruned;
}

List<PeerEndpoint> _peerEndpointsFromJsonList(
  List<dynamic> values, {
  required bool expandMissingProtocol,
}) {
  final routes = <PeerEndpoint>[];
  for (final value in values) {
    if (value is! Map<String, dynamic>) {
      debugPrint('Skipping malformed persisted route (not an object): $value');
      continue;
    }
    final PeerEndpoint route;
    try {
      route = PeerEndpoint.fromJson(value);
    } on Object catch (error) {
      // A silently-vanishing route makes "my contact lost its relay" bugs
      // undiagnosable — keep the skip (one bad route must not take down
      // the whole contact) but leave a trace.
      debugPrint(
        'Skipping malformed persisted route '
        '${value['host']}:${value['port']}: $error',
      );
      continue;
    }
    routes.add(route);
    if (expandMissingProtocol && !value.containsKey('protocol')) {
      routes.add(
        PeerEndpoint(
          kind: route.kind,
          host: route.host,
          port: route.port,
          protocol: PeerRouteProtocol.udp,
        ),
      );
    }
  }
  return dedupePeerEndpoints(routes);
}

enum RoutingPreference { lan, online }

enum EffectiveRoutingMode {
  lanFirst,
  lanOnly,
  onlineFirst,
  onlineOnly,
  offline,
}

List<String> normalizeIrohRelayUrls(
  Iterable<String> values, {
  bool rejectInvalid = true,
}) {
  final result = <String>[];
  final seen = <String>{};
  for (final raw in values) {
    final value = raw.trim();
    final uri = Uri.tryParse(value);
    final valid =
        value.isNotEmpty &&
        uri != null &&
        uri.scheme == 'https' &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty &&
        !uri.hasQuery &&
        !uri.hasFragment;
    if (!valid) {
      if (rejectInvalid) {
        throw ArgumentError.value(
          raw,
          'irohRelayUrls',
          'Invalid HTTPS relay URL.',
        );
      }
      continue;
    }
    final canonical = uri.toString();
    if (!seen.add(canonical)) continue;
    if (result.length == 8) {
      if (rejectInvalid) {
        throw ArgumentError(
          'At most eight custom Iroh relay URLs are allowed.',
        );
      }
      break;
    }
    result.add(canonical);
  }
  return List.unmodifiable(result);
}

enum AutoDownloadPreset { low, medium, high, custom }

enum NetworkCostClass { unmetered, metered, roaming, offline }

enum DownloadMediaKind { photo, video, audio, document }

extension AutoDownloadPresetPolicy on AutoDownloadPreset {
  bool allows({
    required String mimeType,
    required int sizeBytes,
    required NetworkCostClass network,
    required bool verifiedContact,
  }) {
    if (!verifiedContact ||
        sizeBytes <= 0 ||
        network == NetworkCostClass.offline) {
      return false;
    }
    final kind = mimeType.startsWith('image/')
        ? DownloadMediaKind.photo
        : mimeType.startsWith('video/')
        ? DownloadMediaKind.video
        : mimeType.startsWith('audio/')
        ? DownloadMediaKind.audio
        : DownloadMediaKind.document;
    const mib = 1024 * 1024;
    final limitMiB = switch ((this, network, kind)) {
      (
        AutoDownloadPreset.low,
        NetworkCostClass.unmetered,
        DownloadMediaKind.photo || DownloadMediaKind.audio,
      ) =>
        2,
      (
        AutoDownloadPreset.low,
        NetworkCostClass.unmetered,
        DownloadMediaKind.document,
      ) =>
        1,
      (
        AutoDownloadPreset.medium,
        NetworkCostClass.unmetered,
        DownloadMediaKind.photo || DownloadMediaKind.audio,
      ) =>
        10,
      (
        AutoDownloadPreset.medium,
        NetworkCostClass.unmetered,
        DownloadMediaKind.video,
      ) =>
        20,
      (
        AutoDownloadPreset.medium,
        NetworkCostClass.unmetered,
        DownloadMediaKind.document,
      ) =>
        5,
      (
        AutoDownloadPreset.medium,
        NetworkCostClass.metered,
        DownloadMediaKind.photo,
      ) =>
        2,
      (
        AutoDownloadPreset.medium,
        NetworkCostClass.metered,
        DownloadMediaKind.video || DownloadMediaKind.audio,
      ) =>
        5,
      (
        AutoDownloadPreset.medium,
        NetworkCostClass.metered,
        DownloadMediaKind.document,
      ) =>
        1,
      (
        AutoDownloadPreset.high,
        NetworkCostClass.unmetered,
        DownloadMediaKind.photo ||
            DownloadMediaKind.audio ||
            DownloadMediaKind.document,
      ) =>
        50,
      (
        AutoDownloadPreset.high,
        NetworkCostClass.unmetered,
        DownloadMediaKind.video,
      ) =>
        100,
      (
        AutoDownloadPreset.high,
        NetworkCostClass.metered,
        DownloadMediaKind.photo || DownloadMediaKind.document,
      ) =>
        10,
      (
        AutoDownloadPreset.high,
        NetworkCostClass.metered,
        DownloadMediaKind.video || DownloadMediaKind.audio,
      ) =>
        20,
      (
        AutoDownloadPreset.high,
        NetworkCostClass.roaming,
        DownloadMediaKind.photo,
      ) =>
        1,
      _ => 0,
    };
    return limitMiB > 0 && sizeBytes <= limitMiB * mib;
  }
}

class GlobalConnectivityPreferences {
  const GlobalConnectivityPreferences({
    this.lanEnabled = true,
    this.cableLinksEnabled = true,
    this.onlineEnabled = true,
    this.irohRelayEnabled = true,
    this.irohRelayUrls = const [],
    this.irohCustomRelaysBulkCapable = false,
    this.autoDownloadPreset = AutoDownloadPreset.medium,
    this.automaticDownloads,
    this.storageReserveEnabled = true,
    this.irohTransferLimitEnabled = true,
    this.shareIdentifyingCarriersWithGroups = false,
    this.contentRefusals = ContentRefusals.none,
    this.circumvention = const CircumventionPreferences(),
    this.syncSpeed = SyncSpeed.steady,
    this.energyBudget = EnergyBudgetSetting.automatic,
    this.coldWakeMinutes = defaultColdWakeMinutes,
    this.coldTransportModes = const {},
    this.shareSettings = false,
    this.settingsChangedAt,
    this.ownDeviceSyncChoice,
    this.settingsClocks = const {},
    this.transportPolicies = const {
      TransportKind.lan: TransportPolicy.automatic,
      TransportKind.iroh: TransportPolicy.automatic,
      TransportKind.conestRelay: TransportPolicy.automatic,
      TransportKind.optical: TransportPolicy.askBeforeUse,
      TransportKind.deltaChat: TransportPolicy.automatic,
      TransportKind.reticulum: TransportPolicy.automatic,
      TransportKind.localSend: TransportPolicy.disabled,
      TransportKind.matrix: TransportPolicy.automatic,
      TransportKind.nostr: TransportPolicy.automatic,
      TransportKind.meshtastic: TransportPolicy.automatic,
      TransportKind.meshCore: TransportPolicy.automatic,
      TransportKind.bitchat: TransportPolicy.automatic,
      TransportKind.tor: TransportPolicy.automatic,
      TransportKind.xmpp: TransportPolicy.automatic,
      TransportKind.telegram: TransportPolicy.automatic,
      TransportKind.discord: TransportPolicy.automatic,
    },
  });

  final bool lanEnabled;

  /// Whether Conest looks for contacts on cables and USB tethering links
  /// (169.254, tethering subnets). Off: no ping, no hints from them.
  final bool cableLinksEnabled;
  final bool onlineEnabled;
  final bool irohRelayEnabled;

  /// Censorship circumvention: private DNS and split TLS greetings (M38).
  final CircumventionPreferences circumvention;

  /// Empty uses Iroh's standard N0 relay set. A non-empty list replaces it.
  final List<String> irohRelayUrls;

  /// The user has explicitly confirmed that every configured custom relay
  /// permits bulk attachment traffic. Public/default relays never inherit
  /// this setting implicitly.
  final bool irohCustomRelaysBulkCapable;
  final AutoDownloadPreset autoDownloadPreset;

  /// Scoped to this profile on this device. Existing profiles keep using
  /// their original preset until they explicitly customize unmetered data.
  final AutomaticDownloads? automaticDownloads;
  final bool storageReserveEnabled;
  final bool irohTransferLimitEnabled;

  /// Whether group members who are not contacts may learn this device's
  /// email and Matrix addresses (they identify a person). Pseudonymous
  /// carriers (Nostr, Tor, radios) are shared with groups regardless.
  final bool shareIdentifyingCarriersWithGroups;

  /// What this device neither sends nor wants over each transport (told
  /// to contacts, who then send it another way).
  final ContentRefusals contentRefusals;

  /// How fast this device syncs with the account's other devices.
  final SyncSpeed syncSpeed;

  /// How much power this device may spend on connections (M25).
  final EnergyBudgetSetting energyBudget;

  /// In cold mode: how often (minutes) this device looks for news; zero is
  /// only when asked.
  final int coldWakeMinutes;

  /// In cold mode: what each transport (by name) does; unlisted are cold.
  final Map<String, ColdTransportMode> coldTransportModes;

  /// This device shares its general settings with the account's other
  /// devices that do too (the newest change wins).
  final bool shareSettings;

  /// When the shared settings last changed (here, or on a device that
  /// shared them).
  final DateTime? settingsChangedAt;
  /// A vault with no explicit choice keeps its original sync behavior.
  final OwnDeviceSyncPrefs? ownDeviceSyncChoice;
  /// Per-key revision of each shared setting. Older vaults have none.
  final Map<String, String> settingsClocks;
  OwnDeviceSyncPrefs get ownDeviceSync =>
      ownDeviceSyncChoice ?? OwnDeviceSyncPrefs.legacy;
  bool get sharesOwnDeviceSettings =>
      shareSettings && ownDeviceSync.allows(SyncCategory.settings);
  final Map<TransportKind, TransportPolicy> transportPolicies;

  bool get anyEnabled => lanEnabled || onlineEnabled;

  TransportPolicy policyFor(TransportKind kind) {
    if (kind == TransportKind.lan && !lanEnabled) {
      return TransportPolicy.disabled;
    }
    if (kind.isOnline && !onlineEnabled) {
      return TransportPolicy.disabled;
    }
    return transportPolicies[kind] ?? TransportPolicy.disabled;
  }

  GlobalConnectivityPreferences copyWith({
    bool? lanEnabled,
    bool? cableLinksEnabled,
    bool? onlineEnabled,
    bool? irohRelayEnabled,
    List<String>? irohRelayUrls,
    bool? irohCustomRelaysBulkCapable,
    AutoDownloadPreset? autoDownloadPreset,
    AutomaticDownloads? automaticDownloads,
    bool? storageReserveEnabled,
    bool? irohTransferLimitEnabled,
    bool? shareIdentifyingCarriersWithGroups,
    ContentRefusals? contentRefusals,
    SyncSpeed? syncSpeed,
    EnergyBudgetSetting? energyBudget,
    int? coldWakeMinutes,
    Map<String, ColdTransportMode>? coldTransportModes,
    bool? shareSettings,
    DateTime? settingsChangedAt,
    bool clearSettingsChangedAt = false,
    OwnDeviceSyncPrefs? ownDeviceSync,
    Map<String, String>? settingsClocks,
    Map<TransportKind, TransportPolicy>? transportPolicies,
    CircumventionPreferences? circumvention,
  }) {
    return GlobalConnectivityPreferences(
      circumvention: circumvention ?? this.circumvention,
      shareSettings: shareSettings ?? this.shareSettings,
      settingsChangedAt: clearSettingsChangedAt
          ? null
          : settingsChangedAt ?? this.settingsChangedAt,
      ownDeviceSyncChoice: ownDeviceSync ?? ownDeviceSyncChoice,
      settingsClocks: settingsClocks ?? this.settingsClocks,
      contentRefusals: contentRefusals ?? this.contentRefusals,
      syncSpeed: syncSpeed ?? this.syncSpeed,
      energyBudget: energyBudget ?? this.energyBudget,
      coldWakeMinutes: coldWakeMinutes ?? this.coldWakeMinutes,
      coldTransportModes: coldTransportModes ?? this.coldTransportModes,
      shareIdentifyingCarriersWithGroups:
          shareIdentifyingCarriersWithGroups ??
          this.shareIdentifyingCarriersWithGroups,
      lanEnabled: lanEnabled ?? this.lanEnabled,
      cableLinksEnabled: cableLinksEnabled ?? this.cableLinksEnabled,
      onlineEnabled: onlineEnabled ?? this.onlineEnabled,
      irohRelayEnabled: irohRelayEnabled ?? this.irohRelayEnabled,
      irohRelayUrls: irohRelayUrls ?? this.irohRelayUrls,
      irohCustomRelaysBulkCapable:
          irohCustomRelaysBulkCapable ?? this.irohCustomRelaysBulkCapable,
      autoDownloadPreset: autoDownloadPreset ?? this.autoDownloadPreset,
      // Older callers use custom to mean an entirely manual receiver.
      // An explicit unmetered policy takes precedence for split settings.
      automaticDownloads: automaticDownloads ??
          (autoDownloadPreset == AutoDownloadPreset.custom
              ? this.automaticDownloads?.withEnabled(false)
              : this.automaticDownloads),
      irohTransferLimitEnabled:
          irohTransferLimitEnabled ?? this.irohTransferLimitEnabled,
      storageReserveEnabled:
          storageReserveEnabled ?? this.storageReserveEnabled,
      transportPolicies: transportPolicies ?? this.transportPolicies,
    );
  }

  Map<String, dynamic> toJson() => {
    'lanEnabled': lanEnabled,
    if (!cableLinksEnabled) 'cableLinksEnabled': false,
    'onlineEnabled': onlineEnabled,
    'irohRelayEnabled': irohRelayEnabled,
    'irohRelayUrls': irohRelayUrls,
    'irohCustomRelaysBulkCapable': irohCustomRelaysBulkCapable,
    'autoDownloadPreset': autoDownloadPreset.name,
    if (automaticDownloads != null)
      'automaticDownloads': automaticDownloads!.toJson(),
    'storageReserveEnabled': storageReserveEnabled,
    'irohTransferLimitEnabled': irohTransferLimitEnabled,
    if (shareIdentifyingCarriersWithGroups)
      'shareIdentifyingCarriersWithGroups': true,
    if (!contentRefusals.isEmpty) 'contentRefusals': contentRefusals.toJson(),
    if (!circumvention.isDefault) 'circumvention': circumvention.toJson(),
    if (syncSpeed != SyncSpeed.steady) 'syncSpeed': syncSpeed.name,
    // The default is left out; a chosen Balanced is stored as such.
    if (energyBudget != EnergyBudgetSetting.automatic)
      'energyBudget': energyBudget.name,
    if (coldWakeMinutes != defaultColdWakeMinutes)
      'coldWakeMinutes': coldWakeMinutes,
    if (coldTransportModes.isNotEmpty)
      'coldTransportModes': {
        for (final entry in coldTransportModes.entries)
          entry.key: entry.value.name,
      },
    if (shareSettings) 'shareSettings': true,
    if (settingsChangedAt != null)
      'settingsChangedAt': settingsChangedAt!.toUtc().toIso8601String(),
    'ownDeviceSync': ?ownDeviceSyncChoice?.toJson(),
    if (settingsClocks.isNotEmpty) 'settingsClocks': settingsClocks,
    'transportPolicies': transportPoliciesToJson(transportPolicies),
    'transportPolicyVersion': currentTransportPolicyVersion,
  };

  factory GlobalConnectivityPreferences.fromJson(Map<String, dynamic> json) {
    final stamp = json['settingsChangedAt'];
    final lanEnabled = json['lanEnabled'] as bool? ?? true;
    final onlineEnabled = json['onlineEnabled'] as bool? ?? true;
    final defaults = defaultTransportPolicies(
      lanEnabled: lanEnabled,
      onlineEnabled: onlineEnabled,
    );
    return GlobalConnectivityPreferences(
      lanEnabled: lanEnabled,
      cableLinksEnabled: json['cableLinksEnabled'] != false,
      onlineEnabled: onlineEnabled,
      storageReserveEnabled: json['storageReserveEnabled'] as bool? ?? true,
      irohTransferLimitEnabled:
          json['irohTransferLimitEnabled'] as bool? ?? true,
      shareIdentifyingCarriersWithGroups:
          json['shareIdentifyingCarriersWithGroups'] == true,
      contentRefusals: ContentRefusals.fromJson(json['contentRefusals']),
      circumvention: CircumventionPreferences.fromJson(json['circumvention']),
      shareSettings: json['shareSettings'] == true,
      settingsChangedAt: stamp is String && stamp.length <= 64
          ? DateTime.tryParse(stamp)?.toUtc()
          : null,
      ownDeviceSyncChoice: json['ownDeviceSync'] == null
          ? null
          : OwnDeviceSyncPrefs.fromJson(json['ownDeviceSync']) ??
                OwnDeviceSyncPrefs.forMode(OwnDeviceSyncMode.independent),
      settingsClocks: {
        if (json['settingsClocks'] case final Map<String, dynamic> clocks)
          for (final key in const [
            'autoDownloadPreset',
            'storageReserveEnabled',
            'irohTransferLimitEnabled',
            'suppressReadReceipts',
          ])
            if (clocks[key] case final String clock when clock.length <= 200)
              key: clock,
      },
      syncSpeed: SyncSpeed.values.firstWhere(
        (value) => value.name == json['syncSpeed'],
        orElse: () => SyncSpeed.steady,
      ),
      energyBudget: EnergyBudgetSetting.parse(json['energyBudget']),
      coldWakeMinutes: normalizeColdWakeMinutes(json['coldWakeMinutes']),
      coldTransportModes: {
        if (json['coldTransportModes'] case final Map<String, dynamic> modes)
          for (final entry in modes.entries.take(64))
            if (entry.key.length <= 40)
              entry.key: ColdTransportMode.parse(entry.value),
      },
      irohRelayEnabled: json['irohRelayEnabled'] as bool? ?? true,
      irohRelayUrls: normalizeIrohRelayUrls(
        (json['irohRelayUrls'] as List<dynamic>? ?? const [])
            .whereType<String>(),
        rejectInvalid: false,
      ),
      irohCustomRelaysBulkCapable:
          json['irohCustomRelaysBulkCapable'] as bool? ?? false,
      automaticDownloads: json.containsKey('automaticDownloads')
          ? AutomaticDownloads.fromJson(json['automaticDownloads'])
          : null,
      autoDownloadPreset:
          AutoDownloadPreset.values
              .where((value) => value.name == json['autoDownloadPreset'])
              .firstOrNull ??
          AutoDownloadPreset.medium,
      transportPolicies: transportPoliciesFromJson(
        json['transportPolicies'],
        defaults: defaults,
        version: json['transportPolicyVersion'] as int? ?? 1,
      ),
    );
  }
}

class ContactRoutingPreferences {
  const ContactRoutingPreferences({
    this.lanEnabled = true,
    this.onlineEnabled = true,
    this.preferred = RoutingPreference.lan,
    this.irohRelayEnabled = true,
    this.carryForContact = false,
    this.privateHolder = const PrivateHolderSettings.legacy(),
    this.contentRefusals = ContentRefusals.none,
    this.transportPolicies = const {
      TransportKind.lan: TransportPolicy.automatic,
      TransportKind.iroh: TransportPolicy.automatic,
      TransportKind.conestRelay: TransportPolicy.automatic,
      TransportKind.optical: TransportPolicy.askBeforeUse,
      TransportKind.deltaChat: TransportPolicy.automatic,
      TransportKind.reticulum: TransportPolicy.automatic,
      TransportKind.localSend: TransportPolicy.disabled,
      TransportKind.matrix: TransportPolicy.automatic,
      TransportKind.nostr: TransportPolicy.automatic,
      TransportKind.meshtastic: TransportPolicy.automatic,
      TransportKind.meshCore: TransportPolicy.automatic,
      TransportKind.bitchat: TransportPolicy.automatic,
      TransportKind.tor: TransportPolicy.automatic,
      TransportKind.xmpp: TransportPolicy.automatic,
      TransportKind.telegram: TransportPolicy.automatic,
      TransportKind.discord: TransportPolicy.automatic,
    },
  });

  final bool lanEnabled;
  final bool onlineEnabled;
  final RoutingPreference preferred;
  final bool irohRelayEnabled;

  /// This device passes on messages this contact sends to people it cannot
  /// reach itself (it learns only which device they are for, size and
  /// time; the content stays sealed for the recipient).
  final bool carryForContact;

  /// Local restrictions on holding sealed traffic for a linked device.
  final PrivateHolderSettings privateHolder;

  /// What is not sent to (nor wanted from) this contact over each
  /// transport, on top of this device's own refusals.
  final ContentRefusals contentRefusals;
  final Map<TransportKind, TransportPolicy> transportPolicies;

  TransportPolicy policyFor(TransportKind kind) {
    if (kind == TransportKind.lan && !lanEnabled) {
      return TransportPolicy.disabled;
    }
    if (kind.isOnline && !onlineEnabled) {
      return TransportPolicy.disabled;
    }
    return transportPolicies[kind] ?? TransportPolicy.disabled;
  }

  TransportPolicy effectivePolicy(
    TransportKind kind,
    GlobalConnectivityPreferences global,
  ) {
    return TransportPlan.combine(global.policyFor(kind), policyFor(kind));
  }

  ContactRoutingPreferences copyWith({
    bool? lanEnabled,
    bool? onlineEnabled,
    RoutingPreference? preferred,
    bool? irohRelayEnabled,
    bool? carryForContact,
    PrivateHolderSettings? privateHolder,
    ContentRefusals? contentRefusals,
    Map<TransportKind, TransportPolicy>? transportPolicies,
  }) {
    return ContactRoutingPreferences(
      contentRefusals: contentRefusals ?? this.contentRefusals,
      lanEnabled: lanEnabled ?? this.lanEnabled,
      onlineEnabled: onlineEnabled ?? this.onlineEnabled,
      preferred: preferred ?? this.preferred,
      irohRelayEnabled: irohRelayEnabled ?? this.irohRelayEnabled,
      carryForContact: carryForContact ?? this.carryForContact,
      privateHolder: privateHolder ?? this.privateHolder,
      transportPolicies: transportPolicies ?? this.transportPolicies,
    );
  }

  /// Resolved routing mode after intersecting with the global kill-switch.
  EffectiveRoutingMode effectiveMode(GlobalConnectivityPreferences global) {
    final lan = global.lanEnabled && lanEnabled;
    final online = global.onlineEnabled && onlineEnabled;
    if (!lan && !online) return EffectiveRoutingMode.offline;
    if (lan && !online) return EffectiveRoutingMode.lanOnly;
    if (!lan && online) return EffectiveRoutingMode.onlineOnly;
    return preferred == RoutingPreference.online
        ? EffectiveRoutingMode.onlineFirst
        : EffectiveRoutingMode.lanFirst;
  }

  Map<String, dynamic> toJson() => {
    'lanEnabled': lanEnabled,
    'onlineEnabled': onlineEnabled,
    'preferred': preferred.name,
    'irohRelayEnabled': irohRelayEnabled,
    if (carryForContact) 'carryForContact': true,
    if (!privateHolder.isLegacy) 'privateHolder': privateHolder.toJson(),
    if (!contentRefusals.isEmpty) 'contentRefusals': contentRefusals.toJson(),
    'transportPolicies': transportPoliciesToJson(transportPolicies),
    'transportPolicyVersion': currentTransportPolicyVersion,
  };

  factory ContactRoutingPreferences.fromJson(Map<String, dynamic> json) {
    final preferredRaw = json['preferred'] as String?;
    final preferred = RoutingPreference.values
        .where((p) => p.name == preferredRaw)
        .firstOrNull;
    final lanEnabled = json['lanEnabled'] as bool? ?? true;
    final onlineEnabled = json['onlineEnabled'] as bool? ?? true;
    final defaults = defaultTransportPolicies(
      lanEnabled: lanEnabled,
      onlineEnabled: onlineEnabled,
    );
    return ContactRoutingPreferences(
      lanEnabled: lanEnabled,
      onlineEnabled: onlineEnabled,
      preferred: preferred ?? RoutingPreference.lan,
      irohRelayEnabled: json['irohRelayEnabled'] as bool? ?? true,
      carryForContact: json['carryForContact'] == true,
      privateHolder: PrivateHolderSettings.fromJson(json),
      contentRefusals: ContentRefusals.fromJson(json['contentRefusals']),
      transportPolicies: transportPoliciesFromJson(
        json['transportPolicies'],
        defaults: defaults,
        version: json['transportPolicyVersion'] as int? ?? 1,
      ),
    );
  }
}

class IdentityRecord {
  IdentityRecord({
    required this.accountId,
    required this.deviceId,
    required this.displayName,
    required this.bio,
    required this.pairingNonce,
    required this.pairingEpochMs,
    required this.publicKeyBase64,
    required this.privateKeyBase64,
    required this.configuredRelays,
    required this.localRelayPort,
    required this.relayModeEnabled,
    required this.autoUseContactRelays,
    required this.notificationsEnabled,
    required this.androidBackgroundRuntimeEnabled,
    this.androidBackgroundCallsEnabled = false,
    this.androidBackgroundDefaultApplied = false,
    this.batteryExemptionAskedAt,
    this.desktopCloseToTray = true,
    this.desktopStartAtLogin = false,
    this.notificationPreview = NotificationPreview.full,
    // Calls exist only in builds compiled with call media (nightly/debug);
    // there they are on unless the user opts out.
    this.experimentalVoiceCallsEnabled = true,
    this.voiceNoiseSuppressionEnabled = true,
    this.voiceSettings = const VoiceSettings(),
    this.quietHours = const QuietHours(),
    this.advertisedFeatureCapabilities,
    required this.suppressReadReceipts,
    this.connectivity = const GlobalConnectivityPreferences(),
    required this.lanAddresses,
    required this.safetyNumber,
    required this.createdAt,
    this.signingPublicKeyBase64,
    this.signingPrivateKeyBase64,
    this.irohEndpointId,
    this.accountKeyPublicBase64,
    this.accountKeyPrivateBase64,
    this.accountUpgrade,
    this.accountDeviceList,
    this.ownDeviceTouchDays = defaultOwnDeviceTouchDays,
  });

  /// After how many days out of touch with this account's other devices a
  /// device is unconfirmed (nothing syncs with it until the user says it
  /// is still theirs).
  final int ownDeviceTouchDays;
  static const int defaultOwnDeviceTouchDays = 7;

  final String accountId;
  final String deviceId;
  final String displayName;
  final String bio;
  final String pairingNonce;
  final int pairingEpochMs;
  final String publicKeyBase64;
  final String privateKeyBase64;
  final List<PeerEndpoint> configuredRelays;
  final int localRelayPort;
  final bool relayModeEnabled;
  final bool autoUseContactRelays;
  final bool notificationsEnabled;
  final bool androidBackgroundRuntimeEnabled;
  final bool androidBackgroundCallsEnabled;

  /// Receiving in the background was turned on once by default (Android,
  /// v0.4.2): a device turned off after that stays off.
  final bool androidBackgroundDefaultApplied;

  /// When this device was asked to leave Conest out of battery optimisation
  /// (asked once; Settings can ask again).
  final DateTime? batteryExemptionAskedAt;

  /// Desktops: closing the window keeps Conest running in the tray (where
  /// there is one).
  final bool desktopCloseToTray;

  /// Desktops: Conest starts when the user logs in, hidden in the tray.
  final bool desktopStartAtLogin;

  /// What message notifications show (privacy on shared or locked screens).
  final NotificationPreview notificationPreview;
  final bool experimentalVoiceCallsEnabled;
  final bool voiceNoiseSuppressionEnabled;

  /// Settings → Voice (devices, volumes, processing, input mode).
  final VoiceSettings voiceSettings;

  /// Notifications without sound at night (or as set).
  final QuietHours quietHours;

  /// Capability names last sent to contacts. When this build's capabilities
  /// differ (an update added or removed one), contacts are told again.
  /// Null for vaults written before this was tracked.
  final List<String>? advertisedFeatureCapabilities;
  final bool suppressReadReceipts;
  final GlobalConnectivityPreferences connectivity;
  final List<String> lanAddresses;
  final String safetyNumber;
  final DateTime createdAt;
  final String? signingPublicKeyBase64;
  final String? signingPrivateKeyBase64;
  final String? irohEndpointId;

  /// The account key (M29), once this identity has one: every linked
  /// device holds it.
  final String? accountKeyPublicBase64;
  final String? accountKeyPrivateBase64;

  /// How this identity joined its account key (sent to contacts).
  final Map<String, Object?>? accountUpgrade;

  /// The account's current signed device list (sent to contacts).
  final Map<String, Object?>? accountDeviceList;

  String get deviceIdShort => deviceId.substring(0, 8);
  String get shortSafetyNumber => _truncateSafetyNumber(safetyNumber);
  bool get hasInternetRelay => configuredRelays.isNotEmpty;
  bool get hasTransportIdentity =>
      signingPublicKeyBase64?.isNotEmpty == true &&
      signingPrivateKeyBase64?.isNotEmpty == true;
  PeerEndpoint? get primaryRelayRoute =>
      hasInternetRelay ? configuredRelays.first : null;
  String? get internetRelayHost => primaryRelayRoute?.host;
  int? get internetRelayPort => primaryRelayRoute?.port;

  List<PeerEndpoint> get advertisedRouteHints {
    final routes = <PeerEndpoint>[];
    for (final host in lanAddresses) {
      routes.add(
        PeerEndpoint(kind: PeerRouteKind.lan, host: host, port: localRelayPort),
      );
      routes.add(
        PeerEndpoint(
          kind: PeerRouteKind.lan,
          host: host,
          port: localRelayPort,
          protocol: PeerRouteProtocol.udp,
        ),
      );
    }
    routes.addAll(configuredRelays);
    return dedupePeerEndpoints(routes);
  }

  IdentityRecord copyWith({
    // Only linking changes it: the device joins its account.
    String? accountId,
    String? displayName,
    String? bio,
    String? pairingNonce,
    int? pairingEpochMs,
    List<PeerEndpoint>? configuredRelays,
    int? localRelayPort,
    bool? relayModeEnabled,
    bool? autoUseContactRelays,
    bool? notificationsEnabled,
    bool? androidBackgroundRuntimeEnabled,
    bool? androidBackgroundCallsEnabled,
    bool? androidBackgroundDefaultApplied,
    DateTime? batteryExemptionAskedAt,
    bool? desktopCloseToTray,
    bool? desktopStartAtLogin,
    NotificationPreview? notificationPreview,
    bool? experimentalVoiceCallsEnabled,
    bool? voiceNoiseSuppressionEnabled,
    VoiceSettings? voiceSettings,
    QuietHours? quietHours,
    List<String>? advertisedFeatureCapabilities,
    bool? suppressReadReceipts,
    GlobalConnectivityPreferences? connectivity,
    List<String>? lanAddresses,
    String? signingPublicKeyBase64,
    String? signingPrivateKeyBase64,
    String? irohEndpointId,
    String? accountKeyPublicBase64,
    String? accountKeyPrivateBase64,
    Map<String, Object?>? accountUpgrade,
    bool clearAccountUpgrade = false,
    Map<String, Object?>? accountDeviceList,
    int? ownDeviceTouchDays,
  }) {
    return IdentityRecord(
      accountId: accountId ?? this.accountId,
      deviceId: deviceId,
      displayName: displayName ?? this.displayName,
      bio: bio ?? this.bio,
      pairingNonce: pairingNonce ?? this.pairingNonce,
      pairingEpochMs: pairingEpochMs ?? this.pairingEpochMs,
      publicKeyBase64: publicKeyBase64,
      privateKeyBase64: privateKeyBase64,
      configuredRelays: configuredRelays ?? this.configuredRelays,
      localRelayPort: localRelayPort ?? this.localRelayPort,
      relayModeEnabled: relayModeEnabled ?? this.relayModeEnabled,
      autoUseContactRelays: autoUseContactRelays ?? this.autoUseContactRelays,
      notificationsEnabled: notificationsEnabled ?? this.notificationsEnabled,
      androidBackgroundRuntimeEnabled:
          androidBackgroundRuntimeEnabled ??
          this.androidBackgroundRuntimeEnabled,
      androidBackgroundCallsEnabled:
          androidBackgroundCallsEnabled ?? this.androidBackgroundCallsEnabled,
      androidBackgroundDefaultApplied:
          androidBackgroundDefaultApplied ??
          this.androidBackgroundDefaultApplied,
      batteryExemptionAskedAt:
          batteryExemptionAskedAt ?? this.batteryExemptionAskedAt,
      desktopCloseToTray: desktopCloseToTray ?? this.desktopCloseToTray,
      desktopStartAtLogin: desktopStartAtLogin ?? this.desktopStartAtLogin,
      notificationPreview: notificationPreview ?? this.notificationPreview,
      experimentalVoiceCallsEnabled:
          experimentalVoiceCallsEnabled ?? this.experimentalVoiceCallsEnabled,
      voiceNoiseSuppressionEnabled:
          voiceNoiseSuppressionEnabled ?? this.voiceNoiseSuppressionEnabled,
      voiceSettings: voiceSettings ?? this.voiceSettings,
      quietHours: quietHours ?? this.quietHours,
      advertisedFeatureCapabilities:
          advertisedFeatureCapabilities ?? this.advertisedFeatureCapabilities,
      suppressReadReceipts: suppressReadReceipts ?? this.suppressReadReceipts,
      connectivity: connectivity ?? this.connectivity,
      lanAddresses: lanAddresses ?? this.lanAddresses,
      safetyNumber: safetyNumber,
      createdAt: createdAt,
      signingPublicKeyBase64:
          signingPublicKeyBase64 ?? this.signingPublicKeyBase64,
      signingPrivateKeyBase64:
          signingPrivateKeyBase64 ?? this.signingPrivateKeyBase64,
      irohEndpointId: irohEndpointId ?? this.irohEndpointId,
      accountKeyPublicBase64:
          accountKeyPublicBase64 ?? this.accountKeyPublicBase64,
      accountKeyPrivateBase64:
          accountKeyPrivateBase64 ?? this.accountKeyPrivateBase64,
      accountUpgrade: clearAccountUpgrade ? null : accountUpgrade ?? this.accountUpgrade,
      accountDeviceList: accountDeviceList ?? this.accountDeviceList,
      ownDeviceTouchDays: ownDeviceTouchDays ?? this.ownDeviceTouchDays,
    );
  }

  Map<String, dynamic> toJson() => _capture(false);

  Map<String, dynamic> _capture(bool worker) {
    return {
      'accountId': accountId,
      'deviceId': deviceId,
      'displayName': displayName,
      'bio': bio,
      'pairingNonce': pairingNonce,
      'pairingEpochMs': pairingEpochMs,
      'publicKeyBase64': publicKeyBase64,
      'privateKeyBase64': privateKeyBase64,
      'configuredRelays': configuredRelays
          .map((route) => route.toJson())
          .toList(),
      'localRelayPort': localRelayPort,
      'relayModeEnabled': relayModeEnabled,
      'autoUseContactRelays': autoUseContactRelays,
      'notificationsEnabled': notificationsEnabled,
      'androidBackgroundRuntimeEnabled': androidBackgroundRuntimeEnabled,
      'androidBackgroundCallsEnabled': androidBackgroundCallsEnabled,
      'androidBackgroundDefaultApplied': androidBackgroundDefaultApplied,
      'desktopCloseToTray': desktopCloseToTray,
      'desktopStartAtLogin': desktopStartAtLogin,
      'notificationPreview': notificationPreview.name,
      if (batteryExemptionAskedAt != null)
        'batteryExemptionAskedAt': batteryExemptionAskedAt!
            .toUtc()
            .toIso8601String(),
      'experimentalVoiceCallsEnabled': experimentalVoiceCallsEnabled,
      'voiceNoiseSuppressionEnabled': voiceNoiseSuppressionEnabled,
      'voiceSettings': voiceSettings.toJson(),
      'quietHours': quietHours.toJson(),
      if (advertisedFeatureCapabilities != null)
        'advertisedFeatureCapabilities': advertisedFeatureCapabilities,
      'suppressReadReceipts': suppressReadReceipts,
      'connectivity': connectivity.toJson(),
      'lanAddresses': worker
          ? VaultSnapshot._workerStrings(lanAddresses)
          : lanAddresses,
      'safetyNumber': safetyNumber,
      'createdAt': createdAt.toIso8601String(),
      if (signingPublicKeyBase64 != null)
        'signingPublicKeyBase64': signingPublicKeyBase64,
      if (signingPrivateKeyBase64 != null)
        'signingPrivateKeyBase64': signingPrivateKeyBase64,
      if (irohEndpointId != null) 'irohEndpointId': irohEndpointId,
      if (accountKeyPublicBase64 != null)
        'accountKeyPublic': accountKeyPublicBase64,
      if (accountKeyPrivateBase64 != null)
        'accountKeyPrivate': accountKeyPrivateBase64,
      if (accountUpgrade != null) 'accountUpgrade': accountUpgrade,
      if (accountDeviceList != null) 'accountDeviceList': accountDeviceList,
      if (ownDeviceTouchDays != defaultOwnDeviceTouchDays)
        'ownDeviceTouchDays': ownDeviceTouchDays,
    };
  }

  factory IdentityRecord.fromJson(Map<String, dynamic> json) {
    final legacyRelayHost = json['relayHost'] as String?;
    final legacyRelayPort = json['relayPort'] as int?;
    final configuredRelays = _peerEndpointsFromJsonList(
      json['configuredRelays'] as List<dynamic>? ?? const [],
      expandMissingProtocol: true,
    ).where((route) => route.kind == PeerRouteKind.relay).toList();
    final legacyInternetRelayHost = json['internetRelayHost'] as String?;
    final legacyInternetRelayPort = json['internetRelayPort'] as int?;
    if (configuredRelays.isEmpty) {
      final host = legacyInternetRelayHost ?? legacyRelayHost;
      final port = legacyInternetRelayPort ?? legacyRelayPort;
      if (host != null && host.isNotEmpty && port != null) {
        configuredRelays.add(
          PeerEndpoint.normalized(
            kind: PeerRouteKind.relay,
            host: host,
            port: port,
          ),
        );
        configuredRelays.add(
          PeerEndpoint.normalized(
            kind: PeerRouteKind.relay,
            host: host,
            port: port,
            protocol: PeerRouteProtocol.udp,
          ),
        );
      }
    }
    final createdAt = DateTime.parse(json['createdAt'] as String);
    return IdentityRecord(
      accountId: json['accountId'] as String,
      deviceId: json['deviceId'] as String,
      displayName: json['displayName'] as String,
      bio: json['bio'] as String? ?? '',
      pairingNonce: json['pairingNonce'] as String? ?? 'legacy',
      pairingEpochMs:
          json['pairingEpochMs'] as int? ?? createdAt.millisecondsSinceEpoch,
      publicKeyBase64: json['publicKeyBase64'] as String,
      privateKeyBase64: json['privateKeyBase64'] as String,
      configuredRelays: dedupePeerEndpoints(configuredRelays),
      localRelayPort:
          json['localRelayPort'] as int? ?? legacyRelayPort ?? defaultRelayPort,
      relayModeEnabled: json['relayModeEnabled'] as bool? ?? true,
      autoUseContactRelays: json['autoUseContactRelays'] as bool? ?? true,
      notificationsEnabled: json['notificationsEnabled'] as bool? ?? true,
      androidBackgroundRuntimeEnabled:
          json['androidBackgroundRuntimeEnabled'] as bool? ?? false,
      androidBackgroundCallsEnabled:
          json['androidBackgroundCallsEnabled'] as bool? ?? false,
      androidBackgroundDefaultApplied:
          json['androidBackgroundDefaultApplied'] as bool? ?? false,
      desktopCloseToTray: json['desktopCloseToTray'] as bool? ?? true,
      desktopStartAtLogin: json['desktopStartAtLogin'] as bool? ?? false,
      notificationPreview:
          NotificationPreview.values.asNameMap()[json['notificationPreview']] ??
          NotificationPreview.full,
      batteryExemptionAskedAt: DateTime.tryParse(
        json['batteryExemptionAskedAt'] as String? ?? '',
      ),
      experimentalVoiceCallsEnabled:
          json['experimentalVoiceCallsEnabled'] as bool? ?? true,
      voiceNoiseSuppressionEnabled:
          json['voiceNoiseSuppressionEnabled'] as bool? ?? true,
      voiceSettings: VoiceSettings.fromJson(json['voiceSettings']),
      quietHours: QuietHours.fromJson(json['quietHours']),
      advertisedFeatureCapabilities:
          (json['advertisedFeatureCapabilities'] as List?)
              ?.whereType<String>()
              .toList(growable: false),
      suppressReadReceipts: json['suppressReadReceipts'] as bool? ?? false,
      connectivity: json['connectivity'] is Map<String, dynamic>
          ? GlobalConnectivityPreferences.fromJson(
              json['connectivity'] as Map<String, dynamic>,
            )
          : const GlobalConnectivityPreferences(),
      lanAddresses: (json['lanAddresses'] as List<dynamic>? ?? const [])
          .cast<String>(),
      safetyNumber: json['safetyNumber'] as String,
      createdAt: createdAt,
      signingPublicKeyBase64: json['signingPublicKeyBase64'] as String?,
      signingPrivateKeyBase64: json['signingPrivateKeyBase64'] as String?,
      irohEndpointId: json['irohEndpointId'] as String?,
      accountKeyPublicBase64: json['accountKeyPublic'] as String?,
      accountKeyPrivateBase64: json['accountKeyPrivate'] as String?,
      accountUpgrade: json['accountUpgrade'] is Map<String, dynamic>
          ? json['accountUpgrade'] as Map<String, dynamic>
          : null,
      accountDeviceList: json['accountDeviceList'] is Map<String, dynamic>
          ? json['accountDeviceList'] as Map<String, dynamic>
          : null,
      ownDeviceTouchDays: switch (json['ownDeviceTouchDays']) {
        final int days when days >= 1 && days <= 365 => days,
        _ => defaultOwnDeviceTouchDays,
      },
    );
  }
}

class ContactInvite {
  ContactInvite({
    required this.version,
    required this.accountId,
    required this.deviceId,
    required this.displayName,
    required this.bio,
    required this.pairingNonce,
    required this.pairingEpochMs,
    required this.relayCapable,
    required this.publicKeyBase64,
    required this.routeHints,
    this.signingPublicKeyBase64,
    this.irohEndpointId,
    this.capabilities = const <TransportKind>[],
    this.signatureBase64,
    this.carrierHints = const <TransportKind, String>{},
    this.carrierHintsSignatureBase64,
  });

  final int version;
  final String accountId;
  final String deviceId;
  final String displayName;
  final String bio;
  final String pairingNonce;
  final int pairingEpochMs;
  final bool relayCapable;
  final String publicKeyBase64;
  final List<PeerEndpoint> routeHints;
  final String? signingPublicKeyBase64;
  final String? irohEndpointId;
  final List<TransportKind> capabilities;
  final String? signatureBase64;

  /// Carrier addresses (Nostr, email, Matrix, Tor, mesh) a contact can be
  /// first reached on, signed separately ([carrierHintsSignatureBase64]) so
  /// the ci6 part stays readable by older builds that receive it bare.
  final Map<TransportKind, String> carrierHints;
  final String? carrierHintsSignatureBase64;

  /// Most carrier hints an invite carries, and their longest address.
  static const int maxCarrierHints = 12;
  static const int maxCarrierHintLength = 1024;

  bool get usesSignedFormat =>
      version >= 6 && signingPublicKeyBase64?.isNotEmpty == true;

  /// Whether [encodePayload] gives the extended ci7 form.
  bool get hasSignedCarrierHints =>
      usesSignedFormat &&
      carrierHints.isNotEmpty &&
      carrierHintsSignatureBase64?.isNotEmpty == true;

  /// The same invite with signed carrier hints.
  ContactInvite copyWithCarrierHints(
    Map<TransportKind, String> hints,
    String signature,
  ) => ContactInvite(
    version: version,
    accountId: accountId,
    deviceId: deviceId,
    displayName: displayName,
    bio: bio,
    pairingNonce: pairingNonce,
    pairingEpochMs: pairingEpochMs,
    relayCapable: relayCapable,
    publicKeyBase64: publicKeyBase64,
    routeHints: routeHints,
    signingPublicKeyBase64: signingPublicKeyBase64,
    irohEndpointId: irohEndpointId,
    capabilities: capabilities,
    signatureBase64: signatureBase64,
    carrierHints: Map.unmodifiable(hints),
    carrierHintsSignatureBase64: signature,
  );

  String _encodedCarrierHints() {
    final entries =
        carrierHints.entries
            .map(
              (entry) =>
                  '${entry.key.name}=${Uri.encodeComponent(entry.value)}',
            )
            .toList()
          ..sort();
    return entries.join(',');
  }

  /// Text covered by the carrier hints' Ed25519 signature: bound to this
  /// device and its key, so hints cannot be moved to another invite.
  String carrierHintsSigningPayload() =>
      'conest.invite.carriers.v1|$deviceId|$publicKeyBase64|'
      '${signatureBase64 ?? ''}|${_encodedCarrierHints()}';

  /// The invite as every version reads it: ci6 (or ci5) without hints.
  String encodeCompatiblePayload() => usesSignedFormat
      ? _encodeSignedCompactPayload()
      : _encodeCompactPayload();

  ContactInvite copyWithSignature(String signature) => ContactInvite(
    version: version,
    accountId: accountId,
    deviceId: deviceId,
    displayName: displayName,
    bio: bio,
    pairingNonce: pairingNonce,
    pairingEpochMs: pairingEpochMs,
    relayCapable: relayCapable,
    publicKeyBase64: publicKeyBase64,
    routeHints: routeHints,
    signingPublicKeyBase64: signingPublicKeyBase64,
    irohEndpointId: irohEndpointId,
    capabilities: capabilities,
    signatureBase64: signature,
    carrierHints: carrierHints,
    carrierHintsSignatureBase64: carrierHintsSignatureBase64,
  );

  Map<String, dynamic> toJson() {
    return {
      'version': version,
      'accountId': accountId,
      'deviceId': deviceId,
      'displayName': displayName,
      'bio': bio,
      'pairingNonce': pairingNonce,
      'pairingEpochMs': pairingEpochMs,
      'relayCapable': relayCapable,
      'publicKeyBase64': publicKeyBase64,
      'routeHints': routeHints.map((route) => route.toJson()).toList(),
      if (signingPublicKeyBase64 != null)
        'signingPublicKeyBase64': signingPublicKeyBase64,
      if (irohEndpointId != null) 'irohEndpointId': irohEndpointId,
      if (capabilities.isNotEmpty)
        'capabilities': capabilities.map((entry) => entry.name).toList(),
      if (signatureBase64 != null) 'signatureBase64': signatureBase64,
    };
  }

  /// The extended ci7 form when carrier hints are signed (read by 0.3.12
  /// and later), otherwise the compatible form.
  String encodePayload() {
    if (!hasSignedCarrierHints) return encodeCompatiblePayload();
    return [
      'ci7',
      _encodeSignedCompactPayload().substring(4),
      _encodedCarrierHints(),
      carrierHintsSignatureBase64!,
    ].join('|');
  }

  /// Canonical text covered by the ci6 Ed25519 signature.
  String signingPayload() {
    if (!usesSignedFormat) {
      throw StateError('Only ci6 invites have a signing payload.');
    }
    return _encodeSignedCompactPayload(includeSignature: false);
  }

  String encodeLegacyPayload() {
    return base64Url.encode(utf8.encode(jsonEncode(toJson())));
  }

  String _encodeCompactPayload() {
    final routes = routeHints.map(_encodeCompactRoute).join(';');
    return [
      'ci5',
      version.toString(),
      accountId,
      deviceId,
      Uri.encodeComponent(displayName),
      Uri.encodeComponent(bio),
      pairingNonce,
      pairingEpochMs.toRadixString(36),
      relayCapable ? '1' : '0',
      publicKeyBase64,
      routes,
    ].join('|');
  }

  String _encodeSignedCompactPayload({bool includeSignature = true}) {
    final routes = routeHints.map(_encodeCompactRoute).join(';');
    final values = <String>[
      'ci6',
      version.toString(),
      accountId,
      deviceId,
      Uri.encodeComponent(displayName),
      Uri.encodeComponent(bio),
      pairingNonce,
      pairingEpochMs.toRadixString(36),
      relayCapable ? '1' : '0',
      publicKeyBase64,
      signingPublicKeyBase64 ?? '',
      Uri.encodeComponent(irohEndpointId ?? ''),
      capabilities.map((entry) => entry.name).join(','),
      routes,
    ];
    if (includeSignature) values.add(signatureBase64 ?? '');
    return values.join('|');
  }

  factory ContactInvite.fromJson(Map<String, dynamic> json) {
    final routeHints = _peerEndpointsFromJsonList(
      json['routeHints'] as List<dynamic>? ?? const [],
      expandMissingProtocol: true,
    );
    final legacyRelayHost = json['relayHost'] as String?;
    final legacyRelayPort = json['relayPort'] as int?;
    if (routeHints.isEmpty &&
        legacyRelayHost != null &&
        legacyRelayHost.isNotEmpty &&
        legacyRelayPort != null) {
      routeHints.add(
        PeerEndpoint.normalized(
          kind: PeerRouteKind.relay,
          host: legacyRelayHost,
          port: legacyRelayPort,
        ),
      );
      routeHints.add(
        PeerEndpoint.normalized(
          kind: PeerRouteKind.relay,
          host: legacyRelayHost,
          port: legacyRelayPort,
          protocol: PeerRouteProtocol.udp,
        ),
      );
    }
    return _validatedContactInvite(
      ContactInvite(
        version: json['version'] as int? ?? 1,
        accountId: json['accountId'] as String,
        deviceId: json['deviceId'] as String,
        displayName: json['displayName'] as String,
        bio: json['bio'] as String? ?? '',
        pairingNonce: json['pairingNonce'] as String? ?? '',
        pairingEpochMs: json['pairingEpochMs'] as int? ?? 0,
        relayCapable: json['relayCapable'] as bool? ?? true,
        publicKeyBase64: json['publicKeyBase64'] as String,
        routeHints: routeHints,
        signingPublicKeyBase64: json['signingPublicKeyBase64'] as String?,
        irohEndpointId: json['irohEndpointId'] as String?,
        capabilities: (json['capabilities'] as List<dynamic>? ?? const [])
            .whereType<String>()
            .map(
              (name) => TransportKind.values
                  .where((entry) => entry.name == name)
                  .firstOrNull,
            )
            .nonNulls
            .toList(growable: false),
        signatureBase64: json['signatureBase64'] as String?,
      ),
    );
  }

  factory ContactInvite.decodePayload(String payload) {
    final normalized = payload.trim();
    if (normalized.startsWith('ci7|')) {
      return _decodeExtendedPayload(normalized);
    }
    if (normalized.startsWith('ci6|')) {
      return _decodeSignedCompactPayload(normalized);
    }
    if (normalized.startsWith('ci5|')) {
      return _decodeCompactPayload(normalized);
    }
    final decoded = utf8.decode(
      base64Url.decode(base64Url.normalize(normalized)),
    );
    final json = jsonDecode(decoded) as Map<String, dynamic>;
    return ContactInvite.fromJson(json);
  }

  static ContactInvite? tryDecodePayload(String payload) {
    try {
      return ContactInvite.decodePayload(payload);
    } catch (_) {
      return null;
    }
  }

  static ContactInvite _decodeCompactPayload(String payload) {
    final parts = payload.split('|');
    if (parts.length < 10 || parts.first != 'ci5') {
      throw const FormatException('Invalid compact invite payload.');
    }
    final routes = parts.length > 10 ? parts.sublist(10).join('|') : '';
    return _validatedContactInvite(
      ContactInvite(
        version: int.tryParse(parts[1]) ?? 5,
        accountId: parts[2],
        deviceId: parts[3],
        displayName: Uri.decodeComponent(parts[4]),
        bio: Uri.decodeComponent(parts[5]),
        pairingNonce: parts[6],
        pairingEpochMs: int.tryParse(parts[7], radix: 36) ?? 0,
        relayCapable: parts[8] == '1',
        publicKeyBase64: parts[9],
        routeHints: dedupePeerEndpoints(
          routes.isEmpty
              ? const <PeerEndpoint>[]
              : routes
                    .split(';')
                    .map(_decodeCompactRoute)
                    .nonNulls
                    .toList(growable: false),
        ),
      ),
    );
  }

  static ContactInvite _decodeExtendedPayload(String payload) {
    final parts = payload.split('|');
    if (parts.length != 17 || parts.first != 'ci7') {
      throw const FormatException('Invalid extended invite payload.');
    }
    final base = _decodeSignedCompactPayload(
      ['ci6', ...parts.sublist(1, 15)].join('|'),
    );
    final hints = <TransportKind, String>{};
    for (final entry in parts[15].split(',')) {
      if (entry.isEmpty) continue;
      final split = entry.indexOf('=');
      if (split <= 0) throw const FormatException('Invalid carrier hint.');
      final kind = TransportKind.values
          .where((kind) => kind.name == entry.substring(0, split))
          .firstOrNull;
      final address = Uri.decodeComponent(entry.substring(split + 1));
      // Kinds a newer build added are skipped here but stay in the signed
      // text kept below.
      if (kind == null || !kind.isCarrier) continue;
      if (address.isEmpty ||
          address.length > maxCarrierHintLength ||
          address.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f)) {
        throw const FormatException('Invalid carrier hint.');
      }
      hints[kind] = address;
    }
    if (hints.length > maxCarrierHints) {
      throw const FormatException('Too many carrier hints.');
    }
    return _ExtendedContactInvite(
      base.copyWithCarrierHints(hints, parts[16]),
      signedHints: parts[15],
    );
  }

  static ContactInvite _decodeSignedCompactPayload(String payload) {
    final parts = payload.split('|');
    if (parts.length != 15 || parts.first != 'ci6') {
      throw const FormatException('Invalid signed compact invite payload.');
    }
    final capabilities = parts[12]
        .split(',')
        .where((value) => value.isNotEmpty)
        .map(
          (name) => TransportKind.values
              .where((entry) => entry.name == name)
              .firstOrNull,
        )
        .nonNulls
        .toList(growable: false);
    return _validatedContactInvite(
      ContactInvite(
        version: int.tryParse(parts[1]) ?? 6,
        accountId: parts[2],
        deviceId: parts[3],
        displayName: Uri.decodeComponent(parts[4]),
        bio: Uri.decodeComponent(parts[5]),
        pairingNonce: parts[6],
        pairingEpochMs: int.tryParse(parts[7], radix: 36) ?? 0,
        relayCapable: parts[8] == '1',
        publicKeyBase64: parts[9],
        signingPublicKeyBase64: parts[10],
        irohEndpointId: Uri.decodeComponent(parts[11]),
        capabilities: capabilities,
        routeHints: dedupePeerEndpoints(
          parts[13].isEmpty
              ? const <PeerEndpoint>[]
              : parts[13]
                    .split(';')
                    .map(_decodeCompactRoute)
                    .nonNulls
                    .toList(growable: false),
        ),
        signatureBase64: parts[14],
      ),
    );
  }
}

/// A decoded ci7 invite, keeping the hints text exactly as signed (it may
/// name carrier kinds this build skips).
class _ExtendedContactInvite extends ContactInvite {
  _ExtendedContactInvite(ContactInvite invite, {required this.signedHints})
    : super(
        version: invite.version,
        accountId: invite.accountId,
        deviceId: invite.deviceId,
        displayName: invite.displayName,
        bio: invite.bio,
        pairingNonce: invite.pairingNonce,
        pairingEpochMs: invite.pairingEpochMs,
        relayCapable: invite.relayCapable,
        publicKeyBase64: invite.publicKeyBase64,
        routeHints: invite.routeHints,
        signingPublicKeyBase64: invite.signingPublicKeyBase64,
        irohEndpointId: invite.irohEndpointId,
        capabilities: invite.capabilities,
        signatureBase64: invite.signatureBase64,
        carrierHints: invite.carrierHints,
        carrierHintsSignatureBase64: invite.carrierHintsSignatureBase64,
      );

  final String signedHints;

  @override
  String carrierHintsSigningPayload() =>
      'conest.invite.carriers.v1|$deviceId|$publicKeyBase64|'
      '${signatureBase64 ?? ''}|$signedHints';

  @override
  String encodePayload() => hasSignedCarrierHints
      ? [
          'ci7',
          encodeCompatiblePayload().substring(4),
          signedHints,
          carrierHintsSignatureBase64!,
        ].join('|')
      : encodeCompatiblePayload();
}

ContactInvite _validatedContactInvite(ContactInvite invite) {
  bool safeIdentifier(String value) =>
      value.isNotEmpty &&
      value.length <= 128 &&
      !RegExp(r'[\x00-\x1f\x7f]').hasMatch(value);
  if (invite.version < 1 || invite.version > 16) {
    throw const FormatException('Unsupported contact invite version.');
  }
  if (!safeIdentifier(invite.accountId) ||
      !safeIdentifier(invite.deviceId) ||
      invite.displayName.trim().isEmpty ||
      invite.displayName.length > 80 ||
      invite.bio.length > 512 ||
      invite.pairingNonce.length > 128 ||
      invite.pairingEpochMs < 0 ||
      invite.routeHints.length > 8) {
    throw const FormatException('Contact invite fields are out of range.');
  }
  final keyBytes = base64Decode(invite.publicKeyBase64);
  if (keyBytes.length != 32) {
    throw const FormatException('Contact invite public key must be 32 bytes.');
  }
  if (invite.version >= 6) {
    final signingKey = base64Decode(invite.signingPublicKeyBase64 ?? '');
    final signature = base64Decode(invite.signatureBase64 ?? '');
    if (signingKey.length != 32 || signature.length != 64) {
      throw const FormatException(
        'Signed contact invite has an invalid identity key or signature.',
      );
    }
    final endpointId = invite.irohEndpointId ?? '';
    if (endpointId.isEmpty || endpointId.length > 256) {
      throw const FormatException(
        'Signed contact invite has no Iroh identity.',
      );
    }
    if (invite.capabilities.length > TransportKind.values.length) {
      throw const FormatException('Contact invite has too many capabilities.');
    }
  }
  for (final route in invite.routeHints) {
    if (!isValidPeerEndpointHost(route.host) ||
        !isValidPeerEndpointPort(route.port) ||
        route.host.length > 253) {
      throw const FormatException('Contact invite contains an invalid route.');
    }
  }
  return invite;
}

String _encodeCompactRoute(PeerEndpoint route) {
  final kind = switch (route.kind) {
    PeerRouteKind.lan => 'l',
    PeerRouteKind.directInternet => 'd',
    PeerRouteKind.relay => 'r',
  };
  final protocol = switch (route.protocol) {
    PeerRouteProtocol.tcp => 't',
    PeerRouteProtocol.udp => 'u',
    PeerRouteProtocol.http => 'h',
    PeerRouteProtocol.https => 's',
    // Not decoded (a hidden address is not handed around in invites).
    PeerRouteProtocol.wss => 'w',
    PeerRouteProtocol.borrowed => 'b',
  };
  return '$kind$protocol${route.port.toRadixString(36)}:${Uri.encodeComponent(route.host)}';
}

PeerEndpoint? _decodeCompactRoute(String value) {
  if (value.length < 4) {
    return null;
  }
  final separator = value.indexOf(':', 2);
  if (separator == -1) {
    return null;
  }
  final kind = switch (value[0]) {
    'l' => PeerRouteKind.lan,
    'd' => PeerRouteKind.directInternet,
    'r' => PeerRouteKind.relay,
    _ => null,
  };
  final protocol = switch (value[1]) {
    't' => PeerRouteProtocol.tcp,
    'u' => PeerRouteProtocol.udp,
    'h' => PeerRouteProtocol.http,
    's' => PeerRouteProtocol.https,
    _ => null,
  };
  final port = int.tryParse(value.substring(2, separator), radix: 36);
  if (kind == null || protocol == null || port == null) {
    return null;
  }
  final host = Uri.decodeComponent(value.substring(separator + 1));
  if (!isValidPeerEndpointHost(host) || !isValidPeerEndpointPort(port)) {
    return null;
  }
  return PeerEndpoint(kind: kind, host: host, port: port, protocol: protocol);
}

/// A contact's address on one carrier network, or its removal, with the
/// creation time of the authenticated exchange that set it.
class CarrierAddress {
  const CarrierAddress({required this.value, required this.at});

  /// Null once the contact has stopped using the carrier.
  final String? value;
  final DateTime at;

  Map<String, dynamic> toJson() => {
    if (value != null) 'value': value,
    'at': at.toUtc().toIso8601String(),
  };

  static CarrierAddress? fromJson(Object? json) {
    if (json is! Map<String, dynamic>) return null;
    final value = json['value'];
    final at = DateTime.tryParse(json['at'] as String? ?? '');
    if (at == null || (value != null && value is! String)) return null;
    return CarrierAddress(value: value as String?, at: at.toUtc());
  }
}

class ContactRecord {
  ContactRecord({
    required this.accountId,
    required this.deviceId,
    required this.alias,
    required this.displayName,
    required this.bio,
    required this.relayCapable,
    required this.publicKeyBase64,
    required this.routeHints,
    required this.safetyNumber,
    required this.trustedAt,
    this.pendingVerification = false,
    this.replacesDeviceId,
    this.replacedByDeviceId,
    this.unverifiedPublicKeyBase64,
    this.remoteRemovedAt,
    this.accountKeyBase64,
    this.accountDeviceListVersion = 0,
    this.accountRevokedDeviceIds = const <String>[],
    this.accountAnchorDeviceId,
    this.deviceName,
    this.ownDevice = false,
    this.inTouchAt,
    this.siblingsHeardAt,
    this.routing = const ContactRoutingPreferences(),
    this.signingPublicKeyBase64,
    this.irohEndpointId,
    this.matrixAddress,
    this.matrixAddressAt,
    this.bitchatInboxSecret,
    this.carrierAddresses = const <TransportKind, CarrierAddress>{},
    this.capabilities = const <TransportKind>[],
    this.featureCapabilities = const <ApplicationCapability>[],
    this.featureCapabilityVersion = 0,
    this.transportIdentityVerifiedAt,
    this.pairingState = ContactPairingState.accepted,
    this.pairingRequestId,
    this.pairingLastAttemptAt,
    this.pairingAttempts = 0,
    this.retiredPairingRequestIds = const <String>[],
    this.revivedAt,
    this.groupCarrierAddresses,
    this.groupCarrierAddressesAt,
    this.peerContentRefusals = ContentRefusals.none,
    this.peerContentRefusalsAt,
    this.accountKeysDiffer = false,
  });

  final String accountId;
  final String deviceId;
  final String alias;
  final String displayName;
  final String bio;
  final bool relayCapable;
  final String publicKeyBase64;
  final List<PeerEndpoint> routeHints;
  final String safetyNumber;
  final DateTime trustedAt;
  final ContactRoutingPreferences routing;
  final String? signingPublicKeyBase64;
  final String? irohEndpointId;

  /// The contact's Conest Matrix device as `userId|deviceId`, learned from
  /// its authenticated contact exchange. Null when it has not linked Matrix.
  final String? matrixAddress;

  /// Creation time of the exchange that last set or cleared
  /// [matrixAddress]; older exchanges arriving late are ignored.
  final DateTime? matrixAddressAt;

  /// The Bluetooth mesh inbox secret from this contact's invite (hex): what
  /// a first request over the mesh travels under, before the pair's keys.
  /// It rotates; an invite older than two rotations no longer reaches it.
  final String? bitchatInboxSecret;

  /// Addresses on carriers other than Matrix (which keeps [matrixAddress]),
  /// learned from authenticated contact exchanges.
  final Map<TransportKind, CarrierAddress> carrierAddresses;
  final List<TransportKind> capabilities;
  final List<ApplicationCapability> featureCapabilities;
  final int featureCapabilityVersion;
  final DateTime? transportIdentityVerifiedAt;
  final ContactPairingState pairingState;
  final String? pairingRequestId;
  final DateTime? pairingLastAttemptAt;
  final int pairingAttempts;

  /// Pairing ids of earlier pairings with this device (before it was added
  /// again): removal notices for those no longer apply.
  final List<String> retiredPairingRequestIds;

  /// The carrier addresses this contact lets members of its groups know
  /// (it publishes them itself); null from older clients, which share none.
  final Map<TransportKind, String>? groupCarrierAddresses;

  /// When the contact sent [groupCarrierAddresses]: an older exchange that
  /// arrives late cannot bring back an address they stopped sharing.
  final DateTime? groupCarrierAddressesAt;

  /// What this contact asked not to be sent over each transport (its
  /// device's own refusals, from its contact exchange).
  final ContentRefusals peerContentRefusals;

  /// When the contact sent [peerContentRefusals]: an older exchange that
  /// arrives late does not bring back what it changed since.
  final DateTime? peerContentRefusalsAt;

  /// Set when a device account link brought a record of this contact with
  /// other keys than this device already trusted: this device kept its own
  /// record, and the keys should be verified.
  final bool accountKeysDiffer;

  /// When this device last added the contact again (after a removal, or
  /// a cancelled or declined request). Traffic created before it belongs
  /// to the earlier pairing.
  final DateTime? revivedAt;

  /// True when this contact arrived with a `displayName` matching an existing
  /// trusted contact AND a different identity public key — i.e. possibly a
  /// reinstall of an existing contact, but also possibly an impersonation
  /// attempt against a leaked codephrase. The user must explicitly confirm
  /// or reject via [`confirmContactReplacement`]/[`rejectContactReplacement`]
  /// before any envelopes flow in either direction.
  final bool pendingVerification;

  /// When [pendingVerification] is true, the `deviceId` of the existing
  /// trusted contact we believe this contact is replacing. Surfaces the
  /// predecessor's display name in the verification banner.
  final String? replacesDeviceId;

  /// When the user has confirmed that some _other_ contact has replaced this
  /// one, [`replacedByDeviceId`] points at that successor and outbound
  /// delivery is refused. History stays visible read-only.
  final String? replacedByDeviceId;

  /// Public key carried by the inbound invite when this contact landed in
  /// `pendingVerification`. Promoted to [publicKeyBase64] on
  /// `confirmContactReplacement`; discarded on `rejectContactReplacement`.
  /// While set, [publicKeyBase64] is empty so the pairwise key derivation in
  /// the controller (X25519 + HKDF) literally cannot produce a shared secret
  /// — outbound encrypts and inbound decrypts both fail at the crypto layer
  /// regardless of which call site triggered them. The pending state IS the
  /// absence of usable cryptographic material; no controller-level policy
  /// check is required for correctness.
  final String? unverifiedPublicKeyBase64;

  /// When the peer authenticated a contact-removal request. Remote peers are
  /// never allowed to erase local history; this flag only archives the
  /// contact and disables further outbound traffic until the user removes or
  /// re-adds it locally.
  final DateTime? remoteRemovedAt;

  /// The contact's account key (M29), once their account vouched for it.
  final String? accountKeyBase64;

  /// The newest device list of their account applied here (on the main
  /// record); older ones are refused.
  final int accountDeviceListVersion;

  /// Their account's revoked devices: never accepted again.
  final List<String> accountRevokedDeviceIds;

  /// For another device of a contact's account: the main record's device
  /// id. Such records are hidden from contact lists.
  final String? accountAnchorDeviceId;

  /// The name their account gave this device.
  final String? deviceName;

  /// Another device of this user's own account (made from the signed
  /// device list): reached like a contact, for syncing only, never listed.
  final bool ownDevice;

  /// For an own device: when it was last in touch with this one (or
  /// confirmed by the user). Long out of touch, it is unconfirmed.
  final DateTime? inTouchAt;

  /// For a contact's device: the latest time its account's other devices
  /// said they were in touch with it (null until any reported).
  final DateTime? siblingsHeardAt;

  /// Another device of a contact's account, not the contact as listed.
  bool get isLinkedDevice => accountAnchorDeviceId != null;

  /// Kept for routing only, never shown as a contact.
  bool get isHiddenDevice => isLinkedDevice || ownDevice;

  String get shortSafetyNumber => _truncateSafetyNumber(safetyNumber);

  bool get isArchived => replacedByDeviceId != null || remoteRemovedAt != null;
  /// An acceptance may refresh the pairing request or supply an account
  /// key. An already known key and the original local trust must survive.
  bool sameRecipientAs(ContactRecord live) =>
      identical(this, live) ||
      (deviceId == live.deviceId &&
          accountId == live.accountId &&
          ownDevice == live.ownDevice &&
          trustedAt == live.trustedAt &&
          revivedAt == live.revivedAt &&
          publicKeyBase64 == live.publicKeyBase64 &&
          signingPublicKeyBase64 == live.signingPublicKeyBase64 &&
          (accountKeyBase64 == null ||
              (accountKeyBase64 == live.accountKeyBase64 &&
                  accountAnchorDeviceId == live.accountAnchorDeviceId)));

  bool get canComposeOutbound =>
      !pendingVerification &&
      !isArchived &&
      pairingState != ContactPairingState.declined &&
      pairingState != ContactPairingState.cancelled;
  bool get canSendOutbound =>
      canComposeOutbound && pairingState == ContactPairingState.accepted;

  /// Eligibility for the contact picker. An offline invitation may queue
  /// a membership update before pairing finishes. Explicit linked devices
  /// are checked separately against the primary contact's roster.
  bool get canInviteToGroup =>
      canComposeOutbound &&
      !isHiddenDevice &&
      !accountKeysDiffer &&
      publicKeyBase64.isNotEmpty;

  /// A link can share accepted primary contacts with no unresolved conflict.
  bool get canShareOnLink =>
      !isHiddenDevice && canSendOutbound && !accountKeysDiffer;

  /// The contact's address on carrier [kind], if it has sent one.
  String? carrierAddress(TransportKind kind) => kind == TransportKind.matrix
      ? matrixAddress
      : carrierAddresses[kind]?.value;

  bool get hasPinnedIrohIdentity =>
      irohEndpointId?.isNotEmpty == true &&
      signingPublicKeyBase64?.isNotEmpty == true;

  ContactRecord copyWith({
    String? safetyNumber,
    String? alias,
    String? displayName,
    String? bio,
    bool? relayCapable,
    String? publicKeyBase64,
    List<PeerEndpoint>? routeHints,
    bool? pendingVerification,
    String? replacesDeviceId,
    bool clearReplacesDeviceId = false,
    String? replacedByDeviceId,
    bool clearReplacedByDeviceId = false,
    String? unverifiedPublicKeyBase64,
    bool clearUnverifiedPublicKey = false,
    DateTime? remoteRemovedAt,
    String? accountKeyBase64,
    int? accountDeviceListVersion,
    List<String>? accountRevokedDeviceIds,
    String? accountAnchorDeviceId,
    String? deviceName,
    bool? ownDevice,
    DateTime? inTouchAt,
    DateTime? siblingsHeardAt,
    bool clearRemoteRemovedAt = false,
    bool clearBitchatInboxSecret = false,
    ContactRoutingPreferences? routing,
    String? signingPublicKeyBase64,
    String? irohEndpointId,
    String? matrixAddress,
    bool clearMatrixAddress = false,
    DateTime? matrixAddressAt,
    String? bitchatInboxSecret,
    Map<TransportKind, CarrierAddress>? carrierAddresses,
    List<TransportKind>? capabilities,
    List<ApplicationCapability>? featureCapabilities,
    int? featureCapabilityVersion,
    DateTime? transportIdentityVerifiedAt,
    ContactPairingState? pairingState,
    String? pairingRequestId,
    bool clearPairingRequestId = false,
    DateTime? pairingLastAttemptAt,
    bool clearPairingLastAttemptAt = false,
    int? pairingAttempts,
    List<String>? retiredPairingRequestIds,
    DateTime? revivedAt,
    Map<TransportKind, String>? groupCarrierAddresses,
    DateTime? groupCarrierAddressesAt,
    ContentRefusals? peerContentRefusals,
    DateTime? peerContentRefusalsAt,
    bool? accountKeysDiffer,
  }) {
    return ContactRecord(
      accountId: accountId,
      deviceId: deviceId,
      alias: alias ?? this.alias,
      displayName: displayName ?? this.displayName,
      bio: bio ?? this.bio,
      relayCapable: relayCapable ?? this.relayCapable,
      publicKeyBase64: publicKeyBase64 ?? this.publicKeyBase64,
      routeHints: prunePeerEndpointsByKind(routeHints ?? this.routeHints),
      safetyNumber: safetyNumber ?? this.safetyNumber,
      trustedAt: trustedAt,
      pendingVerification: pendingVerification ?? this.pendingVerification,
      replacesDeviceId: clearReplacesDeviceId
          ? null
          : (replacesDeviceId ?? this.replacesDeviceId),
      replacedByDeviceId: clearReplacedByDeviceId
          ? null
          : (replacedByDeviceId ?? this.replacedByDeviceId),
      unverifiedPublicKeyBase64: clearUnverifiedPublicKey
          ? null
          : (unverifiedPublicKeyBase64 ?? this.unverifiedPublicKeyBase64),
      remoteRemovedAt: clearRemoteRemovedAt
          ? null
          : (remoteRemovedAt ?? this.remoteRemovedAt),
      accountKeyBase64: accountKeyBase64 ?? this.accountKeyBase64,
      accountDeviceListVersion:
          accountDeviceListVersion ?? this.accountDeviceListVersion,
      accountRevokedDeviceIds:
          accountRevokedDeviceIds ?? this.accountRevokedDeviceIds,
      accountAnchorDeviceId:
          accountAnchorDeviceId ?? this.accountAnchorDeviceId,
      deviceName: deviceName ?? this.deviceName,
      ownDevice: ownDevice ?? this.ownDevice,
      inTouchAt: inTouchAt ?? this.inTouchAt,
      siblingsHeardAt: siblingsHeardAt ?? this.siblingsHeardAt,
      routing: routing ?? this.routing,
      signingPublicKeyBase64:
          signingPublicKeyBase64 ?? this.signingPublicKeyBase64,
      irohEndpointId: irohEndpointId ?? this.irohEndpointId,
      matrixAddress: clearMatrixAddress
          ? null
          : matrixAddress ?? this.matrixAddress,
      matrixAddressAt: matrixAddressAt ?? this.matrixAddressAt,
      bitchatInboxSecret: clearBitchatInboxSecret
          ? null
          : bitchatInboxSecret ?? this.bitchatInboxSecret,
      carrierAddresses: carrierAddresses ?? this.carrierAddresses,
      capabilities: capabilities ?? this.capabilities,
      featureCapabilities: featureCapabilities ?? this.featureCapabilities,
      featureCapabilityVersion:
          featureCapabilityVersion ?? this.featureCapabilityVersion,
      transportIdentityVerifiedAt:
          transportIdentityVerifiedAt ?? this.transportIdentityVerifiedAt,
      pairingState: pairingState ?? this.pairingState,
      pairingRequestId: clearPairingRequestId
          ? null
          : (pairingRequestId ?? this.pairingRequestId),
      pairingLastAttemptAt: clearPairingLastAttemptAt
          ? null
          : (pairingLastAttemptAt ?? this.pairingLastAttemptAt),
      pairingAttempts: pairingAttempts ?? this.pairingAttempts,
      retiredPairingRequestIds:
          retiredPairingRequestIds ?? this.retiredPairingRequestIds,
      revivedAt: revivedAt ?? this.revivedAt,
      groupCarrierAddresses:
          groupCarrierAddresses ?? this.groupCarrierAddresses,
      groupCarrierAddressesAt:
          groupCarrierAddressesAt ?? this.groupCarrierAddressesAt,
      peerContentRefusals: peerContentRefusals ?? this.peerContentRefusals,
      peerContentRefusalsAt:
          peerContentRefusalsAt ?? this.peerContentRefusalsAt,
      accountKeysDiffer: accountKeysDiffer ?? this.accountKeysDiffer,
    );
  }

  List<PeerEndpoint> get lanRouteHints => routeHints
      .where((route) => route.kind == PeerRouteKind.lan)
      .toList(growable: false);

  List<PeerEndpoint> get directInternetRouteHints => routeHints
      .where((route) => route.kind == PeerRouteKind.directInternet)
      .toList(growable: false);

  List<PeerEndpoint> get relayRouteHints => routeHints
      .where((route) => route.kind == PeerRouteKind.relay)
      .toList(growable: false);

  List<PeerEndpoint> get prioritizedRouteHints {
    final seen = <String>{};
    final prioritized = <PeerEndpoint>[
      ...lanRouteHints,
      ...directInternetRouteHints,
      ...relayRouteHints,
    ];
    return prioritized.where((route) => seen.add(route.routeKey)).toList();
  }

  PeerEndpoint? get primaryRelayRoute {
    for (final route in routeHints) {
      if (route.kind == PeerRouteKind.relay) {
        return route;
      }
    }
    return null;
  }

  String get relayHost => primaryRelayRoute?.host ?? 'none';
  int get relayPort => primaryRelayRoute?.port ?? 0;

  String get routeSummary {
    final parts = <String>[];
    if (lanRouteHints.isNotEmpty) {
      final hosts = lanRouteHints.take(2).map((route) => route.host).join(', ');
      parts.add('LAN $hosts');
    }
    if (directInternetRouteHints.isNotEmpty) {
      final hosts = directInternetRouteHints
          .take(2)
          .map((route) => route.host)
          .join(', ');
      parts.add('direct $hosts');
    }
    final relay = primaryRelayRoute;
    if (relay != null) {
      parts.add('relay ${relay.host}:${relay.port}');
    }
    if (parts.isEmpty) {
      return 'no routes advertised';
    }
    final summary = parts.join(' • ');
    return relayCapable ? '$summary • relay-capable' : summary;
  }

  Map<String, dynamic> toJson() {
    return {
      'accountId': accountId,
      'deviceId': deviceId,
      'alias': alias,
      'displayName': displayName,
      'bio': bio,
      'relayCapable': relayCapable,
      'publicKeyBase64': publicKeyBase64,
      'routeHints': routeHints.map((route) => route.toJson()).toList(),
      'safetyNumber': safetyNumber,
      'trustedAt': trustedAt.toIso8601String(),
      'pendingVerification': pendingVerification,
      if (replacesDeviceId != null) 'replacesDeviceId': replacesDeviceId,
      if (replacedByDeviceId != null) 'replacedByDeviceId': replacedByDeviceId,
      if (unverifiedPublicKeyBase64 != null)
        'unverifiedPublicKeyBase64': unverifiedPublicKeyBase64,
      if (remoteRemovedAt != null)
        'remoteRemovedAt': remoteRemovedAt!.toUtc().toIso8601String(),
      if (accountKeyBase64 != null) 'accountKey': accountKeyBase64,
      if (accountDeviceListVersion > 0)
        'accountDeviceListVersion': accountDeviceListVersion,
      if (accountRevokedDeviceIds.isNotEmpty)
        'accountRevokedDeviceIds': accountRevokedDeviceIds,
      if (accountAnchorDeviceId != null)
        'accountAnchorDeviceId': accountAnchorDeviceId,
      if (deviceName != null) 'deviceName': deviceName,
      if (ownDevice) 'ownDevice': true,
      if (inTouchAt != null) 'inTouchAt': inTouchAt!.toUtc().toIso8601String(),
      if (siblingsHeardAt != null)
        'siblingsHeardAt': siblingsHeardAt!.toUtc().toIso8601String(),
      'routing': ownDevice || routing.privateHolder.isLegacy
          ? routing.toJson()
          : (routing.toJson()..remove('privateHolder')),
      if (signingPublicKeyBase64 != null)
        'signingPublicKeyBase64': signingPublicKeyBase64,
      if (irohEndpointId != null) 'irohEndpointId': irohEndpointId,
      if (matrixAddress != null) 'matrixAddress': matrixAddress,
      if (matrixAddressAt != null)
        'matrixAddressAt': matrixAddressAt!.toUtc().toIso8601String(),
      if (bitchatInboxSecret != null) 'bitchatInboxSecret': bitchatInboxSecret,
      if (carrierAddresses.isNotEmpty)
        'carrierAddresses': {
          for (final entry in carrierAddresses.entries)
            entry.key.name: entry.value.toJson(),
        },
      if (capabilities.isNotEmpty)
        'capabilities': capabilities.map((entry) => entry.name).toList(),
      if (featureCapabilityVersion > 0) ...{
        'featureCapabilityVersion': featureCapabilityVersion,
        'featureCapabilities': featureCapabilities
            .map((entry) => entry.name)
            .toList(),
      },
      if (transportIdentityVerifiedAt != null)
        'transportIdentityVerifiedAt': transportIdentityVerifiedAt!
            .toUtc()
            .toIso8601String(),
      'pairingState': pairingState.name,
      if (pairingRequestId != null) 'pairingRequestId': pairingRequestId,
      if (pairingLastAttemptAt != null)
        'pairingLastAttemptAt': pairingLastAttemptAt!.toUtc().toIso8601String(),
      if (pairingAttempts > 0) 'pairingAttempts': pairingAttempts,
      if (retiredPairingRequestIds.isNotEmpty)
        'retiredPairingRequestIds': retiredPairingRequestIds,
      if (revivedAt != null) 'revivedAt': revivedAt!.toUtc().toIso8601String(),
      if (groupCarrierAddresses != null)
        'groupCarrierAddresses': {
          for (final MapEntry(:key, :value) in groupCarrierAddresses!.entries)
            key.name: value,
        },
      if (groupCarrierAddressesAt != null)
        'groupCarrierAddressesAt': groupCarrierAddressesAt!
            .toUtc()
            .toIso8601String(),
      if (!peerContentRefusals.isEmpty)
        'peerContentRefusals': peerContentRefusals.toJson(),
      if (peerContentRefusalsAt != null)
        'peerContentRefusalsAt': peerContentRefusalsAt!
            .toUtc()
            .toIso8601String(),
      if (accountKeysDiffer) 'accountKeysDiffer': true,
    };
  }

  factory ContactRecord.fromJson(Map<String, dynamic> json) {
    final routeHints = _peerEndpointsFromJsonList(
      json['routeHints'] as List<dynamic>? ?? const [],
      expandMissingProtocol: true,
    );
    final legacyRelayHost = json['relayHost'] as String?;
    final legacyRelayPort = json['relayPort'] as int?;
    if (routeHints.isEmpty &&
        legacyRelayHost != null &&
        legacyRelayHost.isNotEmpty &&
        legacyRelayPort != null) {
      routeHints.add(
        PeerEndpoint.normalized(
          kind: PeerRouteKind.relay,
          host: legacyRelayHost,
          port: legacyRelayPort,
        ),
      );
      routeHints.add(
        PeerEndpoint.normalized(
          kind: PeerRouteKind.relay,
          host: legacyRelayHost,
          port: legacyRelayPort,
          protocol: PeerRouteProtocol.udp,
        ),
      );
    }
    final pending = json['pendingVerification'] as bool? ?? false;
    var activePublicKey = json['publicKeyBase64'] as String;
    var unverifiedKey = json['unverifiedPublicKeyBase64'] as String?;
    // Legacy migration from v0.3.1-nightly.2: those vaults persisted the
    // real key on `publicKeyBase64` even while pending. Move it to the
    // unverified slot so the crypto layer can't derive a shared secret
    // until the user confirms.
    if (pending && activePublicKey.isNotEmpty && unverifiedKey == null) {
      unverifiedKey = activePublicKey;
      activePublicKey = '';
    }
    return ContactRecord(
      accountId: json['accountId'] as String,
      deviceId: json['deviceId'] as String,
      alias: json['alias'] as String,
      displayName: json['displayName'] as String,
      bio: json['bio'] as String? ?? '',
      relayCapable: json['relayCapable'] as bool? ?? true,
      publicKeyBase64: activePublicKey,
      routeHints: prunePeerEndpointsByKind(routeHints),
      safetyNumber: json['safetyNumber'] as String,
      trustedAt: DateTime.parse(json['trustedAt'] as String),
      pendingVerification: pending,
      replacesDeviceId: json['replacesDeviceId'] as String?,
      replacedByDeviceId: json['replacedByDeviceId'] as String?,
      unverifiedPublicKeyBase64: unverifiedKey,
      remoteRemovedAt: DateTime.tryParse(
        json['remoteRemovedAt'] as String? ?? '',
)?.toUtc(),
      accountKeyBase64: json['accountKey'] is String
          ? json['accountKey'] as String
          : null,
      accountDeviceListVersion: json['accountDeviceListVersion'] is int
          ? json['accountDeviceListVersion'] as int
          : 0,
      accountRevokedDeviceIds: [
        if (json['accountRevokedDeviceIds'] case final List revoked)
          for (final id in revoked.take(1024))
            if (id is String && id.length <= 128) id,
      ],
      accountAnchorDeviceId: json['accountAnchorDeviceId'] is String
          ? json['accountAnchorDeviceId'] as String
          : null,
      deviceName: json['deviceName'] is String
          ? json['deviceName'] as String
          : null,
      ownDevice: json['ownDevice'] == true,
      inTouchAt: DateTime.tryParse(json['inTouchAt'] as String? ?? '')?.toUtc(),
      siblingsHeardAt: DateTime.tryParse(
        json['siblingsHeardAt'] as String? ?? '',
      )?.toUtc(),
      routing: json['routing'] is Map<String, dynamic>
          ? ContactRoutingPreferences.fromJson(
              json['routing'] as Map<String, dynamic>,
            )
          : const ContactRoutingPreferences(),
      signingPublicKeyBase64: json['signingPublicKeyBase64'] as String?,
      irohEndpointId: json['irohEndpointId'] as String?,
      matrixAddress: json['matrixAddress'] as String?,
      matrixAddressAt: DateTime.tryParse(
        json['matrixAddressAt'] as String? ?? '',
      )?.toUtc(),
      bitchatInboxSecret: switch (json['bitchatInboxSecret']) {
        final String secret when RegExp(r'^[0-9a-f]{32}$').hasMatch(secret) =>
          secret,
        _ => null,
      },
      carrierAddresses: _carrierAddressesFromJson(json['carrierAddresses']),
      capabilities: (json['capabilities'] as List<dynamic>? ?? const [])
          .whereType<String>()
          .map(
            (name) => TransportKind.values
                .where((entry) => entry.name == name)
                .firstOrNull,
          )
          .nonNulls
          .toList(growable: false),
      featureCapabilities: applicationCapabilitiesFromJson(
        json['featureCapabilities'],
      ),
      featureCapabilityVersion: json['featureCapabilityVersion'] as int? ?? 0,
      transportIdentityVerifiedAt: DateTime.tryParse(
        json['transportIdentityVerifiedAt'] as String? ?? '',
      )?.toUtc(),
      pairingState: ContactPairingState.values
          .where((entry) => entry.name == json['pairingState'])
          .firstOrNull ?? ContactPairingState.accepted,
      pairingRequestId: json['pairingRequestId'] as String?,
      pairingLastAttemptAt: DateTime.tryParse(
        json['pairingLastAttemptAt'] as String? ?? '',
      )?.toUtc(),
      pairingAttempts: (json['pairingAttempts'] as num?)?.toInt() ?? 0,
      retiredPairingRequestIds: [
        for (final id in json['retiredPairingRequestIds'] as List? ?? const [])
          if (id is String) id,
      ],
      revivedAt: DateTime.tryParse(json['revivedAt'] as String? ?? '')?.toUtc(),
      groupCarrierAddresses: _carrierAddressMapFromJson(
        json['groupCarrierAddresses'],
      ),
      groupCarrierAddressesAt: DateTime.tryParse(
        json['groupCarrierAddressesAt'] as String? ?? '',
      )?.toUtc(),
      peerContentRefusals: ContentRefusals.fromJson(
        json['peerContentRefusals'],
      ),
      peerContentRefusalsAt: DateTime.tryParse(
        json['peerContentRefusalsAt'] as String? ?? '',
      )?.toUtc(),
      accountKeysDiffer: json['accountKeysDiffer'] == true,
    );
  }
}

/// Applies the carrier addresses from a contact exchange created at [at]:
/// each listed kind is set and each kind not listed is cleared, but only
/// where [at] is newer than what is known, so an exchange arriving late over
/// another route cannot roll an address back. Returns null when nothing
/// changes.
Map<TransportKind, CarrierAddress>? mergeCarrierAddresses(
  Map<TransportKind, CarrierAddress> known,
  Map<TransportKind, String> advertised, {
  required DateTime at,
}) {
  final result = Map<TransportKind, CarrierAddress>.of(known);
  var changed = false;
  for (final kind in TransportKind.values) {
    if (!kind.isCarrier || kind == TransportKind.matrix) continue;
    final current = known[kind];
    final value = advertised[kind];
    if (current != null && !at.isAfter(current.at)) continue;
    // Nothing known and nothing advertised: no record needed.
    if (current == null && value == null) continue;
    // An unchanged address still takes the newer time, so a late exchange
    // older than this one cannot clear it.
    result[kind] = CarrierAddress(value: value, at: at.toUtc());
    changed = true;
  }
  return changed ? result : null;
}

/// A kind-name → address map from JSON (carrier kinds only, bounded); null
/// when absent.
Map<TransportKind, String>? _carrierAddressMapFromJson(Object? json) {
  if (json is! Map) return null;
  return {
    for (final MapEntry(:key, :value) in json.entries.take(16))
      if (TransportKind.values.where((kind) => kind.name == key).firstOrNull
          case TransportKind kind
          when kind.isCarrier &&
              value is String &&
              value.isNotEmpty &&
              value.length <= 4096)
        kind: value,
  };
}

Map<TransportKind, CarrierAddress> _carrierAddressesFromJson(Object? json) {
  if (json is! Map<String, dynamic>) return const {};
  return {
    for (final entry in json.entries)
      if (TransportKind.values
              .where((kind) => kind.name == entry.key)
              .firstOrNull
          case TransportKind kind when kind.isCarrier && kind != TransportKind.matrix)
        kind: ?CarrierAddress.fromJson(entry.value),
  };
}

class ContactReachabilityRecord {
  const ContactReachabilityRecord({
    required this.deviceId,
    this.lastTwoWaySuccessAt,
    this.lastHeartbeatAttemptAt,
    this.lastHeartbeatReplyAt,
    this.refusalObservation,
    this.lastAvailablePathAt,
    this.lastAnySignalAt,
    this.lastFailureAt,
  });

  final String deviceId;
  final DateTime? lastTwoWaySuccessAt;
  final DateTime? lastHeartbeatAttemptAt;
  final DateTime? lastHeartbeatReplyAt;
  final DateTime? lastAvailablePathAt;
  final DateTime? lastAnySignalAt;
  final DateTime? lastFailureAt;

  /// Latest authenticated refusal observation for this local relationship,
  /// even when the advertised classes were unchanged.
  final ({String owner, DateTime at})? refusalObservation;

  ContactReachabilityRecord copyWith({
    DateTime? lastTwoWaySuccessAt,
    DateTime? lastHeartbeatAttemptAt,
    DateTime? lastHeartbeatReplyAt,
    ({String owner, DateTime at})? refusalObservation,
    bool clearRefusalObservation = false,
    DateTime? lastAvailablePathAt,
    DateTime? lastAnySignalAt,
    DateTime? lastFailureAt,
  }) {
    return ContactReachabilityRecord(
      deviceId: deviceId,
      lastTwoWaySuccessAt: lastTwoWaySuccessAt ?? this.lastTwoWaySuccessAt,
      lastHeartbeatAttemptAt:
          lastHeartbeatAttemptAt ?? this.lastHeartbeatAttemptAt,
      lastHeartbeatReplyAt: lastHeartbeatReplyAt ?? this.lastHeartbeatReplyAt,
      refusalObservation: clearRefusalObservation
          ? null
          : refusalObservation ?? this.refusalObservation,
      lastAvailablePathAt: lastAvailablePathAt ?? this.lastAvailablePathAt,
      lastAnySignalAt: lastAnySignalAt ?? this.lastAnySignalAt,
      lastFailureAt: lastFailureAt ?? this.lastFailureAt,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'deviceId': deviceId,
      'lastTwoWaySuccessAt': lastTwoWaySuccessAt?.toIso8601String(),
      'lastHeartbeatAttemptAt': lastHeartbeatAttemptAt?.toIso8601String(),
      'lastHeartbeatReplyAt': lastHeartbeatReplyAt?.toIso8601String(),
      if (refusalObservation case final stamp?)
        'refusalObservation': [stamp.owner, stamp.at.toUtc().toIso8601String()],
      'lastAvailablePathAt': lastAvailablePathAt?.toIso8601String(),
      'lastAnySignalAt': lastAnySignalAt?.toIso8601String(),
      'lastFailureAt': lastFailureAt?.toIso8601String(),
    };
  }

  factory ContactReachabilityRecord.fromJson(Map<String, dynamic> json) {
    DateTime? parse(String key) {
      final value = json[key] as String?;
      if (value == null || value.isEmpty) {
        return null;
      }
      return DateTime.tryParse(value);
    }

    ({String owner, DateTime at})? observation;
    if (json['refusalObservation'] case [final String owner, final String stamp]
        when owner.length == 64 && stamp.length <= 40) {
      final at = DateTime.tryParse(stamp);
      if (at != null) observation = (owner: owner, at: at.toUtc());
    }
    return ContactReachabilityRecord(
      refusalObservation: observation,
      deviceId: json['deviceId'] as String,
      lastTwoWaySuccessAt: parse('lastTwoWaySuccessAt'),
      lastHeartbeatAttemptAt: parse('lastHeartbeatAttemptAt'),
      lastHeartbeatReplyAt: parse('lastHeartbeatReplyAt'),
      lastAvailablePathAt: parse('lastAvailablePathAt'),
      lastAnySignalAt: parse('lastAnySignalAt'),
      lastFailureAt: parse('lastFailureAt'),
    );
  }
}

/// The way a message travelled. Persisted by name; names never change.
enum MessageRoute {
  /// Over the LAN straight to the other device (its own relay node).
  lanDirect,

  /// Over the LAN through another device's relay node.
  lanRelay,

  /// The LAN lobby's shared mailbox.
  lanLobby,

  /// The other device's relay node reached over the internet.
  internetDirect,

  /// Iroh, peer to peer.
  irohDirect,

  /// Iroh through an Iroh relay server.
  irohRelay,

  /// A Conest relay server (store and forward).
  conestRelay,

  /// Sealed Conest envelope carried by Matrix to-device messages.
  matrixCarrier,

  /// A plain Matrix message, readable by the homeserver.
  plainMatrix,

  /// Sealed and carried by Nostr relays.
  nostrCarrier,

  /// Sealed and carried by email.
  emailCarrier,

  /// Over Reticulum (a LoRa radio or a Reticulum network).
  reticulum,

  /// Over a Meshtastic LoRa mesh.
  meshtastic,

  /// Over a MeshCore LoRa mesh.
  meshCore,

  /// Over the bitchat Bluetooth mesh.
  bitchat,

  /// Over Tor, between onion services.
  torOnion,

  /// Passed on by another contact who could reach the recipient.
  viaContact,

  /// Received by another of this account's devices, which passed it on.
  viaOwnDevice,

  /// Sealed and carried by an XMPP server.
  xmppCarrier,

  /// Sealed and carried by a Telegram bot.
  telegramCarrier,

  /// Sealed and carried by a Discord bot.
  discordCarrier;

  String get label => switch (this) {
    lanDirect => 'LAN direct',
    lanRelay => 'LAN relay',
    lanLobby => 'LAN lobby',
    internetDirect => 'Internet direct',
    irohDirect => 'Iroh direct',
    irohRelay => 'Iroh relay',
    conestRelay => 'Conest relay',
    matrixCarrier => 'Matrix',
    plainMatrix => 'Plain Matrix',
    nostrCarrier => 'Nostr',
    emailCarrier => 'Email',
    reticulum => 'Reticulum',
    meshtastic => 'Meshtastic',
    meshCore => 'MeshCore',
    bitchat => 'Bluetooth mesh',
    torOnion => 'Tor',
    viaContact => 'Via a contact',
    viaOwnDevice => 'Via your other device',
    xmppCarrier => 'XMPP',
    telegramCarrier => 'Telegram',
    discordCarrier => 'Discord',
  };

  String get description => switch (this) {
    lanDirect => 'Straight to the other device on your local network.',
    lanRelay => "Through another device's relay node on your local network.",
    lanLobby =>
      "The LAN lobby's shared mailbox; anyone on the network can "
          'read it.',
    internetDirect =>
      "Straight to the other device's relay node over the "
          'internet.',
    irohDirect => 'Peer to peer over Iroh, end-to-end encrypted.',
    irohRelay =>
      'Through an Iroh relay server, which sees only encrypted '
          'traffic.',
    conestRelay =>
      'Stored and forwarded by a Conest relay server, which '
          'sees only encrypted envelopes.',
    matrixCarrier =>
      'Carried by Matrix, still end-to-end encrypted by '
          'Conest; the homeserver sees who talks and when.',
    plainMatrix =>
      'Sent as an ordinary Matrix message; the homeserver can '
          'read it unless the room is encrypted.',
    nostrCarrier =>
      'Carried by Nostr relays, still end-to-end encrypted by '
          'Conest; relays see the recipient and when, not the sender.',
    emailCarrier =>
      'Carried by email, still end-to-end encrypted by Conest; '
          'the mail servers see both addresses and when.',
    reticulum =>
      'Over Reticulum, by radio or a Reticulum network, '
          'end-to-end encrypted.',
    meshtastic => 'Over a Meshtastic radio mesh, end-to-end encrypted.',
    meshCore => 'Over a MeshCore radio mesh, end-to-end encrypted.',
    bitchat =>
      'Over the Bluetooth mesh through nearby phones, '
          'end-to-end encrypted.',
    torOnion =>
      'Between onion services over Tor; no one on the way sees '
          'who talks to whom.',
    viaContact =>
      'Passed on by a contact who could reach the other device; '
          'still end-to-end encrypted, the contact saw only who it '
          'was for and when.',
    viaOwnDevice =>
      'Received by another of your devices, which passed it on '
          'to this one, end-to-end encrypted.',
    xmppCarrier =>
      'Carried by XMPP servers, still end-to-end encrypted by '
          'Conest; the servers see both accounts and when.',
    telegramCarrier =>
      'Carried by Telegram bots, still end-to-end encrypted by '
          'Conest; Telegram sees both bots and when.',
    discordCarrier =>
      'Carried by Discord bots, still end-to-end encrypted by '
          'Conest; Discord sees both bots and when.',
  };

  /// The carrier this route goes over, if it is one.
  TransportKind? get carrierKind => switch (this) {
    plainMatrix => TransportKind.matrix,
    _ =>
      TransportKind.values
          .where((kind) => kind.isCarrier && forCarrier(kind) == this)
          .firstOrNull,
  };

  /// The route a message took when it arrived over carrier [kind].
  static MessageRoute? forCarrier(TransportKind kind) => switch (kind) {
    TransportKind.matrix => matrixCarrier,
    TransportKind.nostr => nostrCarrier,
    TransportKind.deltaChat => emailCarrier,
    TransportKind.reticulum => reticulum,
    TransportKind.meshtastic => meshtastic,
    TransportKind.meshCore => meshCore,
    TransportKind.bitchat => bitchat,
    TransportKind.tor => torOnion,
    TransportKind.xmpp => xmppCarrier,
    TransportKind.telegram => telegramCarrier,
    TransportKind.discord => discordCarrier,
    _ => null,
  };

  /// Routes recorded before [MessageRoute] existed.
  /// The routes a receipt names, or null when it names none this build
  /// knows (an older app, or only a newer app's routes): then the receipt
  /// says nothing about routes.
  static Set<MessageRoute>? namedInReceipt(Object? value) {
    if (value is! List) return null;
    final names = MessageRoute.values.asNameMap();
    final named = {
      for (final name in value.take(MessageRoute.values.length))
        ?names[name],
    };
    return named.isEmpty ? null : named;
  }

  /// Routes the two ends may name differently (a LAN or Iroh connection
  /// one side sees as direct and the other as relayed) share a family.
  MessageRoute get family => switch (this) {
    lanDirect || lanRelay || lanLobby || internetDirect => lanDirect,
    irohDirect || irohRelay => irohDirect,
    matrixCarrier || plainMatrix => matrixCarrier,
    _ => this,
  };

  static MessageRoute? fromTransport(
    TransportKind? kind,
    TransportPathKind? path,
  ) => switch ((kind, path)) {
    (TransportKind.lan, _) => lanDirect,
    (TransportKind.iroh, TransportPathKind.direct) => irohDirect,
    (TransportKind.iroh, TransportPathKind.relayed) => irohRelay,
    (TransportKind.conestRelay, TransportPathKind.direct) => internetDirect,
    (TransportKind.conestRelay, _) => conestRelay,
    (final kind?, _) when kind.isCarrier => forCarrier(kind),
    _ => null,
  };
}

class ChatMessage {
  ChatMessage({
    required this.id,
    required this.conversationId,
    required this.senderDeviceId,
    required this.recipientDeviceId,
    required this.body,
    required this.outbound,
    required this.state,
    required this.createdAt,
    this.senderDisplayName,
    this.untrusted = false,
    this.editedAt,
    this.editClock,
    this.receivedAt,
    this.legacyTransferControl = false,
    this.deleted = false,
    this.replyToMessageId,
    this.replySnippet,
    this.replySenderDeviceId,
    this.replySenderDisplayName,
    this.attachment,
    this.groupFile,
    this.poll,
    this.pollVote,
    this.pollClosed = false,
    Map<String, String>? pollClosedCheckpoint,
    this.groupHistoryLamport,
    this.groupHistoryAuthorDeviceId,
    this.groupHistorySequence,
    this.groupHistoryEventId,
    this.groupHistoryClaimed = false,
    this.albumId,
    this.transportKind,
    this.transportPath,
    this.transportDetail,
    this.route,
    Map<String, DeliveryState>? recipientStates,
    Map<String, Set<String>>? reactions,
    Map<String, DateTime>? reactionClocks,
    List<RouteTrace>? routeTrace,
    Map<String, DateTime>? recipientReadAt,
    this.linkPreview,
  }) : routeTrace = routeTrace == null || routeTrace.isEmpty
           ? const <RouteTrace>[]
           : List.unmodifiable(routeTrace),
       recipientReadAt = recipientReadAt == null || recipientReadAt.isEmpty
           ? const <String, DateTime>{}
           : Map.unmodifiable(recipientReadAt),
       recipientStates = recipientStates == null || recipientStates.isEmpty
           ? const <String, DeliveryState>{}
           : Map.unmodifiable(recipientStates),
       reactions = reactions == null || reactions.isEmpty
           ? const <String, Set<String>>{}
           : Map.unmodifiable({
               for (final entry in reactions.entries)
                 entry.key: Set<String>.unmodifiable(entry.value),
             }),
       reactionClocks = reactionClocks == null || reactionClocks.isEmpty
           ? const <String, DateTime>{}
           : Map.unmodifiable(reactionClocks),
       pollClosedCheckpoint =
           pollClosedCheckpoint == null || pollClosedCheckpoint.isEmpty
           ? const <String, String>{}
           : Map.unmodifiable(pollClosedCheckpoint);

  final String id;
  final String conversationId;
  final String senderDeviceId;
  final String recipientDeviceId;
  final String body;
  final bool outbound;
  final DeliveryState state;
  final DateTime createdAt;
  final String? senderDisplayName;
  final bool untrusted;
  final DateTime? editedAt;

  /// Local ordering metadata for the current edit; absent in older vaults.
  final String? editClock;

  /// When this device got it (this device's clock). What has been read is
  /// decided by this, not by the sender's time: a sender's clock, or the
  /// correction for it, must not hide new messages as already read.
  final DateTime? receivedAt;

  /// When it reached this device, as far as known.
  DateTime get arrivedAt => receivedAt ?? createdAt;

  /// A locally recognized transfer status rendered as text by old clients.
  /// Never serialized or taken from a peer. The original body stays intact.
  final bool legacyTransferControl;

  /// Durable tombstone. Keep the ID so legacy replay cannot resurrect it.
  final bool deleted;
  final String? replyToMessageId;
  final String? replySnippet;
  final String? replySenderDeviceId;
  final String? replySenderDisplayName;

  /// Non-null on v0.3.2+ messages that carry a file or image attachment.
  /// `body` may still hold a short caption alongside the attachment.
  final AttachmentDescriptor? attachment;

  /// Signed group event ID is [id]; bytes may come from any authorized provider.
  final GroupFileManifest? groupFile;

  /// Optional signed group poll payload carried by a normal message event.
  /// Older clients render the accompanying [body] fallback text.
  final PollDefinition? poll;
  final PollVote? pollVote;
  final bool pollClosed;

  /// Latest vote event per voter known to the creator when closing the poll.
  /// A later-arriving vote outside this signed checkpoint stays unconfirmed.
  final Map<String, String> pollClosedCheckpoint;

  /// Stable journal ordering metadata for projected group history. The
  /// displayed [createdAt] remains the author's timestamp, while these fields
  /// keep delayed and partitioned events in deterministic order.
  final int? groupHistoryLamport;
  final String? groupHistoryAuthorDeviceId;
  final int? groupHistorySequence;
  final String? groupHistoryEventId;

  /// The group history fields are what a live copy claimed, not yet the
  /// signed event's: they order the message, nothing else trusts them.
  final bool groupHistoryClaimed;

  /// The signed event this message is, once known (never a claim).
  String? get verifiedGroupHistoryEventId =>
      groupHistoryClaimed ? null : groupHistoryEventId;

  /// Telegram-style media-group id. Consecutive same-sender messages that
  /// share an `albumId` render as a single album bubble in the UI; null
  /// for standalone messages (text-only OR singleton captioned image).
  final String? albumId;
  final TransportKind? transportKind;
  final TransportPathKind? transportPath;
  final String? transportDetail;

  /// The route this message took to (outbound) or from (inbound) the peer,
  /// when known.
  final MessageRoute? route;

  /// [route], or for messages from before routes were recorded, what their
  /// transport fields tell.
  MessageRoute? get effectiveRoute =>
      route ?? MessageRoute.fromTransport(transportKind, transportPath);

  final Map<String, DeliveryState> recipientStates;
  final Map<String, Set<String>> reactions;

  /// Last authenticated change per reaction author/emoji. This lets a
  /// delayed toggle lose deterministically to a newer toggle and survives
  /// restart without relying on wall-clock arrival order.
  final Map<String, DateTime> reactionClocks;

  /// Every route this message took, with how far it got on each: for an
  /// incoming message the routes its copies arrived by; for an outgoing one
  /// the routes it was sent on, per group member in a group.
  final List<RouteTrace> routeTrace;

  /// When each recipient read it (outgoing), by device id.
  final Map<String, DateTime> recipientReadAt;

  /// The preview of its link that its sender attached (and this device
  /// checked), if any.
  final LinkPreview? linkPreview;

  /// [routeTrace] with [trace] merged in: a route's mark only goes up, and
  /// keeps the time it was first reached.
  List<RouteTrace> tracedWith(RouteTrace trace, {List<RouteTrace>? prior}) {
    final merged = <RouteTrace>[];
    var found = false;
    for (final existing in prior ?? routeTrace) {
      if (existing.route != trace.route || existing.deviceId != trace.deviceId) {
        merged.add(existing);
        continue;
      }
      found = true;
      final change = routeTraceChange(
        existing.mark.index,
        trace.mark.index,
        existing.bytes,
        trace.bytes,
      );
      if (change == null) {
        merged.add(existing);
        continue;
      }
      final evidence = change.promote ? trace : existing;
      merged.add(
        RouteTrace(
          route: evidence.route,
          mark: evidence.mark,
          at: evidence.at,
          signedAt: evidence.signedAt,
          observedAt: evidence.observedAt,
          receiptDeviceId: evidence.receiptDeviceId,
          deviceId: evidence.deviceId,
          bytes: change.bytes,
        ),
      );
    }
    if (!found && merged.length < RouteTrace.maxPerMessage) merged.add(trace);
    return merged;
  }

  String get bodyPreview => body.replaceAll('\n', ' ');
  bool get isEdited => editedAt != null;
  bool get hasRecipientStates => recipientStates.isNotEmpty;
  bool get hasAttachment => attachment != null;
  bool get hasReplyPreview =>
      replyToMessageId != null &&
      replyToMessageId!.isNotEmpty &&
      replySnippet != null &&
      replySnippet!.trim().isNotEmpty;

  ChatMessage copyWith({
    String? body,
    DeliveryState? state,
    DateTime? editedAt,
    String? editClock,
    DateTime? receivedAt,
    bool? legacyTransferControl,
    bool? deleted,
    String? replyToMessageId,
    String? replySnippet,
    String? replySenderDeviceId,
    String? replySenderDisplayName,
    AttachmentDescriptor? attachment,
    bool clearAttachment = false,
    PollDefinition? poll,
    PollVote? pollVote,
    bool? pollClosed,
    Map<String, String>? pollClosedCheckpoint,
    int? groupHistoryLamport,
    String? groupHistoryAuthorDeviceId,
    int? groupHistorySequence,
    String? groupHistoryEventId,
    bool? groupHistoryClaimed,
    String? albumId,
    TransportKind? transportKind,
    TransportPathKind? transportPath,
    String? transportDetail,
    MessageRoute? route,
    bool clearRoute = false,
    Map<String, DeliveryState>? recipientStates,
    Map<String, Set<String>>? reactions,
    Map<String, DateTime>? reactionClocks,
    List<RouteTrace>? routeTrace,
    Map<String, DateTime>? recipientReadAt,
    LinkPreview? linkPreview,
    bool clearLinkPreview = false,
  }) {
    return ChatMessage(
      id: id,
      conversationId: conversationId,
      senderDeviceId: senderDeviceId,
      recipientDeviceId: recipientDeviceId,
      body: body ?? this.body,
      outbound: outbound,
      state: state ?? this.state,
      createdAt: createdAt,
      senderDisplayName: senderDisplayName,
      untrusted: untrusted,
      editedAt: editedAt ?? this.editedAt,
      // An explicitly supplied edit body and time are a new revision even
      // when the timestamp equals the old one; do not inherit its stamp.
      editClock:
          editClock ??
          ((editedAt != null &&
                  (body != null ||
                      !(this.editedAt?.isAtSameMomentAs(editedAt) ?? false)))
              ? null
              : this.editClock),
      receivedAt: receivedAt ?? this.receivedAt,
      legacyTransferControl: legacyTransferControl ??
          (this.legacyTransferControl && body == null && editedAt == null),
      deleted: deleted ?? this.deleted,
      replyToMessageId: replyToMessageId ?? this.replyToMessageId,
      replySnippet: replySnippet ?? this.replySnippet,
      replySenderDeviceId: replySenderDeviceId ?? this.replySenderDeviceId,
      replySenderDisplayName:
          replySenderDisplayName ?? this.replySenderDisplayName,
      attachment: clearAttachment ? null : (attachment ?? this.attachment),
      groupFile: groupFile,
      poll: poll ?? this.poll,
      pollVote: pollVote ?? this.pollVote,
      pollClosed: pollClosed ?? this.pollClosed,
      pollClosedCheckpoint: pollClosedCheckpoint ?? this.pollClosedCheckpoint,
      groupHistoryLamport: groupHistoryLamport ?? this.groupHistoryLamport,
      groupHistoryAuthorDeviceId:
          groupHistoryAuthorDeviceId ?? this.groupHistoryAuthorDeviceId,
      groupHistorySequence: groupHistorySequence ?? this.groupHistorySequence,
      groupHistoryEventId: groupHistoryEventId ?? this.groupHistoryEventId,
      groupHistoryClaimed: groupHistoryClaimed ?? this.groupHistoryClaimed,
      albumId: albumId ?? this.albumId,
      transportKind: transportKind ?? this.transportKind,
      transportPath: transportPath ?? this.transportPath,
      transportDetail: transportDetail ?? this.transportDetail,
      route: clearRoute ? null : route ?? this.route,
      recipientStates: recipientStates ?? this.recipientStates,
      reactions: reactions ?? this.reactions,
      reactionClocks: reactionClocks ?? this.reactionClocks,
      routeTrace: routeTrace ?? this.routeTrace,
      recipientReadAt: recipientReadAt ?? this.recipientReadAt,
      linkPreview: clearLinkPreview ? null : linkPreview ?? this.linkPreview,
    );
  }

  Map<String, dynamic> toJson({bool forSync = false}) {
    return {
      'id': id,
      'conversationId': conversationId,
      'senderDeviceId': senderDeviceId,
      'recipientDeviceId': recipientDeviceId,
      'body': body,
      'outbound': outbound,
      'state': state.name,
      'createdAt': createdAt.toIso8601String(),
      'senderDisplayName': senderDisplayName,
      'untrusted': untrusted,
      'editedAt': editedAt?.toIso8601String(),
      if (!forSync && editClock != null) 'editClock': editClock,
      if (receivedAt != null) 'receivedAt': receivedAt!.toIso8601String(),
      if (deleted) 'deleted': true,
      'replyToMessageId': replyToMessageId,
      'replySnippet': replySnippet,
      'replySenderDeviceId': replySenderDeviceId,
      'replySenderDisplayName': replySenderDisplayName,
      if (attachment != null) 'attachment': attachment!.toJson(),
      if (groupFile != null) 'groupFile': groupFile!.toPayload(),
      if (poll != null) 'poll': poll!.toJson(),
      if (pollVote != null) 'pollVote': pollVote!.toJson(),
      if (pollClosed) 'pollClosed': true,
      if (pollClosedCheckpoint.isNotEmpty || pollClosed)
        'pollClosedCheckpoint': pollClosedCheckpoint,
      if (groupHistoryLamport != null)
        'groupHistoryLamport': groupHistoryLamport,
      if (groupHistoryAuthorDeviceId != null)
        'groupHistoryAuthorDeviceId': groupHistoryAuthorDeviceId,
      if (groupHistorySequence != null)
        'groupHistorySequence': groupHistorySequence,
      if (groupHistoryEventId != null)
        'groupHistoryEventId': groupHistoryEventId,
      if (groupHistoryClaimed) 'groupHistoryClaimed': true,
      if (albumId != null) 'albumId': albumId,
      if (transportKind != null) 'transportKind': transportKind!.name,
      if (transportPath != null) 'transportPath': transportPath!.name,
      if (transportDetail != null) 'transportDetail': transportDetail,
      if (route != null) 'route': route!.name,
      'recipientStates': recipientStates.map(
        (deviceId, state) => MapEntry(deviceId, state.name),
      ),
      if (reactions.isNotEmpty)
        'reactions': {
          for (final entry in reactions.entries)
            entry.key: entry.value.toList(growable: false),
        },
      if (reactionClocks.isNotEmpty)
        'reactionClocks': {
          for (final entry in reactionClocks.entries)
            entry.key: entry.value.toIso8601String(),
        },
      if (routeTrace.isNotEmpty)
        'routeTrace': [for (final trace in routeTrace) trace.toJson()],
      if (recipientReadAt.isNotEmpty)
        'recipientReadAt': {
          for (final entry in recipientReadAt.entries)
            entry.key: entry.value.toIso8601String(),
        },
      if (linkPreview case final preview?) 'linkPreview': preview.toJson(),
    };
  }

  // These tables are immutable across all rows in a snapshot or page.
  static final _transportKinds = TransportKind.values.asNameMap();
  static final _transportPaths = TransportPathKind.values.asNameMap();
  static final _routes = MessageRoute.values.asNameMap();

  static Map<String, DateTime>? _receiptTimes(Map<String, dynamic>? raw) {
    if (raw == null || raw.isEmpty) return null;
    final result = <String, DateTime>{};
    for (final entry in raw.entries) {
      final value = entry.value;
      if (value is! String || value.isEmpty) continue;
      final parsed = DateTime.tryParse(value);
      if (parsed != null) result[entry.key] = parsed.toUtc();
    }
    return result;
  }

  factory ChatMessage.fromJson(
    Map<String, dynamic> json, {
    bool forSync = false,
  }) {
    final rawRecipientStates =
        json['recipientStates'] as Map<String, dynamic>? ?? const {};
    final rawReactions = json['reactions'] as Map<String, dynamic>? ?? const {};
    final received = json['receivedAt'] as String?;
    final readAt = json['recipientReadAt'];
    // Imported history often has the same creation and receipt text.
    // Keep creation parsing at its original validation point.
    late final createdText = json['createdAt'] as String;
    late final created = DateTime.parse(createdText);
    return ChatMessage(
      id: json['id'] as String,
      conversationId: json['conversationId'] as String,
      senderDeviceId: json['senderDeviceId'] as String,
      recipientDeviceId: json['recipientDeviceId'] as String,
      body: json['body'] as String,
      outbound: json['outbound'] as bool,
      state: DeliveryState.values.byName(json['state'] as String),
      createdAt: created,
      senderDisplayName: json['senderDisplayName'] as String?,
      untrusted: json['untrusted'] as bool? ?? false,
      deleted: json['deleted'] as bool? ?? false,
      editedAt: json['editedAt'] == null
          ? null
          : DateTime.parse(json['editedAt'] as String),
      editClock:
          !forSync &&
              json['editClock'] is String &&
              (json['editClock'] as String).length <= 200
          ? json['editClock'] as String
          : null,
      receivedAt: received == null || received.isEmpty
          ? null
          : received == createdText
          ? created
          : DateTime.tryParse(received),
      replyToMessageId: json['replyToMessageId'] as String?,
      replySnippet: json['replySnippet'] as String?,
      replySenderDeviceId: json['replySenderDeviceId'] as String?,
      replySenderDisplayName: json['replySenderDisplayName'] as String?,
      attachment: json['attachment'] is Map<String, dynamic>
          ? AttachmentDescriptor.fromJson(
              json['attachment'] as Map<String, dynamic>,
            )
          : null,
      albumId: json['albumId'] as String?,
      groupFile: json['groupFile'] is Map<String, dynamic>
          ? GroupFileManifest.fromPayload(
              json['groupFile'] as Map<String, dynamic>,
            )
          : null,
      poll: json['poll'] is Map<String, dynamic>
          ? PollDefinition.fromJson(json['poll'] as Map<String, dynamic>)
          : null,
      pollVote: json['pollVote'] is Map<String, dynamic>
          ? PollVote.fromJson(json['pollVote'] as Map<String, dynamic>)
          : null,
      pollClosed: json['pollClosed'] == true,
      pollClosedCheckpoint: (json['pollClosedCheckpoint'] as Map?)?.map(
        (key, value) => MapEntry(key as String, value as String),
      ),
      groupHistoryLamport: json['groupHistoryLamport'] as int?,
      groupHistoryAuthorDeviceId: json['groupHistoryAuthorDeviceId'] as String?,
      groupHistorySequence: json['groupHistorySequence'] as int?,
      groupHistoryEventId: json['groupHistoryEventId'] as String?,
      groupHistoryClaimed: json['groupHistoryClaimed'] == true,
      transportKind: _transportKinds[json['transportKind']],
      transportPath: _transportPaths[json['transportPath']],
      transportDetail: json['transportDetail'] as String?,
      route: _routes[json['route']],
      recipientStates: rawRecipientStates.isEmpty
          ? null
          : rawRecipientStates.map(
              (deviceId, value) => MapEntry(
                deviceId,
                DeliveryState.values.byName(value as String),
              ),
            ),
      reactions: rawReactions.isEmpty
          ? null
          : {
              for (final entry in rawReactions.entries)
                entry.key: (entry.value as List).cast<String>().toSet(),
            },
      reactionClocks: _receiptTimes(
        json['reactionClocks'] as Map<String, dynamic>?,
      ),
      routeTrace: json['routeTrace'] == null
          ? null
          : RouteTrace.listFromJson(json['routeTrace']),
      recipientReadAt: _receiptTimes(
        readAt is Map<String, dynamic> ? readAt : null,
      ),
      linkPreview: LinkPreview.fromJson(json['linkPreview']),
    );
  }
}

/// How far a message got on one route. Append only.
enum MessageRouteMark {
  /// Handed to the route (a live connection took it).
  sent,

  /// Left on a relay or carrier that keeps it until they fetch it.
  stored,

  /// The route itself reported it reached their device (a radio ack).
  reachedDevice,

  /// Their receipt names this route: it arrived this way. For an incoming
  /// message: a copy arrived this way.
  confirmed,
}

/// One route of a message, how far it got, and when.
class RouteTrace {
  const RouteTrace({
    required this.route,
    required this.mark,
    required this.at,
    this.signedAt,
    this.observedAt,
    this.receiptDeviceId,
    this.deviceId,
    this.bytes,
  });

  /// Routes kept per message (members × routes in a group).
  static const int maxPerMessage = 64;

  final MessageRoute route;
  final MessageRouteMark mark;
  final DateTime at;

  /// Original timestamp carried by a signed remote receipt, when known.
  final DateTime? signedAt;

  /// Time this device received that receipt, on this device's wall clock.
  final DateTime? observedAt;

  /// Authenticated sender of the receipt, including for direct chats.
  final String? receiptDeviceId;

  /// The group member this is about; null in a direct chat.
  final String? deviceId;

  /// For a file: how much of it went this way.
  final int? bytes;

  Map<String, dynamic> toJson() => {
    'route': route.name,
    'mark': mark.name,
    'at': at.toUtc().toIso8601String(),
    if (signedAt != null) 'signedAt': signedAt!.toUtc().toIso8601String(),
    if (observedAt != null) 'observedAt': observedAt!.toUtc().toIso8601String(),
    if (receiptDeviceId != null) 'receiptDeviceId': receiptDeviceId,
    if (deviceId != null) 'deviceId': deviceId,
    if (bytes != null) 'bytes': bytes,
  };

  static RouteTrace? fromJson(Object? json) {
    if (json is! Map) return null;
    final route = MessageRoute.values.asNameMap()[json['route']];
    final mark = MessageRouteMark.values.asNameMap()[json['mark']];
    final at = json['at'] is String
        ? DateTime.tryParse(json['at'] as String)?.toUtc()
        : null;
    final deviceId = json['deviceId'];
    final bytes = json['bytes'];
    if (route == null || mark == null || at == null) return null;
    return RouteTrace(
      route: route,
      mark: mark,
      at: at,
      signedAt: json['signedAt'] is String ? DateTime.tryParse(json['signedAt'] as String)?.toUtc() : null,
      observedAt: json['observedAt'] is String ? DateTime.tryParse(json['observedAt'] as String)?.toUtc() : null,
      receiptDeviceId: json['receiptDeviceId'] is String ? json['receiptDeviceId'] as String : null,
      deviceId: deviceId is String ? deviceId : null,
      bytes: bytes is int && bytes >= 0 ? bytes : null,
    );
  }

  static List<RouteTrace> listFromJson(Object? json) => [
    if (json is List)
      for (final entry in json.take(maxPerMessage))
        if (fromJson(entry) case final RouteTrace trace) trace,
  ];
}

class GroupMemberProfile {
  GroupMemberProfile({
    required this.accountId,
    required this.deviceId,
    required this.displayName,
    required this.bio,
    required this.relayCapable,
    required this.publicKeyBase64,
    required List<PeerEndpoint> routeHints,
    this.signingPublicKeyBase64,
    this.irohEndpointId,
    this.capabilities = const <TransportKind>[],
    this.featureCapabilities = const <ApplicationCapability>[],
    this.featureCapabilityVersion = 0,
    this.carrierAddresses = const <TransportKind, String>{},
    this.carrierAddressesKnown = false,
  }) : routeHints = prunePeerEndpointsByKind(routeHints);

  final String accountId;
  final String deviceId;
  final String displayName;
  final String bio;
  final bool relayCapable;
  final String publicKeyBase64;
  final List<PeerEndpoint> routeHints;
  final String? signingPublicKeyBase64;
  final String? irohEndpointId;
  final List<TransportKind> capabilities;
  final List<ApplicationCapability> featureCapabilities;
  final int featureCapabilityVersion;

  /// The carrier addresses the member publishes to its groups (Nostr, Tor,
  /// radios; email and Matrix only if it allows), so members who are not
  /// each other's contacts can still reach each other there.
  final Map<TransportKind, String> carrierAddresses;

  /// False from older clients, which do not send the field: unknown, keep
  /// what was known. True with an empty map: the member withdrew them all.
  final bool carrierAddressesKnown;

  GroupMemberProfile copyWith({
    String? displayName,
    String? bio,
    bool? relayCapable,
    List<PeerEndpoint>? routeHints,
    String? signingPublicKeyBase64,
    String? irohEndpointId,
    List<TransportKind>? capabilities,
    List<ApplicationCapability>? featureCapabilities,
    int? featureCapabilityVersion,
    Map<TransportKind, String>? carrierAddresses,
    bool? carrierAddressesKnown,
  }) {
    return GroupMemberProfile(
      carrierAddressesKnown:
          carrierAddressesKnown ?? this.carrierAddressesKnown,
      accountId: accountId,
      deviceId: deviceId,
      displayName: displayName ?? this.displayName,
      bio: bio ?? this.bio,
      relayCapable: relayCapable ?? this.relayCapable,
      publicKeyBase64: publicKeyBase64,
      routeHints: routeHints ?? this.routeHints,
      signingPublicKeyBase64:
          signingPublicKeyBase64 ?? this.signingPublicKeyBase64,
      irohEndpointId: irohEndpointId ?? this.irohEndpointId,
      capabilities: capabilities ?? this.capabilities,
      featureCapabilities: featureCapabilities ?? this.featureCapabilities,
      featureCapabilityVersion:
          featureCapabilityVersion ?? this.featureCapabilityVersion,
      carrierAddresses: carrierAddresses ?? this.carrierAddresses,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'profileVersion': 3,
      if (carrierAddressesKnown)
        'carrierAddresses': {
          for (final MapEntry(:key, :value) in carrierAddresses.entries)
            key.name: value,
        },
      if (signingPublicKeyBase64 != null)
        'signingPublicKeyBase64': signingPublicKeyBase64,
      if (irohEndpointId != null) 'irohEndpointId': irohEndpointId,
      'capabilities': capabilities.map((entry) => entry.name).toList(),
      'featureCapabilities': featureCapabilities
          .map((entry) => entry.name)
          .toList(),
      'featureCapabilityVersion': featureCapabilityVersion,
      'accountId': accountId,
      'deviceId': deviceId,
      'displayName': displayName,
      'bio': bio,
      'relayCapable': relayCapable,
      'publicKeyBase64': publicKeyBase64,
      'routeHints': routeHints.map((route) => route.toJson()).toList(),
    };
  }

  factory GroupMemberProfile.fromJson(Map<String, dynamic> json) {
    return GroupMemberProfile(
      signingPublicKeyBase64: json['signingPublicKeyBase64'] as String?,
      irohEndpointId: json['irohEndpointId'] as String?,
      capabilities: (json['capabilities'] as List<dynamic>? ?? const [])
          .whereType<String>()
          .expand(
            (name) => TransportKind.values.where((kind) => kind.name == name),
          )
          .toList(),
      featureCapabilities: applicationCapabilitiesFromJson(
        json['featureCapabilities'],
      ),
      featureCapabilityVersion: json['featureCapabilityVersion'] as int? ?? 0,
      accountId: json['accountId'] as String,
      deviceId: json['deviceId'] as String,
      displayName: json['displayName'] as String,
      bio: json['bio'] as String? ?? '',
      relayCapable: json['relayCapable'] as bool? ?? true,
      publicKeyBase64: json['publicKeyBase64'] as String,
      routeHints: _peerEndpointsFromJsonList(
        json['routeHints'] as List<dynamic>? ?? const [],
        expandMissingProtocol: true,
      ),
      carrierAddresses:
          _carrierAddressMapFromJson(json['carrierAddresses']) ?? const {},
      carrierAddressesKnown: json['carrierAddresses'] is Map,
    );
  }
}

class GroupRecord {
  GroupRecord({
    required this.groupId,
    required this.title,
    required this.ownerDeviceId,
    required List<String> adminDeviceIds,
    List<String> moderatorDeviceIds = const <String>[],
    required List<String> memberDeviceIds,
    required List<String> removedDeviceIds,
    List<GroupMemberProfile> memberProfiles = const <GroupMemberProfile>[],
    required this.membershipVersion,
    this.profileRevision = 0,
    required this.createdAt,
    required this.updatedAt,
    this.localRemovedAt,
    this.dissolvedAt,
    this.mirroredVia,
    this.memberAccounts = const <GroupAccountMember>[],
    this.confirmNewDevices = false,
    List<GroupMemberProfile> siblingProfiles = const <GroupMemberProfile>[],
    List<String> suppressedDeviceIds = const <String>[],
  }) : adminDeviceIds = _normalizedGroupRoleIds(
         ownerDeviceId: ownerDeviceId,
         memberDeviceIds: memberDeviceIds,
         removedDeviceIds: removedDeviceIds,
         roleDeviceIds: adminDeviceIds,
       ),
       moderatorDeviceIds = _normalizedGroupRoleIds(
         ownerDeviceId: ownerDeviceId,
         memberDeviceIds: memberDeviceIds,
         removedDeviceIds: removedDeviceIds,
         roleDeviceIds: moderatorDeviceIds,
         excludedRoleDeviceIds: _normalizedGroupRoleIds(
           ownerDeviceId: ownerDeviceId,
           memberDeviceIds: memberDeviceIds,
           removedDeviceIds: removedDeviceIds,
           roleDeviceIds: adminDeviceIds,
         ),
       ),
       memberDeviceIds = _dedupeIds([ownerDeviceId, ...memberDeviceIds]),
       removedDeviceIds = _dedupeIds(
         removedDeviceIds,
       ).where((deviceId) => deviceId != ownerDeviceId).toList(),
       memberProfiles = _dedupeMemberProfiles(memberProfiles),
       siblingProfiles = _dedupeMemberProfiles(siblingProfiles),
       suppressedDeviceIds = List.unmodifiable(suppressedDeviceIds);

  final String groupId;
  final String title;
  final String ownerDeviceId;
  final List<String> adminDeviceIds;
  final List<String> moderatorDeviceIds;
  final List<String> memberDeviceIds;
  final List<String> removedDeviceIds;
  final List<GroupMemberProfile> memberProfiles;
  final int membershipVersion;

  /// Raised by the owner when only member profiles changed (new routes,
  /// carriers, capabilities): members take such a record at the same
  /// [membershipVersion], so it never competes with a membership change.
  final int profileRevision;
  final DateTime createdAt;
  final DateTime updatedAt;

  /// Set when the local user explicitly removes a group they have already
  /// left (or were removed from) from their visible groups list. Local-only:
  /// never sent on the wire; never read by other devices' membership logic.
  /// Null means the group should still appear in the UI.
  final DateTime? localRemovedAt;

  /// Set when the owner has dissolved the group for everyone. Once a group
  /// is dissolved it has no active members, no roles, and no future state
  /// transitions — every recipient drops to the "you left" UX. Carried on
  /// the wire so an inbound dissolve envelope propagates the state.
  final DateTime? dissolvedAt;

  /// Set on a group this device is not a member of but shows through
  /// another of this account's devices (its gateway, this device id): that
  /// device passes the group's messages on and posts what is written here.
  /// Local only.
  final String? mirroredVia;

  bool get isDissolved => dissolvedAt != null;

  /// This record as members sign and hold it: without the local, resolved
  /// view of effective siblings.
  GroupRecord get signedView =>
      siblingProfiles.isEmpty && suppressedDeviceIds.isEmpty
      ? this
      : copyWith(siblingProfiles: const [], suppressedDeviceIds: const []);

  /// Account members (M29): signed, with a device list pinned by digest.
  /// The device fields above hold their *projection*, which is what apps
  /// without groupAccountsV1 read. Empty for every group made before.
  final List<GroupAccountMember> memberAccounts;

  /// Owner-set: a new device of a member account waits for approval.
  final bool confirmNewDevices;

  /// Local only, never serialized and never on the wire: devices of member
  /// accounts that act in this group without being in the projection, and
  /// projected devices that are revoked or unusable here. Rebuilt by
  /// `resolveGroup` from the signed record and the device lists.
  final List<GroupMemberProfile> siblingProfiles;
  final List<String> suppressedDeviceIds;

  List<String> get activeMemberDeviceIds => isDissolved
      ? const <String>[]
      : [
          for (final deviceId in memberDeviceIds)
            if (!removedDeviceIds.contains(deviceId) &&
                !suppressedDeviceIds.contains(deviceId))
              deviceId,
          for (final profile in siblingProfiles)
            if (!removedDeviceIds.contains(profile.deviceId) &&
                !suppressedDeviceIds.contains(profile.deviceId) &&
                !memberDeviceIds.contains(profile.deviceId))
              profile.deviceId,
        ];

  // A single-identity check should not materialize every device or
  // revisit the suppression lists once per member.
  bool hasActiveMember(String deviceId) =>
      !isDissolved &&
      !removedDeviceIds.contains(deviceId) &&
      !suppressedDeviceIds.contains(deviceId) &&
      (memberDeviceIds.contains(deviceId) ||
          siblingProfiles.any((profile) => profile.deviceId == deviceId));

  GroupMemberRole? roleFor(String deviceId) {
    if (!hasActiveMember(deviceId)) {
      return null;
    }
    if (deviceId == ownerDeviceId) {
      return GroupMemberRole.owner;
    }
    if (adminDeviceIds.contains(deviceId)) {
      return GroupMemberRole.admin;
    }
    if (moderatorDeviceIds.contains(deviceId)) {
      return GroupMemberRole.moderator;
    }
    return GroupMemberRole.member;
  }

  bool canAssignRoles(String actorDeviceId) =>
      roleFor(actorDeviceId) == GroupMemberRole.owner;

  bool canAddMembers(String actorDeviceId) {
    final role = roleFor(actorDeviceId);
    return role == GroupMemberRole.owner || role == GroupMemberRole.admin;
  }

  bool canRemoveMember({
    required String actorDeviceId,
    required String memberDeviceId,
  }) {
    final actorRole = roleFor(actorDeviceId);
    final memberRole = roleFor(memberDeviceId);
    if (actorRole == null || memberRole == null) {
      return false;
    }
    if (memberRole == GroupMemberRole.owner) {
      return false;
    }
    if (actorRole == GroupMemberRole.owner) {
      return true;
    }
    if (actorRole == GroupMemberRole.admin) {
      return memberRole == GroupMemberRole.member ||
          memberRole == GroupMemberRole.moderator;
    }
    return false;
  }

  GroupMemberProfile? memberProfileFor(String deviceId) {
    for (final profile in memberProfiles) {
      if (profile.deviceId == deviceId) {
        return profile;
      }
    }
    for (final profile in siblingProfiles) {
      if (profile.deviceId == deviceId) {
        return profile;
      }
    }
    return null;
  }

  /// The member account [deviceId] belongs to, if it is one of a member
  /// account's devices (projected or not).
  GroupAccountMember? accountOf(String deviceId) {
    final accountId = memberProfileFor(deviceId)?.accountId;
    if (accountId == null) return null;
    for (final entry in memberAccounts) {
      if (entry.accountId == accountId) return entry;
    }
    return null;
  }

  /// This record with every link-local or zoned route (169.254, fe80, `%`)
  /// of its member profiles left out: a group record from the network never
  /// brings those in. The same record when there is none.
  GroupRecord withoutLinkScopedRoutes() {
    bool scoped(GroupMemberProfile profile) =>
        profile.routeHints.any((route) => isLinkScopedHost(route.host));
    if (!memberProfiles.any(scoped)) return this;
    return copyWith(
      memberProfiles: [
        for (final profile in memberProfiles)
          scoped(profile)
              ? profile.copyWith(
                  routeHints: prunePeerEndpointsByKind(
                    profile.routeHints,
                    dropLinkScoped: true,
                  ),
                )
              : profile,
      ],
    );
  }

  GroupRecord copyWith({
    String? title,
    String? ownerDeviceId,
    List<String>? adminDeviceIds,
    List<String>? moderatorDeviceIds,
    List<String>? memberDeviceIds,
    List<String>? removedDeviceIds,
    List<GroupMemberProfile>? memberProfiles,
    int? membershipVersion,
    int? profileRevision,
    DateTime? updatedAt,
    DateTime? localRemovedAt,
    DateTime? dissolvedAt,
    bool clearLocalRemovedAt = false,
    String? mirroredVia,
    List<GroupAccountMember>? memberAccounts,
    bool? confirmNewDevices,
    List<GroupMemberProfile>? siblingProfiles,
    List<String>? suppressedDeviceIds,
  }) {
    return GroupRecord(
      memberAccounts: memberAccounts ?? this.memberAccounts,
      confirmNewDevices: confirmNewDevices ?? this.confirmNewDevices,
      siblingProfiles: siblingProfiles ?? this.siblingProfiles,
      suppressedDeviceIds: suppressedDeviceIds ?? this.suppressedDeviceIds,
      groupId: groupId,
      title: title ?? this.title,
      ownerDeviceId: ownerDeviceId ?? this.ownerDeviceId,
      adminDeviceIds: adminDeviceIds ?? this.adminDeviceIds,
      moderatorDeviceIds: moderatorDeviceIds ?? this.moderatorDeviceIds,
      memberDeviceIds: memberDeviceIds ?? this.memberDeviceIds,
      removedDeviceIds: removedDeviceIds ?? this.removedDeviceIds,
      memberProfiles: memberProfiles ?? this.memberProfiles,
      membershipVersion: membershipVersion ?? this.membershipVersion,
      profileRevision: profileRevision ?? this.profileRevision,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      localRemovedAt: clearLocalRemovedAt
          ? null
          : (localRemovedAt ?? this.localRemovedAt),
      dissolvedAt: dissolvedAt ?? this.dissolvedAt,
      mirroredVia: mirroredVia ?? this.mirroredVia,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'groupId': groupId,
      'title': title,
      'ownerDeviceId': ownerDeviceId,
      'adminDeviceIds': adminDeviceIds,
      'moderatorDeviceIds': moderatorDeviceIds,
      'memberDeviceIds': memberDeviceIds,
      'removedDeviceIds': removedDeviceIds,
      'memberProfiles': memberProfiles
          .map((profile) => profile.toJson())
          .toList(),
      'membershipVersion': membershipVersion,
      if (profileRevision > 0) 'profileRevision': profileRevision,
      'createdAt': createdAt.toIso8601String(),
      'updatedAt': updatedAt.toIso8601String(),
      'localRemovedAt': localRemovedAt?.toIso8601String(),
      'dissolvedAt': dissolvedAt?.toIso8601String(),
      if (mirroredVia != null) 'mirroredVia': mirroredVia,
      if (memberAccounts.isNotEmpty)
        'memberAccounts': [for (final entry in memberAccounts) entry.toJson()],
      if (confirmNewDevices) 'confirmNewDevices': true,
    };
  }

  factory GroupRecord.fromJson(Map<String, dynamic> json) {
    final createdAt = DateTime.parse(json['createdAt'] as String);
    return GroupRecord(
      // Lenient here (a bad entry is dropped); the membership history parses
      // the same field strictly before it believes a signed record.
      memberAccounts: [
        if (json['memberAccounts'] is List)
          for (final raw in (json['memberAccounts'] as List).take(
            maxGroupAccounts,
          ))
            ?GroupAccountMember.tryParse(raw),
      ],
      confirmNewDevices: json['confirmNewDevices'] == true,
      groupId: json['groupId'] as String,
      title: json['title'] as String,
      ownerDeviceId: json['ownerDeviceId'] as String,
      adminDeviceIds: (json['adminDeviceIds'] as List<dynamic>? ?? const [])
          .cast<String>(),
      moderatorDeviceIds:
          (json['moderatorDeviceIds'] as List<dynamic>? ?? const [])
              .cast<String>(),
      memberDeviceIds: (json['memberDeviceIds'] as List<dynamic>? ?? const [])
          .cast<String>(),
      removedDeviceIds: (json['removedDeviceIds'] as List<dynamic>? ?? const [])
          .cast<String>(),
      memberProfiles: (json['memberProfiles'] as List<dynamic>? ?? const [])
          .cast<Map<String, dynamic>>()
          .map(GroupMemberProfile.fromJson)
          .toList(),
      membershipVersion: json['membershipVersion'] as int? ?? 1,
      profileRevision: switch (json['profileRevision']) {
        final int revision when revision > 0 => revision,
        _ => 0,
      },
      createdAt: createdAt,
      updatedAt:
          DateTime.tryParse(json['updatedAt'] as String? ?? '') ?? createdAt,
      localRemovedAt: DateTime.tryParse(
        json['localRemovedAt'] as String? ?? '',
      ),
      dissolvedAt: DateTime.tryParse(json['dissolvedAt'] as String? ?? ''),
      mirroredVia: json['mirroredVia'] as String?,
    );
  }
}

List<GroupMemberProfile> _dedupeMemberProfiles(
  Iterable<GroupMemberProfile> profiles,
) {
  final seen = <String>{};
  final result = <GroupMemberProfile>[];
  for (final profile in profiles) {
    if (profile.deviceId.trim().isEmpty || !seen.add(profile.deviceId)) {
      continue;
    }
    result.add(profile);
  }
  return result;
}

List<String> _normalizedGroupRoleIds({
  required String ownerDeviceId,
  required Iterable<String> memberDeviceIds,
  required Iterable<String> removedDeviceIds,
  required Iterable<String> roleDeviceIds,
  Iterable<String> excludedRoleDeviceIds = const <String>[],
}) {
  final removed = _dedupeIds(removedDeviceIds).toSet();
  final activeMembers = _dedupeIds([
    ownerDeviceId,
    ...memberDeviceIds,
  ]).where((deviceId) => !removed.contains(deviceId)).toSet();
  final excluded = _dedupeIds(excludedRoleDeviceIds).toSet();
  return _dedupeIds(roleDeviceIds)
      .where(
        (deviceId) =>
            deviceId != ownerDeviceId &&
            activeMembers.contains(deviceId) &&
            !removed.contains(deviceId) &&
            !excluded.contains(deviceId),
      )
      .toList(growable: false);
}

List<String> _dedupeIds(Iterable<String> ids) {
  final seen = <String>{};
  final result = <String>[];
  for (final id in ids) {
    final trimmed = id.trim();
    if (trimmed.isEmpty || !seen.add(trimmed)) {
      continue;
    }
    result.add(trimmed);
  }
  return result;
}

// The decoder owns the backing list. A caller-supplied unmodifiable view
// would not suffice, since its original list could still change.
final class _DecodedHistory extends UnmodifiableListView<ChatMessage> {
  _DecodedHistory(super.source);
}

class ConversationRecord {
  ConversationRecord({
    required this.id,
    required this.kind,
    required this.peerDeviceId,
    required this.messages,
    this.lastReadAt,
    this.draft = '',
    this.pinned = false,
    this.archived = false,
    this.muted = false,
    this.mutedUntil,
    this.mentionsOnly = false,
  });

  final String id;
  final ConversationKind kind;
  final String peerDeviceId;
  final List<ChatMessage> messages;

  bool get hasDecodedHistory => messages is _DecodedHistory;
  bool get hasDecodedDirectHistory =>
      kind == ConversationKind.direct && hasDecodedHistory;

  final DateTime? lastReadAt;

  /// Local-only composer text, encrypted with the vault and never advertised.
  final String draft;
  final bool pinned;
  final bool archived;

  /// Muted until unmuted (see [mutedUntil] for a while).
  final bool muted;

  /// Muted for a while: notifications come back after this time.
  final DateTime? mutedUntil;

  /// Groups: notify only when someone mentions you (or replies to you).
  final bool mentionsOnly;

  /// Whether notifications are off for this chat at [now].
  bool mutedAt(DateTime now) => conversationMuted(muted, mutedUntil, now);

  ConversationRecord copyWith({
    List<ChatMessage>? messages,
    String? draft,
    bool? pinned,
    bool? archived,
    bool? muted,
    DateTime? mutedUntil,
    bool clearMutedUntil = false,
    bool? mentionsOnly,
    DateTime? lastReadAt,
  }) {
    return ConversationRecord(
      draft: draft ?? this.draft,
      pinned: pinned ?? this.pinned,
      archived: archived ?? this.archived,
      muted: muted ?? this.muted,
      mutedUntil: clearMutedUntil ? null : mutedUntil ?? this.mutedUntil,
      mentionsOnly: mentionsOnly ?? this.mentionsOnly,
      id: id,
      kind: kind,
      peerDeviceId: peerDeviceId,
      messages: messages ?? this.messages,
      lastReadAt: lastReadAt ?? this.lastReadAt,
    );
  }

  Map<String, dynamic> toJson({Set<String>? excludeIds}) =>
      _capture(excludeIds, false);

  // A DateTime subclass may change its ISO text even while isUtc is true.
  static bool _stableUtc(DateTime? time) =>
      time == null || (time.runtimeType == DateTime && time.isUtc);

  // The vault worker's JSON encoder invokes the very same toJson method.
  // Never defer user-supplied subclasses, local-time formatting or nested
  // objects that can own mutable data. Always detach the list itself now.
  static Object _captureMessage(ChatMessage row) {
    if (row.runtimeType != ChatMessage ||
        !_stableUtc(row.createdAt) ||
        !_stableUtc(row.editedAt) ||
        !_stableUtc(row.receivedAt) ||
        row.attachment != null ||
        row.groupFile != null ||
        row.poll != null ||
        row.pollVote != null ||
        row.linkPreview != null ||
        row.routeTrace.isNotEmpty ||
        row.recipientReadAt.isNotEmpty ||
        row.reactionClocks.isNotEmpty) {
      return row.toJson();
    }
    return row;
  }

  Map<String, dynamic> _capture(Set<String>? excludeIds, bool worker) {
    return {
      'draft': draft,
      'pinned': pinned,
      'archived': archived,
      'muted': muted,
      if (mutedUntil != null)
        'mutedUntil': mutedUntil!.toUtc().toIso8601String(),
      if (mentionsOnly) 'mentionsOnly': true,
      'id': id,
      'kind': kind.name,
      'peerDeviceId': peerDeviceId,
      'messages': worker
          ? <Object>[
              for (final row in messages)
                if (excludeIds == null || !excludeIds.contains(row.id))
                  _captureMessage(row),
            ]
          : excludeIds == null || excludeIds.isEmpty
          ? messages.map((message) => message.toJson()).toList()
          : [
              for (final m in messages)
                if (!excludeIds.contains(m.id)) m.toJson(),
            ],
      'lastReadAt': lastReadAt?.toIso8601String(),
    };
  }

  factory ConversationRecord.fromJson(Map<String, dynamic> json) {
    final messages = (json['messages'] as List<dynamic>)
        .cast<Map<String, dynamic>>()
        .map(ChatMessage.fromJson)
        .toList();
    final lastReadAtValue = json['lastReadAt'] as String?;
    final inferredLastReadAt = lastReadAtValue == null
        ? (messages.isEmpty
              ? null
              : messages
                    .map((message) => message.createdAt)
                    .reduce(
                      (left, right) => left.isAfter(right) ? left : right,
                    ))
        : DateTime.tryParse(lastReadAtValue);
    final kind = ConversationKind.values.byName(json['kind'] as String);
    return ConversationRecord(
      draft: json['draft'] as String? ?? '',
      pinned: json['pinned'] == true,
      archived: json['archived'] == true,
      muted: json['muted'] == true,
      mutedUntil: DateTime.tryParse(json['mutedUntil'] as String? ?? ''),
      mentionsOnly: json['mentionsOnly'] == true,
      id: json['id'] as String,
      kind: kind,
      peerDeviceId: json['peerDeviceId'] as String,
      messages: kind != ConversationKind.lanLobby && messages.isNotEmpty
          ? _DecodedHistory(messages)
          : messages,
      lastReadAt: inferredLastReadAt,
    );
  }
}

/// A message this device carries for contact [fromDeviceId] to device
/// [toDeviceId], which that contact could not reach. [envelope] stays sealed
/// for the recipient; [hints] are the recipient's routes as the contact
/// knows them (its Iroh endpoint, direct addresses and relay mailboxes).
class PendingForward {
  const PendingForward({
    required this.fromDeviceId,
    required this.toDeviceId,
    required this.envelope,
    required this.hints,
    required this.receivedAt,
    this.attempts = 0,
    this.lastAttemptAt,
    this.ownerBinding,
  });

  final String fromDeviceId;
  final String toDeviceId;
  final RelayEnvelope envelope;
  final Map<String, dynamic> hints;
  final DateTime receivedAt;
  final int attempts;
  final DateTime? lastAttemptAt;
  final String? ownerBinding;

  PendingForward attempted(DateTime at) => PendingForward(
    fromDeviceId: fromDeviceId,
    toDeviceId: toDeviceId,
    envelope: envelope,
    hints: hints,
    receivedAt: receivedAt,
    attempts: attempts + 1,
    lastAttemptAt: at,
    ownerBinding: ownerBinding,
  );

  Map<String, dynamic> toJson() => {
    'from': fromDeviceId,
    'to': toDeviceId,
    'envelope': envelope.toJson(),
    'hints': hints,
    'receivedAt': receivedAt.toUtc().toIso8601String(),
    'attempts': attempts,
    'ownerBinding': ?ownerBinding,
    if (lastAttemptAt != null)
      'lastAttemptAt': lastAttemptAt!.toUtc().toIso8601String(),
  };

  static PendingForward? tryFromJson(Map<String, dynamic> json) {
    try {
      final from = json['from'];
      final to = json['to'];
      final envelope = json['envelope'];
      final hints = json['hints'];
      final receivedAt = DateTime.tryParse(json['receivedAt'] as String? ?? '');
      if (from is! String ||
          to is! String ||
          envelope is! Map<String, dynamic> ||
          hints is! Map<String, dynamic> ||
          receivedAt == null) {
        return null;
      }
      return PendingForward(
        fromDeviceId: from,
        toDeviceId: to,
        envelope: RelayEnvelope.fromJson(envelope),
        hints: hints,
        receivedAt: receivedAt,
        attempts: json['attempts'] as int? ?? 0,
        ownerBinding: json.containsKey('ownerBinding')
            ? (json['ownerBinding'] as String? ?? '')
            : null,
        lastAttemptAt: DateTime.tryParse(
          json['lastAttemptAt'] as String? ?? '',
        ),
      );
    } catch (_) {
      return null;
    }
  }
}

/// The making of an envelope's session-encrypted bytes, deferred to the
/// moment a transport sends it. One call seals; calls made while it runs
/// share it; one that failed lets the next call try again (another route).
class LazySeal {
  LazySeal(this._seal, {this.onSealed, this.stale});

  /// True once what was sealed should not be sent again (the peer has said
  /// something since): the next call seals afresh.
  final bool Function()? stale;

  final Future<RelayEnvelope> Function() _seal;
  final void Function()? onSealed;
  Future<RelayEnvelope>? _running;
  RelayEnvelope? _done;

  bool get isSealed => _done != null;

  /// Sealed, and out of date.
  bool get isStale => _done != null && (stale?.call() ?? false);

  Future<RelayEnvelope> call() {
    if (isStale) _done = null;
    return _done != null ? Future.value(_done) : (_running ??= _run());
  }

  Future<RelayEnvelope> _run() async {
    try {
      final envelope = await _seal();
      _done = envelope;
      onSealed?.call();
      return envelope;
    } catch (_) {
      _running = null;
      rethrow;
    } finally {
      _running = null;
    }
  }
}

class RelayEnvelope {
  RelayEnvelope({
    this.protocolVersion = 2,
    required this.kind,
    required this.messageId,
    required this.conversationId,
    required this.senderAccountId,
    required this.senderDeviceId,
    required this.recipientDeviceId,
    required this.createdAt,
    this.nonceBase64,
    this.ciphertextBase64,
    this.macBase64,
    this.acknowledgedMessageId,
    this.payloadBase64,
    this.ratchetType,
    this.lazy,
  });


  /// Set while the envelope is only a header with a placeholder of the right
  /// size: the session-encrypted bytes are made by [sealed] when a transport
  /// takes the envelope, after any wait for its turn (an Olm message held
  /// after encryption can become unreadable). Not serialized.
  final LazySeal? lazy;

  /// The envelope as it goes on the wire: itself, or sealed now. Copies sent
  /// together by several routes share one seal.
  Future<RelayEnvelope> sealed() => lazy == null ? Future.value(this) : lazy!();

  final int protocolVersion;
  final String kind;
  final String messageId;
  final String conversationId;
  final String senderAccountId;
  final String senderDeviceId;
  final String recipientDeviceId;
  final DateTime createdAt;
  final String? nonceBase64;
  final String? ciphertextBase64;
  final String? macBase64;
  final String? acknowledgedMessageId;
  final String? payloadBase64;

  /// Olm message type for protocolVersion 3: 0 opens a session, 1 continues.
  final int? ratchetType;

  /// Stable v2 AEAD associated-data representation. Map insertion order is
  /// intentional and covered by crypto tests; null acknowledgement targets
  /// remain present so both peers authenticate the same field set.
  List<int> authenticatedHeaderBytes() => utf8.encode(
    jsonEncode(<String, dynamic>{
      'protocolVersion': protocolVersion,
      'kind': kind,
      'messageId': messageId,
      'conversationId': conversationId,
      'senderAccountId': senderAccountId,
      'senderDeviceId': senderDeviceId,
      'recipientDeviceId': recipientDeviceId,
      'createdAt': createdAt.toUtc().toIso8601String(),
      'acknowledgedMessageId': acknowledgedMessageId,
    }),
  );

  Map<String, dynamic> toJson() {
    return {
      'protocolVersion': protocolVersion,
      'kind': kind,
      'messageId': messageId,
      'conversationId': conversationId,
      'senderAccountId': senderAccountId,
      'senderDeviceId': senderDeviceId,
      'recipientDeviceId': recipientDeviceId,
      'createdAt': createdAt.toIso8601String(),
      'nonceBase64': nonceBase64,
      'ciphertextBase64': ciphertextBase64,
      'macBase64': macBase64,
      'acknowledgedMessageId': acknowledgedMessageId,
      'payloadBase64': payloadBase64,
      if (ratchetType != null) 'ratchetType': ratchetType,
    };
  }

  factory RelayEnvelope.fromJson(Map<String, dynamic> json) {
    return RelayEnvelope(
      protocolVersion: (json['protocolVersion'] as num?)?.toInt() ?? 1,
      kind: json['kind'] as String,
      messageId: json['messageId'] as String,
      conversationId: json['conversationId'] as String,
      senderAccountId: json['senderAccountId'] as String,
      senderDeviceId: json['senderDeviceId'] as String,
      recipientDeviceId: json['recipientDeviceId'] as String,
      createdAt: DateTime.parse(json['createdAt'] as String),
      nonceBase64: json['nonceBase64'] as String?,
      ciphertextBase64: json['ciphertextBase64'] as String?,
      macBase64: json['macBase64'] as String?,
      acknowledgedMessageId: json['acknowledgedMessageId'] as String?,
      payloadBase64: json['payloadBase64'] as String?,
      ratchetType: (json['ratchetType'] as num?)?.toInt(),
    );
  }
}

class ChunkHash {
  const ChunkHash({required this.index, required this.hashBase64});

  final int index;
  final String hashBase64;

  Map<String, dynamic> toJson() {
    return {'index': index, 'hashBase64': hashBase64};
  }

  factory ChunkHash.fromJson(Map<String, dynamic> json) {
    return ChunkHash(
      index: json['index'] as int,
      hashBase64: json['hashBase64'] as String,
    );
  }
}

class AttachmentDescriptor {
  const AttachmentDescriptor({
    required this.id,
    required this.fileName,
    required this.mimeType,
    required this.sizeBytes,
    required this.chunkSize,
    required this.chunkHashes,
    required this.encryptionKeyBase64,
    required this.createdAt,
    this.chunkCount = 0,
    this.fileHashBase64 = '',
    this.protocolVersion = 2,
    this.noncePrefixBase64 = '',
    this.presentation = AttachmentPresentation.media,
    this.thumbnailBase64,
    this.voiceMetadata,
  });

  final String id;
  final String fileName;
  final String mimeType;
  final int sizeBytes;
  final int chunkSize;
  final List<ChunkHash> chunkHashes;
  final String encryptionKeyBase64;
  final DateTime createdAt;
  final int chunkCount;
  final String fileHashBase64;

  /// Attachment wire protocol. Missing values decode as v1 so the startup
  /// migration can safely cancel incomplete legacy transfers.
  final int protocolVersion;
  final String noncePrefixBase64;
  final AttachmentPresentation presentation;
  final String? thumbnailBase64;
  final VoiceMessageMetadata? voiceMetadata;

  int get effectiveChunkCount =>
      chunkCount > 0 ? chunkCount : chunkHashes.length;

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'fileName': fileName,
      'mimeType': mimeType,
      'sizeBytes': sizeBytes,
      'chunkSize': chunkSize,
      'chunkHashes': chunkHashes.map((hash) => hash.toJson()).toList(),
      'chunkCount': effectiveChunkCount,
      if (fileHashBase64.isNotEmpty) 'fileHashBase64': fileHashBase64,
      'protocolVersion': protocolVersion,
      if (noncePrefixBase64.isNotEmpty) 'noncePrefixBase64': noncePrefixBase64,
      'presentation': presentation.name,
      if (thumbnailBase64 != null) 'thumbnailBase64': thumbnailBase64,
      if (voiceMetadata != null) 'voiceMetadata': voiceMetadata!.toJson(),
      'encryptionKeyBase64': encryptionKeyBase64,
      'createdAt': createdAt.toIso8601String(),
    };
  }

  factory AttachmentDescriptor.fromJson(Map<String, dynamic> json) {
    return AttachmentDescriptor(
      id: json['id'] as String,
      fileName: json['fileName'] as String,
      mimeType: json['mimeType'] as String,
      sizeBytes: json['sizeBytes'] as int,
      chunkSize: json['chunkSize'] as int,
      chunkHashes: (json['chunkHashes'] as List<dynamic>? ?? const [])
          .cast<Map<String, dynamic>>()
          .map(ChunkHash.fromJson)
          .toList(),
      chunkCount: (json['chunkCount'] as num?)?.toInt() ?? 0,
      fileHashBase64: json['fileHashBase64'] as String? ?? '',
      protocolVersion: (json['protocolVersion'] as num?)?.toInt() ?? 1,
      noncePrefixBase64: json['noncePrefixBase64'] as String? ?? '',
      presentation:
          AttachmentPresentation.values
              .where((value) => value.name == json['presentation'])
              .firstOrNull ??
          AttachmentPresentation.media,
      thumbnailBase64: json['thumbnailBase64'] as String?,
      voiceMetadata: json['voiceMetadata'] is Map<String, dynamic>
          ? VoiceMessageMetadata.fromJson(
              json['voiceMetadata'] as Map<String, dynamic>,
            )
          : null,
      encryptionKeyBase64: json['encryptionKeyBase64'] as String,
      createdAt: DateTime.parse(json['createdAt'] as String),
    );
  }
}

enum AttachmentPresentation { media, file }

/// Persistent reference metadata for one message attachment backed by the
/// content-addressed managed cache. The bytes may be absent after eviction;
/// the immutable attachment manifest remains in message history so the user
/// can explicitly request them again.
class AttachmentCacheReference {
  const AttachmentCacheReference({
    required this.attachmentId,
    required this.fileHashBase64,
    required this.lastAccessedAt,
    this.keepOffline = false,
    this.explicitlySaved = false,
  });

  final String attachmentId;
  final String fileHashBase64;
  final DateTime lastAccessedAt;
  final bool keepOffline;
  final bool explicitlySaved;

  AttachmentCacheReference copyWith({
    DateTime? lastAccessedAt,
    bool? keepOffline,
    bool? explicitlySaved,
  }) => AttachmentCacheReference(
    attachmentId: attachmentId,
    fileHashBase64: fileHashBase64,
    lastAccessedAt: lastAccessedAt ?? this.lastAccessedAt,
    keepOffline: keepOffline ?? this.keepOffline,
    explicitlySaved: explicitlySaved ?? this.explicitlySaved,
  );

  Map<String, dynamic> toJson() => {
    'attachmentId': attachmentId,
    'fileHashBase64': fileHashBase64,
    'lastAccessedAt': lastAccessedAt.toUtc().toIso8601String(),
    'keepOffline': keepOffline,
    'explicitlySaved': explicitlySaved,
  };

  factory AttachmentCacheReference.fromJson(Map<String, dynamic> json) =>
      AttachmentCacheReference(
        attachmentId: json['attachmentId'] as String,
        fileHashBase64: json['fileHashBase64'] as String? ?? '',
        lastAccessedAt:
            DateTime.tryParse(
              json['lastAccessedAt'] as String? ?? '',
            )?.toUtc() ??
            DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        keepOffline: json['keepOffline'] as bool? ?? false,
        explicitlySaved: json['explicitlySaved'] as bool? ?? false,
      );
}

class AttachmentChunk {
  const AttachmentChunk({
    required this.attachmentId,
    required this.index,
    required this.ciphertextBase64,
    required this.hashBase64,
  });

  final String attachmentId;
  final int index;
  final String ciphertextBase64;
  final String hashBase64;

  Map<String, dynamic> toJson() {
    return {
      'attachmentId': attachmentId,
      'index': index,
      'ciphertextBase64': ciphertextBase64,
      'hashBase64': hashBase64,
    };
  }

  factory AttachmentChunk.fromJson(Map<String, dynamic> json) {
    return AttachmentChunk(
      attachmentId: json['attachmentId'] as String,
      index: json['index'] as int,
      ciphertextBase64: json['ciphertextBase64'] as String,
      hashBase64: json['hashBase64'] as String,
    );
  }
}

enum TransferState {
  preparing,
  queued,
  pending,
  transferring,
  reconnecting,
  paused,
  completed,
  failed,
  canceled,
  waitingForLan,
  waitingForStorage,
}

/// User-facing transfer phases are deliberately independent from message
/// delivery state. A sent offer is not the same thing as a delivered file.
enum TransferPhase {
  preparing,
  queued,
  awaitingApproval,
  waitingForPeer,
  transferring,
  reconnecting,
  paused,
  verifying,
  completed,
  failed,
  canceled,
  unavailable,
}

extension TransferPhaseX on TransferPhase {
  bool get isActive => switch (this) {
    TransferPhase.preparing ||
    TransferPhase.queued ||
    TransferPhase.waitingForPeer ||
    TransferPhase.transferring ||
    TransferPhase.reconnecting ||
    TransferPhase.verifying => true,
    _ => false,
  };
}

class TransferSnapshot {
  const TransferSnapshot({
    required this.id,
    required this.phase,
    required this.direction,
    required this.bytesTransferred,
    required this.totalBytes,
    this.bytesPerSecond,
    this.eta,
    this.queuePriority = 0,
    this.transport,
    this.path,
    this.routeLabel,
    this.pausedByMe = false,
    this.pausedByPeer = false,
    this.retryAt,
    this.error,
  });

  final String id;
  final TransferPhase phase;
  final TransferDirection direction;
  final int bytesTransferred;
  final int totalBytes;
  final double? bytesPerSecond;
  final Duration? eta;
  final int queuePriority;
  final TransportKind? transport;
  final TransportPathKind? path;
  final String? routeLabel;
  final bool pausedByMe;
  final bool pausedByPeer;
  final DateTime? retryAt;
  final String? error;

  double get progress =>
      totalBytes <= 0 ? 0 : (bytesTransferred / totalBytes).clamp(0.0, 1.0);
}

enum TransferDirection { outbound, inbound }

enum TransferSourceKind { privateSpool, originalPath, partialFile }

class TransferSession {
  // Persisted notices are rendered in the current locale on display.
  static const verifyRetry = 'Could not verify the completed file. Tap Retry.';
  static const verifyDownload =
      'The saved file could not be verified. Tap Download to restart.';

  const TransferSession({
    required this.id,
    required this.attachment,
    required this.peerDeviceIds,
    required this.state,
    required this.completedChunks,
    required this.createdAt,
    required this.updatedAt,
    this.direction = TransferDirection.outbound,
    this.messageId = '',
    this.relativePath = '',
    this.sourceKind = TransferSourceKind.privateSpool,
    this.sourcePath,
    this.sourceSizeBytes,
    this.sourceModifiedAt,
    this.requiresLan = false,
    this.lanOnly = false,
    this.allowIrohRelay = false,
    this.bytesTransferred = 0,
    this.pausedByMe = false,
    this.pausedByPeer = false,
    this.lastError,
    this.storageReserveBlocked = false,
    this.chatDeviceId,
    this.relayBlobOffer,
    this.recipientBinding,
    this.automaticAdmission = false,
  });

  final String id;
  final AttachmentDescriptor attachment;
  final List<String> peerDeviceIds;

  /// The chat (a contact's device id, or this device's own for Saved) the
  /// message is in, when that is not the device the blocks come from: a
  /// file that an own device of this account passed on. Null otherwise.
  final String? chatDeviceId;

  /// Authenticated relay locations and block metadata for an unfinished
  /// transfer. Private to the encrypted vault, like the file key.
  final Map<String, dynamic>? relayBlobOffer;

  /// Local recipient identity at preparation. Absent on legacy transfers.
  final String? recipientBinding;

  /// Automatic partials must keep observing network limits after restart.
  /// Legacy partials retain the consent they had before this field existed.
  final bool automaticAdmission;
  final TransferState state;
  final List<int> completedChunks;
  final DateTime createdAt;
  final DateTime updatedAt;
  final TransferDirection direction;
  final String messageId;
  final String relativePath;
  final TransferSourceKind sourceKind;
  final String? sourcePath;
  final int? sourceSizeBytes;
  final DateTime? sourceModifiedAt;
  final bool requiresLan;
  final bool lanOnly;
  final bool allowIrohRelay;
  final int bytesTransferred;
  final bool pausedByMe;
  final bool pausedByPeer;
  final String? lastError;
  final bool storageReserveBlocked;

  TransferSession copyWith({
    TransferState? state,
    List<int>? completedChunks,
    DateTime? updatedAt,
    String? relativePath,
    bool? allowIrohRelay,
    int? bytesTransferred,
    bool? pausedByMe,
    bool? pausedByPeer,
    String? lastError,
    bool clearLastError = false,
    bool? storageReserveBlocked,
    Map<String, dynamic>? relayBlobOffer,
    String? recipientBinding,
    bool? automaticAdmission,
  }) {
    return TransferSession(
      id: id,
      attachment: attachment,
      peerDeviceIds: peerDeviceIds,
      state: state ?? this.state,
      completedChunks: completedChunks ?? this.completedChunks,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      direction: direction,
      messageId: messageId,
      relativePath: relativePath ?? this.relativePath,
      sourceKind: sourceKind,
      sourcePath: sourcePath,
      sourceSizeBytes: sourceSizeBytes,
      sourceModifiedAt: sourceModifiedAt,
      requiresLan: requiresLan,
      lanOnly: lanOnly,
      allowIrohRelay: allowIrohRelay ?? this.allowIrohRelay,
      bytesTransferred: bytesTransferred ?? this.bytesTransferred,
      pausedByMe: pausedByMe ?? this.pausedByMe,
      pausedByPeer: pausedByPeer ?? this.pausedByPeer,
      lastError: clearLastError ? null : (lastError ?? this.lastError),
      storageReserveBlocked: clearLastError
          ? false
          : (storageReserveBlocked ?? this.storageReserveBlocked),
      chatDeviceId: chatDeviceId,
      automaticAdmission: automaticAdmission ?? this.automaticAdmission,
      recipientBinding: this.recipientBinding ?? recipientBinding,
      relayBlobOffer:
          state == TransferState.canceled || state == TransferState.completed
          ? null
          : relayBlobOffer ?? this.relayBlobOffer,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'attachment': attachment.toJson(),
      if (chatDeviceId != null) 'chatDeviceId': chatDeviceId,
      if (automaticAdmission) 'automaticAdmission': true,
      if (relayBlobOffer != null) 'relayBlobOffer': relayBlobOffer,
      if (recipientBinding != null) 'recipientBinding': recipientBinding,
      'peerDeviceIds': peerDeviceIds,
      'state': state.name,
      'completedRanges': _encodeChunkRanges(completedChunks),
      'createdAt': createdAt.toIso8601String(),
      'updatedAt': updatedAt.toIso8601String(),
      'direction': direction.name,
      'messageId': messageId,
      'relativePath': relativePath,
      'sourceKind': sourceKind.name,
      if (sourcePath != null) 'sourcePath': sourcePath,
      if (sourceSizeBytes != null) 'sourceSizeBytes': sourceSizeBytes,
      if (sourceModifiedAt != null)
        'sourceModifiedAt': sourceModifiedAt!.toUtc().toIso8601String(),
      'requiresLan': requiresLan,
      if (lanOnly) 'lanOnly': true,
      'allowIrohRelay': allowIrohRelay,
      'bytesTransferred': bytesTransferred,
      'pausedByMe': pausedByMe,
      'pausedByPeer': pausedByPeer,
      if (lastError != null) 'lastError': lastError,
      if (storageReserveBlocked) 'storageReserveBlocked': true,
    };
  }

  factory TransferSession.fromJson(Map<String, dynamic> json) {
    final attachment = AttachmentDescriptor.fromJson(
      json['attachment'] as Map<String, dynamic>,
    );
    return TransferSession(
      id: json['id'] as String,
      attachment: attachment,
      recipientBinding: json.containsKey('recipientBinding')
          ? (json['recipientBinding'] is String ? json['recipientBinding'] as String : '')
          : null,
      peerDeviceIds: (json['peerDeviceIds'] as List<dynamic>? ?? const [])
          .cast<String>(),
      state: TransferState.values.byName(json['state'] as String),
      completedChunks: json['completedRanges'] is List<dynamic>
          ? _decodeChunkRanges(
              json['completedRanges'] as List<dynamic>,
              attachment,
            )
          : (json['completedChunks'] as List<dynamic>? ?? const [])
                .whereType<num>()
                .map((value) => value.toInt())
                .toList(growable: false),
      createdAt: DateTime.parse(json['createdAt'] as String),
      updatedAt: DateTime.parse(json['updatedAt'] as String),
      direction: TransferDirection.values.byName(
        json['direction'] as String? ?? TransferDirection.outbound.name,
      ),
      messageId: json['messageId'] as String? ?? '',
      relativePath: json['relativePath'] as String? ?? '',
      sourceKind: TransferSourceKind.values.byName(
        json['sourceKind'] as String? ?? TransferSourceKind.privateSpool.name,
      ),
      sourcePath: json['sourcePath'] as String?,
      sourceSizeBytes: (json['sourceSizeBytes'] as num?)?.toInt(),
      sourceModifiedAt: DateTime.tryParse(
        json['sourceModifiedAt'] as String? ?? '',
      )?.toUtc(),
      requiresLan: json['requiresLan'] as bool? ?? false,
      lanOnly: json['lanOnly'] as bool? ?? false,
      allowIrohRelay: json['allowIrohRelay'] as bool? ?? false,
      bytesTransferred: (json['bytesTransferred'] as num?)?.toInt() ?? 0,
      pausedByMe: json['pausedByMe'] as bool? ?? false,
      pausedByPeer: json['pausedByPeer'] as bool? ?? false,
      lastError: json['lastError'] as String?,
      storageReserveBlocked: json['storageReserveBlocked'] as bool? ?? false,
      chatDeviceId: json['chatDeviceId'] as String?,
      automaticAdmission: json['automaticAdmission'] == true,
      relayBlobOffer: json['relayBlobOffer'] is Map<String, dynamic>
          ? json['relayBlobOffer'] as Map<String, dynamic>
          : null,
    );
  }
}

// Older readers reject long runs even for valid, larger descriptors.
const _chunkRunSize = 8192;
const _maxJournalChunks = 16384;

List<List<int>> _encodeChunkRanges(List<int> chunks) {
  if (chunks.isEmpty) return const <List<int>>[];
  final sorted = chunks.toSet().toList()..sort();
  final ranges = <List<int>>[];
  var start = sorted.first;
  var end = start;
  for (final value in sorted.skip(1)) {
    if (value == end + 1 && value - start < _chunkRunSize) {
      end = value;
      continue;
    }
    ranges.add(<int>[start, end]);
    start = value;
    end = value;
  }
  ranges.add(<int>[start, end]);
  return ranges;
}

List<int> _decodeChunkRanges(
  List<dynamic> raw,
  AttachmentDescriptor attachment,
) {
  final values = <int>[];
  for (final item in raw) {
    if (item is! List<dynamic> || item.length != 2) continue;
    final start = (item[0] as num?)?.toInt();
    final end = (item[1] as num?)?.toInt();
    if (start == null || end == null || start < 0 || end < start) continue;
    final span = end - start;
    if (span >= _maxJournalChunks - values.length) {
      throw const FormatException('Transfer chunk range is too large.');
    }
    // A previous writer could emit one run for the whole attachment.
    // Accept that form only when the descriptor accounts for the run.
    if (span > _chunkRunSize) {
      final count = attachment.effectiveChunkCount;
      final size = attachment.sizeBytes;
      final chunk = attachment.chunkSize;
      if (end >= count ||
          count > _maxJournalChunks ||
          size <= 0 ||
          chunk <= 0 ||
          (size - 1) ~/ chunk != count - 1) {
        throw const FormatException('Invalid transfer chunk range.');
      }
    }
    for (var offset = 0; offset <= span; offset++) {
      values.add(start + offset);
    }
  }
  return values;
}

class PendingGroupMembershipDelivery {
  const PendingGroupMembershipDelivery({
    required this.groupId,
    required this.targetDeviceId,
    required this.membershipVersion,
    this.signedMembershipId,
    this.departure,
    required this.originalMessageId,
    required this.reason,
    required this.lastAttemptedAt,
    required this.attempts,
  });

  /// Group whose membership snapshot is still pending delivery.
  final String groupId;

  /// Recipient device that hasn't acknowledged the latest membership update.
  /// `(groupId, targetDeviceId)` is the natural key for the queue.
  final String targetDeviceId;

  /// `GroupRecord.membershipVersion` of the snapshot being delivered. A
  /// newer pending version supersedes any older queued entry for the same
  /// target — no need to keep retrying a stale state once a fresher one
  /// has been computed.
  final int membershipVersion;

  /// Pins the signed roster for delivery of a departure. Older snapshots
  /// without a pin cannot send a later group view to a former member.
  final String? signedMembershipId;

  /// A pending local leave carries no roster. Its recipient binding covers
  /// both identities, this group and the exact local departure. The optional
  /// original admission distinguishes a later rejoin of the same device.
  final ({String binding, String? admission})? departure;

  /// `messageId` of the original `group_membership` envelope. Used to
  /// correlate an inbound `group_membership_ack` with the queued entry.
  final String originalMessageId;

  /// Wire reason of the original envelope (`create`, `add_members`, etc.).
  /// Captured for diagnostics; not used for delivery decisions.
  final String reason;

  /// Last time delivery was attempted. Drives the retry backoff window.
  final DateTime lastAttemptedAt;

  /// Number of completed retry passes. Capped at a sane upper bound by the
  /// retry loop to avoid burning relay quota on a permanently unreachable
  /// peer.
  final int attempts;

  PendingGroupMembershipDelivery copyWith({
    int? membershipVersion,
    String? signedMembershipId,
    String? originalMessageId,
    String? reason,
    DateTime? lastAttemptedAt,
    int? attempts,
  }) {
    return PendingGroupMembershipDelivery(
      groupId: groupId,
      targetDeviceId: targetDeviceId,
      membershipVersion: membershipVersion ?? this.membershipVersion,
      departure: departure,
      signedMembershipId: signedMembershipId ??
          (membershipVersion == null || membershipVersion == this.membershipVersion
              ? this.signedMembershipId
              : null),
      originalMessageId: originalMessageId ?? this.originalMessageId,
      reason: reason ?? this.reason,
      lastAttemptedAt: lastAttemptedAt ?? this.lastAttemptedAt,
      attempts: attempts ?? this.attempts,
    );
  }

  Map<String, dynamic> toJson() => {
    'groupId': groupId,
    'targetDeviceId': targetDeviceId,
    'membershipVersion': membershipVersion,
    'signedMembershipId': ?signedMembershipId,
    if (departure case final departure?)
      'departure': {
        'binding': departure.binding,
        'admission': ?departure.admission,
      },
    'originalMessageId': originalMessageId,
    'reason': reason,
    'lastAttemptedAt': lastAttemptedAt.toIso8601String(),
    'attempts': attempts,
  };

  factory PendingGroupMembershipDelivery.fromJson(Map<String, dynamic> json) {
    return PendingGroupMembershipDelivery(
      groupId: json['groupId'] as String,
      targetDeviceId: json['targetDeviceId'] as String,
      membershipVersion: (json['membershipVersion'] as num?)?.toInt() ?? 1,
      signedMembershipId: json['signedMembershipId'] as String?,
      departure: switch (json['departure']) {
        null => null,
        final Map value => (
          binding: value['binding'] as String,
          admission: value['admission'] as String?,
        ),
        _ => throw const FormatException('Invalid group departure'),
      },
      originalMessageId: json['originalMessageId'] as String? ?? '',
      reason: json['reason'] as String? ?? '',
      lastAttemptedAt:
          DateTime.tryParse(json['lastAttemptedAt'] as String? ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      attempts: (json['attempts'] as num?)?.toInt() ?? 0,
    );
  }
}

enum PendingAckKind {
  // Pre-nightly.12: receipts that the receiver implicitly acks by their
  // existence. Cleared from the queue once the first send completes.
  delivered,
  read,
  // nightly.12 additions: at-least-once delivery of CONTROL envelopes.
  // These don't wait for a peer ACK; they piggy-back the same retry
  // queue because we want the same persistence + backoff + drain-on-poll
  // behaviour as `delivered`/`read`. The envelope payload itself is
  // carried via `PendingAckDelivery.envelopeJson` so the retry loop can
  // re-push without re-encrypting.
  messageDelete,
  messageEdit,
  messageReaction,
  attachmentCancel,
  debugProbe,
  debugProbeAck,
  debugTwoWayMessage,
  debugTwoWayReply,
  voiceCallSignal,
  // The receiver's "file verified" notice: lost once, it left the sender's
  // bubble at 100% forever.
  attachmentComplete,
  // What one of this account's devices tells the others (M29b).
  accountSync;

  String get wireValue => name;

  /// nightly.12: kinds that carry their full encrypted envelope in
  /// `PendingAckDelivery.envelopeJson` (rather than being rebuilt from
  /// scratch by the retry loop). The retry loop forwards the stored
  /// envelope verbatim instead of calling the per-kind builder.
  bool get carriesEnvelope =>
      this != PendingAckKind.delivered && this != PendingAckKind.read;

  static PendingAckKind? tryParse(String? value) {
    if (value == null) return null;
    for (final kind in PendingAckKind.values) {
      if (kind.name == value) return kind;
    }
    return null;
  }
}

/// An outgoing ack (delivery or read receipt) that hasn't been confirmed
/// landed on its target yet. Unlike [PendingGroupMembershipDelivery],
/// there's no second round-trip to confirm success; instead, the entry is
/// cleared as soon as the first delivery attempt completes without
/// throwing. Entries persist so transient route failures can be retried
/// across restarts.
class PendingAckDelivery {
  const PendingAckDelivery({
    required this.targetDeviceId,
    required this.acknowledgedMessageId,
    required this.conversationId,
    required this.kind,
    required this.lastAttemptedAt,
    required this.attempts,
    this.envelopeJson,
    this.payload,
    this.requiresPeerUpdate = false,
  });

  final String targetDeviceId;
  final String acknowledgedMessageId;
  final String conversationId;
  final PendingAckKind kind;
  final DateTime lastAttemptedAt;
  final int attempts;

  /// nightly.12: for `kind.carriesEnvelope == true` entries, the full
  /// encrypted `RelayEnvelope` JSON ready to re-push verbatim. Null for
  /// pre-nightly.12 `delivered`/`read` entries which the retry loop
  /// rebuilds via the per-kind builder.
  final Map<String, dynamic>? envelopeJson;

  /// Plaintext of a queued control envelope, encrypted afresh on every
  /// attempt. Stored ciphertext can outlive the forward-secret session that
  /// produced it; plaintext cannot go stale. Takes precedence over
  /// [envelopeJson], which remains only for entries queued by older builds.
  final QueuedEnvelopePayload? payload;
  final bool requiresPeerUpdate;

  PendingAckDelivery copyWith({
    DateTime? lastAttemptedAt,
    int? attempts,
    bool? requiresPeerUpdate,
    QueuedEnvelopePayload? payload,
  }) {
    return PendingAckDelivery(
      targetDeviceId: targetDeviceId,
      acknowledgedMessageId: acknowledgedMessageId,
      conversationId: conversationId,
      kind: kind,
      lastAttemptedAt: lastAttemptedAt ?? this.lastAttemptedAt,
      attempts: attempts ?? this.attempts,
      envelopeJson: envelopeJson,
      payload: payload ?? this.payload,
      requiresPeerUpdate: requiresPeerUpdate ?? this.requiresPeerUpdate,
    );
  }

  Map<String, dynamic> toJson() => {
    'targetDeviceId': targetDeviceId,
    'acknowledgedMessageId': acknowledgedMessageId,
    'conversationId': conversationId,
    'kind': kind.wireValue,
    'lastAttemptedAt': lastAttemptedAt.toIso8601String(),
    'attempts': attempts,
    if (envelopeJson != null) 'envelopeJson': envelopeJson,
    if (payload != null) 'payload': payload!.toJson(),
    if (requiresPeerUpdate) 'requiresPeerUpdate': true,
  };

  factory PendingAckDelivery.fromJson(Map<String, dynamic> json) {
    return PendingAckDelivery(
      targetDeviceId: json['targetDeviceId'] as String,
      acknowledgedMessageId: json['acknowledgedMessageId'] as String,
      conversationId: json['conversationId'] as String? ?? '',
      kind:
          PendingAckKind.tryParse(json['kind'] as String?) ??
          PendingAckKind.delivered,
      lastAttemptedAt:
          DateTime.tryParse(json['lastAttemptedAt'] as String? ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      attempts: (json['attempts'] as num?)?.toInt() ?? 0,
      envelopeJson: json['envelopeJson'] as Map<String, dynamic>?,
      payload: QueuedEnvelopePayload.tryFromJson(json['payload']),
      requiresPeerUpdate: json['requiresPeerUpdate'] as bool? ?? false,
    );
  }
}

/// The encryption inputs of a queued control envelope. Retries keep the
/// message id and creation time, so receivers deduplicate and judge
/// freshness exactly as for the first attempt.
class QueuedEnvelopePayload {
  const QueuedEnvelopePayload({
    required this.kind,
    required this.messageId,
    required this.conversationId,
    required this.plaintext,
    required this.createdAt,
    this.acknowledgedMessageId,
  });

  final String kind;
  final String messageId;
  final String conversationId;
  final String plaintext;
  final DateTime createdAt;
  final String? acknowledgedMessageId;

  Map<String, dynamic> toJson() => {
    'kind': kind,
    'messageId': messageId,
    'conversationId': conversationId,
    'plaintext': plaintext,
    'createdAt': createdAt.toUtc().toIso8601String(),
    if (acknowledgedMessageId != null)
      'acknowledgedMessageId': acknowledgedMessageId,
  };

  /// Null for a missing or malformed entry, which the retry loop then drops.
  static QueuedEnvelopePayload? tryFromJson(Object? json) {
    if (json is! Map<String, dynamic>) return null;
    final kind = json['kind'];
    final messageId = json['messageId'];
    final conversationId = json['conversationId'];
    final plaintext = json['plaintext'];
    final createdAt = DateTime.tryParse(json['createdAt'] as String? ?? '');
    final acknowledged = json['acknowledgedMessageId'];
    if (kind is! String ||
        messageId is! String ||
        conversationId is! String ||
        plaintext is! String ||
        createdAt == null ||
        (acknowledged != null && acknowledged is! String)) {
      return null;
    }
    return QueuedEnvelopePayload(
      kind: kind,
      messageId: messageId,
      conversationId: conversationId,
      plaintext: plaintext,
      createdAt: createdAt.toUtc(),
      acknowledgedMessageId: acknowledged as String?,
    );
  }
}

/// An inbound envelope held in quarantine because the sender is a contact in
/// `pendingVerification` state. Drained into the matching conversation when
/// the user confirms the contact replacement; deleted on reject.
class HeldEnvelope {
  const HeldEnvelope({
    required this.senderDeviceId,
    required this.conversationId,
    required this.envelopeJson,
    required this.receivedAt,
    this.peerKey = '',
    this.replays = 0,
    this.lanIngress = false,
  });

  final String senderDeviceId;
  final String conversationId;
  final String envelopeJson;
  final DateTime receivedAt;

  /// Ratchet parking stores the sender's static key. Contact quarantine
  /// stores a local draft or approval bound to both identities. An empty
  /// legacy value never authorizes replay on its own.
  final String peerKey;

  /// How often a parked envelope was read again and still failed.
  final int replays;

  /// Stamped locally by the receiving transport, never by the sender.
  /// Legacy parked entries retain the previous online policy.
  final bool lanIngress;

  Map<String, dynamic> toJson() => {
    'senderDeviceId': senderDeviceId,
    'conversationId': conversationId,
    'envelopeJson': envelopeJson,
    'receivedAt': receivedAt.toIso8601String(),
    if (peerKey.isNotEmpty) 'peerKey': peerKey,
    if (replays > 0) 'replays': replays,
    if (lanIngress) 'lanIngress': true,
  };

  factory HeldEnvelope.fromJson(Map<String, dynamic> json) => HeldEnvelope(
    senderDeviceId: json['senderDeviceId'] as String,
    conversationId: json['conversationId'] as String? ?? '',
    peerKey: json['peerKey'] as String? ?? '',
    replays: (json['replays'] as num?)?.toInt() ?? 0,
    lanIngress: json['lanIngress'] == true,
    envelopeJson: json['envelopeJson'] as String,
    receivedAt:
        DateTime.tryParse(json['receivedAt'] as String? ?? '') ??
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
  );
}

/// Unauthenticated bootstrap request received from an unknown device. The
/// invite is deliberately quarantined instead of becoming a trusted contact;
/// only an explicit approve action may pass it to the normal trust flow.
class PendingContactRequest {
  const PendingContactRequest({
    required this.id,
    required this.senderAccountId,
    required this.senderDeviceId,
    required this.invitePayload,
    required this.receivedAt,
    this.untagged = false,
  });

  /// A bare legacy invite carries no pairing id. Its local review id
  /// identifies the envelope and must never be echoed as a pairing id.
  final bool untagged;
  String? get pairingId => untagged ? null : id;

  final String id;
  final String senderAccountId;
  final String senderDeviceId;
  final String invitePayload;
  final DateTime receivedAt;

  Map<String, dynamic> toJson() => {
    'id': id,
    'senderAccountId': senderAccountId,
    'senderDeviceId': senderDeviceId,
    'invitePayload': invitePayload,
    'receivedAt': receivedAt.toUtc().toIso8601String(),
    if (untagged) 'untagged': true,
  };

  factory PendingContactRequest.fromJson(Map<String, dynamic> json) {
    return PendingContactRequest(
      id: json['id'] as String,
      untagged: json['untagged'] == true,
      senderAccountId: json['senderAccountId'] as String,
      senderDeviceId: json['senderDeviceId'] as String,
      invitePayload: json['invitePayload'] as String,
      receivedAt:
          DateTime.tryParse(json['receivedAt'] as String? ?? '')?.toUtc() ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    );
  }
}

class ContactRemovalTombstone {
  const ContactRemovalTombstone({
    required this.deviceId,
    required this.removedAt,
    this.pairingRequestId,
    this.contact,
    this.repairFingerprint,
    this.invitePayload,
  });

  final String deviceId;
  final DateTime removedAt;
  final String? pairingRequestId;
  final String? repairFingerprint;

  /// The invite of a declined request, to decline its repeats with the
  /// keys it came with (never with keys a repeat brings).
  final String? invitePayload;

  /// The removed contact, kept hidden for [noticeWindow] when the peer was
  /// told: a peer that missed the notice and writes again is told again.
  final ContactRecord? contact;

  /// How long the removed contact is kept to repeat the notice.
  static const Duration noticeWindow = Duration(days: 30);

  Map<String, dynamic> toJson() => {
    'deviceId': deviceId,
    'removedAt': removedAt.toUtc().toIso8601String(),
    if (pairingRequestId != null) 'pairingRequestId': pairingRequestId,
    if (contact != null) 'contact': contact!.toJson(),
    if (repairFingerprint != null) 'repairFingerprint': repairFingerprint,
    if (invitePayload != null) 'invitePayload': invitePayload,
  };

  /// Without the kept contact once the notice window is over.
  ContactRemovalTombstone withoutContact() => ContactRemovalTombstone(
    deviceId: deviceId,
    removedAt: removedAt,
    pairingRequestId: pairingRequestId,
    repairFingerprint: repairFingerprint,
    invitePayload: invitePayload,
  );

  factory ContactRemovalTombstone.fromJson(Map<String, dynamic> json) {
    ContactRecord? contact;
    if (json['contact'] case final Map<String, dynamic> value) {
      try {
        contact = ContactRecord.fromJson(value);
      } catch (_) {}
    }
    return ContactRemovalTombstone(
      deviceId: json['deviceId'] as String,
      removedAt:
          DateTime.tryParse(json['removedAt'] as String? ?? '')?.toUtc() ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      pairingRequestId: json['pairingRequestId'] as String?,
      contact: contact,
      repairFingerprint: json['repairFingerprint'] is String
          ? json['repairFingerprint'] as String
          : null,
      invitePayload: json['invitePayload'] as String?,
    );
  }
}

/// A user-imported relay list, fetched from an arbitrary URL. Unlike the
/// signed default-relay manifest these are NOT marked as defaults in the UI;
/// the UI still shows them by host:port. Imported endpoints can be removed
/// as a group via [`removeCustomRelaySource`].
class CustomRelaySource {
  const CustomRelaySource({
    required this.id,
    required this.url,
    required this.publicKeyBase64,
    required this.lastVersion,
    required this.lastFetchedAt,
    required this.routeKeys,
  });

  final String id;
  final String url;

  /// Operator's Ed25519 verification key when the import was signed. When
  /// null, the import was unsigned (untrusted); the pre-flight probe still
  /// gates use but no cryptographic trust applies to the list itself.
  final String? publicKeyBase64;

  final int? lastVersion;
  final DateTime lastFetchedAt;

  /// `routeKey`s contributed by this source. Used by remove + refresh to
  /// scope changes.
  final Set<String> routeKeys;

  bool get isSigned => publicKeyBase64 != null;

  CustomRelaySource copyWith({
    int? lastVersion,
    DateTime? lastFetchedAt,
    Set<String>? routeKeys,
  }) {
    return CustomRelaySource(
      id: id,
      url: url,
      publicKeyBase64: publicKeyBase64,
      lastVersion: lastVersion ?? this.lastVersion,
      lastFetchedAt: lastFetchedAt ?? this.lastFetchedAt,
      routeKeys: routeKeys ?? this.routeKeys,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'url': url,
    if (publicKeyBase64 != null) 'publicKeyBase64': publicKeyBase64,
    if (lastVersion != null) 'lastVersion': lastVersion,
    'lastFetchedAt': lastFetchedAt.toIso8601String(),
    'routeKeys': routeKeys.toList(),
  };

  factory CustomRelaySource.fromJson(Map<String, dynamic> json) =>
      CustomRelaySource(
        id: json['id'] as String,
        url: json['url'] as String,
        publicKeyBase64: json['publicKeyBase64'] as String?,
        lastVersion: (json['lastVersion'] as num?)?.toInt(),
        lastFetchedAt:
            DateTime.tryParse(json['lastFetchedAt'] as String? ?? '') ??
            DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        routeKeys: <String>{
          for (final value in (json['routeKeys'] as List<dynamic>? ?? const []))
            if (value is String) value,
        },
      );
}

/// Local receive intent for one signed group attachment event. Transport and
/// storage limits are checked independently; acceptance never bypasses them.
class GroupFilePreference {
  const GroupFilePreference({
    required this.groupId,
    required this.eventId,
    this.accepted = false,
    this.sharing = true,
    this.paused = false,
    this.reserveOverride = false,
  });
  final String groupId;
  final String eventId;
  final bool accepted;
  final bool sharing;
  final bool paused;
  final bool reserveOverride;

  GroupFilePreference copyWith({
    bool? accepted,
    bool? sharing,
    bool? paused,
    bool? reserveOverride,
  }) => GroupFilePreference(
    groupId: groupId,
    eventId: eventId,
    accepted: accepted ?? this.accepted,
    sharing: sharing ?? this.sharing,
    paused: paused ?? this.paused,
    reserveOverride: reserveOverride ?? this.reserveOverride,
  );

  Map<String, dynamic> toJson() => {
    'groupId': groupId,
    'eventId': eventId,
    'accepted': accepted,
    'sharing': sharing,
    'paused': paused,
    'reserveOverride': reserveOverride,
  };

  factory GroupFilePreference.fromJson(Map<String, dynamic> json) {
    final group = json['groupId'];
    final event = json['eventId'];
    if (group is! String ||
        group.isEmpty ||
        group.length > 128 ||
        event is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(event)) {
      throw const FormatException('Invalid group file preference identity.');
    }
    return GroupFilePreference(
      groupId: group,
      eventId: event,
      accepted: json['accepted'] == true,
      sharing: json['sharing'] != false,
      paused: json['paused'] == true,
      reserveOverride: json['reserveOverride'] == true,
    );
  }
}

/// Completed local call metadata used for the call log and replay protection.
/// Audio and resumable live-call state are intentionally never persisted.
class VoiceCallSummary {
  const VoiceCallSummary({
    required this.callId,
    required this.peerDeviceId,
    required this.outgoing,
    required this.startedAt,
    required this.endedAt,
    required this.outcome,
    this.reason,
  });

  final String callId;
  final String peerDeviceId;
  final bool outgoing;
  final DateTime startedAt;
  final DateTime endedAt;
  final String outcome;
  final String? reason;

  Map<String, dynamic> toJson() => {
    'version': 1,
    'callId': callId,
    'peerDeviceId': peerDeviceId,
    'outgoing': outgoing,
    'startedAt': startedAt.toUtc().toIso8601String(),
    'endedAt': endedAt.toUtc().toIso8601String(),
    'outcome': outcome,
    if (reason != null) 'reason': reason,
  };

  factory VoiceCallSummary.fromJson(Map<String, dynamic> json) {
    final callId = json['callId'] as String;
    final peerDeviceId = json['peerDeviceId'] as String;
    final startedAt = DateTime.parse(json['startedAt'] as String);
    final endedAt = DateTime.parse(json['endedAt'] as String);
    final outcome = json['outcome'] as String;
    final reason = json['reason'] as String?;
    if (json['version'] != 1 ||
        callId.isEmpty ||
        callId.length > 256 ||
        peerDeviceId.isEmpty ||
        peerDeviceId.length > 256 ||
        !const {
          'completed',
          'missed',
          'rejected',
          'canceled',
          'failed',
        }.contains(outcome) ||
        endedAt.isBefore(startedAt) ||
        (reason?.length ?? 0) > 256) {
      throw const FormatException('Invalid voice call summary.');
    }
    return VoiceCallSummary(
      callId: callId,
      peerDeviceId: peerDeviceId,
      outgoing: json['outgoing'] as bool,
      startedAt: startedAt,
      endedAt: endedAt,
      outcome: outcome,
      reason: reason,
    );
  }
}

/// What the app is used as. Persisted by name; names never change.
enum AppMode {
  /// Conest only: today's app, no Matrix chats.
  conest,

  /// Conest and Matrix chats side by side.
  both,

  /// A standalone Matrix client: Conest stays dormant and needs no
  /// identity.
  matrixOnly,

  /// A standalone XMPP client (M51): Conest stays dormant.
  xmppOnly,

  /// A standalone Telegram client (M48): Conest stays dormant.
  telegramOnly,

  /// A standalone Discord client (M48): Conest stays dormant.
  discordOnly,
}

extension AppModeTraits on AppMode {
  /// A standalone client of another network: Conest stays dormant.
  bool get clientOnly => this != AppMode.conest && this != AppMode.both;
}

/// How much of Conest a user sees. Append only.
/// What a message notification shows.
enum NotificationPreview {
  /// The sender (or group) and the message.
  full,

  /// The sender (or group) only: "New message".
  senderOnly,

  /// Neither: "Conest", "New message".
  hidden,
}

enum UserMode {
  /// One chat list, large text, the fewest settings: for people who just
  /// want to message.
  minimal,

  /// Like the popular messengers: delivered and read ticks, no routes.
  normal,

  /// Everything: routes, transports, diagnostics.
  advanced;

  /// Whether routes, transports and other network detail show.
  bool get showsNetworkDetail => this == advanced;
}

// Shared across unrelated vault edits. Own the underlying map so an
// outstanding contact projection cannot change through a caller alias.
final class _FrozenRemovals extends UnmodifiableMapView<String, ContactRemovalTombstone> {
  _FrozenRemovals(Map<String, ContactRemovalTombstone> source) : super(Map.of(source));
}

class VaultSnapshot {
  VaultSnapshot({
    required this.identity,
    required this.contacts,
    required this.reachabilityRecords,
    required this.conversations,
    required this.groups,
    required this.seenEnvelopeIds,
    this.relayHealthScores = const <String, RelayHealthScore>{},
    this.defaultRelayDefaultsVersion = 0,
    this.pendingGroupMembershipDeliveries =
        const <PendingGroupMembershipDelivery>[],
    this.pinnedRelayIdentityKeys = const <String, String>{},
    this.relayTokens = const <String, String>{},
    this.pendingAckDeliveries = const <PendingAckDelivery>[],
    this.pinnedDeviceLists = const <Map<String, dynamic>>[],
    this.pendingGroupPulls = const <Map<String, dynamic>>[],
    this.groupDeviceFirstSeen = const <String, String>{},
    this.pendingForwards = const <PendingForward>[],
    this.forwardUsage,
    this.seenMessageDigests = const <String, String>{},
    this.directDeletionKeys = const <String>{},
    this.directDeletionOrigins = const <String, String>{},
    this.savedDeletionMarker,
    this.historyRecovery = const [],
    this.historyDigestOffsets = const {},
    this.contactRepair = const {},
    this.contactProposals = const {},
    this.syncQuota,
    this.syncAccountingMarker,
    this.historyService,
    this.defaultRelayRouteKeys = const <String>{},
    this.defaultRelayHosts = const <String>{},
    this.defaultRelaysLastFetchedAt,
    this.customRelaySources = const <CustomRelaySource>[],
    this.heldUnverifiedEnvelopes = const <HeldEnvelope>[],
    this.parkedUnreadable = const <HeldEnvelope>[],
    this.parkedSiblingEnvelopes = const <HeldEnvelope>[],
    this.pendingContactRequests = const <PendingContactRequest>[],
    Map<String, ContactRemovalTombstone> contactRemovalTombstones =
        const <String, ContactRemovalTombstone>{},
    this.transferSessions = const <TransferSession>[],
    this.attachmentCacheReferences = const <AttachmentCacheReference>[],
    this.groupFilePreferences = const <GroupFilePreference>[],
    this.chatFolders = const <ChatFolder>[],
    this.scheduledMessages = const <ScheduledMessage>[],
    this.voiceCallSummaries = const <VoiceCallSummary>[],
    this.groupCallSummaries = const <GroupCallSummary>[],
    this.matrixSession,
    this.matrixSyncToken,
    this.appMode,
    this.matrixShowMembership = false,
    this.carrierAccounts = const <String, Map<String, dynamic>>{},
    this.networkChats = const <String, Map<String, dynamic>>{},
    this.hiddenChatNetworks = const <String>[],
    this.networkHistory = const <Object?>[],
    this.linkArchives = const <Map<String, dynamic>>[],
    this.reportedLinks = const <String, Object?>{},
    this.keepFileMetadata = false,
    this.randomFileNames = false,
    this.keepLinkTracking = false,
    this.keepLinkSites = false,
    this.failedLinkFixers = const <String, String>{},
    this.linkPreviewMode,
    this.linkPreviewsWithoutTor = false,
    this.userMode,
    this.userModeChosen = true,
    this.localeCode,
  }) : contactRemovalTombstones = contactRemovalTombstones.isEmpty
           ? const <String, ContactRemovalTombstone>{}
           : contactRemovalTombstones is _FrozenRemovals
           ? contactRemovalTombstones
           : _FrozenRemovals(contactRemovalTombstones);

  final IdentityRecord? identity;
  final List<ContactRecord> contacts;
  final List<ContactReachabilityRecord> reachabilityRecords;
  final List<ConversationRecord> conversations;
  final List<GroupRecord> groups;
  final List<String> seenEnvelopeIds;

  /// Keyed by [relayHealthEndpointKey]. Legacy vaults load with an empty
  /// map; the controller refills the map as new relay attempts complete.
  final Map<String, RelayHealthScore> relayHealthScores;

  /// Tracks the `version` of the most recently ingested signed default
  /// relay manifest. The controller skips re-ingestion when the bundled
  /// asset's version is `<=` this value. Legacy vaults load as 0.
  final int defaultRelayDefaultsVersion;

  /// Membership envelopes that left the sender but haven't been
  /// acknowledged by the targeted recipient yet. The controller's retry
  /// loop drains this queue with exponential-ish backoff; entries are
  /// cleared when an inbound `group_membership_ack` from the matching
  /// target arrives. Persisted so retries survive process restarts.
  final List<PendingGroupMembershipDelivery> pendingGroupMembershipDeliveries;

  /// First-use-pinned Ed25519 identity keys per `relay_id`. Once a relay
  /// has been seen advertising a given pubkey, subsequent responses that
  /// don't verify against the pin are flagged as mismatches. The user
  /// (or the operator) decides whether to rotate via an explicit action.
  final Map<String, String> pinnedRelayIdentityKeys;

  /// Registration tokens from relays that ask for one (M26), by the relay's
  /// pinned identity key.
  final Map<String, String> relayTokens;

  /// Outgoing delivery/read receipts that haven't successfully landed on
  /// their target yet. Drained by the controller's periodic retry loop
  /// with backoff; persisted so retries survive process restarts.
  final List<PendingAckDelivery> pendingAckDeliveries;

  /// Account device lists by digest (M29), as the group membership records
  /// pin them. Kept while a record references them.
  final List<Map<String, dynamic>> pinnedDeviceLists;

  /// Unfinished invitation pulls, never projected as joined groups.
  final List<Map<String, dynamic>> pendingGroupPulls;

  /// When the owner's app first saw a device of an account in a group
  /// ("groupId|deviceId" -> time): admin powers follow 24 hours later.
  final Map<String, String> groupDeviceFirstSeen;

  /// Messages this device carries for a contact, to devices that contact
  /// could not reach. Persisted so they survive restarts; dropped after a
  /// week or once delivered.
  final List<PendingForward> pendingForwards;
  final ForwardUsage? forwardUsage;

  /// Digest of each message envelope received (by message id, oldest
  /// first, capped), so an identical copy arriving later over another route
  /// or after a restart is acknowledged without decrypting it again.
  final Map<String, String> seenMessageDigests;

  /// Scoped digests of authenticated direct deletions, oldest first.
  /// Ordinary envelope traffic cannot evict this independent window.
  static const directDeletionLimit = 8192;
  final Set<String> directDeletionKeys;

  /// Encrypted local-only prior account IDs for proven contact joins.
  /// Indexed by an owner, anchor and device key binding. An empty value
  /// records ambiguity and authorizes no deletion.
  final Map<String, String> directDeletionOrigins;

  /// Minimum authenticated Saved companion generation for an enrolled profile.
  final String? savedDeletionMarker;

  /// Optional v1 active pulls for this encrypted local profile.
  final List<Map<String, dynamic>> historyRecovery;

  /// Next local summary positions, keyed by the authenticated link scope.
  /// Optional hints only. A missing entry starts at the first chat.
  final Map<String, int> historyDigestOffsets;
  final Map<String, Map<String, dynamic>> contactRepair;

  /// Encrypted local-only evidence for untouched sibling proposals and
  /// withdrawn identities. Absence never authorizes modifying a contact.
  final Map<String, String> contactProposals;
  final Object? syncQuota;
  final Object? syncAccountingMarker;
  /// Bounded hourly page debits. Absent in vaults written by older clients.
  final Object? historyService;

  /// `PeerEndpoint.routeKey` values for relays that were ingested from
  /// the signed default-relay manifest. The UI shows these as
  /// "default relay N" instead of host:port so users aren't pinned to
  /// operator addresses that may rotate. Manually-added relays are not
  /// included and display normally.
  final Set<String> defaultRelayRouteKeys;

  /// `host:port` strings for default-relay endpoints. Any derived route
  /// sharing one of these host:port pairs (regardless of protocol) is
  /// rendered as "default relay N" so multi-protocol fan-out (TCP+UDP+HTTP)
  /// collapses to a single user-facing label per operator address.
  final Set<String> defaultRelayHosts;

  /// Wall-clock time of the most recent successful default-relays fetch
  /// from the GitHub `main`-branch raw URL. Null when the user has never
  /// tapped the "Update default relays" button (or when only the bundled
  /// asset has been ingested).
  final DateTime? defaultRelaysLastFetchedAt;

  /// Relay lists imported from arbitrary URLs (signed or unsigned).
  /// Imported endpoints are added to `identity.configuredRelays` but are
  /// NOT marked as defaults — the UI shows them with their actual
  /// `host:port` label. Removing a source removes all of its routes.
  final List<CustomRelaySource> customRelaySources;

  /// Inbound envelopes from `pendingVerification` contacts held in
  /// quarantine until the user confirms or rejects the contact
  /// replacement. Drains into the conversation on confirm; deleted on
  /// reject.
  final List<HeldEnvelope> heldUnverifiedEnvelopes;

  /// Envelopes no session could read yet (a pre-key message ahead of its
  /// bundle), kept on the device with their relay lease acknowledged and
  /// read again when the peer's bundle arrives. A separate list from the
  /// quarantine above, bounded in bytes, dropped after a day.
  final List<HeldEnvelope> parkedUnreadable;

  /// Group envelopes from a device of a member account whose device list
  /// has not arrived yet (M29); read again when it does.
  final List<HeldEnvelope> parkedSiblingEnvelopes;

  /// Bootstrap contact exchanges from unknown devices awaiting an explicit
  /// local approval decision.
  final List<PendingContactRequest> pendingContactRequests;
  final Map<String, ContactRemovalTombstone> contactRemovalTombstones;
  final List<TransferSession> transferSessions;
  final List<AttachmentCacheReference> attachmentCacheReferences;
  final List<GroupFilePreference> groupFilePreferences;
  final List<ChatFolder> chatFolders;
  final List<ScheduledMessage> scheduledMessages;
  final List<VoiceCallSummary> voiceCallSummaries;
  final List<GroupCallSummary> groupCallSummaries;

  /// The signed-in Conest Matrix device (`MatrixSession.toJson`), if any.
  final Map<String, dynamic>? matrixSession;

  /// The last acknowledged `/sync` position for [matrixSession].
  final String? matrixSyncToken;

  /// Saved carrier accounts by transport kind name (for example the Nostr
  /// carrier's key and relays); each carrier reads its own entry.
  final Map<String, Map<String, dynamic>> carrierAccounts;

  /// Chats on other networks by network name (for example bitchat's mesh
  /// chat and private chats); each network reads its own entry.
  final Map<String, Map<String, dynamic>> networkChats;

  /// Networks whose chats the chat list leaves out (for example "bitchat").
  final List<String> hiddenChatNetworks;

  /// What each network let through (network_history.dart), as JSON.
  final List<Object?> networkHistory;

  /// What a device kept when it joined an account and replaced its own
  /// chats (see link_archive.dart): inside the vault, so it is encrypted
  /// and no cleanup touches it.
  final List<Map<String, dynamic>> linkArchives;

  /// Links other devices reported (reporter → device → [status, at]).
  final Map<String, Object?> reportedLinks;

  /// Send files with their metadata (EXIF, location, authors). Off: it is
  /// removed before sending.
  final bool keepFileMetadata;

  /// How much the app shows (null: advanced, as before modes existed).
  final UserMode? userMode;

  /// False only between creating a new identity and choosing a mode.
  final bool userModeChosen;

  /// The app's language (such as "ru"); null follows the device.
  final String? localeCode;

  /// Send files under random names (the extension kept).
  final bool randomFileNames;

  /// Send and open links as written. Off: their tracking parts are
  /// removed (ClearURLs rules).
  final bool keepLinkTracking;

  /// Send links to their own sites. Off: links to sites that other apps
  /// cannot preview move to an embed-fixing service.
  final bool keepLinkSites;

  /// Embed-fixing services that failed ("twitter:1" → when, UTC ISO).
  final Map<String, String> failedLinkFixers;

  /// How link previews are made: 'receiver' (this device fetches them;
  /// the default, null) or 'off'.
  final String? linkPreviewMode;

  /// Fetch link previews directly even when Tor is set up. Off (the
  /// default): through Tor then.
  final bool linkPreviewsWithoutTor;

  /// What the app is used as; null until chosen (an identity from before
  /// app modes reads as [AppMode.both] where Matrix exists).
  final AppMode? appMode;

  /// Whether Matrix rooms show joins, leaves and profile changes.
  final bool matrixShowMembership;

  factory VaultSnapshot.empty() {
    return VaultSnapshot(
      identity: null,
      contacts: const [],
      reachabilityRecords: const [],
      conversations: const [],
      groups: const [],
      seenEnvelopeIds: const [],
      relayHealthScores: const <String, RelayHealthScore>{},
      defaultRelayDefaultsVersion: 0,
      pendingGroupMembershipDeliveries:
          const <PendingGroupMembershipDelivery>[],
      pinnedRelayIdentityKeys: const <String, String>{},
      pendingAckDeliveries: const <PendingAckDelivery>[],
      pinnedDeviceLists: const <Map<String, dynamic>>[],
      groupDeviceFirstSeen: const <String, String>{},
      pendingForwards: const <PendingForward>[],
      seenMessageDigests: const <String, String>{},
      defaultRelayRouteKeys: const <String>{},
      defaultRelayHosts: const <String>{},
      defaultRelaysLastFetchedAt: null,
      customRelaySources: const <CustomRelaySource>[],
      heldUnverifiedEnvelopes: const <HeldEnvelope>[],
      parkedUnreadable: const <HeldEnvelope>[],
      parkedSiblingEnvelopes: const <HeldEnvelope>[],
      pendingContactRequests: const <PendingContactRequest>[],
      transferSessions: const <TransferSession>[],
      attachmentCacheReferences: const <AttachmentCacheReference>[],
      chatFolders: const <ChatFolder>[],
      scheduledMessages: const <ScheduledMessage>[],
      voiceCallSummaries: const <VoiceCallSummary>[],
    );
  }

  VaultSnapshot copyWith({
    IdentityRecord? identity,
    List<ContactRecord>? contacts,
    List<ContactReachabilityRecord>? reachabilityRecords,
    List<ConversationRecord>? conversations,
    List<GroupRecord>? groups,
    List<String>? seenEnvelopeIds,
    Map<String, RelayHealthScore>? relayHealthScores,
    int? defaultRelayDefaultsVersion,
    List<PendingGroupMembershipDelivery>? pendingGroupMembershipDeliveries,
    Map<String, String>? pinnedRelayIdentityKeys,
    Map<String, String>? relayTokens,
    List<PendingAckDelivery>? pendingAckDeliveries,
    List<Map<String, dynamic>>? pinnedDeviceLists,
    List<Map<String, dynamic>>? pendingGroupPulls,
    Map<String, String>? groupDeviceFirstSeen,
    List<PendingForward>? pendingForwards,
    ForwardUsage? forwardUsage,
    Map<String, String>? seenMessageDigests,
    Set<String>? directDeletionKeys,
    Map<String, String>? directDeletionOrigins,
    List<Map<String, dynamic>>? historyRecovery,
    Map<String, int>? historyDigestOffsets,
    Map<String, Map<String, dynamic>>? contactRepair,
    Map<String, String>? contactProposals,
    Object? syncQuota,
    Object? syncAccountingMarker,
    Object? historyService,
    Set<String>? defaultRelayRouteKeys,
    Set<String>? defaultRelayHosts,
    DateTime? defaultRelaysLastFetchedAt,
    bool clearDefaultRelaysLastFetchedAt = false,
    List<CustomRelaySource>? customRelaySources,
    List<HeldEnvelope>? heldUnverifiedEnvelopes,
    List<HeldEnvelope>? parkedUnreadable,
    List<HeldEnvelope>? parkedSiblingEnvelopes,
    List<PendingContactRequest>? pendingContactRequests,
    Map<String, ContactRemovalTombstone>? contactRemovalTombstones,
    List<TransferSession>? transferSessions,
    List<AttachmentCacheReference>? attachmentCacheReferences,
    List<GroupFilePreference>? groupFilePreferences,
    List<ChatFolder>? chatFolders,
    List<ScheduledMessage>? scheduledMessages,
    List<VoiceCallSummary>? voiceCallSummaries,
    List<GroupCallSummary>? groupCallSummaries,
    Map<String, dynamic>? matrixSession,
    String? matrixSyncToken,
    AppMode? appMode,
    bool? matrixShowMembership,
    Map<String, Map<String, dynamic>>? carrierAccounts,
    Map<String, Map<String, dynamic>>? networkChats,
    List<String>? hiddenChatNetworks,
    List<Object?>? networkHistory,
    List<Map<String, dynamic>>? linkArchives,
    Map<String, Object?>? reportedLinks,
    bool? keepFileMetadata,
    bool? randomFileNames,
    bool? keepLinkTracking,
    bool? keepLinkSites,
    Map<String, String>? failedLinkFixers,
    String? linkPreviewMode,
    bool? linkPreviewsWithoutTor,
    UserMode? userMode,
    bool? userModeChosen,
    String? localeCode,
    bool clearLocaleCode = false,
    bool clearMatrixSession = false,
    bool clearIdentity = false,
  }) {
    final newOwner = clearIdentity ||
        (identity != null &&
            (identity.accountId != this.identity?.accountId ||
                identity.deviceId != this.identity?.deviceId ||
                identity.accountKeyPublicBase64 != this.identity?.accountKeyPublicBase64));
    return VaultSnapshot(
      identity: clearIdentity ? null : identity ?? this.identity,
      contacts: contacts ?? this.contacts,
      reachabilityRecords: reachabilityRecords ?? this.reachabilityRecords,
      conversations: conversations ?? this.conversations,
      groups: groups ?? this.groups,
      seenEnvelopeIds: seenEnvelopeIds ?? this.seenEnvelopeIds,
      relayHealthScores: relayHealthScores ?? this.relayHealthScores,
      defaultRelayDefaultsVersion:
          defaultRelayDefaultsVersion ?? this.defaultRelayDefaultsVersion,
      pendingGroupMembershipDeliveries:
          pendingGroupMembershipDeliveries ??
          this.pendingGroupMembershipDeliveries,
      pinnedRelayIdentityKeys:
          pinnedRelayIdentityKeys ?? this.pinnedRelayIdentityKeys,
      relayTokens: relayTokens ?? this.relayTokens,
      pendingAckDeliveries: pendingAckDeliveries ?? this.pendingAckDeliveries,
      pinnedDeviceLists: pinnedDeviceLists ?? this.pinnedDeviceLists,
      pendingGroupPulls: newOwner
          ? const []
          : pendingGroupPulls == null
          ? this.pendingGroupPulls
          : GroupPullDescriptor.decode(pendingGroupPulls),
      groupDeviceFirstSeen: groupDeviceFirstSeen ?? this.groupDeviceFirstSeen,
      pendingForwards: pendingForwards ?? this.pendingForwards,
      forwardUsage: forwardUsage ?? this.forwardUsage,
      seenMessageDigests: seenMessageDigests ?? this.seenMessageDigests,
      directDeletionKeys: newOwner
          ? const <String>{}
          : directDeletionKeys ?? this.directDeletionKeys,
      directDeletionOrigins: newOwner
          ? const <String, String>{}
          : directDeletionOrigins ?? this.directDeletionOrigins,
      savedDeletionMarker: clearIdentity ? null : savedDeletionMarker,
      historyRecovery: historyRecovery ?? this.historyRecovery,
      historyDigestOffsets: newOwner
          ? const {}
          : historyDigestOffsets ?? this.historyDigestOffsets,
      contactRepair: contactRepair ?? this.contactRepair,
      syncQuota: newOwner ? null : syncQuota ?? this.syncQuota,
      syncAccountingMarker: newOwner ? null : syncAccountingMarker ?? this.syncAccountingMarker,
      historyService: newOwner ? null : historyService ?? this.historyService,
      contactProposals: clearIdentity ? const {} : contactProposals ?? this.contactProposals,
      defaultRelayRouteKeys:
          defaultRelayRouteKeys ?? this.defaultRelayRouteKeys,
      defaultRelayHosts: defaultRelayHosts ?? this.defaultRelayHosts,
      defaultRelaysLastFetchedAt: clearDefaultRelaysLastFetchedAt
          ? null
          : (defaultRelaysLastFetchedAt ?? this.defaultRelaysLastFetchedAt),
      customRelaySources: customRelaySources ?? this.customRelaySources,
      heldUnverifiedEnvelopes:
          heldUnverifiedEnvelopes ?? this.heldUnverifiedEnvelopes,
      parkedUnreadable: parkedUnreadable ?? this.parkedUnreadable,
      parkedSiblingEnvelopes:
          parkedSiblingEnvelopes ?? this.parkedSiblingEnvelopes,
      pendingContactRequests:
          pendingContactRequests ?? this.pendingContactRequests,
      contactRemovalTombstones:
          contactRemovalTombstones ?? this.contactRemovalTombstones,
      transferSessions: transferSessions ?? this.transferSessions,
      attachmentCacheReferences:
          attachmentCacheReferences ?? this.attachmentCacheReferences,
      groupFilePreferences: groupFilePreferences ?? this.groupFilePreferences,
      chatFolders: chatFolders ?? this.chatFolders,
      scheduledMessages: scheduledMessages ?? this.scheduledMessages,
      voiceCallSummaries: voiceCallSummaries ?? this.voiceCallSummaries,
      groupCallSummaries: groupCallSummaries ?? this.groupCallSummaries,
      matrixSession: clearMatrixSession
          ? null
          : matrixSession ?? this.matrixSession,
      matrixSyncToken: clearMatrixSession
          ? null
          : matrixSyncToken ?? this.matrixSyncToken,
      appMode: appMode ?? this.appMode,
      matrixShowMembership: matrixShowMembership ?? this.matrixShowMembership,
      carrierAccounts: carrierAccounts ?? this.carrierAccounts,
      networkChats: networkChats ?? this.networkChats,
      hiddenChatNetworks: hiddenChatNetworks ?? this.hiddenChatNetworks,
      networkHistory: networkHistory ?? this.networkHistory,
      linkArchives: linkArchives ?? this.linkArchives,
      reportedLinks: reportedLinks ?? this.reportedLinks,
      keepFileMetadata: keepFileMetadata ?? this.keepFileMetadata,
      randomFileNames: randomFileNames ?? this.randomFileNames,
      keepLinkTracking: keepLinkTracking ?? this.keepLinkTracking,
      keepLinkSites: keepLinkSites ?? this.keepLinkSites,
      failedLinkFixers: failedLinkFixers ?? this.failedLinkFixers,
      linkPreviewMode: linkPreviewMode ?? this.linkPreviewMode,
      linkPreviewsWithoutTor:
          linkPreviewsWithoutTor ?? this.linkPreviewsWithoutTor,
      userMode: userMode ?? this.userMode,
      userModeChosen: userModeChosen ?? this.userModeChosen,
      localeCode: clearLocaleCode ? null : localeCode ?? this.localeCode,
    );
  }

  Map<String, dynamic> toJson({Set<String>? excludeSaved}) =>
      _captureSnapshot(excludeSaved, false);

  /// Freeze message membership and Saved omissions before joining the
  /// writer queue. Only the worker should consume the result with jsonEncode.
  Map<String, dynamic> captureForVaultWorker({Set<String>? excludeSaved}) =>
      runtimeType == VaultSnapshot
          ? _captureSnapshot(excludeSaved, true)
          : toJson(excludeSaved: excludeSaved);

  // The decoder keeps lazy string casts for these two lists. A cast view
  // may wrap caller code, so detach it once before a worker can retry JSON.
  // Ordinary typed lists and views larger than the entire sparse node
  // budget travel directly to the worker, which never retries such views.
  static final _stringView = <dynamic>[].cast<String>().runtimeType;
  static List<String> _workerStrings(List<String> values) {
    if (values.runtimeType != _stringView) return values;
    final count = values.length;
    if (count > 32768) return values;
    return List<String>.generate(count, (i) => values[i], growable: false);
  }

  Map<String, dynamic> _captureSnapshot(Set<String>? excludeSaved, bool worker) {
    Map<String, dynamic> capture(ConversationRecord conversation) {
      final omitted = excludeSaved != null &&
              conversation.kind == ConversationKind.direct &&
              conversation.peerDeviceId == identity?.deviceId
          ? excludeSaved
          : null;
      return worker && conversation.runtimeType == ConversationRecord
          ? conversation._capture(omitted, true)
          : conversation.toJson(excludeIds: omitted);
    }

    return {
      'identity': worker && identity?.runtimeType == IdentityRecord
          ? identity!._capture(true)
          : identity?.toJson(),
      'contacts': contacts.map((contact) => contact.toJson()).toList(),
      'reachabilityRecords': reachabilityRecords
          .map((record) => record.toJson())
          .toList(),
      'conversations': conversations.map(capture).toList(),
      'groups': groups.map((group) => group.toJson()).toList(),
      'seenEnvelopeIds': worker
          ? _workerStrings(seenEnvelopeIds)
          : seenEnvelopeIds,
      'relayHealthScores': relayHealthScores.map(
        (key, score) => MapEntry(key, score.toJson()),
      ),
      'defaultRelayDefaultsVersion': defaultRelayDefaultsVersion,
      'pendingGroupMembershipDeliveries': pendingGroupMembershipDeliveries
          .map((entry) => entry.toJson())
          .toList(),
      'pendingAckDeliveries': pendingAckDeliveries
          .map((entry) => entry.toJson())
          .toList(),
      if (pinnedDeviceLists.isNotEmpty) 'pinnedDeviceLists': pinnedDeviceLists,
      if (pendingGroupPulls.isNotEmpty) 'pendingGroupPulls': pendingGroupPulls,
      if (groupDeviceFirstSeen.isNotEmpty)
        'groupDeviceFirstSeen': groupDeviceFirstSeen,
      'forwardUsageV1': ?forwardUsage?.toJson(),
      if (pendingForwards.isNotEmpty)
        'pendingForwards': pendingForwards
            .map((entry) => entry.toJson())
            .toList(),
      if (seenMessageDigests.isNotEmpty)
        'seenMessageDigests': seenMessageDigests,
      if (directDeletionKeys.isNotEmpty)
        'directDeletionKeysV1': directDeletionKeys.toList(growable: false),
      if (directDeletionOrigins.isNotEmpty)
        'directDeletionOriginsV1': Map<String, String>.of(directDeletionOrigins),
      if (savedDeletionMarker != null) 'savedDeletionV2': savedDeletionMarker,
      if (historyRecovery.isNotEmpty) 'historyRecoveryV1': historyRecovery,
      if (historyDigestOffsets.isNotEmpty) 'historyDigestOffsetsV1': historyDigestOffsets,
      if (contactRepair.isNotEmpty) 'contactRepairV1': contactRepair,
      if (contactProposals.isNotEmpty) 'contactProposalsV1': contactProposals,
      if (syncQuota != null) 'syncQuotaV1': syncQuota,
      if (syncAccountingMarker != null) 'syncAccountingV2': syncAccountingMarker,
      if (historyService != null) 'historyServiceV1': historyService,
      'defaultRelayRouteKeys': defaultRelayRouteKeys.toList(),
      'defaultRelayHosts': defaultRelayHosts.toList(),
      if (defaultRelaysLastFetchedAt != null)
        'defaultRelaysLastFetchedAt': defaultRelaysLastFetchedAt!
            .toIso8601String(),
      'customRelaySources': customRelaySources
          .map((source) => source.toJson())
          .toList(),
      'heldUnverifiedEnvelopes': heldUnverifiedEnvelopes
          .map((entry) => entry.toJson())
          .toList(),
      if (parkedUnreadable.isNotEmpty)
        'parkedUnreadable': parkedUnreadable
            .map((entry) => entry.toJson())
            .toList(),
      if (parkedSiblingEnvelopes.isNotEmpty)
        'parkedSiblingEnvelopes': parkedSiblingEnvelopes
            .map((entry) => entry.toJson())
            .toList(),
      'pendingContactRequests': pendingContactRequests
          .map((entry) => entry.toJson())
          .toList(),
      'contactRemovalTombstones': contactRemovalTombstones.map(
        (key, value) => MapEntry(key, value.toJson()),
      ),
      'transferSessions': transferSessions
          .map((entry) => entry.toJson())
          .toList(),
      'attachmentCacheReferences': attachmentCacheReferences
          .map((entry) => entry.toJson())
          .toList(),
      'pinnedRelayIdentityKeys': pinnedRelayIdentityKeys,
      if (relayTokens.isNotEmpty) 'relayTokens': relayTokens,
      'groupFilePreferences': groupFilePreferences
          .map((entry) => entry.toJson())
          .toList(),
      'chatFolders': chatFolders.map((entry) => entry.toJson()).toList(),
      'scheduledMessages': scheduledMessages
          .map((entry) => entry.toJson())
          .toList(),
      'groupCallSummaries': groupCallSummaries
          .take(128)
          .map((s) => s.toJson())
          .toList(),
      'voiceCallSummaries': voiceCallSummaries
          .map((entry) => entry.toJson())
          .toList(),
      if (matrixSession != null) 'matrixSession': matrixSession,
      if (matrixSyncToken != null) 'matrixSyncToken': matrixSyncToken,
      if (appMode != null) 'appMode': appMode!.name,
      if (matrixShowMembership) 'matrixShowMembership': true,
      if (carrierAccounts.isNotEmpty) 'carrierAccounts': carrierAccounts,
      if (networkChats.isNotEmpty) 'networkChats': networkChats,
      if (hiddenChatNetworks.isNotEmpty)
        'hiddenChatNetworks': hiddenChatNetworks,
      if (networkHistory.isNotEmpty) 'networkHistory': networkHistory,
      if (linkArchives.isNotEmpty) 'linkArchives': linkArchives,
      if (reportedLinks.isNotEmpty) 'reportedLinks': reportedLinks,
      if (keepFileMetadata) 'keepFileMetadata': true,
      if (randomFileNames) 'randomFileNames': true,
      if (keepLinkTracking) 'keepLinkTracking': true,
      if (keepLinkSites) 'keepLinkSites': true,
      if (failedLinkFixers.isNotEmpty) 'failedLinkFixers': failedLinkFixers,
      'linkPreviewMode': ?linkPreviewMode,
      if (linkPreviewsWithoutTor) 'linkPreviewsWithoutTor': true,
      if (userMode != null) 'userMode': userMode!.name,
      if (!userModeChosen) 'userModeChosen': false,
      if (localeCode != null) 'localeCode': localeCode,
    };
  }

  factory VaultSnapshot.fromJson(Map<String, dynamic> json) {
    final pending = [
      for (final entry in json['pendingForwards'] as List<dynamic>? ?? const [])
        if (entry is Map<String, dynamic>) ?PendingForward.tryFromJson(entry),
    ];
    final usage = json.containsKey('forwardUsageV1')
        ? ForwardUsage.fromJson(json['forwardUsageV1'])
        : ForwardUsage.migrate(
            pending
                .where((row) => row.fromDeviceId == row.envelope.senderDeviceId)
                .map(
                  (row) => (
                    sender: row.fromDeviceId,
                    at: row.receivedAt,
                    size: utf8.encode(jsonEncode(row.envelope.toJson())).length,
                  ),
                ),
          );
    final relayHealthRaw =
        json['relayHealthScores'] as Map<String, dynamic>? ?? const {};
    final relayHealthScores = <String, RelayHealthScore>{};
    relayHealthRaw.forEach((key, value) {
      if (value is Map<String, dynamic>) {
        relayHealthScores[key] = RelayHealthScore.fromJson(value);
      }
    });
    return VaultSnapshot(
      identity: json['identity'] == null
          ? null
          : IdentityRecord.fromJson(json['identity'] as Map<String, dynamic>),
      groupFilePreferences:
          (json['groupFilePreferences'] as List<dynamic>? ?? const [])
              .cast<Map<String, dynamic>>()
              .map(GroupFilePreference.fromJson)
              .toList(),
      chatFolders: (json['chatFolders'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(ChatFolder.fromJson)
          .toList(),
      scheduledMessages:
          (json['scheduledMessages'] as List<dynamic>? ?? const [])
              .whereType<Map<String, dynamic>>()
              .map(ScheduledMessage.fromJson)
              .toList(),
      groupCallSummaries:
          (json['groupCallSummaries'] as List<dynamic>? ?? const [])
              .take(128)
              .whereType<Map<String, dynamic>>()
              .map(GroupCallSummary.fromJson)
              .toList(),
      voiceCallSummaries:
          (json['voiceCallSummaries'] as List<dynamic>? ?? const [])
              .whereType<Map<String, dynamic>>()
              .map(VoiceCallSummary.fromJson)
              .toList(),
      matrixSession: json['matrixSession'] as Map<String, dynamic>?,
      matrixSyncToken: json['matrixSyncToken'] as String?,
      appMode: AppMode.values.asNameMap()[json['appMode']],
      matrixShowMembership: json['matrixShowMembership'] == true,
      carrierAccounts: {
        for (final entry
            in (json['carrierAccounts'] as Map<String, dynamic>? ?? const {})
                .entries)
          if (entry.value case final Map<String, dynamic> account)
            entry.key: account,
      },
      networkChats: {
        for (final entry
            in (json['networkChats'] as Map<String, dynamic>? ?? const {})
                .entries)
          if (entry.value case final Map<String, dynamic> chats)
            entry.key: chats,
      },
      networkHistory: json['networkHistory'] as List<dynamic>? ?? const [],
      linkArchives: [
        for (final item in json['linkArchives'] as List<dynamic>? ?? const [])
          if (item is Map<String, dynamic>) item,
      ],
      reportedLinks: json['reportedLinks'] as Map<String, dynamic>? ?? const {},
      hiddenChatNetworks: [
        for (final network
            in json['hiddenChatNetworks'] as List<dynamic>? ?? const [])
          if (network is String) network,
      ],
      keepFileMetadata: json['keepFileMetadata'] == true,
      randomFileNames: json['randomFileNames'] == true,
      keepLinkTracking: json['keepLinkTracking'] == true,
      keepLinkSites: json['keepLinkSites'] == true,
      failedLinkFixers: {
        for (final entry
            in (json['failedLinkFixers'] as Map<String, dynamic>? ?? const {})
                .entries)
          if (entry.value case final String at) entry.key: at,
      },
      linkPreviewsWithoutTor: json['linkPreviewsWithoutTor'] == true,
      linkPreviewMode: switch (json['linkPreviewMode']) {
        final String mode when mode.length <= 16 => mode,
        _ => null,
      },
      userMode: UserMode.values.asNameMap()[json['userMode']],
      userModeChosen: json['userModeChosen'] != false,
      localeCode:
          json['localeCode'] is String &&
              (json['localeCode'] as String).length <= 16
          ? json['localeCode'] as String
          : null,
      contacts: (json['contacts'] as List<dynamic>? ?? const [])
          .cast<Map<String, dynamic>>()
          .map(ContactRecord.fromJson)
          .toList(),
      reachabilityRecords:
          (json['reachabilityRecords'] as List<dynamic>? ?? const [])
              .cast<Map<String, dynamic>>()
              .map(ContactReachabilityRecord.fromJson)
              .toList(),
      conversations: (json['conversations'] as List<dynamic>? ?? const [])
          .cast<Map<String, dynamic>>()
          .map(ConversationRecord.fromJson)
          .toList(),
      groups: (json['groups'] as List<dynamic>? ?? const [])
          .cast<Map<String, dynamic>>()
          .map(GroupRecord.fromJson)
          .toList(),
      seenEnvelopeIds: (json['seenEnvelopeIds'] as List<dynamic>? ?? const [])
          .cast<String>(),
      relayHealthScores: relayHealthScores,
      defaultRelayDefaultsVersion:
          (json['defaultRelayDefaultsVersion'] as num?)?.toInt() ?? 0,
      pendingGroupMembershipDeliveries:
          (json['pendingGroupMembershipDeliveries'] as List<dynamic>? ??
                  const [])
              .cast<Map<String, dynamic>>()
              .map(PendingGroupMembershipDelivery.fromJson)
              .toList(),
      pinnedRelayIdentityKeys: <String, String>{
        for (final entry
            in (json['pinnedRelayIdentityKeys'] as Map<String, dynamic>? ??
                    const <String, dynamic>{})
                .entries)
          if (entry.value is String) entry.key: entry.value as String,
      },
      relayTokens: <String, String>{
        for (final entry
            in (json['relayTokens'] as Map<String, dynamic>? ??
                    const <String, dynamic>{})
                .entries
                .take(64))
          if (entry.value is String && (entry.value as String).length <= 256)
            entry.key: entry.value as String,
      },
      pendingAckDeliveries:
          (json['pendingAckDeliveries'] as List<dynamic>? ?? const [])
              .cast<Map<String, dynamic>>()
              .map(PendingAckDelivery.fromJson)
              .toList(),
      pinnedDeviceLists: [
        for (final entry in json['pinnedDeviceLists'] as List<dynamic>? ?? const [])
          if (entry is Map<String, dynamic>) entry,
      ],
      pendingGroupPulls: GroupPullDescriptor.decode(json['pendingGroupPulls']),
      groupDeviceFirstSeen: {
        if (json['groupDeviceFirstSeen'] is Map)
          for (final entry in (json['groupDeviceFirstSeen'] as Map).entries)
            if (entry.key is String && entry.value is String)
              entry.key as String: entry.value as String,
      },
      pendingForwards: pending,
      forwardUsage: usage,
      syncQuota: json.containsKey('syncQuotaV1') ? json['syncQuotaV1'] ?? false : null,
      syncAccountingMarker: json.containsKey('syncAccountingV2') ? json['syncAccountingV2'] ?? false : null,
      historyService: json.containsKey('historyServiceV1')
          ? json['historyServiceV1'] ?? false : null,
      contactProposals: {
        if (json['contactProposalsV1'] case final Map<String, dynamic> records)
          for (final entry in records.entries.take(4096))
            if (entry.key.length == 24 && entry.value is String &&
                (entry.value as String).length <= 160)
              entry.key: entry.value as String,
      },
      contactRepair: {
        if (json['contactRepairV1'] case final Map<String, dynamic> records)
          for (final entry in records.entries.take(16))
            if (entry.key.length <= 170 && entry.value is Map<String, dynamic>)
              entry.key: entry.value as Map<String, dynamic>,
      },
      savedDeletionMarker: json.containsKey('savedDeletionV2')
          ? (json['savedDeletionV2'] is String ? json['savedDeletionV2'] as String : '')
          : null,
      historyDigestOffsets: {
        if (json['historyDigestOffsetsV1'] case final Map<String, dynamic> offsets)
          for (final MapEntry(:key, :value) in offsets.entries.take(16))
            if (key.length == 64 && value is int && value > 0 && value <= 0xffffffff)
              key: value,
      },
      historyRecovery: [
        if (json['historyRecoveryV1'] case final List records)
          ...records.take(16).whereType<Map<String, dynamic>>(),
      ],
      seenMessageDigests: <String, String>{
        if (json['seenMessageDigests'] case final Map<String, dynamic> map)
          for (final MapEntry(:key, :value) in map.entries)
            if (value is String) key: value,
      },
      directDeletionOrigins: Map<String, String>.unmodifiable({
        if (json['directDeletionOriginsV1'] case final Map records)
          for (final item in records.entries.take(directDeletionLimit))
            if (item.key is String && (item.key as String).length == 44 &&
                item.value is String && (item.value as String).length <= 128)
              item.key as String: item.value as String,
      }),
      directDeletionKeys: Set<String>.unmodifiable({
        if (json['directDeletionKeysV1'] case final List records)
          for (final key in records.skip(records.length > directDeletionLimit
              ? records.length - directDeletionLimit
              : 0))
            if (key is String && key.length == 44) key,
      }),
      defaultRelayRouteKeys: <String>{
        for (final value
            in (json['defaultRelayRouteKeys'] as List<dynamic>? ?? const []))
          if (value is String) value,
      },
      defaultRelayHosts: <String>{
        for (final value
            in (json['defaultRelayHosts'] as List<dynamic>? ?? const []))
          if (value is String) value,
      },
      defaultRelaysLastFetchedAt: DateTime.tryParse(
        json['defaultRelaysLastFetchedAt'] as String? ?? '',
      ),
      customRelaySources:
          (json['customRelaySources'] as List<dynamic>? ?? const [])
              .cast<Map<String, dynamic>>()
              .map(CustomRelaySource.fromJson)
              .toList(),
      heldUnverifiedEnvelopes:
          (json['heldUnverifiedEnvelopes'] as List<dynamic>? ?? const [])
              .cast<Map<String, dynamic>>()
              .map(HeldEnvelope.fromJson)
              .toList(),
      parkedUnreadable: (json['parkedUnreadable'] as List<dynamic>? ?? const [])
          .cast<Map<String, dynamic>>()
          .map(HeldEnvelope.fromJson)
          .toList(),
      parkedSiblingEnvelopes:
          (json['parkedSiblingEnvelopes'] as List<dynamic>? ?? const [])
              .cast<Map<String, dynamic>>()
              .map(HeldEnvelope.fromJson)
              .toList(),
      pendingContactRequests:
          (json['pendingContactRequests'] as List<dynamic>? ?? const [])
              .cast<Map<String, dynamic>>()
              .map(PendingContactRequest.fromJson)
              .toList(),
      contactRemovalTombstones: <String, ContactRemovalTombstone>{
        for (final entry in (json['contactRemovalTombstones'] as Map<String, dynamic>? ?? const <String, dynamic>{}).entries)
          if (entry.key.isNotEmpty && entry.value is Map<String, dynamic>)
            entry.key: ContactRemovalTombstone.fromJson(entry.value as Map<String, dynamic>)
          else if (entry.key.isNotEmpty && entry.value is String)
            entry.key: ContactRemovalTombstone(
              deviceId: entry.key,
              removedAt: DateTime.tryParse(entry.value as String)?.toUtc() ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
            ),
      },
      transferSessions: (json['transferSessions'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(TransferSession.fromJson)
          .toList(),
      attachmentCacheReferences:
          (json['attachmentCacheReferences'] as List<dynamic>? ?? const [])
              .whereType<Map<String, dynamic>>()
              .map(AttachmentCacheReference.fromJson)
              .toList(),
    );
  }
}

class PairingCodeSnapshot {
  const PairingCodeSnapshot({
    required this.codephrase,
    required this.secondsRemaining,
  });

  final String codephrase;
  final int secondsRemaining;
}

enum ContactExchangeStatus { automatic, manualActionRequired, pendingApproval }

class ContactAdditionResult {
  const ContactAdditionResult({
    required this.contact,
    required this.exchangeStatus,
  });

  final ContactRecord contact;
  final ContactExchangeStatus exchangeStatus;
}

class RelayCapabilityReport {
  const RelayCapabilityReport({
    required this.canUseAsRelay,
    required this.summary,
    required this.notes,
  });

  final bool canUseAsRelay;
  final String summary;
  final List<String> notes;
}

enum DebugCheckStatus {
  pass(Icons.check_circle_outline),
  warn(Icons.warning_amber_outlined),
  fail(Icons.error_outline),
  skip(Icons.block);

  const DebugCheckStatus(this.icon);

  final IconData icon;
}

class DebugCheckResult {
  const DebugCheckResult({
    required this.name,
    required this.status,
    required this.detail,
  });

  final String name;
  final DebugCheckStatus status;
  final String detail;
}

class DebugPeerReport {
  const DebugPeerReport({
    required this.alias,
    required this.deviceId,
    required this.reachability,
    required this.availablePathCount,
    required this.totalPathCount,
    required this.lanPathAvailable,
    required this.directInternetPathAvailable,
    this.irohPathAvailable = false,
    required this.bestPathSummary,
    required this.expectedBestDeliveryState,
    required this.routeSummary,
    required this.heartbeatAttempted,
    required this.heartbeatReplyReceived,
    required this.probeAccepted,
    required this.probeAcknowledged,
    required this.twoWayAccepted,
    required this.twoWayReplyReceived,
    required this.relayProbeAccepted,
    required this.relayPathAvailable,
    required this.lastTwoWaySuccessAt,
    required this.lastHeartbeatReplyAt,
    required this.lastAvailablePathAt,
  });

  final String alias;
  final String deviceId;
  final ContactReachabilityState reachability;
  final int availablePathCount;
  final int totalPathCount;
  final bool lanPathAvailable;
  final bool directInternetPathAvailable;
  final bool irohPathAvailable;
  final String bestPathSummary;
  final String expectedBestDeliveryState;
  final String routeSummary;
  final bool heartbeatAttempted;
  final bool heartbeatReplyReceived;
  final bool probeAccepted;
  final bool probeAcknowledged;
  final bool twoWayAccepted;
  final bool twoWayReplyReceived;
  final bool relayProbeAccepted;
  final bool relayPathAvailable;
  final DateTime? lastTwoWaySuccessAt;
  final DateTime? lastHeartbeatReplyAt;
  final DateTime? lastAvailablePathAt;
}

class DebugRunReport {
  const DebugRunReport({
    required this.startedAt,
    required this.completedAt,
    required this.deviceCount,
    required this.results,
    this.peerReports = const [],
    this.notes = const [],
  });

  final DateTime startedAt;
  final DateTime completedAt;
  final int deviceCount;
  final List<DebugCheckResult> results;
  final List<DebugPeerReport> peerReports;
  final List<String> notes;

  int get passed =>
      results.where((result) => result.status == DebugCheckStatus.pass).length;
  int get warned =>
      results.where((result) => result.status == DebugCheckStatus.warn).length;
  int get failed =>
      results.where((result) => result.status == DebugCheckStatus.fail).length;
  int get skipped =>
      results.where((result) => result.status == DebugCheckStatus.skip).length;

  int get peersWithAvailablePaths =>
      peerReports.where((peer) => peer.availablePathCount > 0).length;
  int get peersWithProbeAck =>
      peerReports.where((peer) => peer.probeAcknowledged).length;
  int get peersWithTwoWayReply =>
      peerReports.where((peer) => peer.twoWayReplyReceived).length;
  int get peersWithRelayProbe =>
      peerReports.where((peer) => peer.relayProbeAccepted).length;
}

const int defaultRelayPort = 7667;
const Duration pairingCodeWindow = Duration(seconds: 120);

const List<String> codephraseWords = [
  'amber',
  'anchor',
  'birch',
  'cedar',
  'cipher',
  'comet',
  'ember',
  'fable',
  'harbor',
  'ivory',
  'linen',
  'lumen',
  'meadow',
  'morrow',
  'north',
  'orbit',
  'pepper',
  'quartz',
  'raven',
  'signal',
  'spruce',
  'sundial',
  'tidal',
  'vector',
  'velvet',
  'willow',
  'winter',
  'yonder',
];

// HMAC-SHA-256 with a fixed domain-separation key. The key is intentionally
// public; HMAC is used here for preimage resistance and avalanche, not as a
// shared secret. Bumping the suffix invalidates all previously-derived
// codephrases and pairing mailboxes, so old and new clients will no longer
// discover each other through codephrases.
final _codephraseHmac = Hmac(sha256, utf8.encode('conest.codephrase.v2'));

String deriveCodephrase(String seed) {
  final digest = _codephraseHmac.convert(utf8.encode(seed)).bytes;
  final segments = <String>[];
  for (var index = 0; index < 3; index++) {
    final base = index * 3;
    final wordIndex =
        ((digest[base] << 8) | digest[base + 1]) % codephraseWords.length;
    final number = (digest[base + 2] + 11).toString().padLeft(3, '0');
    segments
      ..add(codephraseWords[wordIndex])
      ..add(number);
  }
  return segments.join('-');
}

PairingCodeSnapshot currentPairingCodeSnapshotForPayload(
  String payload, {
  DateTime? now,
}) {
  final slotState = _pairingSlotState(payload, now: now);
  final secondsRemaining =
      ((slotState.slot + 1) * slotState.slotMs - slotState.elapsedMs) ~/ 1000;
  return PairingCodeSnapshot(
    codephrase: deriveCodephrase('$payload:${slotState.slot}'),
    secondsRemaining: secondsRemaining.clamp(0, pairingCodeWindow.inSeconds),
  );
}

List<String> pairingCodephrasesForPayload(
  String payload, {
  DateTime? now,
  Iterable<int> slotOffsets = const [-1, 0, 1],
}) {
  final slotState = _pairingSlotState(payload, now: now);
  final phrases = <String>[];
  final seen = <String>{};
  for (final offset in slotOffsets) {
    final slot = slotState.slot + offset;
    if (slot < 0) {
      continue;
    }
    final phrase = deriveCodephrase('$payload:$slot');
    if (seen.add(phrase)) {
      phrases.add(phrase);
    }
  }
  return phrases;
}

bool matchesDynamicCodephraseForPayload(
  String payload,
  String codephrase, {
  DateTime? now,
}) {
  final candidate = _normalizeCodephrase(codephrase);
  if (candidate.isEmpty) {
    return false;
  }
  final timestamp = (now ?? DateTime.now()).toUtc();
  final epochMs = _pairingEpochMsForPayload(payload);
  final elapsedMs = (timestamp.millisecondsSinceEpoch - epochMs)
      .clamp(0, 1 << 62)
      .toInt();
  final slot = elapsedMs ~/ pairingCodeWindow.inMilliseconds;
  for (final offset in const [-1, 0, 1]) {
    final candidateSlot = slot + offset;
    if (candidateSlot < 0) {
      continue;
    }
    if (_normalizeCodephrase(deriveCodephrase('$payload:$candidateSlot')) ==
        candidate) {
      return true;
    }
  }
  return false;
}

String pairingMailboxIdForCodephrase(String codephrase) {
  final normalized = _normalizeCodephrase(codephrase);
  if (normalized.isEmpty) {
    throw ArgumentError('Codephrase is required.');
  }
  return 'pair-$normalized';
}

int _pairingEpochMsForPayload(String payload) {
  try {
    return ContactInvite.decodePayload(payload).pairingEpochMs;
  } catch (_) {
    return 0;
  }
}

_PairingSlotState _pairingSlotState(String payload, {DateTime? now}) {
  final timestamp = (now ?? DateTime.now()).toUtc();
  final slotMs = pairingCodeWindow.inMilliseconds;
  final nowMs = timestamp.millisecondsSinceEpoch;
  final epochMs = _pairingEpochMsForPayload(payload);
  final elapsedMs = (nowMs - epochMs).clamp(0, 1 << 62).toInt();
  return _PairingSlotState(
    slot: elapsedMs ~/ slotMs,
    elapsedMs: elapsedMs,
    slotMs: slotMs,
  );
}

class _PairingSlotState {
  const _PairingSlotState({
    required this.slot,
    required this.elapsedMs,
    required this.slotMs,
  });

  final int slot;
  final int elapsedMs;
  final int slotMs;
}

String _normalizeCodephrase(String value) {
  return value.trim().toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '');
}

String _truncateSafetyNumber(String value) {
  final compact = value.replaceAll(' ', '');
  if (compact.length <= 12) {
    return compact;
  }
  return compact.substring(0, 12);
}
