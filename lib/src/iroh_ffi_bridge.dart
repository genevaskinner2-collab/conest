import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import 'adaptive_poll.dart';
import 'iroh_transport.dart';

typedef _StartNative =
    Uint64 Function(Pointer<Uint8>, UintPtr, Bool, Pointer<Utf8>);
typedef _StartDart = int Function(Pointer<Uint8>, int, bool, Pointer<Utf8>);
typedef _StatusNative = Pointer<Utf8> Function(Uint64);
typedef _StatusDart = Pointer<Utf8> Function(int);
typedef _SendNative =
    Pointer<Utf8> Function(
      Uint64,
      Pointer<Utf8>,
      Pointer<Utf8>,
      Pointer<Uint8>,
      UintPtr,
      Bool,
    );
typedef _SendDart =
    Pointer<Utf8> Function(
      int,
      Pointer<Utf8>,
      Pointer<Utf8>,
      Pointer<Uint8>,
      int,
      bool,
    );
typedef _SendDatagramNative =
    Pointer<Utf8> Function(
      Uint64,
      Pointer<Utf8>,
      Pointer<Uint8>,
      UintPtr,
      Bool,
    );
typedef _SendDatagramDart =
    Pointer<Utf8> Function(int, Pointer<Utf8>, Pointer<Uint8>, int, bool);
typedef _NextNative = Pointer<Utf8> Function(Uint64);
typedef _NextDart = Pointer<Utf8> Function(int);

_SendDatagramDart? _optionalDatagramSender(DynamicLibrary library) {
  try {
    return library.lookupFunction<_SendDatagramNative, _SendDatagramDart>(
      'conest_iroh_send_datagram',
    );
  } catch (_) {
    return null;
  }
}

_NextDart? _optionalDatagramReader(DynamicLibrary library) {
  try {
    return library.lookupFunction<_NextNative, _NextDart>(
      'conest_iroh_next_datagram',
    );
  } catch (_) {
    return null;
  }
}

typedef _CloseNative = Void Function(Uint64);
typedef _CloseDart = void Function(int);
typedef _ErrorNative = Pointer<Utf8> Function();
typedef _ErrorDart = Pointer<Utf8> Function();
typedef _FreeNative = Void Function(Pointer<Utf8>);
typedef _FreeDart = void Function(Pointer<Utf8>);

class _NativeIrohBindings {
  _NativeIrohBindings(DynamicLibrary library)
    : start = library.lookupFunction<_StartNative, _StartDart>(
        'conest_iroh_start_v2',
      ),
      status = library.lookupFunction<_StatusNative, _StatusDart>(
        'conest_iroh_status',
      ),
      send = library.lookupFunction<_SendNative, _SendDart>(
        'conest_iroh_send_v3',
      ),
      next = library.lookupFunction<_NextNative, _NextDart>('conest_iroh_next'),
      close = library.lookupFunction<_CloseNative, _CloseDart>(
        'conest_iroh_close',
      ),
      lastError = library.lookupFunction<_ErrorNative, _ErrorDart>(
        'conest_last_error',
      ),
      freeString = library.lookupFunction<_FreeNative, _FreeDart>(
        'conest_string_free',
      ),
      sendDatagram = _optionalDatagramSender(library),
      nextDatagram = _optionalDatagramReader(library);

  final _StartDart start;
  final _StatusDart status;
  final _SendDart send;
  final _NextDart next;
  final _SendDatagramDart? sendDatagram;
  final _NextDart? nextDatagram;
  final _CloseDart close;
  final _ErrorDart lastError;
  final _FreeDart freeString;

  String takeString(Pointer<Utf8> pointer) {
    if (pointer == nullptr) throw StateError(takeLastError());
    try {
      return pointer.toDartString();
    } finally {
      freeString(pointer);
    }
  }

