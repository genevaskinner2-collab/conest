part of '../../messenger_controller.dart';

/// Candidate metadata stays on the device. Only an explicit selection
/// opens a cached file for verification against the Conest file offer.
final class MatrixCopyChoice {
  MatrixCopyChoice._(this._review, this._media, this.room, this.name);

  final MatrixCopyReview _review;
  final MatrixRoomMedia _media;
  final String room;
  final String name;

  bool get available => _review.pending && _media.current;
}

final class MatrixCopyReview {
  MatrixCopyReview._(this.controller, this._state, this.client)
    : _profile = controller._contactApprovalGeneration,
      _login = client.sessionIncarnation;

  final MessengerController controller;
  final _InboundAttachmentState _state;
  final MatrixClientService client;
  final Object _profile;
  final Object? _login;
  bool _closed = false;
  bool _checking = false;
  bool _submitted = false;
  void Function()? _revoke;

  String get attachmentName => _state.descriptor.fileName;
  String get account => client.userId ?? '';
  String get _id => _state.descriptor.id;

  bool get current =>
      !controller._disposed &&
      identical(_profile, controller._contactApprovalGeneration) &&
      identical(client, controller._matrixClient) &&
      _login != null &&
      identical(_login, client.sessionIncarnation) &&
      !client.personalMatrixAccount &&
      controller.conestActive;

  bool get pending =>
      !_closed &&
      !_submitted &&
      current &&
      identical(controller._inboundAttachments[_id], _state) &&
      controller.canReviewMatrixCopy(_id);

  /// Enumerate loaded rooms in the existing UI order. Never request events
  /// from the homeserver. Positions are stable across appends and prepends.
  Stream<MatrixCopyChoice> choices() async* {
    if (!pending) return;
    final rooms = client.orderedRooms;
    var left = 64;
    var scanned = 0;
    var roomsLeft = 64;
    final slice = Stopwatch()..start();
    for (final room in rooms) {
      if (--roomsLeft < 0) return;
      if (slice.elapsedMicroseconds >= 2000) {
        await Future<void>.delayed(Duration.zero);
        slice.reset();
        if (!pending) return;
      }
      final timeline = client.loadedTimeline(room.roomId);
      if (room.invited || timeline == null) continue;
      final incarnation = client.roomIncarnation(room.roomId);
      final first = timeline.oldestPosition;
      for (var i = timeline.newestPosition; i >= first; i--) {
        if (++scanned > 4096) return;
        if (slice.elapsedMicroseconds >= 2000) {
          await Future<void>.delayed(Duration.zero);
          slice.reset();
        }
        if (_closed || _submitted || _checking) return;
        if (!identical(incarnation, client.roomIncarnation(room.roomId)) ||
            !identical(timeline, client.loadedTimeline(room.roomId)) ||
            i > timeline.newestPosition ||
            i < timeline.oldestPosition) {
          break;
        }
        final row = timeline.atPosition(i);
        if (row.kind != MatrixItemKind.file ||
            row.media == null ||
            (row.sizeBytes != null &&
                row.sizeBytes != _state.descriptor.sizeBytes)) {
          continue;
        }
        if (!pending) return;
        final media = MatrixRoomMedia(client, room.roomId, row);
        try {
          final file = await media.cachedOnly();
          if (file == null || !media.current || !pending) continue;
          if (await file.length() != _state.descriptor.sizeBytes) continue;
        } on FileSystemException {
          continue;
        } on StateError {
          continue;
        }
        if (!pending || !media.current) continue;
        yield MatrixCopyChoice._(this, media, room.name, row.body);
        if (--left == 0) return;
      }
    }
  }

  void _withdraw() {
    final revoke = _revoke;
    if (revoke == null) return;
    _revoke = null;
    _submitted = false;
    revoke();
  }

  /// Release the selected reader even if a storage check is still pending.
  /// Once admitted, the regular transfer controls own pause and cancellation.
  void close() {
    if (_closed || (_submitted && _state.accepted)) return;
    _closed = true;
    _withdraw();
  }

  Future<bool> download(MatrixCopyChoice choice) async {
    if (_checking || !identical(this, choice._review) || !choice.available) {
      return false;
    }
    _checking = true;
    final media = choice._media;
    bool consent() => !_closed && current && media.current;
    try {
      _revoke = await controller.offerCachedMatrixFile(
        senderDeviceId: _state.peerDeviceId,
        messageId: _state.messageId,
        media: media,
        consent: consent,
      );
      if (_revoke == null ||
          !consent() ||
          !identical(_state, controller._inboundAttachments[_id]) ||
          !_state.awaitingAcceptance ||
          controller.attachmentAcceptanceInProgress(_id)) {
        return false;
      }
      _submitted = true;
      await controller._approveIncomingFile(
        _id,
        ignoreStorageReserve: false,
        reviewCurrent: consent,
      );
      if (!_state.accepted || _state.awaitingAcceptance || !current) {
        return false;
      }
      _revoke = null;
      return true;
    } on Exception {
      return false;
    } on StateError {
      return false;
    } finally {
      _withdraw();
      _checking = false;
    }
  }
}

extension LocalMatrixDownloads on MessengerController {
  bool canReviewMatrixCopy(String attachmentId) {
    final state = _inboundAttachments[attachmentId];
    final client = _matrixClient;
    return state != null &&
        !_disposed &&
        conestActive &&
        state.awaitingAcceptance &&
        !state.paused &&
        !attachmentAcceptanceInProgress(attachmentId) &&
        client != null &&
        client.sessionIncarnation != null &&
        !client.personalMatrixAccount &&
        canReuseCachedMatrixFile(
          senderDeviceId: state.peerDeviceId,
          messageId: state.messageId,
        );
  }

  MatrixCopyReview? reviewMatrixCopy(String attachmentId) =>
      canReviewMatrixCopy(attachmentId)
      ? MatrixCopyReview._(
          this,
          _inboundAttachments[attachmentId]!,
          _matrixClient!,
        )
      : null;
}
