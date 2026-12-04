import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../config/omni_theme.dart';
import '../models/omni_models.dart';
import '../providers/omni_driver_provider.dart';

enum _WalletPeriodFilter {
  today('Hoje'),
  days7('7 dias'),
  days30('30 dias'),
  all('Tudo');

  final String label;
  const _WalletPeriodFilter(this.label);
}

enum _WalletTypeFilter {
  all('Todos'),
  trips('Corridas'),
  cashFees('Espécie/Taxas'),
  pix('Saques Pix'),
  bonus('Bônus');

  final String label;
  const _WalletTypeFilter(this.label);
}

enum _HistoryStatusFilter {
  all('Todas'),
  completed('Concluídas'),
  cancelled('Canceladas'),
  disputed('Em Revisão');

  final String label;
  const _HistoryStatusFilter(this.label);
}

/// Carteira Financeira OMNI Pay, Saque Pix, Comprovante, Histórico e Contestações
class WalletView extends StatefulWidget {
  const WalletView({super.key});

  @override
  State<WalletView> createState() => _WalletViewState();
}

class _WalletViewState extends State<WalletView> {
  int _subViewIndex = 0; // 0 = Extrato Financeiro, 1 = Histórico de Corridas
  _WalletPeriodFilter _periodFilter = _WalletPeriodFilter.all;
  _WalletTypeFilter _typeFilter = _WalletTypeFilter.all;
  _HistoryStatusFilter _historyFilter = _HistoryStatusFilter.all;
  bool _isSyncingHistory = false;

  Future<void> _triggerHistorySync(OmniDriverProvider p) async {
    if (_isSyncingHistory) return;
    setState(() => _isSyncingHistory = true);
    try {
      await p.syncAndRecoverTripsFromHistory();
    } finally {
      if (mounted) {
        setState(() => _isSyncingHistory = false);
      }
    }
  }

  bool _isNonTerminalRecordStatus(String raw) {
    final up = raw.trim().toUpperCase();
    if (up.isEmpty) return false;
    return up != 'COMPLETED' && !up.startsWith('CANCEL');
  }

  String _activeTripPhaseLabel(TripStatus status) {
    switch (status) {
      case TripStatus.accepted:
      case TripStatus.driverEnRoute:
        return 'A CAMINHO DO EMBARQUE';
      case TripStatus.driverArrived:
        return 'NO LOCAL DE EMBARQUE';
      case TripStatus.boardingConfirmed:
        return 'EMBARQUE CONFIRMADO (PIN OK)';
      case TripStatus.tripInProgress:
        return 'VIAGEM EM ANDAMENTO';
      default:
        return 'CORRIDA ATIVA';
    }
  }

