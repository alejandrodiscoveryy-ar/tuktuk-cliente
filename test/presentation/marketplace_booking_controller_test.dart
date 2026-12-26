import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:tuktuk_cliente/main.dart';

class FakeMapService extends MarketplaceMapService {
  FakeMapService(super.client);

  int routeCalls = 0;
  bool ignoreWaypoints = false;
  Map<String, dynamic>? lastRoutePricing;
  int priceCalls = 0;
  bool rejectComfort = false;
  Map<String, dynamic>? lastRepricePricing;
  int createCalls = 0;
  Map<String, dynamic>? lastCreateParams;

  @override
  Future<MarketplaceRouteQuote> route({
    required MarketplaceMapPoint origin,
    required MarketplaceMapPoint destination,
    required Map<String, dynamic> pricing,
  }) async {
    routeCalls++;
    lastRoutePricing = Map<String, dynamic>.from(pricing);
    final stops = ignoreWaypoints
        ? <MarketplaceMapPoint>[]
        : (pricing['route_waypoints'] as List? ?? const [])
            .map((point) => MarketplaceMapPoint.fromMap(point as Map)).toList();

    final amount = (stops.isEmpty ? 3900 : 5700) + (pricing['urgent'] == true ? 1000 : 0);
    return MarketplaceRouteQuote(
      distanceKm: stops.isEmpty ? 9 : 15,
      durationSeconds: stops.isEmpty ? 1200 : 1800,
      routePoints: stops,
      routeWaypoints: stops,
      routeToken: 'signed',
      prices: {
        'passenger': {
          'recommended_price': amount,
        },
        'passenger_by_category': {
          'motorcycle': {
            'recommended_price': amount,
          },
          'light_car': {'recommended_price': amount + 800, 'currency': 'CUP'},
          'comfort': {'recommended_price': amount + 1500, 'currency': 'CUP'},
        },
      },
    );
  }

  @override
  Future<MarketplaceRouteQuote> reprice({
    required MarketplaceMapPoint origin,
    required MarketplaceMapPoint destination,
    required String routeToken,
    required Map<String, dynamic> pricing,
  }) async {
    priceCalls++;
    lastRepricePricing = Map<String, dynamic>.from(pricing);
    if (rejectComfort && pricing['vehicle_category_code'] == 'comfort') {
      throw StateError('COMFORT_NOT_AVAILABLE');
    }

    final hasStops = (pricing['route_waypoints'] as List? ?? const []).isNotEmpty;
    final price = (hasStops ? 5700 : 3900) + (pricing['urgent'] == true ? 1000 : 0);

    return MarketplaceRouteQuote(
      distanceKm: 9,
      durationSeconds: 1200,
      routePoints: const [],
      routeToken: routeToken,
      routeWaypoints: (pricing['route_waypoints'] as List? ?? const [])
          .map((point) => MarketplaceMapPoint.fromMap(point as Map)).toList(),
      prices: {
        'passenger': {
          'recommended_price': price,
        },
        'passenger_by_category': {
          'motorcycle': {
            'recommended_price': price,
          },
          'light_car': {'recommended_price': price + 800, 'currency': 'CUP'},
          'comfort': {'recommended_price': price + 1500, 'currency': 'CUP'},
        },
      },
    );
  }

  @override
  Future<MarketplaceCustomerRequestDraft> create({
    required MarketplaceMapPoint origin,
    required MarketplaceMapPoint destination,
    required String routeToken,
    required Map<String, dynamic> params,
  }) async {
    createCalls++;
    lastCreateParams = Map<String, dynamic>.from(params);

    return const MarketplaceCustomerRequestDraft(
      jobId: 'job',
      serviceRequestId: 'request',
      status: 'requested',
      recommendedPrice: 3900,
      minimumPrice: 1200,
      lowPriceWarningThreshold: 0,
      currency: 'CUP',
      pricingVersion: 'test',
      pricingBreakdown: {},
    );
  }
}

Future<void> waitForVerifiedRoute(
  CustomerBookingFlowController flow,
) async {
  for (var attempt = 0; attempt < 20; attempt++) {
    if (flow.route != null && !flow.loading) {
      return;
    }

    await Future<void>.delayed(Duration.zero);
  }

  fail('La ruta no quedó disponible dentro del tiempo esperado.');
}

