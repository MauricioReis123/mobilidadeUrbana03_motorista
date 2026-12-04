import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import '../config/omni_theme.dart';
import '../models/omni_models.dart';
import '../providers/omni_driver_provider.dart';
import '../services/location_service.dart';

class _CancelReasonOption {
  final String code;
  final String label;
  final bool waivePenalty;
  final String hint;

  const _CancelReasonOption({
    required this.code,
    required this.label,
    required this.waivePenalty,
    required this.hint,
  });
}

/// Cockpit Inferior de Corrida / Entrega Ativa — 1:1 com ActiveTripPanel.tsx
class ActiveTripPanel extends StatefulWidget {
  const ActiveTripPanel({super.key});

  @override
  State<ActiveTripPanel> createState() => _ActiveTripPanelState();
}

class _ActiveTripPanelState extends State<ActiveTripPanel> {
  static const int _courtesyLimitSec = 180; // 3 min cortesia
  static const int _noShowUnlockSec = 300; // 5 min libera No-Show isento

  final TextEditingController _pinController = TextEditingController();
  final TextEditingController _recipientNameController =
      TextEditingController();
  final TextEditingController _recipientDocController =
      TextEditingController();
  final TextEditingController _tollController = TextEditingController();

  int _selectedStars = 5;
  double _tollFee = 0.0;
  bool _showTollEditor = false;
  bool _verifying = false;
  bool _finishing = false;
  String? _boundTripId;
  Timer? _waitTicker;

