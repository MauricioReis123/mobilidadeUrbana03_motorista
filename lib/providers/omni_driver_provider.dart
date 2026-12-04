import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:firebase_database/firebase_database.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../config/omni_integration_contracts.dart';
import '../models/omni_models.dart';
import '../services/auth_service.dart';
import '../services/backend_service.dart';
import '../services/behavioral_antifraud_engine.dart';
import '../services/driver_notification_service.dart';
import '../services/firebase_service.dart';
import '../services/location_service.dart';
import '../services/sound_service.dart';
import '../services/vision_service.dart';
import '../services/voice_call_service.dart';
import '../services/voice_synthesis_service.dart';
import '../utils/document_validators.dart';
import '../utils/driver_onboarding.dart';
import '../utils/vehicle_catalog.dart';

class DocumentUploadCrossResult {
  final String? faceMatchStatus; // 'MATCHED' | 'MISMATCH' | 'WAITING_FACE'
  final String? faceMatchMessage;
  final String? dataMatchStatus; // 'FIRST_DOC' | 'MATCHED' | 'MISMATCH'
  final String? dataMatchMessage;

  const DocumentUploadCrossResult({
    this.faceMatchStatus,
    this.faceMatchMessage,
    this.dataMatchStatus,
    this.dataMatchMessage,
  });
}

/// Estado Reativo Global OMNI Motorista — 1:1 com src/context/OmniDriverContext.tsx
class OmniDriverProvider extends ChangeNotifier {
  static const String _driverStorageKey = 'omni_driver_profile_v3';
  static const String _vehiclesStorageKey = 'omni_driver_vehicles_v3';
  static const String _documentsStorageKey = 'omni_driver_documents_v3';
  static const String _runtimeSnapshotStorageKey =
      'omni_driver_runtime_snapshot_v1';
  static const String _activeTripRecoveryKey = 'omni_active_trip_recovery_v2';

  final OmniBackendService backend;
  final OmniLocationService locationService;
  final OmniFirebaseService? firebaseService;
  final DriverNotificationService? notificationService;
  final OmniAuthService authService = OmniAuthService();
  final OmniVoiceSynthesisService voiceService = OmniVoiceSynthesisService();
  final OmniVoiceCallService voiceCallService = OmniVoiceCallService();

  late OmniDriver _driver;
  late List<OmniVehicle> _vehicles;
  late List<DriverDocument> _documents;
  late List<WalletTransaction> _transactions;
  late List<CompletedTripRecord> _tripHistory;
  late List<PrivateTripOffer> _privateOffers;
  late List<ChatMessage> _chatMessages;
  late List<SmartAlert> _alerts;

  OmniTrip? _incomingTrip;
  OmniTrip? _activeTrip;
  OmniTrip? _queuedChainedTrip;
  bool _expiryAlertsEvaluatedThisSession = false;
  int _dispatchCountdown = 15;
  int? _incomingExpiresAtMs;
  List<OmniCoordinate> _routePolyline = [];
  double _driverHeading = 0.0;

  // Autenticação e Sessão Persistente
  bool _authChecked = false;
  OmniAuthSession? _authSession;
  bool _authBusy = false;
  String? _authError;
  String _deviceId = '';

  // Navegação e UI
  MainTab _activeTab = MainTab.map;
  ProfileSubTab _profileSubTab = ProfileSubTab.personal;
  bool _mapDarkMode = true;
  bool _muted = false;
  bool _isSosActive = false;
  bool _biometricModalOpen = false;
  bool _stepperModalOpen = false;
  int? _stepperInitialStep;
  bool _safetyModalOpen = false;
  bool _chatOpen = false;
  int _unreadChatCount = 0;
  String? _documentCaptureDocId;
  bool _documentCaptureAutoCamera = true;
  int _recenterTick = 0;
  bool _isRunningFingerprintDocCheck = false;
  int _recentVehicleSwitches = 0;
  bool _ownerTestHiredMode = false;
  bool _ownerTestBusy = false;
  bool _isPollingDispatch = false;
  bool _isPollingChat = false;
  bool _isPollingTripStatus = false;
  bool _backendVerifiedOwner = false;
  String _ownerMatchedBy = 'none';
  bool _initialStateHydrated = false;
  bool _persistInFlight = false;
  bool _persistPendingDirty = false;
  bool _reconcilingRuntime = false;
  bool _rtdbWasConnected = true;

  Timer? _dispatchTimer;
  Timer? _dispatchPollTimer;
  Timer? _chatPollTimer;
  Timer? _tripStatusPollTimer;
  Timer? _locationStreamTimer;
  Timer? _privateOffersPollTimer;
  Timer? _offlineRecoveryWatchdogTimer;

  StreamSubscription<DatabaseEvent>? _dispatchRtdbSub;
  StreamSubscription<DatabaseEvent>? _chatRtdbSub;
  StreamSubscription<DatabaseEvent>? _tripStatusRtdbSub;
  StreamSubscription<DatabaseEvent>? _privateOffersRtdbSub;
  StreamSubscription<DatabaseEvent>? _payoutsRtdbSub;
  StreamSubscription<DatabaseEvent>? _rtdbConnectionSub;

  final Set<String> _knownChatMessageIds = {};
  final Set<String> _dismissedDispatchIds = {};
  final Set<String> _terminalTripIds = {};

  OmniDriverProvider({
    required this.backend,
    required this.locationService,
    this.firebaseService,
    this.notificationService,
  }) {
    _initDefaults();
    firebaseService?.addListener(_onFirebaseServiceChanged);
    notificationService?.addListener(_onNotificationServiceChanged);
    voiceService.addListener(_onNotificationServiceChanged);
    voiceCallService.addListener(_onNotificationServiceChanged);
    _loadPersistedState();
  }

  void _onNotificationServiceChanged() {
    notifyListeners();
  }

  void _onFirebaseServiceChanged() {
    _bindVoiceCallDependencies();
    _attachRtdbConnectionListener();
    if (_activeTrip != null) {
      _startTripRealtimeListeners(_activeTrip!.tripId);
    }
    notifyListeners();
  }

  String get backendDomain => backend.configuredDomain;
  String get backendScheme => backend.configuredScheme;
  String get backendAjaxUrl => backend.resolvedAjaxUrl;
  bool get hasCustomBackendDomain => backend.hasCustomDomainCached;

  Future<Map<String, String>> setBackendScheme(
    String scheme, {
    String? currentRawDomain,
  }) async {
    final res = await backend.setConfiguredScheme(
      scheme,
      currentRawDomain: currentRawDomain,
    );
    unawaited(OmniSoundService.playChatBeep());
    notifyListeners();
    return res;
  }

  Future<Map<String, String>> saveBackendDomain(
    String rawDomain, {
    String? scheme,
    bool prewarm = true,
  }) async {
    final res = await backend.saveConfiguredDomain(
      rawDomain,
      scheme: scheme,
      prewarm: prewarm,
    );
    unawaited(OmniSoundService.playSuccess());
    notifyListeners();
    return res;
  }

  Future<Map<String, String>> resetBackendDomain() async {
    final res = await backend.resetConfiguredDomain();
    unawaited(OmniSoundService.playChatBeep());
    notifyListeners();
    return res;
  }

  Future<Map<String, dynamic>> testBackendDomain() async {
    final res = await backend.testRouterConnection();
    notifyListeners();
    return res;
  }

  void _initDefaults() {
    _driver = const OmniDriver(
      id: 'usr_drv_local',
      name: '',
      cpf: '',
      rg: '',
      rgIssuer: '',
      birthDate: '',
      email: '',
      phone: '',
      cnhNumber: '',
      cnhCategory: '',
      cnhExpiry: '',
      cnhIssueState: '',
      cnhEar: false,
      operationalCity: '',
      bio: '',
      address: DriverAddress(
        cep: '',
        street: '',
        number: '',
        complement: '',
        neighborhood: '',
        city: '',
        state: '',
      ),
      workPreferences: DriverWorkPreferences(
        acceptsPassengers: true,
        acceptsDeliveries: true,
        acceptsPrivateTrips: true,
        acceptsCash: true,
        acceptsPets: false,
        acceptsLargeLuggage: false,
        hasEar: false,
        maxRadiusKm: 15,
      ),
      complianceRites: ComplianceRites(
        acceptedTerms: false,
        acceptedPrivacyLgpd: false,
        acceptedZeroTolerance: false,
        completedSafetyBriefing: false,
        termsVersion: 'OMNI-BR-2025.2',
      ),
      rating: 5.0,
      acceptanceRate: 100.0,
      cancellationRate: 0.0,
      totalTrips: 0,
      clubTier: 'INICIAL',
      avatarUrl: '',
      faceMatchRg: FaceMatchEntry(status: 'PENDING'),
      faceMatchCnh: FaceMatchEntry(status: 'PENDING'),
      isOnline: false,
      isBiometricVerified: false,
      walletBalance: 0.0,
      todayEarnings: 0.0,
      todayTripsCount: 0,
      onlineHoursToday: 0.0,
      referralCode: 'OMNI-DRIVER',
      referralsCount: 0,
      referralEarnings: 0.0,
      behavioralRisk: BehavioralRiskState(
        accountStatus: 'PENDING_SUBMISSION',
        riskScore: 0,
        riskLevel: 'LOW',
        revalidationRequired: false,
        vehicleSwitchCountRecent: 0,
        incidentCount: 0,
        events: const [],
        deviceFingerprint: 'OMNI-DEV-PRIMARY',
      ),
    );

    _vehicles = const [];

    _documents = const [
      DriverDocument(
        id: 'doc_cpf',
        name: 'CPF — Cadastro de Pessoa Física',
        type: 'CPF',
        status: 'PENDING',
        updatedAt: 'Aguardando envio',
      ),
      DriverDocument(
        id: 'doc_rg',
        name: 'RG / CIN — Identidade com Foto',
        type: 'RG',
        status: 'PENDING',
        updatedAt: 'Aguardando envio',
      ),
      DriverDocument(
        id: 'doc_cnh',
        name: 'CNH Digital com Observação EAR',
        type: 'CNH_EAR',
        status: 'PENDING',
        updatedAt: 'Aguardando envio',
      ),
      DriverDocument(
        id: 'doc_crlv',
        name: 'CRLV-e Digital (Licenciamento Anual)',
        type: 'CRLV',
        status: 'PENDING',
        updatedAt: 'Aguardando envio',
      ),
      DriverDocument(
        id: 'doc_bg',
        name: 'Certidão Antecedentes Criminais (PF / TJ Estadual)',
        type: 'BACKGROUND_CHECK',
        status: 'PENDING',
        updatedAt: 'Aguardando envio',
      ),
      DriverDocument(
        id: 'doc_res',
        name: 'Comprovante de Residência (últimos 90 dias)',
        type: 'RESIDENCE_PROOF',
        status: 'PENDING',
        updatedAt: 'Pendente envio',
      ),
      DriverDocument(
        id: 'doc_photo',
        name: 'Foto de Perfil Padrão (Fundo Neutro)',
        type: 'PROFILE_PHOTO',
        status: 'PENDING',
        updatedAt: 'Aguardando envio',
      ),
    ];

    _transactions = const [];

    _tripHistory = const [];

    _privateOffers = const [];

    _chatMessages = const [];

    _alerts = const [];
  }

  /// Grava arquivo real capturado no diretório persistente de documentos do aplicativo
  Future<String> persistCapturedMedia(Uint8List bytes, String prefix) async {
    final dir = await getApplicationDocumentsDirectory();
    final mediaDir = Directory('${dir.path}/omni_media');
    if (!mediaDir.existsSync()) {
      await mediaDir.create(recursive: true);
    }
    final file = File(
      '${mediaDir.path}/${prefix}_${DateTime.now().millisecondsSinceEpoch}.jpg',
    );
    await file.writeAsBytes(bytes, flush: true);
    return file.path;
  }

  bool _isTerminalTripStatus(TripStatus status) =>
      status == TripStatus.completed || status == TripStatus.cancelled;

  bool _isActiveTripStatusCode(String rawStatus) {
    final up = rawStatus.trim().toUpperCase();
    return up == 'ACCEPTED' ||
        up == 'DRIVER_EN_ROUTE' ||
        up == 'DRIVER_ARRIVED' ||
        up == 'BOARDING_CONFIRMED' ||
        up == 'IN_PROGRESS' ||
        up == 'TRIP_IN_PROGRESS';
  }

  int _tripProgressionRank(TripStatus status) {
    switch (status) {
      case TripStatus.idle:
      case TripStatus.searching:
      case TripStatus.dispatching:
        return 0;
      case TripStatus.accepted:
      case TripStatus.driverEnRoute:
        return 1;
      case TripStatus.driverArrived:
        return 2;
      case TripStatus.boardingConfirmed:
        return 3;
      case TripStatus.tripInProgress:
        return 4;
      case TripStatus.completed:
      case TripStatus.cancelled:
        return 5;
    }
  }

  bool _hasRecoverableActiveTripInPrefs(
    SharedPreferences prefs, {
    String? expectedDriverId,
  }) {
    for (final key in [_activeTripRecoveryKey, _runtimeSnapshotStorageKey]) {
      try {
        final raw = prefs.getString(key);
        if (raw == null || raw.trim().isEmpty) continue;
        final snap = jsonDecode(raw);
        if (snap is! Map) continue;
        final snapDriverId = (snap['driver_id'] ?? '').toString().trim();
        if (expectedDriverId != null &&
            expectedDriverId.trim().isNotEmpty &&
            snapDriverId.isNotEmpty &&
            snapDriverId != 'usr_drv_local' &&
            snapDriverId != expectedDriverId.trim()) {
          continue;
        }
        final activeMap = snap['active_trip'];
        if (activeMap is Map) {
          final st = (activeMap['status'] ?? '').toString().toUpperCase();
          final tid = (activeMap['trip_id'] ?? '').toString().trim();
          if (tid.isNotEmpty && _isActiveTripStatusCode(st)) {
            return true;
          }
        }
      } catch (_) {}
    }
    return false;
  }

  Future<void> _loadPersistedState() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _deviceId = await authService.getOrCreateDeviceId();
      final savedSession = await authService.loadSession();
      if (savedSession != null && !savedSession.isExpired) {
        _authSession = savedSession;
        backend.setAuthToken(savedSession.sessionToken);
      } else if (savedSession != null &&
          savedSession.isExpired &&
          _hasRecoverableActiveTripInPrefs(
            prefs,
            expectedDriverId: savedSession.driverId,
          )) {
        // Offline / expiração durante corrida em andamento: mantém sessão em modo de recuperação segura
        _authSession = savedSession;
        backend.setAuthToken(savedSession.sessionToken);
      } else {
        if (savedSession != null && savedSession.isExpired) {
          await authService.clearSession();
        }
        _authSession = null;
        backend.clearAuthToken();
      }

      bool hasPersistedDriverOnline = false;

      if (_authSession != null) {
        try {
          final dJson = prefs.getString(_driverStorageKey);
          if (dJson != null) {
            var loaded =
                OmniDriver.fromJson(jsonDecode(dJson) as Map<String, dynamic>);
            if (loaded.id == _authSession!.driverId ||
                _authSession!.driverId.isEmpty) {
              if (loaded.avatarFilePath != null &&
                  File(loaded.avatarFilePath!).existsSync()) {
                try {
                  final bytes =
                      await File(loaded.avatarFilePath!).readAsBytes();
                  loaded = loaded.copyWith(avatarBytes: bytes);
                } catch (_) {}
              }
              if (loaded.capturedOvalFacePath != null &&
                  File(loaded.capturedOvalFacePath!).existsSync()) {
                try {
                  final bytes =
                      await File(loaded.capturedOvalFacePath!).readAsBytes();
                  loaded = loaded.copyWith(capturedOvalFaceBytes: bytes);
                } catch (_) {}
              }
              _driver = loaded;
              hasPersistedDriverOnline = true;
            }
          }
        } catch (e) {
          debugPrint('[OMNI Recovery] Aviso ao carregar perfil local: $e');
        }

        try {
          final vJson = prefs.getString(_vehiclesStorageKey);
          if (vJson != null && _driver.id == _authSession!.driverId) {
            final list = jsonDecode(vJson) as List<dynamic>;
            if (list.isNotEmpty) {
              const legacyRenavamFix = {
                '01284950122': '01284950120',
                '01394811209': '01394811206',
                '01450298111': '01450298114',
              };
              _vehicles = list
                  .whereType<Map>()
                  .map((m) =>
                      OmniVehicle.fromJson(Map<String, dynamic>.from(m)))
                  .map((v) =>
                      (v.renavam != null && legacyRenavamFix.containsKey(v.renavam))
                          ? v.copyWith(renavam: legacyRenavamFix[v.renavam])
                          : v)
                  .toList();
            }
          }
        } catch (e) {
          debugPrint('[OMNI Recovery] Aviso ao carregar veículos locais: $e');
        }

        try {
          final docJson = prefs.getString(_documentsStorageKey);
          if (docJson != null && _driver.id == _authSession!.driverId) {
            final list = jsonDecode(docJson) as List<dynamic>;
            if (list.isNotEmpty) {
              final loadedDocs = <DriverDocument>[];
              for (final item in list.whereType<Map>()) {
                try {
                  var doc =
                      DriverDocument.fromJson(Map<String, dynamic>.from(item));
                  if (doc.filePath != null &&
                      !doc.filePath!.toLowerCase().endsWith('.pdf') &&
                      File(doc.filePath!).existsSync()) {
                    try {
                      final b = await File(doc.filePath!).readAsBytes();
                      doc = doc.copyWith(fileBytes: b);
                    } catch (_) {}
                  }
                  if (doc.faceFilePath != null &&
                      doc.faceFilePath!.isNotEmpty &&
                      File(doc.faceFilePath!).existsSync()) {
                    try {
                      final fb = await File(doc.faceFilePath!).readAsBytes();
                      doc = doc.copyWith(faceFileBytes: fb);
                    } catch (_) {}
                  }
                  loadedDocs.add(doc);
                } catch (_) {}
              }
              if (loadedDocs.isNotEmpty) {
                _documents = loadedDocs;
              }
            }
          }
        } catch (e) {
          debugPrint('[OMNI Recovery] Aviso ao carregar documentos locais: $e');
        }

        final s = _authSession!;
        _driver = _driver.copyWith(
          id: s.driverId,
          name: _driver.name.trim().isNotEmpty ? _driver.name : s.fullName,
          email: (s.email.isNotEmpty) ? s.email : _driver.email,
          cpf: _driver.cpf.trim().isNotEmpty ? _driver.cpf : s.cpf,
          username: s.username.isNotEmpty ? s.username : _driver.username,
          role: s.isOwner ? 'owner' : 'driver',
          isAppOwner: s.isOwner,
          admissionStatus: s.isOwner ? 'aprovado' : s.admissionStatus,
          emailVerified:
              s.isOwner ? true : (s.emailVerified || _driver.emailVerified),
          authProvider: s.authProvider,
        );
        _backendVerifiedOwner = s.isOwner;
        _ownerMatchedBy = s.isOwner ? 'wp_admin_session' : 'none';

        // CRÍTICO: Restaura corrida ativa, histórico, transações, polyline e chat ANTES de qualquer persistência
        _restoreRuntimeSnapshotFromPrefs(prefs);

        if (s.isOwner) {
          await unlockAllOnboardingForSimulation(persist: false);
          _ownerTestHiredMode = true;
          _driver = _driver.copyWith(
            isOnline: (_activeTrip != null || hasPersistedDriverOnline)
                ? (_activeTrip != null ? true : _driver.isOnline)
                : true,
            admissionStatus: 'aprovado',
            emailVerified: true,
            role: 'owner',
            isAppOwner: true,
          );
          _stepperModalOpen = false;
        } else {
          final status = onboardingStatus;
          if (!status.isDriverFullyApproved &&
              _driver.isOnline &&
              _activeTrip == null) {
            _driver = _driver.copyWith(isOnline: false);
          }
          _stepperModalOpen = _activeTrip == null && !status.isDriverFullyApproved;
        }

        _initialStateHydrated = true;
        unawaited(_persistAll());
      } else {
        _stepperModalOpen = false;
        _initialStateHydrated = true;
      }

      unawaited(voiceService.initialize(
        backend: backend,
        firebaseService: firebaseService,
      ));
      voiceService.syncDriverVoicePreferences(
        enabled: _driver.workPreferences?.voiceSynthesisEnabled == true,
        preferredFreeVoiceId: _driver.workPreferences?.preferredFreeVoiceId,
      );
      _bindVoiceCallDependencies();
      _startConnectivityAndRecoveryWatchdog();

      _authChecked = true;
      notifyListeners();

