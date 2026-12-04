import 'package:flutter/foundation.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_database/firebase_database.dart';
import '../config/omni_integration_contracts.dart';

/// Serviço Firebase Realtime OMNI com inicialização resiliente (google-services.json ou FirebaseOptions explícito)
class OmniFirebaseService extends ChangeNotifier {
  bool _initialized = false;
  FirebaseDatabase? _database;

  bool get isInitialized => _initialized;
  FirebaseDatabase? get database => _database;

  Future<void> initialize() async {
    try {
      if (Firebase.apps.isEmpty) {
        try {
          await Firebase.initializeApp();
        } catch (defaultInitErr) {
          debugPrint(
            '[OMNI Firebase] Inicialização padrão indisponível, usando FirebaseOptions OMNI: $defaultInitErr',
          );
          await Firebase.initializeApp(
            options: OmniRtdbConfig.firebaseOptions,
          );
        }
      }

      if (Firebase.apps.isNotEmpty) {
        _database = FirebaseDatabase.instanceFor(
          app: Firebase.app(),
          databaseURL: OmniRtdbConfig.baseUrl,
        );
        try {
          _database!.setPersistenceEnabled(true);
        } catch (_) {}
        _initialized = true;
      } else {
        _database = null;
        _initialized = false;
      }
    } catch (e) {
      // Caso o SDK nativo falhe completamente, mantém app funcional via REST fallback
      debugPrint('[OMNI Firebase] Modo resiliente REST ativo: $e');
      _database = null;
      _initialized = false;
    }
    notifyListeners();
  }

  DatabaseReference? ref(String path) {
    if (!_initialized || _database == null) return null;
    try {
      final clean = path.startsWith('/') ? path.substring(1) : path;
      return _database!.ref(clean);
    } catch (_) {
      return null;
    }
  }

  Stream<DatabaseEvent>? connectionStateStream() => valueStream('.info/connected');

  Future<dynamic> readValueOnce(String path) async {
    final reference = ref(path);
    if (reference == null) return null;
    try {
      final snap = await reference.get();
      return snap.value;
    } catch (_) {
      return null;
    }
  }

  Stream<DatabaseEvent>? valueStream(String path) {
    final reference = ref(path);
    if (reference == null) return null;
    try {
      return reference.onValue;
    } catch (_) {
      return null;
    }
  }

  Stream<DatabaseEvent>? childAddedStream(String path) {
    final reference = ref(path);
    if (reference == null) return null;
    try {
      return reference.onChildAdded;
    } catch (_) {
      return null;
    }
  }

  Stream<DatabaseEvent>? childChangedStream(String path) {
    final reference = ref(path);
    if (reference == null) return null;
    try {
      return reference.onChildChanged;
    } catch (_) {
      return null;
    }
  }

  Stream<DatabaseEvent>? recentChildrenValueStream(
    String path, {
    int limit = 25,
  }) {
    final reference = ref(path);
    if (reference == null) return null;
    try {
      return reference.limitToLast(limit).onValue;
    } catch (_) {
      return null;
    }
  }

  Stream<DatabaseEvent>? recentChildAddedStream(
    String path, {
    int limit = 25,
  }) {
    final reference = ref(path);
    if (reference == null) return null;
    try {
      return reference.limitToLast(limit).onChildAdded;
    } catch (_) {
      return null;
    }
  }

  Stream<DatabaseEvent>? recentChildChangedStream(
    String path, {
    int limit = 25,
  }) {
    final reference = ref(path);
    if (reference == null) return null;
    try {
      return reference.limitToLast(limit).onChildChanged;
    } catch (_) {
      return null;
    }
  }

  /// Mantém nó sincronizado em cache nativo do Firebase RTDB para resposta instantânea
  void setKeepSynced(String path, bool enabled) {
    final reference = ref(path);
    if (reference == null) return;
    try {
      reference.keepSynced(enabled);
    } catch (_) {}
  }

  /// Gera chave cronológica compatível com `push().key` do Firebase RTDB sem I/O de rede
  String? generatePushKey(String path) {
    final reference = ref(path);
    if (reference == null) return null;
    try {
      return reference.push().key;
    } catch (_) {
      return null;
    }
  }
}
