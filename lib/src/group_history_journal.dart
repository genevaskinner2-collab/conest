import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:path/path.dart' as paths;

import 'group_history_event.dart';
import 'group_inventory.dart' show GroupAuthorWindow, groupNoticeLimit;
import 'group_message_projection.dart';

List<String> _searchTerms(String value) {
  final terms = RegExp(r'[\p{L}\p{N}]+', unicode: true)
      .allMatches(value.toLowerCase())
      .map((match) => match.group(0)!)
      .where((term) => term.isNotEmpty)
      .toSet()
      .toList();
  terms.sort();
  return terms;
}

/// One encrypted append-only journal per group, outside the attachment cache.
/// The caller owns the vault key and must authorize membership before appending
/// or serving an event. This layer checks signatures and author-chain conflicts;
/// it deliberately cannot turn a self-supplied signing key into membership.
///
/// A dedicated worker owns the file lock, crypto and rebuildable offset indexes.
/// Only bounded pages cross the UI isolate. Appends are flushed before success;
/// a torn final frame is discarded on reopening, never a complete corrupt frame.
class GroupHistoryJournal {
  GroupHistoryJournal._(this._fileIdentity);

  // POSIX advisory locks may be process-scoped, so also exclude a second
  // worker in this application isolate before acquiring the OS file lock.
  static final _openFiles = <String>{};
  final String _fileIdentity;

  final _responses = ReceivePort();
  final _errors = ReceivePort();
  final _ready = Completer<void>();
  final _pending = <int, Completer<Object?>>{};
  SendPort? _commands;
  Isolate? _isolate;
  int _nextId = 0;
  bool _closed = false;
  bool _disposed = false;

  static Future<GroupHistoryJournal> open({
    required File file,
    required List<int> key,
    required String groupId,
  }) async {
    if (key.length != 32 || groupId.isEmpty || groupId.length > 128) {
      throw ArgumentError('A vault key and group identity are required.');
    }
    await file.parent.create(recursive: true);
    final fileIdentity = await file.exists()
        ? await file.resolveSymbolicLinks()
        : paths.join(
            await file.parent.resolveSymbolicLinks(),
            paths.basename(file.path),
          );
    if (!_openFiles.add(fileIdentity)) {
      throw StateError('This group history journal is already open.');
    }
    final journal = GroupHistoryJournal._(fileIdentity);
    journal._responses.listen(journal._receive);
    journal._errors.listen((_) {
      journal._fail(StateError('Group history worker failed.'));
    });
    try {
      journal._isolate = await Isolate.spawn(
        _runJournal,
        <Object?>[
          fileIdentity,
          List<int>.of(key),
          groupId,
          journal._responses.sendPort,
        ],
        onExit: journal._responses.sendPort,
        onError: journal._errors.sendPort,
        errorsAreFatal: true,
        debugName: 'conest-group-journal',
      );
      await journal._ready.future;
      return journal;
    } catch (_) {
      journal._dispose();
      rethrow;
    }
  }

  void _receive(dynamic message) {
    if (message == null) {
      _fail(StateError('Group history worker stopped.'));
      return;
    }
    final response = message as List<Object?>;
    if (response[0] == 'ready') {
      _commands = response[1] as SendPort;
      _ready.complete();
      return;
    }
    if (response[0] == 'openError') {
      _fail(FormatException(response[1] as String));
      return;
    }
    final pending = _pending.remove(response[0] as int);
    if (pending == null) return;
    if (response[1] == true) {
      pending.complete(response[2]);
    } else {
      pending.completeError(StateError(response[2] as String));
    }
  }

  void _fail(Object error) {
    if (!_ready.isCompleted) _ready.completeError(error);
    for (final pending in _pending.values) {
      pending.completeError(error);
    }
    _pending.clear();
    _dispose();
  }

  Future<Object?> _request(String operation, [Object? arguments]) {
    if (_closed || _commands == null) {
      return Future.error(StateError('Group history journal is closed.'));
    }
    final id = ++_nextId;
    final result = Completer<Object?>();
    _pending[id] = result;
    _commands!.send([id, operation, arguments]);
    return result.future;
  }

  /// Returns false for an already durable event; conflicting author sequences
  /// throw instead of silently overwriting history. Membership checks belong to
  /// the sync engine before this call, including on locally authored events.
  Future<bool> append(GroupHistoryEvent event) async =>
      await _request('append', event) as bool;

  Future<List<GroupHistoryEvent>> readPage({
    String? beforeEventId,
    int limit = 50,
  }) async => (await _request('page', [beforeEventId, limit]) as List)
      .cast<GroupHistoryEvent>();

