import 'dart:async';
import 'services/runtime_config.dart';
import 'services/customer_brand_runtime_stub.dart'
    if (dart.library.js_interop) 'services/customer_brand_runtime_web.dart'
    as customer_brand_web;
import 'dart:convert';
import 'dart:math';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'services/customer_arrival_sound_stub.dart'
    if (dart.library.io) 'services/customer_arrival_sound_mobile.dart'
    if (dart.library.html) 'services/customer_arrival_sound_web.dart'
    as customer_arrival_sound;
import 'package:flutter/foundation.dart';
import 'services/customer_impulsa_analytics_stub.dart'
    if (dart.library.js_interop) 'services/customer_impulsa_analytics_web.dart'
    as customer_impulsa_analytics;
import 'services/customer_promo_link_stub.dart'
    if (dart.library.html) 'services/customer_promo_link_web.dart'
    as customer_promo_link;
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_app_check/firebase_app_check.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'services/customer_rate_firebase_options.dart';
import 'services/customer_rate_turnstile_stub.dart'
    if (dart.library.js_interop) 'services/customer_rate_turnstile_web.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:mapbox_maps_flutter/mapbox_maps_flutter.dart' as mbx;
import 'package:geolocator/geolocator.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:intl/intl.dart';
import 'package:latlong2/latlong.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

part 'services/customer_brand_assets.dart';
part 'data/marketplace_customer_service.dart';
part 'data/marketplace_customer_request.dart';
part 'data/marketplace_map_service.dart';
part 'presentation/marketplace_customer.dart';
part 'presentation/marketplace_promo_entry.dart';
part 'presentation/marketplace_customer_booking_flow.dart';
part 'presentation/marketplace_booking_visual_primitives.dart';
part 'presentation/marketplace_customer_tracking.dart';
part 'domain/marketplace_customer_arrival_geofence.dart';
part 'presentation/marketplace_location_picker.dart';
part 'presentation/marketplace_vector_map.dart';
part 'presentation/tuktuk_ui.dart';
part 'presentation/customer_eltoque_banner.dart';
part 'presentation/customer_eltoque_notifications.dart';

const _metaBox = 'marketplace_customer_meta';
const kPrimary = Color(0xFF2DD4A3);
const kTertiary = Color(0xFFFFC400);
const kMuted = Color(0xFF93A2B5);
const kDanger = Color(0xFFFB7185);
const _supabaseUrl = String.fromEnvironment('SUPABASE_URL');
const _supabasePublishableKey =
    String.fromEnvironment('SUPABASE_PUBLISHABLE_KEY');

Future<bool> customerFirebaseReady = Future<bool>.value(false);
final GlobalKey<ScaffoldMessengerState> customerPushMessengerKey = GlobalKey<ScaffoldMessengerState>();

@pragma('vm:entry-point')
Future<void> _customerAndroidBackgroundMessage(RemoteMessage message) async {
  // El sistema Android presenta las notificaciones con payload de notificacion.
  // No aceptar ordenes ni cambiar el estado de una carrera desde un push.
  final options = customerRateFirebaseAndroidOptionsOrNull;
  if (options == null) return;
  await Firebase.initializeApp(options: options);
}

