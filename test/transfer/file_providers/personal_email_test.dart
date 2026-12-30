import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:conest/src/email/copy_message.dart';
import 'package:conest/src/email_carrier.dart';
import 'package:conest/src/transfer/file_providers/email_object_io.dart';
import 'package:conest/src/transfer/file_providers/provider.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/fake_mail_server.dart';

void main() {
  const from = 'alice@personal.test';
  const to = 'bob@personal.test';
  late FakeMailServer server;
  late EmailCarrierChannel alice;
  late EmailCarrierChannel bob;
  late List<Uint8List> frames;
  late ProviderDescriptor descriptor;
  late bool allowed;
  late Uint8List sealed;

  EmailCarrierChannel channel(String name, {bool chatmail = false}) {
    final ready = EmailCarrierConfig(
      mail: name,
      password: 'synthetic',
      imapHost: 'personal.test',
      smtpHost: 'personal.test',
      imapPort: 993,
      smtpPort: 465,
      mailboxKey: EmailCarrierConfig.newMailboxKey(),
      chatmail: chatmail,
    );
    return EmailCarrierChannel(
      config: ready,
      connector: server.connect,
      onFrame: (_, frame) => frames.add(frame),
      onOtherMail: (_) async => fail('ordinary inbox consumed the file'),
      sendSpacing: Duration.zero,
    )..start();
  }

  Future<void> waitUntil(bool Function() ready) async {
    final watch = Stopwatch()..start();
    while (!ready() && watch.elapsed < const Duration(seconds: 5)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(ready(), isTrue);
  }

  void prepare(int length) {
    sealed = Uint8List(length)..last = 123;
    descriptor = ProviderDescriptor(
      providerId: 'email',
      transferId: 'private-transfer',
      objectId: MailCopyMessage.newObject(),
      recipientId: 'recipient-device',
      length: length,
      digest: sha256.convert(sealed).toString(),
      expiresAtMs: DateTime.now()
          .add(const Duration(minutes: 5))
          .millisecondsSinceEpoch,
    );
  }

  setUp(() async {
    server = await FakeMailServer.start(
      requireEncryption: false,
      preprovisionedOnly: true,
    );
    server.passwords.addAll({from: 'synthetic', to: 'synthetic'});
    frames = [];
    allowed = true;
    prepare(17);
    alice = channel(from);
    bob = channel(to);
    await waitUntil(
      () =>
          alice.personalMailSelection != null &&
          bob.personalMailSelection != null,
    );
  });

  tearDown(() async {
    await alice.stop();
    await bob.stop();
    await server.close();
  });

  PersonalMailObject bind(bool outbound) => PersonalMailObject.bind(
    channel: outbound ? alice : bob,
    otherMailbox: outbound ? to : from,
    descriptor: descriptor,
    outbound: outbound,
    allowed: () => allowed,
  )!;

  Future<void> send() async {
    final owner = bind(true);
    final cancel = Completer<void>();
    final bytes = await owner.encode(sealed, cancel.future);
    final frozen = Uint8List.fromList(bytes).asUnmodifiableView();
    await owner.submit(frozen, cancel.future, authorize: () => allowed);
  }

  EmailObjectIo read() =>
      EmailObjectIo(sealed.length, descriptor.digest, () => allowed);

  test(
    'personal SMTP copy stays out of normal inbox delivery and uses one read-only UID',
    () async {
      prepare(128 * 1024 + 16);
      await send();
      final copy = server.mailboxes[to]!.single;
      final wire = latin1.decode(copy.raw);
      expect(wire, contains('<${descriptor.objectId}@personal.test>'));
      for (final secret in [
        descriptor.recipientId,
        descriptor.transferId,
        descriptor.digest,
        'multipart/encrypted',
      ]) {
        expect(wire, isNot(contains(secret)));
      }
      await alice.sendFrame(bob.localAddress!, Uint8List.fromList([7, 11]));
      await waitUntil(
        () => frames.isNotEmpty && server.mailboxes[to]!.length == 1,
      );
      expect(frames.single, [7, 11]);
      expect(server.readOnlySelections, 0);
      expect(server.fetched, isNot(contains(copy.uid)));
      expect(await read().fetch(bind(false), descriptor: descriptor), sealed);
      expect(server.readOnlySelections, 1);
      expect(server.objectSearches, 1);
      expect(server.headersPeeked, [copy.uid]);
      expect(server.fetched.where((uid) => uid == copy.uid), [copy.uid]);
      expect(server.mailboxes[to]!.single, same(copy));
      expect(copy.deleted, isFalse);
    },
  );

  test(
    'revocation after SMTP DATA but before sending the body is final',
    () async {
      server.beforeDataReply = () => allowed = false;
      await expectLater(send(), throwsStateError);
      expect(allowed, isFalse);
      expect(server.mailboxes[to], isEmpty);
    },
  );

  test(
    'account replacement with the same address invalidates a prepared sender',
    () async {
      final old = bind(true);
      final cancel = Completer<void>();
      final encoded = await old.encode(sealed, cancel.future);
      await alice.stop();
      alice.start();
      await waitUntil(() => alice.personalMailSelection != null);
      expect(old.permits(descriptor), isFalse);
      await expectLater(
        old.submit(encoded, cancel.future, authorize: () => true),
        throwsStateError,
      );
      expect(server.mailboxes[to], isEmpty);
    },
  );

  test('chatmail cannot bind a personal mailbox copy', () async {
    await bob.stop();
    bob = channel(to, chatmail: true);
    await waitUntil(() => bob.state == EmailCarrierState.connected);
    expect(bob.personalMailSelection, isNull);
    expect(
      PersonalMailObject.bind(
        channel: bob,
        otherMailbox: from,
        descriptor: descriptor,
        outbound: false,
        allowed: () => true,
      ),
      isNull,
    );
  });

  for (final failure in [
    'validity',
    'duplicate',
    'size',
    'sender',
    'recipient',
    'type',
    'content',
  ]) {
    test(
      'personal PEEK refuses wrong $failure without inbox mutation',
      () async {
        await send();
        final copy = server.mailboxes[to]!.single;
        void change(String old, String current) {
          expect(old.length, current.length);
          final index = latin1.decode(copy.raw).indexOf(old);
          expect(index, greaterThanOrEqualTo(0));
          copy.raw.setAll(index, ascii.encode(current));
        }

        switch (failure) {
          case 'validity':
            server.readOnlyValidity++;
          case 'duplicate':
            server.deliver(to, latin1.decode(copy.raw));
          case 'size':
            server.reportedSizes[copy.uid] = 10000000;
          case 'sender':
            change(from, 'carol@personal.test');
          case 'recipient':
            change(to, 'eve@personal.test');
          case 'type':
            change('octet-stream', 'another-type');
          case 'content':
            final index = latin1.decode(copy.raw).indexOf('\r\n\r\n') + 4;
            copy.raw[index] = 'B'.codeUnitAt(0);
        }
        expect(await read().fetch(bind(false), descriptor: descriptor), isNull);
        expect(server.fetched, failure == 'content' ? [copy.uid] : isEmpty);
        expect(server.mailboxes[to], contains(copy));
        expect(copy.deleted, isFalse);
      },
    );
  }

  test(
    'cancelled IMAP does not occupy the carrier or a later selection',
    () async {
      await send();
      final hold = Completer<void>();
      final started = Completer<void>();
      server.beforeBodyFetch = (_) {
        if (!started.isCompleted) started.complete();
        return hold.future;
      };
      final operation = read();
      final pending = operation.fetch(bind(false), descriptor: descriptor);
      try {
        await started.future.timeout(const Duration(seconds: 3));
        operation.cancel();
        expect(await pending.timeout(const Duration(seconds: 1)), isNull);
        expect(bob.state, EmailCarrierState.connected);
        server.beforeBodyFetch = null;
        expect(await read().fetch(bind(false), descriptor: descriptor), sealed);
      } finally {
        hold.complete();
      }
      expect(server.mailboxes[to]!.single.deleted, isFalse);
    },
  );
}
