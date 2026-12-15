import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/config/app_config.dart';
import '../../../app/router/app_routes.dart';
import '../../../app/theme/navia_tokens.dart';
import '../../../core/l10n/app_strings.dart';
import '../../../core/widgets/floating_surface.dart';
import '../../../core/widgets/map_control_button.dart';
import '../../../core/widgets/navia_icon.dart';
import '../../../shared/models/geo_point.dart';
import '../../discover/discover.dart';
import '../../favorites/domain/favorite.dart';
import '../../favorites/presentation/favorites_controller.dart';
import '../../favorites/presentation/favorites_screen.dart';
import '../../location/domain/location_models.dart';
import '../../location/presentation/location_controller.dart';
import '../../location/presentation/location_failure_messages.dart';
import '../../location/presentation/widgets/location_button.dart';
import '../../navigation/domain/navigation_models.dart';
import '../../navigation/presentation/guidance_controller.dart';
import '../../navigation/presentation/navigation_controller.dart';
import '../../navigation/presentation/navigation_overlays.dart';
import '../../navigation/presentation/widgets/guidance_widgets.dart';
import '../../navigation/presentation/widgets/navigation_sheet.dart';
import '../../offline_areas/offline_area_hint.dart';
import '../../offline_maps/presentation/offline_maps_controller.dart';
import '../../places/presentation/place_discovery_controller.dart';
import '../../places/presentation/place_marker_style.dart';
import '../../places/presentation/place_overlays.dart';
import '../../places/presentation/widgets/place_category_bar.dart';
import '../../reach/reach.dart';
import '../../search/data/photon_geocoding_repository.dart';
import '../../search/presentation/search_screen.dart';
import '../../transit/domain/transit.dart';
import '../../transit/presentation/transit_controller.dart';
import '../../transit/presentation/transit_line_banner.dart';
import '../domain/map_overlays.dart';
import '../domain/navia_map_controller.dart';
import 'map_preferences_controller.dart';
import 'map_providers.dart';
import 'widgets/map_attribution.dart';
import 'widgets/map_layers_sheet.dart';
import 'widgets/map_status_views.dart';
import 'widgets/map_top_bar.dart';
import 'widgets/navia_map_view.dart';

/// Main screen: a fullscreen map with minimal floating controls.
///
/// This widget watches no provider in `build`: each overlay subscribes to the
/// slice of state it shows, and map side effects run in `ref.listen`
/// callbacks. The map view therefore rebuilds only when its own inputs
/// (style, user location visibility) change.
class MapScreen extends ConsumerStatefulWidget {
  const MapScreen({super.key});

  @override
  ConsumerState<MapScreen> createState() => _MapScreenState();
}

class _MapScreenState extends ConsumerState<MapScreen> {
  static const _edge = NaviaSpacing.lg;

  /// Margin past the end of a panel's resize animation.
  static const _settle = Duration(milliseconds: 50);

  final _sheetKey = GlobalKey();
  final _lineBannerKey = GlobalKey();
  NaviaMapController? _map;
  late final AppLifecycleListener _lifecycle;

  /// Whether Navia is in the background.
  bool _hidden = false;

  LocationController get _location =>
      ref.read(locationControllerProvider.notifier);

  NavigationController get _navigation =>
      ref.read(navigationControllerProvider.notifier);

