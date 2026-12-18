import 'package:flutter/material.dart';

import '../transport_models.dart';

/// Edits priority only. The parent supplies the current draft and excludes
/// transports restricted by global or contact settings from [editable].
/// Moving a chip proposes a single change, never a new connectivity policy.
/// The order within a tier is for display, not a routing override.
class TransportTierEditor extends StatelessWidget {
  const TransportTierEditor({
    super.key,
    required this.policies,
    required this.editable,
    required this.policyLabel,
    required this.transportLabel,
    required this.moveLabel,
    required this.onMove,
  });

  final Map<TransportKind, TransportPolicy> policies;
  final Set<TransportKind> editable;
  final String Function(TransportPolicy) policyLabel;
  final String Function(TransportKind) transportLabel;
  final String Function(TransportKind, TransportPolicy) moveLabel;
  final void Function(TransportKind, TransportPolicy) onMove;

  @override
  Widget build(BuildContext context) {
    final kinds = TransportKind.values.where(editable.contains).toList()
      ..sort((a, b) {
        final rank = a.routeRank.compareTo(b.routeRank);
        return rank != 0 ? rank : a.index.compareTo(b.index);
      });

    Widget tier(TransportPolicy current, TransportPolicy destination) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Semantics(
            header: true,
            child: Text(
              policyLabel(current),
              style: Theme.of(context).textTheme.titleMedium,
            ),
          ),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              for (final kind in kinds)
                if (policies[kind] == current)
                  ActionChip(
                    key: ValueKey(kind),
                    avatar: Icon(
                      destination == TransportPolicy.preferred
                          ? Icons.arrow_upward
                          : Icons.arrow_downward,
                    ),
                    label: Text(transportLabel(kind)),
                    tooltip: moveLabel(kind, destination),
                    onPressed: () => onMove(kind, destination),
                  ),
            ],
          ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        tier(TransportPolicy.preferred, TransportPolicy.automatic),
        const SizedBox(height: 12),
        tier(TransportPolicy.automatic, TransportPolicy.preferred),
      ],
    );
  }
}
