part of 'messenger_controller.dart';

extension _ConversationPreview on MessengerController {
  bool _previewActive(Object owner) =>
      !_disposed &&
      _contactApprovalResets == 0 &&
      identical(owner, _previewOwner);

  void _retireLinkPreviews() {
    _previewOwner = Object();
    _previewEpoch = Object();
    final pending = _linkPreviewsOpening;
    _linkPreviewsOpening = null;
    _linkPreviews?.dispose();
    _linkPreviews = null;
    // An opening captured the previous drain before it began. Retiring
    // twice without an intervening opening keeps that same drain alive.
    if (pending != null) {
      _previewDrain = pending.then((cache) async {
        cache?.dispose();
        await cache?.settled;
      });
    }
  }

  Future<void> _setPreviewMode(String mode) async {
    if (!MessengerController.linkPreviewModes.contains(mode)) return;
    final owner = _previewOwner;
    if (!_previewActive(owner)) return;
    if (mode != linkPreviewMode || mode == 'off') {
      _previewEpoch = Object();
      _linkPreviews?.cancelRequests();
    }
    _snapshot = _snapshot.copyWith(linkPreviewMode: mode);
    if (mode == 'off') {
      // An encrypted cache can still be on disk before the first fetch
      // since launch. Clearing also fences a load already in progress.
      final previews = _linkPreviews ?? await _openLinkPreviews();
      if (!_previewActive(owner)) return;
      await previews?.clear();
    }
    if (_previewActive(owner)) await _saveSnapshotSilently(notify: true);
  }

  Future<void> _setPreviewTor(bool value) async {
    if (!_previewActive(_previewOwner)) return;
    if (value != linkPreviewsThroughTor) {
      _previewEpoch = Object();
      _linkPreviews?.cancelRequests();
    }
    _snapshot = _snapshot.copyWith(linkPreviewsWithoutTor: !value);
    await _saveSnapshotSilently(notify: true);
  }

  Future<LinkPreview?> _previewToSend(LinkPreview? preview, String body) =>
      _messagePreview(preview, body, sending: true);
  Future<LinkPreview?> _receivedPreview(LinkPreview? preview, String body) =>
      _messagePreview(preview, body, sending: false);

  /// Local fetches can redirect. The wire always identifies the first
  /// link as it appears in the message, and the receiver checks it again.
  Future<LinkPreview?> _messagePreview(
    LinkPreview? preview,
    String body, {
    required bool sending,
  }) async {
    if (preview == null ||
        !linkPreviewsEnabled ||
        sending && !linkPreviewsAttached) {
      return null;
    }
    final owner = _previewOwner;
    final epoch = _previewEpoch;
    final link = MessengerController._firstWebLink(body);
    final image = preview.image;
    final action = attachedPreview(
      current: _previewActive(owner),
      enabled: linkPreviewsEnabled,
      sending: sending,
      attach: linkPreviewsAttached,
      link: link != null,
      same: link == preview.url,
      imageBytes: image?.length,
    );
    if (action == AttachedPreview.omit || link == null) return null;
    Uint8List? thumbnail;
    if (action == AttachedPreview.thumbnail && image != null) {
      try {
        thumbnail = await makeLinkPreviewThumbnail(
          image,
          edge: 160,
          maxBytes: MessengerController.attachedPreviewImageBytes,
        );
      } catch (_) {
        // A bad picture need not suppress the message or its description.
      }
    }
    if (!_previewActive(owner) ||
        !identical(epoch, _previewEpoch) ||
        !linkPreviewsEnabled ||
        (sending && !linkPreviewsAttached)) {
      return null;
    }
    final result = LinkPreview(
      url: link,
      fetchedAt: preview.fetchedAt,
      title: preview.title,
      description: preview.description,
      siteName: preview.siteName,
      image: thumbnail,
    );
    return result.isEmpty ? null : result;
  }

  Future<LinkPreviews?> _openLinkPreviews() {
    final owner = _previewOwner;
    final drain = _previewDrain;
    return _linkPreviewsOpening ??= () async {
      if (drain != null) await drain;
      if (!_previewActive(owner)) return null;
      final fetcher = _linkPreviewFetcher ?? LinkPreviewFetcher();
      void report(String service) {
        if (_previewActive(owner) && linkPreviewsEnabled) {
          unawaited(noteLinkFixerFailed(service));
        }
      }

      LinkPreviews cache;
      try {
        final store = await _vaultStore.linkPreviewStore();
        if (!_previewActive(owner)) return null;
        cache = LinkPreviews(
          fetcher: fetcher,
          file: store.file,
          key: store.key,
          now: _now,
          onServiceFailed: report,
        );
      } catch (_) {
        if (!_previewActive(owner)) return null;
        cache = LinkPreviews(
          fetcher: fetcher,
          now: _now,
          onServiceFailed: report,
        );
      }
      if (linkPreviewsEnabled) await cache.load();
      if (!_previewActive(owner)) {
        cache.dispose();
        return null;
      }
      return _linkPreviews = cache;
    }();
  }

  bool get _previewViaTor =>
      linkPreviewsThroughTor &&
      torCarrierConfig != null &&
      !isCarrierPaused(TransportKind.tor);

  Future<LinkPreview?> _loadPreview(Uri url) async {
    final owner = _previewOwner;
    final epoch = _previewEpoch;
    final tor = _previewViaTor;
    final channel = tor ? _torChannel : null;
    bool current() =>
        _previewActive(owner) &&
        identical(epoch, _previewEpoch) &&
        linkPreviewsEnabled &&
        tor == _previewViaTor &&
        (!tor || identical(channel, _torChannel));
    if (!current()) return null;
    final cache = await _openLinkPreviews();
    if (cache == null || !current()) return null;
    final address = _previewAddress(url);
    final hit = cache.cached(address);
    if (hit != null) return hit;
    TorWebProxy? route;
    if (tor) {
      try {
        route = await channel?.webProxy();
      } catch (_) {
        return null;
      }
      // A configured but unavailable Tor route never falls back to direct.
      if (route == null || !current()) return null;
    }
    bool usable() =>
        current() && (!tor || channel?.state == TorCarrierState.connected);
    if (!usable()) return null;
    final preview = await cache.preview(
      address,
      route: (viaTor: route, current: usable),
      fixers: LinkFilters.current?.embedFixers,
      failedServices: linkPolicy.failedServices,
      maxImage: _networkCostClass == NetworkCostClass.metered
          ? 512 * 1024
          : LinkPreviewFetcher.maxImageBytes,
    );
    return usable() ? preview : null;
  }
}
