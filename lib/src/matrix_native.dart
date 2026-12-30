import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:math';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import 'matrix_account_policy.dart';
import 'matrix_service.dart';
import 'native_library.dart';

export 'native_library.dart' show conestNativeLibraryCandidates;

typedef _CallNative = Bool Function(Pointer<Utf8>);
typedef _CallDart = bool Function(Pointer<Utf8>);
typedef _NextNative = Pointer<Utf8> Function(Uint32);
typedef _NextDart = Pointer<Utf8> Function(int);
typedef _StringNative = Pointer<Utf8> Function();
typedef _FreeNative = Void Function(Pointer<Utf8>);
typedef _FreeDart = void Function(Pointer<Utf8>);

class MatrixClientException implements Exception {
  const MatrixClientException(this.message);
  final String message;

  @override
  String toString() => 'MatrixClientException: $message';
}

typedef MatrixReaderFactory =
    Future<void Function()> Function(
      void Function(String) onMessage,
      void Function() onExit,
    );

enum _ReaderRecovery { idle, armed, attempted }

/// The event queue in the library is process-wide. The current profile
/// owns one reader, even when several commands launch together. Disposing
/// the profile retires its session without signing out on the server.
class NativeMatrixClient implements MatrixProfileApi, MatrixAccountApi {
  NativeMatrixClient._(this._send, this._openReader, this.accountPolicy);
  @override
  final MatrixAccountPolicy? accountPolicy;

  @visibleForTesting
  NativeMatrixClient.forTesting({
    required void Function(String) send,
    required MatrixReaderFactory openReader,
  }) : this._(send, openReader, null);

  static NativeMatrixClient? tryCreate() {
    for (final candidate in conestNativeLibraryCandidates()) {
      try {
        final library = DynamicLibrary.open(candidate);
        library.lookup('conest_matrix_next_event');
        final call = library.lookupFunction<_CallNative, _CallDart>(
          'conest_matrix_call',
        );
        final error = library.lookupFunction<_StringNative, _StringNative>(
          'conest_last_error',
        );
        final free = library.lookupFunction<_FreeNative, _FreeDart>(
          'conest_string_free',
        );
        void send(String json) {
          final input = json.toNativeUtf8();
          try {
            if (call(input)) return;
            final pointer = error();
            if (pointer == nullptr) {
              throw const MatrixClientException('Matrix command failed.');
            }
            try {
              throw MatrixClientException(pointer.toDartString());
            } finally {
              free(pointer);
            }
          } finally {
            malloc.free(input);
          }
        }

        return NativeMatrixClient._(
          send,
          (receive, exited) => _spawnReader(candidate, receive, exited),
          MatrixAccountPolicy.load(library),
        );
      } catch (_) {
        // Try the next location.
      }
    }
    return null;
  }

  /// The controller can keep the library functions across a profile reset.
  /// The reader, event stream, live requests and session never cross it.
  @override
  MatrixProfileApi forProfile() =>
      NativeMatrixClient._(_send, _openReader, accountPolicy);

  static NativeMatrixClient? _active;
  static Future<void>? _closing;
  final void Function(String) _send;
  final MatrixReaderFactory _openReader;
  final _pending =
      <String, ({String op, Completer<Map<String, dynamic>> reply})>{};
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final _random = Random.secure();
  bool _disposed = false;
  Future<void>? _starting;
  void Function()? _stop;
  Completer<void>? _exited;
  String? _scope;
  Object _admission = Object();
  bool? _tagged;
  bool _listening = true;
  _ReaderRecovery _recovery = _ReaderRecovery.idle;
  String? _releaseId;
  Completer<void>? _released;
  static const _closed = MatrixClientException('Matrix client retired.');

  @override
  Stream<Map<String, dynamic>> get events => _events.stream.where(
    (event) => !_disposed && _listening && _matches(event),
  );

