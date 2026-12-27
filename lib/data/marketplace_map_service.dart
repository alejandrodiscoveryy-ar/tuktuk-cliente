part of '../main.dart';

class MarketplaceMapPoint {
  const MarketplaceMapPoint({
    required this.label,
    required this.lat,
    required this.lon,
    this.category,
    this.distanceKm,
    this.source,
  });

  final String label;
  final double lat;
  final double lon;
  final String? category;
  final double? distanceKm;
  final String? source;

  LatLng get latLng => LatLng(lat, lon);
  Map<String, dynamic> toMap() => {'lat': lat, 'lon': lon};
  Map<String, dynamic> toWaypoint() => {...toMap(), 'label': label};

  factory MarketplaceMapPoint.fromMap(Map value) => MarketplaceMapPoint(
        label: value['label']?.toString() ?? 'Ubicación seleccionada',
        lat: (value['lat'] as num).toDouble(),
        lon: (value['lon'] as num).toDouble(),
        category: value['category']?.toString(),
        source: value['source']?.toString(),
        distanceKm: value['distance_km'] is num
            ? (value['distance_km'] as num).toDouble()
            : null,
      );
}

class MarketplaceRouteQuote {
  const MarketplaceRouteQuote({
    required this.distanceKm,
    required this.durationSeconds,
    required this.routePoints,
    required this.routeToken,
    required this.prices,
    this.routeWaypoints = const [],
  });

  final double distanceKm;
  final int durationSeconds;
  final List<MarketplaceMapPoint> routePoints;
  final String routeToken;
  final Map<String, dynamic> prices;
  // Empty for legacy two-point quotes. The gateway echoes the signed sequence.
  final List<MarketplaceMapPoint> routeWaypoints;

  bool matchesWaypoints(List<MarketplaceMapPoint> selected) =>
      routeWaypoints.length == selected.length &&
      List.generate(selected.length, (i) => i).every((i) =>
          routeWaypoints[i].lat == selected[i].lat &&
          routeWaypoints[i].lon == selected[i].lon &&
          routeWaypoints[i].label == selected[i].label);

  factory MarketplaceRouteQuote.fromMap(Map value) => MarketplaceRouteQuote(
        distanceKm: (value['distance_km'] as num).toDouble(),
        durationSeconds: (value['duration_seconds'] as num).round(),
        routePoints: (value['route_points'] as List)
            .map((item) => MarketplaceMapPoint.fromMap(item as Map))
            .toList(growable: false),
        routeToken: value['route_token'] as String,
        routeWaypoints: (value['route_waypoints'] as List? ?? const [])
            .map((item) => MarketplaceMapPoint.fromMap(item as Map))
            .toList(growable: false),
        prices: Map<String, dynamic>.from(value['prices'] as Map),
      );
}

String? marketplaceMapboxStylePath(Object? raw) {
  final text = raw?.toString().trim() ?? '';
  const prefix = 'mapbox://styles/';
  final path = text.startsWith(prefix) ? text.substring(prefix.length) : text;
  return RegExp(r'^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$').hasMatch(path)
      ? path
      : null;
}


// A compatibility declaration, never authentication. The gateway independently
// determines real vehicle eligibility, tariff, ownership and publication.
@visibleForTesting
Map<String, dynamic> marketplaceMapGatewayBody(
  String operation,
  Map<String, dynamic> arguments, {
  bool comfortClientCapable = kIsWeb,
}) => {
  'operation': operation,
  for (final entry in arguments.entries)
    if (entry.key != 'operation' && entry.key != 'comfort_client_capable')
      entry.key: entry.value,
  if (comfortClientCapable &&
      const {'route_quote', 'price_quote', 'create_request'}.contains(operation))
    'comfort_client_capable': true,
};

class MarketplaceMapService {
  MarketplaceMapService(this._client);
  final SupabaseClient _client;

  static String _publicToken =
      const String.fromEnvironment('MAPBOX_PUBLIC_TOKEN');
  static String _mapStyle = 'mapbox/dark-v11';
  static int _tileSize = 256;

  // Cambios publicos de estilo/token: redibujar sin perder el estado del cliente.
  static final ValueNotifier<int> publicVisualRevision = ValueNotifier<int>(0);

  static String get publicToken => _publicToken;

  static String get vectorStyleUri =>
      'mapbox://styles/$_mapStyle';

  static String get tileUrlTemplate =>
      'https://api.mapbox.com/styles/v1/$_mapStyle/tiles/$_tileSize/{z}/{x}/{y}?access_token=$_publicToken';

  // The administrator can store either owner/style or mapbox://styles/owner/style.
  // This config contains only the public map style and token, never admin layers.
  static bool applyPublicVisualCapability(Map item) {
    if (item['capability'] != 'map_visual' ||
        item['enabled'] != true || item['provider_code'] != 'mapbox') {
      return false;
    }

    final token = item['public_token']?.toString().trim() ?? '';
    if (token.isNotEmpty) _publicToken = token;

    final config = item['config'];
    final fallback = item['public_config'];
    final preferred = config is Map ? config['style'] : null;
    final fallbackStyle = fallback is Map ? fallback['style'] : null;
    final style = marketplaceMapboxStylePath(preferred) ??
        marketplaceMapboxStylePath(fallbackStyle);
    if (style != null) _mapStyle = style;

    final sizeValue = config is Map && config['tile_size'] != null
        ? config['tile_size']
        : fallback is Map ? fallback['tile_size'] : null;
    final size = sizeValue is num
        ? sizeValue.toInt()
        : int.tryParse('$sizeValue');
    if (size == 256 || size == 512) _tileSize = size!;
    return true;
  }


