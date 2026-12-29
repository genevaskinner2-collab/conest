import 'dart:ffi';

import '../native_library.dart';

enum CableProbe { wait, send, queue, reject }

enum CableEndpoint { keep, renew, install }

enum DirectCheck { idle, pending, cooling, offline, reachable, unreachable }

enum DirectRecovery { keep, probe, switchRoute, demote }

typedef _Probe = int Function(int, int, int, int);
typedef _Outcome = int Function(int, int, int);
typedef _Proof = int Function(int, int, int);

extension type const CableLinkChange._(int bits) {
  bool get include => bits & 1 != 0;
  bool get retain => bits & 2 != 0;
  bool get arrived => bits & 4 != 0;
  bool get departed => bits & 8 != 0;
}

extension type const CableFilePlan._(int bits) {
  bool get select => bits & 1 != 0;
  bool get renew => bits & 2 != 0;
}

extension type const CableProof._(int bits) {
  bool get route => bits & 1 != 0;
  bool get file => bits & 2 != 0;
  bool get host => bits & 4 != 0;
  bool get port => bits & 8 != 0;
  bool get renew => bits & 16 != 0;
}

/// Host code owns sockets and proof lifetimes. No addresses cross the ABI.
final class CablePolicy {
  const CablePolicy._(
    this._probe,
    this._endpoint,
    this._outcome,
    this._proof,
    this._file,
    this._contactFile,
    this._change,
    this._recovery,
  );

  final _Probe _probe;
  final int Function(int) _endpoint;
  final _Outcome _outcome;
  final _Proof? _proof;
  final _Proof? _file;
  final _Proof? _contactFile;
  final int Function(int)? _change;
  final int Function(int, int)? _recovery;

  static final _native = _load();
  static bool get isNative => _native != null;
  static bool get hasNativeProof => _native?._proof != null;
  static bool get hasNativeFile => _native?._file != null;
  static bool get hasNativeContactFile => _native?._contactFile != null;
  static bool get hasNativeChange => _native?._change != null;
  static bool get hasNativeRecovery => _native?._recovery != null;

  static CablePolicy? _load() {
    const probe = 'conest_cable_probe_v1';
    const endpoint = 'conest_cable_endpoint_v1';
    const outcome = 'conest_cable_outcome_v1';
    const proof = 'conest_cable_proof_v1';
    const file = 'conest_cable_file_v1';
    const contactFile = 'conest_cable_contact_file_v1';
    const change = 'conest_cable_change_v1';
    const recovery = 'conest_cable_recovery_v1';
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
        lib.providesSymbol(file)
            ? lib.lookupFunction<Int32 Function(Int64, Int64, Int32), _Proof>(
                file,
                isLeaf: true,
              )
            : null,
        lib.providesSymbol(contactFile)
            ? lib.lookupFunction<Int32 Function(Int64, Int64, Int32), _Proof>(
                contactFile,
                isLeaf: true,
              )
            : null,
        lib.providesSymbol(change)
            ? lib.lookupFunction<Int32 Function(Uint32), int Function(int)>(
                change,
                isLeaf: true,
              )
            : null,
        lib.providesSymbol(recovery)
            ? lib.lookupFunction<
                Int32 Function(Int64, Int32),
                int Function(int, int)
              >(recovery, isLeaf: true)
            : null,
      );
      final checkRecovery = policy._recovery;
      if (checkRecovery != null &&
          (checkRecovery(2, 0) != 1 ||
              checkRecovery(3, 4) != 0 ||
              checkRecovery(4, 4) != 2 ||
              checkRecovery(3, 3) != 3 ||
              checkRecovery(1, 6) != -1)) {
        throw StateError('LAN direct recovery ABI mismatch');
      }
      final checkChange = policy._change;
      if (checkChange != null &&
          (checkChange(12) != 5 ||
              checkChange(524) != 1 ||
              checkChange(223) != 3 ||
              checkChange(255) != 13 ||
              checkChange(3) != 8 ||
              checkChange(1024) != -1)) {
        throw StateError('Cable interface ABI mismatch');
      }
      final checkContact = policy._contactFile;
      if (checkContact != null &&
          (checkContact(0, -1, 11) != 1 ||
              checkContact(0, -1, 75) != 0 ||
              checkContact(0, -1, 91) != 1 ||
              checkContact(0, -1, 95) != 0 ||
              checkContact(0, -1, 123) != 0)) {
        throw StateError('Cable contact file ABI mismatch');
      }
      final checkFile = policy._file;
      if (checkFile != null &&
          (checkFile(0, -1, 3) != 1 ||
              checkFile(0, -1, 67) != 0 ||
              checkFile(540000000, -1, 95) != 3 ||
              checkFile(540000000, -1, 127) != 2)) {
        throw StateError('Cable file ABI mismatch');
      }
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

