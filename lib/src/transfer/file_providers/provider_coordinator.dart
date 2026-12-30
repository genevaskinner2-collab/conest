import 'dart:ffi';
import 'dart:math';
import 'dart:typed_data';

import '../../native_library.dart' show conestNativeLibraryCandidates;
import '../attachment_policy.dart';
import 'provider.dart';

typedef _Native = Int64 Function(Int64, Int64, Int64);
typedef _Step = int Function(int, int, int);
typedef _DestinationNative = Int64 Function(Int64, Int64, Int64, Int64);
typedef _Destination = int Function(int, int, int, int);
typedef _DispatchNative = Int64 Function(Int64, Int64, Int64, Int64, Int64);
typedef _Dispatch = int Function(int, int, int, int, int);
typedef _XmppBytes = int Function(int, int, int, int, int, int);
typedef ProviderWindow = ({int pieces, int timeoutMs});

enum ProviderReadPhase { pending, reading, cancelled, received }

enum ProviderReadEvent { claim, release, cancel, check, commit, receipt }

enum ProviderMailAction { wait, request, send, download }

typedef ProviderMailWindow = ({ProviderMailAction action, int remainingMs});

enum RelayDispatch { stop, waitForChange, initial, stalled, wait }

enum RelayResume { stop, put, query, reuse }

enum RelayRegistrationStep { skip, start, join, busy }

enum RelayReadWindow {
  withdraw,
  ready,
  wait,
  drain,
  drainAndWait;

  bool get draining => this == drain || this == drainAndWait;
  bool get recheck => this == wait || this == drainAndWait;
}

/// Append only. A provider handoff never supplies a recipient receipt.
enum ProviderClaimAction {
  blocked,
  available,
  uncertain,
  accepted,
  otherBinding,
  appendClaim,
  appendAcceptance,
}

/// The first opened native library owns provider policy. Libraries which
/// predate an entry point keep its compatibility policy in Dart.
abstract final class ProviderCoordinator {
  static final _native = _load();
  static bool get isNative => _native != null;
  static bool get nativeClaims => _native?.claim != null;
  static bool get nativeSessions => _native?.session != null;
  static bool get nativeAttempts => _native?.attempt != null;
  static bool get nativeMail => _native?.mail != null;
  static bool get nativeXmpp => _native?.xmpp != null;
  static bool get nativeDispatch => _native?.dispatch != null;
  static bool get nativeDispatchAfter => _native?.dispatchAfter != null;
  static bool get nativePair => _native?.pair != null;
  static bool get nativeSharedPair => _native?.sharedPair != null;
  static bool get nativeResume => _native?.resume != null;
  static bool get nativePrefix => _native?.prefix != null;
  static bool get nativeRegistration => _native?.registration != null;
  static bool get nativeRead => _native?.read != null;
  static bool get nativeMutation => _native?.mutation != null;
  static bool get nativeRecovery => _native?.recovery != null;
  static bool get nativeDestinations => _native?.destinations != null;
  static bool get nativeResumePair => _native?.resumePair != null;

