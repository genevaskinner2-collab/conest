import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:ffi/ffi.dart';

/// TDLib answered a request with an `error` object.
class TdError implements Exception {
  const TdError(this.code, this.message);
  final int code;
  final String message;

  @override
  String toString() => 'Telegram error $code: $message';
}

/// TDLib's JSON interface (https://core.telegram.org/tdlib): requests and
/// updates are JSON objects with an `@type`. Tests substitute a fake.
abstract interface class TdEngine {
  /// Every update and unsolicited object TDLib sends (not request answers).
  Stream<Map<String, dynamic>> get updates;

  /// Sends [request] and returns TDLib's answer, or throws [TdError].
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  });

  /// Closes the client; its database stays on disk.
  Future<void> close();
}

/// Locations to try for TDLib's JSON library, honouring CONEST_TDJSON_LIBRARY.
Iterable<String> tdjsonLibraryCandidates() sync* {
  final override = Platform.environment['CONEST_TDJSON_LIBRARY'];
  if (override != null && override.trim().isNotEmpty) yield override.trim();
  final name = Platform.isWindows
      ? 'tdjson.dll'
      : Platform.isMacOS
      ? 'libtdjson.dylib'
      : 'libtdjson.so';
  if (Platform.isLinux || Platform.isWindows || Platform.isMacOS) {
    final directory = File(Platform.resolvedExecutable).parent.path;
    yield '$directory${Platform.pathSeparator}$name';
    yield '$directory${Platform.pathSeparator}lib${Platform.pathSeparator}$name';
  }
  yield name;
}

typedef _CreateNative = Int Function();
typedef _CreateDart = int Function();
typedef _SendNative = Void Function(Int, Pointer<Utf8>);
typedef _SendDart = void Function(int, Pointer<Utf8>);
typedef _ReceiveNative = Pointer<Utf8> Function(Double);
typedef _ReceiveDart = Pointer<Utf8> Function(double);
typedef _ExecuteNative = Pointer<Utf8> Function(Pointer<Utf8>);

/// Routes the objects TDLib returns to the client they belong to, by
/// `@client_id`. TDLib has one receive queue per process, so exactly one
/// reader serves every client; objects for a client nobody holds any more
/// (a closed one) are dropped.
class TdRouter {
  final Map<int, void Function(Map<String, dynamic> object)> _clients = {};
  final Map<int, void Function()> _lost = {};

  /// [onLost] runs when the reader died under the client (its pending
  /// requests cannot be answered any more).
  void register(
    int clientId,
    void Function(Map<String, dynamic>) handler, {
    void Function()? onLost,
  }) {
    _clients[clientId] = handler;
    if (onLost == null) {
      _lost.remove(clientId);
    } else {
      _lost[clientId] = onLost;
    }
  }

  void unregister(int clientId) {
    _clients.remove(clientId);
    _lost.remove(clientId);
  }

  int get clients => _clients.length;

  /// Tells every client its answers will not come.
  void readerDied() {
    for (final lost in _lost.values.toList()) {
      lost();
    }
  }

  /// Hands one raw JSON object from `td_receive` to its client.
  void dispatch(String raw) {
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return;
    }
    if (decoded is! Map<String, dynamic>) return;
    final id = decoded['@client_id'];
    if (id is! int) return;
    _clients[id]?.call(decoded);
  }
}

/// A running reader: it ends by itself after [requestStop] (within one
/// receive timeout) or if it crashes; [exited] completes either way.
class TdReaderHandle {
  TdReaderHandle({required this.exited, required this.requestStop});
  final Future<void> exited;
  final void Function() requestStop;

