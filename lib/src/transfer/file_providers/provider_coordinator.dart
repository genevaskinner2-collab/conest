import 'dart:ffi';
import 'dart:math';

import '../../native_library.dart' show conestNativeLibraryCandidates;
import 'provider.dart';

typedef _Native = Int64 Function(Int64, Int64, Int64);
typedef _Step = int Function(int, int, int);
typedef ProviderWindow = ({int pieces, int timeoutMs});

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

/// The first opened native library owns both decisions. Libraries which
/// predate the pair of entry points keep the same bounds in Dart.
abstract final class ProviderCoordinator {
  static final _native = _load();
  static bool get isNative => _native != null;
  static bool get nativeClaims => _native?.claim != null;

  static ({_Step plan, _Step retry, _Step? claim})? _load() {
    const planName = 'conest_provider_plan_v1';
    const retryName = 'conest_provider_retry_v1';
    const claimName = 'conest_provider_claim_v1';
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
      return (plan: plan, retry: retry, claim: claim);
    }
    return null;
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
}
