import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'package:audioplayers/audioplayers.dart';
import 'package:firebase_database/firebase_database.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../config/omni_integration_contracts.dart';
import '../models/omni_models.dart';
import 'backend_service.dart';
import 'firebase_service.dart';

class FreeVoicePersona {
  final String id;
  final String label;
  final String subtitle;
  final double defaultPitch;
  final double defaultRate;
  final bool preferMale;

  const FreeVoicePersona({
    required this.id,
    required this.label,
    required this.subtitle,
    required this.defaultPitch,
    required this.defaultRate,
    required this.preferMale,
  });
}

class PaidVoiceProviderPreset {
  final String id;
  final String label;
  final String defaultVoiceId;
  final String defaultModel;
  final String hint;

  const PaidVoiceProviderPreset({
    required this.id,
    required this.label,
    required this.defaultVoiceId,
    required this.defaultModel,
    required this.hint,
  });
}

class _SpeechQueueItem {
  final String text;
  final bool forcePreview;
  final bool testPaidIfConfigured;
  final String? freeVoiceOverride;

  const _SpeechQueueItem({
    required this.text,
    this.forcePreview = false,
    this.testPaidIfConfigured = false,
    this.freeVoiceOverride,
  });
}

/// Motor de Síntese de Voz Realista OMNI (1º Plano: Voz Neural Gratuita pt-BR via TTS nativo
/// com seleção automática da melhor voz do aparelho | 2º Plano Opcional: API Neural Paga Ultra-Realista).
class OmniVoiceSynthesisService extends ChangeNotifier {
  static const String _configStorageKey = 'omni_voice_synthesis_config_v1';

  static const List<FreeVoicePersona> freePersonas = [
    FreeVoicePersona(
      id: 'clara_hd',
      label: 'Clara HD (Feminina Natural)',
      subtitle: 'Voz neural pt-BR clara e expressiva para direção (Gratuita)',
      defaultPitch: 1.03,
      defaultRate: 0.49,
      preferMale: false,
    ),
    FreeVoicePersona(
      id: 'rafael_hd',
      label: 'Rafael HD (Masculina Natural)',
      subtitle: 'Tom grave equilibrado e natural em português BR (Gratuita)',
      defaultPitch: 0.91,
      defaultRate: 0.49,
      preferMale: true,
    ),
    FreeVoicePersona(
      id: 'sofia_hd',
      label: 'Sofia HD (Executiva Ágil)',
      subtitle: 'Leitura objetiva e fluida para alertas rápidos (Gratuita)',
      defaultPitch: 1.07,
      defaultRate: 0.53,
      preferMale: false,
    ),
  ];

  static const List<PaidVoiceProviderPreset> paidPresets = [
    PaidVoiceProviderPreset(
      id: 'elevenlabs',
      label: 'ElevenLabs Multilingual v2 (Ultra-Realista)',
      defaultVoiceId: '21m00Tcm4TlvDq8ikWAM',
      defaultModel: 'eleven_multilingual_v2',
      hint: 'Voice ID ElevenLabs (ex: Rachel / Antoni / voz clonada pt-BR)',
    ),
    PaidVoiceProviderPreset(
      id: 'openai_tts_hd',
      label: 'OpenAI TTS-1 HD (Neural Realista)',
      defaultVoiceId: 'nova',
      defaultModel: 'tts-1-hd',
      hint: 'Voz OpenAI: nova, shimmer, alloy, echo, fable, onyx',
    ),
    PaidVoiceProviderPreset(
      id: 'google_neural2',
      label: 'Google Cloud Neural2 pt-BR',
      defaultVoiceId: 'pt-BR-Neural2-C',
      defaultModel: 'pt-BR',
      hint: 'Ex: pt-BR-Neural2-C (Fem), pt-BR-Neural2-B (Masc), pt-BR-Wavenet-A',
    ),
  ];

  final FlutterTts _tts = FlutterTts();
  final AudioPlayer _audioPlayer = AudioPlayer();

  OmniBackendService? _backend;
  OmniFirebaseService? _firebaseService;
  StreamSubscription<DatabaseEvent>? _rtdbConfigSub;

  VoiceSynthesisConfig _config = const VoiceSynthesisConfig();
  bool _initialized = false;
  bool _ttsReady = false;
  bool _driverConsentEnabled = false;
  String _driverPreferredFreeVoice = 'clara_hd';
  bool _isSpeaking = false;
  String _lastEngineUsed = 'Plano Gratuito HD (pt-BR)';
  String? _detectedBestFemaleVoice;
  String? _detectedBestMaleVoice;
  String _detectedLocale = 'pt-BR';

