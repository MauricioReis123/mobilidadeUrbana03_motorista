/// OMNI Mobilidade Urbana — Contratos Centralizados de Integração (SQL + Firebase RTDB + Roteador Híbrido)
/// Espelho 1:1 de `src/config/omniIntegrationContracts.ts` e `backend_ecossistema.php`.
/// Documentação oficial: `/mapeamento_sql.md` e `/mapeamento_realtime_firebase.md`.
import 'package:firebase_core/firebase_core.dart';

class OmniRouterConfig {
  static const String defaultDomain = 'http://192.168.12.9/servshop';
  static const String defaultScheme = 'http';
  static const String ajaxPath = '/wp-admin/admin-ajax.php';
  static const String baseUrl = '$defaultDomain$ajaxPath';
  static const String domainStorageKey = 'omni_backend_domain_v1';
  static const String schemeStorageKey = 'omni_backend_scheme_v1';
  static const String cachedWorkingUrlKey = 'omni_backend_working_url_v2';
  static const String cachedWorkingDomainKey = 'omni_backend_working_domain_v2';
  static const String nonceAction = 'omni_get_router_nonce';
  static const String routerAction = 'omni_global_router';
  static const String backendFile = 'backend_ecossistema.php';
  static const String className = 'class_omni_ecossistema_backend';

  // Timeouts generosos para redes locais (Laragon/Wi-Fi), cold start PHP/WordPress e túneis HTTPS
  static const Duration tcpConnectTimeout = Duration(seconds: 45);
  static const Duration probeNonceTimeout = Duration(seconds: 60);
  static const Duration prewarmTimeout = Duration(seconds: 60);
  static const Duration connectionTestTimeout = Duration(seconds: 90);
  static const Duration routerRequestTimeout = Duration(seconds: 60);
  static const Duration rtdbRequestTimeout = Duration(seconds: 20);

  static String normalizeScheme(String? rawScheme) {
    final s = (rawScheme ?? '').trim().toLowerCase();
    return s == 'https' ? 'https' : 'http';
  }

  static bool isRawIpOrLocalHost(String host) {
    final lower = host.trim().toLowerCase();
    if (lower == 'localhost' || lower == '127.0.0.1' || lower == '10.0.2.2') {
      return true;
    }
    return RegExp(r'^(\d{1,3}\.){3}\d{1,3}$').hasMatch(lower);
  }

  static bool isLocalOrPrivateHost(String host) {
    final lower = host.trim().toLowerCase();
    if (isRawIpOrLocalHost(lower)) return true;
    if (lower.startsWith('192.168.') || lower.startsWith('10.')) return true;
    final m172 = RegExp(r'^172\.(\d{1,3})\.').firstMatch(lower);
    if (m172 != null) {
      final second = int.tryParse(m172.group(1) ?? '') ?? 0;
      if (second >= 16 && second <= 31) return true;
    }
    return lower.endsWith('.local') ||
        lower.endsWith('.test') ||
        lower.endsWith('.lan') ||
        lower.endsWith('.home') ||
        lower.endsWith('.internal') ||
        lower.endsWith('.localhost');
  }

  static String normalizeBackendDomain(
    String rawInput, {
    String? preferredScheme,
  }) {
    final forcedScheme =
        preferredScheme != null ? normalizeScheme(preferredScheme) : null;
    final trimmed = rawInput.trim();
    if (trimmed.isEmpty) {
      final scheme = forcedScheme ?? defaultScheme;
      return '$scheme://192.168.12.9/servshop';
    }

    String withScheme = trimmed;
    final hasScheme =
        RegExp(r'^https?://', caseSensitive: false).hasMatch(withScheme);
    if (forcedScheme != null) {
      withScheme = withScheme.replaceFirst(
        RegExp(r'^https?://', caseSensitive: false),
        '',
      );
      withScheme = '$forcedScheme://$withScheme';
    } else if (!hasScheme) {
      withScheme = '$defaultScheme://$withScheme';
    }

    withScheme = withScheme
        .replaceFirst(
          RegExp(r'/wp-admin/admin-ajax\.php(\?.*)?$', caseSensitive: false),
          '',
        )
        .replaceFirst(RegExp(r'/wp-admin/?$', caseSensitive: false), '')
        .replaceAll(RegExp(r'/+$'), '');

    // Se usuário digitou apenas IP LAN/localhost sem subdiretório (ex: 192.168.12.9),
    // assume padrão Laragon `/servshop`, mantendo fallback de caminho dentro do mesmo protocolo.
    final parsed = Uri.tryParse(withScheme);
    if (parsed != null &&
        (parsed.path.isEmpty || parsed.path == '/') &&
        isRawIpOrLocalHost(parsed.host)) {
      return '$withScheme/servshop';
    }

    return withScheme;
  }

