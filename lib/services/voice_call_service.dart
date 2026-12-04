import 'dart:async';
import 'dart:convert';
import 'package:firebase_database/firebase_database.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../config/omni_integration_contracts.dart';
import 'backend_service.dart';
import 'driver_notification_service.dart';
import 'firebase_service.dart';
import 'sound_service.dart';

enum OmniVoiceCallStatus {
  idle,
  calling,
  ringing,
  connecting,
  connected,
  ended,
  error,
}

/// Serviço de Chamada de Voz em Tempo Real (Viva-Voz WebRTC Gratuito + Sinalização Firebase RTDB + Push FCM)
class OmniVoiceCallService extends ChangeNotifier {
  static const Map<String, dynamic> _rtcConfig = {
    'iceServers': [
      {
        'urls': [
          'stun:stun.l.google.com:19302',
          'stun:stun1.l.google.com:19302',
          'stun:stun2.l.google.com:19302',
          'stun:stun3.l.google.com:19302',
          'stun:stun4.l.google.com:19302',
        ],
      },
      {'urls': 'stun:stun.services.mozilla.com:3478'},
    ],
    'sdpSemantics': 'unified-plan',
  };

  OmniBackendService? _backend;
  OmniFirebaseService? _firebaseService;
  DriverNotificationService? _notificationService;

  String _driverId = '';
  String _driverName = 'Motorista OMNI';
  String _activeTripId = '';
  String _activePassengerId = '';
  String _activeContactBridgeKey = '';
  List<String> _alternateDriverIds = const [];

  RTCPeerConnection? _peerConnection;
  MediaStream? _localStream;
  MediaStream? _remoteStream;

  OmniVoiceCallStatus _status = OmniVoiceCallStatus.idle;
  String _callId = '';
  String _tripId = '';
  String _passengerId = '';
  String _passengerName = 'Passageiro OMNI';
  String _passengerPhoneMasked = '';
  String _contactBridgeKey = '';
  String _callerRole = 'driver'; // 'driver' | 'passenger'
  bool _speakerphoneEnabled = true; // Viva-voz ativo por padrão
  bool _micMuted = false;
  int _durationSeconds = 0;
  String _statusLabel = 'Pronto para ligar em viva-voz';
  String? _lastError;

  Timer? _durationTimer;
  Timer? _ringTimeoutTimer;
  Timer? _restPollTimer;
  Timer? _incomingPollTimer;
  Timer? _autoResetTimer;

  StreamSubscription<DatabaseEvent>? _roomSub;
  StreamSubscription<DatabaseEvent>? _tripRoomSub;
  StreamSubscription<DatabaseEvent>? _remoteCandidateSub;
  StreamSubscription<DatabaseEvent>? _tripCandidateSub;
  StreamSubscription<DatabaseEvent>? _driverIncomingCallSub;
  final List<StreamSubscription<DatabaseEvent>> _driverAliasIncomingSubs = [];
  StreamSubscription<DatabaseEvent>? _tripIncomingCallSub;
  StreamSubscription<DatabaseEvent>? _tripActiveCallSub;
  StreamSubscription<DatabaseEvent>? _tripWebRtcCallsSub;
  StreamSubscription<DatabaseEvent>? _contactBridgeSub;
  StreamSubscription<DatabaseEvent>? _chatDiretoContactSub;
  StreamSubscription<DatabaseEvent>? _chamadasVozAddedSub;
  StreamSubscription<DatabaseEvent>? _chamadasVozChangedSub;
  StreamSubscription<DatabaseEvent>? _chamadasVozValueSub;

  bool _remoteDescriptionSet = false;
  bool _settingRemoteDescription = false;
  bool _acceptingCall = false;
  bool _pollingIncomingNow = false;
  bool _streamsBoundToFirebase = false;
  bool _dismissedLoaded = false;
  bool _baselineCaptured = false;
  int _globalChamadasPollCounter = 0;
  final List<RTCIceCandidate> _pendingRemoteCandidates = [];
  final Set<String> _processedCandidateKeys = {};
  final Set<String> _dismissedIncomingCallIds = {};
  final Set<String> _observedCallIds = {};

  static const String _dismissedPrefsKey = 'omni_dismissed_webrtc_calls_v1';

  void Function(String title, String body, String severity)? _onCallEventBanner;

  OmniVoiceCallStatus get status => _status;
  bool get isIdle => _status == OmniVoiceCallStatus.idle;
  bool get hasActiveCallUi => _status != OmniVoiceCallStatus.idle;
  bool get isRingingIncoming => _status == OmniVoiceCallStatus.ringing;
  bool get isInLiveCall =>
      _status == OmniVoiceCallStatus.calling ||
      _status == OmniVoiceCallStatus.connecting ||
      _status == OmniVoiceCallStatus.connected;
  String get callId => _callId;
  String get tripId => _tripId;
  String get passengerId => _passengerId;
  String get passengerName => _passengerName;
  String get passengerPhoneMasked => _passengerPhoneMasked;
  String get contactBridgeKey => _contactBridgeKey;
  bool get speakerphoneEnabled => _speakerphoneEnabled;
  bool get micMuted => _micMuted;
  int get durationSeconds => _durationSeconds;
  String get statusLabel => _statusLabel;
  String? get lastError => _lastError;

  String get formattedDuration {
    final mins = (_durationSeconds ~/ 60).toString().padLeft(2, '0');
    final secs = (_durationSeconds % 60).toString().padLeft(2, '0');
    return '$mins:$secs';
  }

  void bindDependencies({
    OmniBackendService? backend,
    OmniFirebaseService? firebaseService,
    DriverNotificationService? notificationService,
    required String driverId,
    required String driverName,
    String activeTripId = '',
    String activePassengerId = '',
    String activeContactBridgeKey = '',
    List<String> alternateDriverIds = const [],
    void Function(String title, String body, String severity)? onCallEventBanner,
  }) {
    _backend = backend ?? _backend;
    _firebaseService = firebaseService ?? _firebaseService;
    _notificationService = notificationService ?? _notificationService;
    if (onCallEventBanner != null) {
      _onCallEventBanner = onCallEventBanner;
    }

    final cleanDriverId = driverId.trim();
    final cleanDriverName =
        driverName.trim().isNotEmpty ? driverName.trim() : 'Motorista OMNI';
    final cleanTripId = activeTripId.trim();
    final cleanPassengerId = activePassengerId.trim();
    final cleanAlternates = alternateDriverIds
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty && id != cleanDriverId)
        .toSet()
        .toList();

    var resolvedContactKey = activeContactBridgeKey.trim();
    if (resolvedContactKey.isEmpty &&
        cleanTripId.isNotEmpty &&
        cleanPassengerId.isNotEmpty) {
      resolvedContactKey = buildContactBridgeKey(
        tripId: cleanTripId,
        passengerId: cleanPassengerId,
        passengerPhoneMasked: '',
      );
    }

    final driverChanged =
        cleanDriverId.isNotEmpty && _driverId != cleanDriverId;
    final alternatesChanged =
        cleanAlternates.join('|') != _alternateDriverIds.join('|');
    final tripChanged = _activeTripId != cleanTripId;
    final contactChanged = _activeContactBridgeKey != resolvedContactKey;
    final firebaseBecameReady =
        (_firebaseService?.isInitialized ?? false) && !_streamsBoundToFirebase;

    if (cleanDriverId.isNotEmpty) _driverId = cleanDriverId;
    _driverName = cleanDriverName;
    _activeTripId = cleanTripId;
    _activePassengerId = cleanPassengerId;
    _activeContactBridgeKey = resolvedContactKey;
    _alternateDriverIds = cleanAlternates;

    if (firebaseBecameReady) {
      _streamsBoundToFirebase = true;
    }

    if (driverChanged ||
        alternatesChanged ||
        firebaseBecameReady ||
        _driverIncomingCallSub == null) {
      _listenDriverIncomingCalls();
    }
    if (tripChanged ||
        firebaseBecameReady ||
        (_activeTripId.isNotEmpty && _tripIncomingCallSub == null)) {
      _listenTripVoiceCall();
    }
    if (contactChanged ||
        firebaseBecameReady ||
        (_activeContactBridgeKey.isNotEmpty && _contactBridgeSub == null)) {
      _listenContactBridgeCalls();
    }
    if (firebaseBecameReady || _chamadasVozAddedSub == null) {
      _listenGlobalChamadasVoz();
    }