  String takeLastError() {
    final pointer = lastError();
    if (pointer == nullptr) return 'Unknown Conest native error.';
    try {
      final value = pointer.toDartString();
      return value.isEmpty ? 'Unknown Conest native error.' : value;
    } finally {
      freeString(pointer);
    }
  }
}

/// Loads the platform `conest_native` library and presents the narrow bridge
/// expected by [IrohTransportAdapter]. Network calls run off the Flutter UI
/// isolate; inbound delivery is a bounded non-blocking native queue.
class FfiNativeIrohBridge
    implements NativeIrohDatagramBridge, NativeIrohNetworkAware, IrohPollHold {
  FfiNativeIrohBridge._(this._libraryPath);

  // Matches the direct attachment range window: enough parallel QUIC streams
  // to cover latency without keeping eight Dart isolate heaps alive on mobile.
  static const int _sendWorkerCount = 4;

  // A native send that exceeds this bound can otherwise pin one worker until
  // the platform socket timeout. The caller retries the immutable envelope or
  // attachment range, so replacing the worker is safe and bounded.
  static const Duration _sendWorkerTimeout = Duration(seconds: 20);

  // Voice datagrams get their own worker after the reliable send workers so a
  // frame never queues behind an attachment range, and replacing a stalled
  // media worker cannot drop reliable sends. The final worker stays reserved
  // for inbound polling.
  static const int _mediaWorkerIndex = _sendWorkerCount;
  static const Duration _datagramSendTimeout = Duration(milliseconds: 150);

  final String _libraryPath;
  var _inbound = StreamController<IrohBridgeInbound>.broadcast();
  var _datagrams = StreamController<IrohBridgeDatagram>.broadcast();
  int? _handle;
  Completer<void>? _opening;
  Future<void>? _closing;
  Timer? _poller;
  ReceivePort? _pollReply;

  /// Polling is quick while traffic moves and slow when idle.
  final AdaptivePoll _pollCadence = AdaptivePoll();
  final List<Isolate> _sendWorkerIsolates = <Isolate>[];
  final List<SendPort> _sendWorkerPorts = <SendPort>[];
  bool _mediaWorkerBusy = false;
  int _nextSendWorker = 0;

  static FfiNativeIrohBridge? tryCreate() {
    for (final candidate in _candidateLibraryPaths()) {
      try {
        final library = DynamicLibrary.open(candidate);
        _NativeIrohBindings(library);
        return FfiNativeIrohBridge._(candidate);
      } catch (_) {
        // Try the next bundle/loader location. Missing native transport must
        // leave the existing Conest relay fallback operational.
      }
    }
    return null;
  }

  @override
  Stream<IrohBridgeInbound> get inbound => _inbound.stream;

  @override
  Stream<IrohBridgeDatagram> get datagrams => _datagrams.stream;

  @override
  Future<IrohBridgeStatus> start({
    required Uint8List secretKeySeed,
    required bool relayEnabled,
    required List<String> relayUrls,
  }) async {
    if (_opening != null || _closing != null || _handle != null) {
      throw StateError('Iroh bridge is already running.');
    }
    final opening = _opening = Completer<void>();
    try {
      return await _open(secretKeySeed, relayEnabled, relayUrls);
    } finally {
      _opening = null;
      opening.complete();
    }
  }

  Future<IrohBridgeStatus> _open(
    Uint8List secretKeySeed,
    bool relayEnabled,
    List<String> relayUrls,
  ) async {
    final libraryPath = _libraryPath;
    final started = await Isolate.run(
      () => _startNative(libraryPath, secretKeySeed, relayEnabled, relayUrls),
    );
    try {
      for (var index = 0; index < _sendWorkerCount + 2; index++) {
        if (_closing != null) throw StateError('Iroh bridge stopped.');
        final worker = await _spawnIrohSendWorker(libraryPath, index);
        _sendWorkerIsolates.add(worker.isolate);
        _sendWorkerPorts.add(worker.port);
      }
      if (_closing != null) throw StateError('Iroh bridge stopped.');
    } catch (_) {
      await _stopSendWorkers();
      await Isolate.run(() => _closeNative(libraryPath, started.handle));
      rethrow;
    }
    _handle = started.handle;
    _pollCadence.noteActivity();
    _scheduleNextPoll();
    return started.status;
  }

  @override
  Future<IrohBridgeReceipt> sendEnvelope({
    required String remoteEndpointId,
    required Uint8List bytes,
    required bool allowRelay,
    List<String> directAddresses = const <String>[],
  }) async {
    final handle = _handle;
    if (handle == null) throw StateError('Iroh bridge is not running.');
    if (_sendWorkerPorts.isEmpty) {
      throw StateError('Iroh send workers are not running.');
    }
    // A send usually brings an answer: poll quickly for a while.
    _noteActivity();
    final workerIndex = _nextSendWorker++ % _sendWorkerCount;
    final worker = _sendWorkerPorts[workerIndex];
    final addressHints = List<String>.of(directAddresses, growable: false);
    final reply = ReceivePort();
    try {
      worker.send(<Object?>[
        reply.sendPort,
        handle,
        remoteEndpointId,
        addressHints,
        TransferableTypedData.fromList(<Uint8List>[bytes]),
        allowRelay,
      ]);
      final response = await reply.first.timeout(_sendWorkerTimeout);
      if (response is! List<Object?> || response.isEmpty) {
        throw const FormatException('Iroh send worker returned bad data.');
      }
      if (response.first != true) {
        throw StateError(
          response.length > 1 ? response[1].toString() : 'Iroh send failed.',
        );
      }
      final value = (response[1] as Map<Object?, Object?>)
          .cast<String, dynamic>();
      return IrohBridgeReceipt(
        endpointId: value['endpoint_id'] as String,
        relayed: value['path'] == 'Relayed',
        accepted: value['accepted'] as bool? ?? false,
      );
    } on TimeoutException {
      await _replaceTimedOutSendWorker(workerIndex, worker);
      throw TimeoutException(
        'Iroh native send worker timed out.',
        _sendWorkerTimeout,
      );
    } finally {
      reply.close();
    }
  }

  @override
  Future<IrohBridgeReceipt> sendDatagram({
    required String remoteEndpointId,
    required Uint8List bytes,
    required bool allowRelay,
  }) async {
    final handle = _handle;
    if (handle == null) throw StateError('Iroh bridge is not running.');
    _noteActivity();
    if (bytes.isEmpty || bytes.length > 1200) {
      throw ArgumentError('Iroh media datagrams must be 1–1200 bytes.');
    }
    if (_sendWorkerPorts.isEmpty) {
      throw StateError('Iroh send workers are not running.');
    }
    if (_mediaWorkerBusy) {
      throw StateError('Voice datagram worker is busy; dropping this frame.');
    }
    _mediaWorkerBusy = true;
    const workerIndex = _mediaWorkerIndex;
    final worker = _sendWorkerPorts[workerIndex];
    final reply = ReceivePort();
    final response = reply.first;
    try {
      worker.send(<Object?>[
        reply.sendPort,
        handle,
        'sendDatagram',
        remoteEndpointId,
        TransferableTypedData.fromList(<Uint8List>[bytes]),
        allowRelay,
      ]);
      final result = await response.timeout(_datagramSendTimeout);
      if (result is! List<Object?> ||
          result.length < 2 ||
          result.first != true) {
        throw StateError(
          result is List<Object?> && result.length > 1
              ? result[1].toString()
              : 'Iroh voice datagram send failed.',
        );
      }
      final value = (result[1] as Map<Object?, Object?>)
          .cast<String, dynamic>();
      return IrohBridgeReceipt(
        endpointId: value['endpoint_id'] as String,
        relayed: value['path'] == 'Relayed',
        accepted: value['accepted'] as bool? ?? false,
      );
    } on TimeoutException {
      // Native datagram reconnects run in the background. Replace a media
      // worker that still exceeds the bounded send budget so it cannot hold
      // every following frame; only expired voice frames are queued on it.
      await _replaceTimedOutSendWorker(workerIndex, worker);
      throw TimeoutException(
        'Iroh native media worker did not release its expired frame.',
        _datagramSendTimeout,
      );
    } finally {
      if (_handle == handle) _mediaWorkerBusy = false;
      reply.close();
    }
  }

  Future<void> _replaceTimedOutSendWorker(
    int workerIndex,
    SendPort timedOutPort,
  ) async {
    if (workerIndex < 0 || workerIndex >= _sendWorkerPorts.length) return;
    if (!identical(_sendWorkerPorts[workerIndex], timedOutPort)) return;
    final oldIsolate = _sendWorkerIsolates[workerIndex];
    oldIsolate.kill(priority: Isolate.immediate);
    try {
      final replacement = await _spawnIrohSendWorker(_libraryPath, workerIndex);
      if (_handle == null ||
          workerIndex >= _sendWorkerPorts.length ||
          !identical(_sendWorkerPorts[workerIndex], timedOutPort)) {
        replacement.isolate.kill(priority: Isolate.immediate);
        return;
      }
      _sendWorkerIsolates[workerIndex] = replacement.isolate;
      _sendWorkerPorts[workerIndex] = replacement.port;
    } catch (_) {
      // Keep the dead slot visible. The next send fails quickly and the
      // bridge lifecycle remains authoritative if replacement is unavailable.
    }
  }

  /// Keeps polling quick (a call is on: media may arrive any moment).
  bool _holdActive = false;

  bool get holdActive => _holdActive;

  @override
  set holdActive(bool value) {
    _holdActive = value;
    if (value) _noteActivity();
  }

  void _noteActivity() {
    final idle = !_pollCadence.isActive;
    _pollCadence.noteActivity();
    // Wake a pending idle poll early once. Repeated sends must never
    // postpone an active poll, nor start another while a reply is pending.
    if (idle && _poller != null) _scheduleNextPoll();
  }

  void _scheduleNextPoll() {
    _poller?.cancel();
    final handle = _handle;
    if (handle == null) {
      _poller = null;
      return;
    }
    if (_holdActive) _pollCadence.noteActivity();
    _poller = Timer(_pollCadence.next, () async {
      _poller = null;
      await _pollInbound(handle);
      if (_handle == handle) _scheduleNextPoll();
    });
  }

  Future<List<List<Object?>>> _drain(int handle, {bool media = false}) async {
    final reply = _pollReply = ReceivePort();
    try {
      // The final worker decodes inbound traffic independently of a dial.
      _sendWorkerPorts.last.send(<Object?>[
        reply.sendPort,
        handle,
        if (media) 'datagrams',
      ]);
      final result =
          await reply.first.timeout(const Duration(seconds: 5))
              as List<Object?>;
      if (result[0] != true) throw StateError(result[1] as String);
      return result[1] as List<List<Object?>>;
    } finally {
      if (identical(_pollReply, reply)) _pollReply = null;
      reply.close();
    }
  }

  Future<void> _pollInbound(int handle) async {
    try {
      final messages = await _drain(handle);
      if (_handle != handle) return;
      if (messages.isNotEmpty) _pollCadence.noteActivity();
      for (final value in messages) {
        _inbound.add(
          IrohBridgeInbound(
            senderEndpointId: value[0] as String,
            bytes: (value[1] as TransferableTypedData)
                .materialize()
                .asUint8List(),
            relayed: value[2] as bool,
          ),
        );
      }
      if (!_pollCadence.isActive) return;
      final packets = await _drain(handle, media: true);
      if (_handle != handle) return;
      if (packets.isNotEmpty) _pollCadence.noteActivity();
      for (final value in packets) {
        _datagrams.add(
          IrohBridgeDatagram(
            senderEndpointId: value[0] as String,
            bytes: (value[1] as TransferableTypedData)
                .materialize()
                .asUint8List(),
            relayed: value[2] as bool,
          ),
        );
      }
    } catch (error, stackTrace) {
      if (_handle == handle) _inbound.addError(error, stackTrace);
    }
  }

  @override
  Future<void> networkChanged() async {
    final handle = _handle;
    if (handle == null) return;
    final libraryPath = _libraryPath;
    await Isolate.run(() => _networkChangeNative(libraryPath, handle));
  }

  @override
  Future<void> close() =>
      _closing ??= _close().whenComplete(() => _closing = null);

  Future<void> _close() async {
    final opening = _opening;
    if (opening != null) await opening.future;
    final handle = _handle;
    _handle = null;
    _mediaWorkerBusy = false;
    _holdActive = false;
    _poller?.cancel();
    _poller = null;
    _pollReply?.close();
    _pollReply = null;
    // A paused reader cannot hold the native endpoint open. Neither
    // stream may publish from a subsequent endpoint to an old listener.
    unawaited(_inbound.close());
    unawaited(_datagrams.close());
    _inbound = StreamController<IrohBridgeInbound>.broadcast();
    _datagrams = StreamController<IrohBridgeDatagram>.broadcast();
    await _stopSendWorkers();
    if (handle != null) {
      final libraryPath = _libraryPath;
      await Isolate.run(() => _closeNative(libraryPath, handle));
    }
  }

  Future<void> _stopSendWorkers() async {
    final workerPorts = List<SendPort>.of(_sendWorkerPorts);
    final workerIsolates = List<Isolate>.of(_sendWorkerIsolates);
    _sendWorkerPorts.clear();
    _sendWorkerIsolates.clear();
    _nextSendWorker = 0;
    await Future.wait(
      workerPorts.map((workerPort) async {
        final reply = ReceivePort();
        try {
          workerPort.send(<Object?>[reply.sendPort]);
          await reply.first.timeout(const Duration(seconds: 5));
        } catch (_) {
          // The endpoint close below remains authoritative. A worker that is
          // already gone has no native resources of its own to recover.
        } finally {
          reply.close();
        }
      }),
    );
    for (final workerIsolate in workerIsolates) {
      workerIsolate.kill(priority: Isolate.immediate);
    }
  }

  static Iterable<String> _candidateLibraryPaths() sync* {
    final override = Platform.environment['CONEST_NATIVE_LIBRARY'];
    if (override != null && override.trim().isNotEmpty) {
      yield override.trim();
    }
    final name = Platform.isWindows
        ? 'conest_native.dll'
        : Platform.isMacOS
        ? 'libconest_native.dylib'
        : 'libconest_native.so';
    if (Platform.isLinux || Platform.isWindows || Platform.isMacOS) {
      final executableDirectory = File(Platform.resolvedExecutable).parent.path;
      yield '$executableDirectory${Platform.pathSeparator}$name';
      yield '$executableDirectory${Platform.pathSeparator}lib${Platform.pathSeparator}$name';
    }
    yield name;
  }
}