  @override
  void initState() {
    super.initState();
    // Timetables already downloaded stay current, once a day at most.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(ref.read(transitProvider.notifier).refreshIfStale());
      }
    });
    // Location updates are only needed while the map is visible.
    _lifecycle = AppLifecycleListener(
      onHide: () {
        _hidden = true;
        // During guidance the foreground service keeps location alive.
        if (!ref.read(guidanceProvider).active) _location.pause();
      },
      onShow: () {
        _hidden = false;
        _location.resume();
      },
    );
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  void _onMapReady(NaviaMapController controller) => _map = controller;

  void _onStyleLoaded() {
    ref.read(mapLoadControllerProvider.notifier).styleLoaded();
    // A new style starts empty: restore the indicator and overlays.
    _showUserLocation(ref.read(locationControllerProvider).position);
    _syncOverlays();
    unawaited(_reportViewport());
  }

  void _syncOverlays() {
    final map = _map;
    if (map == null) return;
    unawaited(map.showRoute(ref.read(routeGeometryProvider)));
    unawaited(map.showMarkers(ref.read(mapMarkersProvider)));
    unawaited(_registerMarkerImages(map));
    unawaited(map.showAreas(_areasOf(ref.read(reachProvider).contours)));
    unawaited(map.showPlaces(ref.read(mapPlacesProvider)));
    unawaited(map.showLines(_transitLines()));
    unawaited(map.showVehicles(_transitVehicles()));
    unawaited(
      map.setStylePoisVisible(
        ref.read(placeDiscoveryProvider).category == null,
      ),
    );
  }

  Future<GeoPoint?> _mapCenter() async =>
      (await _map?.viewport())?.bounds.center ?? AppConfig.initialCamera.target;

  /// Selects a discovered article and moves the map to it.
  Future<void> _focusArticle(NearbyArticle article) async {
    _navigation.select(
      PointWaypoint(
        article.point,
        label: article.title,
        description: article.description,
      ),
    );
    await _map?.moveTo(article.point, zoom: AppConfig.userLocationZoom);
  }

  static List<MapArea> _areasOf(List<ReachContour> contours) => [
    for (final contour in contours)
      MapArea(
        level: ReachRepository.minutes.indexOf(contour.minutes),
        rings: contour.rings,
      ),
  ];

  /// Gives the map the category marker images, rendered once per session.
  Future<void> _registerMarkerImages(NaviaMapController map) async {
    final images = await ref.read(placeMarkerImagesProvider.future);
    if (!mounted) return;
    await map.setPlaceImages(images);
  }

  /// Tells place discovery which area is shown, and whether it is in a
  /// downloaded map, once the camera is idle.
  Future<void> _reportViewport() async {
    final viewport = await _map?.viewport();
    if (!mounted || viewport == null) return;
    ref
        .read(placeDiscoveryProvider.notifier)
        .viewportChanged(viewport.bounds, viewport.zoom);
    ref
        .read(offlineMapCoverageProvider.notifier)
        .centerChanged(viewport.bounds.center);
    ref
        .read(offlineAreaHintProvider.notifier)
        .centerChanged(viewport.bounds.center);
    ref
        .read(mapViewportProvider.notifier)
        .changed(viewport.bounds, viewport.zoom);
  }

  void _retryMap() {
    _map = null;
    ref.read(mapLoadControllerProvider.notifier).retry();
  }

  void _showUserLocation(UserPosition? position) {
    final map = _map;
    if (map == null || position == null) return;
    unawaited(
      map.showUserLocation(
        position.point,
        accuracyMeters: position.accuracyMeters,
        headingDegrees: position.headingDegrees,
      ),
    );
  }

  Future<void> _onLocationPressed() async {
    final position = await _location.locate();
    if (!mounted || position == null) return;
    await _map?.moveTo(position.point, zoom: AppConfig.userLocationZoom);
  }

  Future<void> _openSearch() async {
    final pick = await SearchScreen.open(context);
    if (!mounted || pick is! PlacePick) return;
    final place = pick.place;
    _navigation.select(
      PointWaypoint(
        place.point,
        label: place.name,
        description: place.description,
        category: place.category,
      ),
    );
    await _map?.moveTo(place.point, zoom: AppConfig.userLocationZoom);
  }

  /// A tap selects the named place under the finger, if the style draws
  /// one there; a tap on an empty spot dismisses the current selection.
  Future<void> _onTap(Offset screenPoint, GeoPoint point) async {
    final placeKey = await _map?.placeKeyAt(screenPoint);
    if (!mounted) return;
    final place = placeKey == null
        ? null
        : ref.read(placeDiscoveryProvider.notifier).placeByKey(placeKey);
    if (place != null) {
      _navigation.selectPlace(place);
      return;
    }
    if (placeKey != null && placeKey.startsWith(transitStopKeyPrefix)) {
      final index = int.tryParse(
        placeKey.substring(transitStopKeyPrefix.length),
      );
      final stops = ref.read(transitDataProvider).value?.stops ?? const [];
      final stop = stops.where((s) => s.index == index).firstOrNull;
      if (stop != null) {
        _selectStop(stop);
        return;
      }
    }
    if (placeKey != null && placeKey.startsWith(favoritePlaceKeyPrefix)) {
      final id = placeKey.substring(favoritePlaceKeyPrefix.length);
      final favorite = ref
          .read(favoritesProvider)
          .where((f) => f.id == id)
          .firstOrNull;
      if (favorite != null) {
        _selectFavorite(favorite);
        return;
      }
    }
    final poi = await _map?.poiAt(screenPoint);
    if (!mounted) return;
    if (poi == null) {
      _navigation.clearSelection();
      return;
    }
    _navigation.select(
      PointWaypoint(poi.point, label: poi.name, description: poi.category),
    );
  }

  void _selectStop(TransitStop stop) => _navigation.select(
    PointWaypoint(stop.point, label: stop.name, category: AppStrings.amtabStop),
  );

  void _focusStop(TransitStop stop) {
    _selectStop(stop);
    unawaited(_map?.moveTo(stop.point, zoom: AppConfig.userLocationZoom));
  }

  void _selectFavorite(Favorite favorite) {
    _navigation.select(
      PointWaypoint(
        favorite.point,
        label: favorite.name,
        description: favorite.address,
        category: favorite.category,
      ),
    );
  }

  Future<void> _openFavorites() async {
    final pick = await FavoritesScreen.open(context);
    if (!mounted || pick == null) return;
    final favorite = pick.favorite;
    _selectFavorite(favorite);
    if (pick.directions) {
      // The route framing moves the camera once the route arrives.
      await _navigation.useSelectionAsDestination();
      return;
    }
    await _map?.moveTo(favorite.point, zoom: AppConfig.userLocationZoom);
  }

  void _onLongPress(GeoPoint point) {
    unawaited(HapticFeedback.selectionClick());
    unawaited(_navigation.selectPoint(point));
  }

  /// Frames a line and, when it is close, the user, once the stop card has
  /// shrunk: its height decides how much of the map is free.
  void _fitLine(ShownLine line) {
    Future<void>.delayed(NaviaDurations.medium + _settle, () {
      if (!mounted || ref.read(guidanceProvider).active) return;
      final me = ref.read(locationControllerProvider).position?.point;
      final banner =
          _lineBannerKey.currentContext?.findRenderObject() as RenderBox?;
      _fitRoute(
        [...line.shape, if (me != null && line.nearestTo(me) != null) me],
        // Clear of the banner, the attribution and the end's name.
        top: banner == null || !banner.hasSize
            ? null
            : banner.localToGlobal(Offset(0, banner.size.height)).dy + 72,
      );
    });
  }

  /// Frames [geometry] in the part of the map not covered by overlays, below
  /// [top] when the top bar is not all there is above it.
  void _fitRoute(List<GeoPoint> geometry, {double? top}) {
    final map = _map;
    if (map == null || geometry.isEmpty) return;
    final safe = MediaQuery.paddingOf(context);
    final sheetHeight = _sheetKey.currentContext?.size?.height ?? 0;
    // Keeps the route clear of the control column on the right.
    const controls = _edge + NaviaSizes.mapControl + _edge;
    final defaultTop = safe.top + MapTopBar.height + 48;
    var above = top ?? defaultTop;
    // On a short screen the panels can leave too little map: the banner's
    // margin gives way first, down to the top bar's.
    final height = MediaQuery.sizeOf(context).height;
    const minFree = 120.0;
    if (above + sheetHeight + 40 > height - minFree) {
      above = math.max(defaultTop, height - minFree - sheetHeight - 40);
    }
    unawaited(
      map.fitBounds(
        geometry,
        padding: EdgeInsets.fromLTRB(
          safe.left + 40,
          above,
          safe.right + controls,
          sheetHeight + 40,
        ),
      ),
    );
  }

  void _showLocationFailure(LocationFailure failure) {
    final actionLabel = failure.actionLabel;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(failure.message),
          action: actionLabel == null
              ? null
              : SnackBarAction(
                  label: actionLabel,
                  onPressed: () => _location.openSettingsFor(failure),
                ),
        ),
      );
  }

  /// The shown AMTAB line in its direction, in its color.
  List<MapLine> _transitLines() {
    final line = ref.read(shownLineProvider);
    if (line == null) return const [];
    return [
      MapLine(
        points: line.shape,
        color: TransitMarker.lineColor(line.route.color),
      ),
    ];
  }

  List<MapVehicle> _transitVehicles() {
    final route = ref.read(transitLineProvider);
    final routes = ref.read(transitDataProvider).value?.routes ?? const [];
    final color = TransitMarker.lineColor(
      routes.where((r) => r.index == route).firstOrNull?.color,
    );
    return [
      for (final vehicle in ref.read(transitVehiclesProvider))
        MapVehicle(
          point: vehicle.point,
          bearing: vehicle.bearing,
          color: color,
        ),
    ];
  }

  void _listenToState() {
    // Guidance ended from the notification while Navia is hidden: location
    // stops as for any other hidden moment.
    ref.listen(guidanceProvider.select((g) => g.active), (_, active) {
      if (!active && _hidden) _location.pause();
    });
    // The line appears once its shapes are read, framed whole, and again
    // when another line or direction replaces it.
    ref.listen(shownLineProvider, (previous, line) {
      unawaited(_map?.showLines(_transitLines()));
      if (line != null &&
          (line.route.index != previous?.route.index ||
              line.directionIndex != previous?.directionIndex)) {
        _fitLine(line);
      }
    });
    ref.listen(transitVehiclesProvider, (_, _) {
      unawaited(_map?.showVehicles(_transitVehicles()));
    });
    ref.listen(locationControllerProvider, (previous, next) {
      final position = next.position;
      if (position != previous?.position) {
        _showUserLocation(position);
        // During guidance the camera follows the user, heading up.
        if (position != null && ref.read(guidanceProvider).active) {
          unawaited(
            _map?.follow(
              position.point,
              zoom: AppConfig.guidanceZoom,
              bearing: position.headingDegrees,
            ),
          );
        }
      }
      // Route failures are reported in the sheet instead.
      final failure = next.failure;
      final calculatingRoute =
          ref.read(navigationControllerProvider).routeStatus ==
          RouteStatus.loading;
      if (failure != null &&
          previous?.status != LocationStatus.failed &&
          !calculatingRoute) {
        _showLocationFailure(failure);
      }
    });
    ref.listen(mapMarkersProvider, (_, markers) {
      unawaited(_map?.showMarkers(markers));
    });
    ref.listen(mapPlacesProvider, (_, places) {
      unawaited(_map?.showPlaces(places));
    });
    ref.listen(reachProvider.select((s) => s.contours), (_, contours) {
      unawaited(_map?.showAreas(_areasOf(contours)));
      // Frames the largest area, so that its edge is visible.
      if (contours.isEmpty) return;
      final outline = [
        for (final ring in contours.first.rings)
          for (final position in ring)
            GeoPoint(latitude: position[1], longitude: position[0]),
      ];
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _fitRoute(outline);
      });
    });
    ref.listen(placeDiscoveryProvider.select((s) => s.category), (_, category) {
      // The style's own labels would duplicate the discovered places.
      unawaited(_map?.setStylePoisVisible(category == null));
    });
    ref.listen(routeGeometryProvider, (_, geometry) {
      unawaited(_map?.showRoute(geometry));
      // During guidance the camera follows the user instead.
      if (ref.read(guidanceProvider).active) return;
      // Wait for the sheet to lay out its summary before measuring it.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _fitRoute(geometry);
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    _listenToState();

    return _BackHandler(
      child: _MapSystemBars(
        child: Scaffold(
          resizeToAvoidBottomInset: false,
          body: Stack(
            children: [
              Positioned.fill(
                child: _MapLayer(
                  onMapReady: _onMapReady,
                  onStyleLoaded: _onStyleLoaded,
                  onTap: _onTap,
                  onLongPress: _onLongPress,
                  onCameraIdle: () => unawaited(_reportViewport()),
                  onBearingChanged: ref
                      .read(mapBearingProvider.notifier)
                      .update,
                ),
              ),
              Positioned.fill(child: _MapStatusLayer(onRetry: _retryMap)),
              Positioned.fill(
                child: _MapOverlays(
                  sheetKey: _sheetKey,
                  lineBannerKey: _lineBannerKey,
                  onFocusStop: _focusStop,
                  onOpenSearch: _openSearch,
                  onLocationPressed: _onLocationPressed,
                  onOpenFavorites: _openFavorites,
                  onShowRoute: () => _fitRoute(ref.read(routeGeometryProvider)),
                  onResetNorth: () => unawaited(_map?.resetBearing()),
                  mapCenter: _mapCenter,
                  onFocusArticle: _focusArticle,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Lets the back gesture first dismiss the selection, the route plan and the
/// place filter, and only then leave the app.
class _BackHandler extends ConsumerWidget {
  const _BackHandler({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final planning = ref.watch(
      navigationControllerProvider.select(
        (s) => s.selection != null || s.isPlanning,
      ),
    );
    final discovering = ref.watch(
      placeDiscoveryProvider.select((s) => s.category != null),
    );
    return PopScope(
      canPop: !planning && !discovering,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        final navigation = ref.read(navigationControllerProvider.notifier);
        final state = ref.read(navigationControllerProvider);
        if (state.selection != null) {
          navigation.clearSelection();
        } else if (state.isPlanning) {
          navigation.clear();
        } else {
          ref.read(placeDiscoveryProvider.notifier).select(null);
        }
      },
      child: child,
    );
  }
}

/// Transparent, edge-to-edge system bars whose icons contrast with the map
/// style actually shown, which may differ from the app theme.
class _MapSystemBars extends ConsumerWidget {
  const _MapSystemBars({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final brightness = Theme.of(context).brightness;
    final darkMap = ref.watch(
      mapPreferencesProvider.select(
        (p) => p.appearance.resolve(brightness).isDark,
      ),
    );
    final iconBrightness = darkMap ? Brightness.light : Brightness.dark;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: iconBrightness,
        statusBarBrightness: darkMap ? Brightness.dark : Brightness.light,
        systemNavigationBarColor: Colors.transparent,
        systemNavigationBarDividerColor: Colors.transparent,
        systemNavigationBarIconBrightness: iconBrightness,
        systemNavigationBarContrastEnforced: false,
      ),
      child: child,
    );
  }
}

/// The map itself. Rebuilds only when the style or location puck changes.
class _MapLayer extends ConsumerWidget {
  const _MapLayer({
    required this.onMapReady,
    required this.onStyleLoaded,
    required this.onTap,
    required this.onLongPress,
    required this.onCameraIdle,
    required this.onBearingChanged,
  });

  final ValueChanged<NaviaMapController> onMapReady;
  final VoidCallback onStyleLoaded;
  final void Function(Offset screenPoint, GeoPoint point) onTap;
  final ValueChanged<GeoPoint> onLongPress;
  final VoidCallback onCameraIdle;
  final ValueChanged<double> onBearingChanged;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final brightness = Theme.of(context).brightness;
    final style = ref.watch(
      mapPreferencesProvider.select((p) => p.appearance.resolve(brightness)),
    );
    final buildings3d = ref.watch(
      mapPreferencesProvider.select((p) => p.buildings3d),
    );
    final source = ref.watch(mapStyleSourceProvider);
    final offlineStyle = ref.watch(offlineMapStyleProvider(style));
    final attempt = ref.watch(
      mapLoadControllerProvider.select((s) => s.attempt),
    );

    return NaviaMapView(
      // A new key recreates the platform view, only on explicit retry.
      key: ValueKey(attempt),
      source: source,
      style: style,
      offlineStyle: offlineStyle,
      buildings3d: buildings3d,
      initialCamera: AppConfig.initialCamera,
      onMapReady: onMapReady,
      onStyleLoadStarted: ref
          .read(mapLoadControllerProvider.notifier)
          .loadStarted,
      onStyleLoaded: onStyleLoaded,
      onTap: onTap,
      onLongPress: onLongPress,
      onCameraIdle: onCameraIdle,
      onBearingChanged: onBearingChanged,
    );
  }
}

class _MapStatusLayer extends ConsumerWidget {
  const _MapStatusLayer({required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final load = ref.watch(mapLoadControllerProvider);
    if (load.status == MapLoadStatus.failed) {
      return MapErrorView(onRetry: onRetry);
    }
    if (!load.hasLoaded) return const MapLoadingView();
    return const SizedBox.shrink();
  }
}

/// Search bar, map controls and navigation sheet.
class _MapOverlays extends ConsumerWidget {
  const _MapOverlays({
    required this.sheetKey,
    required this.lineBannerKey,
    required this.onFocusStop,
    required this.onOpenSearch,
    required this.onLocationPressed,
    required this.onOpenFavorites,
    required this.onShowRoute,
    required this.onResetNorth,
    required this.mapCenter,
    required this.onFocusArticle,
  });

  final Future<GeoPoint?> Function() mapCenter;
  final ValueChanged<NearbyArticle> onFocusArticle;
  final GlobalKey sheetKey;
  final GlobalKey lineBannerKey;
  final ValueChanged<TransitStop> onFocusStop;
  final VoidCallback onOpenSearch;
  final VoidCallback onLocationPressed;
  final VoidCallback onOpenFavorites;
  final VoidCallback onShowRoute;
  final VoidCallback onResetNorth;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mapReady = ref.watch(
      mapLoadControllerProvider.select((s) => s.hasLoaded),
    );
    final searchAvailable = ref.watch(
      geocodingRepositoryProvider.select((r) => r != null),
    );
    final source = ref.watch(mapStyleSourceProvider);
    final guiding = ref.watch(guidanceProvider.select((s) => s.active));
    final lineShown = ref.watch(transitLineProvider.select((l) => l != null));
    // A shown line takes the place of the categories, unless one is in use.
    final showCategories =
        !lineShown ||
        ref.watch(placeDiscoveryProvider.select((s) => s.category != null));

    final safe = MediaQuery.paddingOf(context);
    const edge = NaviaSpacing.lg;

    return LayoutBuilder(
      builder: (context, constraints) => Column(
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(
              edge + safe.left,
              edge + safe.top,
              edge + safe.right,
              0,
            ),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: NaviaSizes.panelMaxWidth,
                ),
                child: guiding
                    ? const GuidanceBanner()
                    : MapTopBar(
                        onOpenSettings: () =>
                            Navigator.of(context).pushNamed(AppRoutes.settings),
                        onOpenFavorites: onOpenFavorites,
                        onSearch: searchAvailable && mapReady
                            ? onOpenSearch
                            : null,
                      ),
              ),
            ),
          ),
          if (mapReady && !guiding) ...[
            if (showCategories)
              Padding(
                padding: const EdgeInsets.only(top: NaviaSpacing.md),
                child: PlaceCategoryBar(
                  padding: EdgeInsets.only(
                    left: edge + safe.left,
                    right: edge + safe.right,
                  ),
                ),
              ),
            // A shown line stays, with its own close button, while the user
            // taps around the map.
            if (lineShown)
              Padding(
                padding: EdgeInsets.fromLTRB(
                  edge + safe.left,
                  NaviaSpacing.md,
                  edge + safe.right,
                  0,
                ),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      maxWidth: NaviaSizes.panelMaxWidth,
                    ),
                    child: TransitLineBanner(
                      key: lineBannerKey,
                      onStop: onFocusStop,
                    ),
                  ),
                ),
              ),
            if (ref.watch(offlineAreaHintProvider.select((h) => h != null)))
              Padding(
                padding: EdgeInsets.fromLTRB(
                  edge + safe.left,
                  NaviaSpacing.md,
                  edge + safe.right,
                  0,
                ),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      maxWidth: NaviaSizes.panelMaxWidth,
                    ),
                    child: const OfflineAreaHintBanner(),
                  ),
                ),
              ),
            Padding(
              padding: EdgeInsets.fromLTRB(
                edge + safe.left,
                NaviaSpacing.md,
                edge + safe.right,
                0,
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  MapAttributionChip(source: source),
                  const Spacer(),
                  _MapViewControls(onResetNorth: onResetNorth),
                ],
              ),
            ),
          ],
          if (mapReady) ...[
            Expanded(
              child: Align(
                alignment: Alignment.bottomRight,
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    edge,
                    edge,
                    edge + safe.right,
                    NaviaSpacing.md,
                  ),
                  // A tall panel can leave little room: only the controls
                  // that fit entirely are shown, never a clipped one.
                  child: LayoutBuilder(
                    builder: (context, constraints) => _MapControls(
                      availableHeight: constraints.maxHeight,
                      onLocationPressed: onLocationPressed,
                      onShowRoute: onShowRoute,
                    ),
                  ),
                ),
              ),
            ),
            Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: NaviaSizes.panelMaxWidth,
                  // The map always keeps most of the screen.
                  maxHeight: constraints.maxHeight * 0.6,
                ),
                child: NavigationSheet(
                  key: sheetKey,
                  mapCenter: mapCenter,
                  onFocusArticle: onFocusArticle,
                ),
              ),
            ),
          ] else
            const Spacer(),
        ],
      ),
    );
  }
}

