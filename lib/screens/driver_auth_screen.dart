import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../config/omni_theme.dart';
import '../providers/omni_driver_provider.dart';
import '../utils/document_validators.dart';
import '../widgets/backend_domain_config_card.dart';

/// Tela Profissional de Login e Criação de Conta (Antes do Stepper de Admissão)
/// - Opção A: Conta Google Nativa do dispositivo
/// - Opção B: E-mail / Usuário (ou wp-admin) + CPF (Módulo 11) + Senha com verificação de e-mail gratuita
/// - Acesso livre para configurar IP/Domínio do servidor Laragon antes do login
class DriverAuthScreen extends StatefulWidget {
  const DriverAuthScreen({super.key});

  @override
  State<DriverAuthScreen> createState() => _DriverAuthScreenState();
}

class _DriverAuthScreenState extends State<DriverAuthScreen> {
  bool _isRegisterMode = false;
  bool _obscureLoginPass = true;
  bool _obscureRegPass = true;

  final _loginIdentifierCtrl = TextEditingController();
  final _loginCpfCtrl = TextEditingController();
  final _loginPassCtrl = TextEditingController();

  final _regNameCtrl = TextEditingController();
  final _regEmailCtrl = TextEditingController();
  final _regCpfCtrl = TextEditingController();
  final _regPhoneCtrl = TextEditingController();
  final _regPassCtrl = TextEditingController();
  final _regConfirmPassCtrl = TextEditingController();

  String? _localValidationError;

  @override
  void dispose() {
    _loginIdentifierCtrl.dispose();
    _loginCpfCtrl.dispose();
    _loginPassCtrl.dispose();
    _regNameCtrl.dispose();
    _regEmailCtrl.dispose();
    _regCpfCtrl.dispose();
    _regPhoneCtrl.dispose();
    _regPassCtrl.dispose();
    _regConfirmPassCtrl.dispose();
    super.dispose();
  }

  String _formatCpfText(String raw) {
    final digits = raw.replaceAll(RegExp(r'\D'), '');
    final clipped = digits.length > 11 ? digits.substring(0, 11) : digits;
    if (clipped.length <= 3) return clipped;
    if (clipped.length <= 6) {
      return '${clipped.substring(0, 3)}.${clipped.substring(3)}';
    }
    if (clipped.length <= 9) {
      return '${clipped.substring(0, 3)}.${clipped.substring(3, 6)}.${clipped.substring(6)}';
    }
    return '${clipped.substring(0, 3)}.${clipped.substring(3, 6)}.${clipped.substring(6, 9)}-${clipped.substring(9)}';
  }

  void _onCpfChanged(TextEditingController ctrl, String val) {
    final formatted = _formatCpfText(val);
    if (formatted != val) {
      ctrl.value = TextEditingValue(
        text: formatted,
        selection: TextSelection.collapsed(offset: formatted.length),
      );
    }
    setState(() => _localValidationError = null);
  }

  Future<void> _submitLogin(OmniDriverProvider p) async {
    FocusScope.of(context).unfocus();
    setState(() => _localValidationError = null);
    p.clearAuthError();

    final identifier = _loginIdentifierCtrl.text.trim();
    final pass = _loginPassCtrl.text;
    final cpf = _loginCpfCtrl.text.trim();

    if (identifier.isEmpty || pass.isEmpty) {
      setState(() => _localValidationError =
          'Informe seu usuário/e-mail (ou login wp-admin) e sua senha.');
      return;
    }

    final cpfDigits = cpf.replaceAll(RegExp(r'\D'), '');
    if (cpfDigits.isNotEmpty && !isValidBrazilianCpf(cpfDigits)) {
      setState(() => _localValidationError =
          'O CPF informado não passou na validação Módulo 11.');
      return;
    }

    await p.loginWithCredentials(
      identifier: identifier,
      password: pass,
      cpf: cpfDigits.isNotEmpty ? cpfDigits : null,
    );
  }

