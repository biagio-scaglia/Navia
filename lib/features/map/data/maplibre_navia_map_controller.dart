import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';
import 'package:maplibre_gl/maplibre_gl.dart';

import '../../../app/config/app_config.dart';
import '../../../shared/models/geo_bounds.dart';
import '../../../shared/models/geo_point.dart';
import '../domain/map_overlays.dart';
import '../domain/navia_map_controller.dart';
import 'map_feature_parser.dart';
import 'map_overlay_geojson.dart';

/// [NaviaMapController] implemented on top of MapLibre Native.
///
/// Route and markers are drawn with GeoJSON sources and style layers, which
/// the GPU renders without any Flutter widget per marker. Their content is
/// kept here so that it can be restored after the style changes.
class MapLibreNaviaMapController implements NaviaMapController {
  MapLibreNaviaMapController(this._controller);

  static const _cameraDuration = Duration(milliseconds: 900);

  static const _routeSource = 'navia-route';
  static const _markerSource = 'navia-markers';
  static const _routeCasingLayer = 'navia-route-casing';
  static const _placesSource = 'navia-places';
  static const _placesLayer = 'navia-places';
  static const _areasSource = 'navia-areas';
  static const _areasLayer = 'navia-areas';
  static const _placeColumnsSource = 'navia-place-columns';
  static const _placeColumnsLayer = 'navia-place-columns';
  static const _linesSource = 'navia-lines';
  static const _vehiclePointsSource = 'navia-vehicle-points';
  static const _vehicleBodiesSource = 'navia-vehicle-bodies';

  /// Font of the place labels; every OpenFreeMap style serves it.
  static const _labelFont = 'Noto Sans Regular';
  static const _buildingsLayer = 'navia-buildings-3d';

  /// Building extrusion layer that some styles (e.g. OpenFreeMap Liberty)
  /// already include; Navia then only tilts the camera.
  static const _styleBuildingsLayer = 'building-3d';

  static const _pitch3d = AppConfig.pitch3d;

  /// Tap tolerance around the touch point when looking for POIs, in the
  /// pixel units of the map tap callback.
  static const _tapTolerance = 24.0;

  final MapLibreMapController _controller;

  List<GeoPoint> _route = const [];
  List<MapMarker> _markers = const [];
  List<MapPlace> _places = const [];
  List<MapArea> _areas = const [];
  List<MapLine> _lines = const [];
  List<MapVehicle> _vehicles = const [];
  Map<String, Uint8List> _placeImages = const {};

  /// Marker images already added to the current style.
  final Set<String> _imagesInStyle = {};
  bool _stylePoisVisible = true;
  bool _overlaysReady = false;

  MapOverlayStyle? _style;
  ({String sourceId, String sourceLayer})? _buildingsSource;
  bool _buildings3d = false;
  bool _styleHasBuildings3d = false;
  bool _buildingsLayerAdded = false;
  List<String> _poiLayers = const [];
  CameraPosition? _cameraBeforeStyleChange;

  /// MapLibre's [LatLng] takes latitude first, unlike GeoJSON.
  static LatLng toLatLng(GeoPoint point) =>
      LatLng(point.latitude, point.longitude);

  /// Remembers the camera before a new style is applied, so that
  /// [restoreCamera] can undo a reset caused by the style switch.
  Future<void> captureCamera() async {
    _cameraBeforeStyleChange = await _controller.queryCameraPosition();
  }

  /// Puts back the camera captured by [captureCamera] if the new style moved
  /// it (target, zoom, bearing and pitch are all preserved).
  Future<void> restoreCamera() async {
    final saved = _cameraBeforeStyleChange;
    _cameraBeforeStyleChange = null;
    if (saved == null) return;
    final current = await _controller.queryCameraPosition();
    if (current != null && _sameCamera(current, saved)) return;
    await _controller.moveCamera(CameraUpdate.newCameraPosition(saved));
  }

  static bool _sameCamera(CameraPosition a, CameraPosition b) =>
      (a.target.latitude - b.target.latitude).abs() < 1e-6 &&
      (a.target.longitude - b.target.longitude).abs() < 1e-6 &&
      (a.zoom - b.zoom).abs() < 1e-3 &&
      (a.bearing - b.bearing).abs() < 1e-2 &&
      (a.tilt - b.tilt).abs() < 1e-2;

