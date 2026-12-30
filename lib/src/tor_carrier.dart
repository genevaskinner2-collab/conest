import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'carrier.dart';
import 'native_queue.dart';
import 'transport_models.dart';

/// Version byte at the start of each frame Conest sends between onion
/// services.
const int _frameVersion = 1;

/// Length of a v3 onion host, `<56 base32>.onion`.
const int _onionHostLength = 62;

/// Over Tor, envelopes up to 4 MiB in frames just under the native 1 MiB
/// stream frame limit.
const CarrierFraming torFraming = CarrierFraming(
  maxSealedBytes: 4 * 1024 * 1024,
  chunkBytes: 1024 * 1024 - 128,
);

/// A v3 onion host, `<56 base32 characters>.onion`.
bool isValidTorAddress(String address) =>
    RegExp(r'^[a-z2-7]{56}\.onion$').hasMatch(address);

/// Pluggable transports the bundled client (lyrebird) provides.
const Set<String> supportedBridgeTransports = {
  'obfs4',
  'webtunnel',
  'snowflake',
  'meek_lite',
};

/// A bridge line as Tor takes it (without a leading "Bridge"), or null when
/// it cannot be one. Bridges from bridges.torproject.org start with their
/// type ("obfs4 192.0.2.1:443 FINGERPRINT cert=… iat-mode=0"); plain ones
/// with their address and fingerprint.
String? normalizeBridgeLine(String line) {
  var parts = line.trim().split(RegExp(r'\s+'));
  if (parts.isNotEmpty && parts.first.toLowerCase() == 'bridge') {
    parts = parts.sublist(1);
  }
  if (parts.length < 2) return null;
  final plain = _isBridgeAddress(parts.first);
  if (plain) {
    // Tor needs the relay fingerprint of a plain bridge.
    if (!RegExp(r'^\$?[0-9A-Fa-f]{40}$').hasMatch(parts[1])) return null;
  } else {
    final transport = parts.first.toLowerCase();
    if (!supportedBridgeTransports.contains(transport) ||
        !_isBridgeAddress(parts[1])) {
      return null;
    }
    parts = [transport, ...parts.skip(1)];
  }
  final normalized = parts.join(' ');
  if (normalized.length > 2048 ||
      !RegExp(r'^[\x21-\x7e ]+$').hasMatch(normalized)) {
    return null;
  }
  return normalized;
}

/// `192.0.2.1:443` or `[2001:db8::1]:443`.
bool _isBridgeAddress(String value) => RegExp(
  r'^(?:\d{1,3}(?:\.\d{1,3}){3}|\[[0-9A-Fa-f:.]+\]):\d{1,5}$',
).hasMatch(value);

/// Whether a bridge needs a pluggable transport: plain bridges start with
/// their address, others with the transport's name.
bool bridgeNeedsTransport(String line) => !RegExp(r'^[0-9\[]').hasMatch(line);

/// The pluggable transport client (lyrebird) bundled with the app, if this
/// build ships it: next to the executable on desktop, and among the native
/// libraries ([androidLibraryDirectory]) on Android, where only those may
/// run.
String? bundledPluggableTransportPath({String? androidLibraryDirectory}) {
  final String path;
  if (Platform.isAndroid) {
    if (androidLibraryDirectory == null) return null;
    path = p.join(androidLibraryDirectory, 'liblyrebird.so');
  } else if (Platform.isLinux || Platform.isWindows || Platform.isMacOS) {
    path = p.join(
      p.dirname(Platform.resolvedExecutable),
      Platform.isWindows ? 'lyrebird.exe' : 'lyrebird',
    );
  } else {
    return null;
  }
  return File(path).existsSync() ? path : null;
}

/// The saved Tor carrier: bridges to reach Tor where it is blocked, and
/// the onion address once known.
class TorCarrierConfig {
  const TorCarrierConfig({
    this.bridges = const [],
    this.pluggableTransports = false,
    this.address,
  });

  /// Bridge lines, as Tor Browser shows them (with or without "Bridge").
  final List<String> bridges;

