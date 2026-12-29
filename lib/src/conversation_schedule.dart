part of 'messenger_controller.dart';

extension _ConversationSchedule on MessengerController {
  ScheduledMessage? _scheduledEntry(String id) =>
      _snapshot.scheduledMessages.where((item) => item.id == id).firstOrNull;

  Future<void> _modifyScheduled(
    String id, {
    DateTime? scheduledAt,
    String? body,
    bool cancel = false,
  }) async {
    final owner = appModeOwner;
    final entry = _scheduledEntry(id);
    if (owner == null || entry == null) {
      if (cancel) return;
      throw StateError('Scheduled message not found.');
    }
    final decision = scheduledAction(
      entry.state,
      cancel ? ScheduleEvent.cancel : ScheduleEvent.edit,
      busy: _scheduledDispatches.containsKey(id),
    );
    if (decision == ScheduleDecision.skip) return;
    if (decision == ScheduleDecision.locked) {
      if (cancel) {
        throw StateError('This message is already being handed to delivery.');
      }
      final action = body == null ? 'rescheduled' : 'edited';
      throw StateError('Only a waiting or blocked message can be $action.');
    }
    final trimmed = body?.trim();
    if (trimmed != null) {
      if (entry.attachmentPath == null && trimmed.isEmpty) {
        throw ArgumentError('Scheduled message is empty.');
      }
      if (trimmed.length > 4096) {
        throw ArgumentError('Scheduled message is too long.');
      }
    }
    final updated = decision == ScheduleDecision.cancel
        ? entry.copyWith(state: ScheduledMessageState.canceled)
        : entry.copyWith(
            body: trimmed,
            scheduledAtUtc: scheduledAt?.toUtc(),
            state: ScheduledMessageState.waiting,
            clearFailureReason: true,
            recipientBinding:
                entry.recipientBinding ??
                _scheduleBinding(
                  entry.conversationKind,
                  entry.conversationId,
                ) ??
                '',
          );
    // A due sweep may already be waiting on a different row. Reserve
    // this exact entry before joining the serialized publication queue.
    final turn = _scheduledDispatches[id] = Object();
    bool owns() =>
        identical(owner, appModeOwner) &&
        identical(turn, _scheduledDispatches[id]);
    try {
      await _publishVaultDecision(
        current: () => owns() && identical(_scheduledEntry(id), entry),
        apply: (source) {
          final rows = [...source.scheduledMessages];
          final index = rows.indexOf(entry);
          if (index < 0) throw StateError('The scheduled message changed.');
          rows[index] = updated;
          return source.copyWith(scheduledMessages: rows);
        },
      );
      if (!owns()) return;
      if (cancel) await _deleteScheduledAttachment(updated);
    } finally {
      if (identical(turn, _scheduledDispatches[id])) {
        _scheduledDispatches.remove(id);
        if (identical(owner, appModeOwner)) {
          _scheduleScheduledMessagePump();
          notifyListeners();
        }
      }
    }
  }

  void _scheduleScheduledMessagePump() {
    _scheduledMessageTimer?.cancel();
    _scheduledMessageTimer = null;
    final owner = appModeOwner;
    if (!conestActive || owner == null || _scheduledPump != null) return;
    final now = _now();
    if (!identical(owner, appModeOwner) || !conestActive) return;
    final next = scheduledWindow(
      _snapshot.scheduledMessages,
      now,
      busy: _scheduledDispatches.containsKey,
      limit: 0,
    ).next;
    final identity = _snapshot.identity;
    final wakeupEnabled =
        !_appInForeground &&
        !kIsWeb &&
        Platform.isAndroid &&
        experimentalAndroidBackgroundRuntimeAvailable &&
        (identity?.androidBackgroundRuntimeEnabled ?? false);
    unawaited(
      _platformBridge.scheduleAndroidScheduledMessageWakeup(
        wakeupEnabled ? next : null,
      ),
    );
    if (next == null) return;
    final delay = next.difference(now);
    late final Timer timer;
    timer = Timer(delay.isNegative ? Duration.zero : delay, () {
      if (!identical(timer, _scheduledMessageTimer) ||
          !identical(owner, appModeOwner)) {
        return;
      }
      _scheduledMessageTimer = null;
      unawaited(_pumpScheduledMessages());
    });
    _scheduledMessageTimer = timer;
  }

  Future<void> _pumpScheduledMessages() async {
    final owner = appModeOwner;
    if (!conestActive || owner == null || _scheduledPump != null) return;
    final turn = _scheduledPump = Object();
    bool active() =>
        identical(turn, _scheduledPump) && identical(owner, appModeOwner);
    try {
      final window = scheduledWindow(
        _snapshot.scheduledMessages,
        _now(),
        busy: _scheduledDispatches.containsKey,
      );
      for (final entry in window.due) {
        if (!active() || !conestActive) return;
        await _dispatchScheduledMessage(entry.id, onlyIfDue: true);
      }
    } catch (error) {
      if (active()) {
        recordError('schedule', 'Scheduled delivery delayed: $error');
      }
    } finally {
      if (active()) {
        _scheduledPump = null;
        _scheduleScheduledMessagePump();
      }
    }
  }