  /// Dispatch each object in its own turn. An exit on the same port follows
  /// every object already sent, including the final close confirmation.
  static Future<TdReaderHandle> spawn(
    String path,
    TdRouter router, {
    required void Function((String, SendPort)) reader,
  }) async {
    final port = ReceivePort();
    final exited = Completer<void>();
    SendPort? control;
    var stopping = false;
    port.listen((message) {
      if (message is SendPort) {
        control = message;
        message.send(!stopping);
      } else if (message is String) {
        try {
          router.dispatch(message);
        } finally {
          // Junk and retired clients consume a slot too.
          if (!stopping) control!.send(true);
        }
      } else if (message == null) {
        port.close();
        exited.complete();
      }
    });
    try {
      await Isolate.spawn(
        reader,
        (path, port.sendPort),
        debugName: 'conest-tdlib',
        onExit: port.sendPort,
        onError: port.sendPort,
      );
    } catch (_) {
      port.close();
      rethrow;
    }
    return TdReaderHandle(
      exited: exited.future,
      requestStop: () {
        if (stopping) return;
        stopping = true;
        control?.send(false);
      },
    );
  }
}

/// Keeps exactly one reader alive while any TDLib client exists: a dead
/// reader is started again on the next request, and the reader is stopped
/// (cleanly, never killed inside `td_receive`) when the last client closes,
/// so a Telegram that is off costs no wake-ups.
class TdReaderSupervisor {
  TdReaderSupervisor(this._spawn, {this.onDied});

  final Future<TdReaderHandle> Function() _spawn;

  /// Called when a reader ends without being asked to.
  final void Function()? onDied;

  Future<void>? _starting;
  TdReaderHandle? _handle;
  Future<void>? _stopping;

  bool get running => _handle != null;

  /// Makes sure a reader runs; waits for one that is stopping first.
  Future<void> ensure() async {
    while (_stopping != null) {
      await _stopping;
    }
    return _starting ??= _start();
  }

  Future<void> _start() async {
    try {
      // Normalize synchronous factory failures so the shared start
      // future is installed before the failure clears it for a retry.
      final handle = await Future<TdReaderHandle>.sync(_spawn);
      _handle = handle;
      unawaited(
        handle.exited.then((_) {
          if (!identical(_handle, handle)) return;
          final asked = _stopping != null;
          _handle = null;
          _starting = null;
          if (!asked) onDied?.call();
        }),
      );
    } catch (_) {
      _starting = null;
      rethrow;
    }
  }

  /// Stops the reader when no client is left.
  Future<void> stopIfIdle(int clients) {
    final start = _starting;
    if (clients > 0 || start == null || _stopping != null) {
      return _stopping ?? Future.value();
    }
    final stopping = _stopping = () async {
      // The last client can receive its closed update before Isolate.spawn
      // returns the handle. Hold new readers until that one actually exits.
      if (_handle == null) {
        try {
          await start;
        } catch (_) {
          // ensure() reports the factory failure. There is no reader to stop.
          return;
        }
      }
      final handle = _handle;
      if (handle == null) return;
      handle.requestStop();
      await handle.exited;
    }();
    return stopping.whenComplete(() {
      _stopping = null;
    });
  }
}

/// The process-wide reader of TDLib's queue.
class _SharedTdReader {
  static final TdRouter router = TdRouter();
  static String? _path;

  static final TdReaderSupervisor supervisor = TdReaderSupervisor(
    () => TdReaderHandle.spawn(_path!, router, reader: _readUpdates),
    onDied: router.readerDied,
  );

  static Future<void> ensure(String libraryPath) {
    _path = libraryPath;
    return supervisor.ensure();
  }
}

/// A successful close request acknowledges receipt only. The database
/// remains owned until authorizationStateClosed, including after logout
/// or a timeout. Parallel callers share one attempt and may retry later.
class TdShutdown {
  TdShutdown({
    required this.request,
    required this.onClosed,
    this.timeout = const Duration(seconds: 15),
  });

  final Future<void> Function() request;
  final void Function() onClosed;
  final Duration timeout;
  final _confirmation = Completer<void>();
  Future<void>? _closing;
  bool _requested = false;

  bool get closed => _confirmation.isCompleted;
  bool get retiring => _requested || closed;

