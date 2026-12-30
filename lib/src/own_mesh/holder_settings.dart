part of '../models.dart';

/// Local choices for the existing private, sealed forwarding path.
/// A carrier still needs an independently authorized, active local session.
/// Replace is unavailable until a provider supports a reviewed import.
enum PrivateHolderMode { off, merge, relay, replace }

/// Scoped to one linked contact inside the encrypted vault. The only
/// identifiers persisted here are local digests. These are restrictions,
/// never evidence of membership, account ownership or route capability.
final class PrivateHolderSettings {
  const PrivateHolderSettings.legacy()
    : binding = null,
      _keepLegacyRoutes = true,
      _routes = const {};

  const PrivateHolderSettings.off()
    : binding = null,
      _keepLegacyRoutes = false,
      _routes = const {};

  const PrivateHolderSettings._(
    this.binding,
    this._keepLegacyRoutes,
    this._routes,
  );

  static const supported = {
    TransportKind.matrix,
    TransportKind.xmpp,
    TransportKind.deltaChat,
  };
  final String? binding;
  final bool _keepLegacyRoutes;
  final Map<TransportKind, (PrivateHolderMode, String?)> _routes;

  bool get isLegacy => binding == null && _keepLegacyRoutes;
  bool get denied => binding == null && !_keepLegacyRoutes;

  /// New private path negotiations require an explicit choice on this
  /// account. The default merge behavior of old vaults stays one hop.
  bool reviewedFor(TransportKind kind) {
    final mode = _routes[kind]?.$1;
    return mode == PrivateHolderMode.merge || mode == PrivateHolderMode.relay;
  }

  /// Reviewing one carrier after a full withdrawal never reopens generic
  /// relay, LAN or Iroh requests on this link.
  bool get permitsUnscoped => _keepLegacyRoutes;

  PrivateHolderMode mode(
    TransportKind kind,
    String? owner, {
    bool currentLink = true,
    bool legacyRoute = false,
  }) {
    final choice = _routes[kind];
    final code = MeshOwner.mode(
      currentLink: currentLink && !denied,
      supported: supported.contains(kind),
      ownerPresent: owner != null || (legacyRoute && isLegacy),
      ownerMatches: choice?.$2 == owner,
      keepLegacy: _keepLegacyRoutes,
      choice: switch (choice?.$1) {
        null => -1,
        PrivateHolderMode.off => 0,
        PrivateHolderMode.merge => 1,
        PrivateHolderMode.relay => 2,
        PrivateHolderMode.replace => 3,
      },
    );
    return switch (code) {
      1 => PrivateHolderMode.merge,
      2 => PrivateHolderMode.relay,
      _ => PrivateHolderMode.off,
    };
  }

  static final _digest = RegExp(r'^[0-9a-f]{64}$');
  static bool _valid(Object? raw) =>
      raw is String && raw.length == 64 && _digest.hasMatch(raw);

  /// Scope a carrier withdrawal to the route that originally accepted
  /// each forward or reply. Older rows without a binding cannot prove
  /// independence. A later dispatch still requires live authorization.
  bool Function(String?) retainOtherRoutes(String link, TransportKind kind) {
    int bit(TransportKind route) => switch (route) {
      TransportKind.xmpp => 1,
      TransportKind.matrix => 2,
      TransportKind.deltaChat => 4,
      _ => 0,
    };
    var enabled = 0;
    var disabled = 0;
    for (final entry in _routes.entries) {
      if (entry.value.$1 == PrivateHolderMode.off) {
        disabled |= bit(entry.key);
      } else {
        enabled |= bit(entry.key);
      }
    }
    final keep = MeshOwner.retainedGrants(
      enabled: enabled,
      disabled: disabled,
      keepLegacy: _keepLegacyRoutes,
      sameLink: _valid(link) && (isLegacy || binding == link),
      withdrawn: bit(kind),
    );
    return (proof) {
      if (proof == null || keep == 0) return false;
      if (proof.length == 64) return keep & 8 != 0 && _valid(proof);
      for (final route in supported) {
        if (keep & bit(route) != 0 &&
            proof.length == route.name.length + 65 &&
            proof.startsWith('${route.name}:')) {
          return _valid(proof.substring(route.name.length + 1));
        }
      }
      return false;
    };
  }

