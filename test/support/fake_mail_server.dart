import 'dart:async';
import 'dart:math';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conest/src/email/mail_socket.dart';

/// A local mail server speaking enough IMAP and SMTP for the email carrier.
/// By default accounts are created on first login (as on chatmail).
/// [preprovisionedOnly] rejects unknown logins and recipients instead.
/// Like chatmail it refuses unencrypted mail when [requireEncryption].
class FakeMailServer {
  FakeMailServer._(
    this._imap,
    this._smtp,
    this.requireEncryption,
    this.idle,
    this.preprovisionedOnly,
  );

  static Future<FakeMailServer> start({
    bool requireEncryption = true,
    bool idle = true,
    bool preprovisionedOnly = false,
  }) async {
    final server = FakeMailServer._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
      requireEncryption,
      idle,
      preprovisionedOnly,
    );
    server._imap.listen(server._serveImap);
    server._smtp.listen(server._serveSmtp);
    return server;
  }

  final ServerSocket _imap;
  final ServerSocket _smtp;
  final bool requireEncryption;
  final bool idle;
  final bool preprovisionedOnly;
  final Map<String, String> passwords = {};
  final Map<String, List<FakeMail>> mailboxes = {};

  /// UIDs whose bodies were downloaded.
  final List<int> fetched = [];
  final List<int> fetchedSizes = [];
  Future<void> Function(FakeMail mail)? beforeBodyFetch;
  Future<void> Function(FakeMail mail)? beforeHeaderFetch;
  final List<int> headersPeeked = [];
  int readOnlySelections = 0;
  int readOnlyValidity = 7;
  int objectSearches = 0;
  void Function()? beforeDataReply;
  bool loseNextCopyReply = false;

  /// Refuses every login with this answer (a server at its limit).
  String? refuseLogin;

  /// Like a network that freezes a connection after a few kilobytes: once
  /// a connection was sent this many bytes, nothing more reaches it.
  int? freezeAfterBytes;

  /// Answers APPEND (off: refused, as a server that does not take it).
  bool append = true;

  /// A slow link that keeps moving: what is sent goes out this many bytes
  /// at a time, with [throttleDelay] between.
  int? throttleChunkBytes;
  Duration throttleDelay = Duration.zero;

  /// Like a network that cuts a connection (a reset) after a few
  /// kilobytes: once a connection was sent this many bytes, it is closed.
  int? dropAfterBytes;

  /// Tests can announce hostile sizes without allocating oversized bodies.
  final Map<int, int> reportedSizes = {};
  final List<Socket> _open = [];
  final _arrivals = StreamController<String>.broadcast();
  int _nextUid = 1;

  int get imapPort => _imap.port;
  int get smtpPort => _smtp.port;

  /// Connects to this server whatever host and TLS the client asked for.
  Future<MailSocket> connect(String host, int port, {required bool tls}) =>
      connectMailSocket(
        '127.0.0.1',
        port == 993 || port == imapPort ? imapPort : smtpPort,
        tls: false,
      );

  /// Puts a message straight into [user]'s inbox.
  void deliver(String user, String message) {
    mailboxes
        .putIfAbsent(user, () => [])
        .add(FakeMail(_nextUid++, Uint8List.fromList(latin1.encode(message))));
    _arrivals.add(user);
  }

  /// Drops every open connection, as a server restart would.
  Future<void> dropConnections() async {
    for (final socket in List.of(_open)) {
      socket.destroy();
    }
    _open.clear();
  }

  Future<void> close() async {
    await dropConnections();
    await _imap.close();
    await _smtp.close();
  }

  bool _login(String user, String password) {
    if (preprovisionedOnly && !passwords.containsKey(user)) return false;
    final known = passwords.putIfAbsent(user, () => password);
    mailboxes.putIfAbsent(user, () => []);
    return known == password;
  }

  void _serveSmtp(Socket socket) {
    _open.add(socket);
    socket.done.catchError((Object _) {});
    String? user;
    final to = <String>[];
    var inData = false;
    final data = StringBuffer();
    void reply(String line) => socket.write('$line\r\n');
    reply('220 fake ESMTP');
    _lines(socket).listen((line) {
      if (inData) {
        if (line == '.') {
          inData = false;
          final message = data.toString();
          data.clear();
          if (requireEncryption &&
              !_encrypted(message) &&
              !_secureJoinRequest(message)) {
            reply('523 Encryption Needed: Invalid Unencrypted Mail');
          } else {
            for (final recipient in to) {
              deliver(recipient, message);
            }
            if (loseNextCopyReply && FakeMail._personalCopy(message)) {
              loseNextCopyReply = false;
              socket.destroy();
              return;
            }
            reply('250 OK queued');
          }
          to.clear();
        } else {
          data.write('${line.startsWith('..') ? line.substring(1) : line}\r\n');
        }
        return;
      }
      final upper = line.toUpperCase();
      if (upper.startsWith('EHLO')) {
        // As chatmail's Postfix: a fully qualified name or an address
        // literal, never a bare "localhost".
        final name = line.length > 5 ? line.substring(5).trim() : '';
        if (!name.contains('.') &&
            !(name.startsWith('[') && name.endsWith(']'))) {
          reply(
            '504 5.5.2 <$name>: Helo command rejected: need fully-qualified hostname',
          );
          return;
        }
        reply('250-fake');
        reply('250 AUTH PLAIN');
      } else if (upper.startsWith('AUTH PLAIN ')) {
        final parts = utf8
            .decode(base64Decode(line.substring(11)))
            .split('\u0000');
        if (parts.length == 3 && _login(parts[1], parts[2])) {
          user = parts[1];
          reply('235 OK');
        } else {
          reply('535 bad credentials');
        }
      } else if (upper.startsWith('MAIL FROM:')) {
        final from = RegExp(r'<([^>]*)>').firstMatch(line)?.group(1);
        reply(user != null && from == user ? '250 OK' : '553 not yours');
      } else if (upper.startsWith('RCPT TO:')) {
        final recipient = RegExp(r'<([^>]*)>').firstMatch(line)?.group(1);
        if (preprovisionedOnly && !passwords.containsKey(recipient)) {
          reply('550 unknown recipient');
          return;
        }
        if (recipient != null) to.add(recipient);
        reply('250 OK');
      } else if (upper == 'DATA') {
        inData = true;
        beforeDataReply?.call();
        reply('354 go');
      } else if (upper == 'QUIT') {
        reply('221 bye');
        socket.destroy();
      } else {
        reply('502 unknown');
      }
    }, onError: (Object _) {});
  }

  /// Chatmail's one exception (filtermail `is_securejoin`): a Securejoin
  /// request, as a multipart with a single text/plain part saying the step.
  static bool _secureJoinRequest(String message) {
    final step = RegExp(
      r'^Secure-Join: (vc-request|vg-request)\r?$',
      multiLine: true,
      caseSensitive: false,
    ).firstMatch(message)?.group(1);
    final boundary = RegExp(
      r'boundary="?([^";\r\n]+)"?',
    ).firstMatch(message)?.group(1);
    if (step == null || boundary == null) return false;
    final parts = message.split('--$boundary');
    // Preamble, one part, closing "--".
    if (parts.length != 3 || !parts[2].startsWith('--')) return false;
    final part = parts[1];
    final split = part.indexOf('\r\n\r\n');
    if (split < 0) return false;
    final headers = part.substring(0, split).toLowerCase();
    final body = part.substring(split + 4).trim().toLowerCase();
    return headers.contains('content-type: text/plain') &&
        body == 'secure-join: $step';
  }

  /// Chatmail's check: PGP/MIME whose payload is an encrypted OpenPGP
  /// message (here: an armored block, an SKESK/PKESK then a SEIPD packet).
  static bool _encrypted(String message) {
    if (!message.contains('multipart/encrypted')) return false;
    final begin = message.indexOf('-----BEGIN PGP MESSAGE-----');
    final end = message.indexOf('-----END PGP MESSAGE-----');
    if (begin < 0 || end < begin) return false;
    final body = message
        .substring(begin, end)
        .split('\r\n')
        .skip(1)
        .where((line) => line.isNotEmpty && !line.startsWith('='))
        .join();
    final bytes = base64Decode(body);
    final tags = <int>[];
    var offset = 0;
    while (offset < bytes.length) {
      final tag = bytes[offset] & 0x3f;
      final l1 = bytes[offset + 1];
      var length = l1;
      var header = 2;
      if (l1 >= 192 && l1 < 224) {
        length = ((l1 - 192) << 8) + bytes[offset + 2] + 192;
        header = 3;
      } else if (l1 == 255) {
        length = ByteData.sublistView(
          bytes,
          offset + 2,
          offset + 6,
        ).getUint32(0);
        header = 6;
      }
      tags.add(tag);
      offset += header + length;
    }
    return tags.length >= 2 &&
        tags.last == 18 &&
        tags.sublist(0, tags.length - 1).every((tag) => tag == 1 || tag == 3);
  }

  void _serveImap(Socket socket) {
    _open.add(socket);
    socket.done.catchError((Object _) {});
    String? user;
    String? idleTag;
    StreamSubscription<String>? idleWatch;
    // The newest UID this client was told of. As real servers do, mail
    // that arrived since is announced when IDLE starts (by UID: a count
    // would miss mail arriving after a deletion).
    var reported = 0;
    var sent = 0;
    var out = Future<void>.value();
    void send(List<int> bytes) {
      sent += bytes.length;
      final limit = freezeAfterBytes;
      if (limit != null && sent > limit) return; // frozen
      if (dropAfterBytes case final cut? when sent > cut) {
        socket.destroy();
        return;
      }
      final chunk = throttleChunkBytes;
      if (chunk == null) {
        socket.add(bytes);
        return;
      }
      out = out.then((_) async {
        for (var at = 0; at < bytes.length; at += chunk) {
          socket.add(bytes.sublist(at, min(at + chunk, bytes.length)));
          await Future<void>.delayed(throttleDelay);
        }
      });
    }

    void reply(String line) => send(latin1.encode('$line\r\n'));
    // An APPEND literal being read: its tag and how much is left.
    String? appendTag;
    var appendLeft = 0;
    final appended = StringBuffer();
    List<FakeMail> box() => mailboxes[user] ?? const [];
    int newest() => box().isEmpty ? 0 : box().last.uid;
    bool unannounced() => box().any((mail) => mail.uid > reported);
    reply('* OK fake IMAP ready');
    _lines(socket).listen(
      (line) async {
        if (appendTag != null) {
          if (appendLeft > 0) {
            appended.write('$line\r\n');
            appendLeft -= line.length + 2;
            return;
          }
          // The line after the literal ends the command.
          mailboxes
              .putIfAbsent(user!, () => [])
              .add(
                FakeMail(
                  _nextUid++,
                  Uint8List.fromList(latin1.encode(appended.toString())),
                ),
              );
          reply('$appendTag OK [APPENDUID 7 ${_nextUid - 1}] appended');
          appendTag = null;
          appended.clear();
          return;
        }
        if (idleTag != null) {
          if (line.toUpperCase() == 'DONE') {
            unawaited(idleWatch?.cancel());
            reply('$idleTag OK IDLE done');
            idleTag = null;
          }
          return;
        }
        final space = line.indexOf(' ');
        if (space < 0) return;
        final tag = line.substring(0, space);
        final command = line.substring(space + 1);
        final upper = command.toUpperCase();
        if (upper.startsWith('LOGIN ')) {
          final args = RegExp(r'"((?:[^"\\]|\\.)*)"')
              .allMatches(command)
              .map((m) => m.group(1)!.replaceAll(r'\"', '"'))
              .toList();
          if (refuseLogin != null) {
            reply('$tag NO $refuseLogin');
          } else if (args.length == 2 && _login(args[0], args[1])) {
            user = args[0];
            reply('$tag OK logged in');
          } else {
            reply('$tag NO bad credentials');
          }
        } else if (upper == 'CAPABILITY') {
          reply('* CAPABILITY IMAP4rev1 UIDPLUS${idle ? ' IDLE' : ''}');
          reply('$tag OK');
        } else if (upper == 'EXAMINE "INBOX"') {
          readOnlySelections++;
          reply('* ${box().length} EXISTS');
          reply('* OK [UIDVALIDITY $readOnlyValidity] ok');
          reply('$tag OK [READ-ONLY] selected');
        } else if (upper.startsWith('SELECT')) {
          reported = newest();
          reply('* ${box().length} EXISTS');
          reply('* OK [UIDVALIDITY 7] ok');
          reply('* OK [UIDNEXT $_nextUid] ok');
          reply('$tag OK [READ-WRITE] selected');
        } else if (upper.startsWith('APPEND ')) {
          final literal = RegExp(r'\{(\d+)\}$').firstMatch(command);
          if (!append || literal == null || user == null) {
            reply('$tag NO APPEND not allowed');
          } else {
            appendTag = tag;
            appendLeft = int.parse(literal.group(1)!);
            reply('+ ready');
          }
        } else if (upper.startsWith('UID SEARCH HEADER ')) {
          final parts = command.split(' ');
          final name = parts[3].toLowerCase();
          if (name == 'message-id') objectSearches++;
          final value = parts.sublist(4).join(' ').replaceAll('"', '');
          final uids = box()
              .where(
                (mail) => latin1
                    .decode(mail.raw)
                    .toLowerCase()
                    .contains('$name: ${value.toLowerCase()}'),
              )
              .map((m) => m.uid);
          reply('* SEARCH ${uids.join(' ')}'.trimRight());
          reply('$tag OK');
        } else if (upper.startsWith('UID SEARCH UID ')) {
          reported = newest();
          final from = int.parse(command.substring(15).split(':').first);
          final encryptedOnly = upper.contains(
            'HEADER CONTENT-TYPE "MULTIPART/ENCRYPTED"',
          );
          // A reversed n:* range still applies the HEADER predicate.
          final first = box().isEmpty ? from : min(from, box().last.uid);
          final all = box()
              .where(
                (mail) =>
                    mail.uid >= first &&
                    (!encryptedOnly ||
                        latin1
                            .decode(mail.raw)
                            .toLowerCase()
                            .contains('content-type: multipart/encrypted')),
              )
              .map((m) => m.uid);
          reply('* SEARCH ${all.join(' ')}'.trimRight());
          reply('$tag OK');
        } else if (upper.startsWith('UID FETCH ')) {
          final uid = int.parse(command.split(' ')[2]);
          final index = box().indexWhere((mail) => mail.uid == uid);
          if (index >= 0) {
            final mail = box()[index];
            final headers = upper.contains('BODY.PEEK[HEADER]');
            if (!upper.contains('RFC822.SIZE') && !headers) {
              fetched.add(uid);
              fetchedSizes.add(mail.raw.length);
            }
            if (upper.contains('RFC822.SIZE')) {
              reply(
                '* ${index + 1} FETCH (UID $uid RFC822.SIZE ${reportedSizes[uid] ?? mail.raw.length})',
              );
            } else if (headers) {
              headersPeeked.add(uid);
              await beforeHeaderFetch?.call(mail);
              final split = latin1.decode(mail.raw).indexOf('\r\n\r\n');
              final count = split == -1 ? mail.raw.length : split + 4;
              send(
                latin1.encode(
                  '* ${index + 1} FETCH (UID $uid BODY[HEADER] {$count}\r\n',
                ),
              );
              send(Uint8List.sublistView(mail.raw, 0, count));
              reply(')');
            } else {
              await beforeBodyFetch?.call(mail);
              send(
                latin1.encode(
                  '* ${index + 1} FETCH (UID $uid BODY[] {${mail.raw.length}}\r\n',
                ),
              );
              send(mail.raw);
              reply(')');
            }
          }
          reply('$tag OK');
        } else if (upper.startsWith('UID STORE ')) {
          final uid = int.parse(command.split(' ')[2]);
          for (final mail in box().where((mail) => mail.uid == uid)) {
            mail.deleted = true;
          }
          reply('$tag OK');
        } else if (upper.startsWith('UID EXPUNGE') || upper == 'EXPUNGE') {
          box().removeWhere((mail) => mail.deleted);
          reply('$tag OK');
        } else if (upper == 'IDLE' && idle) {
          idleTag = tag;
          reply('+ idling');
          if (unannounced()) {
            reported = newest();
            reply('* ${box().length} EXISTS');
          }
          idleWatch = _arrivals.stream.where((to) => to == user).listen((_) {
            if (unannounced()) {
              reported = newest();
              reply('* ${box().length} EXISTS');
            }
          });
        } else if (upper == 'LOGOUT') {
          reply('* BYE');
          reply('$tag OK');
          socket.destroy();
        } else if (upper == 'NOOP') {
          reply('$tag OK');
        } else {
          reply('$tag BAD unknown');
        }
      },
      onError: (Object _) {},
      onDone: () => idleWatch?.cancel(),
    );
  }

  static Stream<String> _lines(Socket socket) => socket
      .cast<List<int>>()
      .transform(latin1.decoder)
      .transform(const LineSplitter());
}

class FakeMail {
  FakeMail(this.uid, this.raw);

  bool get isPersonalCopy => _personalCopy(latin1.decode(raw));
  static bool _personalCopy(String message) {
    final end = message.indexOf('\r\n\r\n');
    return end > 0 &&
        message
            .substring(0, end)
            .toLowerCase()
            .split('\r\n')
            .contains('content-type: application/octet-stream');
  }

  final int uid;
  final Uint8List raw;
  bool deleted = false;
}
