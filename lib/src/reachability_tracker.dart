import 'dart:collection';

import 'conversation_heartbeat_plan.dart';
import 'models.dart';

export 'conversation_heartbeat_plan.dart'
    show
        HeartbeatPlan,
        ProfileRefresh,
        profileRefresh,
        kOnlineReachabilityWindow,
        kSeenRecentlyReachabilityWindow,
        kKnownReachabilityWindow;

/// Per-contact reachability state machine. Reads and writes go through the
/// snapshot callbacks the controller supplies, so the source of truth still
/// lives on [VaultSnapshot.reachabilityRecords] — this class is just the
/// logic that mutates it.
class ReachabilityTracker {
  ReachabilityTracker({
    required List<ContactReachabilityRecord> Function() recordsProvider,
    required void Function(List<ContactReachabilityRecord>) recordsUpdater,
    required DateTime Function() nowProvider,
  }) : _recordsProvider = recordsProvider,
       _recordsUpdater = recordsUpdater,
       _nowProvider = nowProvider;

  final List<ContactReachabilityRecord> Function() _recordsProvider;
  final void Function(List<ContactReachabilityRecord>) _recordsUpdater;
  final DateTime Function() _nowProvider;

  // A restored, staged or caller-owned list may change under us. Cache
  // positions only for immutable pages produced by this tracker.
  final _indexes = Expando<Map<String, int>>();
  Map<String, int> _positions(_ReachabilityPages rows) => _indexes[rows] ??= {
    for (var i = rows.length - 1; i >= 0; i--) rows[i].deviceId: i,
  };
  ContactReachabilityRecord? recordByDeviceId(String deviceId) {
    final rows = _recordsProvider();
    if (rows is _ReachabilityPages) {
      final position = _positions(rows)[deviceId];
      return position == null ? null : rows[position];
    }
    for (final record in rows) {
      if (record.deviceId == deviceId) return record;
    }
    return null;
  }

  /// A synchronous pass can share a single index for caller-owned input.
  /// The caller must drop it before waiting for a send or updating a row.
  ContactReachabilityRecord? Function(String) synchronousLookup() {
    final rows = _recordsProvider();
    if (rows is _ReachabilityPages || rows.length <= 8) return recordByDeviceId;
    final byId = <String, ContactReachabilityRecord>{};
    for (final row in rows) {
      byId.putIfAbsent(row.deviceId, () => row);
    }
    return (id) => byId[id];
  }

  ContactReachabilityState stateFor(String deviceId, {DateTime? now}) =>
      stateForRecord(recordByDeviceId(deviceId), now: now);

  ContactReachabilityState stateForRecord(
    ContactReachabilityRecord? record, {
    DateTime? now,
  }) {
    if (record == null) {
      return ContactReachabilityState.unknown;
    }
    final at = (now ?? _nowProvider()).microsecondsSinceEpoch;
    final success = record.lastTwoWaySuccessAt;
    final signal = record.lastAnySignalAt;
    // A successful network path alone never promotes a visible contact.
    return switch (peerPresence(
      success: success == null ? null : at - success.microsecondsSinceEpoch,
      signal: signal == null ? null : at - signal.microsecondsSinceEpoch,
    )) {
      PeerPresence.online => ContactReachabilityState.online,
      PeerPresence.seenRecently => ContactReachabilityState.seenRecently,
      PeerPresence.known => ContactReachabilityState.known,
      PeerPresence.unknown => ContactReachabilityState.unknown,
    };
  }

  void noteAnySignal(String deviceId, {DateTime? at}) {
    final timestamp = (at ?? _nowProvider()).toUtc();
    _upsert(
      deviceId,
      (current) => current.copyWith(lastAnySignalAt: timestamp),
    );
  }

  void noteTwoWaySuccess(String deviceId, {DateTime? at}) {
    final timestamp = (at ?? _nowProvider()).toUtc();
    _upsert(
      deviceId,
      (current) => current.copyWith(
        lastTwoWaySuccessAt: timestamp,
        lastAnySignalAt: timestamp,
      ),
    );
  }

  void noteHeartbeatAttempt(String deviceId, {DateTime? at}) {
    final timestamp = (at ?? _nowProvider()).toUtc();
    _upsert(
      deviceId,
      (current) => current.copyWith(lastHeartbeatAttemptAt: timestamp),
    );
  }

  void noteHeartbeatReply(String deviceId, {DateTime? at}) {
    final timestamp = (at ?? _nowProvider()).toUtc();
    _upsert(
      deviceId,
      (current) => current.copyWith(lastHeartbeatReplyAt: timestamp),
    );
  }

