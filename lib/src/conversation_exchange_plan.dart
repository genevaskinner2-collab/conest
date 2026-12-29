import 'dart:ffi';
import 'native_library.dart' show conestNativeLibraryCandidates;

enum ContactExchange {
  ignore,
  request,
  answer,
  profile,
  implied,
  accepted,
  declined,
}

typedef _Native = Int32 Function(Uint8, Uint16);
typedef _PendingNative = Int32 Function(Uint8, Uint64);
typedef _Policy = int Function(int, int);
typedef _Api = ({_Policy plan, _Policy fields, _Policy pending});
final _api = _load();

_Api? _load() {
  const plan = 'conest_contact_exchange_v1';
  const fields = 'conest_contact_exchange_fields_v1';
  const pending = 'conest_contact_pending_requests_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(plan) ||
        !library.providesSymbol(fields) ||
        !library.providesSymbol(pending)) {
      return null;
    }
    final api = (
      plan: library.lookupFunction<_Native, _Policy>(plan, isLeaf: true),
      fields: library.lookupFunction<_Native, _Policy>(fields, isLeaf: true),
      pending: library.lookupFunction<_PendingNative, _Policy>(
        pending,
        isLeaf: true,
      ),
    );
    if (api.plan(0, 1) != 1 ||
        api.plan(0, 13) != 2 ||
        api.plan(0, 15) != 3 ||
        api.plan(0, 559) != 4 ||
        api.plan(1, 687) != 5 ||
        api.plan(2, 687) != 6 ||
        api.plan(2, 559) != 0 ||
        api.fields(2, 1) != 0 ||
        api.fields(0, 2) != 2 ||
        api.fields(0, 3) != 7 ||
        api.pending(20, 0) != 0xffffe ||
        api.pending(1, 4) != -1 ||
        api.pending(3, 49) != 4) {
      throw StateError('Contact exchange ABI mismatch.');
    }
    return api;
  }
  return null;
}

bool get nativeExchangeAvailable => _api != null;

int _response(String? response) => switch (response) {
  null => 0,
  'accepted' => 1,
  'declined' => 2,
  _ => 3,
};

ContactExchange exchangePlan({
  required String? response,
  required bool current,
  required bool authenticated,
  required bool known,
  required bool pinned,
  required bool blocked,
  required bool waiting,
  required bool closed,
  required bool matched,
  required bool retired,
  required bool fresh,
  required bool replaced,
}) {
  final kind = _response(response);
  if (kind == 3) return ContactExchange.ignore;
  final api = _api;
  if (api != null) {
    final flags =
        (current ? 1 : 0) |
        (authenticated ? 2 : 0) |
        (known ? 4 : 0) |
        (pinned ? 8 : 0) |
        (blocked ? 16 : 0) |
        (waiting ? 32 : 0) |
        (closed ? 64 : 0) |
        (matched ? 128 : 0) |
        (retired ? 256 : 0) |
        (fresh ? 512 : 0) |
        (replaced ? 1024 : 0);
    return ContactExchange.values[api.plan(kind, flags)];
  }
  if (!current || blocked || retired || replaced || known && !pinned) {
    return ContactExchange.ignore;
  }
  if (!authenticated) {
    if (response != null) return ContactExchange.ignore;
    return !known || closed ? ContactExchange.request : ContactExchange.answer;
  }
  if (!known || response != null && !matched) return ContactExchange.ignore;
  if (closed || !waiting || !fresh) return ContactExchange.profile;
  return switch (response) {
    'accepted' => ContactExchange.accepted,
    'declined' => ContactExchange.declined,
    _ => ContactExchange.implied,
  };
}

typedef ExchangeFields = ({bool profile, bool bare, bool capabilities});
ExchangeFields? exchangeFields({
  required String? response,
  required bool known,
  required bool own,
}) {
  final code = _response(response);
  final flags = _api?.fields(code, (known ? 1 : 0) | (own ? 2 : 0));
  if (flags != null) {
    if (flags < 0) return null;
    return (
      profile: flags & 1 != 0,
      bare: flags & 2 != 0,
      capabilities: flags & 4 != 0,
    );
  }
  if (code > 2 || !known && response != null) return null;
  final open = known && code != 2;
  return (
    profile: open,
    bare: code == 0,
    capabilities: open || !own && code == 0,
  );
}

/// Three bits for each current pending row. None of the invite payload,
/// device ids or account ids need to cross the ABI.
int? pendingRequestMask(int count, int flags) {
  if (count < 0 || count > 20 || flags < 0 || flags >> (3 * count) != 0) {
    return null;
  }
  final mask = _api?.pending(count, flags);
  if (mask != null) return mask < 0 ? null : mask;
  var keep = 0;
  for (var i = 0; i < count; i++) {
    final row = (flags >> (3 * i)) & 7;
    if (row & 3 != 0) continue;
    if (row & 4 != 0) return null;
    keep |= 1 << i;
  }
  return keep == 0xfffff ? keep - 1 : keep;
}
