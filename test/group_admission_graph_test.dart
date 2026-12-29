import 'dart:io';
import 'dart:math';

import 'package:conest/src/group_admission_graph.dart';
import 'package:flutter_test/flutter_test.dart';

typedef _Node = ({String id, List<String> parents});

String? _resolve(Map<String, _Node> graph, List<String> heads) =>
    GroupAdmissionGraph.authority(graph, heads, (node) => node.parents)?.id;

void main() {
  test('M29 resolution follows only the verified common frontier', () {
    final requested = Platform.environment['CONEST_GROUP_RESOLUTION_NATIVE'];
    if (requested != null) {
      expect(GroupAdmissionGraph.isNative, requested == '1');
    }
    final filtering =
        Platform.environment['CONEST_GROUP_EFFECTIVE_HEADS_NATIVE'];
    if (filtering != null) {
      expect(GroupAdmissionGraph.filtersNatively, filtering == '1');
    }
    final random = Random(29);
    for (var sample = 0; sample < 256; sample++) {
      final graph = <String, _Node>{};
      final ancestors = <String, Set<String>>{};
      for (var i = 0; i < 4 + sample % 40; i++) {
        final parents = <String>{
          if (i > 0) random.nextInt(i).toString(),
          if (i > 2 && random.nextBool()) random.nextInt(i).toString(),
        };
        final id = i.toString();
        graph[id] = (id: id, parents: parents.toList());
        ancestors[id] = {
          id,
          for (final parent in parents) ...ancestors[parent]!,
        };
      }
      final ids = graph.keys.toList()..shuffle(random);
      final heads = ids.take(2 + sample % 15).toList();
      final common = heads
          .map((id) => ancestors[id]!)
          .reduce((a, b) => a.intersection(b));
      final revoked = {
        for (final id in ids)
          if (random.nextInt(5) == 0) id,
      };
      final expected = [
        for (final head in heads)
          if (!ancestors[head]!.difference(common).any(revoked.contains)) head,
      ];
      expect(
        GroupAdmissionGraph.effectiveHeads(
          graph,
          heads,
          (node) => node.parents,
          (node) => revoked.contains(node.id),
        ),
        expected.isEmpty ? heads : expected,
      );
      final frontier = common.where(
        (id) => !common.any(
          (other) => id != other && ancestors[other]!.contains(id),
        ),
      );
      expect(
        _resolve(graph, heads),
        frontier.length == 1 ? frontier.single : null,
      );
    }
  });

  test('M29 signed grant changes only affect their own descendants', () {
    final native = Platform.environment['CONEST_GROUP_EPOCH_NATIVE'];
    if (native != null) {
      expect(GroupAdmissionGraph.epochsNatively, native == '1');
    }
    final random = Random(295);
    for (var sample = 0; sample < 256; sample++) {
      final graph = <String, _Node>{};
      final ancestors = <String, Set<String>>{};
      for (var i = 0; i < 1 + sample % 64; i++) {
        final parents = <String>{
          if (i > 0) random.nextInt(i).toString(),
          if (i > 2 && random.nextBool()) random.nextInt(i).toString(),
        };
        final id = i.toString();
        graph[id] = (id: id, parents: parents.toList());
        ancestors[id] = {
          id,
          for (final parent in parents) ...ancestors[parent]!,
        };
      }
      final origin = random.nextInt(graph.length).toString();
      final changed = {
        for (final id in graph.keys)
          if (random.nextInt(3) == 0) id,
      };
      final expected = <String, GroupGrantPhase>{};
      for (final id in graph.keys) {
        final affected = ancestors[id]!.where(
          (other) =>
              other != origin &&
              changed.contains(other) &&
              ancestors[other]!.contains(origin),
        );
        expected[id] = !ancestors[id]!.contains(origin)
            ? GroupGrantPhase.unrelated
            : affected.any((other) => other != id)
            ? GroupGrantPhase.afterChange
            : affected.isEmpty
            ? GroupGrantPhase.uninterrupted
            : GroupGrantPhase.changedHere;
      }
      expect(
        GroupAdmissionGraph.epoch(
          graph,
          origin,
          (node) => node.parents,
          (node) => changed.contains(node.id),
        ),
        expected,
      );
    }
  });

  test('M29 checkpoint repairs exclude interrupted and attested removals', () {
    final native = Platform.environment['CONEST_GROUP_CHECKPOINTS_NATIVE'];
    if (native != null) {
      expect(GroupAdmissionGraph.checkpointsNatively, native == '1');
    }
    final random = Random(296);
    for (var sample = 0; sample < 128; sample++) {
      final graph = <String, _Node>{};
      final ancestors = <String, Set<String>>{};
      final active = <String, Set<String>>{};
      final signed = <String, Set<String>>{};
      final authors = {for (var i = 0; i <= sample % 97; i++) 'author-$i'};
      for (var i = 0; i < 2 + sample % 38; i++) {
        final parents = <String>{
          if (i > 0) random.nextInt(i).toString(),
          if (i > 2 && random.nextBool()) random.nextInt(i).toString(),
        };
        final id = i.toString();
        graph[id] = (id: id, parents: parents.toList());
        ancestors[id] = {
          id,
          for (final parent in parents) ...ancestors[parent]!,
        };
        active[id] = {
          for (final author in authors)
            if (random.nextInt(3) == 0) author,
        };
        signed[id] = {
          for (final author in authors)
            if (random.nextInt(5) == 0) author,
        };
      }
      final head = random.nextInt(graph.length).toString();
      final chain = ancestors[head]!;
      final expected = <String>{};
      for (final id in chain) {
        for (final parent in graph[id]!.parents) {
          for (final author in active[parent]!) {
            final answered = chain.any(
              (later) =>
                  ancestors[later]!.contains(id) &&
                  (active[later]!.contains(author) ||
                      signed[later]!.contains(author)),
            );
            if (!answered) expected.add(author);
          }
        }
      }
      expect(
        GroupAdmissionGraph.missingCheckpoints(
          graph,
          head,
          authors,
          parents: (node) => node.parents,
          active: (node) => active[node.id]!,
          hasCheckpoint: (node, author) => signed[node.id]!.contains(author),
        ),
        expected,
      );
    }
  });

  test('M29 wide head filters retain shared ancestry across batches', () {
    final native = Platform.environment['CONEST_GROUP_EFFECTIVE_ROWS_NATIVE'];
    if (native != null) {
      expect(GroupAdmissionGraph.filtersWideNatively, native == '1');
    }
    for (final n in [17, 20, 32, 33, 64, 65, 128, 129, 513]) {
      final graph = <String, _Node>{
        'root': (id: 'root', parents: []),
        'common': (id: 'common', parents: ['root']),
        'diverged': (id: 'diverged', parents: ['common']),
      };
      final heads = List.generate(n, (i) => 'head-$i');
      for (final (i, id) in heads.indexed) {
        graph[id] = (id: id, parents: [i == 0 ? 'common' : 'diverged']);
      }
      final first = heads.first;
      heads.shuffle(Random(n));
      List<String>? kept(Set<String> revoked) =>
          GroupAdmissionGraph.effectiveHeads(
            graph,
            heads,
            (node) => node.parents,
            (node) => revoked.contains(node.id),
          );
      expect(_resolve(graph, heads), isNull);
      expect(kept({'common', 'diverged'}), [first]);
      expect(kept({'common', 'diverged', first}), heads);
      expect(kept({'common', heads[2]}), heads.where((id) => id != heads[2]));
      graph[first] = (id: first, parents: ['unknown']);
      expect(kept({'common'}), isNull);
    }
  });

  test('M29 malformed and incomplete ordinal histories fail closed', () {
    final graph = <String, _Node>{
      'root': (id: 'root', parents: []),
      'a': (id: 'a', parents: ['root']),
      'b': (id: 'b', parents: ['root']),
    };
    expect(_resolve(graph, ['b', 'a']), 'root');
    expect(_resolve(graph, ['b', 'b']), isNull);
    expect(_resolve(graph, ['missing', 'a']), isNull);
    for (final bad in <List<String>>[
      [],
      ['b'],
      ['a', 'a'],
      ['missing'],
    ]) {
      graph['b'] = (id: 'b', parents: bad);
      expect(
        GroupAdmissionGraph.epoch(
          graph,
          'a',
          (node) => node.parents,
          (_) => true,
        ),
        isNull,
      );
      expect(
        GroupAdmissionGraph.effectiveHeads(
          graph,
          ['b', 'a'],
          (node) => node.parents,
          (_) => true,
        ),
        isNull,
      );
      expect(_resolve(graph, ['b', 'a']), isNull);
    }
  });

  test('M29 long membership history resolves sixteen concurrent branches', () {
    final graph = <String, _Node>{};
    for (var i = 0; i < 4096; i++) {
      final id = i.toString();
      graph[id] = (id: id, parents: [if (i > 0) (i - 1).toString()]);
    }
    final heads = List.generate(16, (i) => 'head-$i');
    for (final id in heads) {
      graph[id] = (id: id, parents: ['4095']);
    }
    expect(_resolve(graph, heads), '4095');
    expect(_resolve(graph, heads.reversed.toList()), '4095');
    final shuffled = heads.toList()..shuffle(Random(45));
    final kept = {
      for (final (i, id) in heads.indexed)
        if (i.isOdd) id,
    };
    expect(
      GroupAdmissionGraph.effectiveHeads(
        graph,
        shuffled,
        (node) => node.parents,
        (node) => !kept.contains(node.id),
      ),
      shuffled.where(kept.contains),
    );
  });
}