  static bool isValidBackendDomainInput(
    String rawInput, {
    String? preferredScheme,
  }) {
    final normalized = normalizeBackendDomain(
      rawInput,
      preferredScheme: preferredScheme,
    );
    final uri = Uri.tryParse(normalized);
    if (uri == null) return false;
    final schemeOk = uri.scheme == 'http' || uri.scheme == 'https';
    return schemeOk && uri.host.isNotEmpty && !uri.host.contains(' ');
  }

  static String resolveAjaxEndpointFromDomain(
    String rawInput, {
    String? preferredScheme,
  }) {
    final forcedScheme =
        preferredScheme != null ? normalizeScheme(preferredScheme) : null;
    final trimmed = rawInput.trim();
    if (trimmed.isEmpty) {
      final baseDom = normalizeBackendDomain('', preferredScheme: forcedScheme);
      return '$baseDom$ajaxPath';
    }
    var clean = trimmed.replaceAll(RegExp(r'/+$'), '');
    if (forcedScheme != null &&
        RegExp(r'^https?://', caseSensitive: false).hasMatch(clean)) {
      clean = clean.replaceFirst(
        RegExp(r'^https?://', caseSensitive: false),
        '$forcedScheme://',
      );
    }
    if (RegExp(r'\.php(\?.*)?$', caseSensitive: false).hasMatch(clean)) {
      if (RegExp(r'^https?://', caseSensitive: false).hasMatch(clean)) {
        return clean;
      }
      return '${forcedScheme ?? defaultScheme}://$clean';
    }
    if (RegExp(r'/wp-admin$', caseSensitive: false).hasMatch(clean)) {
      final prefixed = RegExp(r'^https?://', caseSensitive: false).hasMatch(clean)
          ? clean
          : '${forcedScheme ?? defaultScheme}://$clean';
      return '$prefixed/admin-ajax.php';
    }
    return '${normalizeBackendDomain(rawInput, preferredScheme: forcedScheme)}$ajaxPath';
  }

  /// Gera lista ordenada e deduplicada de endpoints candidatos ESTRITAMENTE no protocolo selecionado
  /// (`http` OU `https` definido via radio button — nunca mistura ambos ao mesmo tempo).
  static List<String> candidateAjaxEndpoints(
    String rawInput, {
    String? preferredScheme,
  }) {
    final primary = resolveAjaxEndpointFromDomain(
      rawInput,
      preferredScheme: preferredScheme,
    );
    final ordered = <String>[primary];
    final parsed = Uri.tryParse(primary);
    if (parsed != null && parsed.host.isNotEmpty) {
      final activeScheme =
          preferredScheme != null ? normalizeScheme(preferredScheme) : parsed.scheme;
      final portPart = parsed.hasPort ? ':${parsed.port}' : '';
      final origin = '$activeScheme://${parsed.host}$portPart';

      if (parsed.path.toLowerCase() == '/servshop$ajaxPath'.toLowerCase()) {
        ordered.add('$origin$ajaxPath');
      } else if (parsed.path.toLowerCase() == ajaxPath.toLowerCase()) {
        ordered.add('$origin/servshop$ajaxPath');
      } else {
        ordered.add('$origin/servshop$ajaxPath');
        ordered.add('$origin$ajaxPath');
      }
    }
    return ordered.where((u) => u.trim().isNotEmpty).toSet().toList();
  }
}

