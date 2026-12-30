part of '../email_carrier.dart';

/// One requested attachment copy on the already selected personal account.
/// The ordinary inbox reader, cursor, carrier MIME and delete path are never
/// borrowed. A reconnect invalidates even a selection with the same UID.
final class PersonalMailObject implements AccountSmtp, ObjectImap {
  PersonalMailObject._(
    this._channel,
    this._generation,
    this._validity,
    this._descriptor,
    this._copy,
    this._outbound,
    this._allowed,
    this._connected,
  );

  static PersonalMailObject? bind({
    required EmailCarrierChannel channel,
    required String otherMailbox,
    required ProviderDescriptor descriptor,
    required bool outbound,
    required bool Function() allowed,
    bool Function()? connectionAllowed,
  }) {
    final generation = channel.personalMailSelection;
    if (generation == null ||
        descriptor.providerId != 'email' ||
        descriptor.groupId != null) {
      return null;
    }
    final me = channel.config.mail;
    try {
      return PersonalMailObject._(
        channel,
        generation,
        channel.config.uidValidity!,
        descriptor,
        MailCopyMessage(
          from: outbound ? me : otherMailbox,
          to: outbound ? otherMailbox : me,
          object: descriptor.objectId,
          length: descriptor.length,
        ),
        outbound,
        allowed,
        connectionAllowed,
      );
    } on FormatException {
      return null;
    }
  }

  final EmailCarrierChannel _channel;
  final Object _generation;
  final int _validity;
  final ProviderDescriptor _descriptor;
  final MailCopyMessage _copy;
  final bool _outbound;
  final bool Function() _allowed;
  final bool Function()? _connected;
  final Object _selection = Object();
  bool _started = false;
  bool _prepared = false;
  Uint8List? _encoded;

  @override
  String get mailbox => _outbound ? _copy.from : _copy.to;
  @override
  Object get incarnation => _channel;
  @override
  Object get selection => _selection;

  bool get _selected =>
      identical(_generation, _channel.personalMailSelection) &&
      _channel.config.uidValidity == _validity &&
      _channel.config.mail == mailbox &&
      _channel._now().millisecondsSinceEpoch < _descriptor.expiresAtMs;

  bool _current() => _selected && _allowed() && _selected;

  @override
  bool permits(ProviderDescriptor descriptor) =>
      identical(_descriptor, descriptor) && _current();

  @override
  Future<Uint8List> encode(Uint8List sealed, Future<void> cancelled) async {
    if (!_outbound || _prepared || !_current()) {
      throw StateError('Copy retired.');
    }
    _prepared = true;
    final encoded = await _copy.encode(sealed, _channel._now());
    if (!_current()) throw StateError('Copy retired.');
    return _encoded = encoded.asUnmodifiableView();
  }

  _PersonalMailSocket _claim(Future<void> cancelled) {
    if (_started ||
        !_current() ||
        _channel._copySockets.containsKey(_outbound)) {
      throw StateError('Mailbox unavailable.');
    }
    _started = true;
    final socket = _PersonalMailSocket(
      _channel,
      _outbound,
      () => _current() && (_connected?.call() ?? true),
    );
    _channel._copySockets[_outbound] = socket;
    unawaited(cancelled.then((_) => socket.close()));
    return socket;
  }

  @override
  Future<void> submit(
    Uint8List message,
    Future<void> cancelled, {
    required bool Function() authorize,
  }) async {
    final encoded = _encoded;
    _encoded = null;
    if (!_outbound || encoded == null || !listEquals(message, encoded)) {
      throw StateError('Copy changed.');
    }
    final socket = _claim(cancelled);
    try {
      // The scheduler already owns the account turn. _paced consumes its
      // token once and retains ordinary account-wide back pressure.
      await _channel._paced(() async {
        if (!socket.current || !authorize() || !socket.current) return;
        final config = _channel.config;
        await SmtpSender.send(
          host: config.smtpHost,
          port: config.smtpPort,
          user: mailbox,
          password: config.password,
          from: mailbox,
          to: _copy.to,
          message: ascii.decode(encoded),
          connector: socket.connect,
        );
      });
    } finally {
      await socket.close();
    }
  }

  @override
  Future<Uint8List?> peek(
    int maxBytes,
    Future<void> cancelled, {
    required bool Function() authorize,
  }) async {
    if (_outbound || _copy.maxBytes > maxBytes) return null;
    final socket = _claim(cancelled);
    ImapClient? client;
    try {
      final config = _channel.config;
      client = await ImapClient.connect(
        config.imapHost,
        config.imapPort,
        connector: socket.connect,
        lineTimeout: _channel.readTimeout,
      );
      await client.login(mailbox, config.password);
      if (await client.examineInbox() != _validity || !socket.current) {
        return null;
      }
      final raw = await client.peekCopy(
        _copy,
        authorize: () => socket.current && authorize() && socket.current,
      );
      return socket.current ? raw : null;
    } finally {
      try {
        await client?.close();
      } finally {
        await socket.close();
      }
    }
  }

  @override
  Future<Uint8List?> decode(
    Uint8List message,
    int maxBytes,
    Future<void> cancelled,
  ) async {
    if (_outbound ||
        !_started ||
        _prepared ||
        _copy.length > maxBytes ||
        !_current()) {
      return null;
    }
    _prepared = true;
    final bytes = await _copy.decode(message);
    return _current() ? bytes : null;
  }
}

/// This socket belongs to the provider operation alone. In particular a
/// cancelled read must never interrupt the carrier's existing IDLE stream.
final class _PersonalMailSocket implements MailSocket {
  _PersonalMailSocket(this.channel, this.outbound, this.permitted);
  final EmailCarrierChannel channel;
  final bool outbound;
  final bool Function() permitted;
  MailSocket? _socket;
  bool _closed = false;

  bool get current {
    try {
      return !_closed && permitted() && !_closed;
    } catch (_) {
      return false;
    }
  }

  Future<MailSocket> connect(String host, int port, {required bool tls}) async {
    if (!tls || !current || _socket != null) throw StateError('Copy retired.');
    final opened = await (channel._connector ?? connectMailSocket)(
      host,
      port,
      tls: true,
    );
    if (!current) {
      await opened.close();
      throw StateError('Copy retired.');
    }
    _socket = opened;
    return this;
  }

  @override
  Stream<Uint8List> get input => _socket!.input;

  @override
  void write(List<int> bytes) {
    // Check again after greeting, login, pacing and every server response,
    // including the SMTP go-ahead immediately before sending the sealed body.
    if (!current) throw StateError('Copy retired.');
    _socket!.write(bytes);
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (identical(channel._copySockets[outbound], this)) {
      channel._copySockets.remove(outbound);
    }
    try {
      await _socket?.close();
    } catch (_) {
      // The retired connection cannot be reused.
    }
  }
}