  /// A new pairing never inherits remembered rights. Turning off one
  /// carrier cannot lift an earlier withdrawal of the entire link.
  PrivateHolderSettings reviewed({
    required String link,
    required TransportKind kind,
    required PrivateHolderMode mode,
    required String? owner,
  }) {
    if (!_valid(link) ||
        !supported.contains(kind) ||
        mode == PrivateHolderMode.replace ||
        (mode != PrivateHolderMode.off && !_valid(owner))) {
      throw const FormatException('Unsupported private holder choice');
    }
    final current = isLegacy || binding == link;
    if (!current && mode == PrivateHolderMode.off) {
      return const PrivateHolderSettings.off();
    }
    return PrivateHolderSettings._(link, current && _keepLegacyRoutes, {
      if (current) ..._routes,
      kind: (mode, mode == PrivateHolderMode.off ? null : owner),
    });
  }

  Map<String, dynamic> toJson() => {
    'v': 1,
    if (binding != null) ...{
      'link': binding,
      'keep': _keepLegacyRoutes,
      'routes': {
        for (final entry in _routes.entries)
          entry.key.name: [entry.value.$1.name, entry.value.$2],
      },
    },
  };

  /// Only the absence of the entire field means a pre-migration vault.
  /// A damaged record or an unsupported version always withdraws access.
  factory PrivateHolderSettings.fromJson(Map<String, dynamic> routing) {
    if (!routing.containsKey('privateHolder')) {
      return const PrivateHolderSettings.legacy();
    }
    const denied = PrivateHolderSettings.off();
    final json = routing['privateHolder'];
    if (json is! Map || json['v'] is! int || json['v'] != 1) return denied;
    final link = json['link'];
    final keep = json['keep'];
    final rows = json['routes'];
    if (!_valid(link) ||
        keep is! bool ||
        rows is! Map ||
        rows.isEmpty ||
        rows.length > supported.length) {
      return denied;
    }
    final routes = <TransportKind, (PrivateHolderMode, String?)>{};
    for (final entry in rows.entries) {
      final kind = supported.where((k) => k.name == entry.key).firstOrNull;
      final row = entry.value;
      if (kind == null || row is! List || row.length != 2) return denied;
      final mode = PrivateHolderMode.values
          .where((m) => m.name == row.first)
          .firstOrNull;
      if (mode == null ||
          mode == PrivateHolderMode.replace ||
          (mode == PrivateHolderMode.off
              ? row.last != null
              : !_valid(row.last))) {
        return denied;
      }
      routes[kind] = (mode, row.last as String?);
    }
    return PrivateHolderSettings._(link as String, keep, routes);
  }
}

const maxLinkContacts = 4096;

/// The contacts in a link grant do not confer sibling membership or
/// transfer the old installation's private holder choices. The separately
/// verified account statement reconstructs own devices.
List<ContactRecord> importLinkContacts(Object? raw, String localId) {
  final contacts = <ContactRecord>[];
  if (raw is! List) return contacts;
  for (final item in raw.take(maxLinkContacts)) {
    if (item is! Map<String, dynamic> ||
        item['deviceId'] == localId ||
        item['ownDevice'] == true ||
        (item.containsKey('pairingState') &&
            item['pairingState'] != ContactPairingState.accepted.name)) {
      continue;
    }
    try {
      // A transport check by the granting device is not local evidence.
      // Keep local checks on a merge and require a new exchange otherwise.
      final contact = ContactRecord.fromJson(
        item.containsKey('transportIdentityVerifiedAt')
            ? (Map<String, dynamic>.of(item)
                ..remove('transportIdentityVerifiedAt'))
            : item,
      );
      if (!contact.canShareOnLink || contact.deviceId == localId) continue;
      contacts.add(
        contact.routing.privateHolder.isLegacy
            ? contact
            : contact.copyWith(
                routing: contact.routing.copyWith(
                  privateHolder: const PrivateHolderSettings.legacy(),
                ),
              ),
      );
    } catch (_) {
      // Continue with the remaining independently decodable contacts.
    }
  }
  return contacts;
}