  Future<void> _submitRegister(OmniDriverProvider p) async {
    FocusScope.of(context).unfocus();
    setState(() => _localValidationError = null);
    p.clearAuthError();

    final name = _regNameCtrl.text.trim();
    final email = _regEmailCtrl.text.trim();
    final cpfDigits = _regCpfCtrl.text.replaceAll(RegExp(r'\D'), '');
    final phone = _regPhoneCtrl.text.trim();
    final pass = _regPassCtrl.text;
    final confirm = _regConfirmPassCtrl.text;

    if (name.length < 3) {
      setState(() =>
          _localValidationError = 'Informe seu nome completo (mín. 3 letras).');
      return;
    }
    if (!RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(email)) {
      setState(() => _localValidationError = 'Informe um e-mail válido.');
      return;
    }
    if (!isValidBrazilianCpf(cpfDigits)) {
      setState(() => _localValidationError =
          'CPF inválido pelo algoritmo Módulo 11 da Receita Federal.');
      return;
    }
    if (pass.length < 6) {
      setState(() => _localValidationError =
          'Crie uma senha com pelo menos 6 caracteres.');
      return;
    }
    if (pass != confirm) {
      setState(() =>
          _localValidationError = 'As senhas digitadas não coincidem.');
      return;
    }

    await p.registerWithCredentials(
      fullName: name,
      email: email,
      cpf: cpfDigits,
      phone: phone,
      password: pass,
    );
  }

