import 'package:conest/src/feature_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  DateTime instant(int micros) =>
      DateTime.fromMicrosecondsSinceEpoch(micros, isUtc: true);

  test(
    'a timed mute survives unrelated writes and ends at its exact deadline',
    () {
      ConversationSettings update({
        bool? muted,
        Duration? duration,
        bool? pin,
        DateTime? previous,
        bool permanent = false,
      }) => ConversationSettings.update(
        now: instant(10),
        previous: previous,
        wasPinned: false,
        wasArchived: true,
        wasPermanent: permanent,
        wasMentionsOnly: true,
        muted: muted,
        mutedFor: duration,
        pinned: pin,
      );
      final timed = update(
        muted: true,
        duration: const Duration(microseconds: 3),
      );
      expect(timed.changed, isTrue);
      expect(timed.dismiss, isTrue);
      expect(timed.permanent, isFalse);
      expect(timed.until, instant(13));
      final pin = update(pin: true, previous: timed.until);
      expect(pin.until, instant(13));
      expect(pin.pinned && pin.archived && pin.mentionsOnly, isTrue);
      expect(pin.dismiss, isFalse);
      expect(conversationMuted(false, pin.until, instant(12)), isTrue);
      expect(conversationMuted(false, pin.until, instant(13)), isFalse);
      final forever = update(muted: true, previous: pin.until);
      expect(forever.permanent, isTrue);
      expect(forever.until, isNull);
      expect(conversationMuted(true, null, instant(30)), isTrue);
      final clear = update(muted: false, permanent: true, previous: pin.until);
      expect(clear.permanent, isFalse);
      expect(clear.until, isNull);
      expect(update().changed, isFalse);
      expect(update(muted: true, duration: Duration.zero).dismiss, isFalse);
    },
  );

  test(
    'folder actions reject stale ordinal changes and keep the 48-unit limit',
    () {
      expect(
        folderAction(FolderEvent.create, 0, name: 'a' * 48),
        FolderAction.create,
      );
      expect(
        folderAction(FolderEvent.create, 0, name: 'a' * 49),
        FolderAction.invalidName,
      );
      expect(
        folderAction(FolderEvent.update, 2, index: 3),
        FolderAction.missing,
      );
      expect(
        folderAction(FolderEvent.update, 2, index: 1),
        FolderAction.update,
      );
      expect(folderAction(FolderEvent.delete, 2, index: -1), FolderAction.skip);
      expect(
        folderAction(FolderEvent.reorder, 2, index: 0, destination: 1),
        FolderAction.reorder,
      );
      expect(
        folderAction(FolderEvent.reorder, 2, index: 0, destination: 2),
        FolderAction.skip,
      );
    },
  );

  test(
    'folder IDs retain their first trimmed spelling and never truncate large lists',
    () {
      ChatFolder create(Iterable<String> ids) => ChatFolder(
        id: 'work',
        name: 'Work',
        conversationIds: ids,
        createdAt: instant(0),
        updatedAt: instant(1),
      );
      final ids = [
        ' a ',
        'b',
        '\ud800',
        '',
        '  ',
        '\udc00',
        'b',
        'a',
        '\ud800',
      ];
      final folder = create(ids);
      ids.clear();
      expect(folder.conversationIds, ['a', 'b', '\ud800', '\udc00']);
      expect(
        ChatFolder.fromJson(folder.toJson()).conversationIds,
        folder.conversationIds,
      );
      final large = create([for (var i = 0; i < 2050; i++) '$i', '2', 'end']);
      expect(large.conversationIds.length, 2051);
      expect(large.conversationIds.last, 'end');
      final longId = 'x' * 131073;
      expect(create(['a', longId, 'a', 'end']).conversationIds, [
        'a',
        longId,
        'end',
      ]);
    },
  );
}