    _ensureIncomingPollLoop();
    if (driverChanged ||
        alternatesChanged ||
        tripChanged ||
        contactChanged ||
        firebaseBecameReady) {
      unawaited(_pollIncomingCallsNow());
    }
  }

  /// Dispara verificação imediata no Firebase RTDB por chamadas telefônicas pendentes
  Future<void> checkIncomingCallsNow() async {
    await _pollIncomingCallsNow();
  }

  String buildContactBridgeKey({
    required String tripId,
    required String passengerId,
    required String passengerPhoneMasked,
  }) {
    final phoneDigits =
        passengerPhoneMasked.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '');
    final pid = passengerId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '');
    final tid = tripId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '');
    if (tid.isNotEmpty && pid.isNotEmpty) {
      return '${tid}_$pid';
    }
    if (pid.isNotEmpty && phoneDigits.isNotEmpty) {
      return '${pid}_$phoneDigits';
    }
    if (pid.isNotEmpty) return pid;
    if (tid.isNotEmpty) return tid;
    return phoneDigits.isNotEmpty ? 'tel_$phoneDigits' : 'contato_omni';
  }

  Future<bool> _ensureMicPermission() async {
    if (kIsWeb) return true;
    try {
      var perm = await Permission.microphone.status;
      if (!perm.isGranted) {
        perm = await Permission.microphone.request();
      }
      if (!perm.isGranted) {
        _lastError =
            'Permissão de microfone necessária para falar em viva-voz com o passageiro.';
        _status = OmniVoiceCallStatus.error;
        _statusLabel = 'Microfone não autorizado';
        notifyListeners();
        _scheduleResetToIdle(seconds: 4);
        return false;
      }
      return true;
    } catch (_) {
      return true;
    }
  }

  Future<void> _writeRtdb(String path, Map<String, dynamic> data) async {
    final ref = _firebaseService?.ref(path);
    if (ref != null) {
      try {
        await ref.set(data);
        return;
      } catch (_) {}
    }
    if (_backend != null) {
      await _backend!.syncToFirebaseRtdb(path, data);
    }
  }

  Future<void> _patchRtdb(String path, Map<String, dynamic> patch) async {
    final ref = _firebaseService?.ref(path);
    if (ref != null) {
      try {
        await ref.update(patch);
        return;
      } catch (_) {}
    }
    if (_backend != null) {
      await _backend!.patchFirebaseRtdb(path, patch);
    }
  }

  Future<void> _pushCandidateRtdb(
    String path,
    Map<String, dynamic> candidateMap,
  ) async {
    final ref = _firebaseService?.ref(path);
    if (ref != null) {
      try {
        await ref.push().set(candidateMap);
        return;
      } catch (_) {}
    }
    if (_backend != null) {
      final key =
          'ice_${DateTime.now().microsecondsSinceEpoch}_${candidateMap['sdpMLineIndex'] ?? 0}';
      await _backend!.syncToFirebaseRtdb('$path/$key', candidateMap);
    }
  }

  Future<dynamic> _readRtdb(String path) async {
    final ref = _firebaseService?.ref(path);
    if (ref != null) {
      try {
        final snap =
            await ref.get().timeout(const Duration(milliseconds: 2500));
        if (snap.value != null) return snap.value;
      } catch (_) {}
    }
    if (_backend != null) {
      return _backend!
          .readFromFirebaseRtdb(path)
          .timeout(const Duration(milliseconds: 4500), onTimeout: () => null);
    }
    return null;
  }

  Future<void> _ensureDismissedLoaded() async {
    if (_dismissedLoaded) return;
    _dismissedLoaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getStringList(_dismissedPrefsKey) ?? const [];
      _dismissedIncomingCallIds.addAll(saved);
    } catch (_) {}
  }

  Future<void> _rememberDismissedCall(String callId) async {
    final clean = callId.trim();
    if (clean.isEmpty) return;
    _dismissedIncomingCallIds.add(clean);
    if (_dismissedIncomingCallIds.length > 40) {
      final trimmed = _dismissedIncomingCallIds
          .skip(_dismissedIncomingCallIds.length - 40)
          .toList();
      _dismissedIncomingCallIds
        ..clear()
        ..addAll(trimmed);
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(
        _dismissedPrefsKey,
        _dismissedIncomingCallIds.toList(),
      );
    } catch (_) {}
  }

  Set<String> _allCandidateDriverIds() {
    final ids = <String>{
      if (_driverId.isNotEmpty) _driverId,
      ..._alternateDriverIds,
    };
    return ids.where((id) => id.isNotEmpty).toSet();
  }

  bool _matchesAnyDriverId(String candidate) {
    final clean = candidate.trim();
    if (clean.isEmpty) return false;
    final lower = clean.toLowerCase();
    for (final id in _allCandidateDriverIds()) {
      if (id.toLowerCase() == lower) return true;
    }
    return false;
  }

  bool _isCallTargetingThisDriver(Map<String, dynamic> data) {
    final callerRole =
        (data['caller_role'] ?? '').toString().trim().toLowerCase();
    if (callerRole == 'driver' || callerRole == 'motorista') return false;

    final roomDriverId =
        (data['driver_id'] ?? data['callee_id'] ?? '').toString().trim();
    final roomTripId = (data['trip_id'] ?? '').toString().trim();
    final roomPassengerId =
        (data['passenger_id'] ?? data['caller_id'] ?? '').toString().trim();
    final roomBridgeKey = (data['contact_bridge_key'] ?? '').toString().trim();
    final roomDriverName =
        (data['driver_name'] ?? data['callee_name'] ?? '').toString().trim();

    if (_matchesAnyDriverId(roomDriverId)) return true;
    if (_activeTripId.isNotEmpty &&
        roomTripId.isNotEmpty &&
        roomTripId == _activeTripId) {
      return true;
    }
    if (_activePassengerId.isNotEmpty &&
        roomPassengerId.isNotEmpty &&
        roomPassengerId == _activePassengerId) {
      return true;
    }
    if (_activeContactBridgeKey.isNotEmpty &&
        roomBridgeKey.isNotEmpty &&
        roomBridgeKey == _activeContactBridgeKey) {
      return true;
    }
    if (_driverName.isNotEmpty &&
        _driverName != 'Motorista OMNI' &&
        roomDriverName.isNotEmpty &&
        roomDriverName.toLowerCase() == _driverName.toLowerCase()) {
      return true;
    }
    // Fallback quando o app passageiro não tinha o driver_id preenchido ainda
    if (roomDriverId.isEmpty ||
        roomDriverId == 'drv_default' ||
        roomDriverId == 'usr_drv_local') {
      return true;
    }
    return false;
  }

  Future<void> _patchCallBridgePaths({
    required String callId,
    required String tripId,
    required String passengerId,
    required String driverId,
    required String contactKey,
    required Map<String, dynamic> patch,
  }) async {
    final futures = <Future<void>>[];

    if (callId.isNotEmpty) {
      futures.add(_patchRtdb(OmniRtdbPaths.chamadaVozRoom(callId), patch));
    }
    if (tripId.isNotEmpty) {
      futures.add(_patchRtdb(OmniRtdbPaths.tripVoiceCall(tripId), patch));
      futures.add(_patchRtdb(OmniRtdbPaths.tripActiveCall(tripId), patch));
      if (callId.isNotEmpty) {
        futures.add(
          _patchRtdb(OmniRtdbPaths.tripWebRtcCall(tripId, callId), patch),
        );
      }
    }
    if (driverId.isNotEmpty) {
      futures.add(
        _patchRtdb(OmniRtdbPaths.motoristaIncomingCall(driverId), patch),
      );
    }
    if (passengerId.isNotEmpty) {
      futures.add(
        _patchRtdb(OmniRtdbPaths.passageiroIncomingCall(passengerId), patch),
      );
      futures.add(
        _patchRtdb(OmniRtdbPaths.passengerDeviceIncomingCall(passengerId), patch),
      );
    }
    if (contactKey.isNotEmpty) {
      futures.add(
        _patchRtdb(OmniRtdbPaths.contatoVozBridge(contactKey), patch),
      );
    }

    await Future.wait(futures.map((f) => f.catchError((_) {})));
  }

  /// Inicia ligação em tempo real (Viva-Voz WebRTC) do motorista para o passageiro
  Future<bool> startOutgoingCall({
    required String tripId,
    required String passengerId,
    required String passengerName,
    String passengerPhoneMasked = '',
    String explicitPassengerToken = '',
  }) async {
    if (_status != OmniVoiceCallStatus.idle &&
        _status != OmniVoiceCallStatus.ended &&
        _status != OmniVoiceCallStatus.error) {
      return false;
    }

    _autoResetTimer?.cancel();
    await OmniSoundService.stopAllCallTonesAndReleaseAudioFocus();
    _lastError = null;
    final hasMic = await _ensureMicPermission();
    if (!hasMic) return false;

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final cleanTripId = tripId.trim().isNotEmpty ? tripId.trim() : 'chat_direto';
    final cleanPassengerId = passengerId.trim().isNotEmpty
        ? passengerId.trim()
        : 'passageiro_$cleanTripId';
    final cleanPassengerName = passengerName.trim().isNotEmpty
        ? passengerName.trim()
        : 'Passageiro OMNI';
    final contactKey = buildContactBridgeKey(
      tripId: cleanTripId,
      passengerId: cleanPassengerId,
      passengerPhoneMasked: passengerPhoneMasked,
    );
    final newCallId = 'call_${cleanTripId}_$nowMs';

    _callId = newCallId;
    _tripId = cleanTripId;
    _passengerId = cleanPassengerId;
    _passengerName = cleanPassengerName;
    _passengerPhoneMasked = passengerPhoneMasked.trim();
    _contactBridgeKey = contactKey;
    _callerRole = 'driver';
    _speakerphoneEnabled = true;
    _micMuted = false;
    _durationSeconds = 0;
    _remoteDescriptionSet = false;
    _settingRemoteDescription = false;
    _pendingRemoteCandidates.clear();
    _processedCandidateKeys.clear();
    _status = OmniVoiceCallStatus.calling;
    _statusLabel = 'Chamando $cleanPassengerName em viva-voz...';
    notifyListeners();

    await OmniSoundService.playChatBeep();

    try {
      await _setupPeerConnectionAndAudio(
        isCaller: true,
        callId: newCallId,
        tripId: cleanTripId,
      );

      final offer = await _peerConnection!.createOffer({
        'offerToReceiveAudio': true,
        'offerToReceiveVideo': false,
      });
      await _peerConnection!.setLocalDescription(offer);

      final roomPayload = <String, dynamic>{
        OmniRtdbFields.callId: newCallId,
        OmniRtdbFields.tripId: cleanTripId,
        OmniRtdbFields.driverId: _driverId,
        'driver_name': _driverName,
        OmniRtdbFields.passengerId: cleanPassengerId,
        'passenger_name': cleanPassengerName,
        OmniRtdbFields.passengerPhoneMasked: _passengerPhoneMasked,
        OmniRtdbFields.contactBridgeKey: contactKey,
        OmniRtdbFields.callerRole: 'driver',
        'caller_id': _driverId,
        'caller_name': _driverName,
        OmniRtdbFields.calleeRole: 'passenger',
        'callee_id': cleanPassengerId,
        'callee_name': cleanPassengerName,
        OmniRtdbFields.status: 'ringing',
        'state': 'ringing',
        'audio_mode': 'webrtc_speakerphone',
        'media': 'audio',
        'offer': {
          'sdp': offer.sdp,
          'type': offer.type,
        },
        OmniRtdbFields.createdAt: nowMs,
        OmniRtdbFields.updatedAt: nowMs,
      };

      // Grava a sala WebRTC em todos os caminhos-ponte usados por motorista e passageiro
      await _writeRtdb(OmniRtdbPaths.chamadaVozRoom(newCallId), roomPayload);
      unawaited(
        _writeRtdb(
          OmniRtdbPaths.tripWebRtcCall(cleanTripId, newCallId),
          roomPayload,
        ),
      );

      final summaryPayload = <String, dynamic>{
        OmniRtdbFields.callId: newCallId,
        OmniRtdbFields.tripId: cleanTripId,
        OmniRtdbFields.driverId: _driverId,
        'driver_name': _driverName,
        OmniRtdbFields.passengerId: cleanPassengerId,
        'passenger_name': cleanPassengerName,
        OmniRtdbFields.passengerPhoneMasked: _passengerPhoneMasked,
        OmniRtdbFields.contactBridgeKey: contactKey,
        OmniRtdbFields.callerRole: 'driver',
        OmniRtdbFields.calleeRole: 'passenger',
        OmniRtdbFields.status: 'ringing',
        'state': 'ringing',
        'offer': roomPayload['offer'],
        OmniRtdbFields.createdAt: nowMs,
        OmniRtdbFields.updatedAt: nowMs,
      };

      unawaited(_writeRtdb(OmniRtdbPaths.tripVoiceCall(cleanTripId), summaryPayload));
      unawaited(_writeRtdb(OmniRtdbPaths.tripActiveCall(cleanTripId), summaryPayload));
      unawaited(
        _writeRtdb(
          OmniRtdbPaths.passageiroIncomingCall(cleanPassengerId),
          summaryPayload,
        ),
      );
      unawaited(
        _writeRtdb(
          OmniRtdbPaths.passengerDeviceIncomingCall(cleanPassengerId),
          summaryPayload,
        ),
      );
      unawaited(
        _writeRtdb(
          OmniRtdbPaths.contatoVozBridge(contactKey),
          {
            ...summaryPayload,
            'last_call_id': newCallId,
            'rtdb_room_path': OmniRtdbPaths.chamadaVozRoom(newCallId),
          },
        ),
      );

      // Envia Push FCM HTTP v1 para tocar no topo do aparelho do passageiro mesmo minimizado/fechado
      if (_notificationService != null) {
        unawaited(
          _notificationService!.sendPassengerCallPush(
            callId: newCallId,
            tripId: cleanTripId,
            passengerId: cleanPassengerId,
            driverName: _driverName,
            passengerPhoneMasked: _passengerPhoneMasked,
            contactBridgeKey: contactKey,
            explicitPassengerToken: explicitPassengerToken,
          ),
        );
      }

      _listenActiveCallRoom(
        newCallId,
        tripId: cleanTripId,
        expectCaller: false,
      );

      _ringTimeoutTimer?.cancel();
      _ringTimeoutTimer = Timer(const Duration(seconds: 45), () {
        if (_callId == newCallId && _status == OmniVoiceCallStatus.calling) {
          unawaited(
            endCall(
              reasonStatus: 'missed',
              label: 'Sem resposta do passageiro',
            ),
          );
        }
      });

      return true;
    } catch (e) {
      debugPrint('[OMNI VoiceCall] Erro ao iniciar chamada WebRTC: $e');
      _lastError = 'Não foi possível iniciar a ligação em viva-voz.';
      await _cleanupMediaAndRoom();
      _status = OmniVoiceCallStatus.error;
      _statusLabel = 'Falha ao iniciar chamada';
      notifyListeners();
      _scheduleResetToIdle(seconds: 4);
      return false;
    }
  }

  /// Recebe aviso de chamada vinda do passageiro (via Push FCM ou Firebase RTDB)
  Future<void> checkIncomingCallFromData(Map<String, dynamic> data) async {
    await _ensureDismissedLoaded();

    final incomingCallId =
        (data['call_id'] ?? data['id'] ?? '').toString().trim();
    if (incomingCallId.isEmpty) return;

    final incomingStatus =
        (data['status'] ?? data['state'] ?? 'ringing').toString().trim().toLowerCase();

    // Se já está tocando esta chamada no motorista e o passageiro cancelou/encerrou: para na hora
    if (_callId == incomingCallId &&
        (_status == OmniVoiceCallStatus.ringing ||
            _status == OmniVoiceCallStatus.connecting ||
            _status == OmniVoiceCallStatus.connected) &&
        (incomingStatus == 'ended' ||
            incomingStatus == 'cancelled' ||
            incomingStatus == 'missed' ||
            incomingStatus == 'rejected' ||
            incomingStatus == 'declined')) {
      await _rememberDismissedCall(incomingCallId);
      await OmniSoundService.stopAllCallTonesAndReleaseAudioFocus();
      await endCall(
        reasonStatus: incomingStatus,
        label: incomingStatus == 'cancelled'
            ? 'Passageiro cancelou a chamada'
            : 'Chamada encerrada pelo passageiro',
        updateRemote: false,
      );
      return;
    }

    if (_dismissedIncomingCallIds.contains(incomingCallId)) return;

    final canAcceptNewCall = _status == OmniVoiceCallStatus.idle ||
        _status == OmniVoiceCallStatus.ended ||
        _status == OmniVoiceCallStatus.error;
    if (!canAcceptNewCall || _callId == incomingCallId) return;

    final callerRole =
        (data['caller_role'] ?? '').toString().trim().toLowerCase();
    final calleeRole =
        (data['callee_role'] ?? '').toString().trim().toLowerCase();
    final isFromPassenger = callerRole == 'passenger' ||
        callerRole == 'passageiro' ||
        (calleeRole == 'driver' && callerRole != 'driver') ||
        (callerRole.isEmpty &&
            (_matchesAnyDriverId((data['driver_id'] ?? '').toString()) ||
                (data['passenger_id'] ?? '').toString().trim().isNotEmpty));
    if (!isFromPassenger) return;

    final isRingingState = incomingStatus == 'ringing' ||
        incomingStatus == 'calling' ||
        incomingStatus == 'preparing';
    if (!isRingingState) return;

    // Resiliência contra diferença de relógio (clock skew) entre celulares/emuladores:
    // Se veio de push FCM, listener RTDB ao vivo ou surgiu agora em execução, aceita na hora.
    // Só descarta nós muito antigos (> 6h) na leitura inicial fria.
    final bool isNewObservation = !_observedCallIds.contains(incomingCallId);
    _observedCallIds.add(incomingCallId);
    final bool isLiveSignal = data['_from_live_push'] == true ||
        data['_from_live_stream'] == true ||
        (_baselineCaptured && isNewObservation);

    final tsRaw = data['updated_at'] ?? data['created_at'];
    final tsMs = tsRaw is num ? tsRaw.toInt() : int.tryParse('${tsRaw ?? ''}') ?? 0;
    if (!isLiveSignal && tsMs > 0) {
      final ageMs = DateTime.now().millisecondsSinceEpoch - tsMs;
      if (ageMs > 21600000) {
        return;
      }
    }

    final resolvedTripId = (data['trip_id'] ?? _activeTripId).toString().trim();
    final resolvedPassengerId =
        (data['passenger_id'] ?? data['caller_id'] ?? _activePassengerId)
            .toString()
            .trim();
    final resolvedPassengerName = (data['passenger_name'] ??
            data['caller_name'] ??
            'Passageiro OMNI')
        .toString()
        .trim();
    final resolvedPhoneMasked =
        (data['passenger_phone_masked'] ?? '').toString().trim();
    var resolvedBridgeKey =
        (data['contact_bridge_key'] ?? _activeContactBridgeKey).toString().trim();
    if (resolvedBridgeKey.isEmpty &&
        (resolvedTripId.isNotEmpty || resolvedPassengerId.isNotEmpty)) {
      resolvedBridgeKey = buildContactBridgeKey(
        tripId: resolvedTripId,
        passengerId: resolvedPassengerId,
        passengerPhoneMasked: resolvedPhoneMasked,
      );
    }

    _autoResetTimer?.cancel();
    _ringTimeoutTimer?.cancel();
    _callId = incomingCallId;
    _tripId = resolvedTripId.isNotEmpty ? resolvedTripId : 'chat_direto';
    _passengerId = resolvedPassengerId;
    _passengerName = resolvedPassengerName.isNotEmpty
        ? resolvedPassengerName
        : 'Passageiro OMNI';
    _passengerPhoneMasked = resolvedPhoneMasked;
    _contactBridgeKey = resolvedBridgeKey;
    _callerRole = 'passenger';
    _speakerphoneEnabled = true;
    _micMuted = false;
    _durationSeconds = 0;
    _remoteDescriptionSet = false;
    _settingRemoteDescription = false;
    _pendingRemoteCandidates.clear();
    _processedCandidateKeys.clear();
    _status = OmniVoiceCallStatus.ringing;
    _statusLabel = '$_passengerName está chamando em viva-voz...';
    notifyListeners();

    // Toca bipes contínuos de chamada recebida até o motorista atender ou recusar
    unawaited(OmniSoundService.startIncomingCallRingtone());

    _onCallEventBanner?.call(
      '📞 Ligação do Passageiro',
      '$_passengerName está chamando no app em viva-voz.',
      'info',
    );

    _listenActiveCallRoom(
      incomingCallId,
      tripId: _tripId,
      expectCaller: true,
    );

    // Timeout de segurança caso o passageiro desligue antes do webhook
    _ringTimeoutTimer = Timer(const Duration(seconds: 48), () {
      if (_callId == incomingCallId && _status == OmniVoiceCallStatus.ringing) {
        unawaited(
          endCall(
            reasonStatus: 'missed',
            label: 'Chamada não atendida',
          ),
        );
      }
    });
  }

  Map<String, dynamic>? _extractSdpOffer(dynamic rawOffer) {
    if (rawOffer == null) return null;
    if (rawOffer is Map) {
      final map = Map<String, dynamic>.from(rawOffer);
      final sdp = (map['sdp'] ?? '').toString();
      if (sdp.isNotEmpty) {
        return {'sdp': sdp, 'type': (map['type'] ?? 'offer').toString()};
      }
      return null;
    }
    if (rawOffer is String) {
      final clean = rawOffer.trim();
      if (clean.isEmpty) return null;
      if (clean.startsWith('{')) {
        try {
          final decoded = jsonDecode(clean);
          if (decoded is Map) {
            final sdp = (decoded['sdp'] ?? '').toString();
            if (sdp.isNotEmpty) {
              return {
                'sdp': sdp,
                'type': (decoded['type'] ?? 'offer').toString(),
              };
            }
          }
        } catch (_) {}
      }
      return {'sdp': clean, 'type': 'offer'};
    }
    return null;
  }

  Future<Map<String, dynamic>?> _loadIncomingRoomWithOffer(
    String activeId,
    String tripId,
  ) async {
    final candidateDrivers = _allCandidateDriverIds();
    final paths = <String>[
      OmniRtdbPaths.chamadaVozRoom(activeId),
      if (tripId.isNotEmpty) OmniRtdbPaths.tripWebRtcCall(tripId, activeId),
      if (tripId.isNotEmpty) OmniRtdbPaths.tripVoiceCall(tripId),
      if (tripId.isNotEmpty) OmniRtdbPaths.tripActiveCall(tripId),
      for (final dId in candidateDrivers) OmniRtdbPaths.motoristaIncomingCall(dId),
    ];

    Map<String, dynamic>? bestFallback;
    for (int attempt = 0; attempt < 3; attempt++) {
      final results = await Future.wait(
        paths.map((p) => _readRtdb(p).catchError((_) => null)),
      );

      for (final raw in results) {
        if (raw is! Map) continue;
        final map = Map<String, dynamic>.from(raw);
        final mapCallId = (map['call_id'] ?? activeId).toString().trim();
        if (mapCallId.isNotEmpty && mapCallId != activeId) continue;

        bestFallback ??= map;
        final offer = _extractSdpOffer(map['offer'] ?? map['sdp_offer']);
        if (offer != null) {
          return map;
        }
      }
      if (attempt < 2) {
        await Future.delayed(const Duration(milliseconds: 280));
      }
    }
    return bestFallback;
  }

  /// Motorista atende chamada recebida do passageiro em tempo real (viva-voz)
  Future<bool> acceptIncomingCall() async {
    if (_acceptingCall ||
        _status != OmniVoiceCallStatus.ringing ||
        _callId.isEmpty) {
      return false;
    }
    _acceptingCall = true;
    final activeId = _callId;
    final activeTrip = _tripId;

    // Interrompe imediatamente os bipes e libera foco de áudio ANTES do WebRTC capturar microfone/alto-falante
    _ringTimeoutTimer?.cancel();
    await OmniSoundService.stopAllCallTonesAndReleaseAudioFocus();

    try {
      final hasMic = await _ensureMicPermission();
      if (!hasMic) {
        await rejectIncomingCall();
        return false;
      }

      _status = OmniVoiceCallStatus.connecting;
      _statusLabel = 'Conectando áudio em viva-voz...';
      notifyListeners();

      final rawRoom = await _loadIncomingRoomWithOffer(activeId, activeTrip);
      if (rawRoom == null) {
        await endCall(reasonStatus: 'ended', label: 'Chamada expirada');
        return false;
      }

      final remoteStatus =
          (rawRoom['status'] ?? rawRoom['state'] ?? '').toString().toLowerCase();
      if (remoteStatus == 'ended' ||
          remoteStatus == 'cancelled' ||
          remoteStatus == 'missed' ||
          remoteStatus == 'rejected') {
        await endCall(
          reasonStatus: remoteStatus,
          label: 'Chamada encerrada pelo passageiro',
          updateRemote: false,
        );
        return false;
      }

      final offerMap = _extractSdpOffer(rawRoom['offer'] ?? rawRoom['sdp_offer']);
      if (offerMap == null) {
        await endCall(
          reasonStatus: 'ended',
          label: 'Sinal de áudio da chamada indisponível',
        );
        return false;
      }

      // Completa metadados caso tenham vindo apenas pela sala
      if (_passengerId.isEmpty) {
        _passengerId =
            (rawRoom['passenger_id'] ?? rawRoom['caller_id'] ?? '').toString().trim();
      }
      if (_passengerName == 'Passageiro OMNI' &&
          (rawRoom['passenger_name'] ?? rawRoom['caller_name'] ?? '')
              .toString()
              .trim()
              .isNotEmpty) {
        _passengerName =
            (rawRoom['passenger_name'] ?? rawRoom['caller_name']).toString().trim();
      }
      if (_contactBridgeKey.isEmpty) {
        _contactBridgeKey = (rawRoom['contact_bridge_key'] ??
                buildContactBridgeKey(
                  tripId: activeTrip,
                  passengerId: _passengerId,
                  passengerPhoneMasked: _passengerPhoneMasked,
                ))
            .toString()
            .trim();
      }

      await _setupPeerConnectionAndAudio(
        isCaller: false,
        callId: activeId,
        tripId: activeTrip,
      );

      _settingRemoteDescription = true;
      try {
        final offerDesc = RTCSessionDescription(
          offerMap['sdp']!,
          offerMap['type']!,
        );
        await _peerConnection!.setRemoteDescription(offerDesc);
        _remoteDescriptionSet = true;
      } finally {
        _settingRemoteDescription = false;
      }

      // Aplica candidatos ICE do passageiro que já estejam gravados na sala antes do listener
      final initialCandidates = rawRoom['caller_candidates'] ??
          rawRoom['driver_candidates'] ??
          rawRoom['ice_candidates'];
      if (initialCandidates is Map) {
        for (final entry in initialCandidates.entries) {
          if (entry.value is Map) {
            await _ingestRemoteCandidate(
              entry.key.toString(),
              Map<String, dynamic>.from(entry.value as Map),
            );
          }
        }
      }
      await _flushPendingRemoteCandidates();

      final answer = await _peerConnection!.createAnswer({
        'offerToReceiveAudio': true,
        'offerToReceiveVideo': false,
      });
      await _peerConnection!.setLocalDescription(answer);

      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final answerPatch = <String, dynamic>{
        'answer': {
          'sdp': answer.sdp,
          'type': answer.type ?? 'answer',
        },
        OmniRtdbFields.status: 'connected',
        'state': 'connected',
        'answered_by': 'driver',
        'driver_id': _driverId,
        'driver_name': _driverName,
        'connected_at': nowMs,
        OmniRtdbFields.updatedAt: nowMs,
      };

      await _patchCallBridgePaths(
        callId: activeId,
        tripId: activeTrip,
        passengerId: _passengerId,
        driverId: _driverId,
        contactKey: _contactBridgeKey,
        patch: answerPatch,
      );

      if (_notificationService != null && _passengerId.isNotEmpty) {
        unawaited(
          _notificationService!.sendPassengerCallStatusPush(
            callId: activeId,
            tripId: activeTrip,
            passengerId: _passengerId,
            driverName: _driverName,
            callStatus: 'connected',
            title: '📞 Motorista atendeu a chamada',
            body: '$_driverName atendeu sua ligação em viva-voz.',
            contactBridgeKey: _contactBridgeKey,
          ),
        );
      }

      _listenActiveCallRoom(
        activeId,
        tripId: activeTrip,
        expectCaller: true,
      );
      _applySpeakerphoneSafely();
      _markCallConnected();
      return true;
    } catch (e) {
      debugPrint('[OMNI VoiceCall] Erro ao atender chamada: $e');
      await endCall(reasonStatus: 'ended', label: 'Erro ao conectar chamada');
      return false;
    } finally {
      _acceptingCall = false;
    }
  }

  Future<void> rejectIncomingCall() async {
    if (_callId.isNotEmpty) {
      unawaited(_rememberDismissedCall(_callId));
    }
    await OmniSoundService.stopAllCallTonesAndReleaseAudioFocus();
    await endCall(
      reasonStatus: 'rejected',
      label: 'Chamada recusada',
    );
  }

  void _applySpeakerphoneSafely() {
    if (kIsWeb) return;
    try {
      unawaited(Helper.setSpeakerphoneOn(_speakerphoneEnabled).catchError((_) {}));
      Future.delayed(const Duration(milliseconds: 320), () {
        if (_status == OmniVoiceCallStatus.connected ||
            _status == OmniVoiceCallStatus.connecting) {
          unawaited(
            Helper.setSpeakerphoneOn(_speakerphoneEnabled).catchError((_) {}),
          );
        }
      });
    } catch (_) {}
  }

  Future<void> toggleSpeakerphone() async {
    _speakerphoneEnabled = !_speakerphoneEnabled;
    if (!kIsWeb) {
      try {
        await Helper.setSpeakerphoneOn(_speakerphoneEnabled);
      } catch (_) {}
    }
    notifyListeners();
  }

  Future<void> toggleMute() async {
    _micMuted = !_micMuted;
    if (_localStream != null) {
      for (final track in _localStream!.getAudioTracks()) {
        track.enabled = !_micMuted;
      }
    }
    if (_callId.isNotEmpty) {
      final patch = <String, dynamic>{
        'driver_muted': _micMuted,
        OmniRtdbFields.updatedAt: DateTime.now().millisecondsSinceEpoch,
      };
      unawaited(
        _patchCallBridgePaths(
          callId: _callId,
          tripId: _tripId,
          passengerId: _passengerId,
          driverId: _driverId,
          contactKey: _contactBridgeKey,
          patch: patch,
        ),
      );
    }
    notifyListeners();
  }

  Future<void> endCall({
    String reasonStatus = 'ended',
    String? label,
    bool updateRemote = true,
  }) async {
    final closingCallId = _callId;
    final closingTripId = _tripId;
    final closingPassengerId = _passengerId;
    final closingContactKey = _contactBridgeKey;
    final normalizedReason = reasonStatus.trim().toLowerCase();
    final isRejection = normalizedReason == 'rejected';
    final wasConnected = _durationSeconds > 0;
    final finalDurationText = formattedDuration;

    unawaited(OmniSoundService.stopAllCallTonesAndReleaseAudioFocus());

    _ringTimeoutTimer?.cancel();
    _durationTimer?.cancel();
    _restPollTimer?.cancel();
    await _roomSub?.cancel();
    _roomSub = null;
    await _tripRoomSub?.cancel();
    _tripRoomSub = null;
    await _remoteCandidateSub?.cancel();
    _remoteCandidateSub = null;
    await _tripCandidateSub?.cancel();
    _tripCandidateSub = null;

    if (updateRemote && closingCallId.isNotEmpty) {
      unawaited(_rememberDismissedCall(closingCallId));
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final patch = <String, dynamic>{
        OmniRtdbFields.status: normalizedReason,
        'state': normalizedReason,
        'ended_by': 'driver',
        'ended_at': nowMs,
        OmniRtdbFields.updatedAt: nowMs,
        if (isRejection) ...{
          OmniRtdbFields.rejectedBy: 'driver',
          OmniRtdbFields.rejectionReason: 'driver_rejected',
          OmniRtdbFields.rejectionMessage:
              'O motorista recusou a chamada telefônica',
        },
      };

      unawaited(
        _patchCallBridgePaths(
          callId: closingCallId,
          tripId: closingTripId,
          passengerId: closingPassengerId,
          driverId: _driverId,
          contactKey: closingContactKey,
          patch: patch,
        ),
      );

      if (_notificationService != null && closingPassengerId.isNotEmpty) {
        unawaited(
          _notificationService!.sendPassengerCallStatusPush(
            callId: closingCallId,
            tripId: closingTripId,
            passengerId: closingPassengerId,
            driverName: _driverName,
            callStatus: normalizedReason,
            title: isRejection
                ? '📵 Chamada recusada pelo motorista'
                : '📞 Ligação encerrada',
            body: isRejection
                ? 'O motorista recusou a chamada telefônica'
                : 'O motorista encerrou a chamada de voz no app.',
            contactBridgeKey: closingContactKey,
          ),
        );
      }
    } else if (closingCallId.isNotEmpty) {
      unawaited(_rememberDismissedCall(closingCallId));
    }

    await _cleanupMediaAndRoom();
    _status = OmniVoiceCallStatus.ended;
    _statusLabel = label ??
        (isRejection
            ? 'Chamada recusada'
            : (wasConnected
                ? 'Ligação encerrada ($finalDurationText)'
                : 'Ligação encerrada'));
    notifyListeners();
    _scheduleResetToIdle(seconds: 2);
  }

  Future<void> _setupPeerConnectionAndAudio({
    required bool isCaller,
    required String callId,
    required String tripId,
  }) async {
    _localStream = await navigator.mediaDevices.getUserMedia({
      'audio': {
        'echoCancellation': true,
        'noiseSuppression': true,
        'autoGainControl': true,
      },
      'video': false,
    });

    if (!kIsWeb) {
      try {
        await Helper.setSpeakerphoneOn(_speakerphoneEnabled);
      } catch (_) {}
    }

    _peerConnection = await createPeerConnection(_rtcConfig, {
      'mandatory': {
        'OfferToReceiveAudio': true,
        'OfferToReceiveVideo': false,
      },
      'optional': [
        {'DtlsSrtpKeyAgreement': true},
      ],
    });

    for (final track in _localStream!.getAudioTracks()) {
      track.enabled = !_micMuted;
      await _peerConnection!.addTrack(track, _localStream!);
    }

    final primaryCandPath = isCaller
        ? OmniRtdbPaths.chamadaVozCallerCandidates(callId)
        : OmniRtdbPaths.chamadaVozCalleeCandidates(callId);
    final tripCandSubnode = isCaller ? 'caller_candidates' : 'callee_candidates';
    final tripCandPath = tripId.isNotEmpty
        ? '${OmniRtdbPaths.tripWebRtcCall(tripId, callId)}/$tripCandSubnode'
        : '';
    final tripVoiceCandPath = tripId.isNotEmpty
        ? '${OmniRtdbPaths.tripVoiceCall(tripId)}/$tripCandSubnode'
        : '';

    _peerConnection!.onIceCandidate = (RTCIceCandidate candidate) {
      if ((candidate.candidate ?? '').trim().isEmpty) return;
      final candPayload = <String, dynamic>{
        'candidate': candidate.candidate,
        'sdpMid': candidate.sdpMid,
        'sdpMLineIndex': candidate.sdpMLineIndex,
      };
      unawaited(_pushCandidateRtdb(primaryCandPath, candPayload));
      if (tripCandPath.isNotEmpty) {
        unawaited(_pushCandidateRtdb(tripCandPath, candPayload));
      }
      if (tripVoiceCandPath.isNotEmpty) {
        unawaited(_pushCandidateRtdb(tripVoiceCandPath, candPayload));
      }
    };

    _peerConnection!.onTrack = (RTCTrackEvent event) {
      if (event.streams.isNotEmpty) {
        _remoteStream = event.streams.first;
        for (final track in _remoteStream!.getAudioTracks()) {
          track.enabled = true;
        }
      }
      if (event.track.kind == 'audio') {
        event.track.enabled = true;
      }
      for (final track in event.streams.expand((s) => s.getAudioTracks())) {
        track.enabled = true;
      }
      _applySpeakerphoneSafely();
      if (_status == OmniVoiceCallStatus.calling ||
          _status == OmniVoiceCallStatus.connecting) {
        _markCallConnected();
      }
    };

    _peerConnection!.onConnectionState = (RTCPeerConnectionState state) {
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        _applySpeakerphoneSafely();
        _markCallConnected();
      } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
          state == RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
        if (_status == OmniVoiceCallStatus.connected ||
            _status == OmniVoiceCallStatus.connecting) {
          unawaited(
            endCall(reasonStatus: 'ended', label: 'Conexão de áudio encerrada'),
          );
        }
      }
    };

    _peerConnection!.onIceConnectionState = (RTCIceConnectionState state) {
      if (state == RTCIceConnectionState.RTCIceConnectionStateConnected ||
          state == RTCIceConnectionState.RTCIceConnectionStateCompleted) {
        _applySpeakerphoneSafely();
        _markCallConnected();
      }
    };
  }

  void _markCallConnected() {
    if (_callId.isEmpty) return;
    _ringTimeoutTimer?.cancel();
    if (_status != OmniVoiceCallStatus.connected) {
      _status = OmniVoiceCallStatus.connected;
      _statusLabel = 'Em viva-voz • $_passengerName';
      _durationTimer?.cancel();
      _durationTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (_status == OmniVoiceCallStatus.connected) {
          _durationSeconds++;
          notifyListeners();
        }
      });
      _applySpeakerphoneSafely();
      notifyListeners();
    }
  }

  void _listenActiveCallRoom(
    String activeCallId, {
    required String tripId,
    required bool expectCaller,
  }) {
    _roomSub?.cancel();
    _tripRoomSub?.cancel();
    _remoteCandidateSub?.cancel();
    _tripCandidateSub?.cancel();
    _restPollTimer?.cancel();

    final roomStream =
        _firebaseService?.valueStream(OmniRtdbPaths.chamadaVozRoom(activeCallId));
    if (roomStream != null) {
      _roomSub = roomStream.listen((event) {
        final val = event.snapshot.value;
        if (val is Map) {
          unawaited(
            _handleRoomSnapshot(activeCallId, Map<String, dynamic>.from(val)),
          );
        }
      });
    }

    if (tripId.isNotEmpty) {
      final tripRoomStream = _firebaseService?.valueStream(
        OmniRtdbPaths.tripWebRtcCall(tripId, activeCallId),
      );
      if (tripRoomStream != null) {
        _tripRoomSub = tripRoomStream.listen((event) {
          final val = event.snapshot.value;
          if (val is Map) {
            unawaited(
              _handleRoomSnapshot(activeCallId, Map<String, dynamic>.from(val)),
            );
          }
        });
      }
    }

    final remoteCandPath = expectCaller
        ? OmniRtdbPaths.chamadaVozCallerCandidates(activeCallId)
        : OmniRtdbPaths.chamadaVozCalleeCandidates(activeCallId);
    final candStream = _firebaseService?.childAddedStream(remoteCandPath);
    if (candStream != null) {
      _remoteCandidateSub = candStream.listen((event) {
        final key = event.snapshot.key ?? '';
        final val = event.snapshot.value;
        if (val is Map) {
          unawaited(_ingestRemoteCandidate(key, Map<String, dynamic>.from(val)));
        }
      });
    }

    final tripRemoteCandPath = tripId.isNotEmpty
        ? '${OmniRtdbPaths.tripWebRtcCall(tripId, activeCallId)}/${expectCaller ? 'caller_candidates' : 'callee_candidates'}'
        : '';
    if (tripRemoteCandPath.isNotEmpty) {
      final tripCandStream =
          _firebaseService?.childAddedStream(tripRemoteCandPath);
      if (tripCandStream != null) {
        _tripCandidateSub = tripCandStream.listen((event) {
          final key = event.snapshot.key ?? '';
          final val = event.snapshot.value;
          if (val is Map) {
            unawaited(
              _ingestRemoteCandidate(key, Map<String, dynamic>.from(val)),
            );
          }
        });
      }
    }

    // Fallback + respaldo híbrido REST para candidatos ICE e estado da sala
    _restPollTimer = Timer.periodic(
      Duration(milliseconds: roomStream == null ? 900 : 1800),
      (_) async {
        if (_callId != activeCallId || isIdle) {
          _restPollTimer?.cancel();
          return;
        }
        final roomRaw = await _readRtdb(OmniRtdbPaths.chamadaVozRoom(activeCallId));
        if (roomRaw is Map) {
          await _handleRoomSnapshot(
            activeCallId,
            Map<String, dynamic>.from(roomRaw),
          );
        }
        final candRaw = await _readRtdb(remoteCandPath);
        if (candRaw is Map) {
          for (final entry in candRaw.entries) {
            if (entry.value is Map) {
              await _ingestRemoteCandidate(
                entry.key.toString(),
                Map<String, dynamic>.from(entry.value as Map),
              );
            }
          }
        }
        if (tripRemoteCandPath.isNotEmpty && !_remoteDescriptionSet) {
          final tripCandRaw = await _readRtdb(tripRemoteCandPath);
          if (tripCandRaw is Map) {
            for (final entry in tripCandRaw.entries) {
              if (entry.value is Map) {
                await _ingestRemoteCandidate(
                  entry.key.toString(),
                  Map<String, dynamic>.from(entry.value as Map),
                );
              }
            }
          }
        }
      },
    );
  }

  Future<void> _handleRoomSnapshot(
    String activeCallId,
    Map<String, dynamic> room,
  ) async {
    if (_callId != activeCallId) return;
    final remoteStatus =
        (room['status'] ?? room['state'] ?? '').toString().trim().toLowerCase();

    if (remoteStatus == 'ended' ||
        remoteStatus == 'rejected' ||
        remoteStatus == 'declined' ||
        remoteStatus == 'cancelled' ||
        remoteStatus == 'missed') {
      final msg = remoteStatus == 'rejected' || remoteStatus == 'declined'
          ? 'Passageiro recusou a chamada'
          : (remoteStatus == 'missed'
              ? 'Chamada não atendida'
              : 'Ligação encerrada');
      await endCall(
        reasonStatus: remoteStatus,
        label: msg,
        updateRemote: false,
      );
      return;
    }

    // Absorve candidatos ICE embutidos no snapshot da sala também
    final embeddedCands = _callerRole == 'passenger'
        ? (room['caller_candidates'] ?? room['driver_candidates'])
        : (room['callee_candidates'] ?? room['receiver_candidates']);
    if (embeddedCands is Map) {
      for (final entry in embeddedCands.entries) {
        if (entry.value is Map) {
          await _ingestRemoteCandidate(
            entry.key.toString(),
            Map<String, dynamic>.from(entry.value as Map),
          );
        }
      }
    }

    if (_callerRole == 'driver' &&
        !_remoteDescriptionSet &&
        !_settingRemoteDescription &&
        room['answer'] != null &&
        _peerConnection != null) {
      final ansMap = _extractSdpOffer(room['answer']);
      final sdp = ansMap?['sdp']?.toString() ?? '';
      if (sdp.isNotEmpty) {
        _settingRemoteDescription = true;
        try {
          _status = OmniVoiceCallStatus.connecting;
          _statusLabel = 'Conectando áudio em viva-voz...';
          notifyListeners();
          await _peerConnection!.setRemoteDescription(
            RTCSessionDescription(
              sdp,
              (ansMap?['type'] ?? 'answer').toString(),
            ),
          );
          _remoteDescriptionSet = true;
          await _flushPendingRemoteCandidates();
          _markCallConnected();
        } finally {
          _settingRemoteDescription = false;
        }
      }
    }
  }

  Future<void> _ingestRemoteCandidate(
    String key,
    Map<String, dynamic> candMap,
  ) async {
    final sdpCand = (candMap['candidate'] ?? '').toString();
    if (sdpCand.isEmpty) return;
    final dedupKey = key.isNotEmpty ? key : sdpCand;
    if (_processedCandidateKeys.contains(dedupKey)) return;
    _processedCandidateKeys.add(dedupKey);

    final ice = RTCIceCandidate(
      sdpCand,
      candMap['sdpMid']?.toString(),
      (candMap['sdpMLineIndex'] as num?)?.toInt() ?? 0,
    );
    if (_peerConnection != null && _remoteDescriptionSet) {
      try {
        await _peerConnection!.addCandidate(ice);
      } catch (_) {}
    } else {
      _pendingRemoteCandidates.add(ice);
    }
  }

  Future<void> _flushPendingRemoteCandidates() async {
    if (_peerConnection == null || !_remoteDescriptionSet) return;
    final copy = List<RTCIceCandidate>.from(_pendingRemoteCandidates);
    _pendingRemoteCandidates.clear();
    for (final c in copy) {
      try {
        await _peerConnection!.addCandidate(c);
      } catch (_) {}
    }
  }

  void _listenDriverIncomingCalls() {
    _driverIncomingCallSub?.cancel();
    _driverIncomingCallSub = null;
    for (final sub in _driverAliasIncomingSubs) {
      sub.cancel();
    }
    _driverAliasIncomingSubs.clear();

    if (_driverId.isEmpty && _alternateDriverIds.isEmpty) return;

    if (_driverId.isNotEmpty) {
      final path = OmniRtdbPaths.motoristaIncomingCall(_driverId);
      _firebaseService?.setKeepSynced(path, true);
      final stream = _firebaseService?.valueStream(path);
      if (stream != null) {
        _driverIncomingCallSub = stream.listen((event) {
          final val = event.snapshot.value;
          if (val is Map) {
            unawaited(
              checkIncomingCallFromData({
                ...Map<String, dynamic>.from(val),
                '_from_live_stream': true,
              }),
            );
          }
        });
      }
    }

    for (final alias in _alternateDriverIds) {
      if (alias == _driverId) continue;
      final aliasPath = OmniRtdbPaths.motoristaIncomingCall(alias);
      _firebaseService?.setKeepSynced(aliasPath, true);
      final aliasStream = _firebaseService?.valueStream(aliasPath);
      if (aliasStream != null) {
        _driverAliasIncomingSubs.add(
          aliasStream.listen((event) {
            final val = event.snapshot.value;
            if (val is Map) {
              unawaited(
                checkIncomingCallFromData({
                  ...Map<String, dynamic>.from(val),
                  '_from_live_stream': true,
                }),
              );
            }
          }),
        );
      }
    }
  }

  void _listenTripVoiceCall() {
    _tripIncomingCallSub?.cancel();
    _tripIncomingCallSub = null;
    _tripActiveCallSub?.cancel();
    _tripActiveCallSub = null;
    _tripWebRtcCallsSub?.cancel();
    _tripWebRtcCallsSub = null;

    if (_activeTripId.isEmpty) return;

    final voicePath = OmniRtdbPaths.tripVoiceCall(_activeTripId);
    _firebaseService?.setKeepSynced(voicePath, true);
    final voiceStream = _firebaseService?.valueStream(voicePath);
    if (voiceStream != null) {
      _tripIncomingCallSub = voiceStream.listen((event) {
        final val = event.snapshot.value;
        if (val is Map) {
          unawaited(
            checkIncomingCallFromData({
              ...Map<String, dynamic>.from(val),
              '_from_live_stream': true,
            }),
          );
        }
      });
    }

    final activeCallPath = OmniRtdbPaths.tripActiveCall(_activeTripId);
    _firebaseService?.setKeepSynced(activeCallPath, true);
    final activeCallStream = _firebaseService?.valueStream(activeCallPath);
    if (activeCallStream != null) {
      _tripActiveCallSub = activeCallStream.listen((event) {
        final val = event.snapshot.value;
        if (val is Map) {
          unawaited(
            checkIncomingCallFromData({
              ...Map<String, dynamic>.from(val),
              '_from_live_stream': true,
            }),
          );
        }
      });
    }

    final webrtcCallsStream = _firebaseService?.valueStream(
      OmniRtdbPaths.tripWebRtcCallsRoot(_activeTripId),
    );
    if (webrtcCallsStream != null) {
      _tripWebRtcCallsSub = webrtcCallsStream.listen((event) {
        final val = event.snapshot.value;
        if (val is Map) {
          _inspectWebRtcCallsMap(
            Map<String, dynamic>.from(val),
            fromLiveStream: true,
          );
        }
      });
    }
  }

  void _listenContactBridgeCalls() {
    _contactBridgeSub?.cancel();
    _contactBridgeSub = null;
    _chatDiretoContactSub?.cancel();
    _chatDiretoContactSub = null;

    if (_activeContactBridgeKey.isNotEmpty) {
      final stream = _firebaseService?.valueStream(
        OmniRtdbPaths.contatoVozBridge(_activeContactBridgeKey),
      );
      if (stream != null) {
        _contactBridgeSub = stream.listen((event) {
          final val = event.snapshot.value;
          if (val is Map) {
            unawaited(
              checkIncomingCallFromData({
                ...Map<String, dynamic>.from(val),
                '_from_live_stream': true,
              }),
            );
          }
        });
      }
    }

    if (_activePassengerId.isNotEmpty) {
      final directKey = buildContactBridgeKey(
        tripId: 'chat_direto',
        passengerId: _activePassengerId,
        passengerPhoneMasked: '',
      );
      if (directKey != _activeContactBridgeKey) {
        final directStream = _firebaseService?.valueStream(
          OmniRtdbPaths.contatoVozBridge(directKey),
        );
        if (directStream != null) {
          _chatDiretoContactSub = directStream.listen((event) {
            final val = event.snapshot.value;
            if (val is Map) {
              unawaited(
                checkIncomingCallFromData({
                  ...Map<String, dynamic>.from(val),
                  '_from_live_stream': true,
                }),
              );
            }
          });
        }
      }
    }
  }

  void _listenGlobalChamadasVoz() {
    _chamadasVozAddedSub?.cancel();
    _chamadasVozAddedSub = null;
    _chamadasVozChangedSub?.cancel();
    _chamadasVozChangedSub = null;
    _chamadasVozValueSub?.cancel();
    _chamadasVozValueSub = null;

    final addedStream = _firebaseService?.recentChildAddedStream(
      OmniRtdbPaths.chamadasVoz,
      limit: 25,
    );
    if (addedStream != null) {
      _chamadasVozAddedSub = addedStream.listen((event) {
        final val = event.snapshot.value;
        if (val is Map) {
          final item = Map<String, dynamic>.from(val);
          item['call_id'] =
              (item['call_id'] ?? event.snapshot.key ?? '').toString().trim();
          if (_isCallTargetingThisDriver(item)) {
            unawaited(
              checkIncomingCallFromData({
                ...item,
                '_from_live_stream': true,
              }),
            );
          }
        }
      });
    }

    final changedStream = _firebaseService?.recentChildChangedStream(
      OmniRtdbPaths.chamadasVoz,
      limit: 25,
    );
    if (changedStream != null) {
      _chamadasVozChangedSub = changedStream.listen((event) {
        final val = event.snapshot.value;
        if (val is Map) {
          final item = Map<String, dynamic>.from(val);
          item['call_id'] =
              (item['call_id'] ?? event.snapshot.key ?? '').toString().trim();
          if (_isCallTargetingThisDriver(item)) {
            unawaited(
              checkIncomingCallFromData({
                ...item,
                '_from_live_stream': true,
              }),
            );
          }
        }
      });
    }

    final valStream = _firebaseService?.recentChildrenValueStream(
      OmniRtdbPaths.chamadasVoz,
      limit: 25,
    );
    if (valStream != null) {
      _chamadasVozValueSub = valStream.listen((event) {
        final val = event.snapshot.value;
        if (val is Map) {
          _inspectChamadasVozMap(
            Map<String, dynamic>.from(val),
            fromLiveStream: true,
          );
        }
      });
    }
  }

  void _inspectChamadasVozMap(
    Map<String, dynamic> roomsMap, {
    bool fromLiveStream = false,
  }) {
    Map<String, dynamic>? latestRinging;
    int latestTs = -1;
    for (final entry in roomsMap.entries) {
      if (entry.value is! Map) continue;
      final item = Map<String, dynamic>.from(entry.value as Map);
      item['call_id'] =
          (item['call_id'] ?? entry.key.toString()).toString().trim();
      final status =
          (item['status'] ?? item['state'] ?? '').toString().trim().toLowerCase();

      if (_callId.isNotEmpty && item['call_id'] == _callId) {
        unawaited(
          checkIncomingCallFromData({
            ...item,
            if (fromLiveStream) '_from_live_stream': true,
          }),
        );
        return;
      }

      if ((status == 'ringing' ||
              status == 'calling' ||
              status == 'preparing') &&
          _isCallTargetingThisDriver(item)) {
        final rawTs = item['updated_at'] ?? item['created_at'] ?? 0;
        final ts = rawTs is num ? rawTs.toInt() : int.tryParse('$rawTs') ?? 0;
        if (ts >= latestTs) {
          latestTs = ts;
          latestRinging = {
            ...item,
            if (fromLiveStream) '_from_live_stream': true,
          };
        }
      }
    }
    if (latestRinging != null) {
      unawaited(checkIncomingCallFromData(latestRinging));
    }
  }

  void _inspectWebRtcCallsMap(
    Map<String, dynamic> callsMap, {
    bool fromLiveStream = false,
  }) {
    Map<String, dynamic>? latestRinging;
    int latestTs = -1;
    for (final entry in callsMap.entries) {
      if (entry.value is! Map) continue;
      final item = Map<String, dynamic>.from(entry.value as Map);
      item['call_id'] =
          (item['call_id'] ?? entry.key.toString()).toString().trim();
      final status =
          (item['status'] ?? item['state'] ?? '').toString().trim().toLowerCase();
      if (_callId.isNotEmpty && item['call_id'] == _callId) {
        unawaited(
          checkIncomingCallFromData({
            ...item,
            if (fromLiveStream) '_from_live_stream': true,
          }),
        );
        return;
      }
      if (status == 'ringing' || status == 'calling' || status == 'preparing') {
        final rawTs = item['updated_at'] ?? item['created_at'] ?? 0;
        final ts = rawTs is num ? rawTs.toInt() : int.tryParse('$rawTs') ?? 0;
        if (ts >= latestTs) {
          latestTs = ts;
          latestRinging = {
            ...item,
            if (fromLiveStream) '_from_live_stream': true,
          };
        }
      }
    }
    if (latestRinging != null) {
      unawaited(checkIncomingCallFromData(latestRinging));
    }
  }

  void _ensureIncomingPollLoop() {
    _incomingPollTimer?.cancel();
    if (_driverId.isEmpty &&
        _alternateDriverIds.isEmpty &&
        _activeTripId.isEmpty) {
      return;
    }
    _incomingPollTimer = Timer.periodic(
      const Duration(milliseconds: 2200),
      (_) {
        if (_status == OmniVoiceCallStatus.idle ||
            _status == OmniVoiceCallStatus.ended ||
            _status == OmniVoiceCallStatus.error) {
          unawaited(_pollIncomingCallsNow());
        }
      },
    );
  }

  Future<void> _pollIncomingCallsNow() async {
    if (_pollingIncomingNow) return;
    if (_status != OmniVoiceCallStatus.idle &&
        _status != OmniVoiceCallStatus.ended &&
        _status != OmniVoiceCallStatus.error) {
      return;
    }
    _pollingIncomingNow = true;
    try {
      await _ensureDismissedLoaded();

      // Garante reacoplamento de streams nativos se Firebase inicializou depois
      if ((_firebaseService?.isInitialized ?? false) && !_streamsBoundToFirebase) {
        _streamsBoundToFirebase = true;
        _listenDriverIncomingCalls();
        _listenTripVoiceCall();
        _listenContactBridgeCalls();
        _listenGlobalChamadasVoz();
      }

      final candidateDriverIds = _allCandidateDriverIds();
      final candidateContactKeys = <String>{
        if (_activeContactBridgeKey.isNotEmpty) _activeContactBridgeKey,
        if (_activeTripId.isNotEmpty && _activePassengerId.isNotEmpty)
          buildContactBridgeKey(
            tripId: _activeTripId,
            passengerId: _activePassengerId,
            passengerPhoneMasked: '',
          ),
        if (_activePassengerId.isNotEmpty)
          buildContactBridgeKey(
            tripId: 'chat_direto',
            passengerId: _activePassengerId,
            passengerPhoneMasked: '',
          ),
      };

      final paths = <String>[
        for (final dId in candidateDriverIds)
          OmniRtdbPaths.motoristaIncomingCall(dId),
        if (_activeTripId.isNotEmpty) OmniRtdbPaths.tripVoiceCall(_activeTripId),
        if (_activeTripId.isNotEmpty) OmniRtdbPaths.tripActiveCall(_activeTripId),
        for (final key in candidateContactKeys)
          OmniRtdbPaths.contatoVozBridge(key),
      ];
      if (paths.isNotEmpty) {
        final results = await Future.wait(
          paths.map((p) => _readRtdb(p).catchError((_) => null)),
        );
        for (final raw in results) {
          if (raw is Map) {
            await checkIncomingCallFromData(Map<String, dynamic>.from(raw));
          }
        }
      }
      if (_activeTripId.isNotEmpty &&
          (_status == OmniVoiceCallStatus.idle ||
              _status == OmniVoiceCallStatus.ended ||
              _status == OmniVoiceCallStatus.error)) {
        final webrtcRaw =
            await _readRtdb(OmniRtdbPaths.tripWebRtcCallsRoot(_activeTripId));
        if (webrtcRaw is Map) {
          _inspectWebRtcCallsMap(Map<String, dynamic>.from(webrtcRaw));
        }
      }

      // Varredura global em /chamadas_voz com limite e cadência controlada (evita baixar o nó raiz inteiro a cada 2s)
      if (_status == OmniVoiceCallStatus.idle ||
          _status == OmniVoiceCallStatus.ended ||
          _status == OmniVoiceCallStatus.error) {
        _globalChamadasPollCounter++;
        final shouldCheckGlobal =
            !_streamsBoundToFirebase || (_globalChamadasPollCounter % 5 == 0);
        if (shouldCheckGlobal) {
          dynamic globalRoomsRaw;
          final ref = _firebaseService?.ref(OmniRtdbPaths.chamadasVoz);
          if (ref != null) {
            try {
              final snap = await ref
                  .orderByKey()
                  .limitToLast(15)
                  .get()
                  .timeout(const Duration(milliseconds: 2500));
              globalRoomsRaw = snap.value;
            } catch (_) {}
          } else if (_globalChamadasPollCounter % 4 == 1) {
            globalRoomsRaw = await _readRtdb(OmniRtdbPaths.chamadasVoz);
          }
          if (globalRoomsRaw is Map) {
            _inspectChamadasVozMap(Map<String, dynamic>.from(globalRoomsRaw));
          }
        }
      }

      _baselineCaptured = true;
    } finally {
      _pollingIncomingNow = false;
    }
  }

  Future<void> _cleanupMediaAndRoom() async {
    _ringTimeoutTimer?.cancel();
    _durationTimer?.cancel();
    _restPollTimer?.cancel();
    await _roomSub?.cancel();
    _roomSub = null;
    await _tripRoomSub?.cancel();
    _tripRoomSub = null;
    await _remoteCandidateSub?.cancel();
    _remoteCandidateSub = null;
    await _tripCandidateSub?.cancel();
    _tripCandidateSub = null;

    if (!kIsWeb) {
      try {
        await Helper.setSpeakerphoneOn(false);
      } catch (_) {}
    }
    try {
      if (_localStream != null) {
        for (final t in _localStream!.getTracks()) {
          await t.stop();
        }
        await _localStream!.dispose();
      }
    } catch (_) {}
    _localStream = null;

    try {
      if (_remoteStream != null) {
        for (final t in _remoteStream!.getTracks()) {
          await t.stop();
        }
        await _remoteStream!.dispose();
      }
    } catch (_) {}
    _remoteStream = null;

    try {
      await _peerConnection?.close();
      await _peerConnection?.dispose();
    } catch (_) {}
    _peerConnection = null;

    _remoteDescriptionSet = false;
    _settingRemoteDescription = false;
    _pendingRemoteCandidates.clear();
    _processedCandidateKeys.clear();
    _callId = '';
  }

  void _scheduleResetToIdle({int seconds = 3}) {
    _autoResetTimer?.cancel();
    _autoResetTimer = Timer(Duration(seconds: seconds), () {
      if (_status == OmniVoiceCallStatus.ended ||
          _status == OmniVoiceCallStatus.error) {
        _status = OmniVoiceCallStatus.idle;
        _durationSeconds = 0;
        _lastError = null;
        _statusLabel = 'Pronto para ligar em viva-voz';
        notifyListeners();
      }
    });
  }

  @override
  void dispose() {
    _autoResetTimer?.cancel();
    _ringTimeoutTimer?.cancel();
    _durationTimer?.cancel();
    _restPollTimer?.cancel();
    _incomingPollTimer?.cancel();
    _roomSub?.cancel();
    _tripRoomSub?.cancel();
    _remoteCandidateSub?.cancel();
    _tripCandidateSub?.cancel();
    _driverIncomingCallSub?.cancel();
    for (final sub in _driverAliasIncomingSubs) {
      sub.cancel();
    }
    _driverAliasIncomingSubs.clear();
    _tripIncomingCallSub?.cancel();
    _tripActiveCallSub?.cancel();
    _tripWebRtcCallsSub?.cancel();
    _contactBridgeSub?.cancel();
    _chatDiretoContactSub?.cancel();
    _chamadasVozAddedSub?.cancel();
    _chamadasVozChangedSub?.cancel();
    _chamadasVozValueSub?.cancel();
    unawaited(OmniSoundService.stopAllCallTonesAndReleaseAudioFocus());
    unawaited(_cleanupMediaAndRoom());
    super.dispose();
  }
}
