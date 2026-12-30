/// What a Telegram client shows, parsed from TDLib's JSON. Everything from
/// TDLib is treated as untrusted data: sizes and counts are bounded and
/// unknown shapes degrade to a placeholder.
library;

import 'dart:collection';

import 'telegram_content_access.dart';
import 'telegram_inbox.dart';
import 'telegram_outbox.dart';
import 'telegram_poll.dart';
import 'telegram_posting.dart';
import 'telegram_photo.dart';
import 'telegram_spoilers.dart';

const int maxTelegramChats = 3000;
const int maxTelegramMessagesPerChat = 400;
const int maxTelegramTextChars = 20000;
const int maxTelegramNameChars = 200;
const int maxTelegramReactions = 32;

/// TDLib sends int64 as strings and smaller integers as numbers.
int? tdInt(Object? value) => switch (value) {
  int number => number,
  String text => int.tryParse(text),
  _ => null,
};

/// Reject values outside Dart's representable DateTime range before scaling.
DateTime? tdDateTime(int seconds) {
  const maxSeconds = 8640000000000;
  if (seconds < -maxSeconds || seconds > maxSeconds) return null;
  return DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true);
}

// int.tryParse also accepts hex and whitespace, including spellings of zero.
int? tdDecimalInt(Object? value) {
  if (value is int) return value;
  if (value is! String || value.length > 20) return null;
  final parsed = int.tryParse(value);
  return parsed != null && parsed.toString() == value ? parsed : null;
}

String tdText(Object? value, int limit) {
  if (value is! String) return '';
  return value.length <= limit ? value : value.substring(0, limit);
}

enum TgChatKind { private, group, channel, secret, saved, other }

enum TgContentKind {
  text,
  photo,
  video,
  videoNote,
  document,
  voice,
  audio,
  sticker,
  poll,
  other,

  /// The sender deleted the message; its content is dropped, not kept.
  deleted,
}

/// A file TDLib downloads on request.
class TgFile {
  const TgFile({
    required this.id,
    this.name = '',
    this.size = 0,
    this.path,
    this.downloading = false,
    this.downloadedBytes = 0,
  });

  final int id;
  final String name;
  final int size;

  /// Where TDLib put it once downloaded.
  final String? path;
  final bool downloading;
  final int downloadedBytes;

  bool get downloaded => path != null;

  TgFile withProgress(Map<String, dynamic> file) {
    final local = file['local'];
    final completed = local is Map && local['is_downloading_completed'] == true;
    final rawPath = local is Map ? local['path'] : null;
    final localPath =
        rawPath is String &&
            rawPath.length <= 4096 &&
            !rawPath.contains('\u0000')
        ? rawPath
        : '';
    return TgFile(
      id: id,
      name: name,
      size: tdInt(file['size']) ?? size,
      path: completed && localPath.isNotEmpty ? localPath : null,
      downloading: local is Map && local['is_downloading_active'] == true,
      downloadedBytes: local is Map
          ? (tdInt(local['downloaded_size']) ?? 0)
          : 0,
    );
  }

  static TgFile? parse(Object? json, {String name = ''}) {
    if (json is! Map) return null;
    final id = tdInt(json['id']);
    if (id == null) return null;
    return TgFile(
      id: id,
      name: tdText(name, 255),
    ).withProgress(Map<String, dynamic>.from(json));
  }
}

class TgContent {
  const TgContent(
    this.kind, {
    this.text = '',
    this.file,
    this.typeName = '',
    this.captionAboveMedia = false,
    this.poll,
    this.spoilers,
    this.mediaSpoiler = false,
    this.listened,
    this.viewed,
    this.secret = false,
  });

  final TgContentKind kind;

  /// Ordinary message projections always conceal text marked as a spoiler.
  final String text;
  final TelegramSpoilers? spoilers;
  final bool mediaSpoiler;
  String get originalText => spoilers?.original ?? text;

  bool sameText(TgContent other) =>
      text == other.text &&
      (spoilers?.same(other.spoilers) ?? other.spoilers == null);
  final TgFile? file;

  /// TDLib's content type when it is not one Conest shows.
  final String typeName;
  final bool captionAboveMedia;

  /// Confirmed by TDLib for voice notes. Missing on older snapshots.
  final bool? listened;
  final TelegramPoll? poll;
  final bool? viewed;
  bool get isVideo =>
      kind == TgContentKind.video || kind == TgContentKind.videoNote;
  bool? get noteOpened => switch (kind) {
    TgContentKind.voice => listened,
    TgContentKind.videoNote => viewed,
    _ => null,
  };
  final bool secret;

