import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../sync/policy_core.dart';

/// How fast this device syncs with the account's other devices. Persisted
/// by name: append only.
enum SyncSpeed {
  /// In the background at a capped rate, on few paths; stops on low
  /// battery or in battery saver.
  steady,

  /// Every path, no cap; needs the user's confirmation each time and gives
  /// way to steady on a metered network.
  fast,

  /// Nothing is synced.
  paused,
}

/// The work a device wants to do. This choice is local and never persisted.
enum SyncTraffic {
  /// One small update, such as a read position.
  live,

  /// History pages and digests.
  bulk,

  /// File bytes sent to or fetched from another device on this account.
  files,
}

/// The policy decision that limits a transfer. The UI localizes the enum.
enum SyncLimit {
  paused('Sync is paused.'),
  filesMetered('Files wait for an unmetered network.'),
  cold(
    'Cold mode pauses sync until the app opens or the device '
    'charges on an unmetered network.',
  ),
  lowBattery('Battery is low.'),
  batterySaver('Battery saver is on.'),
  fastUnconfirmed('Fast sync was not confirmed.'),
  fastMetered('Fast sync gives way on a metered network.'),
  historyAccounting('Automatic history sync needs a verified data allowance.');

  const SyncLimit(this.description);
  final String description;
}

/// What a sync may use right now.
class SyncPermission {
  const SyncPermission({
    required this.allowed,
    this.bytesPerSecond,
    this.maxPaths = 2,
    String? reason,
    this.limit,
    this.speed = SyncSpeed.steady,
    this.hold = false,
  }) : _reason = reason;

  final bool allowed;

  /// Keep a paused live event queued for a later retry.
  final bool hold;

  /// Null: no cap.
  final int? bytesPerSecond;
  final int maxPaths;

  /// Why it is not allowed, or why it is slower than asked.
  final SyncLimit? limit;
  final String? _reason;
  String? get reason => limit?.description ?? _reason;

  /// The speed in effect (fast can fall back to steady).
  final SyncSpeed speed;

  static const SyncPermission denied = SyncPermission(allowed: false);
}

/// The device conditions that decide what sync may use.
class SyncConditions {
  const SyncConditions({
    this.batteryPercent,
    this.charging = false,
    this.batterySaver = false,
    this.metered = false,
    this.cold = false,
    this.foreground = true,
  });

  /// Null when unknown (a desktop without a battery).
  final int? batteryPercent;
  final bool charging;
  final bool batterySaver;
  final bool metered;

  /// Cold mode is on (the energy setting, or Automatic on a phone or on a
  /// laptop running on battery).
  final bool cold;

  /// The app is open in front of the user.
  final bool foreground;
}

/// The speed policies (M33): steady, fast, paused.
class OwnDeviceSyncPolicy {
  const OwnDeviceSyncPolicy({
    this.speed = SyncSpeed.steady,
    this.fastConfirmed = false,
    this.steadyBytesPerSecond = 256 * 1024,
    this.steadyPaths = 2,
    this.lowBatteryPercent = 20,
  });

  final SyncSpeed speed;

  /// The user said yes to a fast sync (asked again each time).
  final bool fastConfirmed;
  final int steadyBytesPerSecond;
  final int steadyPaths;
  final int lowBatteryPercent;

  /// How long the user's confirmation of fast sync lasts.
  static const Duration fastConfirmationLasts = Duration(hours: 6);

  /// Backlog over which fast is worth offering.
  static const int fastOfferBytes = 200 * 1024 * 1024;
  static const int fastOfferMessages = 5000;

  OwnDeviceSyncPolicy copyWith({SyncSpeed? speed, bool? fastConfirmed}) =>
      OwnDeviceSyncPolicy(
        speed: speed ?? this.speed,
        fastConfirmed: fastConfirmed ?? this.fastConfirmed,
        steadyBytesPerSecond: steadyBytesPerSecond,
        steadyPaths: steadyPaths,
        lowBatteryPercent: lowBatteryPercent,
      );