void main() {
  late SupabaseClient client;
  late FakeMapService map;
  late CustomerBookingFlowController flow;

  const origin = MarketplaceMapPoint(
    label: 'Origen',
    lat: 23.1,
    lon: -82.3,
  );

  const destination = MarketplaceMapPoint(
    label: 'Destino',
    lat: 23.2,
    lon: -82.4,
  );

  setUp(() {
    client = SupabaseClient(
      'https://example.supabase.co',
      'test-key',
    );

    map = FakeMapService(client);

    flow = CustomerBookingFlowController(
      map,
      MarketplaceCustomerService(client),
      const MarketplaceCustomerSessionSnapshot(
        sessionId: 'session',
        customerId: 'customer',
        token: 'token',
      ),
      comfortClientCapable: true,
    );
    flow.publicationReady = true;
    flow.publishedServices = const ['passenger', 'courier', 'cargo'];
    flow.publishedCategoriesByService = {
      'passenger': marketplacePassengerVehicleCategories,
      'courier': marketplaceCargoCourierVehicleCategories,
      'cargo': marketplaceCargoCourierVehicleCategories,
    };
  });

  tearDown(() {
    flow.dispose();
  });

  test('comparison never publishes and keeps only compatible public CUP fares', () {
    flow.publishedPassengerCategories = const [
      'tricycle', 'light_car', 'motorcycle', 'comfort', 'bicitaxi', 'other',
    ];
    flow.route = const MarketplaceRouteQuote(
      distanceKm: 9, durationSeconds: 1200, routePoints: [], routeToken: 'signed',
      prices: {
        'passenger_by_category': {
          'motorcycle': {'recommended_price': 220},
          'light_car': {'recommended_price': 420},
          'tricycle': {'recommended_price': 300},
          'comfort': {'recommended_price': 'NaN'},
          'other': {'recommended_price': 30, 'currency': 'USD'},
          'bicitaxi': {'recommended_price': 0},
          'van': {'recommended_price': 500},
        },
      },
    );
    expect(flow.alternativesFor('light_car'), {'tricycle': 300, 'motorcycle': 220});
    flow.passengerCount = 2;
    expect(flow.alternativesFor('light_car'), {'tricycle': 300});
    flow.publicationReady = false;
    expect(flow.alternativesFor('light_car'), isEmpty);
    expect(map.createCalls, 0);
  });

  test('only the exact missing versioned catalog RPC can fall back to legacy', () {
    expect(marketplaceComfortCatalogMissing(const PostgrestException(
      code: 'PGRST202',
      message: 'Could not find public.list_marketplace_published_modalities_v2 in the schema cache',
    )), isTrue);
    expect(marketplaceComfortCatalogMissing(const PostgrestException(
      code: '42501', message: 'list_marketplace_published_modalities_v2 denied',
    )), isFalse);
    expect(marketplaceComfortCatalogMissing(const PostgrestException(
      code: 'PGRST202', message: 'Different function missing',
    )), isFalse);
    expect(marketplaceComfortCatalogMissing(StateError('offline')), isFalse);
  });

  test('only capable WebApp requests carry the version marker at the gateway entry', () {
    for (final op in ['route_quote', 'price_quote', 'create_request']) {
      final arguments = <String, dynamic>{
        'pricing': {'vehicle_category_code': 'comfort'},
        'params': {'target_vehicle_category_code': 'comfort'},
      };
      final web = marketplaceMapGatewayBody(op, arguments, comfortClientCapable: true);
      expect(web['operation'], op);
      expect(web['comfort_client_capable'], isTrue);
      expect(web['pricing'], arguments['pricing']);
      expect(web['params'], arguments['params']);
      final native = marketplaceMapGatewayBody(
          op, {...arguments, 'comfort_client_capable': true},
          comfortClientCapable: false);
      expect(native.containsKey('comfort_client_capable'), isFalse);
    }
    expect(marketplaceMapGatewayBody('geocode', {}, comfortClientCapable: true)
        .containsKey('comfort_client_capable'), isFalse);
  });

  test('publish carries Confort capability only from current WebApp, preserving the exact job and session', () {
    const params = <String, dynamic>{
      'target_session_id': 'session',
      'target_session_token': 'token',
      'target_job_id': 'job',
      'target_final_price': 5400,
      'target_idempotency_key': 'fixture-idempotency',
    };
    final web = marketplaceCustomerGatewayBody('publish', params, comfortClientCapable: true);
    expect(web['operation'], 'publish');
    expect(web['params'], params);
    expect(web['comfort_client_capable'], isTrue);
    final native = marketplaceCustomerGatewayBody('publish', params, comfortClientCapable: false);
    expect(native['params'], params);
    expect(native.containsKey('comfort_client_capable'), isFalse);
    expect(marketplaceCustomerGatewayBody('cancel', params, comfortClientCapable: true)
        .containsKey('comfort_client_capable'), isFalse);
  });

  CustomerBookingFlowController alternateFlow({
    bool capable = true, MarketplacePromoProfile? promo, Uri? uri,
  }) {
    final alternative = CustomerBookingFlowController(map, MarketplaceCustomerService(client),
      const MarketplaceCustomerSessionSnapshot(
        sessionId: 'session', customerId: 'customer', token: 'token'),
      promo: promo, comfortClientCapable: capable, entryUri: uri);
    alternative.publicationReady = true;
    alternative.publishedServices = const ['passenger'];
    alternative.publishedPassengerCategories = const ['light_car', 'comfort'];
    alternative.publishedCategoriesByService = {
      'passenger': const ['light_car', 'comfort'],
    };
    return alternative;
  }

  test('legacy or native context cannot select or create Confort from a stale catalog', () async {
    final legacy = alternateFlow(capable: false);
    addTearDown(legacy.dispose);
    legacy.passengerVehicleCategoryCode = 'light_car';
    expect(legacy.selectablePassengerCategories, ['light_car']);
    legacy.setPassengerVehicleCategory('comfort');
    expect(legacy.selectedVehicleCategoryCode, 'light_car');

    // A malformed restored Confort state still fails closed at submit.
    legacy.passengerVehicleCategoryCode = 'comfort';
    expect(legacy.selectedPrice, isNull);
    expect(legacy.comfortAvailabilityMessage, contains('versión web'));
    await expectLater(legacy.submit(), throwsA(isA<StateError>().having(
      (e) => e.message, 'message', 'COMFORT_CLIENT_VERSION_REQUIRED')));
    expect(map.createCalls, 0);
  });

  test('personal Impulsa context blocks Confort and retains selected promo attribution', () async {
    const profile = MarketplacePromoProfile(code: 'fixture-promo',
        name: 'Perfil de prueba', category: 'light_car', services: ['passenger']);
    final personal = alternateFlow(promo: profile);
    addTearDown(personal.dispose);
    expect(personal.selectablePassengerCategories, ['light_car']);
    personal.setPassengerVehicleCategory('comfort');
    expect(personal.selectedVehicleCategoryCode, 'light_car');
    personal.passengerVehicleCategoryCode = 'comfort';
    await expectLater(personal.submit(), throwsA(isA<StateError>().having(
      (e) => e.message, 'message', 'COMFORT_PROMO_UNAVAILABLE')));
    expect(personal.promo, same(profile));
    expect(personal.selectedVehicleCategoryCode, 'comfort');
    expect(map.createCalls, 0);
    personal.setPassengerVehicleCategory('light_car');
    personal.setOrigin(origin);
    personal.setDestination(destination);
    await waitForVerifiedRoute(personal);
    await personal.submit();
    expect(map.lastCreateParams?['target_vehicle_category_code'], 'light_car');
    expect(map.lastCreateParams?['target_promo_code'], profile.code);
  });

  test('ally context blocks Confort but preserves an explicitly chosen Auto ally attribution', () async {
    final ally = alternateFlow(uri: Uri.parse('https://example.test/?aliado=aliado-prueba'));
    addTearDown(ally.dispose);
    ally.passengerVehicleCategoryCode = 'light_car';
    expect(ally.selectablePassengerCategories, ['light_car']);
    ally.setPassengerVehicleCategory('comfort');
    expect(ally.selectedVehicleCategoryCode, 'light_car');
    ally.passengerVehicleCategoryCode = 'comfort';
    await expectLater(ally.submit(), throwsA(isA<StateError>().having(
      (e) => e.message, 'message', 'COMFORT_PROMO_UNAVAILABLE')));
    expect(ally.selectedVehicleCategoryCode, 'comfort');
    expect(map.createCalls, 0);
    ally.setPassengerVehicleCategory('light_car');
    ally.setOrigin(origin);
    ally.setDestination(destination);
    await waitForVerifiedRoute(ally);
    await ally.submit();
    expect(map.lastCreateParams?['target_vehicle_category_code'], 'light_car');
    expect(map.lastCreateParams?['target_ally_slug'], 'aliado-prueba');
  });

  test('server compatibility and referral rejection have specific messages', () {
    expect(marketplaceComfortAvailabilityError(StateError('COMFORT_PROMO_UNAVAILABLE')),
      contains('Tu enlace se conserva'));
    expect(marketplaceComfortAvailabilityError(StateError('COMFORT_CLIENT_VERSION_REQUIRED')),
      contains('versión web'));
    expect(marketplaceComfortAvailabilityError(StateError('OFFLINE')), isNull);
  });

  test('Confort uses its own CUP fare, keeps the commercial alias through quote and submit', () async {
    flow.publishedPassengerCategories = const ['motorcycle', 'light_car', 'comfort'];
    flow.setOrigin(origin);
    flow.setDestination(destination);
    await waitForVerifiedRoute(flow);
    expect(flow.selectablePassengerCategories, containsAll(['light_car', 'comfort']));
    expect(flow.vehiclePriceForCard('light_car'), {'recommended_price': 4700, 'currency': 'CUP'});
    flow.setPassengerVehicleCategory('comfort');
    await waitForVerifiedRoute(flow);
    expect(flow.selectedPrice?['recommended_price'], 5400);
    expect(map.lastRepricePricing?['vehicle_category_code'], 'comfort');
    expect(flow.pricing['vehicle_category_code'], 'comfort');
    await flow.submit();
    expect(map.createCalls, 1);
    expect(map.lastCreateParams?['target_vehicle_category_code'], 'comfort');
    expect(map.lastCreateParams?['target_service_code'], 'passenger');
  });

  test('Confort hides on missing or invalid tariff and never borrows the Auto price', () async {
    flow.publishedPassengerCategories = const ['light_car', 'comfort'];
    flow.origin = origin;
    flow.destination = destination;
    flow.passengerVehicleCategoryCode = 'comfort';
    for (final row in [
      null, {'recommended_price': 'NaN', 'currency': 'CUP'},
      {'recommended_price': 0, 'currency': 'CUP'},
      {'recommended_price': 5400, 'currency': 'USD'},
      {'recommended_price': 5400},
    ]) {
      flow.route = MarketplaceRouteQuote(
        distanceKm: 9, durationSeconds: 1200, routePoints: const [],
        routeToken: 'signed',
        prices: {'passenger_by_category': {
          'light_car': {'recommended_price': 4700, 'currency': 'CUP'},
          'comfort': row,
        }},
      );
      expect(flow.selectablePassengerCategories, ['light_car']);
      expect(flow.selectedPrice, isNull);
      expect(flow.selectedVehicleCategoryCode, 'comfort');
      await expectLater(flow.submit(), throwsStateError);
    }
    expect(map.createCalls, 0);
  });

  test('Confort is not selectable for scheduled trips and a stale selection cannot submit', () async {
    flow.publishedPassengerCategories = const ['light_car', 'comfort'];
    flow.passengerVehicleCategoryCode = 'light_car';
    flow.scheduledFor = DateTime(2027, 1, 1, 12);
    flow.setPassengerVehicleCategory('comfort');
    expect(flow.selectablePassengerCategories, ['light_car']);
    expect(flow.selectedVehicleCategoryCode, 'light_car');
    // Simulate a restored, previously selected Confort request.
    flow.passengerVehicleCategoryCode = 'comfort';
    expect(flow.selectedPrice, isNull);
    expect(flow.comfortAvailabilityMessage, contains('inmediatos'));
    await expectLater(flow.submit(), throwsStateError);
    expect(map.createCalls, 0);
  });

  test('server revocation invalidates Confort, keeping Auto and requiring explicit new selection', () async {
    flow.publishedPassengerCategories = const ['motorcycle', 'light_car', 'comfort'];
    flow.setOrigin(origin);
    flow.setDestination(destination);
    await waitForVerifiedRoute(flow);
    flow.setPassengerVehicleCategory('comfort');
    await waitForVerifiedRoute(flow);
    map.rejectComfort = true;
    await flow.reprice();
    expect(flow.route, isNull);
    expect(flow.selectedPrice, isNull);
    expect(flow.selectedVehicleCategoryCode, 'comfort');
    expect(flow.selectablePassengerCategories, ['motorcycle', 'light_car']);
    expect(flow.error, contains('Confort no está disponible'));
    await expectLater(flow.submit(), throwsStateError);
    expect(map.createCalls, 0);

    flow.setPassengerVehicleCategory('light_car');
    await waitForVerifiedRoute(flow);
    expect(flow.selectedVehicleCategoryCode, 'light_car');
    expect(flow.selectedPrice?['recommended_price'], 4700);
    await flow.submit();
    expect(map.lastCreateParams?['target_vehicle_category_code'], 'light_car');
  });

  test(
    'route waits for both points, origin change invalidates old route',
    () async {
      await flow.refreshRoute();
      expect(map.routeCalls, 0);

      flow.setOrigin(origin);

      await flow.refreshRoute();
      expect(map.routeCalls, 0);

      flow.setDestination(destination);
      await waitForVerifiedRoute(flow);

      expect(map.routeCalls, 1);
      expect(flow.route?.distanceKm, 9);

      flow.setOrigin(origin);

      expect(flow.route, isNull);
      expect(flow.destination, isNull);
    },
  );

  test(
    'passenger and urgency changes only reprice verified route',
    () async {
      // Este test prepara su propio estado.
      // No depende del test anterior.
      flow.setOrigin(origin);
      flow.setDestination(destination);

      await waitForVerifiedRoute(flow);

      expect(flow.route, isNotNull);
      expect(
        flow.selectedPrice?['recommended_price'],
        3900,
      );

      final routeCallsBeforeReprice = map.routeCalls;

      flow.passengerCount = 2;
      await flow.reprice();

      flow.urgent = true;
      await flow.reprice();

      expect(
        map.routeCalls,
        routeCallsBeforeReprice,
      );

      expect(map.priceCalls, 2);
      expect(map.createCalls, 0);

      expect(
        flow.selectedPrice?['recommended_price'],
        4900,
      );

      await flow.submit();

      expect(map.createCalls, 1);
    },
  );
  test('la forma de pago viaja a la solicitud sin recalcular el precio y queda fija en reintentos', () async {
    flow.setOrigin(origin);
    flow.setDestination(destination);
    await waitForVerifiedRoute(flow);
    expect(flow.ridePaymentMethod, 'cash');
    final oldKey = flow.idempotencyKey;
    final oldPublishKey = flow.publishIdempotencyKey;
    final oldRoute = map.routeCalls;
    final oldReprice = map.priceCalls;
    flow.setRidePaymentMethod('transfer');
    expect(flow.ridePaymentMethod, 'transfer');
    expect(flow.idempotencyKey, isNot(oldKey));
    expect(flow.publishIdempotencyKey, isNot(oldPublishKey));
    expect(map.routeCalls, oldRoute);
    expect(map.priceCalls, oldReprice);
    expect(flow.selectedPrice?['recommended_price'], 3900);
    flow.setRidePaymentMethod('card');
    expect(flow.ridePaymentMethod, 'transfer');

    final requestKey = flow.idempotencyKey;
    await flow.submit();
    expect(map.lastCreateParams?['target_details']['ride_payment_method'], 'transfer');
    expect(flow.ridePaymentMethodLocked, isTrue);
    flow.setRidePaymentMethod('cash');
    await flow.submit();
    expect(map.lastCreateParams?['target_details']['ride_payment_method'], 'transfer');
    expect(map.lastCreateParams?['target_idempotency_key'], requestKey);

    flow.resetToStart();
    expect(flow.ridePaymentMethodLocked, isFalse);
    expect(flow.ridePaymentMethod, 'cash');
    flow.setOrigin(origin);
    flow.setDestination(destination);
    await waitForVerifiedRoute(flow);
    await flow.submit();
    expect(map.lastCreateParams?['target_details']['ride_payment_method'], 'cash');
  });

  test('volver al inicio limpia el borrador y renueva idempotencia', () async {
    flow.setOrigin(origin);
    flow.setDestination(destination);
    await waitForVerifiedRoute(flow);
    final oldIdempotency = flow.idempotencyKey;
    final oldPublishIdempotency = flow.publishIdempotencyKey;
    flow.stopCount = 2;
    flow.urgent = true;
    flow.note = 'Con equipaje';
    flow.scheduledFor = DateTime.utc(2027);

    flow.resetToStart();

    expect(flow.step, MarketplaceBookingStep.quote);
    expect(flow.origin, isNull);
    expect(flow.destination, isNull);
    expect(flow.route, isNull);
    expect(flow.stopCount, 0);
    expect(flow.urgent, isFalse);
    expect(flow.note, isEmpty);
    expect(flow.scheduledFor, isNull);
    expect(flow.idempotencyKey, isNot(oldIdempotency));
    expect(flow.publishIdempotencyKey, isNot(oldPublishIdempotency));
    expect(map.createCalls, 0);
  });

  test('cancelacion exige motivo cuando hay conductor asignado', () {
    const base = {
      'job_id': 'job',
      'final_price': 500,
      'currency': 'CUP',
    };
    final pending = MarketplaceCustomerJob.fromMap({
      ...base,
      'status': 'published',
    });
    final accepted = MarketplaceCustomerJob.fromMap({
      ...base,
      'status': 'accepted',
    });
    final assigned = MarketplaceCustomerJob.fromMap({
      ...base,
      'status': 'published',
      'driver_display_name': 'Conductor',
    });
    expect(pending.customerCanCancel, isTrue);
    expect(pending.customerCancellationRequiresReason, isFalse);
    expect(accepted.customerCancellationRequiresReason, isTrue);
    expect(assigned.customerCancellationRequiresReason, isTrue);
    for (final status in ['en_route', 'pickup']) {
      final beforeStart = MarketplaceCustomerJob.fromMap({
        ...base,
        'status': status,
      });
      expect(beforeStart.customerCanCancel, isTrue);
      expect(beforeStart.customerCancellationRequiresReason, isTrue);
    }
    final underway = MarketplaceCustomerJob.fromMap({
      ...base,
      'status': 'in_progress',
    });
    expect(underway.customerCanCancel, isFalse);
  });

  test('geolocated stops recalculate route and are submitted in order', () async {
    flow.setOrigin(origin);
    flow.setDestination(destination);
    await waitForVerifiedRoute(flow);
    const first = MarketplaceMapPoint(label:'Hospital González Coro',lat:23.13,lon:-82.39);
    const second = MarketplaceMapPoint(label:'Parque',lat:23.14,lon:-82.34);
    await flow.setWaypoints([first,second]);
    expect(flow.route?.distanceKm,15);
    expect(flow.priceWithoutStops, 3900);
    expect(flow.stopPriceDifference, 1800);
    expect(flow.distanceWithoutStops, 9);
    expect(map.routeCalls, 2); // no duplicate directions call for same options

    expect(flow.stopCount,2);
    expect(flow.route?.matchesWaypoints([first,second]),isTrue);
    expect(map.lastRoutePricing?['route_waypoints'],[first.toWaypoint(),second.toWaypoint()]);
    await flow.submit();
    expect((map.lastCreateParams?['target_details'] as Map)['route_waypoints'],
        [first.toWaypoint(),second.toWaypoint()]);
    await flow.setWaypoints([]);
    expect(flow.stopCount,0);
    expect(flow.route?.distanceKm,9);
    expect(flow.priceWithoutStops, isNull);
    expect(flow.stopPriceDifference, isNull);
  });

  test('changing pricing options compares like-for-like direct and stopped routes', () async {
    flow.setOrigin(origin);
    flow.setDestination(destination);
    await waitForVerifiedRoute(flow);
    await flow.setWaypoints([const MarketplaceMapPoint(label:'Parque',lat:23.13,lon:-82.39)]);
    expect(flow.stopPriceDifference, 1800);
    flow.urgent = true;
    // Never reuse the old base with different pricing options.
    expect(flow.priceWithoutStops, isNull);
    await flow.reprice();
    for (var i = 0; i < 10 && flow.priceWithoutStops == null; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(flow.selectedPrice?['recommended_price'], 6700);
    expect(flow.priceWithoutStops, 4900);
    expect(flow.stopPriceDifference, 1800);
    expect(map.createCalls, 0);
  });

  test('old server cannot silently quote a direct route for geolocated stops', () async {
    flow.setOrigin(origin);
    flow.setDestination(destination);
    await waitForVerifiedRoute(flow);
    map.ignoreWaypoints=true;
    await flow.setWaypoints([const MarketplaceMapPoint(label:'Parque',lat:23.13,lon:-82.39)]);
    expect(flow.route,isNull);
    expect(flow.error,isNotNull);
    await expectLater(flow.submit(),throwsStateError);
    expect(map.createCalls,0);
  });

}