  Future<void> _dispatchScheduledMessage(
    String id, {
    bool onlyIfDue = false,
  }) async {
    final owner = appModeOwner;
    if (owner == null) return;
    final now = _now();
    if (!identical(owner, appModeOwner)) return;
    final source = _snapshot.scheduledMessages;
    final index = source.indexWhere((value) => value.id == id);
    if (index < 0) {
      if (onlyIfDue) return;
      throw StateError('Scheduled message not found.');
    }
    final entry = source[index];
    final decision = scheduledAction(
      entry.state,
      onlyIfDue ? ScheduleEvent.automatic : ScheduleEvent.manual,
      busy: _scheduledDispatches.containsKey(id),
      active: conestActive,
      due: !entry.scheduledAtUtc.isAfter(now),
    );
    if (decision == ScheduleDecision.canceled) {
      throw StateError('This scheduled message was canceled.');
    }
    if (decision != ScheduleDecision.dispatch) return;
    // Older entries have no pin. Never rebind while a save is in flight.
    final binding =
        entry.recipientBinding ??
        _scheduleBinding(entry.conversationKind, entry.conversationId);
    final sending = entry.copyWith(
      state: ScheduledMessageState.sending,
      recipientBinding: binding,
    );
    final turn = _scheduledDispatches[id] = Object();
    bool owns() =>
        identical(owner, appModeOwner) &&
        identical(turn, _scheduledDispatches[id]);
    bool current() => owns() && identical(_scheduledEntry(id), sending);
    var started = false;
    void checkDestination() {
      if (!current() || !conestActive) {
        throw StateError('Scheduled delivery is inactive.');
      }
      if (binding == null ||
          _scheduleBinding(
                entry.conversationKind,
                entry.conversationId,
                expected: binding,
              ) !=
              binding) {
        if (entry.conversationKind == ConversationKind.direct.name &&
            !isSavedMessages(entry.conversationId) &&
            contactByDeviceId(entry.conversationId) == null) {
          throw StateError('Contact is no longer available.');
        }
        throw StateError('The scheduled message destination changed.');
      }
    }

    _snapshot = _snapshot.copyWith(
      scheduledMessages: [...source]..[index] = sending,
    );
    try {
      await _saveSnapshotSilently(notify: false);
      checkDestination();
      var dispatchedMessageId = entry.id;
      if (entry.conversationKind == ConversationKind.group.name) {
        if (entry.attachmentPath != null) {
          final file = await _scheduledSource(entry);
          final path = file.path;
          checkDestination();
          // Older members reject captioned manifests. Deliver the scheduled
          // text as a follow-up message instead of failing the whole item.
          final captionSupported = _groupSupportsFeatureForAllOtherMembers(
            _requireGroup(entry.conversationId),
            ApplicationCapability.groupFileCaptionsV2,
          );
          started = true;
          dispatchedMessageId = await publishGroupFile(
            groupId: entry.conversationId,
            path: path,
            fileName: entry.attachmentFileName ?? 'attachment',
            mimeType: entry.attachmentMimeType ?? 'application/octet-stream',
            caption: captionSupported ? entry.body : '',
            scheduledOperationId: entry.id,
            keepMetadata: entry.attachmentPrivacyPrepared,
            randomizeFileName: !entry.attachmentPrivacyPrepared,
          );
          if (!captionSupported && entry.body.isNotEmpty) {
            checkDestination();
            started = true;
            await sendGroupMessage(
              groupId: entry.conversationId,
              body: entry.body,
            );
          }
        } else {
          started = true;
          await sendGroupMessage(
            groupId: entry.conversationId,
            body: entry.body,
            outgoingMessageId: entry.id,
          );
        }
      } else {
        // Saved messages are this device's own chat, not a contact.
        final contact = entry.conversationId == identity?.deviceId
            ? savedMessagesContact
            : _contactByDeviceId(entry.conversationId);
        if (contact == null) {
          throw StateError('Contact is no longer available.');
        }
        if (entry.attachmentPath != null) {
          final file = await _scheduledSource(entry);
          final path = file.path;
          final size = entry.attachmentSizeBytes ?? await file.length();
          checkDestination();
          started = true;
          await sendAttachmentSource(
            contact: contact,
            source: StagedAttachment(
              id: entry.attachmentId ?? entry.id,
              fileName: entry.attachmentFileName ?? 'attachment',
              mimeType: entry.attachmentMimeType ?? 'application/octet-stream',
              sizeBytes: size,
              filePath: path,
            ),
            caption: entry.body,
            outgoingMessageId: entry.id,
            cleanMetadata: !entry.attachmentPrivacyPrepared,
            randomizeFileName: !entry.attachmentPrivacyPrepared,
          );
          if (!current()) return;
          final row = _messageById(entry.conversationId, entry.id);
          final attachmentId = row?.attachment?.id;
          final plan = _scheduledHandoff(
            ScheduledEvidence(entry, identity?.deviceId),
            row,
            attachmentId == null ? null : _transferSessionById(attachmentId),
          );
          if (plan != ScheduledRecovery.committed) {
            throw StateError('The scheduled file could not be queued.');
          }
        } else {
          started = true;
          await sendMessage(
            contact: contact,
            body: entry.body,
            outgoingMessageId: entry.id,
          );
        }
      }
      if (!current()) return;
      final completed = scheduledAction(
        sending.state,
        ScheduleEvent.complete,
        busy: owns(),
      );
      if (completed != ScheduleDecision.sent) return;
      final sent = sending.copyWith(
        state: ScheduledMessageState.sent,
        outgoingMessageId: dispatchedMessageId,
        clearFailureReason: true,
      );
      _replaceScheduled(sending, sent);
      await _saveSnapshotSilently();
      if (owns()) await _deleteScheduledAttachment(sent);
    } catch (error) {
      if (!owns()) return;
      if (!current()) {
        // A completed handoff whose final save failed cannot be safely
        // offered for another send. Preserve its staged copy for recovery.
        if (_scheduledEntry(id)?.state == ScheduledMessageState.sent) rethrow;
        return;
      }
      final failed = scheduledAction(
        sending.state,
        !started && !conestActive ? ScheduleEvent.suspend : ScheduleEvent.fail,
        busy: true,
      );
      final defer = failed == ScheduleDecision.defer;
      if (!defer && failed != ScheduleDecision.block) return;
      _replaceScheduled(
        sending,
        sending.copyWith(
          state: defer
              ? ScheduledMessageState.waiting
              : ScheduledMessageState.blocked,
          failureReason: defer ? null : '$error',
          clearFailureReason: defer,
        ),
      );
      await _saveSnapshotSilently();
    } finally {
      if (identical(turn, _scheduledDispatches[id])) {
        _scheduledDispatches.remove(id);
        if (!onlyIfDue && identical(owner, appModeOwner)) {
          _scheduleScheduledMessagePump();
        }
      }
    }
  }