Future<({Isolate isolate, SendPort port})> _spawnIrohSendWorker(
  String libraryPath,
  int workerIndex,
) => spawnIrohSendWorker(libraryPath, workerIndex);

/// Starts a send worker. A worker that never answers fails after [timeout]
/// (and is killed), so a respawn cannot hold the media queue forever.
@visibleForTesting
Future<({Isolate isolate, SendPort port})> spawnIrohSendWorker(
  String libraryPath,
  int workerIndex, {
  void Function(List<Object?>) entry = _irohSendWorkerMain,
  Duration timeout = const Duration(seconds: 5),
}) async {
  final ready = ReceivePort();
  final isolate = await Isolate.spawn<List<Object?>>(entry, <Object?>[
    libraryPath,
    ready.sendPort,
  ], debugName: 'conest-iroh-send-$workerIndex');
  try {
    final response = await ready.first.timeout(timeout);
    if (response is SendPort) return (isolate: isolate, port: response);
    isolate.kill(priority: Isolate.immediate);
    throw StateError('Unable to start Iroh send worker: $response');
  } on TimeoutException {
    isolate.kill(priority: Isolate.immediate);
    throw StateError('Iroh send worker did not start in time.');
  } finally {
    ready.close();
  }
}

void _irohSendWorkerMain(List<Object?> startup) {
  final libraryPath = startup[0] as String;
  final ready = startup[1] as SendPort;
  late final _NativeIrohBindings bindings;
  try {
    bindings = _NativeIrohBindings(DynamicLibrary.open(libraryPath));
  } catch (error) {
    ready.send(error.toString());
    return;
  }
  final requests = ReceivePort();
  ready.send(requests.sendPort);
  requests.listen((dynamic message) {
    if (message is! List<Object?> || message.isEmpty) return;
    final reply = message[0] as SendPort;
    if (message.length == 1) {
      reply.send(true);
      requests.close();
      return;
    }
    try {
      if (message.length == 2 ||
          (message.length == 3 && message[2] == 'datagrams')) {
        reply.send(<Object?>[
          true,
          message.length == 2
              ? _drainNativeInbound(bindings, message[1] as int)
              : _drainNativeDatagrams(bindings, message[1] as int),
        ]);
        return;
      }
      final bytes = (message[4] as TransferableTypedData)
          .materialize()
          .asUint8List();
      if (message.length >= 6 && message[2] == 'sendDatagram') {
        final value = _sendDatagramWithBindings(
          bindings,
          message[1] as int,
          message[3] as String,
          bytes,
          message[5] as bool,
        );
        reply.send(<Object?>[true, value]);
        return;
      }
      final value = _sendNativeWithBindings(
        bindings,
        message[1] as int,
        message[2] as String,
        (message[3] as List<Object?>).cast<String>(),
        bytes,
        message[5] as bool,
      );
      reply.send(<Object?>[true, value]);
    } catch (error, stackTrace) {
      reply.send(<Object?>[false, '$error\n$stackTrace']);
    }
  });
}