  /// Apply resource limits after the caller has authorized the peer.
  /// Only individual live events can skip background and battery limits.
  /// File bytes also require an unmetered connection.
  SyncPermission permitFor(SyncTraffic traffic, SyncConditions now) {
    final low = now.batteryPercent != null &&
        now.batteryPercent! < lowBatteryPercent;
    final plan = SyncPolicyCore.resources(
      speed.index |
          (fastConfirmed ? 4 : 0) |
          (now.cold ? 8 : 0) |
          (now.foreground ? 16 : 0) |
          (now.charging ? 32 : 0) |
          (now.metered ? 64 : 0) |
          (low ? 128 : 0) |
          (now.batterySaver ? 256 : 0),
    );
    if (plan == null) return _compatPermission(traffic, now);
    final decision = (plan >> (traffic.index * 4)) & 15;
    return switch (decision) {
      0 || 1 when traffic == SyncTraffic.live =>
        SyncPermission(allowed: true, maxPaths: steadyPaths, speed: speed),
      0 => _steady(null),
      1 => const SyncPermission(
        allowed: true,
        maxPaths: 8,
        speed: SyncSpeed.fast,
      ),
      2 => SyncPermission(
        allowed: false,
        limit: SyncLimit.paused,
        hold: traffic == SyncTraffic.live,
        speed: SyncSpeed.paused,
      ),
      3 || 4 || 5 => SyncPermission(
        allowed: false,
        speed: speed,
        limit: switch (decision) {
          3 => SyncLimit.cold,
          4 => SyncLimit.lowBattery,
          _ => SyncLimit.batterySaver,
        },
      ),
      6 => _steady(SyncLimit.fastUnconfirmed),
      7 => _steady(SyncLimit.fastMetered),
      8 => const SyncPermission(allowed: false, limit: SyncLimit.filesMetered),
      _ => throw StateError('Unknown sync decision'),
    };
  }

  SyncPermission _compatPermission(SyncTraffic traffic, SyncConditions now) {
    if (traffic == SyncTraffic.live) {
      if (speed == SyncSpeed.paused) {
        return const SyncPermission(
          allowed: false,
          hold: true,
          limit: SyncLimit.paused,
          speed: SyncSpeed.paused,
        );
      }
      return SyncPermission(allowed: true, maxPaths: steadyPaths, speed: speed);
    }
    final bulk = _permitBulk(now);
    if (!bulk.allowed || traffic == SyncTraffic.bulk) return bulk;
    if (now.metered) {
      return SyncPermission(
        allowed: false,
        limit: SyncLimit.filesMetered,
        speed: bulk.speed,
      );
    }
    return bulk;
  }

  /// Preserve the bulk policy for callers that do not classify traffic.
  SyncPermission permit(SyncConditions now) => permitFor(SyncTraffic.bulk, now);

  SyncPermission _permitBulk(SyncConditions now) {
    if (speed == SyncSpeed.paused) {
      return const SyncPermission(
        allowed: false,
        limit: SyncLimit.paused,
        speed: SyncSpeed.paused,
      );
    }
    if (now.cold && !now.foreground && !(now.charging && !now.metered)) {
      return SyncPermission(
        allowed: false,
        limit: SyncLimit.cold,
        speed: speed,
      );
    }
    final low =
        now.batteryPercent != null &&
        now.batteryPercent! < lowBatteryPercent &&
        !now.charging;
    if (low || (now.batterySaver && !now.charging)) {
      return SyncPermission(
        allowed: false,
        limit: low ? SyncLimit.lowBattery : SyncLimit.batterySaver,
        speed: speed,
      );
    }
    if (speed == SyncSpeed.fast) {
      if (!fastConfirmed) {
        return _steady(SyncLimit.fastUnconfirmed);
      }
      if (now.metered) {
        return _steady(SyncLimit.fastMetered);
      }
      return const SyncPermission(
        allowed: true,
        maxPaths: 8,
        speed: SyncSpeed.fast,
      );
    }
    return _steady(null);
  }

