import 'dart:io';

import 'package:conest/src/content_routing.dart';
import 'package:conest/src/transport_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('network switches and content limits precede transport preference', () {
    final mode = Platform.environment['CONEST_TRANSPORT_PLAN_NATIVE'];
    if (mode != null) expect(TransportPlan.isNative, mode == '1');
    const order = [
      TransportPolicy.disabled,
      TransportPolicy.askBeforeUse,
      TransportPolicy.preferred,
      TransportPolicy.automatic,
    ];
    for (final global in order) {
      for (final peer in order) {
        final expected = order.firstWhere((p) => p == global || p == peer);
        expect(TransportPlan.combine(global, peer), expected);
        for (var switches = 0; switches < 16; switches++) {
          final routes = ContentRoutes.forContent(ContentClass.fileMedium);
          final policies = routes.resolve(
            device: {for (final k in TransportKind.values) k: global},
            contact: {for (final k in TransportKind.values) k: peer},
            deviceLan: switches & 1 != 0,
            contactLan: switches & 2 != 0,
            deviceOnline: switches & 4 != 0,
            contactOnline: switches & 8 != 0,
          );
          for (final kind in TransportKind.values) {
            final enabled =
                kind.carriesBulk &&
                (kind != TransportKind.lan || switches & 3 == 3) &&
                (!kind.isOnline || switches & 12 == 12);
            expect(
              policies[kind],
              enabled ? expected : TransportPolicy.disabled,
            );
          }
        }
      }
    }
  });

  test(
    'batch and single-route checks honor every layer without retaining profile state',
    () {
      final mode = Platform.environment['CONEST_CONTENT_ROUTES_NATIVE'];
      if (mode != null) expect(ContentRoutes.isNative, mode == '1');
      final kinds = TransportKind.values;
      for (final content in ContentClass.values) {
        for (var layers = 0; layers < 8; layers++) {
          ContentRefusals layer(int flag) => ContentRefusals({
            for (final kind in kinds)
              if (layers & flag != 0 && kind.index % (flag + 1) != 0)
                kind: {content},
          });
          final device = layer(1);
          final contact = layer(2);
          final peer = layer(4);
          final batch = ContentRoutes.forContent(
            content,
            device: device,
            contact: contact,
            peer: peer,
          );
          for (final kind in kinds) {
            final refused =
                device.refuses(kind, content) ||
                contact.refuses(kind, content) ||
                peer.refuses(kind, content);
            final allowed = switch (content) {
              ContentClass.control || ContentClass.receipt => true,
              ContentClass.fileSmall ||
              ContentClass.fileMedium => kind.carriesBulk && !refused,
              ContentClass.fileLarge =>
                !refused &&
                    (kind == TransportKind.lan || kind == TransportKind.iroh),
              _ => !refused,
            };
            expect(batch.allows(kind), allowed);
            expect(
              contentAllowed(
                kind,
                content,
                device: device,
                contact: contact,
                peer: peer,
              ),
              allowed,
            );
          }
        }
      }
      final entries = <TransportKind, Set<ContentClass>>{};
      final profile = ContentRefusals(entries);
      ContentRoutes read() =>
          ContentRoutes.forContent(ContentClass.text, device: profile);
      expect(read().allows(TransportKind.lan), isTrue);
      entries[TransportKind.lan] = {ContentClass.text};
      expect(read().allows(TransportKind.lan), isFalse);
      entries.clear();
      expect(read().allows(TransportKind.lan), isTrue);
    },
  );

  test('the built-in table is what each transport carries today', () {
    for (final kind in TransportKind.values) {
      for (final content in ContentClass.values) {
        final expected = switch (content) {
          ContentClass.fileSmall || ContentClass.fileMedium => kind.carriesBulk,
          ContentClass.fileLarge =>
            kind == TransportKind.lan || kind == TransportKind.iroh,
          _ => true,
        };
        expect(
          contentAllowed(kind, content),
          expected,
          reason: '${kind.name} ${content.name}',
        );
      }
    }
  });

  test('envelope kinds and file sizes map to their classes', () {
    expect(contentClassOfEnvelope('direct_message'), ContentClass.text);
    expect(contentClassOfEnvelope('group_message'), ContentClass.text);
    expect(contentClassOfEnvelope('ack'), ContentClass.receipt);
    expect(contentClassOfEnvelope('account_sync'), ContentClass.ownSync);
    expect(contentClassOfEnvelope('group_history'), ContentClass.history);
    expect(
      contentClassOfEnvelope('voice_call_signal'),
      ContentClass.callSignal,
    );
    expect(contentClassOfEnvelope('attachment_offer'), ContentClass.control);
    expect(contentClassOfEnvelope('route_update'), ContentClass.control);
    expect(contentClassOfEnvelope('attachment_chunk'), ContentClass.fileMedium);
    expect(
      contentClassOfEnvelope('attachment_chunk', fileSizeBytes: 1000),
      ContentClass.fileSmall,
    );
    expect(
      contentClassOfEnvelope('group_file_part', fileSizeBytes: smallFileBytes),
      ContentClass.fileSmall,
    );
    expect(
      contentClassOfEnvelope(
        'attachment_chunk_request',
        fileSizeBytes: smallFileBytes + 1,
      ),
      ContentClass.fileMedium,
    );
    expect(
      contentClassOfEnvelope('attachment_chunk', fileSizeBytes: largeFileBytes),
      ContentClass.fileMedium,
    );
    expect(
      contentClassOfEnvelope(
        'attachment_chunk',
        fileSizeBytes: largeFileBytes + 1,
      ),
      ContentClass.fileLarge,
    );
  });

  test('every layer only narrows, and control and receipts always pass', () {
    final noFilesOverRelay = ContentRefusals.none.withRefused(
      TransportKind.conestRelay,
      ContentClass.fileSmall,
      true,
    );
    for (final (device, contact, peer) in [
      (noFilesOverRelay, ContentRefusals.none, ContentRefusals.none),
      (ContentRefusals.none, noFilesOverRelay, ContentRefusals.none),
      (ContentRefusals.none, ContentRefusals.none, noFilesOverRelay),
    ]) {
      bool allowed(TransportKind kind, ContentClass content) => contentAllowed(
        kind,
        content,
        device: device,
        contact: contact,
        peer: peer,
      );
      expect(allowed(TransportKind.conestRelay, ContentClass.fileSmall), false);
      expect(allowed(TransportKind.conestRelay, ContentClass.fileMedium), true);
      expect(allowed(TransportKind.iroh, ContentClass.fileSmall), true);
      // A refusal never widens what a transport carries.
      expect(allowed(TransportKind.nostr, ContentClass.fileSmall), false);
    }

    var everything = ContentRefusals.none;
    for (final content in ContentClass.values) {
      everything = everything.withRefused(TransportKind.nostr, content, true);
    }
    expect(
      contentAllowed(
        TransportKind.nostr,
        ContentClass.control,
        device: everything,
      ),
      true,
    );
    expect(
      contentAllowed(
        TransportKind.nostr,
        ContentClass.receipt,
        device: everything,
      ),
      true,
    );
    expect(
      contentAllowed(
        TransportKind.nostr,
        ContentClass.text,
        device: everything,
      ),
      false,
    );
  });

  test('refusals round-trip, skip unknown names, and union', () {
    final refusals = ContentRefusals.none
        .withRefused(TransportKind.nostr, ContentClass.history, true)
        .withRefused(TransportKind.tor, ContentClass.fileMedium, true);
    expect(ContentRefusals.fromJson(refusals.toJson()), refusals);
    final fromNewer = ContentRefusals.fromJson({
      'nostr': ['history', 'hologram'],
      'pigeon': ['text'],
      'tor': 'not a list',
    });
    expect(fromNewer.toJson(), {
      'nostr': ['history'],
    });
    expect(ContentRefusals.fromJson(null), ContentRefusals.none);
    expect(ContentRefusals.fromJson('x'), ContentRefusals.none);

    final both = refusals.union(
      ContentRefusals.none.withRefused(
        TransportKind.nostr,
        ContentClass.ownSync,
        true,
      ),
    );
    expect(both.refuses(TransportKind.nostr, ContentClass.history), true);
    expect(both.refuses(TransportKind.nostr, ContentClass.ownSync), true);
    expect(both.refuses(TransportKind.tor, ContentClass.fileMedium), true);

    // Allowing again leaves nothing behind.
    final back = refusals
        .withRefused(TransportKind.nostr, ContentClass.history, false)
        .withRefused(TransportKind.tor, ContentClass.fileMedium, false);
    expect(back.isEmpty, true);
    expect(back.toJson(), isEmpty);
  });

  test('presets leave LAN alone and are recognised again', () {
    for (final preset in ContentRoutingPreset.values) {
      expect(ContentRoutingPreset.of(preset.refusals), preset);
      for (final content in ContentClass.values) {
        expect(preset.refusals.refuses(TransportKind.lan, content), false);
      }
    }
    final small = ContentRoutingPreset.messagesAndSmallFiles.refusals;
    expect(small.refuses(TransportKind.iroh, ContentClass.fileSmall), false);
    expect(small.refuses(TransportKind.iroh, ContentClass.fileMedium), true);
    final messages = ContentRoutingPreset.messagesOnly.refusals;
    expect(messages.refuses(TransportKind.iroh, ContentClass.fileSmall), true);
    expect(messages.refuses(TransportKind.iroh, ContentClass.text), false);
    expect(
      ContentRoutingPreset.of(
        ContentRefusals.none.withRefused(
          TransportKind.nostr,
          ContentClass.history,
          true,
        ),
      ),
      isNull,
    );
  });
}
