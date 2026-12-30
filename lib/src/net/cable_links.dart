import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show ValueNotifier, listEquals, visibleForTesting;

import '../lan_direct.dart' show LanDirectEndpoint;
import '../local_relay_node.dart' show isLanDiscoveryAddress;
import '../models.dart';
import 'cable_policy.dart';
import 'cable_v6.dart';
import 'iroh_hint_book.dart';
import 'link_interfaces.dart';
import 'link_table.dart';
import 'link_watcher.dart';

/// A datagram a ping socket received: bytes, source address, source port.
typedef PingDatagram = (Uint8List data, String address, int port);

/// One group-only binary endpoint belongs to exactly one challenge reply.
/// A renewed proof at the same socket starts with a fresh outcome history.
final class GroupCableFileEndpoint extends LanDirectEndpoint {
  GroupCableFileEndpoint._(this._entry, int port)
    : super(
        host: _entry.address,
        port: port,
        cachedAt: _entry.confirmedAt!,
        binaryBlockVersion: 1,
      );

  final LinkEntry _entry;
}

/// The short-lived socket a cable ping is sent from. It is bound to the
/// interface's own IPv4 address (so a broadcast leaves on that link) and
/// to a port of its own: the answers go to that port, not to 7668.
abstract interface class PingSocket {
  Stream<PingDatagram> get datagrams;
  set broadcastEnabled(bool value);
  void send(List<int> bytes, String address, int port);
  void close();
}

typedef PingSocketFactory = Future<PingSocket> Function(String localAddress);

/// The real ping socket, over `RawDatagramSocket`.
class RawPingSocket implements PingSocket {
  RawPingSocket._(this._socket) {
    _socket.listen(
      (event) {
        if (event != RawSocketEvent.read) return;
        Datagram? datagram;
        while ((datagram = _socket.receive()) != null) {
          _controller.add((
            datagram!.data,
            datagram.address.address,
            datagram.port,
          ));
        }
      },
      onError: (_) {},
      onDone: () => unawaited(_controller.close()),
      cancelOnError: false,
    );
  }

  static Future<PingSocket> bind(String localAddress) async => RawPingSocket._(
    await RawDatagramSocket.bind(InternetAddress(localAddress), 0),
  );

  final RawDatagramSocket _socket;
  final _controller = StreamController<PingDatagram>.broadcast();

  @override
  Stream<PingDatagram> get datagrams => _controller.stream;

  @override
  set broadcastEnabled(bool value) => _socket.broadcastEnabled = value;

  @override
  void send(List<int> bytes, String address, int port) {
    if (_socket.send(bytes, InternetAddress(address), port) != bytes.length) {
      throw const SocketException('Cable ping was not handed to the socket.');
    }
  }

  @override
  void close() => _socket.close();
}

/// What the settings page shows for one link.
class CableLinkView {
  const CableLinkView({
    required this.name,
    required this.kind,
    required this.addresses,
    required this.contactDeviceIds,
    required this.pingable,
  });

  final String name;
  final LinkKind kind;
  final List<String> addresses;

  /// Contacts that proved themselves on this link.
  final List<String> contactDeviceIds;

  /// Whether Conest looks for contacts here.
  final bool pingable;
}

/// What a controller needs to run cable links for real; tests give their
/// own sockets and interface listing.
class CableLinkEnvironment {
  const CableLinkEnvironment({
    this.interfaceSource = systemInterfaceSource,
    this.ipv6 = false,
    this.pingSockets = RawPingSocket.bind,
    this.androidFallback = false,
    this.pingListens = const Duration(seconds: 5),
  });

  final RawInterfaceSource interfaceSource;
  final bool ipv6;
  final PingSocketFactory pingSockets;

  /// Android only: the bounded fallback look while the page is open.
  final bool androidFallback;

  /// How long a ping socket listens for answers.
  final Duration pingListens;
}

class _PendingProbe {
  _PendingProbe(
    this.entry,
    this.at,
    this.link,
    this.groupAuthority,
    this.contactAuthority,
  ) : relayPort = entry.relayPort;
  // A later unauthenticated beacon can edit an unconfirmed entry's port.
  final int relayPort;
  final LinkInterface link;
  final LinkEntry entry;
  final DateTime at;
  final Object? groupAuthority;
  final Object? contactAuthority;
}

/// Dart's interface and UDP APIs cannot cancel a platform request. Release
/// the watcher or the bind slot anyway, and dispose any socket arriving
/// after its owner has gone. This wait never schedules a retry by itself.
final class _DiscoveryCall<T extends Object> {
  final _done = Completer<T?>();
  Timer? _timer;

  Future<T?> wait(Future<T> operation, {void Function(T)? onLate}) {
    if (!_done.isCompleted) {
      _timer = Timer(const Duration(seconds: 5), cancel);
    }
    unawaited(
      operation.then<void>(
        (value) {
          if (_done.isCompleted) {
            onLate?.call(value);
            return;
          }
          _timer?.cancel();
          _done.complete(value);
        },
        onError: (Object error, StackTrace stack) {
          if (_done.isCompleted) return;
          _timer?.cancel();
          _done.completeError(error, stack);
        },
      ),
    );
    return _done.future;
  }

  void cancel() {
    _timer?.cancel();
    if (!_done.isCompleted) _done.complete(null);
  }
}

/// Finding contacts on cables and tethering links, with no router and no
/// internet.
///
/// A new cable link gets a ping on its own interface; a contact's answer is
/// only a candidate until it answers an authenticated probe sent to that
/// address alone (see [LinkTable]). Confirmed entries give the LAN transport
/// extra routes, LAN-direct file endpoints and fresh Iroh hints. Nothing here
/// is saved or sent to a contact.
class CableLinks {
  CableLinks({
    required DateTime Function() now,
    required RawInterfaceSource interfaceSource,
    required PingSocketFactory pingSockets,
    required Future<List<Uint8List>> Function() buildPing,
    required bool Function(String deviceId) isKnownDevice,
    this.groupAuthority,
    this.contactAuthority,
    required void Function(Datagram datagram, int ifIndex) feedBeacon,
    required Future<bool> Function(LinkEntry entry, String probeId) sendProbe,
    required String Function() newProbeId,
    bool Function()? enabled,
    this.ipv6,
    this.onConfirmed,
    this.onDropped,
    this.onFilePortWithdrawn,
    this.onProbeRetired,
    this.networkChanged,
    this.log,
    bool androidFallback = false,
    Duration pingListens = const Duration(seconds: 5),
  }) : _now = now,
       _pingListens = pingListens,
       _source = interfaceSource,
       _pingSockets = pingSockets,
       _buildPing = buildPing,
       _isKnownDevice = isKnownDevice,
       _feedBeacon = feedBeacon,
       _sendProbe = sendProbe,
       _newProbeId = newProbeId,
       _enabled = enabled ?? (() => true),
       table = LinkTable(now: now),
       hints = IrohHintBook(now: now) {
    watcher = LinkWatcher(
      onChanged: onLinksChanged,
      androidFallback: androidFallback,
      onError: (error) => log?.call('Link change not handled: $error'),
    );
  }