  static ({
    _Step plan,
    _Step retry,
    _Step? claim,
    _Dispatch? session,
    _Destination? attempt,
    _Dispatch? mail,
    _XmppBytes? xmpp,
    _Dispatch? dispatch,
    _Dispatch? dispatchAfter,
    _Step? pair,
    _Step? sharedPair,
    _Dispatch? resume,
    _Dispatch? prefix,
    _Step? registration,
    _Step? read,
    _Destination? mutation,
    _Step? recovery,
    _Destination? destinations,
    _Dispatch? resumePair,
  })?
  _load() {
    const planName = 'conest_provider_plan_v1';
    const retryName = 'conest_provider_retry_v1';
    const claimName = 'conest_provider_claim_v1';
    const sessionName = 'conest_provider_session_v1';
    const attemptName = 'conest_provider_attempt_v1';
    const mailName = 'conest_provider_mail_v1';
    const xmppName = 'conest_provider_xmpp_v1';
    const dispatchName = 'conest_provider_dispatch_v1';
    const dispatchAfterName = 'conest_provider_dispatch_v2';
    const pairName = 'conest_provider_pair_v1';
    const sharedPairName = 'conest_provider_pair_v2';
    const resumeName = 'conest_provider_resume_v1';
    const prefixName = 'conest_provider_prefix_v1';
    const registrationName = 'conest_provider_registration_v1';
    const readName = 'conest_provider_read_v1';
    const mutationName = 'conest_provider_mutation_us_v1';
    const recoveryName = 'conest_provider_recovery_v1';
    const destinationsName = 'conest_provider_destinations_v1';
    const resumePairName = 'conest_provider_resume_pair_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(planName) ||
          !library.providesSymbol(retryName)) {
        return null;
      }
      final plan = library.lookupFunction<_Native, _Step>(
        planName,
        isLeaf: true,
      );
      final retry = library.lookupFunction<_Native, _Step>(
        retryName,
        isLeaf: true,
      );
      if (plan(131088, 90000, 9) != (8 << 32 | 60000) ||
          plan(1, 0, 1) != 0 ||
          retry(0, 2, 300) != 600 ||
          retry(1, 2, 300) != -1) {
        throw StateError('Provider ABI mismatch');
      }
      final claim = library.providesSymbol(claimName)
          ? library.lookupFunction<_Native, _Step>(claimName, isLeaf: true)
          : null;
      if (claim != null &&
          (claim(0, 3, 1) != ProviderClaimAction.appendClaim.index ||
              claim(3, 1, 2) != ProviderClaimAction.appendAcceptance.index ||
              claim(2, 4, 1) != ProviderClaimAction.otherBinding.index ||
              claim(7, 0, 0) != ProviderClaimAction.accepted.index)) {
        throw StateError('Provider claim ABI mismatch');
      }
      final attempt = library.providesSymbol(attemptName)
          ? library.lookupFunction<_DestinationNative, _Destination>(
              attemptName,
              isLeaf: true,
            )
          : null;
      if (attempt != null &&
          (attempt(2, 3, 5, 6) != 3 ||
              attempt(2, 4, 3, 6) != 0 ||
              attempt(2, 3, 8, 6) != 0 ||
              attempt(1, 1, 1, 60001) != 0)) {
        throw StateError('Provider attempt ABI mismatch');
      }
      final session = library.providesSymbol(sessionName)
          ? library.lookupFunction<_DispatchNative, _Dispatch>(
              sessionName,
              isLeaf: true,
            )
          : null;
      if (session != null &&
          (session(0, 0, 0, 0, 0) != 2 ||
              session(1, 1, 0, 0, 0) != 1 ||
              session(1, 2, 0, 0, 0) != 3 ||
              session(1, 3, 0, 0, 1) != 2 ||
              session(1, 4, 0, 1, 2) != 4 ||
              session(3, 5, 1, 1, 2) != 4 ||
              session(1, 4, 1, 2, 2) != 0 ||
              session(3, 5, 2, 1, 3) != 0)) {
        throw StateError('Provider session ABI mismatch');
      }
      final mail = library.providesSymbol(mailName)
          ? library.lookupFunction<_DispatchNative, _Dispatch>(
              mailName,
              isLeaf: true,
            )
          : null;
      if (mail != null &&
          (mail(1, 131072, 15, 0, 0) != (900000 << 2 | 1) ||
              mail(34, 1, 0, 1, 1) != 6 ||
              mail(39, 1, 0, 1, 1) != 7 ||
              mail(50, 1, 0, 1, 1) != 4 ||
              mail(34, 1, 0, 1, 900000) != 0 ||
              mail(2, 1, 0, 0, 0) != 0)) {
        throw StateError('Provider mail ABI mismatch');
      }
      final xmpp = library.providesSymbol(xmppName)
          ? library.lookupFunction<
              Int64 Function(Int64, Int64, Int64, Int64, Int64, Int64),
              _XmppBytes
            >(xmppName, isLeaf: true)
          : null;
      if (xmpp != null &&
          (xmpp(1, 131072, 1, 17, 15, 900000) != 17 ||
              xmpp(131073, 131072, 2, 131105, 0, 1) != 131105 ||
              xmpp(131073, 131072, 2, 131104, 0, 1) != 0 ||
              xmpp(1, 131072, 1, 17, 16, 1) != 0 ||
              xmpp(1, 131072, 1, 17, 0, 0) != 0)) {
        throw StateError('Provider XMPP ABI mismatch');
      }
      final dispatch = library.providesSymbol(dispatchName)
          ? library.lookupFunction<_DispatchNative, _Dispatch>(
              dispatchName,
              isLeaf: true,
            )
          : null;
      if (dispatch != null &&
          (dispatch(8, 8, 0, 0, 10) != 0 ||
              dispatch(8, 0, 1, 0, 10) != -1 ||
              dispatch(8, 0, 0, 0, 10) != -2 ||
              dispatch(8, 1, 0, 10, 10) != -3 ||
              dispatch(8, 1, 0, 2, 10) != 8)) {
        throw StateError('Provider dispatch ABI mismatch');
      }
      final dispatchAfter = library.providesSymbol(dispatchAfterName)
          ? library.lookupFunction<_DispatchNative, _Dispatch>(
              dispatchAfterName,
              isLeaf: true,
            )
          : null;
      if (dispatchAfter != null &&
          (dispatchAfter(8, 8, 120, 0, 10) != 0 ||
              dispatchAfter(8, 0, -1, 0, 10) != -1 ||
              dispatchAfter(8, 0, 0, 0, 10) != -2 ||
              dispatchAfter(8, 1, 0, 10, 10) != -3 ||
              dispatchAfter(8, 0, 120, 2, 10) != 120 ||
              dispatchAfter(8, 1, 3, 2, 10) != 8)) {
        throw StateError('Relay pause ABI mismatch');
      }
      final pair = library.providesSymbol(pairName)
          ? library.lookupFunction<_Native, _Step>(pairName, isLeaf: true)
          : null;
      if (pair != null &&
          (pair(1, -1, 0) != 1 ||
              pair(3, 2, 0) != (1 << 32 | 3) ||
              pair(3, 2, 1) != (3 << 32 | 1) ||
              pair(1, 1, 0) != 0)) {
        throw StateError('Provider destination ABI mismatch');
      }
      final sharedPair = library.providesSymbol(sharedPairName)
          ? library.lookupFunction<_Native, _Step>(sharedPairName, isLeaf: true)
          : null;
      if (sharedPair != null &&
          (sharedPair(3, 6, 0) != (3 << 32 | 2) ||
              sharedPair(3, 6, 2) != (2 << 32 | 1) ||
              sharedPair(1, 2, 0) != 0)) {
        throw StateError('Shared provider destination ABI mismatch');
      }
      final mutation = library.providesSymbol(mutationName)
          ? library.lookupFunction<_DestinationNative, _Destination>(
              mutationName,
              isLeaf: true,
            )
          : null;
      if (mutation != null &&
          (mutation(1, 21000, 20000, 2000) != 0 ||
              mutation(2, 21000, 20000, 2000) != 1000 ||
              mutation(15, 21000, 20000, 500) != 500 ||
              mutation(15, 20, 20, 500) != 0 ||
              mutation(258, 21000, 20000, 500) != 0)) {
        throw StateError('Relay file grant ABI mismatch');
      }
      final destinations = library.providesSymbol(destinationsName)
          ? library.lookupFunction<_DestinationNative, _Destination>(
              destinationsName,
              isLeaf: true,
            )
          : null;
      if (destinations != null &&
          (destinations(5, 0, 0, 1) != (4 << 32 | 3) ||
              destinations(5, 0, 2, 1) != (2 << 32 | 1) ||
              destinations(5, 4, 0, 1) != (3 << 32 | 2) ||
              destinations(1, 0, 2, 0) != 0)) {
        throw StateError('Relay failover ABI mismatch');
      }
      final resumePair = library.providesSymbol(resumePairName)
          ? library.lookupFunction<_DispatchNative, _Dispatch>(
              resumePairName,
              isLeaf: true,
            )
          : null;
      if (resumePair != null &&
          (resumePair(5, 0, 8, 0, 0) != (1 << 32 | 4) ||
              resumePair(5, 6, 12, -1, 0) != (2 << 32 | 3) ||
              resumePair(4, 8, 4, -1, 0) != (3 << 32 | 4) ||
              resumePair(1, 0, 2, 0, 0) != 0)) {
        throw StateError('Relay resume ranking ABI mismatch');
      }
      final resume = library.providesSymbol(resumeName)
          ? library.lookupFunction<_DispatchNative, _Dispatch>(
              resumeName,
              isLeaf: true,
            )
          : null;
      if (resume != null &&
          (resume(69, 64, 1, 3, 0) != (69 << 32 | 64) ||
              resume(69, 1, 1, 3, 2) != -2 ||
              resume(69, 1, 0, 3, 2) != 0 ||
              resume(69, 1, 1, 2, 2) != -1)) {
        throw StateError('Relay resume ABI mismatch');
      }
      final prefix = library.providesSymbol(prefixName)
          ? library.lookupFunction<_DispatchNative, _Dispatch>(
              prefixName,
              isLeaf: true,
            )
          : null;
      const piece = 128 * 1024;
      if (prefix != null &&
          (prefix(piece * 65, piece, 65, 0, 0) != 64 ||
              prefix(piece * 65, piece, 65, 0, 64) != 8 << 32 ||
              prefix(piece * 65, piece, 65, 63, 64) != 1 << 32 ||
              prefix(piece * 65, piece, 65, 64, 64) != 0 ||
              prefix(piece * 65, piece, 65, 0, 63) != -1)) {
        throw StateError('Relay upload checkpoint ABI mismatch');
      }
      final recovery = library.providesSymbol(recoveryName)
          ? library.lookupFunction<_Native, _Step>(recoveryName, isLeaf: true)
          : null;
      if (recovery != null &&
          (recovery(1, 1, 3) != 2 ||
              recovery(1, 1, 2) != 1 ||
              recovery(2, 2, 1) != 1 ||
              recovery(2, 2, 2) != 2 ||
              recovery(2, 0, 3) != 0 ||
              recovery(3, 2, 2) != 0)) {
        throw StateError('Relay recovery ABI mismatch');
      }
      final registration = library.providesSymbol(registrationName)
          ? library.lookupFunction<_Native, _Step>(
              registrationName,
              isLeaf: true,
            )
          : null;
      if (registration != null &&
          (registration(0, 0, 0) != 1 ||
              registration(3, -1, 0) != 0 ||
              registration(4, 0, 0) != 3 ||
              registration(12, 0, 0) != 2 ||
              registration(16, 0, 0) != -1)) {
        throw StateError('Relay registration ABI mismatch');
      }
      final read = library.providesSymbol(readName)
          ? library.lookupFunction<_Native, _Step>(readName, isLeaf: true)
          : null;
      if (read != null &&
          (read(1, 0, 0) != RelayReadWindow.ready.index ||
              read(1, 0, 1) != RelayReadWindow.wait.index ||
              read(7, 1, 1) != RelayReadWindow.drain.index ||
              read(7, 2, 1) != RelayReadWindow.drainAndWait.index ||
              read(6, 2, 1) != RelayReadWindow.withdraw.index ||
              read(7, 0, 0) != RelayReadWindow.withdraw.index)) {
        throw StateError('Relay read window ABI mismatch');
      }
      return (
        plan: plan,
        retry: retry,
        claim: claim,
        session: session,
        attempt: attempt,
        mail: mail,
        xmpp: xmpp,
        dispatch: dispatch,
        dispatchAfter: dispatchAfter,
        pair: pair,
        sharedPair: sharedPair,
        resume: resume,
        prefix: prefix,
        registration: registration,
        read: read,
        mutation: mutation,
        recovery: recovery,
        destinations: destinations,
        resumePair: resumePair,
      );
    }
    return null;
  }

  /// One transient reader per object. A local receipt is valid only through
  /// offer expiry. The earlier attempt timeout applies to reads and commits.
  static ProviderReadPhase? advanceRead(
    ProviderReadPhase phase,
    ProviderReadEvent event, {
    int observedMs = 0,
    int nowMs = 0,
    int deadlineMs = 0,
  }) {
    final native = _native?.session;
    if (native != null) {
      final next = native(
        phase.index,
        event.index,
        observedMs,
        nowMs,
        deadlineMs,
      );
      if (next == 0) return null;
      if (next < 1 || next > ProviderReadPhase.values.length) {
        throw StateError('Invalid provider session phase');
      }
      return ProviderReadPhase.values[next - 1];
    }

    // Components predating the read lifecycle expose the byte plan only.
    if (observedMs < 0 || nowMs < 0 || deadlineMs < 0) return null;
    final current = observedMs <= nowMs && nowMs < deadlineMs;
    return switch (event) {
      ProviderReadEvent.claim when phase == ProviderReadPhase.pending =>
        ProviderReadPhase.reading,
      ProviderReadEvent.release when phase == ProviderReadPhase.reading =>
        ProviderReadPhase.pending,
      ProviderReadEvent.cancel
          when phase == ProviderReadPhase.pending ||
              phase == ProviderReadPhase.reading =>
        ProviderReadPhase.cancelled,
      ProviderReadEvent.check
          when phase == ProviderReadPhase.reading && current =>
        phase,
      ProviderReadEvent.commit
          when phase == ProviderReadPhase.reading && current =>
        ProviderReadPhase.received,
      ProviderReadEvent.receipt
          when phase == ProviderReadPhase.received && current =>
        phase,
      _ => null,
    };
  }

  /// Carry one observed clock from the first review through the last read.
  /// A later wall-clock correction cannot revive an earlier decision.
  static bool Function(int) reviewDeadline({
    required int openedMs,
    required int expiresAtMs,
  }) {
    int? observed = openedMs;
    return (nowMs) {
      final previous = observed;
      if (previous == null) return false;
      final next = advanceRead(
        ProviderReadPhase.reading,
        ProviderReadEvent.check,
        observedMs: previous,
        nowMs: nowMs,
        deadlineMs: expiresAtMs,
      );
      observed = next == ProviderReadPhase.reading ? nowMs : null;
      return observed != null;
    };
  }

  static const xmppLifetimeMs = 15 * 60 * 1000;

  /// Complete object size under the selected service's advertised limit.
  /// Zero refuses a malformed file, expired reference or full notice queue.
  static int xmppBytes(
    int size,
    int block,
    int count, {
    int advertisedLimit = ProviderDescriptor.maxBytes,
    int occupied = 0,
    int remainingMs = xmppLifetimeMs,
  }) {
    final xmpp = _native?.xmpp;
    if (xmpp != null) {
      final bytes = xmpp(
        size,
        block,
        count,
        advertisedLimit,
        occupied,
        remainingMs,
      );
      if (bytes != 0 &&
          (bytes < 1 ||
              bytes > min(advertisedLimit, ProviderDescriptor.maxBytes) ||
              bytes != size + count * 16)) {
        throw StateError('Invalid XMPP object size');
      }
      return bytes;
    }

    // Older components validate direct pieces individually.
    if (count < 1 ||
        count > 32 ||
        occupied < 0 ||
        occupied >= 16 ||
        remainingMs < 1 ||
        remainingMs > xmppLifetimeMs ||
        AttachmentPolicy.retainedPieceBytes(size, block, count, count - 1) <=
            0) {
      return 0;
    }
    final bytes = size + count * 16;
    return bytes <= min(advertisedLimit, ProviderDescriptor.maxBytes)
        ? bytes
        : 0;
  }

  /// The account owner checks the authenticated direct offer and selected
  /// mailbox. Only a fresh receiver review can begin a request lifetime.
  /// Wait keeps existing work alive without authorizing another handoff.
  static ProviderMailWindow? mailWindow({
    required bool receiver,
    required bool requested,
    required bool announced,
    required bool active,
    required bool attempted,
    required int plainBytes,
    required int otherRequests,
    required int elapsedMs,
    required int? remainingMs,
  }) {
    final native = _native?.mail;
    if (native != null) {
      final flags =
          (receiver ? 1 : 0) |
          (requested ? 2 : 0) |
          (announced ? 4 : 0) |
          (active ? 8 : 0) |
          (attempted ? 16 : 0) |
          (remainingMs != null ? 32 : 0);
      final result = native(
        flags,
        plainBytes,
        otherRequests,
        elapsedMs,
        remainingMs ?? 0,
      );
      if (result == 0) return null;
      final left = result >> 2;
      if (left <= 0 ||
          left > 900000 ||
          (remainingMs != null && left != remainingMs)) {
        throw StateError('Invalid provider mail lifetime');
      }
      return (action: ProviderMailAction.values[result & 3], remainingMs: left);
    }

    // Older components have the generic window and claim policy only.
    const lifetime = 15 * 60 * 1000;
    final left = remainingMs ?? lifetime;
    if (plainBytes <= 0 ||
        plainBytes > 131072 ||
        otherRequests < 0 ||
        otherRequests >= 16 ||
        (remainingMs == null && requested) ||
        left <= 0 ||
        elapsedMs < 0 ||
        elapsedMs > lifetime - left) {
      return null;
    }
    if (receiver) {
      if (attempted || (active && !announced) || (announced && !requested)) {
        return null;
      }
      final action = !requested
          ? ProviderMailAction.request
          : announced && !active
          ? ProviderMailAction.download
          : ProviderMailAction.wait;
      return (action: action, remainingMs: left);
    }
    if (!requested || announced) return null;
    return (
      action: active || attempted
          ? ProviderMailAction.wait
          : ProviderMailAction.send,
      remainingMs: left,
    );
  }

  /// Never issue a new GET while the server is paused. Existing authorized
  /// leases can finish. No wakeup can extend an expired grant.
  static RelayReadWindow readWindow({
    required bool authorized,
    required bool pending,
    required int? remainingMs,
    required Duration? pause,
  }) {
    final us = pause?.inMicroseconds ?? 0;
    final read = _native?.read;
    if (read != null) {
      final action = read(
        (authorized ? 1 : 0) |
            (pending ? 2 : 0) |
            (remainingMs != null ? 4 : 0),
        remainingMs ?? 0,
        us,
      );
      if (action < 0 || action >= RelayReadWindow.values.length) {
        throw StateError('Invalid relay read window');
      }
      return RelayReadWindow.values[action];
    }
    if (!authorized || us < 0 || (remainingMs != null && remainingMs <= 0)) {
      return RelayReadWindow.withdraw;
    }
    if (us == 0) return RelayReadWindow.ready;
    final recheck = remainingMs == null || (us - 1) ~/ 1000 + 1 < remainingMs;
    if (pending) {
      return recheck ? RelayReadWindow.drainAndWait : RelayReadWindow.drain;
    }
    return recheck ? RelayReadWindow.wait : RelayReadWindow.withdraw;
  }

  /// A missing or expired observation takes the ordinary PUT path. Only a
  /// matching positive reply for the current lease can avoid sending bytes.
  static (RelayResume, int, int) resume({
    required int count,
    required int index,
    required int remainingMs,
    required bool authorized,
    required bool sameObject,
    required bool? held,
  }) {
    const stop = (RelayResume.stop, 0, 0);
    const put = (RelayResume.put, 0, 0);
    const reuse = (RelayResume.reuse, 0, 0);
    final native = _native?.resume;
    if (native == null) {
      if (!authorized || count > 16384 || index < 0 || index >= count) {
        return stop;
      }
      if (!sameObject || remainingMs <= 0) return put;
      if (held != null) return held ? reuse : put;
      final start = index ~/ 64 * 64;
      return (RelayResume.query, start, min(count, start + 64));
    }
    final result = native(
      count,
      index,
      remainingMs,
      (authorized ? 1 : 0) | (sameObject ? 2 : 0),
      held == null
          ? 0
          : held
          ? 2
          : 1,
    );
    if (result == 0) return put;
    if (result == -2) return reuse;
    if (result == -1) return stop;
    final start = result & 0xffffffff;
    final end = result >> 32;
    if (start > index || end <= index || end > count || end - start > 64) {
      throw StateError('Invalid relay resume range');
    }
    return (RelayResume.query, start, end);
  }

  /// Next durable prefix and maximum read-ahead for checking that prefix.
  /// A completed upload must use the separate publication path.
  static ({int next, int batch})? uploadPrefix({
    required int bytes,
    required int block,
    required int count,
    required int index,
    required int saved,
  }) {
    final native = _native?.prefix;
    if (native != null) {
      final result = native(bytes, block, count, index, saved);
      if (result < 0) return null;
      final next = result & 0xffffffff;
      final batch = result >> 32;
      if ((next != 0 && (next <= max(index, saved) || next >= count)) ||
          batch > 8 ||
          (batch != 0 && index + batch > saved)) {
        throw StateError('Invalid relay upload checkpoint');
      }
      return (next: next, batch: batch);
    }
    if (block <= 0 ||
        block > ProviderDescriptor.maxBytes - 16 ||
        count < 1 ||
        count > 16384 ||
        bytes <= (count - 1) * block ||
        bytes > count * block ||
        index < 0 ||
        index >= count ||
        saved < 0 ||
        saved >= count) {
      return null;
    }
    final stride = max(
      (8 * 1024 * 1024 + block - 1) ~/ block,
      (count + 15) ~/ 16,
    );
    if (saved % stride != 0) return null;
    final boundary = (max(index, saved) ~/ stride + 1) * stride;
    final batch = min(8, (1024 * 1024 + 8 * 16) ~/ (block + 16));
    return (
      next: boundary < count ? boundary : 0,
      batch: (saved - index).clamp(0, batch),
    );
  }

  static (int, int?) _unpackPair(int count, int packed) {
    final first = (packed & 0xffffffff) - 1;
    final spare = (packed >> 32) - 1;
    if (first < 0 ||
        first >= count ||
        spare >= count ||
        spare == first ||
        (count == 1 ? spare != -1 : spare < 0)) {
      throw StateError('Invalid provider destination.');
    }
    return (first, spare < 0 ? null : spare);
  }

  /// Prefer mutually usable destinations in both slots. Remote hints can
  /// rank the caller's authenticated local candidates but never add one.
  static (int, int?) sharedRelayPair<T>(
    List<T> candidates,
    bool Function(T) known,
    int failures, {
    bool Function(T)? hasAlias,
    bool Function(T)? reusable,
  }) {
    final count = candidates.length;
    if (count == 0 || failures < 0) {
      throw RangeError('Invalid relay candidates.');
    }
    final choose = hasAlias == null ? _native?.sharedPair : null;
    final destinations = hasAlias == null ? null : _native?.destinations;
    final resume = reusable == null ? null : _native?.resumePair;
    final native = reusable != null
        ? resume != null
        : choose != null || destinations != null;
    if (native && count <= 63) {
      var mask = 0;
      var aliases = 0;
      var saved = 0;
      for (var i = 0; i < count; i++) {
        if (known(candidates[i])) mask |= 1 << i;
        if (hasAlias?.call(candidates[i]) == true) aliases |= 1 << i;
        if (reusable?.call(candidates[i]) == true) saved |= 1 << i;
      }
      if (resume != null) {
        return _unpackPair(
          count,
          resume(count, mask, saved, hasAlias == null ? -1 : aliases, failures),
        );
      }
      final selected = destinations == null
          ? choose!(count, mask, failures)
          : destinations(count, mask, aliases, failures);
      return _unpackPair(count, selected);
    }
    final ordered = <int>[];
    final other = <int>[];
    final newShared = reusable == null ? ordered : <int>[];
    final newLocal = reusable == null ? other : <int>[];
    for (var i = 0; i < count; i++) {
      final saved = reusable?.call(candidates[i]) ?? false;
      if (known(candidates[i])) {
        (saved ? ordered : newShared).add(i);
      } else {
        (saved ? other : newLocal).add(i);
      }
    }
    if (reusable != null) ordered.addAll(newShared);
    final mutual = ordered.length;
    ordered.addAll(other);
    if (reusable != null) ordered.addAll(newLocal);
    if (hasAlias != null) {
      if (count == 1) return (ordered.first, null);
      final original = (ordered.first, ordered[1]);
      if (count == 2 || failures == 0) return original;
      final alternate =
          hasAlias(candidates[ordered.first]) ||
          hasAlias(candidates[ordered[1]]);
      final round = failures - (alternate ? 1 : 0);
      if (round == 0) return original;
      if (mutual == 0 || mutual == count) {
        final at = (round % count) * 2 % count;
        return (ordered[at], ordered[(at + 1) % count]);
      }
      final next = 1 + round % (count - 1);
      final retained = (round - 1) % mutual;
      return (ordered[next], ordered[retained == next ? 0 : retained]);
    }
    final (first, spare) = relayPair(count, -1, failures);
    return (ordered[first], spare == null ? null : ordered[spare]);
  }

  /// Select only within the caller's ordered, authenticated destinations.
  static (int, int?) relayPair(int count, int shared, int failures) {
    if (count < 1 ||
        count > 0x7fffffff ||
        shared < -1 ||
        shared >= count ||
        failures < 0) {
      throw RangeError('Invalid relay candidates.');
    }
    final packed = _native?.pair?.call(count, shared, failures);
    if (packed != null) return _unpackPair(count, packed);
    if (count == 1) return (0, null);
    final preferred = shared < 0 ? 0 : shared;
    final rank = failures % count;
    if (rank == 0) return (preferred, preferred == 0 ? 1 : 0);
    return (rank <= preferred ? rank - 1 : rank, preferred);
  }

  /// [served] counts distinct blocks shipped on any route. The sender
  /// still requires a separate recipient receipt for final completion.
  static ({RelayDispatch action, Duration wait}) relayDispatch({
    required int total,
    required int served,
    required bool blocked,
    required Duration idle,
    required Duration stall,
    Duration availableAfter = Duration.zero,
  }) {
    final elapsed = max(0, idle.inMilliseconds);
    final threshold = stall.inMilliseconds;
    // Round up to avoid repeatedly waking for the last fraction of a ms.
    final delay = availableAfter <= Duration.zero
        ? 0
        : 1 + (availableAfter.inMicroseconds - 1) ~/ 1000;
    final dispatchAfter = _native?.dispatchAfter;
    final dispatch = _native?.dispatch;
    int result;
    if (dispatchAfter != null) {
      result = dispatchAfter(
        total,
        served,
        blocked ? -1 : delay,
        elapsed,
        threshold,
      );
    } else if (dispatch != null) {
      result = dispatch(total, served, blocked ? 1 : 0, elapsed, threshold);
    } else if (total <= 0 ||
        total > 16384 ||
        served < 0 ||
        served >= total ||
        threshold < 0) {
      result = 0;
    } else if (blocked) {
      result = -1;
    } else if (served == 0) {
      result = -2;
    } else {
      result = elapsed >= threshold ? -3 : threshold - elapsed;
    }
    if (dispatchAfter == null &&
        delay > 0 &&
        (result == -2 || result == -3 || result > 0)) {
      result = max(result, delay);
    }
    return switch (result) {
      0 => (action: RelayDispatch.stop, wait: Duration.zero),
      -1 => (action: RelayDispatch.waitForChange, wait: Duration.zero),
      -2 => (action: RelayDispatch.initial, wait: Duration.zero),
      -3 => (action: RelayDispatch.stalled, wait: Duration.zero),
      > 0 when result <= max(threshold, delay) => (
        action: RelayDispatch.wait,
        wait: Duration(milliseconds: result),
      ),
      _ => throw StateError('Invalid relay dispatch'),
    };
  }

  /// The vault supplies facts about one cumulative ledger under its write
  /// lock. A renewed offer can block a duplicate without inheriting the
  /// original account's handoff or the original transfer's completion.
  static ProviderClaimAction claimAction({
    required bool exact,
    required bool related,
    required bool accepted,
    required bool scoped,
    required bool ownerMatches,
    required int free,
    bool reserve = false,
    bool confirm = false,
  }) {
    const blocked = ProviderClaimAction.blocked;
    if (free < 0 || (reserve && confirm)) return blocked;
    final native = _native?.claim;
    if (native != null) {
      final facts =
          (exact ? 1 : 0) |
          (related ? 2 : 0) |
          (accepted ? 4 : 0) |
          (scoped ? 8 : 0) |
          (ownerMatches ? 16 : 0);
      final code = native(
        facts,
        free,
        reserve
            ? 1
            : confirm
            ? 2
            : 0,
      );
      if (code < 0 || code >= ProviderClaimAction.values.length) return blocked;
      return ProviderClaimAction.values[code];
    }
    if ((ownerMatches && (!scoped || !exact)) ||
        (accepted && (!exact || !related))) {
      return blocked;
    }
    if (!exact) {
      if (related) return ProviderClaimAction.otherBinding;
      if (confirm) return blocked;
      if (!reserve) return ProviderClaimAction.available;
      return free >= (scoped ? 3 : 2)
          ? ProviderClaimAction.appendClaim
          : blocked;
    }
    if (scoped && !ownerMatches) return ProviderClaimAction.otherBinding;
    if (accepted) return ProviderClaimAction.accepted;
    if (!confirm) return ProviderClaimAction.uncertain;
    return related && free > 0 ? ProviderClaimAction.appendAcceptance : blocked;
  }

  /// An authenticated relay still enforces the grant. These advertised
  /// bounds can only narrow the local operation before dispatch.
  static Duration? mutationWindow({
    required int scope,
    required int expiryUs,
    required int nowUs,
    required Duration timeout,
  }) {
    final limit = timeout.inMicroseconds;
    final native = _native?.mutation;
    final int clipped;
    if (native != null) {
      clipped = native(scope, expiryUs, nowUs, limit);
    } else {
      if (scope < 0 ||
          scope > 255 ||
          scope & 2 == 0 ||
          nowUs < 0 ||
          expiryUs <= nowUs ||
          expiryUs > 8640000000000000000 ||
          limit <= 0) {
        return null;
      }
      clipped = min(limit, expiryUs - nowUs);
    }
    if (clipped <= 0 || clipped > limit) return null;
    return clipped == limit ? timeout : Duration(microseconds: clipped);
  }

  /// Only an explicit registration omits expiry. Automatic renewal
  /// requires a prior grant and shares the existing hourly cooldown.
  static RelayRegistrationStep registration({
    Duration? remaining,
    Duration? sinceAttempt,
    required bool pending,
    bool sameRequest = false,
  }) {
    final native = _native?.registration;
    if (native != null) {
      final code = native(
        (remaining != null ? 1 : 0) |
            (remaining != null && sinceAttempt != null ? 2 : 0) |
            (pending ? 4 : 0) |
            (pending && sameRequest ? 8 : 0),
        remaining?.inMicroseconds ?? 0,
        sinceAttempt?.inMicroseconds ?? 0,
      );
      if (code < 0 || code >= RelayRegistrationStep.values.length) {
        throw StateError('Invalid relay registration decision');
      }
      return RelayRegistrationStep.values[code];
    }
    if (remaining != null &&
        (pending ||
            remaining > const Duration(days: 3) ||
            (sinceAttempt != null &&
                sinceAttempt < const Duration(hours: 1)))) {
      return RelayRegistrationStep.skip;
    }
    if (!pending) return RelayRegistrationStep.start;
    return sameRequest
        ? RelayRegistrationStep.join
        : RelayRegistrationStep.busy;
  }

  /// Bound all concurrent reads for a file by the largest sealed piece.
  /// Only the offer owner knows the remaining lifetime on restart.
  static ProviderWindow? plan({
    required int sealedBytes,
    required int remainingMs,
    int slots = 1,
  }) {
    final native = _native;
    if (native == null) {
      if (sealedBytes <= 0 ||
          sealedBytes > ProviderDescriptor.maxBytes ||
          remainingMs <= 0 ||
          slots <= 0) {
        return null;
      }
      return (
        pieces: min(min(8, slots), ProviderDescriptor.maxBytes ~/ sealedBytes),
        timeoutMs: min(60000, remainingMs),
      );
    }
    final result = native.plan(sealedBytes, remainingMs, slots);
    if (result == 0) return null;
    final pieces = result >> 32;
    final timeout = result & 0xffffffff;
    if (pieces < 1 ||
        pieces > min(8, slots) ||
        sealedBytes < 1 ||
        sealedBytes > ProviderDescriptor.maxBytes ~/ pieces ||
        timeout < 1 ||
        timeout > min(60000, remainingMs)) {
      throw StateError('Invalid provider window');
    }
    return (pieces: pieces, timeoutMs: timeout);
  }

  /// Remaining time in one admitted command. No later stage can reset
  /// the timeout already bounded by the owner and the offer.
  static int attemptLeft({
    required int openedMs,
    required int observedMs,
    required int nowMs,
    required int timeoutMs,
  }) {
    final native = _native?.attempt;
    if (native != null) {
      final value = native(openedMs, observedMs, nowMs, timeoutMs);
      if (value != 0 && (value < 0 || value > min(60000, timeoutMs))) {
        throw StateError('Invalid provider attempt lifetime');
      }
      return value;
    }

    // Older components provide the initial plan only.
    if (openedMs < 0 ||
        observedMs < openedMs ||
        nowMs < observedMs ||
        timeoutMs <= 0 ||
        timeoutMs > 60000) {
      return 0;
    }
    return max(0, timeoutMs - (nowMs - openedMs));
  }

  /// Only for a content-addressed PUT with the original read secret.
  /// SMTP and other potentially accepted commands require reconciliation.
  static Duration? retryBlob(int attempts, Duration base) {
    final milliseconds = base.inMilliseconds;
    final native = _native;
    if (native == null) {
      if (attempts <= 0 || attempts >= 5 || milliseconds < 0) return null;
      return Duration(
        milliseconds: min(600000, min(600000, milliseconds) << (attempts - 1)),
      );
    }
    final wait = native.retry(0, attempts, milliseconds);
    if (wait == -1) return null;
    if (wait < 0 || wait > 600000 || attempts <= 0 || attempts >= 5) {
      throw StateError('Invalid provider retry');
    }
    return Duration(milliseconds: wait);
  }

  /// At most one initial read per eligible replica. A verified prefix
  /// permits overlap on a healthy relay under the same byte budget.
  static int recoverySlots({
    required int available,
    required int ready,
    required bool proven,
    required bool parallel,
  }) {
    final native = _native?.recovery;
    if (native != null) {
      final slots = native(
        available,
        ready,
        (proven ? 1 : 0) | (parallel ? 2 : 0),
      );
      if (slots < 0 || slots > (parallel ? 2 : 1)) {
        throw StateError('Invalid relay recovery window');
      }
      return slots;
    }
    if (available < 1 ||
        available > 2 ||
        ready < 0 ||
        ready > available ||
        (proven && ready == 0)) {
      return 0;
    }
    return parallel && (ready == 2 || proven) ? 2 : 1;
  }

  /// Stream an authenticated private spool back to sequential storage.
  /// An interrupted batch drains all outstanding reads without publishing
  /// a partial batch or opening another. The owner rechecks authorization
  /// immediately before each read and write.
  static Future<void> restoreSpool({
    required int count,
    required int sealedBytes,
    required int Function() slots,
    required Future<Uint8List> Function(int index) read,
    required Future<void> Function(Uint8List bytes) write,
  }) async {
    if (count < 1 || count > 16384) throw StateError('Invalid spool size');
    var index = 0;
    while (index < count) {
      final window = plan(
        sealedBytes: sealedBytes,
        remainingMs: 60000,
        slots: min(2, slots()),
      );
      if (window == null) throw StateError('No relay copy available');
      final end = min(index + window.pieces, count);
      if (end == index + 1) {
        await write(await read(index));
      } else {
        final batch = await Future.wait([
          for (var i = index; i < end; i++)
            Future<Uint8List>.sync(() => read(i)),
        ]);
        for (final bytes in batch) {
          await write(bytes);
        }
      }
      index = end;
    }
  }
}
