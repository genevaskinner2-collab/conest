import 'dart:async';
import 'dart:io';

import 'package:conest/src/meshcore_carrier.dart';
import 'package:conest/src/meshtastic_carrier.dart';
import 'package:conest/src/nostr/secp256k1.dart' show hexEncode;
import 'package:conest/src/own_mesh/mesh_owner.dart';
import 'package:conest/src/own_mesh/radio_sessions.dart';
import 'package:conest/src/radio/android_radio_link.dart';
import 'package:conest/src/radio/byte_link.dart';
import 'package:conest/src/reticulum/identity.dart';
import 'package:conest/src/reticulum/rnode_interface.dart';
import 'package:conest/src/reticulum_carrier.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_meshcore.dart';
import 'support/fake_meshtastic.dart';
import 'support/fake_rns_bus.dart';

final class _DelayedClose implements ByteLink {
  _DelayedClose(this.source);
  final ByteLink source;
  final closing = Completer<void>();
  final release = Completer<void>();
  int stops = 0;
  int writes = 0;

  @override
  String get label => source.label;
  @override
  bool get keepsMessages => source.keepsMessages;
  @override
  Future<Object?> get closed => source.closed;
  @override
  Stream<Uint8List> get input => source.input;
  @override
  Future<void> write(List<int> bytes) {
    writes++;
    return source.write(bytes);
  }

  @override
  Future<void> close() async {
    stops++;
    if (!closing.isCompleted) closing.complete();
    await release.future;
    await source.close();
  }

  void unblock() {
    if (!release.isCompleted) release.complete();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'M45 Android release needs the exact acknowledged radio handle',
    () async {
      const calls = MethodChannel('dev.conest/radio');
      const events = MethodChannel('dev.conest/radio/events');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var handle = 0;
      var stops = 0;
      final closed = Completer<void>();
      final deferred = Completer<void>();
      messenger.setMockMethodCallHandler(events, (_) async => null);
      messenger.setMockMethodCallHandler(calls, (call) async {
        if (call.method == 'openUsb') return ++handle;
        expect(call.method, 'close');
        expect(call.arguments, {'handle': handle, 'confirm': true});
        stops++;
        switch (handle) {
          case 1:
            closed.complete();
            await deferred.future;
            return {'handle': handle, 'confirmed': true};
          case 2:
            return null; // Legacy plugin.
          case 3:
            return {'handle': handle + 1, 'confirmed': true};
          case 4:
            return {'handle': handle, 'confirmed': false};
          default:
            throw PlatformException(code: 'unavailable');
        }
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(calls, null);
        messenger.setMockMethodCallHandler(events, null);
      });
      for (var index = 1; index <= 7; index++) {
        final sessions = RadioSessions();
        RadioSession claim() =>
            sessions.request(RadioMedium.serial, '0001:0002');
        final owner = claim();
        expect(await owner.ready, isTrue);
        final raw = await AndroidRadioLinks.openUsb('0001:0002');
        owner.bind(raw);
        final next = claim();
        if (index >= 6) {
          await messenger.handlePlatformMessage(
            events.name,
            const StandardMethodCodec().encodeSuccessEnvelope({
              'handle': handle,
              'closed': true,
              'confirmed': index == 6,
              'error': 'disconnected',
            }),
            (_) {},
          );
          expect(await raw.closed, 'disconnected');
        }
        final finishing = owner.finish(null);
        if (index == 1) {
          await closed.future.timeout(const Duration(seconds: 2));
          expect(raw.closeConfirmed, isFalse);
          final other = claim()..cancel();
          expect(await other.ready, isFalse);
          deferred.complete();
        }
        final expected = index == 1 || index == 6;
        expect(await finishing, expected);
        expect(raw.closeConfirmed, expected);
        expect(await next.ready, expected);
        if (expected) expect(await next.finish(null), isTrue);
        await raw.close();
        expect(stops, index <= 5 ? index : 5);
      }
    },
  );