  final CableV6? ipv6;
  final DateTime Function() _now;

  /// How long a ping socket stays open for the answers.
  final Duration _pingListens;
  final RawInterfaceSource _source;
  final PingSocketFactory _pingSockets;
  final Future<List<Uint8List>> Function() _buildPing;
  final bool Function(String deviceId) _isKnownDevice;

  /// A separate, runtime-only proof for members without a direct contact.
  /// Its token changes with membership or the peer's authenticated keys.
  final Object? Function(String deviceId)? groupAuthority;
  final Object? Function(String deviceId)? contactAuthority;
  final _groupProofs = Expando<Object>();
  final _contactProofs = Expando<Object>();
  static final _routes =
      Expando<({Object owner, LinkEntry entry, Object grant})>();
  final _routeGrants = Expando<Object>();
  final _elapsed = Expando<Duration>();
  final _groupFiles = Expando<GroupCableFileEndpoint>();
  final _directCooldown = Expando<DateTime>();

  bool _eligible(String id) =>
      _isKnownDevice(id) || groupAuthority?.call(id) != null;

  bool _authorized(String id, Object? proof, Object? contact) => proof == null
      ? _isKnownDevice(id) &&
            (contactAuthority == null ||
                (contact != null && contactAuthority!(id) == contact))
      : !_isKnownDevice(id) && groupAuthority?.call(id) == proof;

  bool isGroupEntry(LinkEntry entry) => _groupProofs[entry] != null;

  bool _current(LinkEntry entry) =>
      _authorized(entry.deviceId, _groupProofs[entry], _contactProofs[entry]);

  /// Local challenge through receipt of the matching authenticated reply.
  /// A frozen test clock or invalid sample cannot establish latency.
  Duration? probeElapsed(LinkEntry entry) => _elapsed[entry];

  final _renewalRequested = Expando<DateTime>();

  /// Demand-driven renewal on a group or mounted file route. Opening a settings
  /// page or leaving a cable idle does not start a periodic timer.
  CableProof _proofUse(
    LinkEntry entry,
    DateTime now, {
    DateTime? seen,
    bool active = false,
    bool mountedFile = false,
  }) {
    final group = isGroupEntry(entry);
    final proof = entry.confirmedAt!;
    final plan = CablePolicy.proof(
      now.difference(proof).inMicroseconds,
      now.difference(seen ?? entry.seenAt).inMicroseconds,
      // A mounted file endpoint needs the strict proof lifetime even for
      // direct contacts. Their ordinary messaging fallback stays available.
      group: group || mountedFile,
    );
    if (active && (group || mountedFile) && plan.renew) {
      _requestRenewal(entry, now);
    }
    return plan;
  }

  void _requestRenewal(LinkEntry entry, DateTime now) {
    final last = _renewalRequested[entry];
    if (last != null &&
        !last.isAfter(now) &&
        now.difference(last) < _probeGap) {
      return;
    }
    final proof = entry.confirmedAt;
    _renewalRequested[entry] = now;
    scheduleMicrotask(() {
      if (!_disposed &&
          _enabled() &&
          identical(proof, entry.confirmedAt) &&
          table.contains(entry) &&
          _current(entry)) {
        _probe(entry);
      }
    });
  }

  final void Function(Datagram datagram, int ifIndex) _feedBeacon;
  final Future<bool> Function(LinkEntry entry, String probeId) _sendProbe;
  final String Function() _newProbeId;

  /// Whether cable links are on (the setting, LAN on, not asleep). Checked
  /// at every entry point, so nothing is sent while it is false.
  final bool Function() _enabled;

  /// A contact proved itself on a link (an entry was confirmed).
  final void Function(LinkEntry entry)? onConfirmed;

  /// Entries went with their link.
  final void Function(List<LinkEntry> removed)? onDropped;

  /// The relay is still reachable but its authenticated reply no longer
  /// offers the previously selected file endpoint.
  final void Function(LinkEntry entry, int oldPort)? onFilePortWithdrawn;

  /// Release the route-update correlation for a probe retired locally.
  final void Function(String probeId, String deviceId)? onProbeRetired;

  /// A cable appeared, changed or vanished after the initial listing.
  final Future<void> Function()? networkChanged;
  final void Function(String message)? log;

  final LinkTable table;
  final IrohHintBook hints;
  late final LinkWatcher watcher;

  /// Counts up whenever what the page shows may have changed.
  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  static const int _beaconPort = 7668;
  static const Duration _pingNowGap = Duration(seconds: 10);
  static const Duration _relistGap = Duration(seconds: 10);
  static const Duration _probeGap = Duration(seconds: 30);
  static const Duration _probeLife = Duration(seconds: 60);
  static const Duration _freshFor = Duration(minutes: 10);
  static const int _maxProbes = 4;
  static const int _maxProbeHistory = 128;

  // Independent turns: a relist supersedes an earlier listing but the same
  // interface can continue to receive answers until its ping window closes.
  Object _lifetime = Object();
  _DiscoveryCall<List<LinkInterface>>? _listing;
  bool _listed = false;
  bool _listingChanged = false;
  Object? _networkNotified;
  Map<int, LinkInterface> _links = {};

  final Map<int, String> _pingedAddresses = {};
  final _binding = <int, _DiscoveryCall<PingSocket>>{};
  final Map<int, PingSocket> _openPings = {};
  final Map<int, StreamSubscription<PingDatagram>> _pingSubscriptions = {};
  final Map<int, Timer> _pingTimers = {};
  final Map<String, _PendingProbe> _pending = {};
  final _linkProofs = Expando<LinkPorts>();
  final _probedAt = <(int, String, String), DateTime>{};