  @override
  void initState() {
    super.initState();
    _waitTicker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final trip = context.read<OmniDriverProvider>().activeTrip;
      if (trip != null &&
          trip.status == TripStatus.driverArrived &&
          trip.arrivedAtMs != null) {
        setState(() {});
      }
    });
  }

  @override
  void dispose() {
    _waitTicker?.cancel();
    _pinController.dispose();
    _recipientNameController.dispose();
    _recipientDocController.dispose();
    _tollController.dispose();
    super.dispose();
  }

  void _syncTripControllers(OmniTrip trip) {
    if (_boundTripId == trip.tripId) return;
    _boundTripId = trip.tripId;
    _selectedStars = 5;
    _tollFee = trip.tollFee;
    _showTollEditor = trip.tollFee > 0;
    _tollController.text =
        trip.tollFee > 0 ? trip.tollFee.toStringAsFixed(2) : '';
    _pinController.clear();
    _recipientNameController.text =
        trip.deliveryDetails?.recipientName.trim() ?? '';
    _recipientDocController.clear();
  }

  int _computeWaitingSeconds(OmniTrip trip) {
    if (trip.arrivedAtMs == null) return 0;
    return ((DateTime.now().millisecondsSinceEpoch - trip.arrivedAtMs!) / 1000)
        .floor()
        .clamp(0, 7200);
  }

  String _formatMmSs(int totalSeconds) {
    final safe = totalSeconds.clamp(0, 7200);
    final mins = (safe ~/ 60).toString().padLeft(2, '0');
    final secs = (safe % 60).toString().padLeft(2, '0');
    return '$mins:$secs';
  }

  double _estimateWaitingFee(int waitingSeconds) {
    if (waitingSeconds <= _courtesyLimitSec) return 0.0;
    return double.parse(
      (((waitingSeconds - _courtesyLimitSec) / 60.0) * 0.45).toStringAsFixed(2),
    );
  }

  String _phaseLabel(TripStatus status, bool isDelivery) {
    switch (status) {
      case TripStatus.driverEnRoute:
        return isDelivery
            ? 'A CAMINHO DA COLETA'
            : 'A CAMINHO DO PASSAGEIRO';
      case TripStatus.driverArrived:
        return isDelivery
            ? 'CHEGOU NA COLETA • PIN'
            : 'CHEGOU AO EMBARQUE • PIN';
      case TripStatus.boardingConfirmed:
        return isDelivery ? 'PACOTE COLETADO' : 'EMBARQUE CONFIRMADO';
      case TripStatus.tripInProgress:
        return isDelivery ? 'EM ROTA DE ENTREGA' : 'VIAGEM EM ANDAMENTO';
      case TripStatus.completed:
        return 'FINALIZADA COM SUCESSO';
      default:
        return 'EM OPERAÇÃO';
    }
  }

  Future<void> _openExternalMaps(OmniCoordinate coords) async {
    final uri = Uri.parse(
        'https://www.google.com/maps/dir/?api=1&destination=${coords.latitude},${coords.longitude}');
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  Future<void> _openAddStopDialog(
      BuildContext context, OmniDriverProvider p) async {
    final stopController = TextEditingController();
    final address = await showDialog<String?>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: OmniTheme.slate950,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: OmniTheme.alpha(OmniTheme.amber400, 0.55)),
        ),
        title: const Text(
          'Adicionar Parada na Rota',
          style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w900),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Informe o endereço ou ponto de referência da parada solicitada (+R\$ 4,00):',
              style: TextStyle(fontSize: 11.5, color: OmniTheme.slate300),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: stopController,
              autofocus: true,
              style: const TextStyle(fontSize: 12.5, color: Colors.white),
              decoration: const InputDecoration(
                hintText: 'Ex: Farmácia Central, Av. Paulista 900',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(null),
            child: const Text('Cancelar',
                style: TextStyle(color: OmniTheme.slate400)),
          ),
          ElevatedButton(
            onPressed: () => Navigator.of(ctx).pop(stopController.text.trim()),
            style: ElevatedButton.styleFrom(
              backgroundColor: OmniTheme.amber400,
              foregroundColor: const Color(0xFF05080F),
            ),
            child: const Text('Adicionar (+R\$ 4,00)',
                style: TextStyle(fontWeight: FontWeight.w900)),
          ),
        ],
      ),
    );
    stopController.dispose();
    if (address != null && address.isNotEmpty) {
      await p.addQuickDriverStop(address: address);
    }
  }

  Future<void> _confirmNoShowCancel(
    BuildContext context,
    OmniDriverProvider p,
    int waitSeconds,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: OmniTheme.slate950,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: OmniTheme.alpha(OmniTheme.amber400, 0.55)),
        ),
        title: const Text(
          'Confirmar No-Show (Ausência)',
          style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w900),
        ),
        content: Text(
          'Você aguardou ${_formatMmSs(waitSeconds)} no local de embarque. '
          'A corrida será encerrada sem penalidade na sua taxa de cancelamento.',
          style: const TextStyle(fontSize: 12.5, color: OmniTheme.slate300),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Aguardar mais',
                style: TextStyle(color: OmniTheme.slate400)),
          ),
          ElevatedButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: ElevatedButton.styleFrom(
              backgroundColor: OmniTheme.amber400,
              foregroundColor: const Color(0xFF05080F),
            ),
            child: const Text('Encerrar sem Penalidade',
                style: TextStyle(fontWeight: FontWeight.w900)),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await p.cancelActiveTrip(
        'Passageiro não compareceu após ${_formatMmSs(waitSeconds)} de espera (No-Show)',
        reasonCode: 'PASSENGER_NO_SHOW',
        waivePenalty: true,
        waitingSeconds: waitSeconds,
      );
    }
  }

  Future<void> _confirmCancelTrip(
    BuildContext context,
    OmniDriverProvider p,
    OmniTrip trip,
  ) async {
    final waitSeconds = _computeWaitingSeconds(trip);
    final noShowUnlocked =
        trip.status == TripStatus.driverArrived && waitSeconds >= _noShowUnlockSec;

    final options = <_CancelReasonOption>[
      _CancelReasonOption(
        code: 'PASSENGER_NO_SHOW',
        label: 'Passageiro não compareceu (No-Show)',
        waivePenalty: noShowUnlocked,
        hint: noShowUnlocked
            ? 'Isento de penalidade (espera >= 5 min concluída)'
            : 'Para isenção automática aguarde 5 min no local (soma +3% se antecipar)',
      ),
      const _CancelReasonOption(
        code: 'PASSENGER_ASKED',
        label: 'Passageiro solicitou cancelamento',
        waivePenalty: true,
        hint: 'Sem penalidade na sua taxa de cancelamento',
      ),
      const _CancelReasonOption(
        code: 'UNSAFE_OR_UNREACHABLE',
        label: 'Área de risco / Embarque inacessível',
        waivePenalty: true,
        hint: 'Segurança operacional • Sem penalidade',
      ),
      const _CancelReasonOption(
        code: 'EXCESS_LUGGAGE_OR_PAX',
        label: 'Bagagem / Passageiros acima da capacidade',
        waivePenalty: true,
        hint: 'Proteção veicular • Sem penalidade',
      ),
      const _CancelReasonOption(
        code: 'VEHICLE_ISSUE',
        label: 'Problema mecânico ou imprevisto',
        waivePenalty: false,
        hint: 'Registra ocorrência operacional (+3% na taxa)',
      ),
      const _CancelReasonOption(
        code: 'OTHER',
        label: 'Outro motivo operacional',
        waivePenalty: false,
        hint: 'Descreva abaixo (+3% na taxa)',
      ),
    ];

    String selectedCode = noShowUnlocked
        ? 'PASSENGER_NO_SHOW'
        : (trip.status == TripStatus.driverArrived
            ? 'PASSENGER_ASKED'
            : 'UNSAFE_OR_UNREACHABLE');
    final customController = TextEditingController();

    final result = await showDialog<_CancelReasonOption?>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final currentOpt = options.firstWhere(
            (o) => o.code == selectedCode,
            orElse: () => options.first,
          );
          return AlertDialog(
            backgroundColor: OmniTheme.slate950,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
              side: BorderSide(color: OmniTheme.alpha(OmniTheme.neonRose, 0.5)),
            ),
            title: const Text(
              'Motivo do Cancelamento',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900),
            ),
            content: SizedBox(
              width: 380,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Selecione o motivo real para registro operacional e cálculo de isenção:',
                      style: TextStyle(fontSize: 11.5, color: OmniTheme.slate400),
                    ),
                    const SizedBox(height: 10),
                    ...options.map((opt) {
                      final isSel = opt.code == selectedCode;
                      return GestureDetector(
                        onTap: () => setDialogState(() => selectedCode = opt.code),
                        child: Container(
                          margin: const EdgeInsets.only(bottom: 7),
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 8),
                          decoration: BoxDecoration(
                            color: isSel
                                ? OmniTheme.alpha(OmniTheme.neonRose, 0.14)
                                : OmniTheme.slate900,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: isSel
                                  ? OmniTheme.neonRose
                                  : OmniTheme.slate800,
                            ),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                isSel
                                    ? Icons.radio_button_checked_rounded
                                    : Icons.radio_button_off_rounded,
                                size: 17,
                                color: isSel
                                    ? OmniTheme.neonRose
                                    : OmniTheme.slate500,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      opt.label,
                                      style: const TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w700,
                                        color: Colors.white,
                                      ),
                                    ),
                                    Text(
                                      opt.hint,
                                      style: TextStyle(
                                        fontSize: 10,
                                        color: opt.waivePenalty
                                            ? OmniTheme.neonEmerald
                                            : OmniTheme.amber400,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    }),
                    if (selectedCode == 'OTHER') ...[
                      const SizedBox(height: 6),
                      TextField(
                        controller: customController,
                        maxLines: 2,
                        style: const TextStyle(fontSize: 12, color: Colors.white),
                        decoration: const InputDecoration(
                          hintText: 'Descreva brevemente o motivo...',
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(null),
                child: const Text('Voltar',
                    style: TextStyle(color: OmniTheme.slate400)),
              ),
              ElevatedButton(
                onPressed: () => Navigator.of(ctx).pop(currentOpt),
                style: ElevatedButton.styleFrom(
                  backgroundColor: OmniTheme.neonRose,
                  foregroundColor: Colors.white,
                ),
                child: const Text('Confirmar Cancelamento'),
              ),
            ],
          );
        },
      ),
    );

    final customText = customController.text.trim();
    customController.dispose();

    if (result != null) {
      final finalLabel = (result.code == 'OTHER' && customText.isNotEmpty)
          ? customText
          : result.label;
      await p.cancelActiveTrip(
        finalLabel,
        reasonCode: result.code,
        waivePenalty: result.waivePenalty,
        waitingSeconds: waitSeconds,
      );
    }
  }

  Future<void> _handleCompleteTrip(
      BuildContext context, OmniDriverProvider p, OmniTrip trip) async {
    if (_finishing) return;
    final isDelivery = trip.type == 'DELIVERY';
    final recName = _recipientNameController.text.trim();
    final recDoc = _recipientDocController.text.trim();

    if (isDelivery &&
        (trip.deliveryDetails?.requiresSignature == true) &&
        (recName.isEmpty || recDoc.isEmpty)) {
      p.addAlert(
        'Confirmação Obrigatória',
        'Informe o nome e documento/código de quem recebeu a encomenda.',
        'warning',
      );
      return;
    }

    setState(() => _finishing = true);
    try {
      await p.completeCurrentTrip(
        _selectedStars,
        deliveryRecipientName: isDelivery ? recName : null,
        deliveryRecipientDocument: isDelivery ? recDoc : null,
        waitingSeconds: _computeWaitingSeconds(trip),
        tollFee: _tollFee,
      );
    } finally {
      if (mounted) setState(() => _finishing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.watch<OmniDriverProvider>();
    final trip = p.activeTrip;
    if (trip == null) return const SizedBox.shrink();

    _syncTripControllers(trip);

    final isDelivery = trip.type == 'DELIVERY';
    final status = trip.status;
    final waitSecs = _computeWaitingSeconds(trip);
    final estWaitFee = _estimateWaitingFee(waitSecs);
    final noShowUnlocked = waitSecs >= _noShowUnlockSec;
    final nextWaypoint = trip.nextPendingWaypoint;

    final activeTargetCoord = status == TripStatus.tripInProgress
        ? (nextWaypoint?.place.coords ?? trip.destination.coords)
        : trip.origin.coords;
    final hasDriverFix = p.driverLocation.latitude != 0.0 ||
        p.driverLocation.longitude != 0.0;
    final liveDistKm = hasDriverFix
        ? OmniLocationService.distanceKmBetween(
            p.driverLocation, activeTargetCoord)
        : trip.distanceKm;
    final liveEtaMin = hasDriverFix
        ? OmniLocationService.estimateUrbanMinutes(liveDistKm)
        : trip.estimatedMinutes;

    final double displayNetEarnings = status == TripStatus.completed
        ? trip.effectiveNetEarnings
        : (trip.driverNetEarnings +
            trip.waitingFee +
            _tollFee +
            trip.extraStopFee +
            (status == TripStatus.driverArrived ? estWaitFee : 0.0));

    return Container(
      decoration: BoxDecoration(
        color: OmniTheme.alpha(OmniTheme.slate950, 0.97),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(
          color: OmniTheme.alpha(
            status == TripStatus.completed
                ? OmniTheme.neonEmerald
                : OmniTheme.neonCyan,
            0.55,
          ),
        ),
        boxShadow: [
          BoxShadow(
            color: OmniTheme.alpha(Colors.black, 0.78),
            blurRadius: 28,
            offset: const Offset(0, -4),
          ),
        ],
      ),
      padding: const EdgeInsets.all(14),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Cabeçalho da Corrida
          Row(
            children: [
              OmniPillBadge(
                text: _phaseLabel(status, isDelivery),
                color: status == TripStatus.completed
                    ? OmniTheme.neonEmerald
                    : status == TripStatus.driverArrived
                        ? OmniTheme.amber400
                        : OmniTheme.neonCyan,
              ),
              const Spacer(),
              Text(
                'R\$ ${displayNetEarnings.toStringAsFixed(2)}',
                style: OmniTheme.monoStyle(
                  fontSize: 16,
                  color: OmniTheme.neonEmerald,
                  fontWeight: FontWeight.w900,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),

          // Dados do Passageiro + Botões SOS / Chat / GPS
          Row(
            children: [
              CircleAvatar(
                radius: 21,
                backgroundColor: OmniTheme.slate800,
                backgroundImage: trip.passenger.avatarUrl.startsWith('http')
                    ? NetworkImage(trip.passenger.avatarUrl)
                    : null,
                child: trip.passenger.avatarUrl.startsWith('http')
                    ? null
                    : const Icon(Icons.person_rounded,
                        color: OmniTheme.slate400, size: 22),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      trip.passenger.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w800,
                        color: Colors.white,
                      ),
                    ),
                    Row(
                      children: [
                        const Icon(Icons.star_rounded,
                            size: 13, color: OmniTheme.amber400),
                        const SizedBox(width: 3),
                        Expanded(
                          child: Text(
                            '${trip.passenger.rating.toStringAsFixed(2)} • ${trip.passenger.phoneMasked}'
                            '${trip.paymentMethod == PaymentMethod.cash ? ' • DINHEIRO' : ''}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              color: trip.paymentMethod == PaymentMethod.cash
                                  ? OmniTheme.amber400
                                  : OmniTheme.slate400,
                              fontWeight:
                                  trip.paymentMethod == PaymentMethod.cash
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              IconButton(
                onPressed: () => p.setSafetyModalOpen(true),
                tooltip: 'Central SOS / Segurança',
                style: IconButton.styleFrom(
                  backgroundColor: p.isSosActive
                      ? OmniTheme.alpha(OmniTheme.neonRose, 0.25)
                      : OmniTheme.slate900,
                  side: BorderSide(
                    color: p.isSosActive
                        ? OmniTheme.neonRose
                        : OmniTheme.slate700,
                  ),
                ),
                icon: Icon(
                  Icons.shield_rounded,
                  size: 18,
                  color: p.isSosActive ? OmniTheme.neonRose : OmniTheme.amber400,
                ),
              ),
              const SizedBox(width: 6),
              Stack(
                clipBehavior: Clip.none,
                children: [
                  IconButton(
                    onPressed: () => p.setChatOpen(true),
                    tooltip: 'Chat Seguro',
                    style: IconButton.styleFrom(
                      backgroundColor: OmniTheme.slate900,
                      side: const BorderSide(color: OmniTheme.slate700),
                    ),
                    icon: const Icon(Icons.chat_bubble_rounded,
                        size: 18, color: OmniTheme.neonCyan),
                  ),
                  if (p.unreadChatCount > 0)
                    Positioned(
                      top: -2,
                      right: -2,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 5, vertical: 2),
                        decoration: BoxDecoration(
                          color: OmniTheme.neonRose,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          p.unreadChatCount > 9
                              ? '9+'
                              : p.unreadChatCount.toString(),
                          style: const TextStyle(
                            fontSize: 9.5,
                            fontWeight: FontWeight.w900,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(width: 6),
              IconButton(
                onPressed: () => _openExternalMaps(activeTargetCoord),
                tooltip: 'Abrir GPS Externo',
                style: IconButton.styleFrom(
                  backgroundColor: OmniTheme.slate900,
                  side: const BorderSide(color: OmniTheme.slate700),
                ),
                icon: const Icon(Icons.navigation_rounded,
                    size: 18, color: OmniTheme.sky400),
              ),
            ],
          ),

          if (trip.deliveryDetails != null) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(9),
              decoration: BoxDecoration(
                color: OmniTheme.alpha(OmniTheme.amber400, 0.10),
                borderRadius: BorderRadius.circular(12),
                border:
                    Border.all(color: OmniTheme.alpha(OmniTheme.amber400, 0.3)),
              ),
              child: Text(
                'Pacote: ${trip.deliveryDetails!.packageType} (${trip.deliveryDetails!.weightKg}kg) • Destinatário: ${trip.deliveryDetails!.recipientName}',
                style: const TextStyle(
                  fontSize: 11,
                  color: OmniTheme.amber400,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],

          const SizedBox(height: 10),

          // Endereço atual + Distância / ETA ao vivo + Aviso de alteração remota
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: OmniTheme.slate900,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: trip.destinationUpdatedRemotely
                    ? OmniTheme.alpha(OmniTheme.amber400, 0.55)
                    : OmniTheme.slate800,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      status == TripStatus.tripInProgress
                          ? (nextWaypoint != null
                              ? Icons.pin_drop_rounded
                              : Icons.flag_rounded)
                          : Icons.place_rounded,
                      size: 16,
                      color: status == TripStatus.tripInProgress
                          ? (nextWaypoint != null
                              ? OmniTheme.amber400
                              : OmniTheme.neonRose)
                          : OmniTheme.neonCyan,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        status == TripStatus.tripInProgress
                            ? (nextWaypoint != null
                                ? 'Parada: ${nextWaypoint.place.address}'
                                : trip.destination.address)
                            : trip.origin.address,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 11.5,
                          color: OmniTheme.slate200,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
                if (status != TripStatus.completed) ...[
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 7, vertical: 3),
                        decoration: BoxDecoration(
                          color: OmniTheme.alpha(OmniTheme.sky400, 0.14),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          '~${liveDistKm.toStringAsFixed(1)} km • $liveEtaMin min até '
                          '${status == TripStatus.tripInProgress ? (nextWaypoint != null ? 'próxima parada' : 'o destino') : 'o embarque'}',
                          style: const TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w700,
                            color: OmniTheme.sky400,
                          ),
                        ),
                      ),
                      if (trip.destinationUpdatedRemotely) ...[
                        const SizedBox(width: 6),
                        Expanded(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 7, vertical: 3),
                            decoration: BoxDecoration(
                              color: OmniTheme.alpha(OmniTheme.amber400, 0.14),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: const Text(
                              'Destino atualizado pelo passageiro',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 9.5,
                                fontWeight: FontWeight.w800,
                                color: OmniTheme.amber400,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
                if (status == TripStatus.tripInProgress &&
                    nextWaypoint != null) ...[
                  const SizedBox(height: 4),
                  Text(
                    'Destino final: ${trip.destination.address}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 10,
                      color: OmniTheme.slate400,
                    ),
                  ),
                ],
              ],
            ),
          ),

          const SizedBox(height: 10),

          // Controles por Status
          if (status == TripStatus.driverEnRoute)
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: p.arriveAtPickup,
                icon: const Icon(Icons.location_on_rounded, size: 18),
                label: Text(isDelivery
                    ? 'CHEGUEI NA COLETA'
                    : 'CHEGUEI AO EMBARQUE'),
                style: ElevatedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 13),
                ),
              ),
            )
          else if (status == TripStatus.driverArrived)
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Cronômetro Real de Espera no Embarque
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  margin: const EdgeInsets.only(bottom: 10),
                  decoration: BoxDecoration(
                    color: OmniTheme.alpha(
                      waitSecs >= _courtesyLimitSec
                          ? OmniTheme.amber400
                          : OmniTheme.neonCyan,
                      0.11,
                    ),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: OmniTheme.alpha(
                        waitSecs >= _courtesyLimitSec
                            ? OmniTheme.amber400
                            : OmniTheme.neonCyan,
                        0.45,
                      ),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            Icons.timer_rounded,
                            size: 16,
                            color: waitSecs >= _courtesyLimitSec
                                ? OmniTheme.amber400
                                : OmniTheme.neonCyan,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              waitSecs < _courtesyLimitSec
                                  ? 'Espera em cortesia (3 min)'
                                  : 'Espera remunerada (+R\$ 0,45/min)',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w800,
                                color: waitSecs >= _courtesyLimitSec
                                    ? OmniTheme.amber400
                                    : OmniTheme.neonCyan,
                              ),
                            ),
                          ),
                          Text(
                            _formatMmSs(waitSecs),
                            style: OmniTheme.monoStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w900,
                              color: Colors.white,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 5),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(4),
                        child: LinearProgressIndicator(
                          value: (waitSecs / _noShowUnlockSec).clamp(0.0, 1.0),
                          minHeight: 5,
                          backgroundColor: OmniTheme.slate800,
                          valueColor: AlwaysStoppedAnimation<Color>(
                            noShowUnlocked
                                ? OmniTheme.neonEmerald
                                : waitSecs >= _courtesyLimitSec
                                    ? OmniTheme.amber400
                                    : OmniTheme.neonCyan,
                          ),
                        ),
                      ),
                      const SizedBox(height: 5),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            waitSecs < _courtesyLimitSec
                                ? 'Cortesia restante: ${_formatMmSs(_courtesyLimitSec - waitSecs)}'
                                : 'Adicional espera: R\$ ${estWaitFee.toStringAsFixed(2)}',
                            style: const TextStyle(
                              fontSize: 10,
                              color: OmniTheme.slate300,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            noShowUnlocked
                                ? 'No-Show sem taxa liberado ✓'
                                : 'No-Show em ${_formatMmSs(_noShowUnlockSec - waitSecs)}',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                              color: noShowUnlocked
                                  ? OmniTheme.neonEmerald
                                  : OmniTheme.slate400,
                            ),
                          ),
                        ],
                      ),
                      if (noShowUnlocked) ...[
                        const SizedBox(height: 8),
                        SizedBox(
                          width: double.infinity,
                          child: OutlinedButton.icon(
                            onPressed: () =>
                                _confirmNoShowCancel(context, p, waitSecs),
                            icon: const Icon(Icons.person_off_rounded, size: 16),
                            label: const Text(
                              'Passageiro não compareceu (No-Show sem taxa)',
                              style: TextStyle(
                                  fontSize: 11, fontWeight: FontWeight.w800),
                            ),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: OmniTheme.amber400,
                              side: BorderSide(
                                  color: OmniTheme.alpha(
                                      OmniTheme.amber400, 0.7)),
                              padding:
                                  const EdgeInsets.symmetric(vertical: 9),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const Text(
                  'Código PIN de Segurança (solicitar 4 dígitos ao passageiro)',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: OmniTheme.amber400,
                  ),
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _pinController,
                        keyboardType: TextInputType.number,
                        maxLength: 4,
                        style: OmniTheme.monoStyle(
                            fontSize: 16, color: OmniTheme.neonCyan),
                        decoration: const InputDecoration(
                          hintText: '0000',
                          counterText: '',
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    ElevatedButton(
                      onPressed: _verifying
                          ? null
                          : () async {
                              setState(() => _verifying = true);
                              await p.verifyOtpAndBoard(_pinController.text);
                              if (mounted) setState(() => _verifying = false);
                            },
                      style: ElevatedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 18, vertical: 14),
                      ),
                      child: _verifying
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Text('Validar PIN'),
                    ),
                  ],
                ),
              ],
            )
          else if (status == TripStatus.boardingConfirmed)
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: p.startTripToDestination,
                icon: const Icon(Icons.play_arrow_rounded, size: 18),
                label: Text(isDelivery
                    ? 'INICIAR ROTA DE ENTREGA'
                    : 'INICIAR VIAGEM'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: OmniTheme.neonEmerald,
                  padding: const EdgeInsets.symmetric(vertical: 13),
                ),
              ),
            )
          else if (status == TripStatus.tripInProgress)
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (trip.waypoints.isNotEmpty) ...[
                  Container(
                    width: double.infinity,
                    margin: const EdgeInsets.only(bottom: 10),
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: OmniTheme.slate900,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: nextWaypoint != null
                            ? OmniTheme.alpha(OmniTheme.amber400, 0.45)
                            : OmniTheme.alpha(OmniTheme.neonEmerald, 0.35),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Icon(Icons.alt_route_rounded,
                                size: 15, color: OmniTheme.amber400),
                            const SizedBox(width: 6),
                            Text(
                              'Paradas da Rota (${trip.waypoints.where((w) => w.completed).length}/${trip.waypoints.length})',
                              style: const TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w800,
                                color: Colors.white,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        ...List.generate(trip.waypoints.length, (i) {
                          final wp = trip.waypoints[i];
                          final isNext = nextWaypoint?.id == wp.id;
                          return Padding(
                            padding: const EdgeInsets.only(bottom: 4),
                            child: Row(
                              children: [
                                Icon(
                                  wp.completed
                                      ? Icons.check_circle_rounded
                                      : isNext
                                          ? Icons.radio_button_checked_rounded
                                          : Icons.radio_button_unchecked_rounded,
                                  size: 14,
                                  color: wp.completed
                                      ? OmniTheme.neonEmerald
                                      : isNext
                                          ? OmniTheme.amber400
                                          : OmniTheme.slate500,
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    'Parada ${i + 1}: ${wp.place.shortName}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11,
                                      decoration: wp.completed
                                          ? TextDecoration.lineThrough
                                          : null,
                                      color: wp.completed
                                          ? OmniTheme.slate500
                                          : isNext
                                              ? Colors.white
                                              : OmniTheme.slate300,
                                      fontWeight: isNext
                                          ? FontWeight.w700
                                          : FontWeight.w500,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          );
                        }),
                        if (nextWaypoint != null) ...[
                          const SizedBox(height: 6),
                          SizedBox(
                            width: double.infinity,
                            child: OutlinedButton.icon(
                              onPressed: () =>
                                  p.completeNextWaypoint(nextWaypoint.id),
                              icon: const Icon(Icons.flag_circle_rounded,
                                  size: 15),
                              label: const Text(
                                'Confirmar Chegada na Parada',
                                style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w800),
                              ),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: OmniTheme.amber400,
                                side: BorderSide(
                                    color: OmniTheme.alpha(
                                        OmniTheme.amber400, 0.7)),
                                padding:
                                    const EdgeInsets.symmetric(vertical: 8),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () =>
                            setState(() => _showTollEditor = !_showTollEditor),
                        icon: const Icon(Icons.toll_rounded, size: 15),
                        label: Text(
                          _tollFee > 0
                              ? 'Pedágio: R\$ ${_tollFee.toStringAsFixed(2)}'
                              : '+ Pedágio',
                          style: const TextStyle(
                              fontSize: 11, fontWeight: FontWeight.w700),
                        ),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: _tollFee > 0
                              ? OmniTheme.neonCyan
                              : OmniTheme.slate300,
                          side: BorderSide(
                            color: _tollFee > 0
                                ? OmniTheme.neonCyan
                                : OmniTheme.slate700,
                          ),
                          padding: const EdgeInsets.symmetric(vertical: 8),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => _openAddStopDialog(context, p),
                        icon: const Icon(Icons.add_location_alt_rounded,
                            size: 15),
                        label: const Text(
                          '+ Parada',
                          style: TextStyle(
                              fontSize: 11, fontWeight: FontWeight.w700),
                        ),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: OmniTheme.amber400,
                          side: BorderSide(
                              color: OmniTheme.alpha(OmniTheme.amber400, 0.5)),
                          padding: const EdgeInsets.symmetric(vertical: 8),
                        ),
                      ),
                    ),
                  ],
                ),
                if (_showTollEditor) ...[
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: OmniTheme.slate900,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                          color: OmniTheme.alpha(OmniTheme.neonCyan, 0.35)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'Pedágio (100% repassado ao motorista)',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: OmniTheme.neonCyan,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [0.0, 6.0, 10.0, 15.0].map((val) {
                            final selected = (_tollFee - val).abs() < 0.01;
                            return ChoiceChip(
                              label: Text(
                                val == 0
                                    ? 'R\$ 0'
                                    : 'R\$ ${val.toStringAsFixed(0)}',
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w800,
                                  color: selected
                                      ? const Color(0xFF05080F)
                                      : Colors.white,
                                ),
                              ),
                              selected: selected,
                              selectedColor: OmniTheme.neonCyan,
                              backgroundColor: OmniTheme.slate800,
                              onSelected: (_) {
                                setState(() {
                                  _tollFee = val;
                                  _tollController.text = val > 0
                                      ? val.toStringAsFixed(2)
                                      : '';
                                });
                              },
                            );
                          }).toList(),
                        ),
                        const SizedBox(height: 6),
                        TextField(
                          controller: _tollController,
                          keyboardType: const TextInputType.numberWithOptions(
                              decimal: true),
                          style: OmniTheme.monoStyle(
                              fontSize: 13, color: Colors.white),
                          decoration: const InputDecoration(
                            hintText: 'Outro valor de pedágio (ex: 12.50)',
                            prefixText: 'R\$ ',
                            isDense: true,
                          ),
                          onChanged: (raw) {
                            final parsed = double.tryParse(
                                    raw.trim().replaceAll(',', '.')) ??
                                0.0;
                            setState(() {
                              _tollFee = parsed < 0 ? 0.0 : parsed;
                            });
                          },
                        ),
                      ],
                    ),
                  ),
                ],
                if (trip.paymentMethod == PaymentMethod.cash) ...[
                  const SizedBox(height: 8),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: OmniTheme.alpha(OmniTheme.amber400, 0.14),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                          color: OmniTheme.alpha(OmniTheme.amber400, 0.55)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Cobrar em Dinheiro ao Finalizar: R\$ ${(trip.fareTotal + trip.waitingFee + trip.extraStopFee + _tollFee).toStringAsFixed(2)}',
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w900,
                            color: OmniTheme.amber400,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          'Taxa OMNI (R\$ ${trip.platformFee.toStringAsFixed(2)}) será compensada da sua carteira digital.',
                          style: const TextStyle(
                            fontSize: 10,
                            color: OmniTheme.slate300,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 8),
                if (isDelivery) ...[
                  Container(
                    padding: const EdgeInsets.all(10),
                    margin: const EdgeInsets.only(bottom: 10),
                    decoration: BoxDecoration(
                      color: OmniTheme.slate900,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: OmniTheme.slate800),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          trip.deliveryDetails?.requiresSignature == true
                              ? 'Comprovação Obrigatória da Entrega'
                              : 'Registro de Recebedor (Opcional)',
                          style: const TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w800,
                            color: OmniTheme.amber400,
                          ),
                        ),
                        const SizedBox(height: 6),
                        TextField(
                          controller: _recipientNameController,
                          style: const TextStyle(
                              fontSize: 12, color: Colors.white),
                          decoration: const InputDecoration(
                            hintText: 'Nome de quem recebeu o pacote',
                            isDense: true,
                          ),
                        ),
                        const SizedBox(height: 6),
                        TextField(
                          controller: _recipientDocController,
                          style: const TextStyle(
                              fontSize: 12, color: Colors.white),
                          decoration: InputDecoration(
                            hintText:
                                trip.deliveryDetails?.requiresSignature == true
                                    ? 'RG/CPF ou código de recebimento (obrigatório)'
                                    : 'RG/CPF ou código de recebimento',
                            isDense: true,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton.icon(
                    onPressed: _finishing
                        ? null
                        : () => _handleCompleteTrip(context, p, trip),
                    icon: _finishing
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.check_circle_rounded, size: 18),
                    label: Text(isDelivery
                        ? 'CONFIRMAR ENTREGA FINALIZADA'
                        : 'FINALIZAR CORRIDA'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: OmniTheme.neonEmerald,
                      padding: const EdgeInsets.symmetric(vertical: 13),
                    ),
                  ),
                ),
              ],
            )
          else if (status == TripStatus.completed)
            Column(
              children: [
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(bottom: 10),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: OmniTheme.slate900,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                        color: OmniTheme.alpha(OmniTheme.neonEmerald, 0.35)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Recibo Financeiro da Corrida',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w900,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(height: 6),
                      _ReceiptLine(
                        label: 'Valor base da corrida',
                        value: 'R\$ ${trip.fareTotal.toStringAsFixed(2)}',
                      ),
                      if (trip.waitingFee > 0)
                        _ReceiptLine(
                          label: 'Adicional de espera',
                          value: '+R\$ ${trip.waitingFee.toStringAsFixed(2)}',
                          valueColor: OmniTheme.amber400,
                        ),
                      if (trip.tollFee > 0)
                        _ReceiptLine(
                          label: 'Pedágio (100% repassado)',
                          value: '+R\$ ${trip.tollFee.toStringAsFixed(2)}',
                          valueColor: OmniTheme.neonCyan,
                        ),
                      if (trip.extraStopFee > 0)
                        _ReceiptLine(
                          label: 'Parada extra adicionada',
                          value: '+R\$ ${trip.extraStopFee.toStringAsFixed(2)}',
                          valueColor: OmniTheme.amber400,
                        ),
                      _ReceiptLine(
                        label: 'Taxa da plataforma OMNI',
                        value: '-R\$ ${trip.platformFee.toStringAsFixed(2)}',
                        valueColor: OmniTheme.neonRose,
                      ),
                      const Divider(color: OmniTheme.slate800, height: 12),
                      if (trip.cashCollectedByDriver) ...[
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(8),
                          margin: const EdgeInsets.only(bottom: 6),
                          decoration: BoxDecoration(
                            color: OmniTheme.alpha(OmniTheme.amber400, 0.12),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            'Cobrado em Dinheiro: R\$ ${trip.effectiveGrossFare.toStringAsFixed(2)} • Taxa OMNI debitada da carteira: -R\$ ${trip.platformFee.toStringAsFixed(2)}',
                            style: const TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w800,
                              color: OmniTheme.amber400,
                            ),
                          ),
                        ),
                        _ReceiptLine(
                          label: 'Ganho Líquido Total',
                          value:
                              'R\$ ${trip.effectiveNetEarnings.toStringAsFixed(2)}',
                          valueColor: OmniTheme.neonEmerald,
                          bold: true,
                        ),
                      ] else ...[
                        _ReceiptLine(
                          label: 'Creditado na Carteira OMNI',
                          value:
                              '+R\$ ${trip.effectiveNetEarnings.toStringAsFixed(2)}',
                          valueColor: OmniTheme.neonEmerald,
                          bold: true,
                        ),
                      ],
                      if ((trip.deliveryRecipientName ?? '').isNotEmpty) ...[
                        const SizedBox(height: 5),
                        Text(
                          'Recebido por: ${trip.deliveryRecipientName}'
                          '${(trip.deliveryRecipientDocument ?? '').isNotEmpty ? ' (${trip.deliveryRecipientDocument})' : ''}',
                          style: const TextStyle(
                              fontSize: 10.5, color: OmniTheme.slate300),
                        ),
                      ],
                    ],
                  ),
                ),
                const Text(
                  'Avalie o Passageiro / Cliente:',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: OmniTheme.slate300,
                  ),
                ),
                const SizedBox(height: 6),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: List.generate(5, (index) {
                    final star = index + 1;
                    return IconButton(
                      onPressed: () => setState(() => _selectedStars = star),
                      icon: Icon(
                        Icons.star_rounded,
                        size: 28,
                        color: star <= _selectedStars
                            ? OmniTheme.amber400
                            : OmniTheme.slate700,
                      ),
                    );
                  }),
                ),
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton(
                    onPressed: () => p.finishRatingAndCloseTrip(
                      passengerRating: _selectedStars,
                    ),
                    child: const Text('Confirmar Avaliação & Fechar Recibo'),
                  ),
                ),
              ],
            ),

          if (status == TripStatus.driverEnRoute ||
              status == TripStatus.driverArrived ||
              status == TripStatus.boardingConfirmed) ...[
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: TextButton(
                onPressed: () => _confirmCancelTrip(context, p, trip),
                child: const Text(
                  'Cancelar corrida em andamento',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: OmniTheme.neonRose,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _ReceiptLine extends StatelessWidget {
  final String label;
  final String value;
  final Color valueColor;
  final bool bold;

  const _ReceiptLine({
    required this.label,
    required this.value,
    this.valueColor = OmniTheme.slate200,
    this.bold = false,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                fontSize: bold ? 12 : 11,
                fontWeight: bold ? FontWeight.w800 : FontWeight.w500,
                color: bold ? Colors.white : OmniTheme.slate300,
              ),
            ),
          ),
          Text(
            value,
            style: OmniTheme.monoStyle(
              fontSize: bold ? 13 : 11.5,
              fontWeight: bold ? FontWeight.w900 : FontWeight.w700,
              color: valueColor,
            ),
          ),
        ],
      ),
    );
  }
}