  String _formatDateTimeMs(int ms, {String fallback = ''}) {
    if (ms <= 0) return fallback.isNotEmpty ? fallback : 'Recente';
    final dt = DateTime.fromMillisecondsSinceEpoch(ms);
    final d = dt.day.toString().padLeft(2, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final y = dt.year.toString();
    final h = dt.hour.toString().padLeft(2, '0');
    final min = dt.minute.toString().padLeft(2, '0');
    return '$d/$m/$y $h:$min';
  }

  String _paymentLabel(String code) {
    switch (code.toUpperCase()) {
      case 'CASH':
        return 'DINHEIRO';
      case 'CREDIT_CARD':
        return 'CARTÃO';
      case 'WALLET':
        return 'CARTEIRA';
      case 'PIX':
      default:
        return 'PIX';
    }
  }

  bool _matchesPeriod(int createdAtMs) {
    if (_periodFilter == _WalletPeriodFilter.all) return true;
    if (createdAtMs <= 0) {
      // Transações legadas sem timestamp numérico aparecem apenas em 7d/30d/Tudo
      return _periodFilter != _WalletPeriodFilter.today;
    }
    final now = DateTime.now();
    final dt = DateTime.fromMillisecondsSinceEpoch(createdAtMs);
    switch (_periodFilter) {
      case _WalletPeriodFilter.today:
        return dt.year == now.year && dt.month == now.month && dt.day == now.day;
      case _WalletPeriodFilter.days7:
        return now.difference(dt).inDays < 7;
      case _WalletPeriodFilter.days30:
        return now.difference(dt).inDays < 30;
      case _WalletPeriodFilter.all:
        return true;
    }
  }

  bool _matchesType(WalletTransaction tx) {
    switch (_typeFilter) {
      case _WalletTypeFilter.all:
        return true;
      case _WalletTypeFilter.trips:
        return tx.type == 'TRIP_EARNING' || tx.type == 'TIP';
      case _WalletTypeFilter.cashFees:
        return tx.type == 'CASH_COMMISSION_DEBIT' || tx.type == 'PLATFORM_FEE';
      case _WalletTypeFilter.pix:
        return tx.type == 'PIX_WITHDRAWAL';
      case _WalletTypeFilter.bonus:
        return tx.type == 'BONUS' ||
            tx.type == 'PROMO_BONUS' ||
            tx.type == 'REFERRAL';
    }
  }

  Future<void> _openPixDialog(
      BuildContext context, OmniDriverProvider p) async {
    final amountCtrl = TextEditingController(
      text: p.driver.walletBalance.toStringAsFixed(2),
    );
    final keyCtrl = TextEditingController(
      text: p.driver.bankPayout?.pixKey ?? p.driver.cpf,
    );
    String keyType = p.driver.bankPayout?.pixKeyType ?? 'CPF';
    bool submitting = false;

    final createdTx = await showDialog<WalletTransaction?>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) => AlertDialog(
          backgroundColor: OmniTheme.slate950,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(22),
            side: BorderSide(color: OmniTheme.alpha(OmniTheme.neonCyan, 0.45)),
          ),
          title: const Text(
            'Saque Pix Imediato',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900),
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Saldo disponível: R\$ ${p.driver.walletBalance.toStringAsFixed(2)}',
                  style: const TextStyle(
                    fontSize: 12,
                    color: OmniTheme.neonEmerald,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  value: keyType,
                  dropdownColor: OmniTheme.slate900,
                  decoration:
                      const InputDecoration(labelText: 'Tipo de Chave Pix'),
                  items: const [
                    DropdownMenuItem(value: 'CPF', child: Text('CPF')),
                    DropdownMenuItem(value: 'EMAIL', child: Text('E-mail')),
                    DropdownMenuItem(value: 'PHONE', child: Text('Celular')),
                    DropdownMenuItem(
                        value: 'RANDOM', child: Text('Chave Aleatória')),
                  ],
                  onChanged: (v) {
                    if (v != null) setModalState(() => keyType = v);
                  },
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: keyCtrl,
                  decoration: const InputDecoration(labelText: 'Chave Pix'),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: amountCtrl,
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  style: OmniTheme.monoStyle(
                      fontSize: 18, color: OmniTheme.neonCyan),
                  decoration:
                      const InputDecoration(labelText: 'Valor do Saque (R\$)'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: submitting ? null : () => Navigator.of(ctx).pop(null),
              child: const Text('Cancelar',
                  style: TextStyle(color: OmniTheme.slate400)),
            ),
            ElevatedButton(
              onPressed: submitting
                  ? null
                  : () async {
                      setModalState(() => submitting = true);
                      final amount = double.tryParse(
                              amountCtrl.text.replaceAll(',', '.')) ??
                          0.0;
                      final ok = await p.requestPixWithdrawal(
                        amount: amount,
                        pixKey: keyCtrl.text.trim(),
                        keyType: keyType,
                      );
                      if (ctx.mounted) {
                        if (ok) {
                          final latestPix = p.transactions.firstWhere(
                            (t) => t.type == 'PIX_WITHDRAWAL',
                            orElse: () => WalletTransaction(
                              id: 'tx_pix_${DateTime.now().millisecondsSinceEpoch}',
                              title: 'Saque Pix Imediato ($keyType)',
                              type: 'PIX_WITHDRAWAL',
                              amount: -amount,
                              timestamp: _formatDateTimeMs(
                                  DateTime.now().millisecondsSinceEpoch),
                              status: 'COMPLETED',
                              createdAtMs:
                                  DateTime.now().millisecondsSinceEpoch,
                              pixKey: keyCtrl.text.trim(),
                              pixKeyType: keyType,
                              gatewayProvider: 'OMNI Pay • Liquidação Pix',
                            ),
                          );
                          Navigator.of(ctx).pop(latestPix);
                        } else {
                          setModalState(() => submitting = false);
                        }
                      }
                    },
              child: submitting
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('Transferir Agora'),
            ),
          ],
        ),
      ),
    );

    amountCtrl.dispose();
    keyCtrl.dispose();

    if (createdTx != null && context.mounted) {
      await _showPixReceiptModal(context, p, createdTx);
    }
  }

  Future<void> _showPixReceiptModal(
    BuildContext context,
    OmniDriverProvider p,
    WalletTransaction tx,
  ) async {
    final absAmount = tx.amount.abs();
    final dateLabel = _formatDateTimeMs(tx.createdAtMs, fallback: tx.timestamp);
    final pixKey = tx.pixKey ?? p.driver.bankPayout?.pixKey ?? p.driver.cpf;
    final pixKeyType = tx.pixKeyType ?? p.driver.bankPayout?.pixKeyType ?? 'PIX';
    final e2e = tx.endToEndId ?? 'E2E${tx.id}';
    final provider = tx.gatewayProvider ?? 'OMNI Pay • Liquidação Pix';

    final receiptText = [
      'COMPROVANTE DE TRANSFERÊNCIA PIX — OMNI PAY',
      'Valor: R\$ ${absAmount.toStringAsFixed(2)}',
      'Status: ${tx.status}',
      'Data/Hora: $dateLabel',
      'ID Transação: ${tx.id}',
      'Código E2E: $e2e',
      'Favorecido: ${p.driver.name}',
      'CPF: ${p.driver.cpf}',
      'Chave Pix ($pixKeyType): $pixKey',
      'Origem: $provider',
    ].join('\n');

    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: OmniTheme.slate950,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(22),
          side: BorderSide(color: OmniTheme.alpha(OmniTheme.neonEmerald, 0.55)),
        ),
        title: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(7),
              decoration: BoxDecoration(
                color: OmniTheme.alpha(OmniTheme.neonEmerald, 0.16),
                borderRadius: BorderRadius.circular(10),
              ),
              child: const Icon(Icons.verified_rounded,
                  size: 20, color: OmniTheme.neonEmerald),
            ),
            const SizedBox(width: 10),
            const Expanded(
              child: Text(
                'Comprovante de Saque Pix',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w900),
              ),
            ),
          ],
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: OmniTheme.alpha(OmniTheme.neonEmerald, 0.10),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                      color: OmniTheme.alpha(OmniTheme.neonEmerald, 0.35)),
                ),
                child: Column(
                  children: [
                    const Text(
                      'VALOR TRANSFERIDO',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w800,
                        color: OmniTheme.slate300,
                        letterSpacing: 0.6,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'R\$ ${absAmount.toStringAsFixed(2)}',
                      style: OmniTheme.monoStyle(
                        fontSize: 24,
                        color: OmniTheme.neonEmerald,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                    const SizedBox(height: 4),
                    OmniPillBadge(
                      text: tx.status == 'PROCESSING'
                          ? 'PROCESSANDO'
                          : 'LIQUIDADO VIA PIX',
                      color: OmniTheme.neonEmerald,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              _DetailRow(label: 'Favorecido', value: p.driver.name),
              _DetailRow(label: 'CPF', value: p.driver.cpf),
              _DetailRow(label: 'Tipo de Chave', value: pixKeyType),
              _DetailRow(label: 'Chave Pix', value: pixKey),
              const Divider(color: OmniTheme.slate800, height: 14),
              _DetailRow(label: 'Data / Hora', value: dateLabel),
              _DetailRow(label: 'ID Transação', value: tx.id, mono: true),
              _DetailRow(label: 'Código E2E', value: e2e, mono: true),
              _DetailRow(label: 'Processadora', value: provider),
            ],
          ),
        ),
        actions: [
          TextButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: receiptText));
              if (ctx.mounted) {
                ScaffoldMessenger.of(ctx).showSnackBar(
                  const SnackBar(
                    content: Text(
                        'Comprovante Pix copiado para a área de transferência!'),
                    duration: Duration(seconds: 2),
                  ),
                );
              }
            },
            icon: const Icon(Icons.copy_rounded,
                size: 16, color: OmniTheme.neonCyan),
            label: const Text('Copiar',
                style: TextStyle(color: OmniTheme.neonCyan)),
          ),
          ElevatedButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Fechar'),
          ),
        ],
      ),
    );
  }

  Future<void> _openDisputeDialog(
    BuildContext context,
    OmniDriverProvider p,
    CompletedTripRecord trip,
  ) async {
    const categories = <String>[
      'Pedágio não contabilizado',
      'Passageiro não pagou corrida em dinheiro',
      'Diferença de rota / km divergente',
      'Tempo de espera não computado',
      'Objeto esquecido / Ocorrência com passageiro',
      'Outro ajuste financeiro',
    ];
    String selectedCategory = categories.first;
    final descController = TextEditingController();
    bool sending = false;

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) => AlertDialog(
          backgroundColor: OmniTheme.slate950,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
            side: BorderSide(color: OmniTheme.alpha(OmniTheme.amber400, 0.55)),
          ),
          title: const Text(
            'Contestar / Solicitar Revisão',
            style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w900),
          ),
          content: SizedBox(
            width: 380,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Corrida #${trip.tripId} • ${trip.passengerName}',
                    style: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: OmniTheme.neonCyan,
                    ),
                  ),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<String>(
                    value: selectedCategory,
                    isExpanded: true,
                    dropdownColor: OmniTheme.slate900,
                    decoration: const InputDecoration(
                        labelText: 'Motivo da Solicitação'),
                    items: categories
                        .map((c) => DropdownMenuItem(
                              value: c,
                              child: Text(
                                c,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 12),
                              ),
                            ))
                        .toList(),
                    onChanged: (v) {
                      if (v != null) setModalState(() => selectedCategory = v);
                    },
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: descController,
                    maxLines: 3,
                    style: const TextStyle(fontSize: 12.5, color: Colors.white),
                    decoration: const InputDecoration(
                      labelText: 'Detalhes adicionais (opcional)',
                      hintText:
                          'Ex: Valor do pedágio da praça Km 42 foi R\$ 11,80...',
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: sending ? null : () => Navigator.of(ctx).pop(false),
              child: const Text('Voltar',
                  style: TextStyle(color: OmniTheme.slate400)),
            ),
            ElevatedButton(
              onPressed: sending
                  ? null
                  : () async {
                      setModalState(() => sending = true);
                      final res = await p.submitTripDispute(
                        tripId: trip.tripId,
                        category: selectedCategory,
                        description: descController.text,
                      );
                      if (ctx.mounted) Navigator.of(ctx).pop(res);
                    },
              style: ElevatedButton.styleFrom(
                backgroundColor: OmniTheme.amber400,
                foregroundColor: const Color(0xFF05080F),
              ),
              child: sending
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('Enviar Revisão',
                      style: TextStyle(fontWeight: FontWeight.w900)),
            ),
          ],
        ),
      ),
    );

    descController.dispose();

    if (ok == true && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Solicitação registrada com sucesso na central OMNI!'),
          duration: Duration(seconds: 2),
        ),
      );
    }
  }

  Future<void> _showTripDetailModal(
    BuildContext context,
    OmniDriverProvider p,
    CompletedTripRecord initialTrip,
  ) async {
    final shouldOpenDispute = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final trip = p.findTripRecord(initialTrip.tripId) ?? initialTrip;
        final isCancelled = trip.status == 'CANCELLED';
        final dateStr = _formatDateTimeMs(trip.finishedAtMs);

        return AlertDialog(
          backgroundColor: OmniTheme.slate950,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(22),
            side: BorderSide(
              color: OmniTheme.alpha(
                isCancelled ? OmniTheme.neonRose : OmniTheme.neonCyan,
                0.5,
              ),
            ),
          ),
          title: Row(
            children: [
              OmniPillBadge(
                text: isCancelled ? 'CANCELADA' : 'CONCLUÍDA',
                color: isCancelled ? OmniTheme.neonRose : OmniTheme.neonEmerald,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '#${trip.tripId}',
                  overflow: TextOverflow.ellipsis,
                  style: OmniTheme.monoStyle(
                      fontSize: 13,
                      color: Colors.white,
                      fontWeight: FontWeight.w800),
                ),
              ),
            ],
          ),
          content: SizedBox(
            width: 390,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _DetailRow(label: 'Data / Hora', value: dateStr),
                  _DetailRow(
                      label: 'Passageiro / Cliente', value: trip.passengerName),
                  _DetailRow(
                    label: 'Modalidade',
                    value:
                        '${trip.type == 'DELIVERY' ? 'Entrega OMNI' : 'Corrida'} • ${_paymentLabel(trip.paymentMethodCode)}',
                  ),
                  _DetailRow(
                    label: 'Distância / Tempo',
                    value:
                        '${trip.distanceKm.toStringAsFixed(1)} km • ${trip.estimatedMinutes} min'
                        '${trip.stopsCount > 0 ? ' • ${trip.stopsCount} parada(s)' : ''}',
                  ),
                  if (trip.passengerRatingGiven != null)
                    _DetailRow(
                      label: 'Sua Avaliação',
                      value: '${'★' * trip.passengerRatingGiven!} (${trip.passengerRatingGiven}/5)',
                    ),
                  const SizedBox(height: 8),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: OmniTheme.slate900,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: OmniTheme.slate800),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Origem: ${trip.originAddress}',
                          style: const TextStyle(
                              fontSize: 11, color: OmniTheme.slate300),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'Destino: ${trip.destinationAddress}',
                          style: const TextStyle(
                              fontSize: 11,
                              color: Colors.white,
                              fontWeight: FontWeight.w600),
                        ),
                      ],
                    ),
                  ),
                  if (isCancelled && (trip.cancelReason ?? '').isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: OmniTheme.alpha(OmniTheme.neonRose, 0.12),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                            color: OmniTheme.alpha(OmniTheme.neonRose, 0.35)),
                      ),
                      child: Text(
                        'Motivo do cancelamento: ${trip.cancelReason}',
                        style: const TextStyle(
                            fontSize: 11, color: OmniTheme.neonRose),
                      ),
                    ),
                  ],
                  if (!isCancelled) ...[
                    const SizedBox(height: 10),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: OmniTheme.slate900,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                            color:
                                OmniTheme.alpha(OmniTheme.neonEmerald, 0.35)),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'Composição Financeira',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w800,
                              color: Colors.white,
                            ),
                          ),
                          const SizedBox(height: 6),
                          _DetailRow(
                            label: 'Tarifa Base',
                            value: 'R\$ ${trip.fareTotal.toStringAsFixed(2)}',
                            mono: true,
                          ),
                          if (trip.waitingFee > 0)
                            _DetailRow(
                              label: 'Adicional de Espera',
                              value:
                                  '+R\$ ${trip.waitingFee.toStringAsFixed(2)}',
                              mono: true,
                              valueColor: OmniTheme.amber400,
                            ),
                          if (trip.tollFee > 0)
                            _DetailRow(
                              label: 'Pedágio Repassado',
                              value: '+R\$ ${trip.tollFee.toStringAsFixed(2)}',
                              mono: true,
                              valueColor: OmniTheme.neonCyan,
                            ),
                          if (trip.extraStopFee > 0)
                            _DetailRow(
                              label: 'Parada Extra',
                              value:
                                  '+R\$ ${trip.extraStopFee.toStringAsFixed(2)}',
                              mono: true,
                              valueColor: OmniTheme.amber400,
                            ),
                          _DetailRow(
                            label: 'Taxa OMNI',
                            value:
                                '-R\$ ${trip.platformFee.toStringAsFixed(2)}',
                            mono: true,
                            valueColor: OmniTheme.neonRose,
                          ),
                          const Divider(color: OmniTheme.slate800, height: 10),
                          if (trip.cashCollectedByDriver)
                            _DetailRow(
                              label: 'Cobrado em Dinheiro',
                              value:
                                  'R\$ ${trip.effectiveGrossFare.toStringAsFixed(2)}',
                              mono: true,
                              valueColor: OmniTheme.amber400,
                            ),
                          _DetailRow(
                            label: 'Ganho Líquido',
                            value: 'R\$ ${trip.netEarnings.toStringAsFixed(2)}',
                            mono: true,
                            valueColor: OmniTheme.neonEmerald,
                          ),
                        ],
                      ),
                    ),
                  ],
                  if ((trip.deliveryRecipientName ?? '').isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text(
                      'Recebedor: ${trip.deliveryRecipientName}'
                      '${(trip.deliveryRecipientDocument ?? '').isNotEmpty ? ' (${trip.deliveryRecipientDocument})' : ''}',
                      style: const TextStyle(
                          fontSize: 11, color: OmniTheme.slate300),
                    ),
                  ],
                  if (trip.disputeStatus != null) ...[
                    const SizedBox(height: 10),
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
                            'Revisão ${trip.disputeTicketId ?? ''} • ${trip.disputeStatus}',
                            style: const TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w900,
                              color: OmniTheme.amber400,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            trip.disputeCategory ?? '',
                            style: const TextStyle(
                                fontSize: 11, color: Colors.white),
                          ),
                          if ((trip.disputeNote ?? '').isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(top: 3),
                              child: Text(
                                trip.disputeNote!,
                                style: const TextStyle(
                                    fontSize: 10.5, color: OmniTheme.slate300),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            if (trip.disputeStatus == null)
              TextButton.icon(
                onPressed: () => Navigator.of(ctx).pop(true),
                icon: const Icon(Icons.support_agent_rounded,
                    size: 16, color: OmniTheme.amber400),
                label: const Text('Contestar / Ajuda',
                    style: TextStyle(color: OmniTheme.amber400)),
              ),
            ElevatedButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Fechar'),
            ),
          ],
        );
      },
    );

    if (shouldOpenDispute == true && context.mounted) {
      await _openDisputeDialog(context, p, initialTrip);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.watch<OmniDriverProvider>();
    final driver = p.driver;

    final filteredTransactions = p.transactions
        .where((tx) => _matchesPeriod(tx.createdAtMs) && _matchesType(tx))
        .toList();

    double periodTripGrossNet = 0.0;
    double periodPixOut = 0.0;
    double periodCashFees = 0.0;
    for (final tx in p.transactions.where((t) => _matchesPeriod(t.createdAtMs))) {
      if (tx.type == 'PIX_WITHDRAWAL') {
        periodPixOut += tx.amount.abs();
      } else if (tx.type == 'CASH_COMMISSION_DEBIT' ||
          tx.type == 'PLATFORM_FEE') {
        periodCashFees += tx.amount.abs();
      } else if (tx.amount > 0) {
        periodTripGrossNet += tx.amount;
      }
    }

    final filteredHistory = p.tripHistory.where((rec) {
      switch (_historyFilter) {
        case _HistoryStatusFilter.completed:
          return rec.status == 'COMPLETED';
        case _HistoryStatusFilter.cancelled:
          return rec.status == 'CANCELLED';
        case _HistoryStatusFilter.disputed:
          return rec.disputeStatus != null;
        case _HistoryStatusFilter.all:
          return true;
      }
    }).toList();

    final openDisputesCount =
        p.tripHistory.where((r) => r.disputeStatus != null).length;

    return ListView(
      padding: const EdgeInsets.all(14),
      children: [
        // Seletor Extrato x Histórico de Corridas
        Container(
          padding: const EdgeInsets.all(4),
          decoration: BoxDecoration(
            color: OmniTheme.slate900,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: OmniTheme.slate800),
          ),
          child: Row(
            children: [
              Expanded(
                child: _SegmentButton(
                  label: 'Extrato Financeiro',
                  icon: Icons.account_balance_wallet_rounded,
                  selected: _subViewIndex == 0,
                  onTap: () => setState(() => _subViewIndex = 0),
                ),
              ),
              Expanded(
                child: _SegmentButton(
                  label: openDisputesCount > 0
                      ? 'Corridas (${p.tripHistory.length}) • $openDisputesCount'
                      : 'Corridas (${p.tripHistory.length})',
                  icon: Icons.history_rounded,
                  selected: _subViewIndex == 1,
                  onTap: () {
                    setState(() => _subViewIndex = 1);
                    unawaited(_triggerHistorySync(p));
                  },
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),

        if (_subViewIndex == 0) ...[
          // Card Principal Saldo OMNI Pay
          Container(
            padding: const EdgeInsets.all(18),
            decoration: OmniTheme.neonCardDecoration(active: true),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Row(
                  children: [
                    OmniPillBadge(
                      text: 'OMNI PAY • LIQUIDAÇÃO PIX 24H',
                      color: OmniTheme.neonCyan,
                      icon: Icons.qr_code_2_rounded,
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                const Text(
                  'Saldo Disponível para Saque',
                  style: TextStyle(fontSize: 12, color: OmniTheme.slate400),
                ),
                const SizedBox(height: 4),
                Text(
                  'R\$ ${driver.walletBalance.toStringAsFixed(2)}',
                  style: OmniTheme.monoStyle(
                    fontSize: 30,
                    color: OmniTheme.neonEmerald,
                    fontWeight: FontWeight.w900,
                  ),
                ),
                const SizedBox(height: 14),
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton.icon(
                    onPressed: () => _openPixDialog(context, p),
                    icon: const Icon(Icons.bolt_rounded, size: 18),
                    label: const Text('SAQUE PIX IMEDIATO'),
                    style: ElevatedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 14),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),

          // 3 Métricas Diárias
          Row(
            children: [
              Expanded(
                child: _MetricBox(
                  label: 'Ganhos Hoje',
                  value: 'R\$ ${driver.todayEarnings.toStringAsFixed(2)}',
                  color: OmniTheme.neonEmerald,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _MetricBox(
                  label: 'Corridas Hoje',
                  value: '${driver.todayTripsCount}',
                  color: OmniTheme.neonCyan,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _MetricBox(
                  label: 'Tempo Online',
                  value: '${driver.onlineHoursToday.toStringAsFixed(1)}h',
                  color: OmniTheme.amber400,
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),

          // Filtros de Período
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: _WalletPeriodFilter.values.map((pf) {
                final sel = _periodFilter == pf;
                return Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ChoiceChip(
                    label: Text(
                      pf.label,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                        color: sel ? const Color(0xFF05080F) : OmniTheme.slate300,
                      ),
                    ),
                    selected: sel,
                    selectedColor: OmniTheme.neonCyan,
                    backgroundColor: OmniTheme.slate900,
                    onSelected: (_) => setState(() => _periodFilter = pf),
                  ),
                );
              }).toList(),
            ),
          ),
          const SizedBox(height: 8),

          // Resumo Financeiro do Período
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: OmniTheme.bgCard,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: OmniTheme.slate800),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Resumo (${_periodFilter.label})',
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w800,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: _SummaryMini(
                        label: 'Entradas',
                        value: '+R\$ ${periodTripGrossNet.toStringAsFixed(2)}',
                        color: OmniTheme.neonEmerald,
                      ),
                    ),
                    Expanded(
                      child: _SummaryMini(
                        label: 'Taxas Espécie',
                        value: '-R\$ ${periodCashFees.toStringAsFixed(2)}',
                        color: OmniTheme.amber400,
                      ),
                    ),
                    Expanded(
                      child: _SummaryMini(
                        label: 'Saques Pix',
                        value: '-R\$ ${periodPixOut.toStringAsFixed(2)}',
                        color: OmniTheme.sky400,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),

          // Filtros por Tipo de Lançamento
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: _WalletTypeFilter.values.map((tf) {
                final sel = _typeFilter == tf;
                return Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: FilterChip(
                    label: Text(
                      tf.label,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                        color: sel ? Colors.white : OmniTheme.slate400,
                      ),
                    ),
                    selected: sel,
                    selectedColor: OmniTheme.alpha(OmniTheme.neonEmerald, 0.25),
                    checkmarkColor: OmniTheme.neonEmerald,
                    backgroundColor: OmniTheme.slate900,
                    side: BorderSide(
                      color: sel ? OmniTheme.neonEmerald : OmniTheme.slate800,
                    ),
                    onSelected: (_) => setState(() => _typeFilter = tf),
                  ),
                );
              }).toList(),
            ),
          ),
          const SizedBox(height: 10),

          Row(
            children: [
              const Text(
                'Movimentações',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w800,
                  color: Colors.white,
                ),
              ),
              const Spacer(),
              Text(
                '${filteredTransactions.length} registro(s)',
                style:
                    const TextStyle(fontSize: 11, color: OmniTheme.slate400),
              ),
            ],
          ),
          const SizedBox(height: 8),

          if (filteredTransactions.isEmpty)
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: OmniTheme.bgCard,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: OmniTheme.slate800),
              ),
              child: const Text(
                'Nenhuma movimentação encontrada para os filtros selecionados.',
                style: TextStyle(fontSize: 12, color: OmniTheme.slate400),
              ),
            )
          else
            ...filteredTransactions.map((tx) {
              final isPositive = tx.amount >= 0;
              final isPix = tx.type == 'PIX_WITHDRAWAL';
              final linkedTrip =
                  tx.tripId != null ? p.findTripRecord(tx.tripId!) : null;
              final canOpenModal = isPix || linkedTrip != null;
              final dateLabel = tx.createdAtMs > 0
                  ? _formatDateTimeMs(tx.createdAtMs, fallback: tx.timestamp)
                  : tx.timestamp;

              return InkWell(
                borderRadius: BorderRadius.circular(14),
                onTap: !canOpenModal
                    ? null
                    : () {
                        if (isPix) {
                          _showPixReceiptModal(context, p, tx);
                        } else if (linkedTrip != null) {
                          _showTripDetailModal(context, p, linkedTrip);
                        }
                      },
                child: Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: OmniTheme.bgCard,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: isPix
                          ? OmniTheme.alpha(OmniTheme.neonCyan, 0.3)
                          : OmniTheme.slate800,
                    ),
                  ),
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: OmniTheme.alpha(
                            isPositive
                                ? OmniTheme.neonEmerald
                                : isPix
                                    ? OmniTheme.neonCyan
                                    : OmniTheme.amber400,
                            0.14,
                          ),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Icon(
                          isPix
                              ? Icons.receipt_long_rounded
                              : isPositive
                                  ? Icons.arrow_downward_rounded
                                  : Icons.arrow_upward_rounded,
                          size: 16,
                          color: isPositive
                              ? OmniTheme.neonEmerald
                              : isPix
                                  ? OmniTheme.neonCyan
                                  : OmniTheme.amber400,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              tx.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                                color: Colors.white,
                              ),
                            ),
                            if ((tx.description ?? '').isNotEmpty)
                              Text(
                                tx.description!,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontSize: 10.5, color: OmniTheme.slate300),
                              ),
                            Row(
                              children: [
                                Text(
                                  dateLabel,
                                  style: const TextStyle(
                                      fontSize: 10, color: OmniTheme.slate400),
                                ),
                                if (isPix) ...[
                                  const SizedBox(width: 6),
                                  const Text(
                                    '• Toque p/ comprovante',
                                    style: TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.w700,
                                      color: OmniTheme.neonCyan,
                                    ),
                                  ),
                                ] else if (linkedTrip != null) ...[
                                  const SizedBox(width: 6),
                                  const Text(
                                    '• Detalhes / Ajuda',
                                    style: TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.w700,
                                      color: OmniTheme.sky400,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        '${isPositive ? '+' : ''}R\$ ${tx.amount.toStringAsFixed(2)}',
                        style: OmniTheme.monoStyle(
                          fontSize: 13,
                          color: isPositive
                              ? OmniTheme.neonEmerald
                              : OmniTheme.rose500,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                    ],
                  ),
                ),
              );
            }),
        ] else ...[
          // SUB-VIEW 1: HISTÓRICO COMPLETO DE CORRIDAS + RECUPERAÇÃO ATIVA
          Row(
            children: [
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: _HistoryStatusFilter.values.map((hf) {
                      final sel = _historyFilter == hf;
                      return Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: ChoiceChip(
                          label: Text(
                            hf.label,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w800,
                              color: sel ? const Color(0xFF05080F) : OmniTheme.slate300,
                            ),
                          ),
                          selected: sel,
                          selectedColor: OmniTheme.neonCyan,
                          backgroundColor: OmniTheme.slate900,
                          onSelected: (_) => setState(() => _historyFilter = hf),
                        ),
                      );
                    }).toList(),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              TextButton.icon(
                onPressed: _isSyncingHistory ? null : () => _triggerHistorySync(p),
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  backgroundColor: OmniTheme.slate900,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                    side: BorderSide(
                      color: OmniTheme.alpha(OmniTheme.neonCyan, 0.35),
                    ),
                  ),
                ),
                icon: _isSyncingHistory
                    ? const SizedBox(
                        width: 13,
                        height: 13,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: OmniTheme.neonCyan,
                        ),
                      )
                    : const Icon(Icons.sync_rounded,
                        size: 15, color: OmniTheme.neonCyan),
                label: Text(
                  _isSyncingHistory ? 'Sincr...' : 'Sincronizar',
                  style: const TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    color: OmniTheme.neonCyan,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),

          if (p.activeTrip != null &&
              p.activeTrip!.status != TripStatus.completed &&
              p.activeTrip!.status != TripStatus.cancelled) ...[
            Builder(
              builder: (_) {
                final active = p.activeTrip!;
                return Container(
                  margin: const EdgeInsets.only(bottom: 12),
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: OmniTheme.alpha(OmniTheme.neonCyan, 0.08),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: OmniTheme.alpha(OmniTheme.neonCyan, 0.65),
                      width: 1.5,
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          OmniPillBadge(
                            text: 'CORRIDA ATIVA • ${_activeTripPhaseLabel(active.status)}',
                            color: OmniTheme.neonCyan,
                            icon: Icons.directions_car_filled_rounded,
                          ),
                          const Spacer(),
                          Text(
                            'R\$ ${active.driverNetEarnings.toStringAsFixed(2)}',
                            style: OmniTheme.monoStyle(
                              fontSize: 15,
                              color: OmniTheme.neonEmerald,
                              fontWeight: FontWeight.w900,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'Passageiro: ${active.passenger.name} • #${active.tripId}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w800,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'De: ${active.origin.address}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 11, color: OmniTheme.slate300),
                      ),
                      Text(
                        'Para: ${active.destination.address}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 11, color: OmniTheme.slate200),
                      ),
                      const SizedBox(height: 10),
                      SizedBox(
                        width: double.infinity,
                        child: ElevatedButton.icon(
                          onPressed: () => p.resumeRecoveredActiveTrip(),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: OmniTheme.neonCyan,
                            foregroundColor: const Color(0xFF05080F),
                            padding: const EdgeInsets.symmetric(vertical: 11),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          icon: const Icon(Icons.play_arrow_rounded, size: 18),
                          label: const Text(
                            'RETOMAR CORRIDA NO MAPA',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w900,
                              letterSpacing: 0.4,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ],

          if (filteredHistory.isEmpty)
            Container(
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(
                color: OmniTheme.bgCard,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: OmniTheme.slate800),
              ),
              child: const Text(
                'Nenhuma corrida ou entrega registrada neste filtro ainda. Ao concluir ou cancelar corridas, o histórico completo com recibo e suporte ficará salvo aqui.',
                style: TextStyle(fontSize: 12, color: OmniTheme.slate400),
              ),
            )
          else
            ...filteredHistory.map((trip) {
              final isCancelled = trip.status.toUpperCase().startsWith('CANCEL');
              final isInProgressRecord = _isNonTerminalRecordStatus(trip.status);
              final hasDispute = trip.disputeStatus != null;

              return InkWell(
                borderRadius: BorderRadius.circular(14),
                onTap: () {
                  if (isInProgressRecord) {
                    unawaited(
                      p.syncAndRecoverTripsFromHistory().then((ok) {
                        if (ok) {
                          p.resumeRecoveredActiveTrip();
                        }
                      }),
                    );
                    return;
                  }
                  _showTripDetailModal(context, p, trip);
                },
                child: Container(
                  margin: const EdgeInsets.only(bottom: 10),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: OmniTheme.bgCard,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: isInProgressRecord
                          ? OmniTheme.alpha(OmniTheme.neonCyan, 0.70)
                          : hasDispute
                              ? OmniTheme.alpha(OmniTheme.amber400, 0.55)
                              : isCancelled
                                  ? OmniTheme.alpha(OmniTheme.neonRose, 0.35)
                                  : OmniTheme.slate800,
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          OmniPillBadge(
                            text: isInProgressRecord
                                ? 'EM ANDAMENTO'
                                : isCancelled
                                    ? 'CANCELADA'
                                    : (trip.type == 'DELIVERY'
                                        ? 'ENTREGA'
                                        : 'CORRIDA'),
                            color: isInProgressRecord
                                ? OmniTheme.neonCyan
                                : isCancelled
                                    ? OmniTheme.neonRose
                                    : OmniTheme.neonEmerald,
                          ),
                          const SizedBox(width: 6),
                          OmniPillBadge(
                            text: _paymentLabel(trip.paymentMethodCode),
                            color: trip.paymentMethodCode == 'CASH'
                                ? OmniTheme.amber400
                                : OmniTheme.sky400,
                          ),
                          const Spacer(),
                          Text(
                            isCancelled
                                ? 'R\$ 0,00'
                                : 'R\$ ${trip.netEarnings.toStringAsFixed(2)}',
                            style: OmniTheme.monoStyle(
                              fontSize: 14.5,
                              color: isCancelled
                                  ? OmniTheme.slate400
                                  : OmniTheme.neonEmerald,
                              fontWeight: FontWeight.w900,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              '${trip.passengerName} • ${_formatDateTimeMs(trip.finishedAtMs)}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: Colors.white,
                              ),
                            ),
                          ),
                          if (trip.passengerRatingGiven != null)
                            Row(
                              children: [
                                const Icon(Icons.star_rounded,
                                    size: 13, color: OmniTheme.amber400),
                                const SizedBox(width: 2),
                                Text(
                                  '${trip.passengerRatingGiven}',
                                  style: const TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                      color: OmniTheme.amber400),
                                ),
                              ],
                            ),
                        ],
                      ),
                      const SizedBox(height: 5),
                      Text(
                        'De: ${trip.originAddress}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 11, color: OmniTheme.slate400),
                      ),
                      Text(
                        'Para: ${trip.destinationAddress}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 11, color: OmniTheme.slate200),
                      ),
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          Text(
                            '${trip.distanceKm.toStringAsFixed(1)} km • ${trip.estimatedMinutes} min'
                            '${trip.stopsCount > 0 ? ' • ${trip.stopsCount} parada(s)' : ''}',
                            style: const TextStyle(
                                fontSize: 10.5, color: OmniTheme.slate400),
                          ),
                          const Spacer(),
                          if (isInProgressRecord)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 8, vertical: 3),
                              decoration: BoxDecoration(
                                color:
                                    OmniTheme.alpha(OmniTheme.neonCyan, 0.16),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: const Text(
                                'Retomar Tratamento ›',
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w800,
                                  color: OmniTheme.neonCyan,
                                ),
                              ),
                            )
                          else if (hasDispute)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 7, vertical: 3),
                              decoration: BoxDecoration(
                                color:
                                    OmniTheme.alpha(OmniTheme.amber400, 0.16),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Text(
                                'Chamado ${trip.disputeTicketId ?? ''}',
                                style: const TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w800,
                                  color: OmniTheme.amber400,
                                ),
                              ),
                            )
                          else
                            const Text(
                              'Recibo & Ajuda ›',
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                                color: OmniTheme.neonCyan,
                              ),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              );
            }),
        ],
      ],
    );
  }
}