  /// Use the bundled pluggable transports (obfs4, webtunnel, snowflake)
  /// for bridges that need them.
  final bool pluggableTransports;

  /// This device's onion address; its keys stay in the Tor state directory.
  final String? address;

  TorCarrierConfig copyWith({String? address}) => TorCarrierConfig(
    bridges: bridges,
    pluggableTransports: pluggableTransports,
    address: address ?? this.address,
  );

  Map<String, Object?> toJson() => {
    'bridges': bridges,
    if (pluggableTransports) 'pluggableTransports': true,
    'address': ?address,
  };

  static TorCarrierConfig? fromJson(Object? json) {
    if (json is! Map<String, dynamic>) return null;
    final bridges = json['bridges'];
    return TorCarrierConfig(
      bridges: [
        if (bridges is List)
          for (final line in bridges)
            if (line is String && line.trim().isNotEmpty) line.trim(),
      ],
      pluggableTransports: json['pluggableTransports'] == true,
      address: switch (json['address']) {
        final String address when isValidTorAddress(address) => address,
        _ => null,
      },
    );
  }
}

/// What the carrier needs from Tor; the native Arti module implements it.
abstract interface class TorApi {
  /// Bootstraps Tor and launches this device's onion service; returns its
  /// host. The service's keys persist in [stateDirectory].
  Future<String> start({
    required String stateDirectory,
    required String cacheDirectory,
    required List<String> bridges,
    String? transportPath,
  });

  Future<void> send(String onion, Uint8List frame);
  Future<void> stop();

  /// Opens (or returns) a local HTTP CONNECT proxy into Tor, on 127.0.0.1,
  /// answering only [user] and [password]; returns its port. For this
  /// app's own web requests (link previews), so sites see a Tor exit.
  Future<int> openWebProxy(String user, String password);

  /// `frame` events (base64 `data`) and `bootstrap` progress.
  Stream<Map<String, dynamic>> get events;
}

/// Tor through Arti in `conest_native` (`native/conest_native/src/tor.rs`).
class NativeTorApi implements TorApi {
  NativeTorApi._(this._queue);

  static NativeTorApi? tryCreate() {
    final queue = NativeCommandQueue.tryOpen('tor');
    return queue == null ? null : NativeTorApi._(queue);
  }

  final NativeCommandQueue _queue;

  @override
  Stream<Map<String, dynamic>> get events => _queue.events;

  @override
  Future<String> start({
    required String stateDirectory,
    required String cacheDirectory,
    required List<String> bridges,
    String? transportPath,
  }) async {
    final value = await _queue.request(
      'start',
      {
        'stateDir': stateDirectory,
        'cacheDir': cacheDirectory,
        'bridges': bridges,
        'transportPath': ?transportPath,
        'nickname': 'conest',
      },
      // A first bootstrap through bridges can take minutes.
      const Duration(minutes: 5),
    );
    final address = value is Map ? value['address'] : null;
    if (address is! String) {
      throw const NativeQueueException('No onion address.');
    }
    return address;
  }

  @override
  Future<void> send(String onion, Uint8List frame) => _queue.request('send', {
    'onion': onion,
    'data': base64Encode(frame),
  }, const Duration(minutes: 3));

  @override
  Future<void> stop() => _queue.request('stop');

  @override
  Future<int> openWebProxy(String user, String password) async {
    final value = await _queue.request('proxy', {
      'user': user,
      'password': password,
    }, const Duration(seconds: 20));
    final port = value is Map ? value['port'] : null;
    if (port is! int || port <= 0 || port > 65535) {
      throw const NativeQueueException('No proxy port.');
    }
    return port;
  }
}

/// Where this app's own web requests enter Tor (see [TorApi.openWebProxy]).
typedef TorWebProxy = ({int port, String user, String password});

enum TorCarrierState { stopped, connecting, connected, failed }