  bool get supportsCaption => switch (kind) {
    TgContentKind.photo ||
    TgContentKind.video ||
    TgContentKind.document ||
    TgContentKind.voice ||
    TgContentKind.audio => true,
    _ => false,
  };

  static const deleted = TgContent(TgContentKind.deleted);

  // A transfer can appear in many messages with different captions. Share
  // only an opaque token between progress snapshots of the same content.
  // Weak keys let old snapshots and local file paths leave memory.
  static final _fileRevisions = Expando<Object>();
  Object get revision =>
      file == null ? this : (_fileRevisions[this] ??= Object());

  TgContent withFile(TgFile? next, {bool? listened, bool? viewed}) {
    final updated = TgContent(
      kind,
      text: text,
      file: next,
      typeName: typeName,
      captionAboveMedia: captionAboveMedia,
      poll: poll,
      spoilers: spoilers,
      mediaSpoiler: mediaSpoiler,
      listened: listened ?? this.listened,
      viewed: viewed ?? this.viewed,
      secret: secret,
    );
    if (next != null && next.id == file?.id && next.name == file?.name) {
      _fileRevisions[updated] = revision;
    }
    return updated;
  }

  static TgContent parse(Object? json) {
    if (json is! Map) return const TgContent(TgContentKind.other);
    final type = json['@type'];
    TgContent formatted(
      TgContentKind kind,
      Object? body, {
      bool secret = false,
      bool captionAboveMedia = false,
      TgFile? file,
      bool? listened,
    }) {
      final original = body is Map
          ? tdText(body['text'], maxTelegramTextChars)
          : '';
      final spoilers = body is Map
          ? TelegramSpoilers.parse(original, body['entities'])
          : null;
      return TgContent(
        kind,
        text: spoilers?.masked ?? original,
        spoilers: spoilers,
        mediaSpoiler:
            json['has_spoiler'] != null && json['has_spoiler'] != false,
        secret: secret,
        captionAboveMedia: captionAboveMedia,
        file: file,
        listened: listened,
      );
    }

    switch (type) {
      case 'messageText':
        return formatted(TgContentKind.text, json['text']);
      case 'messagePhoto':
        final photo = json['photo'];
        final secret = json['is_secret'];
        TgFile? best;
        // Secret photos require a separate press-and-hold experience. Never
        // expose their path to the normal viewer or external file actions.
        if ((secret == null || secret == false) &&
            photo is Map &&
            photo['sizes'] is List) {
          final sizes = photo['sizes'] as List;
          final rows = <TelegramPhotoVariant>[];
          for (final size in sizes.take(TelegramPhoto.variants)) {
            final file = size is Map ? size['photo'] : null;
            if (size is! Map || file is! Map) {
              rows.add((0, 0, 0, 0));
              continue;
            }
            rows.add((
              tdDecimalInt(file['id']) ?? 0,
              tdDecimalInt(file['size'] ?? 0) ?? -1,
              tdDecimalInt(size['width'] ?? 0) ?? -1,
              tdDecimalInt(size['height'] ?? 0) ?? -1,
            ));
          }
          final at = TelegramPhoto.select(rows);
          if (at != null) {
            best = TgFile.parse(sizes[at]['photo'], name: 'photo.jpg');
          }
        }
        return formatted(
          TgContentKind.photo,
          json['caption'],
          secret: secret != null && secret != false,
          captionAboveMedia: json['show_caption_above_media'] == true,
          file: best,
        );
      case 'messageVideo':
        final video = json['video'];
        return formatted(
          TgContentKind.video,
          json['caption'],
          secret: json['is_secret'] != null && json['is_secret'] != false,
          captionAboveMedia: json['show_caption_above_media'] == true,
          file:
              video is Map &&
                  (json['is_secret'] == null || json['is_secret'] == false)
              ? TgFile.parse(
                  video['video'],
                  name: tdText(video['file_name'], 255),
                )
              : null,
        );
      case 'messageVideoNote':
        final note = json['video_note'];
        final secret = json['is_secret'] != false;
        return TgContent(
          TgContentKind.videoNote,
          secret: secret,
          viewed: json['is_viewed'] is bool ? json['is_viewed'] as bool : null,
          file: note is Map && !secret
              ? TgFile.parse(note['video'], name: 'video-note.mp4')
              : null,
        );
      case 'messageDocument':
        final document = json['document'];
        return formatted(
          TgContentKind.document,
          json['caption'],
          file: document is Map
              ? TgFile.parse(
                  document['document'],
                  name: tdText(document['file_name'], 255),
                )
              : null,
        );
      case 'messageVoiceNote':
        final voice = json['voice_note'];
        return formatted(
          TgContentKind.voice,
          json['caption'],
          listened: json['is_listened'] is bool
              ? json['is_listened'] as bool
              : null,
          file: voice is Map
              ? TgFile.parse(voice['voice'], name: 'voice.ogg')
              : null,
        );
      case 'messageAudio':
        final audio = json['audio'];
        return formatted(
          TgContentKind.audio,
          json['caption'],
          file: audio is Map
              ? TgFile.parse(
                  audio['audio'],
                  name: tdText(audio['file_name'], 255),
                )
              : null,
        );
      case 'messagePoll':
        final data = json['poll'];
        final poll = data is Map
            ? TelegramPoll.parse(json, tdDecimalInt(data['id']))
            : null;
        if (poll != null) {
          return TgContent(
            TgContentKind.poll,
            text: poll.plainText,
            poll: poll,
          );
        }
      case 'messageSticker':
        final sticker = json['sticker'];
        return TgContent(
          TgContentKind.sticker,
          text: sticker is Map ? tdText(sticker['emoji'], 16) : '',
        );
    }
    return TgContent(
      TgContentKind.other,
      typeName: type is String ? tdText(type, 64) : '',
    );
  }
}