      await _initializePushNotifications();
      if (isAuthenticated) {
        if (_activeTrip != null) {
          _activateRecoveredTripServices(_activeTrip!);
        }
        unawaited(_revalidateSessionWithBackend());
        unawaited(_hydrateStateFromBackendAndRtdb());
        _startPrivateOffersAndPayoutsListeners();
        if (_driver.isOnline && isDriverFullyApproved) {
          _startDispatchPolling();
          _startLocationTelemetryHeartbeat();
        }
        unawaited(
          Future.microtask(() => evaluateProactiveDocumentExpiryAlerts()),
        );
      }
    } catch (e) {
      debugPrint('[OMNI Provider] Erro ao ler estado autenticado: $e');
      _initialStateHydrated = true;
      _authChecked = true;
      notifyListeners();
    }
  }

  void _activateRecoveredTripServices(OmniTrip trip) {
    _stepperModalOpen = false;
    _activeTab = MainTab.map;
    if (_routePolyline.isEmpty) {
      _recalculateRouteForActiveTrip();
    }
    _startTripRealtimeListeners(trip.tripId);
    _startLocationTelemetryHeartbeat();
    _bindVoiceCallDependencies();
    unawaited(_loadChatHistoryFromBackend(trip.tripId));
    unawaited(_refreshActiveTripPolylineAndRemoteStatus());
  }

  bool _snapshotBelongsToDriver(Map snap) {
    final snapDriverId = (snap['driver_id'] ?? '').toString().trim();
    if (snapDriverId.isEmpty ||
        _driver.id.isEmpty ||
        snapDriverId == 'usr_drv_local' ||
        snapDriverId == _driver.id) {
      return true;
    }
    final snapEmail = (snap['driver_email'] ?? '').toString().trim().toLowerCase();
    final curEmail = (_driver.email ?? '').trim().toLowerCase();
    if (snapEmail.isNotEmpty && curEmail.isNotEmpty && snapEmail == curEmail) {
      return true;
    }
    return false;
  }

  void _restoreRuntimeSnapshotFromPrefs(SharedPreferences prefs) {
    Map<String, dynamic>? snap;
    try {
      final rawSnap = prefs.getString(_runtimeSnapshotStorageKey);
      if (rawSnap != null && rawSnap.trim().isNotEmpty) {
        final decoded = jsonDecode(rawSnap);
        if (decoded is Map && _snapshotBelongsToDriver(decoded)) {
          snap = Map<String, dynamic>.from(decoded);
        }
      }
    } catch (e) {
      debugPrint('[OMNI Recovery] Snapshot principal corrompido: $e');
    }

    Map<String, dynamic>? recoverySnap;
    try {
      final rawRec = prefs.getString(_activeTripRecoveryKey);
      if (rawRec != null && rawRec.trim().isNotEmpty) {
        final decoded = jsonDecode(rawRec);
        if (decoded is Map && _snapshotBelongsToDriver(decoded)) {
          recoverySnap = Map<String, dynamic>.from(decoded);
        }
      }
    } catch (e) {
      debugPrint('[OMNI Recovery] Snapshot atômico corrompido: $e');
    }

    if (snap == null && recoverySnap == null) return;

    // 1. Terminal trip IDs (evita ressurreição de corrida finalizada/cancelada offline)
    for (final src in [recoverySnap, snap]) {
      if (src == null) continue;
      try {
        if (src['terminal_trip_ids'] is List) {
          for (final id in src['terminal_trip_ids'] as List) {
            final clean = id.toString().trim();
            if (clean.isNotEmpty) _terminalTripIds.add(clean);
          }
        }
      } catch (_) {}
    }

    // 2. Navegação e flags de interface (isoladas)
    if (snap != null) {
      try {
        final tabId = (snap['active_tab'] ?? '').toString();
        if (tabId.isNotEmpty) {
          _activeTab = MainTab.values.firstWhere(
            (t) => t.id == tabId,
            orElse: () => MainTab.map,
          );
        }
        final subTabId = (snap['profile_sub_tab'] ?? '').toString();
        if (subTabId.isNotEmpty) {
          _profileSubTab = ProfileSubTab.values.firstWhere(
            (t) => t.id == subTabId,
            orElse: () => ProfileSubTab.personal,
          );
        }
        if (snap['map_dark_mode'] is bool) {
          _mapDarkMode = snap['map_dark_mode'] as bool;
        }
        if (snap['muted'] is bool) {
          _muted = snap['muted'] as bool;
          OmniSoundService.muted = _muted;
        }
        if (snap['is_sos_active'] is bool) {
          _isSosActive = snap['is_sos_active'] as bool;
        }
        if (snap['chat_open'] is bool) {
          _chatOpen = snap['chat_open'] as bool;
        }
        if (snap['owner_test_hired_mode'] is bool && isAuthorizedAppOwner) {
          _ownerTestHiredMode = snap['owner_test_hired_mode'] as bool;
        }
        if (snap['driver_heading'] is num) {
          _driverHeading = (snap['driver_heading'] as num).toDouble();
        }
      } catch (_) {}

      // 3. Transações (isoladas por item)
      try {
        if (snap['transactions'] is List) {
          final parsedTx = <WalletTransaction>[];
          for (final item in snap['transactions'] as List) {
            if (item is Map) {
              try {
                parsedTx.add(
                  WalletTransaction.fromJson(Map<String, dynamic>.from(item)),
                );
              } catch (_) {}
            }
          }
          _transactions = parsedTx;
        }
      } catch (_) {}

      // 4. Histórico de corridas (isolado por item)
      try {
        if (snap['trip_history'] is List) {
          final parsedHistory = <CompletedTripRecord>[];
          for (final item in snap['trip_history'] as List) {
            if (item is Map) {
              try {
                final rec = CompletedTripRecord.fromJson(
                  Map<String, dynamic>.from(item),
                );
                if (rec.tripId.isNotEmpty) {
                  parsedHistory.add(rec);
                  if (rec.status.toUpperCase() == 'COMPLETED' ||
                      rec.status.toUpperCase().startsWith('CANCELLED')) {
                    _terminalTripIds.add(rec.tripId);
                  }
                }
              } catch (_) {}
            }
          }
          _tripHistory = parsedHistory;
        }
      } catch (_) {}

      // 5. Ofertas particulares (isoladas por item)
      try {
        if (snap['private_offers'] is List) {
          final parsedOffers = <PrivateTripOffer>[];
          for (final item in snap['private_offers'] as List) {
            if (item is Map) {
              try {
                parsedOffers.add(
                  PrivateTripOffer.fromJson(Map<String, dynamic>.from(item)),
                );
              } catch (_) {}
            }
          }
          _privateOffers = parsedOffers;
        }
      } catch (_) {}
    }

    // 6. Polyline e Chat (prioriza recoverySnap atômico se mais recente)
    final primarySource = _pickNewerSnapshot(recoverySnap, snap);
    final secondarySource = primarySource == recoverySnap ? snap : recoverySnap;

    for (final src in [primarySource, secondarySource]) {
      if (src == null) continue;
      if (_routePolyline.isEmpty && src['route_polyline'] is List) {
        try {
          final pts = <OmniCoordinate>[];
          for (final item in src['route_polyline'] as List) {
            if (item is Map) {
              try {
                pts.add(OmniCoordinate.fromJson(Map<String, dynamic>.from(item)));
              } catch (_) {}
            }
          }
          _routePolyline = pts;
        } catch (_) {}
      }
      if (_chatMessages.isEmpty && src['chat_messages'] is List) {
        try {
          final msgs = <ChatMessage>[];
          for (final item in src['chat_messages'] as List) {
            if (item is Map) {
              try {
                msgs.add(ChatMessage.fromJson(Map<String, dynamic>.from(item)));
              } catch (_) {}
            }
          }
          _chatMessages = msgs;
          _knownChatMessageIds
            ..clear()
            ..addAll(_chatMessages.map((m) => m.id));
        } catch (_) {}
      }
      if (_unreadChatCount == 0 && src['unread_chat_count'] is num) {
        _unreadChatCount = (src['unread_chat_count'] as num).round();
      }
      if (src['is_sos_active'] == true) {
        _isSosActive = true;
      }
    }

    // 7. RECUPERAÇÃO PRIORITÁRIA DA CORRIDA ATIVA EM ANDAMENTO
    for (final src in [primarySource, secondarySource]) {
      if (_activeTrip != null) break;
      if (src == null || src['active_trip'] is! Map) continue;
      try {
        final restoredTrip = OmniTrip.fromJson(
          Map<String, dynamic>.from(src['active_trip'] as Map),
        );
        if (restoredTrip.tripId.isNotEmpty &&
            !_isTerminalTripStatus(restoredTrip.status) &&
            !_terminalTripIds.contains(restoredTrip.tripId)) {
          _activeTrip = restoredTrip;
          if (_routePolyline.isEmpty) {
            final targetCoords =
                restoredTrip.status == TripStatus.tripInProgress
                    ? (restoredTrip.pendingStops.isNotEmpty
                        ? restoredTrip.pendingStops.first.coords
                        : restoredTrip.destination.coords)
                    : restoredTrip.origin.coords;
            _routePolyline = OmniLocationService.generateRoutePolyline(
              locationService.currentLocation,
              targetCoords,
            );
          }
          _activeTab = MainTab.map;
          _stepperModalOpen = false;
          if (src['driver_was_online'] == true && !_driver.isOnline) {
            _driver = _driver.copyWith(isOnline: true);
          }
        }
      } catch (e) {
        debugPrint('[OMNI Recovery] Erro ao restaurar active_trip: $e');
      }
    }

    // Fallback: se o histórico contiver qualquer registro não-terminal, promove automaticamente para corrida ativa
    if (_activeTrip == null) {
      _recoverActiveTripFromHistoryIfAny();
    }

    // 8. Corrida encadeada na fila
    for (final src in [primarySource, secondarySource]) {
      if (_activeTrip == null || _queuedChainedTrip != null) break;
      if (src == null || src['queued_chained_trip'] is! Map) continue;
      try {
        final restoredChained = OmniTrip.fromJson(
          Map<String, dynamic>.from(src['queued_chained_trip'] as Map),
        );
        if (restoredChained.tripId.isNotEmpty &&
            restoredChained.tripId != _activeTrip!.tripId &&
            !_terminalTripIds.contains(restoredChained.tripId)) {
          _queuedChainedTrip = restoredChained;
        }
      } catch (_) {}
    }

    // 9. Despacho pendente (se ainda dentro do prazo)
    if (_activeTrip == null && snap != null && snap['incoming_trip'] is Map) {
      try {
        final expMs = (snap['incoming_expires_at_ms'] as num?)?.toInt();
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        if (expMs != null && expMs > nowMs) {
          final restoredIncoming = OmniTrip.fromJson(
            Map<String, dynamic>.from(snap['incoming_trip'] as Map),
          );
          if (restoredIncoming.tripId.isNotEmpty) {
            final remaining = ((expMs - nowMs) / 1000).ceil().clamp(1, 30);
            _incomingTrip = restoredIncoming;
            _incomingExpiresAtMs = expMs;
            _dispatchCountdown = remaining;
            _dispatchTimer?.cancel();
            _dispatchTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
              if (_dispatchCountdown <= 1) {
                timer.cancel();
                declineIncomingTrip();
              } else {
                _dispatchCountdown--;
                notifyListeners();
              }
            });
          }
        }
      } catch (_) {}
    }
  }

  Map<String, dynamic>? _pickNewerSnapshot(
    Map<String, dynamic>? a,
    Map<String, dynamic>? b,
  ) {
    if (a == null) return b;
    if (b == null) return a;
    final msA = (a['saved_at_ms'] as num?)?.toInt() ?? 0;
    final msB = (b['saved_at_ms'] as num?)?.toInt() ?? 0;
    return msA >= msB ? a : b;
  }

  bool _recoverActiveTripFromHistoryIfAny() {
    if (_activeTrip != null) return false;
    for (final rec in _tripHistory) {
      if (rec.tripId.isEmpty || _terminalTripIds.contains(rec.tripId)) continue;
      if (_isActiveTripStatusCode(rec.status)) {
        final status = _mapServerTripStatus(rec.status);
        final loc = locationService.currentLocation;
        _activeTrip = OmniTrip(
          tripId: rec.tripId,
          status: status,
          type: rec.type == 'DELIVERY' ? 'DELIVERY' : 'PASSENGER',
          category: rec.type == 'DELIVERY'
              ? VehicleCategory.omniFlashDelivery
              : activeVehicle.category,
          passenger: OmniPassenger(
            id: 'pas_${rec.tripId}',
            name: rec.passengerName,
            rating: 5.0,
            totalTrips: 0,
            avatarUrl: '',
            phoneMasked: 'Telefone protegido',
          ),
          origin: OmniPlace(
            address: rec.originAddress.isNotEmpty
                ? rec.originAddress
                : 'Ponto de embarque recuperado',
            shortName: rec.originAddress.isNotEmpty
                ? rec.originAddress.split(',').first
                : 'Embarque',
            coords: loc,
          ),
          destination: OmniPlace(
            address: rec.destinationAddress.isNotEmpty
                ? rec.destinationAddress
                : 'Destino da corrida recuperada',
            shortName: rec.destinationAddress.isNotEmpty
                ? rec.destinationAddress.split(',').first
                : 'Destino',
            coords: loc,
          ),
          distanceKm: rec.distanceKm,
          estimatedMinutes: rec.estimatedMinutes,
          fareTotal: rec.fareTotal,
          driverNetEarnings: rec.netEarnings > 0
              ? rec.netEarnings
              : double.parse((rec.fareTotal * 0.85).toStringAsFixed(2)),
          platformFee: rec.platformFee,
          paymentMethod: PaymentMethod.values.firstWhere(
            (pm) => pm.code == rec.paymentMethodCode.toUpperCase(),
            orElse: () => PaymentMethod.pix,
          ),
          otpPin: '',
          surgeMultiplier: 1.0,
          createdAt: DateTime.now().toIso8601String(),
          tollFee: rec.tollFee,
          extraStopFee: rec.extraStopFee,
        );
        _tripHistory =
            _tripHistory.where((r) => r.tripId != rec.tripId).toList();
        _activeTab = MainTab.map;
        _stepperModalOpen = false;
        return true;
      }
    }
    return false;
  }

  Future<void> _refreshActiveTripPolylineAndRemoteStatus() async {
    final trip = _activeTrip;
    if (trip == null) return;
    _recalculateRouteForActiveTrip();

    try {
      final rawTrip =
          await backend.readFromFirebaseRtdb(OmniRtdbPaths.tripRoot(trip.tripId));
      if (rawTrip is Map && _activeTrip?.tripId == trip.tripId) {
        await _reconcileActiveTripWithRemoteMap(
          Map<String, dynamic>.from(rawTrip),
        );
      }
    } catch (_) {}
  }

  Future<void> _reconcileActiveTripWithRemoteMap(
    Map<String, dynamic> rawTrip,
  ) async {
    final trip = _activeTrip;
    if (trip == null) return;

    final remoteStatusStr = (rawTrip['status'] ?? '').toString().trim();
    if (remoteStatusStr.isNotEmpty) {
      final up = remoteStatusStr.toUpperCase();
      if (up == 'CANCELLED' ||
          up == 'CANCELLED_BY_PASSENGER' ||
          up == 'COMPLETED') {
        _handleRemoteTripStatusChange(remoteStatusStr);
        return;
      }
      final remoteStatus = _mapServerTripStatus(remoteStatusStr);
      final localRank = _tripProgressionRank(trip.status);
      final remoteRank = _tripProgressionRank(remoteStatus);
      if (localRank > remoteRank && !trip.status.code.contains('CANCELLED')) {
        // O motorista avançou offline enquanto a internet estava fora: empurra estado local para RTDB/PHP
        unawaited(_pushActiveTripStateToRtdb(trip));
      } else {
        _applyRemoteTripRootUpdates(rawTrip);
      }
    } else {
      _applyRemoteTripRootUpdates(rawTrip);
    }
  }

  Future<void> _pushActiveTripStateToRtdb(OmniTrip trip) async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final String rtdbStatus = switch (trip.status) {
      TripStatus.driverEnRoute || TripStatus.accepted =>
        OmniTripStatus.driverEnRoute,
      TripStatus.driverArrived => OmniTripStatus.driverArrived,
      TripStatus.boardingConfirmed => OmniTripStatus.boardingConfirmed,
      TripStatus.tripInProgress => OmniTripStatus.inProgress,
      TripStatus.completed => OmniTripStatus.completed,
      TripStatus.cancelled => OmniTripStatus.cancelled,
      _ => OmniTripStatus.driverEnRoute,
    };
    await _syncTripBridgeToRtdb(
      trip.tripId,
      <String, dynamic>{
        OmniRtdbFields.status: rtdbStatus,
        if (trip.arrivedAtMs != null) 'arrived_at_ms': trip.arrivedAtMs,
        if (trip.waypoints.isNotEmpty)
          'waypoints': trip.waypoints.map((w) => w.toJson()).toList(),
        if (trip.extraStopFee > 0) 'extra_stop_fee': trip.extraStopFee,
        if (trip.tollFee > 0) 'toll_fee': trip.tollFee,
        ..._buildDriverPublicBridgePayload(),
        'recovered_sync_at_ms': nowMs,
      },
    );
    await _syncDriverOnlineBridgeRtdb();
  }

  Future<void> reconcileRuntimeStateOnResume() async {
    if (!isAuthenticated || _reconcilingRuntime) return;
    _reconcilingRuntime = true;
    try {
      await backend.flushOfflineOutbox();
      await _hydrateStateFromBackendAndRtdb();
      _bindVoiceCallDependencies();
      unawaited(voiceCallService.checkIncomingCallsNow());
      if (_activeTrip != null) {
        _startTripRealtimeListeners(_activeTrip!.tripId);
        _startLocationTelemetryHeartbeat();
        await _refreshActiveTripPolylineAndRemoteStatus();
      } else if (_driver.isOnline && isDriverFullyApproved) {
        unawaited(_pollPassengerDispatchQueue());
      }
    } finally {
      _reconcilingRuntime = false;
    }
  }

  Future<void> _initializePushNotifications() async {
    unawaited(voiceService.initialize(
      backend: backend,
      firebaseService: firebaseService,
    ));
    voiceService.syncDriverVoicePreferences(
      enabled: _driver.workPreferences?.voiceSynthesisEnabled == true,
      preferredFreeVoiceId: _driver.workPreferences?.preferredFreeVoiceId,
    );
    _bindVoiceCallDependencies();
    if (notificationService == null || firebaseService == null) return;
    await notificationService!.initialize(
      backend: backend,
      firebaseService: firebaseService!,
      driverId: _driver.id,
      initialCity: resolvedDriverCity,
      driverEmail: _driver.email,
      onDeepLink: handleNotificationDeepLink,
      onForegroundBanner: addAlert,
      onIncomingVoiceMessage: (msgId, title, body, source, data) {
        if (driverVoiceSynthesisEnabled) {
          final textToSpeak = source == 'passenger'
              ? body
              : (title.trim().isNotEmpty ? '$title. $body' : body);
          unawaited(voiceService.speakIncomingMessage(
            messageId: msgId,
            text: textToSpeak,
            source: source,
          ));
        }
      },
      onIncomingVoiceCall: (data) {
        unawaited(voiceCallService.checkIncomingCallFromData(data));
      },
    );
  }

  void _bindVoiceCallDependencies() {
    final trip = _activeTrip;
    final pid = trip?.passenger.id.trim() ?? '';
    final tid = trip?.tripId.trim() ?? '';
    final phoneMasked = trip?.passenger.phoneMasked.trim() ?? '';
    final contactKey = (tid.isNotEmpty || pid.isNotEmpty)
        ? voiceCallService.buildContactBridgeKey(
            tripId: tid,
            passengerId: pid,
            passengerPhoneMasked: phoneMasked,
          )
        : '';

    final altIds = <String>[
      if ((_authSession?.driverId ?? '').trim().isNotEmpty)
        _authSession!.driverId.trim(),
      'drv_default',
      'usr_drv_local',
    ];

    voiceCallService.bindDependencies(
      backend: backend,
      firebaseService: firebaseService,
      notificationService: notificationService,
      driverId: _driver.id,
      driverName: _driver.name,
      activeTripId: tid,
      activePassengerId: pid,
      activeContactBridgeKey: contactKey,
      alternateDriverIds: altIds,
      onCallEventBanner: addAlert,
    );
  }

  Future<void> _patchRtdbBridge(
    String path,
    Map<String, dynamic> patch,
  ) async {
    final ref = firebaseService?.ref(path);
    if (ref != null) {
      try {
        await ref.update(patch);
        return;
      } catch (_) {}
    }
    await backend.patchFirebaseRtdb(path, patch);
  }

  Map<String, dynamic> _buildDriverPublicBridgePayload() {
    final activeVehicle = activeVehicleOrNull;
    final loc = locationService.currentLocation;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    return <String, dynamic>{
      OmniRtdbFields.driverId: _driver.id,
      'driver': <String, dynamic>{
        'id': _driver.id,
        'name': _driver.name,
        'rating': _driver.rating,
        'total_trips': _driver.totalTrips,
        'phone_masked': _driver.phone.trim(),
        'photo_url': _driver.avatarUrl ?? '',
        'operational_city': resolvedDriverCity,
      },
      if (activeVehicle != null)
        'vehicle': <String, dynamic>{
          'id': activeVehicle.id,
          'brand': activeVehicle.brand,
          'model': activeVehicle.model,
          'year': activeVehicle.year,
          'color': activeVehicle.color,
          'plate': activeVehicle.plate,
          'category': activeVehicle.category.code,
        },
      'driver_location': <String, dynamic>{
        OmniRtdbFields.lat: loc.latitude,
        OmniRtdbFields.lng: loc.longitude,
        OmniRtdbFields.bearing: _driverHeading,
        OmniRtdbFields.speedKmh: 0.0,
        OmniRtdbFields.updatedAt: nowMs,
      },
    };
  }

  Future<void> _syncTripBridgeToRtdb(
    String tripId,
    Map<String, dynamic> patch, {
    String? behaviorEvent,
    String? statusMessage,
    Map<String, dynamic>? behaviorPayload,
  }) async {
    final cleanTid = tripId.trim();
    if (cleanTid.isEmpty) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final fullPatch = <String, dynamic>{
      ...patch,
      OmniRtdbFields.updatedAt: nowMs,
      if (behaviorEvent != null && behaviorEvent.isNotEmpty)
        OmniRtdbFields.driverBehaviorEvent: behaviorEvent,
      if (statusMessage != null && statusMessage.isNotEmpty)
        OmniRtdbFields.driverStatusMessage: statusMessage,
    };
    final writes = <Future<void>>[
      _patchRtdbBridge(OmniRtdbPaths.tripRoot(cleanTid), fullPatch),
    ];

    if (behaviorEvent != null && behaviorEvent.isNotEmpty) {
      writes.add(
        _patchRtdbBridge(OmniRtdbPaths.tripDriverBehavior(cleanTid), <String, dynamic>{
          'event': behaviorEvent,
          'driver_id': _driver.id,
          'driver_name': _driver.name,
          if (statusMessage != null && statusMessage.isNotEmpty)
            'message': statusMessage,
          if (behaviorPayload != null) ...behaviorPayload,
          OmniRtdbFields.updatedAt: nowMs,
        }),
      );
    }
    await Future.wait(writes);
  }

  Future<void> _syncDriverOnlineBridgeRtdb({bool? isOnlineOverride}) async {
    if (_driver.id.isEmpty || _driver.id == 'usr_drv_local') return;
    final loc = locationService.currentLocation;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final online = isOnlineOverride ?? _driver.isOnline;
    final activeVehicle = activeVehicleOrNull;
    final hasActiveTrip =
        _activeTrip != null && !_isTerminalTripStatus(_activeTrip!.status);
    await _patchRtdbBridge(OmniRtdbPaths.driverOnline(_driver.id), <String, dynamic>{
      OmniRtdbFields.driverId: _driver.id,
      'driver_name': _driver.name,
      OmniRtdbFields.isOnline: online,
      'busy_in_trip': hasActiveTrip,
      'active_trip_id': hasActiveTrip ? _activeTrip!.tripId : '',
      'active_trip_snapshot': hasActiveTrip ? _activeTrip!.toJson() : null,
      'queued_trip_id': _queuedChainedTrip?.tripId ?? '',
      'finishing_previous_trip':
          _queuedChainedTrip?.status == TripStatus.driverEnRoute,
      OmniRtdbFields.lat: loc.latitude,
      OmniRtdbFields.lng: loc.longitude,
      OmniRtdbFields.bearing: _driverHeading,
      OmniRtdbFields.speedKmh: 0.0,
      'operational_city': resolvedDriverCity,
      if (activeVehicle != null) 'vehicle_plate': activeVehicle.plate,
      if (activeVehicle != null)
        'vehicle_label':
            '${activeVehicle.brand} ${activeVehicle.model} ${activeVehicle.color}',
      OmniRtdbFields.updatedAt: nowMs,
    });
  }

  Future<void> updateDriverAppLifecycleState(bool inForeground) async {
    if (!isAuthenticated) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    unawaited(
      _patchRtdbBridge(OmniRtdbPaths.driverOnline(_driver.id), <String, dynamic>{
        'app_in_foreground': inForeground,
        OmniRtdbFields.updatedAt: nowMs,
      }),
    );
    final trip = _activeTrip;
    if (trip != null && trip.status != TripStatus.completed) {
      unawaited(
        _syncTripBridgeToRtdb(
          trip.tripId,
          <String, dynamic>{
            'driver_app_state': inForeground ? 'foreground' : 'background',
          },
        ),
      );
    }
  }

  bool get driverVoiceSynthesisEnabled =>
      _driver.workPreferences?.voiceSynthesisEnabled == true;

  String get driverPreferredFreeVoiceId =>
      _driver.workPreferences?.preferredFreeVoiceId ?? 'clara_hd';

  Future<void> setDriverVoiceSynthesisPreference({
    required bool enabled,
    String? freeVoiceId,
  }) async {
    final currentWp = _driver.workPreferences ??
        const DriverWorkPreferences(
          acceptsPassengers: true,
          acceptsDeliveries: true,
          acceptsPrivateTrips: true,
          acceptsCash: true,
          hasEar: true,
          maxRadiusKm: 18.0,
        );
    final nextWp = currentWp.copyWith(
      voiceSynthesisEnabled: enabled,
      preferredFreeVoiceId: freeVoiceId,
    );
    _driver = _driver.copyWith(workPreferences: nextWp);
    voiceService.syncDriverVoicePreferences(
      enabled: nextWp.voiceSynthesisEnabled,
      preferredFreeVoiceId: nextWp.preferredFreeVoiceId,
    );
    await _persistAll();
    notifyListeners();
    unawaited(backend.executar(
      targetMethod: 'driver_profile_update',
      arguments: {
        'driver_id': _driver.id,
        'work_preferences': _driver.workPreferences?.toJson(),
      },
    ));
  }

  Future<void> persistStateNow() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await _writeActiveTripRecoveryOnly(prefs);
    } catch (_) {}
    await _persistAll(force: true);
  }

  Future<void> _writeActiveTripRecoveryOnly([SharedPreferences? existingPrefs]) async {
    try {
      final prefs = existingPrefs ?? await SharedPreferences.getInstance();
      final active = _activeTrip;
      final bool isRecoverable =
          active != null && !_isTerminalTripStatus(active.status);
      final payload = <String, dynamic>{
        'driver_id': _driver.id,
        'driver_email': (_driver.email ?? '').trim().toLowerCase(),
        'driver_was_online': _driver.isOnline,
        'active_trip': isRecoverable ? active.toJson() : null,
        'queued_chained_trip':
            isRecoverable ? _queuedChainedTrip?.toJson() : null,
        'route_polyline': isRecoverable
            ? _routePolyline.map((c) => c.toJson()).toList()
            : const <Map<String, dynamic>>[],
        'chat_messages': isRecoverable
            ? _chatMessages.map((m) => m.toJson()).toList()
            : const <Map<String, dynamic>>[],
        'unread_chat_count': isRecoverable ? _unreadChatCount : 0,
        'is_sos_active': isRecoverable ? _isSosActive : false,
        'terminal_trip_ids': _terminalTripIds.take(50).toList(),
        'saved_at_ms': DateTime.now().millisecondsSinceEpoch,
      };
      await prefs.setString(_activeTripRecoveryKey, jsonEncode(payload));
    } catch (_) {}
  }

  Future<void> _persistAll({bool force = false}) async {
    if (!_initialStateHydrated && !force) {
      return;
    }
    if (_persistInFlight) {
      _persistPendingDirty = true;
      return;
    }
    _persistInFlight = true;
    try {
      do {
        _persistPendingDirty = false;
        try {
          final prefs = await SharedPreferences.getInstance();
          await _writeActiveTripRecoveryOnly(prefs);
          await prefs.setString(_driverStorageKey, jsonEncode(_driver.toJson()));
          await prefs.setString(
            _vehiclesStorageKey,
            jsonEncode(_vehicles.map((v) => v.toJson()).toList()),
          );
          await prefs.setString(
            _documentsStorageKey,
            jsonEncode(_documents.map((d) => d.toJson()).toList()),
          );
          await prefs.setString(
            _runtimeSnapshotStorageKey,
            jsonEncode({
              'driver_id': _driver.id,
              'driver_email': (_driver.email ?? '').trim().toLowerCase(),
              'driver_was_online': _driver.isOnline,
              'active_trip': _activeTrip?.toJson(),
              'queued_chained_trip': _queuedChainedTrip?.toJson(),
              'incoming_trip': _incomingTrip?.toJson(),
              'incoming_expires_at_ms': _incomingExpiresAtMs,
              'route_polyline': _routePolyline.map((c) => c.toJson()).toList(),
              'chat_messages': _chatMessages.map((m) => m.toJson()).toList(),
              'unread_chat_count': _unreadChatCount,
              'transactions': _transactions.map((t) => t.toJson()).toList(),
              'trip_history': _tripHistory.map((t) => t.toJson()).toList(),
              'private_offers': _privateOffers.map((o) => o.toJson()).toList(),
              'terminal_trip_ids': _terminalTripIds.take(50).toList(),
              'active_tab': _activeTab.id,
              'profile_sub_tab': _profileSubTab.id,
              'map_dark_mode': _mapDarkMode,
              'muted': _muted,
              'is_sos_active': _isSosActive,
              'chat_open': _chatOpen,
              'owner_test_hired_mode': _ownerTestHiredMode,
              'driver_heading': _driverHeading,
              'saved_at_ms': DateTime.now().millisecondsSinceEpoch,
            }),
          );
        } catch (_) {}
      } while (_persistPendingDirty);
    } finally {
      _persistInFlight = false;
    }
  }

  // Getters
  OmniDriver get driver => _driver;
  List<OmniVehicle> get vehicles => _vehicles;
  OmniVehicle get activeVehicle {
    if (_vehicles.isEmpty) {
      return OmniVehicle(
        id: '',
        type: VehicleType.car,
        category: VehicleCategory.omniX,
        brand: 'Nenhum veículo',
        model: 'cadastrado',
        year: DateTime.now().year,
        plate: '---',
        color: '-',
        seats: 4,
        status: 'PENDING',
        isActive: false,
      );
    }
    return _vehicles.firstWhere(
      (v) => v.isActive,
      orElse: () => _vehicles.first,
    );
  }

  OmniVehicle? get activeVehicleOrNull {
    if (_vehicles.isEmpty) return null;
    return _vehicles.firstWhere(
      (v) => v.isActive,
      orElse: () => _vehicles.first,
    );
  }

  List<DriverDocument> get documents => _documents;
  List<WalletTransaction> get transactions => _transactions;
  List<CompletedTripRecord> get tripHistory => _tripHistory;
  CompletedTripRecord? findTripRecord(String tripId) {
    for (final rec in _tripHistory) {
      if (rec.tripId == tripId) return rec;
    }
    return null;
  }

  List<PrivateTripOffer> get privateOffers => _privateOffers;
  List<ChatMessage> get chatMessages => _chatMessages;
  List<SmartAlert> get alerts => _alerts;

  OmniTrip? get incomingTrip => _incomingTrip;
  OmniTrip? get activeTrip => _activeTrip;
  OmniTrip? get queuedChainedTrip => _queuedChainedTrip;
  int get dispatchCountdown => _dispatchCountdown;
  List<OmniCoordinate> get routePolyline => _routePolyline;
  double get driverHeading => _driverHeading;
  OmniCoordinate get driverLocation => locationService.currentLocation;

  List<DocumentExpiryAlert> get documentExpiryAlerts {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final List<DocumentExpiryAlert> alertsOut = [];

    final cnhDoc = _documents.cast<DriverDocument?>().firstWhere(
          (d) => d?.type == 'CNH_EAR',
          orElse: () => null,
        );
    final rawCnh = _driver.cnhExpiry.trim().isNotEmpty
        ? _driver.cnhExpiry.trim()
        : (cnhDoc?.expiryDate ?? '').trim();
    final cnhDt = DocumentExpiryAlert.parseFlexibleDate(rawCnh);
    if (cnhDt != null) {
      final days = cnhDt.difference(today).inDays;
      if (days <= 30) {
        alertsOut.add(DocumentExpiryAlert(
          id: 'cnh_expiry',
          docLabel: 'CNH (${_driver.cnhCategory})',
          expiryText: rawCnh,
          daysRemaining: days,
        ));
      }
    }

    final crlvDoc = _documents.cast<DriverDocument?>().firstWhere(
          (d) => d?.type == 'CRLV',
          orElse: () => null,
        );
    for (final v in _vehicles) {
      final rawCrlv = (v.crlvExpiry ?? '').trim().isNotEmpty
          ? v.crlvExpiry!.trim()
          : (v.isActive ? (crlvDoc?.expiryDate ?? '').trim() : '');
      final crlvDt = DocumentExpiryAlert.parseFlexibleDate(rawCrlv);
      if (crlvDt != null) {
        final days = crlvDt.difference(today).inDays;
        if (days <= 30) {
          alertsOut.add(DocumentExpiryAlert(
            id: 'crlv_${v.id}',
            docLabel: 'CRLV ${v.brand} ${v.model} (${v.plate})',
            expiryText: rawCrlv,
            daysRemaining: days,
          ));
        }
      }
    }

    alertsOut.sort((a, b) => a.daysRemaining.compareTo(b.daysRemaining));
    return alertsOut;
  }

  void evaluateProactiveDocumentExpiryAlerts({bool force = false}) {
    if (_expiryAlertsEvaluatedThisSession && !force) return;
    _expiryAlertsEvaluatedThisSession = true;
    final list = documentExpiryAlerts;
    if (list.isEmpty) return;
    final top = list.first;
    if (top.isExpired) {
      addAlert(
        'Documento Vencido!',
        '${top.docLabel} venceu em ${top.expiryText}. Atualize em Perfil > Documentos/Veículos.',
        'danger',
      );
    } else {
      addAlert(
        'Documento Vence em ${top.daysRemaining}d',
        '${top.docLabel} tem vencimento em ${top.expiryText}.',
        'warning',
      );
    }
  }

  MainTab get activeTab => _activeTab;
  ProfileSubTab get profileSubTab => _profileSubTab;
  bool get mapDarkMode => _mapDarkMode;
  bool get muted => _muted;
  bool get isSosActive => _isSosActive;
  bool get biometricModalOpen => _biometricModalOpen;
  bool get stepperModalOpen => _stepperModalOpen;
  int? get stepperInitialStep => _stepperInitialStep;
  bool get safetyModalOpen => _safetyModalOpen;
  bool get chatOpen => _chatOpen;
  int get unreadChatCount => _unreadChatCount;
  String? get documentCaptureDocId => _documentCaptureDocId;
  bool get documentCaptureAutoCamera => _documentCaptureAutoCamera;
  int get recenterTick => _recenterTick;
  bool get isRunningFingerprintDocCheck => _isRunningFingerprintDocCheck;
  bool get ownerTestHiredMode =>
      _ownerTestHiredMode && isDriverFullyApproved && _driver.isOnline;
  bool get ownerTestBusy => _ownerTestBusy;
  bool get backendVerifiedOwner => _backendVerifiedOwner;
  String get ownerMatchedBy => _ownerMatchedBy;

  bool get authChecked => _authChecked;
  OmniAuthSession? get authSession => _authSession;
  bool get authBusy => _authBusy;
  String? get authError => _authError;
  String get deviceId => _deviceId;
  bool get isAuthenticated =>
      _authSession != null &&
      _authSession!.sessionToken.trim().isNotEmpty &&
      !_authSession!.isExpired;
  String get admissionStatus =>
      _authSession?.admissionStatus ?? _driver.admissionStatus;
  bool get emailVerified =>
      isAuthorizedAppOwner ||
      _authSession?.emailVerified == true ||
      _driver.emailVerified;

  bool get isAuthorizedAppOwner {
    if (isAuthenticated) {
      return _authSession!.isOwner && _authSession!.role == 'owner';
    }
    return _driver.isAppOwner &&
        _driver.role == 'owner' &&
        _backendVerifiedOwner &&
        backend.hasAuthToken;
  }

  String get resolvedDriverCity {
    final addrCity = (_driver.address?.city ?? '').trim();
    if (addrCity.isNotEmpty) return addrCity;
    return (_driver.operationalCity ?? '').trim();
  }

  List<DriverCampaign> get allCampaigns =>
      notificationService?.campaigns ?? const [];

  List<DriverCampaign> get activeDriverCampaigns =>
      notificationService?.activeCampaignsForCity(resolvedDriverCity) ??
      const [];

  List<ScheduledPromoNotificationRule> get scheduledPromoRules =>
      notificationService?.scheduledPromoRules ?? const [];

  int get unseenNotificationCount =>
      notificationService?.unseenNotificationCount ?? 0;

  Future<void> markAllNotificationsAsSeen({
    bool clearInAppAlerts = true,
    bool clearSystemTray = true,
    bool forceCancelAll = true,
  }) async {
    if (clearInAppAlerts && _alerts.isNotEmpty) {
      _alerts = const [];
    }
    await notificationService?.markAllNotificationsSeen(
      clearSystemTray: clearSystemTray,
      forceCancelAll: forceCancelAll,
    );
    notifyListeners();
  }

  Future<void> refreshCampaigns() async {
    await notificationService?.refreshCampaigns();
  }

  Future<void> syncCityNotifications() async {
    if (notificationService == null) return;
    await notificationService!.syncDriverIdentityAndToken(
      driverId: _driver.id,
      city: resolvedDriverCity,
      email: _driver.email,
    );
  }

  void handleNotificationDeepLink(Map<String, dynamic> data) {
    final eventType =
        (data['event_type'] ?? data['action'] ?? '').toString().trim().toLowerCase();
    if (eventType == 'new_trip_dispatch' || eventType == 'open_trip') {
      _activeTab = MainTab.map;
    } else if (eventType == 'incoming_voice_call' ||
        eventType == 'answer_voice_call' ||
        eventType == 'webrtc_call' ||
        eventType == 'webrtc_voice_call' ||
        eventType == 'voice_call') {
      _activeTab = MainTab.map;
      unawaited(
        voiceCallService.checkIncomingCallFromData({
          ...data,
          '_from_live_push': true,
        }),
      );
    } else if (eventType == 'chat_message' ||
        eventType == 'driver_chat_message' ||
        eventType == 'open_chat') {
      _activeTab = MainTab.map;
      if (_activeTrip != null) {
        _chatOpen = true;
      }
    } else if (eventType == 'private_offer_new' ||
        eventType == 'private_offer_bid' ||
        eventType == 'open_private_trips') {
      _activeTab = MainTab.privateTrips;
    } else if (eventType == 'payout_update' || eventType == 'open_wallet') {
      _activeTab = MainTab.wallet;
    } else {
      _activeTab = MainTab.clube;
    }

    final title = (data['titulo'] ?? data['title'] ?? '').toString().trim();
    final msg = (data['mensagem'] ?? data['body'] ?? '').toString().trim();
    if (title.isNotEmpty || msg.isNotEmpty) {
      addAlert(
        title.isNotEmpty ? title : 'OMNI Motorista PRO',
        msg.isNotEmpty ? msg : 'Notificação recebida em tempo real.',
        'info',
      );
    }
    notifyListeners();
    unawaited(refreshCampaigns());
  }

  DriverOnboardingStatus get onboardingStatus => evaluateDriverOnboarding(
        driver: _driver,
        documents: _documents,
        vehicles: _vehicles,
      );
  int get onboardingScore => onboardingStatus.onboardingScore;
  bool get isDriverFullyApproved => onboardingStatus.isDriverFullyApproved;

  void addAlert(String title, String message, String severity) {
    final id = 'al_${DateTime.now().millisecondsSinceEpoch}';
    _alerts = [
      SmartAlert(
        id: id,
        title: title,
        message: message,
        severity: severity,
        visible: true,
      ),
      ..._alerts.take(2),
    ];
    notifyListeners();
    Future.delayed(const Duration(seconds: 6), () {
      _alerts = _alerts.where((a) => a.id != id).toList();
      notifyListeners();
    });
  }

  void dismissAlert(String id) {
    _alerts = _alerts.where((a) => a.id != id).toList();
    if (_alerts.isEmpty) {
      unawaited(
        markAllNotificationsAsSeen(
          clearInAppAlerts: false,
          clearSystemTray: true,
          forceCancelAll: true,
        ),
      );
    } else {
      notifyListeners();
    }
  }

  void setActiveTab(MainTab tab) {
    _activeTab = tab;
    unawaited(_persistAll());
    if (tab == MainTab.clube) {
      unawaited(
        markAllNotificationsAsSeen(
          clearInAppAlerts: true,
          clearSystemTray: true,
          forceCancelAll: true,
        ),
      );
    } else {
      notifyListeners();
    }
  }

  void setProfileSubTab(ProfileSubTab subTab) {
    _profileSubTab = subTab;
    unawaited(_persistAll());
    notifyListeners();
  }

  void toggleMapDarkMode() {
    _mapDarkMode = !_mapDarkMode;
    unawaited(_persistAll());
    notifyListeners();
  }

  void toggleMute() {
    _muted = !_muted;
    OmniSoundService.muted = _muted;
    unawaited(_persistAll());
    notifyListeners();
  }

  void triggerRecenter() {
    _recenterTick++;
    notifyListeners();
  }

  void setBiometricModalOpen(bool open) {
    _biometricModalOpen = open;
    notifyListeners();
  }

  void openStepperModal({int? initialStep}) {
    _stepperInitialStep = initialStep;
    _stepperModalOpen = true;
    notifyListeners();
  }

  void closeStepperModal() {
    _stepperModalOpen = false;
    _stepperInitialStep = null;
    notifyListeners();
  }

  void setSafetyModalOpen(bool open) {
    _safetyModalOpen = open;
    notifyListeners();
  }

  void setChatOpen(bool open) {
    _chatOpen = open;
    if (open) {
      unawaited(markChatMessagesRead());
    }
    unawaited(_persistAll());
    notifyListeners();
  }

  void openDocumentCapture(String? docId, {bool autoOpenCamera = true}) {
    _documentCaptureDocId = docId;
    _documentCaptureAutoCamera = autoOpenCamera;
    notifyListeners();
  }

  /// Direciona o motorista exatamente para a etapa pendente (envio de docs/selfie sempre liberado!)
  void navigateToOnboardingAction(OnboardingTargetAction action) {
    switch (action) {
      case OnboardingTargetAction.openBioModal:
        _biometricModalOpen = true;
        break;
      case OnboardingTargetAction.openDocCpf:
        _activeTab = MainTab.profile;
        _profileSubTab = ProfileSubTab.documents;
        final doc = _documents.cast<DriverDocument?>().firstWhere(
              (d) => d?.type == 'CPF',
              orElse: () => null,
            );
        if (doc != null) _documentCaptureDocId = doc.id;
        break;
      case OnboardingTargetAction.openDocRg:
        _activeTab = MainTab.profile;
        _profileSubTab = ProfileSubTab.documents;
        final doc = _documents.cast<DriverDocument?>().firstWhere(
              (d) => d?.type == 'RG',
              orElse: () => null,
            );
        if (doc != null) _documentCaptureDocId = doc.id;
        break;
      case OnboardingTargetAction.openDocCnh:
        _activeTab = MainTab.profile;
        _profileSubTab = ProfileSubTab.documents;
        final doc = _documents.cast<DriverDocument?>().firstWhere(
              (d) => d?.type == 'CNH_EAR' || d?.type == 'CNH',
              orElse: () => null,
            );
        if (doc != null) _documentCaptureDocId = doc.id;
        break;
      case OnboardingTargetAction.openDocCrlv:
        _activeTab = MainTab.profile;
        _profileSubTab = ProfileSubTab.documents;
        final doc = _documents.cast<DriverDocument?>().firstWhere(
              (d) => d?.type == 'CRLV',
              orElse: () => null,
            );
        if (doc != null) _documentCaptureDocId = doc.id;
        break;
      case OnboardingTargetAction.openDocResidence:
        _activeTab = MainTab.profile;
        _profileSubTab = ProfileSubTab.documents;
        final doc = _documents.cast<DriverDocument?>().firstWhere(
              (d) => d?.type == 'RESIDENCE_PROOF',
              orElse: () => null,
            );
        if (doc != null) _documentCaptureDocId = doc.id;
        break;
      case OnboardingTargetAction.openPersonalForm:
        _activeTab = MainTab.profile;
        _profileSubTab = ProfileSubTab.personal;
        break;
      case OnboardingTargetAction.openVehiclesForm:
        _activeTab = MainTab.profile;
        _profileSubTab = ProfileSubTab.vehicles;
        break;
      case OnboardingTargetAction.openComplianceTerms:
        _activeTab = MainTab.profile;
        _profileSubTab = ProfileSubTab.terms;
        break;
    }
    notifyListeners();
  }

  /// Portão de Segurança (Gatekeeper): bloqueia apenas operação real (Online, Corridas, Lances)
  bool requireFullOnboardingGate(String blockedFeatureLabel) {
    final beh = _driver.behavioralRisk;
    if (beh != null &&
        (beh.revalidationRequired || beh.accountStatus == 'REVALIDATION_PENDING')) {
      addAlert(
        'Revalidação Biométrica Pendente',
        beh.revalidationReason ??
            'Capture uma nova selfie ao vivo no molde oval para continuar operando.',
        'warning',
      );
      _biometricModalOpen = true;
      notifyListeners();
      return false;
    }

    final status = onboardingStatus;
    if (status.isDriverFullyApproved) return true;
    final nextLabel =
        status.nextRecommendedStep?.label ?? 'etapas de validação restantes';
    addAlert(
      'Operação Bloqueada ($onboardingScore% Aprovado)',
      'Você não pode $blockedFeatureLabel antes de atingir 100% de aptidão. Próxima pendência: $nextLabel.',
      'warning',
    );
    if (status.nextRecommendedStep != null) {
      navigateToOnboardingAction(status.nextRecommendedStep!.action);
    }
    return false;
  }

  Future<void> toggleOnlineStatus() async {
    if (!_driver.isOnline) {
      if (!requireFullOnboardingGate('ficar ONLINE para corridas')) {
        return;
      }
      await OmniSoundService.playSuccess();
    }

    final nextOnline = !_driver.isOnline;
    await backend.executar(
      targetMethod: 'driver_availability_toggle',
      arguments: {
        'driver_id': _driver.id,
        'is_online': nextOnline,
        'location': locationService.currentLocation.toJson(),
      },
    );

    _driver = _driver.copyWith(isOnline: nextOnline);
    if (nextOnline) {
      _startDispatchPolling();
      _startLocationTelemetryHeartbeat();
    } else {
      _stopDispatchPolling();
      if (_activeTrip == null) {
        _stopLocationTelemetryHeartbeat();
      }
      _ownerTestHiredMode = false;
    }
    unawaited(_syncDriverOnlineBridgeRtdb(isOnlineOverride: nextOnline));
    await _persistAll();
    addAlert(
      nextOnline ? 'Você está ONLINE!' : 'Modo Offline',
      nextOnline
          ? 'Radar OMNI buscando corridas e entregas na sua região.'
          : 'Você saiu da fila de chamadas.',
      nextOnline ? 'success' : 'info',
    );
    notifyListeners();
  }

  /// Consulta em tempo real a fila de chamadas reais enviadas pelo App Passageiro no Firebase RTDB.
  Future<bool> refreshPassengerDispatchQueueNow() async {
    if (!requireFullOnboardingGate('receber chamadas de passageiros ou entregas')) {
      return false;
    }
    if (_incomingTrip != null || _activeTrip != null) return true;

    try {
      final rawQueue = await backend.readFromFirebaseRtdb(
        OmniRtdbPaths.driverDispatchQueue(_driver.id),
      );
      if (rawQueue is Map && rawQueue.isNotEmpty) {
        _handleDispatchQueueSnapshot(rawQueue);
        if (_incomingTrip != null) return true;
      }

      addAlert(
        'Radar Firebase RTDB Ativo',
        'Aguardando solicitações reais do App Passageiro em /dispatch_queue/${_driver.id}.',
        'info',
      );
      notifyListeners();
      return false;
    } catch (_) {
      addAlert(
        'Erro ao consultar RTDB',
        'Verifique sua conexão para receber chamadas reais do Passageiro.',
        'warning',
      );
      return false;
    }
  }

  Future<void> acceptIncomingTrip() async {
    if (!requireFullOnboardingGate('aceitar solicitações de corrida')) return;
    final trip = _incomingTrip;
    if (trip == null) return;

    _dispatchTimer?.cancel();
    final fullTripPayload = {
      ...trip.toJson(),
      'trip_id': trip.tripId,
      'estimated_fare': trip.fareTotal,
      'otp_code': trip.otpPin,
      'trip_type': trip.type,
      'passenger_name': trip.passenger.name,
    };

    final resp = await backend.executar(
      targetMethod: OmniBackendMethods.tripAccept,
      arguments: {
        'driver_id': _driver.id,
        'trip_id': trip.tripId,
        'trip': fullTripPayload,
      },
    );

    if (resp['success'] != true) {
      _dismissedDispatchIds.add(trip.tripId);
      _incomingTrip = null;
      addAlert(
        'Chamada Indisponível',
        resp['error']?.toString() ?? 'Esta corrida foi assumida por outro motorista.',
        'warning',
      );
      notifyListeners();
      return;
    }

    _terminalTripIds.remove(trip.tripId);
    _activeTrip = trip.copyWith(status: TripStatus.driverEnRoute);
    _incomingTrip = null;
    _incomingExpiresAtMs = null;
    _activeTab = MainTab.map;
    final currentPos = locationService.currentLocation;
    _routePolyline = OmniLocationService.generateRoutePolyline(
      currentPos,
      trip.origin.coords,
    );
    unawaited(_writeActiveTripRecoveryOnly());
    unawaited(
      OmniLocationService.fetchFreeOsrmRoutePolyline(
        currentPos,
        trip.origin.coords,
      ).then((pts) {
        if (_activeTrip?.tripId == trip.tripId && pts.isNotEmpty) {
          _routePolyline = pts;
          unawaited(_persistAll());
          notifyListeners();
        }
      }),
    );
    _knownChatMessageIds.clear();
    _chatMessages = [];
    _unreadChatCount = 0;

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final pickupKm = OmniLocationService.distanceKmBetween(
      currentPos,
      trip.origin.coords,
    );
    final pickupEtaMin = OmniLocationService.estimateUrbanMinutes(pickupKm);
    unawaited(
      _syncTripBridgeToRtdb(
        trip.tripId,
        <String, dynamic>{
          OmniRtdbFields.status: OmniTripStatus.driverEnRoute,
          OmniRtdbFields.driverQueueState: 'EN_ROUTE_TO_PICKUP',
          OmniRtdbFields.finishingPreviousTrip: false,
          'accepted_at_ms': nowMs,
          'driver_distance_km': double.parse(pickupKm.toStringAsFixed(2)),
          'driver_eta_minutes': pickupEtaMin,
          ..._buildDriverPublicBridgePayload(),
        },
        behaviorEvent: 'DRIVER_ACCEPTED',
        statusMessage: '${_driver.name} aceitou a corrida e está a caminho do embarque.',
      ),
    );
    unawaited(_syncDriverOnlineBridgeRtdb());

    await _persistAll(force: true);
    await OmniSoundService.playSuccess();
    _startTripRealtimeListeners(trip.tripId);
    _startLocationTelemetryHeartbeat();
    unawaited(_loadChatHistoryFromBackend(trip.tripId));
    notifyListeners();
  }

  void declineIncomingTrip() {
    _dispatchTimer?.cancel();
    final trip = _incomingTrip;
    _incomingTrip = null;
    _incomingExpiresAtMs = null;
    if (trip != null) {
      _dismissedDispatchIds.add(trip.tripId);
      unawaited(backend.executar(
        targetMethod: OmniBackendMethods.tripDecline,
        arguments: {
          'trip_id': trip.tripId,
          'driver_id': _driver.id,
          'reason': 'DECLINED_BY_DRIVER',
        },
      ));
    }
    unawaited(_persistAll());
    notifyListeners();
  }

  void arriveAtPickup() {
    final trip = _activeTrip;
    if (trip == null) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final arrivedAt = trip.arrivedAtMs ?? nowMs;
    _activeTrip = trip.copyWith(
      status: TripStatus.driverArrived,
      arrivedAtMs: arrivedAt,
    );
    final currentPos = locationService.currentLocation;
    _routePolyline = OmniLocationService.generateRoutePolyline(
      currentPos,
      trip.destination.coords,
    );
    unawaited(_writeActiveTripRecoveryOnly());
    unawaited(
      OmniLocationService.fetchFreeOsrmRoutePolyline(
        currentPos,
        trip.destination.coords,
      ).then((pts) {
        if (_activeTrip?.tripId == trip.tripId && pts.isNotEmpty) {
          _routePolyline = pts;
          unawaited(_persistAll());
          notifyListeners();
        }
      }),
    );
    unawaited(_persistAll(force: true));
    OmniSoundService.playAlert();
    addAlert(
      'Você chegou ao embarque!',
      'Cronômetro de espera iniciado (3 min cortesia). Solicite o código PIN de 4 dígitos ao passageiro.',
      'info',
    );
    unawaited(backend.executar(
      targetMethod: OmniBackendMethods.tripArrived,
      arguments: {
        'trip_id': trip.tripId,
        'driver_id': _driver.id,
        'arrived_at_ms': arrivedAt,
      },
    ));
    unawaited(
      _syncTripBridgeToRtdb(
        trip.tripId,
        <String, dynamic>{
          OmniRtdbFields.status: OmniTripStatus.driverArrived,
          OmniRtdbFields.driverQueueState: 'ARRIVED_AT_PICKUP',
          'arrived_at_ms': arrivedAt,
          'waiting_courtesy_sec': 180,
          'driver_distance_km': 0.0,
          'driver_eta_minutes': 0,
          ..._buildDriverPublicBridgePayload(),
        },
        behaviorEvent: 'DRIVER_ARRIVED_AT_PICKUP',
        statusMessage: 'Seu motorista chegou ao ponto de embarque.',
        behaviorPayload: {'arrived_at_ms': arrivedAt},
      ),
    );
    unawaited(_syncDriverOnlineBridgeRtdb());
    notifyListeners();
  }

  Future<bool> verifyOtpAndBoard(String pin) async {
    final trip = _activeTrip;
    if (trip == null) return false;
    final resp = await backend.executar(
      targetMethod: OmniBackendMethods.tripValidateOtp,
      arguments: {
        'trip_id': trip.tripId,
        'input_otp': pin,
        'expected_otp': trip.otpPin,
      },
    );
    if (resp['success'] == true) {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      _activeTrip = trip.copyWith(status: TripStatus.boardingConfirmed);
      await _writeActiveTripRecoveryOnly();
      unawaited(
        _syncTripBridgeToRtdb(
          trip.tripId,
          <String, dynamic>{
            OmniRtdbFields.status: OmniTripStatus.boardingConfirmed,
            OmniRtdbFields.driverQueueState: 'BOARDING_CONFIRMED',
            'otp_verified': true,
            'boarding_confirmed_at_ms': nowMs,
            ..._buildDriverPublicBridgePayload(),
          },
          behaviorEvent: 'BOARDING_OTP_CONFIRMED',
          statusMessage: 'Código PIN validado e embarque confirmado.',
        ),
      );
      unawaited(_syncDriverOnlineBridgeRtdb());
      await _persistAll(force: true);
      await OmniSoundService.playSuccess();
      notifyListeners();
      return true;
    } else {
      addAlert(
          'PIN Incorreto', resp['error']?.toString() ?? 'Tente novamente.', 'danger');
      return false;
    }
  }

  void startTripToDestination() {
    final trip = _activeTrip;
    if (trip == null) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    _activeTrip = trip.copyWith(status: TripStatus.tripInProgress);
    _recalculateRouteForActiveTrip();
    unawaited(_writeActiveTripRecoveryOnly());
    unawaited(_persistAll(force: true));
    unawaited(backend.executar(
      targetMethod: OmniBackendMethods.tripStart,
      arguments: {
        'trip_id': trip.tripId,
        'driver_id': _driver.id,
      },
    ));
    final destKm = OmniLocationService.distanceKmBetween(
      locationService.currentLocation,
      trip.destination.coords,
    );
    unawaited(
      _syncTripBridgeToRtdb(
        trip.tripId,
        <String, dynamic>{
          OmniRtdbFields.status: OmniTripStatus.inProgress,
          OmniRtdbFields.driverQueueState: 'IN_PROGRESS',
          'started_at_ms': nowMs,
          'driver_distance_km': double.parse(destKm.toStringAsFixed(2)),
          'driver_eta_minutes': OmniLocationService.estimateUrbanMinutes(destKm),
          ..._buildDriverPublicBridgePayload(),
        },
        behaviorEvent: 'TRIP_STARTED_TO_DESTINATION',
        statusMessage: 'Viagem iniciada rumo ao destino final.',
      ),
    );
    unawaited(_syncDriverOnlineBridgeRtdb());
    notifyListeners();
  }

  void _recalculateRouteForActiveTrip() {
    final trip = _activeTrip;
    if (trip == null) return;
    final currentPos = locationService.currentLocation;
    if (trip.status == TripStatus.driverEnRoute) {
      _routePolyline = OmniLocationService.generateRoutePolyline(
        currentPos,
        trip.origin.coords,
      );
      unawaited(
        OmniLocationService.fetchFreeOsrmRoutePolyline(
          currentPos,
          trip.origin.coords,
        ).then((pts) {
          if (_activeTrip?.tripId == trip.tripId && pts.isNotEmpty) {
            _routePolyline = pts;
            unawaited(_persistAll());
            notifyListeners();
          }
        }),
      );
      return;
    }

    final ptsToVisit = <OmniCoordinate>[
      currentPos,
      ...trip.pendingStops.map((s) => s.coords),
      trip.destination.coords,
    ];
    _routePolyline = OmniLocationService.generateRoutePolyline(
      currentPos,
      trip.pendingStops.isNotEmpty
          ? trip.pendingStops.first.coords
          : trip.destination.coords,
    );
    unawaited(
      OmniLocationService.fetchFreeOsrmRouteWithWaypoints(ptsToVisit).then((pts) {
        if (_activeTrip?.tripId == trip.tripId && pts.isNotEmpty) {
          _routePolyline = pts;
          unawaited(_persistAll());
          notifyListeners();
        }
      }),
    );
  }

  Future<void> completeNextWaypoint(String waypointId) async {
    final trip = _activeTrip;
    if (trip == null) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final updated = trip.waypoints
        .map((w) => w.id == waypointId
            ? w.copyWith(completed: true, arrivedAtMs: nowMs)
            : w)
        .toList();
    _activeTrip = trip.copyWith(waypoints: updated);
    _recalculateRouteForActiveTrip();
    unawaited(_writeActiveTripRecoveryOnly());
    await _persistAll(force: true);
    await OmniSoundService.playSuccess();
    addAlert(
      'Parada Concluída',
      updated.any((w) => !w.completed)
          ? 'Seguindo para a próxima parada da rota.'
          : 'Todas as paradas concluídas • Seguindo para o destino final.',
      'info',
    );
    unawaited(
      _syncTripBridgeToRtdb(
        trip.tripId,
        <String, dynamic>{
          'waypoints': updated.map((w) => w.toJson()).toList(),
          'pending_stops_count': updated.where((w) => !w.completed).length,
        },
        behaviorEvent: 'WAYPOINT_COMPLETED',
        statusMessage: updated.any((w) => !w.completed)
            ? 'Parada intermediária concluída; seguindo para a próxima parada.'
            : 'Todas as paradas concluídas; seguindo para o destino final.',
        behaviorPayload: {'waypoint_id': waypointId},
      ),
    );
    unawaited(_syncDriverOnlineBridgeRtdb());
    notifyListeners();
  }

  Future<void> addQuickDriverStop({
    required String address,
    OmniCoordinate? coords,
  }) async {
    final trip = _activeTrip;
    if (trip == null) return;
    final cleanAddr = address.trim();
    if (cleanAddr.isEmpty) return;

    final targetCoord = coords ?? locationService.currentLocation;
    final newStop = TripWaypoint(
      id: 'wp_${DateTime.now().millisecondsSinceEpoch}',
      place: OmniPlace(
        address: cleanAddr,
        shortName: cleanAddr.split(',').first.trim(),
        coords: targetCoord,
      ),
      completed: false,
    );
    final updatedWaypoints = [...trip.waypoints, newStop];
    const stopFeeIncrement = 4.0;
    final nextStopFee = trip.extraStopFee + stopFeeIncrement;
    _activeTrip = trip.copyWith(
      waypoints: updatedWaypoints,
      extraStopFee: nextStopFee,
    );
    _recalculateRouteForActiveTrip();
    unawaited(_writeActiveTripRecoveryOnly());
    await _persistAll(force: true);
    addAlert(
      'Parada Adicionada (+R\$ ${stopFeeIncrement.toStringAsFixed(2)})',
      newStop.place.shortName,
      'info',
    );
    unawaited(
      _syncTripBridgeToRtdb(
        trip.tripId,
        <String, dynamic>{
          'waypoints': updatedWaypoints.map((w) => w.toJson()).toList(),
          'pending_stops_count':
              updatedWaypoints.where((w) => !w.completed).length,
          'extra_stop_fee': nextStopFee,
        },
        behaviorEvent: 'DRIVER_ADDED_STOP',
        statusMessage: 'Parada extra adicionada pelo motorista: ${newStop.place.shortName}.',
        behaviorPayload: {
          'stop_address': cleanAddr,
          'extra_stop_fee': nextStopFee,
        },
      ),
    );
    unawaited(_syncDriverOnlineBridgeRtdb());
    notifyListeners();
  }

  Future<void> speakIncomingTripSummary(
    OmniTrip trip, {
    bool forcePreview = true,
  }) async {
    final kind = trip.type == 'DELIVERY' ? 'Nova entrega Flash' : 'Nova chamada OMNI';
    final payLabel = switch (trip.paymentMethod) {
      PaymentMethod.cash => 'Atenção, pagamento em dinheiro em mãos',
      PaymentMethod.pix => 'Pago via Pix no aplicativo',
      PaymentMethod.creditCard => 'Pago no cartão pelo aplicativo',
      PaymentMethod.wallet => 'Pago com carteira OMNI',
    };
    final pickupKm = trip.pickupDistanceKm ??
        OmniLocationService.distanceKmBetween(
          locationService.currentLocation,
          trip.origin.coords,
        );
    final pickupText = pickupKm > 0.05
        ? 'Embarque a ${pickupKm.toStringAsFixed(1)} quilômetros, '
        : '';
    final msg =
        '$kind. Ganho líquido de R\$ ${trip.driverNetEarnings.toStringAsFixed(2)}. '
        '$payLabel. $pickupText${trip.origin.shortName}.';
    await voiceService.speakIncomingMessage(
      messageId: forcePreview ? '' : 'dispatch_${trip.tripId}',
      text: msg,
      source: forcePreview ? 'preview' : 'owner',
      forcePreview: forcePreview,
    );
  }

  Future<void> completeCurrentTrip(
    int passengerRating, {
    String? deliveryRecipientName,
    String? deliveryRecipientDocument,
    int? waitingSeconds,
    double tollFee = 0.0,
  }) async {
    final trip = _activeTrip;
    if (trip == null) return;

    final cleanRecipient = deliveryRecipientName?.trim();
    final cleanDoc = deliveryRecipientDocument?.trim();
    final cleanToll = tollFee < 0 ? 0.0 : double.parse(tollFee.toStringAsFixed(2));
    final computedWaitSecs = waitingSeconds ??
        (trip.arrivedAtMs != null
            ? ((DateTime.now().millisecondsSinceEpoch - trip.arrivedAtMs!) / 1000)
                .floor()
                .clamp(0, 7200)
            : 0);
    final computedWaitFee = computedWaitSecs > 180
        ? double.parse(
            (((computedWaitSecs - 180) / 60.0) * 0.45).toStringAsFixed(2),
          )
        : 0.0;

    final grossFinal = double.parse(
      (trip.fareTotal + computedWaitFee + cleanToll + trip.extraStopFee)
          .toStringAsFixed(2),
    );
    final netFinal = double.parse(
      (trip.driverNetEarnings + computedWaitFee + cleanToll + trip.extraStopFee)
          .toStringAsFixed(2),
    );
    final isCash = trip.paymentMethod == PaymentMethod.cash;
    final platformCommission =
        double.parse(trip.platformFee.clamp(0.0, grossFinal).toStringAsFixed(2));

    await backend.executar(
      targetMethod: OmniBackendMethods.tripFinish,
      arguments: {
        'trip_id': trip.tripId,
        'driver_id': _driver.id,
        'final_fare': grossFinal,
        'final_driver_net': netFinal,
        'platform_fee': platformCommission,
        'payment_method': trip.paymentMethod.code,
        'cash_collected_by_driver': isCash,
        'passenger_rating': passengerRating,
        'waiting_seconds': computedWaitSecs,
        if (computedWaitFee > 0) 'waiting_fee': computedWaitFee,
        if (cleanToll > 0) 'toll_fee': cleanToll,
        if (trip.extraStopFee > 0) 'extra_stop_fee': trip.extraStopFee,
        if (cleanRecipient != null && cleanRecipient.isNotEmpty)
          'delivery_recipient_name': cleanRecipient,
        if (cleanDoc != null && cleanDoc.isNotEmpty)
          'delivery_recipient_document': cleanDoc,
      },
    );

    _terminalTripIds.add(trip.tripId);
    _stopTripRealtimeListeners();
    if (!_driver.isOnline) {
      _stopLocationTelemetryHeartbeat();
    }

    _activeTrip = trip.copyWith(
      status: TripStatus.completed,
      waitingFee: computedWaitFee,
      tollFee: cleanToll,
      cashCollectedByDriver: isCash,
      settledDriverNetEarnings: netFinal,
      deliveryRecipientName:
          (cleanRecipient != null && cleanRecipient.isNotEmpty)
              ? cleanRecipient
              : trip.deliveryRecipientName,
      deliveryRecipientDocument:
          (cleanDoc != null && cleanDoc.isNotEmpty)
              ? cleanDoc
              : trip.deliveryRecipientDocument,
      passengerRatingGiven: passengerRating,
    );

    final nextWalletBalance = isCash
        ? double.parse((_driver.walletBalance - platformCommission).toStringAsFixed(2))
        : double.parse((_driver.walletBalance + netFinal).toStringAsFixed(2));

    _driver = _driver.copyWith(
      walletBalance: nextWalletBalance,
      todayEarnings:
          double.parse((_driver.todayEarnings + netFinal).toStringAsFixed(2)),
      todayTripsCount: _driver.todayTripsCount + 1,
      totalTrips: _driver.totalTrips + 1,
    );

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final historyRecord = CompletedTripRecord(
      tripId: trip.tripId,
      type: trip.type,
      status: 'COMPLETED',
      passengerName: trip.passenger.name,
      passengerRatingGiven: passengerRating,
      originAddress: trip.origin.address,
      destinationAddress: trip.destination.address,
      stopsCount: trip.waypoints.length,
      distanceKm: trip.distanceKm,
      estimatedMinutes: trip.estimatedMinutes,
      paymentMethodCode: trip.paymentMethod.code,
      fareTotal: trip.fareTotal,
      waitingFee: computedWaitFee,
      tollFee: cleanToll,
      extraStopFee: trip.extraStopFee,
      platformFee: platformCommission,
      netEarnings: netFinal,
      cashCollectedByDriver: isCash,
      deliveryRecipientName:
          (cleanRecipient != null && cleanRecipient.isNotEmpty)
              ? cleanRecipient
              : trip.deliveryRecipientName,
      deliveryRecipientDocument:
          (cleanDoc != null && cleanDoc.isNotEmpty)
              ? cleanDoc
              : trip.deliveryRecipientDocument,
      finishedAtMs: nowMs,
    );
    _tripHistory = [
      historyRecord,
      ..._tripHistory.where((r) => r.tripId != trip.tripId),
    ];

    final txTitle = isCash
        ? '${trip.type == 'DELIVERY' ? 'Entrega' : 'Corrida'} Espécie #${trip.tripId} (Taxa OMNI)'
        : '${trip.type == 'DELIVERY' ? 'Entrega' : 'Corrida'} #${trip.tripId} • ${trip.destination.shortName}';

    _transactions = [
      WalletTransaction(
        id: 'tx_$nowMs',
        title: txTitle,
        type: isCash ? 'CASH_COMMISSION_DEBIT' : 'TRIP_EARNING',
        amount: isCash ? -platformCommission : netFinal,
        timestamp: TimeOfDayString.now(),
        status: 'COMPLETED',
        createdAtMs: nowMs,
        tripId: trip.tripId,
        description: isCash
            ? 'Cobrado R\$ ${grossFinal.toStringAsFixed(2)} em dinheiro • Taxa OMNI debitada'
            : '${trip.origin.shortName} → ${trip.destination.shortName}',
      ),
      ..._transactions,
    ];
    _vehicles = _vehicles.map((v) {
      if (!v.isActive) return v;
      final mc = v.maintenanceChecklist;
      if (mc == null || mc.currentOdometerKm <= 0) return v;
      final deltaKm = trip.distanceKm.round().clamp(1, 500);
      final nextMc = mc.copyWith(currentOdometerKm: mc.currentOdometerKm + deltaKm);
      return v.copyWith(maintenanceChecklist: nextMc);
    }).toList();

    await _writeActiveTripRecoveryOnly();
    await _persistAll(force: true);
    unawaited(
      _syncTripBridgeToRtdb(
        trip.tripId,
        <String, dynamic>{
          OmniRtdbFields.status: OmniTripStatus.completed,
          OmniRtdbFields.driverQueueState: 'COMPLETED',
          'finished_at_ms': nowMs,
          'final_fare': grossFinal,
          'final_driver_net': netFinal,
          'platform_fee': platformCommission,
          'waiting_seconds': computedWaitSecs,
          'waiting_fee': computedWaitFee,
          'toll_fee': cleanToll,
          'extra_stop_fee': trip.extraStopFee,
          'payment_method': trip.paymentMethod.code,
          'cash_collected_by_driver': isCash,
          'driver_rating_to_passenger': passengerRating,
          if (cleanRecipient != null && cleanRecipient.isNotEmpty)
            'delivery_recipient_name': cleanRecipient,
          if (cleanDoc != null && cleanDoc.isNotEmpty)
            'delivery_recipient_document': cleanDoc,
        },
        behaviorEvent: 'TRIP_COMPLETED',
        statusMessage: 'Corrida finalizada pelo motorista.',
        behaviorPayload: {'final_fare': grossFinal},
      ),
    );
    if (_queuedChainedTrip != null &&
        _queuedChainedTrip!.status == TripStatus.driverEnRoute) {
      final chainedTrip = _queuedChainedTrip!;
      unawaited(
        _syncTripBridgeToRtdb(
          chainedTrip.tripId,
          <String, dynamic>{
            OmniRtdbFields.finishingPreviousTrip: false,
            OmniRtdbFields.driverQueueState: 'HEADING_TO_PICKUP_SOON',
            'previous_trip_id': trip.tripId,
            'previous_trip_finished_at_ms': nowMs,
            ..._buildDriverPublicBridgePayload(),
          },
          behaviorEvent: 'PREVIOUS_TRIP_COMPLETED',
          statusMessage:
              '${_driver.name} concluiu a corrida anterior e está iniciando o deslocamento até você.',
        ),
      );
    }
    unawaited(_syncDriverOnlineBridgeRtdb());
    await OmniSoundService.playSuccess();
    notifyListeners();
  }

  Future<void> cancelActiveTrip(
    String reason, {
    String reasonCode = 'DRIVER_OPERATIONAL',
    bool waivePenalty = false,
    int waitingSeconds = 0,
  }) async {
    final trip = _activeTrip;
    if (trip == null) return;

    _stopTripRealtimeListeners();
    if (!_driver.isOnline) {
      _stopLocationTelemetryHeartbeat();
    }

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    unawaited(
      _syncTripBridgeToRtdb(
        trip.tripId,
        <String, dynamic>{
          OmniRtdbFields.status: OmniTripStatus.cancelled,
          OmniRtdbFields.state: OmniTripStatus.cancelledByDriverCanonical,
          OmniRtdbFields.driverQueueState: 'CANCELLED_BY_DRIVER',
          OmniRtdbFields.cancelledBy: 'driver',
          'cancel_reason': reason,
          'cancel_reason_code': reasonCode,
          'waive_penalty': waivePenalty,
          'waiting_seconds': waitingSeconds,
          'cancelled_at_ms': nowMs,
        },
        behaviorEvent: 'TRIP_CANCELLED_BY_DRIVER',
        statusMessage: 'Corrida cancelada pelo motorista: $reason',
        behaviorPayload: {
          'cancel_reason': reason,
          'cancel_reason_code': reasonCode,
        },
      ),
    );

    unawaited(
      backend.executar(
        targetMethod: OmniBackendMethods.tripCancel,
        arguments: {
          'trip_id': trip.tripId,
          'driver_id': _driver.id,
          'reason': reason,
          'reason_code': reasonCode,
          'waive_penalty': waivePenalty,
          'waiting_seconds': waitingSeconds,
        },
      ),
    );

    _tripHistory = [
      CompletedTripRecord(
        tripId: trip.tripId,
        type: trip.type,
        status: 'CANCELLED',
        passengerName: trip.passenger.name,
        originAddress: trip.origin.address,
        destinationAddress: trip.destination.address,
        stopsCount: trip.waypoints.length,
        distanceKm: trip.distanceKm,
        estimatedMinutes: trip.estimatedMinutes,
        paymentMethodCode: trip.paymentMethod.code,
        fareTotal: trip.fareTotal,
        platformFee: 0.0,
        netEarnings: 0.0,
        cancelReason: reason,
        finishedAtMs: nowMs,
      ),
      ..._tripHistory.where((r) => r.tripId != trip.tripId),
    ];

    final nextRate = waivePenalty
        ? _driver.cancellationRate
        : double.parse(
            (_driver.cancellationRate + 3.0).clamp(0.0, 100.0).toStringAsFixed(1),
          );
    _terminalTripIds.add(trip.tripId);
    _driver = _driver.copyWith(cancellationRate: nextRate);
    _activeTrip = null;
    _routePolyline = [];
    _chatMessages = [];
    _unreadChatCount = 0;
    _chatOpen = false;
    _isSosActive = false;
    _bindVoiceCallDependencies();
    await _writeActiveTripRecoveryOnly();
    unawaited(_syncDriverOnlineBridgeRtdb());

    if (!waivePenalty && nextRate > 12.0) {
      await triggerBehavioralEvent(
        'EXCESSIVE_CANCELLATION',
        customDescription:
            'Cancelamento de corrida ativa ($reason). Taxa atual: $nextRate%.',
      );
    } else {
      await _persistAll();
      addAlert(
        waivePenalty ? 'Corrida Encerrada (Sem Penalidade)' : 'Corrida Cancelada',
        waivePenalty
            ? '$reason • Sua taxa de cancelamento foi preservada.'
            : 'Motivo registrado: $reason',
        waivePenalty ? 'info' : 'warning',
      );
      notifyListeners();
    }
  }

  void finishRatingAndCloseTrip({int? passengerRating}) {
    final trip = _activeTrip;
    if (trip != null && passengerRating != null) {
      _tripHistory = _tripHistory
          .map((r) => r.tripId == trip.tripId
              ? r.copyWith(passengerRatingGiven: passengerRating)
              : r)
          .toList();
      unawaited(
        _patchRtdbBridge(
          OmniRtdbPaths.tripRoot(trip.tripId),
          <String, dynamic>{
            'driver_rating_to_passenger': passengerRating,
            OmniRtdbFields.updatedAt: DateTime.now().millisecondsSinceEpoch,
          },
        ),
      );
    }
    _stopTripRealtimeListeners();

    final chained = _queuedChainedTrip;
    if (chained != null && chained.status == TripStatus.driverEnRoute) {
      _queuedChainedTrip = null;
      _activeTrip = chained;
      _activeTab = MainTab.map;
      final currentPos = locationService.currentLocation;
      _routePolyline = OmniLocationService.generateRoutePolyline(
        currentPos,
        chained.origin.coords,
      );
      unawaited(
        OmniLocationService.fetchFreeOsrmRoutePolyline(
          currentPos,
          chained.origin.coords,
        ).then((pts) {
          if (_activeTrip?.tripId == chained.tripId && pts.isNotEmpty) {
            _routePolyline = pts;
            unawaited(_persistAll());
            notifyListeners();
          }
        }),
      );
      _knownChatMessageIds.clear();
      _chatMessages = [];
      _unreadChatCount = 0;
      _chatOpen = false;
      _startTripRealtimeListeners(chained.tripId);
      _startLocationTelemetryHeartbeat();
      unawaited(_loadChatHistoryFromBackend(chained.tripId));

      final pickupKm = OmniLocationService.distanceKmBetween(
        currentPos,
        chained.origin.coords,
      );
      final pickupEtaMin = OmniLocationService.estimateUrbanMinutes(pickupKm);
      unawaited(
        _syncTripBridgeToRtdb(
          chained.tripId,
          <String, dynamic>{
            OmniRtdbFields.status: OmniTripStatus.driverEnRoute,
            OmniRtdbFields.finishingPreviousTrip: false,
            OmniRtdbFields.driverQueueState: 'EN_ROUTE_TO_PICKUP',
            'chained_trip': true,
            'driver_distance_km': double.parse(pickupKm.toStringAsFixed(2)),
            'driver_eta_minutes': pickupEtaMin,
            ..._buildDriverPublicBridgePayload(),
          },
          behaviorEvent: 'DRIVER_EN_ROUTE_FROM_QUEUE',
          statusMessage:
              '${_driver.name} finalizou a corrida anterior e está a caminho do seu embarque!',
        ),
      );
      if (notificationService != null && chained.passenger.id.isNotEmpty) {
        unawaited(
          notificationService!.sendPassengerTripBehaviorPush(
            tripId: chained.tripId,
            passengerId: chained.passenger.id,
            eventType: 'DRIVER_EN_ROUTE_FROM_QUEUE',
            title: '🚗 Seu motorista está a caminho!',
            body:
                '${_driver.name} finalizou a corrida anterior e segue agora para o seu embarque.',
            extraData: {
              'driver_queue_state': 'EN_ROUTE_TO_PICKUP',
              'finishing_previous_trip': 'false',
            },
          ),
        );
      }
      unawaited(_syncDriverOnlineBridgeRtdb());

      addAlert(
        'Corrida Encadeada Iniciada!',
        'Seguindo para o embarque de ${chained.passenger.name} em ${chained.origin.shortName}.',
        'success',
      );
      unawaited(_writeActiveTripRecoveryOnly());
      unawaited(_persistAll(force: true));
      notifyListeners();
      return;
    }

    _queuedChainedTrip = null;
    _activeTrip = null;
    _routePolyline = [];
    _chatMessages = [];
    _unreadChatCount = 0;
    _chatOpen = false;
    _bindVoiceCallDependencies();
    unawaited(_writeActiveTripRecoveryOnly());
    unawaited(_syncDriverOnlineBridgeRtdb());
    unawaited(_persistAll(force: true));
    notifyListeners();
  }

  Future<void> updateQuickWorkPreferences(DriverWorkPreferences prefs) async {
    _driver = _driver.copyWith(workPreferences: prefs);
    voiceService.syncDriverVoicePreferences(
      enabled: prefs.voiceSynthesisEnabled,
      preferredFreeVoiceId: prefs.preferredFreeVoiceId,
    );
    await _persistAll();
    notifyListeners();
    unawaited(backend.executar(
      targetMethod: OmniBackendMethods.profileUpdate,
      arguments: {
        'driver_id': _driver.id,
        'work_preferences': prefs.toJson(),
      },
    ));
  }

  Future<void> acceptQueuedChainedTrip() async {
    final chained = _queuedChainedTrip;
    if (chained == null) return;
    final resp = await backend.executar(
      targetMethod: OmniBackendMethods.tripAccept,
      arguments: {
        'driver_id': _driver.id,
        'trip_id': chained.tripId,
        'chained': true,
        'trip': {
          ...chained.toJson(),
          'trip_id': chained.tripId,
          'estimated_fare': chained.fareTotal,
          'otp_code': chained.otpPin,
          'trip_type': chained.type,
          'passenger_name': chained.passenger.name,
        },
      },
    );
    if (resp['success'] != true) {
      _dismissedDispatchIds.add(chained.tripId);
      _queuedChainedTrip = null;
      addAlert(
        'Chamada na Fila Indisponível',
        resp['error']?.toString() ?? 'A corrida encadeada já foi assumida.',
        'warning',
      );
      await _persistAll();
      notifyListeners();
      return;
    }
    _queuedChainedTrip = chained.copyWith(status: TripStatus.driverEnRoute);

    final prevTrip = _activeTrip;
    final currentPos = locationService.currentLocation;
    final prevDistKm = prevTrip != null
        ? OmniLocationService.distanceKmBetween(
            currentPos,
            prevTrip.destination.coords,
          )
        : 0.0;
    final prevEtaMin = prevTrip != null
        ? OmniLocationService.estimateUrbanMinutes(prevDistKm)
        : 0;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final msg = prevEtaMin > 0
        ? '${_driver.name} aceitou sua corrida e está finalizando uma viagem anterior (~$prevEtaMin min).'
        : '${_driver.name} aceitou sua corrida e está finalizando o desembarque anterior.';

    unawaited(
      _syncTripBridgeToRtdb(
        chained.tripId,
        <String, dynamic>{
          OmniRtdbFields.status: OmniTripStatus.accepted,
          'chained_trip': true,
          OmniRtdbFields.finishingPreviousTrip: true,
          OmniRtdbFields.driverQueueState: 'FINISHING_PREVIOUS_TRIP',
          'previous_trip_id': prevTrip?.tripId ?? '',
          'previous_trip_remaining_km':
              double.parse(prevDistKm.toStringAsFixed(2)),
          'previous_trip_eta_minutes': prevEtaMin,
          'accepted_at_ms': nowMs,
          ..._buildDriverPublicBridgePayload(),
        },
        behaviorEvent: 'DRIVER_FINISHING_PREVIOUS_TRIP',
        statusMessage: msg,
        behaviorPayload: {
          'previous_trip_id': prevTrip?.tripId ?? '',
          'previous_trip_eta_minutes': prevEtaMin,
          'previous_trip_remaining_km':
              double.parse(prevDistKm.toStringAsFixed(2)),
        },
      ),
    );
    if (notificationService != null && chained.passenger.id.isNotEmpty) {
      unawaited(
        notificationService!.sendPassengerTripBehaviorPush(
          tripId: chained.tripId,
          passengerId: chained.passenger.id,
          eventType: 'DRIVER_FINISHING_PREVIOUS_TRIP',
          title: '⏳ Motorista finalizando corrida anterior',
          body: msg,
          extraData: {
            'driver_queue_state': 'FINISHING_PREVIOUS_TRIP',
            'finishing_previous_trip': 'true',
            'previous_trip_eta_minutes': prevEtaMin.toString(),
          },
        ),
      );
    }
    unawaited(_syncDriverOnlineBridgeRtdb());

    await _persistAll();
    await OmniSoundService.playSuccess();
    addAlert(
      'Próxima Corrida Confirmada!',
      '${chained.passenger.name} reservada para iniciar assim que você finalizar a atual.',
      'success',
    );
    notifyListeners();
  }

  void declineQueuedChainedTrip() {
    final chained = _queuedChainedTrip;
    _queuedChainedTrip = null;
    if (chained != null) {
      _dismissedDispatchIds.add(chained.tripId);
      unawaited(backend.executar(
        targetMethod: OmniBackendMethods.tripDecline,
        arguments: {
          'trip_id': chained.tripId,
          'driver_id': _driver.id,
          'reason': 'DECLINED_CHAINED_BY_DRIVER',
        },
      ));
    }
    unawaited(_persistAll());
    notifyListeners();
  }

  Future<bool> requestPixWithdrawal({
    required double amount,
    required String pixKey,
    required String keyType,
  }) async {
    if (amount <= 0 || amount > _driver.walletBalance) {
      addAlert(
          'Saldo Insuficiente',
          'Informe um valor até R\$ ${_driver.walletBalance.toStringAsFixed(2)}.',
          'danger');
      return false;
    }
    final resp = await backend.executar(
      targetMethod: OmniBackendMethods.walletRequestPixPayout,
      arguments: {
        'driver_id': _driver.id,
        'amount': amount,
        'pix_key': pixKey,
        'pix_key_type': keyType,
      },
    );
    if (resp['success'] == true) {
      final data = resp['data'] as Map<String, dynamic>?;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final txId = data?['transaction_id']?.toString() ?? 'tx_pix_$nowMs';
      final e2eId = data?['e2e_id']?.toString() ?? 'E2EOMNI$nowMs';
      _driver = _driver.copyWith(walletBalance: _driver.walletBalance - amount);
      _transactions = [
        WalletTransaction(
          id: txId,
          title: 'Saque Pix Imediato ($keyType)',
          type: 'PIX_WITHDRAWAL',
          amount: -amount,
          timestamp: TimeOfDayString.now(),
          status: 'COMPLETED',
          createdAtMs: nowMs,
          pixKey: pixKey,
          pixKeyType: keyType,
          gatewayProvider: 'OMNI Pay • Liquidação Pix',
          endToEndId: e2eId,
          description: 'Transferência Pix enviada para $pixKey ($keyType)',
        ),
        ..._transactions,
      ];
      await _persistAll();
      await OmniSoundService.playSuccess();
      addAlert('Saque Pix Enviado!',
          'R\$ ${amount.toStringAsFixed(2)} liquidado via Pix.', 'success');
      notifyListeners();
      return true;
    }
    return false;
  }

  Future<bool> submitTripDispute({
    required String tripId,
    required String category,
    required String description,
  }) async {
    final existing = findTripRecord(tripId);
    if (existing == null) return false;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final ticketId = 'DSP-${nowMs % 1000000}';
    final cleanNote = description.trim();

    _tripHistory = _tripHistory
        .map((r) => r.tripId == tripId
            ? r.copyWith(
                disputeStatus: 'OPEN',
                disputeCategory: category,
                disputeTicketId: ticketId,
                disputeNote: cleanNote,
                disputedAtMs: nowMs,
              )
            : r)
        .toList();

    final payload = {
      'ticket_id': ticketId,
      'trip_id': tripId,
      'driver_id': _driver.id,
      'driver_name': _driver.name,
      'category': category,
      'description': cleanNote,
      'status': 'OPEN',
      'fare_total': existing.fareTotal,
      'net_earnings': existing.netEarnings,
      'created_at_ms': nowMs,
    };

    unawaited(
      backend.syncToFirebaseRtdb(OmniRtdbPaths.tripDispute(tripId), payload),
    );
    unawaited(
      backend.syncToFirebaseRtdb(
        OmniRtdbPaths.driverDisputeTicket(_driver.id, ticketId),
        payload,
      ),
    );
    unawaited(
      backend.executar(
        targetMethod: OmniBackendMethods.tripDisputeSubmit,
        arguments: payload,
      ),
    );

    await _persistAll();
    await OmniSoundService.playSuccess();
    addAlert(
      'Chamado $ticketId Aberto',
      '$category • Nossa equipe financeira analisará a corrida em até 24h.',
      'info',
    );
    notifyListeners();
    return true;
  }

  Future<void> submitPrivateBid(String offerId, double bidAmount) async {
    if (!requireFullOnboardingGate('enviar propostas de viagens particulares')) return;
    _privateOffers = _privateOffers
        .map((o) =>
            o.id == offerId ? o.copyWith(status: 'BID_SENT', driverBid: bidAmount) : o)
        .toList();
    notifyListeners();

    final resp = await backend.executar(
      targetMethod: OmniBackendMethods.privateTripsSubmitBid,
      arguments: {
        'offer_id': offerId,
        'driver_id': _driver.id,
        'bid_amount': bidAmount,
        'message': 'Motorista qualificado OMNI disponível com veículo aprovado.',
      },
    );

    if (resp['success'] == true) {
      await _persistAll();
      await OmniSoundService.playSuccess();
      addAlert(
        'Proposta Enviada!',
        'Seu lance de R\$ ${bidAmount.toStringAsFixed(2)} foi registrado no SQL e RTDB.',
        'success',
      );
    } else {
      addAlert(
        'Falha ao Enviar Lance',
        resp['error']?.toString() ?? 'Tente novamente em instantes.',
        'warning',
      );
    }
    notifyListeners();
  }

  Future<void> toggleActiveVehicle(String vehicleId) async {
    final currentActive = activeVehicle;
    if (currentActive.id != vehicleId) {
      _recentVehicleSwitches++;
    }
    _vehicles = _vehicles
        .map((v) => v.copyWith(isActive: v.id == vehicleId))
        .toList();
    if (_recentVehicleSwitches >= 3) {
      await triggerBehavioralEvent(
        'FREQUENT_VEHICLE_SWITCH',
        customDescription:
            'Trocas frequentes de veículo ativo detectadas ($_recentVehicleSwitches alternâncias recentes).',
      );
      return;
    }
    await _persistAll();
    final activeVeh = activeVehicle;
    unawaited(backend.executar(
      targetMethod: OmniBackendMethods.vehicleUpsert,
      arguments: {
        'driver_id': _driver.id,
        'vehicle': activeVeh.toJson(),
      },
    ));
    notifyListeners();
  }

  Future<void> addVehicle(OmniVehicle vehicle) async {
    var created = vehicle;
    if ((created.photoUrl ?? '').isEmpty) {
      final fetched = await lookupRealVehiclePhotoOnline(
        created.brand,
        created.model,
        created.type,
      );
      if (fetched != null) {
        created = created.copyWith(photoUrl: fetched);
      }
    }
    final has5Photos =
        BehavioralAntifraudEngine.countVehiclePhotos(created.visualPhotos) >= 5;
    created = created.copyWith(
      inspection360Completed:
          (created.inspection360Completed == true) || has5Photos,
    );
    final crlvDoc = _documents.cast<DriverDocument?>().firstWhere(
          (d) => d?.type == 'CRLV',
          orElse: () => null,
        );
    created = created.copyWith(
      vehicleScreening:
          BehavioralAntifraudEngine.evaluateVehiclePackage(created, crlvDoc),
    );
    if (created.isActive) {
      _vehicles = _vehicles.map((v) => v.copyWith(isActive: false)).toList();
    }
    _vehicles = [created, ..._vehicles];
    await _persistAll();
    unawaited(backend.executar(
      targetMethod: OmniBackendMethods.vehicleUpsert,
      arguments: {
        'driver_id': _driver.id,
        'vehicle': created.toJson(),
      },
    ));
    addAlert('Veículo Adicionado',
        '${created.brand} ${created.model} cadastrado com sucesso.', 'success');
    notifyListeners();
  }

  Future<void> updateVehicle(OmniVehicle updated) async {
    final existing = _vehicles.cast<OmniVehicle?>().firstWhere(
          (v) => v?.id == updated.id,
          orElse: () => null,
        );
    final mergedPhotos = updated.visualPhotos ?? existing?.visualPhotos;
    final has5Photos =
        BehavioralAntifraudEngine.countVehiclePhotos(mergedPhotos) >= 5;
    var next = updated.copyWith(
      ownershipType:
          updated.ownershipType ?? existing?.ownershipType ?? 'PROPRIO',
      ownerName: updated.ownerName ?? existing?.ownerName,
      ownerDocument: updated.ownerDocument ?? existing?.ownerDocument,
      authorizationDocPath:
          updated.authorizationDocPath ?? existing?.authorizationDocPath,
      authorizationDocName:
          updated.authorizationDocName ?? existing?.authorizationDocName,
      authorizationDocBytes:
          updated.authorizationDocBytes ?? existing?.authorizationDocBytes,
      visualPhotos: mergedPhotos,
      inspection360Completed:
          (updated.inspection360Completed == true) || has5Photos,
    );
    if ((next.photoUrl ?? '').isEmpty) {
      final fetched = await lookupRealVehiclePhotoOnline(
        next.brand,
        next.model,
        next.type,
      );
      if (fetched != null) {
        next = next.copyWith(photoUrl: fetched);
      }
    }
    final crlvDoc = _documents.cast<DriverDocument?>().firstWhere(
          (d) => d?.type == 'CRLV',
          orElse: () => null,
        );
    next = next.copyWith(
      vehicleScreening:
          BehavioralAntifraudEngine.evaluateVehiclePackage(next, crlvDoc),
    );
    _vehicles = _vehicles.map((v) {
      if (v.id == next.id) return next;
      if (next.isActive) return v.copyWith(isActive: false);
      return v;
    }).toList();
    await _persistAll();
    unawaited(backend.executar(
      targetMethod: OmniBackendMethods.vehicleUpsert,
      arguments: {
        'driver_id': _driver.id,
        'vehicle': next.toJson(),
      },
    ));
    addAlert('Veículo Atualizado',
        '${next.brand} ${next.model} salvo com sucesso.', 'success');
    evaluateProactiveDocumentExpiryAlerts(force: true);
    notifyListeners();
  }

  Future<void> updateVehicleMaintenance(
    String vehicleId,
    VehicleMaintenanceChecklist checklist,
  ) async {
    OmniVehicle? updatedVehicle;
    _vehicles = _vehicles.map((v) {
      if (v.id != vehicleId) return v;
      updatedVehicle = v.copyWith(maintenanceChecklist: checklist);
      return updatedVehicle!;
    }).toList();
    if (updatedVehicle == null) return;
    await _persistAll();
    unawaited(backend.executar(
      targetMethod: OmniBackendMethods.vehicleUpsert,
      arguments: {
        'driver_id': _driver.id,
        'vehicle': updatedVehicle!.toJson(),
      },
    ));
    if (checklist.oilDueSoon) {
      addAlert(
        'Troca de Óleo Próxima',
        '${updatedVehicle!.brand} ${updatedVehicle!.model}: hodômetro em ${checklist.currentOdometerKm} km (troca prevista ${checklist.nextOilChangeKm} km).',
        'warning',
      );
    } else {
      addAlert(
        'Checklist de Manutenção Salvo ✓',
        '${updatedVehicle!.brand} ${updatedVehicle!.model} atualizado (${checklist.passedChecksCount}/4 itens ok).',
        'success',
      );
    }
    notifyListeners();
  }

  Future<void> deleteVehicle(String vehicleId) async {
    if (_vehicles.length <= 1) {
      addAlert('Ação Bloqueada',
          'É necessário manter ao menos 1 veículo cadastrado.', 'warning');
      return;
    }
    final remaining = _vehicles.where((v) => v.id != vehicleId).toList();
    if (!remaining.any((v) => v.isActive)) {
      remaining[0] = remaining[0].copyWith(isActive: true);
    }
    _vehicles = remaining;
    await _persistAll();
    notifyListeners();
  }

  Future<void> updateDriverProfile(
    OmniDriver updated, {
    bool silent = false,
  }) async {
    final sensitiveChanged = _driver.isBiometricVerified &&
        (updated.name.trim() != _driver.name.trim() ||
            updated.cpf.replaceAll(RegExp(r'\D'), '') !=
                _driver.cpf.replaceAll(RegExp(r'\D'), '') ||
            (updated.rg ?? '').trim() != (_driver.rg ?? '').trim() ||
            updated.phone.trim() != _driver.phone.trim());

    var resolved = updated;
    if (sensitiveChanged) {
      resolved = resolved.copyWith(
        behavioralRisk: BehavioralAntifraudEngine.recordEvent(
          _driver.behavioralRisk,
          'PROFILE_EDIT',
          rating: _driver.rating,
          cancellationRate: _driver.cancellationRate,
          onboardingApproved: isDriverFullyApproved,
        ),
        isOnline: false,
      );
    }
    // Preserva os metadados de sessão/autenticação sem promover por e-mail
    resolved = resolved.copyWith(
      id: _driver.id,
      role: isAuthorizedAppOwner ? 'owner' : 'driver',
      isAppOwner: isAuthorizedAppOwner,
      admissionStatus: _driver.admissionStatus,
      authProvider: _driver.authProvider,
      emailVerified: _driver.emailVerified,
      username: _driver.username,
    );
    _driver = resolved;
    voiceService.syncDriverVoicePreferences(
      enabled: _driver.workPreferences?.voiceSynthesisEnabled == true,
      preferredFreeVoiceId: _driver.workPreferences?.preferredFreeVoiceId,
    );
    await _persistAll();
    if (!silent) {
      await OmniSoundService.playSuccess();
      addAlert(
        sensitiveChanged
            ? 'Perfil Atualizado • Revalidação Solicitada'
            : 'Perfil Atualizado',
        sensitiveChanged
            ? 'Dados salvos. Pela alteração cadastral sensível, capture uma nova selfie no oval antes de operar.'
            : 'Dados salvos e sincronizados com segurança.',
        sensitiveChanged ? 'warning' : 'success',
      );
    }
    notifyListeners();

    unawaited(backend.executar(
      targetMethod: 'driver_profile_update',
      arguments: {
        'driver_id': _driver.id,
        'name': _driver.name,
        'cpf': _driver.cpf,
        'rg': _driver.rg,
        'birth_date': _driver.birthDate,
        'email': _driver.email,
        'phone': _driver.phone,
        'cnh_number': _driver.cnhNumber,
        'cnh_category': _driver.cnhCategory,
        'cnh_expiry': _driver.cnhExpiry,
        'cnh_issue_state': _driver.cnhIssueState,
        'operational_city': _driver.operationalCity,
        'address': _driver.address?.toJson(),
        'bank_payout': _driver.bankPayout?.toJson(),
        'emergency_contact': _driver.emergencyContact?.toJson(),
        'work_preferences': _driver.workPreferences?.toJson(),
      },
    ));
    unawaited(syncCityNotifications());
    unawaited(verifyAppOwnerWithBackend());
  }

  Future<void> updateComplianceRites(ComplianceRites rites) async {
    final allSigned = rites.acceptedTerms &&
        rites.acceptedPrivacyLgpd &&
        rites.acceptedZeroTolerance &&
        rites.completedSafetyBriefing;
    final nextRites = rites.copyWith(
      signedAt: allSigned ? DateTime.now().toIso8601String() : rites.signedAt,
      termsVersion: 'OMNI-BR-2025.2',
      signatureHash: allSigned
          ? 'OMNI-TERM-${DateTime.now().millisecondsSinceEpoch % 100000}-SHA256'
          : rites.signatureHash,
    );
    _driver = _driver.copyWith(complianceRites: nextRites);
    await _persistAll();
    if (allSigned) {
      await OmniSoundService.playSuccess();
      unawaited(backend.executar(
        targetMethod: OmniBackendMethods.complianceSignRites,
        arguments: {
          'driver_id': _driver.id,
          'terms_version': nextRites.termsVersion,
          'signature_hash': nextRites.signatureHash,
          'signed_at': nextRites.signedAt,
        },
      ));
      addAlert('Conformidade 100% Assinada',
          'Termos, LGPD e Briefing de Segurança registrados.', 'success');
    }
    notifyListeners();
  }

  /// Salva a foto real do rosto capturada na moldura oval e executa match automático
  /// com qualquer RG/CNH já enviado (fluxo Oval-First — 1:1 com saveCapturedOvalFace)
  Future<void> saveCapturedOvalFace(
    Uint8List ovalBytes, {
    String? filePath,
  }) async {
    final savedPath = filePath ?? await persistCapturedMedia(ovalBytes, 'oval_selfie');
    final nowIso = DateTime.now().toIso8601String();

    bool hasUsableDocFace(DriverDocument d) {
      final hasFace = (d.faceFileBytes != null && d.faceFileBytes!.isNotEmpty) ||
          (d.faceFilePath != null && d.faceFilePath!.isNotEmpty);
      if (hasFace) return true;
      final isPdf = (d.fileName ?? d.filePath ?? '').toLowerCase().endsWith('.pdf');
      if (isPdf) return false;
      return (d.fileBytes != null && d.fileBytes!.isNotEmpty) ||
          (d.filePath != null && d.filePath!.isNotEmpty);
    }

    final rgDoc = _documents.cast<DriverDocument?>().firstWhere(
          (d) =>
              d != null &&
              d.type == 'RG' &&
              d.status == 'APPROVED' &&
              hasUsableDocFace(d),
          orElse: () => null,
        );
    final cnhDoc = _documents.cast<DriverDocument?>().firstWhere(
          (d) =>
              d != null &&
              d.type == 'CNH_EAR' &&
              d.status == 'APPROVED' &&
              hasUsableDocFace(d),
          orElse: () => null,
        );

    FaceMatchEntry nextRgMatch =
        const FaceMatchEntry(status: 'WAITING_DOC');
    FaceMatchEntry nextCnhMatch =
        const FaceMatchEntry(status: 'WAITING_DOC');

    if (rgDoc != null) {
      try {
        final cmp = await OmniVisionService.compareFaces(
          documentPath: rgDoc.faceFilePath ?? rgDoc.filePath,
          documentBytes: rgDoc.faceFileBytes ?? rgDoc.fileBytes,
          selfiePath: savedPath,
          selfieBytes: ovalBytes,
        );
        nextRgMatch = FaceMatchEntry(
          status: (cmp.approved && cmp.isSamePerson) ? 'MATCHED' : 'MISMATCH',
          score: cmp.confidenceScore,
          analysis: cmp.rejectionReason ?? cmp.facialFeaturesAnalysis,
          updatedAt: nowIso,
        );
      } catch (_) {
        nextRgMatch = const FaceMatchEntry(status: 'WAITING_DOC');
      }
    }

    if (cnhDoc != null) {
      try {
        final cmp = await OmniVisionService.compareFaces(
          documentPath: cnhDoc.faceFilePath ?? cnhDoc.filePath,
          documentBytes: cnhDoc.faceFileBytes ?? cnhDoc.fileBytes,
          selfiePath: savedPath,
          selfieBytes: ovalBytes,
        );
        nextCnhMatch = FaceMatchEntry(
          status: (cmp.approved && cmp.isSamePerson) ? 'MATCHED' : 'MISMATCH',
          score: cmp.confidenceScore,
          analysis: cmp.rejectionReason ?? cmp.facialFeaturesAnalysis,
          updatedAt: nowIso,
        );
      } catch (_) {
        nextCnhMatch = const FaceMatchEntry(status: 'WAITING_DOC');
      }
    }

    final anyMismatch = nextRgMatch.status == 'MISMATCH' ||
        nextCnhMatch.status == 'MISMATCH';

    final shouldClearReval = !anyMismatch &&
        (_driver.behavioralRisk?.revalidationRequired == true ||
            _driver.behavioralRisk?.accountStatus == 'REVALIDATION_PENDING');

    _driver = _driver.copyWith(
      avatarBytes: ovalBytes,
      avatarFilePath: savedPath,
      capturedOvalFaceBytes: ovalBytes,
      capturedOvalFacePath: savedPath,
      selfieVerifiedAt: nowIso,
      isBiometricVerified: !anyMismatch,
      faceMatchRg: nextRgMatch,
      faceMatchCnh: nextCnhMatch,
      behavioralRisk: shouldClearReval
          ? BehavioralAntifraudEngine.clearRevalidationAfterOvalSelfie(
              _driver.behavioralRisk,
              onboardingApproved: isDriverFullyApproved,
            )
          : _driver.behavioralRisk,
    );

    await _persistAll();
    if (anyMismatch) {
      addAlert(
        'Divergência Facial Detectada',
        'A selfie capturada no oval divergiu do retrato no seu RG ou CNH.',
        'danger',
      );
    } else {
      await OmniSoundService.playSuccess();
      addAlert(
        'Rosto Salvo no Oval!',
        'Seu retrato facial real já está ativo e pronto para cruzamento com RG e CNH.',
        'success',
      );
    }
    notifyListeners();
  }

  /// Finaliza a verificação biométrica comparando o rosto capturado no oval com RG/CNH
  /// e atualiza o avatar oficial do motorista com a foto real capturada
  Future<void> setBiometricVerified(
    bool status, {
    Uint8List? avatarBytes,
    String? avatarPath,
    Uint8List? documentBytes,
    String? documentPath,
    FaceComparisonAiResult? result,
    String? docType, // 'RG' | 'CNH_EAR'
  }) async {
    final nowIso = DateTime.now().toIso8601String();
    String? resolvedAvatarPath = avatarPath;
    if (avatarBytes != null && (resolvedAvatarPath == null || resolvedAvatarPath.isEmpty)) {
      resolvedAvatarPath = await persistCapturedMedia(avatarBytes, 'oval_selfie');
    }

    String? resolvedDocPath = documentPath;
    if (documentBytes != null && (resolvedDocPath == null || resolvedDocPath.isEmpty)) {
      resolvedDocPath = await persistCapturedMedia(documentBytes, 'bio_doc');
    }

    final matchEntry = result != null
        ? FaceMatchEntry(
            status: status ? 'MATCHED' : 'MISMATCH',
            score: result.confidenceScore,
            analysis: result.rejectionReason ?? result.facialFeaturesAnalysis,
            updatedAt: nowIso,
          )
        : null;

    var nextFaceRg = _driver.faceMatchRg ?? const FaceMatchEntry(status: 'PENDING');
    var nextFaceCnh = _driver.faceMatchCnh ?? const FaceMatchEntry(status: 'PENDING');

    if (matchEntry != null) {
      final isCnhDoc = docType == 'CNH_EAR' ||
          docType == 'CNH' ||
          (result?.documentTypeDetected.toUpperCase().contains('CNH') ?? false);
      if (isCnhDoc) {
        nextFaceCnh = matchEntry;
      } else {
        nextFaceRg = matchEntry;
      }
    }

    // Cruzamento automático com o outro documento caso já tenha sido enviado antes
    final selfieBytesForCross = avatarBytes ?? _driver.capturedOvalFaceBytes;
    final selfiePathForCross = resolvedAvatarPath ?? _driver.capturedOvalFacePath;

    if (status &&
        (selfieBytesForCross != null ||
            (selfiePathForCross != null && selfiePathForCross.isNotEmpty))) {
      bool docHasFaceImg(DriverDocument d) {
        if ((d.faceFileBytes != null && d.faceFileBytes!.isNotEmpty) ||
            (d.faceFilePath != null && d.faceFilePath!.isNotEmpty)) {
          return true;
        }
        final isPdf =
            (d.fileName ?? d.filePath ?? '').toLowerCase().endsWith('.pdf');
        if (isPdf) return false;
        return (d.fileBytes != null && d.fileBytes!.isNotEmpty) ||
            (d.filePath != null && d.filePath!.isNotEmpty);
      }

      if (nextFaceRg.status != 'MATCHED') {
        final rgDoc = _documents.cast<DriverDocument?>().firstWhere(
              (d) =>
                  d != null &&
                  d.type == 'RG' &&
                  d.status == 'APPROVED' &&
                  docHasFaceImg(d),
              orElse: () => null,
            );
        if (rgDoc != null) {
          try {
            final cmpRg = await OmniVisionService.compareFaces(
              documentPath: rgDoc.faceFilePath ?? rgDoc.filePath,
              documentBytes: rgDoc.faceFileBytes ?? rgDoc.fileBytes,
              selfiePath: selfiePathForCross,
              selfieBytes: selfieBytesForCross,
            );
            nextFaceRg = FaceMatchEntry(
              status: (cmpRg.approved && cmpRg.isSamePerson) ? 'MATCHED' : 'MISMATCH',
              score: cmpRg.confidenceScore,
              analysis: cmpRg.rejectionReason ?? cmpRg.facialFeaturesAnalysis,
              updatedAt: nowIso,
            );
          } catch (_) {}
        }
      }

      if (nextFaceCnh.status != 'MATCHED') {
        final cnhDoc = _documents.cast<DriverDocument?>().firstWhere(
              (d) =>
                  d != null &&
                  d.type == 'CNH_EAR' &&
                  d.status == 'APPROVED' &&
                  docHasFaceImg(d),
              orElse: () => null,
            );
        if (cnhDoc != null) {
          try {
            final cmpCnh = await OmniVisionService.compareFaces(
              documentPath: cnhDoc.faceFilePath ?? cnhDoc.filePath,
              documentBytes: cnhDoc.faceFileBytes ?? cnhDoc.fileBytes,
              selfiePath: selfiePathForCross,
              selfieBytes: selfieBytesForCross,
            );
            nextFaceCnh = FaceMatchEntry(
              status: (cmpCnh.approved && cmpCnh.isSamePerson) ? 'MATCHED' : 'MISMATCH',
              score: cmpCnh.confidenceScore,
              analysis: cmpCnh.rejectionReason ?? cmpCnh.facialFeaturesAnalysis,
              updatedAt: nowIso,
            );
          } catch (_) {}
        }
      }
    }

    final shouldClearReval = status &&
        (_driver.behavioralRisk?.revalidationRequired == true ||
            _driver.behavioralRisk?.accountStatus == 'REVALIDATION_PENDING');

    _driver = _driver.copyWith(
      isBiometricVerified: status,
      avatarBytes: (status && avatarBytes != null) ? avatarBytes : _driver.avatarBytes,
      avatarFilePath: (status && resolvedAvatarPath != null)
          ? resolvedAvatarPath
          : _driver.avatarFilePath,
      capturedOvalFaceBytes:
          avatarBytes ?? _driver.capturedOvalFaceBytes,
      capturedOvalFacePath:
          resolvedAvatarPath ?? _driver.capturedOvalFacePath,
      biometricDocumentBytes:
          documentBytes ?? _driver.biometricDocumentBytes,
      biometricDocumentPath:
          resolvedDocPath ?? _driver.biometricDocumentPath,
      selfieVerifiedAt: status ? nowIso : _driver.selfieVerifiedAt,
      biometricScore: result?.confidenceScore ?? _driver.biometricScore,
      biometricAnalysis:
          result?.facialFeaturesAnalysis ?? _driver.biometricAnalysis,
      faceMatchRg: nextFaceRg,
      faceMatchCnh: nextFaceCnh,
      behavioralRisk: shouldClearReval
          ? BehavioralAntifraudEngine.clearRevalidationAfterOvalSelfie(
              _driver.behavioralRisk,
              onboardingApproved: isDriverFullyApproved,
            )
          : _driver.behavioralRisk,
    );

    if (docType != null &&
        (resolvedDocPath != null || documentBytes != null) &&
        status) {
      final targetType = docType == 'CNH' ? 'CNH_EAR' : docType;
      _documents = _documents.map((d) {
        if (d.type == targetType && d.status != 'APPROVED') {
          return d.copyWith(
            status: 'APPROVED',
            updatedAt: 'Validado na biometria',
            filePath: resolvedDocPath ?? d.filePath,
            fileBytes: documentBytes ?? d.fileBytes,
          );
        }
        return d;
      }).toList();
    }

    await _persistAll();
    if (status) {
      await OmniSoundService.playSuccess();
      final scoreStr = result?.confidenceScore.toStringAsFixed(0) ?? '95';
      addAlert(
        'Biometria Facial Aprovada!',
        'Sua selfie real foi validada ($scoreStr% compatibilidade) e definida como avatar oficial.',
        'success',
      );
    }
    notifyListeners();
  }

  /// Avalia se os dados OCR extraídos (Nome, Nascimento, CPF, RG) batem com documentos anteriores já aprovados.
  DocumentAiAuditResult evaluateCrossDocumentDataMatch(
    String docType,
    DocumentAiAuditResult audit,
  ) {
    final ext = audit.extractedValidation;
    if (!audit.isAuthentic || ext == null) return audit;

    final baselines = _documents
        .where((d) {
          final b = d.aiAudit?.extractedValidation;
          return d.type != docType &&
              d.status == 'APPROVED' &&
              b != null &&
              ((b.fullName?.isNotEmpty == true) ||
                  (b.birthDateIso?.isNotEmpty == true) ||
                  (b.cpfDigits?.isNotEmpty == true) ||
                  (b.rgNumber?.isNotEmpty == true));
        })
        .map((d) {
          final b = d.aiAudit!.extractedValidation!;
          return DocumentIdentityBaseline(
            docType: d.type,
            docTitle: d.name,
            fullName: b.fullName,
            birthDateIso: b.birthDateIso,
            birthDateBr: b.birthDateBr,
            cpfDigits: b.cpfDigits?.replaceAll(RegExp(r'\D'), ''),
            rgNumber: b.rgNumber,
          );
        })
        .toList();

    final current = ExtractedOcrIdentity(
      fullName: ext.fullName,
      birthDateIso: ext.birthDateIso,
      birthDateBr: ext.birthDateBr,
      cpfDigits: ext.cpfDigits?.replaceAll(RegExp(r'\D'), ''),
      cpfFormatted: ext.cpfDigits,
      cpfMasked: ext.cpfMasked,
      rgRaw: ext.rgNumber,
      rgMasked: ext.rgMasked,
      rgIssuer: ext.rgIssuer,
      cnhRegistryDigits: ext.cnhRegistryDigits,
      cnhRegistryMasked: ext.cnhRegistryMasked,
      cnhCategory: ext.cnhCategory,
      cnhHasEar: ext.cnhHasEar,
      cnhExpiryIso: ext.cnhExpiryIso,
    );

    final matchRes = compareIdentityAgainstBaseline(current, baselines);
    final isMismatch = matchRes.status == 'MISMATCH';

    return DocumentAiAuditResult(
      isAuthentic: isMismatch ? false : audit.isAuthentic,
      matchesExpectedType: audit.matchesExpectedType,
      documentTypeDetected: audit.documentTypeDetected,
      integrityScore: audit.integrityScore,
      fraudRisk: isMismatch ? 'HIGH' : audit.fraudRisk,
      hasHolderPhoto: audit.hasHolderPhoto,
      detectedDetails: audit.detectedDetails,
      ocrTextExcerpt: audit.ocrTextExcerpt,
      rejectionReason: isMismatch ? matchRes.summary : audit.rejectionReason,
      resolutionTier: audit.resolutionTier,
      engineUsed: audit.engineUsed,
      extractedValidation: ext.copyWith(
        dataMatchStatus: matchRes.status,
        dataMatchSummary: matchRes.summary,
        matchedFields: matchRes.matchedFields,
      ),
    );
  }

  /// Upload & Auditoria de Documento Físico/Digital com Match Bidirecional + Auto-preenchimento do Cadastro
  Future<DocumentUploadCrossResult> uploadDriverDocument(
    String docId, {
    required DocumentAiAuditResult audit,
    Uint8List? fileBytes,
    String? filePath,
    String? fileName,
    Uint8List? faceBytes,
    String? facePath,
  }) async {
    final targetDoc = _documents.cast<DriverDocument?>().firstWhere(
          (d) => d?.id == docId || d?.type == docId,
          orElse: () => null,
        );
    final resolvedDocId = targetDoc?.id ?? docId;
    final docType = targetDoc?.type ?? docId;

    final enrichedAudit = evaluateCrossDocumentDataMatch(docType, audit);

    String? savedPath = filePath;
    if (fileBytes != null &&
        (savedPath == null || savedPath.isEmpty) &&
        !(fileName?.toLowerCase().endsWith('.pdf') ?? false)) {
      savedPath = await persistCapturedMedia(fileBytes, 'doc_$docType');
    }

    String? savedFacePath = facePath;
    if (faceBytes != null && (savedFacePath == null || savedFacePath.isEmpty)) {
      savedFacePath =
          await persistCapturedMedia(faceBytes, 'doc_${docType}_face');
    }

    final nowLabel = 'Hoje, ${TimeOfDayString.now()}';
    _documents = _documents.map((d) {
      if (d.id == resolvedDocId) {
        return d.copyWith(
          status: enrichedAudit.isAuthentic ? 'APPROVED' : 'REJECTED',
          updatedAt: nowLabel,
          fileName: fileName ?? d.fileName,
          filePath: savedPath ?? d.filePath,
          fileBytes: fileBytes ?? d.fileBytes,
          faceFilePath: savedFacePath ?? d.faceFilePath,
          faceFileBytes: faceBytes ?? d.faceFileBytes,
          aiAudit: enrichedAudit,
        );
      }
      return d;
    }).toList();

    // Auto-preenchimento automático estritamente validado do Cadastro Completo do Motorista com dados do OCR
    final ext = enrichedAudit.extractedValidation;
    if (enrichedAudit.isAuthentic && ext != null) {
      final cleanCpf = ext.cpfDigits?.replaceAll(RegExp(r'\D'), '') ?? '';
      final validCpf = cleanCpf.length == 11 && isValidBrazilianCpf(cleanCpf);
      final validName = isValidAutoFillName(ext.fullName);
      final validBirth = ext.birthDateIso != null &&
          RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(ext.birthDateIso!) &&
          (int.tryParse(ext.birthDateIso!.substring(0, 4)) ?? 0) >= 1920 &&
          DateTime.now().year -
                  (int.tryParse(ext.birthDateIso!.substring(0, 4)) ??
                      DateTime.now().year) >=
              18;
      final cleanRg = (ext.rgNumber ?? '')
          .replaceAll(RegExp(r'[^0-9X]', caseSensitive: false), '');
      final validRg = cleanRg.length >= 7 && cleanRg.length <= 11;
      final cleanCnh =
          (ext.cnhRegistryDigits ?? '').replaceAll(RegExp(r'\D'), '');
      final validCnh =
          cleanCnh.length == 11 && isValidBrazilianCnhNumber(cleanCnh);
      final validExpiry = ext.cnhExpiryIso != null &&
          RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(ext.cnhExpiryIso!) &&
          (int.tryParse(ext.cnhExpiryIso!.substring(0, 4)) ?? 0) >= 2015;

      _driver = _driver.copyWith(
        name: validName ? ext.fullName : _driver.name,
        birthDate: validBirth ? ext.birthDateIso : _driver.birthDate,
        cpf: validCpf ? formatCpfInput(cleanCpf) : _driver.cpf,
        rg: validRg ? ext.rgNumber : _driver.rg,
        rgIssuer: (ext.rgIssuer != null && ext.rgIssuer!.length >= 3)
            ? ext.rgIssuer
            : _driver.rgIssuer,
        cnhNumber: validCnh ? cleanCnh : _driver.cnhNumber,
        cnhCategory: ext.cnhCategory ?? _driver.cnhCategory,
        cnhExpiry: validExpiry ? ext.cnhExpiryIso : _driver.cnhExpiry,
        cnhEar: ext.cnhHasEar ?? _driver.cnhEar,
      );
    }

    // Se enviou Foto de Perfil aprovada pela IA, atualiza avatar imediatamente
    if (enrichedAudit.isAuthentic && docType == 'PROFILE_PHOTO') {
      _driver = _driver.copyWith(
        avatarBytes: fileBytes ?? _driver.avatarBytes,
        avatarFilePath: savedPath ?? _driver.avatarFilePath,
      );
    }

    // Match Facial Bidirecional se for RG ou CNH_EAR (prioriza Parte A 3x4)
    String? faceMatchStatus;
    String? faceMatchMessage;

    if (enrichedAudit.isAuthentic &&
        (docType == 'RG' || docType == 'CNH_EAR')) {
      final hasOval = (_driver.capturedOvalFaceBytes != null &&
              _driver.capturedOvalFaceBytes!.isNotEmpty) ||
          (_driver.capturedOvalFacePath != null &&
              _driver.capturedOvalFacePath!.isNotEmpty);
      final isPdf = (fileName ?? savedPath ?? '').toLowerCase().endsWith('.pdf');
      final docFacePath = savedFacePath ?? (isPdf ? null : savedPath);
      final docFaceBytes = faceBytes ?? (isPdf ? null : fileBytes);
      final hasFaceSource =
          (docFaceBytes != null && docFaceBytes.isNotEmpty) ||
              (docFacePath != null && docFacePath.isNotEmpty);

      if (!hasOval || !hasFaceSource) {
        const waitingEntry = FaceMatchEntry(status: 'WAITING_FACE');
        _driver = _driver.copyWith(
          faceMatchRg: docType == 'RG' ? waitingEntry : _driver.faceMatchRg,
          faceMatchCnh:
              docType == 'CNH_EAR' ? waitingEntry : _driver.faceMatchCnh,
        );
        faceMatchStatus = 'WAITING_FACE';
        faceMatchMessage = !hasFaceSource
            ? 'Documento PDF validado! Envie a Parte A (foto 3x4) ou faça o Match no Oval.'
            : 'Documento validado! Agora capture seu rosto no oval para confirmar o Match Facial.';
      } else {
        try {
          final cmp = await OmniVisionService.compareFaces(
            documentPath: docFacePath,
            documentBytes: docFaceBytes,
            selfiePath: _driver.capturedOvalFacePath,
            selfieBytes: _driver.capturedOvalFaceBytes,
          );
          final matched = cmp.approved && cmp.isSamePerson;
          final entry = FaceMatchEntry(
            status: matched ? 'MATCHED' : 'MISMATCH',
            score: cmp.confidenceScore,
            analysis: cmp.rejectionReason ?? cmp.facialFeaturesAnalysis,
            updatedAt: DateTime.now().toIso8601String(),
          );
          _driver = _driver.copyWith(
            faceMatchRg: docType == 'RG' ? entry : _driver.faceMatchRg,
            faceMatchCnh: docType == 'CNH_EAR' ? entry : _driver.faceMatchCnh,
            isBiometricVerified: matched ? true : _driver.isBiometricVerified,
          );
          faceMatchStatus = entry.status;
          faceMatchMessage = matched
              ? 'Match Facial confirmado com a foto do oval (${cmp.confidenceScore.toStringAsFixed(0)}%)!'
              : (cmp.rejectionReason ??
                  'O rosto neste documento divergiu da selfie capturada no oval.');
        } catch (_) {
          faceMatchStatus = 'WAITING_FACE';
          faceMatchMessage =
              'Documento aprovado! Revalide o oval se necessário.';
        }
      }
    }

    await _persistAll();
    if (enrichedAudit.isAuthentic && faceMatchStatus != 'MISMATCH') {
      await OmniSoundService.playSuccess();
    }
    notifyListeners();

    if (docType == 'BACKGROUND_CHECK') {
      final bgDoc = _documents.cast<DriverDocument?>().firstWhere(
            (d) => d?.type == 'BACKGROUND_CHECK',
            orElse: () => null,
          );
      final nextScreening = BehavioralAntifraudEngine.evaluateCriminalCertificate(
        _driver.criminalCertificate,
        bgDoc,
        driverName: _driver.name,
      );
      _driver = _driver.copyWith(criminalScreening: nextScreening);
      await _persistAll();
      notifyListeners();
    } else if (docType == 'CRLV') {
      final crlvDoc = _documents.cast<DriverDocument?>().firstWhere(
            (d) => d?.type == 'CRLV',
            orElse: () => null,
          );
      _vehicles = _vehicles
          .map((v) => v.copyWith(
                vehicleScreening:
                    BehavioralAntifraudEngine.evaluateVehiclePackage(v, crlvDoc),
              ))
          .toList();
      await _persistAll();
      notifyListeners();
    } else if (enrichedAudit.isAuthentic &&
        (docType == 'RG' || docType == 'CNH_EAR') &&
        _driver.isFingerprintVerified) {
      unawaited(runFingerprintDocComparison(
        overrideDocType: docType,
        overrideOcrExcerpt: enrichedAudit.ocrTextExcerpt,
        overrideFilePath: savedPath ?? filePath,
        overrideBytes: fileBytes,
        overrideIsPdf:
            (fileName ?? savedPath ?? '').toLowerCase().endsWith('.pdf'),
      ));
    }

    unawaited(backend.executar(
      targetMethod: OmniBackendMethods.documentsUpload,
      arguments: {
        'driver_id': _driver.id,
        'doc_type': docType,
        'status': enrichedAudit.isAuthentic ? 'APPROVED' : 'REJECTED',
        'ocr_score': enrichedAudit.integrityScore,
        'fraud_risk': enrichedAudit.fraudRisk,
      },
    ));

    return DocumentUploadCrossResult(
      faceMatchStatus: faceMatchStatus,
      faceMatchMessage: faceMatchMessage,
      dataMatchStatus: ext?.dataMatchStatus,
      dataMatchMessage: ext?.dataMatchSummary,
    );
  }

  Future<void> sendChatMessage(String text) async {
    final trimmed = text.trim();
    final trip = _activeTrip;
    if (trimmed.isEmpty || trip == null) return;

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final chatPath = OmniRtdbPaths.tripChat(trip.tripId);
    final messageId = firebaseService?.generatePushKey(chatPath) ??
        'drv_${nowMs}_${trip.tripId.hashCode.abs()}';

    final optimistic = ChatMessage(
      id: messageId,
      sender: 'DRIVER',
      text: trimmed,
      timestamp: _formatTimeFromMs(nowMs),
      senderId: _driver.id,
      createdAtMs: nowMs,
      isRead: true,
    );
    _knownChatMessageIds.add(messageId);
    _chatMessages = [..._chatMessages, optimistic];
    unawaited(_persistAll());
    unawaited(OmniSoundService.playChatBeep());
    notifyListeners();

    final rtdbPayload = <String, dynamic>{
      OmniRtdbFields.senderRole: 'driver',
      OmniRtdbFields.senderId: _driver.id,
      OmniRtdbFields.text: trimmed,
      OmniRtdbFields.createdAt: nowMs,
      OmniRtdbFields.isRead: false,
    };

    // 1. Grava diretamente no RTDB com messageId idempotente (PUT/set) sem bloquear no PHP
    final msgRef = firebaseService?.ref('$chatPath/$messageId');
    if (msgRef != null) {
      unawaited(msgRef.set(rtdbPayload).catchError((_) {}));
    } else {
      unawaited(backend.syncToFirebaseRtdb('$chatPath/$messageId', rtdbPayload));
    }

    // 2. Executa persistência SQL + notificação Push ao passageiro em background sem duplicar RTDB
    unawaited(() async {
      String passengerToken = '';
      if (notificationService != null && trip.passenger.id.isNotEmpty) {
        try {
          final target = await notificationService!.resolvePassengerFcmTarget(
            tripId: trip.tripId,
            passengerId: trip.passenger.id,
          );
          passengerToken = target.token;
        } catch (_) {}
      }

      final driverName =
          _driver.name.trim().isNotEmpty ? _driver.name.trim() : 'Motorista OMNI';
      final resp = await backend.executar(
        targetMethod: OmniBackendMethods.tripChatSend,
        idempotencyKey: 'chat_${trip.tripId}_$messageId',
        arguments: {
          'trip_id': trip.tripId,
          'message_id': messageId,
          'driver_id': _driver.id,
          'driver_name': driverName,
          'passenger_id': trip.passenger.id,
          'passenger_name': trip.passenger.name,
          if (passengerToken.isNotEmpty) 'passenger_fcm_token': passengerToken,
          'notify_passenger_push': true,
          'sender_id': _driver.id,
          'sender_role': 'driver',
          'text': trimmed,
          'created_at': nowMs,
        },
      );

      final data = resp['data'];
      final phpSentPush = data is Map<String, dynamic> &&
          data['passenger_push_result'] is Map &&
          (data['passenger_push_result'] as Map)['sent'] == true;
      if (!phpSentPush && notificationService != null) {
        await notificationService!.sendPassengerChatPush(
          tripId: trip.tripId,
          passengerId: trip.passenger.id,
          driverName: driverName,
          messageText: trimmed,
          messageId: messageId,
          explicitPassengerToken: passengerToken,
        );
      }
    }());
  }

  Future<bool> startPassengerVoiceCall() async {
    _bindVoiceCallDependencies();
    final targetTrip = _activeTrip ?? _incomingTrip;
    if (targetTrip == null) {
      addAlert(
        'Contato não disponível',
        'Aceite ou abra uma corrida ativa para ligar em viva-voz para o passageiro.',
        'warning',
      );
      return false;
    }

    String passengerToken = '';
    if (notificationService != null && targetTrip.passenger.id.isNotEmpty) {
      try {
        final target = await notificationService!.resolvePassengerFcmTarget(
          tripId: targetTrip.tripId,
          passengerId: targetTrip.passenger.id,
        );
        passengerToken = target.token;
      } catch (_) {}
    }

    return voiceCallService.startOutgoingCall(
      tripId: targetTrip.tripId,
      passengerId: targetTrip.passenger.id,
      passengerName: targetTrip.passenger.name,
      passengerPhoneMasked: targetTrip.passenger.phoneMasked,
      explicitPassengerToken: passengerToken,
    );
  }

  Future<void> markChatMessagesRead() async {
    final trip = _activeTrip;
    if (trip == null) {
      _unreadChatCount = 0;
      return;
    }

    final unreadPassengerMsgs = _chatMessages
        .where((m) => m.sender == 'PASSENGER' && !m.isRead)
        .toList();
    if (unreadPassengerMsgs.isNotEmpty) {
      _chatMessages = _chatMessages
          .map((m) => m.sender == 'PASSENGER' ? m.copyWith(isRead: true) : m)
          .toList();
      _unreadChatCount = 0;
      unawaited(_persistAll());
      notifyListeners();

      for (final msg in unreadPassengerMsgs) {
        if (!msg.id.startsWith('local_')) {
          unawaited(backend.patchFirebaseRtdb(
            '${OmniRtdbPaths.tripChat(trip.tripId)}/${msg.id}',
            {OmniRtdbFields.isRead: true},
          ));
        }
      }
      unawaited(backend.executar(
        targetMethod: OmniBackendMethods.tripChatHistory,
        arguments: {
          'trip_id': trip.tripId,
          'mark_read_for_role': 'driver',
        },
      ));
    } else if (_unreadChatCount != 0) {
      _unreadChatCount = 0;
      unawaited(_persistAll());
      notifyListeners();
    }
  }

  Future<void> triggerEmergencySos({String? incidentNote}) async {
    _isSosActive = true;
    await _persistAll();
    await OmniSoundService.playAlert();
    final loc = locationService.currentLocation;
    final tripId = _activeTrip?.tripId ?? '';
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    unawaited(backend.executar(
      targetMethod: OmniBackendMethods.tripSosTrigger,
      arguments: {
        'trip_id': tripId,
        'driver_id': _driver.id,
        'triggered_by': 'DRIVER',
        'incident_note': incidentNote ?? '',
        'active': true,
        'lat': loc.latitude,
        'lng': loc.longitude,
      },
    ));
    if (tripId.isNotEmpty) {
      unawaited(
        _patchRtdbBridge(OmniRtdbPaths.tripSos(tripId), <String, dynamic>{
          'active': true,
          OmniRtdbFields.triggeredBy: 'DRIVER',
          OmniRtdbFields.incidentNote: incidentNote ?? '',
          OmniRtdbFields.lat: loc.latitude,
          OmniRtdbFields.lng: loc.longitude,
          OmniRtdbFields.updatedAt: nowMs,
        }),
      );
      unawaited(
        _syncTripBridgeToRtdb(
          tripId,
          <String, dynamic>{
            'is_sos_active': true,
            ..._buildDriverPublicBridgePayload(),
          },
          behaviorEvent: 'DRIVER_SOS_ACTIVATED',
          statusMessage: 'Alerta de segurança SOS acionado durante a corrida.',
        ),
      );
    }
    addAlert(
      'ALERTA SOS ATIVADO!',
      'Central de Segurança OMNI 24h recebeu sua telemetria GPS em tempo real.',
      'danger',
    );
    notifyListeners();
  }

  Future<void> resolveEmergencySos() async {
    _isSosActive = false;
    await _persistAll();
    final loc = locationService.currentLocation;
    final tripId = _activeTrip?.tripId ?? '';
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    unawaited(backend.executar(
      targetMethod: OmniBackendMethods.tripSosTrigger,
      arguments: {
        'trip_id': tripId,
        'driver_id': _driver.id,
        'triggered_by': 'DRIVER',
        'active': false,
        'lat': loc.latitude,
        'lng': loc.longitude,
      },
    ));
    if (tripId.isNotEmpty) {
      unawaited(
        _patchRtdbBridge(OmniRtdbPaths.tripSos(tripId), <String, dynamic>{
          'active': false,
          OmniRtdbFields.triggeredBy: 'DRIVER',
          OmniRtdbFields.updatedAt: nowMs,
        }),
      );
      unawaited(
        _syncTripBridgeToRtdb(
          tripId,
          <String, dynamic>{'is_sos_active': false},
          behaviorEvent: 'DRIVER_SOS_RESOLVED',
          statusMessage: 'Alerta SOS encerrado pelo motorista.',
        ),
      );
    }
    notifyListeners();
  }

  /// Executa o cruzamento biométrico da Impressão Digital do aparelho contra o polegar do RG/CNH
  Future<FingerprintDocComparison> runFingerprintDocComparison({
    String? method,
    String? hash,
    String? verifiedAt,
    String? overrideDocType,
    String? overrideOcrExcerpt,
    String? overrideFilePath,
    Uint8List? overrideBytes,
    bool overrideIsPdf = false,
  }) async {
    _isRunningFingerprintDocCheck = true;
    notifyListeners();
    try {
      DriverDocument? findApproved(String type) => _documents
          .cast<DriverDocument?>()
          .firstWhere(
            (d) => d?.type == type && d?.status == 'APPROVED',
            orElse: () => null,
          );

      final rgDoc = findApproved('RG');
      final cnhDoc = findApproved('CNH_EAR') ?? findApproved('CNH');
      final chosenType = overrideDocType ??
          (rgDoc != null ? 'RG' : (cnhDoc != null ? 'CNH_EAR' : null));
      final refDoc = chosenType == 'RG' ? rgDoc : cnhDoc;

      final resolvedPath = overrideFilePath ?? refDoc?.filePath;
      final resolvedBytes = overrideBytes ?? refDoc?.fileBytes;
      final resolvedIsPdf = overrideIsPdf ||
          ((resolvedPath ?? refDoc?.fileName ?? '')
              .toLowerCase()
              .endsWith('.pdf'));

      final result = await OmniVisionService.compareFingerprintWithDocument(
        driverName: _driver.name,
        cpf: _driver.cpf,
        rgNumber: _driver.rg,
        cnhNumber: _driver.cnhNumber,
        docType: chosenType,
        docOcrExcerpt: overrideOcrExcerpt ?? refDoc?.aiAudit?.ocrTextExcerpt,
        docFilePath: resolvedPath,
        docBytes: resolvedBytes,
        docIsPdf: resolvedIsPdf,
        fingerprintMethod: method ?? _driver.fingerprintMethod,
        fingerprintHash: hash ?? _driver.fingerprintHash,
        fingerprintVerifiedAt: verifiedAt ?? _driver.fingerprintVerifiedAt,
      );

      _driver = _driver.copyWith(fingerprintDocComparison: result);
      await _persistAll();

      if (result.status == 'MATCHED') {
        await OmniSoundService.playSuccess();
        addAlert(
          'Digital Vinculada ao ${result.docTypeUsed ?? 'RG/CNH'} (${result.score}%)',
          'Biometria do aparelho compatível e íntegra (${result.protocolCode}).',
          'success',
        );
      }

      await backend.executar(
        targetMethod: 'driver_biometrics_fingerprint_doc_cross',
        arguments: {
          'driver_id': _driver.id,
          'status': result.status,
          'doc_type': result.docTypeUsed,
          'score': result.score,
          'protocol': result.protocolCode,
        },
      );

      return result;
    } finally {
      _isRunningFingerprintDocCheck = false;
      notifyListeners();
    }
  }

  /// Registra a validação biométrica por Impressão Digital do dispositivo / Sensor OMNI
  Future<void> verifyFingerprintBiometrics({
    String method = 'DEVICE_BIOMETRIC_NATIVE',
    String? hash,
  }) async {
    final nowIso = DateTime.now().toIso8601String();
    final resolvedHash = hash ??
        'FP-OMNI-${DateTime.now().millisecondsSinceEpoch.toRadixString(36).toUpperCase()}-SHA256';
    _driver = _driver.copyWith(
      isFingerprintVerified: true,
      fingerprintVerifiedAt: nowIso,
      fingerprintMethod: method,
      fingerprintHash: resolvedHash,
    );
    await _persistAll();
    await OmniSoundService.playSuccess();
    addAlert(
      'Impressão Digital Validada!',
      'Assinatura biométrica digital registrada ($resolvedHash).',
      'success',
    );
    notifyListeners();
    unawaited(backend.executar(
      targetMethod: OmniBackendMethods.biometricsFingerprint,
      arguments: {
        'driver_id': _driver.id,
        'method': method,
        'hash': resolvedHash,
        'verified_at': nowIso,
        'confidence': 98.5,
      },
    ));
    unawaited(runFingerprintDocComparison(
      method: method,
      hash: resolvedHash,
      verifiedAt: nowIso,
    ));
  }

  /// Registra e avalia os dados estruturados da Certidão de Antecedentes Criminais (sem consulta automática em API)
  Future<CriminalScreeningResult> submitCriminalCertificate(
    CriminalCertificateSubmission submission,
  ) async {
    final bgDoc = _documents.cast<DriverDocument?>().firstWhere(
          (d) => d?.type == 'BACKGROUND_CHECK',
          orElse: () => null,
        );
    final withTimestamp = submission.copyWith(
      submittedAt: DateTime.now().toIso8601String(),
    );
    final screening = BehavioralAntifraudEngine.evaluateCriminalCertificate(
      withTimestamp,
      bgDoc,
      driverName: _driver.name,
    );

    _driver = _driver.copyWith(
      criminalCertificate: withTimestamp,
      criminalScreening: screening,
    );
    await _persistAll();

    if (screening.status == 'APPROVED' || screening.status == 'IN_REVIEW') {
      await OmniSoundService.playSuccess();
      addAlert(
        'Certidão Registrada (${screening.score}%)',
        screening.summary,
        'success',
      );
    } else {
      OmniSoundService.playAlert();
      addAlert(
        'Triagem Documental Pendente',
        screening.rejectionReason ?? screening.summary,
        'warning',
      );
    }
    notifyListeners();

    unawaited(backend.executar(
      targetMethod: 'driver_compliance_background_check',
      arguments: {
        'driver_id': _driver.id,
        'status': screening.status,
        'risk_level': screening.riskLevel,
        'score': screening.score,
        'protocol': screening.protocolCode,
        'portal': withTimestamp.issuingPortal,
      },
    ));

    return screening;
  }

  /// Registra evento do Motor Antifraude Comportamental & Revalidação
  Future<BehavioralRiskState> triggerBehavioralEvent(
    String triggerType, {
    String? customDescription,
  }) async {
    final nextState = BehavioralAntifraudEngine.recordEvent(
      _driver.behavioralRisk,
      triggerType,
      rating: _driver.rating,
      cancellationRate: _driver.cancellationRate,
      onboardingApproved: isDriverFullyApproved,
      customDescription: customDescription,
    );
    _driver = _driver.copyWith(
      behavioralRisk: nextState,
      isOnline:
          (nextState.revalidationRequired || nextState.accountStatus == 'SUSPENDED')
              ? false
              : _driver.isOnline,
    );
    await _persistAll();
    if (nextState.revalidationRequired) {
      OmniSoundService.playAlert();
      addAlert(
        'Revalidação Facial Solicitada',
        nextState.revalidationReason ??
            'Capture uma nova selfie no molde oval para continuar operando.',
        'warning',
      );
    }
    notifyListeners();
    return nextState;
  }

  Future<void> clearBehavioralRevalidation() async {
    _driver = _driver.copyWith(
      behavioralRisk: BehavioralAntifraudEngine.clearRevalidationAfterOvalSelfie(
        _driver.behavioralRisk,
        onboardingApproved: onboardingScore == 100,
      ),
    );
    await _persistAll();
    await OmniSoundService.playSuccess();
    notifyListeners();
  }

  /// Libera todas as pendências (18/18 etapas = 100%) quando o dono entra via wp-admin ou ativa o modo motorista de teste contratado
  Future<void> unlockAllOnboardingForSimulation({bool persist = true}) async {
    final nowIso = DateTime.now().toIso8601String();
    final todayStr = nowIso.substring(0, 10);
    final currentYear = DateTime.now().year;

    const requiredDocs = <({String id, String name, String type})>[
      (id: 'doc_cpf', name: 'CPF — Cadastro de Pessoa Física', type: 'CPF'),
      (id: 'doc_rg', name: 'RG / CIN — Identidade com Foto', type: 'RG'),
      (
        id: 'doc_cnh',
        name: 'CNH Digital com Observação EAR',
        type: 'CNH_EAR',
      ),
      (
        id: 'doc_crlv',
        name: 'CRLV-e Digital (Licenciamento Anual)',
        type: 'CRLV',
      ),
      (
        id: 'doc_bg',
        name: 'Certidão Antecedentes Criminais (PF / TJ Estadual)',
        type: 'BACKGROUND_CHECK',
      ),
      (
        id: 'doc_res',
        name: 'Comprovante de Residência (últimos 90 dias)',
        type: 'RESIDENCE_PROOF',
      ),
      (
        id: 'doc_photo',
        name: 'Foto de Perfil Padrão (Fundo Neutro)',
        type: 'PROFILE_PHOTO',
      ),
    ];

    final existingDocsByType = <String, DriverDocument>{};
    for (final d in _documents) {
      existingDocsByType[d.type] = d;
    }

    final approvedDocs = <DriverDocument>[];
    for (final req in requiredDocs) {
      final existing = existingDocsByType.remove(req.type);
      if (existing != null) {
        approvedDocs.add(
          DriverDocument(
            id: existing.id,
            name: existing.name,
            type: existing.type,
            status: 'APPROVED',
            updatedAt: 'Liberado Teste Dono',
            fileUrl: existing.fileUrl,
            filePath: existing.filePath,
            fileBytes: existing.fileBytes,
            fileName: existing.fileName,
            faceFilePath: existing.faceFilePath,
            faceFileBytes: existing.faceFileBytes,
            aiAudit: null,
          ),
        );
      } else {
        approvedDocs.add(
          DriverDocument(
            id: req.id,
            name: req.name,
            type: req.type,
            status: 'APPROVED',
            updatedAt: 'Liberado Teste Dono',
          ),
        );
      }
    }
    for (final extra in existingDocsByType.values) {
      approvedDocs.add(
        DriverDocument(
          id: extra.id,
          name: extra.name,
          type: extra.type,
          status: 'APPROVED',
          updatedAt: 'Liberado Teste Dono',
          fileUrl: extra.fileUrl,
          filePath: extra.filePath,
          fileBytes: extra.fileBytes,
          fileName: extra.fileName,
          faceFilePath: extra.faceFilePath,
          faceFileBytes: extra.faceFileBytes,
          aiAudit: null,
        ),
      );
    }
    _documents = approvedDocs;

    final sourceVehicles = _vehicles.isNotEmpty
        ? _vehicles
        : [
            OmniVehicle(
              id: 'veh_owner_test',
              type: VehicleType.car,
              category: VehicleCategory.omniX,
              brand: 'Toyota',
              model: 'Corolla OMNI Teste',
              year: currentYear,
              plate: 'OMN1D23',
              color: 'Prata',
              seats: 4,
              renavam: '01348291041',
              crlvExpiry: '$currentYear',
              fuelType: 'FLEX',
              transmission: 'AUTOMATIC',
              doors: 4,
              hasAirConditioning: true,
              insuranceCompany: 'OMNI Seguros',
              insurancePolicy: 'OMNI-APP-2026',
              insuranceAppActive: true,
              inspection360Completed: true,
              status: 'APPROVED',
              isActive: true,
            ),
          ];

    final hasAnyActiveVehicle = sourceVehicles.any((v) => v.isActive);
    _vehicles = sourceVehicles.asMap().entries.map((entry) {
      final idx = entry.key;
      final v = entry.value;
      final validPlate =
          isValidBrazilianPlate(v.plate) ? v.plate.toUpperCase() : 'OMN1D23';
      final validRenavam = isValidBrazilianRenavam(v.renavam ?? '')
          ? v.renavam!.replaceAll(RegExp(r'\D'), '')
          : '01348291041';
      final parsedCrlvYear =
          int.tryParse((v.crlvExpiry ?? '').replaceAll(RegExp(r'\D'), ''));
      final validCrlvExpiry =
          (parsedCrlvYear == null || parsedCrlvYear < currentYear - 1)
              ? '$currentYear'
              : v.crlvExpiry!;
      final safeBrand = v.brand.trim().length >= 2 ? v.brand.trim() : 'Toyota';
      final safeModel =
          v.model.trim().length >= 2 ? v.model.trim() : 'Corolla OMNI';
      final safeColor = v.color.trim().length >= 2 ? v.color.trim() : 'Prata';
      final safeYear = v.year >= 2005 ? v.year : currentYear;
      final safeInsCompany = (v.insuranceCompany ?? '').trim().length >= 3
          ? v.insuranceCompany!.trim()
          : 'OMNI Seguros';
      final safeInsPolicy = (v.insurancePolicy ?? '').trim().length >= 4
          ? v.insurancePolicy!.trim()
          : 'OMNI-APP-2026';

      return v.copyWith(
        brand: safeBrand,
        model: safeModel,
        color: safeColor,
        year: safeYear,
        plate: validPlate,
        renavam: validRenavam,
        crlvExpiry: validCrlvExpiry,
        status: 'APPROVED',
        isActive: hasAnyActiveVehicle ? v.isActive : (idx == 0),
        insuranceCompany: safeInsCompany,
        insurancePolicy: safeInsPolicy,
        insuranceAppActive: true,
        inspection360Completed: true,
        inspection360Date: nowIso,
        ownershipType: 'PROPRIO',
        visualPhotos: const VehicleVisualPhotos(
          front: 'owner_test://vehicle_front',
          rear: 'owner_test://vehicle_rear',
          leftSide: 'owner_test://vehicle_left',
          rightSide: 'owner_test://vehicle_right',
          plate: 'owner_test://vehicle_plate',
        ),
        vehicleScreening: VehicleScreeningResult(
          status: 'APPROVED',
          score: 100,
          riskLevel: 'LOW',
          protocolCode: 'OMNI-OWNER-VEH',
          checkedAt: nowIso,
          crlvAttached: true,
          ownershipVerified: true,
          photosCount: 5,
          renavamValid: true,
          plateValid: true,
          chassiValid: true,
          summary:
              'Veículo aprovado pelo modo de teste de comunicação do dono ($validPlate).',
          findings: const [
            'Liberação ativada exclusivamente pelo dono para testes Driver ↔ Passenger.',
          ],
        ),
      );
    }).toList();

    final currName = _driver.name.trim();
    final safeName = (currName.length >= 5 && currName.contains(' '))
        ? currName
        : (currName.isNotEmpty ? '$currName OMNI' : 'Administrador OMNI');

    final currAge = calculateAgeFromIso(_driver.birthDate);
    final safeBirthDate =
        (currAge != null && currAge >= 21) ? _driver.birthDate! : '1990-05-15';

    final rawEmail = (_driver.email ?? '').trim();
    final safeUsername = (_driver.username ?? 'admin')
        .replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '')
        .toLowerCase();
    final safeEmail = (rawEmail.contains('@') && rawEmail.contains('.'))
        ? rawEmail
        : '${safeUsername.isEmpty ? 'admin' : safeUsername}@omni.local';

    final phoneDigits = _driver.phone.replaceAll(RegExp(r'\D'), '');
    final safePhone = phoneDigits.length >= 10 ? _driver.phone : '(47) 99999-0000';

    final cpfDigits = _driver.cpf.replaceAll(RegExp(r'\D'), '');
    final safeCpf =
        (!_driver.cpf.contains('*') && isValidBrazilianCpf(cpfDigits))
            ? formatCpfInput(cpfDigits)
            : '529.982.247-25';

    final safeRg =
        (_driver.rg ?? '').trim().length >= 5 ? _driver.rg!.trim() : '4829103';
    final safeRgIssuer = (_driver.rgIssuer ?? '').trim().isNotEmpty
        ? _driver.rgIssuer!.trim()
        : 'SSP/SC';

    final cnhDigits = _driver.cnhNumber.replaceAll(RegExp(r'\D'), '');
    final safeCnhNumber =
        (cnhDigits.length == 11 && isValidBrazilianCnhNumber(cnhDigits))
            ? cnhDigits
            : '04582917350';

    final rawCat = (_driver.cnhCategory ?? '').trim().toUpperCase();
    const validCategories = {'A', 'B', 'AB', 'AC', 'AD', 'AE', 'C', 'D', 'E'};
    final safeCnhCategory =
        validCategories.contains(rawCat) ? rawCat : 'AB';

    final safeCnhExpiry =
        _driver.cnhExpiry.trim().isNotEmpty ? _driver.cnhExpiry.trim() : '2030-12-31';
    final safeCnhUf = (_driver.cnhIssueState ?? '').trim().length == 2
        ? _driver.cnhIssueState!.trim().toUpperCase()
        : 'SC';

    final currAddr = _driver.address;
    final addrCep = (currAddr?.cep ?? '').replaceAll(RegExp(r'\D'), '').length == 8
        ? currAddr!.cep
        : '88330-000';
    final addrStreet = (currAddr?.street ?? '').trim().length >= 3
        ? currAddr!.street.trim()
        : 'Av. Brasil';
    final addrNumber = (currAddr?.number ?? '').trim().isNotEmpty
        ? currAddr!.number.trim()
        : '1000';
    final addrNeighborhood = (currAddr?.neighborhood ?? '').trim().length >= 2
        ? currAddr!.neighborhood.trim()
        : 'Centro';
    final addrCity = (currAddr?.city ?? '').trim().length >= 2
        ? currAddr!.city.trim()
        : 'Balneário Camboriú';
    final addrState = (currAddr?.state ?? '').trim().length == 2
        ? currAddr!.state.trim().toUpperCase()
        : 'SC';

    final safeAddress = DriverAddress(
      cep: addrCep,
      street: addrStreet,
      number: addrNumber,
      complement: currAddr?.complement ?? 'Central OMNI',
      neighborhood: addrNeighborhood,
      city: addrCity,
      state: addrState,
    );

    final safeOperationalCity = (_driver.operationalCity ?? '').trim().isNotEmpty
        ? _driver.operationalCity!.trim()
        : '$addrCity - $addrState';

    final currPayout = _driver.bankPayout;
    final payoutOk = currPayout != null &&
        currPayout.pixKey.trim().length >= 4 &&
        currPayout.bankName.trim().length >= 2 &&
        currPayout.agency.trim().length >= 2 &&
        currPayout.account.trim().length >= 3;
    final safePayout = payoutOk
        ? currPayout
        : DriverBankPayout(
            pixKeyType: 'EMAIL',
            pixKey: safeEmail,
            bankName: 'Banco Inter',
            agency: '0001',
            account: '123456-7',
            accountType: 'CORRENTE',
          );

    final currSos = _driver.emergencyContact;
    final sosOk = currSos != null &&
        currSos.name.trim().length >= 3 &&
        currSos.phone.replaceAll(RegExp(r'\D'), '').length >= 10;
    final safeSos = sosOk
        ? currSos
        : const DriverEmergencyContact(
            name: 'Central SOS OMNI',
            relationship: 'Suporte',
            phone: '(47) 99999-9999',
          );

    final safeWorkPrefs = (_driver.workPreferences ??
            const DriverWorkPreferences(
              acceptsPassengers: true,
              acceptsDeliveries: true,
              acceptsPrivateTrips: true,
              acceptsCash: true,
              acceptsPets: true,
              acceptsLargeLuggage: true,
              hasEar: true,
              maxRadiusKm: 15,
            ))
        .copyWith(hasEar: true);

    final isOwnerSess = _authSession?.isOwner == true;

    _driver = _driver.copyWith(
      name: safeName,
      birthDate: safeBirthDate,
      email: safeEmail,
      phone: safePhone,
      cpf: safeCpf,
      rg: safeRg,
      rgIssuer: safeRgIssuer,
      cnhNumber: safeCnhNumber,
      cnhCategory: safeCnhCategory,
      cnhExpiry: safeCnhExpiry,
      cnhIssueState: safeCnhUf,
      cnhEar: true,
      operationalCity: safeOperationalCity,
      address: safeAddress,
      bankPayout: safePayout,
      emergencyContact: safeSos,
      workPreferences: safeWorkPrefs,
      role: isOwnerSess ? 'owner' : _driver.role,
      isAppOwner: isOwnerSess ? true : _driver.isAppOwner,
      admissionStatus: isOwnerSess ? 'aprovado' : _driver.admissionStatus,
      emailVerified: isOwnerSess ? true : _driver.emailVerified,
      isBiometricVerified: true,
      isFingerprintVerified: true,
      fingerprintVerifiedAt: nowIso,
      fingerprintMethod: 'OWNER_TEST_MODE',
      fingerprintHash: 'OMNI-OWNER-FP',
      fingerprintDocComparison: FingerprintDocComparison(
        status: 'MATCHED',
        score: 100,
        ridgeQuality: 'NITIDA',
        docTypeUsed: 'RG',
        protocolCode: 'OMNI-OWNER-FP',
        checkedAt: nowIso,
        summary: 'Validação biométrica liberada pelo dono para testes reais.',
        findings: const ['Modo de teste de comunicação do dono ativo.'],
        resolutionTier: 1,
        engineUsed: 'OMNI Owner Test',
      ),
      capturedOvalFacePath:
          _driver.capturedOvalFacePath ?? 'owner_test://oval_face_verified',
      selfieVerifiedAt: nowIso,
      faceMatchRg: const FaceMatchEntry(
        status: 'MATCHED',
        score: 100.0,
        analysis: 'Liberado pelo dono para testes de comunicação.',
      ),
      faceMatchCnh: const FaceMatchEntry(
        status: 'MATCHED',
        score: 100.0,
        analysis: 'Liberado pelo dono para testes de comunicação.',
      ),
      criminalCertificate: CriminalCertificateSubmission(
        issuingPortal: 'AMBOS',
        validationCode: 'OMNI-OWNER-TEST',
        issueDate: todayStr,
        ufJurisdiction: addrState,
        selfDeclaredClean: true,
        submittedAt: nowIso,
      ),
      criminalScreening: CriminalScreeningResult(
        status: 'APPROVED',
        score: 100,
        riskLevel: 'LOW',
        protocolCode: 'OMNI-OWNER-TRG',
        checkedAt: nowIso,
        hasAttachment: true,
        hasValidCode: true,
        hasValidDate: true,
        hasDeclaration: true,
        summary: 'Triagem liberada pelo modo de teste do dono.',
        findings: const ['Liberado pelo dono para testes em tempo real.'],
      ),
      behavioralRisk: BehavioralAntifraudEngine.createDefaultState(
        initialStatus: 'APPROVED',
      ),
      complianceRites: const ComplianceRites(
        acceptedTerms: true,
        acceptedPrivacyLgpd: true,
        acceptedZeroTolerance: true,
        completedSafetyBriefing: true,
        termsVersion: 'OMNI-BR-2025.2',
        signatureHash: 'OMNI-OWNER-TEST',
      ),
    );
    _stepperModalOpen = false;
    if (persist) {
      await _persistAll();
    }
    notifyListeners();
  }

  ({bool ok, Map<String, dynamic> data, String message, String code})
      _parseBackendResult(Map<String, dynamic> resp) {
    if (resp['success'] != true) {
      return (
        ok: false,
        data: resp['data'] is Map<String, dynamic>
            ? resp['data'] as Map<String, dynamic>
            : const <String, dynamic>{},
        message: (resp['error'] ?? resp['message'] ?? 'Falha na comunicação.')
            .toString(),
        code: (resp['code'] ?? 'BACKEND_ERROR').toString(),
      );
    }
    final rawData = resp['data'];
    if (rawData is Map<String, dynamic> && rawData.containsKey('success')) {
      final innerOk = rawData['success'] == true;
      final innerData = rawData['data'] is Map<String, dynamic>
          ? rawData['data'] as Map<String, dynamic>
          : rawData;
      return (
        ok: innerOk,
        data: innerData,
        message: (rawData['error'] ??
                rawData['message'] ??
                resp['message'] ??
                '')
            .toString(),
        code: (rawData['code'] ?? resp['code'] ?? '').toString(),
      );
    }
    return (
      ok: true,
      data: rawData is Map<String, dynamic>
          ? rawData
          : const <String, dynamic>{},
      message: (resp['message'] ?? '').toString(),
      code: (resp['code'] ?? '').toString(),
    );
  }

  void clearAuthError() {
    if (_authError != null) {
      _authError = null;
      notifyListeners();
    }
  }

  OmniAuthSession _sessionFromServerPayload(
    Map<String, dynamic> payload, {
    required String fallbackProvider,
    String? fallbackEmail,
    String? fallbackUsername,
    String? fallbackFullName,
    String? fallbackCpf,
  }) {
    final driverMap = payload['driver'] is Map
        ? Map<String, dynamic>.from(payload['driver'] as Map)
        : const <String, dynamic>{};
    final isOwner = payload['is_owner'] == true ||
        (payload['role'] ?? '').toString() == 'owner';
    return OmniAuthSession(
      sessionToken: (payload['session_token'] ?? '').toString(),
      driverId: (payload['driver_id'] ?? driverMap['driver_id'] ?? '').toString(),
      email: (payload['email'] ??
              driverMap['email'] ??
              fallbackEmail ??
              '')
          .toString()
          .trim()
          .toLowerCase(),
      username: (payload['username'] ??
              driverMap['username'] ??
              fallbackUsername ??
              '')
          .toString()
          .trim(),
      fullName: (driverMap['full_name'] ??
              payload['full_name'] ??
              fallbackFullName ??
              '')
          .toString()
          .trim(),
      cpf: (driverMap['cpf'] ?? fallbackCpf ?? '').toString().trim(),
      role: isOwner ? 'owner' : 'driver',
      isOwner: isOwner,
      admissionStatus: isOwner
          ? 'aprovado'
          : (payload['admission_status'] ??
                  driverMap['admission_status'] ??
                  'pendente_admissao')
              .toString(),
      emailVerified: isOwner ||
          payload['email_verified'] == true ||
          driverMap['email_verified'] == true,
      authProvider: (payload['auth_provider'] ??
              driverMap['auth_provider'] ??
              fallbackProvider)
          .toString(),
      deviceId: _deviceId,
      expiresAtIso: (payload['expires_at'] ?? '').toString(),
    );
  }

  Future<void> _applyAuthenticatedSession(
    OmniAuthSession session, {
    Map<String, dynamic>? serverDriver,
    bool isFreshLogin = true,
  }) async {
    final switchingDriver = _driver.id.isNotEmpty &&
        _driver.id != 'usr_drv_local' &&
        _driver.id != session.driverId;
    if (switchingDriver) {
      _stopDispatchPolling();
      _stopTripRealtimeListeners();
      _stopLocationTelemetryHeartbeat();
      _initDefaults();
    }

    _authSession = session;
    _authError = null;
    backend.setAuthToken(session.sessionToken);
    await authService.saveSession(session);

    final srvName = (serverDriver?['full_name'] ?? session.fullName).toString().trim();
    final srvCpf = (serverDriver?['cpf'] ?? session.cpf).toString().trim();
    final srvEmail = (serverDriver?['email'] ?? session.email).toString().trim();
    final srvPhone = (serverDriver?['phone'] ?? _driver.phone).toString().trim();
    final srvCity = (serverDriver?['operational_city'] ?? '').toString().trim();

    _driver = _driver.copyWith(
      id: session.driverId,
      name: srvName.isNotEmpty ? srvName : _driver.name,
      cpf: srvCpf.isNotEmpty ? srvCpf : _driver.cpf,
      email: srvEmail.isNotEmpty ? srvEmail : _driver.email,
      phone: srvPhone.isNotEmpty ? srvPhone : _driver.phone,
      operationalCity: srvCity.isNotEmpty ? srvCity : _driver.operationalCity,
      username: session.username,
      role: session.isOwner ? 'owner' : 'driver',
      isAppOwner: session.isOwner,
      admissionStatus: session.isOwner ? 'aprovado' : session.admissionStatus,
      emailVerified: session.isOwner ? true : session.emailVerified,
      authProvider: session.authProvider,
    );

    // Se havia corrida/cenário local salvo para este motorista (ex.: relogin após expiração), restaura antes de gravar
    if (_activeTrip == null) {
      try {
        final prefs = await SharedPreferences.getInstance();
        _restoreRuntimeSnapshotFromPrefs(prefs);
      } catch (_) {}
    }

    if (session.isOwner) {
      _backendVerifiedOwner = true;
      _ownerMatchedBy = 'wp_admin_credentials';
      await unlockAllOnboardingForSimulation(persist: false);
      _ownerTestHiredMode = true;
      final nextOnline =
          (_activeTrip != null || isFreshLogin) ? true : _driver.isOnline;
      _driver = _driver.copyWith(
        isOnline: nextOnline,
        admissionStatus: 'aprovado',
        emailVerified: true,
        role: 'owner',
        isAppOwner: true,
      );
      _stepperModalOpen = false;
      if (nextOnline) {
        _startDispatchPolling();
        _startLocationTelemetryHeartbeat();
      }
      if (isFreshLogin) {
        unawaited(backend.executar(
          targetMethod: OmniBackendMethods.ownerSimulateHired,
          arguments: {
            'driver_id': _driver.id,
            'session_token': session.sessionToken,
            'email': _driver.email ?? session.email,
            'enabled': true,
            'location': locationService.currentLocation.toJson(),
          },
        ));
        unawaited(backend.executar(
          targetMethod: OmniBackendMethods.availabilityToggle,
          arguments: {
            'driver_id': _driver.id,
            'session_token': session.sessionToken,
            'is_online': true,
            'test_mode': true,
            'simulated_hired': true,
            'location': locationService.currentLocation.toJson(),
          },
        ));
      }
    } else {
      _backendVerifiedOwner = false;
      _ownerMatchedBy = 'none';
      _ownerTestHiredMode = false;
      if (session.admissionStatus == 'aprovado' && !isDriverFullyApproved) {
        await unlockAllOnboardingForSimulation(persist: false);
      }
      final approved = isDriverFullyApproved;
      if (!approved && _driver.isOnline && _activeTrip == null) {
        _driver = _driver.copyWith(isOnline: false);
      }
      _stepperModalOpen = _activeTrip == null && !approved;
    }

    _initialStateHydrated = true;
    await _persistAll(force: true);
    _bindVoiceCallDependencies();
    if (_activeTrip != null) {
      _activateRecoveredTripServices(_activeTrip!);
    }
    notifyListeners();

    unawaited(syncCityNotifications());
    unawaited(_hydrateStateFromBackendAndRtdb());
    _startPrivateOffersAndPayoutsListeners();

    if (isFreshLogin) {
      await OmniSoundService.playSuccess();
      if (session.isOwner) {
        addAlert(
          'Acesso Dono wp-admin Liberado',
          'Painel administrativo ativo e motorista de teste já aprovado em modo ONLINE.',
          'success',
        );
      } else if (!isDriverFullyApproved) {
        addAlert(
          'Conta Conectada!',
          'Complete as etapas de admissão e documentação para ativar o modo ONLINE.',
          'info',
        );
      }
    }
  }

  Future<void> _revalidateSessionWithBackend() async {
    final current = _authSession;
    if (current == null || current.sessionToken.isEmpty) return;

    bool? fbVerified;
    if (!current.isOwner &&
        current.authProvider == 'credentials' &&
        !current.emailVerified) {
      final chk = await authService.checkEmailVerifiedNow();
      if (chk.attempted && chk.verified) {
        fbVerified = true;
      }
    }

    try {
      final fcm = notificationService?.fcmToken ?? '';
      final resp = await backend.executar(
        targetMethod: OmniBackendMethods.authSessionValidate,
        arguments: {
          'session_token': current.sessionToken,
          'device_id': _deviceId,
          'platform': authService.currentPlatform,
          if (fcm.isNotEmpty) 'fcm_token': fcm,
          if (resolvedDriverCity.isNotEmpty) 'cidade_atual': resolvedDriverCity,
          if (fbVerified == true) 'email_verified': true,
        },
      );
      final parsed = _parseBackendResult(resp);
      if (parsed.code == 'PHP_SERVER_UNREACHABLE') {
        return;
      }
      if (parsed.ok) {
        final refreshed = current.copyWith(
          email: (parsed.data['email'] ?? current.email).toString(),
          username: (parsed.data['username'] ?? current.username).toString(),
          role: parsed.data['is_owner'] == true ? 'owner' : 'driver',
          isOwner: parsed.data['is_owner'] == true,
          admissionStatus: parsed.data['is_owner'] == true
              ? 'aprovado'
              : (parsed.data['admission_status'] ?? current.admissionStatus)
                  .toString(),
          emailVerified: parsed.data['is_owner'] == true ||
              parsed.data['email_verified'] == true ||
              (fbVerified ?? current.emailVerified),
          expiresAtIso:
              (parsed.data['expires_at'] ?? current.expiresAtIso).toString(),
        );
        await _applyAuthenticatedSession(
          refreshed,
          serverDriver: parsed.data['driver'] is Map
              ? Map<String, dynamic>.from(parsed.data['driver'] as Map)
              : null,
          isFreshLogin: false,
        );
      } else if (parsed.code == 'AUTH_SESSION_INVALID') {
        await logoutAccount();
      }
    } catch (_) {}
  }

  /// Login com Usuário wp-admin (dono), E-mail ou CPF + Senha
  Future<bool> loginWithCredentials({
    required String identifier,
    required String password,
    String? cpf,
  }) async {
    final cleanId = identifier.trim();
    if (cleanId.isEmpty || password.isEmpty) {
      _authError = 'Informe seu usuário/e-mail e senha para entrar.';
      notifyListeners();
      return false;
    }

    final cleanCpfDigits = (cpf ?? '').replaceAll(RegExp(r'\D'), '');
    if (cleanCpfDigits.isNotEmpty && !isValidBrazilianCpf(cleanCpfDigits)) {
      _authError = 'CPF inválido pelo algoritmo Módulo 11 da Receita Federal.';
      notifyListeners();
      return false;
    }

    _authBusy = true;
    _authError = null;
    notifyListeners();

    try {
      if (_deviceId.isEmpty) {
        _deviceId = await authService.getOrCreateDeviceId();
      }
      final fcm = notificationService?.fcmToken ?? '';
      final resp = await backend.executar(
        targetMethod: OmniBackendMethods.authLogin,
        arguments: {
          'identifier': cleanId,
          'password': password,
          if (cleanCpfDigits.isNotEmpty) 'cpf': cleanCpfDigits,
          'device_id': _deviceId,
          'platform': authService.currentPlatform,
          if (fcm.isNotEmpty) 'fcm_token': fcm,
        },
      );

      final parsed = _parseBackendResult(resp);
      if (!parsed.ok) {
        _authError = parsed.code == 'PHP_SERVER_UNREACHABLE'
            ? 'Servidor PHP inacessível (${backend.configuredDomain}). Toque em "Servidor/IP" acima para configurar o IP ou domínio do Laragon.'
            : (parsed.message.isNotEmpty
                ? parsed.message
                : 'Não foi possível validar suas credenciais.');
        OmniSoundService.playAlert();
        notifyListeners();
        return false;
      }

      var session = _sessionFromServerPayload(
        parsed.data,
        fallbackProvider: 'credentials',
        fallbackEmail: cleanId.contains('@') ? cleanId : null,
        fallbackUsername: cleanId,
        fallbackCpf: cleanCpfDigits,
      );

      if (!session.isOwner &&
          session.authProvider == 'credentials' &&
          session.email.contains('@')) {
        final fbSync = await authService.syncCredentialsFirebaseStatus(
          email: session.email,
          password: password,
        );
        if (fbSync.attempted && fbSync.verified && !session.emailVerified) {
          session = session.copyWith(emailVerified: true);
          unawaited(backend.executar(
            targetMethod: OmniBackendMethods.authVerifyEmailStatus,
            arguments: {
              'session_token': session.sessionToken,
              'driver_id': session.driverId,
              'email': session.email,
              'firebase_uid': fbSync.firebaseUid,
              'email_verified': true,
            },
          ));
        }
      }

      await _applyAuthenticatedSession(
        session,
        serverDriver: parsed.data['driver'] is Map
            ? Map<String, dynamic>.from(parsed.data['driver'] as Map)
            : null,
        isFreshLogin: true,
      );
      return true;
    } finally {
      _authBusy = false;
      notifyListeners();
    }
  }

  /// Criação de Conta de Motorista com CPF obrigatório (Módulo 11) + Verificação de E-mail Gratuita (Firebase Auth)
  Future<bool> registerWithCredentials({
    required String fullName,
    required String email,
    required String cpf,
    required String phone,
    required String password,
  }) async {
    final cleanName = fullName.trim();
    final cleanEmail = email.trim().toLowerCase();
    final cpfDigits = cpf.replaceAll(RegExp(r'\D'), '');
    final cleanPhone = phone.trim();

    if (cleanName.length < 3) {
      _authError = 'Informe seu nome completo para criar a conta.';
      notifyListeners();
      return false;
    }
    if (!RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(cleanEmail)) {
      _authError = 'Informe um endereço de e-mail válido.';
      notifyListeners();
      return false;
    }
    if (!isValidBrazilianCpf(cpfDigits)) {
      _authError = 'CPF inválido pelo algoritmo Módulo 11 da Receita Federal.';
      notifyListeners();
      return false;
    }
    if (password.length < 6) {
      _authError = 'A senha deve conter no mínimo 6 caracteres.';
      notifyListeners();
      return false;
    }

    _authBusy = true;
    _authError = null;
    notifyListeners();

    try {
      if (_deviceId.isEmpty) {
        _deviceId = await authService.getOrCreateDeviceId();
      }
      final fcm = notificationService?.fcmToken ?? '';

      // Etapa zero-custo no Firebase Auth para disparo de verificação por e-mail
      final fbRes = await authService.registerFirebaseEmailVerification(
        email: cleanEmail,
        password: password,
        fullName: cleanName,
      );

      final resp = await backend.executar(
        targetMethod: OmniBackendMethods.authRegister,
        arguments: {
          'name': cleanName,
          'email': cleanEmail,
          'cpf': formatCpfInput(cpfDigits),
          'phone': cleanPhone,
          'password': password,
          'device_id': _deviceId,
          'platform': authService.currentPlatform,
          if (fcm.isNotEmpty) 'fcm_token': fcm,
          if (fbRes.firebaseUid.isNotEmpty) 'firebase_uid': fbRes.firebaseUid,
          'email_verified': fbRes.verified,
        },
      );

      final parsed = _parseBackendResult(resp);
      if (!parsed.ok) {
        _authError = parsed.code == 'PHP_SERVER_UNREACHABLE'
            ? 'Servidor PHP inacessível (${backend.configuredDomain}). Configure o IP ou domínio do Laragon no botão acima.'
            : (parsed.message.isNotEmpty
                ? parsed.message
                : 'Não foi possível criar sua conta.');
        OmniSoundService.playAlert();
        notifyListeners();
        return false;
      }

      final session = _sessionFromServerPayload(
        parsed.data,
        fallbackProvider: 'credentials',
        fallbackEmail: cleanEmail,
        fallbackUsername: cleanEmail.split('@').first,
        fallbackFullName: cleanName,
        fallbackCpf: formatCpfInput(cpfDigits),
      );

      await _applyAuthenticatedSession(
        session,
        serverDriver: parsed.data['driver'] is Map
            ? Map<String, dynamic>.from(parsed.data['driver'] as Map)
            : null,
        isFreshLogin: true,
      );

      if (fbRes.verificationEmailSent) {
        addAlert(
          'Verifique seu E-mail',
          'Enviamos um link gratuito de confirmação para $cleanEmail.',
          'info',
        );
      }
      return true;
    } finally {
      _authBusy = false;
      notifyListeners();
    }
  }

  /// Opção A: Entrar com Conta Google Nativa do Celular
  Future<bool> loginWithGoogleAccount({String? optionalCpf}) async {
    final cleanCpfDigits = (optionalCpf ?? '').replaceAll(RegExp(r'\D'), '');
    if (cleanCpfDigits.isNotEmpty && !isValidBrazilianCpf(cleanCpfDigits)) {
      _authError = 'CPF inválido pelo algoritmo Módulo 11 da Receita Federal.';
      notifyListeners();
      return false;
    }

    _authBusy = true;
    _authError = null;
    notifyListeners();

    try {
      if (_deviceId.isEmpty) {
        _deviceId = await authService.getOrCreateDeviceId();
      }
      final gRes = await authService.signInWithGoogleNative();
      if (!gRes.success || gRes.email.isEmpty) {
        _authError =
            gRes.error ?? 'Não foi possível continuar com a conta Google.';
        OmniSoundService.playAlert();
        notifyListeners();
        return false;
      }

      final fcm = notificationService?.fcmToken ?? '';
      final resp = await backend.executar(
        targetMethod: OmniBackendMethods.authGoogle,
        arguments: {
          'email': gRes.email,
          'name': gRes.name,
          'google_sub': gRes.googleSub,
          'id_token': gRes.idToken,
          'firebase_uid': gRes.firebaseUid,
          if (cleanCpfDigits.isNotEmpty) 'cpf': formatCpfInput(cleanCpfDigits),
          'device_id': _deviceId,
          'platform': authService.currentPlatform,
          if (fcm.isNotEmpty) 'fcm_token': fcm,
        },
      );

      final parsed = _parseBackendResult(resp);
      if (!parsed.ok) {
        _authError = parsed.code == 'PHP_SERVER_UNREACHABLE'
            ? 'Conta Google selecionada (${gRes.email}), mas o servidor PHP (${backend.configuredDomain}) está inacessível. Ajuste o IP/domínio acima e tente novamente.'
            : (parsed.message.isNotEmpty
                ? parsed.message
                : 'Erro ao validar conta Google no servidor.');
        OmniSoundService.playAlert();
        notifyListeners();
        return false;
      }

      final session = _sessionFromServerPayload(
        parsed.data,
        fallbackProvider: 'google',
        fallbackEmail: gRes.email,
        fallbackUsername: gRes.email.split('@').first,
        fallbackFullName: gRes.name,
        fallbackCpf: cleanCpfDigits.isNotEmpty ? formatCpfInput(cleanCpfDigits) : '',
      );

      await _applyAuthenticatedSession(
        session,
        serverDriver: parsed.data['driver'] is Map
            ? Map<String, dynamic>.from(parsed.data['driver'] as Map)
            : null,
        isFreshLogin: true,
      );
      return true;
    } finally {
      _authBusy = false;
      notifyListeners();
    }
  }

  Future<bool> resendVerificationEmail() async {
    final res = await authService.sendVerificationEmailNow();
    if (res.verified && _authSession != null && !_authSession!.emailVerified) {
      await _markCurrentEmailVerified(firebaseUid: res.firebaseUid);
      return true;
    }
    addAlert(
      res.verificationEmailSent ? 'E-mail Enviado ✓' : 'Verificação de E-mail',
      res.message ?? 'Verifique sua caixa de entrada e clique no link enviado.',
      res.verificationEmailSent ? 'success' : 'warning',
    );
    return res.verificationEmailSent;
  }

  Future<bool> checkEmailVerificationStatus() async {
    final res = await authService.checkEmailVerifiedNow();
    if (res.verified) {
      await _markCurrentEmailVerified(firebaseUid: res.firebaseUid);
      await OmniSoundService.playSuccess();
      addAlert(
        'E-mail Verificado ✓',
        'Sua conta de e-mail foi confirmada com sucesso!',
        'success',
      );
      return true;
    }
    addAlert(
      'Aguardando Confirmação',
      res.message ?? 'Abra o e-mail de confirmação e toque no link.',
      'warning',
    );
    return false;
  }

  Future<void> _markCurrentEmailVerified({String firebaseUid = ''}) async {
    if (_authSession == null) return;
    _authSession = _authSession!.copyWith(emailVerified: true);
    _driver = _driver.copyWith(emailVerified: true);
    await authService.saveSession(_authSession!);
    await _persistAll();
    notifyListeners();

    unawaited(backend.executar(
      targetMethod: OmniBackendMethods.authVerifyEmailStatus,
      arguments: {
        'session_token': _authSession!.sessionToken,
        'driver_id': _driver.id,
        'email': _driver.email ?? _authSession!.email,
        'firebase_uid': firebaseUid,
        'email_verified': true,
      },
    ));
  }

  /// Encerra sessão do motorista/dono preservando o IP/domínio configurado em SharedPreferences
  Future<void> logoutAccount() async {
    final token = _authSession?.sessionToken;
    if (token != null && token.isNotEmpty) {
      unawaited(backend.executar(
        targetMethod: OmniBackendMethods.authLogout,
        arguments: {'session_token': token},
      ));
    }

    _dispatchTimer?.cancel();
    _stopDispatchPolling();
    _stopTripRealtimeListeners();
    _stopLocationTelemetryHeartbeat();
    _privateOffersRtdbSub?.cancel();
    _payoutsRtdbSub?.cancel();
    _privateOffersPollTimer?.cancel();

    await authService.signOutAll();
    backend.clearAuthToken();

    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_driverStorageKey);
      await prefs.remove(_vehiclesStorageKey);
      await prefs.remove(_documentsStorageKey);
      await prefs.remove(_runtimeSnapshotStorageKey);
      await prefs.remove(_activeTripRecoveryKey);
    } catch (_) {}
    _terminalTripIds.clear();

    _authSession = null;
    _authError = null;
    _backendVerifiedOwner = false;
    _ownerMatchedBy = 'none';
    _ownerTestHiredMode = false;
    _stepperModalOpen = false;
    _biometricModalOpen = false;
    _safetyModalOpen = false;
    _chatOpen = false;
    _isSosActive = false;
    _unreadChatCount = 0;
    _incomingTrip = null;
    _queuedChainedTrip = null;
    _expiryAlertsEvaluatedThisSession = false;
    _incomingExpiresAtMs = null;
    _activeTrip = null;
    _routePolyline = [];
    _chatMessages = [];
    _activeTab = MainTab.map;
    _profileSubTab = ProfileSubTab.personal;
    _initDefaults();
    _bindVoiceCallDependencies();
    notifyListeners();
  }

  /// Consulta o backend PHP (`driver_verify_app_owner`) usando o token da sessão atual.
  Future<bool> verifyAppOwnerWithBackend() async {
    if (!isAuthenticated) {
      _backendVerifiedOwner = false;
      _ownerMatchedBy = 'none';
      notifyListeners();
      return false;
    }

    try {
      final res = await backend.executar(
        targetMethod: OmniBackendMethods.verifyAppOwner,
        arguments: {
          'driver_id': _driver.id,
          'session_token': _authSession?.sessionToken ?? '',
        },
      );
      final parsed = _parseBackendResult(res);
      if (parsed.ok) {
        final confirmed = parsed.data['is_owner'] == true &&
            parsed.data['owner_test_allowed'] == true;
        _backendVerifiedOwner = confirmed;
        _ownerMatchedBy =
            (parsed.data['matched_by'] ?? (confirmed ? 'wp_admin_token' : 'none'))
                .toString();

        _driver = _driver.copyWith(
          role: confirmed ? 'owner' : 'driver',
          isAppOwner: confirmed,
          admissionStatus: confirmed ? 'aprovado' : _driver.admissionStatus,
          emailVerified: confirmed ? true : _driver.emailVerified,
        );
        if (_authSession != null && _authSession!.isOwner != confirmed) {
          _authSession = _authSession!.copyWith(
            isOwner: confirmed,
            role: confirmed ? 'owner' : 'driver',
          );
          await authService.saveSession(_authSession!);
        }
        if (confirmed && !isDriverFullyApproved) {
          await unlockAllOnboardingForSimulation();
          _ownerTestHiredMode = true;
          _stepperModalOpen = false;
        }
        await _persistAll();
        notifyListeners();
        return confirmed;
      }
    } catch (_) {}

    return isAuthorizedAppOwner;
  }

  /// ---
  /// CALLBACK PRINCIPAL DO CHECKBOX DO DONO (TESTE CONTRATADO + APROVADO + ONLINE)
  /// ---
  Future<void> setOwnerSimulatedHiredDriver(bool enabled) async {
    if (_ownerTestBusy || !isAuthorizedAppOwner) return;

    _ownerTestBusy = true;
    notifyListeners();

    try {
      final ownerEmail = (_driver.email ?? _authSession?.email ?? '').trim();
      if (enabled) {
        await unlockAllOnboardingForSimulation();
        _stepperModalOpen = false;
        _ownerTestHiredMode = true;
        _driver = _driver.copyWith(
          isOnline: true,
          admissionStatus: 'aprovado',
        );

        await backend.executar(
          targetMethod: OmniBackendMethods.ownerSimulateHired,
          arguments: {
            'driver_id': _driver.id,
            'session_token': _authSession?.sessionToken ?? '',
            'email': ownerEmail,
            'enabled': true,
            'location': locationService.currentLocation.toJson(),
          },
        );

        await backend.executar(
          targetMethod: OmniBackendMethods.availabilityToggle,
          arguments: {
            'driver_id': _driver.id,
            'session_token': _authSession?.sessionToken ?? '',
            'is_online': true,
            'test_mode': true,
            'simulated_hired': true,
            'location': locationService.currentLocation.toJson(),
          },
        );

        await _persistAll();
        _startDispatchPolling();
        _startLocationTelemetryHeartbeat();
        await OmniSoundService.playSuccess();
        addAlert(
          'Modo Teste do Dono Ativo (100% Online)',
          'Motorista marcado como contratado, aprovado e ONLINE para receber chamadas do Passageiro.',
          'success',
        );
      } else {
        _stopDispatchPolling();
        if (_activeTrip == null) {
          _stopLocationTelemetryHeartbeat();
        }
        _ownerTestHiredMode = false;
        _driver = _driver.copyWith(isOnline: false);

        await backend.executar(
          targetMethod: OmniBackendMethods.ownerSimulateHired,
          arguments: {
            'driver_id': _driver.id,
            'session_token': _authSession?.sessionToken ?? '',
            'email': ownerEmail,
            'enabled': false,
            'location': locationService.currentLocation.toJson(),
          },
        );

        await backend.executar(
          targetMethod: OmniBackendMethods.availabilityToggle,
          arguments: {
            'driver_id': _driver.id,
            'session_token': _authSession?.sessionToken ?? '',
            'is_online': false,
            'test_mode': false,
            'location': locationService.currentLocation.toJson(),
          },
        );

        await _persistAll();
        addAlert(
          'Modo Teste do Dono Desativado',
          'Motorista colocado em modo offline para testes.',
          'info',
        );
      }
    } finally {
      _ownerTestBusy = false;
      notifyListeners();
    }
  }

  /// Ajustes administrativos de nível Clube OMNI, raio operacional e cidade (somente dono)
  Future<bool> adminUpdateOperationalControls({
    String? clubTier,
    num? maxRadiusKm,
    String? operationalCity,
  }) async {
    if (!isAuthorizedAppOwner) return false;
    final currPrefs = _driver.workPreferences ??
        const DriverWorkPreferences(
          acceptsPassengers: true,
          acceptsDeliveries: true,
          acceptsPrivateTrips: true,
          acceptsCash: true,
          acceptsPets: false,
          acceptsLargeLuggage: false,
          hasEar: false,
          maxRadiusKm: 15.0,
        );
    final nextPrefs = maxRadiusKm != null
        ? currPrefs.copyWith(
            maxRadiusKm: maxRadiusKm.toDouble().clamp(3.0, 80.0),
          )
        : currPrefs;
    final nextCity = operationalCity != null
        ? operationalCity.trim()
        : _driver.operationalCity;
    _driver = _driver.copyWith(
      clubTier: clubTier ?? _driver.clubTier,
      workPreferences: nextPrefs,
      operationalCity: nextCity,
    );
    await _persistAll();
    await syncCityNotifications();
    notifyListeners();
    return true;
  }

  /// Lança bônus promocional administrativo na carteira do motorista (somente dono)
  Future<bool> adminGrantPromoWalletBonus({
    required double amount,
    String description = 'Bônus Promocional Administrativo (Dono)',
  }) async {
    if (!isAuthorizedAppOwner || amount <= 0) return false;
    final cleanDesc = description.trim().isEmpty
        ? 'Bônus Promocional Administrativo (Dono)'
        : description.trim();
    _driver = _driver.copyWith(
      walletBalance: _driver.walletBalance + amount,
      todayEarnings: _driver.todayEarnings + amount,
    );
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    _transactions = [
      WalletTransaction(
        id: 'promo_$nowMs',
        title: cleanDesc,
        type: 'PROMO_BONUS',
        amount: amount,
        timestamp: TimeOfDayString.now(),
        status: 'COMPLETED',
        createdAtMs: nowMs,
        description: cleanDesc,
      ),
      ..._transactions,
    ];
    await _persistAll();
    await OmniSoundService.playSuccess();
    addAlert(
      'Bônus Creditado (+R\$ ${amount.toStringAsFixed(2)})',
      cleanDesc,
      'success',
    );
    notifyListeners();
    return true;
  }

  /// Redefine aprovação/status online para retestar o fluxo completo de onboarding (somente dono)
  Future<bool> adminResetOnboardingForAudit() async {
    if (!isAuthorizedAppOwner) return false;
    _stopDispatchPolling();
    _stopLocationTelemetryHeartbeat();
    _ownerTestHiredMode = false;
    _driver = _driver.copyWith(
      isOnline: false,
      isBiometricVerified: false,
      isFingerprintVerified: false,
      complianceRites: const ComplianceRites(
        acceptedTerms: false,
        acceptedPrivacyLgpd: false,
        acceptedZeroTolerance: false,
        completedSafetyBriefing: false,
        termsVersion: 'OMNI-BR-2025.2',
      ),
    );
    await _persistAll();
    addAlert(
      'Auditoria Reiniciada',
      'Status online e ritos redefinidos para testar o Gatekeeper do zero.',
      'warning',
    );
    notifyListeners();
    return true;
  }

  /// Força sincronização imediata com SQL/PHP + Firebase RTDB (somente dono)
  Future<void> adminForceSyncState() async {
    if (!isAuthorizedAppOwner) return;
    await _hydrateStateFromBackendAndRtdb();
    await refreshCampaigns();
    notifyListeners();
  }

  // =========================================================================
  // LISTENERS EM TEMPO REAL FIREBASE RTDB (DISPATCH, CHAT, STATUS, TELEMETRIA, OFERTAS)
  // =========================================================================

  String _formatTimeFromMs(int ms) {
    if (ms <= 0) return TimeOfDayString.now();
    final dt = DateTime.fromMillisecondsSinceEpoch(ms).toLocal();
    return '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
  }

  void _startConnectivityAndRecoveryWatchdog() {
    _attachRtdbConnectionListener();
    _offlineRecoveryWatchdogTimer?.cancel();
    _offlineRecoveryWatchdogTimer = Timer.periodic(
      const Duration(seconds: 10),
      (_) async {
        if (!isAuthenticated) return;
        if (backend.offlineQueueCount > 0) {
          final flushed = await backend.flushOfflineOutbox();
          if (flushed > 0) {
            await reconcileRuntimeStateOnResume();
          }
        }
      },
    );
  }

  void _attachRtdbConnectionListener() {
    _rtdbConnectionSub?.cancel();
    final connStream = firebaseService?.connectionStateStream();
    if (connStream == null) return;
    _rtdbConnectionSub = connStream.listen((event) {
      final connected = event.snapshot.value == true;
      if (connected && !_rtdbWasConnected) {
        _rtdbWasConnected = true;
        if (isAuthenticated) {
          unawaited(reconcileRuntimeStateOnResume());
        }
      } else {
        _rtdbWasConnected = connected;
      }
    });
  }

  Future<bool> syncAndRecoverTripsFromHistory() async {
    if (!isAuthenticated) return _activeTrip != null;
    await reconcileRuntimeStateOnResume();
    if (_activeTrip == null) {
      if (_recoverActiveTripFromHistoryIfAny() && _activeTrip != null) {
        _activateRecoveredTripServices(_activeTrip!);
        await _persistAll(force: true);
        notifyListeners();
      }
    }
    return _activeTrip != null && !_isTerminalTripStatus(_activeTrip!.status);
  }

  void resumeRecoveredActiveTrip() {
    final trip = _activeTrip;
    if (trip == null) {
      if (!_recoverActiveTripFromHistoryIfAny() || _activeTrip == null) {
        unawaited(syncAndRecoverTripsFromHistory());
        return;
      }
    }
    final active = _activeTrip;
    if (active == null) return;
    _activeTab = MainTab.map;
    _stepperModalOpen = false;
    _activateRecoveredTripServices(active);
    unawaited(_persistAll());
    notifyListeners();
  }

  Future<void> _hydrateStateFromBackendAndRtdb() async {
    try {
      await backend.flushOfflineOutbox();
      final resp = await backend.executar(
        targetMethod: OmniBackendMethods.syncState,
        arguments: {'driver_id': _driver.id},
      );
      final data = resp['data'];
      bool recoveredNow = false;
      if (resp['success'] == true && data is Map<String, dynamic>) {
        if (data['private_offers'] is Map) {
          _ingestRtdbPrivateOffers(data['private_offers'] as Map);
        }
        if (data['rtdb_payouts'] is Map) {
          _ingestRtdbPayouts(data['rtdb_payouts'] as Map);
        }
        if (data['recent_trips'] is List) {
          await _ingestServerRecentTrips(data['recent_trips'] as List);
        }
        if (data['dispatch_queue'] is Map &&
            _driver.isOnline &&
            isDriverFullyApproved &&
            _incomingTrip == null &&
            _activeTrip == null) {
          _handleDispatchQueueSnapshot(data['dispatch_queue'] as Map);
        }
        if (data['active_trip'] is Map && _activeTrip == null) {
          recoveredNow = await _recoverTripFromServerRow(
            Map<String, dynamic>.from(data['active_trip'] as Map),
          );
        }
      }

      // Fallback multi-fonte no RTDB + Histórico caso o servidor PHP ainda não tenha devolvido
      if (_activeTrip == null) {
        if (_recoverActiveTripFromHistoryIfAny()) {
          recoveredNow = true;
          if (_activeTrip != null) {
            _activateRecoveredTripServices(_activeTrip!);
          }
        } else {
          recoveredNow = await _recoverActiveTripFromRemoteFallback();
        }
      }

      if (recoveredNow && _activeTrip != null) {
        addAlert(
          'Corrida em Andamento Recuperada',
          '${_activeTrip!.passenger.name} • ${_activeTrip!.origin.shortName} → ${_activeTrip!.destination.shortName}',
          'success',
        );
      }

      if (_activeTrip != null) {
        final rawTrip = await backend
            .readFromFirebaseRtdb(OmniRtdbPaths.tripRoot(_activeTrip!.tripId));
        if (rawTrip is Map) {
          await _reconcileActiveTripWithRemoteMap(
            Map<String, dynamic>.from(rawTrip),
          );
        }
      }

      _bindVoiceCallDependencies();
      unawaited(voiceCallService.checkIncomingCallsNow());
      await _persistAll();
      notifyListeners();
    } catch (_) {}
  }

  Future<bool> _recoverTripFromServerRow(Map<String, dynamic> tripRow) async {
    final tid = (tripRow['trip_id'] ?? '').toString().trim();
    if (tid.isEmpty || _terminalTripIds.contains(tid)) return false;

    final rawStatus = (tripRow['status'] ?? '').toString().trim();
    if (!_isActiveTripStatusCode(rawStatus)) return false;

    Map<String, dynamic> decodedTrip = {};
    final rawJson = tripRow['trip_json'];
    if (rawJson is String && rawJson.trim().isNotEmpty) {
      try {
        final parsed = jsonDecode(rawJson);
        if (parsed is Map) {
          decodedTrip = Map<String, dynamic>.from(parsed);
        }
      } catch (_) {}
    } else if (rawJson is Map) {
      decodedTrip = Map<String, dynamic>.from(rawJson);
    }

    // Enriquece com Firebase RTDB /trips/{tripId} caso trip_json do SQL tenha sido resumido
    Map<String, dynamic> rtdbTrip = {};
    try {
      final rawRtdb =
          await backend.readFromFirebaseRtdb(OmniRtdbPaths.tripRoot(tid));
      if (rawRtdb is Map) {
        rtdbTrip = Map<String, dynamic>.from(rawRtdb);
      }
    } catch (_) {}

    final mergedPayload = <String, dynamic>{
      ...rtdbTrip,
      ...decodedTrip,
      'trip_id': tid,
      if (tripRow['fare_amount'] != null &&
          (decodedTrip['fare_total'] == null &&
              decodedTrip['estimated_fare'] == null))
        'fare_total': tripRow['fare_amount'],
      if (tripRow['expected_otp'] != null &&
          (decodedTrip['otp_pin'] == null && decodedTrip['otp_code'] == null))
        'otp_pin': tripRow['expected_otp'],
    };

    _activateIncomingTripFromPayload(
      tid,
      mergedPayload,
      asActiveStatus: rawStatus,
    );
    return _activeTrip?.tripId == tid;
  }

  Future<bool> _recoverActiveTripFromRemoteFallback() async {
    if (_driver.id.isEmpty || _driver.id == 'usr_drv_local') return false;
    try {
      // 1. Tenta nó /drivers_online/{driver_id} (contém active_trip_id e active_trip_snapshot)
      final onlineNode = await backend.readFromFirebaseRtdb(
        OmniRtdbPaths.driverOnline(_driver.id),
      );
      if (onlineNode is Map) {
        final tid = (onlineNode['active_trip_id'] ?? '').toString().trim();
        final snap = onlineNode['active_trip_snapshot'] is Map
            ? Map<String, dynamic>.from(
                onlineNode['active_trip_snapshot'] as Map)
            : <String, dynamic>{};
        if (tid.isNotEmpty && !_terminalTripIds.contains(tid)) {
          final rtdbTrip =
              await backend.readFromFirebaseRtdb(OmniRtdbPaths.tripRoot(tid));
          final merged = <String, dynamic>{
            ...snap,
            if (rtdbTrip is Map) ...Map<String, dynamic>.from(rtdbTrip),
            'trip_id': tid,
          };
          final st = (merged['status'] ?? '').toString();
          if (_isActiveTripStatusCode(st)) {
            _activateIncomingTripFromPayload(tid, merged, asActiveStatus: st);
            if (_activeTrip != null) return true;
          }
        }
      }

      // 2. Consulta /trips filtrada pelo driver_id (caso active_trip_id não esteja no drivers_online)
      final rawTrips = await backend.queryFirebaseRtdbByChild(
        OmniRtdbConfig.nodeTrips,
        'driver_id',
        _driver.id,
      );
      if (rawTrips is Map) {
        Map<String, dynamic>? newestPayload;
        String newestTripId = '';
        String newestStatus = '';
        int newestTs = -1;
        rawTrips.forEach((key, val) {
          if (val is! Map) return;
          final map = Map<String, dynamic>.from(val);
          final tid = (map['trip_id'] ?? key).toString().trim();
          if (tid.isEmpty || _terminalTripIds.contains(tid)) return;
          final st = (map['status'] ?? '').toString();
          if (!_isActiveTripStatusCode(st)) return;
          final ts = (map['updated_at'] as num?)?.toInt() ??
              (map['accepted_at_ms'] as num?)?.toInt() ??
              0;
          if (ts >= newestTs) {
            newestTs = ts;
            newestTripId = tid;
            newestStatus = st;
            newestPayload = map;
          }
        });
        if (newestPayload != null && newestTripId.isNotEmpty) {
          _activateIncomingTripFromPayload(
            newestTripId,
            newestPayload!,
            asActiveStatus: newestStatus,
          );
          if (_activeTrip != null) return true;
        }
      }
    } catch (_) {}
    return false;
  }

  Future<void> _ingestServerRecentTrips(List rawRows) async {
    final existingIds = _tripHistory.map((r) => r.tripId).toSet();
    final List<CompletedTripRecord> extraHistory = [];

    for (final raw in rawRows) {
      if (raw is! Map) continue;
      final row = Map<String, dynamic>.from(raw);
      final tid = (row['trip_id'] ?? '').toString().trim();
      if (tid.isEmpty) continue;
      final st = (row['status'] ?? '').toString().trim().toUpperCase();

      // Se houver corrida em andamento retornada na listagem de histórico, recupera imediatamente!
      if (_isActiveTripStatusCode(st) && !_terminalTripIds.contains(tid)) {
        if (_activeTrip == null) {
          await _recoverTripFromServerRow(row);
        }
        continue;
      }

      if (existingIds.contains(tid)) continue;
      if (st != 'COMPLETED' && !st.startsWith('CANCELLED')) continue;

      Map<String, dynamic> tripJson = {};
      final rawJson = row['trip_json'];
      if (rawJson is String && rawJson.trim().isNotEmpty) {
        try {
          final parsed = jsonDecode(rawJson);
          if (parsed is Map) tripJson = Map<String, dynamic>.from(parsed);
        } catch (_) {}
      } else if (rawJson is Map) {
        tripJson = Map<String, dynamic>.from(rawJson);
      }

      final originMap = tripJson['origin'] is Map
          ? Map<String, dynamic>.from(tripJson['origin'] as Map)
          : const <String, dynamic>{};
      final destMap = tripJson['destination'] is Map
          ? Map<String, dynamic>.from(tripJson['destination'] as Map)
          : const <String, dynamic>{};
      final pasMap = tripJson['passenger'] is Map
          ? Map<String, dynamic>.from(tripJson['passenger'] as Map)
          : const <String, dynamic>{};

      double? parseDouble(dynamic v) {
        if (v == null) return null;
        if (v is num) return v.toDouble();
        return double.tryParse(v.toString().trim().replaceAll(',', '.'));
      }

      int? parseInt(dynamic v) {
        if (v == null) return null;
        if (v is int) return v;
        if (v is num) return v.toInt();
        return int.tryParse(v.toString().trim());
      }

      final fare = parseDouble(row['fare_amount']) ??
          parseDouble(tripJson['fare_total']) ??
          parseDouble(tripJson['estimated_fare']) ??
          0.0;
      final net = parseDouble(tripJson['settled_driver_net_earnings']) ??
          parseDouble(tripJson['driver_net_earnings']) ??
          double.parse((fare * 0.85).toStringAsFixed(2));
      final updatedIso = (row['updated_at'] ?? row['created_at'] ?? '').toString();
      final tsMs = DateTime.tryParse(updatedIso)?.millisecondsSinceEpoch ??
          parseInt(tripJson['finished_at_ms']) ??
          parseInt(tripJson['updated_at']) ??
          0;

      extraHistory.add(CompletedTripRecord(
        tripId: tid,
        type: ((tripJson['type'] ?? tripJson['trip_type'] ?? 'PASSENGER')
                    .toString()
                    .toUpperCase() ==
                'DELIVERY')
            ? 'DELIVERY'
            : 'RIDE',
        status: st.startsWith('CANCELLED') ? 'CANCELLED' : 'COMPLETED',
        passengerName: (pasMap['name'] ??
                tripJson['passenger_name'] ??
                'Passageiro OMNI')
            .toString(),
        originAddress:
            (originMap['address'] ?? tripJson['origin_address'] ?? '').toString(),
        destinationAddress:
            (destMap['address'] ?? tripJson['dest_address'] ?? '').toString(),
        distanceKm: parseDouble(tripJson['distance_km']) ?? 0.0,
        estimatedMinutes: parseInt(tripJson['estimated_minutes']) ?? 0,
        paymentMethodCode:
            (tripJson['payment_method'] ?? 'PIX').toString().toUpperCase(),
        fareTotal: fare,
        platformFee: (fare - net).clamp(0.0, fare),
        netEarnings: st.startsWith('CANCELLED') ? 0.0 : net,
        cancelReason: (row['cancel_reason'] ?? tripJson['cancel_reason'])
            ?.toString(),
        finishedAtMs: tsMs,
      ));
    }

    if (extraHistory.isNotEmpty) {
      _tripHistory = [..._tripHistory, ...extraHistory]
        ..sort((a, b) => b.finishedAtMs.compareTo(a.finishedAtMs));
    }
  }

  void _startDispatchPolling() {
    _dispatchPollTimer?.cancel();
    _dispatchRtdbSub?.cancel();

    final queuePath = OmniRtdbPaths.driverDispatchQueue(_driver.id);
    firebaseService?.setKeepSynced(queuePath, true);
    final sdkStream = firebaseService?.valueStream(queuePath);
    if (sdkStream != null) {
      _dispatchRtdbSub = sdkStream.listen((event) {
        final raw = event.snapshot.value;
        if (raw is Map) {
          _handleDispatchQueueSnapshot(raw);
        }
      });
    }

    unawaited(_pollPassengerDispatchQueue());
    _dispatchPollTimer = Timer.periodic(
      Duration(seconds: sdkStream != null ? 12 : 3),
      (_) => _pollPassengerDispatchQueue(),
    );
  }

  void _stopDispatchPolling() {
    _dispatchPollTimer?.cancel();
    _dispatchPollTimer = null;
    _dispatchRtdbSub?.cancel();
    _dispatchRtdbSub = null;
  }

  bool get _canStageChainedDispatch =>
      _driver.isOnline &&
      isDriverFullyApproved &&
      _activeTrip?.status == TripStatus.tripInProgress &&
      (_driver.workPreferences?.autoAcceptChainedTrips ?? true) &&
      _queuedChainedTrip == null &&
      _incomingTrip == null;

  Future<void> _pollPassengerDispatchQueue() async {
    final canDispatchIdle = _incomingTrip == null && _activeTrip == null;
    if (_isPollingDispatch ||
        !_driver.isOnline ||
        !isDriverFullyApproved ||
        (!canDispatchIdle && !_canStageChainedDispatch)) {
      return;
    }
    _isPollingDispatch = true;
    try {
      final raw = await backend.readFromFirebaseRtdb(
        OmniRtdbPaths.driverDispatchQueue(_driver.id),
      );
      if (raw is Map && raw.isNotEmpty) {
        _handleDispatchQueueSnapshot(raw);
      }
    } catch (_) {
      // Silencioso para não interromper operação offline
    } finally {
      _isPollingDispatch = false;
    }
  }

  void _handleDispatchQueueSnapshot(Map raw) {
    final canDispatchIdle = _incomingTrip == null && _activeTrip == null;
    if (!_driver.isOnline ||
        !isDriverFullyApproved ||
        (!canDispatchIdle && !_canStageChainedDispatch)) {
      return;
    }
    for (final entry in raw.entries) {
      final keyStr = entry.key.toString();
      if (_dismissedDispatchIds.contains(keyStr)) continue;
      if (_activeTrip?.tripId == keyStr || _queuedChainedTrip?.tripId == keyStr) {
        continue;
      }
      if (entry.value is Map) {
        final val = Map<String, dynamic>.from(entry.value as Map);
        final status = (val['status'] ?? 'DISPATCHING').toString().toUpperCase();
        if (status == 'DISPATCHING' ||
            status == 'SEARCHING' ||
            status == 'SEARCHING_DRIVER') {
          _activateIncomingTripFromPayload(keyStr, val);
          break;
        }
      }
    }
  }

  void _activateIncomingTripFromPayload(
    String tripKey,
    Map<String, dynamic> data, {
    String? asActiveStatus,
  }) {
    final tripId = (data['trip_id'] ?? tripKey).toString();
    if (_dismissedDispatchIds.contains(tripId) && asActiveStatus == null) return;

    // Verifica expiração do dispatch conforme expires_at (§3.2)
    int countdownSeconds = 15;
    final rawExpires = data['expires_at'];
    if (rawExpires != null && asActiveStatus == null) {
      int? expiresMs;
      if (rawExpires is num) {
        expiresMs = rawExpires.toInt();
      } else if (rawExpires is String) {
        expiresMs = int.tryParse(rawExpires) ??
            DateTime.tryParse(rawExpires)?.millisecondsSinceEpoch;
      }
      if (expiresMs != null && expiresMs > 0) {
        final remaining =
            ((expiresMs - DateTime.now().millisecondsSinceEpoch) / 1000).ceil();
        if (remaining <= 0) {
          _dismissedDispatchIds.add(tripId);
          unawaited(backend.deleteFromFirebaseRtdb(
            OmniRtdbPaths.driverDispatchOffer(_driver.id, tripId),
          ));
          return;
        }
        countdownSeconds = remaining.clamp(5, 30);
      }
    }

    final rawType = (data['trip_type'] ?? data['type'] ?? data['trip_kind'] ?? 'PASSENGER')
        .toString()
        .toUpperCase();

    final originMap = data['origin'] is Map
        ? Map<String, dynamic>.from(data['origin'] as Map)
        : const <String, dynamic>{};
    final destMap = data['destination'] is Map
        ? Map<String, dynamic>.from(data['destination'] as Map)
        : const <String, dynamic>{};
    final pasMap = data['passenger'] is Map
        ? Map<String, dynamic>.from(data['passenger'] as Map)
        : const <String, dynamic>{};

    final originLat = (originMap['lat'] as num?)?.toDouble() ??
        (data['origin_lat'] as num?)?.toDouble() ??
        locationService.currentLocation.latitude;
    final originLng = (originMap['lng'] as num?)?.toDouble() ??
        (data['origin_lng'] as num?)?.toDouble() ??
        locationService.currentLocation.longitude;
    final destLat = (destMap['lat'] as num?)?.toDouble() ??
        (data['dest_lat'] as num?)?.toDouble() ??
        originLat;
    final destLng = (destMap['lng'] as num?)?.toDouble() ??
        (data['dest_lng'] as num?)?.toDouble() ??
        originLng;

    final originAddr = (originMap['address'] ??
            originMap['address_line'] ??
            data['origin_address'] ??
            'Origem confirmada pelo Passageiro')
        .toString();
    final destAddr = (destMap['address'] ??
            destMap['address_line'] ??
            data['dest_address'] ??
            'Destino informado pelo Passageiro')
        .toString();

    final distanceKm = (data['distance_km'] as num?)?.toDouble() ??
        (data['estimated_distance_km'] as num?)?.toDouble() ??
        0.0;
    final estimatedMin = (data['eta_minutes'] as num?)?.round() ??
        (data['estimated_minutes'] as num?)?.round() ??
        (data['estimated_duration_minutes'] as num?)?.round() ??
        0;
    final fareTotal = (data['estimated_fare'] as num?)?.toDouble() ??
        (data['passenger_fare_brl'] as num?)?.toDouble() ??
        (data['fare_total'] as num?)?.toDouble() ??
        0.0;
    final netEarnings = (data['driver_net_earnings'] as num?)?.toDouble() ??
        (data['driver_earnings_brl'] as num?)?.toDouble() ??
        double.parse((fareTotal * 0.85).toStringAsFixed(2));

    final rawPay = (data['payment_method'] ?? data['paymentMethod'] ?? 'PIX')
        .toString()
        .trim()
        .toUpperCase();
    final PaymentMethod parsedPay;
    if (rawPay == 'CASH' || rawPay == 'DINHEIRO' || rawPay == 'ESPECIE') {
      parsedPay = PaymentMethod.cash;
    } else if (rawPay == 'CREDIT_CARD' || rawPay == 'CARD' || rawPay == 'CARTAO') {
      parsedPay = PaymentMethod.creditCard;
    } else if (rawPay == 'WALLET' || rawPay == 'CARTEIRA') {
      parsedPay = PaymentMethod.wallet;
    } else {
      parsedPay = PaymentMethod.pix;
    }

    DeliveryDetails? parsedDelivery;
    if (data['delivery_details'] is Map) {
      parsedDelivery = DeliveryDetails.fromJson(
        Map<String, dynamic>.from(data['delivery_details'] as Map),
      );
    } else if (rawType == 'DELIVERY') {
      final pkg = (data['package_type'] ?? 'Encomenda Flash').toString();
      final rec = (data['recipient_name'] ?? 'Destinatário').toString();
      parsedDelivery = DeliveryDetails(
        packageType: pkg,
        weightKg: (data['weight_kg'] as num?)?.toDouble() ?? 1.0,
        recipientName: rec,
        instructions: (data['instructions'] ?? data['notes'] ?? '').toString(),
        requiresSignature: data['requires_signature'] == true,
      );
    }

    final rawStops = (data['waypoints'] ?? data['stops']) as List? ?? const [];
    final parsedWaypoints = <TripWaypoint>[];
    for (int i = 0; i < rawStops.length; i++) {
      final item = rawStops[i];
      if (item is Map) {
        parsedWaypoints.add(
          TripWaypoint.fromJson(Map<String, dynamic>.from(item), index: i),
        );
      }
    }

    final originCoords = OmniCoordinate(latitude: originLat, longitude: originLng);
    final computedPickupKm = (data['pickup_distance_km'] as num?)?.toDouble() ??
        OmniLocationService.distanceKmBetween(
          locationService.currentLocation,
          originCoords,
        );
    final computedPickupMin = (data['pickup_minutes'] as num?)?.round() ??
        OmniLocationService.estimateUrbanMinutes(computedPickupKm);

    final tripObj = OmniTrip(
      tripId: tripId,
      status: TripStatus.dispatching,
      type: rawType,
      category: rawType == 'DELIVERY'
          ? VehicleCategory.omniFlashDelivery
          : activeVehicle.category,
      passenger: OmniPassenger(
        id: (pasMap['passenger_id'] ?? data['passenger_id'] ?? 'pas_rtdb')
            .toString(),
        name: (pasMap['name'] ?? data['passenger_name'] ?? 'Passageiro OMNI')
            .toString(),
        rating: (pasMap['rating'] as num?)?.toDouble() ??
            (data['passenger_rating'] as num?)?.toDouble() ??
            5.0,
        totalTrips: (pasMap['trips_count'] as num?)?.round() ??
            (data['passenger_total_trips'] as num?)?.round() ??
            0,
        avatarUrl: (pasMap['photo_url'] ??
                data['passenger_avatar'] ??
                '')
            .toString(),
        phoneMasked: (pasMap['phone_masked'] ??
                data['passenger_phone_masked'] ??
                'Telefone protegido')
            .toString(),
      ),
      origin: OmniPlace(
        address: originAddr,
        shortName: (data['origin_short'] ?? originAddr.split(',').first).toString(),
        coords: originCoords,
      ),
      destination: OmniPlace(
        address: destAddr,
        shortName: (data['dest_short'] ?? destAddr.split(',').first).toString(),
        coords: OmniCoordinate(latitude: destLat, longitude: destLng),
      ),
      distanceKm: distanceKm,
      estimatedMinutes: estimatedMin,
      fareTotal: fareTotal,
      driverNetEarnings: netEarnings,
      platformFee: (fareTotal - netEarnings).clamp(0.0, fareTotal),
      paymentMethod: parsedPay,
      otpPin: (data['otp_code'] ?? data['otp_pin'] ?? '').toString(),
      surgeMultiplier: (data['surge_multiplier'] as num?)?.toDouble() ?? 1.0,
      createdAt:
          (data['created_at'] ?? DateTime.now().toIso8601String()).toString(),
      deliveryDetails: parsedDelivery,
      scheduledTime: data['scheduled_time']?.toString(),
      notes: data['notes']?.toString(),
      pickupDistanceKm: computedPickupKm,
      pickupEstimatedMinutes: computedPickupMin,
      arrivedAtMs: (data['arrived_at_ms'] as num?)?.toInt(),
      waypoints: parsedWaypoints,
      tollFee: (data['toll_fee'] as num?)?.toDouble() ?? 0.0,
    );

    if (asActiveStatus != null) {
      if (_terminalTripIds.contains(tripId)) return;
      final mappedStatus = _mapServerTripStatus(asActiveStatus);
      if (_isTerminalTripStatus(mappedStatus)) return;
      _activeTrip = tripObj.copyWith(
        status: mappedStatus,
        arrivedAtMs: mappedStatus == TripStatus.driverArrived
            ? (tripObj.arrivedAtMs ?? DateTime.now().millisecondsSinceEpoch)
            : tripObj.arrivedAtMs,
      );
      _incomingTrip = null;
      _incomingExpiresAtMs = null;
      _stepperModalOpen = false;
      _activeTab = MainTab.map;
      if (!_driver.isOnline) {
        _driver = _driver.copyWith(isOnline: true);
      }
      _recalculateRouteForActiveTrip();
      _startTripRealtimeListeners(tripId);
      _startLocationTelemetryHeartbeat();
      _bindVoiceCallDependencies();
      unawaited(_loadChatHistoryFromBackend(tripId));
      unawaited(_writeActiveTripRecoveryOnly());
      unawaited(_persistAll(force: true));
      notifyListeners();
      return;
    }

    if (asActiveStatus == null && _activeTrip != null) {
      if (_canStageChainedDispatch && tripObj.tripId != _activeTrip!.tripId) {
        _queuedChainedTrip = tripObj.copyWith(status: TripStatus.dispatching);
        unawaited(_persistAll());
        OmniSoundService.playDispatchPing();
        addAlert(
          'Nova Corrida na Fila!',
          '${tripObj.passenger.name} • R\$ ${tripObj.driverNetEarnings.toStringAsFixed(2)} disponível para encadear.',
          'info',
        );
        notifyListeners();
      }
      return;
    }

    _incomingTrip = tripObj;
    _dispatchCountdown = countdownSeconds;
    _incomingExpiresAtMs =
        DateTime.now().millisecondsSinceEpoch + (countdownSeconds * 1000);
    _dispatchTimer?.cancel();
    unawaited(_persistAll());
    OmniSoundService.playDispatchPing();
    if (driverVoiceSynthesisEnabled) {
      unawaited(speakIncomingTripSummary(tripObj, forcePreview: false));
    }
    _dispatchTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (_dispatchCountdown <= 1) {
        timer.cancel();
        declineIncomingTrip();
      } else {
        _dispatchCountdown--;
        notifyListeners();
      }
    });
    notifyListeners();
  }

  TripStatus _mapServerTripStatus(String rawStatus) {
    switch (rawStatus.toUpperCase()) {
      case 'ACCEPTED':
      case 'DRIVER_EN_ROUTE':
        return TripStatus.driverEnRoute;
      case 'DRIVER_ARRIVED':
        return TripStatus.driverArrived;
      case 'BOARDING_CONFIRMED':
        return TripStatus.boardingConfirmed;
      case 'IN_PROGRESS':
      case 'TRIP_IN_PROGRESS':
        return TripStatus.tripInProgress;
      case 'COMPLETED':
        return TripStatus.completed;
      case 'CANCELLED':
      case 'CANCELLED_BY_PASSENGER':
      case 'CANCELLED_BY_DRIVER':
        return TripStatus.cancelled;
      default:
        return TripStatus.driverEnRoute;
    }
  }

  Future<void> _loadChatHistoryFromBackend(String tripId) async {
    final resp = await backend.executar(
      targetMethod: OmniBackendMethods.tripChatHistory,
      arguments: {
        'trip_id': tripId,
        if (_chatOpen) 'mark_read_for_role': 'driver',
      },
    );
    final data = resp['data'];
    if (resp['success'] == true &&
        data is Map<String, dynamic> &&
        data['messages'] is List) {
      final Map<String, dynamic> asMap = {};
      for (final item in data['messages'] as List) {
        if (item is Map) {
          final mid = (item['message_id'] ?? '').toString();
          if (mid.isNotEmpty) {
            asMap[mid] = item;
          }
        }
      }
      _ingestRtdbChatSnapshot(asMap, tripId);
    }
  }

  void _startTripRealtimeListeners(String tripId) {
    _stopTripRealtimeListeners();
    _bindVoiceCallDependencies();

    final chatPath = OmniRtdbPaths.tripChat(tripId);
    final rootPath = OmniRtdbPaths.tripRoot(tripId);
    firebaseService?.setKeepSynced(chatPath, true);
    firebaseService?.setKeepSynced(rootPath, true);

    final chatStream = firebaseService?.valueStream(chatPath);
    if (chatStream != null) {
      _chatRtdbSub = chatStream.listen((event) {
        final val = event.snapshot.value;
        if (val is Map) {
          _ingestRtdbChatSnapshot(val, tripId);
        }
      });
    }

    final rootStream = firebaseService?.valueStream(rootPath);
    if (rootStream != null) {
      _tripStatusRtdbSub = rootStream.listen((event) {
        final val = event.snapshot.value;
        if (val is Map) {
          _applyRemoteTripRootUpdates(Map<String, dynamic>.from(val));
        } else if (val != null) {
          _handleRemoteTripStatusChange(val.toString());
        }
      });
    }

    _chatPollTimer = Timer.periodic(
      Duration(seconds: chatStream != null ? 12 : 2),
      (_) async {
        if (_isPollingChat || _activeTrip == null) return;
        _isPollingChat = true;
        try {
          final raw = await backend.readFromFirebaseRtdb(
            OmniRtdbPaths.tripChat(_activeTrip!.tripId),
          );
          if (raw is Map) {
            _ingestRtdbChatSnapshot(raw, _activeTrip!.tripId);
          }
        } catch (_) {
        } finally {
          _isPollingChat = false;
        }
      },
    );

    _tripStatusPollTimer = Timer.periodic(
      Duration(seconds: rootStream != null ? 12 : 3),
      (_) async {
        if (_isPollingTripStatus || _activeTrip == null) return;
        _isPollingTripStatus = true;
        try {
          final rawTrip = await backend.readFromFirebaseRtdb(
            OmniRtdbPaths.tripRoot(_activeTrip!.tripId),
          );
          if (rawTrip is Map) {
            _applyRemoteTripRootUpdates(Map<String, dynamic>.from(rawTrip));
          }
        } catch (_) {
        } finally {
          _isPollingTripStatus = false;
        }
      },
    );
  }

  void _applyRemoteTripRootUpdates(Map<String, dynamic> rawTrip) {
    final trip = _activeTrip;
    if (trip == null) return;

    final rawStatus = rawTrip['status']?.toString();
    if (rawStatus != null && rawStatus.trim().isNotEmpty) {
      _handleRemoteTripStatusChange(
        rawStatus,
        cancelledBy: rawTrip[OmniRtdbFields.cancelledBy]?.toString(),
      );
      if (_activeTrip == null || _activeTrip!.status == TripStatus.completed) {
        return;
      }
    }

    var current = _activeTrip!;
    var routeChanged = false;

    // 1. Verifica alteração de destino pelo passageiro em tempo real
    final destMap = rawTrip['destination'] is Map
        ? Map<String, dynamic>.from(rawTrip['destination'] as Map)
        : null;
    final newDestAddr = (destMap?['address'] ??
            destMap?['address_line'] ??
            rawTrip['dest_address'] ??
            '')
        .toString()
        .trim();
    final newDestLat = (destMap?['lat'] as num?)?.toDouble() ??
        (destMap?['latitude'] as num?)?.toDouble() ??
        (rawTrip['dest_lat'] as num?)?.toDouble();
    final newDestLng = (destMap?['lng'] as num?)?.toDouble() ??
        (destMap?['longitude'] as num?)?.toDouble() ??
        (rawTrip['dest_lng'] as num?)?.toDouble();

    if (newDestAddr.isNotEmpty &&
        newDestLat != null &&
        newDestLng != null) {
      final candidateCoord = OmniCoordinate(
        latitude: newDestLat,
        longitude: newDestLng,
      );
      final movedKm = OmniLocationService.distanceKmBetween(
        current.destination.coords,
        candidateCoord,
      );
      if (newDestAddr != current.destination.address || movedKm > 0.05) {
        final nextPlace = OmniPlace(
          address: newDestAddr,
          shortName:
              (destMap?['short_name'] ?? newDestAddr.split(',').first).toString(),
          coords: candidateCoord,
        );
        final updatedDistKm = OmniLocationService.distanceKmBetween(
          current.origin.coords,
          candidateCoord,
        );
        current = current.copyWith(
          destination: nextPlace,
          distanceKm: updatedDistKm > 0.1 ? updatedDistKm : current.distanceKm,
          estimatedMinutes: updatedDistKm > 0.1
              ? OmniLocationService.estimateUrbanMinutes(updatedDistKm)
              : current.estimatedMinutes,
          destinationUpdatedRemotely: true,
        );
        routeChanged = true;
      }
    }

    // 2. Verifica adição ou atualização de paradas intermediárias (waypoints / stops) incluindo edição de mesmo tamanho
    final rawStops = (rawTrip['waypoints'] ?? rawTrip['stops']) as List?;
    if (rawStops != null) {
      final remoteWps = <TripWaypoint>[];
      for (int i = 0; i < rawStops.length; i++) {
        if (rawStops[i] is Map) {
          remoteWps.add(
            TripWaypoint.fromJson(
              Map<String, dynamic>.from(rawStops[i] as Map),
              index: i,
            ),
          );
        }
      }
      bool waypointsChanged = remoteWps.length != current.waypoints.length;
      if (!waypointsChanged) {
        for (int i = 0; i < remoteWps.length; i++) {
          final a = remoteWps[i];
          final b = current.waypoints[i];
          if (a.place.address != b.place.address ||
              (a.place.coords.latitude - b.place.coords.latitude).abs() > 0.0001 ||
              (a.place.coords.longitude - b.place.coords.longitude).abs() > 0.0001) {
            waypointsChanged = true;
            break;
          }
        }
      }
      if (waypointsChanged) {
        final completedIds =
            current.waypoints.where((w) => w.completed).map((w) => w.id).toSet();
        final mergedWps = remoteWps
            .map((w) => completedIds.contains(w.id)
                ? w.copyWith(completed: true)
                : w)
            .toList();
        current = current.copyWith(waypoints: mergedWps);
        routeChanged = true;
      }
    }

    if (routeChanged) {
      _activeTrip = current;
      _recalculateRouteForActiveTrip();
      unawaited(_persistAll());
      OmniSoundService.playAlert();
      addAlert(
        'Rota Atualizada pelo Passageiro',
        current.pendingStops.isNotEmpty
            ? 'Destino / parada atualizada (${current.pendingStops.length} parada pendente).'
            : 'Novo destino: ${current.destination.shortName}',
        'info',
      );
      notifyListeners();
    }
  }

  void _stopTripRealtimeListeners() {
    _chatRtdbSub?.cancel();
    _chatRtdbSub = null;
    _tripStatusRtdbSub?.cancel();
    _tripStatusRtdbSub = null;
    _chatPollTimer?.cancel();
    _chatPollTimer = null;
    _tripStatusPollTimer?.cancel();
    _tripStatusPollTimer = null;
  }

  void _handleRemoteTripStatusChange(String rawStatus, {String? cancelledBy}) {
    final trip = _activeTrip;
    if (trip == null) return;
    final up = rawStatus.toUpperCase();
    final cb = (cancelledBy ?? '').trim().toLowerCase();
    if ((up == 'CANCELLED' ||
            up == 'CANCELLED_BY_PASSENGER' ||
            up == 'CANCELLED_BY_DRIVER') &&
        trip.status != TripStatus.completed) {
      _terminalTripIds.add(trip.tripId);
      _stopTripRealtimeListeners();
      if (!_driver.isOnline) {
        _stopLocationTelemetryHeartbeat();
      }
      _activeTrip = null;
      _routePolyline = [];
      _chatMessages = [];
      _unreadChatCount = 0;
      _chatOpen = false;
      _isSosActive = false;
      unawaited(_writeActiveTripRecoveryOnly());
      unawaited(_syncDriverOnlineBridgeRtdb());
      unawaited(_persistAll());
      OmniSoundService.playAlert();
      final String cancelTitle;
      final String cancelBody;
      if (cb == 'admin') {
        cancelTitle = 'Corrida Encerrada pela Central';
        cancelBody = 'A administração encerrou esta corrida em andamento.';
      } else if (cb == 'driver' ||
          cb == 'motorista' ||
          up == 'CANCELLED_BY_DRIVER') {
        cancelTitle = 'Corrida Cancelada';
        cancelBody = 'O cancelamento desta corrida foi confirmado.';
      } else {
        cancelTitle = 'Corrida Cancelada pelo Passageiro';
        cancelBody = 'O passageiro encerrou a solicitação em andamento.';
      }
      addAlert(cancelTitle, cancelBody, 'warning');
      notifyListeners();
    } else if (up == 'COMPLETED' && trip.status != TripStatus.completed) {
      _terminalTripIds.add(trip.tripId);
      _stopTripRealtimeListeners();
      _activeTrip = null;
      _routePolyline = [];
      _chatMessages = [];
      _unreadChatCount = 0;
      _chatOpen = false;
      unawaited(_writeActiveTripRecoveryOnly());
      unawaited(_syncDriverOnlineBridgeRtdb());
      unawaited(_persistAll());
      notifyListeners();
    } else if (up == 'DRIVER_ARRIVED' && trip.status == TripStatus.driverEnRoute) {
      _activeTrip = trip.copyWith(
        status: TripStatus.driverArrived,
        arrivedAtMs: trip.arrivedAtMs ?? DateTime.now().millisecondsSinceEpoch,
      );
      unawaited(_persistAll());
      notifyListeners();
    } else if (up == 'BOARDING_CONFIRMED' &&
        (trip.status == TripStatus.driverEnRoute ||
            trip.status == TripStatus.driverArrived)) {
      _activeTrip = trip.copyWith(status: TripStatus.boardingConfirmed);
      unawaited(_persistAll());
      notifyListeners();
    } else if ((up == 'IN_PROGRESS' || up == 'TRIP_IN_PROGRESS') &&
        trip.status != TripStatus.tripInProgress &&
        trip.status != TripStatus.completed) {
      _activeTrip = trip.copyWith(status: TripStatus.tripInProgress);
      unawaited(_persistAll());
      notifyListeners();
    }
  }

  void _ingestRtdbChatSnapshot(Map rawMap, String tripId) {
    if (_activeTrip?.tripId != tripId) return;

    final List<ChatMessage> parsed = [];
    final List<ChatMessage> newPassengerMsgsToSpeak = [];
    bool newPassengerMessage = false;
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    for (final entry in rawMap.entries) {
      final msgId = entry.key.toString();
      final val = entry.value;
      if (val is! Map) continue;
      final text = (val['text'] ?? val['message'] ?? '').toString().trim();
      if (text.isEmpty) continue;

      final rawRole =
          (val['sender_role'] ?? val['sender'] ?? 'passenger').toString().toUpperCase();
      final role = rawRole == 'DRIVER'
          ? 'DRIVER'
          : (rawRole == 'SYSTEM' ? 'SYSTEM' : 'PASSENGER');
      final senderId = (val['sender_id'] ?? '').toString();
      final createdAtMs = (val['created_at'] as num?)?.toInt() ??
          (val['created_at_ms'] as num?)?.toInt() ??
          0;
      final isRead = val['is_read'] == true || role == 'DRIVER' || _chatOpen;

      final chatMsg = ChatMessage(
        id: msgId,
        sender: role,
        text: text,
        timestamp: _formatTimeFromMs(createdAtMs),
        senderId: senderId,
        createdAtMs: createdAtMs,
        isRead: isRead,
      );

      if (!_knownChatMessageIds.contains(msgId)) {
        _knownChatMessageIds.add(msgId);
        if (role == 'PASSENGER') {
          if (!_chatOpen) {
            newPassengerMessage = true;
          }
          final isRecent = createdAtMs == 0 || (nowMs - createdAtMs).abs() < 180000;
          if (isRecent && !isRead) {
            newPassengerMsgsToSpeak.add(chatMsg);
          } else if (isRecent && _chatOpen && (nowMs - createdAtMs).abs() < 45000) {
            newPassengerMsgsToSpeak.add(chatMsg);
          }
        }
      }

      final isDupContent = parsed.any((p) =>
          p.sender == role &&
          p.text == text &&
          (p.createdAtMs - createdAtMs).abs() < 4000);
      if (!isDupContent) {
        parsed.add(chatMsg);
      }
    }

    // Preserva mensagens otimistas recentes do motorista ainda em trânsito para o RTDB
    for (final existing in _chatMessages) {
      final isRecentLocalDriver = existing.sender == 'DRIVER' &&
          (existing.id.startsWith('local_') ||
              (nowMs - existing.createdAtMs).abs() < 15000);
      if (isRecentLocalDriver &&
          !parsed.any((p) =>
              p.id == existing.id ||
              (p.sender == 'DRIVER' &&
                  p.text == existing.text &&
                  (p.createdAtMs - existing.createdAtMs).abs() < 10000))) {
        parsed.add(existing);
      }
    }

    parsed.sort((a, b) => a.createdAtMs.compareTo(b.createdAtMs));
    _chatMessages = parsed;
    _unreadChatCount = _chatOpen
        ? 0
        : parsed.where((m) => m.sender == 'PASSENGER' && !m.isRead).length;

    if (newPassengerMessage) {
      OmniSoundService.playChatBeep();
      addAlert(
        'Nova Mensagem do Passageiro',
        parsed.lastWhere((m) => m.sender == 'PASSENGER').text,
        'info',
      );
    } else if (_chatOpen) {
      final hasUnreadRemote = rawMap.values.any((v) =>
          v is Map &&
          (v['sender_role'] ?? '').toString().toLowerCase() != 'driver' &&
          v['is_read'] != true);
      if (hasUnreadRemote) {
        unawaited(markChatMessagesRead());
      }
    }

    if (driverVoiceSynthesisEnabled && newPassengerMsgsToSpeak.isNotEmpty) {
      newPassengerMsgsToSpeak.sort((a, b) => a.createdAtMs.compareTo(b.createdAtMs));
      for (final msg in newPassengerMsgsToSpeak) {
        unawaited(
          voiceService.speakIncomingMessage(
            messageId: msg.id,
            text: msg.text,
            source: 'passenger',
            senderLabel: _activeTrip?.passenger.name,
          ),
        );
      }
    }

    unawaited(_persistAll());
    notifyListeners();
  }

  void _startLocationTelemetryHeartbeat() {
    if (_locationStreamTimer != null) return;
    _sendLocationTelemetryTick();
    _locationStreamTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      _sendLocationTelemetryTick();
    });
  }

  void _sendLocationTelemetryTick() {
    if (!_driver.isOnline && _activeTrip == null) {
      _stopLocationTelemetryHeartbeat();
      return;
    }
    final loc = locationService.currentLocation;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final trip = _activeTrip;

    unawaited(backend.executar(
      targetMethod: OmniBackendMethods.tripLocationUpdate,
      arguments: {
        'driver_id': _driver.id,
        'trip_id': trip?.tripId ?? '',
        'lat': loc.latitude,
        'lng': loc.longitude,
        'bearing': _driverHeading,
        'speed_kmh': 0.0,
        'is_online': _driver.isOnline,
      },
    ));

    unawaited(_syncDriverOnlineBridgeRtdb());

    if (trip != null && trip.status != TripStatus.completed) {
      final targetCoord = trip.status == TripStatus.driverEnRoute
          ? trip.origin.coords
          : (trip.pendingStops.isNotEmpty
              ? trip.pendingStops.first.coords
              : trip.destination.coords);
      final remKm = OmniLocationService.distanceKmBetween(loc, targetCoord);
      final etaMin = OmniLocationService.estimateUrbanMinutes(remKm);

      unawaited(
        _patchRtdbBridge(OmniRtdbPaths.tripRoot(trip.tripId), <String, dynamic>{
          'driver_location': <String, dynamic>{
            OmniRtdbFields.lat: loc.latitude,
            OmniRtdbFields.lng: loc.longitude,
            OmniRtdbFields.bearing: _driverHeading,
            OmniRtdbFields.speedKmh: 0.0,
            OmniRtdbFields.updatedAt: nowMs,
          },
          'driver_distance_km': double.parse(remKm.toStringAsFixed(2)),
          'driver_eta_minutes': etaMin,
          OmniRtdbFields.updatedAt: nowMs,
        }),
      );

      final chained = _queuedChainedTrip;
      if (chained != null && chained.status == TripStatus.driverEnRoute) {
        final prevRemKm = OmniLocationService.distanceKmBetween(
          loc,
          trip.destination.coords,
        );
        final prevEtaMin = OmniLocationService.estimateUrbanMinutes(prevRemKm);
        unawaited(
          _patchRtdbBridge(
              OmniRtdbPaths.tripRoot(chained.tripId), <String, dynamic>{
            OmniRtdbFields.finishingPreviousTrip: true,
            OmniRtdbFields.driverQueueState: 'FINISHING_PREVIOUS_TRIP',
            'previous_trip_id': trip.tripId,
            'previous_trip_remaining_km':
                double.parse(prevRemKm.toStringAsFixed(2)),
            'previous_trip_eta_minutes': prevEtaMin,
            'driver_location': <String, dynamic>{
              OmniRtdbFields.lat: loc.latitude,
              OmniRtdbFields.lng: loc.longitude,
              OmniRtdbFields.bearing: _driverHeading,
              OmniRtdbFields.speedKmh: 0.0,
              OmniRtdbFields.updatedAt: nowMs,
            },
            OmniRtdbFields.updatedAt: nowMs,
          }),
        );
      }
    }
  }

  void _stopLocationTelemetryHeartbeat() {
    _locationStreamTimer?.cancel();
    _locationStreamTimer = null;
  }

  void _startPrivateOffersAndPayoutsListeners() {
    _privateOffersRtdbSub?.cancel();
    _payoutsRtdbSub?.cancel();
    _privateOffersPollTimer?.cancel();

    final offersStream =
        firebaseService?.valueStream(OmniRtdbPaths.privateOffers);
    if (offersStream != null) {
      _privateOffersRtdbSub = offersStream.listen((event) {
        if (event.snapshot.value is Map) {
          _ingestRtdbPrivateOffers(event.snapshot.value as Map);
        }
      });
    }

    final payoutsStream =
        firebaseService?.valueStream(OmniRtdbPaths.payoutsDriver(_driver.id));
    if (payoutsStream != null) {
      _payoutsRtdbSub = payoutsStream.listen((event) {
        if (event.snapshot.value is Map) {
          _ingestRtdbPayouts(event.snapshot.value as Map);
        }
      });
    }

    _privateOffersPollTimer = Timer.periodic(const Duration(seconds: 12), (_) async {
      try {
        final rawOffers =
            await backend.readFromFirebaseRtdb(OmniRtdbPaths.privateOffers);
        if (rawOffers is Map) _ingestRtdbPrivateOffers(rawOffers);
      } catch (_) {}
    });
  }

  void _ingestRtdbPrivateOffers(Map rawOffers) {
    final List<PrivateTripOffer> remote = [];
    for (final entry in rawOffers.entries) {
      if (entry.value is! Map) continue;
      final m = Map<String, dynamic>.from(entry.value as Map);
      final id = (m['id'] ?? entry.key).toString();
      final catStr = (m['vehicle_required'] ?? 'OMNI_COMFORT').toString();
      final cat = VehicleCategory.values.firstWhere(
        (c) => c.code == catStr,
        orElse: () => VehicleCategory.omniComfort,
      );
      remote.add(PrivateTripOffer(
        id: id,
        title: (m['title'] ?? 'Viagem Particular').toString(),
        passengerName: (m['passenger_name'] ?? 'Cliente Executivo').toString(),
        passengerRating: (m['passenger_rating'] as num?)?.toDouble() ?? 4.95,
        origin: (m['origin'] ?? '').toString(),
        destination: (m['destination'] ?? '').toString(),
        dateLabel: (m['date_label'] ?? 'Agendada').toString(),
        distanceKm: (m['distance_km'] as num?)?.toDouble() ?? 15.0,
        suggestedPrice: (m['suggested_price'] as num?)?.toDouble() ?? 120.0,
        vehicleRequired: cat,
        notes: (m['notes'] ?? '').toString(),
        status: (m['status'] ?? 'OPEN').toString(),
        driverBid: (m['driver_bid'] as num?)?.toDouble(),
      ));
    }
    final existingById = {
      for (final item in _privateOffers) item.id: item,
    };
    _privateOffers = remote.map((item) {
      final existing = existingById[item.id];
      return existing?.driverBid != null
          ? item.copyWith(status: 'BID_SENT', driverBid: existing!.driverBid)
          : item;
    }).toList();
    unawaited(_persistAll());
    notifyListeners();
  }

  void _ingestRtdbPayouts(Map rawPayouts) {
    final existingIds = _transactions.map((t) => t.id).toSet();
    final List<WalletTransaction> extra = [];
    for (final entry in rawPayouts.entries) {
      if (entry.value is! Map) continue;
      final m = Map<String, dynamic>.from(entry.value as Map);
      final txId = (m['transaction_id'] ?? entry.key).toString();
      if (existingIds.contains(txId)) continue;
      final amt = (m['amount'] as num?)?.toDouble() ?? 0.0;
      if (amt <= 0) continue;
      final processedAtStr = (m['processed_at'] ?? '').toString();
      final parsedMs = DateTime.tryParse(processedAtStr)?.millisecondsSinceEpoch ??
          DateTime.now().millisecondsSinceEpoch;
      final pixKeyVal = m['pix_key']?.toString();
      final pixTypeVal = (m['pix_key_type'] ?? 'PIX').toString();
      extra.add(WalletTransaction(
        id: txId,
        title: 'Saque Pix ($pixTypeVal)',
        type: 'PIX_WITHDRAWAL',
        amount: -amt,
        timestamp: processedAtStr.isNotEmpty ? processedAtStr : 'Recente',
        status: (m['status'] ?? 'COMPLETED').toString(),
        createdAtMs: parsedMs,
        pixKey: pixKeyVal,
        pixKeyType: pixTypeVal,
        gatewayProvider: 'OMNI Pay • Liquidação Pix',
        endToEndId: m['e2e_id']?.toString() ?? 'E2E$txId',
      ));
    }
    if (extra.isNotEmpty) {
      _transactions = [...extra, ..._transactions];
      unawaited(_persistAll());
      notifyListeners();
    }
  }

  @override
  void dispose() {
    firebaseService?.removeListener(_onFirebaseServiceChanged);
    notificationService?.removeListener(_onNotificationServiceChanged);
    voiceService.removeListener(_onNotificationServiceChanged);
    voiceService.dispose();
    voiceCallService.removeListener(_onNotificationServiceChanged);
    voiceCallService.dispose();
    _dispatchTimer?.cancel();
    _stopDispatchPolling();
    _stopTripRealtimeListeners();
    _stopLocationTelemetryHeartbeat();
    _offlineRecoveryWatchdogTimer?.cancel();
    _rtdbConnectionSub?.cancel();
    _privateOffersRtdbSub?.cancel();
    _payoutsRtdbSub?.cancel();
    _privateOffersPollTimer?.cancel();
    super.dispose();
  }
}

class TimeOfDayString {
  static String now() {
    final dt = DateTime.now();
    final h = dt.hour.toString().padLeft(2, '0');
    final m = dt.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }
}
