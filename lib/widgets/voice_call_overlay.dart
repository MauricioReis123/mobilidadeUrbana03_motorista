import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../config/omni_theme.dart';
import '../providers/omni_driver_provider.dart';
import '../services/voice_call_service.dart';

/// Camada Global de Ligação Telefônica em Tempo Real (WebRTC + Firebase RTDB):
/// 1) Quando `isRingingIncoming == true`, exibe Modal Profissional em Tela Cheia com toque contínuo
///    e botões de Atender (Viva-Voz), Recusar (envia evento ao passageiro) e Abrir Chat.
/// 2) Quando em chamada ativa (`calling` / `connecting` / `connected`), exibe barra flutuante fora do chat.
class VoiceCallOverlay extends StatefulWidget {
  const VoiceCallOverlay({super.key});

  @override
  State<VoiceCallOverlay> createState() => _VoiceCallOverlayState();
}

class _VoiceCallOverlayState extends State<VoiceCallOverlay>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulseCtrl;

  @override
  void initState() {
    super.initState();
    _pulseCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1100),
    )..repeat(reverse: true);
  }

  @override
  void dispose() {
    _pulseCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = context.watch<OmniDriverProvider>();
    final callSvc = p.voiceCallService;

    if (!callSvc.hasActiveCallUi) {
      return const SizedBox.shrink();
    }

    // Modal completo e prioritário quando o passageiro está ligando (aparece em qualquer tela/aba, inclusive com chat ou modais abertos)
    if (callSvc.isRingingIncoming) {
      return SizedBox.expand(
        child: Material(
          color: OmniTheme.alpha(const Color(0xFF030712), 0.90),
          child: SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
                child: Container(
                  width: double.infinity,
                  constraints: const BoxConstraints(maxWidth: 420),
                  padding: const EdgeInsets.fromLTRB(20, 24, 20, 22),
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        OmniTheme.slate950,
                        OmniTheme.alpha(const Color(0xFF062922), 0.96),
                      ],
                    ),
                    borderRadius: BorderRadius.circular(26),
                    border: Border.all(
                      color: OmniTheme.alpha(OmniTheme.neonEmerald, 0.72),
                      width: 1.8,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: OmniTheme.alpha(OmniTheme.neonEmerald, 0.28),
                        blurRadius: 30,
                        spreadRadius: 2,
                      ),
                    ],
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      OmniPillBadge(
                        text: 'CHAMADA RECEBIDA · TEMPO REAL',
                        color: OmniTheme.amber400,
                      ),
                      const SizedBox(height: 18),
                      AnimatedBuilder(
                        animation: _pulseCtrl,
                        builder: (_, child) {
                          final scale = 1.0 + (_pulseCtrl.value * 0.14);
                          final glow = 0.18 + (_pulseCtrl.value * 0.25);
                          return Transform.scale(
                            scale: scale,
                            child: Container(
                              width: 92,
                              height: 92,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: OmniTheme.alpha(
                                  OmniTheme.neonEmerald,
                                  glow,
                                ),
                                border: Border.all(
                                  color: OmniTheme.neonEmerald,
                                  width: 2.2,
                                ),
                              ),
                              child: child,
                            ),
                          );
                        },
                        child: const Icon(
                          Icons.phone_in_talk_rounded,
                          color: OmniTheme.neonEmerald,
                          size: 42,
                        ),
                      ),
                      const SizedBox(height: 18),
                      Text(
                        callSvc.passengerName,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.w900,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        callSvc.passengerPhoneMasked.isNotEmpty
                            ? 'Passageiro • ${callSvc.passengerPhoneMasked}'
                            : 'Passageiro chamando em viva-voz pelo app',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: OmniTheme.slate300,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: OmniTheme.alpha(OmniTheme.slate900, 0.9),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: OmniTheme.slate700),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.graphic_eq_rounded,
                              size: 16,
                              color: OmniTheme.amber400,
                            ),
                            const SizedBox(width: 8),
                            Flexible(
                              child: Text(
                                callSvc.tripId.isNotEmpty &&
                                        callSvc.tripId != 'chat_direto'
                                    ? 'Corrida #${callSvc.tripId} • Áudio WebRTC HD'
                                    : 'Áudio WebRTC em tempo real • Viva-Voz',
                                style: OmniTheme.monoStyle(
                                  fontSize: 11,
                                  color: OmniTheme.neonCyan,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 24),
                      Row(
                        children: [
                          Expanded(
                            child: SizedBox(
                              height: 54,
                              child: OutlinedButton.icon(
                                onPressed: () => callSvc.rejectIncomingCall(),
                                style: OutlinedButton.styleFrom(
                                  backgroundColor:
                                      OmniTheme.alpha(OmniTheme.rose500, 0.14),
                                  side: const BorderSide(
                                    color: OmniTheme.rose500,
                                    width: 1.6,
                                  ),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(16),
                                  ),
                                ),
                                icon: const Icon(
                                  Icons.call_end_rounded,
                                  size: 20,
                                  color: OmniTheme.rose500,
                                ),
                                label: const Text(
                                  'Recusar',
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w900,
                                    color: OmniTheme.rose500,
                                  ),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            flex: 2,
                            child: SizedBox(
                              height: 54,
                              child: ElevatedButton.icon(
                                onPressed: () => callSvc.acceptIncomingCall(),
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: OmniTheme.neonEmerald,
                                  foregroundColor: const Color(0xFF05080F),
                                  elevation: 6,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(16),
                                  ),
                                ),
                                icon: const Icon(Icons.call_rounded, size: 22),
                                label: const Text(
                                  'Atender Viva-Voz',
                                  style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w900,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      if (p.activeTrip != null) ...[
                        const SizedBox(height: 12),
                        TextButton.icon(
                          onPressed: () => p.setChatOpen(true),
                          icon: const Icon(
                            Icons.chat_bubble_outline_rounded,
                            size: 16,
                            color: OmniTheme.neonCyan,
                          ),
                          label: const Text(
                            'Ver mensagens do chat',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: OmniTheme.neonCyan,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    if (p.chatOpen) {
      return const SizedBox.shrink();
    }

    final status = callSvc.status;
    final Color accent = status == OmniVoiceCallStatus.error
        ? OmniTheme.rose500
        : status == OmniVoiceCallStatus.calling
            ? OmniTheme.amber400
            : OmniTheme.neonEmerald;

    return SafeArea(
      bottom: false,
      child: Align(
        alignment: Alignment.topCenter,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 66, 12, 0),
          child: Material(
            color: Colors.transparent,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: OmniTheme.alpha(OmniTheme.slate950, 0.96),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                    color: OmniTheme.alpha(accent, 0.78), width: 1.4),
                boxShadow: [
                  BoxShadow(
                    color: OmniTheme.alpha(Colors.black, 0.65),
                    blurRadius: 18,
                  ),
                  BoxShadow(
                    color: OmniTheme.alpha(accent, 0.22),
                    blurRadius: 12,
                  ),
                ],
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          color: OmniTheme.alpha(accent, 0.18),
                          shape: BoxShape.circle,
                        ),
                        child: Icon(
                          status == OmniVoiceCallStatus.connected
                              ? Icons.phone_in_talk_rounded
                              : Icons.call_rounded,
                          color: accent,
                          size: 19,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              callSvc.passengerName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w900,
                                color: Colors.white,
                              ),
                            ),
                            Text(
                              status == OmniVoiceCallStatus.connected
                                  ? 'Viva-Voz WebRTC • ${callSvc.formattedDuration}'
                                  : callSvc.statusLabel,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: accent,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (status == OmniVoiceCallStatus.connected)
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 7, vertical: 3),
                          decoration: BoxDecoration(
                            color: OmniTheme.alpha(OmniTheme.neonEmerald, 0.15),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: OmniTheme.alpha(OmniTheme.neonEmerald, 0.5),
                            ),
                          ),
                          child: Text(
                            callSvc.formattedDuration,
                            style: OmniTheme.monoStyle(
                              fontSize: 11,
                              color: OmniTheme.neonEmerald,
                              fontWeight: FontWeight.w900,
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  if (callSvc.isInLiveCall)
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: () => callSvc.toggleSpeakerphone(),
                            style: OutlinedButton.styleFrom(
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 6),
                              side: BorderSide(
                                color: callSvc.speakerphoneEnabled
                                    ? OmniTheme.neonEmerald
                                    : OmniTheme.slate700,
                              ),
                            ),
                            icon: Icon(
                              callSvc.speakerphoneEnabled
                                  ? Icons.volume_up_rounded
                                  : Icons.hearing_rounded,
                              size: 15,
                              color: callSvc.speakerphoneEnabled
                                  ? OmniTheme.neonEmerald
                                  : OmniTheme.slate300,
                            ),
                            label: Text(
                              callSvc.speakerphoneEnabled
                                  ? 'Viva-Voz'
                                  : 'Fone',
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w800,
                                color: callSvc.speakerphoneEnabled
                                    ? OmniTheme.neonEmerald
                                    : OmniTheme.slate300,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: () => callSvc.toggleMute(),
                            style: OutlinedButton.styleFrom(
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 6),
                              side: BorderSide(
                                color: callSvc.micMuted
                                    ? OmniTheme.amber400
                                    : OmniTheme.slate700,
                              ),
                            ),
                            icon: Icon(
                              callSvc.micMuted
                                  ? Icons.mic_off_rounded
                                  : Icons.mic_rounded,
                              size: 15,
                              color: callSvc.micMuted
                                  ? OmniTheme.amber400
                                  : OmniTheme.slate300,
                            ),
                            label: Text(
                              callSvc.micMuted ? 'Mudo' : 'Mic ON',
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w800,
                                color: callSvc.micMuted
                                    ? OmniTheme.amber400
                                    : OmniTheme.slate300,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        IconButton(
                          tooltip: 'Voltar ao Chat',
                          onPressed: () => p.setChatOpen(true),
                          style: IconButton.styleFrom(
                            backgroundColor: OmniTheme.slate900,
                            side: const BorderSide(color: OmniTheme.slate700),
                          ),
                          icon: const Icon(Icons.chat_bubble_outline_rounded,
                              size: 16, color: OmniTheme.neonCyan),
                        ),
                        const SizedBox(width: 6),
                        IconButton(
                          tooltip: 'Desligar Ligação',
                          onPressed: () => callSvc.endCall(),
                          style: IconButton.styleFrom(
                            backgroundColor: OmniTheme.rose500,
                            foregroundColor: Colors.white,
                          ),
                          icon: const Icon(Icons.call_end_rounded, size: 17),
                        ),
                      ],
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
