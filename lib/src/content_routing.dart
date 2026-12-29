import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;
import 'transport_models.dart';

/// What a piece of traffic is, for deciding which transports may carry it.
/// Persisted by name: append only.
enum ContentClass {
  /// Messages, and their edits, reactions and deletions (1:1 and groups).
  text,

  /// Contact, route, session and transfer upkeep; file offers.
  control,

  /// Delivery and read receipts.
  receipt,

  /// Sync between this account's own devices.
  ownSync,

  /// Older messages fetched to catch up (group history).
  history,

  /// Blocks of a file up to [smallFileBytes].
  fileSmall,

  /// Blocks of a file up to [largeFileBytes].
  fileMedium,

  /// Blocks of a file over [largeFileBytes].
  fileLarge,

  /// Setting up, answering and ending calls.
  callSignal,
}

/// Files up to this size are small.
const int smallFileBytes = 1024 * 1024;

/// Files over this size are large (the most a relay takes).
const int largeFileBytes = 30 * 1024 * 1024;

const Set<ContentClass> fileContentClasses = {
  ContentClass.fileSmall,
  ContentClass.fileMedium,
  ContentClass.fileLarge,
};

/// The file class for a file of [sizeBytes].
ContentClass fileContentClass(int sizeBytes) => sizeBytes <= smallFileBytes
    ? ContentClass.fileSmall
    : sizeBytes <= largeFileBytes
    ? ContentClass.fileMedium
    : ContentClass.fileLarge;

/// The class of an envelope of [kind]; file blocks by [fileSizeBytes] when
/// known (medium otherwise).
ContentClass contentClassOfEnvelope(String kind, {int? fileSizeBytes}) =>
    switch (kind) {
      'attachment_chunk_request' ||
      'attachment_chunk' ||
      'attachment_progress' ||
      'group_file_part' =>
        fileSizeBytes == null
            ? ContentClass.fileMedium
            : fileContentClass(fileSizeBytes),
      'direct_message' ||
      'group_message' ||
      'message_reaction' ||
      'message_edit' ||
      'message_delete' ||
      'lan_lobby_message' => ContentClass.text,
      'ack' || 'group_membership_ack' => ContentClass.receipt,
      'account_sync' || 'account_link' => ContentClass.ownSync,
      'group_history' => ContentClass.history,
      'voice_call_signal' || 'group_call_signal' => ContentClass.callSignal,
      _ => ContentClass.control,
    };

typedef _RoutesNative =
    Int64 Function(Uint32, Uint32, Uint32, Uint32, Uint32, Uint32, Uint32);
typedef _Routes = int Function(int, int, int, int, int, int, int);

/// One local decision for all transports, before applying each route's
/// independent policy. Only bit masks cross the ABI. Cache just the fixed
/// capabilities, never the active profile's refusals.
extension type const ContentRoutes._(int _bits) {
  static final _all = (1 << TransportKind.values.length) - 1;
  static final _bulk = TransportKind.values.fold<int>(
    0,
    (mask, kind) => kind.carriesBulk ? mask | (1 << kind.index) : mask,
  );
  static final _direct =
      1 << TransportKind.lan.index | 1 << TransportKind.iroh.index;
  static final _native = _load();
  static bool get isNative => _native != null;
  static final _base = [
    for (final content in ContentClass.values) _decide(content, 0, 0, 0),
  ];

  bool allows(TransportKind kind) => _bits & (1 << kind.index) != 0;

  static _Routes? _load() {
    if (TransportKind.values.length > 32 || ContentClass.values.length > 9) {
      return null;
    }
    const symbol = 'conest_content_routes_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
      final route = library.lookupFunction<_RoutesNative, _Routes>(
        symbol,
        isLeaf: true,
      );
      const expected = [10, 15, 15, 10, 10, 2, 2, 2, 10];
      for (final content in ContentClass.values) {
        if (route(content.index, 15, 7, 3, 1, 4, 0) !=
            expected[content.index]) {
          throw StateError('Content route ABI mismatch');
        }
      }
      if (route(7, 15, 7, 3, 0, 0, 0) != 3 ||
          route(6, 15, 7, 3, 0, 0, 0) != 7 ||
          route(0, 15, 7, 3, 0, 0, 2) != 13) {
        throw StateError('Content route bounds mismatch');
      }
      return route;
    }
    return null;
  }

  static ContentRoutes _decide(
    ContentClass content,
    int device,
    int contact,
    int peer,
  ) {
    final native = _native;
    if (native != null) {
      final mask = native(
        content.index,
        _all,
        _bulk,
        _direct,
        device,
        contact,
        peer,
      );
      if (mask < 0 || mask & ~_all != 0) {
        throw StateError('Invalid content routes');
      }
      return ContentRoutes._(mask);
    }
    final eligible = switch (content) {
      ContentClass.fileSmall || ContentClass.fileMedium => _bulk,
      ContentClass.fileLarge => _direct,
      _ => _all,
    };
    final denied = unrefusableContent.contains(content)
        ? 0
        : device | contact | peer;
    return ContentRoutes._(eligible & ~denied);
  }

  static ContentRoutes forContent(
    ContentClass content, {
    ContentRefusals device = ContentRefusals.none,
    ContentRefusals contact = ContentRefusals.none,
    ContentRefusals peer = ContentRefusals.none,
  }) {
    final a = device._mask(content);
    final b = contact._mask(content);
    final c = peer._mask(content);
    if (a | b | c == 0) return _base[content.index];
    return _decide(content, a, b, c);
  }
}