/// Where a sent message got to.
enum TgSendState { sent, sending, failed }

class TgMessage {
  const TgMessage({
    required this.id,
    required this.chatId,
    required this.date,
    required this.outgoing,
    required this.content,
    this.senderId = 0,
    this.senderName = '',
    this.replyToId,
    this.editedAt,
    this.reactions = const {},
    this.myReactions = const {},
    this.replyCount = -1,
    this.sendState = TgSendState.sent,
    this.scheduled = false,
    this.selfDestruct = false,
    bool? canBeSaved,
  }) : _canBeSaved = canBeSaved;

  final int id;
  final int chatId;
  final DateTime date;
  final bool outgoing;
  final TgContent content;
  final int senderId;
  final String senderName;
  final int? replyToId;
  final DateTime? editedAt;

  /// Emoji to how many people reacted with it, and which ones the user did.
  final Map<String, int> reactions;
  final Set<String> myReactions;

  /// A negative value means that TDLib did not advertise a discussion.
  final int replyCount;
  final TgSendState sendState;
  final bool scheduled;
  final bool selfDestruct;
  final bool? _canBeSaved;

  /// Old TDLib rows can lack this field. Preserve their live-chat behavior,
  /// but never treat that absence as a grant for a history export.
  bool get canBeSaved => _canBeSaved != false;
  bool get saveGranted => _canBeSaved == true;

  TgMessage copyWith({
    int? id,
    TgContent? content,
    DateTime? editedAt,
    Map<String, int>? reactions,
    Set<String>? myReactions,
    int? replyCount,
    TgSendState? sendState,
    String? senderName,
  }) => TgMessage(
    id: id ?? this.id,
    chatId: chatId,
    date: date,
    outgoing: outgoing,
    content: selfDestruct && content != null && content.file != null
        ? content.withFile(null)
        : content ?? this.content,
    senderId: senderId,
    senderName: senderName ?? this.senderName,
    replyToId: replyToId,
    editedAt: editedAt ?? this.editedAt,
    reactions: reactions ?? this.reactions,
    myReactions: myReactions ?? this.myReactions,
    replyCount: replyCount ?? this.replyCount,
    sendState: sendState ?? this.sendState,
    scheduled: scheduled,
    selfDestruct: selfDestruct,
    canBeSaved: _canBeSaved,
  );

  static int parseReplyCount(Object? info) {
    final replies = info is Map ? info['reply_info'] : null;
    if (replies is! Map || replies['@type'] != 'messageReplyInfo') return -1;
    final count = tdDecimalInt(replies['reply_count']);
    return count != null && count >= 0 && count <= 0x7fffffff ? count : -1;
  }

  static (Map<String, int>, Set<String>) parseReactions(Object? info) {
    final counts = <String, int>{};
    final mine = <String>{};
    if (info is Map) {
      final holder = info['reactions'];
      final list = holder is Map ? holder['reactions'] : holder;
      if (list is List) {
        for (final entry in list.take(maxTelegramReactions)) {
          if (entry is! Map) continue;
          final type = entry['type'];
          if (type is! Map || type['@type'] != 'reactionTypeEmoji') continue;
          final emoji = type['emoji'];
          final count = tdDecimalInt(entry['total_count']) ?? 0;
          if (emoji is! String ||
              emoji.isEmpty ||
              emoji.length > 16 ||
              count <= 0 ||
              count > 0x7fffffff) {
            continue;
          }
          counts[emoji] = count;
          if (entry['is_chosen'] == true) mine.add(emoji);
        }
      }
    }
    return (counts, mine);
  }

