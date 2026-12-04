import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../config/omni_theme.dart';
import '../modals/biometric_verification_modal.dart';
import '../modals/chat_drawer.dart';
import '../modals/document_capture_modal.dart';
import '../modals/incoming_trip_modal.dart';
import '../modals/onboarding_stepper_modal.dart';
import '../modals/safety_emergency_modal.dart';
import '../models/omni_models.dart';
import '../providers/omni_driver_provider.dart';
import '../widgets/omni_bottom_nav.dart';
import '../widgets/omni_navbar.dart';
import '../widgets/voice_call_overlay.dart';
import 'clube_loyalty_view.dart';
import 'driver_auth_screen.dart';
import 'ecosystem_simulator_view.dart';
import 'map_cockpit_view.dart';
import 'private_trips_view.dart';
import 'profile_documents_view.dart';
import 'wallet_view.dart';

/// Shell Principal OMNI Motorista (Pré-Stepper Auth Gate -> Stepper & Operação)
class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final p = context.watch<OmniDriverProvider>();

    if (!p.authChecked) {
      return Scaffold(
        backgroundColor: OmniTheme.bgDark,
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 52,
                height: 52,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(16),
                  gradient: const LinearGradient(
                    colors: [OmniTheme.neonCyan, OmniTheme.neonTeal],
                  ),
                ),
                alignment: Alignment.center,
                child: const Text(
                  'Ω',
                  style: TextStyle(
                    fontSize: 28,
                    fontWeight: FontWeight.w900,
                    color: Color(0xFF05080F),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(
                  strokeWidth: 2.5,
                  color: OmniTheme.neonCyan,
                ),
              ),
              const SizedBox(height: 10),
              const Text(
                'Verificando sessão segura OMNI...',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: OmniTheme.slate400,
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (!p.isAuthenticated) {
      return const DriverAuthScreen();
    }

    Widget currentBody;
    switch (p.activeTab) {
      case MainTab.map:
        currentBody = const MapCockpitView();
        break;
      case MainTab.privateTrips:
        currentBody = const PrivateTripsView();
        break;
      case MainTab.wallet:
        currentBody = const WalletView();
        break;
      case MainTab.clube:
        currentBody = const ClubeLoyaltyView();
        break;
      case MainTab.profile:
        currentBody = const ProfileDocumentsView();
        break;
      case MainTab.simulator:
        currentBody = const EcosystemSimulatorView();
        break;
    }

    final showEmailVerifyBanner = !p.isAuthorizedAppOwner &&
        !p.emailVerified &&
        (p.authSession?.authProvider ?? p.driver.authProvider) == 'credentials';

    return Scaffold(
      backgroundColor: OmniTheme.bgDark,
      body: Stack(
        children: [
          Column(
            children: [
              const OmniNavbar(),
              if (showEmailVerifyBanner)
                Container(
                  width: double.infinity,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  decoration: BoxDecoration(
                    color: OmniTheme.alpha(OmniTheme.neonCyan, 0.10),
                    border: Border(
                      bottom: BorderSide(
                          color: OmniTheme.alpha(OmniTheme.neonCyan, 0.25)),
                    ),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.mark_email_unread_outlined,
                          size: 14, color: OmniTheme.neonCyan),
                      const SizedBox(width: 6),
                      const Expanded(
                        child: Text(
                          'Confirme seu e-mail pelo link enviado (Firebase).',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                            color: Colors.white,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: p.resendVerificationEmail,
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                          minimumSize: Size.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        child: const Text(
                          'Reenviar',
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w800,
                            color: OmniTheme.amber400,
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),
                      InkWell(
                        onTap: p.checkEmailVerificationStatus,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: OmniTheme.neonCyan,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: const Text(
                            'Já confirmei',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w900,
                              color: Color(0xFF05080F),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              Expanded(child: currentBody),
              const OmniBottomNav(),
            ],
          ),

          // Overlays Modais Globais
          const IncomingTripModal(),
          const SafetyEmergencyModal(),
          const ChatDrawerModal(),
          if (p.stepperModalOpen) const OnboardingStepperModal(),
          if (p.documentCaptureDocId != null) const DocumentCaptureModal(),
          if (p.biometricModalOpen) const BiometricVerificationModal(),
          const VoiceCallOverlay(),

          // Notificações / Smart Alerts flutuantes no topo (acima de todos os modais)
          if (p.alerts.isNotEmpty)
            Positioned(
              top: MediaQuery.of(context).padding.top + 12,
              left: 12,
              right: 12,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: p.alerts.take(2).map((alert) {
                  final color = alert.severity == 'danger'
                      ? OmniTheme.neonRose
                      : alert.severity == 'warning'
                          ? OmniTheme.amber400
                          : alert.severity == 'success'
                              ? OmniTheme.neonEmerald
                              : OmniTheme.neonCyan;
                  return GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => p.markAllNotificationsAsSeen(
                      clearInAppAlerts: true,
                      clearSystemTray: true,
                      forceCancelAll: true,
                    ),
                    child: Container(
                      margin: const EdgeInsets.only(bottom: 6),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 10),
                      decoration: BoxDecoration(
                        color: OmniTheme.alpha(OmniTheme.slate950, 0.96),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: OmniTheme.alpha(color, 0.7)),
                        boxShadow: [
                          BoxShadow(
                            color: OmniTheme.alpha(Colors.black, 0.65),
                            blurRadius: 16,
                          ),
                        ],
                      ),
                      child: Row(
                        children: [
                          Icon(Icons.notifications_active_rounded,
                              size: 18, color: color),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  alert.title,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w800,
                                    color: color,
                                  ),
                                ),
                                Text(
                                  alert.message,
                                  style: const TextStyle(
                                    fontSize: 11,
                                    color: Colors.white,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            onPressed: () => p.dismissAlert(alert.id),
                            icon: const Icon(Icons.close_rounded,
                                size: 16, color: OmniTheme.slate400),
                          ),
                        ],
                      ),
                    ),
                  );
                }).toList(),
              ),
            ),
        ],
      ),
    );
  }
}
