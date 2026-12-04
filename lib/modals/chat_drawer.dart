import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../config/omni_theme.dart';
import '../providers/omni_driver_provider.dart';
import '../services/voice_call_service.dart';

/// Gaveta de Chat Seguro Mascarado Motorista <-> Passageiro — 1:1 com ChatDrawer.tsx
class ChatDrawerModal extends StatefulWidget {
  const ChatDrawerModal({super.key});

  @override
  State<ChatDrawerModal> createState() => _ChatDrawerModalState();
}

class _ChatDrawerModalState extends State<ChatDrawerModal> {
  final TextEditingController _msgController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  int _lastMsgCount = 0;

  static const List<String> _quickReplies = [
    'Já estou a caminho!',
    'Cheguei no ponto de embarque.',
    'Estou aguardando com o pisca-alerta ligado.',
    'Tudo certo com o trajeto!',
  ];

  @override
  void dispose() {
    _msgController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _scrollToBottom() {
    if (!_scrollController.hasClients) return;
    _scrollController.animateTo(
      _scrollController.position.maxScrollExtent,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOut,
    );
  }

  void _send(OmniDriverProvider p, String text) {
    if (text.trim().isEmpty) return;
    p.sendChatMessage(text);
    _msgController.clear();
    WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToBottom());
  }