  String _id() => List.generate(
    12,
    (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  bool _matches(Map<String, dynamic> message) =>
      _scope != null &&
      (message['clientScope'] == _scope ||
          (_tagged == false && !message.containsKey('clientScope')));

  void _receive(String message) {
    final Object? decoded;
    try {
      decoded = jsonDecode(message);
    } on FormatException {
      return;
    }
    if (decoded is! Map<String, dynamic>) return;
    if (decoded['type'] == 'result') {
      final id = decoded['requestId'];
      if (id is! String) return;
      if (_disposed) {
        if (id == _releaseId && _released?.isCompleted == false) {
          _released!.complete();
        }
        return;
      }
      final pending = _pending[id];
      if (pending == null) return;
      // Only a matching command result can identify an older library.
      // An unsolicited untagged event cannot turn off ownership checks.
      if (_tagged == null && !decoded.containsKey('clientScope')) {
        _tagged = false;
      }
      if (!_matches(decoded)) return;
      _tagged ??= true;
      _pending.remove(id);
      // Record the result before a possible exit in the same turn. Only
      // confirmed command traffic can rearm an automatic replacement.
      if (decoded['ok'] == true) {
        switch (pending.op) {
          case 'login_password' || 'restore' || 'oauth_finish' || 'start_sync':
            _recovery = _ReaderRecovery.armed;
          case 'logout' || 'forget' || 'suspend_account' || 'stop_sync':
            _recovery = _ReaderRecovery.idle;
          default:
            if (_recovery == _ReaderRecovery.attempted) {
              _recovery = _ReaderRecovery.armed;
            }
        }
      }
      pending.reply.complete(decoded);
    } else if (!_disposed && _listening && _matches(decoded)) {
      _events.add(decoded);
    }
  }

  void _rejectPending({String? except}) {
    _pending.removeWhere((id, pending) {
      if (id == except) return false;
      pending.reply.completeError(_closed);
      return true;
    });
  }

  // The native queue survives a reader exit within the same login.
  // Drain it with one new reader without replaying accepted commands.
  Future<void> _recoverReader(String scope) async {
    // Let synchronous disposal win and share any explicit reader startup.
    await Future<void>.value();
    if (_disposed ||
        !identical(_active, this) ||
        _scope != scope ||
        !_listening ||
        _recovery != _ReaderRecovery.attempted) {
      return;
    }
    try {
      await _ensureReader();
    } catch (_) {
      if (_scope == scope && _starting == null && _stop == null) {
        _rejectPending();
      }
    }
  }

  Future<void> _start() async {
    final previous = _closing;
    if (previous != null) await previous;
    if (_disposed) throw _closed;
    final exited = _exited = Completer<void>();
    try {
      final stop = await _openReader(
        (message) {
          if (!exited.isCompleted && identical(_exited, exited)) {
            _receive(message);
          }
        },
        () {
          if (exited.isCompleted) return;
          exited.complete();
          if (!identical(_exited, exited)) return;
          final wasRunning = _stop != null;
          _stop = null;
          _starting = null;
          if (_released?.isCompleted == false) _released!.complete();
          final scope = _scope;
          if (wasRunning &&
              !_disposed &&
              _listening &&
              scope != null &&
              _recovery == _ReaderRecovery.armed) {
            _recovery = _ReaderRecovery.attempted;
            unawaited(_recoverReader(scope));
            return;
          }
          _rejectPending();
        },
      );
      if (exited.isCompleted) throw _closed;
      _stop = stop;
    } catch (_) {
      if (!exited.isCompleted) exited.complete();
      rethrow;
    }
  }

  Future<void> _ensureReader() async {
    if (_disposed) throw _closed;
    if (_active != null && !identical(_active, this)) {
      throw const MatrixClientException('Matrix is open in another profile.');
    }
    _active = this;
    final startup = _starting ??= _start();
    try {
      await startup;
    } catch (_) {
      if (identical(_starting, startup)) {
        _starting = null;
        if (_scope == null && identical(_active, this)) _active = null;
      }
      rethrow;
    }
    if (_disposed || _stop == null) throw _closed;
  }

  /// A fresh sign-in invalidates every pending response from the previous
  /// local session, including another login to the very same device.
  @override
  Future<Map<String, dynamic>> request(
    String op, [
    Map<String, Object?> parameters = const {},
    Duration timeout = const Duration(minutes: 2),
  ]) async {
    // A replacement may be accepted while a recovering queue reader is
    // opening. Never stamp work requested by an old login with the new tag.
    final admission = _admission;
    final rotate =
        op == 'login_password' || op == 'restore' || op == 'oauth_start';
    await _ensureReader();
    if (_disposed || (!rotate && !identical(admission, _admission))) {
      throw _closed;
    }
    if (!rotate && _pending.length >= 256) {
      throw const MatrixClientException('Matrix command queue is full.');
    }
    final previous = _scope;
    final epoch = previous == null || rotate ? _id() : previous;
    final id = _id();
    final json = jsonEncode({
      ...parameters,
      // Only request the fields consumed by MatrixTimeline. Older native
      // clients ignore this opt-in and keep returning full room events.
      if (op == 'start_sync' || op == 'messages' || op == 'recent_history')
        'displayEvents': 1,
      if (op == 'rooms') 'readPosition': 1,
      'op': op,
      'requestId': id,
      'clientScope': epoch,
      if (rotate && previous != null) 'previousScope': previous,
    });
    final wasListening = _listening;
    final wasTagged = _tagged;
    final wasRecovery = _recovery;
    if (rotate) {
      _listening = true;
      _recovery = _ReaderRecovery.idle;
      // Suppress untagged traffic queued before a legacy login result.
      if (_tagged == false) _tagged = null;
    }
    _scope = epoch;
    final pending = Completer<Map<String, dynamic>>();
    _pending[id] = (op: op, reply: pending);
    final Map<String, dynamic> result;
    try {
      try {
        _send(json);
      } catch (_) {
        _scope = previous;
        _listening = wasListening;
        _tagged = wasTagged;
        _recovery = wasRecovery;
        rethrow;
      }
      // Only a replacement actually accepted by the library can retire
      // work on the previous login. Admission failures leave it intact.
      if (rotate) {
        _admission = Object();
        _rejectPending(except: id);
      }
      result = await pending.future.timeout(timeout);
    } on TimeoutException {
      throw MatrixClientException('Matrix $op timed out.');
    } finally {
      _pending.remove(id);
    }
    if (_disposed || _scope != epoch || (wasListening && !_listening)) {
      throw _closed;
    }
    if (result['ok'] != true) {
      throw MatrixClientException(
        result['error'] as String? ?? 'Matrix $op failed.',
      );
    }
    if (op == 'forget' || op == 'logout' || op == 'suspend_account') {
      _listening = false;
      _admission = Object();
      _rejectPending();
    }
    return (result['value'] as Map<String, dynamic>?) ?? const {};
  }

  Future<void> _closeReader() async {
    try {
      try {
        await _starting;
      } catch (_) {
        // A failed reader restart can still have an installed session.
      }
      if (_scope != null) {
        final released = _released = Completer<void>();
        _send(
          jsonEncode({
            'op': 'stop_sync',
            'requestId': _releaseId = _id(),
            'clientScope': _scope,
            'retireClient': true,
          }),
        );
        // A legacy library understands stop_sync. Wait before handing its
        // queue to a new reader so that the late stop cannot race startup.
        if (_stop != null) {
          await released.future.timeout(const Duration(seconds: 2));
        }
      }
    } catch (_) {
      // The library or reader may already have exited.
    } finally {
      _stop?.call();
      await _exited?.future;
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _rejectPending();
    unawaited(_events.close());
    if (!identical(_active, this)) return;
    _active = null;
    final closing = _closing = _closeReader();
    unawaited(
      closing.whenComplete(() {
        if (identical(_closing, closing)) _closing = null;
      }),
    );
  }
}

Future<void Function()> _spawnReader(
  String path,
  void Function(String) receive,
  void Function() exited,
) async {
  final port = ReceivePort();
  SendPort? request;
  port.listen((message) {
    if (message == null) {
      port.close();
      exited();
    } else if (message is SendPort) {
      request = message;
      message.send(null);
    } else if (message is String) {
      try {
        receive(message);
      } finally {
        request!.send(null);
      }
    }
  });
  try {
    final reader = await Isolate.spawn(
      _readEvents,
      (path, port.sendPort),
      onExit: port.sendPort,
      debugName: 'conest-matrix-events',
    );
    return () => reader.kill(priority: Isolate.immediate);
  } catch (_) {
    port.close();
    rethrow;
  }
}

/// A new read starts only after the owner has processed the previous
/// message. Otherwise a stalled UI moves the backlog into an unbounded
/// isolate mailbox, defeating backpressure in the native client.
@visibleForTesting
ReceivePort startMatrixReads(SendPort destination, String Function() next) {
  final requests = ReceivePort();
  requests.listen((_) => destination.send(next()));
  destination.send(requests.sendPort);
  return requests;
}

/// Background isolate: blocks in the native queue and forwards each event.
void _readEvents((String, SendPort) arguments) {
  final (libraryPath, port) = arguments;
  final library = DynamicLibrary.open(libraryPath);
  final next = library.lookupFunction<_NextNative, _NextDart>(
    'conest_matrix_next_event',
  );
  final free = library.lookupFunction<_FreeNative, _FreeDart>(
    'conest_string_free',
  );
  startMatrixReads(port, () {
    while (true) {
      final pointer = next(1000);
      if (pointer == nullptr) continue;
      try {
        return pointer.toDartString();
      } finally {
        free(pointer);
      }
    }
  });
}
