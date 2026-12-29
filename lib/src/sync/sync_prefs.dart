/// What this device wants to sync with the account's other devices (M33):
/// a mode, an amount per category, how far back, and whether media and
/// files may use mobile data. Persisted by name, append only; a name this
/// build does not know is never guessed at: an amount that is not known is
/// off.
library;

import 'policy_core.dart';

/// How a device syncs as a whole. `custom` is what any edit of a category
/// makes of a preset. Persisted by name: append only.
enum OwnDeviceSyncMode { full, contactsOnly, independent, custom }

/// What is synced. Saved is its own category, so it can be synced in full
/// while contacts stay limited. Persisted by name: append only.
enum SyncCategory { messages, media, files, contacts, settings, saved }

/// How much of a category. `recent` is the last window of days (and a few
/// hundred per chat); for media and files it means bytes fetched by
/// themselves inside the window. `off` for media and files still shows the
/// details of a file. Persisted by name: append only.
enum SyncAmount { off, recent, all }

class OwnDeviceSyncPrefs {
  factory OwnDeviceSyncPrefs({
    required OwnDeviceSyncMode mode,
    required Map<SyncCategory, SyncAmount> categories,
    int windowDays = defaultWindowDays,
    bool mobileData = false,
  }) {
    var values = 0;
    for (final category in SyncCategory.values) {
      final amount = categories[category] ?? SyncAmount.off;
      values |= amount.index << (2 * category.index);
    }
    return OwnDeviceSyncPrefs._(
      mode,
      SyncPolicyCore.preferences(0, values, windowDays),
      mobileData,
    );
  }

  OwnDeviceSyncPrefs._(this.mode, int plan, this.mobileData)
    : _limits = plan & 0xffffffffffff,
      windowDays = plan >> 48,
      categories = Map.unmodifiable({
        for (final category in SyncCategory.values)
          category: switch ((plan >> (8 * category.index)) & 255) {
            0 => SyncAmount.off,
            255 => SyncAmount.all,
            final value when value == plan >> 48 => SyncAmount.recent,
            _ => throw StateError('Invalid category limit'),
          },
      });

  final int _limits;

  /// The windows on offer: the last week, month or three months.
  static const List<int> windowChoices = [7, 30, 90];
  static const int defaultWindowDays = 30;

  final OwnDeviceSyncMode mode;
  final Map<SyncCategory, SyncAmount> categories;
  final int windowDays;

  /// Media and files may use a metered network (messages always may).
  final bool mobileData;

  /// What a vault without the field means: what the app did before: the
  /// last 30 days of chats and all of Saved, no bytes of files fetched by
  /// themselves, and the other devices' contacts and settings as the
  /// account's own switches say.
  static final OwnDeviceSyncPrefs legacy = OwnDeviceSyncPrefs._(
    OwnDeviceSyncMode.custom,
    SyncPolicyCore.preferences(4, 0, defaultWindowDays),
    false,
  );

  factory OwnDeviceSyncPrefs.forMode(OwnDeviceSyncMode mode) =>
      mode == OwnDeviceSyncMode.custom
      ? legacy
      : _preset(mode, defaultWindowDays, false);

  static OwnDeviceSyncPrefs _preset(
    OwnDeviceSyncMode mode,
    int days,
    bool mobile,
  ) {
    final preset = switch (mode) {
      OwnDeviceSyncMode.full => 1,
      OwnDeviceSyncMode.contactsOnly => 2,
      OwnDeviceSyncMode.independent => 3,
      OwnDeviceSyncMode.custom => throw ArgumentError.value(mode),
    };
    return OwnDeviceSyncPrefs._(
      mode,
      SyncPolicyCore.preferences(preset, 0, days),
      mobile,
    );
  }

  /// Preserve the more restrictive limits until the vault save succeeds.
  ({bool unchanged, bool expands, bool allowed, int days, bool all})?
  planHistory(int days, bool all, {bool confirmed = false}) {
    final bits = SyncPolicyCore.historyEdit(
      _limits,
      days,
      custom: mode == OwnDeviceSyncMode.custom,
      all: all,
      confirmed: confirmed,
    );
    if (bits == 0) return null;
    final action = bits & 7;
    return (
      unchanged: action == 1,
      expands: action == 3 || action == 4,
      allowed: action != 3,
      days: bits >> 8,
      all: bits & 8 != 0,
    );
  }