  void confirm() {
    if (closed) return;
    _confirmation.complete();
    onClosed();
  }

  Future<void> close() =>
      _closing ??= _wait().catchError((Object error, StackTrace trace) {
        _closing = null;
        Error.throwWithStackTrace(error, trace);
      });

  Future<void> _wait() async {
    if (closed) return;
    _requested = true;
    try {
      await request();
    } on TdError {
      // Logging out may have already started a close.
    }
    await _confirmation.future.timeout(timeout);
  }
}

/// The real TDLib through `libtdjson`, built in CI and shipped next to the
/// app. A shared background isolate blocks in `td_receive`; nothing here
/// blocks the UI isolate.
class NativeTdEngine implements TdEngine {
  NativeTdEngine._(this._libraryPath, DynamicLibrary library)
    : _send = library.lookupFunction<_SendNative, _SendDart>('td_send'),
      _clientId = library.lookupFunction<_CreateNative, _CreateDart>(
        'td_create_client_id',
      )() {
    _SharedTdReader.router.register(_clientId, _onObject, onLost: _onLost);
  }

  // td_create_client_id itself can log identifiers. Require TDLib's
  // acknowledgement before allocating the first client or its reader.
  static bool _silence(DynamicLibrary library) {
    final execute = library.lookupFunction<_ExecuteNative, _ExecuteNative>(
      'td_execute',
    );
    final request = jsonEncode({
      '@type': 'setLogVerbosityLevel',
      'new_verbosity_level': 0,
    }).toNativeUtf8();
    try {
      final result = execute(request);
      if (result == nullptr) return false;
      final answer = jsonDecode(result.toDartString());
      return answer is Map && answer['@type'] == 'ok';
    } on FormatException {
      return false;
    } finally {
      malloc.free(request);
    }
  }

  /// Whether libtdjson can be loaded here, without creating a client.
  static bool supportsJsonApi(bool Function(String name) provides) => const [
    'td_create_client_id',
    'td_send',
    'td_receive',
    'td_execute',
  ].every(provides);

  static DynamicLibrary? _load(String path) {
    try {
      final library = DynamicLibrary.open(path);
      if (supportsJsonApi(library.providesSymbol)) return library;
    } catch (_) {
      // Try another packaged location.
    }
    return null;
  }

  static bool isAvailable() {
    for (final candidate in tdjsonLibraryCandidates()) {
      if (_load(candidate) != null) return true;
    }
    return false;
  }

  /// Null when libtdjson is not available (tests, builds without it).
  static NativeTdEngine? tryCreate() {
    for (final candidate in tdjsonLibraryCandidates()) {
      final library = _load(candidate);
      if (library != null && _silence(library)) {
        return NativeTdEngine._(candidate, library);
      }
    }
    return null;
  }

  final String _libraryPath;
  final _SendDart _send;
  final int _clientId;
  final _pending = <String, Completer<Map<String, dynamic>>>{};
  final _updates = StreamController<Map<String, dynamic>>.broadcast();
  final _random = Random.secure();
  late final _shutdown = TdShutdown(
    request: () async {
      await send({'@type': 'close'}, timeout: const Duration(seconds: 10));
    },
    onClosed: _finishClose,
  );

  @override
  Stream<Map<String, dynamic>> get updates => _updates.stream;

  /// Losing the only reader also strands an idle chat. Signal the active
  /// login even when no request happens to be outstanding.
  void _onLost() {
    const error = TdError(0, 'TDLib reader stopped');
    for (final completer in _pending.values.toList()) {
      if (!completer.isCompleted) {
        completer.completeError(error);
      }
    }
    _pending.clear();
    if (!_shutdown.retiring && !_updates.isClosed) _updates.addError(error);
  }

