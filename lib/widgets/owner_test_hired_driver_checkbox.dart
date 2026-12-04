import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../config/omni_theme.dart';
import '../models/omni_models.dart';
import '../providers/omni_driver_provider.dart';

/// CONFIGURAÇÃO DE ACESSO EXCLUSIVO DO DONO DO APLICATIVO
///
/// Autorização estritamente baseada na sessão autenticada como dono (`role == 'owner'`
/// via credenciais administrativas reais do `wp-admin` validadas no backend PHP).
class OwnerTestConfig {
  static const bool isTestBuildEnabled = true;

  static bool isAuthorizedOwner(
    OmniDriver driver, {
    bool backendVerifiedOwner = false,
    OmniAuthSession? authSession,
  }) {
    if (authSession != null) {
      return authSession.isOwner &&
          authSession.role == 'owner' &&
          authSession.sessionToken.isNotEmpty;
    }
    return driver.isAppOwner &&
        driver.role == 'owner' &&
        backendVerifiedOwner;
  }
}

/// WIDGET: OwnerTestHiredDriverCheckbox
///
/// Checkbox exclusivo do dono autenticado via wp-admin que simula/alterna o
/// motorista de teste como contratado, aprovado e ONLINE para validar em tempo
/// real a comunicação entre os apps Motorista e Passageiro.
class OwnerTestHiredDriverCheckbox extends StatefulWidget {
  final bool compact;
  final Future<void> Function(bool enabled)? onToggleHiredDriver;

  const OwnerTestHiredDriverCheckbox({
    super.key,
    this.compact = false,
    this.onToggleHiredDriver,
  });

  @override
  State<OwnerTestHiredDriverCheckbox> createState() =>
      _OwnerTestHiredDriverCheckboxState();
}

class _OwnerTestHiredDriverCheckboxState
    extends State<OwnerTestHiredDriverCheckbox> {
  bool _localBusy = false;

  Future<void> _handleCheckboxChanged(
    BuildContext context,
    OmniDriverProvider provider,
    bool nextValue,
  ) async {
    if (_localBusy || provider.ownerTestBusy) return;
    if (!provider.isAuthorizedAppOwner) return;

    setState(() => _localBusy = true);
    try {
      if (widget.onToggleHiredDriver != null) {
        await widget.onToggleHiredDriver!(nextValue);
      } else {
        await provider.setOwnerSimulatedHiredDriver(nextValue);
      }
    } finally {
      if (mounted) {
        setState(() => _localBusy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.watch<OmniDriverProvider>();
    if (!p.isAuthorizedAppOwner) {
      return const SizedBox.shrink();
    }

    final bool isActive =
        p.ownerTestHiredMode || (p.isDriverFullyApproved && p.driver.isOnline);
    final bool isBusy = _localBusy || p.ownerTestBusy;
    final Color accentColor =
        isActive ? OmniTheme.neonEmerald : OmniTheme.amber400;
    final ownerIdentity = (p.authSession?.username ?? '').trim().isNotEmpty
        ? p.authSession!.username
        : ((p.driver.email ?? '').trim().isNotEmpty
            ? p.driver.email!
            : 'wp-admin');

    return Container(
      margin: EdgeInsets.only(top: widget.compact ? 8 : 10),
      padding: EdgeInsets.all(widget.compact ? 10 : 12),
      decoration: BoxDecoration(
        color: OmniTheme.alpha(accentColor, 0.08),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: OmniTheme.alpha(accentColor, isActive ? 0.65 : 0.42),
          width: 1.2,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(
                Icons.admin_panel_settings_rounded,
                size: 15,
                color: accentColor,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'MODO DONO WP-ADMIN ($ownerIdentity)',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w900,
                    letterSpacing: 0.4,
                    color: accentColor,
                  ),
                ),
              ),
              if (isBusy)
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: OmniTheme.neonCyan,
                  ),
                )
              else
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: OmniTheme.alpha(accentColor, 0.16),
                    borderRadius: BorderRadius.circular(99),
                  ),
                  child: Text(
                    isActive ? 'APTO & ONLINE' : 'INATIVO',
                    style: TextStyle(
                      fontSize: 9,
                      fontWeight: FontWeight.w900,
                      color: accentColor,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Theme(
            data: Theme.of(context).copyWith(
              checkboxTheme: CheckboxThemeData(
                fillColor: WidgetStateProperty.resolveWith((states) {
                  if (states.contains(WidgetState.selected)) {
                    return OmniTheme.neonEmerald;
                  }
                  return OmniTheme.slate800;
                }),
                checkColor: WidgetStateProperty.all(const Color(0xFF05080F)),
                side: BorderSide(color: accentColor, width: 1.5),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(5),
                ),
              ),
            ),
            child: CheckboxListTile(
              value: isActive,
              onChanged: isBusy
                  ? null
                  : (val) => _handleCheckboxChanged(context, p, val == true),
              contentPadding: EdgeInsets.zero,
              dense: true,
              controlAffinity: ListTileControlAffinity.leading,
              title: const Text(
                'Simular motorista já contratado e aprovado',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w800,
                  color: Colors.white,
                ),
              ),
              subtitle: Text(
                isActive
                    ? 'Onboarding 100% liberado • Veículo ${p.activeVehicle.plate} aprovado • Escutando solicitações reais do App Passageiro (ID: ${p.driver.id}).'
                    : 'Marca documentos, biometria, triagem e veículo como aprovados em segundo plano (MySQL/PHP + RTDB) e ativa o modo ONLINE.',
                style: const TextStyle(
                  fontSize: 10.5,
                  color: OmniTheme.slate300,
                  height: 1.35,
                ),
              ),
            ),
          ),
          if (isActive && !widget.compact) ...[
            const SizedBox(height: 6),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: () {
                  p.setActiveTab(MainTab.map);
                  p.refreshPassengerDispatchQueueNow();
                },
                icon: const Icon(
                  Icons.notifications_active_rounded,
                  size: 15,
                  color: OmniTheme.neonCyan,
                ),
                label: const Text(
                  'Verificar Chamadas Reais do Passageiro (RTDB)',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    color: OmniTheme.neonCyan,
                  ),
                ),
                style: OutlinedButton.styleFrom(
                  side: BorderSide(
                    color: OmniTheme.alpha(OmniTheme.neonCyan, 0.45),
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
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