  test(
    'M45 a Reticulum RNode waits for Meshtastic on the same TCP endpoint',
    () async {
      final sessions = RadioSessions();
      final link = _DelayedClose(FakeMesh().device(2));
      final connected = Completer<void>();
      final prior = MeshtasticCarrierChannel(
        config: const MeshtasticCarrierConfig(
          link: MeshtasticLink.tcp,
          host: 'Radio.local',
          port: 4403,
        ),
        connector: (_) async => link,
        sessions: sessions,
        onFrame: (_, _) {},
        onNodeNum: (_) => connected.complete(),
      );
      final opened = Completer<void>();
      final bus = FakeRnsBus();
      final next = await ReticulumCarrierChannel.create(
        config: ReticulumCarrierConfig(
          identityKeyHex: hexEncode(
            await (await RnsIdentity.generate()).privateKey(),
          ),
          nameHashHex: ReticulumCarrierConfig.newNameHashHex(),
          link: ReticulumLink.rnodeTcp,
          radio: RnodeConfig.eu869,
          host: 'radio.local.',
          port: 4403,
        ),
        connector: (config) {
          opened.complete();
          return bus.connect(config);
        },
        sessions: sessions,
        onFrame: (_, _) {},
      );
      addTearDown(() async {
        link.unblock();
        await prior.stop();
        await next.stop();
      });
      prior.start();
      await connected.future.timeout(const Duration(seconds: 2));
      next.start();
      await prior.stop();
      await link.closing.future.timeout(const Duration(seconds: 2));
      expect(opened.isCompleted, isFalse);
      expect(next.state, ReticulumCarrierState.connecting);
      link.unblock();
      await opened.future.timeout(const Duration(seconds: 2));
      await Future<void>.delayed(Duration.zero);
      expect(next.state, ReticulumCarrierState.connected);
      expect(link.stops, 1);
    },
  );

  test(
    'M45 local radio ownership checks every close and capacity boundary',
    () {
      final mode = Platform.environment['CONEST_MESH_RADIO_NATIVE'];
      if (mode != null) expect(MeshOwner.isRadioSessionNative, mode == '1');
      for (final resources in [-1, 0, 1, 15, 16, 17]) {
        for (final waiting in [-1, 0, 1, 2, 3, 4]) {
          for (var flags = 0; flags < 32; flags++) {
            final actual = MeshOwner.radioSession(
              resources: resources,
              waiting: waiting,
              held: flags.isOdd,
              uncertain: flags & 2 != 0,
              finished: flags & 4 != 0,
              current: flags & 8 != 0,
              confirmed: flags & 16 != 0,
            );
            final live =
                resources > 0 &&
                resources <= 16 &&
                waiting >= 0 &&
                waiting <= 3;
            final expected = switch (flags) {
              0 when resources >= 0 && resources < 16 && waiting == 0 =>
                RadioAction.open,
              1 when live && waiting < 3 => RadioAction.wait,
              13 when live => RadioAction.quarantine,
              29 when live && waiting == 0 => RadioAction.release,
              29 when live => RadioAction.handoff,
              _ => RadioAction.refuse,
            };
            expect(actual, expected);
          }
        }
      }
    },
  );

  test(
    'M45 stop during MeshCore setup cannot strand a Meshtastic handoff',
    () async {
      final sessions = RadioSessions();
      final old = _DelayedClose(FakeMeshCoreMesh().radio(1));
      final selected = Completer<void>();
      var opens = 0;
      late final MeshCoreCarrierChannel prior;
      prior = MeshCoreCarrierChannel(
        config: const MeshCoreCarrierConfig(
          link: MeshCoreLink.serial,
          host: '/dev/ttyACM0',
        ),
        connector: (_) async => old,
        sessions: sessions,
        onFrame: (_, _) {},
        onPublicKey: (_) => unawaited(prior.stop()),
      );
      final next = MeshtasticCarrierChannel(
        config: const MeshtasticCarrierConfig(
          link: MeshtasticLink.serial,
          host: '/dev/./ttyACM0',
        ),
        connector: (_) async {
          opens++;
          return FakeMesh().device(2);
        },
        sessions: sessions,
        onFrame: (_, _) {},
        onNodeNum: (_) => selected.complete(),
      );
      addTearDown(() async {
        old.unblock();
        await prior.stop();
        await next.stop();
      });
      prior.start();
      await old.closing.future.timeout(const Duration(seconds: 2));
      next.start();
      await Future<void>.delayed(Duration.zero);
      expect(opens, 0);
      old.unblock();
      await selected.future.timeout(const Duration(seconds: 2));
      expect(old.stops, 1);
      expect(prior.state, MeshCoreCarrierState.stopped);
      expect(next.state, MeshtasticCarrierState.connected);
      expect(opens, 1);
    },
  );