class _SegmentButton extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  const _SegmentButton({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 8),
        decoration: BoxDecoration(
          color: selected ? OmniTheme.neonCyan : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              icon,
              size: 15,
              color: selected ? const Color(0xFF05080F) : OmniTheme.slate400,
            ),
            const SizedBox(width: 5),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w800,
                  color:
                      selected ? const Color(0xFF05080F) : OmniTheme.slate300,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MetricBox extends StatelessWidget {
  final String label;
  final String value;
  final Color color;

  const _MetricBox({
    required this.label,
    required this.value,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: OmniTheme.bgCard,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: OmniTheme.slate800),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 10, color: OmniTheme.slate400),
          ),
          const SizedBox(height: 4),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: OmniTheme.monoStyle(
              fontSize: 13.5,
              color: color,
              fontWeight: FontWeight.w900,
            ),
          ),
        ],
      ),
    );
  }
}

class _SummaryMini extends StatelessWidget {
  final String label;
  final String value;
  final Color color;

  const _SummaryMini({
    required this.label,
    required this.value,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(fontSize: 10, color: OmniTheme.slate400),
        ),
        const SizedBox(height: 2),
        Text(
          value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: OmniTheme.monoStyle(
            fontSize: 12,
            color: color,
            fontWeight: FontWeight.w800,
          ),
        ),
      ],
    );
  }
}

class _DetailRow extends StatelessWidget {
  final String label;
  final String value;
  final bool mono;
  final Color valueColor;

  const _DetailRow({
    required this.label,
    required this.value,
    this.mono = false,
    this.valueColor = Colors.white,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2.5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            flex: 4,
            child: Text(
              label,
              style: const TextStyle(fontSize: 11, color: OmniTheme.slate400),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            flex: 5,
            child: Text(
              value,
              textAlign: TextAlign.right,
              style: mono
                  ? OmniTheme.monoStyle(
                      fontSize: 11.5,
                      color: valueColor,
                      fontWeight: FontWeight.w800,
                    )
                  : TextStyle(
                      fontSize: 11.5,
                      color: valueColor,
                      fontWeight: FontWeight.w600,
                    ),
            ),
          ),
        ],
      ),
    );
  }
}