  /// Adds Navia's sources and layers to a freshly loaded style.
  ///
  /// [buildingsSource] names the vector source layer with building heights;
  /// null disables 3D buildings for styles that do not include them.
  Future<void> installOverlays(
    MapOverlayStyle style, {
    required bool buildings3d,
    ({String sourceId, String sourceLayer})? buildingsSource,
  }) async {
    _overlaysReady = false;
    _style = style;
    _buildings3d = buildings3d;
    _buildingsSource = buildingsSource;
    _buildingsLayerAdded = false;
    // Areas first, then places: the route and markers are drawn above.
    await _controller.addGeoJsonSource(
      _areasSource,
      MapOverlayGeoJson.areas(_areas),
    );
    // Overlapping bands add up, so the nearest area looks the strongest.
    await _controller.addFillLayer(
      _areasSource,
      _areasLayer,
      FillLayerProperties(
        fillColor: _hex(style.route),
        fillOpacity: 0.16,
        fillOutlineColor: _hex(style.routeCasing),
      ),
      enableInteraction: false,
    );
    // Bus routes, under the places and the route being planned.
    await _controller.addGeoJsonSource(
      _linesSource,
      MapOverlayGeoJson.lines(_lines),
    );
    await _controller.addLineLayer(
      _linesSource,
      'navia-lines-casing',
      LineLayerProperties(
        lineColor: _hex(style.markerStroke),
        lineWidth: _zoomWidth(base: 5, max: 11),
        lineJoin: 'round',
        lineCap: 'round',
      ),
      enableInteraction: false,
    );
    await _controller.addLineLayer(
      _linesSource,
      'navia-lines',
      LineLayerProperties(
        lineColor: ['get', 'color'],
        lineWidth: _zoomWidth(base: 3, max: 7),
        lineJoin: 'round',
        lineCap: 'round',
      ),
      enableInteraction: false,
    );
    _imagesInStyle.clear();
    await _addMissingImages();
    // Arrows along the line show which way the buses run.
    await _controller.addSymbolLayer(
      _linesSource,
      'navia-lines-arrows',
      const SymbolLayerProperties(
        symbolPlacement: 'line',
        symbolSpacing: 110,
        iconImage: MapLine.arrowImageId,
        iconSize: 0.42,
        iconAllowOverlap: true,
        iconIgnorePlacement: true,
      ),
      enableInteraction: false,
    );
    await _controller.addGeoJsonSource(
      _placeColumnsSource,
      MapOverlayGeoJson.placeColumns(_places),
    );
    // Small colored columns under the markers, visible when the map is
    // tilted; seen from above they hide under the marker.
    await _controller.addFillExtrusionLayer(
      _placeColumnsSource,
      _placeColumnsLayer,
      const FillExtrusionLayerProperties(
        fillExtrusionColor: ['get', 'color'],
        fillExtrusionHeight: [
          'case',
          ['get', 'selected'],
          36,
          22,
        ],
        fillExtrusionOpacity: 0.9,
      ),
      minzoom: 15,
      enableInteraction: false,
    );
    await _controller.addGeoJsonSource(
      _placesSource,
      MapOverlayGeoJson.places(_places),
    );
    await _controller.addSymbolLayer(
      _placesSource,
      _placesLayer,
      SymbolLayerProperties(
        iconImage: ['get', 'image'],
        // Zoom must be the outermost input of the expression.
        iconSize: [
          'interpolate',
          ['linear'],
          ['zoom'],
          13,
          [
            'case',
            ['get', 'selected'],
            0.62,
            0.42,
          ],
          17,
          [
            'case',
            ['get', 'selected'],
            0.85,
            0.62,
          ],
        ],
        // Every place keeps its marker; only colliding names are hidden,
        // which keeps dense areas readable.
        iconAllowOverlap: true,
        iconIgnorePlacement: true,
        // From afar only the selected places are named, such as the two
        // ends of a bus line.
        textField: [
          'step',
          ['zoom'],
          [
            'case',
            ['get', 'selected'],
            ['get', 'name'],
            '',
          ],
          14.5,
          ['get', 'name'],
        ],
        textFont: [_labelFont],
        textSize: 12,
        textAnchor: 'top',
        textOffset: [0, 1.5],
        textMaxWidth: 8,
        textOptional: true,
        textColor: _hex(style.placeLabel),
        textHaloColor: _hex(style.placeLabelHalo),
        textHaloWidth: 1.5,
        // The selected place is drawn on top and keeps its label.
        symbolSortKey: [
          'case',
          ['get', 'selected'],
          0,
          1,
        ],
      ),
      enableInteraction: false,
    );
    await _controller.addGeoJsonSource(
      _routeSource,
      MapOverlayGeoJson.route(_route),
    );
    await _controller.addLineLayer(
      _routeSource,
      _routeCasingLayer,
      LineLayerProperties(
        lineColor: _hex(style.routeCasing),
        lineWidth: _zoomWidth(base: 6, max: 14),
        lineJoin: 'round',
        lineCap: 'round',
      ),
      enableInteraction: false,
    );
    await _controller.addLineLayer(
      _routeSource,
      'navia-route-line',
      LineLayerProperties(
        lineColor: _hex(style.route),
        lineWidth: _zoomWidth(base: 3.5, max: 9),
        lineJoin: 'round',
        lineCap: 'round',
      ),
      enableInteraction: false,
    );
    await _controller.addGeoJsonSource(
      _markerSource,
      MapOverlayGeoJson.markers(_markers),
    );
    await _controller.addCircleLayer(
      _markerSource,
      'navia-markers',
      CircleLayerProperties(
        circleRadius: [
          'match',
          ['get', 'kind'],
          MapMarkerKind.selection.name,
          7,
          MapMarkerKind.destination.name,
          10,
          8,
        ],
        circleColor: [
          'match',
          ['get', 'kind'],
          MapMarkerKind.origin.name,
          _hex(style.origin),
          MapMarkerKind.destination.name,
          _hex(style.destination),
          _hex(style.selection),
        ],
        circleStrokeWidth: 3,
        circleStrokeColor: _hex(style.markerStroke),
      ),
      enableInteraction: false,
    );

    // Vehicles: a dot from afar, a small 3D bus from close by.
    await _controller.addGeoJsonSource(
      _vehicleBodiesSource,
      MapOverlayGeoJson.vehicleBodies(_vehicles),
    );
    await _controller.addFillExtrusionLayer(
      _vehicleBodiesSource,
      'navia-vehicle-bodies',
      const FillExtrusionLayerProperties(
        fillExtrusionColor: ['get', 'color'],
        fillExtrusionHeight: 3.2,
        fillExtrusionBase: 0.3,
        fillExtrusionOpacity: 0.95,
      ),
      minzoom: 15,
      enableInteraction: false,
    );
    await _controller.addGeoJsonSource(
      _vehiclePointsSource,
      MapOverlayGeoJson.vehiclePoints(_vehicles),
    );
    await _controller.addCircleLayer(
      _vehiclePointsSource,
      'navia-vehicle-points',
      CircleLayerProperties(
        circleRadius: 8,
        circleColor: ['get', 'color'],
        circleStrokeWidth: 2.5,
        circleStrokeColor: _hex(style.markerStroke),
      ),
      maxzoom: 15,
      enableInteraction: false,
    );

    final layerIds = (await _controller.getLayerIds()).whereType<String>();
    _styleHasBuildings3d = layerIds.contains(_styleBuildingsLayer);
    // OpenMapTiles-based styles name POI label layers "poi_*".
    _poiLayers = [
      for (final id in layerIds)
        if (id.startsWith('poi')) id,
    ];
    _overlaysReady = true;
    // Images may have arrived while the layers were being installed.
    await _addMissingImages();
    await _applyBuildingsLayer();
    if (!_stylePoisVisible) await _applyStylePoisVisibility();
  }