  SyncPermission _steady(SyncLimit? limit) => SyncPermission(
    allowed: true,
    bytesPerSecond: steadyBytesPerSecond,
    maxPaths: steadyPaths,
    limit: limit,
  );

  /// Whether to ask the user to start a fast sync: a big backlog, and a
  /// network or power that does not cost.
  bool shouldOfferFast({
    required int backlogBytes,
    required int backlogMessages,
    required SyncConditions now,
    bool onMains = false,
  }) =>
      speed != SyncSpeed.paused &&
      (backlogBytes > fastOfferBytes || backlogMessages > fastOfferMessages) &&
      (!now.metered || onMains);
}

/// Spaces history pages across all sibling devices. Elapsed time drains
/// the queue independently of the UTC clock used for daily quotas.
class SyncPacer {
  SyncPacer({
    DateTime Function()? now,
    this.maxWait = const Duration(minutes: 3),
  }) : _read = now == null ? _monotonic() : (() => now().microsecondsSinceEpoch);

  static int Function() _monotonic() {
    final clock = Stopwatch()..start();
    return () => clock.elapsedMicroseconds;
  }

  final Duration maxWait;
  final int Function() _read;
  int? _last;
  int _remaining = 0;

  void clear() {
    _last = null;
    _remaining = 0;
  }

  /// Refusals leave prior reservations intact. When a supplied clock
  /// moves backwards, keep only the work outstanding at the last reading.
  Duration? reserve(int bytes, int? bytesPerSecond) =>
      _admit(bytes, bytesPerSecond, wait: true);

  /// Retries retain their outbox entry while busy. A positive result is
  /// only a wake delay. Only a zero result pays for an immediate handoff.
  Duration? tryNow(int bytes, int? bytesPerSecond) =>
      _admit(bytes, bytesPerSecond, wait: false);

  Duration? _admit(int bytes, int? bytesPerSecond, {required bool wait}) {
    if (bytes <= 0) return null;
    if (bytesPerSecond == null) return Duration.zero;
    final now = _read();
    final last = _last;
    final elapsed = last == null || now < last ? 0 : now - last;
    final busy = elapsed < 0 || elapsed >= _remaining ? 0 : _remaining - elapsed;
    if (!wait && busy > 0) {
      _last = now;
      _remaining = busy;
      return bytesPerSecond > 0 ? Duration(microseconds: busy) : null;
    }
    final next = SyncPolicyCore.pacedMicros(
      busy,
      bytes,
      bytesPerSecond,
      maxWait.inMicroseconds,
    );
    // Rebase even a refusal so a full queue can drain after a backstep.
    _last = now;
    _remaining = next ?? busy;
    if (next == null) return null;
    return Duration(microseconds: busy);
  }
}

/// A chat's messages in short: how many and a hash of their ids, to tell
/// whether two devices hold the same without sending the messages.
class ChatDigest {
  const ChatDigest(this.count, this.hash);

  factory ChatDigest.of(Iterable<String> messageIds) {
    final ids = messageIds.toSet().toList()..sort();
    final hash = sha256.convert(utf8.encode(ids.join('\n'))).toString();
    return ChatDigest(ids.length, hash.substring(0, 16));
  }

  final int count;
  final String hash;

  List<Object> toJson() => [count, hash];

  static ChatDigest? fromJson(Object? json) {
    if (json is! List ||
        json.length != 2 ||
        json[0] is! int ||
        json[1] is! String ||
        (json[0] as int) < 0 ||
        (json[1] as String).length != 16) {
      return null;
    }
    return ChatDigest(json[0] as int, json[1] as String);
  }

  @override
  bool operator ==(Object other) =>
      other is ChatDigest && other.count == count && other.hash == hash;

  @override
  int get hashCode => Object.hash(count, hash);
}

/// The chats whose digests differ between [mine] and [theirs], or that the
/// other has and this does not: those are asked for.
List<String> chatsToAsk(
  Map<String, ChatDigest> mine,
  Map<String, ChatDigest> theirs,
) => [
  for (final entry in theirs.entries)
    if (entry.value.count > 0 && mine[entry.key] != entry.value) entry.key,
];
