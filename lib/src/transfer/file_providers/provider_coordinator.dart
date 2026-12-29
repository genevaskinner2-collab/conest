import 'dart:ffi';
import 'dart:math';
import 'dart:typed_data';

import '../../native_library.dart' show conestNativeLibraryCandidates;
import 'provider.dart';

typedef _Native = Int64 Function(Int64, Int64, Int64);
typedef _Step = int Function(int, int, int);
typedef _DispatchNative = Int64 Function(Int64, Int64, Int64, Int64, Int64);
typedef _Dispatch = int Function(int, int, int, int, int);
typedef ProviderWindow = ({int pieces, int timeoutMs});

enum RelayDispatch { stop, waitForChange, initial, stalled, wait }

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
  static bool get nativeDispatch => _native?.dispatch != null;

  static ({_Step plan, _Step retry, _Step? claim, _Dispatch? dispatch})?
  _load() {
    const planName = 'conest_provider_plan_v1';
    const retryName = 'conest_provider_retry_v1';
    const claimName = 'conest_provider_claim_v1';
    const dispatchName = 'conest_provider_dispatch_v1';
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
      return (plan: plan, retry: retry, claim: claim, dispatch: dispatch);
    }
    return null;
  }

  /// [served] counts distinct blocks shipped on any route. The sender
  /// still requires a separate recipient receipt for final completion.
  static ({RelayDispatch action, Duration wait}) relayDispatch({
    required int total,
    required int served,
    required bool blocked,
    required Duration idle,
    required Duration stall,
  }) {
    final elapsed = max(0, idle.inMilliseconds);
    final threshold = stall.inMilliseconds;
    final dispatch = _native?.dispatch;
    final int result;
    if (dispatch != null) {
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
    return switch (result) {
      0 => (action: RelayDispatch.stop, wait: Duration.zero),
      -1 => (action: RelayDispatch.waitForChange, wait: Duration.zero),
      -2 => (action: RelayDispatch.initial, wait: Duration.zero),
      -3 => (action: RelayDispatch.stalled, wait: Duration.zero),
      > 0 when result <= threshold => (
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