  /// Entries that found no room for their probe: asked when a place frees.
  final _waiting = <({LinkEntry entry, DateTime? confirmedAt})>[];
  Timer? _drainTimer;
  bool _draining = false;
  DateTime? _lastPingNowAt;
  DateTime? _lastRelistAt;
  bool _disposed = false;

  @visibleForTesting
  List<String> get pendingProbeIdsForTesting => _pending.keys.toList();

  int get probesInFlight {
    _expirePending();
    return _pending.length;
  }

  List<LinkInterface> get links => List.unmodifiable(_links.values);

  /// What the settings page lists.
  List<CableLinkView> get views => [
    for (final link in _links.values)
      CableLinkView(
        name: link.name,
        kind: link.kind,
        addresses: [...link.v4, ...link.v6],
        contactDeviceIds: [
          for (final entry in table.entriesOnLink(link.index))
            if (entry.confirmed && _current(entry)) entry.deviceId,
        ],
        pingable: link.pingable,
      ),
  ];

  /// Something about the links may have changed (a platform event).
  void note(LinkEventSource source, {bool networkNotified = false}) {
    if (_disposed) return;
    // The default-network callback has its own immediate Iroh refresh.
    // Its corresponding link listing must still update proofs and ports.
    if (networkNotified && _enabled()) _networkNotified = Object();
    watcher.note(source);
  }

  /// Lists the links again: pings the new ones, forgets those that went.
  Future<void> onLinksChanged() async {
    if (_disposed || !_enabled()) return;
    _listing?.cancel();
    final turn = _listing = _DiscoveryCall<List<LinkInterface>>();
    final notified = _networkNotified;
    bool current() => !_disposed && identical(_listing, turn) && _enabled();
    // A timed-out listing is as uncertain as an OS enumeration failure.
    // Revoke prior proofs until a new event confirms the link is present.
    final listed =
        await turn.wait(listLinkInterfaces(source: _source)) ??
        const <LinkInterface>[];
    if (!current()) return;
    final initial = !_listed;
    _listed = true;
    final previous = _links;
    final observed = {for (final link in listed) link.index: link};
    final next = <int, LinkInterface>{};
    final retained = <int>{};
    var vanished = false;
    var appeared = false;
    // The OS may reuse a device index. Compare both the adapter and the
    // addresses of every enabled family before keeping a live proof.
    for (final index in {...observed.keys, ...previous.keys}) {
      final prior = previous[index];
      final link = observed[index];
      final plan = CablePolicy.change(
        prior: prior != null,
        oldPingable: prior?.pingable == true,
        pingable: link?.pingable == true,
        ipv4: link?.v4.isNotEmpty == true,
        ipv6: link?.v6.isNotEmpty == true,
        enableIpv6: ipv6 != null,
        sameAdapter:
            prior != null &&
            link != null &&
            prior.name == link.name &&
            prior.kind == link.kind,
        sameV4: listEquals(prior?.v4, link?.v4),
        sameV6: listEquals(prior?.v6, link?.v6),
        initial: initial,
      );
      vanished |= plan.departed;
      appeared |= plan.arrived;
      if (!plan.include || link == null) continue;
      if (plan.retain && prior != null) {
        retained.add(index);
        next[index] = prior;
      } else {
        next[index] = ipv6 != null || link.v6.isEmpty
            ? link
            : LinkInterface(
                name: link.name,
                index: index,
                kind: link.kind,
                v4: link.v4,
                adapter: link.adapter,
              );
      }
    }
    _links = next;
    ipv6?.reconcile(_links.values);
    for (final index in _openPings.keys.toList()) {
      if (!identical(previous[index], _links[index])) _closePing(index);
    }
    final removed = table.dropMissingLinks(retained);
    // A default-network notification can arrive during an asynchronous
    // listing. Consume it if this listing observes the change, otherwise
    // leave the newer notification for the already scheduled follow-up.
    final refresh = appeared || vanished || removed.isNotEmpty;
    final covered = _networkNotified != null;
    if (refresh || identical(notified, _networkNotified)) {
      _networkNotified = null;
    }
    // A newer identical listing can supersede this one while the network
    // callback is pending. The newest listing publishes the change once.
    _listingChanged |=
        initial ||
        previous.length != retained.length ||
        _links.length != retained.length ||
        removed.isNotEmpty;
    _pingedAddresses.removeWhere((index, _) => !retained.contains(index));
    if (retained.length < previous.length) {
      for (final index in _binding.keys.toList()) {
        if (!retained.contains(index)) _binding.remove(index)?.cancel();
      }
      _retireProbes((probe) => !retained.contains(probe.link.index));
      _waiting.removeWhere((row) => !retained.contains(row.entry.ifIndex));
      if (_waiting.isEmpty) _cancelDrainTimer();
      _probedAt.removeWhere((key, _) => !retained.contains(key.$1));
      _evictedPingAt.removeWhere((index, _) => !retained.contains(index));
      for (final entry in removed) {
        _failures.remove('${entry.address}:${entry.relayPort}');
      }
    }
    if (removed.isNotEmpty) onDropped?.call(removed);
    if (!current()) return;
    if (_waiting.isNotEmpty) _drainWaiting();
    if (!current()) return;
    if (vanished || removed.isNotEmpty) {
      log?.call('A cable link went; its contacts are no longer reached there.');
    }
    if (!covered && refresh) {
      try {
        await networkChanged?.call();
      } catch (error) {
        log?.call('Network change not applied: $error');
      }
    }
    if (!current()) return;
    for (final link in _links.values.where((link) => link.pingable)) {
      if (link.v4.isEmpty) continue;
      final addresses = link.v4.join(',');
      if (_pingedAddresses[link.index] == addresses) continue;
      _pingedAddresses[link.index] = addresses;
      unawaited(_ping(link));
    }
    // The Android bounded fallback can observe the same listing many
    // times. Retry unbound sockets above without redrawing an unchanged UI.
    if (_listingChanged && current()) {
      _listingChanged = false;
      revision.value++;
    }
  }

