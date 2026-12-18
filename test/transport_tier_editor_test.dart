import 'package:conest/src/transport_models.dart';
import 'package:conest/src/ui/transport_tier_editor.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const email = TransportKind.deltaChat;
  const radio = TransportKind.reticulum;
  final moves = <(TransportKind, TransportPolicy)>[];

  setUp(moves.clear);

  Widget editor(
    Map<TransportKind, TransportPolicy> policies, {
    Set<TransportKind>? editable,
  }) => MaterialApp(
    home: Scaffold(
      body: SingleChildScrollView(
        child: TransportTierEditor(
          policies: policies,
          editable: editable ?? TransportKind.values.toSet(),
          policyLabel: (policy) => policy.name,
          transportLabel: (kind) => kind.label,
          moveLabel: (kind, policy) => 'Move ${kind.label} to ${policy.name}',
          onMove: (kind, policy) => moves.add((kind, policy)),
        ),
      ),
    ),
  );

  testWidgets('a move proposes one change without mutating defaults', (
    tester,
  ) async {
    final defaults = defaultTransportPolicies();
    await tester.pumpWidget(editor(defaults));
    expect(moves, isEmpty);
    expect(find.text(TransportKind.optical.label), findsNothing);
    expect(find.text(TransportKind.localSend.label), findsNothing);
    await tester.tap(find.text(email.label));
    expect(moves, [(email, TransportPolicy.preferred)]);
    expect(defaults, defaultTransportPolicies());

    final draft = {...defaults, email: TransportPolicy.preferred};
    final restored = transportPoliciesFromJson(
      transportPoliciesToJson(draft),
      defaults: defaults,
    );
    expect(restored, draft);
    await tester.pumpWidget(editor(restored));
    expect(find.byTooltip('Move Email to automatic'), findsOneWidget);
    await tester.tap(find.text(email.label));
    expect(moves.last, (email, TransportPolicy.automatic));
  });

  testWidgets('legacy placeholders follow existing migration rules', (
    tester,
  ) async {
    final saved = {
      email.name: 'disabled',
      radio.name: 'disabled',
      'lan': 'preferred',
    };
    final defaults = defaultTransportPolicies();
    final legacy = transportPoliciesFromJson(
      saved,
      defaults: defaults,
      version: 1,
    );
    await tester.pumpWidget(editor(legacy));
    expect(find.text(email.label), findsOneWidget);
    expect(find.text(radio.label), findsOneWidget);
    expect(legacy[TransportKind.lan], TransportPolicy.preferred);

    final current = transportPoliciesFromJson(saved, defaults: defaults);
    await tester.pumpWidget(editor(current));
    expect(find.text(email.label), findsNothing);
    expect(find.text(radio.label), findsNothing);
    expect(moves, isEmpty);
  });

  testWidgets('restricted, missing and manual routes stay unavailable', (
    tester,
  ) async {
    final policies = {
      TransportKind.lan: TransportPolicy.preferred,
      email: TransportPolicy.automatic,
      radio: TransportPolicy.askBeforeUse,
    };
    await tester.pumpWidget(
      editor(policies, editable: {email, radio, TransportKind.xmpp}),
    );
    expect(find.byType(ActionChip), findsOneWidget);
    expect(find.text(email.label), findsOneWidget);
    await tester.pumpWidget(editor(policies, editable: {}));
    expect(find.byType(ActionChip), findsNothing);
    expect(moves, isEmpty);
  });

  testWidgets('legacy defaults respect disabled LAN and online switches', (
    tester,
  ) async {
    final policies = transportPoliciesFromJson(
      null,
      defaults: defaultTransportPolicies(
        lanEnabled: false,
        onlineEnabled: false,
      ),
      version: 1,
    );
    await tester.pumpWidget(editor(policies));
    for (final kind in TransportKind.values) {
      if (kind.isOnline || kind == TransportKind.lan) {
        expect(find.text(kind.label), findsNothing);
      }
    }
    expect(find.text(radio.label), findsOneWidget);
    expect(moves, isEmpty);
  });

  testWidgets('large labels wrap on a narrow screen', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(editor(defaultTransportPolicies()));
    expect(tester.takeException(), isNull);
    expect(find.byTooltip('Move Email to preferred'), findsOneWidget);
  });
}
