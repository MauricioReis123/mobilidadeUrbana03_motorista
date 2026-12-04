import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../config/omni_integration_contracts.dart';
import '../config/omni_theme.dart';
import '../providers/omni_driver_provider.dart';

/// Card flexível de configuração de Domínio / Servidor Backend (IP numérico ou domínio nominal)
/// com seleção exclusiva via Radio Buttons (`http` pré-selecionado ou `https`) salvos em cache.
class BackendDomainConfigCard extends StatefulWidget {
  final bool compact;
  final void Function(String domain, String ajaxUrl)? onSaved;

  const BackendDomainConfigCard({
    super.key,
    this.compact = false,
    this.onSaved,
  });

  @override
  State<BackendDomainConfigCard> createState() =>
      _BackendDomainConfigCardState();
}

class _BackendDomainConfigCardState extends State<BackendDomainConfigCard> {
  late final TextEditingController _controller;
  late String _selectedScheme;
  bool _saving = false;
  bool _testing = false;
  String? _feedbackText;
  String _feedbackType = 'success'; // 'success' | 'warning' | 'error'

  @override
  void initState() {
    super.initState();
    final provider = context.read<OmniDriverProvider>();
    _selectedScheme = OmniRouterConfig.normalizeScheme(provider.backendScheme);
    _controller = TextEditingController(text: provider.backendDomain);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  String _previewEndpoint(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      return OmniRouterConfig.resolveAjaxEndpointFromDomain(
        '',
        preferredScheme: _selectedScheme,
      );
    }
    if (!OmniRouterConfig.isValidBackendDomainInput(
      trimmed,
      preferredScheme: _selectedScheme,
    )) {
      return 'Formato de domínio/URL inválido';
    }
    return OmniRouterConfig.resolveAjaxEndpointFromDomain(
      trimmed,
      preferredScheme: _selectedScheme,
    );
  }

  String _rewriteInputWithScheme(String rawInput, String scheme) {
    final clean = rawInput.trim();
    if (clean.isEmpty) return '';
    if (RegExp(r'^https?://', caseSensitive: false).hasMatch(clean)) {
      return clean.replaceFirst(
        RegExp(r'^https?://', caseSensitive: false),
        '$scheme://',
      );
    }
    return clean;
  }

  Future<void> _handleSelectScheme(
    OmniDriverProvider p,
    String nextScheme,
  ) async {
    if (_saving || _testing) return;
    final normalizedScheme = OmniRouterConfig.normalizeScheme(nextScheme);
    final updatedField = _rewriteInputWithScheme(_controller.text, normalizedScheme);

    setState(() {
      _selectedScheme = normalizedScheme;
      if (updatedField.isNotEmpty) {
        _controller.text = updatedField;
      }
      _feedbackText = null;
    });

    try {
      final res = await p.setBackendScheme(
        normalizedScheme,
        currentRawDomain: _controller.text,
      );
      final domain = res['domain'] ?? '';
      if (domain.isNotEmpty) {
        _controller.text = domain;
      }
      if (!mounted) return;
      setState(() {
        _feedbackType = 'success';
        _feedbackText =
            'Protocolo ${normalizedScheme.toUpperCase()} salvo em cache! Endpoint: ${res['ajaxUrl'] ?? p.backendAjaxUrl}';
      });
    } catch (_) {}
  }