  /// A contact or group member was just added: ping the cable links that
  /// are already up (at most once in 10 s).
  Future<void> pingNow() async {
    if (_disposed || !_enabled()) return;
    final now = _now();
    final last = _lastPingNowAt;
    if (last != null &&
        !last.isAfter(now) &&
        now.difference(last) < _pingNowGap) {
      return;
    }
    _lastPingNowAt = now;
    if (_links.isEmpty) {
      await onLinksChanged();
      return;
    }
    for (final link in _links.values.where((link) => link.pingable)) {
      ipv6?.ping(link);
      unawaited(_ping(link));
    }
  }

  Future<void> _ping(LinkInterface link) async {
    if (link.v4.isEmpty) return;
    final owner = _lifetime;
    bool active() =>
        !_disposed &&
        identical(owner, _lifetime) &&
        identical(link, _links[link.index]) &&
        _enabled();
    if (!active() ||
        _openPings.containsKey(link.index) ||
        _binding.containsKey(link.index)) {
      return;
    }
    final turn = _binding[link.index] = _DiscoveryCall<PingSocket>();
    final PingSocket socket;
    try {
      final bound = await turn.wait(
        _pingSockets(link.v4.first),
        onLate: (socket) => socket.close(),
      );
      if (bound == null) {
        if (identical(_binding[link.index], turn)) {
          _pingedAddresses.remove(link.index);
        }
        return;
      }
      socket = bound;
    } catch (error) {
      if (!active()) return;
      _pingedAddresses.remove(link.index);
      log?.call('Ping on ${link.name} not sent: $error');
      return;
    } finally {
      if (identical(_binding[link.index], turn)) _binding.remove(link.index);
    }
    if (!active() || _openPings.containsKey(link.index)) {
      if (!identical(_openPings[link.index], socket)) socket.close();
      return;
    }
    _openPings[link.index] = socket;
    bool current() => active() && identical(_openPings[link.index], socket);
    var sent = false;
    void finish({required bool interrupted}) {
      if (!identical(_openPings[link.index], socket)) return;
      if (!sent || interrupted) _pingedAddresses.remove(link.index);
      _closePing(link.index);
    }

    try {
      final subscription = socket.datagrams.listen(
        (datagram) {
          if (!current()) return;
          try {
            _feedBeacon(
              Datagram(datagram.$1, InternetAddress(datagram.$2), datagram.$3),
              link.index,
            );
          } catch (_) {
            // A datagram that cannot be read is dropped like any beacon junk.
          }
        },
        onError: (_) {},
        onDone: () => finish(interrupted: true),
      );
      if (!current()) {
        unawaited(subscription.cancel());
        finish(interrupted: true);
        return;
      }
      _pingSubscriptions[link.index] = subscription;
      _pingTimers[link.index] = Timer(
        _pingListens,
        () => finish(interrupted: false),
      );
      socket.broadcastEnabled = true;
      final payloads = await _buildPing();
      for (final target in _broadcastTargets(link)) {
        for (final bytes in payloads) {
          if (!current()) return;
          try {
            socket.send(bytes, target, _beaconPort);
            sent = true;
          } catch (_) {
            // Best effort, like every beacon.
          }
        }
      }
      // The local relay can still be starting. An empty payload or an
      // entirely failed send must not suppress the next real link event.
      if (!sent) finish(interrupted: true);
    } catch (error) {
      if (!current()) return;
      finish(interrupted: true);
      log?.call('Ping on ${link.name} not sent: $error');
    }
  }

  void _closePing(int ifIndex) {
    _pingTimers.remove(ifIndex)?.cancel();
    final socket = _openPings.remove(ifIndex);
    unawaited(_pingSubscriptions.remove(ifIndex)?.cancel());
    socket?.close();
  }

  List<String> _broadcastTargets(LinkInterface link) {
    final targets = <String>['255.255.255.255'];
    for (final address in link.v4) {
      final target = isLinkScopedHost(address)
          ? '169.254.255.255'
          : '${address.substring(0, address.lastIndexOf('.'))}.255';
      if (!targets.contains(target)) targets.add(target);
    }
    return targets;
  }

  LinkInterface? _linkFor(String address) {
    final prefix = address.substring(0, address.lastIndexOf('.'));
    for (final link in _links.values) {
      for (final own in link.v4) {
        if (isLinkScopedHost(address) && isLinkScopedHost(own)) return link;
        if (own.substring(0, own.lastIndexOf('.')) == prefix) return link;
      }
    }
    return null;
  }

  /// A beacon or ping said [deviceId] is at [address] with its relay on
  /// [relayPort]. [ifIndex] is the link of the socket that heard it (a ping
  /// socket knows; the long-lived listener does not). Only contacts and
  /// group members count, and only on a cable or with a link-local address:
  /// other LAN beacons keep the path they always had. Returns whether an
  /// entry was noted.
  bool observeBeacon({
    required String deviceId,
    required String address,
    required int relayPort,
    int? ifIndex,
  }) {
    if (_disposed || !_enabled() || !_eligible(deviceId)) return false;
    if (relayPort < 1 || relayPort > 65535) return false;
    final v6 = address.contains(':');
    if (v6) {
      if (!_isKnownDevice(deviceId)) return false;
      if (ifIndex == null || !address.endsWith('%$ifIndex')) return false;
    } else if (InternetAddress.tryParse(address)?.type !=
            InternetAddressType.IPv4 ||
        !isLanDiscoveryAddress(address)) {
      return false;
    }
    // A reply from a retired ping socket cannot move to another interface
    // just because that interface happens to have the same subnet.
    final link = ifIndex == null ? _linkFor(address) : _links[ifIndex];
    if (link == null) {
      _requestRelist();
      return false;
    }
    if (v6 &&
        (!link.cableV6 ||
            localCableV6(address, link.index, link.name) != address ||
            link.v6.contains(address))) {
      return false;
    }
    if (link.v4.contains(address)) return false;
    if (link.kind != LinkKind.cable && !isLinkScopedHost(address)) return false;
    final old = table.confirmedAddress(deviceId, address);
    if (old != null && !_current(old)) {
      forgetDevice(deviceId);
      if (_disposed || !_enabled() || !identical(link, _links[link.index])) {
        return false;
      }
    }
    final dropped = <LinkEntry>[];
    final entry = table.observe(
      deviceId: deviceId,
      ifIndex: link.index,
      ifName: link.name,
      address: address,
      relayPort: relayPort,
      dropped: dropped,
    );
    if (dropped.isNotEmpty) _retireRoutes(dropped);
    if (entry == null) return false;
    if (!entry.confirmed || _proofUse(entry, entry.seenAt).renew) {
      _probe(entry);
    }
    revision.value++;
    return true;
  }