  void _onObject(Map<String, dynamic> object) {
    final extra = object['@extra'];
    if (extra != null) {
      // An answer remains an answer after its future has timed out. Never
      // pass a retired request's payload to the unsolicited update stream.
      if (extra is String) _pending.remove(extra)?.complete(object);
      return;
    }
    if (object['@type'] == 'updateAuthorizationState' &&
        object['authorization_state'] is Map &&
        (object['authorization_state'] as Map)['@type'] ==
            'authorizationStateClosed' &&
        !_shutdown.closed) {
      if (!_updates.isClosed) _updates.add(object);
      _shutdown.confirm();
      return;
    }
    if (!_updates.isClosed) _updates.add(object);
  }

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    bool denied() =>
        _shutdown.closed || (_shutdown.retiring && request['@type'] != 'close');
    if (denied()) throw const TdError(500, 'closed');
    await _SharedTdReader.ensure(_libraryPath);
    if (denied()) throw const TdError(500, 'closed');
    final extra = List<int>.generate(
      12,
      (_) => _random.nextInt(256),
    ).map((value) => value.toRadixString(16).padLeft(2, '0')).join();
    final completer = Completer<Map<String, dynamic>>();
    final input = jsonEncode({...request, '@extra': extra}).toNativeUtf8();
    _pending[extra] = completer;
    try {
      _send(_clientId, input);
    } catch (_) {
      _pending.remove(extra);
      rethrow;
    } finally {
      malloc.free(input);
    }
    final Map<String, dynamic> answer;
    try {
      answer = await completer.future.timeout(timeout);
    } on TimeoutException {
      _pending.remove(extra);
      throw TdError(0, '${request['@type']} timed out');
    }
    if (answer['@type'] == 'error') {
      throw TdError(
        answer['code'] is int ? answer['code'] as int : 0,
        answer['message'] is String ? answer['message'] as String : 'failed',
      );
    }
    return answer;
  }

  @override
  Future<void> close() => _shutdown.close();

  void _finishClose() {
    _SharedTdReader.router.unregister(_clientId);
    unawaited(
      _SharedTdReader.supervisor.stopIfIdle(_SharedTdReader.router.clients),
    );
    for (final completer in _pending.values) {
      completer.completeError(const TdError(0, 'closed'));
    }
    _pending.clear();
    unawaited(_updates.close());
  }
}

/// Keep a small window of immutable strings in transit. Deliver the first
/// object immediately, with no delay to fill the window. An indivisible
/// object may cross the size limit, then the reader waits for dispatch.
ReceivePort startTdReads(SendPort destination, String? Function() receive) {
  const maxObjects = 8;
  const maxCodeUnits = 32 * 1024;
  final pending = ListQueue<int>();
  var units = 0;
  var scheduled = false;
  final control = ReceivePort();
  control.listen((signal) {
    if (signal == false) {
      control.close();
      return;
    }
    if (signal == true) {
      // Initial demand or acknowledgement of the oldest delivered object.
      if (pending.isNotEmpty) units -= pending.removeFirst();
    } else {
      scheduled = false;
      final String? raw;
      try {
        raw = receive();
      } catch (_) {
        // The supervisor reports the exit to each registered client.
        control.close();
        return;
      }
      if (raw != null) {
        pending.add(raw.length);
        units += raw.length;
        destination.send(raw);
      }
    }
    if (!scheduled && pending.length < maxObjects && units < maxCodeUnits) {
      scheduled = true;
      // Yield to stop and acknowledgement messages between blocking reads.
      // A timeout schedules only a local read, never an idle UI wake-up.
      control.sendPort.send(null);
    }
  });
  destination.send(control.sendPort);
  return control;
}

/// This isolate is the only caller of `td_receive` in the process.
void _readUpdates((String, SendPort) arguments) {
  final (libraryPath, port) = arguments;
  final library = DynamicLibrary.open(libraryPath);
  final receive = library.lookupFunction<_ReceiveNative, _ReceiveDart>(
    'td_receive',
  );
  startTdReads(port, () {
    final pointer = receive(1.0);
    // TDLib owns this string until the next receive call.
    return pointer == nullptr ? null : pointer.toDartString();
  });
}