class OmniSqlTables {
  static const String authContas = 'omni_auth_contas';
  static const String motoristas = 'omni_motoristas';
  static const String veiculos = 'omni_veiculos';
  static const String corridas = 'omni_corridas';
  static const String corridaLances = 'omni_corrida_lances';
  static const String documentosKyc = 'omni_documentos_kyc';
  static const String biometriaLogs = 'omni_biometria_logs';
  static const String complianceChecks = 'omni_compliance_checks';
  static const String carteiraSaques = 'omni_carteira_saques';
  static const String chatMensagens = 'omni_chat_mensagens';
  static const String campanhasMotorista = 'omni_campanhas_motorista';
  static const String promocoesRecorrentes = 'omni_promocoes_recorrentes';
  static const String dispositivosFcm = 'omni_dispositivos_fcm';
}

class OmniBackendMethods {
  static const String bootstrapTables = 'driver_bootstrap_tables';
  static const String locationDetect = 'driver_location_detect';
  static const String availabilityToggle = 'driver_availability_toggle';
  static const String tripAccept = 'driver_trip_accept';
  static const String tripDecline = 'driver_trip_decline';
  static const String tripArrived = 'driver_trip_arrived';
  static const String tripValidateOtp = 'driver_trip_validate_otp';
  static const String tripStart = 'driver_trip_start';
  static const String tripFinish = 'driver_trip_finish';
  static const String tripCancel = 'driver_trip_cancel';
  static const String tripDisputeSubmit = 'driver_trip_dispute_submit';
  static const String walletRequestPixPayout = 'driver_wallet_request_pix_payout';
  static const String walletGeneratePixCharge = 'driver_wallet_generate_pix_charge';
  static const String privateTripsSubmitBid = 'driver_private_trips_submit_bid';
  static const String profileUpdate = 'driver_profile_update';
  static const String vehicleUpsert = 'driver_vehicle_upsert';
  static const String documentsUpload = 'driver_documents_upload';
  static const String biometricsFingerprint = 'driver_biometrics_fingerprint';
  static const String biometricsFingerprintDocCross = 'driver_biometrics_fingerprint_doc_cross';
  static const String complianceBackgroundCheck = 'driver_compliance_background_check';
  static const String vehicleDeepCheck = 'driver_vehicle_deep_check';
  static const String complianceSignRites = 'driver_compliance_sign_rites';
  static const String tripChatSend = 'driver_trip_chat_send';
  static const String tripChatHistory = 'driver_trip_chat_history';
  static const String tripSosTrigger = 'driver_trip_sos_trigger';
  static const String tripLocationUpdate = 'driver_trip_location_update';
  static const String syncState = 'driver_sync_state';
  static const String authRegister = 'driver_auth_register';
  static const String authLogin = 'driver_auth_login';
  static const String authGoogle = 'driver_auth_google';
  static const String authSessionValidate = 'driver_auth_session_validate';
  static const String authLogout = 'driver_auth_logout';
  static const String authVerifyEmailStatus = 'driver_auth_verify_email_status';
  static const String verifyAppOwner = 'driver_verify_app_owner';
  static const String ownerSimulateHired = 'driver_owner_simulate_hired';
  static const String ownerAdminOverview = 'driver_owner_admin_overview';
  static const String ownerUpdateDriverStatus = 'driver_owner_update_driver_status';
  static const String registerFcmToken = 'driver_register_fcm_token';
  static const String campaignList = 'driver_campaign_list';
  static const String campaignSave = 'driver_campaign_save';
  static const String campaignDispatchNow = 'driver_campaign_dispatch_now';
  static const String campaignCancel = 'driver_campaign_cancel';
  static const String campaignDuplicate = 'driver_campaign_duplicate';
  static const String campaignProcessCron = 'driver_campaign_process_cron';
  static const String sendPushNotification = 'driver_send_push_notification';
  static const String dispatchTripPush = 'driver_dispatch_trip_push';
  static const String promoRuleSave = 'driver_promo_rule_save';
  static const String promoRuleDelete = 'driver_promo_rule_delete';
  static const String promoRuleList = 'driver_promo_rule_list';
}

