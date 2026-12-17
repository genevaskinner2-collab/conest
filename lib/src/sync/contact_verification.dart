import '../account/account_model.dart';

/// A local record of a safety number comparison, scoped to one contact.
/// Only restore these from the local vault. A peer's claim must be bound
/// to the authenticated sender before a mark is recorded.
class ContactVerification {
  const ContactVerification({
    required this.byDeviceId,
    required this.keyHash,
    required this.at,
  });

  static const int maxPerContact = 8;

  final String byDeviceId;
  final String keyHash;
  final DateTime at;

  Map<String, dynamic> toJson() => {
    'by': byDeviceId,
    'keys': keyHash,
    'at': at.toUtc().toIso8601String(),
  };

  static ContactVerification? tryFromJson(Object? json) {
    if (json is! Map) return null;
    final by = json['by'];
    final keys = json['keys'];
    final time = json['at'];
    if (by is! String ||
        by.isEmpty ||
        by.length > 160 ||
        keys is! String ||
        keys.isEmpty ||
        keys.length > 64 ||
        time is! String ||
        time.length > 40) {
      return null;
    }
    final at = DateTime.tryParse(time)?.toUtc();
    if (at == null) return null;
    return ContactVerification(byDeviceId: by, keyHash: keys, at: at);
  }

  /// Legacy contacts have no marks. Bound work even for a damaged vault.
  static List<ContactVerification> restore(Object? value) {
    if (value is! List) return const [];
    return List.unmodifiable([
      for (final item in value.take(maxPerContact)) ?tryFromJson(item),
    ]);
  }

  /// Recompute on each read with the current, already verified device list.
  /// A local comparison also works before any other devices are linked.
  /// This is display evidence only and grants no sync permissions.
  bool countsFor({
    required String accountId,
    required String localDeviceId,
    required String currentKeyHash,
    required AccountDeviceList? devices,
  }) {
    if (accountId.isEmpty ||
        localDeviceId.isEmpty ||
        byDeviceId.isEmpty ||
        keyHash.isEmpty ||
        keyHash != currentKeyHash) {
      return false;
    }
    if (devices == null) return byDeviceId == localDeviceId;
    if (devices.accountId != accountId ||
        devices.revoked.containsKey(localDeviceId)) {
      return false;
    }
    if (byDeviceId == localDeviceId) return true;
    return devices.deviceFor(localDeviceId)?.accountId == accountId &&
        devices.deviceFor(byDeviceId)?.accountId == accountId;
  }
}
