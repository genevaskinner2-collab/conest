/// Who reaches whom (M42): this device's links to the devices it knows,
/// and what other devices report of theirs, for the Connections screen.
library;

import 'conversation_presence_plan.dart';

export 'conversation_presence_plan.dart'
    show PeerAvailability, LinkObservation, observedLink;

/// How a link between two devices fares.
enum LinkStatus {
  /// Both ways, recently.
  twoWay,

  /// Something came from them lately, but nothing went back and forth.
  inboundOnly,

  /// Tried lately, and it failed.
  failing,

  /// Nothing recent either way.
  unknown;

  static LinkStatus? tryParse(Object? value) {
    for (final status in values) {
      if (status.name == value) return status;
    }
    return null;
  }
}

/// One link someone reported.
class ReportedLink {
  const ReportedLink({required this.status, required this.at});

  final LinkStatus status;
  final DateTime at;
}

/// Reports may arrive out of order over different delivery paths. Keep
/// the newest observation per link and enforce the same expiry at restore,
/// display and persistence. The caller supplies current group visibility.
final class ReportedLinkBook {
  static const maxLinks = 32;
  static const _maxReporters = 64;
  final _reports = <String, Map<String, ReportedLink>>{};

  static bool _fresh(DateTime at, DateTime now) =>
      reportFresh(now.microsecondsSinceEpoch - at.microsecondsSinceEpoch);

  void clear() => _reports.clear();

  bool forget(String deviceId) {
    var changed = _reports.remove(deviceId) != null;
    for (final links in _reports.values) {
      if (links.remove(deviceId) != null) changed = true;
    }
    _reports.removeWhere((_, links) => links.isEmpty);
    return changed;
  }

  void load(Map<String, Object?> saved, DateTime now) {
    clear();
    for (final MapEntry(key: reporter, value: links) in saved.entries.take(
      _maxReporters,
    )) {
      if (links is! Map) continue;
      final kept = <String, ReportedLink>{};
      for (final MapEntry(key: id, value: entry) in links.entries.take(
        maxLinks,
      )) {
        if (id is! String || entry is! List || entry.length != 2) continue;
        final status = LinkStatus.tryParse(entry[0]);
        final at = DateTime.tryParse(entry[1] is String ? entry[1] : '');
        if (status != null && at != null && _fresh(at, now)) {
          kept[id] = ReportedLink(status: status, at: at.toUtc());
        }
      }
      if (kept.isNotEmpty) _reports[reporter] = kept;
    }
  }

  /// Return whether the encrypted snapshot needs an update.
  bool apply(
    String reporter,
    Object? links, {
    required Set<String> known,
    required DateTime sentAt,
    required DateTime now,
  }) {
    if (links is! Map || links.length > maxLinks) return false;
    final at = sentAt.isAfter(now) ? now.toUtc() : sentAt.toUtc();
    final kept = _reports[reporter] ?? <String, ReportedLink>{};
    final before = kept.length;
    kept.removeWhere(
      (id, link) => !known.contains(id) || !_fresh(link.at, now),
    );
    var changed = kept.length != before;
    if (_fresh(at, now)) {
      for (final MapEntry(key: id, value: status) in links.entries) {
        if (id is! String) continue;
        final parsed = LinkStatus.tryParse(status);
        if (parsed == null) continue;
        final previous = kept[id];
        if (!reportAccepted(
          known: known.contains(id),
          age: now.microsecondsSinceEpoch - at.microsecondsSinceEpoch,
          prior: previous == null
              ? null
              : now.microsecondsSinceEpoch - previous.at.microsecondsSinceEpoch,
          same: previous?.status == parsed,
        )) {
          continue;
        }
        kept[id] = ReportedLink(status: parsed, at: at);
        changed = true;
      }
    }
    if (!changed) return false;
    while (kept.length > maxLinks) {
      final oldest = kept.entries.reduce(
        (a, b) => a.value.at.isBefore(b.value.at) ? a : b,
      );
      kept.remove(oldest.key);
    }
    if (kept.isEmpty) {
      _reports.remove(reporter);
    } else {
      _reports[reporter] = kept;
    }
    if (_reports.length > _maxReporters) _reports.remove(_reports.keys.first);
    return true;
  }

  Map<String, Map<String, ReportedLink>> current(
    DateTime now, {
    Set<String> Function(String reporter)? knownTo,
  }) {
    final visible = <String, Map<String, ReportedLink>>{};
    for (final MapEntry(key: reporter, value: links) in _reports.entries) {
      final known = knownTo?.call(reporter);
      final kept = <String, ReportedLink>{
        for (final MapEntry(key: id, value: link) in links.entries)
          if ((known == null || known.contains(id)) && _fresh(link.at, now))
            id: link,
      };
      if (kept.isNotEmpty) visible[reporter] = kept;
    }
    return visible;
  }

  Map<String, Object?> toJson(DateTime now) {
    final saved = <String, Object?>{};
    for (final MapEntry(key: reporter, value: links) in _reports.entries) {
      final kept = <String, Object?>{
        for (final MapEntry(key: id, value: link) in links.entries)
          if (_fresh(link.at, now))
            id: [link.status.name, link.at.toUtc().toIso8601String()],
      };
      if (kept.isNotEmpty) saved[reporter] = kept;
    }
    return saved;
  }
}

class ConnectionMap {
  const ConnectionMap({
    required this.self,
    required this.mine,
    required this.reported,
    this.names = const {},
  });

  /// This device's id.
  final String self;

  /// This device → each device it knows.
  final Map<String, LinkStatus> mine;

  /// Reporter → device → how the reporter's link to it fares.
  final Map<String, Map<String, ReportedLink>> reported;

  /// Device id → a name to show.
  final Map<String, String> names;

  String nameOf(String deviceId) =>
      deviceId == self ? 'This device' : names[deviceId] ?? deviceId;

  /// Every device on the map.
  Set<String> get devices => {
    self,
    ...mine.keys,
    ...reported.keys,
    for (final links in reported.values) ...links.keys,
  };
}
