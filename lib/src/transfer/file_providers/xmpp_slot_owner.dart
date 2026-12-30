import '../../xmpp/xmpp_chat_client.dart';
import '../../xmpp/xmpp_session.dart';
import '../../xmpp/xmpp_xml.dart';

/// One successful upload discovery in an already running account. No
/// credentials, session startup, sign-in or connection ownership here.
final class XmppSlotOwner {
  XmppSlotOwner._(this._client, this._selection)
    : _session = _client.session,
      _generation = _client.readGeneration,
      jid = _client.jid,
      resource = _client.session.resource;

  final XmppChatClient _client;
  final XmppSession _session;
  final int? _generation;
  final ({Object incarnation, String service, int limit}) _selection;
  final String jid;
  final String resource;
  String get service => _selection.service;
  int get limit => _selection.limit;

  /// Only the HTTPS origin discovered independently by this account. A
  /// remote file notice may never redirect the device to an arbitrary host.
  String? get origin {
    if (!isValidDomainJid(service)) return null;
    final uri = Uri.tryParse('https://$service');
    return uri != null &&
            uri.host.isNotEmpty &&
            uri.host == service.toLowerCase() &&
            uri.userInfo.isEmpty &&
            !uri.hasPort &&
            !uri.hasQuery &&
            !uri.hasFragment &&
            uri.path.isEmpty
        ? uri.origin
        : null;
  }

  bool ownedBy(Object owner) => identical(owner, _client) && current;

  /// A server may offer ordinary chat uploads without announcing a limit.
  /// Such a discovery is insufficient to admit a retained provider object.
  static XmppSlotOwner? pin(XmppChatClient client) {
    final selection = client.providerUpload;
    if (selection == null ||
        selection.limit <= 0 ||
        !isValidBareJid(client.jid) ||
        (!isValidDomainJid(selection.service) &&
            !isValidBareJid(selection.service))) {
      return null;
    }
    final owner = XmppSlotOwner._(client, selection);
    return owner.current ? owner : null;
  }

  bool get current {
    final live = _client.providerUpload;
    return live != null &&
        identical(live.incarnation, _selection.incarnation) &&
        live.service == service &&
        live.limit == limit &&
        _generation != null &&
        _generation == _client.readGeneration &&
        identical(_session, _client.session) &&
        _client.connected &&
        _client.jid == jid &&
        _session.resource == resource;
  }

  /// Delegate IQ correlation, traffic and cancellation to the original
  /// chat resource. Never open a second session or send a chat message.
  Future<XmppElement> request(XmppElement iq) {
    if (!current || iq.attr('to') != service) {
      throw StateError('Upload service retired.');
    }
    return _session.request(iq);
  }
}