  /// The IPv4 addresses of this device on the listed links.
  List<String> get ownV4Addresses => [
    for (final link in _links.values) ...link.v4,
  ];

  /// Whether [address] is a confirmed address of [deviceId].
  bool isConfirmedAddress(String deviceId, String address) {
    if (_disposed || !_enabled()) return false;
    final entry = table.confirmedAddress(deviceId, address);
    return entry != null &&
        _current(entry) &&
        (!isGroupEntry(entry) || _proofUse(entry, _now()).route);
  }

  /// The direct port in the authenticated answer that proved this address.
  /// Older in-process callers can supply the peer's current port separately.
  /// Such a port alone is insufficient to fail over to a different link.
  LinkPorts? filePortsFor(LinkEntry entry, {bool mounted = false}) {
    if (_disposed ||
        !_enabled() ||
        !_current(entry) ||
        !entry.confirmed ||
        !identical(
          table.confirmedAddress(entry.deviceId, entry.address),
          entry,
        )) {
      return null;
    }
    if (!_proofUse(entry, _now(), active: true, mountedFile: mounted).file) {
      return null;
    }
    return _linkProofs[entry] ?? hints.portsFor(entry.deviceId);
  }

  LinkEntry? _fileEntry(
    String deviceId, {
    required bool groupBinary,
    bool? directBinary,
    String? excludeHost,
  }) {
    if (_disposed || !_enabled() || table.isEmpty) return null;
    final candidates = table.confirmedFor(deviceId);
    if (candidates.isEmpty) return null;
    // The synchronous snapshot has one authority and one timestamp.
    // Avoid re-reading the group roster for every candidate address.
    final contact = _isKnownDevice(deviceId);
    if (directBinary != null && !contact) return null;
    final proof = contact ? null : groupAuthority?.call(deviceId);
    final grant = contact ? contactAuthority?.call(deviceId) : null;
    if ((!contact && proof == null) ||
        (contact && contactAuthority != null && grant == null)) {
      return null;
    }
    final now = _now();
    LinkEntry? best;
    var bestUs = -1;
    for (final entry in candidates) {
      if (_groupProofs[entry] != proof ||
          _contactProofs[entry] != grant ||
          entry.address == excludeHost) {
        continue;
      }
      final resting = _directCooldown[entry]?.isAfter(now) == true;
      if (directBinary == null && !groupBinary && resting) continue;
      final link = _links[entry.ifIndex];
      final ports = _linkProofs[entry];
      final ageUs = now.difference(entry.confirmedAt!).inMicroseconds;
      final plan = CablePolicy.file(
        ageUs: ageUs,
        bestUs: bestUs,
        listed: link != null && link.pingable && link.name == entry.ifName,
        hasPort: ports?.direct != null,
        group: proof != null,
        ipv4: !entry.address.contains(':'),
        binary: ports?.binary == 1,
        cooling: groupBinary
            ? _groupFiles[entry]?.demotedUntil?.isAfter(now) == true
            : resting,
        groupBinary: groupBinary,
        directBinary: directBinary,
      );
      if (plan.renew) _requestRenewal(entry, now);
      if (plan.select) {
        best = entry;
        bestUs = ageUs;
      }
    }
    return best;
  }

  /// Only the freshest surviving interface proof can replace a lost file
  /// endpoint. A later unauthenticated beacon cannot affect this ordering.
  LinkEntry? replacementFileEntry(String deviceId) =>
      _fileEntry(deviceId, groupBinary: false);

  /// Local PUT failure says nothing about messaging, Iroh or another
  /// interface. A group-only grant never supplies a direct file route.
  LinkEntry? afterDirectFailure(
    String deviceId,
    String host,
    int port, {
    required bool binary,
    required Duration cooldown,
    bool onlyIfAlternate = false,
  }) {
    if (_disposed || !_enabled() || !_isKnownDevice(deviceId)) return null;
    final alternate = _fileEntry(
      deviceId,
      groupBinary: false,
      directBinary: binary,
      excludeHost: host,
    );
    if (alternate == null && onlyIfAlternate) return null;
    final prior = table.confirmedAddress(deviceId, host);
    if (prior != null &&
        !isGroupEntry(prior) &&
        _linkProofs[prior]?.direct == port) {
      _directCooldown[prior] = _now().add(cooldown);
    }
    return alternate;
  }

  GroupCableFileEndpoint? groupFileEndpoint(String deviceId) {
    final entry = _fileEntry(deviceId, groupBinary: true);
    if (entry == null) return null;
    return _groupFiles[entry] ??= GroupCableFileEndpoint._(
      entry,
      _linkProofs[entry]!.direct!,
    );
  }

  /// A failed file PUT need not evict working messaging or Iroh routes.
  /// Do not punish a renewed proof or a successful concurrent PUT.
  bool recordGroupFileOutcome(
    GroupCableFileEndpoint endpoint, {
    required int generation,
    required bool accepted,
    required Duration cooldown,
  }) {
    final entry = endpoint._entry;
    if (!identical(_groupFiles[entry], endpoint) ||
        filePortsFor(entry)?.direct != endpoint.port) {
      return false;
    }
    if (accepted) {
      endpoint.successGeneration++;
      endpoint.demotedUntil = null;
    } else if (endpoint.successGeneration == generation) {
      endpoint.demotedUntil = _now().add(cooldown);
    }
    return true;
  }

  /// Whether this file endpoint still matches a recent peer proof on a
  /// listed cable interface and the peer's authenticated file port.
  bool isFreshFileEndpoint(String deviceId, String address, int port) {
    if (_disposed || !_enabled() || table.isEmpty) return false;
    // Two interfaces can have different ports. Only the exact challenge
    // response proves an interface; a peer-wide hint can belong elsewhere.
    final entry = table.confirmedAddress(deviceId, address);
    if (entry == null || filePortsFor(entry)?.direct != port) return false;
    final link = _links[entry.ifIndex];
    return link != null &&
        link.kind == LinkKind.cable &&
        link.name == entry.ifName;
  }