  static CableLinkChange change({
    required bool prior,
    required bool oldPingable,
    required bool pingable,
    required bool ipv4,
    required bool ipv6,
    required bool enableIpv6,
    required bool sameAdapter,
    required bool sameV4,
    required bool sameV6,
    required bool initial,
  }) {
    final native = _native?._change;
    if (native != null) {
      final bits = native(
        (prior ? 1 : 0) |
            (oldPingable ? 2 : 0) |
            (pingable ? 4 : 0) |
            (ipv4 ? 8 : 0) |
            (ipv6 ? 16 : 0) |
            (enableIpv6 ? 32 : 0) |
            (sameAdapter ? 64 : 0) |
            (sameV4 ? 128 : 0) |
            (sameV6 ? 256 : 0) |
            (initial ? 512 : 0),
      );
      if (bits < 0 || bits > 15) throw StateError('Invalid cable change');
      return CableLinkChange._(bits);
    }
    final include = ipv4 || enableIpv6 && ipv6;
    final retain =
        include && prior && sameAdapter && sameV4 && (!enableIpv6 || sameV6);
    return CableLinkChange._(
      (include ? 1 : 0) |
          (retain ? 2 : 0) |
          (include && !retain && pingable && !initial ? 4 : 0) |
          (prior && !retain && oldPingable ? 8 : 0),
    );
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

  static CableFilePlan file({
    required int ageUs,
    required int bestUs,
    required bool listed,
    required bool hasPort,
    required bool group,
    required bool ipv4,
    required bool binary,
    required bool cooling,
    required bool groupBinary,
    bool? directBinary,
  }) {
    final native = directBinary == null
        ? _native?._file
        : _native?._contactFile;
    if (native != null) {
      final bits = native(
        ageUs,
        bestUs,
        (listed ? 1 : 0) |
            (hasPort ? 2 : 0) |
            (group ? 4 : 0) |
            (ipv4 ? 8 : 0) |
            (binary ? 16 : 0) |
            (cooling ? 32 : 0) |
            ((directBinary ?? groupBinary) ? 64 : 0),
      );
      if (bits < 0 || bits > 3) throw StateError('Invalid cable file plan');
      return CableFilePlan._(bits);
    }
    if (directBinary != null &&
        (group || !ipv4 || cooling || directBinary && !binary)) {
      return const CableFilePlan._(0);
    }
    if (!listed || !hasPort || (groupBinary && !(group && ipv4 && binary))) {
      return const CableFilePlan._(0);
    }
    final uses = proof(ageUs, 0, group: group);
    final select =
        uses.file &&
        (!groupBinary || !cooling) &&
        (bestUs == -1 || ageUs < bestUs);
    return CableFilePlan._((select ? 1 : 0) | (group && uses.renew ? 2 : 0));
  }

  static DirectRecovery recover(int failures, DirectCheck check) {
    final native = _native?._recovery;
    if (native != null && failures >= 0 && failures <= 0xffffffff) {
      final action = native(failures, check.index);
      if (action < 0 || action >= DirectRecovery.values.length) {
        throw StateError('Invalid LAN direct recovery action');
      }
      return DirectRecovery.values[action];
    }
    if (failures < 2) return DirectRecovery.keep;
    return switch (check) {
      DirectCheck.pending || DirectCheck.cooling => DirectRecovery.keep,
      DirectCheck.idle => DirectRecovery.probe,
      DirectCheck.offline => DirectRecovery.demote,
      DirectCheck.reachable when failures < 4 => DirectRecovery.keep,
      _ => DirectRecovery.switchRoute,
    };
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