  /// A conversation page contains originals and attachments. A recent
  /// mutation brings its original into the page once. Control records stay
  /// in the journal and never displace visible messages.
  Future<({List<GroupHistoryEvent> events, String? next})>
  readConversationPage({String? beforeEventId, int limit = 50}) async =>
      await _request('conversation', [beforeEventId, limit])
          as ({List<GroupHistoryEvent> events, String? next});

  Future<List<String>> authors({String? after, int limit = 16}) async =>
      (await _request('authors', [after, limit]) as List).cast<String>();

  Future<List<GroupHistoryEvent>> readMembershipPage({
    String? afterEventId,
    int limit = 32,
  }) async => (await _request('memberships', [afterEventId, limit]) as List)
      .cast<GroupHistoryEvent>();

  Future<List<GroupHistoryEvent>> readEvents(List<String> ids) async =>
      (await _request('events', List<String>.of(ids)) as List)
          .cast<GroupHistoryEvent>();

  /// Searches the worker-owned text index and returns bounded, newest-first
  /// signed events. The caller still applies membership visibility before
  /// showing a result; the journal never exposes cleartext outside the worker.
  Future<List<GroupHistoryEvent>> search(
    String query, {
    int limit = 50,
  }) async => (await _request('search', [query, limit]) as List)
      .cast<GroupHistoryEvent>();

  /// Search once and hydrate the resulting IDs in byte-bounded reads.
  /// Large file descriptions and bodies must not hide later results.
  Future<List<String>> searchIds(String query, {int limit = 50}) async =>
      (await _request('searchIds', [query, limit]) as List).cast<String>();

  /// Fetch only sequence metadata for the whole notice in one worker
  /// turn. The journal already maintains each author's contiguous runs.
  Future<Map<String, GroupAuthorWindow>> authorWindows(
    Iterable<String> authors,
  ) async {
    final ids = authors.take(groupNoticeLimit + 1).toList(growable: false);
    if (ids.isEmpty) return const {};
    return await _request('authorWindows', ids)
        as Map<String, GroupAuthorWindow>;
  }

  Future<GroupHistoryEvent?> authorHead(String author) async =>
      await _request('authorHead', [author]) as GroupHistoryEvent?;

  /// A retry must find the original even beyond the first byte-limited page.
  Future<GroupHistoryEvent?> scheduledAttachment(
    String author,
    String operationId,
  ) async =>
      await _request('scheduledAttachment', [author, operationId])
          as GroupHistoryEvent?;

  /// A bounded page in (author, sequence) order across author boundaries.
  /// The cursor tracks raw rows, including ones hidden by membership rules.
  Future<({List<GroupHistoryEvent> events, bool more})> readInventoryPage({
    String? author,
    required int afterSequence,
    required int limit,
  }) async =>
      await _request('inventoryPage', [author, afterSequence, limit])
          as ({List<GroupHistoryEvent> events, bool more});

  /// Read the latest mutation per device, kind and emoji in signed order.
  /// Only account-backed originals can be edited by a sibling device.
  Future<({List<GroupHistoryEvent> events, String? next})> readMutationPage(
    String target, {
    GroupHistoryEvent? author,
    String? afterEventId,
    int limit = 32,
  }) async =>
      await _request('mutations', [
            target,
            author?.authorAccountId,
            author?.authorDeviceId,
            author?.signingPublicKeyBase64,
            afterEventId,
            limit,
          ])
          as ({List<GroupHistoryEvent> events, String? next});

  Future<List<GroupHistoryEvent>> messageMutations(
    GroupHistoryEvent original,
  ) => _mutations(original.eventId, original);

  Future<List<GroupHistoryEvent>> targetMutations(String target) =>
      _mutations(target, null);

  Future<List<GroupHistoryEvent>> _mutations(
    String target,
    GroupHistoryEvent? author,
  ) async {
    final result = <GroupHistoryEvent>[];
    String? after;
    do {
      final page = await readMutationPage(
        target,
        author: author,
        afterEventId: after,
      );
      result.addAll(page.events);
      after = page.next;
    } while (after != null);
    return result;
  }

  /// Use the same signed source identity as [sourceMessage]. A digest is
  /// only a fallback for legacy collisions, and still requires the author.
  Future<List<String>> mutatedSourceIds(List<(String, String)> sources) async =>
      (await _request('mutatedSourceIds', sources) as List).cast<String>();

  Future<bool> hasMutations() async =>
      await _request('hasMutations', const []) as bool;

  Future<GroupHistoryEvent?> sourceMessage(
    String author,
    String messageId,
  ) async =>
      await _request('sourceMessage', [author, messageId])
          as GroupHistoryEvent?;