  /// The interface, peer and shared file port must still be the same.
  bool allowsScopedFile(String address, int port) {
    if (_disposed || ipv6 == null || !_enabled()) return false;
    final entry = table.confirmedSocket(address, port);
    if (entry == null ||
        !address.endsWith('%${entry.ifIndex}') ||
        _linkProofs[entry]?.direct != port) {
      return false;
    }
    return isFreshFileEndpoint(entry.deviceId, address, port);
  }

  List<LinkEntry> get confirmedEntries => [
    for (final entry in table.all)
      if (entry.confirmed && _current(entry)) entry,
  ];

  /// Asks every confirmed entry again (one probe each, at most one in 30 s
  /// per entry): after a change of network their route health is gone.
  void reprobeConfirmed() {
    if (_disposed || !_enabled()) return;
    for (final entry in confirmedEntries) {
      _probe(entry);
    }
  }

  /// Whether [address] is one of this device's own on a listed link.
  bool ownsAddress(String address) => _links.values.any(
    (link) =>
        link.v4.contains(address) ||
        link.v6.any((own) => own.split('%').first == address),
  );

  /// Asks for a new listing (at most one in 10 s).
  void requestRelist() => _requestRelist();

  void _requestRelist() {
    final now = _now();
    final last = _lastRelistAt;
    if (last != null &&
        !last.isAfter(now) &&
        now.difference(last) < _relistGap) {
      return;
    }
    _lastRelistAt = now;
    watcher.note(LinkEventSource.manual);
  }

  void _retireProbes(bool Function(_PendingProbe probe) retire) {
    for (final id in _pending.keys.toList()) {
      final probe = _pending[id];
      if (probe == null || !retire(probe)) continue;
      _pending.remove(id);
      onProbeRetired?.call(id, probe.entry.deviceId);
    }
  }

  void _expirePending() {
    if (_pending.isEmpty) return;
    final now = _now();
    _retireProbes((probe) {
      final age = now.difference(probe.at);
      return age.isNegative ||
          age >= _probeLife ||
          !_authorized(
            probe.entry.deviceId,
            probe.groupAuthority,
            probe.contactAuthority,
          );
    });
  }

  /// Check again at the actual transport handoff after invite sealing.
  bool probeCurrent(String probeId, String deviceId, PeerEndpoint route) {
    if (!awaitingReply(probeId, deviceId)) return false;
    final pending = _pending[probeId];
    return pending != null &&
        pending.entry.address == route.host &&
        pending.relayPort == route.port &&
        route.kind == PeerRouteKind.lan &&
        route.protocol == PeerRouteProtocol.tcp;
  }

  /// Validate the lifetime of an authenticated answer before using its
  /// endpoint fields. Old and duplicate replies are not a fresh port hint.
  bool awaitingReply(String probeId, String deviceId) {
    if (_disposed || !_enabled()) return false;
    _expirePending();
    final pending = _pending[probeId];
    return pending != null &&
        pending.entry.deviceId == deviceId &&
        _authorized(
          deviceId,
          pending.groupAuthority,
          pending.contactAuthority,
        ) &&
        table.matchesProbe(pending.entry, pending.relayPort) &&
        identical(pending.link, _links[pending.link.index]);
  }

  void _cancelDrainTimer() {
    _drainTimer?.cancel();
    _drainTimer = null;
  }

  void _scheduleDrain() {
    if (_drainTimer != null || _waiting.isEmpty || _pending.isEmpty) return;
    final wakeAt = _pending.values.first.at.add(_probeLife);
    final delay = wakeAt.difference(_now());
    _drainTimer = Timer(delay.isNegative ? Duration.zero : delay, () {
      _drainTimer = null;
      _drainWaiting();
    });
  }

  void _probe(LinkEntry entry) {
    final owner = _lifetime;
    final link = _links[entry.ifIndex];
    if (_disposed || !_enabled() || link == null || link.name != entry.ifName) {
      return;
    }
    final now = _now();
    _expirePending();
    final key = (entry.ifIndex, entry.deviceId, entry.address);
    final last = _probedAt[key];
    final age = last == null ? -1 : now.difference(last).inMicroseconds;
    if (last != null &&
        CablePolicy.probe(age, _pending.length, _waiting.length, false) ==
            CableProbe.wait) {
      return;
    }
    // Probes may be renewed at 30 s but their replies are valid for 60 s.
    // A replacement owns the only proof for this endpoint. Retire the
    // previous correlation before considering the shared four-slot limit.
    _retireProbes(
      (probe) =>
          identical(probe.link, link) &&
          probe.entry.deviceId == entry.deviceId &&
          probe.entry.address == entry.address,
    );
    if (!identical(owner, _lifetime) ||
        !identical(link, _links[entry.ifIndex]) ||
        !_enabled() ||
        _disposed) {
      return;
    }
    final decision = CablePolicy.probe(
      age,
      _pending.length,
      _waiting.length,
      _waiting.any((other) => identical(other.entry, entry)),
    );
    if (decision != CableProbe.send) {
      if (decision == CableProbe.queue) {
        _waiting.add((entry: entry, confirmedAt: entry.confirmedAt));
        _scheduleDrain();
      }
      return;
    }
    if (last == null && _probedAt.length >= _maxProbeHistory) {
      _probedAt.removeWhere(
        (_, at) => at.isAfter(now) || now.difference(at) >= _probeGap,
      );
      if (_probedAt.length >= _maxProbeHistory) return;
    }
    final id = _newProbeId();
    final contact = _isKnownDevice(entry.deviceId);
    final group = contact ? null : groupAuthority?.call(entry.deviceId);
    if ((!contact && (group == null || entry.address.contains(':'))) ||
        !_enabled() ||
        _disposed ||
        !identical(owner, _lifetime) ||
        !identical(link, _links[entry.ifIndex])) {
      return;
    }
    _probedAt[key] = now;
    final pending = _PendingProbe(
      entry,
      now,
      link,
      group,
      contact ? contactAuthority?.call(entry.deviceId) : null,
    );
    _pending[id] = pending;
    void failed() {
      if (!identical(_pending[id], pending)) return;
      _pending.remove(id);
      onProbeRetired?.call(id, entry.deviceId);
      _drainWaiting();
    }

    unawaited(
      Future<bool>.sync(() => _sendProbe(entry, id)).then((sent) {
        if (!sent) failed();
      }, onError: (Object _) => failed()),
    );
  }