  /// Build a draft from an explicit preset. A shortcut never opts into
  /// sharing settings on a device where that choice is hidden. Independent
  /// turns every category off without changing the separate sharing switch.
  Map<SyncCategory, SyncAmount> presetChoices(
    OwnDeviceSyncMode preset, {
    required bool shareSettings,
  }) {
    if (preset == OwnDeviceSyncMode.custom) return categories;
    final values = _preset(preset, windowDays, mobileData).categories;
    if (shareSettings || preset == OwnDeviceSyncMode.independent) return values;
    return Map.unmodifiable({
      ...values,
      SyncCategory.settings: amount(SyncCategory.settings),
    });
  }

  /// Widening the shared period expands every retained recent category,
  /// including those whose menu value did not change. Preserve implicit
  /// legacy behavior when the final selection is unchanged.
  ({OwnDeviceSyncPrefs next, Set<SyncCategory> expanded, bool allowed})?
  planCategories(
    Map<SyncCategory, SyncAmount> choices, {
    required bool shareSettings,
    bool confirmed = false,
    int? days,
    OwnDeviceSyncMode preset = OwnDeviceSyncMode.custom,
  }) {
    final period = days ?? windowDays;
    if (period != windowDays && period != 7 && period != 30) return null;
    final selected = {...categories, ...choices};
    if (preset != OwnDeviceSyncMode.custom) {
      final draft = presetChoices(preset, shareSettings: shareSettings);
      if (draft.keys.any((key) => draft[key] != selected[key])) return null;
    }
    final next = OwnDeviceSyncPrefs(
      mode: preset,
      categories: selected,
      windowDays: selected.containsValue(SyncAmount.recent)
          ? period
          : windowDays,
      mobileData: mobileData,
    );
    final bits = SyncPolicyCore.categoryEdit(
      _limits,
      next._limits,
      next.windowDays,
      shareSettings: shareSettings,
      confirmed: confirmed,
    );
    if (bits < 0 || bits > 8191) return null;
    return (
      next: bits & 63 == 0 ? this : next,
      expanded: {
        for (final category in SyncCategory.values)
          if (bits & (64 << category.index) != 0) category,
      },
      allowed: bits & 4096 != 0,
    );
  }

  /// Both dates must fit the selected window. Saturate before subtracting
  /// to avoid overflow at the two extremes of the persisted date range.
  bool allowsFile({
    required bool saved,
    required bool media,
    required bool history,
    required bool manual,
    required DateTime descriptor,
    required DateTime? message,
    required DateTime Function() clock,
  }) {
    final category = media ? SyncCategory.media : SyncCategory.files;
    final now = !manual && amount(category) == SyncAmount.recent
        ? clock().microsecondsSinceEpoch
        : null;
    int age(DateTime? stamp) {
      if (now == null || stamp == null) return 0;
      final at = stamp.microsecondsSinceEpoch;
      if (at >= now) return 0;
      const oldest = 90 * Duration.microsecondsPerDay;
      return at <= now - oldest ? oldest : now - at;
    }

    return SyncPolicyCore.fileAllowed(
      _limits,
      saved: saved,
      media: media,
      legacy: legacyDefaults,
      history: history,
      manual: manual,
      descriptorUs: age(descriptor),
      messageUs: age(message),
    );
  }

  SyncAmount amount(SyncCategory category) =>
      categories[category] ?? SyncAmount.off;

  bool allows(SyncCategory category) => amount(category) != SyncAmount.off;

  OwnDeviceSyncPrefs withMode(OwnDeviceSyncMode next) => next == mode
      ? this
      : next == OwnDeviceSyncMode.custom
      ? OwnDeviceSyncPrefs(
          mode: next,
          categories: categories,
          windowDays: windowDays,
          mobileData: mobileData,
        )
      : _preset(next, windowDays, mobileData);

