import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/theme/navia_surfaces.dart';
import '../../../app/theme/navia_tokens.dart';
import '../../../core/l10n/app_strings.dart';
import '../../../core/utils/formatters.dart';
import '../../../core/widgets/navia_icon.dart';
import '../../location/presentation/location_controller.dart';
import '../domain/transit.dart';
import 'transit_controller.dart';
import 'transit_stop_section.dart';

/// The AMTAB line shown on the map: where it goes, from where, how many of
/// its buses are running and which of its stops is closest to the user. It
/// stays while the user taps around the map: closing a stop card or tapping
/// the line does not hide it.
class TransitLineBanner extends ConsumerWidget {
  const TransitLineBanner({super.key, this.onStop});

  /// Shows a stop of the line on the map.
  final ValueChanged<TransitStop>? onStop;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final route = ref.watch(transitLineProvider);
    final line = ref
        .watch(transitDataProvider)
        .value
        ?.routes
        .where((r) => r.index == route)
        .firstOrNull;
    if (route == null || line == null) return const SizedBox.shrink();
    final shown = ref.watch(shownLineProvider);
    final running = ref.watch(transitVehiclesProvider).length;
    final theme = Theme.of(context);
    final first = shown?.stops.firstOrNull;
    final title = shown == null
        ? line.longName
        : AppStrings.lineToward(shown.direction.headsign);
    final detail = [
      AppStrings.busesRunning(running),
      if (first != null && first.name != shown?.direction.headsign)
        AppStrings.lineFrom(first.name),
    ].join(' · ');

    return Semantics(
      liveRegion: true,
      child: DecoratedBox(
        decoration: context.naviaSurfaces.floatingDecoration(),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            NaviaSpacing.sm,
            NaviaSpacing.xs,
            NaviaSpacing.xs,
            NaviaSpacing.xs,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  TransitLineBadge(name: line.name, rgb: line.color),
                  const SizedBox(width: NaviaSpacing.sm),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (title.isNotEmpty)
                          Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelLarge,
                          ),
                        Text(
                          detail,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (shown != null && shown.directionCount > 1)
                    IconButton(
                      tooltip: AppStrings.swapLineDirection,
                      onPressed: () => ref
                          .read(transitDirectionProvider.notifier)
                          .choose(shown.directionIndex + 1),
                      icon: const NaviaIcon(NaviaIcons.swap, size: 20),
                    ),
                  IconButton(
                    tooltip: AppStrings.hideLine,
                    onPressed: ref.read(transitLineProvider.notifier).hide,
                    icon: const NaviaIcon(NaviaIcons.close, size: 20),
                  ),
                ],
              ),
              if (shown != null) _NearestStop(line: shown, onStop: onStop),
            ],
          ),
        ),
      ),
    );
  }
}

/// The stop of the line closest to the user, or the way to find it.
class _NearestStop extends ConsumerWidget {
  const _NearestStop({required this.line, required this.onStop});

  final ShownLine line;
  final ValueChanged<TransitStop>? onStop;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final location = ref.watch(locationControllerProvider);
    final position = location.position;
    final theme = Theme.of(context);
    if (position == null) {
      return Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          onPressed: location.status == LocationStatus.locating
              ? null
              : () => unawaited(
                  ref.read(locationControllerProvider.notifier).locate(),
                ),
          icon: const NaviaIcon(NaviaIcons.locate, size: 18),
          label: const Text(AppStrings.findNearestStop),
        ),
      );
    }
    final nearest = line.nearestTo(position.point);
    if (nearest == null) return const SizedBox.shrink();
    return InkWell(
      borderRadius: NaviaRadii.mdAll,
      onTap: onStop == null ? null : () => onStop!(nearest.stop),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: NaviaSizes.minTouchTarget),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: NaviaSpacing.xs),
          child: Row(
            children: [
              NaviaIcon(
                NaviaIcons.locateFixed,
                size: 18,
                color: theme.colorScheme.primary,
              ),
              const SizedBox(width: NaviaSpacing.sm),
              Expanded(
                child: Text(
                  AppStrings.nearestStop(
                    nearest.stop.name,
                    formatDistance(nearest.meters),
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium,
                ),
              ),
              if (onStop != null)
                NaviaIcon(
                  NaviaIcons.chevronRight,
                  size: 18,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
            ],
          ),
        ),
      ),
    );
  }
}