  final Queue<_SpeechQueueItem> _queue = Queue<_SpeechQueueItem>();
  final LinkedHashSet<String> _spokenMessageIds = LinkedHashSet<String>();
  bool _processingQueue = false;

  VoiceSynthesisConfig get config => _config;
  bool get initialized => _initialized;
  bool get driverConsentEnabled => _driverConsentEnabled;
  String get driverPreferredFreeVoice => _driverPreferredFreeVoice;
  bool get isSpeaking => _isSpeaking;
  String get lastEngineUsed => _lastEngineUsed;
  String? get detectedBestFemaleVoice => _detectedBestFemaleVoice;
  String? get detectedBestMaleVoice => _detectedBestMaleVoice;

  static FreeVoicePersona personaById(String id) {
    return freePersonas.firstWhere(
      (p) => p.id == id,
      orElse: () => freePersonas.first,
    );
  }

  static PaidVoiceProviderPreset paidPresetById(String id) {
    return paidPresets.firstWhere(
      (p) => p.id == id,
      orElse: () => paidPresets.first,
    );
  }

  Future<void> initialize({
    OmniBackendService? backend,
    OmniFirebaseService? firebaseService,
  }) async {
    _backend = backend ?? _backend;
    _firebaseService = firebaseService ?? _firebaseService;

    if (!_initialized) {
      await _loadConfigFromPrefs();
      await _initNativeTts();
      _listenRtdbVoiceConfig();
      _initialized = true;
    } else {
      _listenRtdbVoiceConfig();
    }

    unawaited(_refreshConfigFromRtdb());
    notifyListeners();
  }

  void syncDriverVoicePreferences({
    required bool enabled,
    String? preferredFreeVoiceId,
  }) {
    final nextVoice = (preferredFreeVoiceId ?? '').trim().isNotEmpty
        ? preferredFreeVoiceId!.trim()
        : _driverPreferredFreeVoice;
    final changed =
        _driverConsentEnabled != enabled || _driverPreferredFreeVoice != nextVoice;
    _driverConsentEnabled = enabled;
    _driverPreferredFreeVoice = nextVoice;
    if (!enabled) {
      unawaited(stop());
    }
    if (changed) {
      notifyListeners();
    }
  }