  /// Any change to one category leaves the presets: the mode is custom.
  OwnDeviceSyncPrefs withCategory(SyncCategory category, SyncAmount amount) =>
      OwnDeviceSyncPrefs(
        mode: OwnDeviceSyncMode.custom,
        categories: {...categories, category: amount},
        windowDays: windowDays,
        mobileData: mobileData,
      );

  OwnDeviceSyncPrefs withWindowDays(int days) => OwnDeviceSyncPrefs(
    mode: mode,
    categories: categories,
    windowDays: days,
    mobileData: mobileData,
  );

  OwnDeviceSyncPrefs withMobileData(bool allowed) => OwnDeviceSyncPrefs(
    mode: mode,
    categories: categories,
    windowDays: windowDays,
    mobileData: allowed,
  );

  /// What goes in the vault: null when it is the default, so a vault that
  /// never chose reads and writes as before.
  Map<String, Object?>? toJson() => legacyDefaults ? null : toWire();

  // An explicit choice of metadata only can have the same category
  // values as an absent field. Never turn it into an implicit live copy.
  bool get legacyDefaults => identical(this, legacy);

  /// Bound outbound pages by the limits of deployed peers.
  late final OwnDeviceScope legacyScope = OwnDeviceScope(mine: this);

  /// What goes to the other devices (`prefs`).
  Map<String, Object?> toWire() => {
    'mode': mode.name,
    'cats': {
      for (final category in SyncCategory.values)
        category.name: amount(category).name,
    },
    'windowDays': windowDays,
    if (mobileData) 'mobileData': true,
  };

  /// Null for what is not a map of prefs. Names this build does not know
  /// are skipped; a category that is missing or has an amount it does not
  /// know is off.
  static OwnDeviceSyncPrefs? fromJson(Object? json) {
    if (json is! Map) return null;
    final cats = json['cats'];
    if (cats != null && cats is! Map) return null;
    final mode = OwnDeviceSyncMode.values
        .where((value) => value.name == json['mode'])
        .firstOrNull;
    final days = json['windowDays'];
    return OwnDeviceSyncPrefs(
      mode: mode ?? OwnDeviceSyncMode.custom,
      categories: {
        for (final category in SyncCategory.values)
          category:
              SyncAmount.values
                  .where(
                    (value) => cats is Map && value.name == cats[category.name],
                  )
                  .firstOrNull ??
              SyncAmount.off,
      },
      windowDays: days is int ? days : defaultWindowDays,
      mobileData: json['mobileData'] == true,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is OwnDeviceSyncPrefs &&
      other.mode == mode &&
      other.legacyDefaults == legacyDefaults &&
      other.windowDays == windowDays &&
      other.mobileData == mobileData &&
      SyncCategory.values.every(
        (category) => other.amount(category) == amount(category),
      );

  @override
  int get hashCode => Object.hash(
    mode,
    legacyDefaults,
    windowDays,
    mobileData,
    Object.hashAll([for (final c in SyncCategory.values) amount(c)]),
  );
}

/// What two devices may sync with each other: for each category the
/// smaller of what this device and the other want. A device that has not
/// said what it wants gets what the app did before it could say.
class OwnDeviceScope {
  OwnDeviceScope({required this.mine, OwnDeviceSyncPrefs? theirs})
    : theirs = theirs ?? OwnDeviceSyncPrefs.legacy;

  final OwnDeviceSyncPrefs mine;
  final OwnDeviceSyncPrefs theirs;

  late final int _limits = SyncPolicyCore.intersect(
    mine._limits,
    theirs._limits,
  );
  int _days(SyncCategory category) => (_limits >> (category.index * 8)) & 255;

  SyncAmount amount(SyncCategory category) => switch (_days(category)) {
    0 => SyncAmount.off,
    255 => SyncAmount.all,
    _ => SyncAmount.recent,
  };

  bool allows(SyncCategory category) => _days(category) != 0;

  /// Zero disables the category. A null duration has no age limit.
  Duration? windowFor(SyncCategory category) {
    final days = _days(category);
    return days == 255 ? null : Duration(days: days);
  }
}
