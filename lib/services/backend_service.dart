import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../config/omni_integration_contracts.dart';

/// Contrato Canônico OMNI Roteamento Híbrido (omni_get_router_nonce + omni_global_router)
/// + Fallback Offline + ViaCEP + Geocodificação Reversa + Firebase RTDB REST
class OmniBackendService extends ChangeNotifier {
  static const String defaultBaseUrl = OmniRouterConfig.baseUrl;
  static const String nonceAction = OmniRouterConfig.nonceAction;
  static const String ajaxAction = OmniRouterConfig.routerAction;
  static const String defaultBackendFile = OmniRouterConfig.backendFile;
  static const String defaultClassName = OmniRouterConfig.className;
  static const String firebaseRtdbUrl = OmniRtdbConfig.baseUrl;

  String _configuredDomain = OmniRouterConfig.defaultDomain;
  String _configuredScheme = OmniRouterConfig.defaultScheme;
  String _ajaxUrl = OmniRouterConfig.baseUrl;
  bool _hasCustomDomainCached = false;
  bool _domainLoaded = false;
  bool _isTestingRouter = false;
  int _endpointEpoch = 0;
  Future<String?>? _inFlightNonceFuture;
  int _inFlightNonceEpoch = -1;
  DateTime? _unreachableUntil;
  String? _unreachableUntilHost;
  String? _verifiedAjaxUrl;
  static const String _offlineOutboxStorageKey = 'omni_offline_trip_outbox_v1';
  static const Set<String> _outboxableMethods = {
    OmniBackendMethods.tripAccept,
    OmniBackendMethods.tripArrived,
    OmniBackendMethods.tripValidateOtp,
    OmniBackendMethods.tripStart,
    OmniBackendMethods.tripFinish,
    OmniBackendMethods.tripCancel,
    OmniBackendMethods.tripChatSend,
    OmniBackendMethods.tripSosTrigger,
    OmniBackendMethods.tripDisputeSubmit,
    OmniBackendMethods.availabilityToggle,
  };

  String? _jwtToken;
  String? _cachedNonce;
  final List<Map<String, dynamic>> _offlineQueue = [];
  bool _offlineQueueLoaded = false;
  bool _isFlushingOfflineQueue = false;

  HttpClient? _rawHttpClient;
  http.Client? _httpClient;

  http.Client get _client {
    if (_httpClient != null) return _httpClient!;
    final raw = HttpClient()
      ..connectionTimeout = OmniRouterConfig.tcpConnectTimeout
      ..idleTimeout = const Duration(seconds: 30)
      ..autoUncompress = true
      ..findProxy = ((Uri uri) {
        if (_isLocalOrConfiguredHost(uri.host)) return 'DIRECT';
        return HttpClient.findProxyFromEnvironment(uri);
      })
      ..badCertificateCallback = (X509Certificate cert, String host, int port) {
        return _isLocalOrConfiguredHost(host);
      };
    _rawHttpClient = raw;
    _httpClient = IOClient(raw);
    return _httpClient!;
  }

  bool _isLocalOrConfiguredHost(String host) {
    final lower = host.trim().toLowerCase();
    if (lower.isEmpty) return false;
    final configuredHost = (Uri.tryParse(_configuredDomain)?.host ?? '').toLowerCase();
    if (configuredHost.isNotEmpty && lower == configuredHost) return true;
    if (lower == 'localhost' || lower == '127.0.0.1' || lower == '10.0.2.2') {
      return true;
    }
    if (lower.startsWith('192.168.') || lower.startsWith('10.')) return true;
    final m172 = RegExp(r'^172\.(\d{1,3})\.').firstMatch(lower);
    if (m172 != null) {
      final second = int.tryParse(m172.group(1) ?? '') ?? 0;
      if (second >= 16 && second <= 31) return true;
    }
    if (lower.endsWith('.local') ||
        lower.endsWith('.test') ||
        lower.endsWith('.lan') ||
        lower.endsWith('.home')) {
      return true;
    }
    return false;
  }

  void _resetHttpClient() {
    final raw = _rawHttpClient;
    final client = _httpClient;
    _rawHttpClient = null;
    _httpClient = null;
    try {
      raw?.close(force: true);
    } catch (_) {}
    try {
      client?.close();
    } catch (_) {}
  }

  dynamic _decodeJsonSafely(String rawBody) {
    var clean = rawBody.trim();
    if (clean.isEmpty) return null;
    if (clean.codeUnitAt(0) == 0xFEFF) {
      clean = clean.substring(1).trim();
    }
    try {
      return jsonDecode(clean);
    } catch (_) {
      final objStart = clean.indexOf('{');
      final objEnd = clean.lastIndexOf('}');
      if (objStart >= 0 && objEnd > objStart) {
        try {
          return jsonDecode(clean.substring(objStart, objEnd + 1));
        } catch (_) {}
      }
      final arrStart = clean.indexOf('[');
      final arrEnd = clean.lastIndexOf(']');
      if (arrStart >= 0 && arrEnd > arrStart) {
        try {
          return jsonDecode(clean.substring(arrStart, arrEnd + 1));
        } catch (_) {}
      }
      return null;
    }
  }

  int get offlineQueueCount => _offlineQueue.length;
  String? get cachedNonce => _cachedNonce;
  String get configuredDomain => _configuredDomain;
  String get configuredScheme => _configuredScheme;
  String get resolvedAjaxUrl => _ajaxUrl;
  String get baseUrl => _ajaxUrl;
  bool get hasCustomDomainCached => _hasCustomDomainCached;
  bool get hasAuthToken => _jwtToken != null && _jwtToken!.trim().isNotEmpty;
  String? get authToken => _jwtToken;

  void setAuthToken(String? token) {
    final clean = token?.trim();
    _jwtToken = (clean == null || clean.isEmpty) ? null : clean;
    notifyListeners();
  }

  void clearAuthToken() {
    _jwtToken = null;
    notifyListeners();
  }

  void clearCachedNonce() {
    _cachedNonce = null;
  }

  /// Carrega o protocolo (http/https) e o domínio/servidor salvos em cache (SharedPreferences)
  Future<void> loadConfiguredDomain() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedScheme = prefs.getString(OmniRouterConfig.schemeStorageKey);
      _configuredScheme = OmniRouterConfig.normalizeScheme(savedScheme);