  Future<Set<String>> retainedIds(List<String> ids) async =>
      (await _request('retained', List<String>.of(ids)) as List)
          .cast<String>()
          .toSet();

  Future<Map<String, Object?>> syncProgress(String peerDeviceId) async =>
      Map<String, Object?>.from(
        await _request('syncProgress', [peerDeviceId]) as Map,
      );

  Future<void> saveSyncProgress(
    String peerDeviceId,
    Map<String, Object?> progress,
  ) async {
    await _request('saveSyncProgress', [
      peerDeviceId,
      Map<String, Object?>.of(progress),
    ]);
  }

  /// Follow an exact signed author anchor past the entire contiguous
  /// segment already in the journal. Return the anchor itself if absent,
  /// or null at the root and on mismatched authors.
  Future<String?> firstMissingPredecessor(String author, String anchor) async =>
      await _request('firstMissing', [author, anchor]) as String?;

  /// An exact held event or the one predecessor named by the first
  /// verified link may extend the chain. A sequence number never suffices.
  Future<bool> onSignedChain({
    required String author,
    required String anchor,
    required int anchorSequence,
    required String candidate,
    required int sequence,
  }) async => await _request('onChain', [
    author, anchor, anchorSequence, candidate, sequence,
  ]) as bool;

  /// Inclusive, contiguous verified ranges. The next page starts after the
  /// previous page's final end; gaps remain visible even with reordered arrival.
  Future<List<({int start, int end})>> rangesForAuthor(
    String authorDeviceId, {
    int afterSequence = 0,
    int limit = 64,
  }) async =>
      (await _request('ranges', [authorDeviceId, afterSequence, limit]) as List)
          .cast<List>()
          .map((range) => (start: range[0] as int, end: range[1] as int))
          .toList(growable: false);

  Future<List<GroupHistoryEvent>> readAuthorRange(
    String authorDeviceId, {
    required int start,
    required int end,
    int limit = 50,
  }) async =>
      (await _request('range', [authorDeviceId, start, end, limit]) as List)
          .cast<GroupHistoryEvent>();

  Future<void> close() async {
    if (_closed) return;
    // Queue close after prior requests and reject any new work immediately.
    final done = _request('close');
    _closed = true;
    try {
      await done;
    } finally {
      _dispose();
    }
  }

  void _dispose() {
    if (_disposed) return;
    _disposed = true;
    _closed = true;
    _isolate?.kill(priority: Isolate.immediate);
    _responses.close();
    _errors.close();
    _openFiles.remove(_fileIdentity);
  }
}

Future<void> _runJournal(List<Object?> input) async {
  final responses = input[3] as SendPort;
  final commands = ReceivePort();
  final worker = _JournalWorker(
    File(input[0] as String),
    SecretKey(input[1] as List<int>),
    input[2] as String,
  );
  try {
    await worker.open();
    responses.send(['ready', commands.sendPort]);
    await for (final raw in commands) {
      final command = raw as List<Object?>;
      final id = command[0] as int;
      final operation = command[1] as String;
      try {
        final result = await worker.execute(operation, command[2]);
        responses.send([id, true, result]);
      } catch (error) {
        responses.send([id, false, error.toString()]);
      }
      if (operation == 'close') break;
    }
  } catch (error) {
    await worker.close();
    responses.send(['openError', error.toString()]);
  } finally {
    commands.close();
    await worker.close();
  }
}

typedef _MutationKey = ({
  String account,
  String device,
  String signer,
  GroupEventKind kind,
  String? emoji,
});

class _MutationIndex {
  final latest = <_MutationKey, _JournalEntry>{};
  final ordered = SplayTreeMap<_JournalEntry, _MutationKey>();

  void put(_MutationKey key, _JournalEntry entry) {
    final previous = latest[key];
    if (previous != null) {
      if (previous.compareTo(entry) >= 0) return;
      ordered.remove(previous);
    }
    latest[key] = entry;
    ordered[entry] = key;
  }
}

class _JournalWorker {
  _JournalWorker(this.file, this.key, this.groupId);

