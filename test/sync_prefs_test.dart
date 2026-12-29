import 'dart:io';

import 'package:conest/src/sync/policy_core.dart';
import 'package:conest/src/sync/sync_prefs.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('category edits preserve defaults and isolate sharing consent', () {
    final mode = Platform.environment['CONEST_SYNC_CATEGORIES_NATIVE'];
    if (mode != null) expect(SyncPolicyCore.hasNativeCategories, mode == '1');
    final before = OwnDeviceSyncPrefs.legacy;
    final unchanged = before.planCategories(before.categories, shareSettings: false)!;
    expect(unchanged.next, same(before));
    expect(unchanged.expanded, isEmpty);
    const mixed = {
      SyncCategory.messages: SyncAmount.off,
      SyncCategory.files: SyncAmount.recent,
    };
    final request = before.planCategories(mixed, shareSettings: false)!;
    expect(request.allowed, isFalse);
    expect(request.expanded, {SyncCategory.files});
    final approved = before.planCategories(mixed, shareSettings: false, confirmed: true)!;
    expect(approved.allowed, isTrue);
    expect(approved.next.windowDays, before.windowDays);
    expect(approved.next.mobileData, before.mobileData);
    expect(approved.next.allows(SyncCategory.messages), isFalse);
    expect(approved.next.amount(SyncCategory.files), SyncAmount.recent);
    final off = OwnDeviceSyncPrefs.forMode(OwnDeviceSyncMode.independent);
    for (final forbidden in [
      {SyncCategory.settings: SyncAmount.all},
      {SyncCategory.contacts: SyncAmount.recent},
      {SyncCategory.messages: SyncAmount.all},
    ]) {
      expect(off.planCategories(forbidden, shareSettings: false, confirmed: true), isNull);
    }
    final narrowed = before.planCategories({SyncCategory.saved: SyncAmount.off}, shareSettings: false)!;
    expect(narrowed.expanded, isEmpty);
    expect(narrowed.allowed, isTrue);
  });

  test('preset drafts require the same choices and settings consent', () {
    const off = OwnDeviceSyncMode.independent;
    const contacts = OwnDeviceSyncMode.contactsOnly;
    const full = OwnDeviceSyncMode.full;
    final independent = OwnDeviceSyncPrefs.forMode(off);
    for (final preset in [contacts, full]) {
      for (final share in [false, true]) {
        final draft = independent.presetChoices(preset, shareSettings: share);
        final review = independent.planCategories(
          draft, preset: preset, shareSettings: share,
        )!;
        expect(review.allowed, isFalse);
        expect(review.expanded.contains(SyncCategory.settings), share);
        final accepted = independent.planCategories(
          draft, preset: preset, shareSettings: share, confirmed: true,
        )!;
        expect(accepted.next.mode, preset);
        expect(accepted.next.allows(SyncCategory.settings), share);
        expect(accepted.next.allows(SyncCategory.saved), preset == full);
        expect(accepted.next.allows(SyncCategory.contacts), isTrue);
        expect(OwnDeviceSyncPrefs.fromJson(accepted.next.toWire()), accepted.next);
        final changed = {...draft, SyncCategory.contacts: SyncAmount.off};
        expect(independent.planCategories(
          changed, preset: preset, shareSettings: share, confirmed: true,
        ), isNull);
      }
    }
    final before = OwnDeviceSyncPrefs.legacy;
    final stop = before.presetChoices(off, shareSettings: false);
    final plan = before.planCategories(stop, preset: off, shareSettings: false)!;
    expect(plan.allowed, isTrue);
    expect(plan.next, independent);
  });

  test('a category date edit rechecks all recent scopes before widening', () {
    final before = OwnDeviceSyncPrefs.legacy
        .withCategory(SyncCategory.media, SyncAmount.recent)
        .withCategory(SyncCategory.files, SyncAmount.recent);
    final narrow = before.planCategories(
      const {},
      days: 7,
      shareSettings: false,
    )!;
    expect(narrow.allowed, isTrue);
    expect(narrow.next.windowDays, 7);
    expect(narrow.next.categories, before.categories);
    const edits = {SyncCategory.media: SyncAmount.off};
    final wider = narrow.next.planCategories(
      edits,
      days: 30,
      shareSettings: false,
    )!;
    expect(wider.allowed, isFalse);
    expect(wider.expanded, {SyncCategory.messages, SyncCategory.files});
    final approved = narrow.next.planCategories(
      edits,
      days: 30,
      confirmed: true,
      shareSettings: false,
    )!;
    expect(approved.allowed, isTrue);
    expect(approved.next.windowDays, 30);
    expect(approved.next.amount(SyncCategory.saved), SyncAmount.all);
    expect(approved.next.amount(SyncCategory.media), SyncAmount.off);
    for (final invalid in [0, 8, 29, 90]) {
      expect(before.planCategories({}, days: invalid, shareSettings: false), isNull);
    }
    final old = before.withWindowDays(90);
    expect(old.planCategories({}, days: 90, shareSettings: false)!.next, same(old));
    final off = OwnDeviceSyncPrefs.forMode(OwnDeviceSyncMode.independent);
    expect(off.planCategories({}, days: 7, shareSettings: false)!.next, same(off));
  });

  test('file scope distinguishes an explicit download from automatic bytes', () {
    final expected = Platform.environment['CONEST_SYNC_FILE_SCOPE_NATIVE'];
    if (expected != null) expect(SyncPolicyCore.hasNativeFileScope, expected == '1');
    final now = DateTime.utc(2026, 12, 1);
    final edge = now.subtract(const Duration(days: 7));
    final inside = edge.add(const Duration(microseconds: 1));
    final legacy = OwnDeviceSyncPrefs.legacy;
    final explicit = legacy.withWindowDays(30);
    final saved = legacy.withWindowDays(7)
        .withCategory(SyncCategory.messages, SyncAmount.off)
        .withCategory(SyncCategory.media, SyncAmount.recent);
    bool allow(
      OwnDeviceSyncPrefs prefs, {
      bool manual = false,
      bool history = false,
      bool media = false,
      bool note = true,
      DateTime? message,
      DateTime? file,
    }) => prefs.allowsFile(
      saved: note,
      media: media,
      manual: manual,
      history: history,
      descriptor: file ?? now,
      message: message,
      clock: () => now,
    );
    expect(allow(legacy), isTrue);
    expect(allow(legacy, history: true), isFalse);
    expect(allow(explicit), isFalse);
    expect(allow(saved, manual: true), isTrue);
    expect(allow(saved, manual: true, note: false), isFalse);
    expect(allow(saved, history: true, manual: true), isFalse);
    expect(allow(saved, media: true, history: true, file: inside, message: inside), isTrue);
    expect(allow(saved, media: true, message: edge), isFalse);
    expect(allow(saved, media: true, file: edge), isFalse);
    expect(allow(saved, media: true, note: false), isFalse);
  });

  test('fast consent cannot survive expiry on either clock or a rollback', () {
    final mode = Platform.environment['CONEST_SYNC_CONSENT_NATIVE'];
    if (mode != null) expect(SyncPolicyCore.hasNativeConsent, mode == '1');
    const lifetime = Duration(hours: 6);
    final limit = lifetime.inMicroseconds;
    expect(SyncPolicyCore.confirmed(0, 0, limit, limit), isFalse);
    expect(SyncPolicyCore.confirmed(0, limit, 0, limit), isFalse);
    expect(SyncPolicyCore.confirmed(0, limit - 1, limit - 1, limit), isTrue);
    final start = DateTime.utc(2026, 12, 1);
    final ticket = FastSyncConsent(start);
    final late = start.add(const Duration(hours: 5));
    expect(ticket.current(late, lifetime), isTrue);
    expect(ticket.current(late, lifetime), isTrue);
    expect(ticket.current(late.subtract(const Duration(seconds: 1)), lifetime), isFalse);
    expect(ticket.current(late, lifetime), isFalse);
  });

  test('saved limits are explicit even with a preset name', () {
    final expected = Platform.environment['CONEST_SYNC_PREFERENCES_NATIVE'];
    if (expected != null) {
      expect(SyncPolicyCore.hasNativePreferences, expected == '1');
    }
    for (final (days, window) in [
      (-0x8000000000000000, 7),
      (18, 7),
      (19, 30),
      (60, 30),
      (61, 90),
      (0x7fffffffffffffff, 90),
    ]) {
      final p = OwnDeviceSyncPrefs.fromJson({
        'mode': 'full',
        'cats': {'messages': 'recent'},
        'windowDays': days,
      })!;
      expect(p.windowDays, window);
      expect(p.amount(SyncCategory.messages), SyncAmount.recent);
      expect(p.allows(SyncCategory.saved), isFalse);
      expect(p.planHistory(7, true, confirmed: true), isNull);
    }
  });

  test(
    'mixed expansions keep both stricter limits while storage is pending',
    () {
      final old = OwnDeviceSyncPrefs.legacy.withCategory(
        SyncCategory.saved,
        SyncAmount.recent,
      );
      final prompt = old.planHistory(7, true)!;
      expect(prompt.allowed, isFalse);
      expect(prompt.expands, isTrue);
      final accepted = old.planHistory(7, true, confirmed: true)!;
      expect(accepted.allowed, isTrue);
      expect(accepted.days, 7);
      expect(accepted.all, isFalse);
      expect(old.planHistory(30, false)!.unchanged, isTrue);
      expect(old.planHistory(90, true, confirmed: true), isNull);
      expect(
        old
            .withCategory(SyncCategory.media, SyncAmount.recent)
            .planHistory(7, false),
        isNull,
      );
    },
  );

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
      final explicit = implicit.withCategory(
        SyncCategory.files,
        SyncAmount.off,
      );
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
