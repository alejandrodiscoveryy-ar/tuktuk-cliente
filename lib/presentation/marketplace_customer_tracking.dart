part of '../main.dart';

String _trackingExactCupAmount(num value) {
  final pieces = value.toStringAsFixed(2).split('.');
  final whole = pieces.first;
  final grouped = StringBuffer();
  for (var i = 0; i < whole.length; i++) {
    if (i > 0 && (whole.length - i) % 3 == 0) grouped.write('.');
    grouped.write(whole[i]);
  }
  return pieces.last == '00'
      ? grouped.toString()
      : '${grouped.toString()},${pieces.last}';
}

String _trackingStatusTitle(String status) => switch (status) {
      'requested' => 'Preparando solicitud',
      'published' => 'Buscando transportista',
      'accepted' => 'Transportista asignado',
      'en_route' => 'El transportista va hacia ti',
      'pickup' => 'Transportista en el punto de recogida',
      'in_progress' => 'Servicio en curso',
      'completed' => 'Servicio completado',
      'settled' => 'Servicio finalizado',
      'cancelled_by_customer' => 'Solicitud cancelada',
      'cancelled_by_driver' => 'Cancelada por el transportista',
      'expired' => 'La solicitud expiró',
      'incident' => 'Servicio en revisión',
      _ => 'Estado del servicio',
    };

class MarketplaceCustomerTrackingScreen extends StatefulWidget {
  const MarketplaceCustomerTrackingScreen({
    required this.service,
    required this.session,
    required this.jobId,
    required this.onDone,
    this.onReplacement,
    this.allowRecovery = false,
    this.initialMapData,
    super.key,
  });

  final MarketplaceCustomerService service;
  final MarketplaceCustomerSessionSnapshot session;
  final String jobId;
  final Future<void> Function() onDone;
  final Future<void> Function(String)? onReplacement;
  final bool allowRecovery;
  // Geometria de la ruta durante la transicion. Respaldo si falla Hive.
  // Solo se usa para este jobId; nunca incluye GPS del conductor.
  final Map<String, dynamic>? initialMapData;

  @override
  State<MarketplaceCustomerTrackingScreen> createState() =>
      _MarketplaceCustomerTrackingScreenState();
}

