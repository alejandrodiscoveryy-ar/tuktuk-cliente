part of '../main.dart';

class MarketplaceCustomerApp extends StatelessWidget {
  const MarketplaceCustomerApp({required this.client, super.key});

  final SupabaseClient client;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: MarketplaceMapService.publicVisualRevision,
      builder: (context, revision, child) => MaterialApp(
        debugShowCheckedModeBanner: false,
        scaffoldMessengerKey: customerPushMessengerKey,
        title: 'TUKTUK',
        theme: buildAppTheme(Brightness.dark),
        darkTheme: buildAppTheme(Brightness.dark),
        themeMode: ThemeMode.dark,
        home: TuktukCustomerHomeWithRate(client: client),
      ),
    );
  }
}

class MarketplaceCustomerShell extends StatefulWidget {
  const MarketplaceCustomerShell({required this.client, this.reviewBooking, super.key});
  final CustomerBookingFlowController? reviewBooking;

  final SupabaseClient client;

  @override
  State<MarketplaceCustomerShell> createState() =>
      _MarketplaceCustomerShellState();
}

class _MarketplaceCustomerShellState extends State<MarketplaceCustomerShell> {
  final _formKey = GlobalKey<FormState>();
  final _nameController = TextEditingController();
  final _whatsappController = TextEditingController();
  final _emailController = TextEditingController();

  late final MarketplaceCustomerService _service;
  late final MarketplaceCustomerSessionStore _sessionStore;
  late final String _sessionToken;
  late final String _startIdempotencyKey;

  MarketplaceCustomerSessionSnapshot? _existingSession;
  String? _activeJobId;

  bool _loading = false;
  CustomerBookingFlowController? _bookingFlow;
  bool _editingExistingSession = false;
  MarketplaceBookingStep? _resumeBookingStep;
  String? _editSessionToken;
  String? _editIdempotencyKey;
  String? _error;
  bool _showFirstTimeForm = false;
  MarketplacePromoProfile? _promoProfile;
  bool _promoLoading = false;
  String? _pendingPromoCode;
  bool _promoLookupFailed = false;
  int _promoRevision = 0;
  static const _promoChannel = MethodChannel('tuktuk/customer_promo_link');
  bool _promoEntryCompleted = false;
  MarketplaceMapPoint? _promoOrigin, _promoDestination;
  String? _promoService;
  final ValueNotifier<LatLng?> _welcomeMapCenter = ValueNotifier<LatLng?>(null);