  test('M45 radio waiters cancel and a failed close prevents reuse', () async {
    final sessions = RadioSessions();
    RadioSession same() =>
        sessions.request(RadioMedium.bluetooth, 'aa:bb:cc:dd:ee:ff');
    final first = same();
    expect(await first.ready, isTrue);
    final old = _DelayedClose(FakeMeshCoreMesh().radio(1));
    first.bind(old);
    final second = sessions.request(RadioMedium.bluetooth, 'AA:BB:CC:DD:EE:FF');
    final third = same();
    final last = same();
    expect(await same().ready, isFalse);
    second.cancel();
    expect(await second.ready, isFalse);
    final replacement = same();
    final release = first.finish(null);
    await old.closing.future.timeout(const Duration(seconds: 2));
    old.release.completeError(StateError('close failed'));
    expect(await release, isFalse);
    expect(await first.finish(null), isFalse);
    expect(old.stops, 1);
    for (final request in [third, last, replacement, same()]) {
      expect(await request.ready, isFalse);
    }
    await old.source.close();
    final independent = sessions.request(
      RadioMedium.bluetooth,
      '00:BB:CC:DD:EE:FF',
    );
    expect(await independent.ready, isTrue);
    expect(await independent.finish(null), isTrue);
  });

  test(
    'M45 a TCP radio alias shares a slot while another port proceeds',
    () async {
      final sessions = RadioSessions();
      final owner = sessions.request(
        RadioMedium.tcp,
        'Radio.LOCAL.',
        port: 4403,
      );
      expect(await owner.ready, isTrue);
      final stopped = sessions.request(
        RadioMedium.tcp,
        'radio.local',
        port: 4403,
      );
      final next = sessions.request(RadioMedium.tcp, 'radio.local', port: 4403);
      final independent = sessions.request(
        RadioMedium.tcp,
        'radio.local',
        port: 4404,
      );
      expect(await independent.ready, isTrue);
      stopped.cancel();
      expect(await stopped.ready, isFalse);
      expect(await owner.finish(null), isTrue);
      expect(await next.ready, isTrue);
      expect(await owner.finish(null), isTrue);
      final last = sessions.request(RadioMedium.tcp, 'radio.local', port: 4403);
      last.cancel();
      expect(await last.ready, isFalse);
      expect(await next.finish(null), isTrue);
      expect(await independent.finish(null), isTrue);
    },
  );

  test('M45 a cancelled MeshCore open drains before its replacement', () async {
    final radios = FakeMeshCoreMesh();
    final old = _DelayedClose(radios.radio(1));
    final entered = Completer<void>();
    final opened = Completer<ByteLink>();
    final reopened = Completer<void>();
    final ready = Completer<void>();
    var opens = 0;
    Future<ByteLink> connect(MeshCoreCarrierConfig config) async {
      if (++opens == 1) {
        entered.complete();
        return opened.future;
      }
      reopened.complete();
      return radios.radio(2);
    }

    MeshCoreCarrierChannel channel() => MeshCoreCarrierChannel(
      config: const MeshCoreCarrierConfig(
        link: MeshCoreLink.serial,
        host: '/dev/ttyACM0',
      ),
      connector: connect,
      onFrame: (_, _) {},
      onPublicKey: (_) => ready.complete(),
    );
    final prior = channel();
    final next = channel();
    addTearDown(() async {
      if (!opened.isCompleted) opened.complete(old);
      old.unblock();
      await prior.stop();
      await next.stop();
    });
    prior.start();
    await entered.future.timeout(const Duration(seconds: 2));
    await prior.stop();
    next.start();
    await Future<void>.delayed(Duration.zero);
    expect(opens, 1);
    opened.complete(old);
    await old.closing.future.timeout(const Duration(seconds: 2));
    expect(opens, 1);
    old.unblock();
    await ready.future.timeout(const Duration(seconds: 2));
    expect(reopened.isCompleted, isTrue);
    expect(old.stops, 1);
    expect(old.writes, 0);
    expect(opens, 2);
    expect(prior.state, MeshCoreCarrierState.stopped);
  });
}