  /// Route width that grows with zoom, so the line stays readable when the
  /// whole route is framed and does not hide streets when zoomed in.
  static List<Object> _zoomWidth({required double base, required double max}) =>
      [
        'interpolate',
        ['linear'],
        ['zoom'],
        10,
        base,
        18,
        max,
      ];

  @override
  Future<void> setBuildings3d(bool enabled) async {
    _buildings3d = enabled;
    await _applyBuildingsLayer();
    await _controller.animateCamera(
      CameraUpdate.tiltTo(enabled ? _pitch3d : 0),
      duration: _cameraDuration,
    );
  }

  /// Adds or removes Navia's extrusion layer. Heights come only from the
  /// tile data; buildings without height information stay flat.
  Future<void> _applyBuildingsLayer() async {
    final source = _buildingsSource;
    final style = _style;
    if (!_overlaysReady || _styleHasBuildings3d) return;
    if (_buildings3d && !_buildingsLayerAdded) {
      if (source == null || style == null) return;
      await _controller.addFillExtrusionLayer(
        source.sourceId,
        _buildingsLayer,
        FillExtrusionLayerProperties(
          fillExtrusionColor: _hex(style.buildings),
          fillExtrusionHeight: ['get', 'render_height'],
          fillExtrusionBase: ['get', 'render_min_height'],
          fillExtrusionOpacity: 0.8,
        ),
        sourceLayer: source.sourceLayer,
        minzoom: 14,
        filter: [
          '!',
          ['has', 'hide_3d'],
        ],
        // Keeps areas, places, the route and markers above the buildings.
        belowLayerId: _areasLayer,
        enableInteraction: false,
      );
      _buildingsLayerAdded = true;
    } else if (!_buildings3d && _buildingsLayerAdded) {
      await _controller.removeLayer(_buildingsLayer);
      _buildingsLayerAdded = false;
    }
  }

