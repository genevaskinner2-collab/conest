import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'copy_message.dart';
import 'mail_socket.dart';

/// An IMAP server refused a command.
class ImapException implements Exception {
  const ImapException(this.message);
  final String message;
  @override
  String toString() => 'IMAP: $message';
}

/// One untagged response line, with the literals it carried.
class ImapResponse {
  const ImapResponse(this.text, this.literals);

  /// The line with each literal replaced by `{n}` as sent.
  final String text;
  final List<Uint8List> literals;
}

/// The small part of IMAP4rev1 the email carrier needs: login, one folder,
/// UID search/fetch/delete and IDLE.
class ImapClient {
  ImapClient._(this._socket, Duration lineTimeout)
    : _reader = MailLineReader(_socket.input, lineTimeout: lineTimeout);

  static Future<ImapClient> connect(
    String host,
    int port, {
    bool tls = true,
    MailConnector? connector,
    Duration lineTimeout = const Duration(seconds: 60),
  }) async {
    final socket = await (connector ?? connectMailSocket)(host, port, tls: tls);
    final client = ImapClient._(socket, lineTimeout);
    try {
      final greeting = await client._reader.readLine();
      if (!greeting.startsWith('* OK') && !greeting.startsWith('* PREAUTH')) {
        throw ImapException('unexpected greeting: $greeting');
      }
    } catch (_) {
      await client.close();
      rethrow;
    }
    return client;
  }

  final MailSocket _socket;
  final MailLineReader _reader;
  int _tag = 0;
  Set<String> _capabilities = const {};
  bool _newMail = false;

  bool get supportsIdle => _capabilities.contains('IDLE');
  bool get supportsUidPlus => _capabilities.contains('UIDPLUS');

  Future<void> login(String user, String password) async {
    if (RegExp(r'[\r\n\x00]').hasMatch('$user$password')) {
      throw const ImapException('line breaks are not allowed in credentials');
    }
    await _command('LOGIN ${_quote(user)} ${_quote(password)}');
    final capabilities = await _command('CAPABILITY');
    _capabilities = {
      for (final response in capabilities)
        if (response.text.startsWith('* CAPABILITY '))
          ...response.text.substring(13).toUpperCase().split(' '),
    };
  }

  /// Selects [mailbox]; returns its UIDVALIDITY and UIDNEXT (null when the
  /// server does not say).
  Future<(int, int?)> select(String mailbox) => _select('SELECT', mailbox);

  /// Retained reads have a dedicated read-only selection and no cursor.
  Future<int> examineInbox() async => (await _select('EXAMINE', 'INBOX')).$1;

  Future<(int, int?)> _select(String verb, String mailbox) async {
    final responses = await _command('$verb ${_quote(mailbox)}');
    int? validity;
    int? next;
    for (final response in responses) {
      final text = response.text;
      validity ??= int.tryParse(
        RegExp(r'\[UIDVALIDITY (\d+)\]').firstMatch(text)?.group(1) ?? '',
      );
      next ??= int.tryParse(
        RegExp(r'\[UIDNEXT (\d+)\]').firstMatch(text)?.group(1) ?? '',
      );
    }
    if (validity == null) throw const ImapException('no UIDVALIDITY');
    return (validity, next);
  }

  /// Whether the server announced new mail since this was last asked.
  bool takeNewMail() {
    final arrived = _newMail;
    _newMail = false;
    return arrived;
  }

  /// UIDs above [after] of PGP/MIME messages, the only kind carrier mail
  /// is, so other mail is never downloaded.
  Future<List<int>> uidsAfter(int after) async {
    final responses = await _command(
      'UID SEARCH UID ${after + 1}:* HEADER Content-Type "multipart/encrypted"',
    );
    final uids = <int>[];
    for (final response in responses) {
      if (!response.text.startsWith('* SEARCH')) continue;
      for (final part in response.text.substring(8).trim().split(' ')) {
        final uid = int.tryParse(part);
        // "n:*" also matches the newest message when it is below n.
        if (uid != null && uid > after) uids.add(uid);
      }
    }
    uids.sort();
    return uids;
  }

  /// The size of message [uid], or null when it is gone.
  Future<int?> size(int uid) async {
    final responses = await _command('UID FETCH $uid (RFC822.SIZE)');
    for (final response in responses) {
      final match = RegExp(r'RFC822\.SIZE (\d+)').firstMatch(response.text);
      if (match != null && _uidOf(response.text) == uid) {
        return int.parse(match.group(1)!);
      }
    }
    return null;
  }