  static TgMessage? parse(Object? json) {
    if (json is! Map) return null;
    final id = tdInt(json['id']);
    final chatId = tdInt(json['chat_id']);
    final date = tdInt(json['date']);
    if (id == null || chatId == null || date == null) return null;
    final sender = json['sender_id'];
    final senderId = sender is Map
        ? (tdInt(sender['user_id']) ?? tdInt(sender['chat_id']) ?? 0)
        : 0;
    final reply = json['reply_to'];
    int? replyId;
    if (reply is Map && reply['@type'] == 'messageReplyToMessage') {
      // A foreign message ID can also identify an unrelated local message.
      final source = reply.containsKey('chat_id')
          ? tdDecimalInt(reply['chat_id'])
          : 0;
      if (source == 0 || source == chatId) {
        replyId = tdDecimalInt(reply['message_id']);
      }
    }
    final edit = tdInt(json['edit_date']);
    final timestamp = tdDateTime(date);
    final editedAt = edit == null || edit == 0 ? null : tdDateTime(edit);
    if (timestamp == null || (edit != null && edit != 0 && editedAt == null)) {
      return null;
    }
    final (counts, mine) = parseReactions(json['interaction_info']);
    final state = json['sending_state'];
    final scheduling = json['scheduling_state'];
    final selfDestruct =
        json['self_destruct_type'] != null ||
        (json['self_destruct_in'] is num && json['self_destruct_in'] > 0);
    final content = TgContent.parse(json['content']);
    return TgMessage(
      id: id,
      chatId: chatId,
      date: timestamp,
      outgoing: json['is_outgoing'] == true,
      selfDestruct: selfDestruct,
      content: selfDestruct && content.file != null
          ? content.withFile(null)
          : content,
      senderId: senderId,
      replyToId: replyId == null || replyId == 0 ? null : replyId,
      editedAt: editedAt,
      reactions: counts,
      myReactions: mine,
      replyCount: parseReplyCount(json['interaction_info']),
      sendState: state is Map
          ? (state['@type'] == 'messageSendingStateFailed'
                ? TgSendState.failed
                : TgSendState.sending)
          : TgSendState.sent,
      scheduled: scheduling is Map,
      canBeSaved: json.containsKey('can_be_saved')
          ? json['can_be_saved'] == true
          : null,
    );
  }
}

/// Keep one ordered view of live chats. Telegram positions invalidate
/// the view synchronously, including writes through the public map. A row
/// with an externally owned map can change without notice, so this store
/// uses the original full scan for those inputs.
final class TgDialogStore extends MapBase<int, TgChat> {
  final _items = <int, TgChat>{};
  late final _owner = WeakReference(this);
  bool _tracked = true;
  bool? _archive;
  String? _list;
  List<TgChat>? _rows;
  ({List<int> keys, List<int> indices})? _chatOrder;

  void _changed([Object? list]) {
    if (list == null || list == 'archive') _archive = null;
    if (list == null || list == _list) {
      _list = null;
      _rows = null;
    }
  }

  void resetOrder() {
    _changed();
    _chatOrder = null;
  }

  void _borrowed() {
    _tracked = false;
    _changed();
  }

  @override
  TgChat? operator [](Object? key) => _items[key];
  @override
  Iterable<int> get keys => _items.keys;
  @override
  Iterable<TgChat> get values => _items.values;
  @override
  int get length => _items.length;
  @override
  bool containsKey(Object? key) => _items.containsKey(key);
  @override
  void operator []=(int key, TgChat chat) {
    final prior = _items[key];
    if (identical(prior, chat)) return;
    if (prior != null) _detach(prior);
    _items[key] = chat;
    final positions = chat.orders;
    if (positions is _TdPositions &&
        positions.owner?.target == null &&
        key == chat.id) {
      positions.owner = _owner;
      _changed();
    } else {
      _borrowed();
    }
  }

  void _detach(TgChat chat) {
    final positions = chat.orders;
    if (positions is _TdPositions && identical(positions.owner, _owner)) {
      positions.owner = null;
    }
  }