  @override
  Future<MapPoi?> poiAt(Offset screenPoint) async {
    if (_poiLayers.isEmpty) return null;
    final features = await _controller.queryRenderedFeaturesInRect(
      Rect.fromCenter(
        center: screenPoint,
        width: _tapTolerance * 2,
        height: _tapTolerance * 2,
      ),
      _poiLayers,
      null,
    );
    return MapFeatureParser.firstPoi(features);
  }

  @override
  Future<String?> placeKeyAt(Offset screenPoint) async {
    if (!_overlaysReady || _places.isEmpty) return null;
    final features = await _controller.queryRenderedFeaturesInRect(
      Rect.fromCenter(
        center: screenPoint,
        width: _tapTolerance * 2,
        height: _tapTolerance * 2,
      ),
      [_placesLayer],
      null,
    );
    return MapFeatureParser.firstPlaceKey(features);
  }

  @override
  Future<void> showPlaces(List<MapPlace> places) async {
    if (listEquals(places, _places)) return;
    _places = places;
    if (!_overlaysReady) return;
    await _controller.setGeoJsonSource(
      _placesSource,
      MapOverlayGeoJson.places(places),
    );
    await _controller.setGeoJsonSource(
      _placeColumnsSource,
      MapOverlayGeoJson.placeColumns(places),
    );
  }

  @override
  Future<void> showLines(List<MapLine> lines) async {
    _lines = lines;
    if (!_overlaysReady) return;
    await _controller.setGeoJsonSource(
      _linesSource,
      MapOverlayGeoJson.lines(lines),
    );
  }

  @override
  Future<void> showVehicles(List<MapVehicle> vehicles) async {
    _vehicles = vehicles;
    if (!_overlaysReady) return;
    await _controller.setGeoJsonSource(
      _vehicleBodiesSource,
      MapOverlayGeoJson.vehicleBodies(vehicles),
    );
    await _controller.setGeoJsonSource(
      _vehiclePointsSource,
      MapOverlayGeoJson.vehiclePoints(vehicles),
    );
  }

  @override
  Future<void> setPlaceImages(Map<String, Uint8List> images) async {
    _placeImages = images;
    if (_overlaysReady) await _addMissingImages();
  }

  Future<void> _addMissingImages() async {
    for (final MapEntry(:key, :value) in _placeImages.entries) {
      if (_imagesInStyle.add(key)) await _controller.addImage(key, value);
    }
  }

  @override
  Future<void> showAreas(List<MapArea> areas) async {
    _areas = areas;
    if (!_overlaysReady) return;
    await _controller.setGeoJsonSource(
      _areasSource,
      MapOverlayGeoJson.areas(areas),
    );
  }

