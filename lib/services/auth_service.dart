import 'dart:convert';
import 'dart:math';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:google_sign_in/google_sign_in.dart';
import '../models/omni_models.dart';

class OmniGoogleAuthResult {
  final bool success;
  final String email;
  final String name;
  final String googleSub;
  final String idToken;
  final String firebaseUid;
  final String? error;

  const OmniGoogleAuthResult({
    required this.success,
    this.email = '',
    this.name = '',
    this.googleSub = '',
    this.idToken = '',
    this.firebaseUid = '',
    this.error,
  });
}

class OmniFirebaseEmailResult {
  final bool attempted;
  final bool verified;
  final bool verificationEmailSent;
  final String firebaseUid;
  final String? message;

  const OmniFirebaseEmailResult({
    this.attempted = false,
    this.verified = false,
    this.verificationEmailSent = false,
    this.firebaseUid = '',
    this.message,
  });
}

/// Serviço seguro de sessão persistente, Google Sign-In nativo e verificação gratuita de e-mail via Firebase Auth
class OmniAuthService {
  static const String _sessionStorageKey = 'omni_auth_session_v2';
  static const String _deviceIdStorageKey = 'omni_auth_device_id_v2';

  final FlutterSecureStorage _secureStorage = const FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );

  final GoogleSignIn _googleSignIn = GoogleSignIn(
    scopes: const <String>['email', 'profile'],
  );

  String? _cachedDeviceId;

  String get currentPlatform =>
      defaultTargetPlatform == TargetPlatform.iOS ? 'ios' : 'android';

  Future<String> getOrCreateDeviceId() async {
    if (_cachedDeviceId != null && _cachedDeviceId!.isNotEmpty) {
      return _cachedDeviceId!;
    }
    try {
      final existing = await _secureStorage.read(key: _deviceIdStorageKey);
      if (existing != null && existing.trim().isNotEmpty) {
        _cachedDeviceId = existing.trim();
        return _cachedDeviceId!;
      }
    } catch (_) {}

    final rng = Random.secure();
    final bytes = List<int>.generate(12, (_) => rng.nextInt(256));
    final hex =
        bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final generated = 'omni_dev_${currentPlatform}_$hex';
    _cachedDeviceId = generated;
    try {
      await _secureStorage.write(key: _deviceIdStorageKey, value: generated);
    } catch (_) {}
    return generated;
  }

  Future<void> saveSession(OmniAuthSession session) async {
    try {
      await _secureStorage.write(
        key: _sessionStorageKey,
        value: jsonEncode(session.toJson()),
      );
    } catch (e) {
      debugPrint('[OMNI Auth] Falha ao persistir sessão segura: $e');
    }
  }

  Future<OmniAuthSession?> loadSession() async {
    try {
      final raw = await _secureStorage.read(key: _sessionStorageKey);
      if (raw == null || raw.trim().isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      final session = OmniAuthSession.fromJson(decoded);
      if (session.sessionToken.isEmpty || session.driverId.isEmpty) {
        return null;
      }
      return session;
    } catch (_) {
      return null;
    }
  }

  Future<void> clearSession() async {
    try {
      await _secureStorage.delete(key: _sessionStorageKey);
    } catch (_) {}
  }

  /// Opção A: Login com conta Google nativa do aparelho + credencial Firebase Auth
  Future<OmniGoogleAuthResult> signInWithGoogleNative() async {
    try {
      try {
        await _googleSignIn.signOut();
      } catch (_) {}

      final account = await _googleSignIn.signIn();
      if (account == null) {
        return const OmniGoogleAuthResult(
          success: false,
          error: 'Seleção de conta Google cancelada pelo usuário.',
        );
      }

      final auth = await account.authentication;
      final idToken = (auth.idToken ?? '').trim();
      final accessToken = (auth.accessToken ?? '').trim();
      String firebaseUid = '';

      if (Firebase.apps.isNotEmpty) {
        try {
          final cred = GoogleAuthProvider.credential(
            accessToken: accessToken.isNotEmpty ? accessToken : null,
            idToken: idToken.isNotEmpty ? idToken : null,
          );
          final userCred =
              await FirebaseAuth.instance.signInWithCredential(cred);
          firebaseUid = userCred.user?.uid ?? '';
        } catch (e) {
          debugPrint('[OMNI Auth] Aviso Firebase Google credential: $e');
        }
      }

      return OmniGoogleAuthResult(
        success: true,
        email: account.email.trim().toLowerCase(),
        name: (account.displayName ?? '').trim(),
        googleSub: account.id.trim(),
        idToken: idToken,
        firebaseUid: firebaseUid,
      );
    } catch (e) {
      // Fallback via Firebase Auth Provider caso Play Services/SHA-1 local ainda não esteja configurado
      if (Firebase.apps.isNotEmpty) {
        try {
          final provider = GoogleAuthProvider()
            ..addScope('email')
            ..addScope('profile');
          final userCred =
              await FirebaseAuth.instance.signInWithProvider(provider);
          final user = userCred.user;
          if (user != null && (user.email ?? '').trim().isNotEmpty) {
            return OmniGoogleAuthResult(
              success: true,
              email: user.email!.trim().toLowerCase(),
              name: (user.displayName ?? '').trim(),
              googleSub: user.uid,
              idToken: '',
              firebaseUid: user.uid,
            );
          }
        } catch (_) {}
      }

      final errStr = e.toString();
      String friendly =
          'Não foi possível autenticar com a conta Google do aparelho.';
      if (errStr.contains('ApiException: 10') ||
          errStr.contains('DEVELOPER_ERROR')) {
        friendly =
            'Google Sign-In requer google-services.json com o SHA-1 deste APK no Firebase Console. Você também pode entrar/criar conta com E-mail, CPF e Senha.';
      } else if (errStr.contains('network_error') ||
          errStr.contains('ApiException: 7')) {
        friendly =
            'Sem conexão para autenticar com o Google. Verifique a internet do aparelho.';
      }
      return OmniGoogleAuthResult(success: false, error: friendly);
    }
  }

  /// Opção B (Cadastro): Cria ou sincroniza usuário no Firebase Auth sem custo para disparo do link de verificação
  Future<OmniFirebaseEmailResult> registerFirebaseEmailVerification({
    required String email,
    required String password,
    required String fullName,
  }) async {
    if (Firebase.apps.isEmpty) {
      return const OmniFirebaseEmailResult(
        attempted: false,
        message: 'Firebase Auth indisponível neste build.',
      );
    }
    try {
      final fbAuth = FirebaseAuth.instance;
      UserCredential cred;
      try {
        cred = await fbAuth.createUserWithEmailAndPassword(
          email: email.trim(),
          password: password,
        );
      } on FirebaseAuthException catch (e) {
        if (e.code == 'email-already-in-use') {
          cred = await fbAuth.signInWithEmailAndPassword(
            email: email.trim(),
            password: password,
          );
        } else {
          return OmniFirebaseEmailResult(
            attempted: true,
            message: 'Aviso Firebase Auth (${e.code}): ${e.message ?? ''}',
          );
        }
      }

      final user = cred.user;
      if (user == null) {
        return const OmniFirebaseEmailResult(attempted: true);
      }
      if (fullName.trim().isNotEmpty) {
        try {
          await user.updateDisplayName(fullName.trim());
        } catch (_) {}
      }
      await user.reload();
      final refreshed = fbAuth.currentUser ?? user;
      bool sent = false;
      if (!refreshed.emailVerified) {
        try {
          await refreshed.sendEmailVerification();
          sent = true;
        } catch (_) {}
      }
      return OmniFirebaseEmailResult(
        attempted: true,
        verified: refreshed.emailVerified,
        verificationEmailSent: sent,
        firebaseUid: refreshed.uid,
        message: refreshed.emailVerified
            ? 'E-mail já verificado.'
            : (sent
                ? 'Link gratuito de verificação enviado para ${email.trim()}.'
                : 'Conta registrada no Firebase Auth.'),
      );
    } catch (e) {
      return OmniFirebaseEmailResult(
        attempted: true,
        message: 'Não foi possível preparar verificação de e-mail: $e',
      );
    }
  }

  /// Sincroniza usuário existente de motorista no Firebase Auth para consultar emailVerified
  Future<OmniFirebaseEmailResult> syncCredentialsFirebaseStatus({
    required String email,
    required String password,
  }) async {
    if (Firebase.apps.isEmpty || !email.contains('@')) {
      return const OmniFirebaseEmailResult(attempted: false);
    }
    try {
      final fbAuth = FirebaseAuth.instance;
      final current = fbAuth.currentUser;
      User? user = current;
      if (user == null ||
          (user.email ?? '').trim().toLowerCase() !=
              email.trim().toLowerCase()) {
        final cred = await fbAuth.signInWithEmailAndPassword(
          email: email.trim(),
          password: password,
        );
        user = cred.user;
      }
      if (user == null) {
        return const OmniFirebaseEmailResult(attempted: true);
      }
      await user.reload();
      final refreshed = fbAuth.currentUser ?? user;
      return OmniFirebaseEmailResult(
        attempted: true,
        verified: refreshed.emailVerified,
        firebaseUid: refreshed.uid,
      );
    } catch (_) {
      return const OmniFirebaseEmailResult(attempted: true);
    }
  }

  Future<OmniFirebaseEmailResult> sendVerificationEmailNow() async {
    if (Firebase.apps.isEmpty) {
      return const OmniFirebaseEmailResult(
        attempted: false,
        message: 'Firebase não inicializado neste dispositivo.',
      );
    }
    try {
      final fbAuth = FirebaseAuth.instance;
      final user = fbAuth.currentUser;
      if (user == null) {
        return const OmniFirebaseEmailResult(
          attempted: true,
          message:
              'Entre novamente com e-mail e senha para reenviar o link de verificação.',
        );
      }
      await user.reload();
      final refreshed = fbAuth.currentUser ?? user;
      if (refreshed.emailVerified) {
        return OmniFirebaseEmailResult(
          attempted: true,
          verified: true,
          firebaseUid: refreshed.uid,
          message: 'Seu e-mail já está confirmado ✓',
        );
      }
      await refreshed.sendEmailVerification();
      return OmniFirebaseEmailResult(
        attempted: true,
        verified: false,
        verificationEmailSent: true,
        firebaseUid: refreshed.uid,
        message:
            'Link de verificação enviado para ${refreshed.email ?? 'seu e-mail'}. Abra sua caixa de entrada e toque no link.',
      );
    } on FirebaseAuthException catch (e) {
      return OmniFirebaseEmailResult(
        attempted: true,
        message: e.code == 'too-many-requests'
            ? 'Aguarde alguns instantes antes de solicitar outro e-mail de verificação.'
            : (e.message ?? 'Não foi possível enviar o e-mail de verificação.'),
      );
    } catch (e) {
      return OmniFirebaseEmailResult(
        attempted: true,
        message: 'Falha ao enviar verificação: $e',
      );
    }
  }

  Future<OmniFirebaseEmailResult> checkEmailVerifiedNow() async {
    if (Firebase.apps.isEmpty) {
      return const OmniFirebaseEmailResult(attempted: false);
    }
    try {
      final fbAuth = FirebaseAuth.instance;
      final user = fbAuth.currentUser;
      if (user == null) {
        return const OmniFirebaseEmailResult(
          attempted: true,
          message:
              'Sessão Firebase Auth não ativa; verifique novamente após entrar com e-mail e senha.',
        );
      }
      await user.reload();
      final refreshed = fbAuth.currentUser ?? user;
      return OmniFirebaseEmailResult(
        attempted: true,
        verified: refreshed.emailVerified,
        firebaseUid: refreshed.uid,
        message: refreshed.emailVerified
            ? 'E-mail confirmado com sucesso!'
            : 'E-mail ainda não confirmado. Clique no link enviado à sua caixa de entrada.',
      );
    } catch (e) {
      return OmniFirebaseEmailResult(
        attempted: true,
        message: 'Erro ao consultar status do e-mail: $e',
      );
    }
  }

  Future<void> signOutAll() async {
    await clearSession();
    try {
      await _googleSignIn.signOut();
    } catch (_) {}
    if (Firebase.apps.isNotEmpty) {
      try {
        await FirebaseAuth.instance.signOut();
      } catch (_) {}
    }
  }
}