  static const _publicVisualCacheKey = 'map-public-visual-v1';
  static const _publicVisualCacheTtl = Duration(minutes: 10);
  static Future<void>? _publicVisualInFlight;

  @visibleForTesting
  static Map? freshPublicVisualCache(Object? value, DateTime now) {
    if (value is! Map) return null;
    final savedAt = DateTime.tryParse('${value['saved_at']}');
    final capability = value['capability'];
    if (savedAt == null || capability is! Map) return null;
    final age = now.difference(savedAt);
    if (age.isNegative || age >= _publicVisualCacheTtl) return null;
    if (capability['capability'] != 'map_visual' ||
        capability['enabled'] != true || capability['provider_code'] != 'mapbox') return null;
    return capability;
  }

  static Future<void> loadPublicConfiguration(SupabaseClient client) {
    final pending = _publicVisualInFlight;
    if (pending != null) return pending;
    final future = _loadPublicConfigurationOnce(client);
    _publicVisualInFlight = future;
    return future.whenComplete(() {
      if (identical(_publicVisualInFlight, future)) _publicVisualInFlight = null;
    });
  }

  static Future<void> _loadPublicConfigurationOnce(SupabaseClient client) async {
    final previousToken = _publicToken;
    final previousStyle = _mapStyle;
    final previousTileSize = _tileSize;
    try {
      Map? cached;
      try {
        cached = freshPublicVisualCache(
          Hive.box(_metaBox).get(_publicVisualCacheKey), DateTime.now().toUtc());
      } catch (_) { /* storage is optional */ }
      if (cached != null && applyPublicVisualCapability(cached)) return;
      final value = await client.rpc(
        'get_public_marketplace_map_capabilities_by_slug',
        params: {'target_project_slug': 'tuktuk-control'},
      ).timeout(const Duration(seconds: 8));
      if (value is! Map || value['capabilities'] is! List) return;
      for (final item in value['capabilities'] as List) {
        if (item is Map && applyPublicVisualCapability(item)) {
          // Only cache the anonymous cosmetic configuration, not the response,
          // session, fares, live fleet, permission or job state.
          try {
            await Hive.box(_metaBox).put(_publicVisualCacheKey, {
              'saved_at': DateTime.now().toUtc().toIso8601String(),
              'capability': {
                'capability': 'map_visual', 'enabled': true, 'provider_code': 'mapbox',
                if (_publicToken.startsWith('pk.')) 'public_token': _publicToken,
                'config': {'style': _mapStyle, 'tile_size': _tileSize},
              },
            });
          } catch (_) { /* cache failures do not block the map */ }
          break;
        }
      }
    } catch (_) {
      // El mapa usa el token publico integrado; un fallo de red no bloquea la app.
    } finally {
      if (_publicToken != previousToken || _mapStyle != previousStyle ||
          _tileSize != previousTileSize) publicVisualRevision.value++;
    }
  }

  Future<dynamic> _invoke(
      String operation, Map<String, dynamic> arguments) async {
    final response = await _client.functions.invoke(
      'marketplace-map-gateway',
      body: marketplaceMapGatewayBody(operation, arguments),
    );
    final body = response.data;
    if (body is! Map || body['error'] != null) {
      throw StateError(
          body is Map ? '${body['error']}' : 'MAP_GATEWAY_INVALID');
    }
    return body['data'];
  }

  Future<List<MarketplaceMapPoint>> search(
    String query, {
    MarketplaceMapPoint? proximity,
  }) async {
    final data = await _invoke('geocode', {
      'query': query,
      if (proximity != null) 'proximity': proximity.toMap(),
    });
    return (data as List)
        .map((item) => MarketplaceMapPoint.fromMap(item as Map))
        .toList(growable: false);
  }

  Future<MarketplaceMapPoint> reverse(MarketplaceMapPoint point) async =>
      MarketplaceMapPoint.fromMap(await _invoke('reverse_geocode', {
        'point': point.toMap(),
      }) as Map);

  Future<MarketplaceRouteQuote> route({
    required MarketplaceMapPoint origin,
    required MarketplaceMapPoint destination,
    required Map<String, dynamic> pricing,
  }) async =>
      MarketplaceRouteQuote.fromMap(await _invoke('route_quote', {
        'origin': origin.toMap(),
        'destination': destination.toMap(),
        'pricing': pricing,
      }) as Map);

  Future<MarketplaceRouteQuote> reprice({
    required MarketplaceMapPoint origin,
    required MarketplaceMapPoint destination,
    required String routeToken,
    required Map<String, dynamic> pricing,
  }) async =>
      MarketplaceRouteQuote.fromMap(await _invoke('price_quote', {
        'origin': origin.toMap(),
        'destination': destination.toMap(),
        'route_token': routeToken,
        'pricing': pricing,
      }) as Map);

  Future<MarketplaceCustomerRequestDraft> create({
    required MarketplaceMapPoint origin,
    required MarketplaceMapPoint destination,
    required String routeToken,
    required Map<String, dynamic> params,
  }) async {
    final result = await _invoke('create_request', {
      'origin': origin.toMap(),
      'destination': destination.toMap(),
      'route_token': routeToken,
      'params': params,
    });
    return MarketplaceCustomerRequestDraft.fromMap(
        (result as List).first as Map);
  }
}