  @override
  TgChat? remove(Object? key) {
    final chat = _items.remove(key);
    if (chat != null) {
      _detach(chat);
      _changed();
    }
    return chat;
  }

  @override
  void clear() {
    for (final chat in _items.values) {
      _detach(chat);
    }
    _items.clear();
    _tracked = true;
    resetOrder();
  }

  bool get hasArchive {
    final old = _archive;
    if (old != null) return old;
    final found = values.any((chat) => chat.orders.containsKey('archive'));
    if (_tracked) _archive = found;
    return found;
  }

  List<TgChat> ordered(String list, List<int> Function(List<int>) order) {
    final known = _rows;
    if (known != null && _list == list) return List.of(known);
    final rows = _sorted(list, order);
    if (!_tracked || rows.length > maxTelegramChats) return rows;
    _rows = rows;
    _list = list;
    // Retain the ordered references, never hand out the cached array.
    return List.of(rows);
  }

  List<TgChat> _sorted(String list, List<int> Function(List<int>) order) {
    final previous = _chatOrder;
    final prior = previous?.keys ?? const <int>[];
    final rows = <TgChat>[];
    List<int>? changed;
    for (final chat in values) {
      final key = chat.orders[list];
      if (key == null) continue;
      // Both maps are mutable. Check the actual keys in iteration order,
      // copying an unchanged prefix only at the first discrepancy.
      final i = rows.length;
      if (changed == null && (i >= prior.length || prior[i] != key)) {
        changed = prior.sublist(0, i);
      }
      changed?.add(key);
      rows.add(chat);
    }
    if (rows.length < 2) return rows;
    final List<int> indices;
    if (previous != null && changed == null && rows.length == prior.length) {
      indices = previous.indices;
    } else {
      final keys = changed ?? prior.sublist(0, rows.length);
      indices = order(keys);
      if (rows.length <= maxTelegramChats) {
        _chatOrder = (keys: keys, indices: indices);
      }
    }
    return List.generate(rows.length, (i) => rows[indices[i]]);
  }
}

/// A weak observer avoids retaining the login through an old chat reference.
final class _TdPositions extends MapBase<String, int> {
  final _items = <String, int>{};
  WeakReference<TgDialogStore>? owner;
  @override
  int? operator [](Object? key) => _items[key];
  @override
  Iterable<String> get keys => _items.keys;
  @override
  bool containsKey(Object? key) => _items.containsKey(key);
  @override
  void operator []=(String key, int value) {
    if (_items[key] == value) return;
    _items[key] = value;
    owner?.target?._changed(key);
  }

  @override
  int? remove(Object? key) {
    final prior = _items.remove(key);
    if (prior != null) owner?.target?._changed(key);
    return prior;
  }

  @override
  void clear() {
    if (_items.isEmpty) return;
    _items.clear();
    owner?.target?._changed();
  }
}

class TgChat {
  TgChat({
    required this.id,
    required this.title,
    required this.kind,
    this.userId = 0,
    this.supergroupId = 0,
    this.basicGroupId = 0,
    this.unread = 0,
    bool canPost = true,
    this.lastMessage,
    Map<String, int> orders = const {},
    this.pinned = false,
    this.muted = false,
    this.hasProtectedContent = false,
  }) : _orders = orders,
       _permissions = canPost ? TelegramPosting.all : 0;

  final int id;
  String title;
  final TgChatKind kind;

  /// The other person in a private chat.
  final int userId;
  final int supergroupId;
  final int basicGroupId;
  bool channelMember = false;
  bool channelAdministrator = false;
  bool hasProtectedContent;
  bool supportsEdit(TgMessage row) =>
      row.outgoing &&
      row.chatId == id &&
      id != 0 &&
      id > -(1 << 53) &&
      id < (1 << 53) &&
      row.id > 0 &&
      row.id < (1 << 53) &&
      row.sendState == TgSendState.sent &&
      (row.content.kind == TgContentKind.text || row.content.supportsCaption) &&
      permits(row.content.kind) &&
      access(row).copy;

  // TDLib always revokes in supergroups, channels and secret chats, even
  // with revoke=false. A local-only request must never reach those chats.
  bool supportsDeletion(TgMessage row, {required bool forEveryone}) {
    if (row.chatId != id ||
        id == 0 ||
        id <= -(1 << 53) ||
        id >= (1 << 53) ||
        row.id <= 0 ||
        row.id >= (1 << 53) ||
        row.scheduled ||
        row.sendState != TgSendState.sent ||
        row.content.kind == TgContentKind.deleted) {
      return false;
    }
    return switch (kind) {
      TgChatKind.private => userId > 0,
      TgChatKind.saved => userId > 0 && !forEveryone,
      TgChatKind.group =>
        basicGroupId > 0 && supergroupId == 0 ||
            basicGroupId == 0 && supergroupId > 0 && forEveryone,
      TgChatKind.channel => supergroupId > 0 && forEveryone,
      TgChatKind.secret => forEveryone,
      TgChatKind.other => false,
    };
  }