  @override
  Widget build(BuildContext context) {
    final p = context.watch<OmniDriverProvider>();
    if (!p.chatOpen) {
      _lastMsgCount = 0;
      return const SizedBox.shrink();
    }

    if (p.chatMessages.length != _lastMsgCount) {
      _lastMsgCount = p.chatMessages.length;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _scrollToBottom();
        if (p.unreadChatCount > 0) {
          p.markChatMessagesRead();
        }
      });
    }

    final callSvc = p.voiceCallService;
    final passengerPhone = (p.activeTrip?.passenger.phoneMasked ?? '').trim();

    return Material(
      color: OmniTheme.alpha(Colors.black, 0.78),
      child: Align(
        alignment: Alignment.bottomCenter,
        child: Container(
          constraints: BoxConstraints(
            maxWidth: 520,
            maxHeight: MediaQuery.of(context).size.height * 0.78,
          ),
          decoration: BoxDecoration(
            color: OmniTheme.slate950,
            borderRadius:
                const BorderRadius.vertical(top: Radius.circular(24)),
            border: Border.all(
                color: OmniTheme.alpha(OmniTheme.neonCyan, 0.4)),
          ),
          child: SafeArea(
            top: false,
            child: Column(
              children: [
                // Header
                Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  child: Row(
                    children: [
                      const Icon(Icons.lock_rounded,
                          size: 16, color: OmniTheme.neonCyan),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Chat Protegido • ${p.activeTrip?.passenger.name ?? "Passageiro"}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w800,
                                color: Colors.white,
                              ),
                            ),
                            Text(
                              passengerPhone.isNotEmpty
                                  ? 'Contato: $passengerPhone • Push FCM + Voz'
                                  : 'Envio notifica o topo do aparelho do passageiro (FCM)',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 10,
                                color: OmniTheme.neonEmerald,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Tooltip(
                        message: callSvc.isInLiveCall
                            ? 'Encerrar ligação em viva-voz'
                            : 'Ligar em viva-voz grátis (WebRTC + Firebase)',
                        child: InkWell(
                          borderRadius: BorderRadius.circular(20),
                          onTap: () {
                            if (callSvc.isInLiveCall) {
                              callSvc.endCall();
                            } else if (callSvc.isRingingIncoming) {
                              callSvc.acceptIncomingCall();
                            } else {
                              p.startPassengerVoiceCall();
                            }
                          },
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 9, vertical: 5),
                            decoration: BoxDecoration(
                              color: callSvc.isInLiveCall
                                  ? OmniTheme.alpha(OmniTheme.rose500, 0.22)
                                  : OmniTheme.alpha(OmniTheme.neonEmerald, 0.18),
                              borderRadius: BorderRadius.circular(20),
                              border: Border.all(
                                color: callSvc.isInLiveCall
                                    ? OmniTheme.rose500
                                    : OmniTheme.neonEmerald,
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  callSvc.isInLiveCall
                                      ? Icons.call_end_rounded
                                      : Icons.call_rounded,
                                  size: 14,
                                  color: callSvc.isInLiveCall
                                      ? OmniTheme.rose500
                                      : OmniTheme.neonEmerald,
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  callSvc.isInLiveCall
                                      ? (callSvc.status ==
                                              OmniVoiceCallStatus.connected
                                          ? callSvc.formattedDuration
                                          : 'Desligar')
                                      : 'Ligar',
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w900,
                                    color: callSvc.isInLiveCall
                                        ? OmniTheme.rose500
                                        : OmniTheme.neonEmerald,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Tooltip(
                        message: p.driverVoiceSynthesisEnabled
                            ? 'Voz automática ativa para mensagens recebidas'
                            : 'Ativar leitura por voz de mensagens recebidas',
                        child: InkWell(
                          borderRadius: BorderRadius.circular(20),
                          onTap: () => p.setDriverVoiceSynthesisPreference(
                            enabled: !p.driverVoiceSynthesisEnabled,
                          ),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 5),
                            decoration: BoxDecoration(
                              color: p.driverVoiceSynthesisEnabled
                                  ? OmniTheme.alpha(OmniTheme.neonEmerald, 0.16)
                                  : OmniTheme.slate900,
                              borderRadius: BorderRadius.circular(20),
                              border: Border.all(
                                color: p.driverVoiceSynthesisEnabled
                                    ? OmniTheme.neonEmerald
                                    : OmniTheme.slate700,
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  p.driverVoiceSynthesisEnabled
                                      ? Icons.record_voice_over_rounded
                                      : Icons.voice_over_off_rounded,
                                  size: 14,
                                  color: p.driverVoiceSynthesisEnabled
                                      ? OmniTheme.neonEmerald
                                      : OmniTheme.slate400,
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  p.driverVoiceSynthesisEnabled ? 'Voz ON' : 'Voz',
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w800,
                                    color: p.driverVoiceSynthesisEnabled
                                        ? OmniTheme.neonEmerald
                                        : OmniTheme.slate400,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      IconButton(
                        onPressed: () => p.setChatOpen(false),
                        icon: const Icon(Icons.close_rounded,
                            color: OmniTheme.slate400),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1, color: OmniTheme.slate800),
                if (callSvc.hasActiveCallUi) _buildInlineCallBanner(callSvc),

                // Lista de mensagens
                Expanded(
                  child: p.chatMessages.isEmpty
                      ? const Center(
                          child: Padding(
                            padding: EdgeInsets.all(24),
                            child: Text(
                              'Nenhuma mensagem ainda.\nEnvie um aviso em tempo real ao passageiro.',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 12,
                                color: OmniTheme.slate400,
                              ),
                            ),
                          ),
                        )
                      : ListView.builder(
                          controller: _scrollController,
                          padding: const EdgeInsets.all(14),
                          itemCount: p.chatMessages.length,
                          itemBuilder: (context, idx) {
                            final m = p.chatMessages[idx];
                            final normalizedRole = m.sender.toUpperCase();
                            final isDriver = normalizedRole == 'DRIVER';
                            final isSystem = normalizedRole == 'SYSTEM';
                            if (isSystem) {
                              return Center(
                                child: Container(
                                  margin:
                                      const EdgeInsets.symmetric(vertical: 6),
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 10, vertical: 6),
                                  decoration: BoxDecoration(
                                    color: OmniTheme.slate900,
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Text(
                                    m.text,
                                    textAlign: TextAlign.center,
                                    style: const TextStyle(
                                      fontSize: 10.5,
                                      color: OmniTheme.slate400,
                                    ),
                                  ),
                                ),
                              );
                            }
                            return Align(
                              alignment: isDriver
                                  ? Alignment.centerRight
                                  : Alignment.centerLeft,
                              child: Container(
                                margin: const EdgeInsets.only(bottom: 8),
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 12, vertical: 9),
                                constraints: BoxConstraints(
                                    maxWidth:
                                        MediaQuery.of(context).size.width *
                                            0.72),
                                decoration: BoxDecoration(
                                  color: isDriver
                                      ? OmniTheme.alpha(OmniTheme.neonCyan, 0.18)
                                      : OmniTheme.slate800,
                                  borderRadius: BorderRadius.circular(14),
                                  border: Border.all(
                                    color: isDriver
                                        ? OmniTheme.alpha(
                                            OmniTheme.neonCyan, 0.45)
                                        : OmniTheme.slate700,
                                  ),
                                ),
                                child: Column(
                                  crossAxisAlignment: isDriver
                                      ? CrossAxisAlignment.end
                                      : CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      m.text,
                                      style: const TextStyle(
                                          fontSize: 12.5, color: Colors.white),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      m.timestamp,
                                      style: const TextStyle(
                                          fontSize: 9.5,
                                          color: OmniTheme.slate400),
                                    ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                ),

                // Respostas Rápidas (horizontal scroll)
                SizedBox(
                  height: 36,
                  child: ListView.separated(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    scrollDirection: Axis.horizontal,
                    itemCount: _quickReplies.length,
                    separatorBuilder: (_, __) => const SizedBox(width: 6),
                    itemBuilder: (context, idx) {
                      final reply = _quickReplies[idx];
                      return ActionChip(
                        backgroundColor: OmniTheme.slate900,
                        side: const BorderSide(color: OmniTheme.slate700),
                        label: Text(
                          reply,
                          style: const TextStyle(
                              fontSize: 11, color: OmniTheme.neonCyan),
                        ),
                        onPressed: () => _send(p, reply),
                      );
                    },
                  ),
                ),
                const SizedBox(height: 8),

                // Campo de digitação fixo no rodapé (com botão de telefoninho ao lado do envio)
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    12,
                    4,
                    12,
                    12 + MediaQuery.of(context).viewInsets.bottom,
                  ),
                  child: Row(
                    children: [
                      IconButton(
                        tooltip: callSvc.isInLiveCall
                            ? 'Desligar ligação'
                            : 'Falar em viva-voz (WebRTC)',
                        onPressed: () {
                          if (callSvc.isInLiveCall) {
                            callSvc.endCall();
                          } else if (callSvc.isRingingIncoming) {
                            callSvc.acceptIncomingCall();
                          } else {
                            p.startPassengerVoiceCall();
                          }
                        },
                        style: IconButton.styleFrom(
                          backgroundColor: callSvc.isInLiveCall
                              ? OmniTheme.alpha(OmniTheme.rose500, 0.2)
                              : OmniTheme.alpha(OmniTheme.neonEmerald, 0.16),
                          side: BorderSide(
                            color: callSvc.isInLiveCall
                                ? OmniTheme.rose500
                                : OmniTheme.neonEmerald,
                          ),
                        ),
                        icon: Icon(
                          callSvc.isInLiveCall
                              ? Icons.call_end_rounded
                              : Icons.call_rounded,
                          size: 19,
                          color: callSvc.isInLiveCall
                              ? OmniTheme.rose500
                              : OmniTheme.neonEmerald,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: TextField(
                          controller: _msgController,
                          style: const TextStyle(fontSize: 13),
                          decoration: const InputDecoration(
                            hintText: 'Enviar mensagem protegida...',
                          ),
                          onSubmitted: (val) => _send(p, val),
                        ),
                      ),
                      const SizedBox(width: 8),
                      IconButton(
                        onPressed: () => _send(p, _msgController.text),
                        style: IconButton.styleFrom(
                          backgroundColor: OmniTheme.neonCyan,
                          foregroundColor: const Color(0xFF05080F),
                        ),
                        icon: const Icon(Icons.send_rounded, size: 18),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildInlineCallBanner(OmniVoiceCallService callSvc) {
    final status = callSvc.status;
    final Color accent = status == OmniVoiceCallStatus.error
        ? OmniTheme.rose500
        : (status == OmniVoiceCallStatus.calling ||
                status == OmniVoiceCallStatus.ringing)
            ? OmniTheme.amber400
            : OmniTheme.neonEmerald;

    return Container(
      margin: const EdgeInsets.fromLTRB(12, 10, 12, 4),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: OmniTheme.alpha(accent, 0.12),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: OmniTheme.alpha(accent, 0.6)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                status == OmniVoiceCallStatus.connected
                    ? Icons.phone_in_talk_rounded
                    : Icons.call_rounded,
                size: 17,
                color: accent,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  status == OmniVoiceCallStatus.connected
                      ? 'Viva-Voz WebRTC Ativo • ${callSvc.formattedDuration}'
                      : (callSvc.lastError ?? callSvc.statusLabel),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w900,
                    color: accent,
                  ),
                ),
              ),
              if (status == OmniVoiceCallStatus.connected)
                const OmniPillBadge(
                  text: 'TEMPO REAL',
                  color: OmniTheme.neonEmerald,
                ),
            ],
          ),
          if (callSvc.isRingingIncoming) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () => callSvc.rejectIncomingCall(),
                    style: OutlinedButton.styleFrom(
                      side: const BorderSide(color: OmniTheme.rose500),
                    ),
                    icon: const Icon(Icons.call_end_rounded,
                        size: 15, color: OmniTheme.rose500),
                    label: const Text(
                      'Recusar',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                        color: OmniTheme.rose500,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: () => callSvc.acceptIncomingCall(),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: OmniTheme.neonEmerald,
                      foregroundColor: const Color(0xFF05080F),
                    ),
                    icon: const Icon(Icons.call_rounded, size: 15),
                    label: const Text(
                      'Atender Viva-Voz',
                      style:
                          TextStyle(fontSize: 11, fontWeight: FontWeight.w900),
                    ),
                  ),
                ),
              ],
            ),
          ] else if (callSvc.isInLiveCall) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () => callSvc.toggleSpeakerphone(),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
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
                      callSvc.speakerphoneEnabled ? 'Viva-Voz ON' : 'Fone',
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
                      padding: const EdgeInsets.symmetric(horizontal: 6),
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
                      callSvc.micMuted ? 'Mudo ON' : 'Microfone',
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
                ElevatedButton.icon(
                  onPressed: () => callSvc.endCall(),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: OmniTheme.rose500,
                    foregroundColor: Colors.white,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  ),
                  icon: const Icon(Icons.call_end_rounded, size: 15),
                  label: const Text(
                    'Desligar',
                    style:
                        TextStyle(fontSize: 10.5, fontWeight: FontWeight.w900),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