  @override
  Future<void> setStylePoisVisible(bool visible) async {
    if (visible == _stylePoisVisible) return;
    _stylePoisVisible = visible;
    if (_overlaysReady) await _applyStylePoisVisibility();
  }

  Future<void> _applyStylePoisVisibility() async {
    for (final layer in _poiLayers) {
      await _controller.setLayerVisibility(layer, _stylePoisVisible);
    }
  }

  @override
  Future<({GeoBounds bounds, double zoom})?> viewport() async {
    final region = await _controller.getVisibleRegion();
    final camera = await _controller.queryCameraPosition();
    if (camera == null) return null;
    final bounds = GeoBounds.tryCreate(
      south: region.southwest.latitude,
      west: region.southwest.longitude,
      north: region.northeast.latitude,
      east: region.northeast.longitude,
    );
    return bounds == null ? null : (bounds: bounds, zoom: camera.zoom);
  }

  @override
  Future<void> resetBearing() => _controller.animateCamera(
    CameraUpdate.bearingTo(0),
    duration: _cameraDuration,
  );

  @override
  Future<void> moveTo(
    GeoPoint target, {
    double? zoom,
    bool animated = true,
  }) async {
    final latLng = toLatLng(target);
    final update = zoom == null
        ? CameraUpdate.newLatLng(latLng)
        : CameraUpdate.newLatLngZoom(latLng, zoom);
    if (animated) {
      await _controller.animateCamera(update, duration: _cameraDuration);
    } else {
      await _controller.moveCamera(update);
    }
  }

  @override
  Future<void> follow(
    GeoPoint target, {
    required double zoom,
    double? bearing,
  }) async {
    final current = await _controller.queryCameraPosition();
    await _controller.animateCamera(
      CameraUpdate.newCameraPosition(
        CameraPosition(
          target: toLatLng(target),
          zoom: zoom,
          bearing: bearing ?? current?.bearing ?? 0,
          tilt: current?.tilt ?? 0,
        ),
      ),
      duration: const Duration(milliseconds: 600),
    );
  }

  @override
  Future<void> fitBounds(
    List<GeoPoint> points, {
    EdgeInsets padding = EdgeInsets.zero,
  }) async {
    if (points.isEmpty) return;
    var south = points.first.latitude, north = south;
    var west = points.first.longitude, east = west;
    for (final point in points) {
      south = math.min(south, point.latitude);
      north = math.max(north, point.latitude);
      west = math.min(west, point.longitude);
      east = math.max(east, point.longitude);
    }
    await _controller.animateCamera(
      CameraUpdate.newLatLngBounds(
        LatLngBounds(
          southwest: LatLng(south, west),
          northeast: LatLng(north, east),
        ),
        left: padding.left,
        top: padding.top,
        right: padding.right,
        bottom: padding.bottom,
      ),
      duration: _cameraDuration,
    );
  }

  @override
  Future<void> showUserLocation(
    GeoPoint point, {
    double? accuracyMeters,
    double? headingDegrees,
  }) async {
    try {
      await _controller.updateManualLocation(
        ManualLocationUpdate(
          target: toLatLng(point),
          horizontalAccuracy: accuracyMeters,
          bearing: headingDegrees,
        ),
      );
    } on PlatformException catch (error) {
      // The indicator is cosmetic: the next position update retries it.
      debugPrint('[map] could not show the user location: $error');
    }
  }

  @override
  Future<void> showRoute(List<GeoPoint> geometry) async {
    if (identical(geometry, _route)) return;
    _route = geometry;
    if (!_overlaysReady) return;
    await _controller.setGeoJsonSource(
      _routeSource,
      MapOverlayGeoJson.route(geometry),
    );
  }

  @override
  Future<void> showMarkers(List<MapMarker> markers) async {
    if (listEquals(markers, _markers)) return;
    _markers = markers;
    if (!_overlaysReady) return;
    await _controller.setGeoJsonSource(
      _markerSource,
      MapOverlayGeoJson.markers(markers),
    );
  }

  static String _hex(Color color) =>
      '#${(color.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';
}