  void _replaceScheduled(ScheduledMessage before, ScheduledMessage after) {
    final rows = [..._snapshot.scheduledMessages];
    final index = rows.indexOf(before);
    if (index < 0) throw StateError('The scheduled message changed.');
    rows[index] = after;
    _snapshot = _snapshot.copyWith(scheduledMessages: rows);
  }

  /// Legacy and current copies use the same operation-scoped path. A
  /// restored record cannot choose another file under the attachment root.
  Future<File> _scheduledSource(ScheduledMessage entry) async {
    final owner = appModeOwner;
    if (owner == null || !scheduledCopyMatches(entry)) {
      throw StateError('Scheduled attachment path is invalid.');
    }
    final root = await _attachmentRoot();
    final directory = p.join(root.path, 'scheduled');
    final path = p.join(directory, '${entry.id}.bin');
    if (!identical(owner, appModeOwner) ||
        !isContainedPath(root.path, path) ||
        await FileSystemEntity.type(directory, followLinks: false) !=
            FileSystemEntityType.directory ||
        await FileSystemEntity.type(path, followLinks: false) !=
            FileSystemEntityType.file ||
        !identical(owner, appModeOwner)) {
      throw StateError('Scheduled attachment is no longer available.');
    }
    return File(path);
  }

  Future<void> _deleteScheduledAttachment(ScheduledMessage entry) async {
    if (entry.attachmentPath == null) return;
    final owner = appModeOwner;
    bool retired() {
      if (owner == null || !identical(owner, appModeOwner)) return false;
      final live = _scheduledEntry(entry.id);
      if (live == null ||
          live.attachmentPath != entry.attachmentPath ||
          live.createdAt != entry.createdAt ||
          scheduledAction(live.state, ScheduleEvent.cleanup) !=
              ScheduleDecision.cleanup) {
        return false;
      }
      return !_snapshot.scheduledMessages.any(
        (other) =>
            !identical(other, live) &&
            other.attachmentPath == live.attachmentPath,
      );
    }

    if (!retired()) return;
    try {
      final file = await _scheduledSource(entry);
      if (!retired()) return;
      await file.delete();
      final temporary = File('${file.path}.tmp');
      if (retired() &&
          await FileSystemEntity.type(temporary.path, followLinks: false) ==
              FileSystemEntityType.file &&
          retired()) {
        await temporary.delete();
      }
    } on FileSystemException {
      // A concurrent cleanup already retired the operation.
    } on StateError {
      // Missing or unbound copies are left alone.
    }
  }
}
