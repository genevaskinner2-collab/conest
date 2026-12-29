import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:io';
import 'dart:typed_data';

import 'package:conest/src/email/carrier_mail.dart';
import 'package:conest/src/email/delta_content.dart';
import 'package:conest/src/email/mail_socket.dart';
import 'package:conest/src/email/smtp.dart';
import 'package:conest/src/email_carrier.dart';
import 'package:conest/src/limits/network_limiter.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_mail_server.dart';

void main() {
  late FakeMailServer server;
  final channels = <EmailCarrierChannel>[];

  setUp(() async {
    server = await FakeMailServer.start();
    channels.clear();
  });
  tearDown(() async {
    for (final channel in channels) {
      await channel.stop();
    }
    await server.close();
  });

  EmailCarrierConfig account(String name) => EmailCarrierConfig(
    mail: '$name@chat.test',
    password: 'pw-$name',
    imapHost: 'chat.test',
    imapPort: 993,
    smtpHost: 'chat.test',
    smtpPort: 465,
    mailboxKey: EmailCarrierConfig.newMailboxKey(),
  );

  EmailCarrierChannel channel(
    EmailCarrierConfig config,
    List<(String, Uint8List)> received, {
    void Function(int, int)? onCursor,
  }) {
    final result = EmailCarrierChannel(
      config: config,
      connector: server.connect,
      onFrame: (sender, frame) => received.add((sender, frame)),
      onCursor: onCursor,
      pollInterval: const Duration(milliseconds: 200),
    );
    channels.add(result);
    return result;
  }

  test('retired Delta operation cannot cross the send limiter', () async {
    final alice = channel(account('alice'), [])..start();
    var current = true;
    final recipient = account('bob').mail;
    final pending = alice.sendMail(
      [recipient],
      'old request',
      current: () => current,
    );
    current = false;
    await expectLater(pending, throwsStateError);
    expect(server.mailboxes[recipient] ?? [], isEmpty);
  });

  Future<void> until(bool Function() condition) async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) fail('timed out');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  final frame = Uint8List.fromList(List<int>.generate(5000, (i) => i % 11));

  test(
    'a mail waits for its turn as long as the budget says, not 30 s',
    () async {
      // The account's budget lets a send wait 45 s; a turn 40 s away is
      // queued, not turned away.
      final limiter = NetworkLimiter(
        const LimiterBudget(
          name: 'slow',
          gap: Duration(seconds: 40),
          burst: 1,
          maxWait: Duration(seconds: 45),
        ),
      );
      addTearDown(limiter.close);
      final bob = EmailCarrierChannel(
        config: account('bob'),
        connector: server.connect,
        onFrame: (_, _) {},
        pollInterval: const Duration(milliseconds: 200),
        limiter: limiter,
      );
      channels.add(bob);
      final alice = channel(account('alice'), []);
      bob.start();
      alice.start();
      await bob.sendFrame(alice.localAddress!, frame);
      Object? refused;
      var done = false;
      unawaited(
        bob
            .sendFrame(alice.localAddress!, frame)
            .then(
              (_) => done = true,
              onError: (Object error) => refused = error,
            ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(refused, isNull, reason: 'refused: $refused');
      expect(done, isFalse, reason: 'the second mail did not wait');
      limiter.close();
    },
  );

  test(
    'the frame is made after the SMTP login, not before the connection',
    () async {
      var connected = false;
      final bob = EmailCarrierChannel(
        config: account('bob'),
        connector: (host, port, {required bool tls}) async {
          if (port == 465) {
            await Future<void>.delayed(const Duration(milliseconds: 300));
            connected = true;
          }
          return server.connect(host, port, tls: tls);
        },
        onFrame: (_, _) {},
        pollInterval: const Duration(milliseconds: 200),
      );
      channels.add(bob);
      final alice = channel(account('alice'), []);
      bob.start();
      alice.start();
      var made = 0;
      var connectedWhenMade = false;
      final sending = bob.sendFrameLazy(alice.localAddress!, () async {
        made++;
        connectedWhenMade = connected;
        return frame;
      });
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(made, 0, reason: 'sealed before the connection was up');
      await sending;
      expect(made, 1);
      expect(connectedWhenMade, isTrue);
    },
  );

  test('mails leave one account one by one, slower after a refusal', () async {
    // A chatmail relay answers "450 Too much mail" to an account that sends
    // fast and later cuts its connections (device lab, email only).
    final connects = <DateTime>[];
    var refuse = false;
    final bob = EmailCarrierChannel(
      config: account('bob'),
      connector: (host, port, {required bool tls}) async {
        if (port == 465) {
          connects.add(DateTime.now());
          if (refuse) throw const SmtpException(450, 'Too much mail');
        }
        return server.connect(host, port, tls: tls);
      },
      onFrame: (_, _) {},
      pollInterval: const Duration(milliseconds: 200),
      sendSpacing: const Duration(milliseconds: 400),
    );
    channels.add(bob);
    final alice = channel(account('alice'), []);
    bob.start();
    alice.start();
    await Future.wait([
      for (var i = 0; i < 4; i++) bob.sendFrame(alice.localAddress!, frame),
    ]);
    expect(connects, hasLength(4));
    // Turns are scheduled from one clock: the last mail leaves three gaps
    // after the first, whatever the jitter between two of them.
    expect(
      connects.last.difference(connects.first),
      greaterThanOrEqualTo(const Duration(milliseconds: 3 * 400 - 300)),
    );
    refuse = true;
    await expectLater(
      bob.sendFrame(alice.localAddress!, frame),
      throwsA(isA<SmtpException>()),
    );
    expect(bob.currentSendSpacing, const Duration(milliseconds: 800));
    refuse = false;
    await bob.sendFrame(alice.localAddress!, frame);
    expect(bob.currentSendSpacing, lessThan(const Duration(milliseconds: 800)));
  });

  test(
    'a connection that fails is closed at once, not after the wait',
    () async {
      // The server counts open connections per account; failed ones left open
      // through the backoff piled up until it refused new ones.
      final sockets = <_BreakableSocket>[];
      final bob = EmailCarrierChannel(
        config: account('bob'),
        connector: (host, port, {required bool tls}) async {
          final socket = _BreakableSocket(
            await server.connect(host, port, tls: tls),
          );
          sockets.add(socket);
          return socket;
        },
        onFrame: (_, _) {},
        pollInterval: const Duration(milliseconds: 200),
      );
      channels.add(bob);
      bob.start();
      await until(() => bob.state == EmailCarrierState.connected);
      sockets.single.breakNow();
      await until(() => bob.state == EmailCarrierState.failed);
      // The first backoff is 2 s; the broken connection is closed well before.
      await until(() => sockets.first.closed);
      expect(sockets, hasLength(1), reason: 'still waiting out the backoff');
    },
  );

  test('chatmail servers are ranked by how fast they answer here', () async {
    final closed = <String>[];
    final reachable = await reachableChatmailServers(
      ['slow.test', 'blocked.test', 'fast.test', 'silent.test'],
      connector: (host, port, {required bool tls}) async {
        switch (host) {
          case 'blocked.test':
            throw const SocketException('Connection timed out');
          case 'silent.test':
            // Connects and never speaks: still waiting at the deadline.
            await Completer<void>().future;
          case 'slow.test':
            await Future<void>.delayed(const Duration(milliseconds: 300));
        }
        final socket = _BreakableSocket(
          await server.connect(host, port, tls: tls),
        );
        socket.onClose = () => closed.add(host);
        return socket;
      },
      timeout: const Duration(seconds: 2),
    );
    expect(reachable, ['fast.test', 'slow.test']);
    // Probes only: every connection that answered is closed again.
    await until(() => closed.length == 2);
    expect(closed.toSet(), {'fast.test', 'slow.test'});
    expect(server.passwords, isEmpty);
  });

  test('a server whose mail port stalls is found on port 443', () async {
    // The device lab's network: TLS on 993 stalls longer than the probe.
    chatmailReachedViaHttps.remove('stalled.test');
    final reachable = await reachableChatmailServers(
      ['stalled.test'],
      connector: (host, port, {required bool tls}) async {
        await Completer<void>().future;
        throw StateError('unreachable');
      },
      viaHttpsPort: (host, alpn) => server.connect(host, 993, tls: false),
      timeout: const Duration(seconds: 2),
    );
    expect(reachable, ['stalled.test']);
    // Sign-up and reading then go to 443 first.
    expect(chatmailReachedViaHttps, contains('stalled.test'));
  });

  for (final expire in [false, true]) {
    test(
      'no queued probe after ${expire ? "deadline" : "cancellation"}',
      () async {
        final ready = Completer<void>();
        final released = Completer<void>();
        final closed = Completer<void>();
        var attempts = 0;
        var active = true;
        final result = reachableChatmailServers(
          ['first.test', 'next.test'],
          parallel: 1,
          timeout: expire ? Duration.zero : const Duration(seconds: 5),
          stillWanted: () => active,
          connector: (host, port, {required bool tls}) async {
            if (++attempts == 1) {
              ready.complete();
              await released.future;
            }
            final socket = _BreakableSocket(
              await server.connect(host, port, tls: tls),
            );
            socket.onClose = () {
              if (!closed.isCompleted) closed.complete();
            };
            return socket;
          },
        );
        await ready.future;
        if (expire) {
          expect(await result, isEmpty);
        } else {
          active = false;
        }
        released.complete();
        expect(await result, isEmpty);
        await closed.future.timeout(const Duration(seconds: 5));
        expect(attempts, 1);
        expect(server.passwords.length, 0);
      },
    );
  }

  test('withdrawal after login skips the transfer check', () async {
    await expectLater(
      EmailCarrierChannel.checkLogin(
        EmailCarrierConfig.chatmail('chat.test'),
        connector: server.connect,
        stillWanted: () => server.passwords.isEmpty,
      ),
      throwsA(isA<EmailSetupCancelled>()),
    );
    expect(server.passwords.length, 1);
    expect(server.fetchedSizes, isEmpty);
  });

  test('servers are probed a few at a time, not all at once', () async {
    // A burst of connections was held back like a port scan on the lab.
    var inFlight = 0;
    var most = 0;
    // Both ports of a server answer together: one answering frees its slot
    // while the other may still be connecting, which is not a new server.
    final answers = <String, Future<void>>{};
    Future<MailSocket> slow(String host) async {
      most = max(most, ++inFlight);
      await answers.putIfAbsent(
        host,
        () => Future<void>.delayed(const Duration(milliseconds: 150)),
      );
      inFlight--;
      return server.connect(host, 993, tls: false);
    }

    final reachable = await reachableChatmailServers(
      [for (var i = 0; i < 8; i++) 's$i.test'],
      connector: (host, port, {required bool tls}) => slow(host),
      viaHttpsPort: (host, alpn) => slow(host),
      parallel: 2,
      enough: 8,
      // Only answers free a slot here (a loaded machine can be slower than
      // a head start).
      headStart: const Duration(minutes: 1),
      // Long enough that no probe times out and frees its slot early on a
      // loaded machine (the full suite): that would count one extra.
      timeout: const Duration(seconds: 60),
    );
    expect(reachable, hasLength(8));
    // Two servers at a time, both ports each.
    expect(most, lessThanOrEqualTo(4));
  });

  test('probing stops waiting once enough servers answered', () async {
    final watch = Stopwatch()..start();
    final reachable = await reachableChatmailServers(
      ['a.test', 'b.test', 'silent.test'],
      connector: (host, port, {required bool tls}) async {
        if (host == 'silent.test') await Completer<void>().future;
        return server.connect(host, port, tls: tls);
      },
      enough: 2,
      timeout: const Duration(seconds: 5),
    );
    expect(reachable.toSet(), {'a.test', 'b.test'});
    expect(watch.elapsed, lessThan(const Duration(seconds: 4)));
  });

  test('no server is tried after enough answered', () async {
    final tried = <String>[];
    final reachable = await reachableChatmailServers(
      ['a.test', 'b.test', 'c.test'],
      connector: (host, port, {required bool tls}) {
        tried.add(host);
        return server.connect(host, port, tls: tls);
      },
      parallel: 1,
      enough: 1,
      timeout: const Duration(seconds: 5),
    );
    expect(reachable, ['a.test']);
    expect(tried, ['a.test']);
  });

  test('a server at its connection limit is left alone for a while', () async {
    server.refuseLogin =
        '[UNAVAILABLE] Maximum number of connections from user+IP exceeded';
    final lines = <String>[];
    final bob = EmailCarrierChannel(
      config: account('bob'),
      connector: server.connect,
      onFrame: (_, _) {},
      log: lines.add,
      connectionLimitWait: const Duration(minutes: 10),
    );
    channels.add(bob);
    bob.start();
    await until(() => lines.isNotEmpty);
    expect(lines.first, contains('next try in 600 s'));
  });

  group('servers this network freezes', () {
    EmailCarrierConfig chatmail() =>
        EmailCarrierConfig.chatmail('chat.test', random: Random(7));

    test(
      'a sign-up proves the server carries real mail, and tidies up',
      () async {
        final lines = <String>[];
        final config = chatmail();
        await EmailCarrierChannel.checkLogin(
          config,
          connector: server.connect,
          log: lines.add,
        );
        expect(
          lines.join('\n'),
          contains('transfer check at chat.test passed'),
        );
        expect(server.mailboxes[config.mail], isEmpty);
      },
    );

    test('a server whose connections freeze after 16 KB is refused', () async {
      server.freezeAfterBytes = 16 * 1024;
      final started = DateTime.now();
      await expectLater(
        EmailCarrierChannel.checkLogin(
          chatmail(),
          connector: server.connect,
          transferTimeout: const Duration(milliseconds: 500),
        ),
        throwsA(isA<MailServerStallsException>()),
      );
      expect(
        DateTime.now().difference(started),
        lessThan(const Duration(seconds: 4)),
        reason: 'no LOGOUT waiting on the frozen connection',
      );
    });

    test(
      'a slow link that keeps moving is not taken for a frozen one',
      () async {
        // 24 KB both ways, 2 KB every 100 ms: about two seconds in all, far
        // over the 300 ms the check waits for data, which keeps coming.
        server.throttleChunkBytes = 2048;
        server.throttleDelay = const Duration(milliseconds: 100);
        final lines = <String>[];
        await EmailCarrierChannel.checkLogin(
          chatmail(),
          connector: server.connect,
          log: lines.add,
          transferTimeout: const Duration(milliseconds: 300),
        );
        expect(lines.join('\n'), contains('passed'));
      },
    );

    test('the account says where it was moved and whether it was picked', () {
      final moved = EmailCarrierConfig.chatmail(
        'chat.test',
        random: Random(1),
        movedAt: DateTime.utc(2026, 10, 21, 9),
      );
      final read = EmailCarrierConfig.fromJson(
        jsonDecode(jsonEncode(moved.toJson())) as Map<String, dynamic>,
      )!;
      expect(read.movedAt, DateTime.utc(2026, 10, 21, 9));
      expect(read.serverPicked, isTrue);
      final named = EmailCarrierConfig.chatmail(
        'chat.test',
        serverPicked: false,
      );
      expect(
        EmailCarrierConfig.fromJson(
          jsonDecode(jsonEncode(named.toJson())) as Map<String, dynamic>,
        )!.serverPicked,
        isFalse,
      );
      // Accounts from before count as picked.
      final old = Map<String, dynamic>.from(moved.toJson())
        ..remove('serverPicked');
      expect(EmailCarrierConfig.fromJson(old)!.serverPicked, isTrue);
    });

    test(
      'a connection cut mid-read counts as a stall too',
      () async {
        var stalls = 0;
        final config = account('carol');
        final carol = stallReportingChannel(config, server, () => stalls++);
        channels.add(carol);
        carol.start();
        await until(() => carol.state == EmailCarrierState.connected);
        server.dropAfterBytes = 2000;
        await server.dropConnections();
        server.deliver(
          config.mail,
          'Content-Type: multipart/encrypted\r\n\r\n${'x' * 20000}\r\n',
        );
        final deadline = DateTime.now().add(const Duration(seconds: 25));
        while (stalls == 0 && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(stalls, 1);
      },
      timeout: const Timeout(Duration(seconds: 40)),
    );

    test('a server that does not take APPEND is still used', () async {
      server.append = false;
      final lines = <String>[];
      await EmailCarrierChannel.checkLogin(
        chatmail(),
        connector: server.connect,
        log: lines.add,
      );
      expect(lines.join('\n'), contains('not possible'));
    });

    test('reading that keeps freezing is reported once, waiting longer each '
        'time', () async {
      final lines = <String>[];
      var stalls = 0;
      final config = account('bob');
      final bob = EmailCarrierChannel(
        config: config,
        connector: server.connect,
        onFrame: (_, _) {},
        onStalls: () => stalls++,
        log: lines.add,
        readTimeout: const Duration(milliseconds: 300),
      );
      channels.add(bob);
      bob.start();
      await until(() => bob.state == EmailCarrierState.connected);
      // The freeze, then mail bigger than what the network lets through.
      server.freezeAfterBytes = 2000;
      await server.dropConnections();
      server.deliver(
        config.mail,
        'Content-Type: multipart/encrypted\r\n\r\n${'x' * 20000}\r\n',
      );
      final deadline = DateTime.now().add(const Duration(seconds: 20));
      while (stalls == 0 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(stalls, 1);
      final waits = [
        for (final line in lines)
          if (RegExp(r'next try in (\d+) s').firstMatch(line) case final m?)
            int.parse(m.group(1)!),
      ];
      expect(waits.take(3), [2, 4, 8]);
    }, timeout: const Timeout(Duration(seconds: 40)));
  });

  test('a frame arrives as encrypted mail and the mail is deleted', () async {
    final aliceGot = <(String, Uint8List)>[];
    final bobGot = <(String, Uint8List)>[];
    final alice = channel(account('alice'), aliceGot)..start();
    final bob = channel(account('bob'), bobGot)..start();
    await until(() => bob.state == EmailCarrierState.connected);

    await alice.sendFrame(bob.localAddress!, frame);
    await until(() => bobGot.isNotEmpty);
    expect(bobGot.single.$1, 'alice@chat.test');
    expect(bobGot.single.$2, frame);
    await until(() => server.mailboxes['bob@chat.test']!.isEmpty);
    expect(aliceGot, isEmpty);
  });

  test('other mail in the inbox is left alone and never downloaded', () async {
    final bobConfig = account('bob');
    final bobGot = <(String, Uint8List)>[];
    final cursors = <int>[];
    final bob = channel(
      bobConfig,
      bobGot,
      onCursor: (_, uid) => cursors.add(uid),
    )..start();
    await until(() => bob.state == EmailCarrierState.connected);
    server.deliver(
      'bob@chat.test',
      'From: <friend@else.test>\r\nSubject: hi\r\n\r\nhello\r\n',
    );
    // Carrier mail sealed for another mailbox key is not ours either.
    server.deliver(
      'bob@chat.test',
      CarrierMail.build(
        from: 'eve@chat.test',
        to: 'bob@chat.test',
        mailboxKey: EmailCarrierConfig.newMailboxKey(),
        frame: frame,
        date: DateTime.utc(2026),
      ),
    );
    final eveUid = server.mailboxes['bob@chat.test']!.last.uid;
    await until(() => cursors.contains(eveUid));
    expect(bobGot, isEmpty);
    expect(server.mailboxes['bob@chat.test'], hasLength(2));
    expect(server.fetched, isNot(contains(eveUid - 1)));
  });

  test('mail from before the account was set up is never read', () async {
    for (var index = 0; index < 50; index++) {
      server.deliver(
        'bob@chat.test',
        CarrierMail.build(
          from: 'old@chat.test',
          to: 'bob@chat.test',
          mailboxKey: EmailCarrierConfig.newMailboxKey(),
          frame: frame,
          date: DateTime.utc(2026),
        ),
      );
    }
    final cursors = <int>[];
    final bob = channel(
      account('bob'),
      [],
      onCursor: (_, uid) => cursors.add(uid),
    )..start();
    await until(() => bob.state == EmailCarrierState.connected);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(cursors.first, server.mailboxes['bob@chat.test']!.last.uid);
    expect(server.fetched, isEmpty);
  });

  test(
    'ordinary and explicit Delta budgets refuse mail before body fetch',
    () async {
      for (final larger in [false, true]) {
        final config = account(larger ? 'delta' : 'ordinary');
        final cursors = <int>[];
        final client = EmailCarrierChannel(
          config: config,
          connector: server.connect,
          onFrame: (_, _) {},
          onCursor: (_, uid) => cursors.add(uid),
          onOtherMail: larger ? (_) async => false : null,
          otherMailMaxBytes: larger ? () => DeltaLimits.fileMailBytes : null,
        );
        channels.add(client);
        client.start();
        await until(() => client.state == EmailCarrierState.connected);
        server.deliver(
          config.mail,
          'From: <alice@chat.test>\r\nContent-Type: multipart/encrypted\r\n\r\nsmall',
        );
        final uid = server.mailboxes[config.mail]!.last.uid;
        server.reportedSizes[uid] =
            (larger ? DeltaLimits.fileMailBytes : maxCarrierMailBytes) + 1;
        await until(() => cursors.contains(uid));
        expect(server.fetched, isNot(contains(uid)));
        expect(server.mailboxes[config.mail], hasLength(1));
      }
    },
  );

  test('mail is read without IDLE by polling', () async {
    await server.close();
    server = await FakeMailServer.start(idle: false);
    final bobGot = <(String, Uint8List)>[];
    final alice = channel(account('alice'), [])..start();
    final bob = channel(account('bob'), bobGot)..start();
    await until(() => bob.state == EmailCarrierState.connected);
    await alice.sendFrame(bob.localAddress!, frame);
    await until(() => bobGot.isNotEmpty);
  });

  test(
    'recognized unsaved mail is retried without advancing its UID',
    () async {
      var attempts = 0;
      final client = EmailCarrierChannel(
        config: account('retry'),
        connector: server.connect,
        onFrame: (_, _) {},
        onOtherMail: (_) async {
          attempts++;
          if (attempts < 2) throw const OtherMailRetryException();
          return true;
        },
      );
      channels.add(client);
      client.start();
      await until(() => client.state == EmailCarrierState.connected);
      server.deliver(
        'retry@chat.test',
        'From: <a@chat.test>\r\n'
            'Content-Type: multipart/encrypted\r\n\r\nunavailable',
      );
      final uid = server.mailboxes['retry@chat.test']!.last.uid;
      await until(() => attempts == 1);
      expect(client.config.lastUid, lessThan(uid));
      await until(() => attempts >= 2);
      await until(() => server.mailboxes['retry@chat.test']!.isEmpty);
    },
  );

  test('mail that can never be saved is skipped, and mail after it '
      'still arrives', () async {
    var attempts = 0;
    final gaveUp = <int>[];
    final got = <Uint8List>[];
    final bob = EmailCarrierChannel(
      config: account('stuck'),
      connector: server.connect,
      onFrame: (_, frame) => got.add(frame),
      onOtherMail: (_) async {
        attempts++;
        throw const OtherMailRetryException();
      },
      onOtherMailGaveUp: gaveUp.add,
    );
    channels.add(bob);
    bob.start();
    await until(() => bob.state == EmailCarrierState.connected);
    server.deliver(
      'stuck@chat.test',
      'From: <a@chat.test>\r\n'
          'Content-Type: multipart/encrypted\r\n\r\nno room for it',
    );
    final stuckUid = server.mailboxes['stuck@chat.test']!.last.uid;
    final alice = channel(account('alice'), [])..start();
    await until(() => alice.state == EmailCarrierState.connected);
    await alice.sendFrame(bob.localAddress!, frame);

    await until(() => got.isNotEmpty);
    expect(attempts, EmailCarrierChannel.maxOtherMailAttempts);
    expect(gaveUp, [stuckUid]);
    // Left on the server, not deleted.
    expect(
      server.mailboxes['stuck@chat.test']!.map((m) => m.uid),
      contains(stuckUid),
    );
  });

  test('reading resumes after the server drops the connection', () async {
    final bobGot = <(String, Uint8List)>[];
    final alice = channel(account('alice'), [])..start();
    final bob = channel(account('bob'), bobGot)..start();
    await until(() => bob.state == EmailCarrierState.connected);
    await server.dropConnections();
    await alice.sendFrame(bob.localAddress!, frame);
    await until(() => bobGot.isNotEmpty);
  });

  test('a stopped channel sends nothing', () async {
    final alice = channel(account('alice'), []);
    final bob = channel(account('bob'), []);
    await expectLater(
      alice.sendFrame(bob.localAddress!, frame),
      throwsStateError,
    );
  });

  test('a wrong password is reported', () async {
    server.passwords['bob@chat.test'] = 'right';
    await expectLater(
      EmailCarrierChannel.checkLogin(account('bob'), connector: server.connect),
      throwsA(anything),
    );
    await EmailCarrierChannel.checkLogin(
      account('carol'),
      connector: server.connect,
    );
    expect(server.passwords, contains('carol@chat.test'));
  });

  test('unencrypted mail is refused by a chatmail-like server', () async {
    await expectLater(
      SmtpSender.send(
        host: 'chat.test',
        port: 465,
        user: 'alice@chat.test',
        password: 'pw',
        from: 'alice@chat.test',
        to: 'bob@chat.test',
        message: 'From: <alice@chat.test>\r\nSubject: hi\r\n\r\nplain\r\n',
        connector: server.connect,
      ),
      throwsA(isA<SmtpException>().having((e) => e.code, 'code', 523)),
    );
  });

  group('addresses and accounts', () {
    test('addresses round-trip and are checked', () {
      final address = EmailAddress(
        mail: 'abc@chat.test',
        mailboxKey: EmailCarrierConfig.newMailboxKey(),
      );
      final parsed = EmailAddress.tryParse(address.encode())!;
      expect(parsed.mail, 'abc@chat.test');
      expect(parsed.mailboxKey, address.mailboxKey);
      for (final bad in [
        'abc@chat.test',
        'abc@chat.test|short',
        'ABC@chat.test|${base64Url.encode(List.filled(32, 1))}',
        'a b@chat.test|${base64Url.encode(List.filled(32, 1))}',
        'abc@localhost|${base64Url.encode(List.filled(32, 1))}',
      ]) {
        expect(isValidEmailCarrierAddress(bad), isFalse, reason: bad);
      }
    });

    test('chatmail accounts get a random name, password and key', () {
      final a = EmailCarrierConfig.chatmail('nine.testrun.org');
      final b = EmailCarrierConfig.chatmail('nine.testrun.org');
      expect(a.mail, matches(RegExp(r'^[a-z0-9]{9}@nine\.testrun\.org$')));
      expect(a.mail, isNot(b.mail));
      expect(a.password, hasLength(32));
      expect((a.imapPort, a.smtpPort), (993, 465));
      final restored = EmailCarrierConfig.fromJson(
        jsonDecode(jsonEncode(a.copyWith(lastUid: 9).toJson())),
      )!;
      expect(restored.mail, a.mail);
      expect(restored.mailboxKey, a.mailboxKey);
      expect(restored.lastUid, 9);
      expect(restored.toString(), isNot(contains(a.password)));
    });
  });
}

/// A mail connection a test can break, which records being closed.
class _BreakableSocket implements MailSocket {
  _BreakableSocket(this._inner) {
    _inner.input.listen(
      _input.add,
      onError: _input.addError,
      onDone: _input.close,
    );
  }

  final MailSocket _inner;
  final _input = StreamController<Uint8List>();
  bool closed = false;
  void Function()? onClose;

  void breakNow() => _input.addError(const SocketException('broken'));

  @override
  Stream<Uint8List> get input => _input.stream;

  @override
  void write(List<int> bytes) => _inner.write(bytes);

  @override
  Future<void> close() async {
    closed = true;
    onClose?.call();
    await _inner.close();
  }
}

/// A channel that reports stalls to [onStall], reading with short limits.
EmailCarrierChannel stallReportingChannel(
  EmailCarrierConfig config,
  FakeMailServer server,
  void Function() onStall,
) => EmailCarrierChannel(
  config: config,
  connector: server.connect,
  onFrame: (_, _) {},
  onStalls: onStall,
  readTimeout: const Duration(milliseconds: 300),
);
