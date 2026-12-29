part of 'path_stats.dart';

enum PathBackoff { transport, lan, internet }

final class _Observation extends Struct {
  @Double()
  external double latency;
  @Double()
  external double throughput;
  @Double()
  external double loss;
  @Int64()
  external int samples;
  @Int64()
  external int streak;
}

typedef _FeedbackNative =
    Int32 Function(Pointer<_Observation>, Uint8, Int64, Int64, Int64);
typedef _FeedbackDart = int Function(Pointer<_Observation>, int, int, int, int);

/// One transient buffer per isolate. The caller keeps its public snapshot
/// after each transition, so cloning or resetting a route needs no handle.
final class _Feedback implements Finalizable {
  static final _release = NativeFinalizer(malloc.nativeFree);
  static final instance = _load();
  final Pointer<_Observation> scratch = malloc<_Observation>();
  final _FeedbackDart call;

  _Feedback(this.call) {
    _release.attach(this, scratch.cast());
  }

  static _Feedback? _load() {
    const symbol = 'conest_path_feedback_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
      final call = library.lookupFunction<_FeedbackNative, _FeedbackDart>(
        symbol,
        isLeaf: true,
      );
      final bridge = _Feedback(call);
      final check = PathStats();
      if (bridge.apply(check, 2) != 5 ||
          check.failureStreak != 1 ||
          bridge.apply(check, 3) != 60 ||
          bridge.apply(check, 0, rtt: 1500, bytes: 500, took: 500000) != 0 ||
          check.rttMs != 1.5 ||
          check.failureStreak != 0 ||
          check.bytesPerSecond != 1000 ||
          call(bridge.scratch, 5, 0, 0, 0) != -1) {
        throw StateError('Path feedback ABI mismatch');
      }
      return bridge;
    }
    return null;
  }

  int apply(
    PathStats stats,
    int event, {
    int rtt = -1,
    int bytes = 0,
    int took = 0,
  }) {
    final row = scratch.ref;
    row
      ..latency = stats.rttMs ?? -1
      ..throughput = stats._bytesPerSecond ?? -1
      ..loss = stats.loss
      ..samples = stats.throughputSamples
      ..streak = stats.failureStreak;
    final seconds = call(scratch, event, rtt, bytes, took);
    if (seconds < 0 || seconds > 600) {
      throw StateError('Invalid path feedback');
    }
    stats
      ..rttMs = row.latency < 0 ? null : row.latency
      .._bytesPerSecond = row.throughput < 0 ? null : row.throughput
      ..loss = row.loss
      ..throughputSamples = row.samples
      ..failureStreak = row.streak;
    return seconds;
  }
}
