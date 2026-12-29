import 'telegram_client.dart';
import 'telegram_models.dart';

enum TelegramListAction { togglePin, move, toggleUnread }

/// One explicit action on a snapshot of a chat's current position. Only
/// TDLib position updates may change membership, ordering or pin state.
final class TelegramListActions {
  TelegramListActions._(
    this.client,
    this.chat,
    this.list,
    this._login,
    this.folder,
  ) : _title = chat.title,
      pinned = chat.pinnedIn(list),
      markedUnread = chat.markedUnread,
      home = _home(chat);

  final TelegramClient client;
  final TgChat chat;
  final String list;
  final TelegramBridgeLogin _login;
  final TgFolder? folder;
  final String _title;
  final bool pinned;
  final bool markedUnread;
  final String? home;
  bool _submitted = false;

  static String? _home(TgChat chat) {
    final main = (chat.orders['main'] ?? 0) > 0;
    final archived = (chat.orders['archive'] ?? 0) > 0;
    if (main == archived) return null;
    return archived ? 'archive' : 'main';
  }

  static TelegramListActions? prepare(
    TelegramClient client,
    TgChat chat,
    String list,
  ) {
    final login = client.bridgeLogin;
    if (login == null ||
        chat.id == 0 ||
        !identical(client.chats[chat.id], chat) ||
        (chat.orders[list] ?? 0) <= 0) {
      return null;
    }
    TgFolder? folder;
    if (list != 'main' && list != 'archive') {
      folder = client.folders
          .where((f) => f.id > 0 && f.key == list)
          .firstOrNull;
      if (folder == null) return null;
    }
    return TelegramListActions._(client, chat, list, login, folder);
  }

  Future<bool> apply(
    TelegramListAction action, {
    required bool Function() stillCurrent,
  }) async {
    if (_submitted ||
        !stillCurrent() ||
        !identical(client.bridgeLogin, _login) ||
        !identical(client.chats[chat.id], chat) ||
        chat.title != _title ||
        (chat.orders[list] ?? 0) <= 0 ||
        (folder != null && !client.folders.contains(folder)) ||
        chat.pinnedIn(list) != pinned ||
        _home(chat) != home ||
        (action == TelegramListAction.move && home == null)) {
      return false;
    }
    _submitted = true;
    if (action == TelegramListAction.toggleUnread) {
      if (chat.markedUnread != markedUnread) return false;
      final response = await client.engine.send({
        '@type': 'toggleChatIsMarkedAsUnread',
        'chat_id': chat.id,
        'is_marked_as_unread': !markedUnread,
      });
      return identical(client.bridgeLogin, _login) && response['@type'] == 'ok';
    }
    final pin = action == TelegramListAction.togglePin;
    final target = pin ? list : (home == 'archive' ? 'main' : 'archive');
    final response = await client.engine.send({
      '@type': pin ? 'toggleChatIsPinned' : 'addChatToList',
      'chat_id': chat.id,
      'chat_list': TgChat.listJson(target, folder: folder),
      if (pin) 'is_pinned': !pinned,
    });
    return identical(client.bridgeLogin, _login) && response['@type'] == 'ok';
  }
}