  static final _magic = utf8.encode('CONEST-GROUP-JOURNAL-1\n');
  static const _maxFrame = groupEventMaxBytes + 28;
  static const _pageBytes = 1024 * 1024;
  final File file;
  final SecretKey key;
  final String groupId;
  final _cipher = Chacha20.poly1305Aead();
  final _entries = <String, _JournalEntry>{};
  final _authors = SplayTreeMap<String, SplayTreeMap<int, _JournalEntry>>();
  // One inclusive end -> start pair per contiguous run of authenticated
  // events. Rebuilt on open and advanced only after signature, predecessor
  // and durability checks. A gap never supplies evidence for the other side.
  final _runs = <String, SplayTreeMap<int, int>>{};
  final _ordered = <_JournalEntry>[];
  // References only. Long control-only stretches can be skipped without
  // decrypting them or walking every earlier page again.
  final _memberships = <_JournalEntry>[];
  final _conversation = <_JournalEntry>[];
  final _authorHeads = <String, _JournalEntry>{};
  final _sourceMessages = <(String, String), _JournalEntry>{};
  final _scheduledAttachments = <(String, String), _JournalEntry>{};
  final _messageMutations = <String, _MutationIndex>{};
  final _searchIndex = <String, Set<String>>{};
  RandomAccessFile? _handle;
  int _end = 0;
  bool _poisoned = false;
  Map<String, Object?>? _syncProgress;

  Future<Map<String, Object?>> _loadSyncProgress() async {
    if (_syncProgress != null) return _syncProgress!;
    final progressFile = File('${file.path}.sync');
    try {
      if (await progressFile.exists() && await progressFile.length() <= 65536) {
        final bytes = await progressFile.readAsBytes();
        final clear = await _cipher.decrypt(
          SecretBox(
            bytes.sublist(12, bytes.length - 16),
            nonce: bytes.sublist(0, 12),
            mac: Mac(bytes.sublist(bytes.length - 16)),
          ),
          secretKey: key,
          aad: utf8.encode('conest.group-sync-progress.v1|$groupId'),
        );
        _syncProgress = Map<String, Object?>.from(
          jsonDecode(utf8.decode(clear)) as Map,
        );
      }
    } catch (_) {
      // Progress is an optimization. Corruption can only cause another metadata
      // scan; signed, durable events in the journal remain authoritative.
    }
    return _syncProgress ??= {};
  }

  Future<void> _saveSyncProgress(
    String peer,
    Map<String, Object?> progress,
  ) async {
    if (peer.isEmpty || peer.length > 128) {
      throw ArgumentError('Invalid sync peer.');
    }
    final updated = Map<String, Object?>.of(await _loadSyncProgress());
    if (progress.isEmpty) {
      updated.remove(peer);
    } else {
      updated[peer] = progress;
    }
    final clear = utf8.encode(jsonEncode(updated));
    if (clear.length > 65000) {
      throw StateError('Too many pending group synchronization cursors.');
    }
    final box = await _cipher.encrypt(
      clear,
      secretKey: key,
      aad: utf8.encode('conest.group-sync-progress.v1|$groupId'),
    );
    final destination = File('${file.path}.sync');
    final temporary = File('${destination.path}.tmp');
    await temporary.writeAsBytes([
      ...box.nonce,
      ...box.cipherText,
      ...box.mac.bytes,
    ], flush: true);
    try {
      await temporary.rename(destination.path);
    } on FileSystemException {
      // Windows may refuse replacement. Losing only this optional cursor on a
      // crash between delete/rename safely restarts metadata enumeration.
      if (await destination.exists()) await destination.delete();
      await temporary.rename(destination.path);
    }
    _syncProgress = updated;
  }

  Future<void> open() async {
    await file.parent.create(recursive: true);
    final handle = await file.open(mode: FileMode.append);
    _handle = handle;
    await handle.lock(FileLock.exclusive);
    var length = await handle.length();
    if (length == 0) {
      await handle.writeFrom(_magic);
      await handle.flush();
      length = _magic.length;
    }
    await handle.setPosition(0);
    if (base64Encode(await handle.read(_magic.length)) !=
        base64Encode(_magic)) {
      throw const FormatException('Invalid group journal header.');
    }
    _end = _magic.length;
    while (_end < length) {
      if (length - _end < 4) {
        await handle.truncate(_end);
        await handle.flush();
        break;
      }
      await handle.setPosition(_end);
      final sizeBytes = await handle.read(4);
      final size = ByteData.sublistView(sizeBytes).getUint32(0);
      if (size < 28 || size > _maxFrame) {
        throw const FormatException('Invalid group journal frame length.');
      }
      if (length - _end - 4 < size) {
        await handle.truncate(_end);
        await handle.flush();
        break;
      }
      final event = await _decode(await handle.read(size), _end);
      await _checkSignature(event);
      _checkChain(event);
      _index(event, _end, size);
      _end += 4 + size;
    }
  }

  List<int> _aad(int offset) =>
      utf8.encode('conest.group-journal.v1|$groupId|$offset');

