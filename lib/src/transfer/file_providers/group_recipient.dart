part of '../../messenger_controller.dart';

/// One signed history event authorizes a local copy. Serving it to a
/// different device requires that device's own current admission as well.
extension _GroupProviderRecipients on MessengerController {
  Future<bool Function()?> _groupProviderAccess(
    GroupHistoryEvent event,
    String? peer,
  ) async {
    final history = _groupHistoryService;
    final session = _groupFileSessions[event.eventId];
    final profile = _contactApprovalGeneration;
    final me = identity;
    if (history == null ||
        session == null ||
        me == null ||
        !identical(session.event, event)) {
      return null;
    }
    bool live() =>
        !_disposed &&
        !_historyClosing &&
        identical(profile, _contactApprovalGeneration) &&
        identical(history, _groupHistoryService) &&
        identical(session, _groupFileSessions[event.eventId]);
    if (!live()) return null;

    final local = await history.authorizeFile(
      event.groupId,
      event.eventId,
      me.deviceId,
    );
    if (local == null ||
        local.event.signatureBase64 != event.signatureBase64 ||
        !live() ||
        !local.current()) {
      return null;
    }
    if (peer == null || peer == me.deviceId) {
      return () => live() && local.current();
    }

    final other = await history.authorizeFile(
      event.groupId,
      event.eventId,
      peer,
    );
    if (other == null || other.event.signatureBase64 != event.signatureBase64) {
      return null;
    }
    return () => live() && local.current() && other.current();
  }

  /// Called synchronously on verified publication, before queueing a receipt.
  /// A departed author need not be reachable for an authorized local copy.
  bool _mayAcknowledgeGroupFile(GroupHistoryEvent event, ContactRecord author) {
    final session = _groupFileSessions[event.eventId];
    final group = _groupById(event.groupId);
    final me = identity;
    return !_disposed &&
        !_historyClosing &&
        me != null &&
        group != null &&
        group.localRemovedAt == null &&
        group.hasActiveMember(me.deviceId) &&
        group.hasActiveMember(event.authorDeviceId) &&
        session != null &&
        identical(session.event, event) &&
        session.download.confirmingRecipient &&
        author.deviceId == event.authorDeviceId &&
        author.accountId == event.authorAccountId &&
        author.signingPublicKeyBase64 == event.signingPublicKeyBase64;
  }
}
