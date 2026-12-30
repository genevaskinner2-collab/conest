import 'dart:io';

import 'package:conest/src/group_accounts.dart';
import 'package:conest/src/group_authority_core.dart';
import 'package:conest/src/models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/group_accounts_fixture.dart';

ContactRecord _peer(TestDevice device, {String? account}) => ContactRecord(
  accountId: account ?? device.accountId,
  deviceId: device.id,
  alias: 'Receiver',
  displayName: 'Receiver',
  bio: '',
  relayCapable: false,
  publicKeyBase64: device.encryptionPublicKey,
  signingPublicKeyBase64: device.signingPublicKey,
  routeHints: const [],
  safetyNumber: 'test',
  trustedAt: fixtureEpoch,
);

void main() {
  test('M29 loads the requested roster recipient policy', () {
    final mode = Platform.environment['CONEST_GROUP_RECIPIENT_NATIVE'];
    if (mode != null) {
      expect(GroupAuthorityCore.isRecipientNative, mode == '1');
    }
    final identity =
        Platform.environment['CONEST_GROUP_RECIPIENT_IDENTITY_NATIVE'];
    if (identity != null) {
      expect(GroupAuthorityCore.isRecipientIdentityNative, identity == '1');
    }
  });

  test('M29 roster recipient masks require every direct grant to match', () {
    for (final current in [true, false]) {
      for (final pin in <bool?>[true, false, null]) {
        for (final live in <bool?>[true, false, null]) {
          expect(
            GroupAuthorityCore.membershipRecipient(
              current: current,
              departed: false,
              pinMatches: pin,
              liveMatches: live,
              parents: 0,
              held: 0,
              matching: 0,
            ),
            current && pin != false && live == true,
          );
        }
        for (final count in [-1, 0, 1, 2, 16, 17]) {
          for (final held in [-1, 0, 1, 2, 3, 0x8001, 0xffff, 0x10000]) {
            for (final matching in [0, 1, 2, 3, 0x8001, 0xffff, 0x10000]) {
              expect(
                GroupAuthorityCore.membershipRecipient(
                  current: current,
                  departed: true,
                  pinMatches: pin,
                  liveMatches: null,
                  parents: count,
                  held: held,
                  matching: matching,
                ),
                pin != false &&
                    count > 0 &&
                    count <= 16 &&
                    held > 0 &&
                    held < 1 << count &&
                    matching == held,
              );
            }
          }
        }
      }
    }
  });

  test(
    'M29 roster recipient pins distinguish old and replaced routes',
    () async {
      final device = await TestDevice.create('device', 'account');
      final other = await TestDevice.create('other', 'other-account');
      final routes = [null, device.iroh, other.iroh];
      final signers = [null, device.signingPublicKey, other.signingPublicKey];
      for (final route in routes) {
        final peer = _peer(device).copyWith(irohEndpointId: route);
        for (final signer in signers) {
          for (final endpoint in routes) {
            for (var changed = 0; changed < 8; changed++) {
              expect(
                GroupAuthorityCore.matchesRecipient(
                  peer,
                  device: changed & 1 == 0 ? device.id : other.id,
                  account: changed & 2 == 0
                      ? device.accountId
                      : other.accountId,
                  encryption: changed & 4 == 0
                      ? device.encryptionPublicKey
                      : other.encryptionPublicKey,
                  signer: signer,
                  endpoint: endpoint,
                ),
                changed == 0 &&
                    signer != other.signingPublicKey &&
                    (route == null || endpoint == null || endpoint == route),
              );
            }
          }
        }
      }
    },
  );

  test('M29 roster recipients see only the exact signed removal', () async {
    final fx = GroupFixture();
    final owner = await TestDevice.create('owner', 'owner-account');
    final member = await TestDevice.create('member', 'first-account');
    final peer = _peer(member);
    final first = await fx.record(
      owner: owner,
      author: owner,
      deviceOnly: [member],
    );
    final removal = await fx.record(
      owner: owner,
      author: owner,
      parents: [first],
      removed: [member.id],
    );
    final later = await fx.record(
      owner: owner,
      author: owner,
      parents: [removal],
      removed: [member.id],
      title: 'After removal',
    );
    final history = fx.history(owner: owner);
    await history.import(first);
    expect(
      history.mayDeliverMembership(first, _peer(owner), departing: false),
      isTrue,
    );
    expect(
      history.mayDeliverMembership(
        first,
        _peer(owner).copyWith(publicKeyBase64: member.encryptionPublicKey),
        departing: false,
      ),
      isFalse,
    );
    expect(history.mayDeliverMembership(first, peer, departing: false), isTrue);
    expect(
      history.mayDeliverMembership(
        first,
        peer.copyWith(irohEndpointId: member.iroh),
        departing: false,
      ),
      isTrue,
    );
    expect(
      history.mayDeliverMembership(
        first,
        peer.copyWith(irohEndpointId: owner.iroh),
        departing: false,
      ),
      isFalse,
    );
    expect(
      history.forNextRecord(removal.group).memberProfileFor(member.id),
      isNull,
    );
    final refreshed = removal.group.copyWith(
      memberProfiles: [
        ...removal.group.memberProfiles,
        member.profile().copyWith(
          signingPublicKeyBase64: owner.signingPublicKey,
        ),
      ],
    );
    expect(
      history
          .forNextRecord(refreshed)
          .memberProfileFor(member.id)
          ?.signingPublicKeyBase64,
      member.signingPublicKey,
    );
    await history.import(removal);
    await history.import(later);
    expect(removal.group.memberProfileFor(member.id), isNull);
    expect(
      history.mayDeliverMembership(first, peer, departing: false),
      isFalse,
    );
    expect(
      history.mayDeliverMembership(removal, peer, departing: true),
      isTrue,
    );
    expect(history.mayDeliverMembership(later, peer, departing: true), isFalse);
    for (final replacement in [
      _peer(member, account: 'second-account'),
      peer.copyWith(publicKeyBase64: owner.encryptionPublicKey),
      peer.copyWith(signingPublicKeyBase64: owner.signingPublicKey),
      peer.copyWith(irohEndpointId: owner.iroh),
    ]) {
      expect(
        history.mayDeliverMembership(removal, replacement, departing: true),
        isFalse,
      );
    }
  });

  for (final pinned in [true, false]) {
    test(
      'M29 roster recipients include unprojected siblings with pinned=$pinned',
      () async {
        final fx = GroupFixture();
        final owner = await TestDevice.create('owner', 'owner-account');
        final account = await TestAccount.create('member');
        final desk = await TestDevice.create('desk', account.id);
        final phone = await TestDevice.create('phone', account.id);
        final peer = _peer(phone);
        final view = DeviceListView(groupId: fx.groupId);
        final history = fx.history(owner: owner, view: view);
        final root = await fx.record(owner: owner, author: owner);
        final initial = await account.list(1, [desk, if (pinned) phone]);
        final admitted = await fx.record(
          owner: owner,
          author: owner,
          parents: [root],
          accounts: [
            AccountSpec(account, initial, [desk]),
          ],
        );
        await history.import(root);
        await history.import(admitted);
        final key = account.keys.publicKeyBase64;
        final live = await account.list(2, [desk, phone]);
        expect(await live.verify(key), isTrue);
        view.offerVerified(live, accountKey: key);
        expect(
          history.mayDeliverMembership(admitted, peer, departing: false),
          isTrue,
        );
        expect(
          history.mayDeliverMembership(
            admitted,
            peer.copyWith(irohEndpointId: desk.iroh),
            departing: false,
          ),
          isFalse,
        );
        final removal = await fx.record(
          owner: owner,
          author: owner,
          parents: [admitted],
          removed: [desk.id, phone.id],
        );
        await history.import(removal);
        expect(
          history.mayDeliverMembership(removal, peer, departing: true),
          isTrue,
        );
        final revoked = await account.list(3, [desk], revoked: [phone.id]);
        expect(await revoked.verify(key), isTrue);
        view.offerVerified(revoked, accountKey: key);
        expect(
          history.mayDeliverMembership(removal, peer, departing: true),
          isFalse,
        );
      },
    );
  }
}