class OmniTripStatus {
  static const String searching = 'SEARCHING';
  static const String searchingDriver = 'SEARCHING_DRIVER';
  static const String dispatching = 'DISPATCHING';
  static const String accepted = 'ACCEPTED';
  static const String driverEnRoute = 'DRIVER_EN_ROUTE';
  static const String driverArrived = 'DRIVER_ARRIVED';
  static const String boardingConfirmed = 'BOARDING_CONFIRMED';
  static const String inProgress = 'IN_PROGRESS';
  static const String tripInProgress = 'IN_PROGRESS';
  static const String tripInProgressCanonical = 'TRIP_IN_PROGRESS';
  static const String completed = 'COMPLETED';
  static const String cancelled = 'CANCELLED';
  static const String cancelledByDriver = 'CANCELLED';
  static const String cancelledByDriverCanonical = 'CANCELLED_BY_DRIVER';
  static const String cancelledByPassengerCanonical = 'CANCELLED_BY_PASSENGER';
  static const String declined = 'DECLINED';
}

class OmniRtdbConfig {
  static const String apiKey = 'AIzaSyDmkOA4qM-djOhha2_PoIaTGTp08VYpdaE';
  static const String authDomain = 'catalogo-dropshipping-b9546.firebaseapp.com';
  static const String databaseUrl =
      'https://catalogo-dropshipping-b9546-default-rtdb.firebaseio.com';
  static const String baseUrl = databaseUrl;
  static const String projectId = 'catalogo-dropshipping-b9546';
  static const String storageBucket = 'catalogo-dropshipping-b9546.firebasestorage.app';
  static const String messagingSenderId = '687748267454';
  static const String appId = '1:687748267454:web:b0c8c2c85f639926f54def';
  static const String measurementId = 'G-ND6SRRNH4W';

  static const FirebaseOptions firebaseOptions = FirebaseOptions(
    apiKey: apiKey,
    appId: appId,
    messagingSenderId: messagingSenderId,
    projectId: projectId,
    authDomain: authDomain,
    databaseURL: databaseUrl,
    storageBucket: storageBucket,
    measurementId: measurementId,
  );

  static const String nodeDriversOnline = 'drivers_online';
  static const String nodeDispatchQueue = 'dispatch_queue';
  static const String nodeTrips = 'trips';
  static const String nodePrivateOffers = 'private_offers';
  static const String nodePrivateBids = 'private_bids';
  static const String nodePayouts = 'payouts';
  static const String nodeCampanhasMotorista = 'campanhas_motorista';
  static const String nodePromocoesAgendadas = 'motorista_promocoes_agendadas';
  static const String nodeMotoristaDispositivos = 'motorista_dispositivos';
  static const String nodePassageiroDispositivos = 'passageiro_dispositivos';
  static const String nodePassengerDevices = 'passenger_devices';
  static const String nodeMotoristaVerificacaoEmail = 'motorista_verificacao_email';
  static const String nodeVoiceSynthesisConfig = 'omni_config/voice_synthesis';
  static const String nodeChamadasVoz = 'chamadas_voz';
  static const String nodeContatosVozCorrida = 'contatos_voz_corrida';
  static const String nodeTripDisputes = 'trip_disputes';
}

/// Construtores centralizados de caminhos (paths) do Firebase Realtime Database.
class OmniRtdbPaths {
  static const String dispatchQueue = OmniRtdbConfig.nodeDispatchQueue;
  static const String privateOffers = OmniRtdbConfig.nodePrivateOffers;
  static const String campanhasMotorista = OmniRtdbConfig.nodeCampanhasMotorista;
  static const String motoristaDispositivos =
      OmniRtdbConfig.nodeMotoristaDispositivos;
  static const String passageiroDispositivos =
      OmniRtdbConfig.nodePassageiroDispositivos;
  static const String passengerDevices = OmniRtdbConfig.nodePassengerDevices;
  static const String voiceSynthesisConfig =
      OmniRtdbConfig.nodeVoiceSynthesisConfig;
  static const String chamadasVoz = OmniRtdbConfig.nodeChamadasVoz;
  static const String contatosVozCorrida = OmniRtdbConfig.nodeContatosVozCorrida;

  static String driverOnline(String driverId) =>
      '${OmniRtdbConfig.nodeDriversOnline}/$driverId';

