import 'dart:ffi';
import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _HeartbeatNative = Int32 Function(Uint16, Int64, Int64, Int64);
typedef _Heartbeat = int Function(int, int, int, int);
typedef _PresenceNative = Int32 Function(Uint8, Int64, Int64);
typedef _Presence = int Function(int, int, int);
typedef _RefreshNative = Int32 Function(Uint8, Int64);
typedef _Refresh = int Function(int, int);
typedef _Calls = ({_Heartbeat heartbeat, _Presence presence, _Refresh refresh});
final _calls = _load();
bool get nativeHeartbeatAvailable => _calls != null;

_Calls? _load() {
  const heartbeat = 'conest_contact_heartbeat_v1';
  const presence = 'conest_contact_presence_v1';
  const refresh = 'conest_contact_refresh_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(heartbeat) ||
        !library.providesSymbol(presence) ||
        !library.providesSymbol(refresh)) {
      return null;
    }
    final calls = (
      heartbeat: library.lookupFunction<_HeartbeatNative, _Heartbeat>(
        heartbeat,
        isLeaf: true,
      ),
      presence: library.lookupFunction<_PresenceNative, _Presence>(
        presence,
        isLeaf: true,
      ),
      refresh: library.lookupFunction<_RefreshNative, _Refresh>(
        refresh,
        isLeaf: true,
      ),
    );
    if (calls.heartbeat(32, 10, 0, 0) != 3 ||
        calls.heartbeat(34, 10, 0, 0) != 0 ||
        calls.heartbeat(288 + 512, 10, 10, 0) != 1 ||
        calls.heartbeat(33 + 128, 10, 0, 0) != 2 ||
        calls.presence(0, 0, 0) != 3 ||
        calls.presence(3, 120000000, 0) != 0 ||
        calls.presence(3, 120000001, 0) != 1 ||
        calls.presence(1, 86400000000, 0) != 2 ||
        calls.refresh(7, 0) != 0 ||
        calls.refresh(15, 0) != 2 ||
        calls.refresh(51, 21600000000) != 1 ||
        calls.refresh(51, 21599999999) != 0) {
      throw StateError('Contact heartbeat ABI mismatch.');
    }
    return calls;
  }
  return null;
}

final class HeartbeatPlan {
  HeartbeatPlan({
    required bool cold,
    required bool android,
    required bool foreground,
    required bool runtime,
    required bool calls,
  }) : _flags =
           (cold ? 1 : 0) |
           (android ? 2 : 0) |
           (foreground ? 4 : 0) |
           (runtime ? 8 : 0) |
           (calls ? 16 : 0);

  final int _flags;
  bool get _enabled => _flags & 1 == 0 && (_flags & 2 == 0 || _flags & 28 != 0);
  bool get automatic {
    final native = _calls;
    return native == null
        ? _enabled
        : native.heartbeat(_flags, 0, 0, 0) & 1 != 0;
  }

  bool due({
    required bool sendable,
    required bool busy,
    required bool force,
    required bool resume,
    required int interval,
    required int? success,
    required int? attempt,
  }) {
    final native = _calls;
    if (interval < 0) return false;
    if (native != null) {
      final flags =
          _flags |
          (sendable ? 32 : 0) |
          (busy ? 64 : 0) |
          (force ? 128 : 0) |
          (resume ? 256 : 0) |
          (success != null ? 512 : 0) |
          (attempt != null ? 1024 : 0);
      return native.heartbeat(flags, interval, success ?? 0, attempt ?? 0) &
              2 !=
          0;
    }
    if (!sendable || busy) return false;
    if (force) return true;
    return _enabled &&
        (success == null ||
            (resume ? success > interval : success >= interval)) &&
        (attempt == null || attempt >= interval);
  }
}

const Duration kOnlineReachabilityWindow = Duration(minutes: 2);
const Duration kSeenRecentlyReachabilityWindow = Duration(minutes: 10);
const Duration kKnownReachabilityWindow = Duration(hours: 24);

/// Wire independent order of the four visibility bands.
enum PeerPresence { online, seenRecently, known, unknown }

PeerPresence peerPresence({required int? success, required int? signal}) {
  final native = _calls;
  if (native != null) {
    final flags = (success != null ? 1 : 0) | (signal != null ? 2 : 0);
    return PeerPresence.values[native.presence(
      flags,
      success ?? 0,
      signal ?? 0,
    )];
  }
  if (success != null && success <= kOnlineReachabilityWindow.inMicroseconds) {
    return PeerPresence.online;
  }
  if (signal != null &&
      signal <= kSeenRecentlyReachabilityWindow.inMicroseconds) {
    return PeerPresence.seenRecently;
  }
  if (success != null && success <= kKnownReachabilityWindow.inMicroseconds) {
    return PeerPresence.known;
  }
  return PeerPresence.unknown;
}

enum ProfileRefresh { skip, carriers, capabilities }

ProfileRefresh profileRefresh({
  required bool sendable,
  required bool carrier,
  required bool superseded,
  required bool capabilities,
  required bool repeated,
  required int? age,
}) {
  final native = _calls;
  if (native != null) {
    final flags =
        (sendable ? 1 : 0) |
        (carrier ? 2 : 0) |
        (superseded ? 4 : 0) |
        (capabilities ? 8 : 0) |
        (age != null ? 16 : 0) |
        (repeated ? 32 : 0);
    return ProfileRefresh.values[native.refresh(flags, age ?? 0)];
  }
  final cooldown = repeated
      ? const Duration(hours: 6)
      : const Duration(minutes: 10);
  if (!sendable || (age != null && age < cooldown.inMicroseconds)) {
    return ProfileRefresh.skip;
  }
  if (capabilities) return ProfileRefresh.capabilities;
  return carrier && !superseded ? ProfileRefresh.carriers : ProfileRefresh.skip;
}
