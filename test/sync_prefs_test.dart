import 'package:conest/src/sync/sync_prefs.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('presets', () {
    test('full syncs everything, Saved included', () {
      final full = OwnDeviceSyncPrefs.forMode(OwnDeviceSyncMode.full);
      expect(full.mode, OwnDeviceSyncMode.full);
      for (final category in SyncCategory.values) {
        expect(
          full.amount(category),
          isNot(SyncAmount.off),
          reason: '$category',
        );
      }
      expect(full.amount(SyncCategory.saved), SyncAmount.all);
      expect(full.amount(SyncCategory.messages), SyncAmount.recent);
    });

    test('contacts only leaves messages, media, files and Saved off', () {
      final prefs = OwnDeviceSyncPrefs.forMode(OwnDeviceSyncMode.contactsOnly);
      expect(prefs.amount(SyncCategory.contacts), SyncAmount.all);
      expect(prefs.amount(SyncCategory.settings), SyncAmount.all);
      for (final category in [
        SyncCategory.messages,
        SyncCategory.media,
        SyncCategory.files,
        SyncCategory.saved,
      ]) {
        expect(prefs.amount(category), SyncAmount.off, reason: '$category');
      }
    });

    test('independent syncs nothing', () {
      final prefs = OwnDeviceSyncPrefs.forMode(OwnDeviceSyncMode.independent);
      for (final category in SyncCategory.values) {
        expect(prefs.amount(category), SyncAmount.off, reason: '$category');
      }
    });

    test('Saved can be turned on on its own, and the mode becomes custom', () {
      final prefs = OwnDeviceSyncPrefs.forMode(
        OwnDeviceSyncMode.contactsOnly,
      ).withCategory(SyncCategory.saved, SyncAmount.all);
      expect(prefs.mode, OwnDeviceSyncMode.custom);
      expect(prefs.amount(SyncCategory.saved), SyncAmount.all);
      expect(prefs.amount(SyncCategory.messages), SyncAmount.off);
      expect(prefs.amount(SyncCategory.contacts), SyncAmount.all);
    });

    test('a vault without the field means what the app did before', () {
      final legacy = OwnDeviceSyncPrefs.legacy;
      expect(legacy.mode, OwnDeviceSyncMode.custom);
      expect(legacy.amount(SyncCategory.messages), SyncAmount.recent);
      expect(legacy.windowDays, 30);
      expect(legacy.amount(SyncCategory.saved), SyncAmount.all);
      expect(legacy.amount(SyncCategory.media), SyncAmount.off);
      expect(legacy.amount(SyncCategory.files), SyncAmount.off);
      expect(legacy.amount(SyncCategory.contacts), SyncAmount.all);
    });
  });

  group('stored and sent', () {
    test('an explicit file opt-out survives a default-shaped vault row', () {
      final implicit = OwnDeviceSyncPrefs.legacy;
      final explicit = implicit.withCategory(SyncCategory.files, SyncAmount.off);
      expect(implicit.legacyDefaults, isTrue);
      expect(implicit.toJson(), isNull);
      expect(explicit, isNot(implicit));
      expect(explicit.toJson(), isNotNull);
      final restored = OwnDeviceSyncPrefs.fromJson(explicit.toJson())!;
      expect(restored, explicit);
      expect(restored.legacyDefaults, isFalse);
      expect(restored.allows(SyncCategory.files), isFalse);
    });

    test('it round-trips, and the default is not written', () {
      expect(OwnDeviceSyncPrefs.legacy.toJson(), isNull);
      final prefs = OwnDeviceSyncPrefs.forMode(OwnDeviceSyncMode.full)
          .withWindowDays(90)
          .withMobileData(true)
          .withCategory(SyncCategory.files, SyncAmount.off);
      final back = OwnDeviceSyncPrefs.fromJson(prefs.toJson());
      expect(back, prefs);
      expect(back!.windowDays, 90);
      expect(back.mobileData, isTrue);
      expect(back.amount(SyncCategory.files), SyncAmount.off);
    });

    test('names it does not know are skipped, and a bad amount is off', () {
      final prefs = OwnDeviceSyncPrefs.fromJson({
        'mode': 'nonsense',
        'cats': {
          'messages': 'all',
          'media': 'everything',
          'teleportation': 'all',
          'saved': 7,
        },
        'windowDays': 31,
      });
      expect(prefs, isNotNull);
      expect(prefs!.mode, OwnDeviceSyncMode.custom);
      expect(prefs.amount(SyncCategory.messages), SyncAmount.all);
      expect(prefs.amount(SyncCategory.media), SyncAmount.off);
      expect(prefs.amount(SyncCategory.saved), SyncAmount.off);
      // A category that is not named is off: fail closed.
      expect(prefs.amount(SyncCategory.files), SyncAmount.off);
      expect(OwnDeviceSyncPrefs.windowChoices, contains(prefs.windowDays));
    });

    test('what is not a map is not taken', () {
      expect(OwnDeviceSyncPrefs.fromJson(null), isNull);
      expect(OwnDeviceSyncPrefs.fromJson('full'), isNull);
      expect(OwnDeviceSyncPrefs.fromJson([1, 2]), isNull);
      expect(OwnDeviceSyncPrefs.fromJson({'cats': 'all'}), isNull);
    });

    test('the window is one of the choices', () {
      expect(OwnDeviceSyncPrefs.legacy.withWindowDays(1).windowDays, 7);
      expect(OwnDeviceSyncPrefs.legacy.withWindowDays(45).windowDays, 30);
      expect(OwnDeviceSyncPrefs.legacy.withWindowDays(9999).windowDays, 90);
    });
  });

  group('what two devices may sync', () {
    OwnDeviceSyncPrefs prefs(
      Map<SyncCategory, SyncAmount> cats, {
      int days = 30,
    }) => OwnDeviceSyncPrefs(
      mode: OwnDeviceSyncMode.custom,
      categories: cats,
      windowDays: days,
    );

    test('it is the smaller of the two, per category', () {
      final mine = prefs({
        SyncCategory.messages: SyncAmount.all,
        SyncCategory.saved: SyncAmount.all,
        SyncCategory.contacts: SyncAmount.off,
      });
      final theirs = prefs({
        SyncCategory.messages: SyncAmount.recent,
        SyncCategory.saved: SyncAmount.off,
        SyncCategory.contacts: SyncAmount.all,
      });
      final scope = OwnDeviceScope(mine: mine, theirs: theirs);
      expect(scope.amount(SyncCategory.messages), SyncAmount.recent);
      expect(scope.amount(SyncCategory.saved), SyncAmount.off);
      expect(scope.amount(SyncCategory.contacts), SyncAmount.off);
    });

    test('a device that has not said what it wants gets what the app did '
        'before', () {
      final scope = OwnDeviceScope(
        mine: OwnDeviceSyncPrefs.forMode(OwnDeviceSyncMode.full),
        theirs: null,
      );
      expect(scope.amount(SyncCategory.messages), SyncAmount.recent);
      expect(scope.amount(SyncCategory.saved), SyncAmount.all);
      expect(scope.amount(SyncCategory.media), SyncAmount.off);
    });

    test('the window is the shorter of the two when both are recent', () {
      final scope = OwnDeviceScope(
        mine: prefs({SyncCategory.messages: SyncAmount.recent}, days: 90),
        theirs: prefs({SyncCategory.messages: SyncAmount.recent}, days: 7),
      );
      expect(scope.windowFor(SyncCategory.messages), const Duration(days: 7));
      // `all` on one side leaves the other's window.
      final one = OwnDeviceScope(
        mine: prefs({SyncCategory.messages: SyncAmount.all}),
        theirs: prefs({SyncCategory.messages: SyncAmount.recent}, days: 7),
      );
      expect(one.windowFor(SyncCategory.messages), const Duration(days: 7));
      // `all` on both has none; off is no time at all.
      final both = OwnDeviceScope(
        mine: prefs({SyncCategory.saved: SyncAmount.all}),
        theirs: prefs({SyncCategory.saved: SyncAmount.all}),
      );
      expect(both.windowFor(SyncCategory.saved), isNull);
      expect(both.windowFor(SyncCategory.files), Duration.zero);
    });
  });

  test('changing a preset cannot silently opt a device into mobile data', () {
    final prefs = OwnDeviceSyncPrefs.legacy.withMode(OwnDeviceSyncMode.full);
    expect(prefs.mobileData, isFalse);
    final edited = prefs.withMobileData(true).withWindowDays(7);
    final restored = OwnDeviceSyncPrefs.fromJson(edited.toJson())!;
    final custom = restored.withMode(OwnDeviceSyncMode.custom);
    expect(custom.categories, prefs.categories);
    expect(custom.mobileData, isTrue);
    expect(restored.mobileData, isTrue);
    expect(restored.windowDays, 7);
  });

  test('restarting keeps the same scope in both directions', () {
    for (final a in OwnDeviceSyncMode.values) {
      for (final b in OwnDeviceSyncMode.values) {
        final left = OwnDeviceSyncPrefs.forMode(a).withWindowDays(7);
        final right = OwnDeviceSyncPrefs.forMode(b).withWindowDays(90);
        final forward = OwnDeviceScope(mine: left, theirs: right);
        final reverse = OwnDeviceScope(
          mine: OwnDeviceSyncPrefs.fromJson(right.toWire())!,
          theirs: OwnDeviceSyncPrefs.fromJson(left.toWire())!,
        );
        for (final category in SyncCategory.values) {
          expect(forward.amount(category), reverse.amount(category));
          expect(forward.windowFor(category), reverse.windowFor(category));
          if (!left.allows(category) || !right.allows(category)) {
            expect(reverse.windowFor(category), Duration.zero);
          }
        }
      }
    }
  });
}