      final saved = prefs.getString(OmniRouterConfig.domainStorageKey);
      await _ensureOfflineQueueLoaded(prefs);
      if (saved != null && saved.trim().isNotEmpty) {
        _configuredDomain = OmniRouterConfig.normalizeBackendDomain(
          saved,
          preferredScheme: _configuredScheme,
        );
        _ajaxUrl = OmniRouterConfig.resolveAjaxEndpointFromDomain(
          _configuredDomain,
          preferredScheme: _configuredScheme,
        );
        _hasCustomDomainCached = true;
      } else {
        _configuredDomain = OmniRouterConfig.normalizeBackendDomain(
          '',
          preferredScheme: _configuredScheme,
        );
        _ajaxUrl = OmniRouterConfig.resolveAjaxEndpointFromDomain(
          _configuredDomain,
          preferredScheme: _configuredScheme,
        );
        _hasCustomDomainCached = false;
      }
      final cachedWorkingUrl =
          prefs.getString(OmniRouterConfig.cachedWorkingUrlKey);
      final cachedWorkingDomain =
          prefs.getString(OmniRouterConfig.cachedWorkingDomainKey);
      final cachedWorkingScheme =
          Uri.tryParse(cachedWorkingUrl ?? '')?.scheme.toLowerCase();
      if (cachedWorkingUrl != null &&
          cachedWorkingUrl.trim().isNotEmpty &&
          cachedWorkingDomain == _configuredDomain &&
          cachedWorkingScheme == _configuredScheme) {
        _ajaxUrl = cachedWorkingUrl.trim();
        _verifiedAjaxUrl = _ajaxUrl;
      }
    } catch (_) {
      _configuredScheme = OmniRouterConfig.defaultScheme;
      _configuredDomain = OmniRouterConfig.defaultDomain;
      _ajaxUrl = OmniRouterConfig.baseUrl;
      _hasCustomDomainCached = false;
    }
    _domainLoaded = true;
    notifyListeners();
  }

  Future<void> _persistWorkingEndpoint(String domain, String workingAjaxUrl) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(OmniRouterConfig.schemeStorageKey, _configuredScheme);
      await prefs.setString(OmniRouterConfig.domainStorageKey, domain);
      await prefs.setString(OmniRouterConfig.cachedWorkingDomainKey, domain);
      await prefs.setString(OmniRouterConfig.cachedWorkingUrlKey, workingAjaxUrl);
    } catch (_) {}
  }

  /// Seleciona e salva imediatamente em cache o protocolo exclusivo (`http` ou `https`)
  Future<Map<String, String>> setConfiguredScheme(
    String rawScheme, {
    String? currentRawDomain,
  }) async {
    final normalizedScheme = OmniRouterConfig.normalizeScheme(rawScheme);
    final baseInput =
        (currentRawDomain != null && currentRawDomain.trim().isNotEmpty)
            ? currentRawDomain
            : _configuredDomain;
    final normalizedDomain = OmniRouterConfig.isValidBackendDomainInput(
      baseInput,
      preferredScheme: normalizedScheme,
    )
        ? OmniRouterConfig.normalizeBackendDomain(
            baseInput,
            preferredScheme: normalizedScheme,
          )
        : OmniRouterConfig.normalizeBackendDomain(
            _configuredDomain,
            preferredScheme: normalizedScheme,
          );
    final resolvedUrl = OmniRouterConfig.resolveAjaxEndpointFromDomain(
      normalizedDomain,
      preferredScheme: normalizedScheme,
    );

    ++_endpointEpoch;
    _configuredScheme = normalizedScheme;
    _configuredDomain = normalizedDomain;
    _ajaxUrl = resolvedUrl;
    _verifiedAjaxUrl = null;
    _domainLoaded = true;
    _cachedNonce = null;
    _inFlightNonceFuture = null;
    _inFlightNonceEpoch = -1;
    _unreachableUntil = null;
    _unreachableUntilHost = null;
    _resetHttpClient();

    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(OmniRouterConfig.schemeStorageKey, normalizedScheme);
      if (_hasCustomDomainCached ||
          (currentRawDomain != null && currentRawDomain.trim().isNotEmpty)) {
        _hasCustomDomainCached = true;
        await prefs.setString(
            OmniRouterConfig.domainStorageKey, normalizedDomain);
      }
      await prefs.remove(OmniRouterConfig.cachedWorkingUrlKey);
      await prefs.remove(OmniRouterConfig.cachedWorkingDomainKey);
    } catch (_) {}

    notifyListeners();
    return {
      'scheme': normalizedScheme,
      'domain': normalizedDomain,
      'ajaxUrl': resolvedUrl,
    };
  }

  /// Salva o domínio/IP + protocolo selecionado no cache local (SharedPreferences),
  /// cancela sockets antigos via epoch e pré-aquece candidatos estritamente no protocolo ativo.
  Future<Map<String, String>> saveConfiguredDomain(
    String rawDomain, {
    String? scheme,
    bool prewarm = true,
  }) async {
    final activeScheme = scheme != null
        ? OmniRouterConfig.normalizeScheme(scheme)
        : _configuredScheme;

    if (rawDomain.trim().isNotEmpty &&
        !OmniRouterConfig.isValidBackendDomainInput(
          rawDomain,
          preferredScheme: activeScheme,
        )) {
      throw const FormatException(
          'Formato de domínio ou IP inválido. Exemplos: 192.168.12.9/servshop ou meusite.com.br');
    }

    final normalized = OmniRouterConfig.normalizeBackendDomain(
      rawDomain,
      preferredScheme: activeScheme,
    );
    final resolved = OmniRouterConfig.resolveAjaxEndpointFromDomain(
      normalized,
      preferredScheme: activeScheme,
    );

    final reqEpoch = ++_endpointEpoch;
    _configuredScheme = activeScheme;
    _configuredDomain = normalized;
    _ajaxUrl = resolved;
    _verifiedAjaxUrl = null;
    _hasCustomDomainCached = true;
    _domainLoaded = true;
    _cachedNonce = null;
    _inFlightNonceFuture = null;
    _inFlightNonceEpoch = -1;
    _unreachableUntil = null;
    _unreachableUntilHost = null;
    _resetHttpClient();

    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(OmniRouterConfig.schemeStorageKey, activeScheme);
      await prefs.setString(OmniRouterConfig.domainStorageKey, normalized);
      await prefs.remove(OmniRouterConfig.cachedWorkingUrlKey);
      await prefs.remove(OmniRouterConfig.cachedWorkingDomainKey);
    } catch (_) {}

    notifyListeners();
    if (prewarm) {
      unawaited(_prewarmBestCandidate(normalized, reqEpoch));
    }
    return {'scheme': activeScheme, 'domain': normalized, 'ajaxUrl': resolved};
  }

  /// Restaura o domínio e protocolo padrão (`http`) e limpa chaves personalizadas do cache
  Future<Map<String, String>> resetConfiguredDomain() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
          OmniRouterConfig.schemeStorageKey, OmniRouterConfig.defaultScheme);
      await prefs.remove(OmniRouterConfig.domainStorageKey);
      await prefs.remove(OmniRouterConfig.cachedWorkingUrlKey);
      await prefs.remove(OmniRouterConfig.cachedWorkingDomainKey);
    } catch (_) {}

    final reqEpoch = ++_endpointEpoch;
    _configuredScheme = OmniRouterConfig.defaultScheme;
    _configuredDomain = OmniRouterConfig.defaultDomain;
    _ajaxUrl = OmniRouterConfig.baseUrl;
    _verifiedAjaxUrl = null;
    _hasCustomDomainCached = false;
    _domainLoaded = true;
    _cachedNonce = null;
    _inFlightNonceFuture = null;
    _inFlightNonceEpoch = -1;
    _unreachableUntil = null;
    _unreachableUntilHost = null;
    _resetHttpClient();
    notifyListeners();
    unawaited(_prewarmBestCandidate(_configuredDomain, reqEpoch));
    return {
      'scheme': _configuredScheme,
      'domain': _configuredDomain,
      'ajaxUrl': _ajaxUrl,
    };
  }

  Future<String?> _prewarmBestCandidate(String domainInput, int reqEpoch) async {
    final candidates = OmniRouterConfig.candidateAjaxEndpoints(
      domainInput,
      preferredScheme: _configuredScheme,
    );
    if (candidates.isEmpty) return null;
    final winner = Completer<
        ({
          String candidate,
          String nonce,
          String? resolvedEndpoint,
        })?>();
    var pending = candidates.length;
    for (final c in candidates) {
      unawaited(
        _probeNonceAtEndpoint(
          c,
          totalTimeout: OmniRouterConfig.prewarmTimeout,
        ).then((probe) {
          if (probe.nonce != null &&
              probe.nonce!.isNotEmpty &&
              !winner.isCompleted) {
            winner.complete((
              candidate: c,
              nonce: probe.nonce!,
              resolvedEndpoint: probe.resolvedEndpoint,
            ));
          }
        }).whenComplete(() {
          pending--;
          if (pending == 0 && !winner.isCompleted) {
            winner.complete(null);
          }
        }),
      );
    }
    final matched = await winner.future.timeout(
      OmniRouterConfig.prewarmTimeout + const Duration(seconds: 2),
      onTimeout: () => null,
    );
    if (matched != null && reqEpoch == _endpointEpoch) {
      final effectiveUrl = matched.resolvedEndpoint ?? matched.candidate;
      final updatedDomain = OmniRouterConfig.normalizeBackendDomain(
        effectiveUrl,
        preferredScheme: _configuredScheme,
      );
      _configuredDomain = updatedDomain;
      _ajaxUrl = effectiveUrl;
      _verifiedAjaxUrl = effectiveUrl;
      _cachedNonce = matched.nonce;
      _unreachableUntil = null;
      _unreachableUntilHost = null;
      unawaited(_persistWorkingEndpoint(updatedDomain, effectiveUrl));
      notifyListeners();
      return matched.nonce;
    }
    return null;
  }

  Uri _rewriteLoopbackRedirect(Uri currentUri, String locationHeader) {
    final redirected = currentUri.resolve(locationHeader.trim());
    final hostLower = redirected.host.trim().toLowerCase();
    final isLoopbackOrLocalAlias = hostLower == 'localhost' ||
        hostLower == '127.0.0.1' ||
        hostLower == '::1' ||
        hostLower.endsWith('.test') ||
        hostLower.endsWith('.local') ||
        hostLower.endsWith('.lan') ||
        hostLower.endsWith('.home');
    if (isLoopbackOrLocalAlias && hostLower != currentUri.host.toLowerCase()) {
      return redirected.replace(
        scheme: currentUri.scheme,
        host: currentUri.host,
        port: currentUri.hasPort ? currentUri.port : null,
      );
    }
    return redirected;
  }

  Future<
      ({
        String? nonce,
        int? statusCode,
        String? error,
        bool tcpReachable,
        String? resolvedEndpoint,
      })> _probeNonceAtEndpoint(
    String ajaxEndpoint, {
    Duration totalTimeout = OmniRouterConfig.probeNonceTimeout,
  }) async {
    final parsedBase = Uri.tryParse(ajaxEndpoint);
    if (parsedBase == null || parsedBase.host.isEmpty) {
      return (
        nonce: null,
        statusCode: null,
        error: 'Endpoint inválido: $ajaxEndpoint',
        tcpReachable: false,
        resolvedEndpoint: null,
      );
    }

    final budgetSw = Stopwatch()..start();
    Duration remainingBudget() {
      final left = totalTimeout - budgetSw.elapsed;
      return left > const Duration(milliseconds: 500)
          ? left
          : const Duration(milliseconds: 500);
    }

    final connectCap = totalTimeout < OmniRouterConfig.tcpConnectTimeout
        ? totalTimeout
        : OmniRouterConfig.tcpConnectTimeout;

    final probeClient = HttpClient()
      ..connectionTimeout = connectCap
      ..idleTimeout = const Duration(seconds: 15)
      ..autoUncompress = true
      ..findProxy = ((Uri uri) {
        if (_isLocalOrConfiguredHost(uri.host)) return 'DIRECT';
        return HttpClient.findProxyFromEnvironment(uri);
      })
      ..badCertificateCallback = (X509Certificate cert, String host, int port) {
        return _isLocalOrConfiguredHost(host);
      };

    var sawHttpResponse = false;

    try {
      final sep = ajaxEndpoint.contains('?') ? '&' : '?';
      final ts = DateTime.now().millisecondsSinceEpoch;
      var currentUri = Uri.parse('${ajaxEndpoint}${sep}action=$nonceAction&_t=$ts');

      for (var hop = 0; hop < 3; hop++) {
        if (budgetSw.elapsed >= totalTimeout) {
          return (
            nonce: null,
            statusCode: null,
            error: 'Tempo esgotado aguardando resposta de $ajaxEndpoint',
            tcpReachable: sawHttpResponse,
            resolvedEndpoint: null,
          );
        }

        final request =
            await probeClient.getUrl(currentUri).timeout(remainingBudget());
        request.followRedirects = false;
        request.headers.set(HttpHeaders.acceptHeader, 'application/json');
        request.headers.set(
          HttpHeaders.cacheControlHeader,
          'no-cache, no-store, must-revalidate',
        );
        request.headers.set('Pragma', 'no-cache');
        request.headers.set(HttpHeaders.connectionHeader, 'close');
        request.headers.set('X-App-Client', 'OMNI_DRIVER_FLUTTER_V2');

        final response = await request.close().timeout(remainingBudget());
        sawHttpResponse = true;

        if (response.statusCode >= 300 &&
            response.statusCode < 400 &&
            response.headers.value(HttpHeaders.locationHeader) != null) {
          await response
              .drain<void>()
              .timeout(const Duration(seconds: 3))
              .catchError((_) {});
          final loc = response.headers.value(HttpHeaders.locationHeader)!;
          final nextUri = _rewriteLoopbackRedirect(currentUri, loc);
          if (nextUri == currentUri) break;
          currentUri = nextUri;
          continue;
        }

        final body = await utf8.decoder
            .bind(response)
            .join()
            .timeout(remainingBudget());

        if (response.statusCode == 200) {
          final decoded = _decodeJsonSafely(body);
          if (decoded is Map<String, dynamic> && decoded['success'] == true) {
            final data = decoded['data'];
            if (data is Map<String, dynamic> && data['nonce'] != null) {
              final nonce = data['nonce'].toString().trim();
              if (nonce.isNotEmpty) {
                final cleanResolved = currentUri
                    .replace(
                      queryParameters:
                          Map<String, String>.from(currentUri.queryParameters)
                            ..remove('action')
                            ..remove('_t'),
                    )
                    .toString()
                    .replaceFirst(RegExp(r'\?$'), '');
                return (
                  nonce: nonce,
                  statusCode: 200,
                  error: null,
                  tcpReachable: true,
                  resolvedEndpoint: cleanResolved,
                );
              }
            }
          }
          return (
            nonce: null,
            statusCode: 200,
            error: 'HTTP 200 sem nonce válido em $ajaxEndpoint',
            tcpReachable: true,
            resolvedEndpoint: null,
          );
        }

        return (
          nonce: null,
          statusCode: response.statusCode,
          error: 'HTTP ${response.statusCode}',
          tcpReachable: true,
          resolvedEndpoint: null,
        );
      }

      return (
        nonce: null,
        statusCode: 302,
        error: 'Excesso de redirecionamentos em $ajaxEndpoint',
        tcpReachable: true,
        resolvedEndpoint: null,
      );
    } on SocketException catch (e) {
      final port =
          parsedBase.hasPort ? parsedBase.port : (parsedBase.scheme == 'https' ? 443 : 80);
      return (
        nonce: null,
        statusCode: null,
        error: 'Porta $port inacessível em ${parsedBase.host} (${e.message})',
        tcpReachable: false,
        resolvedEndpoint: null,
      );
    } on TimeoutException {
      return (
        nonce: null,
        statusCode: null,
        error: 'Tempo esgotado aguardando PHP/Apache em $ajaxEndpoint',
        tcpReachable: sawHttpResponse,
        resolvedEndpoint: null,
      );
    } catch (e) {
      return (
        nonce: null,
        statusCode: null,
        error: e.toString(),
        tcpReachable: sawHttpResponse,
        resolvedEndpoint: null,
      );
    } finally {
      try {
        probeClient.close(force: true);
      } catch (_) {}
    }
  }

  /// Testa a conexão ao vivo com orçamento ampliado (até 90s) para tolerar cold start PHP/Laragon/Wi-Fi,
  /// retornando imediatamente assim que o primeiro candidato responder com nonce válido.
  Future<Map<String, dynamic>> testRouterConnection() async {
    if (!_domainLoaded) {
      await loadConfiguredDomain();
    }
    final testEpoch = ++_endpointEpoch;
    _cachedNonce = null;
    _inFlightNonceFuture = null;
    _inFlightNonceEpoch = -1;
    _unreachableUntil = null;
    _unreachableUntilHost = null;
    _isTestingRouter = true;
    _resetHttpClient();

    final sw = Stopwatch()..start();
    try {
      return await _runRouterConnectionTest(sw, testEpoch).timeout(
        OmniRouterConfig.connectionTestTimeout + const Duration(seconds: 5),
        onTimeout: () {
          sw.stop();
          return {
            'ok': false,
            'domain': _configuredDomain,
            'ajaxUrl': _ajaxUrl,
            'latencyMs': sw.elapsedMilliseconds,
            'message':
                'Tempo esgotado após ${(sw.elapsedMilliseconds / 1000).toStringAsFixed(1)}s sem resposta de $_ajaxUrl — verifique se o Laragon está aberto, o firewall liberado e o aparelho na mesma rede Wi-Fi.',
          };
        },
      );
    } finally {
      _isTestingRouter = false;
    }
  }

  Future<Map<String, dynamic>> _runRouterConnectionTest(
    Stopwatch sw,
    int testEpoch,
  ) async {
    final candidates = OmniRouterConfig.candidateAjaxEndpoints(
      _configuredDomain,
      preferredScheme: _configuredScheme,
    );
    if (Uri.tryParse(_ajaxUrl)?.scheme.toLowerCase() == _configuredScheme &&
        !candidates.contains(_ajaxUrl)) {
      candidates.insert(0, _ajaxUrl);
    }
    final uniqueCandidates = candidates.toSet().toList();

    final winner = Completer<
        ({
          String candidate,
          String nonce,
          String? resolvedEndpoint,
        })?>();
    var pending = uniqueCandidates.length;
    String? lastProbeError;

    const totalBudget = OmniRouterConfig.connectionTestTimeout;
    for (final candidate in uniqueCandidates) {
      unawaited(
        _probeNonceAtEndpoint(
          candidate,
          totalTimeout: totalBudget,
        ).then((probe) {
          if (probe.nonce != null &&
              probe.nonce!.isNotEmpty &&
              !winner.isCompleted) {
            winner.complete((
              candidate: candidate,
              nonce: probe.nonce!,
              resolvedEndpoint: probe.resolvedEndpoint,
            ));
          } else if (probe.error != null && candidate == _ajaxUrl) {
            lastProbeError = probe.error;
          } else {
            lastProbeError ??= probe.error;
          }
        }).whenComplete(() {
          pending--;
          if (pending == 0 && !winner.isCompleted) {
            winner.complete(null);
          }
        }),
      );
    }

    final matched = await winner.future.timeout(
      totalBudget,
      onTimeout: () => null,
    );

    sw.stop();
    final ms = sw.elapsedMilliseconds;

    if (matched != null && testEpoch == _endpointEpoch) {
      final effectiveUrl = matched.resolvedEndpoint ?? matched.candidate;
      final updatedDomain = OmniRouterConfig.normalizeBackendDomain(
        effectiveUrl,
        preferredScheme: _configuredScheme,
      );
      _configuredDomain = updatedDomain;
      _ajaxUrl = effectiveUrl;
      _verifiedAjaxUrl = effectiveUrl;
      _hasCustomDomainCached = true;
      _cachedNonce = matched.nonce;
      _unreachableUntil = null;
      _unreachableUntilHost = null;
      unawaited(_persistWorkingEndpoint(updatedDomain, effectiveUrl));
      notifyListeners();

      final preview = matched.nonce.length > 6
          ? matched.nonce.substring(0, 6)
          : matched.nonce;
      return {
        'ok': true,
        'scheme': _configuredScheme,
        'domain': _configuredDomain,
        'ajaxUrl': _ajaxUrl,
        'nonce': matched.nonce,
        'latencyMs': ms,
        'message':
            'Conexão $_configuredScheme confirmada! Nonce recebido ($preview...) em ${ms}ms.',
      };
    }

    return {
      'ok': false,
      'scheme': _configuredScheme,
      'domain': _configuredDomain,
      'ajaxUrl': _ajaxUrl,
      'latencyMs': ms,
      'message':
          'Sem resposta ativa em ${_configuredScheme.toUpperCase()} de $_ajaxUrl (${lastProbeError ?? 'tempo esgotado'}) em ${ms}ms — verifique IP/porta do Laragon ou Wi-Fi.',
    };
  }

  /// Normaliza qualquer nome de método para snake_case compatível com sanitize_key() do WordPress
  String _normalizeMethodName(String rawMethod) {
    return rawMethod.trim().replaceAll('.', '_').replaceAll('-', '_').toLowerCase();
  }

  /// Etapa 1: Solicita e faz cache do nonce de segurança em omni_get_router_nonce (single-flight por epoch)
  Future<String?> fetchRouterNonce({bool forceRefresh = false}) async {
    if (!_domainLoaded) {
      await loadConfiguredDomain();
    }
    if (_isTestingRouter) {
      return null;
    }
    if (!forceRefresh && _cachedNonce != null && _cachedNonce!.isNotEmpty) {
      return _cachedNonce;
    }

    final currentUrl = _ajaxUrl;
    if (!forceRefresh &&
        _unreachableUntilHost == currentUrl &&
        _unreachableUntil != null &&
        DateTime.now().isBefore(_unreachableUntil!)) {
      return null;
    }

    final reqEpoch = _endpointEpoch;
    if (_inFlightNonceFuture != null && _inFlightNonceEpoch == reqEpoch) {
      return _inFlightNonceFuture;
    }

    final future = () async {
      try {
        if (_verifiedAjaxUrl != currentUrl) {
          final fastNonce = await _prewarmBestCandidate(
            _configuredDomain,
            reqEpoch,
          );
          if (reqEpoch != _endpointEpoch) return null;
          if (fastNonce != null && fastNonce.isNotEmpty) {
            return fastNonce;
          }
          final candidates = OmniRouterConfig.candidateAjaxEndpoints(
            _configuredDomain,
            preferredScheme: _configuredScheme,
          );
          if (candidates.contains(_ajaxUrl)) {
            _unreachableUntilHost = currentUrl;
            _unreachableUntil = DateTime.now().add(const Duration(seconds: 2));
            return null;
          }
        }

        final probe = await _probeNonceAtEndpoint(
          _ajaxUrl,
          totalTimeout: OmniRouterConfig.probeNonceTimeout,
        );
        if (reqEpoch != _endpointEpoch) {
          return null;
        }
        if (probe.nonce != null && probe.nonce!.isNotEmpty) {
          final effective = probe.resolvedEndpoint ?? _ajaxUrl;
          _ajaxUrl = effective;
          _verifiedAjaxUrl = effective;
          _cachedNonce = probe.nonce;
          _unreachableUntil = null;
          _unreachableUntilHost = null;
          return _cachedNonce;
        }
        if (!probe.tcpReachable) {
          _unreachableUntilHost = currentUrl;
          _unreachableUntil = DateTime.now().add(const Duration(seconds: 2));
        }
        return null;
      } finally {
        if (_inFlightNonceEpoch == reqEpoch) {
          _inFlightNonceFuture = null;
        }
      }
    }();

    _inFlightNonceEpoch = reqEpoch;
    _inFlightNonceFuture = future;
    return future;
  }

  /// Etapa 2: Executa método PHP dinâmico via omni_global_router (POST form-urlencoded)
  Future<Map<String, dynamic>> executar({
    required String targetMethod,
    Map<String, dynamic>? arguments,
    String backendFile = defaultBackendFile,
    String className = defaultClassName,
    String? idempotencyKey,
  }) async {
    final safeMethod = _normalizeMethodName(targetMethod);
    final args = arguments ?? const <String, dynamic>{};
    final customIdemp = (idempotencyKey ?? '').trim();
    final idemp = customIdemp.isNotEmpty
        ? customIdemp
        : 'idemp_${DateTime.now().millisecondsSinceEpoch}_${args.hashCode}';

    if (_isTestingRouter) {
      return _processLocalStateProtocol(safeMethod, args, idemp);
    }

    final requestEpoch = _endpointEpoch;

    try {
      final finalArgs = Map<String, dynamic>.from(args);
      if (_jwtToken != null &&
          _jwtToken!.isNotEmpty &&
          (finalArgs['session_token'] == null ||
              finalArgs['session_token'].toString().trim().isEmpty)) {
        finalArgs['session_token'] = _jwtToken;
      }

      String? nonce = await fetchRouterNonce();
      if (requestEpoch != _endpointEpoch || _isTestingRouter) {
        return _processLocalStateProtocol(safeMethod, args, idemp);
      }

      if (nonce != null && nonce.isNotEmpty) {
        final payloadJson = jsonEncode({
          'backend_file': backendFile,
          'class_name': className,
          'target_method': safeMethod,
          'args': finalArgs,
        });

        http.Response response = await _postRouterRequest(
          nonce: nonce,
          payloadJson: payloadJson,
          idemp: idemp,
        );

        // Se o nonce expirou (HTTP 403), renova uma única vez e reenvia
        if (response.statusCode == 403 &&
            requestEpoch == _endpointEpoch &&
            !_isTestingRouter) {
          nonce = await fetchRouterNonce(forceRefresh: true);
          if (nonce != null &&
              nonce.isNotEmpty &&
              requestEpoch == _endpointEpoch &&
              !_isTestingRouter) {
            response = await _postRouterRequest(
              nonce: nonce,
              payloadJson: payloadJson,
              idemp: idemp,
            );
          }
        }

        if (response.statusCode >= 200 && response.statusCode < 300) {
          final decoded = _decodeJsonSafely(response.body);
          if (decoded is Map<String, dynamic>) {
            return decoded;
          }
          if (decoded != null) {
            return {
              'success': true,
              'data': decoded,
              'timestamp': DateTime.now().toIso8601String(),
            };
          }
        }
      }
    } catch (_) {
      // Fallback gracioso local + RTDB espelhado
    }

    if (!_isTestingRouter && _outboxableMethods.contains(safeMethod)) {
      await _enqueueOfflineAction(
        method: safeMethod,
        args: args,
        backendFile: backendFile,
        className: className,
        idemp: idemp,
      );
    }

    return _processLocalStateProtocol(safeMethod, args, idemp);
  }

  Future<void> _ensureOfflineQueueLoaded([SharedPreferences? existingPrefs]) async {
    if (_offlineQueueLoaded) return;
    _offlineQueueLoaded = true;
    try {
      final prefs = existingPrefs ?? await SharedPreferences.getInstance();
      final raw = prefs.getString(_offlineOutboxStorageKey);
      if (raw != null && raw.trim().isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          _offlineQueue
            ..clear()
            ..addAll(decoded
                .whereType<Map>()
                .map((e) => Map<String, dynamic>.from(e)));
        }
      }
    } catch (_) {}
  }

  Future<void> _saveOfflineQueue() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_offlineOutboxStorageKey, jsonEncode(_offlineQueue));
    } catch (_) {}
  }

  Future<void> _enqueueOfflineAction({
    required String method,
    required Map<String, dynamic> args,
    required String backendFile,
    required String className,
    required String idemp,
  }) async {
    await _ensureOfflineQueueLoaded();
    try {
      // Para alternância de disponibilidade ou chat duplicado, evita empilhar múltiplos redundantes
      if (method == OmniBackendMethods.availabilityToggle) {
        final driverId = (args['driver_id'] ?? '').toString();
        _offlineQueue.removeWhere((item) =>
            item['method'] == OmniBackendMethods.availabilityToggle &&
            ((item['args'] as Map?)?['driver_id'] ?? '').toString() == driverId);
      } else if (method == OmniBackendMethods.tripChatSend) {
        final msgId = (args['message_id'] ?? '').toString().trim();
        if (msgId.isNotEmpty) {
          _offlineQueue.removeWhere((item) =>
              item['method'] == OmniBackendMethods.tripChatSend &&
              ((item['args'] as Map?)?['message_id'] ?? '').toString().trim() == msgId);
        }
      }
      _offlineQueue.add({
        'idemp': idemp,
        'method': method,
        'args': Map<String, dynamic>.from(args),
        'backend_file': backendFile,
        'class_name': className,
        'queued_at_ms': DateTime.now().millisecondsSinceEpoch,
      });
      if (_offlineQueue.length > 80) {
        _offlineQueue.removeRange(0, _offlineQueue.length - 80);
      }
      await _saveOfflineQueue();
      notifyListeners();
    } catch (_) {}
  }

  /// Reenvia em ordem cronológica as mutações feitas em modo offline quando o PHP volta a responder
  Future<int> flushOfflineOutbox() async {
    await _ensureOfflineQueueLoaded();
    if (_isFlushingOfflineQueue || _offlineQueue.isEmpty || _isTestingRouter) {
      return 0;
    }
    _isFlushingOfflineQueue = true;
    int syncedCount = 0;

    try {
      final String? initialNonce = await fetchRouterNonce();
      if (initialNonce == null || initialNonce.isEmpty) {
        return 0;
      }

      while (_offlineQueue.isNotEmpty) {
        final item = Map<String, dynamic>.from(_offlineQueue.first);
        final method = (item['method'] ?? '').toString();
        final idemp = (item['idemp'] ?? '').toString();
        final backendFile = (item['backend_file'] ?? defaultBackendFile).toString();
        final className = (item['class_name'] ?? defaultClassName).toString();
        final rawArgs = item['args'];
        final finalArgs = rawArgs is Map
            ? Map<String, dynamic>.from(rawArgs)
            : <String, dynamic>{};

        if (_jwtToken != null &&
            _jwtToken!.isNotEmpty &&
            (finalArgs['session_token'] == null ||
                finalArgs['session_token'].toString().trim().isEmpty)) {
          finalArgs['session_token'] = _jwtToken;
        }

        String? nonce = await fetchRouterNonce();
        if (nonce == null || nonce.isEmpty) {
          break;
        }

        final payloadJson = jsonEncode({
          'backend_file': backendFile,
          'class_name': className,
          'target_method': method,
          'args': finalArgs,
        });

        try {
          http.Response response = await _postRouterRequest(
            nonce: nonce,
            payloadJson: payloadJson,
            idemp: idemp,
          );
          if (response.statusCode == 403) {
            nonce = await fetchRouterNonce(forceRefresh: true);
            if (nonce != null && nonce.isNotEmpty) {
              response = await _postRouterRequest(
                nonce: nonce,
                payloadJson: payloadJson,
                idemp: idemp,
              );
            }
          }
          if (response.statusCode >= 200 && response.statusCode < 300) {
            _offlineQueue.removeAt(0);
            syncedCount++;
            await _saveOfflineQueue();
          } else {
            break;
          }
        } catch (_) {
          break;
        }
      }
      if (syncedCount > 0) {
        notifyListeners();
      }
      return syncedCount;
    } finally {
      _isFlushingOfflineQueue = false;
    }
  }

  Future<http.Response> _postRouterRequest({
    required String nonce,
    required String payloadJson,
    required String idemp,
  }) {
    final uri = Uri.parse(_ajaxUrl);
    return _client
        .post(
          uri,
          headers: {
            'Content-Type': 'application/x-www-form-urlencoded; charset=UTF-8',
            'Accept': 'application/json',
            'Cache-Control': 'no-cache',
            if (_jwtToken != null) 'Authorization': 'Bearer $_jwtToken',
            'X-Idempotency-Key': idemp,
            'X-App-Client': 'OMNI_DRIVER_FLUTTER_V2',
          },
          body: {
            'action': ajaxAction,
            'nonce': nonce,
            'payload': payloadJson,
          },
        )
        .timeout(OmniRouterConfig.routerRequestTimeout);
  }

  String _cleanRtdbPath(String path) =>
      path.startsWith('/') ? path.substring(1) : path;

  Future<bool> syncToFirebaseRtdb(String path, Object? payload) async {
    try {
      final clean = _cleanRtdbPath(path);
      final uri = Uri.parse('$firebaseRtdbUrl/$clean.json');
      final resp = await _client
          .put(
            uri,
            headers: const {'Content-Type': 'application/json'},
            body: jsonEncode(payload),
          )
          .timeout(OmniRouterConfig.rtdbRequestTimeout);
      return resp.statusCode >= 200 && resp.statusCode < 300;
    } catch (_) {
      return false;
    }
  }

  Future<bool> patchFirebaseRtdb(
    String path,
    Map<String, dynamic> payload,
  ) async {
    try {
      final clean = _cleanRtdbPath(path);
      final uri = Uri.parse('$firebaseRtdbUrl/$clean.json');
      final resp = await _client
          .patch(
            uri,
            headers: const {'Content-Type': 'application/json'},
            body: jsonEncode(payload),
          )
          .timeout(OmniRouterConfig.rtdbRequestTimeout);
      return resp.statusCode >= 200 && resp.statusCode < 300;
    } catch (_) {
      return false;
    }
  }

  Future<String?> pushToFirebaseRtdb(
    String path,
    Map<String, dynamic> payload,
  ) async {
    try {
      final clean = _cleanRtdbPath(path);
      final uri = Uri.parse('$firebaseRtdbUrl/$clean.json');
      final resp = await _client
          .post(
            uri,
            headers: const {'Content-Type': 'application/json'},
            body: jsonEncode(payload),
          )
          .timeout(OmniRouterConfig.rtdbRequestTimeout);
      if (resp.statusCode >= 200 && resp.statusCode < 300) {
        final decoded = _decodeJsonSafely(resp.body);
        if (decoded is Map<String, dynamic> && decoded['name'] != null) {
          return decoded['name'].toString();
        }
      }
    } catch (_) {}
    return null;
  }

  Future<dynamic> readFromFirebaseRtdb(String path) async {
    try {
      final clean = _cleanRtdbPath(path);
      final uri = Uri.parse('$firebaseRtdbUrl/$clean.json');
      final resp = await _client
          .get(uri, headers: const {'Accept': 'application/json'})
          .timeout(OmniRouterConfig.rtdbRequestTimeout);
      if (resp.statusCode == 200 &&
          resp.body.trim().isNotEmpty &&
          resp.body.trim() != 'null') {
        return jsonDecode(resp.body);
      }
    } catch (_) {
      // Silencioso para não interromper operação em fallback offline
    }
    return null;
  }

  Future<dynamic> queryFirebaseRtdbByChild(
    String path,
    String orderByChild,
    String equalTo,
  ) async {
    try {
      final clean = _cleanRtdbPath(path);
      final ob = Uri.encodeQueryComponent('"$orderByChild"');
      final eq = Uri.encodeQueryComponent('"$equalTo"');
      final uri = Uri.parse('$firebaseRtdbUrl/$clean.json?orderBy=$ob&equalTo=$eq');
      final resp = await _client
          .get(uri, headers: const {'Accept': 'application/json'})
          .timeout(OmniRouterConfig.rtdbRequestTimeout);
      if (resp.statusCode == 200 &&
          resp.body.trim().isNotEmpty &&
          resp.body.trim() != 'null') {
        return jsonDecode(resp.body);
      }
    } catch (_) {}
    return null;
  }

  Future<bool> deleteFromFirebaseRtdb(String path) async {
    try {
      final clean = _cleanRtdbPath(path);
      final uri = Uri.parse('$firebaseRtdbUrl/$clean.json');
      final resp = await _client.delete(uri).timeout(OmniRouterConfig.rtdbRequestTimeout);
      return resp.statusCode >= 200 && resp.statusCode < 300;
    } catch (_) {
      return false;
    }
  }

  @override
  void dispose() {
    _resetHttpClient();
    super.dispose();
  }

  Future<Map<String, dynamic>?> lookupViaCep(String rawCep) async {
    final clean = rawCep.replaceAll(RegExp(r'\D'), '');
    if (clean.length != 8) return null;
    try {
      final uri = Uri.parse('https://viacep.com.br/ws/$clean/json/');
      final resp = await _client.get(uri).timeout(const Duration(seconds: 5));
      if (resp.statusCode == 200) {
        final json = jsonDecode(resp.body) as Map<String, dynamic>;
        if (json['erro'] == true) return null;
        return json;
      }
    } catch (_) {}
    return null;
  }

  static const Map<String, String> _stateNameToUf = {
    'ACRE': 'AC',
    'ALAGOAS': 'AL',
    'AMAPA': 'AP',
    'AMAZONAS': 'AM',
    'BAHIA': 'BA',
    'CEARA': 'CE',
    'DISTRITO FEDERAL': 'DF',
    'ESPIRITO SANTO': 'ES',
    'GOIAS': 'GO',
    'MARANHAO': 'MA',
    'MATO GROSSO': 'MT',
    'MATO GROSSO DO SUL': 'MS',
    'MINAS GERAIS': 'MG',
    'PARA': 'PA',
    'PARAIBA': 'PB',
    'PARANA': 'PR',
    'PERNAMBUCO': 'PE',
    'PIAUI': 'PI',
    'RIO DE JANEIRO': 'RJ',
    'RIO GRANDE DO NORTE': 'RN',
    'RIO GRANDE DO SUL': 'RS',
    'RONDONIA': 'RO',
    'RORAIMA': 'RR',
    'SANTA CATARINA': 'SC',
    'SAO PAULO': 'SP',
    'SERGIPE': 'SE',
    'TOCANTINS': 'TO',
  };

  String _normalizeAsciiUpper(String raw) {
    const src = 'ÁÀÃÂÄÉÈÊËÍÌÎÏÓÒÕÔÖÚÙÛÜÇÑáàãâäéèêëíìîïóòõôöúùûüçñ';
    const dst = 'AAAAAEEEEIIIIOOOOOUUUUCNAAAAAEEEEIIIIOOOOOUUUUCN';
    final buf = StringBuffer();
    for (int i = 0; i < raw.length; i++) {
      final ch = raw[i];
      final idx = src.indexOf(ch);
      buf.write(idx >= 0 ? dst[idx] : ch.toUpperCase());
    }
    return buf.toString().trim();
  }

  String _resolveBrazilianUf(String rawState, {String isoCode = ''}) {
    final iso = isoCode.replaceFirst(RegExp(r'^BR-'), '').trim().toUpperCase();
    if (iso.length == 2) return iso;
    final norm = _normalizeAsciiUpper(rawState);
    if (norm.length == 2) return norm;
    return _stateNameToUf[norm] ?? '';
  }

  static double _haversineMeters(
    double lat1,
    double lon1,
    double lat2,
    double lon2,
  ) {
    const earthRadius = 6371000.0;
    final dLat = (lat2 - lat1) * math.pi / 180.0;
    final dLon = (lon2 - lon1) * math.pi / 180.0;
    final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(lat1 * math.pi / 180.0) *
            math.cos(lat2 * math.pi / 180.0) *
            math.sin(dLon / 2) *
            math.sin(dLon / 2);
    final c = 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a));
    return earthRadius * c;
  }

  /// Geocodificação reversa gratuita de alta precisão
  /// (Nominatim layer=address + OSM Overpass rua/número mais próximo + Photon ordenado + BigDataCloud + ViaCEP)
  Future<Map<String, String>?> reverseGeocode(double lat, double lon) async {
    String cep = '';
    String street = '';
    String number = '';
    String neighborhood = '';
    String city = '';
    String state = '';

    String overpassStreet = '';
    String overpassNumber = '';
    double overpassBestNumDist = double.infinity;
    String overpassHighway = '';
    double overpassBestWayDist = double.infinity;

    // 0) OSM Overpass (gratuito): busca número predial exato (<=35m) e nome da via (<=25m)
    try {
      final q =
          '[out:json][timeout:4];(node["addr:housenumber"](around:35,$lat,$lon);way["addr:housenumber"](around:35,$lat,$lon);way["highway"]["name"](around:25,$lat,$lon););out center;';
      final resp = await http
          .post(
            Uri.parse('https://overpass-api.de/api/interpreter'),
            headers: const {
              'Content-Type': 'application/x-www-form-urlencoded',
              'Accept': 'application/json',
            },
            body: {'data': q},
          )
          .timeout(const Duration(seconds: 4));
      if (resp.statusCode == 200) {
        final decoded = jsonDecode(resp.body) as Map<String, dynamic>;
        final elements = decoded['elements'] as List<dynamic>? ?? const [];
        for (final rawEl in elements) {
          if (rawEl is! Map) continue;
          final el = Map<String, dynamic>.from(rawEl);
          final tags = (el['tags'] as Map?)?.cast<String, dynamic>() ?? const {};
          final elLat = (el['lat'] as num?)?.toDouble() ??
              ((el['center'] as Map?)?['lat'] as num?)?.toDouble();
          final elLon = (el['lon'] as num?)?.toDouble() ??
              ((el['center'] as Map?)?['lon'] as num?)?.toDouble();
          if (elLat == null || elLon == null) continue;
          final dist = _haversineMeters(lat, lon, elLat, elLon);

          final hn = (tags['addr:housenumber'] ?? '').toString().trim();
          final addrSt = (tags['addr:street'] ?? '').toString().trim();
          if (hn.isNotEmpty && dist < overpassBestNumDist) {
            overpassBestNumDist = dist;
            overpassNumber = hn;
            if (addrSt.isNotEmpty) {
              overpassStreet = addrSt;
            }
          }

          final hwName = (tags['name'] ?? '').toString().trim();
          if (tags['highway'] != null &&
              hwName.isNotEmpty &&
              dist < overpassBestWayDist) {
            overpassBestWayDist = dist;
            overpassHighway = hwName;
          }
        }
      }
    } catch (_) {}

    // 1) OpenStreetMap Nominatim (zoom=18 + layer=address para evitar POI/parque mascarando a rua real)
    try {
      final uri = Uri.parse(
        'https://nominatim.openstreetmap.org/reverse?format=jsonv2&lat=$lat&lon=$lon&zoom=18&layer=address&addressdetails=1&accept-language=pt-BR',
      );
      final resp = await http.get(
        uri,
        headers: const {
          'User-Agent': 'OMNI-Mobilidade-Motorista-Flutter/2.0 (contact@omnimobilidade.app)',
          'Accept': 'application/json',
          'Accept-Language': 'pt-BR,pt;q=0.9',
        },
      ).timeout(const Duration(seconds: 6));
      if (resp.statusCode == 200) {
        final decoded = jsonDecode(resp.body) as Map<String, dynamic>;
        final addr = (decoded['address'] as Map?)?.cast<String, dynamic>() ?? const {};

        final rawPostcode = (addr['postcode'] ?? '').toString().replaceAll(RegExp(r'\D'), '');
        if (rawPostcode.length == 8) {
          cep = '${rawPostcode.substring(0, 5)}-${rawPostcode.substring(5)}';
        } else if (rawPostcode.isNotEmpty) {
          cep = rawPostcode;
        }
        street = (addr['road'] ??
                addr['pedestrian'] ??
                addr['street'] ??
                addr['residential'] ??
                addr['footway'] ??
                addr['path'] ??
                addr['highway'] ??
                addr['service'] ??
                '')
            .toString()
            .trim();
        number = (addr['house_number'] ?? '').toString().trim();
        neighborhood = (addr['suburb'] ??
                addr['neighbourhood'] ??
                addr['quarter'] ??
                addr['city_district'] ??
                addr['borough'] ??
                addr['district'] ??
                addr['hamlet'] ??
                '')
            .toString()
            .trim();
        city = (addr['city'] ??
                addr['town'] ??
                addr['municipality'] ??
                addr['village'] ??
                addr['county'] ??
                '')
            .toString()
            .trim();
        state = _resolveBrazilianUf(
          (addr['state'] ?? '').toString(),
          isoCode: (addr['ISO3166-2-lvl4'] ?? '').toString(),
        );
      }
    } catch (_) {}

    // 2) Complemento: Photon ordenado pela menor distância real Haversine ao GPS
    if (street.isEmpty || number.isEmpty || city.isEmpty || cep.isEmpty) {
      try {
        final uri = Uri.parse(
          'https://photon.komoot.io/reverse?lat=$lat&lon=$lon&limit=6&lang=pt',
        );
        final resp = await http.get(
          uri,
          headers: const {'Accept': 'application/json'},
        ).timeout(const Duration(seconds: 5));
        if (resp.statusCode == 200) {
          final decoded = jsonDecode(resp.body) as Map<String, dynamic>;
          final features = (decoded['features'] as List<dynamic>?)
                  ?.whereType<Map>()
                  .map((e) => Map<String, dynamic>.from(e))
                  .toList() ??
              <Map<String, dynamic>>[];

          features.sort((a, b) {
            final coordsA = ((a['geometry'] as Map?)?['coordinates'] as List?) ?? const [];
            final coordsB = ((b['geometry'] as Map?)?['coordinates'] as List?) ?? const [];
            final distA = coordsA.length >= 2
                ? _haversineMeters(
                    lat,
                    lon,
                    (coordsA[1] as num).toDouble(),
                    (coordsA[0] as num).toDouble(),
                  )
                : 9999.0;
            final distB = coordsB.length >= 2
                ? _haversineMeters(
                    lat,
                    lon,
                    (coordsB[1] as num).toDouble(),
                    (coordsB[0] as num).toDouble(),
                  )
                : 9999.0;
            final hasNumA = ((a['properties'] as Map?)?['housenumber'] ?? '').toString().isNotEmpty;
            final hasNumB = ((b['properties'] as Map?)?['housenumber'] ?? '').toString().isNotEmpty;
            final scoreA = distA - (hasNumA ? 6.0 : 0.0);
            final scoreB = distB - (hasNumB ? 6.0 : 0.0);
            return scoreA.compareTo(scoreB);
          });

          for (final feat in features) {
            final props =
                (feat['properties'] as Map?)?.cast<String, dynamic>() ?? const {};
            final pStreet = (props['street'] ?? '').toString().trim();
            final pNum = (props['housenumber'] ?? '').toString().trim();
            if (street.isEmpty && pStreet.isNotEmpty) {
              street = pStreet;
            }
            if (number.isEmpty && pNum.isNotEmpty) {
              number = pNum;
            }
            if (neighborhood.isEmpty) {
              neighborhood =
                  (props['district'] ?? props['locality'] ?? props['suburb'] ?? '')
                      .toString()
                      .trim();
            }
            if (city.isEmpty) {
              city = (props['city'] ?? props['town'] ?? props['county'] ?? '')
                  .toString()
                  .trim();
            }
            if (state.isEmpty) {
              state = _resolveBrazilianUf((props['state'] ?? '').toString());
            }
            if (cep.isEmpty && props['postcode'] != null) {
              final pc = props['postcode'].toString().replaceAll(RegExp(r'\D'), '');
              if (pc.length == 8) {
                cep = '${pc.substring(0, 5)}-${pc.substring(5)}';
              }
            }
          }
        }
      } catch (_) {}
    }

    // Arbitragem com dados prediais do OSM Overpass quando mais próximos (<= 22m)
    if (overpassNumber.isNotEmpty && overpassBestNumDist <= 22.0) {
      number = overpassNumber;
      if (overpassStreet.isNotEmpty) {
        street = overpassStreet;
      }
    } else if (number.isEmpty && overpassNumber.isNotEmpty) {
      number = overpassNumber;
    }
    if (street.isEmpty && overpassHighway.isNotEmpty) {
      street = overpassHighway;
    } else if (overpassHighway.isNotEmpty && overpassBestWayDist <= 14.0 && number.isEmpty) {
      street = overpassHighway;
    }

    // 3) Fallback 3: BigDataCloud Client Reverse Geocode (cidade/bairro/UF)
    if (city.isEmpty || state.isEmpty || neighborhood.isEmpty) {
      try {
        final uri = Uri.parse(
          'https://api.bigdatacloud.net/data/reverse-geocode-client?latitude=$lat&longitude=$lon&localityLanguage=pt',
        );
        final resp = await http.get(
          uri,
          headers: const {'Accept': 'application/json'},
        ).timeout(const Duration(seconds: 5));
        if (resp.statusCode == 200) {
          final bdc = jsonDecode(resp.body) as Map<String, dynamic>;
          if (city.isEmpty) {
            city = (bdc['city'] ?? bdc['locality'] ?? '').toString().trim();
          }
          if (neighborhood.isEmpty && bdc['locality'] != null) {
            final locName = bdc['locality'].toString().trim();
            if (locName.toLowerCase() != city.toLowerCase()) {
              neighborhood = locName;
            }
          }
          if (state.isEmpty) {
            state = _resolveBrazilianUf(
              (bdc['principalSubdivision'] ?? '').toString(),
              isoCode: (bdc['principalSubdivisionCode'] ?? '').toString(),
            );
          }
          if (cep.isEmpty && bdc['postcode'] != null) {
            final pc = bdc['postcode'].toString().replaceAll(RegExp(r'\D'), '');
            if (pc.length == 8) {
              cep = '${pc.substring(0, 5)}-${pc.substring(5)}';
            }
          }
        }
      } catch (_) {}
    }

    // 4) Enriquecimento ViaCEP pelo CEP (8 dígitos) ou busca por Logradouro/Cidade/UF
    final cleanCep = cep.replaceAll(RegExp(r'\D'), '');
    if (cleanCep.length == 8) {
      final via = await lookupViaCep(cleanCep);
      if (via != null) {
        if (street.isEmpty && via['logradouro'] != null) {
          street = via['logradouro'].toString().trim();
        }
        if (neighborhood.isEmpty && via['bairro'] != null) {
          neighborhood = via['bairro'].toString().trim();
        }
        if (city.isEmpty && via['localidade'] != null) {
          city = via['localidade'].toString().trim();
        }
        if (via['uf'] != null && via['uf'].toString().trim().length == 2) {
          state = via['uf'].toString().trim().toUpperCase();
        }
        if (via['cep'] != null) {
          cep = via['cep'].toString().trim();
        }
      }
    } else if (state.length == 2 && city.length >= 3 && street.length >= 3) {
      try {
        final searchUri = Uri.parse(
          'https://viacep.com.br/ws/${Uri.encodeComponent(state)}/${Uri.encodeComponent(city)}/${Uri.encodeComponent(street)}/json/',
        );
        final resp = await http.get(searchUri).timeout(const Duration(seconds: 4));
        if (resp.statusCode == 200) {
          final decoded = jsonDecode(resp.body);
          if (decoded is List && decoded.isNotEmpty) {
            final first = decoded.first as Map<String, dynamic>;
            if (cep.isEmpty && first['cep'] != null) {
              cep = first['cep'].toString().trim();
            }
            if (neighborhood.isEmpty && first['bairro'] != null) {
              neighborhood = first['bairro'].toString().trim();
            }
          }
        }
      } catch (_) {}
    }

    if (cep.isEmpty && street.isEmpty && neighborhood.isEmpty && city.isEmpty) {
      return null;
    }

    return {
      'cep': cep,
      'street': street,
      'number': number,
      'neighborhood': neighborhood,
      'city': city,
      'state': state,
    };
  }

  Future<Map<String, dynamic>> _processLocalStateProtocol(
    String method,
    Map<String, dynamic> args,
    String idemp,
  ) async {
    final now = DateTime.now().toIso8601String();
    final prefs = await SharedPreferences.getInstance();

    switch (method) {
      case OmniBackendMethods.availabilityToggle:
        final isOnline = args['is_online'] == true;
        final driverId = (args['driver_id'] ?? '').toString();
        final loc = args['location'] as Map<String, dynamic>?;
        await patchFirebaseRtdb(OmniRtdbPaths.driverOnline(driverId), {
          OmniRtdbFields.driverId: driverId,
          OmniRtdbFields.isOnline: isOnline,
          OmniRtdbFields.lat: loc?['latitude'],
          OmniRtdbFields.lng: loc?['longitude'],
          OmniRtdbFields.updatedAt: DateTime.now().millisecondsSinceEpoch,
        });
        return {
          'success': true,
          'data': {
            'is_online': isOnline,
            'status_text': isOnline ? 'ONLINE' : 'OFFLINE',
          },
          'timestamp': now,
        };

      case OmniBackendMethods.tripAccept:
        final tripMap = args['trip'] as Map<String, dynamic>? ?? const {};
        final tripId = tripMap['trip_id']?.toString() ?? (args['trip_id']?.toString() ?? '');
        final driverId = args['driver_id']?.toString() ?? '';
        final lockKey = 'trip_taken_$tripId';
        final existing = prefs.getString(lockKey);
        if (existing != null && existing != driverId) {
          return {
            'success': false,
            'code': 'TRIP_ALREADY_ASSIGNED',
            'error': 'Esta corrida acabou de ser aceita por outro motorista mais próximo.',
            'timestamp': now,
          };
        }
        await prefs.setString(lockKey, driverId);
        await patchFirebaseRtdb(OmniRtdbPaths.tripRoot(tripId), {
          OmniRtdbFields.status: OmniTripStatus.accepted,
          OmniRtdbFields.driverId: driverId,
          'accepted_at': now,
        });
        if (driverId.isNotEmpty && tripId.isNotEmpty) {
          await deleteFromFirebaseRtdb(
              '${OmniRtdbPaths.dispatchQueue}/$driverId/$tripId');
        }
        return {
          'success': true,
          'data': {'trip_id': tripId, 'status': OmniTripStatus.accepted, 'accepted_at': now},
          'timestamp': now,
        };

      case OmniBackendMethods.tripDecline:
        final tripId = (args['trip_id'] ?? '').toString();
        final driverId = (args['driver_id'] ?? '').toString();
        if (driverId.isNotEmpty && tripId.isNotEmpty) {
          await deleteFromFirebaseRtdb(
              '${OmniRtdbPaths.dispatchQueue}/$driverId/$tripId');
        }
        return {
          'success': true,
          'data': {'trip_id': tripId, 'driver_id': driverId, 'status': 'DECLINED'},
          'timestamp': now,
        };

      case OmniBackendMethods.tripArrived:
        final tripId = (args['trip_id'] ?? '').toString();
        if (tripId.isNotEmpty) {
          await patchFirebaseRtdb(OmniRtdbPaths.tripRoot(tripId), {
            OmniRtdbFields.status: OmniTripStatus.driverArrived,
            'arrived_at': now,
          });
        }
        return {
          'success': true,
          'data': {'trip_id': tripId, 'status': OmniTripStatus.driverArrived, 'arrived_at': now},
          'timestamp': now,
        };

      case OmniBackendMethods.tripValidateOtp:
        final inputOtp = (args['input_otp'] ?? '').toString().trim();
        final expectedOtp = (args['expected_otp'] ?? '').toString().trim();
        final tripId = (args['trip_id'] ?? '').toString();
        final attemptsKey = 'otp_attempts_$tripId';
        final attempts = (prefs.getInt(attemptsKey) ?? 0) + 1;
        await prefs.setInt(attemptsKey, attempts);

        if (attempts > 3) {
          return {
            'success': false,
            'code': 'OTP_MAX_ATTEMPTS_EXCEEDED',
            'error': 'Limite de 3 tentativas excedido. Favor solicitar novo código.',
            'timestamp': now,
          };
        }

        if (inputOtp.isNotEmpty && inputOtp == expectedOtp) {
          await prefs.remove(attemptsKey);
          await syncToFirebaseRtdb(
              OmniRtdbPaths.tripStatus(tripId), OmniTripStatus.boardingConfirmed);
          return {
            'success': true,
            'data': {'valid': true, 'status': OmniTripStatus.boardingConfirmed},
            'timestamp': now,
          };
        }

        return {
          'success': false,
          'code': 'OTP_INVALID',
          'error': 'Código PIN incorreto. Tentativa $attempts de 3.',
          'timestamp': now,
        };

      case OmniBackendMethods.tripStart:
        final tripId = (args['trip_id'] ?? '').toString();
        if (tripId.isNotEmpty) {
          await patchFirebaseRtdb(OmniRtdbPaths.tripRoot(tripId), {
            OmniRtdbFields.status: OmniTripStatus.tripInProgress,
            'started_at': now,
          });
        }
        return {
          'success': true,
          'data': {'trip_id': tripId, 'status': OmniTripStatus.tripInProgress, 'started_at': now},
          'timestamp': now,
        };

      case OmniBackendMethods.tripFinish:
        final tripId = (args['trip_id'] ?? '').toString();
        final finalFare = (args['final_fare'] as num?)?.toDouble() ??
            (args['final_amount_brl'] as num?)?.toDouble() ??
            0.0;
        if (tripId.isNotEmpty) {
          await patchFirebaseRtdb(OmniRtdbPaths.tripRoot(tripId), {
            OmniRtdbFields.status: OmniTripStatus.completed,
            'final_fare': finalFare,
            'finished_at': now,
          });
        }
        return {
          'success': true,
          'data': {
            'trip_id': tripId,
            'status': OmniTripStatus.completed,
            'final_fare': finalFare,
            'finished_at': now,
          },
          'timestamp': now,
        };

      case OmniBackendMethods.tripCancel:
        final tripId = (args['trip_id'] ?? '').toString();
        final reason = (args['reason'] ?? 'CANCELLED_BY_DRIVER').toString();
        if (tripId.isNotEmpty) {
          await patchFirebaseRtdb(OmniRtdbPaths.tripRoot(tripId), {
            OmniRtdbFields.status: OmniTripStatus.cancelledByDriver,
            'cancel_reason': reason,
          });
        }
        return {
          'success': true,
          'data': {'trip_id': tripId, 'status': OmniTripStatus.cancelledByDriver, 'reason': reason},
          'timestamp': now,
        };

      case OmniBackendMethods.tripLocationUpdate:
        final driverId = (args['driver_id'] ?? '').toString();
        final tripId = (args['trip_id'] ?? '').toString();
        final lat = (args['lat'] as num?)?.toDouble() ?? (args['latitude'] as num?)?.toDouble();
        final lng = (args['lng'] as num?)?.toDouble() ?? (args['longitude'] as num?)?.toDouble();
        final bearing = (args['bearing'] as num?)?.toDouble() ?? 0.0;
        final speedKmh = (args['speed_kmh'] as num?)?.toDouble() ?? 0.0;
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        if (driverId.isNotEmpty && lat != null && lng != null) {
          await patchFirebaseRtdb(OmniRtdbPaths.driverOnline(driverId), {
            OmniRtdbFields.lat: lat,
            OmniRtdbFields.lng: lng,
            OmniRtdbFields.updatedAt: nowMs,
          });
        }
        if (tripId.isNotEmpty && lat != null && lng != null) {
          await syncToFirebaseRtdb(OmniRtdbPaths.tripDriverLocation(tripId), {
            OmniRtdbFields.lat: lat,
            OmniRtdbFields.lng: lng,
            OmniRtdbFields.bearing: bearing,
            OmniRtdbFields.speedKmh: speedKmh,
            OmniRtdbFields.updatedAt: nowMs,
          });
        }
        return {
          'success': true,
          'data': {'driver_id': driverId, 'trip_id': tripId, 'updated_at': nowMs},
          'timestamp': now,
        };

      case OmniBackendMethods.tripChatSend:
        final tripId = (args['trip_id'] ?? '').toString();
        final driverId = (args['driver_id'] ?? '').toString();
        final senderId = (args['sender_id'] ?? driverId).toString();
        final senderRole = (args['sender_role'] ?? 'driver').toString().toLowerCase();
        final text = (args['text'] ?? '').toString().trim();
        final createdAtMs = (args['created_at'] as num?)?.toInt() ??
            DateTime.now().millisecondsSinceEpoch;
        if (tripId.isEmpty || text.isEmpty) {
          return {
            'success': false,
            'code': 'CHAT_INVALID_PARAMS',
            'error': 'trip_id e text são obrigatórios.',
            'timestamp': now,
          };
        }
        final chatPayload = <String, dynamic>{
          OmniRtdbFields.senderRole: senderRole,
          OmniRtdbFields.senderId: senderId,
          OmniRtdbFields.text: text,
          OmniRtdbFields.createdAt: createdAtMs,
          OmniRtdbFields.isRead: false,
        };
        final providedId = (args['message_id'] ?? '').toString();
        String? pushKey;
        if (providedId.isNotEmpty) {
          await syncToFirebaseRtdb(
              '${OmniRtdbPaths.tripChat(tripId)}/$providedId', chatPayload);
          pushKey = providedId;
        } else {
          pushKey = await pushToFirebaseRtdb(
              OmniRtdbPaths.tripChat(tripId), chatPayload);
        }
        final finalId = pushKey ?? 'msg_$createdAtMs';
        return {
          'success': true,
          'data': {
            'message_id': finalId,
            'trip_id': tripId,
            'sender_role': senderRole,
            'sender_id': senderId,
            'text': text,
            'created_at': createdAtMs,
            'is_read': false,
            'rtdb_synced': pushKey != null,
          },
          'timestamp': now,
        };

      case OmniBackendMethods.tripChatHistory:
        final tripId = (args['trip_id'] ?? '').toString();
        final rawChat = tripId.isNotEmpty
            ? await readFromFirebaseRtdb(OmniRtdbPaths.tripChat(tripId))
            : null;
        final List<Map<String, dynamic>> msgs = [];
        if (rawChat is Map) {
          rawChat.forEach((key, val) {
            if (val is Map && (val['text'] ?? '').toString().trim().isNotEmpty) {
              msgs.add({
                'message_id': key.toString(),
                'trip_id': tripId,
                'sender_role': (val['sender_role'] ?? 'passenger').toString().toLowerCase(),
                'sender_id': (val['sender_id'] ?? '').toString(),
                'text': val['text'].toString(),
                'created_at': (val['created_at'] as num?)?.toInt() ?? 0,
                'is_read': val['is_read'] == true,
              });
            }
          });
          msgs.sort((a, b) => ((a['created_at'] as int?) ?? 0)
              .compareTo((b['created_at'] as int?) ?? 0));
        }
        return {
          'success': true,
          'data': {'trip_id': tripId, 'messages': msgs},
          'timestamp': now,
        };

      case OmniBackendMethods.tripSosTrigger:
        final tripId = (args['trip_id'] ?? '').toString();
        final driverId = (args['driver_id'] ?? '').toString();
        final active = args['active'] != false;
        final incidentNote = (args['incident_note'] ?? '').toString();
        final triggeredBy = (args['triggered_by'] ?? 'DRIVER').toString();
        final payload = {
          'active': active,
          OmniRtdbFields.triggeredBy: triggeredBy,
          OmniRtdbFields.driverId: driverId,
          OmniRtdbFields.incidentNote: incidentNote,
          OmniRtdbFields.lat: args['lat'] ?? args['latitude'],
          OmniRtdbFields.lng: args['lng'] ?? args['longitude'],
          'timestamp': now,
        };
        if (tripId.isNotEmpty) {
          await syncToFirebaseRtdb(OmniRtdbPaths.tripSos(tripId), payload);
        }
        return {
          'success': true,
          'data': {'trip_id': tripId, 'active': active, 'protocol_id': 'SOS-$idemp'},
          'timestamp': now,
        };

      case OmniBackendMethods.privateTripsSubmitBid:
        final offerId = (args['offer_id'] ?? '').toString();
        final driverId = (args['driver_id'] ?? '').toString();
        final bidAmount = (args['bid_amount'] as num?)?.toDouble() ?? 0.0;
        final message = (args['message'] ?? '').toString();
        if (offerId.isEmpty || bidAmount <= 0) {
          return {
            'success': false,
            'code': 'BID_INVALID_PARAMS',
            'error': 'Oferta e valor do lance são obrigatórios.',
            'timestamp': now,
          };
        }
        final bidId = 'bid_${DateTime.now().millisecondsSinceEpoch}';
        await syncToFirebaseRtdb(OmniRtdbPaths.privateBidItem(offerId, bidId), {
          'bid_id': bidId,
          OmniRtdbFields.driverId: driverId,
          'bid_amount': bidAmount,
          'message': message,
          'created_at': now,
        });
        return {
          'success': true,
          'data': {
            'bid_id': bidId,
            'offer_id': offerId,
            'bid_amount': bidAmount,
            'status': 'SUBMITTED',
          },
          'timestamp': now,
        };

      case OmniBackendMethods.walletRequestPixPayout:
        final driverId = (args['driver_id'] ?? 'drv_default').toString();
        final amount = (args['amount'] as num?)?.toDouble() ?? 0.0;
        final pixKey = (args['pix_key'] ?? '').toString();
        final pixKeyType = (args['pix_key_type'] ?? 'CPF').toString();
        if (pixKey.isEmpty || amount <= 0) {
          return {
            'success': false,
            'code': 'PIX_INVALID_PARAMS',
            'error': 'Valor inválido ou chave Pix não informada.',
            'timestamp': now,
          };
        }
        final txId = 'tx_mp_pix_${DateTime.now().millisecondsSinceEpoch}';
        await syncToFirebaseRtdb(OmniRtdbPaths.payoutItem(driverId, txId), {
          'transaction_id': txId,
          'amount': amount,
          'pix_key': pixKey,
          'pix_key_type': pixKeyType,
          'status': 'COMPLETED',
          'processed_at': now,
        });
        return {
          'success': true,
          'data': {
            'transaction_id': txId,
            'status': 'COMPLETED',
            'amount': amount,
            'pix_key': pixKey,
            'pix_key_type': pixKeyType,
          },
          'timestamp': now,
        };

      case OmniBackendMethods.syncState:
        final driverId = (args['driver_id'] ?? 'drv_default').toString();
        final dispatchQueue = driverId.isNotEmpty
            ? await readFromFirebaseRtdb(OmniRtdbPaths.dispatchQueueDriver(driverId))
            : null;
        final privateOffers =
            await readFromFirebaseRtdb(OmniRtdbPaths.privateOffers);
        final rtdbPayouts = driverId.isNotEmpty
            ? await readFromFirebaseRtdb(OmniRtdbPaths.payoutsDriver(driverId))
            : null;

        Map<String, dynamic>? recoveredActiveTrip;
        if (driverId.isNotEmpty && driverId != 'usr_drv_local') {
          final onlineBridge =
              await readFromFirebaseRtdb(OmniRtdbPaths.driverOnline(driverId));
          if (onlineBridge is Map) {
            final bridgeTripId =
                (onlineBridge['active_trip_id'] ?? '').toString().trim();
            final snapMap = onlineBridge['active_trip_snapshot'] is Map
                ? Map<String, dynamic>.from(
                    onlineBridge['active_trip_snapshot'] as Map)
                : null;
            if (bridgeTripId.isNotEmpty) {
              final rtdbTrip =
                  await readFromFirebaseRtdb(OmniRtdbPaths.tripRoot(bridgeTripId));
              final mergedTrip = <String, dynamic>{
                if (snapMap != null) ...snapMap,
                if (rtdbTrip is Map) ...Map<String, dynamic>.from(rtdbTrip),
              };
              final st = (mergedTrip['status'] ?? '').toString().toUpperCase();
              if (st == 'ACCEPTED' ||
                  st == 'DRIVER_EN_ROUTE' ||
                  st == 'DRIVER_ARRIVED' ||
                  st == 'BOARDING_CONFIRMED' ||
                  st == 'IN_PROGRESS' ||
                  st == 'TRIP_IN_PROGRESS') {
                recoveredActiveTrip = {
                  'trip_id': bridgeTripId,
                  'driver_id': driverId,
                  'status': st,
                  'expected_otp': mergedTrip['otp_pin'] ?? mergedTrip['otp_code'],
                  'fare_amount': mergedTrip['fare_total'] ??
                      mergedTrip['estimated_fare'] ??
                      mergedTrip['passenger_fare_brl'],
                  'trip_json': jsonEncode(mergedTrip),
                };
              }
            }
          }
        }

        return {
          'success': true,
          'data': {
            'driver_id': driverId,
            'sql_connected': false,
            if (recoveredActiveTrip != null) 'active_trip': recoveredActiveTrip,
            'dispatch_queue': dispatchQueue,
            'private_offers': privateOffers,
            'rtdb_payouts': rtdbPayouts,
            'synced_at': now,
          },
          'timestamp': now,
        };

      case OmniBackendMethods.authLogin:
      case OmniBackendMethods.authRegister:
      case OmniBackendMethods.authGoogle:
      case OmniBackendMethods.authSessionValidate:
        return {
          'success': false,
          'code': 'PHP_SERVER_UNREACHABLE',
          'error':
              'Não foi possível conectar ao servidor ($_ajaxUrl). Toque em "Servidor / IP Local" acima para ajustar o IP do Laragon/VPS.',
          'data': {'local_fallback': true, 'ajax_url': _ajaxUrl},
          'timestamp': now,
        };

      case OmniBackendMethods.authLogout:
        return {
          'success': true,
          'data': {'logged_out': true, 'local_fallback': true},
          'timestamp': now,
        };

      case OmniBackendMethods.authVerifyEmailStatus:
        final vDriverId = (args['driver_id'] ?? '').toString();
        if (vDriverId.isNotEmpty && args['email_verified'] == true) {
          await syncToFirebaseRtdb(
            OmniRtdbPaths.motoristaVerificacaoEmail(vDriverId),
            {
              'driver_id': vDriverId,
              'email': (args['email'] ?? '').toString(),
              'email_verified': true,
              'updated_at': DateTime.now().millisecondsSinceEpoch,
            },
          );
        }
        return {
          'success': true,
          'data': {'driver_id': vDriverId, 'email_verified': args['email_verified'] == true, 'local_fallback': true},
          'timestamp': now,
        };

      case OmniBackendMethods.verifyAppOwner:
        return {
          'success': false,
          'code': 'PHP_SERVER_UNREACHABLE',
          'data': {
            'is_owner': false,
            'owner_test_allowed': false,
            'role': 'driver',
            'matched_by': 'none',
            'local_fallback': true,
          },
          'timestamp': now,
        };

      case OmniBackendMethods.ownerSimulateHired:
        if (!hasAuthToken) {
          return {
            'success': false,
            'code': 'OWNER_AUTH_REQUIRED',
            'error': 'Autenticação wp-admin necessária para alterar modo de teste.',
            'timestamp': now,
          };
        }
        final driverId = (args['driver_id'] ?? '').toString();
        final enabled = args['enabled'] != false;
        final loc = args['location'] as Map<String, dynamic>?;
        await syncToFirebaseRtdb(OmniRtdbPaths.driverOnline(driverId), {
          OmniRtdbFields.driverId: driverId,
          OmniRtdbFields.isOnline: enabled,
          'test_mode': enabled,
          'simulated_hired': enabled,
          'onboarding_score': enabled ? 100 : 0,
          OmniRtdbFields.lat: loc?['latitude'],
          OmniRtdbFields.lng: loc?['longitude'],
          OmniRtdbFields.updatedAt: DateTime.now().millisecondsSinceEpoch,
        });
        return {
          'success': true,
          'data': {
            'driver_id': driverId,
            'simulated_hired': enabled,
            'is_online': enabled,
            'local_fallback': true,
          },
          'timestamp': now,
        };

      case OmniBackendMethods.registerFcmToken:
        final driverId = (args['driver_id'] ?? '').toString();
        if (driverId.isNotEmpty) {
          await syncToFirebaseRtdb(
            OmniRtdbPaths.motoristaDispositivo(driverId),
            {
              'driver_id': driverId,
              'fcm_token': (args['fcm_token'] ?? '').toString(),
              'platform': (args['platform'] ?? 'android').toString(),
              'cidade_atual': (args['cidade_atual'] ?? '').toString(),
              'topics': args['topics'] ?? const ['perfil_motorista'],
              'updated_at': DateTime.now().millisecondsSinceEpoch,
            },
          );
        }
        return {
          'success': true,
          'data': {'driver_id': driverId, 'registered': true, 'local_fallback': true},
          'timestamp': now,
        };

      case OmniBackendMethods.campaignList:
        final rawCampaigns =
            await readFromFirebaseRtdb(OmniRtdbPaths.campanhasMotorista);
        final List<Map<String, dynamic>> campaigns = [];
        if (rawCampaigns is Map) {
          rawCampaigns.forEach((key, val) {
            if (val is Map) {
              final map = Map<String, dynamic>.from(val);
              map['campaign_id'] = map['campaign_id'] ?? key.toString();
              campaigns.add(map);
            }
          });
        }
        return {
          'success': true,
          'data': {'campaigns': campaigns, 'local_fallback': true},
          'timestamp': now,
        };

      case OmniBackendMethods.campaignSave:
      case OmniBackendMethods.campaignDispatchNow:
      case OmniBackendMethods.campaignCancel:
      case OmniBackendMethods.campaignDuplicate:
      case OmniBackendMethods.ownerAdminOverview:
      case OmniBackendMethods.ownerUpdateDriverStatus:
        return {
          'success': false,
          'code': 'PHP_SERVER_UNREACHABLE',
          'error':
              'Servidor PHP ($_ajaxUrl) inacessível para operação administrativa. Verifique o IP/Domínio em Servidor/IP.',
          'data': {'local_fallback': true},
          'timestamp': now,
        };

      case OmniBackendMethods.promoRuleSave:
        final ruleId = (args['rule_id'] ?? args['id'] ?? '').toString().trim();
        if (ruleId.isNotEmpty) {
          await syncToFirebaseRtdb(
            OmniRtdbPaths.promocaoAgendada(ruleId),
            {
              'id': ruleId,
              'title': (args['title'] ?? '').toString(),
              'message': (args['message'] ?? '').toString(),
              'bonus_highlight': (args['bonus_highlight'] ?? '').toString(),
              'promo_style': (args['promo_style'] ?? 'bonus_corridas').toString(),
              'target_city': (args['target_city'] ?? 'TODAS').toString(),
              'interval_seconds': (args['interval_seconds'] as num?)?.round() ?? 300,
              'enabled': args['enabled'] == true,
              'last_triggered_at_ms': (args['last_triggered_at_ms'] as num?)?.round() ?? 0,
              'trigger_count': (args['trigger_count'] as num?)?.round() ?? 0,
              'created_at': (args['created_at'] ?? now).toString(),
              'updated_at': DateTime.now().millisecondsSinceEpoch,
            },
          );
        }
        return {
          'success': true,
          'data': {
            'rule_id': ruleId,
            'saved_rtdb': ruleId.isNotEmpty,
            'fcm_configured': false,
            'local_fallback': true,
            'message': 'Salvo no Firebase RTDB (servidor PHP inacessível no momento; alarmes locais do Android ativos).',
          },
          'timestamp': now,
        };

      case OmniBackendMethods.promoRuleDelete:
        final delRuleId = (args['rule_id'] ?? args['id'] ?? '').toString().trim();
        if (delRuleId.isNotEmpty) {
          await deleteFromFirebaseRtdb(OmniRtdbPaths.promocaoAgendada(delRuleId));
        }
        return {
          'success': true,
          'data': {'rule_id': delRuleId, 'deleted': true, 'local_fallback': true},
          'timestamp': now,
        };

      case OmniBackendMethods.promoRuleList:
        final rawRules =
            await readFromFirebaseRtdb(OmniRtdbConfig.nodePromocoesAgendadas);
        final List<Map<String, dynamic>> rulesList = [];
        if (rawRules is Map) {
          rawRules.forEach((k, v) {
            if (v is Map) {
              final map = Map<String, dynamic>.from(v);
              map['id'] = map['id'] ?? k.toString();
              rulesList.add(map);
            }
          });
        }
        return {
          'success': true,
          'data': {'rules': rulesList, 'local_fallback': true},
          'timestamp': now,
        };

      case OmniBackendMethods.sendPushNotification:
      case OmniBackendMethods.campaignProcessCron:
      case OmniBackendMethods.dispatchTripPush:
        return {
          'success': false,
          'code': 'PHP_SERVER_UNREACHABLE',
          'error':
              'Servidor PHP ($_ajaxUrl) inacessível para disparo FCM HTTP v1. Verifique o IP/Domínio na aba Servidor/IP.',
          'data': {'local_fallback': true, 'fcm_configured': false},
          'timestamp': now,
        };

      default:
        return {
          'success': true,
          'data': {'executed': true, 'method': method, 'idemp': idemp, 'local_fallback': true},
          'timestamp': now,
        };
    }
  }
}