/// Map appearance and 3D toggle, grouped in one compact floating pill.
class _MapViewControls extends ConsumerWidget {
  const _MapViewControls({required this.onResetNorth});

  final VoidCallback onResetNorth;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final buildings3d = ref.watch(
      mapPreferencesProvider.select((p) => p.buildings3d),
    );
    final supports3d = ref.watch(
      mapStyleSourceProvider.select((s) => s.supportsBuildings3d),
    );
    // Shown only while the map is turned away from north.
    final bearing = ref.watch(mapBearingProvider);
    final rotated = MapBearing.offNorth(bearing) >= 1;

    return FloatingSurface(
      borderRadius: const BorderRadius.all(
        Radius.circular(NaviaSizes.mapControl / 2),
      ),
      child: SizedBox(
        width: NaviaSizes.mapControl,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (rotated) ...[
              SizedBox.square(
                dimension: NaviaSizes.mapControl,
                child: IconButton(
                  tooltip: AppStrings.resetNorth,
                  onPressed: onResetNorth,
                  icon: Transform.rotate(
                    angle: -bearing * math.pi / 180,
                    child: NaviaIcon(NaviaIcons.compass, color: scheme.error),
                  ),
                ),
              ),
              const Divider(
                indent: NaviaSpacing.md,
                endIndent: NaviaSpacing.md,
              ),
            ],
            SizedBox.square(
              dimension: NaviaSizes.mapControl,
              child: IconButton(
                tooltip: AppStrings.mapAppearance,
                onPressed: () => showMapLayersSheet(context),
                icon: const NaviaIcon(NaviaIcons.layers),
              ),
            ),
            if (supports3d) ...[
              const Divider(
                indent: NaviaSpacing.md,
                endIndent: NaviaSpacing.md,
              ),
              SizedBox.square(
                dimension: NaviaSizes.mapControl,
                child: IconButton(
                  tooltip: buildings3d
                      ? AppStrings.disable3d
                      : AppStrings.enable3d,
                  isSelected: buildings3d,
                  style: IconButton.styleFrom(
                    backgroundColor: buildings3d
                        ? scheme.primary.withValues(alpha: 0.14)
                        : null,
                  ),
                  onPressed: () => ref
                      .read(mapPreferencesProvider.notifier)
                      .setBuildings3d(!buildings3d),
                  icon: NaviaIcon(
                    NaviaIcons.cube,
                    color: buildings3d ? scheme.primary : null,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _MapControls extends ConsumerWidget {
  const _MapControls({
    required this.availableHeight,
    required this.onLocationPressed,
    required this.onShowRoute,
  });

  /// Room above the panel; controls that would not fit are left out.
  final double availableHeight;
  final VoidCallback onLocationPressed;
  final VoidCallback onShowRoute;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final locationStatus = ref.watch(
      locationControllerProvider.select((s) => s.status),
    );
    final hasRoute = ref.watch(
      routeGeometryProvider.select((geometry) => geometry.isNotEmpty),
    );
    final accent = Theme.of(context).colorScheme.primary;
    const button = NaviaSizes.mapControl;
    final showLocation = availableHeight >= button;
    final showRoute =
        hasRoute && availableHeight >= button * 2 + NaviaSpacing.md;
    if (!showLocation) return const SizedBox.shrink();

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (showRoute) ...[
          MapControlButton(
            tooltip: AppStrings.showWholeRoute,
            onPressed: onShowRoute,
            child: NaviaIcon(NaviaIcons.route, color: accent),
          ),
          const SizedBox(height: NaviaSpacing.md),
        ],
        LocationButton(status: locationStatus, onPressed: onLocationPressed),
      ],
    );
  }
}