/// File blocks go only on transports built for volume. Large files go
/// only on LAN and Iroh.
bool transportCarries(TransportKind kind, ContentClass content) =>
    ContentRoutes._base[content.index].allows(kind);

/// Content refused per transport: a sparse narrowing. Layers (this device,
/// a contact, what the contact asked for) only ever add refusals.
class ContentRefusals {
  const ContentRefusals([this.byTransport = const {}]);

  final Map<TransportKind, Set<ContentClass>> byTransport;

  static const none = ContentRefusals();

  bool get isEmpty => byTransport.values.every((refused) => refused.isEmpty);

  bool refuses(TransportKind kind, ContentClass content) =>
      byTransport[kind]?.contains(content) ?? false;

  int _mask(ContentClass content) {
    if (byTransport.isEmpty) return 0;
    var mask = 0;
    for (final entry in byTransport.entries) {
      if (entry.value.contains(content)) mask |= 1 << entry.key.index;
    }
    return mask;
  }

  /// Both sets of refusals.
  ContentRefusals union(ContentRefusals other) {
    if (other.isEmpty) return this;
    if (isEmpty) return other;
    return ContentRefusals({
      for (final kind in {...byTransport.keys, ...other.byTransport.keys})
        kind: {...?byTransport[kind], ...?other.byTransport[kind]},
    });
  }

  /// With [content] over [kind] refused or allowed again.
  ContentRefusals withRefused(
    TransportKind kind,
    ContentClass content,
    bool refused,
  ) {
    final next = {
      for (final entry in byTransport.entries) entry.key: {...entry.value},
    };
    final set = next.putIfAbsent(kind, () => {});
    refused ? set.add(content) : set.remove(content);
    if (set.isEmpty) next.remove(kind);
    return ContentRefusals(next);
  }

  /// Unknown transports and classes (from a newer build) are skipped.
  factory ContentRefusals.fromJson(Object? json) {
    if (json is! Map) return none;
    final result = <TransportKind, Set<ContentClass>>{};
    for (final entry in json.entries) {
      final kind = TransportKind.values
          .where((value) => value.name == entry.key)
          .firstOrNull;
      final names = entry.value;
      if (kind == null || names is! List) continue;
      final refused = {
        for (final name in names)
          ?ContentClass.values.where((value) => value.name == name).firstOrNull,
      };
      if (refused.isNotEmpty) result[kind] = refused;
    }
    return ContentRefusals(result);
  }

  Map<String, List<String>> toJson() => {
    for (final entry in byTransport.entries)
      if (entry.value.isNotEmpty)
        entry.key.name: [for (final content in entry.value) content.name]
          ..sort(),
  };

  @override
  bool operator ==(Object other) =>
      other is ContentRefusals && _sameJson(toJson(), other.toJson());

  @override
  int get hashCode => Object.hashAllUnordered(
    toJson().entries.map(
      (entry) => Object.hash(entry.key, entry.value.join(',')),
    ),
  );

  static bool _sameJson(
    Map<String, List<String>> left,
    Map<String, List<String>> right,
  ) =>
      left.length == right.length &&
      left.entries.every(
        (entry) => right[entry.key]?.join(',') == entry.value.join(','),
      );
}

/// Simple choices for people who do not want the full table. LAN is
/// never narrowed by them: it costs nothing.
enum ContentRoutingPreset {
  everything,
  messagesAndSmallFiles,
  messagesOnly;

  ContentRefusals get refusals => switch (this) {
    everything => ContentRefusals.none,
    messagesAndSmallFiles => _beyondLan({
      ContentClass.fileMedium,
      ContentClass.fileLarge,
    }),
    messagesOnly => _beyondLan(fileContentClasses),
  };

  static ContentRefusals _beyondLan(Set<ContentClass> refused) =>
      ContentRefusals({
        for (final kind in TransportKind.values)
          if (kind != TransportKind.lan) kind: refused,
      });

  /// The preset these refusals are, or null for a custom table.
  static ContentRoutingPreset? of(ContentRefusals refusals) {
    for (final preset in values) {
      if (preset.refusals == refusals) return preset;
    }
    return null;
  }
}

/// Classes no layer may refuse: without them contacts and routes are not
/// kept up, and nothing would say a message arrived.
const Set<ContentClass> unrefusableContent = {
  ContentClass.control,
  ContentClass.receipt,
};

/// Whether [content] may go over [kind]: what the transport can carry,
/// less every layer's refusals.
bool contentAllowed(
  TransportKind kind,
  ContentClass content, {
  ContentRefusals device = ContentRefusals.none,
  ContentRefusals contact = ContentRefusals.none,
  ContentRefusals peer = ContentRefusals.none,
}) {
  // The binary fast path needs only one route. Do not iterate every
  // refusal in a custom profile for each block.
  final bit = 1 << kind.index;
  final a = device.refuses(kind, content) ? bit : 0;
  final b = contact.refuses(kind, content) ? bit : 0;
  final c = peer.refuses(kind, content) ? bit : 0;
  if (a | b | c == 0) return transportCarries(kind, content);
  return ContentRoutes._decide(content, a, b, c).allows(kind);
}