({int handle, IrohBridgeStatus status}) _startNative(
  String libraryPath,
  Uint8List seed,
  bool relayEnabled,
  List<String> relayUrls,
) {
  final bindings = _NativeIrohBindings(DynamicLibrary.open(libraryPath));
  final pointer = calloc<Uint8>(seed.length);
  final relaysPointer = jsonEncode(relayUrls).toNativeUtf8();
  try {
    pointer.asTypedList(seed.length).setAll(0, seed);
    final handle = bindings.start(
      pointer,
      seed.length,
      relayEnabled,
      relaysPointer,
    );
    if (handle == 0) throw StateError(bindings.takeLastError());
    try {
      final json = _decodeObject(bindings.takeString(bindings.status(handle)));
      return (handle: handle, status: _statusFromJson(json));
    } catch (_) {
      bindings.close(handle);
      rethrow;
    }
  } finally {
    calloc.free(pointer);
    calloc.free(relaysPointer);
  }
}

Map<String, dynamic> _sendNativeWithBindings(
  _NativeIrohBindings bindings,
  int handle,
  String endpoint,
  List<String> directAddresses,
  Uint8List bytes,
  bool allowRelay,
) {
  final endpointPointer = endpoint.toNativeUtf8();
  final directAddressesPointer = jsonEncode(directAddresses).toNativeUtf8();
  final bytesPointer = calloc<Uint8>(bytes.length);
  try {
    bytesPointer.asTypedList(bytes.length).setAll(0, bytes);
    return _decodeObject(
      bindings.takeString(
        bindings.send(
          handle,
          endpointPointer,
          directAddressesPointer,
          bytesPointer,
          bytes.length,
          allowRelay,
        ),
      ),
    );
  } finally {
    calloc.free(endpointPointer);
    calloc.free(directAddressesPointer);
    calloc.free(bytesPointer);
  }
}