Future<void> _initializeCustomerFirebaseAfterFirstFrame(
    Completer<bool> ready) async {
  try {
    if (kIsWeb) {
      await Firebase.initializeApp(options: customerRateFirebaseWebOptions);
    } else if (defaultTargetPlatform == TargetPlatform.android) {
      final options = customerRateFirebaseAndroidOptionsOrNull;
      if (options == null) {
        ready.complete(false);
        return;
      }
      await Firebase.initializeApp(options: options);
      await FirebaseAppCheck.instance.activate(
        androidProvider: AndroidProvider.playIntegrity,
      );
      FirebaseMessaging.onBackgroundMessage(_customerAndroidBackgroundMessage);
      // Only a public exchange-rate update is permitted to appear as an in-app
      // notification. Never process ride changes or instructions from push data.
      FirebaseMessaging.onMessage.listen((message) {
        if (message.data['kind'] != 'customer_exchange_rate_update') return;
        final body = message.notification?.body ?? 'Hay una nueva tasa disponible.';
        customerPushMessengerKey.currentState?.showSnackBar(
          SnackBar(content: Text(body.length > 180 ? body.substring(0, 180) : body)),
        );
      });
      // La suscripcion FCM necesita permiso explicito y un registro seguro
      // de dispositivo en servidor; nunca reutilizar el Turnstile de Web.
    } else {
      ready.complete(false);
      return;
    }
    ready.complete(true);
  } catch (_) {
    // Una falla de Firebase no bloquea las solicitudes de transporte.
    ready.complete(false);
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Hive.initFlutter();
  await Hive.openBox(_metaBox);
  if (_supabaseUrl.isEmpty || _supabasePublishableKey.isEmpty) {
    runApp(const _ConfigurationRequiredApp());
    return;
  }
  await Supabase.initialize(
      url: _supabaseUrl, publishableKey: _supabasePublishableKey);

  final client = Supabase.instance.client;
  _publishCustomerBrandPaths(client, Hive.box(_metaBox).get(_customerBrandCache));
  runtimeConfig.start(
    cached: Hive.box(_metaBox).get('runtime-config-v1'),
    fetch: () async {
      final client = Supabase.instance.client;
      final params = {'target_app': runtimeConfig.app};
      try {
        return await client.rpc('get_tuktuk_runtime_bundle_v2', params: params);
      } on PostgrestException catch (error) {
        if (error.code != 'PGRST202') rethrow;
        return await client.rpc('get_tuktuk_runtime_config_v1', params: params);
      }
    },
    persist: (value) => Hive.box(_metaBox).put('runtime-config-v1', value),
    companion: motionConfig,
    companionCached: Hive.box(_metaBox).get('motion-config-v2'),
    persistCompanion: (value) => Hive.box(_metaBox).put('motion-config-v2', value),
  );

  // El token publico de compilacion permite mostrar el mapa de inmediato.
  if (MarketplaceMapService.publicToken.startsWith('pk.')) {
    mbx.MapboxOptions.setAccessToken(MarketplaceMapService.publicToken);
  }
  // Firebase y configuración pública se inicializan de la misma forma en
  // web y Android; las diferencias de plataforma ya se gestionan dentro de
  // _initializeCustomerFirebaseAfterFirstFrame.
  final ready = Completer<bool>();
  customerFirebaseReady = ready.future;
  WidgetsBinding.instance.addPostFrameCallback((_) {
    unawaited(_initializeCustomerFirebaseAfterFirstFrame(ready));
    unawaited(_loadPublicMapConfigurationAfterFirstFrame(client));
    unawaited(_refreshCustomerBrandAfterFirstFrame(client));
  });
  // Ni mapas remotos ni Firebase bloquean la primera pantalla utilizable.
  runApp(MarketplaceCustomerApp(client: client));
}

Future<void> _loadPublicMapConfigurationAfterFirstFrame(
    SupabaseClient client) async {
  await MarketplaceMapService.loadPublicConfiguration(client);
  if (MarketplaceMapService.publicToken.startsWith('pk.')) {
    try {
      mbx.MapboxOptions.setAccessToken(MarketplaceMapService.publicToken);
    } catch (_) {
      // El mapa remoto es opcional; nunca bloquear el transporte.
    }
  }
}

double _marketNumber(Object? value) =>
    value is num ? value.toDouble() : double.tryParse('$value') ?? 0;
DateTime? _marketDate(Object? value) =>
    value == null ? null : DateTime.tryParse('$value')?.toUtc();
String? _marketText(Object? value) {
  if (value == null) return null;
  final text = '$value'.trim();
  return text.isEmpty || text == 'null' ? null : text;
}

@visibleForTesting
bool isMarketplaceCustomerEntryUri(Uri uri) =>
    uri.queryParameters['mode'] == 'customer' ||
    uri.path == '/cliente/tuk' ||
    uri.path == '/cliente/tuk/';

ThemeData buildAppTheme(Brightness brightness) => ThemeData(
      colorScheme: const ColorScheme.dark(
          primary: kPrimary,
          secondary: kTertiary,
          surface: Color(0xFF16202D),
          error: kDanger),
      brightness: brightness,
      useMaterial3: true,
      scaffoldBackgroundColor: TuktukTheme.background,
      appBarTheme: const AppBarTheme(backgroundColor: Colors.transparent),
      inputDecorationTheme: TuktukTheme.inputDecoration,
    );

class _ConfigurationRequiredApp extends StatelessWidget {
  const _ConfigurationRequiredApp();
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'TUKTUK Cliente',
        theme: buildAppTheme(Brightness.dark),
        home: const Scaffold(
            body: Center(
                child: Padding(
                    padding: EdgeInsets.all(24),
                    child: Text(
                        'La aplicación requiere configuración segura para conectarse.',
                        textAlign: TextAlign.center)))),
      );
}