  bool get supportsExport =>
      !hasProtectedContent &&
      kind != TgChatKind.secret &&
      kind != TgChatKind.other;
  TelegramContentAccess access(
    TgMessage row, {
    bool videoViewer = false,
    bool audioViewer = false,
  }) => TelegramContentAccess.decide(
    protectedChat: hasProtectedContent,
    protectedMessage: !row.canBeSaved || row.content.secret,
    selfDestruct: row.selfDestruct,
    privateOnly: kind == TgChatKind.secret || kind == TgChatKind.other,
    unsent: row.sendState != TgSendState.sent,
    scheduled: row.scheduled,
    deleted: row.chatId != id || row.content.kind == TgContentKind.deleted,
    internalViewer:
        row.content.kind == TgContentKind.photo ||
        row.content.kind == TgContentKind.voice ||
        audioViewer && row.content.kind == TgContentKind.audio ||
        videoViewer && row.content.isVideo,
  );
  int unread;
  TelegramActivity _activity = TelegramActivity.empty;
  bool get markedUnread => _activity.marked;
  int get unreadMentions => _activity.mentions;
  int get unreadReactions => _activity.reactions;

  bool applyActivity(Map update, {bool snapshot = false}) {
    final marked = update['is_marked_as_unread'];
    final next = _activity.update(
      type: snapshot ? 'chat' : update['@type'],
      messageId: tdDecimalInt(update['message_id']) ?? 0,
      mentions: tdDecimalInt(update['unread_mention_count']) ?? -1,
      reactions: tdDecimalInt(update['unread_reaction_count']) ?? -1,
      marked: marked is bool ? (marked ? 1 : 0) : -1,
    );
    if (next == _activity) return false;
    _activity = next;
    return true;
  }

  int _lastOutboxMarker = 0;
  bool applyOutbox(Map update) {
    final marker = tdDecimalInt(update['last_read_outbox_message_id']);
    if (marker == null || kind != TgChatKind.private || userId <= 0) {
      return false;
    }
    final next = TelegramReceipt.advance(_lastOutboxMarker, marker);
    if (next == _lastOutboxMarker) return false;
    _lastOutboxMarker = next;
    return true;
  }

  TelegramReceipt receipt(TgMessage row) => TelegramReceipt.forMessage(
    _lastOutboxMarker,
    row.id,
    direct: kind == TgChatKind.private && userId > 0 && row.chatId == id,
    outgoing: row.outgoing,
    sent: row.sendState == TgSendState.sent,
    scheduled: row.scheduled,
    selfDestruct: row.selfDestruct,
    deleted: row.content.kind == TgContentKind.deleted,
  );

  int? _lastInboxMarker;
  bool _markerCurrent = false;

  /// A marker supplied with a valid current unread summary, not inferred
  /// from the cached message IDs or unread count.
  int? get currentInboxMarker => _markerCurrent ? _lastInboxMarker : null;
  int _defaults = TelegramPosting.all;
  int _permissions;
  bool get canPost => _permissions & TelegramPosting.basic != 0;
  set canPost(bool enabled) {
    _permissions = enabled
        ? _defaults
        : _permissions & TelegramPosting.reactions;
  }

  bool get canReact => _permissions & TelegramPosting.reactions != 0;
  bool permits(TgContentKind kind) {
    final flag = switch (kind) {
      TgContentKind.text => TelegramPosting.basic,
      TgContentKind.photo => TelegramPosting.photos,
      TgContentKind.video => TelegramPosting.videos,
      TgContentKind.videoNote => TelegramPosting.videoNotes,
      TgContentKind.poll => TelegramPosting.polls,
      TgContentKind.document => TelegramPosting.documents,
      TgContentKind.audio => TelegramPosting.audio,
      TgContentKind.voice => TelegramPosting.voice,
      TgContentKind.sticker || TgContentKind.other => TelegramPosting.other,
      TgContentKind.deleted => 0,
    };
    return _permissions & flag != 0;
  }