  Future<GroupHistoryEvent> _decode(Uint8List frame, int offset) async {
    final cleartext = await _cipher.decrypt(
      SecretBox(
        frame.sublist(12, frame.length - 16),
        nonce: frame.sublist(0, 12),
        mac: Mac(frame.sublist(frame.length - 16)),
      ),
      secretKey: key,
      aad: _aad(offset),
    );
    final event = GroupHistoryEvent.decode(utf8.decode(cleartext));
    if (event.groupId != groupId) {
      throw const FormatException('Group journal contains another group.');
    }
    return event;
  }

  Future<void> _checkSignature(GroupHistoryEvent event) async {
    if (event.groupId != groupId ||
        !await event.verify(
          expectedGroupId: groupId,
          expectedAccountId: event.authorAccountId,
          expectedDeviceId: event.authorDeviceId,
          expectedSigningKeyBase64: event.signingPublicKeyBase64,
        )) {
      throw const FormatException('Invalid group journal event signature.');
    }
  }

  void _checkChain(GroupHistoryEvent event) {
    final source = event.kind == GroupEventKind.message
        ? event.payload['messageId']
        : null;
    if (source is String) {
      final existing = _sourceMessages[(event.authorDeviceId, source)];
      if (existing != null && existing.id != event.eventId) {
        throw StateError('Conflicting group source message identity.');
      }
    }
    final author = _authors[event.authorDeviceId];
    if (author == null) return;
    final existing = author[event.sequence];
    final previous = author[event.sequence - 1];
    final next = author[event.sequence + 1];
    if ((existing != null && existing.id != event.eventId) ||
        (previous != null &&
            (previous.id != event.previousEventId ||
                previous.lamport >= event.lamport)) ||
        (next != null &&
            (next.previousId != event.eventId ||
                next.lamport <= event.lamport))) {
      throw StateError(
        'Conflicting group author history: ${event.authorDeviceId}/${event.sequence}.',
      );
    }
  }

  void _index(GroupHistoryEvent event, int offset, int size) {
    if (_entries.containsKey(event.eventId)) return;
    final target = GroupMessageProjection.isMutation(event)
        ? event.payload['targetEventId'] as String
        : null;
    final entry = _JournalEntry(event, offset, size, target);
    _entries[entry.id] = entry;
    final author = _authors[event.authorDeviceId] ??=
        SplayTreeMap<int, _JournalEntry>();
    author[event.sequence] = entry;
    final runs = _runs[entry.author] ??= SplayTreeMap<int, int>();
    final start = runs.remove(entry.sequence - 1) ?? entry.sequence;
    final right = runs.firstKeyAfter(entry.sequence);
    if (right != null && runs[right] == entry.sequence + 1) {
      runs[right] = start;
    } else {
      runs[entry.sequence] = start;
    }
    if ((_authorHeads[event.authorDeviceId]?.sequence ?? 0) < event.sequence) {
      _authorHeads[event.authorDeviceId] = entry;
    }
    final source = event.kind == GroupEventKind.message
        ? event.payload['messageId']
        : null;
    if (source is String) {
      _sourceMessages[(event.authorDeviceId, source)] = entry;
    }
    if (event.kind == GroupEventKind.attachment) {
      final operation = event.payload['scheduledOperationId'];
      if (operation is String &&
          operation.isNotEmpty &&
          operation.length <= 160) {
        final key = (entry.author, operation);
        final prior = _scheduledAttachments[key];
        // Preserve the newest-first lookup even for reordered imports.
        if (prior == null || prior.compareTo(entry) < 0) {
          _scheduledAttachments[key] = entry;
        }
      }
    }
    if (target != null) {
      final mutations = _messageMutations[target] ??= _MutationIndex();
      final key = (
        account: event.authorAccountId,
        device: event.authorDeviceId,
        signer: event.signingPublicKeyBase64,
        kind: event.kind,
        emoji: event.kind == GroupEventKind.reaction
            ? event.payload['emoji'] as String
            : null,
      );
      mutations.put(key, entry);
    }
    _indexSearchTerms(event);
    _insert(_ordered, entry);
    if (event.kind == GroupEventKind.membership) {
      _insert(_memberships, entry);
    } else if (target != null ||
        event.kind == GroupEventKind.message ||
        event.kind == GroupEventKind.attachment) {
      _insert(_conversation, entry);
    }
  }

