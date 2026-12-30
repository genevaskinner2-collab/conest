import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'native_library.dart' show conestNativeLibraryCandidates;
import 'net/tor_frame.dart';

typedef _CallNative = Bool Function(Pointer<Utf8>);
typedef _CallDart = bool Function(Pointer<Utf8>);
typedef _SendFrameNative = Bool Function(Pointer<Uint8>, UintPtr);
typedef _SendFrame = bool Function(Pointer<Uint8>, int);
typedef _NextNative = Pointer<Utf8> Function(Uint32);
typedef _NextDart = Pointer<Utf8> Function(int);
typedef _StringNative = Pointer<Utf8> Function();
typedef _FreeNative = Void Function(Pointer<Utf8>);
typedef _FreeDart = void Function(Pointer<Utf8>);

class NativeQueueException implements Exception {
  const NativeQueueException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// A native module that takes JSON commands through `conest_<name>_call`
/// and answers through an event queue drained by `conest_<name>_next_event`
/// on a background isolate (the shape of `matrix.rs` and `tor.rs`).
class NativeCommandQueue {
  NativeCommandQueue._(this._name, this._libraryPath, DynamicLibrary library)
    : _call = library.lookupFunction<_CallNative, _CallDart>(
        'conest_${_name}_call',
      ),
      _lastError = library.lookupFunction<_StringNative, _StringNative>(
        'conest_last_error',
      ),
      _sendFrame = _name == 'tor' && library.providesSymbol(_frameSymbol)
          ? library.lookupFunction<_SendFrameNative, _SendFrame>(_frameSymbol)
          : null,
      _free = library.lookupFunction<_FreeNative, _FreeDart>(
        'conest_string_free',
      );

  /// Null when no library with the module's symbols is available. There is
  /// one queue per module: the native event queue is process-wide, so a
  /// second reader would take the first one's results.
  static NativeCommandQueue? tryOpen(String name) {
    final open = _open[name];
    if (open != null) return open;
    for (final candidate in conestNativeLibraryCandidates()) {
      try {
        final library = DynamicLibrary.open(candidate);
        library.lookup('conest_${name}_next_event');
        return _open[name] = NativeCommandQueue._(name, candidate, library);
      } catch (_) {
        // Try the next location.
      }
    }
    return null;
  }

  static final Map<String, NativeCommandQueue> _open = {};
  static final _retiring = <String, Future<void>>{};
  static const _frameSymbol = 'conest_tor_send_frame_v1';

  final String _name;
  final String _libraryPath;
  final _CallDart _call;
  final _SendFrame? _sendFrame;
  bool get supportsTorFrames => _sendFrame != null;
  final _StringNative _lastError;
  final _FreeDart _free;
  final _pending = <String, Completer<Map<String, dynamic>>>{};
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final _random = Random.secure();
  Isolate? _reader;
  Future<void>? _starting;
  Future<void>? _exited;
  SendPort? _requests;
  bool _reading = false;
  bool _parkWhenIdle = false;
  bool _disposed = false;

  /// Events that are not command results.
  Stream<Map<String, dynamic>> get events => _events.stream;

  void _readNext() {
    final requests = _requests;
    if (_disposed ||
        _reading ||
        requests == null ||
        (_parkWhenIdle && _pending.isEmpty)) {
      return;
    }
    _reading = true;
    requests.send(null);
  }

  void _failPending() {
    for (final completer in _pending.values) {
      completer.completeError(const NativeQueueException('Closed.'));
    }
    _pending.clear();
  }

  Future<void> _startReader() async {
    // A retiring reader may still be inside a blocking native call. Starting
    // its replacement too soon can steal a reply from the same process queue.
    final previous = _retiring[_name];
    if (previous != null) await previous;
    if (_disposed) throw const NativeQueueException('Closed.');
    final port = ReceivePort();
    final exited = Completer<void>();
    port.listen((message) {
      if (message == null) {
        port.close();
        _requests = null;
        _reading = false;
        _reader = null;
        _exited = null;
        _failPending();
        exited.complete();
        return;
      }
      if (_disposed) return;
      _reading = false;
      if (message is SendPort) {
        _requests = message;
      } else if (message is TransferableTypedData) {
        _events.add({
          'type': 'frame',
          'data': message.materialize().asUint8List(),
        });
      } else if (message is Map<String, dynamic>) {
        if (message['type'] == 'result') {
          _pending.remove(message['requestId'])?.complete(message);
        } else {
          _events.add(message);
        }
      }
      _readNext();
    });
    try {
      final reader = await Isolate.spawn(
        _readEvents,
        (_libraryPath, _name, port.sendPort),
        onExit: port.sendPort,
        debugName: 'conest-$_name-events',
        paused: true,
      );
      if (_disposed) {
        reader.kill(priority: Isolate.immediate);
        throw const NativeQueueException('Closed.');
      }
      _reader = reader;
      _exited = exited.future;
      reader.resume(reader.pauseCapability!);
    } catch (_) {
      port.close();
      rethrow;
    }
  }

  /// Runs one command and returns its `value`, or throws with its error.
  Future<Object?> request(
    String op, [
    Map<String, Object?> parameters = const {},
    Duration timeout = const Duration(minutes: 2),
  ]) {
    _parkWhenIdle = false;
    return _request(op, parameters, timeout);
  }