  static String driverDispatchQueue(String driverId) =>
      '${OmniRtdbConfig.nodeDispatchQueue}/$driverId';

  static String dispatchQueueDriver(String driverId) =>
      '${OmniRtdbConfig.nodeDispatchQueue}/$driverId';

  static String driverDispatchOffer(String driverId, String tripId) =>
      '${OmniRtdbConfig.nodeDispatchQueue}/$driverId/$tripId';

  static String tripRoot(String tripId) =>
      '${OmniRtdbConfig.nodeTrips}/$tripId';

  static String tripStatus(String tripId) =>
      '${OmniRtdbConfig.nodeTrips}/$tripId/status';

  static String tripDriverId(String tripId) =>
      '${OmniRtdbConfig.nodeTrips}/$tripId/driver_id';

  static String tripDriverLocation(String tripId) =>
      '${OmniRtdbConfig.nodeTrips}/$tripId/driver_location';

  static String tripChatMessages(String tripId) =>
      '${OmniRtdbConfig.nodeTrips}/$tripId/chat';

  static String tripChat(String tripId) =>
      '${OmniRtdbConfig.nodeTrips}/$tripId/chat';

  static String tripSosAlert(String tripId) =>
      '${OmniRtdbConfig.nodeTrips}/$tripId/sos';

  static String tripSos(String tripId) =>
      '${OmniRtdbConfig.nodeTrips}/$tripId/sos';

  static String privateOfferRoot(String offerId) =>
      '${OmniRtdbConfig.nodePrivateOffers}/$offerId';

  static String privateOfferBids(String offerId) =>
      '${OmniRtdbConfig.nodePrivateBids}/$offerId';

  static String privateOfferBid(String offerId, String bidId) =>
      '${OmniRtdbConfig.nodePrivateBids}/$offerId/$bidId';

  static String privateBidItem(String offerId, String bidId) =>
      '${OmniRtdbConfig.nodePrivateBids}/$offerId/$bidId';

  static String payoutsDriver(String driverId) =>
      '${OmniRtdbConfig.nodePayouts}/$driverId';

  static String driverPayout(String driverId, String transactionId) =>
      '${OmniRtdbConfig.nodePayouts}/$driverId/$transactionId';

  static String payoutItem(String driverId, String transactionId) =>
      '${OmniRtdbConfig.nodePayouts}/$driverId/$transactionId';

  static String campanhaMotorista(String campaignId) =>
      '${OmniRtdbConfig.nodeCampanhasMotorista}/$campaignId';

  static String motoristaDispositivo(String driverId) =>
      '${OmniRtdbConfig.nodeMotoristaDispositivos}/$driverId';

  static String passageiroDispositivo(String passengerId) =>
      '${OmniRtdbConfig.nodePassageiroDispositivos}/$passengerId';

  static String passengerDevice(String passengerId) =>
      '${OmniRtdbConfig.nodePassengerDevices}/$passengerId';

  static String promocaoAgendada(String ruleId) =>
      '${OmniRtdbConfig.nodePromocoesAgendadas}/$ruleId';

  static String motoristaVerificacaoEmail(String driverId) =>
      '${OmniRtdbConfig.nodeMotoristaVerificacaoEmail}/$driverId';

  static String tripVoiceCall(String tripId) =>
      '${OmniRtdbConfig.nodeTrips}/$tripId/voice_call';

  static String tripWebRtcCallsRoot(String tripId) =>
      '${OmniRtdbConfig.nodeTrips}/$tripId/webrtc_calls';

  static String tripWebRtcCall(String tripId, String callId) =>
      '${OmniRtdbConfig.nodeTrips}/$tripId/webrtc_calls/$callId';

  static String tripActiveCall(String tripId) =>
      '${OmniRtdbConfig.nodeTrips}/$tripId/active_call';

  static String tripDriverBehavior(String tripId) =>
      '${OmniRtdbConfig.nodeTrips}/$tripId/driver_behavior';

  static String chamadaVozRoom(String callId) =>
      '${OmniRtdbConfig.nodeChamadasVoz}/$callId';

  static String chamadaVozOffer(String callId) =>
      '${OmniRtdbConfig.nodeChamadasVoz}/$callId/offer';