  /// A default change can revoke an action immediately. Restoring it also
  /// requires a fresh chat snapshot or a fresh role for the current actor.
  bool restrictPermissions(Map data) {
    final old = _permissions;
    _defaults = TelegramPosting.mask(data);
    _permissions &= TelegramPosting.decide(_defaults, channel: false);
    return old != _permissions;
  }

  bool applyRole(int role, Object? personal, {required bool publisher}) {
    final old = _permissions;
    _permissions = TelegramPosting.decide(
      _defaults,
      channel: kind == TgChatKind.channel,
      role: role,
      personal: TelegramPosting.mask(personal, personal: true),
      publisher: publisher,
    );
    return old != _permissions;
  }

  void retireRole() {
    _permissions &= TelegramPosting.decide(
      _defaults,
      channel: kind == TgChatKind.channel,
    );
    channelMember = false;
    channelAdministrator = false;
  }

  TgMessage? lastMessage;
  bool muted;
  bool pinned;
  Set<String>? _otherPins;
  bool pinnedIn(String list) =>
      list == 'main' ? pinned : _otherPins?.contains(list) == true;

  /// Sort key per chat list: `main`, `archive` or `folder:<id>`; a chat is
  /// in a list when it has a (non-zero) order there.
  Map<String, int> get orders => _orders;
  Map<String, int> _orders;
  set orders(Map<String, int> value) {
    if (identical(_orders, value)) return;
    final prior = _orders;
    if (prior is _TdPositions) {
      prior.owner?.target?._borrowed();
      prior.owner = null;
    }
    _orders = value;
  }

  /// Keep an ordering floor for explicit inbox updates in this chat lifetime.
  /// A legacy count without a marker cannot establish a history boundary.
  bool applyInbox(Map update) {
    final count = tdDecimalInt(update['unread_count']);
    if (count == null) return false;
    const key = 'last_read_inbox_message_id';
    final marker = tdDecimalInt(update[key]);
    if (update.containsKey(key) && (marker == null || marker < 0)) return false;
    final decision = TelegramInboxChange.decide(
      unread,
      _lastInboxMarker,
      _markerCurrent,
      count,
      marker,
    );
    if (decision == TelegramInboxChange.ignore) return false;
    unread = count;
    _markerCurrent = decision == TelegramInboxChange.withMarker;
    if (_markerCurrent) _lastInboxMarker = marker;
    return true;
  }

  static TgChat? parse(
    Object? json, {
    required int selfUserId,
    TgChat? previous,
  }) {
    if (json is! Map) return null;
    final id = tdInt(json['id']);
    if (id == null) return null;
    final type = json['type'];
    var kind = TgChatKind.other;
    var userId = 0;
    if (type is Map) {
      switch (type['@type']) {
        case 'chatTypePrivate':
          userId = tdInt(type['user_id']) ?? 0;
          kind = userId == selfUserId && selfUserId != 0
              ? TgChatKind.saved
              : TgChatKind.private;
        case 'chatTypeBasicGroup':
          kind = TgChatKind.group;
        case 'chatTypeSupergroup':
          kind = type['is_channel'] == true
              ? TgChatKind.channel
              : TgChatKind.group;
        case 'chatTypeSecret':
          kind = TgChatKind.secret;
      }
    }
    final permissions = json['permissions'];
    final chat = TgChat(
      orders: _TdPositions(),
      id: id,
      title: tdText(json['title'], maxTelegramNameChars),
      kind: kind,
      userId: userId,
      basicGroupId: type is Map && type['@type'] == 'chatTypeBasicGroup'
          ? tdDecimalInt(type['basic_group_id']) ?? 0
          : 0,
      supergroupId: type is Map && type['@type'] == 'chatTypeSupergroup'
          ? tdDecimalInt(type['supergroup_id']) ?? 0
          : 0,
      lastMessage: TgMessage.parse(json['last_message']),
      muted: _muted(json['notification_settings']),
      hasProtectedContent: json.containsKey('has_protected_content')
          ? json['has_protected_content'] != false
          : previous?.hasProtectedContent == true,
    );
    if (chat.lastMessage?.scheduled == true) chat.lastMessage = null;
    chat._defaults = TelegramPosting.mask(permissions);
    chat._permissions = TelegramPosting.decide(
      chat._defaults,
      channel: kind == TgChatKind.channel,
    );
    if (previous != null && previous.id == id) {
      if (previous.kind == chat.kind && previous.userId == chat.userId) {
        chat._lastOutboxMarker = previous._lastOutboxMarker;
        if (chat.supergroupId == previous.supergroupId &&
            chat.basicGroupId == previous.basicGroupId) {
          chat._activity = previous._activity;
        }
      }
      chat.unread = previous.unread;
      chat._lastInboxMarker = previous._lastInboxMarker;
      chat._markerCurrent = previous._markerCurrent;
    }
    chat.applyInbox(json);
    chat.applyOutbox(json);
    chat.applyActivity(json, snapshot: true);
    final positions = json['positions'];
    if (positions is List) {
      for (final position in positions.take(64)) {
        chat.applyPosition(position);
      }
    }
    return chat;
  }

