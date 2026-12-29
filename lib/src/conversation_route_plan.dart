import 'dart:ffi';
import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _RouteNative = Int32 Function(Uint16);
typedef _Route = int Function(int);
typedef _ProfileNative = Int32 Function(Uint16, Int64, Int64);
typedef _Profile = int Function(int, int, int);
typedef _Calls = ({_Route route, _Profile profile});
final _calls = _load();
bool get nativeContactRouteAvailable => _calls != null;

_Calls? _load() {
  const route = 'conest_contact_route_v1';
  const profile = 'conest_contact_profile_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(route) || !library.providesSymbol(profile)) {
      return null;
    }
    final calls = (
      route: library.lookupFunction<_RouteNative, _Route>(route, isLeaf: true),
      profile: library.lookupFunction<_ProfileNative, _Profile>(
        profile,
        isLeaf: true,
      ),
    );
    if (calls.route(0) != 0 ||
        calls.route(263) != 71 ||
        calls.route(541) != 105 ||
        calls.route(1277) != 89 ||
        calls.route(1149) != 9 ||
        calls.route(125) != 0 ||
        calls.profile(3, 0, 0) != 1 ||
        calls.profile(15, 0, 0) != 11 ||
        calls.profile(167, 2, 1) != 2 ||
        calls.profile(423, 2, 2) != 23 ||
        calls.profile(39, 1, 2) != 7 ||
        calls.profile(512, 0, 0) != -1) {
      throw StateError('Contact route ABI mismatch.');
    }
    return calls;
  }
  return null;
}

final class RouteObservation {
  const RouteObservation._(this._flags);
  final int _flags;
  bool get accepted => _flags & 1 != 0;
  bool get reply => _flags & 2 != 0;
  bool get clock => _flags & 4 != 0;
  bool get correlated => _flags & 8 != 0;
  bool get proveCable => _flags & 16 != 0;
  bool get heartbeat => _flags & 32 != 0;
  bool get learnPorts => _flags & 64 != 0;
  static RouteObservation decide({
    required bool current,
    required bool request,
    required bool tagged,
    required bool pending,
    required bool matched,
    required bool cable,
    required bool awaiting,
    required bool proved,
    required bool live,
    required bool heartbeat,
    required bool cablePending,
  }) {
    final native = _calls;
    if (native != null) {
      final flags =
          (current ? 1 : 0) |
          (request ? 2 : 0) |
          (tagged ? 4 : 0) |
          (pending ? 8 : 0) |
          (matched ? 16 : 0) |
          (cable ? 32 : 0) |
          (awaiting ? 64 : 0) |
          (proved ? 128 : 0) |
          (live ? 256 : 0) |
          (heartbeat ? 512 : 0) |
          (cablePending ? 1024 : 0);
      return RouteObservation._(native.route(flags));
    }
    final echo = tagged && !request;
    final correlated = echo && pending && matched;
    if (!current ||
        echo && pending && !matched ||
        (!request &&
            (cable || cablePending) &&
            !(cable && cablePending && correlated && awaiting))) {
      return const RouteObservation._(0);
    }
    final proof = correlated && cable && proved;
    return RouteObservation._(
      1 |
          (request ? 2 : 0) |
          (live && !echo ? 4 : 0) |
          (correlated ? 8 : 0) |
          (proof ? 16 : 0) |
          (correlated && heartbeat ? 32 : 0) |
          (!cable || request || proof ? 64 : 0),
    );
  }
}

enum ProfileAction { reject, reverify, reuse, merge }

final class ProfileMerge {
  const ProfileMerge._(this._flags);
  final int _flags;
  ProfileAction get action => ProfileAction.values[_flags & 3];
  bool get features => _flags & 4 != 0;
  bool get verify => _flags & 8 != 0;
  bool get bio => _flags & 16 != 0;

  static ProfileMerge decide({
    required bool allowed,
    required bool sameIdentity,
    required bool pinned,
    required bool signed,
    required bool verified,
    required bool advertised,
    required bool changed,
    required bool featuresChanged,
    required bool bio,
    required int current,
    required int incoming,
  }) {
    final native = _calls;
    if (native != null) {
      final flags =
          (allowed ? 1 : 0) |
          (sameIdentity ? 2 : 0) |
          (pinned ? 4 : 0) |
          (signed ? 8 : 0) |
          (verified ? 16 : 0) |
          (advertised ? 32 : 0) |
          (changed ? 64 : 0) |
          (featuresChanged ? 128 : 0) |
          (bio ? 256 : 0);
      return ProfileMerge._(native.profile(flags, current, incoming));
    }
    if (!allowed || !sameIdentity) return const ProfileMerge._(0);
    if (!pinned) return const ProfileMerge._(1);
    final take = advertised && incoming >= current;
    final verify = signed && !verified;
    if (!changed &&
        !verify &&
        !(take && (featuresChanged || incoming != current))) {
      return const ProfileMerge._(2);
    }
    return ProfileMerge._(
      3 | (take ? 4 : 0) | (verify ? 8 : 0) | (bio ? 16 : 0),
    );
  }
}

/// Outstanding replies hold only a compact binding. A failed older send
/// cannot erase a newer lease sharing the same peer and probe id.
final class PendingRouteProbes<T extends Object> {
  PendingRouteProbes({this.capacity = 8192}) : assert(capacity > 0);
  final int capacity;
  final _pending = <(String, String), ({DateTime expires, T data})>{};
  DateTime? _next;
  int get length => _pending.length;
  void clear() {
    _pending.clear();
    _next = null;
  }

  void remove((String, String) key) {
    _pending.remove(key);
  }

  void retire(Set<String> devices) {
    _pending.removeWhere((key, _) => devices.contains(key.$1));
  }

  void removeIfSame((String, String) key, T token) {
    if (identical(_pending[key]?.data, token)) remove(key);
  }

  void prune(DateTime now) {
    final next = _next;
    if (next == null || !now.isAfter(next)) return;
    DateTime? earliest;
    _pending.removeWhere((key, entry) {
      if (now.isAfter(entry.expires)) return true;
      if (earliest == null || entry.expires.isBefore(earliest!)) {
        earliest = entry.expires;
      }
      return false;
    });
    _next = earliest;
  }

  void add((String, String) key, T token, DateTime expires) {
    remove(key);
    if (_pending.length >= capacity) remove(_pending.keys.first);
    _pending[key] = (expires: expires, data: token);
    final next = _next;
    if (next == null || expires.isBefore(next)) _next = expires;
  }

  T? get((String, String) key, DateTime now) {
    final entry = _pending[key];
    if (entry == null) return null;
    if (now.isAfter(entry.expires)) {
      remove(key);
      return null;
    }
    return entry.data;
  }
}