Map<String, dynamic> _sendDatagramWithBindings(
  _NativeIrohBindings bindings,
  int handle,
  String endpoint,
  Uint8List bytes,
  bool allowRelay,
) {
  final sender = bindings.sendDatagram;
  if (sender == null) {
    throw StateError('This native Iroh build has no datagram support.');
  }
  final endpointPointer = endpoint.toNativeUtf8();
  final bytesPointer = calloc<Uint8>(bytes.length);
  try {
    bytesPointer.asTypedList(bytes.length).setAll(0, bytes);
    final value = _decodeObject(
      bindings.takeString(
        sender(handle, endpointPointer, bytesPointer, bytes.length, allowRelay),
      ),
    );
    return value;
  } finally {
    calloc.free(endpointPointer);
    calloc.free(bytesPointer);
  }
}

typedef _NetworkChangeNative = Bool Function(Uint64);
typedef _NetworkChangeDart = bool Function(int);

/// A no-op with a native library from before network-change support.
void _networkChangeNative(String libraryPath, int handle) {
  final library = DynamicLibrary.open(libraryPath);
  final _NetworkChangeDart networkChange;
  try {
    networkChange = library
        .lookupFunction<_NetworkChangeNative, _NetworkChangeDart>(
          'conest_iroh_network_change',
        );
  } catch (_) {
    return;
  }
  networkChange(handle);
}

