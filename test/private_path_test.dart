import 'dart:io';

import 'package:conest/src/own_mesh/mesh_owner.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const refuse = PrivatePathAction.refuse;
  PrivatePathAction decide({
    List<int> members = const [4, 15, 0],
    int authorized = 0x8011,
    int local = 15,
    int sender = 4,
    SessionCarrier carrier = SessionCarrier.xmpp,
    PrivatePathPhase phase = PrivatePathPhase.probe,
    PrivatePathState state = PrivatePathState.absent,
    int witnesses = 1,
    int retained = 0,
    int micros = 0,
    int bytes = 4096,
  }) => MeshOwner.privatePath(
    members: members,
    authorized: authorized,
    local: local,
    sender: sender,
    carrier: carrier,
    phase: phase,
    state: state,
    witnesses: witnesses,
    retained: retained,
    elapsed: Duration(microseconds: micros),
    bytes: bytes,
  );

  test('M45 private path requires a compatible policy image', () {
    final mode = Platform.environment['CONEST_MESH_PATH_NATIVE'];
    if (mode != null) expect(MeshOwner.isPrivatePathNative, mode == '1');
    expect(
      decide(),
      MeshOwner.isPrivatePathNative ? PrivatePathAction.probe : refuse,
    );
  });

  test('M45 private path takes a signed round trip before a single carry', () {
    for (final carrier in SessionCarrier.values) {
      for (final path in [
        [4, 15, 0],
        [0, 3, 7, 15],
      ]) {
        final permissions = path.fold(0, (mask, slot) => mask | 1 << slot);
        for (var at = 0; at < path.length; at++) {
          final first = at == 0;
          final last = at == path.length - 1;
          for (final phase in PrivatePathPhase.values) {
            final probe = phase == PrivatePathPhase.probe;
            final reply = phase == PrivatePathPhase.answer;
            final from = reply ? (last ? at : at + 1) : (first ? at : at - 1);
            final state = PrivatePathState.values[phase.index];
            final maxBytes = phase == PrivatePathPhase.carry ? 96 * 1024 : 4096;
            PrivatePathAction step({
              int? sender,
              int? grants,
              int? size,
              int? count,
              int? retained,
              PrivatePathState? existing,
            }) => decide(
              members: path,
              authorized: grants ?? permissions,
              local: path[at],
              sender: sender ?? path[from],
              carrier: carrier,
              phase: phase,
              state: existing ?? state,
              witnesses: count ?? (probe ? (first ? 1 : at) : path.length),
              retained: retained ?? (probe ? 31 : 32),
              bytes: size ?? maxBytes,
              micros: 119999999,
            );
            final expected = switch (phase) {
              PrivatePathPhase.probe =>
                last ? PrivatePathAction.answer : PrivatePathAction.probe,
              PrivatePathPhase.answer =>
                last
                    ? refuse
                    : first
                    ? PrivatePathAction.ready
                    : PrivatePathAction.relayAnswer,
              PrivatePathPhase.carry =>
                last ? PrivatePathAction.admit : PrivatePathAction.carry,
            };
            expect(
              step(),
              MeshOwner.isPrivatePathNative ? expected : refuse,
              reason: '$path $at $carrier $phase',
            );
            for (final slot in path) {
              expect(step(grants: permissions ^ (1 << slot)), refuse);
              if (slot != path[from]) expect(step(sender: slot), refuse);
            }
            expect(step(existing: PrivatePathState.spent), refuse);
            expect(step(size: maxBytes + 1), refuse);
            expect(step(count: 0), refuse);
            expect(step(retained: probe ? 32 : 0), refuse);
          }
        }
      }
    }
  });

  test('M45 private path refuses loops, stale clocks and truncated slots', () {
    for (final path in [
      <int>[],
      [4],
      [4, 15],
      [4, 15, 4],
      [4, 15, 0, 15],
      [4, 15, 0, 3, 7],
      [4, 15, -1],
      [4, 15, 16],
      [4, 15, 256],
    ]) {
      expect(decide(members: path, authorized: 0xffff), refuse);
    }
    for (final bad in [-1, 16, 0x10000]) {
      expect(decide(local: bad), refuse);
      expect(decide(sender: bad), refuse);
      expect(decide(witnesses: bad), refuse);
    }
    for (final bad in [-1, 33, 64]) {
      expect(decide(retained: bad), refuse);
    }
    expect(decide(authorized: -1), refuse);
    expect(decide(authorized: 0x18011), refuse);
    expect(decide(micros: 120000000), refuse);
    expect(decide(micros: -1), refuse);
    expect(decide(bytes: 0), refuse);
    expect(decide(local: 2), refuse);
    expect(decide(state: PrivatePathState.waiting), refuse);
  });
}