/// The Tor side of the carrier: this device's onion service receives
/// frames, and frames to a contact go to its onion service. Onion services
/// hide both ends' network locations from each other and from the network.
class TorCarrierChannel implements ManagedCarrierChannel {
  TorCarrierChannel({
    required this.config,
    required TorApi api,
    required this.stateDirectory,
    required this.cacheDirectory,
    required this.onFrame,
    this.transportPath,
    this.onStatusChanged,
    this.onAddress,
    String? knownAddress,
  }) : _api = api,
       _address = knownAddress;

  final TorCarrierConfig config;
  final TorApi _api;
  final String stateDirectory;
  final String cacheDirectory;
  final String? transportPath;

  /// A frame from the onion service [sender].
  final void Function(String sender, Uint8List frame) onFrame;
  final void Function()? onStatusChanged;

  /// The onion address became known or changed.
  final void Function(String address)? onAddress;

  String? _address;
  TorCarrierState _state = TorCarrierState.stopped;
  String? _lastError;
  double _progress = 0;
  bool _started = false;
  int _generation = 0;
  StreamSubscription<Map<String, dynamic>>? _events;
  Future<void> _closing = Future<void>.value();
  Completer<TorWebProxy?>? _openingWebProxy;
  ({String user, String password})? _proxyCredentials;
  ({Timer timer, Completer<void> done})? _retryWait;

  TorCarrierState get state => _state;
  String? get lastError => _lastError;

  /// Bootstrap progress, 0 to 1.
  double get progress => _progress;

  /// Tor's own words on the bootstrap (what it waits for, what blocks it).
  String? get progressDetail => _detail;
  String? _detail;

  @override
  String? get localAddress => _address;

  @override
  String get routeLabel => config.bridges.isEmpty ? 'Tor' : 'Tor bridges';

  @override
  void start() {
    if (_started) return;
    _started = true;
    final generation = ++_generation;
    _progress = 0;
    _detail = null;
    _setState(TorCarrierState.connecting);
    if (_started && generation == _generation) unawaited(_run(generation));
  }

  TorWebProxy? _webProxy;

  /// The local entrance into Tor for this app's own web requests, once Tor
  /// is connected (null before); its credentials are made here, at random.
  Future<TorWebProxy?> webProxy() async {
    if (!_started || _state != TorCarrierState.connected) return null;
    final known = _webProxy;
    if (known != null) return known;
    final pending = _openingWebProxy;
    if (pending != null) return pending.future;
    final opening = _openingWebProxy = Completer<TorWebProxy?>();
    unawaited(_openWebProxy(opening, _generation));
    return opening.future;
  }

  Future<void> _openWebProxy(
    Completer<TorWebProxy?> opening,
    int generation,
  ) async {
    bool current() =>
        _started &&
        _state == TorCarrierState.connected &&
        generation == _generation;
    try {
      final random = Random.secure();
      String secret() => List.generate(
        24,
        (_) => 'abcdefghijklmnopqrstuvwxyz0123456789'[random.nextInt(36)],
      ).join();
      // A timed-out native command may still have installed its listener.
      // Retry the same session binding rather than inventing new credentials.
      final credentials = _proxyCredentials ??= (
        user: secret(),
        password: secret(),
      );
      final user = credentials.user;
      final password = credentials.password;
      final port = await _api.openWebProxy(user, password);
      if (!current()) {
        opening.complete(null);
        return;
      }
      if (port < 1 || port > 65535) throw StateError('Tor proxy unavailable.');
      final proxy = _webProxy = (port: port, user: user, password: password);
      opening.complete(proxy);
    } catch (error, stack) {
      if (current()) {
        opening.completeError(error, stack);
      } else {
        opening.complete(null);
      }
    } finally {
      if (identical(_openingWebProxy, opening)) _openingWebProxy = null;
    }
  }