  /// The whole of message [uid] without marking it seen; a body larger
  /// than [maxBytes] is refused.
  Future<Uint8List?> fetch(int uid, {required int maxBytes}) async {
    final responses = await _command(
      'UID FETCH $uid (BODY.PEEK[])',
      maxLiteral: maxBytes,
    );
    for (final response in responses) {
      if (_uidOf(response.text) == uid && response.literals.isNotEmpty) {
        return response.literals.first;
      }
    }
    return null;
  }

  /// SEARCH matches substrings, so check the bounded headers of a unique
  /// result before reading its body. The caller pins a dedicated connection,
  /// UIDVALIDITY and the live account across every command.
  Future<Uint8List?> peekCopy(
    MailCopyMessage copy, {
    required bool Function() authorize,
  }) async {
    final responses = await _command(
      'UID SEARCH HEADER Message-ID ${_quote(copy.messageId)}',
      maxLiteral: 0,
    );
    final hits = responses.where((r) => r.text.startsWith('* SEARCH'));
    if (hits.length != 1) return null;
    final match = RegExp(
      r'^\* SEARCH ([1-9][0-9]{0,9})$',
    ).firstMatch(hits.single.text);
    if (match == null) return null;
    final uid = int.parse(match[1]!);
    if (uid > 0xffffffff) return null;
    final bytes = await size(uid);
    if (bytes == null || bytes < copy.length || bytes > copy.maxBytes) {
      return null;
    }

    Future<Uint8List?> peek(String section, int limit) async {
      final replies = await _command(
        'UID FETCH $uid (BODY.PEEK[$section])',
        maxLiteral: limit,
      );
      final rows = replies.where((r) => r.literals.isNotEmpty);
      if (rows.length != 1) return null;
      final row = rows.single;
      if (_uidOf(row.text) != uid ||
          !row.text.toUpperCase().contains('BODY[$section] {')) {
        return null;
      }
      return row.literals.singleOrNull;
    }

    final headers = await peek('HEADER', MailCopyMessage.headerLimit);
    if (headers == null || !copy.matchesHeaders(headers) || !authorize()) {
      return null;
    }
    final raw = await peek('', bytes);
    return raw?.length == bytes ? raw : null;
  }

  /// Deletes message [uid] for good. Without UIDPLUS it is only flagged: a
  /// plain EXPUNGE would also remove mail other clients flagged.
  Future<void> delete(int uid) async {
    await _command('UID STORE $uid +FLAGS.SILENT (\\Deleted)');
    if (supportsUidPlus) await _command('UID EXPUNGE $uid');
  }

  /// Saves a test message of about [size] bytes in the inbox, reads it
  /// back and deletes it: whether this connection carries real mail. Some
  /// networks let a connection to a server through, then freeze it after a
  /// few kilobytes (a 16 KB stall on the lab phone's network), which a
  /// greeting and a login never show. Plain text, so the carrier never
  /// takes it for its own mail. Throws [ImapException] when the server
  /// refuses (no APPEND), and never returns when the connection freezes:
  /// the caller sets the time limit.
  Future<void> checkTransfer({int size = 24 * 1024}) async {
    final random = Random.secure();
    final token = List.generate(
      16,
      (_) => random.nextInt(16).toRadixString(16),
    ).join();
    final text = StringBuffer()
      ..write('X-Conest-Check: $token\r\n')
      ..write('Subject: Conest transfer check\r\n')
      ..write('Content-Type: text/plain; charset=us-ascii\r\n\r\n');
    while (text.length < size) {
      text.write('${'0123456789abcdef' * 4}\r\n');
    }
    final message = latin1.encode(text.toString());
    final tag = _nextTag();
    _socket.write(latin1.encode('$tag APPEND "INBOX" {${message.length}}\r\n'));
    while (true) {
      final line = await _reader.readLine();
      if (line.startsWith('+')) break;
      if (line.startsWith('$tag ')) {
        throw ImapException('APPEND refused: $line');
      }
    }
    _socket.write(message);
    _socket.write(latin1.encode('\r\n'));
    await _collect(tag);
    int? uid;
    for (final response in await _command(
      'UID SEARCH HEADER X-Conest-Check $token',
    )) {
      if (!response.text.startsWith('* SEARCH')) continue;
      uid = int.tryParse(response.text.substring(8).trim().split(' ').first);
    }
    if (uid == null) throw const ImapException('test message not found');
    final back = await fetch(uid, maxBytes: message.length + 4096);
    await delete(uid);
    if (back == null || back.length < message.length) {
      throw const ImapException('test message came back short');
    }
  }