  void noteAvailablePath(String deviceId, {DateTime? at}) {
    final timestamp = (at ?? _nowProvider()).toUtc();
    _upsert(
      deviceId,
      (current) => current.copyWith(lastAvailablePathAt: timestamp),
    );
  }

  void noteFailure(String deviceId, {DateTime? at}) {
    final timestamp = (at ?? _nowProvider()).toUtc();
    _upsert(deviceId, (current) => current.copyWith(lastFailureAt: timestamp));
  }

  void noteRefusalObservation(String deviceId, String owner, DateTime at) =>
      _upsert(
        deviceId,
        (row) =>
            row.copyWith(refusalObservation: (owner: owner, at: at.toUtc())),
      );

  void retireRefusalObservation(String deviceId) {
    if (recordByDeviceId(deviceId)?.refusalObservation == null) return;
    _upsert(deviceId, (row) => row.copyWith(clearRefusalObservation: true));
  }

  void noteProbeReply(
    String deviceId, {
    required bool heartbeat,
    required DateTime at,
  }) {
    final timestamp = at.toUtc();
    _upsert(
      deviceId,
      (row) => row.copyWith(
        lastTwoWaySuccessAt: timestamp,
        lastAnySignalAt: timestamp,
        lastHeartbeatReplyAt: heartbeat ? timestamp : null,
      ),
    );
  }

  /// Ensure a record exists without changing timestamps or list identity
  /// for a device already present.
  void ensure(String deviceId) => _upsert(deviceId, null);

  void remove(String deviceId) {
    final rows = _recordsProvider();
    final retained = rows
        .where((row) => row.deviceId != deviceId)
        .toList(growable: false);
    if (retained.length != rows.length) _recordsUpdater(retained);
  }

  void _upsert(
    String deviceId,
    ContactReachabilityRecord Function(ContactReachabilityRecord current)?
    update,
  ) {
    final previous = _recordsProvider();
    if (previous is! _ReachabilityPages &&
        previous.length < _ReachabilityPages.width) {
      final index = previous.indexWhere((row) => row.deviceId == deviceId);
      if (index >= 0 && update == null) return;
      final rows = List<ContactReachabilityRecord>.of(previous);
      if (index < 0) {
        final row = ContactReachabilityRecord(deviceId: deviceId);
        rows.add(update?.call(row) ?? row);
      } else {
        rows[index] = update!(rows[index]);
      }
      _recordsUpdater(rows);
      return;
    }
    final rows = previous is _ReachabilityPages
        ? previous
        : _ReachabilityPages.copy(previous);
    final positions = _positions(rows);
    final index = positions[deviceId];
    if (index != null && update == null) return;
    final row = index == null
        ? ContactReachabilityRecord(deviceId: deviceId)
        : rows[index];
    final next = rows.patch(index ?? rows.length, update?.call(row) ?? row);
    // Transfer the index to the successor. A rollback to old pages will
    // rebuild their index. No page or prior snapshot holds this mutable map.
    _indexes[rows] = null;
    if (index == null) positions[deviceId] = rows.length;
    _indexes[next] = positions;
    _recordsUpdater(next);
  }
}

typedef _Page = List<ContactReachabilityRecord>;

final class _ReachabilityPages extends ListBase<ContactReachabilityRecord> {
  static const width = 64;
  final List<_Page> _pages;
  @override
  final int length;

  _ReachabilityPages._(this._pages, this.length);
  factory _ReachabilityPages.copy(_Page input) {
    final pages = <_Page>[];
    for (var i = 0; i < input.length; i += width) {
      final n = input.length - i < width ? input.length - i : width;
      pages.add(List.generate(n, (j) => input[i + j], growable: false));
    }
    return _ReachabilityPages._(pages, input.length);
  }

  _ReachabilityPages patch(int index, ContactReachabilityRecord row) {
    final pages = List<_Page>.of(_pages);
    final i = index ~/ width;
    if (i == pages.length) {
      pages.add([row]);
    } else if (index == length) {
      pages[i] = [...pages[i], row];
    } else {
      pages[i] = List.of(pages[i], growable: false)..[index % width] = row;
    }
    return _ReachabilityPages._(pages, index == length ? length + 1 : length);
  }

  @override
  ContactReachabilityRecord operator [](int index) {
    RangeError.checkValidIndex(index, this);
    return _pages[index ~/ width][index % width];
  }

  @override
  set length(int value) =>
      throw UnsupportedError('Immutable reachability records.');
  @override
  void operator []=(int index, ContactReachabilityRecord row) =>
      throw UnsupportedError('Immutable reachability records.');
}