  @override
  Future<void> stop() {
    _started = false;
    final generation = ++_generation;
    _webProxy = null;
    _openingWebProxy = null;
    _proxyCredentials = null;
    final retry = _retryWait;
    _retryWait = null;
    retry?.timer.cancel();
    if (retry != null && !retry.done.isCompleted) retry.done.complete();
    final events = _events;
    _events = null;
    // Dispatch stop immediately so Rust can cancel a pending bootstrap.
    // A replacement start waits for all prior shutdowns to release resources.
    final stopped = Future<void>.sync(_api.stop).catchError((Object _) {});
    final closing =
        Future.wait<void>([
          _closing,
          stopped,
          if (events != null) events.cancel().catchError((Object _) {}),
        ]).then<void>((_) {
          if (!_started && generation == _generation) {
            _setState(TorCarrierState.stopped);
          }
        });
    _closing = closing;
    return closing;
  }

  @override
  Future<void> sendFrame(String address, Uint8List frame) async {
    final me = _address;
    if (!_started || _state != TorCarrierState.connected || me == null) {
      throw StateError('Tor is not connected.');
    }
    if (!isValidTorAddress(address)) {
      throw ArgumentError('Not an onion address.');
    }
    final generation = _generation;
    await _api.send(
      address,
      Uint8List.fromList([_frameVersion, ...ascii.encode(me), ...frame]),
    );
    if (!_started ||
        generation != _generation ||
        _state != TorCarrierState.connected) {
      throw StateError('Tor session changed.');
    }
  }

  Future<void> _run(int generation) async {
    bool current() => _started && generation == _generation;
    var backoff = const Duration(seconds: 5);
    await _closing;
    if (!current()) return;
    _events ??= _api.events.listen((event) {
      if (current()) _event(event);
    });
    while (current()) {
      try {
        _setState(TorCarrierState.connecting);
        if (!current()) return;
        final address = await _api.start(
          stateDirectory: stateDirectory,
          cacheDirectory: cacheDirectory,
          bridges: config.bridges,
          transportPath: config.pluggableTransports ? transportPath : null,
        );
        if (!current()) return;
        if (address != _address) {
          _address = address;
          onAddress?.call(address);
        }
        if (!current()) return;
        _lastError = null;
        _setState(TorCarrierState.connected);
        return;
      } catch (error) {
        if (!current()) return;
        _lastError = '$error';
        _setState(TorCarrierState.failed);
        if (!current()) return;
        final done = Completer<void>();
        final timer = Timer(backoff, done.complete);
        _retryWait = (timer: timer, done: done);
        await done.future;
        if (identical(_retryWait?.done, done)) _retryWait = null;
        backoff = backoff * 2 > const Duration(minutes: 5)
            ? const Duration(minutes: 5)
            : backoff * 2;
      }
    }
  }

  void _event(Map<String, dynamic> event) {
    switch (event['type']) {
      case 'bootstrap':
        final fraction = event['fraction'];
        final detail = event['detail'];
        if (fraction is num) {
          _progress = fraction.toDouble().clamp(0, 1);
          if (detail is String && detail.isNotEmpty) {
            _detail = detail.length > 300 ? detail.substring(0, 300) : detail;
          }
          onStatusChanged?.call();
        }
      case 'frame':
        final data = event['data'];
        if (data is! String) return;
        final Uint8List bytes;
        try {
          bytes = base64Decode(data);
        } on FormatException {
          return;
        }
        if (bytes.length <= 1 + _onionHostLength || bytes[0] != _frameVersion) {
          return;
        }
        final sender = ascii.decode(
          bytes.sublist(1, 1 + _onionHostLength),
          allowInvalid: true,
        );
        if (!isValidTorAddress(sender)) return;
        onFrame(sender, Uint8List.sublistView(bytes, 1 + _onionHostLength));
    }
  }

  void _setState(TorCarrierState state) {
    if (_state == state) return;
    _state = state;
    onStatusChanged?.call();
  }
}

/// A Tor carrier adapter: big envelopes are fine over Tor.
CarrierTransportAdapter createTorCarrierAdapter({
  required CarrierSealer sealer,
  DateTime Function()? now,
}) => CarrierTransportAdapter(
  kind: TransportKind.tor,
  sealer: sealer,
  framing: torFraming,
  path: TransportPathKind.direct,
  sendAttemptTimeout: const Duration(minutes: 3),
  isValidAddress: isValidTorAddress,
  now: now,
);