  /// Complete all outstanding replies and leave the reader waiting for
  /// an explicit command. A stopped service has no events to poll.
  Future<void> requestAndPark(String op) async {
    _parkWhenIdle = true;
    await _request(op, const {}, const Duration(minutes: 2));
  }

  /// Older libraries use the existing JSON command. Once a binary handoff
  /// is attempted, a refusal or a timeout cannot submit the frame again.
  Future<void> sendTorFrame(String onion, Uint8List frame) async {
    if (_name != 'tor' ||
        !TorFrame.validHost(onion) ||
        frame.isEmpty ||
        frame.length > TorFrame.maxBytes) {
      throw ArgumentError('Invalid Tor send.');
    }
    const timeout = Duration(minutes: 3);
    final send = _sendFrame;
    if (send == null) {
      await request('send', {
        'onion': onion,
        'data': base64Encode(frame),
      }, timeout);
      return;
    }
    _parkWhenIdle = false;
    // A cold reader can suspend before handoff. Connected sends copy
    // directly into native memory in this turn.
    final snapshot = _reader == null ? Uint8List.fromList(frame) : frame;
    await _request(
      'send',
      const {},
      timeout,
      submit: (requestId) {
        final start = requestId.length + onion.length;
        final size = start + snapshot.length;
        final input = malloc<Uint8>(size);
        try {
          input.asTypedList(size)
            ..setRange(0, requestId.length, requestId.codeUnits)
            ..setRange(requestId.length, start, onion.codeUnits)
            ..setRange(start, size, snapshot);
          if (!send(input, size)) {
            throw const NativeQueueException('Tor frame not queued.');
          }
        } finally {
          malloc.free(input);
        }
      },
    );
  }

  void _sendJson(String requestId, String op, Map<String, Object?> parameters) {
    final input = jsonEncode({
      ...parameters,
      'op': op,
      'requestId': requestId,
    }).toNativeUtf8();
    try {
      if (!_call(input)) throw NativeQueueException(_takeLastError());
    } finally {
      malloc.free(input);
    }
  }

  Future<Object?> _request(
    String op,
    Map<String, Object?> parameters,
    Duration timeout, {
    void Function(String requestId)? submit,
  }) async {
    if (_disposed) throw const NativeQueueException('Closed.');
    if (_reader == null) {
      await (_starting ??= _startReader().whenComplete(() => _starting = null));
    }
    if (_disposed || _reader == null) {
      throw const NativeQueueException('Closed.');
    }
    final requestId = List<int>.generate(
      12,
      (_) => _random.nextInt(256),
    ).map((value) => value.toRadixString(16).padLeft(2, '0')).join();
    final completer = Completer<Map<String, dynamic>>();
    _pending[requestId] = completer;
    try {
      if (submit != null) {
        submit(requestId);
      } else {
        _sendJson(requestId, op, parameters);
      }
    } catch (_) {
      _pending.remove(requestId);
      rethrow;
    }
    _readNext();
    final Map<String, dynamic> result;
    try {
      result = await completer.future.timeout(timeout);
    } on TimeoutException {
      _pending.remove(requestId);
      throw NativeQueueException('$_name $op timed out.');
    }
    if (result['ok'] != true) {
      throw NativeQueueException(
        result['error'] as String? ?? '$_name $op failed.',
      );
    }
    return result['value'];
  }

  String _takeLastError() {
    final pointer = _lastError();
    if (pointer == nullptr) return 'Unknown $_name error.';
    try {
      return pointer.toDartString();
    } finally {
      _free(pointer);
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (identical(_open[_name], this)) _open.remove(_name);
    final exited = _exited;
    if (exited != null) {
      _retiring[_name] = exited;
      unawaited(
        exited.whenComplete(() {
          if (identical(_retiring[_name], exited)) _retiring.remove(_name);
        }),
      );
    }
    _reader?.kill(priority: Isolate.immediate);
    _failPending();
    unawaited(_events.close());
  }
}

/// One reply per request keeps a stalled Flutter isolate from moving the
/// entire bounded native backlog into an unbounded isolate mailbox.
ReceivePort startNativeReads(
  SendPort destination,
  String Function() next, {
  required bool torFrames,
}) {
  final requests = ReceivePort();
  requests.listen((_) {
    final Object? event;
    try {
      event = jsonDecode(next());
    } on FormatException {
      destination.send(false);
      return;
    }
    if (torFrames &&
        event is Map<String, dynamic> &&
        event['type'] == 'frame') {
      final data = event['data'];
      final bytes = data is String ? TorFrame.decode(data) : null;
      destination.send(
        bytes == null ? false : TransferableTypedData.fromList([bytes]),
      );
    } else {
      destination.send(event is Map<String, dynamic> ? event : false);
    }
  });
  destination.send(requests.sendPort);
  return requests;
}

/// Blocking native waits, JSON parsing and Tor decoding all run here.
void _readEvents((String, String, SendPort) arguments) {
  final (libraryPath, name, port) = arguments;
  final library = DynamicLibrary.open(libraryPath);
  final next = library.lookupFunction<_NextNative, _NextDart>(
    'conest_${name}_next_event',
  );
  final free = library.lookupFunction<_FreeNative, _FreeDart>(
    'conest_string_free',
  );
  startNativeReads(port, () {
    while (true) {
      final pointer = next(1000);
      if (pointer == nullptr) continue;
      try {
        return pointer.toDartString();
      } finally {
        free(pointer);
      }
    }
  }, torFrames: name == 'tor');
}
