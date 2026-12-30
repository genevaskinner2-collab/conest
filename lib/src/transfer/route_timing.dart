import 'dart:ffi';

import 'package:ffi/ffi.dart';

import '../native_library.dart' show conestNativeLibraryCandidates;

typedef _RetryNative = Uint32 Function(Uint32, Uint32, Uint32, Uint32, Double);
typedef _RetryDart = int Function(int, int, int, int, double);
typedef _SampleNative = Int64 Function(Pointer<Int64>, Uint32, Int64);
typedef _SampleDart = int Function(Pointer<Int64>, int, int);
typedef _RouteApi = ({_RetryDart retry, _SampleDart? sample});

/// Delays for the receiver's request window, the sender's offer, and each
/// individual route. The transfer owner always decides whether to retry.
abstract final class RouteLifecycle {
  static const _enabled = bool.fromEnvironment(
    'CONEST_ROUTE_LIFECYCLE',
    defaultValue: true,
  );
  static final _native = _enabled ? _load() : null;
  static bool get isNative => _native != null;
  static bool get hasNativeSamples => _native?.sample != null;

  static _RouteApi? _load() {
    const symbol = 'conest_route_retry_ms_v1';
    const sampleName = 'conest_route_sample_us_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
      final call = library.lookupFunction<_RetryNative, _RetryDart>(
        symbol,
        isLeaf: true,
      );
      if (call(0, 0, 1 << 20, 4, 0) != 64000 ||
          call(1, 0, 0, 0, 0) != 1000 ||
          call(2, 0, 0, 0, 0) != 5000 ||
          call(3, 0, 0, 0, 0) != 0) {
        throw StateError('Attachment route deadline ABI mismatch.');
      }
      final sample = library.providesSymbol(sampleName)
          ? library.lookupFunction<_SampleNative, _SampleDart>(
              sampleName,
              isLeaf: true,
            )
          : null;
      if (sample != null) {
        final check = calloc<Int64>(_NativeSamples.words);
        try {
          if (sample(check, _NativeSamples.words - 1, 2000000) != 0 ||
              sample(check, _NativeSamples.words, 1) != 3000000 ||
              sample(check, _NativeSamples.words, 1500001) != 3000002 ||
              sample(check, _NativeSamples.words, 1) != 3000002) {
            throw StateError('Attachment route sample ABI mismatch.');
          }
        } finally {
          calloc.free(check);
        }
      }
      return (retry: call, sample: sample);
    }
    return null;
  }

  static const _windows = [30, 30, 60, 120, 300];
  static const _offers = [1, 2, 5, 10, 30, 60, 300];

  /// Allow two windows at the measured rate, with the original 1 Mbit/s
  /// estimate until a sample is available. Bound the timer even for a
  /// positive sample that is too small to represent the estimated delay.
  static Duration window({
    required int attempt,
    required int blockBytes,
    required int window,
    double? bytesPerSecond,
  }) {
    final previous = attempt.clamp(0, _windows.length - 1);
    final rate = bytesPerSecond ?? 0;
    if (blockBytes >= 1 &&
        blockBytes <= 0xffffffff &&
        window >= 1 &&
        window <= 0xffffffff) {
      final value = _native?.retry(0, previous, blockBytes, window, rate);
      if (value != null && value >= 30000 && value <= 600000) {
        return Duration(milliseconds: value);
      }
    }
    final speed = rate.isFinite && rate > 0 ? rate : 128 * 1024.0;
    final needed = blockBytes.toDouble() * window * 2 / speed * 1000;
    return Duration(
      milliseconds: needed.clamp(_windows[previous] * 1000, 600000).round(),
    );
  }

  /// Starts with the first failed handoff (zero earlier retries).
  static Duration reconnect(int previous) {
    final n = previous.clamp(0, _offers.length - 1);
    final value = _native?.retry(1, n, 0, 0, 0);
    if (value != null && value >= 1000 && value <= 300000) {
      return Duration(milliseconds: value);
    }
    return Duration(seconds: _offers[n]);
  }

  static Duration routeCooldown(int previous) {
    final n = previous.clamp(0, 6);
    final value = _native?.retry(2, n, 0, 0, 0);
    if (value != null && value >= 5000 && value <= 300000) {
      return Duration(milliseconds: value);
    }
    return Duration(seconds: (5 << n).clamp(5, 300));
  }
}

/// One rolling timing window per measured path. A path stays on the
/// selected implementation for its entire life, including during retries.
sealed class RouteSamples {
  static const minimum = Duration(seconds: 3);

  factory RouteSamples() {
    final native = RouteLifecycle._native?.sample;
    return native == null ? _LegacySamples() : _NativeSamples(native);
  }

  RouteSamples._();
  bool _closed = false;
  Duration get delay;

  void record(int elapsedUs) {
    if (!_closed && elapsedUs > 0) _observe(elapsedUs);
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _dispose();
  }

  void _observe(int elapsedUs);
  void _dispose() {}
}

/// Opaque Rust-owned contents. Only the allocation and path lifetime are
/// managed here. The finalizer also covers a transfer released as a whole.
final class _NativeSamples extends RouteSamples implements Finalizable {
  _NativeSamples(this._record) : super._() {
    _release.attach(
      this,
      _window.cast(),
      detach: this,
      externalSize: words * sizeOf<Int64>(),
    );
  }

  static const words = 35;
  static final _release = NativeFinalizer(calloc.nativeFree);
  final _SampleDart _record;
  Pointer<Int64> _window = calloc<Int64>(words);
  @override
  Duration delay = RouteSamples.minimum;

  @override
  void _observe(int elapsedUs) {
    final us = _record(_window, words, elapsedUs);
    if (us < RouteSamples.minimum.inMicroseconds) {
      throw StateError('Invalid attachment path delay.');
    }
    if (us != delay.inMicroseconds) delay = Duration(microseconds: us);
  }

  @override
  void _dispose() {
    _release.detach(this);
    calloc.free(_window);
    _window = nullptr;
  }
}

/// Compatibility for builds predating the route timing window.
final class _LegacySamples extends RouteSamples {
  _LegacySamples() : super._();
  final _times = <int>[];
  int _next = 0;
  int _slow = 0;
  Duration? _cached;

  @override
  void _observe(int elapsedUs) {
    const floor = 1500000;
    if (_times.length < 32) {
      _times.add(elapsedUs);
    } else {
      if (_times[_next] > floor) _slow--;
      _times[_next] = elapsedUs;
      _next = (_next + 1) & 31;
    }
    if (elapsedUs > floor) _slow++;
    _cached = null;
  }

  @override
  Duration get delay {
    final cached = _cached;
    if (cached != null) return cached;
    final length = _times.length;
    final rank = ((length - 1) * 9 + 5) ~/ 10;
    if (length == 0 || _slow < length - rank) {
      return _cached = RouteSamples.minimum;
    }
    final p90 = (List<int>.of(_times)..sort())[rank];
    return _cached = Duration(
      microseconds: p90 > 0x3fffffffffffffff ? 0x7fffffffffffffff : p90 * 2,
    );
  }
}