  Future<void> _handleSave(OmniDriverProvider p) async {
    if (_saving || _testing) return;
    setState(() {
      _saving = true;
      _feedbackText = null;
    });
    try {
      final saved = await p.saveBackendDomain(
        _controller.text,
        scheme: _selectedScheme,
      );
      final domain = saved['domain'] ?? OmniRouterConfig.defaultDomain;
      final ajaxUrl = saved['ajaxUrl'] ?? OmniRouterConfig.baseUrl;
      _selectedScheme = OmniRouterConfig.normalizeScheme(
        saved['scheme'] ?? _selectedScheme,
      );
      _controller.text = domain;

      if (!mounted) return;
      setState(() {
        _feedbackType = 'success';
        _feedbackText =
            'Domínio (${_selectedScheme.toUpperCase()}) salvo em cache e ativo imediatamente! Endpoint: $ajaxUrl';
      });
      widget.onSaved?.call(domain, ajaxUrl);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _feedbackType = 'error';
        _feedbackText = e.toString().replaceFirst('FormatException: ', '');
      });
    } finally {
      if (mounted) {
        setState(() => _saving = false);
      }
    }
  }

  Future<void> _handleReset(OmniDriverProvider p) async {
    if (_saving || _testing) return;
    final reset = await p.resetBackendDomain();
    final domain = reset['domain'] ?? OmniRouterConfig.defaultDomain;
    _selectedScheme = OmniRouterConfig.normalizeScheme(
      reset['scheme'] ?? OmniRouterConfig.defaultScheme,
    );
    _controller.text = domain;
    if (!mounted) return;
    setState(() {
      _feedbackType = 'warning';
      _feedbackText =
          'Restaurado para o padrão (${_selectedScheme.toUpperCase()}) em cache: $domain';
    });
  }

  Future<void> _handleTest(OmniDriverProvider p) async {
    if (_saving || _testing) return;
    setState(() {
      _testing = true;
      _feedbackText = null;
    });
    try {
      final normalizedInput = OmniRouterConfig.normalizeBackendDomain(
        _controller.text,
        preferredScheme: _selectedScheme,
      );
      if (normalizedInput != p.backendDomain ||
          _selectedScheme != p.backendScheme) {
        final saved = await p.saveBackendDomain(
          _controller.text,
          scheme: _selectedScheme,
          prewarm: false,
        );
        _controller.text = saved['domain'] ?? normalizedInput;
      }
      final res = await p.testBackendDomain().timeout(
        OmniRouterConfig.connectionTestTimeout + const Duration(seconds: 10),
        onTimeout: () => <String, dynamic>{
          'ok': false,
          'domain': p.backendDomain,
          'ajaxUrl': p.backendAjaxUrl,
          'message':
              'Tempo limite atingido (${OmniRouterConfig.connectionTestTimeout.inSeconds}s) ao testar ${_selectedScheme.toUpperCase()} em ${p.backendDomain}. Verifique se o Laragon está acessível na mesma rede Wi-Fi e se a porta está liberada.',
        },
      );
      final resolvedDomain = (res['domain'] ?? _controller.text).toString();
      if (resolvedDomain.isNotEmpty) {
        _controller.text = resolvedDomain;
      }
      if (!mounted) return;
      setState(() {
        _feedbackType = res['ok'] == true ? 'success' : 'warning';
        _feedbackText = (res['message'] ?? '').toString();
      });
      if (res['ok'] == true) {
        widget.onSaved?.call(
          resolvedDomain,
          (res['ajaxUrl'] ?? p.backendAjaxUrl).toString(),
        );
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _feedbackType = 'error';
        _feedbackText = e.toString().replaceFirst('FormatException: ', '');
      });
    } finally {
      if (mounted) {
        setState(() => _testing = false);
      }
    }
  }

  Widget _buildSchemeRadioTile(
    OmniDriverProvider p, {
    required String value,
    required String title,
    required String subtitle,
  }) {
    final selected = _selectedScheme == value;
    final activeColor =
        value == 'http' ? OmniTheme.neonCyan : OmniTheme.neonEmerald;
    return Expanded(
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: (_saving || _testing)
            ? null
            : () => _handleSelectScheme(p, value),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          decoration: BoxDecoration(
            color: selected
                ? OmniTheme.alpha(activeColor, 0.14)
                : OmniTheme.slate950,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: selected ? activeColor : OmniTheme.slate700,
              width: selected ? 1.4 : 1.0,
            ),
          ),
          child: Row(
            children: [
              Radio<String>(
                value: value,
                groupValue: _selectedScheme,
                activeColor: activeColor,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                visualDensity: VisualDensity.compact,
                onChanged: (_saving || _testing)
                    ? null
                    : (val) {
                        if (val != null) {
                          _handleSelectScheme(p, val);
                        }
                      },
              ),
              const SizedBox(width: 2),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w900,
                        color: selected ? activeColor : Colors.white,
                      ),
                    ),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 9.5,
                        color: OmniTheme.slate400,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = context.watch<OmniDriverProvider>();
    final preview = _previewEndpoint(_controller.text);

    Color fbColor = OmniTheme.neonEmerald;
    if (_feedbackType == 'warning') fbColor = OmniTheme.amber400;
    if (_feedbackType == 'error') fbColor = OmniTheme.neonRose;

    return Container(
      padding: EdgeInsets.all(widget.compact ? 14 : 16),
      decoration: OmniTheme.neonCardDecoration(active: p.hasCustomBackendDomain),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: OmniTheme.alpha(OmniTheme.neonCyan, 0.14),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                      color: OmniTheme.alpha(OmniTheme.neonCyan, 0.35)),
                ),
                child: const Icon(Icons.public_rounded,
                    color: OmniTheme.neonCyan, size: 20),
              ),
              const SizedBox(width: 10),
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Domínio / Servidor Backend (AJAX)',
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w900,
                        color: Colors.white,
                      ),
                    ),
                    SizedBox(height: 2),
                    Text(
                      'Escolha HTTP ou HTTPS (salvo em cache) e informe IP ou domínio.',
                      style: TextStyle(fontSize: 10.5, color: OmniTheme.slate400),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              OmniPillBadge(
                text: '${_selectedScheme.toUpperCase()} • ${p.hasCustomBackendDomain ? 'CACHE ✓' : 'PADRÃO'}',
                color: p.hasCustomBackendDomain
                    ? OmniTheme.neonCyan
                    : OmniTheme.slate400,
              ),
            ],
          ),
          const SizedBox(height: 12),

          const Text(
            'Protocolo Exclusivo de Conexão (salvo em cache)',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: OmniTheme.slate300,
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              _buildSchemeRadioTile(
                p,
                value: 'http',
                title: 'HTTP',
                subtitle: 'Rede local / Laragon',
              ),
              const SizedBox(width: 8),
              _buildSchemeRadioTile(
                p,
                value: 'https',
                title: 'HTTPS',
                subtitle: 'Servidor SSL / TLS',
              ),
            ],
          ),
          const SizedBox(height: 12),

          const Text(
            'URL ou Domínio do Servidor WordPress / Backend OMNI',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: OmniTheme.slate300,
            ),
          ),
          const SizedBox(height: 6),

          TextField(
            controller: _controller,
            onChanged: (_) => setState(() {}),
            keyboardType: TextInputType.url,
            autocorrect: false,
            enableSuggestions: false,
            style: OmniTheme.monoStyle(fontSize: 12.5, color: Colors.white),
            decoration: InputDecoration(
              hintText: _selectedScheme == 'http'
                  ? 'Ex: 192.168.12.9/servshop ou http://192.168.12.9/servshop'
                  : 'Ex: meusite.com.br ou https://meusite.com.br',
              hintStyle:
                  OmniTheme.monoStyle(fontSize: 11, color: OmniTheme.slate500),
              filled: true,
              fillColor: OmniTheme.slate950,
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: const BorderSide(color: OmniTheme.slate700),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: const BorderSide(color: OmniTheme.neonCyan),
              ),
            ),
          ),
          const SizedBox(height: 8),

          // Preview do endpoint AJAX resolvido
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: OmniTheme.slate950,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: OmniTheme.slate800),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Endpoint AJAX (${_selectedScheme.toUpperCase()} • Cache: ${p.backendDomain}):',
                  style:
                      const TextStyle(fontSize: 10, color: OmniTheme.slate400),
                ),
                const SizedBox(height: 3),
                Text(
                  preview,
                  style: OmniTheme.monoStyle(
                      fontSize: 11, color: OmniTheme.neonCyan),
                ),
              ],
            ),
          ),

          if (_feedbackText != null) ...[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: OmniTheme.alpha(fbColor, 0.12),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: OmniTheme.alpha(fbColor, 0.45)),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    _feedbackType == 'success'
                        ? Icons.check_circle_rounded
                        : Icons.warning_amber_rounded,
                    size: 16,
                    color: fbColor,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _feedbackText!,
                      style: TextStyle(fontSize: 11, color: fbColor),
                    ),
                  ),
                ],
              ),
            ),
          ],

          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              ElevatedButton.icon(
                onPressed: (_saving || _testing) ? null : () => _handleSave(p),
                icon: _saving
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: Color(0xFF05080F)),
                      )
                    : const Icon(Icons.save_rounded, size: 16),
                label: Text(_saving ? 'Salvando...' : 'Salvar em Cache'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: OmniTheme.neonCyan,
                  foregroundColor: const Color(0xFF05080F),
                  textStyle: const TextStyle(
                      fontSize: 12, fontWeight: FontWeight.w900),
                ),
              ),
              OutlinedButton.icon(
                onPressed: (_saving || _testing) ? null : () => _handleTest(p),
                icon: _testing
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: OmniTheme.neonCyan),
                      )
                    : const Icon(Icons.wifi_tethering_rounded,
                        size: 16, color: OmniTheme.neonCyan),
                label: Text(
                  _testing
                      ? 'Testando (até ${OmniRouterConfig.connectionTestTimeout.inSeconds}s)...'
                      : 'Testar Conexão',
                  style: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w800,
                      color: Colors.white),
                ),
                style: OutlinedButton.styleFrom(
                  side: const BorderSide(color: OmniTheme.slate700),
                ),
              ),
              TextButton.icon(
                onPressed: (_saving || _testing) ? null : () => _handleReset(p),
                icon: const Icon(Icons.restart_alt_rounded,
                    size: 16, color: OmniTheme.slate400),
                label: const Text(
                  'Restaurar Padrão',
                  style: TextStyle(fontSize: 11, color: OmniTheme.slate400),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Abre o modal rápido de configuração de Domínio / Servidor Backend (acesso livre pré e pós login)
Future<void> showBackendDomainDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (ctx) => Dialog(
      backgroundColor: OmniTheme.bgDark,
      insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 24),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(22),
        side: BorderSide(color: OmniTheme.alpha(OmniTheme.neonCyan, 0.45)),
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                const Icon(Icons.public_rounded,
                    color: OmniTheme.neonCyan, size: 18),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'Configurar Domínio / Servidor Backend',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w900,
                      color: Colors.white,
                    ),
                  ),
                ),
                IconButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  icon: const Icon(Icons.close_rounded,
                      color: OmniTheme.slate400, size: 20),
                ),
              ],
            ),
            const SizedBox(height: 6),
            const BackendDomainConfigCard(compact: true),
          ],
        ),
      ),
    ),
  );
}