void _closeNative(String libraryPath, int handle) {
  _NativeIrohBindings(DynamicLibrary.open(libraryPath)).close(handle);
}

Map<String, dynamic> _decodeObject(String value) {
  final decoded = jsonDecode(value);
  if (decoded is! Map<String, dynamic>) {
    throw const FormatException('Native Iroh response is not an object.');
  }
  return decoded;
}

IrohBridgeStatus _statusFromJson(Map<String, dynamic> value) =>
    IrohBridgeStatus(
      endpointId: value['endpoint_id'] as String,
      directAddresses: List<String>.from(
        value['direct_addresses'] as List<dynamic>,
        growable: false,
      ),
      relayUrl: value['relay_url'] as String?,
      relayEnabled: value['relay_enabled'] as bool? ?? false,
    );

// Bound each drain to eight envelopes or 8 MiB. All JSON/base64 and
// transferable-buffer construction stays on the dedicated inbound worker.
List<List<Object?>> _drainNativeInbound(
  _NativeIrohBindings bindings,
  int handle,
) {
  final batch = <List<Object?>>[];
  var bytes = 0;
  for (var count = 0; count < 8 && bytes < 8 * 1024 * 1024; count++) {
    final pointer = bindings.next(handle);
    if (pointer == nullptr) break;
    final value = _decodeObject(bindings.takeString(pointer));
    final payload = base64Decode(value['bytesBase64'] as String);
    bytes += payload.length;
    batch.add([
      value['senderEndpointId'] as String,
      TransferableTypedData.fromList([payload]),
      value['relayed'] as bool? ?? false,
    ]);
  }
  return batch;
}

List<List<Object?>> _drainNativeDatagrams(
  _NativeIrohBindings bindings,
  int handle,
) {
  final reader = bindings.nextDatagram;
  if (reader == null) return const [];
  final batch = <List<Object?>>[];
  var bytes = 0;
  for (var count = 0; count < 32 && bytes < 64 * 1024; count++) {
    final pointer = reader(handle);
    if (pointer == nullptr) break;
    final value = _decodeObject(bindings.takeString(pointer));
    final payload = base64Decode(value['bytesBase64'] as String);
    bytes += payload.length;
    batch.add([
      value['senderEndpointId'] as String,
      TransferableTypedData.fromList([payload]),
      value['relayed'] as bool? ?? false,
    ]);
  }
  return batch;
}