  static int _position(List<_JournalEntry> rows, _JournalEntry anchor) {
    var low = 0;
    var high = rows.length;
    while (low < high) {
      final middle = (low + high) ~/ 2;
      if (rows[middle].compareTo(anchor) < 0) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return low;
  }

  static void _insert(List<_JournalEntry> rows, _JournalEntry entry) {
    if (rows.isEmpty || rows.last.compareTo(entry) < 0) {
      rows.add(entry);
    } else {
      rows.insert(_position(rows, entry), entry);
    }
  }

  Iterable<_JournalEntry> _before(_JournalEntry? anchor) sync* {
    var index = anchor == null ? _ordered.length : _position(_ordered, anchor);
    while (index > 0) {
      yield _ordered[--index];
    }
  }

  Future<({List<GroupHistoryEvent> events, String? next})> _conversationPage(
    _JournalEntry? before,
    int limit,
  ) async {
    _checkLimit(limit, 128);
    final start = before == null
        ? _conversation.length
        : _position(_conversation, before);
    final selected = <_JournalEntry>{};
    var index = start;
    var bytes = 0;
    // Keep retries bounded even when many reactions name a single row.
    // The cursor follows the last consumed event, including mutations,
    // so an older original cannot jump over intervening rows.
    while (index > 0 && start - index < 512 && selected.length < limit) {
      final row = _conversation[index - 1];
      final original = row.target == null ? row : _entries[row.target];
      if (original != null &&
          (original.kind == GroupEventKind.message ||
              (identical(row, original) &&
                  original.kind == GroupEventKind.attachment)) &&
          !selected.contains(original)) {
        if (bytes + original.size > _pageBytes) break;
        selected.add(original);
        bytes += original.size;
      }
      index--;
    }
    // Project in chronological order even when a new edit pulled an old
    // original into this batch.
    final descending = selected.toList()..sort((a, b) => b.compareTo(a));
    return (
      events: await _read(descending, limit),
      next: index == 0 ? null : _conversation[index].id,
    );
  }

  void _indexSearchTerms(GroupHistoryEvent event) {
    final target = switch (event.kind) {
      GroupEventKind.message || GroupEventKind.attachment => event.eventId,
      GroupEventKind.edit => event.payload['targetEventId'] as String?,
      _ => null,
    };
    if (target == null) return;
    final values = <String>[
      for (final key in const [
        'body',
        'text',
        'fileName',
        'caption',
        'mimeType',
        'senderDisplayName',
      ])
        if (event.payload[key] is String) event.payload[key] as String,
    ];
    for (final term in _searchTerms(values.join(' '))) {
      (_searchIndex[term] ??= <String>{}).add(target);
    }
  }

  Future<bool> _append(String encoded) async {
    final event = GroupHistoryEvent.decode(encoded);
    await _checkSignature(event);
    _checkChain(event);
    if (_entries.containsKey(event.eventId)) return false;
    final box = await _cipher.encrypt(
      utf8.encode(encoded),
      secretKey: key,
      aad: _aad(_end),
    );
    final frame = Uint8List.fromList([
      ...box.nonce,
      ...box.cipherText,
      ...box.mac.bytes,
    ]);
    final size = ByteData(4)..setUint32(0, frame.length);
    final handle = _handle!;
    try {
      await handle.setPosition(_end);
      await handle.writeFrom(size.buffer.asUint8List());
      await handle.writeFrom(frame);
      await handle.flush();
    } catch (_) {
      try {
        await handle.truncate(_end);
        await handle.flush();
      } catch (_) {
        _poisoned = true;
      }
      rethrow;
    }
    _index(event, _end, frame.length);
    _end += 4 + frame.length;
    return true;
  }

  Future<List<GroupHistoryEvent>> _read(
    Iterable<_JournalEntry> entries,
    int limit,
  ) async {
    _checkLimit(limit, 128);
    final result = <GroupHistoryEvent>[];
    var bytes = 0;
    for (final entry in entries) {
      if (result.length == limit || bytes + entry.size > _pageBytes) break;
      await _handle!.setPosition(entry.offset + 4);
      final event = await _decode(
        await _handle!.read(entry.size),
        entry.offset,
      );
      result.add(event);
      bytes += entry.size;
    }
    return result;
  }

  Future<Object?> execute(String operation, Object? arguments) async {
    if (operation == 'close') {
      await close();
      return null;
    }
    if (_poisoned) throw StateError('Reopen the journal after an I/O failure.');
    if (operation == 'append') {
      return _append((arguments as GroupHistoryEvent).encode());
    }
    final args = arguments as List;
    switch (operation) {
      case 'hasMutations':
        return _messageMutations.isNotEmpty;
      case 'mutatedSourceIds':
        _checkLimit(args.length, 128);
        final matches = <String>{};
        for (final (author, id) in args.cast<(String, String)>()) {
          final source = _sourceMessages[(author, id)] ?? _entries[id];
          if (source != null &&
              source.author == author &&
              source.kind == GroupEventKind.message &&
              _messageMutations.containsKey(source.id)) {
            matches.add(source.id);
          }
        }
        return matches.toList();
      case 'mutations':
        final target = args[0] as String;
        final anchor = _entries[args[4]];
        final limit = args[5] as int;
        _checkLimit(limit, 128);
        if (args[4] != null && anchor?.target != target) {
          throw ArgumentError('Invalid mutation cursor.');
        }
        final rows = _messageMutations[target]?.ordered;
        final candidates = <_JournalEntry>[];
        if (rows != null) {
          var row = anchor == null
              ? rows.firstKey()
              : rows.firstKeyAfter(anchor);
          while (row != null && candidates.length <= limit) {
            final key = rows[row]!;
            if (args[1] == null ||
                key.kind == GroupEventKind.reaction ||
                (key.account == args[1] &&
                    key.device == args[2] &&
                    key.signer == args[3])) {
              candidates.add(row);
            }
            row = rows.firstKeyAfter(row);
          }
        }
        final events = await _read(candidates, limit);
        return (
          events: events,
          next: events.length < candidates.length ? events.last.eventId : null,
        );
      case 'inventoryPage':
        String? author = args[0] as String? ?? _authors.firstKey();
        var after = args[1] as int;
        final limit = args[2] as int;
        _checkLimit(limit, 128);
        if (after < 0 || after > groupEventMaxCounter) {
          throw ArgumentError('Invalid inventory cursor.');
        }
        // Look ahead one index entry without reading an extra frame. A
        // byte-limited page can stop before the row count is exhausted.
        final candidates = <_JournalEntry>[];
        while (author != null && candidates.length <= limit) {
          final rows = _authors[author];
          if (rows != null) {
            var sequence = rows.firstKeyAfter(after);
            while (sequence != null && candidates.length <= limit) {
              candidates.add(rows[sequence]!);
              sequence = rows.firstKeyAfter(sequence);
            }
          }
          author = _authors.firstKeyAfter(author);
          after = 0;
        }
        final events = await _read(candidates, limit);
        return (events: events, more: events.length < candidates.length);
      case 'authorWindows':
        _checkLimit(args.length, groupNoticeLimit);
        final windows = <String, GroupAuthorWindow>{};
        for (final author in args.cast<String>()) {
          final runs = _runs[author];
          if (runs == null || runs.isEmpty) continue;
          final end = runs.firstKey()!;
          windows[author] = (
            first: runs[end]!,
            through: end,
            newest: runs.lastKey()!,
          );
        }
        return windows;
      case 'authorHead':
      case 'scheduledAttachment':
      case 'sourceMessage':
        final entry = switch (operation) {
          'authorHead' => _authorHeads[args[0]],
          'scheduledAttachment' =>
            _scheduledAttachments[(args[0] as String, args[1] as String)],
          _ => _sourceMessages[(args[0] as String, args[1] as String)],
        };
        return entry == null ? null : (await _read([entry], 1)).single;
      case 'syncProgress':
        return (await _loadSyncProgress())[args[0]] ?? <String, Object?>{};
      case 'saveSyncProgress':
        await _saveSyncProgress(
          args[0] as String,
          (args[1] as Map).cast<String, Object?>(),
        );
        return null;
      case 'retained':
        _checkLimit(args.length, 128);
        return args.cast<String>().where(_entries.containsKey).toList();
      case 'events':
        _checkLimit(args.length, 128);
        return _read(
          args
              .cast<String>()
              .toSet()
              .map((id) => _entries[id])
              .whereType<_JournalEntry>(),
          128,
        );
      case 'searchIds':
      case 'search':
        final query = args[0] as String;
        final limit = args[1] as int;
        _checkLimit(limit, 128);
        final terms = _searchTerms(query);
        if (terms.isEmpty) {
          return operation == 'searchIds'
              ? const <String>[]
              : const <GroupHistoryEvent>[];
        }
        Set<String>? matches;
        for (final term in terms) {
          final termMatches = <String>{};
          for (final entry in _searchIndex.entries) {
            if (entry.key.contains(term)) termMatches.addAll(entry.value);
          }
          matches = matches == null
              ? termMatches
              : matches.intersection(termMatches);
          if (matches.isEmpty) break;
        }
        // Keep only the newest candidates. A common word can match most
        // of a long journal, but only one result window crosses the isolate.
        final entries = SplayTreeSet<_JournalEntry>((a, b) => b.compareTo(a));
        for (final id in matches ?? const <String>{}) {
          final entry = _entries[id];
          if (entry == null ||
              (entries.length == limit && entry.compareTo(entries.last) <= 0)) {
            continue;
          }
          entries.add(entry);
          if (entries.length > limit) entries.remove(entries.last);
        }
        if (operation == 'searchIds') {
          return [for (final entry in entries) entry.id];
        }
        return _read(entries, limit);
      case 'memberships':
        final afterId = args[0] as String?;
        final after = _entries[afterId];
        if (afterId != null && after == null) {
          throw ArgumentError('Unknown membership page cursor.');
        }
        var start = after == null ? 0 : _position(_memberships, after);
        if (after != null &&
            start < _memberships.length &&
            identical(_memberships[start], after)) {
          start++;
        }
        return _read(_memberships.skip(start), args[1] as int);
      case 'conversation':
      case 'page':
        final beforeId = args[0] as String?;
        final before = _entries[beforeId];
        if (beforeId != null && before == null) {
          throw ArgumentError('Unknown group history page cursor.');
        }
        if (operation == 'conversation') {
          return _conversationPage(before, args[1] as int);
        }
        return _read(_before(before), args[1] as int);
      case 'authors':
        final after = args[0] as String?;
        final limit = args[1] as int;
        _checkLimit(limit, 128);
        final authors = <String>[];
        var key = after == null
            ? _authors.firstKey()
            : _authors.firstKeyAfter(after);
        while (key != null && authors.length < limit) {
          authors.add(key);
          key = _authors.firstKeyAfter(key);
        }
        return authors;
      case 'firstMissing':
      case 'onChain':
        final missing = operation == 'firstMissing';
        final author = args[0] as String;
        final anchor = _entries[args[1]];
        if (anchor == null) return missing ? args[1] : false;
        if (anchor.author != author) return missing ? null : false;
        final runs = _runs[author]!;
        final end = runs.firstKeyAfter(anchor.sequence - 1)!;
        final start = runs[end]!;
        final rows = _authors[author]!;
        final predecessor = rows[start]!.previousId;
        if (missing) return predecessor;
        final sequence = args[4] as int;
        if (anchor.sequence != args[2] ||
            sequence > anchor.sequence ||
            sequence < 1 ||
            sequence < start - 1) {
          return false;
        }
        final expected = sequence == start - 1
            ? predecessor
            : rows[sequence]?.id;
        return expected != null && expected == args[3];
      case 'ranges':
        final after = args[1] as int;
        final limit = args[2] as int;
        _checkLimit(limit, 64);
        if (after < 0 || after > groupEventMaxCounter) {
          throw ArgumentError('Invalid range cursor.');
        }
        final runs = _runs[args[0]];
        final ranges = <List<int>>[];
        if (runs == null) return ranges;
        var end = runs.firstKeyAfter(after);
        while (end != null && ranges.length < limit) {
          final start = runs[end]!;
          ranges.add([start <= after ? after + 1 : start, end]);
          end = runs.firstKeyAfter(end);
        }
        return ranges;
      case 'range':
        final start = args[1] as int;
        final end = args[2] as int;
        if (start < 1 || end < start || end > groupEventMaxCounter) {
          throw ArgumentError('Invalid event range.');
        }
        final rows = _authors[args[0]];
        final limit = args[3] as int;
        _checkLimit(limit, 128);
        final entries = <_JournalEntry>[];
        if (rows != null) {
          var sequence = rows.firstKeyAfter(start - 1);
          while (sequence != null &&
              sequence <= end &&
              entries.length < limit) {
            entries.add(rows[sequence]!);
            sequence = rows.firstKeyAfter(sequence);
          }
        }
        return _read(entries, limit);
      default:
        throw ArgumentError('Unknown group journal operation.');
    }
  }

  void _checkLimit(int limit, int maximum) {
    if (limit < 1 || limit > maximum) {
      throw ArgumentError('Invalid history page size.');
    }
  }

  Future<void> close() async {
    final handle = _handle;
    _handle = null;
    if (handle != null) await handle.close();
  }
}

// Keep only lookup and ordering metadata. Full event bodies are read on
// demand. Retaining them here would pin every decoded page until close.
class _JournalEntry implements Comparable<_JournalEntry> {
  _JournalEntry(GroupHistoryEvent event, this.offset, this.size, this.target)
    : id = event.eventId,
      author = event.authorDeviceId,
      sequence = event.sequence,
      previousId = event.previousEventId,
      lamport = event.lamport,
      kind = event.kind;

  final String id;
  final String? target;
  final String author;
  final int sequence;
  final String? previousId;
  final int lamport;
  final GroupEventKind kind;
  final int offset;
  final int size;

  @override
  int compareTo(_JournalEntry other) {
    var result = lamport.compareTo(other.lamport);
    if (result != 0) return result;
    result = author.compareTo(other.author);
    if (result != 0) return result;
    result = sequence.compareTo(other.sequence);
    return result != 0 ? result : id.compareTo(other.id);
  }
}
