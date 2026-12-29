part of 'link_table.dart';

typedef _Admit = int Function(Pointer<Int64>, int, int, int, int, int);

_Admit? _loadAdmission() {
  const name = 'conest_cable_admit_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary lib;
    try {
      lib = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!lib.providesSymbol(name)) return null;
    final admit = lib
        .lookupFunction<
          Int32 Function(Pointer<Int64>, Uint32, Int64, Uint32, Uint32, Uint32),
          _Admit
        >(name, isLeaf: true);
    final row = calloc<Int64>(3);
    try {
      row[2] = 10;
      if (admit(row, 1, 0, 0, 1, 1) != 0 ||
          admit(row, 1, 0, 1, 1, 1) != 1 ||
          row[0] != 1 ||
          row[1] != 0) {
        throw StateError('Cable admission ABI mismatch');
      }
    } finally {
      calloc.free(row);
    }
    return admit;
  }
  return null;
}

final _admit = _loadAdmission();

extension _LinkAdmission on LinkTable {
  // Standard tables are bounded by 16 interfaces and 8 rows per interface.
  bool get _useNative =>
      _admit != null && maxLinks <= 16 && maxEntriesPerLink <= 8;

  LinkEntry? _admitLease({
    required DateTime now,
    required bool proved,
    required String deviceId,
    required String address,
    required int ifIndex,
    required String ifName,
    required int relayPort,
    List<LinkEntry>? dropped,
  }) {
    final count = _entries.length;
    final words = calloc<Int64>(count == 0 ? 3 : count * 3);
    try {
      for (var i = 0; i < count; i++) {
        final row = _entries[i];
        words[i * 3] = row.ifIndex;
        words[i * 3 + 1] = now.difference(row.seenAt).inMicroseconds;
        words[i * 3 + 2] =
            (row.deviceId == deviceId ? 1 : 0) |
            (row.address == address ? 2 : 0) |
            (row.ifName == ifName ? 4 : 0) |
            (row.confirmed ? 8 : 0);
      }
      final code = _admit!(
        words,
        count,
        ifIndex,
        proved ? 1 : 0,
        maxLinks,
        maxEntriesPerLink,
      );
      if (code == 0) return null;
      if (code < 0 || code > count + 1) {
        throw StateError('Invalid cable admission result');
      }
      final previous = code == 1 ? null : _entries[code - 2];
      if (words[0] != 0 || words[1] != 0) {
        var index = 0;
        _entries.removeWhere((row) {
          final i = index++;
          if (words[i >> 6] & (1 << (i & 63)) == 0) return false;
          if (row.confirmed) dropped?.add(row);
          return true;
        });
      }
      final entry =
          previous ??
          LinkEntry(
            deviceId: deviceId,
            ifIndex: ifIndex,
            ifName: ifName,
            address: address,
            relayPort: relayPort,
            seenAt: now,
          );
      if (previous == null) _entries.add(entry);
      entry.seenAt = now;
      if (!entry.confirmed) entry.relayPort = relayPort;
      if (proved) entry.confirmedAt = now;
      return entry;
    } finally {
      calloc.free(words);
    }
  }
}
