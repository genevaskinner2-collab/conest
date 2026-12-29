import 'dart:ffi';

import '../native_library.dart';

enum CableProbe { wait, send, queue, reject }

enum CableEndpoint { keep, renew, install }

typedef _Probe = int Function(int, int, int, int);
typedef _Outcome = int Function(int, int, int);
typedef _Proof = int Function(int, int, int);

extension type const CableProof._(int bits) {
  bool get route => bits & 1 != 0;
  bool get file => bits & 2 != 0;
  bool get host => bits & 4 != 0;
  bool get port => bits & 8 != 0;
  bool get renew => bits & 16 != 0;
}

/// Host code owns sockets and proof lifetimes. No addresses cross the ABI.
final class CablePolicy {
  const CablePolicy._(this._probe, this._endpoint, this._outcome, this._proof);

  final _Probe _probe;
  final int Function(int) _endpoint;
  final _Outcome _outcome;
  final _Proof? _proof;

  static final _native = _load();
  static bool get isNative => _native != null;
  static bool get hasNativeProof => _native?._proof != null;

  static CablePolicy? _load() {
    const probe = 'conest_cable_probe_v1';
    const endpoint = 'conest_cable_endpoint_v1';
    const outcome = 'conest_cable_outcome_v1';
    const proof = 'conest_cable_proof_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary lib;
      try {
        lib = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!lib.providesSymbol(probe) &&
          !lib.providesSymbol(endpoint) &&
          !lib.providesSymbol(outcome)) {
        return null;
      }
      final policy = CablePolicy._(
        lib.lookupFunction<Int32 Function(Int64, Int32, Int32, Int32), _Probe>(
          probe,
          isLeaf: true,
        ),
        lib.lookupFunction<Int32 Function(Uint32), int Function(int)>(
          endpoint,
          isLeaf: true,
        ),
        lib.lookupFunction<Int32 Function(Int32, Int32, Int64), _Outcome>(
          outcome,
          isLeaf: true,
        ),
        lib.providesSymbol(proof)
            ? lib.lookupFunction<Int32 Function(Int64, Int64, Int32), _Proof>(
                proof,
                isLeaf: true,
              )
            : null,
      );
      final checkProof = policy._proof;
      if (checkProof != null &&
          (checkProof(0, 0, 1) != 15 ||
              checkProof(600000001, 0, 1) != 16 ||
              checkProof(600000001, 0, 0) != 29 ||
              checkProof(0, 0, 2) != -1)) {
        throw StateError('Cable proof ABI mismatch');
      }
      if (policy._probe(29999999, 0, 0, 0) != CableProbe.wait.index ||
          policy._probe(-1, 4, 7, 0) != CableProbe.queue.index ||
          policy._endpoint(15) != CableEndpoint.renew.index ||
          policy._outcome(2, 0, -1) != 4) {
        throw StateError('Cable policy ABI mismatch');
      }
      return policy;
    }
    return null;
  }

  static CableProbe probe(int ageUs, int active, int queued, bool waiting) {
    final native = _native;
    if (native != null) {
      return CableProbe.values[native._probe(
        ageUs,
        active,
        queued,
        waiting ? 1 : 0,
      )];
    }
    if (ageUs >= 0 && ageUs < 30000000) return CableProbe.wait;
    if (active < 4) return CableProbe.send;
    return waiting || queued >= 8 ? CableProbe.reject : CableProbe.queue;
  }

  /// A link-local observation is distinct from an authenticated port
  /// proof. Group peers must renew the latter while actively using a cable.
  static CableProof proof(int ageUs, int seenUs, {required bool group}) {
    final native = _native?._proof;
    if (native != null) {
      final bits = native(ageUs, seenUs, group ? 1 : 0);
      if (bits < 0 || bits > 31) throw StateError('Invalid cable proof plan');
      return CableProof._(bits);
    }
    final file = ageUs >= 0 && ageUs <= 600000000;
    final route = !group || file;
    final host = route && seenUs >= 0 && seenUs <= 600000000;
    return CableProof._(
      (route ? 1 : 0) |
          (file ? 2 : 0) |
          (host ? 4 : 0) |
          (host && ageUs >= 0 && ageUs <= 3600000000 ? 8 : 0) |
          (!file || group && ageUs >= 540000000 ? 16 : 0),
    );
  }

  static CableEndpoint endpoint({
    required bool direct,
    required bool sameHost,
    required bool sameProtocol,
    required bool usable,
    required bool local,
  }) {
    final native = _native;
    if (native != null) {
      return CableEndpoint.values[native._endpoint(
        (direct ? 1 : 0) |
            (sameHost ? 2 : 0) |
            (sameProtocol ? 4 : 0) |
            (usable ? 8 : 0) |
            (local ? 16 : 0),
      )];
    }
    if (!direct) return CableEndpoint.keep;
    if (usable && sameHost && sameProtocol) return CableEndpoint.renew;
    if (usable && local && !sameHost) return CableEndpoint.keep;
    return CableEndpoint.install;
  }

  // 0..2 are retained failure counts. 3 evicts and 4 also requests a ping.
  static int outcome(int failures, bool success, int sincePingUs) {
    final native = _native;
    if (native != null) {
      return native._outcome(failures, success ? 1 : 0, sincePingUs);
    }
    if (success) return 0;
    if (failures < 2) return failures + 1;
    return sincePingUs >= 0 && sincePingUs < 30000000 ? 3 : 4;
  }
}
