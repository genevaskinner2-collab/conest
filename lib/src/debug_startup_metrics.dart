import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// One launch only. Flutter notifies Dart after the engine rasterizes its
/// first frame. Neither native process startup nor display presentation is
/// included. A late listener cannot reconstruct an earlier notification.
final class DebugStartupMetrics {
  DebugStartupMetrics({
    required bool alreadyRasterized,
    required Future<void> firstRasterized,
    required int Function() elapsedMicros,
  }) {
    if (alreadyRasterized) return;
    unawaited(
      firstRasterized.then<void>((_) {
        final micros = elapsedMicros();
        if (micros > 0) _micros = micros;
      }, onError: (Object _) {}),
    );
  }

  int? _micros;
  int? get dartEntryToFirstRasterNotificationUs => _micros;
}

/// Two process-wide samples bracket only the requested idle interval.
/// Sampling failures must never shorten the interval or imply zero CPU.
Future<Map<String, int>?> measureDebugIdle(
  Duration idle, {
  required bool debugRun,
  int? Function()? processMicros,
  Future<void> Function(Duration)? delay,
  Stopwatch? stopwatch,
}) async {
  if (idle <= Duration.zero) return null;
  final wait = delay ?? (duration) => Future<void>.delayed(duration);
  int? read() {
    if (!debugRun) return null;
    try {
      return (processMicros ?? _processMicros)();
    } catch (_) {
      return null;
    }
  }

  final start = read();
  final clock = stopwatch ?? Stopwatch();
  clock.start();
  await wait(idle);
  clock.stop();
  final end = read();
  final elapsed = clock.elapsedMicroseconds;
  if (start == null ||
      start < 0 ||
      end == null ||
      end < start ||
      elapsed <= 0) {
    return null;
  }
  return {'elapsedUs': elapsed, 'processUs': end - start};
}

// Only the 64-bit ABIs shipped by the qualification bundles. Do not guess
// the layout of timespec on other platforms.
int? _processMicros() {
  if (sizeOf<IntPtr>() != 8) return null;
  if (Platform.isWindows) return _windowsProcessMicros();
  if (!Platform.isLinux && !Platform.isAndroid) return null;
  const processCpuTimeId = 2; // Linux and Android CLOCK_PROCESS_CPUTIME_ID.
  final time = calloc<Int64>(2);
  try {
    if (_clockGettime(processCpuTimeId, time) != 0) return null;
    if (time[0] < 0 || time[1] < 0 || time[1] >= 1000000000) return null;
    return time[0] * Duration.microsecondsPerSecond + time[1] ~/ 1000;
  } finally {
    calloc.free(time);
  }
}

// Dart initializes these lazily on the corresponding platform.
final _clockGettime = DynamicLibrary.process()
    .lookupFunction<
      Int32 Function(Int32, Pointer<Int64>),
      int Function(int, Pointer<Int64>)
    >('clock_gettime');

final _kernel = DynamicLibrary.open('kernel32.dll');
final _process = _kernel.lookupFunction<IntPtr Function(), int Function()>(
  'GetCurrentProcess',
);
final _times = _kernel
    .lookupFunction<
      Int32 Function(
        IntPtr,
        Pointer<Uint64>,
        Pointer<Uint64>,
        Pointer<Uint64>,
        Pointer<Uint64>,
      ),
      int Function(
        int,
        Pointer<Uint64>,
        Pointer<Uint64>,
        Pointer<Uint64>,
        Pointer<Uint64>,
      )
    >('GetProcessTimes');

int? _windowsProcessMicros() {
  // Each FILETIME is two little-endian DWORDs in 100 ns units.
  final times = calloc<Uint64>(4);
  try {
    if (_times(_process(), times, times + 1, times + 2, times + 3) == 0) {
      return null;
    }
    return (times[2] + times[3]) ~/ 10; // kernel + user
  } finally {
    calloc.free(times);
  }
}