  static String chamadaVozAnswer(String callId) =>
      '${OmniRtdbConfig.nodeChamadasVoz}/$callId/answer';

  static String chamadaVozCallerCandidates(String callId) =>
      '${OmniRtdbConfig.nodeChamadasVoz}/$callId/caller_candidates';

  static String chamadaVozCalleeCandidates(String callId) =>
      '${OmniRtdbConfig.nodeChamadasVoz}/$callId/callee_candidates';

  static String passageiroIncomingCall(String passengerId) =>
      '${OmniRtdbConfig.nodePassageiroDispositivos}/$passengerId/incoming_call';

  static String passengerDeviceIncomingCall(String passengerId) =>
      '${OmniRtdbConfig.nodePassengerDevices}/$passengerId/incoming_call';

  static String motoristaIncomingCall(String driverId) =>
      '${OmniRtdbConfig.nodeMotoristaDispositivos}/$driverId/incoming_call';

  static String contatoVozBridge(String contactKey) =>
      '${OmniRtdbConfig.nodeContatosVozCorrida}/$contactKey';

  static String tripDispute(String tripId) =>
      '${OmniRtdbConfig.nodeTrips}/$tripId/disputes';

  static String driverDisputeTicket(String driverId, String ticketId) =>
      '${OmniRtdbConfig.nodeTripDisputes}/$driverId/$ticketId';
}

class OmniRtdbFields {
  static const String driverId = 'driver_id';
  static const String passengerId = 'passenger_id';
  static const String tripId = 'trip_id';
  static const String isOnline = 'is_online';
  static const String lat = 'lat';
  static const String lng = 'lng';
  static const String bearing = 'bearing';
  static const String speedKmh = 'speed_kmh';
  static const String status = 'status';
  static const String updatedAt = 'updated_at';
  static const String createdAt = 'created_at';
  static const String expiresAt = 'expires_at';
  static const String senderRole = 'sender_role';
  static const String senderId = 'sender_id';
  static const String text = 'text';
  static const String isRead = 'is_read';
  static const String triggeredBy = 'triggered_by';
  static const String incidentNote = 'incident_note';
  static const String bidId = 'bid_id';
  static const String bidAmount = 'bid_amount';
  static const String message = 'message';
  static const String transactionId = 'transaction_id';
  static const String amount = 'amount';
  static const String pixKey = 'pix_key';
  static const String pixKeyType = 'pix_key_type';
  static const String processedAt = 'processed_at';
  static const String campaignId = 'campaign_id';
  static const String titulo = 'titulo';
  static const String mensagem = 'mensagem';
  static const String imagemUrl = 'imagem_url';
  static const String tipoIncentivo = 'tipo_incentivo';
  static const String valorBonus = 'valor_ou_percentual_bonus';
  static const String cidadeAlvo = 'cidade_alvo';
  static const String dataHoraDisparo = 'data_hora_disparo';
  static const String dataHoraExpiracao = 'data_hora_expiracao';
  static const String fcmToken = 'fcm_token';
  static const String topics = 'topics';
  static const String callId = 'call_id';
  static const String callerRole = 'caller_role';
  static const String calleeRole = 'callee_role';
  static const String state = 'state';
  static const String passengerPhoneMasked = 'passenger_phone_masked';
  static const String phoneMasked = 'phone_masked';
  static const String cancelledBy = 'cancelled_by';
  static const String contactBridgeKey = 'contact_bridge_key';
  static const String rejectedBy = 'rejected_by';
  static const String rejectionReason = 'rejection_reason';
  static const String rejectionMessage = 'rejection_message';
  static const String driverQueueState = 'driver_queue_state';
  static const String finishingPreviousTrip = 'finishing_previous_trip';
  static const String chainedTrip = 'chained_trip';
  static const String previousTripId = 'previous_trip_id';
  static const String previousTripRemainingKm = 'previous_trip_remaining_km';
  static const String previousTripEtaMinutes = 'previous_trip_eta_minutes';
  static const String driverBehaviorEvent = 'driver_behavior_event';
  static const String driverStatusMessage = 'driver_status_message';
}
