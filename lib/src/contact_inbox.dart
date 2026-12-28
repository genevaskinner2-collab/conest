import 'contact_core.dart';
import 'models.dart' show HeldEnvelope;

/// Keep the first transport and receipt time on duplicate deliveries. An
/// approved entry is the only replayable copy after its lease was released.
/// Return null if no pending entry can safely make room for this delivery.
List<HeldEnvelope>? admitPendingEnvelope(
  List<HeldEnvelope> held,
  HeldEnvelope incoming,
) {
  final cutoff = incoming.receivedAt.subtract(const Duration(days: 7));
  final entries = <HeldEnvelope>[];
  var sender = 0;
  var pending = 0;
  var own = 0;
  int? oldest;
  int? oldestOwn;
  for (final entry in held) {
    if (!entry.receivedAt.isAfter(cutoff)) continue;
    final same = entry.senderDeviceId == incoming.senderDeviceId;
    final approved = entry.peerKey.startsWith('approved:');
    if (same && entry.envelopeJson == incoming.envelopeJson) {
      if (entry.peerKey == incoming.peerKey || approved) return held;
      continue;
    }
    if (same) sender++;
    if (!approved) {
      oldest ??= entries.length;
      pending++;
      if (same) {
        oldestOwn ??= entries.length;
        own++;
      }
    }
    entries.add(entry);
  }
  switch (ContactCore.inboxSpace(entries.length, sender, pending, own)) {
    case InboxSpace.append:
      break;
    case InboxSpace.replaceSender:
      entries.removeAt(oldestOwn!);
    case InboxSpace.replacePending:
      entries.removeAt(oldest!);
    case InboxSpace.defer:
      return null;
  }
  return entries..add(incoming);
}