  @override
  void initState() {
    super.initState();

    _service = MarketplaceCustomerService(widget.client);
    _sessionStore = MarketplaceCustomerSessionStore(Hive.box(_metaBox));

    final saved = _sessionStore.read();
    final expiresAt = saved?.expiresAt;

    if (saved != null &&
        (expiresAt == null || expiresAt.isAfter(DateTime.now().toUtc()))) {
      _existingSession = saved;
      _activeJobId = _sessionStore.readActiveJobId();
      final review = widget.reviewBooking;
      if (review != null && _activeJobId == null &&
          review.session.sessionId == saved.sessionId &&
          review.session.token == saved.token) {
        _bookingFlow = review;
      }
      _nameController.text = saved.displayName ?? '';
      _whatsappController.text = saved.whatsappPhone ?? '';
      _emailController.text = saved.email ?? '';
    } else if (saved != null) {
      _sessionStore.clear();
    }

    _sessionToken = marketplaceCustomerSessionToken();
    _startIdempotencyKey = _marketplaceUuid();
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      _promoChannel.setMethodCallHandler((call) async {
        if (call.method == 'linkAvailable') await _takeNativePromo();
      });
      unawaited(_takeNativePromo());
    }
    final promoCode = kIsWeb ? MarketplacePromoProfile.codeFromUri(Uri.base) : null;
    _pendingPromoCode = promoCode;
    if (promoCode != null && _activeJobId == null) {
      _promoLoading = true;
      unawaited(_resolvePromo(promoCode));
    }
    if (promoCode == null && _existingSession == null &&
        MarketplaceMapService.publicToken.startsWith('pk.')) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_centerFirstEntryMap());
      });
    }
  }

  Future<void> _takeNativePromo() async {
    try {
      final raw = await _promoChannel.invokeMethod<String>('takeLink');
      if (!mounted || raw == null || _activeJobId != null || _bookingFlow != null || _promoEntryCompleted) return;
      final uri = Uri.tryParse(raw);
      if (uri == null || uri.scheme != 'https' || uri.host != 'www.vrixora.com' || uri.path != '/cliente/tuk/') return;
      final code = MarketplacePromoProfile.codeFromUri(uri);
      if (code == null) return;
      setState(() {
        _promoLoading = true;
        _promoOrigin = null;
        _promoDestination = null;
        _promoProfile = null;
      });
      await _resolvePromo(code);
    } catch (_) {
      // Native link support is optional on unsupported platforms.
    }
  }

  Future<void> _resolvePromo(String code) async {
    final revision = ++_promoRevision;
    _pendingPromoCode = code;
    MarketplacePromoProfile? profile;
    bool lookupFailed = false;
    try {
      profile = await _service.promoProfile(code).timeout(const Duration(seconds: 8));
    } catch (_) {
      lookupFailed = true;
    }
    if (!mounted || revision != _promoRevision) return;
    setState(() {
      _promoProfile = profile;
      _promoService = profile?.defaultService;
      _promoLoading = false;
      _promoLookupFailed = lookupFailed;
    });
  }

  Future<void> _pickPromoAddress(bool origin) async {
    final point = await Navigator.of(context).push<MarketplaceMapPoint>(
      MaterialPageRoute<MarketplaceMapPoint>(builder: (routeContext) => Scaffold(
        appBar: AppBar(title: Text(origin ? 'Punto de recogida' : '¿Cuál es tu destino?')),
        body: SafeArea(child: MarketplaceLocationPicker(
          service: MarketplaceMapService(widget.client),
          title: origin ? 'Elige el origen' : 'Elige el destino',
          origin: origin ? null : _promoOrigin,
          onConfirm: (value) => Navigator.of(routeContext).pop(value),
        )),
      )),
    );
    if (!mounted || point == null) return;
    customer_impulsa_analytics.track(origin ? "origin_selected" : "destination_selected");
    setState(() {
      if (origin) {
        _promoOrigin = point;
      } else {
        _promoDestination = point;
      }
    });
  }

  CustomerBookingFlowController _newBookingFlow(MarketplaceCustomerSessionSnapshot session) {
    final profile = _promoEntryCompleted ? _promoProfile : null;
    final flow = CustomerBookingFlowController(MarketplaceMapService(widget.client), _service, session, promo: profile);
    if (profile != null) {
      flow.serviceCode = _promoService ?? profile.defaultService;
      flow.origin = _promoOrigin;
      flow.destination = _promoDestination;
      flow.step = MarketplaceBookingStep.quote;
      if (flow.origin != null && flow.destination != null) unawaited(flow.refreshRoute());
    }
    return flow;
  }

  void _continuePromo() {
    if (_promoOrigin == null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Selecciona el punto de recogida o usa tu GPS.')));
      return;
    }
    if (_promoDestination == null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Escribe y selecciona un destino.')));
      return;
    }
    setState(() {
      _promoEntryCompleted = true;
      if (_existingSession != null) {
        _bookingFlow = _newBookingFlow(_existingSession!);
      } else {
        _showFirstTimeForm = true;
      }
    });
  }

  @override
  void dispose() {
    _promoRevision++;
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      _promoChannel.setMethodCallHandler(null);
    }
    _bookingFlow?.dispose();
    _welcomeMapCenter.dispose();
    _nameController.dispose();
    _whatsappController.dispose();
    _emailController.dispose();
    super.dispose();
  }

  String? _validateName(String? value) {
    final text = value?.trim() ?? '';
    if (text.isEmpty) {
      return 'Escribe tu nombre.';
    }
    if (text.length > 120) {
      return 'El nombre es demasiado largo.';
    }
    return null;
  }

  String? _validateWhatsapp(String? value) {
    final text = value?.trim() ?? '';

    if (text.isEmpty) {
      return 'Escribe tu número de WhatsApp.';
    }

    final normalized = text.replaceAll(RegExp(r'[\s()-]'), '');

    if (!RegExp(r'^\+[1-9][0-9]{7,14}$').hasMatch(normalized)) {
      return 'Usa formato internacional, por ejemplo +5355555555.';
    }

    return null;
  }

  String _phoneValue() =>
      _whatsappController.text.trim().replaceAll(RegExp(r'[\s()-]'), '');

  String? _emailValue() {
    final value = _emailController.text.trim().toLowerCase();
    return value.isEmpty ? null : value;
  }

  String? _validateEmail(String? value) {
    final text = value?.trim() ?? '';

    if (text.isEmpty) return null;

    if (text.length > 254 ||
        !RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(text)) {
      return 'Escribe un correo válido o déjalo vacío.';
    }

    return null;
  }

  Future<void> _continue() async {
    if (!_formKey.currentState!.validate()) return;

    if (_existingSession != null && _editingExistingSession) {
      final existingSession = _existingSession!;
      final displayName = _nameController.text.trim();
      final whatsappPhone = _phoneValue();
      final email = _emailValue();
      final resumeStep = _resumeBookingStep ?? MarketplaceBookingStep.location;

      if (existingSession.displayName == displayName &&
          existingSession.whatsappPhone == whatsappPhone &&
          existingSession.email == email) {
        setState(() {
          _editingExistingSession = false;
          _resumeBookingStep = null;
          _editSessionToken = null;
          _editIdempotencyKey = null;
        });

        _bookingFlow?.setStep(resumeStep);
        return;
      }

      final editToken = _editSessionToken ??= marketplaceCustomerSessionToken();

      final editIdempotencyKey = _editIdempotencyKey ??= _marketplaceUuid();

      setState(() {
        _loading = true;
        _error = null;
      });

      try {
        final session = await _service.startSession(
          displayName: displayName,
          whatsappPhone: whatsappPhone,
          email: email,
          sessionToken: editToken,
          idempotencyKey: editIdempotencyKey,
        );

        final snapshot = MarketplaceCustomerSessionSnapshot(
          sessionId: session.sessionId,
          customerId: session.customerId,
          token: editToken,
          expiresAt: session.expiresAt,
          displayName: displayName,
          whatsappPhone: whatsappPhone,
          email: email,
        );

        await _sessionStore.save(
          session: session,
          token: editToken,
          displayName: displayName,
          whatsappPhone: whatsappPhone,
          email: email,
        );

        if (!mounted) return;

        _bookingFlow?.replaceSession(snapshot);

        setState(() {
          _existingSession = snapshot;
          _editingExistingSession = false;
          _resumeBookingStep = null;
          _editSessionToken = null;
          _editIdempotencyKey = null;
        });

        _bookingFlow?.setStep(resumeStep);
      } catch (_) {
        if (!mounted) return;

        setState(() {
          _error = 'No pudimos actualizar los datos del cliente. '
              'Revisa la conexión e inténtalo otra vez.';
        });
      } finally {
        if (mounted) {
          setState(() {
            _loading = false;
          });
        }
      }

      return;
    }

    setState(() {
      _loading = true;
      _error = null;
    });

    try {
      final displayName = _nameController.text.trim();
      final whatsappPhone = _phoneValue();
      final email = _emailValue();

      final session = await _service.startSession(
        displayName: displayName,
        whatsappPhone: whatsappPhone,
        email: email,
        sessionToken: _sessionToken,
        idempotencyKey: _startIdempotencyKey,
      );

      final snapshot = MarketplaceCustomerSessionSnapshot(
        sessionId: session.sessionId,
        customerId: session.customerId,
        token: _sessionToken,
        expiresAt: session.expiresAt,
        displayName: displayName,
        whatsappPhone: whatsappPhone,
        email: email,
      );

      await _sessionStore.save(
        session: session,
        token: _sessionToken,
        displayName: displayName,
        whatsappPhone: whatsappPhone,
        email: email,
      );

      if (!mounted) return;

      setState(() {
        _existingSession = snapshot;
        _bookingFlow = _newBookingFlow(snapshot);
      });
    } catch (_) {
      if (!mounted) return;

      setState(() {
        _error = 'No pudimos iniciar la solicitud. '
            'Revisa tu conexión e inténtalo otra vez.';
      });
    } finally {
      if (mounted) {
        setState(() {
          _loading = false;
        });
      }
    }
  }

  // Reconstruye únicamente una sesión inexistente que el servidor rechazó.
  // Conserva origen, destino, modalidad y datos del formulario. No publica
  // ni repite solicitudes automáticamente: el usuario debe confirmar de nuevo.
  Future<bool> _renewInvalidCustomerSession() async {
    final previous = _existingSession;
    if (previous == null || _activeJobId != null || _loading) return false;
    final displayName = previous.displayName?.trim() ?? '';
    final whatsappPhone = previous.whatsappPhone?.trim() ?? '';
    if (displayName.isEmpty || whatsappPhone.isEmpty) return false;
    setState(() => _loading = true);
    try {
      final token = marketplaceCustomerSessionToken();
      final session = await _service.startSession(
        displayName: displayName,
        whatsappPhone: whatsappPhone,
        email: previous.email,
        sessionToken: token,
        idempotencyKey: _marketplaceUuid(),
      );
      final snapshot = MarketplaceCustomerSessionSnapshot(
        sessionId: session.sessionId,
        customerId: session.customerId,
        token: token,
        expiresAt: session.expiresAt,
        displayName: displayName,
        whatsappPhone: whatsappPhone,
        email: previous.email,
      );
      await _sessionStore.save(
        session: session,
        token: token,
        displayName: displayName,
        whatsappPhone: whatsappPhone,
        email: previous.email,
      );
      if (!mounted) return false;
      final booking = _bookingFlow;
      if (booking != null) {
        booking.replaceSession(snapshot);
        booking.idempotencyKey = _marketplaceUuid();
        booking.publishIdempotencyKey = _marketplaceUuid();
        // No reutilizar cotización o token de ruta si caducaron.
        booking.route = null;
      }
      setState(() => _existingSession = snapshot);
      // Recalcula el token de ruta, que vence en 15 minutos.
      if (booking?.origin != null && booking?.destination != null) {
        await booking!.refreshRoute();
      }
      return mounted && (booking == null || booking.route != null);
    } catch (_) {
      // Los fallos de red no borran ni reemplazan la sesión guardada.
      return false;
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _replaceActiveJob(String replacementId) async {
    await _sessionStore.replaceActiveJobId(replacementId);
    if (!mounted) return;
    setState(() => _activeJobId = replacementId);
  }

  Future<void> _clearActiveJob() async {
    await _sessionStore.clearActiveJobId();

    if (!mounted) return;

    setState(() {
      _activeJobId = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final existingSession = _existingSession;
    if (_activeJobId == null && _promoLoading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final promo = _promoProfile;
    final pendingCode = _pendingPromoCode;
    if (_activeJobId == null && pendingCode != null && promo == null && !_promoEntryCompleted) {
      return Scaffold(body: SafeArea(child: Center(child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Icon(Icons.person_search, size: 48),
          const SizedBox(height: 16),
          Text(_promoLookupFailed ? 'No pudimos conectar con el perfil del conductor.' : 'Este perfil promocional no está disponible.', textAlign: TextAlign.center),
          const SizedBox(height: 16),
          FilledButton(onPressed: () {
            setState(() => _promoLoading = true);
            unawaited(_resolvePromo(pendingCode));
          }, child: const Text('Reintentar')),
          TextButton(onPressed: () {
            setState(() { _pendingPromoCode = null; _promoLookupFailed = false; });
            customer_promo_link.clearCustomerPromoLink();
          }, child: const Text('Continuar sin conductor preferido')),
        ]),
      ))));
    }
    if (_activeJobId == null && promo != null && !_promoEntryCompleted) {
      return MarketplacePromoEntry(key: ValueKey(promo.code), profile: promo, origin: _promoOrigin, destination: _promoDestination,
        mapService: MarketplaceMapService(widget.client),
        onOriginSelected: (point) { customer_impulsa_analytics.track("origin_selected"); setState(() => _promoOrigin = point); },
        onDestinationSelected: (point) { customer_impulsa_analytics.track("destination_selected"); setState(() => _promoDestination = point); },
        serviceCode: _promoService ?? promo.defaultService,
        onOrigin: () => unawaited(_pickPromoAddress(true)),
        onDestination: () => unawaited(_pickPromoAddress(false)),
        onContinue: _continuePromo,
        onServiceChanged: (value) => setState(() => _promoService = value));
    }

    if (existingSession != null) {
      final activeJobId = _activeJobId;

      if (activeJobId != null) {
        return MarketplaceCustomerTrackingScreen(
          key: ValueKey(activeJobId),
          service: _service,
          session: existingSession,
          jobId: activeJobId,
          onDone: _clearActiveJob,
          onReplacement: _replaceActiveJob,
        );
      }

      _bookingFlow ??= _newBookingFlow(existingSession);
      return Stack(
        children: [
          MarketplaceCustomerBookingFlow(
            service: _service,
            session: existingSession,
            controller: _bookingFlow,
            onSessionInvalid: _renewInvalidCustomerSession,
            profileEditorOpen: _editingExistingSession,
            onEditCustomer: () => setState(() {
              _resumeBookingStep = _bookingFlow!.step;
              _editSessionToken = marketplaceCustomerSessionToken();
              _editIdempotencyKey = _marketplaceUuid();
              _nameController.text = existingSession.displayName ?? '';
              _whatsappController.text = existingSession.whatsappPhone ?? '';
              _emailController.text = existingSession.email ?? '';
              _error = null;
              _editingExistingSession = true;
            }),
          ),
          if (_editingExistingSession) _editCustomerScreen(),
        ],
      );
    }

    return _firstTimeCustomerScreen();
  }

  Widget _firstTimeCustomerScreen() => Scaffold(
        backgroundColor: TuktukTheme.background,
        resizeToAvoidBottomInset: true,
        body: SafeArea(
          child: Stack(
            children: [
              Positioned.fill(
                child: MarketplaceMapService.publicToken.startsWith('pk.')
                    ? MarketplaceVectorMap(
                        initialCenter: const LatLng(23.1136, -82.3666),
                        initialZoom: 12.8,
                        requestedCenter: _welcomeMapCenter,
                      )
                    : const TuktukHavanaBackdrop(
                        child: SizedBox.expand(),
                      ),
              ),
              const Positioned.fill(
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.center,
                        colors: [Color(0xE008141B), Color(0x0008141B)],
                      ),
                    ),
                  ),
                ),
              ),
              Positioned(
                left: 13,
                right: 13,
                top: 8,
                child: IgnorePointer(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 15,
                      vertical: 12,
                    ),
                    decoration: BoxDecoration(
                      color: TuktukTheme.background.withValues(alpha: .77),
                      border: Border.all(color: TuktukTheme.border),
                      borderRadius: BorderRadius.circular(19),
                    ),
                    child: const Row(
                      children: [
                        _TuktukBrandLockup(width: 125),
                        Spacer(),
                        _CustomerBrandMascot(),
                        Icon(Icons.my_location_outlined,
                            color: TuktukTheme.mint),
                      ],
                    ),
                  ),
                ),
              ),
              Align(
                alignment: Alignment.bottomCenter,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 540),
                    child: Container(
                      decoration: BoxDecoration(
                        color: TuktukTheme.background.withValues(alpha: .84),
                        borderRadius: BorderRadius.circular(26),
                        border: Border.all(color: TuktukTheme.border),
                        boxShadow: const [
                          BoxShadow(color: Color(0x60000000), blurRadius: 20),
                        ],
                      ),
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          maxHeight: MediaQuery.sizeOf(context).height * .76,
                        ),
                        child: SingleChildScrollView(
                          keyboardDismissBehavior:
                              ScrollViewKeyboardDismissBehavior.onDrag,
                          padding: const EdgeInsets.fromLTRB(18, 15, 18, 19),
                          child: _showFirstTimeForm
                              ? _welcomeIdentificationForm()
                              : _welcomeStartCard(),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      );

  Widget _welcomeStartCard() => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Container(
              width: 42,
              height: 4,
              decoration: BoxDecoration(
                color: TuktukTheme.border,
                borderRadius: BorderRadius.circular(5),
              ),
            ),
          ),
          const SizedBox(height: 13),
          const Text(
            '¿A dónde vamos?',
            style: TextStyle(fontSize: 24, fontWeight: FontWeight.w900),
          ),
          const SizedBox(height: 7),
          const Text(
            'Para solicitar tu primer transporte, dinos cómo podemos contactarte.',
            style: TextStyle(color: TuktukTheme.muted, fontSize: 14),
          ),
          const SizedBox(height: 16),
          TuktukPrimaryButton(
            label: 'Comenzar',
            onPressed: () => setState(() => _showFirstTimeForm = true),
          ),
        ],
      );

  Widget _welcomeIdentificationForm() => Form(
        key: _formKey,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Expanded(
                  child: Text(
                    'Tu primer viaje',
                    style: TextStyle(fontSize: 23, fontWeight: FontWeight.w900),
                  ),
                ),
                IconButton(
                  tooltip: 'Volver al mapa',
                  onPressed: _loading
                      ? null
                      : () {
                          FocusScope.of(context).unfocus();
                          setState(() {
                            _showFirstTimeForm = false;
                            if (_promoProfile != null) _promoEntryCompleted = false;
                          });
                        },
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ),
            const Text(
              'Necesitamos tu nombre y teléfono para identificar la solicitud.',
              style: TextStyle(color: TuktukTheme.muted, fontSize: 13.5),
            ),
            const SizedBox(height: 15),
            TextFormField(
              controller: _nameController,
              textInputAction: TextInputAction.next,
              autofillHints: const [AutofillHints.name],
              decoration: const InputDecoration(
                labelText: 'Nombre',
                hintText: 'Tu nombre',
                prefixIcon: Icon(Icons.person_outline_rounded),
              ),
              validator: _validateName,
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _whatsappController,
              keyboardType: TextInputType.phone,
              textInputAction: TextInputAction.next,
              autofillHints: const [AutofillHints.telephoneNumber],
              decoration: const InputDecoration(
                labelText: 'WhatsApp o teléfono',
                hintText: '+53 5 123 4567',
                prefixIcon: Icon(Icons.phone_outlined),
              ),
              validator: _validateWhatsapp,
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _emailController,
              keyboardType: TextInputType.emailAddress,
              textInputAction: TextInputAction.done,
              autofillHints: const [AutofillHints.email],
              decoration: const InputDecoration(
                labelText: 'Correo electrónico (opcional)',
                hintText: 'nombre@ejemplo.com',
                prefixIcon: Icon(Icons.email_outlined),
              ),
              validator: _validateEmail,
            ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(_error!, style: const TextStyle(color: TuktukTheme.danger)),
            ],
            const SizedBox(height: 16),
            TuktukPrimaryButton(
              onPressed: _loading ? null : _continue,
              label: _loading ? 'Conectando...' : 'Continuar al mapa',
            ),
          ],
        ),
      );

  Future<void> _centerFirstEntryMap() async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) return;
      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        return;
      }
      final location = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          timeLimit: Duration(seconds: 12),
        ),
      );
      if (!mounted || _existingSession != null) return;
      _welcomeMapCenter.value = LatLng(location.latitude, location.longitude);
    } catch (_) {
      // Sin permiso o GPS, el mapa sigue visible y el registro es posible.
    }
  }

  void _closeCustomerEditor() {
    if (_loading) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _editingExistingSession = false;
      _resumeBookingStep = null;
      _editSessionToken = null;
      _editIdempotencyKey = null;
      _error = null;
    });
  }

  Widget _editCustomerScreen() => Positioned.fill(
        child: Material(
          color: const Color(0xB800070D),
          child: SafeArea(
            child: Align(
              alignment: Alignment.bottomCenter,
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  12,
                  10,
                  12,
                  MediaQuery.viewInsetsOf(context).bottom + 10,
                ),
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: 540,
                    maxHeight: MediaQuery.sizeOf(context).height * .79,
                  ),
                  child: Material(
                    color: TuktukTheme.background,
                    borderRadius: BorderRadius.circular(25),
                    clipBehavior: Clip.antiAlias,
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(20, 17, 20, 22),
                      child: Form(
                        key: _formKey,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Row(
                              children: [
                                const Expanded(
                                  child: Text(
                                    'Mi perfil',
                                    style: TextStyle(
                                      fontSize: 26,
                                      fontWeight: FontWeight.w900,
                                    ),
                                  ),
                                ),
                                IconButton(
                                  tooltip: 'Cerrar perfil',
                                  onPressed:
                                      _loading ? null : _closeCustomerEditor,
                                  icon: const Icon(Icons.close_rounded),
                                ),
                              ],
                            ),
                            const Text(
                              'Actualiza tus datos sin salir del mapa.',
                              style: TextStyle(color: TuktukTheme.muted),
                            ),
                            const SizedBox(height: 18),
                            TextFormField(
                              controller: _nameController,
                              textInputAction: TextInputAction.next,
                              autofillHints: const [AutofillHints.name],
                              decoration: const InputDecoration(
                                labelText: 'Nombre',
                                prefixIcon: Icon(Icons.person_outline_rounded),
                              ),
                              validator: _validateName,
                            ),
                            const SizedBox(height: 14),
                            TextFormField(
                              controller: _whatsappController,
                              keyboardType: TextInputType.phone,
                              autofillHints: const [
                                AutofillHints.telephoneNumber
                              ],
                              decoration: const InputDecoration(
                                labelText: 'WhatsApp o teléfono',
                                prefixIcon: Icon(Icons.phone_outlined),
                              ),
                              validator: _validateWhatsapp,
                            ),
                            const SizedBox(height: 14),
                            TextFormField(
                              controller: _emailController,
                              keyboardType: TextInputType.emailAddress,
                              autofillHints: const [AutofillHints.email],
                              decoration: const InputDecoration(
                                labelText: 'Correo electrónico (opcional)',
                                prefixIcon: Icon(Icons.email_outlined),
                              ),
                              validator: _validateEmail,
                            ),
                            if (_error != null) ...[
                              const SizedBox(height: 12),
                              Text(
                                _error!,
                                style:
                                    const TextStyle(color: TuktukTheme.danger),
                              ),
                            ],
                            const SizedBox(height: 20),
                            TuktukPrimaryButton(
                              label:
                                  _loading ? 'Guardando...' : 'Guardar datos',
                              onPressed: _loading ? null : _continue,
                            ),
                            TextButton(
                              onPressed: _loading ? null : _closeCustomerEditor,
                              child: const Text('Volver al mapa'),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
}

class MarketplaceCustomerRequestScreen extends StatefulWidget {
  const MarketplaceCustomerRequestScreen({
    required this.service,
    required this.session,
    super.key,
  });

  final MarketplaceCustomerService service;
  final MarketplaceCustomerSessionSnapshot session;

  @override
  State<MarketplaceCustomerRequestScreen> createState() =>
      _MarketplaceCustomerRequestScreenState();
}

class _MarketplaceCustomerRequestScreenState
    extends State<MarketplaceCustomerRequestScreen> {
  List<MarketplaceCustomerServiceOption> _services =
      const <MarketplaceCustomerServiceOption>[];

  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadServices();
  }

  Future<void> _loadServices() async {
    try {
      final services = await widget.service.listCustomerServices();

      if (!mounted) return;

      setState(() {
        _services = services;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;

      setState(() {
        _loading = false;
        _error = 'No pudimos cargar los servicios disponibles.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Nueva solicitud')),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _error != null
                      ? Center(child: Text(_error!))
                      : _services.isEmpty
                          ? const Center(
                              child:
                                  Text('Todavía no hay servicios disponibles.'),
                            )
                          : ListView.separated(
                              itemCount: _services.length,
                              separatorBuilder: (_, __) =>
                                  const SizedBox(height: 12),
                              itemBuilder: (context, index) {
                                final service = _services[index];

                                return Card(
                                  child: ListTile(
                                    title: Text(service.name),
                                    subtitle: Text(
                                      'Precio calculado en ${service.currency}',
                                    ),
                                    trailing: const Icon(Icons.chevron_right),
                                    onTap: () {
                                      Navigator.of(context).push(
                                        MaterialPageRoute<void>(
                                          builder: (_) =>
                                              MarketplaceCustomerTripFormScreen(
                                            service: widget.service,
                                            session: widget.session,
                                            serviceOption: service,
                                          ),
                                        ),
                                      );
                                    },
                                  ),
                                );
                              },
                            ),
            ),
          ),
        ),
      ),
    );
  }
}

class MarketplaceCustomerTripFormScreen extends StatefulWidget {
  const MarketplaceCustomerTripFormScreen({
    required this.service,
    required this.session,
    required this.serviceOption,
    super.key,
  });

  final MarketplaceCustomerService service;
  final MarketplaceCustomerSessionSnapshot session;
  final MarketplaceCustomerServiceOption serviceOption;

  @override
  State<MarketplaceCustomerTripFormScreen> createState() =>
      _MarketplaceCustomerTripFormScreenState();
}

class _MarketplaceCustomerTripFormScreenState
    extends State<MarketplaceCustomerTripFormScreen> {
  final _formKey = GlobalKey<FormState>();

  final _originController = TextEditingController();
  final _destinationController = TextEditingController();
  final _passengerController = TextEditingController(text: '1');

  final _cargoWeightController = TextEditingController();
  final _cargoVolumeController = TextEditingController();

  final _distanceController = TextEditingController();
  final _stopCountController = TextEditingController(text: '0');
  final _notesController = TextEditingController();

  DateTime? _scheduledFor;
  bool _urgent = false;
  bool _loadHelp = false;
  bool _unloadHelp = false;
  bool _loading = false;

  String? _error;
  String? _requestIdempotencyKey;
  String? _requestPayloadSignature;

  bool get _needsPassengers =>
      widget.serviceOption.code == 'passenger' ||
      widget.serviceOption.code == 'tourism';

  bool get _isCargo => widget.serviceOption.code == 'cargo';

  @override
  void dispose() {
    _originController.dispose();
    _destinationController.dispose();
    _passengerController.dispose();
    _cargoWeightController.dispose();
    _cargoVolumeController.dispose();
    _distanceController.dispose();
    _stopCountController.dispose();
    _notesController.dispose();
    super.dispose();
  }

  String? _requiredLocation(String? value) {
    final text = value?.trim() ?? '';

    if (text.isEmpty) {
      return 'Este campo es obligatorio.';
    }

    if (text.length > 240) {
      return 'Máximo 240 caracteres.';
    }

    return null;
  }

  int? _positiveInt(String value) {
    final parsed = int.tryParse(value.trim());
    if (parsed == null || parsed <= 0) return null;
    return parsed;
  }

  double? _positiveDouble(String value) {
    final normalized = value.trim().replaceAll(',', '.');
    final parsed = double.tryParse(normalized);
    if (parsed == null || parsed <= 0) return null;
    return parsed;
  }

  double? _optionalPositiveDouble(String value) {
    if (value.trim().isEmpty) return null;
    return _positiveDouble(value);
  }

  Future<void> _pickSchedule() async {
    final now = DateTime.now();
    final initial = marketplaceSchedulePickerInitialDate(now, _scheduledFor);

    final date = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(now.year, now.month, now.day),
      lastDate: now.add(const Duration(days: 90)),
    );

    if (!mounted || date == null) return;

    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(initial),
    );

    if (!mounted || time == null) return;

    final selected = DateTime(
      date.year,
      date.month,
      date.day,
      time.hour,
      time.minute,
    );

    if (!selected.isAfter(DateTime.now())) {
      setState(() {
        _error = 'Selecciona una fecha y hora futuras.';
      });
      return;
    }

    setState(() {
      _scheduledFor = selected;
      _error = null;
    });
  }

  Future<void> _requestQuote() async {
    if (!_formKey.currentState!.validate()) return;

    if (_scheduledFor != null && !_scheduledFor!.isAfter(DateTime.now())) {
      setState(() {
        _error = 'La fecha programada ya vencio. Selecciona otra.';
      });
      return;
    }

    final passengerCount =
        _needsPassengers ? _positiveInt(_passengerController.text) : null;

    if (_needsPassengers && passengerCount == null) {
      setState(() {
        _error = 'Indica una cantidad válida de pasajeros.';
      });
      return;
    }

    final cargoWeight = _optionalPositiveDouble(_cargoWeightController.text);
    final cargoVolume = _optionalPositiveDouble(_cargoVolumeController.text);

    if (_isCargo && cargoWeight == null && cargoVolume == null) {
      setState(() {
        _error = 'Para carga indica al menos el peso o el volumen aproximado.';
      });
      return;
    }

    final distance = _optionalPositiveDouble(_distanceController.text);

    if (_distanceController.text.trim().isNotEmpty && distance == null) {
      setState(() {
        _error = 'La distancia debe ser mayor que cero.';
      });
      return;
    }

    final stopText = _stopCountController.text.trim();
    final stopCount = stopText.isEmpty ? 0 : int.tryParse(stopText);

    if (stopCount == null || stopCount < 0 || stopCount > 20) {
      setState(() {
        _error = 'Las paradas adicionales deben estar entre 0 y 20.';
      });
      return;
    }

    final notes = _notesController.text.trim();

    if (notes.length > 1000) {
      setState(() {
        _error = 'Las notas no pueden superar 1000 caracteres.';
      });
      return;
    }

    setState(() {
      _loading = true;
      _error = null;
    });

    try {
      final details = <String, dynamic>{
        'distance_source': distance == null ? 'unavailable' : 'manual',
        'stop_count': stopCount,
        'urgent': _urgent,
        'load_help': _isCargo && _loadHelp,
        'unload_help': _isCargo && _unloadHelp,
      };

      if (distance != null) {
        details['estimated_distance_km'] = distance;
      }

      final payloadSignature = jsonEncode({
        'service_code': widget.serviceOption.code,
        'origin_text': _originController.text.trim(),
        'destination_text': _destinationController.text.trim(),
        'scheduled_for': _scheduledFor?.toUtc().toIso8601String(),
        'passenger_count': passengerCount,
        'cargo_weight_kg': cargoWeight,
        'cargo_volume_m3': cargoVolume,
        'notes': notes.isEmpty ? null : notes,
        'details': details,
      });

      if (_requestPayloadSignature != payloadSignature ||
          _requestIdempotencyKey == null) {
        _requestPayloadSignature = payloadSignature;
        _requestIdempotencyKey = _marketplaceUuid();
      }

      final draft = await widget.service.createRequest(
        sessionId: widget.session.sessionId,
        sessionToken: widget.session.token,
        serviceCode: widget.serviceOption.code,
        originText: _originController.text.trim(),
        destinationText: _destinationController.text.trim(),
        scheduledFor: _scheduledFor,
        passengerCount: passengerCount,
        cargoWeightKg: cargoWeight,
        cargoVolumeM3: cargoVolume,
        notes: notes.isEmpty ? null : notes,
        details: details,
        idempotencyKey: _requestIdempotencyKey!,
      );

      if (!mounted) return;

      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => MarketplaceCustomerQuoteScreen(
            service: widget.service,
            session: widget.session,
            serviceOption: widget.serviceOption,
            draft: draft,
            scheduledFor: _scheduledFor,
          ),
        ),
      );
    } catch (_) {
      if (!mounted) return;

      setState(() {
        _error =
            'No pudimos calcular el precio. Revisa los datos e inténtalo otra vez.';
      });
    } finally {
      if (mounted) {
        setState(() {
          _loading = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.serviceOption.name)),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 640),
              child: Form(
                key: _formKey,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      '¿Qué necesitas?',
                      style: Theme.of(context).textTheme.headlineSmall,
                    ),
                    const SizedBox(height: 24),
                    TextFormField(
                      controller: _originController,
                      textInputAction: TextInputAction.next,
                      decoration: const InputDecoration(
                        labelText: 'Origen',
                        prefixIcon: Icon(Icons.trip_origin_rounded),
                      ),
                      validator: _requiredLocation,
                    ),
                    const SizedBox(height: 16),
                    TextFormField(
                      controller: _destinationController,
                      textInputAction: TextInputAction.next,
                      decoration: const InputDecoration(
                        labelText: 'Destino',
                        prefixIcon: Icon(Icons.location_on_outlined),
                      ),
                      validator: _requiredLocation,
                    ),
                    const SizedBox(height: 16),
                    OutlinedButton.icon(
                      onPressed: _loading ? null : _pickSchedule,
                      icon: const Icon(Icons.event_outlined),
                      label: Text(
                        _scheduledFor == null
                            ? 'Programar fecha y hora (opcional)'
                            : 'Programado: ${DateFormat('dd/MM/yyyy HH:mm').format(_scheduledFor!)}',
                      ),
                    ),
                    if (_scheduledFor != null)
                      TextButton(
                        onPressed: _loading
                            ? null
                            : () {
                                setState(() {
                                  _scheduledFor = null;
                                  _error = null;
                                });
                              },
                        child: const Text('Solicitar ahora'),
                      ),
                    if (_needsPassengers) ...[
                      const SizedBox(height: 16),
                      TextFormField(
                        controller: _passengerController,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(
                          labelText: 'Cantidad de pasajeros',
                          prefixIcon: Icon(Icons.groups_outlined),
                        ),
                      ),
                    ],
                    if (_isCargo) ...[
                      const SizedBox(height: 16),
                      TextFormField(
                        controller: _cargoWeightController,
                        keyboardType: const TextInputType.numberWithOptions(
                          decimal: true,
                        ),
                        decoration: const InputDecoration(
                          labelText: 'Peso aproximado (kg)',
                          prefixIcon: Icon(Icons.scale_outlined),
                        ),
                      ),
                      const SizedBox(height: 16),
                      TextFormField(
                        controller: _cargoVolumeController,
                        keyboardType: const TextInputType.numberWithOptions(
                          decimal: true,
                        ),
                        decoration: const InputDecoration(
                          labelText: 'Volumen aproximado (m³)',
                          prefixIcon: Icon(Icons.inventory_2_outlined),
                        ),
                      ),
                    ],
                    const SizedBox(height: 16),
                    TextFormField(
                      controller: _distanceController,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                      decoration: const InputDecoration(
                        labelText: 'Distancia aproximada en km (opcional)',
                        prefixIcon: Icon(Icons.route_outlined),
                      ),
                    ),
                    const SizedBox(height: 16),
                    TextFormField(
                      controller: _stopCountController,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: 'Paradas adicionales',
                        prefixIcon: Icon(Icons.add_location_alt_outlined),
                      ),
                    ),
                    if (_isCargo) ...[
                      const SizedBox(height: 12),
                      SwitchListTile.adaptive(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Necesito ayuda para cargar'),
                        value: _loadHelp,
                        onChanged: (value) {
                          setState(() {
                            _loadHelp = value;
                          });
                        },
                      ),
                      SwitchListTile.adaptive(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Necesito ayuda para descargar'),
                        value: _unloadHelp,
                        onChanged: (value) {
                          setState(() {
                            _unloadHelp = value;
                          });
                        },
                      ),
                    ],
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Servicio urgente'),
                      value: _urgent,
                      onChanged: (value) {
                        setState(() {
                          _urgent = value;
                        });
                      },
                    ),
                    const SizedBox(height: 8),
                    TextFormField(
                      controller: _notesController,
                      minLines: 3,
                      maxLines: 5,
                      decoration: const InputDecoration(
                        labelText: 'Notas (opcional)',
                        alignLabelWithHint: true,
                      ),
                    ),
                    if (_error != null) ...[
                      const SizedBox(height: 16),
                      Text(_error!, style: const TextStyle(color: kDanger)),
                    ],
                    const SizedBox(height: 24),
                    FilledButton(
                      onPressed: _loading ? null : _requestQuote,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        child: _loading
                            ? const SizedBox(
                                width: 22,
                                height: 22,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Text('Ver precio recomendado'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class MarketplaceCustomerQuoteScreen extends StatefulWidget {
  const MarketplaceCustomerQuoteScreen({
    required this.service,
    required this.session,
    required this.serviceOption,
    required this.draft,
    this.scheduledFor,
    super.key,
  });

  final MarketplaceCustomerService service;
  final MarketplaceCustomerSessionSnapshot session;
  final MarketplaceCustomerServiceOption serviceOption;
  final MarketplaceCustomerRequestDraft draft;
  final DateTime? scheduledFor;

  @override
  State<MarketplaceCustomerQuoteScreen> createState() =>
      _MarketplaceCustomerQuoteScreenState();
}

class _MarketplaceCustomerQuoteScreenState
    extends State<MarketplaceCustomerQuoteScreen> {
  late final TextEditingController _priceController;

  bool _warningAcknowledged = false;
  bool _publishing = false;

  String? _error;
  String? _publishIdempotencyKey;
  String? _publishPayloadSignature;

  MarketplaceCustomerRequestDraft get draft => widget.draft;

  @override
  void initState() {
    super.initState();

    _priceController = TextEditingController(
      text: _priceInput(draft.recommendedPrice),
    );
  }

  @override
  void dispose() {
    _priceController.dispose();
    super.dispose();
  }

  String _priceInput(double value) {
    if (value == value.roundToDouble()) {
      return value.toStringAsFixed(0);
    }

    return value.toStringAsFixed(2);
  }

  double? _currentPrice() {
    final text = _priceController.text.trim().replaceAll(',', '.');

    final value = double.tryParse(text);

    if (value == null || value <= 0) {
      return null;
    }

    return (value * 100).round() / 100;
  }

  String _publicationError(Object error) {
    final value = error.toString();

    if (value.contains('PRICE_QUOTE_STALE')) {
      return 'La tarifa cambió desde que calculamos el precio. '
          'Regresa y vuelve a calcular la solicitud.';
    }

    if (value.contains('FINAL_PRICE_BELOW_MINIMUM')) {
      return 'El precio está por debajo del mínimo permitido.';
    }

    if (value.contains('PRICE_WARNING_ACKNOWLEDGEMENT_REQUIRED')) {
      return 'Debes confirmar la advertencia de precio bajo.';
    }

    if (value.contains('JOB_NOT_REQUESTED')) {
      return 'Esta solicitud ya fue publicada o ya no puede publicarse.';
    }

    if (value.contains('SCHEDULED_TIME_EXPIRED')) {
      return 'La hora programada ya venció. '
          'Regresa y actualiza la solicitud.';
    }

    return 'No pudimos publicar la solicitud. '
        'Revisa tu conexión e inténtalo otra vez.';
  }

  void _useRecommendedPrice() {
    setState(() {
      _priceController.text = _priceInput(draft.recommendedPrice);
      _warningAcknowledged = false;
      _error = null;
    });
  }

  Future<void> _publish() async {
    final price = _currentPrice();

    if (price == null) {
      setState(() {
        _error = 'Escribe un precio válido.';
      });
      return;
    }

    if (draft.isBelowMinimum(price)) {
      setState(() {
        _error = 'El mínimo permitido es '
            '${_priceInput(draft.minimumPrice)} '
            '${draft.currency}.';
      });
      return;
    }

    final warningRequired = draft.requiresWarningFor(price);

    if (warningRequired && !_warningAcknowledged) {
      setState(() {
        _error = 'Confirma la advertencia antes de publicar.';
      });
      return;
    }

    final warningAck = warningRequired && _warningAcknowledged;

    final payloadSignature = jsonEncode({
      'job_id': draft.jobId,
      'final_price': price,
      'price_warning_acknowledged': warningAck,
    });

    if (_publishPayloadSignature != payloadSignature ||
        _publishIdempotencyKey == null) {
      _publishPayloadSignature = payloadSignature;
      _publishIdempotencyKey = _marketplaceUuid();
    }

    setState(() {
      _publishing = true;
      _error = null;
    });

    try {
      final publication = await widget.service.publishJob(
        sessionId: widget.session.sessionId,
        sessionToken: widget.session.token,
        jobId: draft.jobId,
        finalPrice: price,
        priceWarningAcknowledged: warningAck,
        idempotencyKey: _publishIdempotencyKey!,
      );

      final sessionStore = MarketplaceCustomerSessionStore(Hive.box(_metaBox));

      await sessionStore.saveActiveJobId(publication.jobId);

      if (!mounted) return;

      Navigator.of(context).pushReplacement(
        MaterialPageRoute<void>(
          builder: (_) => MarketplaceCustomerTrackingScreen(
            service: widget.service,
            session: widget.session,
            jobId: publication.jobId,
            onDone: sessionStore.clearActiveJobId,
          ),
        ),
      );
    } catch (error) {
      if (!mounted) return;

      setState(() {
        _error = _publicationError(error);
      });
    } finally {
      if (mounted) {
        setState(() {
          _publishing = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final price = _currentPrice();
    final belowMinimum = price != null && draft.isBelowMinimum(price);
    final warningRequired = price != null && draft.requiresWarningFor(price);

    return Scaffold(
      appBar: AppBar(title: const Text('Precio y publicación')),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    widget.serviceOption.name,
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  const SizedBox(height: 24),
                  Text(
                    widget.scheduledFor == null
                        ? 'Solicitud inmediata'
                        : 'Servicio programado: ${DateFormat('dd/MM/yyyy HH:mm').format(widget.scheduledFor!)}',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 16),
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        children: [
                          Text(
                            'Precio recomendado',
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                          const SizedBox(height: 12),
                          Text(
                            '${draft.recommendedPrice.toStringAsFixed(0)} '
                            '${draft.currency}',
                            style: Theme.of(context).textTheme.displaySmall,
                          ),
                          const SizedBox(height: 12),
                          Text(
                            'Puedes aceptarlo, aumentarlo o reducirlo '
                            'antes de publicar.',
                            textAlign: TextAlign.center,
                            style: Theme.of(
                              context,
                            ).textTheme.bodyMedium?.copyWith(color: kMuted),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 20),
                  TextFormField(
                    controller: _priceController,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    onChanged: (_) {
                      setState(() {
                        _warningAcknowledged = false;
                        _error = null;
                      });
                    },
                    decoration: InputDecoration(
                      labelText: 'Tu precio',
                      suffixText: draft.currency,
                      prefixIcon: const Icon(Icons.payments_outlined),
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextButton(
                    onPressed: _publishing ? null : _useRecommendedPrice,
                    child: const Text('Usar precio recomendado'),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Mínimo permitido: '
                    '${_priceInput(draft.minimumPrice)} '
                    '${draft.currency}',
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: belowMinimum ? kDanger : kMuted,
                        ),
                  ),
                  if (warningRequired && !belowMinimum) ...[
                    const SizedBox(height: 20),
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Icon(
                                  Icons.warning_amber_rounded,
                                  color: kTertiary,
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Text(
                                    'Este precio está por debajo '
                                    'del nivel recomendado. '
                                    'Puede reducir la probabilidad '
                                    'de que un transportista acepte '
                                    'la solicitud.',
                                    style: Theme.of(
                                      context,
                                    ).textTheme.bodyMedium,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            CheckboxListTile(
                              contentPadding: EdgeInsets.zero,
                              controlAffinity: ListTileControlAffinity.leading,
                              title: const Text(
                                'Entiendo y quiero publicar '
                                'con este precio.',
                              ),
                              value: _warningAcknowledged,
                              onChanged: _publishing
                                  ? null
                                  : (value) {
                                      setState(() {
                                        _warningAcknowledged = value ?? false;
                                        _error = null;
                                      });
                                    },
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                  if (_error != null) ...[
                    const SizedBox(height: 16),
                    Text(_error!, style: const TextStyle(color: kDanger)),
                  ],
                  const SizedBox(height: 24),
                  FilledButton(
                    onPressed: _publishing ? null : _publish,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      child: _publishing
                          ? const SizedBox(
                              width: 22,
                              height: 22,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Text('Publicar solicitud'),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'El pago se realiza directamente al '
                    'transportista. TUKTUK no cobra el viaje '
                    'al cliente.',
                    textAlign: TextAlign.center,
                    style: Theme.of(
                      context,
                    ).textTheme.bodySmall?.copyWith(color: kMuted),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

DateTime marketplaceSchedulePickerInitialDate(
  DateTime now,
  DateTime? scheduledFor,
) {
  if (scheduledFor != null && scheduledFor.isAfter(now)) {
    return scheduledFor;
  }

  return now.add(const Duration(minutes: 30));
}

String _marketplaceUuid() {
  final random = Random.secure();
  final bytes = List<int>.generate(16, (_) => random.nextInt(256));

  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;

  String hex(int value) => value.toRadixString(16).padLeft(2, '0');

  final value = bytes.map(hex).join();

  return '${value.substring(0, 8)}-'
      '${value.substring(8, 12)}-'
      '${value.substring(12, 16)}-'
      '${value.substring(16, 20)}-'
      '${value.substring(20)}';
}