  /// Asks the entries that waited for a place, while there is one. An entry
  /// that expired or was confirmed meanwhile is skipped.
  void _drainWaiting() {
    if (_draining || _disposed || !_enabled()) return;
    _draining = true;
    try {
      _expirePending();
      while (_waiting.isNotEmpty && _pending.length < _maxProbes) {
        final row = _waiting.removeAt(0);
        if (table.contains(row.entry) &&
            row.confirmedAt == row.entry.confirmedAt) {
          _probe(row.entry);
        }
      }
    } finally {
      _draining = false;
      if (_waiting.isEmpty) {
        _cancelDrainTimer();
      } else {
        _scheduleDrain();
      }
    }
  }

  /// The authenticated answer to probe [probeId] came from [deviceId]:
  /// the entry it was sent to is real. False for an unknown probe or
  /// another sender.
  bool onProbeReply(
    String probeId,
    String deviceId, {
    LinkPorts? replyPorts,
    Object? groupProof,
  }) {
    if (_disposed) return false;
    _expirePending();
    final pending = _pending[probeId];
    if (pending == null ||
        pending.entry.deviceId != deviceId ||
        pending.groupAuthority != groupProof) {
      return false;
    }
    final owner = _lifetime;
    _pending.remove(probeId);
    _drainWaiting();
    final dropped = <LinkEntry>[];
    final entry = table.confirmProbe(
      pending.entry,
      pending.relayPort,
      dropped: dropped,
      current: () =>
          _authorized(deviceId, groupProof, pending.contactAuthority) &&
          _enabled() &&
          !_disposed &&
          identical(owner, _lifetime) &&
          identical(_links[pending.link.index], pending.link),
    );
    if (entry == null) return false;
    if (_groupProofs[entry] != groupProof ||
        _contactProofs[entry] != pending.contactAuthority) {
      _routeGrants[entry] = Object();
    }
    _groupProofs[entry] = groupProof;
    _contactProofs[entry] = pending.contactAuthority;
    final elapsed = entry.confirmedAt!.difference(pending.at);
    _elapsed[entry] = elapsed > Duration.zero && elapsed < _probeLife
        ? elapsed
        : null;
    _groupFiles[entry] = null;
    _directCooldown[entry] = null;
    final oldPort = _linkProofs[entry]?.direct;
    _linkProofs[entry] = replyPorts;
    if (dropped.isNotEmpty) _retireRoutes(dropped);
    if (_disposed || !identical(owner, _lifetime)) return false;
    if (oldPort != null && replyPorts != null && replyPorts.direct == null) {
      onFilePortWithdrawn?.call(entry, oldPort);
      if (_disposed || !identical(owner, _lifetime)) return false;
    }
    onConfirmed?.call(entry);
    if (_disposed || !identical(owner, _lifetime)) return false;
    revision.value++;
    return true;
  }

  /// Relay routes to [deviceId] over confirmed links (never unconfirmed).
  List<PeerEndpoint> candidateRoutes(String deviceId) {
    if (_disposed || !_enabled() || table.isEmpty) return const [];
    final routes = table.candidateRoutes(deviceId);
    if (routes.isEmpty) return routes;
    final contact = _isKnownDevice(deviceId);
    final proof = contact ? null : groupAuthority?.call(deviceId);
    final grant = contact ? contactAuthority?.call(deviceId) : null;
    if ((!contact && proof == null) ||
        (contact && contactAuthority != null && grant == null)) {
      return const [];
    }
    final now = contact ? null : _now();
    routes.removeWhere((route) {
      final entry = table.confirmedAddress(deviceId, route.host);
      if (entry == null ||
          _groupProofs[entry] != proof ||
          _contactProofs[entry] != grant ||
          (now != null && !_proofUse(entry, now, active: true).route)) {
        return true;
      }
      _routes[route] = (
        owner: _lifetime,
        entry: entry,
        grant: _routeGrants[entry] ??= Object(),
      );
      return false;
    });
    return routes;
  }

  /// Check the exact route object at handoff. A new cable at the same
  /// address must not inherit a pending store. Ordinary LAN routes, probes
  /// and their replies are owned by their own validation paths.
  static bool routeCurrent(
    CableLinks? links,
    PeerEndpoint route,
    String deviceId,
  ) {
    final proof = _routes[route];
    if (proof == null) return true;
    final entry = proof.entry;
    return links != null &&
        identical(proof.owner, links._lifetime) &&
        !links._disposed &&
        links._enabled() &&
        entry.deviceId == deviceId &&
        entry.relayPort == route.port &&
        identical(links.table.confirmedAddress(deviceId, route.host), entry) &&
        identical(links._routeGrants[entry], proof.grant) &&
        links._current(entry) &&
        (!links.isGroupEntry(entry) ||
            links._proofUse(entry, links._now(), active: true).route);
  }

  /// Where to answer a cable probe: every entry held for [deviceId].
  List<PeerEndpoint> replyRoutes(String deviceId) =>
      _disposed || !_enabled() || !_eligible(deviceId)
      ? const []
      : table.replyRoutes(deviceId);

  /// Confirmed hosts with a sign of life in the last 10 minutes: a beacon, a
  /// delivery over them, or [healthyAt] (when the route last answered a
  /// health check).
  List<FreshHost> freshHostsFor(
    String deviceId, {
    DateTime? Function(PeerEndpoint route)? healthyAt,
  }) {
    if (_disposed || !_enabled() || table.isEmpty) return const [];
    final now = _now();
    final fresh = <FreshHost>[];
    for (final entry in table.confirmedFor(deviceId)) {
      if (!_current(entry)) continue;
      var at = entry.seenAt;
      final healthy = healthyAt?.call(entry.route);
      // Discard a clock-skewed health check before comparing evidence.
      // It cannot refresh a stale cable or hide a valid authenticated reply.
      if (healthy != null && !healthy.isAfter(now) && healthy.isAfter(at)) {
        at = healthy;
      }
      final plan = _proofUse(entry, now, seen: at, active: true);
      if (plan.host) {
        // A separate cable may have proved a different Iroh port more
        // recently. Keep this address paired with its own reply.
        fresh.add(
          FreshHost(
            entry.address,
            at,
            iroh4: plan.port ? _linkProofs[entry]?.iroh4 : null,
            iroh6: plan.port ? _linkProofs[entry]?.iroh6 : null,
          ),
        );
      }
    }
    return fresh;
  }