  static bool _muted(Object? settings) =>
      settings is Map && (tdInt(settings['mute_for']) ?? 0) > 0;

  static Map<String, Object> listJson(String list, {TgFolder? folder}) {
    if (list == 'main') return {'@type': 'chatListMain'};
    if (list == 'archive') return {'@type': 'chatListArchive'};
    if (folder == null || folder.id <= 0 || folder.key != list) {
      throw ArgumentError('Invalid Telegram folder.');
    }
    return {'@type': 'chatListFolder', 'chat_folder_id': folder.id};
  }

  /// The list key of a TDLib `ChatList` object, or null for one not shown.
  static String? listKey(Object? list) {
    if (list is! Map) return null;
    return switch (list['@type']) {
      'chatListMain' => 'main',
      'chatListArchive' => 'archive',
      'chatListFolder' => 'folder:${tdInt(list['chat_folder_id']) ?? 0}',
      _ => null,
    };
  }

  void applyPosition(Object? position) {
    if (position is! Map) return;
    final key = listKey(position['list']);
    if (key == null) return;
    final order = tdInt(position['order']) ?? 0;
    if (orders is! _TdPositions) orders = Map.of(orders);
    if (order == 0) {
      orders.remove(key);
    } else {
      orders[key] = order;
    }
    final pin = order > 0 && position['is_pinned'] == true;
    if (key == 'main') {
      pinned = pin;
    } else if (pin) {
      (_otherPins ??= {}).add(key);
    } else {
      _otherPins?.remove(key);
    }
  }
}

/// A chat folder (a filter): chats in it have an order in `folder:<id>`.
class TgFolder {
  const TgFolder(this.id, this.title);
  final int id;
  final String title;

  String get key => 'folder:$id';

  static TgFolder? parse(Object? json) {
    if (json is! Map) return null;
    final id = tdInt(json['id']);
    if (id == null) return null;
    final name = json['title'];
    final title = name is Map
        ? tdText(name['text'] is Map ? name['text']['text'] : name['text'], 64)
        : tdText(name, 64);
    return TgFolder(id, title.isEmpty ? 'Folder' : title);
  }
}

/// A message advertisers paid for in a channel. Telegram's terms require
/// showing these in channels, marked as sponsored.
class TgSponsored {
  const TgSponsored({
    required this.id,
    required this.title,
    required this.text,
    this.url = '',
    this.buttonText = '',
    this.recommended = false,
    this.disclosure = '',
  });

  final int id;
  final String title;
  final String text;
  final String url;
  final String buttonText;
  final bool recommended;
  final String disclosure;

  static TgSponsored? parse(Object? json) {
    if (json is! Map || json['@type'] != 'sponsoredMessage') return null;
    final id = tdDecimalInt(json['message_id']);
    if (id == null || id == 0 || id <= -(1 << 53) || id >= (1 << 53)) {
      return null;
    }
    final raw = json['content'];
    final body = raw is Map && raw['@type'] == 'messageText'
        ? raw['text']
        : null;
    final text = body is Map ? body['text'] : null;
    if (text is! String ||
        text.length > maxTelegramTextChars ||
        text.trim().isEmpty ||
        TelegramSpoilers.parse(text, body['entities']) != null) {
      return null;
    }
    final sponsor = json['sponsor'];
    var url = '';
    if (sponsor is Map &&
        sponsor['url'] is String &&
        sponsor['url'].length <= 2048) {
      url = sponsor['url'];
    }
    final uri = Uri.tryParse(url);
    if (uri == null ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        !(uri.scheme == 'https' || uri.scheme == 'http')) {
      url = '';
    }
    return TgSponsored(
      id: id,
      title: tdText(json['title'], 128),
      text: text,
      url: url,
      recommended: json['is_recommended'] == true,
      disclosure: [
        if (sponsor is Map) tdText(sponsor['info'], 2048),
        tdText(json['additional_info'], 2048),
      ].where((s) => s.isNotEmpty).join('\n'),
      buttonText: tdText(json['button_text'], 64),
    );
  }
}