  Future<void> _handleGoogleSignIn(OmniDriverProvider p) async {
    FocusScope.of(context).unfocus();
    setState(() => _localValidationError = null);
    p.clearAuthError();

    final optCpf =
        (_isRegisterMode ? _regCpfCtrl.text : _loginCpfCtrl.text).trim();
    await p.loginWithGoogleAccount(
      optionalCpf: optCpf.isNotEmpty ? optCpf : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = context.watch<OmniDriverProvider>();
    final busy = p.authBusy;
    final errorMsg = _localValidationError ?? p.authError;
    final regCpfDigits = _regCpfCtrl.text.replaceAll(RegExp(r'\D'), '');
    final regCpfValid =
        regCpfDigits.length == 11 && isValidBrazilianCpf(regCpfDigits);

    return Scaffold(
      backgroundColor: OmniTheme.bgDark,
      body: SafeArea(
        child: Column(
          children: [
            // Barra Superior Livre com Atalho de Configuração de IP / Domínio Local antes do Login
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: OmniTheme.alpha(OmniTheme.slate950, 0.96),
                border: Border(
                  bottom: BorderSide(
                      color: OmniTheme.alpha(OmniTheme.slate800, 0.9)),
                ),
              ),
              child: Row(
                children: [
                  Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(11),
                      gradient: const LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [OmniTheme.neonCyan, OmniTheme.neonTeal],
                      ),
                    ),
                    alignment: Alignment.center,
                    child: const Text(
                      'Ω',
                      style: TextStyle(
                        color: Color(0xFF05080F),
                        fontWeight: FontWeight.w900,
                        fontSize: 18,
                      ),
                    ),
                  ),
                  const SizedBox(width: 9),
                  const Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'OMNI MOTORISTA PRO',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w900,
                            color: Colors.white,
                            letterSpacing: 0.4,
                          ),
                        ),
                        Text(
                          'ACESSO & ADMISSÃO DE MOTORISTAS',
                          style: TextStyle(
                            fontSize: 9,
                            fontWeight: FontWeight.w700,
                            color: OmniTheme.slate400,
                            letterSpacing: 0.6,
                          ),
                        ),
                      ],
                    ),
                  ),
                  InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () => showBackendDomainDialog(context),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 7),
                      decoration: BoxDecoration(
                        color: OmniTheme.slate900,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: OmniTheme.alpha(
                            p.hasCustomBackendDomain
                                ? OmniTheme.neonCyan
                                : OmniTheme.slate700,
                            0.75,
                          ),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.dns_rounded,
                            size: 14,
                            color: p.hasCustomBackendDomain
                                ? OmniTheme.neonCyan
                                : OmniTheme.slate300,
                          ),
                          const SizedBox(width: 5),
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 118),
                            child: Text(
                              p.backendDomain,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: OmniTheme.monoStyle(
                                fontSize: 10,
                                color: p.hasCustomBackendDomain
                                    ? OmniTheme.neonCyan
                                    : OmniTheme.slate300,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),

            // Conteúdo rolável
            Expanded(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 460),
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        // Card de Boas-Vindas e Fluxo em 2 Fases
                        Container(
                          padding: const EdgeInsets.all(14),
                          decoration: OmniTheme.neonCardDecoration(active: true),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const OmniPillBadge(
                                text: 'FASE 1 • IDENTIDADE DO MOTORISTA',
                                color: OmniTheme.neonCyan,
                                icon: Icons.verified_user_rounded,
                              ),
                              const SizedBox(height: 8),
                              Text(
                                _isRegisterMode
                                    ? 'Crie sua conta de motorista OMNI'
                                    : 'Entre com sua conta para continuar',
                                style: const TextStyle(
                                  fontSize: 18,
                                  fontWeight: FontWeight.w900,
                                  color: Colors.white,
                                ),
                              ),
                              const SizedBox(height: 4),
                              const Text(
                                'Após o login ou cadastro, o assistente guiado de admissão (CNH, CRLV, biometria e veículo) é liberado automaticamente.',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: OmniTheme.slate300,
                                  height: 1.35,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 12),

                        // Opção A: Conta Google Nativa do Celular
                        ElevatedButton.icon(
                          onPressed:
                              busy ? null : () => _handleGoogleSignIn(p),
                          icon: busy
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: Color(0xFF05080F),
                                  ),
                                )
                              : const Icon(Icons.g_mobiledata_rounded,
                                  size: 26),
                          label: Text(
                            busy
                                ? 'Autenticando...'
                                : 'Continuar com Conta Google do Celular',
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w900,
                            ),
                          ),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.white,
                            foregroundColor: const Color(0xFF0B1120),
                            padding: const EdgeInsets.symmetric(vertical: 14),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(14),
                            ),
                          ),
                        ),

                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 14),
                          child: Row(
                            children: [
                              Expanded(
                                  child: Divider(color: OmniTheme.slate800)),
                              Padding(
                                padding: EdgeInsets.symmetric(horizontal: 10),
                                child: Text(
                                  'OU USE CREDENCIAIS / WP-ADMIN',
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w800,
                                    color: OmniTheme.slate400,
                                    letterSpacing: 0.6,
                                  ),
                                ),
                              ),
                              Expanded(
                                  child: Divider(color: OmniTheme.slate800)),
                            ],
                          ),
                        ),

                        // Seletor Entrar / Criar Conta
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
                                child: _AuthModeTabButton(
                                  label: 'Entrar',
                                  selected: !_isRegisterMode,
                                  onTap: () {
                                    p.clearAuthError();
                                    setState(() {
                                      _isRegisterMode = false;
                                      _localValidationError = null;
                                    });
                                  },
                                ),
                              ),
                              Expanded(
                                child: _AuthModeTabButton(
                                  label: 'Criar Conta',
                                  selected: _isRegisterMode,
                                  onTap: () {
                                    p.clearAuthError();
                                    setState(() {
                                      _isRegisterMode = true;
                                      _localValidationError = null;
                                    });
                                  },
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 12),

                        if (errorMsg != null && errorMsg.trim().isNotEmpty) ...[
                          Container(
                            margin: const EdgeInsets.only(bottom: 12),
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: OmniTheme.alpha(OmniTheme.rose500, 0.14),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                  color: OmniTheme.alpha(
                                      OmniTheme.rose500, 0.65)),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    const Icon(
                                      Icons.error_outline_rounded,
                                      size: 17,
                                      color: OmniTheme.rose500,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        errorMsg,
                                        style: const TextStyle(
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.w700,
                                          color: Colors.white,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                if (errorMsg.contains('Servidor PHP') ||
                                    errorMsg.contains('Laragon')) ...[
                                  const SizedBox(height: 8),
                                  OutlinedButton.icon(
                                    onPressed: () =>
                                        showBackendDomainDialog(context),
                                    icon: const Icon(Icons.dns_rounded,
                                        size: 14, color: OmniTheme.neonCyan),
                                    label: const Text(
                                      'Configurar IP / Domínio Agora',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w800,
                                        color: OmniTheme.neonCyan,
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],

                        // Formulário principal (Entrar vs Criar Conta)
                        Container(
                          padding: const EdgeInsets.all(16),
                          decoration: OmniTheme.neonCardDecoration(),
                          child: _isRegisterMode
                              ? _buildRegisterForm(p, busy, regCpfValid,
                                  regCpfDigits.length)
                              : _buildLoginForm(p, busy),
                        ),

                        const SizedBox(height: 12),
                        // Rodapé informativo do Servidor configurado
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: OmniTheme.slate950,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: OmniTheme.slate800),
                          ),
                          child: Row(
                            children: [
                              const Icon(Icons.info_outline_rounded,
                                  size: 16, color: OmniTheme.neonCyan),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'Endpoint ativo: ${p.backendAjaxUrl}',
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: OmniTheme.monoStyle(
                                    fontSize: 10,
                                    color: OmniTheme.slate400,
                                  ),
                                ),
                              ),
                              TextButton(
                                onPressed: () =>
                                    showBackendDomainDialog(context),
                                child: const Text(
                                  'Alterar IP',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w800,
                                    color: OmniTheme.neonCyan,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLoginForm(OmniDriverProvider p, bool busy) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          controller: _loginIdentifierCtrl,
          keyboardType: TextInputType.emailAddress,
          autocorrect: false,
          enableSuggestions: false,
          style: const TextStyle(color: Colors.white, fontSize: 13.5),
          decoration: const InputDecoration(
            labelText: 'E-mail ou Usuário (inclui wp-admin)',
            hintText: 'seu@email.com ou usuário administrativo',
            prefixIcon: Icon(Icons.person_outline_rounded, size: 19),
          ),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _loginCpfCtrl,
          keyboardType: TextInputType.number,
          onChanged: (v) => _onCpfChanged(_loginCpfCtrl, v),
          style: OmniTheme.monoStyle(fontSize: 13, color: Colors.white),
          decoration: const InputDecoration(
            labelText: 'CPF (Opcional no login)',
            hintText: '000.000.000-00 • Não exigido para wp-admin',
            prefixIcon: Icon(Icons.badge_outlined, size: 19),
          ),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _loginPassCtrl,
          obscureText: _obscureLoginPass,
          style: const TextStyle(color: Colors.white, fontSize: 13.5),
          onSubmitted: (_) => busy ? null : _submitLogin(p),
          decoration: InputDecoration(
            labelText: 'Senha',
            prefixIcon: const Icon(Icons.lock_outline_rounded, size: 19),
            suffixIcon: IconButton(
              onPressed: () =>
                  setState(() => _obscureLoginPass = !_obscureLoginPass),
              icon: Icon(
                _obscureLoginPass
                    ? Icons.visibility_outlined
                    : Icons.visibility_off_outlined,
                size: 19,
                color: OmniTheme.slate400,
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: OmniTheme.alpha(OmniTheme.amber400, 0.08),
            borderRadius: BorderRadius.circular(10),
            border:
                Border.all(color: OmniTheme.alpha(OmniTheme.amber400, 0.3)),
          ),
          child: const Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.admin_panel_settings_rounded,
                  size: 16, color: OmniTheme.amber400),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Dono do aplicativo: entre com seu usuário e senha reais do wp-admin (CPF não necessário) para liberar o Painel Admin e motorista pré-aprovado em teste.',
                  style: TextStyle(
                    fontSize: 10.5,
                    color: OmniTheme.slate300,
                    height: 1.35,
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        ElevatedButton.icon(
          onPressed: busy ? null : () => _submitLogin(p),
          icon: const Icon(Icons.login_rounded, size: 18),
          label: Text(
            busy ? 'Validando no Servidor...' : 'Entrar no OMNI Motorista',
            style: const TextStyle(fontWeight: FontWeight.w900),
          ),
          style: ElevatedButton.styleFrom(
            padding: const EdgeInsets.symmetric(vertical: 14),
          ),
        ),
      ],
    );
  }

  Widget _buildRegisterForm(
    OmniDriverProvider p,
    bool busy,
    bool cpfValid,
    int cpfDigitsLen,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          controller: _regNameCtrl,
          textCapitalization: TextCapitalization.words,
          style: const TextStyle(color: Colors.white, fontSize: 13.5),
          decoration: const InputDecoration(
            labelText: 'Nome Completo *',
            hintText: 'Conforme consta na CNH / RG',
            prefixIcon: Icon(Icons.person_rounded, size: 19),
          ),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _regEmailCtrl,
          keyboardType: TextInputType.emailAddress,
          autocorrect: false,
          style: const TextStyle(color: Colors.white, fontSize: 13.5),
          decoration: const InputDecoration(
            labelText: 'E-mail Pessoal *',
            hintText: 'motorista@exemplo.com',
            prefixIcon: Icon(Icons.email_outlined, size: 19),
          ),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _regCpfCtrl,
          keyboardType: TextInputType.number,
          onChanged: (v) => _onCpfChanged(_regCpfCtrl, v),
          style: OmniTheme.monoStyle(fontSize: 13, color: Colors.white),
          decoration: InputDecoration(
            labelText: 'CPF (Obrigatório • Módulo 11) *',
            hintText: '000.000.000-00',
            prefixIcon: const Icon(Icons.badge_rounded, size: 19),
            suffixIcon: cpfDigitsLen == 11
                ? Icon(
                    cpfValid ? Icons.check_circle_rounded : Icons.cancel_rounded,
                    size: 19,
                    color:
                        cpfValid ? OmniTheme.neonEmerald : OmniTheme.rose500,
                  )
                : null,
          ),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _regPhoneCtrl,
          keyboardType: TextInputType.phone,
          style: const TextStyle(color: Colors.white, fontSize: 13.5),
          decoration: const InputDecoration(
            labelText: 'WhatsApp / Telefone (Opcional)',
            hintText: '(47) 99999-0000',
            prefixIcon: Icon(Icons.phone_android_rounded, size: 19),
          ),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _regPassCtrl,
          obscureText: _obscureRegPass,
          style: const TextStyle(color: Colors.white, fontSize: 13.5),
          decoration: InputDecoration(
            labelText: 'Senha (mín. 6 caracteres) *',
            prefixIcon: const Icon(Icons.lock_outline_rounded, size: 19),
            suffixIcon: IconButton(
              onPressed: () =>
                  setState(() => _obscureRegPass = !_obscureRegPass),
              icon: Icon(
                _obscureRegPass
                    ? Icons.visibility_outlined
                    : Icons.visibility_off_outlined,
                size: 19,
                color: OmniTheme.slate400,
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _regConfirmPassCtrl,
          obscureText: _obscureRegPass,
          style: const TextStyle(color: Colors.white, fontSize: 13.5),
          onSubmitted: (_) => busy ? null : _submitRegister(p),
          decoration: const InputDecoration(
            labelText: 'Confirmar Senha *',
            prefixIcon: Icon(Icons.lock_reset_rounded, size: 19),
          ),
        ),
        const SizedBox(height: 10),
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: OmniTheme.alpha(OmniTheme.neonEmerald, 0.08),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
                color: OmniTheme.alpha(OmniTheme.neonEmerald, 0.3)),
          ),
          child: const Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.mark_email_read_outlined,
                  size: 16, color: OmniTheme.neonEmerald),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Verificação gratuita de e-mail via Firebase Auth (sem custo). SMS por telefone fica disponível apenas como contingência opcional sem bloquear seu cadastro.',
                  style: TextStyle(
                    fontSize: 10.5,
                    color: OmniTheme.slate300,
                    height: 1.35,
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        ElevatedButton.icon(
          onPressed: busy ? null : () => _submitRegister(p),
          icon: const Icon(Icons.person_add_alt_1_rounded, size: 18),
          label: Text(
            busy ? 'Criando Conta...' : 'Criar Conta e Iniciar Admissão',
            style: const TextStyle(fontWeight: FontWeight.w900),
          ),
          style: ElevatedButton.styleFrom(
            padding: const EdgeInsets.symmetric(vertical: 14),
          ),
        ),
      ],
    );
  }
}

class _AuthModeTabButton extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _AuthModeTabButton({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 10),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected
              ? OmniTheme.alpha(OmniTheme.neonCyan, 0.2)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
          border: selected
              ? Border.all(color: OmniTheme.alpha(OmniTheme.neonCyan, 0.65))
              : null,
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w900,
            color: selected ? OmniTheme.neonCyan : OmniTheme.slate400,
          ),
        ),
      ),
    );
  }
}