  void touch(String deviceId, String address) => table.touch(deviceId, address);

  final Map<String, int> _failures = {};
  final Map<int, DateTime> _evictedPingAt = {};

  /// Eviction, reassigned leases and bounded table replacement retire the
  /// old file endpoint and outstanding reprobes just as an unplug does.
  void _retireRoutes(List<LinkEntry> removed) {
    for (final entry in removed) {
      _failures.remove('${entry.address}:${entry.relayPort}');
    }
    _retireProbes((probe) => removed.contains(probe.entry));
    _waiting.removeWhere((row) => removed.contains(row.entry));
    _drainWaiting();
    onDropped?.call(removed);
  }

  /// How a delivery or health check over [route] went. A confirmed entry
  /// whose route fails three times in a row is dropped (a beacon or a new
  /// ping brings it back) and its link is pinged again, at most every 30 s.
  void noteRouteOutcome(PeerEndpoint route, bool ok) {
    // Every route outcome of the app comes through here: most have no link.
    if (_disposed || route.kind != PeerRouteKind.lan || table.isEmpty) return;
    final entries = [
      for (final entry in table.all)
        if (entry.confirmed &&
            entry.address == route.host &&
            entry.relayPort == route.port)
          entry,
    ];
    if (entries.isEmpty) return;
    final key = '${route.host}:${route.port}';
    final previous = _failures[key] ?? 0;
    if (ok && previous == 0) return;
    final count = CablePolicy.outcome(previous, ok, -1);
    if (count == 0) {
      _failures.remove(key);
      return;
    }
    if (count < 3) {
      _failures[key] = count;
      return;
    }
    _failures.remove(key);
    final removed = <LinkEntry>[];
    for (final entry in entries) {
      final gone = table.evict(entry.deviceId, entry.address);
      if (gone != null) removed.add(gone);
    }
    if (removed.isEmpty) return;
    _retireRoutes(removed);
    if (_disposed || !_enabled()) return;
    final now = _now();
    for (final ifIndex in removed.map((entry) => entry.ifIndex).toSet()) {
      final link = _links[ifIndex];
      final last = _evictedPingAt[ifIndex];
      if (link == null || !link.pingable) continue;
      final sincePing = last == null ? -1 : now.difference(last).inMicroseconds;
      if (CablePolicy.outcome(previous, false, sincePing) != 4) continue;
      _evictedPingAt[ifIndex] = now;
      ipv6?.ping(link);
      unawaited(_ping(link));
    }
    revision.value++;
  }

  /// Hints for one Iroh dial to [deviceId]: [stored] are the direct hints
  /// the contact record holds, [lanHints] its LAN routes, and [healthOf]
  /// when a route last answered. See [IrohHintBook.hintsFor].
  List<String> irohHints({
    required String deviceId,
    required List<PeerEndpoint> stored,
    required List<PeerEndpoint> lanHints,
    required PeerRouteHealth? Function(PeerEndpoint route) healthOf,
  }) {
    final now = _now();
    final fresh = <FreshHost>[
      ...freshHostsFor(
        deviceId,
        healthyAt: (route) {
          final health = healthOf(route);
          return health != null && health.available ? health.checkedAt : null;
        },
      ),
    ];
    final proved = {for (final host in fresh) host.host};
    for (final route in lanHints) {
      if (proved.contains(route.host)) continue;
      final health = healthOf(route);
      if (health == null ||
          !health.available ||
          health.checkedAt.isAfter(now) ||
          now.difference(health.checkedAt) > _freshFor) {
        continue;
      }
      fresh.add(FreshHost(route.host, health.checkedAt));
    }
    return hints.hintsFor(
      deviceId: deviceId,
      storedDirect: stored,
      fresh: fresh,
    );
  }

  /// The ports a contact told us in an encrypted route update.
  void notePorts(String deviceId, Object? json) {
    if (_disposed || !_enabled() || !_isKnownDevice(deviceId)) return;
    final ports = LinkPorts.tryParse(json);
    if (ports != null) hints.notePorts(deviceId, ports);
  }

  void forgetDevice(String deviceId) {
    if (_disposed) return;
    final removed = table.forgetDevice(deviceId);
    hints.forgetDevice(deviceId);
    _retireProbes((probe) => probe.entry.deviceId == deviceId);
    _waiting.removeWhere((row) => row.entry.deviceId == deviceId);
    _probedAt.removeWhere((key, _) => key.$2 == deviceId);
    for (final entry in removed) {
      _failures.remove('${entry.address}:${entry.relayPort}');
    }
    _drainWaiting();
    if (removed.isEmpty) return;
    onDropped?.call(removed);
    if (!_disposed) revision.value++;
  }

  void _clear() {
    _lifetime = Object();
    _listing?.cancel();
    _listing = null;
    _listed = false;
    _listingChanged = false;
    _networkNotified = null;
    ipv6?.clear();
    _links = {};
    for (final turn in _binding.values) {
      turn.cancel();
    }
    _binding.clear();
    _cancelDrainTimer();
    for (final index in _openPings.keys.toList()) {
      _closePing(index);
    }
    table.clear();
    hints.clear();
    _retireProbes((_) => true);
    _waiting.clear();
    _probedAt.clear();
    _failures.clear();
    _evictedPingAt.clear();
    _pingedAddresses.clear();
    _lastPingNowAt = null;
    _lastRelistAt = null;
  }

  /// Forgets everything learned (a vault reset), and keeps working.
  void reset() {
    if (_disposed) return;
    watcher.cancelPending();
    // A settings change may have *just* withdrawn consent. The filtered
    // live view would hide precisely the file endpoints we must retire.
    final removed = [
      for (final entry in table.all)
        if (entry.confirmed) entry,
    ];
    _clear();
    if (removed.isNotEmpty) onDropped?.call(removed);
    if (!_disposed) revision.value++;
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    watcher.dispose();
    _clear();
    revision.dispose();
  }
}