  /// Waits up to [timeout] for new mail with IDLE (RFC 2177); returns
  /// whether the server announced any. [stop] ends the wait early.
  Future<bool> idle(Duration timeout, {Future<void>? stop}) async {
    final tag = _nextTag();
    _socket.write(latin1.encode('$tag IDLE\r\n'));
    var arrived = false;
    while (true) {
      final line = await _reader.readLine();
      if (line.startsWith('+')) break;
      if (line.startsWith('$tag ')) throw ImapException('IDLE refused: $line');
      // Untagged news before the continuation still counts.
      if (_isExists(line)) arrived = true;
    }
    final deadline = DateTime.now().add(timeout);
    var stopped = false;
    var waiting = true;
    unawaited(
      stop?.then((_) {
        stopped = true;
        // Only this wait: a late stop must not cut a later command short.
        if (waiting) _reader.interrupt();
      }),
    );
    while (!arrived && !stopped) {
      final left = deadline.difference(DateTime.now());
      if (left <= Duration.zero) break;
      try {
        final line = await _reader.readLine(timeout: left);
        if (_isExists(line)) arrived = true;
      } on TimeoutException {
        break;
      }
    }
    waiting = false;
    _socket.write(latin1.encode('DONE\r\n'));
    await _collect(tag);
    if (arrived) _newMail = false;
    return arrived;
  }

  Future<void> logout() async {
    try {
      await _command('LOGOUT');
    } catch (_) {}
    await close();
  }

  Future<void> close() async {
    await _reader.cancel();
    await _socket.close();
  }

  String _nextTag() => 'C${++_tag}';

  Future<List<ImapResponse>> _command(
    String command, {
    int maxLiteral = 64 * 1024,
  }) async {
    final tag = _nextTag();
    // UTF-8: quoted strings such as passwords may hold any character.
    _socket.write(utf8.encode('$tag $command\r\n'));
    return _collect(tag, maxLiteral: maxLiteral);
  }

  /// Most untagged responses one command may bring.
  static const int _maxResponses = 4096;

  Future<List<ImapResponse>> _collect(
    String tag, {
    int maxLiteral = 64 * 1024,
  }) async {
    final responses = <ImapResponse>[];
    final budget = _ImapReadBudget(maxLiteral);
    while (true) {
      final response = await _readResponse(budget);
      if (response.text.startsWith('$tag ')) {
        final status = response.text.substring(tag.length + 1);
        if (!status.startsWith('OK')) throw ImapException(status);
        return responses;
      }
      // New mail announced in the middle of another command.
      if (_isExists(response.text)) _newMail = true;
      if (responses.length >= _maxResponses) {
        throw const ImapException('too many responses');
      }
      responses.add(response);
    }
  }

  static bool _isExists(String line) =>
      RegExp(r'^\* \d+ EXISTS').hasMatch(line);

  /// A full response: a line plus any `{n}` literals and their
  /// continuations.
  Future<ImapResponse> _readResponse(_ImapReadBudget budget) async {
    final text = StringBuffer();
    final literals = <Uint8List>[];
    while (true) {
      final line = await _reader.readLine();
      budget.line(line.length);
      text.write(line);
      final literal = RegExp(r'\{(\d+)\}$').firstMatch(line);
      if (literal == null) break;
      final length = int.parse(literal.group(1)!);
      budget.literal(length);
      literals.add(await _reader.readBytes(length));
    }
    return ImapResponse(text.toString(), literals);
  }

  static int? _uidOf(String text) {
    final match = RegExp(r'UID (\d+)').firstMatch(text);
    return match == null ? null : int.parse(match.group(1)!);
  }

  static String _quote(String value) =>
      '"${value.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"';
}

class _ImapReadBudget {
  _ImapReadBudget(this.literalLimit);
  final int literalLimit;
  var literalBytes = 0;
  var literalCount = 0;
  var textBytes = 0;

  void line(int length) {
    textBytes += length;
    if (textBytes > 1024 * 1024) {
      throw const ImapException('response text too large');
    }
  }

  void literal(int length) {
    if (++literalCount > 16 || length > literalLimit - literalBytes) {
      throw const ImapException('literal budget exceeded');
    }
    literalBytes += length;
  }
}
