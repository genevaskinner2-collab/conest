import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'link_interfaces.dart';

/// The relay accepts TCP only at the wired interface's own link-local
/// address. Discovery has a separate link-scoped group and no Internet path.
final class CableV6 {
  CableV6({
    required this.port,
    required this.enabled,
    required this.accept,
    required this.payload,
    required this.receive,
  });

  final int Function() port;
  final bool Function() enabled;
  final void Function(Socket) accept;
  final Future<Uint8List?> Function(bool reply) payload;
  final void Function(Datagram, int, bool Function()) receive;
  static const _discoveryPort = 7669;
  static final _group = InternetAddress('ff12::c0:7668');
  final _bound = <int, _SocketPair>{};
  final _opening = <int, _PendingBind>{};
  RawDatagramSocket? _discovery;
  Future<RawDatagramSocket?>? _binding;
  Object _lifetime = Object();

  void reconcile(Iterable<LinkInterface> links) {
    final wanted = <int, LinkInterface>{
      if (enabled() && port() > 0)
        for (final link in links)
          if (link.cableV6 && link.adapter != null) link.index: link,
    };
    if (wanted.isEmpty) {
      clear();
      return;
    }
    for (final item in _bound.values.toList()) {
      if (!identical(wanted[item.link.index], item.link) ||
          item.server.port != port()) {
        _drop(item);
      }
    }
    for (final index in _opening.keys.toList()) {
      final pending = _opening[index]!;
      if (!identical(pending.link, wanted[index]) || pending.port != port()) {
        _opening.remove(index);
      }
    }
    for (final link in wanted.values) {
      if (_bound.containsKey(link.index) || _opening.containsKey(link.index)) {
        continue;
      }
      final binding = _PendingBind(link, port());
      _opening[link.index] = binding;
      unawaited(_open(binding));
    }
  }

  bool _active(_SocketPair pair) =>
      enabled() &&
      identical(_bound[pair.link.index], pair) &&
      pair.server.port == port();

  Future<RawDatagramSocket?> _listen(Object lifetime) async {
    final listener = await RawDatagramSocket.bind(
      InternetAddress.anyIPv6,
      _discoveryPort,
    );
    if (!identical(lifetime, _lifetime) || !enabled()) {
      listener.close();
      return null;
    }
    _discovery = listener;
    listener.multicastHops = 1;
    listener.multicastLoopback = false;
    listener.listen(
      (event) {
        if (event != RawSocketEvent.read || !identical(listener, _discovery)) {
          return;
        }
        for (var budget = 32; budget > 0; budget--) {
          final packet = listener.receive();
          if (packet == null) return;
          if (packet.port != _discoveryPort ||
              !packet.address.isLinkLocal ||
              packet.address.type != InternetAddressType.IPv6 ||
              packet.data.isEmpty ||
              packet.data.length > 4096 ||
              packet.data.first == 0x7b) {
            continue;
          }
          // Never guess a zone from a payload or from the only active link.
          final text = packet.address.address;
          final cut = text.lastIndexOf('%');
          if (cut < 1) continue;
          final zone = text.substring(cut + 1);
          final id = int.tryParse(zone);
          final pair = id == null
              ? _bound.values.where((p) => p.link.name == zone).firstOrNull
              : _bound[id];
          if (pair == null || !_active(pair)) continue;
          final host = localCableV6(text, pair.link.index, pair.link.name);
          if (host == null || pair.link.v6.contains(host)) continue;
          receive(
            Datagram(packet.data, InternetAddress(host), packet.port),
            pair.link.index,
            () => _active(pair),
          );
        }
      },
      onError: (Object _) {},
      onDone: () {
        if (identical(_discovery, listener)) clear();
      },
    );
    return listener;
  }

  Future<void> _open(_PendingBind binding) async {
    final link = binding.link;
    final lifetime = _lifetime;
    final relayPort = binding.port;
    bool current() =>
        identical(lifetime, _lifetime) &&
        identical(_opening[link.index], binding) &&
        enabled() &&
        port() == relayPort;
    ServerSocket? pending;
    try {
      final discovery = _discovery ?? await (_binding ??= _listen(lifetime));
      if (discovery == null || !current()) return;
      final server = await ServerSocket.bind(
        InternetAddress(link.v6.first),
        relayPort,
        v6Only: true,
      );
      pending = server;
      if (!current()) return;
      discovery.joinMulticast(_group, link.adapter);
      final pair = _SocketPair(link, server);
      _bound[link.index] = pair;
      server.listen(
        (socket) {
          if (!_active(pair) ||
              !socket.remoteAddress.isLinkLocal ||
              socket.remoteAddress.type != InternetAddressType.IPv6) {
            socket.destroy();
            return;
          }
          accept(socket);
        },
        onError: (Object _) {},
        onDone: () => _drop(pair),
      );
      pending = null;
      await _send(pair);
    } on Object {
      // A family unsupported by the OS must not interrupt IPv4.
    } finally {
      if (pending != null) await pending.close();
      if (identical(_opening[link.index], binding) &&
          identical(_lifetime, lifetime)) {
        _opening.remove(link.index);
      }
      if (identical(lifetime, _lifetime) && _opening.isEmpty) {
        _binding = null;
        if (_bound.isEmpty) clear();
      }
    }
  }

  void ping(LinkInterface link) {
    final pair = _bound[link.index];
    if (pair != null && identical(link, pair.link)) unawaited(_send(pair));
  }

  void reply(int index, InternetAddress target) {
    final pair = _bound[index];
    if (pair == null ||
        !target.address.endsWith('%$index') ||
        !target.isLinkLocal ||
        target.type != InternetAddressType.IPv6) {
      return;
    }
    unawaited(_send(pair, reply: target));
  }

  Future<void> _send(_SocketPair pair, {InternetAddress? reply}) async {
    final socket = _discovery;
    if (socket == null || !_active(pair)) return;
    try {
      final bytes = await payload(reply != null);
      if (bytes == null || !identical(socket, _discovery) || !_active(pair)) {
        return;
      }
      // The numeric IPv6 zone selects the sending interface.
      final destination =
          reply ?? InternetAddress('${_group.address}%${pair.link.index}');
      socket.send(bytes, destination, _discoveryPort);
    } on Object {
      // Discovery is best effort. A later link event can restore the path.
    }
  }

  void _drop(_SocketPair pair) {
    if (!identical(_bound[pair.link.index], pair)) return;
    _bound.remove(pair.link.index);
    try {
      _discovery?.leaveMulticast(_group, pair.link.adapter);
    } on Object {
      // Removal can race disappearance of the interface.
    }
    unawaited(pair.server.close());
  }

  void clear() {
    _lifetime = Object();
    _binding = null;
    _opening.clear();
    for (final pair in _bound.values.toList()) {
      _drop(pair);
    }
    final socket = _discovery;
    _discovery = null;
    socket?.close();
  }
}

final class _PendingBind {
  _PendingBind(this.link, this.port);
  final LinkInterface link;
  final int port;
}

final class _SocketPair {
  _SocketPair(this.link, this.server);
  final LinkInterface link;
  final ServerSocket server;
}