  Future<void> _loadConfigFromPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_configStorageKey);
      if (raw != null && raw.trim().isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          _config = VoiceSynthesisConfig.fromJson(decoded);
        }
      }
    } catch (_) {}
  }

  Future<void> _saveConfigLocally(VoiceSynthesisConfig cfg) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_configStorageKey, jsonEncode(cfg.toJson()));
    } catch (_) {}
  }

  void _listenRtdbVoiceConfig() {
    _rtdbConfigSub?.cancel();
    final stream =
        _firebaseService?.valueStream(OmniRtdbPaths.voiceSynthesisConfig);
    if (stream != null) {
      _rtdbConfigSub = stream.listen((event) {
        final val = event.snapshot.value;
        if (val is Map) {
          final incoming =
              VoiceSynthesisConfig.fromJson(Map<String, dynamic>.from(val));
          if (incoming.updatedAtMs >= _config.updatedAtMs) {
            _config = incoming;
            unawaited(_saveConfigLocally(incoming));
            notifyListeners();
          }
        }
      });
    }
  }

  Future<void> _refreshConfigFromRtdb() async {
    if (_backend == null) return;
    try {
      final raw = await _backend!
          .readFromFirebaseRtdb(OmniRtdbPaths.voiceSynthesisConfig);
      if (raw is Map) {
        final incoming =
            VoiceSynthesisConfig.fromJson(Map<String, dynamic>.from(raw));
        if (incoming.updatedAtMs > _config.updatedAtMs) {
          _config = incoming;
          await _saveConfigLocally(incoming);
          notifyListeners();
        }
      }
    } catch (_) {}
  }

  Future<void> saveOwnerVoiceConfig(VoiceSynthesisConfig next) async {
    final stamped =
        next.copyWith(updatedAtMs: DateTime.now().millisecondsSinceEpoch);
    _config = stamped;
    await _saveConfigLocally(stamped);
    notifyListeners();

    if (_backend != null) {
      unawaited(
        _backend!.syncToFirebaseRtdb(
          OmniRtdbPaths.voiceSynthesisConfig,
          stamped.toJson(),
        ),
      );
    }
  }

  Future<void> _initNativeTts() async {
    try {
      await _tts.setLanguage('pt-BR');
      await _tts.setVolume(1.0);
      await _tts.awaitSpeakCompletion(true);
      await _tts.setQueueMode(1);
      if (Platform.isIOS) {
        await _tts.setSharedInstance(true);
        await _tts.setIosAudioCategory(
          IosTextToSpeechAudioCategory.playback,
          [
            IosTextToSpeechAudioCategoryOptions.duckOthers,
            IosTextToSpeechAudioCategoryOptions.allowBluetooth,
          ],
        );
      }
      await _discoverBestBrazilianVoices();
      _ttsReady = true;
    } catch (e) {
      debugPrint('[OMNI Voice] Falha ao inicializar flutter_tts: $e');
      _ttsReady = false;
    }
  }

  Future<void> _discoverBestBrazilianVoices() async {
    try {
      final raw = await _tts.getVoices;
      if (raw is! List) return;

      final ptVoices = <Map<String, String>>[];
      for (final item in raw) {
        if (item is Map) {
          final locale = (item['locale'] ?? '').toString();
          final name = (item['name'] ?? '').toString();
          if (locale.toLowerCase().startsWith('pt') && name.isNotEmpty) {
            ptVoices.add({'name': name, 'locale': locale});
          }
        }
      }
      if (ptVoices.isEmpty) return;

      int scoreVoice(Map<String, String> v, {required bool wantMale}) {
        final name = v['name']!.toLowerCase();
        final loc = v['locale']!.toLowerCase();
        var score = 0;
        if (loc == 'pt-br' || loc == 'pt_br') score += 50;
        // Prioriza vozes neurais/network/wavenet/HD do Google Speech Services
        if (name.contains('neural') || name.contains('wavenet')) score += 45;
        if (name.contains('network')) score += 28;
        if (name.contains('local')) score += 20;
        if (name.contains('pt-br-x-')) score += 25;
        // Nomes clássicos mais naturais do Google TTS pt-BR (afs/pte/ptd/ftd)
        if (!wantMale &&
            (name.contains('afs') ||
                name.contains('ptd') ||
                name.contains('francisca') ||
                name.contains('thalita') ||
                name.contains('female'))) {
          score += 30;
        }
        if (wantMale &&
            (name.contains('pte') ||
                name.contains('ptc') ||
                name.contains('antonio') ||
                name.contains('daniel') ||
                name.contains('male'))) {
          score += 30;
        }
        return score;
      }

      ptVoices.sort(
        (a, b) => scoreVoice(b, wantMale: false)
            .compareTo(scoreVoice(a, wantMale: false)),
      );
      _detectedBestFemaleVoice = ptVoices.first['name'];
      _detectedLocale = ptVoices.first['locale'] ?? 'pt-BR';

      ptVoices.sort(
        (a, b) => scoreVoice(b, wantMale: true)
            .compareTo(scoreVoice(a, wantMale: true)),
      );
      _detectedBestMaleVoice = ptVoices.first['name'];
    } catch (_) {}
  }

  /// Normaliza o texto para soar mais natural e humano em português brasileiro na leitura por voz
  String _prepareNaturalPtBrSpeechText(String rawText) {
    var clean = rawText
        .replaceAll(RegExp(r'[\r\n]+'), '. ')
        .replaceAll(RegExp(r'\s{2,}'), ' ')
        .trim();
    // Remove emojis decorativos para o motor não soletrar descrições estranhas
    clean = clean.replaceAll(
      RegExp(
        r'[\u{1F300}-\u{1FAFF}\u{2600}-\u{27BF}]',
        unicode: true,
      ),
      '',
    );
    clean = clean.replaceAll('R\$', 'reais ');
    clean = clean.replaceAll('km/h', 'quilômetros por hora');
    clean = clean.replaceAll('km', 'quilômetros');
    clean = clean.replaceAll('•', ', ');
    return clean.trim();
  }

  /// Enfileira leitura por voz somente se o motorista permitiu no perfil (ou se for prévia explícita)
  Future<void> speakIncomingMessage({
    required String messageId,
    required String text,
    required String source, // 'passenger' | 'owner'
    String? senderLabel,
    bool forcePreview = false,
    bool testPaidIfConfigured = false,
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;

    if (!forcePreview) {
      if (!_driverConsentEnabled) return;
      if (source == 'passenger' && !_config.speakPassengerMessages) return;
      if (source == 'owner' && !_config.speakOwnerMessages) return;

      if (messageId.isNotEmpty) {
        if (_spokenMessageIds.contains(messageId)) return;
        _spokenMessageIds.add(messageId);
        if (_spokenMessageIds.length > 150) {
          _spokenMessageIds.remove(_spokenMessageIds.first);
        }
      }
    }

    final prefix = source == 'passenger'
        ? 'Mensagem do passageiro${senderLabel != null && senderLabel.trim().isNotEmpty ? ' ${senderLabel.trim()}' : ''}: '
        : (source == 'owner' ? 'Aviso OMNI: ' : '');

    final spoken = _prepareNaturalPtBrSpeechText('$prefix$trimmed');
    if (spoken.isEmpty) return;

    _queue.add(
      _SpeechQueueItem(
        text: spoken,
        forcePreview: forcePreview,
        testPaidIfConfigured: testPaidIfConfigured,
        freeVoiceOverride: _driverPreferredFreeVoice,
      ),
    );
    unawaited(_drainSpeechQueue());
  }

  Future<void> testVoice({
    bool testPaidIfConfigured = false,
    String? customPhrase,
  }) async {
    final phrase = (customPhrase != null && customPhrase.trim().isNotEmpty)
        ? customPhrase.trim()
        : (testPaidIfConfigured && _config.isPaidReady)
            ? 'Olá! Esta é a prévia da voz neural paga ultra realista configurada para suas mensagens na OMNI.'
            : 'Olá! Já estou a caminho do ponto de embarque. Síntese de voz realista no plano gratuito ativa na OMNI.';
    await speakIncomingMessage(
      messageId: 'preview_${DateTime.now().millisecondsSinceEpoch}',
      text: phrase,
      source: 'preview',
      forcePreview: true,
      testPaidIfConfigured: testPaidIfConfigured,
    );
  }

  Future<void> stop() async {
    _queue.clear();
    try {
      await _tts.stop();
    } catch (_) {}
    try {
      await _audioPlayer.stop();
    } catch (_) {}
    if (_isSpeaking) {
      _isSpeaking = false;
      notifyListeners();
    }
  }

  Future<void> _drainSpeechQueue() async {
    if (_processingQueue) return;
    _processingQueue = true;
    while (_queue.isNotEmpty) {
      final item = _queue.removeFirst();
      _isSpeaking = true;
      notifyListeners();

      var spokenViaPaid = false;
      final canTryPaid = _config.isPaidReady &&
          (!item.forcePreview || item.testPaidIfConfigured || _config.paidPlanEnabled);

      if (canTryPaid) {
        spokenViaPaid = await _speakWithPaidNeuralApi(item.text);
      }

      if (!spokenViaPaid) {
        await _speakWithFreeRealisticTts(
          item.text,
          personaId: item.freeVoiceOverride ?? _config.freeVoiceId,
        );
      }
    }
    _isSpeaking = false;
    _processingQueue = false;
    notifyListeners();
  }

  /// 1º PLANO: Síntese Gratuita Realista (Google Speech / Android TTS Neural pt-BR)
  Future<void> _speakWithFreeRealisticTts(
    String text, {
    required String personaId,
  }) async {
    if (!_ttsReady) {
      await _initNativeTts();
    }
    final persona = personaById(personaId);
    final chosenVoice = persona.preferMale
        ? (_detectedBestMaleVoice ?? _detectedBestFemaleVoice)
        : (_detectedBestFemaleVoice ?? _detectedBestMaleVoice);

    try {
      await _tts.setLanguage(_detectedLocale);
      if (chosenVoice != null && chosenVoice.isNotEmpty) {
        await _tts.setVoice({
          'name': chosenVoice,
          'locale': _detectedLocale,
        });
      }
      final rate = (_config.speechRate > 0 ? _config.speechRate : persona.defaultRate)
          .clamp(0.35, 0.72);
      final pitch = persona.preferMale
          ? (_config.pitch * 0.90).clamp(0.80, 1.15)
          : (_config.pitch).clamp(0.85, 1.25);

      await _tts.setSpeechRate(rate);
      await _tts.setPitch(pitch);
      await _tts.setVolume(1.0);
      _lastEngineUsed = 'Plano Gratuito Realista • ${persona.label}';
      await _tts.speak(text);
    } catch (e) {
      debugPrint('[OMNI Voice Free] Erro na leitura TTS: $e');
    }
  }

  /// 2º PLANO OPCIONAL: Síntese Neural Paga Ultra-Realista (ElevenLabs / OpenAI TTS HD / Google Neural2)
  Future<bool> _speakWithPaidNeuralApi(String text) async {
    final apiKey = _config.paidApiKey.trim();
    if (apiKey.isEmpty) return false;

    try {
      Uint8List? audioBytes;
      String ext = 'mp3';

      if (_config.paidProvider == 'elevenlabs') {
        final voiceId = _config.paidVoiceId.trim().isNotEmpty
            ? _config.paidVoiceId.trim()
            : '21m00Tcm4TlvDq8ikWAM';
        final model = _config.paidModel.trim().isNotEmpty
            ? _config.paidModel.trim()
            : 'eleven_multilingual_v2';
        final resp = await http
            .post(
              Uri.parse('https://api.elevenlabs.io/v1/text-to-speech/$voiceId'),
              headers: {
                'xi-api-key': apiKey,
                'Content-Type': 'application/json',
                'Accept': 'audio/mpeg',
              },
              body: jsonEncode({
                'text': text,
                'model_id': model,
                'voice_settings': {
                  'stability': 0.45,
                  'similarity_boost': 0.82,
                  'style': 0.25,
                  'use_speaker_boost': true,
                },
              }),
            )
            .timeout(const Duration(seconds: 6));
        if (resp.statusCode >= 200 &&
            resp.statusCode < 300 &&
            resp.bodyBytes.isNotEmpty) {
          audioBytes = resp.bodyBytes;
        }
      } else if (_config.paidProvider == 'openai_tts_hd') {
        final voice = _config.paidVoiceId.trim().isNotEmpty
            ? _config.paidVoiceId.trim()
            : 'nova';
        final model = _config.paidModel.trim().isNotEmpty
            ? _config.paidModel.trim()
            : 'tts-1-hd';
        final resp = await http
            .post(
              Uri.parse('https://api.openai.com/v1/audio/speech'),
              headers: {
                'Authorization': 'Bearer $apiKey',
                'Content-Type': 'application/json',
              },
              body: jsonEncode({
                'model': model,
                'voice': voice,
                'input': text,
                'response_format': 'mp3',
              }),
            )
            .timeout(const Duration(seconds: 6));
        if (resp.statusCode >= 200 &&
            resp.statusCode < 300 &&
            resp.bodyBytes.isNotEmpty) {
          audioBytes = resp.bodyBytes;
        }
      } else if (_config.paidProvider == 'google_neural2') {
        final voiceName = _config.paidVoiceId.trim().isNotEmpty
            ? _config.paidVoiceId.trim()
            : 'pt-BR-Neural2-C';
        final resp = await http
            .post(
              Uri.parse(
                'https://texttospeech.googleapis.com/v1/text:synthesize?key=$apiKey',
              ),
              headers: const {'Content-Type': 'application/json'},
              body: jsonEncode({
                'input': {'text': text},
                'voice': {
                  'languageCode': 'pt-BR',
                  'name': voiceName,
                },
                'audioConfig': {
                  'audioEncoding': 'MP3',
                  'speakingRate': 1.0,
                },
              }),
            )
            .timeout(const Duration(seconds: 6));
        if (resp.statusCode >= 200 && resp.statusCode < 300) {
          final parsed = jsonDecode(resp.body);
          if (parsed is Map && parsed['audioContent'] != null) {
            audioBytes = base64Decode(parsed['audioContent'].toString());
          }
        }
      }

      if (audioBytes == null || audioBytes.isEmpty) {
        return false;
      }

      final dir = await getTemporaryDirectory();
      final tempFile = File(
        '${dir.path}/omni_tts_${DateTime.now().millisecondsSinceEpoch}.$ext',
      );
      await tempFile.writeAsBytes(audioBytes, flush: true);

      final completer = Completer<void>();
      late final StreamSubscription<void> sub;
      sub = _audioPlayer.onPlayerComplete.listen((_) {
        if (!completer.isCompleted) completer.complete();
      });

      await _audioPlayer.stop();
      await _audioPlayer.play(DeviceFileSource(tempFile.path));
      await completer.future.timeout(
        const Duration(seconds: 18),
        onTimeout: () {},
      );
      await sub.cancel();
      try {
        if (await tempFile.exists()) {
          await tempFile.delete();
        }
      } catch (_) {}

      final preset = paidPresetById(_config.paidProvider);
      _lastEngineUsed = 'Plano Pago Ultra-Realista • ${preset.label}';
      return true;
    } catch (e) {
      debugPrint('[OMNI Voice Paid Fallback] Voltando ao Plano Gratuito: $e');
      return false;
    }
  }

  @override
  void dispose() {
    _rtdbConfigSub?.cancel();
    _audioPlayer.dispose();
    super.dispose();
  }
}
