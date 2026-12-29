import 'dart:convert';
import 'dart:ffi';
import 'package:crypto/crypto.dart';

import 'native_library.dart' show conestNativeLibraryCandidates;

enum JoinDevice { ignore, add, refresh, absorb }

typedef _Native = Int32 Function(Uint16);
typedef _Join = int Function(int);
final _join = _load();

_Join? _load() {
  const name = 'conest_history_join_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final call = library.lookupFunction<_Native, _Join>(name, isLeaf: true);
    if (call(0) != 1 ||
        call(3) != 2 ||
        call(257) != 3 ||
        call(273) != 0 ||
        call(512) != -1) {
      throw StateError('History join ABI mismatch.');
    }
    return call;
  }
  return null;
}

bool get nativeHistoryJoinAvailable => _join != null;

JoinDevice joinDevice({
  required bool present,
  required bool sameAnchor,
  required bool reserved,
  required bool ambiguous,
  required bool unavailable,
  required bool linkedElsewhere,
  required bool conflictingAccount,
  required bool children,
  required bool matchingKeys,
}) {
  final call = _join;
  if (call != null) {
    final flags =
        (present ? 1 : 0) |
        (sameAnchor ? 2 : 0) |
        (reserved ? 4 : 0) |
        (ambiguous ? 8 : 0) |
        (unavailable ? 16 : 0) |
        (linkedElsewhere ? 32 : 0) |
        (conflictingAccount ? 64 : 0) |
        (children ? 128 : 0) |
        (matchingKeys ? 256 : 0);
    return JoinDevice.values[call(flags)];
  }
  if (reserved ||
      ambiguous ||
      unavailable ||
      linkedElsewhere ||
      conflictingAccount ||
      children) {
    return JoinDevice.ignore;
  }
  if (!present) {
    return sameAnchor || matchingKeys ? JoinDevice.ignore : JoinDevice.add;
  }
  if (sameAnchor) return JoinDevice.refresh;
  return matchingKeys ? JoinDevice.absorb : JoinDevice.ignore;
}

/// Only a proven exact device match can carry a prior deletion through a
/// roster change. Keep former account names out of wire and history rows.
String deletionOriginBinding({
  required String owner,
  required String ownerKey,
  required String anchor,
  required String account,
  required String accountKey,
  required String device,
  required String encryption,
  required String signing,
}) => base64Encode(
  sha256
      .convert(
        utf8.encode(
          jsonEncode([
            'direct-deletion-origin-v1',
            owner,
            ownerKey,
            anchor,
            account,
            accountKey,
            device,
            encryption,
            signing,
          ]),
        ),
      )
      .bytes,
);

void retainDeletionOrigin(
  Map<String, String> origins,
  String key,
  String account,
  int limit,
) {
  if (account.isEmpty || account.length > 128) return;
  final old = origins[key];
  if (old == null) {
    if (origins.length < limit) origins[key] = account;
  } else if (old != account) {
    origins[key] = '';
  }
}