class _MarketplaceCustomerTrackingScreenState
    extends State<MarketplaceCustomerTrackingScreen>
    with WidgetsBindingObserver {
  Timer? _pollTimer;
  late final Duration _trackingPollInterval;
  bool _arrivalNotified = false;
  String get _arrivalNoticeKey => 'arrival_notified_${widget.jobId}';

  MarketplaceCustomerJob? _job;
  MarketplaceCustomerJobMedia? _media;
  MarketplaceCustomerRating? _rating;
  String? _mediaAssignmentSignature;

  bool _loading = true;
  bool _refreshing = false;
  bool _cancelling = false;
  bool _comparing = false;
  String? _switchKey;
  bool _recovering = false;
  bool _finishing = false;
  final ValueNotifier<double> _trackingMapInset = ValueNotifier<double>(0);
  final ValueNotifier<LatLng?> _driverCameraTarget =
      ValueNotifier<LatLng?>(null);
  bool _followDriver = true;
  DateTime? _lastDriverPositionTime;
  // Posicion recordada SOLO en esta pantalla y para este conductor asignado.
  // Nunca guardar GPS preciso en Hive o en el mapa publico de flota.
  MarketplaceDriverLiveLocation? _lastKnownDriverGps;
  String? _lastKnownAssignment;
  DateTime? _lastJobConfirmedAt;
  DateTime? _pickupEtaLastAttemptAt;
  DateTime? _pickupEtaConfirmedAt;
  int? _pickupEtaSeconds;
  bool _pickupEtaInFlight = false;
  double _trackingSheetFraction = .32;

  String? _error;
  String? _cancelPayloadSignature;
  String? _cancelIdempotencyKey;

  @override
  void initState() {
    super.initState();
    _trackingPollInterval = motionConfig.duration('tracking_poll_seconds');

    try {
      _arrivalNotified = Hive.box(_metaBox).get(_arrivalNoticeKey) == true;
    } catch (_) {
      _arrivalNotified = false;
    }
    WidgetsBinding.instance.addObserver(this);
    _refresh();
    _startPolling();
  }

  void _startPolling() {
    _pollTimer?.cancel();
    if (_job?.isTerminal == true) return;
    _pollTimer = Timer.periodic(_trackingPollInterval, (_) => _refresh());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _startPolling();
      _refresh();
    } else if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      _pollTimer?.cancel();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _pollTimer?.cancel();
    _trackingMapInset.dispose();
    _driverCameraTarget.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_refreshing) return;

    _refreshing = true;

    try {
      final job = await widget.service.getJob(
        sessionId: widget.session.sessionId,
        sessionToken: widget.session.token,
        jobId: widget.jobId,
      );

      if (!mounted) return;

      final previousStatus = _job?.status;
      setState(() {
        _rememberConfirmedDriverPosition(job);
        _job = job;
        _lastJobConfirmedAt = DateTime.now().toUtc();
        _error = null;
      });
      if (job.status == 'cancelled_by_driver' && previousStatus != 'cancelled_by_driver' && previousStatus != null) {
        customerPushMessengerKey.currentState?.showSnackBar(
          const SnackBar(content: Text('El conductor canceló. Puedes buscar otro conductor.')),
        );
      }
      _observeArrival(job);
      _updateDriverCamera(job);
      unawaited(_updatePickupEta(job));

      final mediaSignature =
          '${job.driverPhotoAssetId ?? ''}:${job.vehicleMainPhotoAssetId ?? ''}';
      final mediaExpiresSoon = _media?.expiresAt == null ||
          _media!.expiresAt!.isBefore(
            DateTime.now().toUtc().add(const Duration(minutes: 2)),
          );
      if (job.hasAssignedDriver &&
          (_mediaAssignmentSignature != mediaSignature || mediaExpiresSoon)) {
        try {
          final media = await widget.service.getJobMedia(
            sessionId: widget.session.sessionId,
            sessionToken: widget.session.token,
            jobId: widget.jobId,
          );
          if (mounted) {
            setState(() {
              _media = media;
              _mediaAssignmentSignature = mediaSignature;
            });
          }
        } catch (_) {
          // Private media is optional UI enrichment; the server remains the
          // privacy boundary and the card retains its visual fallback.
        }
      }
      if (job.status == 'settled') {
        final rating = await widget.service.getRating(
          sessionId: widget.session.sessionId,
          sessionToken: widget.session.token,
          jobId: widget.jobId,
        );
        if (mounted) setState(() => _rating = rating);
      }

      if (job.isTerminal) {
        _pollTimer?.cancel();
      }
    } on FunctionsHttpException catch (error) {
      final details = error.details;
      final detailText = details is Map && details['error'] != null
          ? details['error'].toString()
          : details?.toString();

      final invalidSession =
          detailText?.contains('CUSTOMER_SESSION_NOT_FOUND') == true ||
              detailText?.contains('CUSTOMER_SESSION_EXPIRED') == true ||
              detailText?.contains('CUSTOMER_SESSION_INVALID') == true;

      if (invalidSession) {
        _pollTimer?.cancel();
        await _resetInvalidSession();
        return;
      }

      final staleJob = detailText?.contains('ACCESS_DENIED') == true ||
          detailText?.contains('JOB_NOT_FOUND') == true;

      if (staleJob) {
        _pollTimer?.cancel();
        await _finish();
        return;
      }

      if (!mounted) return;

      setState(() {
        _error = 'No pudimos actualizar el estado. Revisa tu conexión.';
      });
    } catch (_) {
      if (!mounted) return;

      setState(() {
        _error = 'No pudimos actualizar el estado. Revisa tu conexión.';
      });
    } finally {
      _refreshing = false;

      if (mounted) {
        setState(() {
          _loading = false;
        });
      }
    }
  }

  void _rememberConfirmedDriverPosition(MarketplaceCustomerJob job) {
    final assignment = !job.isTerminal && job.hasAssignedDriver
        ? '${job.vehicleId ?? ''}:${job.driverDisplayName ?? ''}'
        : null;
    if (assignment != _lastKnownAssignment) {
      _lastKnownDriverGps = null;
      _lastKnownAssignment = assignment;
      _lastDriverPositionTime = null;
      _pickupEtaSeconds = null;
      _pickupEtaConfirmedAt = null;
      _pickupEtaLastAttemptAt = null;
    }
    final gps = job.driverLocation;
    if (assignment != null &&
        gps != null &&
        // El gateway puede devolver una posicion entre 60 y 120 segundos.
        // Debe verse en gris incluso al abrir el seguimiento en ese instante.
        gps.isLastKnownUsable &&
        (_lastKnownDriverGps?.capturedAt == null ||
            !gps.capturedAt!.isBefore(_lastKnownDriverGps!.capturedAt!))) {
      _lastKnownDriverGps = gps;
    }
  }

  MarketplaceDriverLiveLocation? _visibleDriverLocation() {
    final job = _job;
    if (job == null || job.isTerminal || !job.hasAssignedDriver) return null;
    final current = job.driverLocation;
    if (current != null && current.isFresh) return current;
    final last = _lastKnownDriverGps;
    return last?.isLastKnownUsable == true ? last : null;
  }

  String _driverLocationStatusText() {
    if (_job?.driverLocation?.isFresh == true) {
      return 'Ubicación del conductor actualizada';
    }
    final last = _visibleDriverLocation();
    if (last?.capturedAt != null) {
      final age = DateTime.now().toUtc().difference(last!.capturedAt!);
      final minutes = max(1, age.inMinutes);
      return 'Última ubicación conocida hace $minutes min · no es en directo';
    }
    return 'Ubicación del conductor sin señal reciente';
  }


  // Mapbox calcula el recorrido por calles, no una velocidad inventada.
  // Consultar como maximo una vez cada 45 segundos mientras hay GPS reciente.
  Future<void> _updatePickupEta(MarketplaceCustomerJob job) async {
    final pickupStage = job.status == 'accepted' || job.status == 'en_route';
    // Mapbox usa el perfil vial de automóvil: no atribuir sus minutos a
    // bicicletas/bicitaxis ni a modalidades sin perfil de ruta validado.
    final roadVehicle = const {'light_car', 'motorcycle', 'tricycle', 'van'}
        .contains(job.vehicleCategoryCode);
    if (!pickupStage || !roadVehicle || job.driverLocation?.isFresh != true) {
      if (_pickupEtaSeconds != null && mounted) {
        setState(() {
          _pickupEtaSeconds = null;
          _pickupEtaConfirmedAt = null;
        });
      }
      return;
    }
    final now = DateTime.now().toUtc();
    if (_pickupEtaInFlight ||
        (_pickupEtaLastAttemptAt != null &&
            now.difference(_pickupEtaLastAttemptAt!) <
                const Duration(seconds: 45))) return;
    _pickupEtaInFlight = true;
    _pickupEtaLastAttemptAt = now;
    final assignment = _lastKnownAssignment;
    try {
      final result = await widget.service.pickupArrivalEstimate(
        sessionId: widget.session.sessionId,
        sessionToken: widget.session.token,
        jobId: widget.jobId,
      );
      if (!mounted ||
          assignment != _lastKnownAssignment ||
          _job?.driverLocation?.isFresh != true ||
          !const {'accepted', 'en_route'}.contains(_job?.status)) return;
      setState(() {
        _pickupEtaSeconds = result?.durationSeconds;
        _pickupEtaConfirmedAt = result == null ? null : DateTime.now().toUtc();
      });
    } catch (_) {
      // El cálculo auxiliar nunca impide consultar, cancelar ni seguir
      // la carrera. No mostrar la estimación anterior como si fuera nueva.
      if (mounted && assignment == _lastKnownAssignment) {
        setState(() {
          _pickupEtaSeconds = null;
          _pickupEtaConfirmedAt = null;
        });
      }
    } finally {
      _pickupEtaInFlight = false;
    }
  }

  String? _pickupEtaText() {
    final job = _job;
    if (job == null ||
        !const {'accepted', 'en_route'}.contains(job.status) ||
        !const {'light_car', 'motorcycle', 'tricycle', 'van'}
            .contains(job.vehicleCategoryCode) ||
        job.driverLocation?.isFresh != true ||
        _pickupEtaSeconds == null ||
        _pickupEtaConfirmedAt == null ||
        DateTime.now().toUtc().difference(_pickupEtaConfirmedAt!) >
            const Duration(seconds: 65)) return null;
    final minutes = max(1, (_pickupEtaSeconds! / 60).ceil());
    return 'Llegada orientativa: ~$minutes min · ruta vial, sin tráfico en vivo';
  }

  String? _offlineTrackingText() {
    if (_error == null) return null;
    final checked = _lastJobConfirmedAt;
    if (checked == null) {
      return 'No pudimos verificar el estado. Reintenta al recuperar internet.';
    }
    final age = DateTime.now().toUtc().difference(checked);
    final minutes = max(1, age.inMinutes);
    return 'Sin actualización del servidor · último estado comprobado hace $minutes min';
  }

  void _updateDriverCamera(MarketplaceCustomerJob job) {
    if (!_followDriver) return;
    final gps = job.driverLocation;
    if (gps == null || !gps.isFresh || gps.capturedAt == null) return;
    if (_lastDriverPositionTime == gps.capturedAt) return;
    _lastDriverPositionTime = gps.capturedAt;
    _driverCameraTarget.value = LatLng(gps.latitude, gps.longitude);
  }

  void _recenterOnDriver() {
    final gps = _visibleDriverLocation();
    if (gps == null) return;
    // No seguir automaticamente una posicion historica.
    setState(() => _followDriver = gps.isFresh);
    _lastDriverPositionTime = gps.capturedAt;
    _driverCameraTarget.value = LatLng(gps.latitude, gps.longitude);
  }

  void _onCustomerMapMoved(LatLng center) {
    if (!mounted || !_followDriver) return;
    setState(() => _followDriver = false);
  }

  Future<void> _playArrivalSound() async {
    await customer_arrival_sound.playArrivalClaxon();
  }

  void _observeArrival(MarketplaceCustomerJob job) {
    if (_arrivalNotified) return;
    // Solo sonar despues de una llegada confirmada por servidor.
    final arrived = job.status == 'pickup';
    if (!arrived || !mounted) return;
    setState(() => _arrivalNotified = true);
    try {
      unawaited(Hive.box(_metaBox).put(_arrivalNoticeKey, true));
    } catch (_) {
      // El aviso visible permanece aunque falle la persistencia local.
    }
    unawaited(_playArrivalSound());
  }

  String _statusTitle(String status) => _trackingStatusTitle(status);

  String _statusDescription(String status) => switch (status) {
        'published' =>
          'Tu solicitud está visible para los transportistas compatibles.',
        'accepted' =>
          'Un transportista aceptó tu solicitud. Ya puedes ver sus datos.',
        'en_route' => 'Tu transportista se dirige al punto de recogida.',
        'pickup' => 'El transportista indicó que llegó al punto de recogida.',
        'in_progress' => 'El servicio ya comenzó.',
        'completed' => 'El transportista marcó el servicio como completado.',
        'settled' => 'El servicio quedó cerrado correctamente.',
        'cancelled_by_customer' => 'Cancelaste esta solicitud.',
        'cancelled_by_driver' => 'El transportista canceló el servicio. Puedes buscar otro sin volver a introducir los datos.',
        'expired' => 'Ningún transportista aceptó antes del vencimiento.',
        'incident' => 'El servicio requiere revisión.',
        _ => 'El estado se actualizará automáticamente.',
      };

  Future<bool> _confirmCancellationWithoutDriver() async {
    return await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('Cancelar solicitud'),
            content: const Text(
              'Todavía no hay conductor asignado. ¿Quieres cancelar la solicitud?',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('Continuar esperando'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: const Text('Sí, cancelar'),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<String?> _askCancellationReason() async {
    const reasons = <String>[
      'Ya no necesito el transporte',
      'El conductor está demorando demasiado',
      'No puedo comunicarme con el conductor',
      'El conductor me pidió cancelar',
      'Otro motivo',
    ];
    final otherController = TextEditingController();
    String? selected;

    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, update) => AlertDialog(
          title: const Text('¿Por qué deseas cancelar?'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('Ya tienes un conductor asignado. Selecciona el motivo.'),
                const SizedBox(height: 8),
                for (final reason in reasons)
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      selected == reason
                          ? Icons.radio_button_checked_rounded
                          : Icons.radio_button_unchecked_rounded,
                      color: selected == reason ? TuktukTheme.gold : null,
                    ),
                    title: Text(reason),
                    onTap: () => update(() => selected = reason),
                  ),
                if (selected == 'Otro motivo')
                  TextField(
                    controller: otherController,
                    maxLength: 240,
                    minLines: 2,
                    maxLines: 3,
                    onChanged: (_) => update(() {}),
                    decoration: const InputDecoration(
                      labelText: 'Explica el motivo',
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('Volver'),
            ),
            FilledButton(
              onPressed: selected == null ||
                      (selected == 'Otro motivo' && otherController.text.trim().isEmpty)
                  ? null
                  : () => Navigator.of(dialogContext).pop(
                        selected == 'Otro motivo'
                            ? otherController.text.trim()
                            : selected,
                      ),
              child: const Text('Confirmar cancelación'),
            ),
          ],
        ),
      ),
    );
    otherController.dispose();
    return result;
  }
  Future<void> _finishJob() async {
    final job = _job;

    if (job == null || !job.customerCanFinish || _finishing || _cancelling) {
      return;
    }

    setState(() => _finishing = true);
    try {
      await _openRating(job);
    } finally {
      if (mounted) setState(() => _finishing = false);
    }
  }

  Map<String, dynamic>? _retryMap() {
    try {
      final data = widget.initialMapData ??
          MarketplaceCustomerSessionStore(Hive.box(_metaBox))
              .readActiveJobMap(widget.jobId);
      if (data == null || data['job_id'] != widget.jobId ||
          data['retry_options'] is! Map || data['origin'] is! Map ||
          data['destination'] is! Map) return null;
      return data;
    } catch (_) {
      return null;
    }
  }

  Future<void> _compareVehicles() async {
    final job = _job;
    final data = _retryMap();
    if (_comparing || _cancelling || _finishing || data == null ||
        job == null || job.status != 'published' || job.hasAssignedDriver ||
        job.serviceCode != 'passenger' || job.scheduledFor != null) return;
    setState(() {
      _comparing = true;
      _error = null;
    });
    final flow = CustomerBookingFlowController(
      MarketplaceMapService(widget.service._client), widget.service, widget.session,
    );
    var transferred = false;
    try {
      final saved = data['retry_options'] as Map;
      final current = saved['category'] as String;
      flow.passengerVehicleCategoryCode = current;
      flow.passengerCount = saved['passengers'] as int;
      flow.stopCount = saved['stops'] as int;
      flow.urgent = saved['urgent'] as bool;
      flow.note = data['retry_note']?.toString() ?? '';
      flow.setRidePaymentMethod(saved['payment'] as String);
      await flow.loadPublishedModalities();
      if (!mounted) return;
      if (!flow.publicationReady || flow.serviceCode != 'passenger') {
        throw StateError('NO_CATALOG');
      }
      flow.origin = MarketplaceMapPoint.fromMap({
        ...data['origin'] as Map, 'label': job.originText ?? 'Origen',
      });
      flow.destination = MarketplaceMapPoint.fromMap({
        ...data['destination'] as Map, 'label': job.destinationText ?? 'Destino',
      });
      final savedStops = saved['route_waypoints'];
      if (savedStops != null) {
        if (savedStops is! List || savedStops.length != flow.stopCount ||
            savedStops.any((point) => point is! Map)) {
          throw StateError('INVALID_SAVED_WAYPOINTS');
        }
        await flow.setWaypoints(savedStops
            .map((point) => MarketplaceMapPoint.fromMap(point as Map)).toList());
      } else {
        await flow.refreshRoute();
      }
      if (!mounted || _job?.status != 'published') return;
      if (flow.route == null) throw StateError('NO_QUOTE');
      final options = flow.alternativesFor(current);
      if (options.isEmpty) {
        setState(() => _error = 'No hay otras tarifas para este recorrido ahora.');
        return;
      }
      final choice = await showDialog<String>(
        context: context,
        builder: (dialog) => SimpleDialog(
          title: const Text('Precios para tu recorrido'),
          children: [
            for (final option in options.entries)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(dialog, option.key),
                child: Text('${marketplacePassengerVehicleLabel(option.key)} · '
                    '${_trackingExactCupAmount(option.value)} CUP'),
              ),
            SimpleDialogOption(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('Seguir esperando'),
            ),
          ],
        ),
      );
      if (!mounted || choice == null || _job?.status != 'published') return;
      flow.passengerVehicleCategoryCode = choice;
      await flow.reprice();
      if (!mounted || _job?.status != 'published') return;
      final price = flow.alternativesFor(current)[choice];
      if (flow.error != null || price == null || flow.selectedPrice == null) {
        throw StateError('NO_PRICE');
      }
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('¿Cancelar la búsqueda actual?'),
          content: Text('Podrás revisar ${marketplacePassengerVehicleLabel(choice)} '
              'por ${_trackingExactCupAmount(price)} CUP con el mismo recorrido. '
              'La nueva solicitud solo se enviará al pulsar Solicitar transporte.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog, false),
                child: const Text('Seguir esperando')),
            FilledButton(onPressed: () => Navigator.pop(dialog, true),
                child: const Text('Cancelar y revisar')),
          ],
        ),
      );
      if (!mounted || confirmed != true || _job?.status != 'published') return;
      final store = MarketplaceCustomerSessionStore(Hive.box(_metaBox));
      bool sameTrip() => store.readActiveJobId() == widget.jobId &&
          store.read()?.token == widget.session.token;
      if (!sameTrip()) return;
      final latest = await widget.service.getJob(
        sessionId: widget.session.sessionId, sessionToken: widget.session.token,
        jobId: widget.jobId,
      );
      if (!mounted || !sameTrip()) return;
      if (latest.id != widget.jobId || latest.status != 'published' ||
          !latest.customerCanCancel || latest.hasAssignedDriver ||
          latest.customerCancellationRequiresReason) {
        setState(() => _job = latest);
        return;
      }
      // El servidor bloquea este motivo si se asigna un conductor entre llamadas.
      final result = await widget.service.cancelJob(
        sessionId: widget.session.sessionId, sessionToken: widget.session.token,
        jobId: widget.jobId, reason: 'Cancelación antes de asignar conductor',
        idempotencyKey: _switchKey ??= _marketplaceUuid(),
      );
      if (!mounted || !sameTrip()) return;
      if (result.jobId != widget.jobId || result.status != 'cancelled_by_customer') {
        throw StateError('UNCONFIRMED_CANCELLATION');
      }
      _pollTimer?.cancel();
      await store.clearActiveJobId();
      if (!mounted) return;
      Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute<void>(builder: (_) => MarketplaceCustomerShell(
          client: widget.service._client, reviewBooking: flow,
        )),
        (route) => false,
      );
      transferred = true;
    } catch (_) {
      if (!mounted) return;
      await _refresh();
      if (mounted) {
        setState(() => _error = 'No se completó el cambio. Comprueba el estado '
            'de tu viaje. No se envió otra solicitud.');
      }
    } finally {
      if (!transferred) flow.dispose();
      if (mounted) setState(() => _comparing = false);
    }
  }

  Future<void> _cancelJob() async {
    final displayed = _job;
    if (displayed == null ||
        !displayed.customerCanCancel ||
        _comparing ||
        _cancelling ||
        _finishing) {
      return;
    }

    // Antes de preguntar, consulta el estado real en el servidor.
    MarketplaceCustomerJob latest;
    try {
      latest = await widget.service.getJob(
        sessionId: widget.session.sessionId,
        sessionToken: widget.session.token,
        jobId: displayed.id,
      );
    } catch (_) {
      if (mounted) {
        setState(() => _error = 'No pudimos comprobar el estado del viaje. Inténtalo otra vez.');
      }
      return;
    }
    if (!mounted) return;
    setState(() => _job = latest);
    if (!latest.customerCanCancel) {
      setState(() => _error =
          'Este viaje ya no puede cancelarse directamente. Contacta con soporte.');
      return;
    }

    String? reason;
    if (latest.customerCancellationRequiresReason) {
      reason = await _askCancellationReason();
    } else {
      final confirmed = await _confirmCancellationWithoutDriver();
      if (!mounted || !confirmed) return;
      // El contrato actual de Supabase exige una causa registrada en el evento.
      reason = 'Cancelación antes de asignar conductor';

      // Si alguien acepta durante el dialogo, preguntar el motivo real.
      try {
        latest = await widget.service.getJob(
          sessionId: widget.session.sessionId,
          sessionToken: widget.session.token,
          jobId: displayed.id,
        );
      } catch (_) {
        if (mounted) {
          setState(() => _error = 'No pudimos comprobar el estado del viaje. Inténtalo otra vez.');
        }
        return;
      }
      if (!mounted) return;
      setState(() => _job = latest);
      if (!latest.customerCanCancel) {
        setState(() => _error =
            'Este viaje ya no puede cancelarse directamente. Contacta con soporte.');
        return;
      }
      if (latest.customerCancellationRequiresReason) {
        reason = await _askCancellationReason();
      }
    }
    if (!mounted || reason == null || reason.trim().isEmpty) return;

    final payloadSignature = jsonEncode({'job_id': latest.id, 'reason': reason});
    if (_cancelPayloadSignature != payloadSignature ||
        _cancelIdempotencyKey == null) {
      _cancelPayloadSignature = payloadSignature;
      _cancelIdempotencyKey = _marketplaceUuid();
    }
    setState(() {
      _cancelling = true;
      _error = null;
    });
    try {
      await widget.service.cancelJob(
        sessionId: widget.session.sessionId,
        sessionToken: widget.session.token,
        jobId: latest.id,
        reason: reason,
        idempotencyKey: _cancelIdempotencyKey!,
      );
      await _refresh();
    } catch (error) {
      if (!mounted) return;
      final value = error.toString();
      // Si se asigno conductor tras el ultimo getJob, el servidor bloquea
      // el motivo automatico. Pedir el motivo real y reintentar solo una vez.
      if (value.contains('CUSTOMER_CANCELLATION_REASON_REQUIRED_AFTER_ASSIGNMENT') &&
          reason == 'Cancelación antes de asignar conductor') {
        try {
          final assignedNow = await widget.service.getJob(
            sessionId: widget.session.sessionId,
            sessionToken: widget.session.token,
            jobId: latest.id,
          );
          if (!mounted) return;
          setState(() => _job = assignedNow);
          if (!assignedNow.customerCanCancel) {
            setState(() => _error =
                'El viaje ya comenzó. Contacta con soporte para cancelar.');
            return;
          }
          final chosenReason = await _askCancellationReason();
          if (!mounted || chosenReason == null || chosenReason.trim().isEmpty) {
            return;
          }
          _cancelPayloadSignature = jsonEncode({
            'job_id': assignedNow.id,
            'reason': chosenReason,
          });
          _cancelIdempotencyKey = _marketplaceUuid();
          await widget.service.cancelJob(
            sessionId: widget.session.sessionId,
            sessionToken: widget.session.token,
            jobId: assignedNow.id,
            reason: chosenReason,
            idempotencyKey: _cancelIdempotencyKey!,
          );
          await _refresh();
          return;
        } catch (retryError) {
          if (!mounted) return;
          setState(() {
            _error = retryError.toString().contains(
                    'CUSTOMER_CANCELLATION_REQUIRES_SUPPORT')
                ? 'El viaje ya comenzó. Contacta con soporte para cancelar.'
                : 'No pudimos cancelar la solicitud. Inténtalo otra vez.';
          });
          await _refresh();
          return;
        }
      }
      setState(() {
        _error = value.contains('CUSTOMER_CANCELLATION_REQUIRES_SUPPORT')
            ? 'El viaje ya comenzó. Contacta con soporte para cancelar.'
            : 'No pudimos cancelar la solicitud. Inténtalo otra vez.';
      });
      await _refresh();
    } finally {
      if (mounted) setState(() => _cancelling = false);
    }
  }
  Future<void> _openWhatsApp(String phone) async {
    final digits = phone.replaceAll(RegExp(r'[^0-9]'), '');

    if (digits.isEmpty) return;

    final uri = Uri.parse('https://wa.me/$digits');
    final opened = await launchUrl(uri);

    if (!opened && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No pudimos abrir WhatsApp.')),
      );
    }
  }

  void _returnToCustomerShell() {
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute<void>(
        builder: (_) =>
            MarketplaceCustomerShell(client: widget.service._client),
      ),
      (route) => false,
    );
  }

  Future<void> _resetInvalidSession() async {
    final sessionStore = MarketplaceCustomerSessionStore(Hive.box(_metaBox));

    await sessionStore.clear();

    if (!mounted) return;

    _returnToCustomerShell();
  }

  Future<void> _recoverCancelledJob() async {
    if (_recovering || _job?.status != 'cancelled_by_driver' ||
        (!widget.allowRecovery && widget.onReplacement == null)) return;
    setState(() { _recovering = true; _error = null; });
    try {
      final replacementId = await widget.service.recoverCancelledJob(
        sessionId: widget.session.sessionId,
        sessionToken: widget.session.token,
        jobId: widget.jobId,
      );
      if (!mounted) return;
      if (widget.onReplacement != null) {
        await widget.onReplacement!(replacementId);
      } else {
        final store = MarketplaceCustomerSessionStore(Hive.box(_metaBox));
        await store.replaceActiveJobId(replacementId);
        if (!mounted) return;
        final mapData = widget.initialMapData;
        Navigator.of(context).pushReplacement(MaterialPageRoute<void>(
          builder: (_) => MarketplaceCustomerTrackingScreen(
            service: widget.service,
            session: widget.session,
            jobId: replacementId,
            onDone: widget.onDone,
            allowRecovery: true,
            initialMapData: mapData == null ? null : {...mapData, 'job_id': replacementId},
          ),
        ));
      }
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = error.toString().contains('MARKETPLACE_RECOVERY_NOT_AVAILABLE')
          ? 'Este servicio ya no admite un reemplazo. Puedes solicitar otro transporte.'
          : 'No pudimos buscar otro conductor. Revisa tu conexión e inténtalo de nuevo.');
    } finally {
      if (mounted) setState(() => _recovering = false);
    }
  }

  Future<void> _finish() async {
    await widget.onDone();

    if (!mounted) return;

    _returnToCustomerShell();
  }

  Widget _routeCard(BuildContext context, MarketplaceCustomerJob job) {
    final service = marketplaceServiceLabel(job.serviceCode ?? '');
    return TuktukGlassCard(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
      child: Column(
        children: [
          TuktukSummaryRow(
            icon: Icons.local_taxi_outlined,
            label: 'Servicio',
            value: service.isEmpty ? 'Servicio solicitado' : service,
          ),
          const Divider(color: TuktukTheme.border, height: 1),
          TuktukSummaryRow(
            icon: Icons.location_on_outlined,
            label: 'Origen',
            value: job.originText ?? 'Origen',
          ),
          const Divider(color: TuktukTheme.border, height: 1),
          TuktukSummaryRow(
            icon: Icons.flag_outlined,
            label: 'Destino',
            value: job.destinationText ?? 'Destino',
            iconColor: TuktukTheme.destinationOrange,
          ),
          const Divider(color: TuktukTheme.border, height: 1),
          TuktukSummaryRow(
            icon: Icons.payments_outlined,
            label: 'Precio',
            value: '${_trackingExactCupAmount(job.finalPrice)} ${job.currency}',
            iconColor: TuktukTheme.gold,
          ),
          const Divider(color: TuktukTheme.border, height: 1),
          TuktukSummaryRow(
            icon: Icons.radar_rounded,
            label: 'Estado',
            value: _statusTitle(job.status),
          ),
        ],
      ),
    );
  }

  Widget _driverCard(BuildContext context, MarketplaceCustomerJob job) {
    final vehicleParts = <String?>[job.vehicleBrand, job.vehicleModel]
        .whereType<String>()
        .where((value) => value.trim().isNotEmpty)
        .toList(growable: false);

    final vehicleTitle = vehicleParts.isNotEmpty
        ? vehicleParts.join(' ')
        : job.vehicleName ?? 'Vehículo asignado';

    return TuktukGlassCard(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            'Tu transportista',
            style: TextStyle(fontSize: 19, fontWeight: FontWeight.w800),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              CircleAvatar(
                radius: 25,
                backgroundColor: const Color(0xFF18312D),
                backgroundImage: _media?.driverPhotoSignedUrl == null
                    ? null
                    : NetworkImage(_media!.driverPhotoSignedUrl!),
                child: _media?.driverPhotoSignedUrl == null
                    ? const Icon(Icons.person_outline, color: TuktukTheme.mint)
                    : null,
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      job.driverDisplayName ?? 'Transportista asignado',
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      vehicleTitle,
                      style: const TextStyle(color: TuktukTheme.muted),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (_media?.vehiclePhotoSignedUrl != null) ...[
            const SizedBox(height: 14),
            ClipRRect(
              borderRadius: BorderRadius.circular(18),
              child: Image.network(
                _media!.vehiclePhotoSignedUrl!,
                height: 128,
                fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => const SizedBox.shrink(),
              ),
            ),
          ],
          if (job.vehicleRegistration != null) ...[
            const SizedBox(height: 10),
            Text(
              'Matrícula: ${job.vehicleRegistration}',
              style: const TextStyle(color: TuktukTheme.muted),
            ),
          ],
          if (job.driverWhatsappPhone != null) ...[
            const SizedBox(height: 14),
            OutlinedButton.icon(
              onPressed: () => _openWhatsApp(job.driverWhatsappPhone!),
              icon: const Icon(Icons.chat_outlined),
              label: const Text('Contactar por WhatsApp'),
            ),
          ],
        ],
      ),
    );
  }

  IconData _statusIcon(String status) => switch (status) {
        'published' => Icons.radar_rounded,
        'accepted' => Icons.person_pin_circle_outlined,
        'en_route' => Icons.directions_car_filled_outlined,
        'pickup' => Icons.location_on_outlined,
        'in_progress' => Icons.alt_route_rounded,
        'completed' || 'settled' => Icons.check_circle_outline_rounded,
        'cancelled_by_customer' ||
        'cancelled_by_driver' =>
          Icons.cancel_outlined,
        'expired' => Icons.timer_off_outlined,
        'incident' => Icons.warning_amber_rounded,
        _ => Icons.local_taxi_outlined,
      };

  Widget _liveMap() {
    Map<String, dynamic>? stored;
    try {
      stored = MarketplaceCustomerSessionStore(
        Hive.box(_metaBox),
      ).readActiveJobMap(widget.jobId);
    } catch (_) {
      // La vista también debe funcionar si el almacenamiento local no carga.
    }
    if (MarketplaceMapService.publicToken.startsWith('pk.')) {
      // Priorizar cache persistente; si esta corrupta o inaccesible,
      // recuperar la geometria validada que llego desde la reserva.
      for (final mapData in <Map<String, dynamic>?>[
        stored,
        widget.initialMapData,
      ]) {
        if (mapData == null || mapData['job_id'] != widget.jobId) continue;
        try {
          final origin = MarketplaceMapPoint.fromMap(
            Map<String, dynamic>.from(mapData['origin'] as Map),
          );
          final destination = MarketplaceMapPoint.fromMap(
            Map<String, dynamic>.from(mapData['destination'] as Map),
          );
          final rawPoints = mapData['route_points'];
          final points = rawPoints is List
              ? rawPoints
                  .whereType<Map>()
                  .map((point) => MarketplaceMapPoint.fromMap(point))
                  .toList(growable: false)
              : <MarketplaceMapPoint>[];
          final rawWaypoints = mapData['route_waypoints'];
          final waypoints = rawWaypoints is List
              ? rawWaypoints.whereType<Map>()
                  .map((point) => MarketplaceMapPoint.fromMap(point)).toList()
              : <MarketplaceMapPoint>[];
          final gps = _visibleDriverLocation();
          final driverPoint = gps != null
              ? MarketplaceMapPoint(
                  label: 'Conductor',
                  lat: gps.latitude,
                  lon: gps.longitude,
                )
              : null;
          final distance = (mapData['distance_km'] as num?)?.toDouble() ?? 0;
          // Mantener zoom adaptado a la ruta en la zona superior disponible.
          final zoom = distance <= 3
              ? 12.3
              : distance <= 8
                  ? 11.3
                  : 10.3;
          final bounds = [origin, ...waypoints, destination, ...points];
          return MarketplaceVectorMap(
            initialCenter: LatLng(
              (bounds.map((p) => p.lat).reduce(min) +
                  bounds.map((p) => p.lat).reduce(max)) / 2,
              (bounds.map((p) => p.lon).reduce(min) +
                  bounds.map((p) => p.lon).reduce(max)) / 2,
            ),
            initialZoom: zoom,
            ornamentBottomInset: _trackingMapInset,
            requestedCenter: _driverCameraTarget,
            requestedZoom: 14.0,
            onCenterMoved: _onCustomerMapMoved,
            driverPoint: driverPoint,
            driverPointStale: gps != null && !gps.isFresh,
            originPoint: origin,
            destinationPoint: destination,
            routePoints: points,
            waypointPoints: waypoints,
          );
        } catch (_) {
          // Probar la siguiente fuente sin inventar coordenadas ni rutas.
        }
      }
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        Image.asset(
          'assets/branding/tuktuk_havana_morro_tracking.png',
          fit: BoxFit.cover,
        ),
        const DecoratedBox(decoration: BoxDecoration(color: Color(0x7B050B10))),
        const Align(
          alignment: Alignment.center,
          child: Padding(
            padding: EdgeInsets.all(24),
            child: Text(
              'El mapa de esta carrera no está disponible en este dispositivo.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 14, color: Colors.white),
            ),
          ),
        ),
      ],
    );
  }

  Widget _liveDriverSummary(MarketplaceCustomerJob job) {
    final vehicleParts = <String?>[
      job.vehicleBrand,
      job.vehicleModel,
    ].whereType<String>().where((text) => text.trim().isNotEmpty).toList();
    final vehicleName = vehicleParts.isNotEmpty
        ? vehicleParts.join(' ')
        : (job.vehicleName ?? 'Vehículo asignado');
    return Column(
      children: [
        Row(
          children: [
            CircleAvatar(
              radius: 22,
              backgroundColor: TuktukTheme.backgroundSoft,
              backgroundImage: _media?.driverPhotoSignedUrl == null
                  ? null
                  : NetworkImage(_media!.driverPhotoSignedUrl!),
              child: _media?.driverPhotoSignedUrl == null
                  ? const Icon(
                      Icons.person_outline_rounded,
                      color: TuktukTheme.mint,
                    )
                  : null,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    job.driverDisplayName ?? 'Transportista asignado',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontWeight: FontWeight.w900,
                      fontSize: 15,
                    ),
                  ),
                  Text(
                    job.vehicleRegistration == null
                        ? vehicleName
                        : '$vehicleName · ${job.vehicleRegistration}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: TuktukTheme.muted,
                      fontSize: 12.5,
                    ),
                  ),
                ],
              ),
            ),
            if (_media?.vehiclePhotoSignedUrl != null)
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: Image.network(
                  _media!.vehiclePhotoSignedUrl!,
                  width: 56,
                  height: 43,
                  fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => const SizedBox(width: 56),
                ),
              ),
          ],
        ),
        if (job.driverWhatsappPhone != null) ...[
          const SizedBox(height: 7),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: () => _openWhatsApp(job.driverWhatsappPhone!),
              icon: const Icon(Icons.chat_bubble_outline_rounded, size: 18),
              label: const Text('Contactar por WhatsApp'),
            ),
          ),
        ],
      ],
    );
  }

  Widget _trackingActionFooter(MarketplaceCustomerJob job) {
    final settled = job.status == 'settled';
    final pendingRating = settled && _rating == null;
    final canFinish = job.customerCanFinish;
    // La interfaz usa exactamente los estados cancelables aprobados.
    final canCancel = job.customerCanCancel;
    if (!canFinish && !canCancel && !job.isTerminal && !pendingRating) {
      return const SizedBox.shrink();
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(17, 10, 17, 14),
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xF018333C), Color(0xF5081720)],
        ),
        border: Border(top: BorderSide(color: Color(0x8866A5AB))),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (canFinish)
            TuktukPrimaryButton(
              onPressed: _finishing || _cancelling ? null : _finishJob,
              label: _finishing ? 'Finalizando...' : 'Finalizar carrera',
              icon: Icons.check_circle_outline_rounded,
            ),
          if (pendingRating)
            TuktukPrimaryButton(
              onPressed: _finishing ? null : () => _openRating(job),
              label: 'Calificar transportista',
              icon: Icons.star_outline_rounded,
            ),
          if (job.status == 'cancelled_by_driver' && (widget.allowRecovery || widget.onReplacement != null)) ...[
            TuktukPrimaryButton(
              onPressed: _recovering ? null : _recoverCancelledJob,
              label: _recovering ? 'Buscando...' : 'Buscar otro conductor',
              icon: Icons.search_rounded,
            ),
            TextButton(
              onPressed: _recovering ? null : _finish,
              child: const Text('No continuar'),
            ),
          ] else if (job.isTerminal && !pendingRating)
            TuktukPrimaryButton(
              onPressed: _finish,
              label: 'Solicitar otro transporte',
              icon: Icons.arrow_forward_rounded,
            ),
          if (pendingRating)
            TextButton(
              onPressed: _finish,
              child: const Text('Solicitar otro transporte'),
            ),
          if (canCancel)
            TextButton.icon(
              onPressed: _cancelling || _finishing || _comparing ? null : _cancelJob,
              icon: const Icon(Icons.close_rounded, size: 18),
              label: Text(_cancelling ? 'Cancelando...' : 'Cancelar solicitud'),
              style: TextButton.styleFrom(
                foregroundColor: TuktukTheme.danger,
                minimumSize: const Size.fromHeight(42),
              ),
            ),
        ],
      ),
    );
  }

  Widget _liveSheet(MarketplaceCustomerJob job, ScrollController scroller) {
    final terminal = job.isTerminal;
    return Container(
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xE8173742), Color(0xEC081720)],
        ),
        borderRadius: const BorderRadius.vertical(top: Radius.circular(26)),
        border: Border.all(color: TuktukTheme.border),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: Column(
          children: [
            Expanded(
              child: ListView(
                controller: scroller,
                padding: const EdgeInsets.fromLTRB(17, 10, 17, 18),
                children: [
                  Align(
                    alignment: Alignment.center,
                    child: Container(
                      width: 38,
                      height: 4,
                      decoration: BoxDecoration(
                        color: TuktukTheme.border,
                        borderRadius: BorderRadius.circular(5),
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Icon(
                        _statusIcon(job.status),
                        color: terminal ? TuktukTheme.gold : TuktukTheme.mint,
                      ),
                      const SizedBox(width: 9),
                      Expanded(
                        child: Text(
                          _statusTitle(job.status),
                          style: const TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.w900,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 5),
                  Text(
                    _statusDescription(job.status),
                    style: const TextStyle(
                      color: TuktukTheme.muted,
                      fontSize: 13,
                    ),
                  ),
                  if (_offlineTrackingText() != null) ...[
                    const SizedBox(height: 7),
                    Row(
                      children: [
                        const Icon(Icons.wifi_off_rounded,
                            color: TuktukTheme.gold, size: 16),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            _offlineTrackingText()!,
                            style: const TextStyle(
                                color: TuktukTheme.gold, fontSize: 12),
                          ),
                        ),
                      ],
                    ),
                  ],
                  if (job.hasAssignedDriver &&
                      const {'accepted', 'en_route', 'pickup', 'in_progress'}
                          .contains(job.status)) ...[
                    const SizedBox(height: 6),
                    Text(
                      _driverLocationStatusText(),
                      style: const TextStyle(
                          color: TuktukTheme.muted, fontSize: 12),
                    ),
                    if (_pickupEtaText() != null) ...[
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          const Icon(Icons.route_rounded,
                              color: TuktukTheme.mint, size: 17),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              _pickupEtaText()!,
                              style: const TextStyle(
                                  color: TuktukTheme.mint,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                  if (_arrivalNotified &&
                      const {'accepted', 'en_route', 'pickup'}
                          .contains(job.status)) ...[
                    const SizedBox(height: 10),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: const Color(0xFF174A43),
                        border: Border.all(color: TuktukTheme.mint, width: 1.3),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: const Row(
                        children: [
                          Icon(Icons.notifications_active_rounded,
                              color: TuktukTheme.mint, size: 28),
                          SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text('Tu conductor está cerca',
                                    style: TextStyle(
                                        fontSize: 16,
                                        fontWeight: FontWeight.w900)),
                                SizedBox(height: 4),
                                Text(
                                    'El GPS lo sitúa en la zona de recogida. '
                                    'Comprueba el vehículo y contacta si es necesario.',
                                    style: TextStyle(fontSize: 12)),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  if (const {'accepted', 'en_route', 'pickup'}
                      .contains(job.status)) ...[
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        onPressed: () => unawaited(_playArrivalSound()),
                        icon: const Icon(Icons.volume_up_rounded, size: 18),
                        label: Text(_arrivalNotified
                            ? 'Escuchar claxon de llegada'
                            : 'Activar y probar claxon'),
                      ),
                    ),
                  ],
                  if (job.status == 'published' ||
                      job.status == 'requested') ...[
                    const SizedBox(height: 11),
                    const LinearProgressIndicator(
                      minHeight: 3,
                      color: TuktukTheme.mint,
                      backgroundColor: TuktukTheme.border,
                    ),
                  ],
                  if (job.status == 'published' &&
                      job.serviceCode == 'passenger' &&
                      !job.hasAssignedDriver &&
                      job.scheduledFor == null &&
                      (job.publishedAt ?? job.createdAt) != null &&
                      DateTime.now().toUtc().difference(
                        (job.publishedAt ?? job.createdAt)!.toUtc(),
                      ) >= const Duration(seconds: 60)) ...[
                    const SizedBox(height: 10),
                    const Text(
                      '¿Prefieres otro tipo de vehículo?',
                      key: ValueKey('long-search-alternatives-guidance'),
                      style: TextStyle(
                        fontWeight: FontWeight.w800,
                        fontSize: 13,
                        color: TuktukTheme.mint,
                      ),
                    ),
                    const SizedBox(height: 4),
                    if (_retryMap() != null) ...[
                      const Text('Compara precios sin cancelar tu búsqueda.',
                          style: TextStyle(fontSize: 12)),
                      TextButton.icon(
                        key: const ValueKey('compare-vehicle-prices'),
                        onPressed: _comparing || _cancelling ? null : _compareVehicles,
                        icon: const Icon(Icons.compare_arrows),
                        label: Text(_comparing ? 'Consultando…' : 'Ver otros precios'),
                      ),
                    ] else
                    const Text(
                      'Puedes seguir buscando. Si prefieres cambiar de modalidad, '
                      'confirma primero la cancelación y cotiza de nuevo. '
                      'Tu solicitud no se cancela automáticamente.',
                      style: TextStyle(fontSize: 12),
                    ),
                  ],
                  if (job.hasAssignedDriver) ...[
                    const SizedBox(height: 12),
                    _liveDriverSummary(job),
                  ],
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      const Icon(
                        Icons.flag_outlined,
                        size: 19,
                        color: TuktukTheme.destinationOrange,
                      ),
                      const SizedBox(width: 9),
                      Expanded(
                        child: Text(
                          job.destinationText ?? 'Destino',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: 13,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Text(
                        '${_trackingExactCupAmount(job.finalPrice)} ${job.currency}',
                        style: const TextStyle(
                          color: TuktukTheme.gold,
                          fontWeight: FontWeight.w900,
                          fontSize: 14,
                        ),
                      ),
                    ],
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      _error!,
                      style: const TextStyle(color: TuktukTheme.danger),
                    ),
                  ],
                  if (job.status == 'settled' && _rating != null) ...[
                    const SizedBox(height: 10),
                    Text(
                      'Tu calificación: ${_rating!.stars} estrellas',
                      textAlign: TextAlign.center,
                    ),
                  ],
                  const SizedBox(height: 4),
                  ExpansionTile(
                    tilePadding: EdgeInsets.zero,
                    title: const Text(
                      'Detalles del servicio',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    children: [
                      _routeCard(context, job),
                      if (job.hasAssignedDriver) ...[
                        const SizedBox(height: 10),
                        _driverCard(context, job),
                      ],
                    ],
                  ),
                ],
              ),
            ),
            _trackingActionFooter(job),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final job = _job;
    final searching = job?.status == 'published' || job?.status == 'requested';
    final assigned = job != null &&
        const {'accepted', 'en_route', 'pickup'}.contains(job.status);
    final initialSheetSize = searching
        ? .32
        : assigned
            ? .37
            : .40;
    return PopScope(
      canPop: false,
      child: Scaffold(
        backgroundColor: TuktukTheme.background,
        body: SafeArea(
          child: Stack(
            children: [
              // El mapa ocupa todo el fondo; la ficha flota sobre el.
              // Nunca recortar el mapa a la altura de la ficha.
              Positioned.fill(child: _liveMap()),
              const Positioned.fill(
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.center,
                        colors: [Color(0x1208141B), Color(0x0008141B)],
                      ),
                    ),
                  ),
                ),
              ),
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: TuktukBrandHeader(
                  trailing: IconButton(
                    tooltip: 'Actualizar',
                    onPressed: _refreshing ? null : _refresh,
                    icon: const Icon(
                      Icons.refresh_rounded,
                      color: Colors.white,
                    ),
                  ),
                ),
              ),
              if (job?.hasAssignedDriver == true &&
                  _visibleDriverLocation() != null)
                Positioned(
                  top: 76,
                  right: 12,
                  child: Material(
                    color: TuktukTheme.backgroundSoft,
                    borderRadius: BorderRadius.circular(14),
                    elevation: 3,
                    child: TextButton.icon(
                      onPressed: _recenterOnDriver,
                      icon: Icon(
                        _followDriver ? Icons.gps_fixed : Icons.my_location,
                        size: 18,
                      ),
                      label: Text(
                        job?.driverLocation?.isFresh != true
                            ? 'Ver última ubicación'
                            : _followDriver
                                ? 'Siguiendo conductor'
                                : 'Seguir conductor',
                      ),
                    ),
                  ),
                ),
              if (job == null)
                Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: TuktukGlassCard(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (_loading)
                            const CircularProgressIndicator()
                          else
                            Text(_error ?? 'No pudimos cargar el servicio.'),
                          const SizedBox(height: 12),
                          TuktukPrimaryButton(
                            onPressed: _refreshing ? null : _refresh,
                            label: 'Reintentar',
                          ),
                        ],
                      ),
                    ),
                  ),
                )
              else
                Align(
                  alignment: Alignment.bottomCenter,
                  child: NotificationListener<DraggableScrollableNotification>(
                    onNotification: (notice) {
                      _trackingSheetFraction = notice.extent;
                      final height =
                          MediaQuery.sizeOf(context).height * notice.extent;
                      if ((_trackingMapInset.value - height).abs() > 2) {
                        _trackingMapInset.value = height;
                      }
                      return false;
                    },
                    child: DraggableScrollableSheet(
                      key: ValueKey<String>(job.status),
                      initialChildSize: initialSheetSize,
                      minChildSize: initialSheetSize,
                      maxChildSize: .82,
                      expand: false,
                      snap: true,
                      snapSizes: const [.82],
                      builder: (context, scroller) => _liveSheet(job, scroller),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _openRating(MarketplaceCustomerJob job) async {
    // La ficha y el mapa permanecen en la misma pantalla.
    // Los creditos Mapbox se mantienen en la parte libre del mapa.
    final height = MediaQuery.sizeOf(context).height;
    _trackingMapInset.value = height * .68;
    MarketplaceCustomerRating? rating;
    try {
      rating = await showModalBottomSheet<MarketplaceCustomerRating>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        backgroundColor: Colors.transparent,
        builder: (sheetContext) {
          final viewport = MediaQuery.sizeOf(sheetContext).height;
          final keyboard = MediaQuery.viewInsetsOf(sheetContext).bottom;
          final allowedHeight =
              (viewport - keyboard - 12).clamp(0.0, viewport).toDouble();
          final contentHeight =
              (viewport * .66).clamp(0.0, allowedHeight).toDouble();
          return Padding(
            padding: EdgeInsets.only(bottom: keyboard),
            child: SizedBox(
              height: contentHeight,
              child: MarketplaceCustomerRatingScreen(
                service: widget.service,
                session: widget.session,
                jobId: job.id,
              ),
            ),
          );
        },
      );
    } finally {
      if (mounted) _trackingMapInset.value = height * _trackingSheetFraction;
    }
    if (rating != null && mounted) {
      setState(() => _rating = rating);
      await _refresh();
    }
  }
}

class MarketplaceCustomerRatingScreen extends StatefulWidget {
  const MarketplaceCustomerRatingScreen({
    required this.service,
    required this.session,
    required this.jobId,
    super.key,
  });
  final MarketplaceCustomerService service;
  final MarketplaceCustomerSessionSnapshot session;
  final String jobId;
  @override
  State<MarketplaceCustomerRatingScreen> createState() =>
      _MarketplaceCustomerRatingScreenState();
}

class MarketplaceCustomerHistory extends StatefulWidget {
  const MarketplaceCustomerHistory({
    required this.service,
    required this.session,
    super.key,
  });
  final MarketplaceCustomerService service;
  final MarketplaceCustomerSessionSnapshot session;

  @override
  State<MarketplaceCustomerHistory> createState() =>
      _MarketplaceCustomerHistoryState();
}

class _MarketplaceCustomerHistoryState
    extends State<MarketplaceCustomerHistory> {
  final _jobs = <MarketplaceCustomerJob>[];
  bool _loading = false;
  bool _hasMore = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadMore();
  }

  Future<void> _loadMore() async {
    if (_loading || !_hasMore) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final page = await widget.service.history(
        sessionId: widget.session.sessionId,
        sessionToken: widget.session.token,
        before: _jobs.isEmpty ? null : _jobs.last,
      );
      if (!mounted) return;
      setState(() {
        final ids = _jobs.map((j) => j.id).toSet();
        _jobs.addAll(page.where((j) => ids.add(j.id)));
        _hasMore = page.length == 50;
      });
    } catch (_) {
      if (mounted) {
        setState(() => _error = 'No pudimos cargar el historial. Reintenta.');
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) => SafeArea(
        child: SizedBox(
          height: MediaQuery.sizeOf(context).height * .7,
          child: ListView(
            padding: const EdgeInsets.all(20),
            children: [
              Row(
                children: [
                  const Expanded(
                    child: Text(
                      'Historial',
                      style: TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Cerrar historial',
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              for (final job in _jobs)
                ListTile(
                  title: Text(
                    '${job.originText ?? 'Origen'} → ${job.destinationText ?? 'Destino'}',
                  ),
                  subtitle: Text(
                    '${_trackingStatusTitle(job.status)} · '
                    'Importe de la carrera: '
                    '${_trackingExactCupAmount(job.finalPrice)} ${job.currency}',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).pop(job),
                ),
              if (_error != null) Text(_error!),
              if (!_loading && _jobs.isEmpty && _error == null)
                const Text('Todavía no tienes carreras finalizadas.'),
              if (_loading) const Center(child: CircularProgressIndicator()),
              if (_hasMore && !_loading)
                TextButton(
                  onPressed: _loadMore,
                  child: Text(
                    _error == null ? 'Cargar más historial' : 'Reintentar',
                  ),
                ),
            ],
          ),
        ),
      );
}

class _MarketplaceCustomerRatingScreenState
    extends State<MarketplaceCustomerRatingScreen> {
  final _comment = TextEditingController();
  int _stars = 0;
  bool _sending = false;
  String? _error;
  String? _idempotencyKey;
  String? _payloadSignature;
  @override
  void dispose() {
    _comment.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_stars < 1 || _stars > 5) {
      setState(() => _error = 'Selecciona entre 1 y 5 estrellas.');
      return;
    }
    final comment = _comment.text.trim();
    final payloadSignature = jsonEncode({
      'job_id': widget.jobId,
      'stars': _stars,
      'comment': comment,
    });
    if (_payloadSignature != payloadSignature || _idempotencyKey == null) {
      _payloadSignature = payloadSignature;
      _idempotencyKey = _marketplaceUuid();
    }
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      final rating = await widget.service.createRating(
        sessionId: widget.session.sessionId,
        sessionToken: widget.session.token,
        jobId: widget.jobId,
        stars: _stars,
        comment: comment.isEmpty ? null : comment,
        idempotencyKey: _idempotencyKey!,
      );
      if (mounted) Navigator.of(context).pop(rating);
    } catch (_) {
      if (mounted) {
        setState(
          () => _error =
              'No pudimos guardar tu calificación. Inténtalo otra vez.',
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) => Container(
        decoration: BoxDecoration(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(27)),
          border: Border.all(color: TuktukTheme.border),
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xF01A3D45), Color(0xFA071722)],
          ),
        ),
        child: SafeArea(
          top: false,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SizedBox(height: 10),
              Align(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: TuktukTheme.border,
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 10, 8),
                child: Row(
                  children: [
                    const Icon(Icons.verified_rounded, color: TuktukTheme.gold),
                    const SizedBox(width: 10),
                    const Expanded(
                      child: Text(
                        'Calificar transportista',
                        style: TextStyle(
                            fontSize: 20, fontWeight: FontWeight.w900),
                      ),
                    ),
                    IconButton(
                      tooltip: 'Cerrar calificación',
                      onPressed:
                          _sending ? null : () => Navigator.of(context).pop(),
                      icon: const Icon(Icons.close_rounded),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(18, 6, 18, 14),
                  children: [
                    const Text(
                      '¿Cómo fue tu experiencia?',
                      style:
                          TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      'Tu valoración ayuda a mejorar el servicio.',
                      style: TextStyle(color: TuktukTheme.muted, fontSize: 13),
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      alignment: WrapAlignment.spaceEvenly,
                      children: List.generate(
                        5,
                        (index) => IconButton(
                          onPressed: _sending
                              ? null
                              : () => setState(() => _stars = index + 1),
                          icon: Icon(
                            index < _stars
                                ? Icons.star_rounded
                                : Icons.star_outline_rounded,
                            size: 38,
                            color: TuktukTheme.gold,
                          ),
                          tooltip: '${index + 1} estrellas',
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _comment,
                      maxLength: 1000,
                      minLines: 2,
                      maxLines: 4,
                      decoration: const InputDecoration(
                        labelText: 'Comentario (opcional)',
                        hintText: 'Cuéntanos cómo fue tu viaje',
                      ),
                    ),
                    if (_error != null)
                      Text(_error!, style: const TextStyle(color: kDanger)),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 9, 18, 14),
                child: FilledButton(
                  onPressed: _sending ? null : _submit,
                  style: FilledButton.styleFrom(
                    minimumSize: const Size.fromHeight(54),
                    backgroundColor: TuktukTheme.gold,
                    foregroundColor: TuktukTheme.background,
                    textStyle: const TextStyle(
                        fontWeight: FontWeight.w900, fontSize: 16),
                  ),
                  child: Text(_sending ? 'Enviando...' : 'Enviar calificación'),
                ),
              ),
            ],
          ),
        ),
      );
}
