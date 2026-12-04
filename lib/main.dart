import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart'; // compute()
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:fl_chart/fl_chart.dart';
import 'package:share_plus/share_plus.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'supabase_config.dart';
import 'supabase_repository.dart';

// ── Top-level para compute() ──────────────────────────────────────────────
String _encodeJson(Map<String, dynamic> data) =>
    const JsonEncoder.withIndent('  ').convert(data);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Supabase.initialize(
    url: supabaseUrl,
    publishableKey: supabasePublishableKey,
  );
  runApp(const VeroIonApp());
}

const kNavy = Color(0xFF0E2A47);
const kNavyDark = Color(0xFF0A1E35);
const kNavyCard = Color(0xFF122E4F);
const kTeal = Color(0xFF12C4A3);
const kTealDark = Color(0xFF0E9580);
const kTealLight = Color(0xFFBFEDE8);
const kLight = Color(0xFFE6EDF3);
const kWhite = Colors.white;
const kPhSensorRange = '0–14';
const kEcSensorRange = '1–15 mS/cm';

class DBHelper {
  static Database? _db;
  static Future<Database> get db async {
    if (_db != null) return _db!;
    String path = p.join(await getDatabasesPath(), 'vero_ion_v2.db');
    _db = await openDatabase(path, version: 1, onCreate: (db, v) async {
      await db.execute(
          'CREATE TABLE users(id INTEGER PRIMARY KEY AUTOINCREMENT, nombre TEXT, email TEXT UNIQUE, pass TEXT, finca TEXT)');
      await db.execute(
          'CREATE TABLE ponds(id INTEGER PRIMARY KEY AUTOINCREMENT, userId INTEGER, nombre TEXT, pez TEXT, cantidad INTEGER, createdAt TEXT)');
      await db.execute(
          'CREATE TABLE meds(id INTEGER PRIMARY KEY AUTOINCREMENT, pondId INTEGER, ph REAL, ec REAL, temp REAL, modo TEXT, fecha TEXT)');
    });
    return _db!;
  }

  static Future<Map<String, dynamic>?> getUser(
      String email, String pass) async {
    var r = await (await db)
        .query('users', where: 'email=? AND pass=?', whereArgs: [email, pass]);
    return r.isNotEmpty ? r.first : null;
  }

  static Future<bool> hasLegacyAccount(String email) async {
    final users = await (await db).query(
      'users',
      columns: ['id'],
      where: 'email=?',
      whereArgs: [email],
      limit: 1,
    );
    return users.isNotEmpty;
  }

  static Future<LegacyData?> getLegacyDataByEmail(String email) async {
    final database = await db;
    final users = await database.query(
      'users',
      where: 'email=?',
      whereArgs: [email],
      limit: 1,
    );
    if (users.isEmpty) return null;

    final user = users.first;
    final userId = user['id'] as int;
    final ponds = await database.query(
      'ponds',
      where: 'userId=?',
      whereArgs: [userId],
    );
    final pondIds = ponds.map((pond) => pond['id'] as int).toList();
    final meds = pondIds.isEmpty
        ? <Map<String, dynamic>>[]
        : await database.query(
            'meds',
            where: 'pondId IN (${List.filled(pondIds.length, '?').join(',')})',
            whereArgs: pondIds,
          );
    return LegacyData(user, ponds, meds);
  }

  static Future<void> removeLegacyData(int userId) async {
    final database = await db;
    await database.transaction((txn) async {
      final ponds = await txn.query(
        'ponds',
        columns: ['id'],
        where: 'userId=?',
        whereArgs: [userId],
      );
      for (final pond in ponds) {
        await txn.delete(
          'meds',
          where: 'pondId=?',
          whereArgs: [pond['id']],
        );
      }
      await txn.delete('ponds', where: 'userId=?', whereArgs: [userId]);
      await txn.delete('users', where: 'id=?', whereArgs: [userId]);
    });
  }

  /// Guarda el JSON en /Documents/vero_ion_backup_<fecha>.json y devuelve la ruta.
  static Future<String> saveBackupFile(Map<String, dynamic> data) async {
    final dir = await getApplicationDocumentsDirectory();
    final now = DateTime.now();
    final name = 'vero_ion_backup_'
        '${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}'
        '_${now.hour.toString().padLeft(2, '0')}${now.minute.toString().padLeft(2, '0')}.json';
    final file = File(p.join(dir.path, name));
    // compute() corre el encoding en un Isolate separado → UI no se congela
    final jsonStr = await compute(_encodeJson, data);
    await file.writeAsString(jsonStr);
    return file.path;
  }
}

class LegacyData {
  final Map<String, dynamic> user;
  final List<Map<String, dynamic>> ponds;
  final List<Map<String, dynamic>> meds;

  const LegacyData(this.user, this.ponds, this.meds);
}

Future<Map<String, dynamic>> _loadAppUser(User authUser) async {
  final email = (authUser.email ?? '').trim().toLowerCase();
  var profile = await SupabaseRepository.getProfile(authUser.id);
  final legacy = await DBHelper.getLegacyDataByEmail(email);

  if (profile['legacy_imported_at'] == null) {
    if (legacy != null) {
      await SupabaseRepository.migrateLegacyData(
        userId: authUser.id,
        ponds: legacy.ponds,
        measurements: legacy.meds,
      );
    }
    await SupabaseRepository.markLegacyDataImported(authUser.id);
  }

  if (legacy != null) {
    await DBHelper.removeLegacyData(legacy.user['id'] as int);
  }

  profile = await SupabaseRepository.getProfile(authUser.id);
  return {
    'id': authUser.id,
    'nombre': profile['full_name'],
    'email': authUser.email,
    'finca': profile['farm_name'],
  };
}

// ═══════════════════════════════════════════════════════════════════════════
// BleController – lógica BLE compartida entre todos los estanques
// ═══════════════════════════════════════════════════════════════════════════
const String _BLE_TX_UUID = '6e400003-b5a3-f393-e0a9-e50e24dcca9e';
const String _BLE_RX_UUID = '6e400002-b5a3-f393-e0a9-e50e24dcca9e';

class BleController extends ChangeNotifier {
  BluetoothDevice? device;
  BluetoothCharacteristic? rxChar;
  BluetoothCharacteristic? txChar;
  StreamSubscription<List<int>>? notifySub;
  StreamSubscription<BluetoothConnectionState>? connStateSub;

  // Stream de strings crudos para que el dashboard los procese
  final _rawCtrl = StreamController<String>.broadcast();
  Stream<String> get rawStream => _rawCtrl.stream;

  String estado = 'Desconectado';
  bool conectando = false;
  bool reconectando = false;
  int intentosRecon = 0;
  static const int _maxIntentos = 3;
  static const Duration _delayRecon = Duration(seconds: 4);
  Timer? timerRecon;
  List<String> log = [];

  bool get estaConectado =>
      estado.startsWith('Conectado') || estado.startsWith('Reconectado');

  // ── Permisos ────────────────────────────────────────────────────────────
  Future<void> requestPermissions() async {
    try {
      await [
        Permission.bluetooth,
        Permission.bluetoothConnect,
        Permission.bluetoothScan,
        Permission.location,
      ].request();
    } catch (_) {}
  }

  // ── Scanner modal ───────────────────────────────────────────────────────
  Future<void> conectar(BuildContext context) async {
    if (estaConectado) {
      await desconectar();
      return;
    }
    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => _BleScannerSheet(
        onDeviceSelected: (dev) async {
          Navigator.pop(ctx);
          await _conectarADispositivo(dev);
        },
      ),
    );
  }

  // ── Conectar al dispositivo ─────────────────────────────────────────────
  Future<void> _conectarADispositivo(BluetoothDevice dev) async {
    conectando = true;
    estado = 'Conectando ${dev.platformName}...';
    notifyListeners();
    try {
      await dev
          .connect(autoConnect: false)
          .timeout(const Duration(seconds: 10));
      device = dev;

      connStateSub = device!.connectionState.listen((s) {
        if (s == BluetoothConnectionState.disconnected) {
          notifySub?.cancel();
          rxChar = null;
          txChar = null;
          if (!reconectando && device != null) {
            intentosRecon = 0;
            _autoReconectar();
          } else {
            estado = 'Desconectado';
            reconectando = false;
            notifyListeners();
          }
        }
      });

      estado = 'Descubriendo servicios...';
      notifyListeners();
      final services = await device!.discoverServices().timeout(
          const Duration(seconds: 15),
          onTimeout: () => throw TimeoutException('timeout'));

      for (final svc in services) {
        for (final ch in svc.characteristics) {
          final uuid = ch.characteristicUuid.toString().toLowerCase();
          if (uuid == _BLE_TX_UUID) txChar = ch;
          if (uuid == _BLE_RX_UUID) rxChar = ch;
        }
      }
      if (rxChar == null || txChar == null) {
        for (final svc in services) {
          for (final ch in svc.characteristics) {
            if (rxChar == null &&
                (ch.properties.write || ch.properties.writeWithoutResponse))
              rxChar = ch;
            if (txChar == null &&
                (ch.properties.notify || ch.properties.indicate)) txChar = ch;
          }
        }
      }

      if (txChar != null) {
        await txChar!.setNotifyValue(true);
        notifySub = txChar!.lastValueStream.listen(_onRawData);
        log.add('Notif OK');
      }
      estado = 'Conectado ✓ ${device!.platformName}';
      await enviar('MODE');
    } on TimeoutException {
      estado = 'Timeout – Reintenta';
    } catch (e) {
      final m = e.toString();
      estado = 'Error: ${m.length > 35 ? m.substring(0, 35) : m}';
    } finally {
      conectando = false;
      notifyListeners();
    }
  }

  void _onRawData(List<int> raw) {
    final s = utf8.decode(raw, allowMalformed: true).trim();
    if (s.isEmpty) return;
    log.add('<- $s');
    if (log.length > 30) log.removeAt(0);
    if (!_rawCtrl.isClosed) _rawCtrl.add(s);
    notifyListeners();
  }

  Future<void> desconectar() async {
    reconectando = true;
    timerRecon?.cancel();
    await notifySub?.cancel();
    await connStateSub?.cancel();
    try {
      await device?.disconnect();
    } catch (_) {}
    device = null;
    rxChar = null;
    txChar = null;
    estado = 'Desconectado';
    reconectando = false;
    intentosRecon = 0;
    notifyListeners();
  }

  void _autoReconectar() {
    intentosRecon++;
    if (intentosRecon > _maxIntentos) {
      device = null;
      estado = 'Sin señal – toca ⟳ para reintentar';
      reconectando = false;
      notifyListeners();
      return;
    }
    reconectando = true;
    estado = 'Reconectando... ($intentosRecon/$_maxIntentos)';
    notifyListeners();
    final dev = device!;
    timerRecon = Timer(_delayRecon, () async {
      try {
        await dev
            .connect(autoConnect: false)
            .timeout(const Duration(seconds: 8));
        estado = 'Descubriendo servicios...';
        notifyListeners();
        final services = await dev.discoverServices().timeout(
            const Duration(seconds: 15),
            onTimeout: () => throw TimeoutException('timeout'));
        for (final svc in services) {
          for (final ch in svc.characteristics) {
            final uuid = ch.characteristicUuid.toString().toLowerCase();
            if (uuid == _BLE_TX_UUID) txChar = ch;
            if (uuid == _BLE_RX_UUID) rxChar = ch;
          }
        }
        if (rxChar == null || txChar == null) {
          for (final svc in services) {
            for (final ch in svc.characteristics) {
              if (rxChar == null &&
                  (ch.properties.write || ch.properties.writeWithoutResponse))
                rxChar = ch;
              if (txChar == null &&
                  (ch.properties.notify || ch.properties.indicate)) txChar = ch;
            }
          }
        }
        if (txChar != null) {
          await txChar!.setNotifyValue(true);
          notifySub = txChar!.lastValueStream.listen(_onRawData);
        }
        estado = 'Reconectado ✓ ${dev.platformName}';
        reconectando = false;
        intentosRecon = 0;
        notifyListeners();
        await enviar('MODE');
      } catch (_) {
        _autoReconectar();
      }
    });
  }

  Future<void> enviar(String c) async {
    if (rxChar == null) {
      log.add('Sin BLE');
      notifyListeners();
      return;
    }
    try {
      log.add('-> $c');
      final bytes = utf8.encode('$c\r\n');
      if (rxChar!.properties.write) {
        await rxChar!
            .write(bytes, withoutResponse: false)
            .timeout(const Duration(seconds: 3));
      } else {
        await rxChar!
            .write(bytes, withoutResponse: true)
            .timeout(const Duration(seconds: 3));
      }
    } catch (e) {
      log.add('Error: $e');
    }
    notifyListeners();
  }

  @override
  void dispose() {
    timerRecon?.cancel();
    notifySub?.cancel();
    connStateSub?.cancel();
    device?.disconnect();
    _rawCtrl.close();
    super.dispose();
  }
}

class VeroIonApp extends StatelessWidget {
  const VeroIonApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'VERO ION',
      theme: ThemeData(
        useMaterial3: true,
        scaffoldBackgroundColor: kNavy,
        colorScheme:
            ColorScheme.fromSeed(seedColor: kTeal, brightness: Brightness.dark),
        appBarTheme: const AppBarTheme(
          backgroundColor: kNavy,
          foregroundColor: kWhite,
          elevation: 0,
          centerTitle: false,
        ),
        snackBarTheme: SnackBarThemeData(
          behavior: SnackBarBehavior.floating,
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        ),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: kLight,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide.none,
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(color: kTeal, width: 2),
          ),
          errorBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(color: Colors.red),
          ),
        ),
        elevatedButtonTheme: ElevatedButtonThemeData(
          style: ElevatedButton.styleFrom(
            minimumSize: const Size.fromHeight(48),
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          ),
        ),
      ),
      home: const LoginScreen(),
    );
  }
}

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});
  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final emailC = TextEditingController();
  final passC = TextEditingController();
  final _formKey = GlobalKey<FormState>();
  bool _loading = false;
  bool _obscurePassword = true;

  @override
  void dispose() {
    emailC.dispose();
    passC.dispose();
    super.dispose();
  }

  Future<String?> _requestCloudPassword() async {
    final passwordController = TextEditingController();
    final confirmationController = TextEditingController();
    final formKey = GlobalKey<FormState>();
    try {
      return await showDialog<String>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Actualiza tu contraseña'),
          content: Form(
            key: formKey,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextFormField(
                  controller: passwordController,
                  obscureText: true,
                  decoration:
                      const InputDecoration(labelText: 'Nueva contraseña'),
                  validator: (value) => (value ?? '').length < 6
                      ? 'Usa al menos 6 caracteres'
                      : null,
                ),
                TextFormField(
                  controller: confirmationController,
                  obscureText: true,
                  decoration: const InputDecoration(
                      labelText: 'Confirma la nueva contraseña'),
                  validator: (value) => value != passwordController.text
                      ? 'Las contraseñas no coinciden'
                      : null,
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Cancelar'),
            ),
            ElevatedButton(
              onPressed: () {
                if (formKey.currentState!.validate()) {
                  Navigator.pop(dialogContext, passwordController.text);
                }
              },
              child: const Text('Continuar'),
            ),
          ],
        ),
      );
    } finally {
      passwordController.dispose();
      confirmationController.dispose();
    }
  }

  Future<void> _login() async {
    if (!_formKey.currentState!.validate()) return;
    FocusScope.of(context).unfocus();
    setState(() => _loading = true);
    try {
      final email = emailC.text.trim().toLowerCase();
      final password = passC.text;
      User? authUser;

      try {
        final response = await Supabase.instance.client.auth
            .signInWithPassword(email: email, password: password);
        authUser = response.user;
      } on AuthException catch (error) {
        if (error.code != 'invalid_credentials') rethrow;

        final legacyUser = await DBHelper.getUser(email, password);
        if (legacyUser == null) {
          throw const FormatException('Email o contraseña incorrectos');
        }

        var cloudPassword = password;
        if (cloudPassword.length < 6) {
          final updatedPassword = await _requestCloudPassword();
          if (updatedPassword == null) return;
          cloudPassword = updatedPassword;
          passC.text = updatedPassword;
        }

        final migrated = await Supabase.instance.client.auth.signUp(
          email: email,
          password: cloudPassword,
          data: {
            'full_name': legacyUser['nombre'],
            'farm_name': legacyUser['finca'],
          },
        );
        if (migrated.session == null) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text(
                    'Supabase aún exige confirmación. Desactiva “Confirm email” en Authentication > Providers > Email.'),
                backgroundColor: kTealDark,
              ),
            );
          }
          return;
        }
        authUser = migrated.user;
      }

      if (authUser == null) {
        throw StateError('Supabase no devolvió el usuario autenticado.');
      }
      final user = await _loadAppUser(authUser);
      if (!mounted) return;
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(builder: (_) => PondsScreen(user: user)),
      );
    } catch (error) {
      if (!mounted) return;
      final message = error is AuthException &&
              error.code == 'email_not_confirmed'
          ? 'Desactiva “Confirm email” en Authentication > Providers > Email.'
          : error is AuthException
              ? error.message
              : error is FormatException
                  ? error.message
                  : error.toString();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('No se pudo iniciar sesión: $message'),
          backgroundColor: Colors.redAccent,
        ),
      );
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: kNavy,
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: Column(
              children: [
                // ── MEJORA 3: Logo visual ──
                Container(
                  padding: const EdgeInsets.all(18),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: kNavyCard,
                    border: Border.all(color: kTeal, width: 2),
                    boxShadow: [
                      BoxShadow(
                          color: kTeal.withValues(alpha: 0.3),
                          blurRadius: 20,
                          spreadRadius: 2)
                    ],
                  ),
                  child: const Icon(Icons.water_drop, color: kTeal, size: 40),
                ),
                const SizedBox(height: 14),
                const Text('VERO ION',
                    style: TextStyle(
                        letterSpacing: 8,
                        fontSize: 28,
                        fontWeight: FontWeight.w900,
                        color: kWhite)),
                const SizedBox(height: 4),
                Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                  Container(width: 30, height: 1, color: kTeal),
                  const SizedBox(width: 8),
                  const Text('Calidad de Agua · UNAD',
                      style: TextStyle(
                          color: kTealLight, fontSize: 10, letterSpacing: 2)),
                  const SizedBox(width: 8),
                  Container(width: 30, height: 1, color: kTeal),
                ]),
                const SizedBox(height: 6),
                const Text('Bocachico · Cachama · Tilapia',
                    style: TextStyle(
                        color: Colors.white38, fontSize: 9, letterSpacing: 1)),
                const SizedBox(height: 32),
                Container(
                  padding: const EdgeInsets.all(20),
                  decoration: BoxDecoration(
                      color: kWhite, borderRadius: BorderRadius.circular(20)),
                  child: Form(
                    key: _formKey,
                    child: Column(
                      children: [
                        TextFormField(
                          controller: emailC,
                          keyboardType: TextInputType.emailAddress,
                          textInputAction: TextInputAction.next,
                          autocorrect: false,
                          style: const TextStyle(color: kNavy),
                          decoration: const InputDecoration(
                            labelText: 'Email productor',
                            prefixIcon: Icon(Icons.email_outlined),
                          ),
                          validator: (value) {
                            final text = value?.trim() ?? '';
                            if (text.isEmpty) return 'Ingresa tu email';
                            if (!RegExp(r'^[^@]+@[^@]+\.[^@]+$')
                                .hasMatch(text)) {
                              return 'Ingresa un email valido';
                            }
                            return null;
                          },
                        ),
                        const SizedBox(height: 12),
                        TextFormField(
                          controller: passC,
                          obscureText: _obscurePassword,
                          textInputAction: TextInputAction.done,
                          onFieldSubmitted: (_) => _loading ? null : _login(),
                          style: const TextStyle(color: kNavy),
                          decoration: InputDecoration(
                            labelText: 'Contraseña',
                            prefixIcon: const Icon(Icons.lock_outline),
                            suffixIcon: IconButton(
                              tooltip: _obscurePassword
                                  ? 'Mostrar contraseña'
                                  : 'Ocultar contraseña',
                              onPressed: () => setState(
                                  () => _obscurePassword = !_obscurePassword),
                              icon: Icon(_obscurePassword
                                  ? Icons.visibility_outlined
                                  : Icons.visibility_off_outlined),
                            ),
                          ),
                          validator: (value) => (value ?? '').isEmpty
                              ? 'Ingresa tu contraseña'
                              : null,
                        ),
                        const SizedBox(height: 20),
                        SizedBox(
                          width: double.infinity,
                          child: ElevatedButton(
                            style: ElevatedButton.styleFrom(
                                backgroundColor: kTeal,
                                foregroundColor: kWhite,
                                padding:
                                    const EdgeInsets.symmetric(vertical: 14),
                                shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(12))),
                            onPressed: _loading ? null : _login,
                            child: _loading
                                ? const SizedBox(
                                    width: 22,
                                    height: 22,
                                    child: CircularProgressIndicator(
                                        strokeWidth: 2, color: kWhite))
                                : const Text('INGRESAR A MIS ESTANQUES',
                                    style:
                                        TextStyle(fontWeight: FontWeight.bold)),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                TextButton(
                  onPressed: () => Navigator.push(
                      context,
                      MaterialPageRoute(
                          builder: (_) => const RegisterScreen())),
                  child: const Text('Crear cuenta nueva de productor',
                      style: TextStyle(
                          color: kTealLight,
                          decoration: TextDecoration.underline)),
                ),
                const Text('Primer uso? Crea tu finca',
                    style: TextStyle(color: Colors.white38, fontSize: 9)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class RegisterScreen extends StatefulWidget {
  const RegisterScreen({super.key});
  @override
  State<RegisterScreen> createState() => _RegisterScreenState();
}

class _RegisterScreenState extends State<RegisterScreen> {
  final n = TextEditingController();
  final e = TextEditingController();
  final pC = TextEditingController();
  final f = TextEditingController();
  final _formKey = GlobalKey<FormState>();
  bool _loading = false;
  bool _obscurePassword = true;

  @override
  void dispose() {
    n.dispose();
    e.dispose();
    pC.dispose();
    f.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: kNavy,
      appBar: AppBar(title: const Text('Crear cuenta')),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
                color: kWhite, borderRadius: BorderRadius.circular(20)),
            child: Form(
              key: _formKey,
              child: Column(
                children: [
                  TextFormField(
                    controller: n,
                    textCapitalization: TextCapitalization.words,
                    textInputAction: TextInputAction.next,
                    style: const TextStyle(color: kNavy),
                    decoration: const InputDecoration(
                        labelText: 'Nombre completo',
                        prefixIcon: Icon(Icons.person_outline)),
                    validator: (value) => (value ?? '').trim().length < 3
                        ? 'Ingresa tu nombre completo'
                        : null,
                  ),
                  const SizedBox(height: 12),
                  TextFormField(
                    controller: e,
                    keyboardType: TextInputType.emailAddress,
                    textInputAction: TextInputAction.next,
                    autocorrect: false,
                    style: const TextStyle(color: kNavy),
                    decoration: const InputDecoration(
                        labelText: 'Email',
                        prefixIcon: Icon(Icons.email_outlined)),
                    validator: (value) {
                      final text = value?.trim() ?? '';
                      if (text.isEmpty) return 'Ingresa un email';
                      if (!RegExp(r'^[^@]+@[^@]+\.[^@]+$').hasMatch(text))
                        return 'Email no valido';
                      return null;
                    },
                  ),
                  const SizedBox(height: 12),
                  TextFormField(
                    controller: pC,
                    obscureText: _obscurePassword,
                    textInputAction: TextInputAction.next,
                    style: const TextStyle(color: kNavy),
                    decoration: InputDecoration(
                      labelText: 'Contraseña',
                      prefixIcon: const Icon(Icons.lock_outline),
                      suffixIcon: IconButton(
                        tooltip: _obscurePassword
                            ? 'Mostrar contraseña'
                            : 'Ocultar contraseña',
                        onPressed: () => setState(
                            () => _obscurePassword = !_obscurePassword),
                        icon: Icon(_obscurePassword
                            ? Icons.visibility_outlined
                            : Icons.visibility_off_outlined),
                      ),
                    ),
                    validator: (value) => (value ?? '').length < 6
                        ? 'Usa al menos 6 caracteres'
                        : null,
                  ),
                  const SizedBox(height: 12),
                  TextFormField(
                    controller: f,
                    textCapitalization: TextCapitalization.sentences,
                    textInputAction: TextInputAction.done,
                    style: const TextStyle(color: kNavy),
                    decoration: const InputDecoration(
                        labelText: 'Finca',
                        hintText: 'Ej. Finca Acuícola El Paraíso',
                        prefixIcon: Icon(Icons.agriculture_outlined)),
                    validator: (value) => (value ?? '').trim().isEmpty
                        ? 'Ingresa el nombre de tu finca'
                        : null,
                  ),
                  const SizedBox(height: 20),
                  SizedBox(
                    width: double.infinity,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(backgroundColor: kTeal),
                      onPressed: _loading
                          ? null
                          : () async {
                              if (!_formKey.currentState!.validate()) return;
                              FocusScope.of(context).unfocus();
                              setState(() => _loading = true);
                              try {
                                final email = e.text.trim().toLowerCase();
                                if (await DBHelper.hasLegacyAccount(email)) {
                                  if (!context.mounted) return;
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(
                                      content: Text(
                                          'Esta cuenta ya existe en este dispositivo. Ingresa con su contraseña actual para migrarla.'),
                                      backgroundColor: Colors.orange,
                                    ),
                                  );
                                  return;
                                }
                                final response =
                                    await Supabase.instance.client.auth.signUp(
                                  email: email,
                                  password: pC.text,
                                  data: {
                                    'full_name': n.text.trim(),
                                    'farm_name': f.text.trim(),
                                  },
                                );
                                if (!context.mounted) return;
                                if (response.session != null &&
                                    response.user != null) {
                                  final user =
                                      await _loadAppUser(response.user!);
                                  if (!context.mounted) return;
                                  Navigator.pushAndRemoveUntil(
                                    context,
                                    MaterialPageRoute(
                                        builder: (_) =>
                                            PondsScreen(user: user)),
                                    (route) => false,
                                  );
                                  return;
                                }
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                    content: Text(
                                        'Supabase aún exige confirmación. Desactiva “Confirm email” en Authentication > Providers > Email.'),
                                    backgroundColor: kTealDark,
                                  ),
                                );
                                Navigator.pop(context);
                              } catch (error) {
                                if (!context.mounted) return;
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(
                                    content: Text(
                                        'No se pudo crear la cuenta: $error'),
                                    backgroundColor: Colors.redAccent,
                                  ),
                                );
                              } finally {
                                if (mounted) setState(() => _loading = false);
                              }
                            },
                      child: _loading
                          ? const SizedBox(
                              width: 22,
                              height: 22,
                              child: CircularProgressIndicator(
                                  strokeWidth: 2, color: kWhite))
                          : const Text('CREAR CUENTA',
                              style: TextStyle(
                                  color: kWhite, fontWeight: FontWeight.bold)),
                    ),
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

class PondsScreen extends StatefulWidget {
  final Map<String, dynamic> user;
  const PondsScreen({super.key, required this.user});
  @override
  State<PondsScreen> createState() => _PondsScreenState();
}

class _PondsScreenState extends State<PondsScreen> {
  List<Map<String, dynamic>> ponds = [];
  bool _loading = true;
  final peces = [
    'Tilapia Roja',
    'Tilapia Negra',
    'Cachama',
    'Bocachico',
    'Mojarra'
  ];
  // BleController vive aquí y se comparte con todos los dashboards
  final BleController _ble = BleController();

  @override
  void initState() {
    super.initState();
    load();
    WidgetsBinding.instance
        .addPostFrameCallback((_) => _ble.requestPermissions());
  }

  @override
  void dispose() {
    _ble.dispose();
    super.dispose();
  }

  Future<void> load() async {
    if (mounted) setState(() => _loading = true);
    try {
      final loaded =
          await SupabaseRepository.getPonds(widget.user['id'] as String);
      if (mounted) setState(() => ponds = loaded);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('No se pudieron cargar los estanques: $error'),
            backgroundColor: Colors.redAccent,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _confirmLogout() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Cerrar sesion'),
        content: const Text('Tus datos quedarán guardados en la nube.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancelar')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: kTeal),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Cerrar sesion'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await Supabase.instance.client.auth.signOut();
      if (!mounted) return;
      Navigator.pushAndRemoveUntil(
        context,
        MaterialPageRoute(builder: (_) => const LoginScreen()),
        (route) => false,
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('No se pudo cerrar sesión: $error')),
      );
    }
  }

  Future<void> _confirmDeletePond(Map<String, dynamic> pond) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Eliminar estanque'),
        content: Text(
          '¿Eliminar "${pond['nombre']}"? También se borrarán todas sus '
          'mediciones. Esta acción no se puede deshacer.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancelar'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(foregroundColor: Colors.redAccent),
            child: const Text('Eliminar'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    try {
      final deleted = await SupabaseRepository.deletePondAndMeasurements(
        pond['id'] as String,
        widget.user['id'] as String,
      );
      if (!mounted) return;
      if (deleted == 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
              content: Text('No se encontró el estanque para eliminar')),
        );
        await load();
        return;
      }

      setState(() {
        ponds = ponds.where((item) => item['id'] != pond['id']).toList();
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Estanque y mediciones eliminados'),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('No se pudo eliminar el estanque: $e')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _ble,
      builder: (context, _) => Scaffold(
        backgroundColor: kNavy,
        appBar: AppBar(
          title: Text('Finca: ${widget.user['finca']}',
              style: const TextStyle(fontSize: 14)),
          actions: [
            // Botón BLE global en la barra de estanques
            IconButton(
              tooltip:
                  _ble.estaConectado ? 'Desconectar BLE' : 'Conectar VERO ION',
              icon: (_ble.conectando || _ble.reconectando)
                  ? SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: _ble.reconectando ? Colors.orange : kTeal))
                  : Icon(
                      _ble.estaConectado
                          ? Icons.bluetooth_connected
                          : Icons.bluetooth_searching,
                      color: _ble.estaConectado ? kTeal : Colors.white70),
              onPressed: (_ble.conectando || _ble.reconectando)
                  ? null
                  : () => _ble.conectar(context),
            ),
            IconButton(
              tooltip: 'Cerrar sesion',
              icon: const Icon(Icons.logout),
              onPressed: _confirmLogout,
            ),
          ],
        ),
        floatingActionButton: FloatingActionButton.extended(
          backgroundColor: kTeal,
          foregroundColor: kWhite,
          tooltip: 'Crear estanque',
          onPressed: showAdd,
          icon: const Icon(Icons.add),
          label: const Text('Nuevo estanque'),
        ),
        body: _loading
            ? const Center(child: CircularProgressIndicator(color: kTeal))
            : ponds.isEmpty
                ? RefreshIndicator(
                    color: kTeal,
                    onRefresh: load,
                    child: ListView(
                      physics: const AlwaysScrollableScrollPhysics(),
                      children: const [
                        SizedBox(height: 160),
                        Icon(Icons.water_outlined, color: kTealLight, size: 64),
                        SizedBox(height: 12),
                        Text(
                          'Aun no tienes estanques',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                              color: kWhite,
                              fontSize: 16,
                              fontWeight: FontWeight.bold),
                        ),
                        SizedBox(height: 6),
                        Text(
                          'Crea tu primer estanque con el boton inferior',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: kTealLight),
                        ),
                      ],
                    ),
                  )
                // ── MEJORA 2: Tarjetas de estanque ricas por especie ──
                : RefreshIndicator(
                    color: kTeal,
                    onRefresh: load,
                    child: ListView.builder(
                      physics: const AlwaysScrollableScrollPhysics(),
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 96),
                      itemCount: ponds.length,
                      itemBuilder: (_, i) {
                        final pond = ponds[i];
                        final String pez = pond['pez'].toString();
                        final Color speciesColor = pez.contains('Bocachico')
                            ? const Color(0xFF1565C0)
                            : pez.contains('Cachama')
                                ? const Color(0xFF2E7D32)
                                : pez.contains('Tilapia')
                                    ? const Color(0xFF6A1B9A)
                                    : kNavy;
                        final IconData speciesIcon = pez.contains('Bocachico')
                            ? Icons.waves
                            : pez.contains('Cachama')
                                ? Icons.set_meal
                                : pez.contains('Tilapia')
                                    ? Icons.water
                                    : Icons.phishing;
                        return Container(
                          margin: const EdgeInsets.only(bottom: 12),
                          decoration: BoxDecoration(
                            color: kWhite,
                            borderRadius: BorderRadius.circular(20),
                            boxShadow: [
                              BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.08),
                                  blurRadius: 8,
                                  offset: const Offset(0, 3))
                            ],
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: () => Navigator.push(
                                    context,
                                    MaterialPageRoute(
                                      builder: (_) => VeroDashboard(
                                        pond: pond,
                                        user: widget.user,
                                        ble: _ble,
                                      ),
                                    ),
                                  ).then((_) => load()),
                                  child: Row(
                                    children: [
                                      Container(
                                        width: 64,
                                        height: 80,
                                        decoration: BoxDecoration(
                                          color: speciesColor,
                                          borderRadius: const BorderRadius.only(
                                              topLeft: Radius.circular(20),
                                              bottomLeft: Radius.circular(20)),
                                        ),
                                        child: Icon(speciesIcon,
                                            color: Colors.white, size: 30),
                                      ),
                                      const SizedBox(width: 16),
                                      Expanded(
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(
                                              vertical: 14),
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(pond['nombre'] as String,
                                                  style: const TextStyle(
                                                      fontWeight:
                                                          FontWeight.bold,
                                                      color: kNavy,
                                                      fontSize: 15)),
                                              const SizedBox(height: 4),
                                              Row(children: [
                                                Container(
                                                    padding: const EdgeInsets
                                                        .symmetric(
                                                        horizontal: 8,
                                                        vertical: 2),
                                                    decoration: BoxDecoration(
                                                        color: speciesColor
                                                            .withValues(
                                                                alpha: 0.12),
                                                        borderRadius:
                                                            BorderRadius
                                                                .circular(20)),
                                                    child: Text(pez,
                                                        style: TextStyle(
                                                            color: speciesColor,
                                                            fontSize: 10,
                                                            fontWeight:
                                                                FontWeight
                                                                    .bold))),
                                                const SizedBox(width: 8),
                                                Text(
                                                    '${pond['cantidad']} peces',
                                                    style: const TextStyle(
                                                        color: kNavyDark,
                                                        fontSize: 11)),
                                              ]),
                                            ],
                                          ),
                                        ),
                                      ),
                                      const Padding(
                                        padding: EdgeInsets.only(right: 8),
                                        child: Icon(
                                          Icons.chevron_right,
                                          color: kNavyDark,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              IconButton(
                                tooltip: 'Eliminar ${pond['nombre']}',
                                onPressed: () => _confirmDeletePond(pond),
                                icon: const Icon(
                                  Icons.delete_outline,
                                  color: Colors.redAccent,
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
        // Banner de estado BLE en la parte inferior
        bottomNavigationBar:
            _BleBanner(ble: _ble, onTap: () => _ble.conectar(context)),
      ),
    );
  }

  void showAdd() {
    String nombre = '';
    String pezSel = peces[3];
    String cant = '50';
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setDialogState) {
          return AlertDialog(
            backgroundColor: kWhite,
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: const Text('Nuevo Estanque',
                style: TextStyle(color: kNavy, fontWeight: FontWeight.bold)),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  onChanged: (v) => nombre = v,
                  style: const TextStyle(color: kNavy),
                  decoration: const InputDecoration(
                      labelText: 'Nombre estanque (Ej: Estanque 3)'),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  value: pezSel,
                  isExpanded: true,
                  dropdownColor: kWhite,
                  style: const TextStyle(
                      color: kNavy, fontWeight: FontWeight.bold),
                  decoration:
                      const InputDecoration(labelText: 'Especie de pez'),
                  items: peces
                      .map((e) => DropdownMenuItem(value: e, child: Text(e)))
                      .toList(),
                  onChanged: (v) {
                    setDialogState(() {
                      pezSel = v!;
                    });
                  },
                ),
                const SizedBox(height: 12),
                TextField(
                  onChanged: (v) => cant = v,
                  style: const TextStyle(color: kNavy),
                  decoration:
                      const InputDecoration(labelText: 'Cantidad de peces'),
                  keyboardType: TextInputType.number,
                ),
              ],
            ),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('Cancelar',
                      style: TextStyle(color: kNavyDark))),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                    backgroundColor: kTeal,
                    foregroundColor: kWhite,
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12))),
                onPressed: () async {
                  final cantidad = int.tryParse(cant.trim());
                  if (cantidad == null || cantidad <= 0) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content:
                            Text('Ingresa una cantidad valida mayor que cero'),
                        backgroundColor: Colors.redAccent,
                      ),
                    );
                    return;
                  }
                  try {
                    await SupabaseRepository.insertPond(
                      widget.user['id'] as String,
                      {
                        'nombre': nombre.trim().isEmpty
                            ? 'Estanque $pezSel'
                            : nombre.trim(),
                        'pez': pezSel,
                        'cantidad': cantidad,
                      },
                    );
                  } catch (error) {
                    if (!mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text('No se pudo crear el estanque: $error'),
                        backgroundColor: Colors.redAccent,
                      ),
                    );
                    return;
                  }
                  if (!mounted) return;
                  Navigator.pop(ctx);
                  await load();
                },
                child: const Text('Crear'),
              ),
            ],
          );
        },
      ),
    );
  }
}

class VeroDashboard extends StatefulWidget {
  final Map<String, dynamic> pond;
  final Map<String, dynamic> user;
  final BleController ble;
  const VeroDashboard(
      {super.key, required this.pond, required this.user, required this.ble});
  @override
  State<VeroDashboard> createState() => _VeroDashboardState();
}

class _VeroDashboardState extends State<VeroDashboard> {
  static const bool _showPhMeasurementCard = false;

  // ── Estado de medición (específico de este estanque) ──────────────────────
  StreamSubscription<String>? _dataSub;
  String valor = '--';
  String valorPH = '--';
  String valorEC = '--';
  String temp = '--';
  String modo = 'PH';
  List<Map<String, dynamic>> historial = [];
  bool verDebug = false;
  int taps = 0;
  bool _midiendo = false;

  // ── Debounce para guardar en DB ───────────────────────────────────────────
  Timer? _saveTimer;
  String? _pendingPh;
  String? _pendingEc;
  String? _pendingTemp;
  bool _saving = false;

  // ── Rangos saludables por especie ─────────────────────────────────────────
  static const Map<String, Map<String, List<double>>> _rangos = {
    'Bocachico': {
      'ph': [6.5, 8.5],
      'ec': [0.1, 1.0],
      'temp': [24.0, 30.0]
    },
    'Cachama': {
      'ph': [6.5, 8.0],
      'ec': [0.1, 1.5],
      'temp': [26.0, 32.0]
    },
    'Tilapia Roja': {
      'ph': [6.0, 9.0],
      'ec': [0.2, 2.0],
      'temp': [25.0, 32.0]
    },
    'Tilapia Negra': {
      'ph': [6.0, 9.0],
      'ec': [0.2, 2.0],
      'temp': [25.0, 32.0]
    },
    'Mojarra': {
      'ph': [6.5, 8.5],
      'ec': [0.1, 1.5],
      'temp': [24.0, 30.0]
    },
  };

  Color _rangoColor(String variable, String rawVal) {
    final double? val = double.tryParse(rawVal);
    if (val == null) return kNavyDark;
    final String pez = widget.pond['pez'].toString();
    final Map<String, List<double>> rango = _rangos.entries
        .firstWhere((e) => pez.contains(e.key.split(' ')[0]),
            orElse: () => _rangos.entries.first)
        .value;
    final List<double> r = rango[variable] ?? [0, 999];
    if (val < r[0] || val > r[1]) return Colors.red.shade400;
    final double margin = (r[1] - r[0]) * 0.12;
    if (val < r[0] + margin || val > r[1] - margin)
      return Colors.orange.shade400;
    return Colors.green.shade500;
  }

  String _rangoLabel(String variable, String rawVal) {
    final double? val = double.tryParse(rawVal);
    if (val == null) return '';
    final String pez = widget.pond['pez'].toString();
    final Map<String, List<double>> rango = _rangos.entries
        .firstWhere((e) => pez.contains(e.key.split(' ')[0]),
            orElse: () => _rangos.entries.first)
        .value;
    final List<double> r = rango[variable] ?? [0, 999];
    if (val < r[0] || val > r[1]) return '⚠ Fuera de rango';
    final double margin = (r[1] - r[0]) * 0.12;
    if (val < r[0] + margin || val > r[1] - margin) return '~ Límite';
    return '✓ Normal';
  }

  @override
  void initState() {
    super.initState();
    _loadHist();
    _dataSub = widget.ble.rawStream.listen(_procesarDato);
  }

  @override
  void dispose() {
    _saveTimer?.cancel();
    _dataSub?.cancel();
    super.dispose();
  }

  Future<void> _loadHist() async {
    try {
      final h = await SupabaseRepository.getMeds(
        widget.pond['id'] as String,
      );
      if (!mounted) return;
      setState(() => historial = h);
    } catch (error) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('No se pudo cargar el historial: $error')),
        );
      });
    }
  }

  void _procesarDato(String r) {
    if (!mounted) return;
    if (r.contains('Modo EC')) modo = 'EC';
    if (r.contains('Modo PH') || r == 'PH') modo = 'PH';

    if (RegExp(r'^[0-9]').hasMatch(r)) {
      final double? parsed = double.tryParse(r);
      if (modo == 'PH' && parsed != null && parsed >= 0 && parsed <= 14) {
        valor = r;
        valorPH = r;
        _pendingPh = r;
        _pendingEc = null;
        _scheduleSave();
      } else if (modo == 'EC' &&
          parsed != null &&
          parsed >= 1 &&
          parsed <= 15) {
        valor = r;
        valorEC = r;
        _pendingPh = null;
        _pendingEc = r;
        _scheduleSave();
      } else if (parsed != null && parsed < 50) {
        temp = r;
        _pendingTemp = r;
      }
    }
    if (mounted) setState(() {});
  }

  void _scheduleSave() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 1500), _flushSave);
  }

  Future<void> _flushSave() async {
    if (_saving || !mounted) return;
    final ph = _pendingPh;
    final ec = _pendingEc;
    if (ph == null && ec == null) return;
    _saving = true;
    _pendingPh = null;
    _pendingEc = null;
    try {
      final double? phV = ph != null ? double.tryParse(ph) : null;
      final double? ecV = ec != null ? double.tryParse(ec) : null;
      if (phV != null || ecV != null) {
        await SupabaseRepository.insertMed({
          'pondId': widget.pond['id'],
          'ph': phV,
          'ec': ecV,
          'temp': double.tryParse(_pendingTemp ?? temp),
          'modo': modo,
          'fecha': DateTime.now().toIso8601String(),
        });
        await _loadHist();
      }
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('No se pudo guardar la medición: $error')),
      );
    } finally {
      _saving = false;
    }
  }

  bool get _estaConectado => widget.ble.estaConectado;

  // ── Paso 0: verificar conexión y comenzar la medición EC ──────────────────
  void _mostrarSelectorMedicion() {
    if (!_estaConectado) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: const Color(0xFFE65100),
          behavior: SnackBarBehavior.floating,
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          duration: const Duration(seconds: 4),
          content: const Row(children: [
            Icon(Icons.bluetooth_searching, color: kWhite),
            SizedBox(width: 10),
            Expanded(
              child: Text(
                'Primero conecta el VERO ION tocando el botón Bluetooth en la esquina superior derecha (↗)',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12),
              ),
            ),
          ]),
        ),
      );
      return;
    }

    guiar(false);
  }

  // ── Paso 1 → instrucciones → Paso 2 → medir → Paso 3 → resultado ──────────
  void guiar(bool esPH) {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        backgroundColor: kWhite,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
        title: Row(children: [
          Icon(esPH ? Icons.water_drop : Icons.bolt,
              color: esPH ? kTeal : const Color(0xFF7B4FE0), size: 20),
          const SizedBox(width: 8),
          Expanded(
              child: Text(
            esPH
                ? 'Medir pH · ${widget.pond['nombre']}'
                : 'Medir EC · ${widget.pond['nombre']}',
            style: const TextStyle(
                color: kNavy, fontSize: 14, fontWeight: FontWeight.bold),
          )),
        ]),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Info del estanque
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                  color: kLight, borderRadius: BorderRadius.circular(12)),
              child: Text(
                '🐟 ${widget.pond['pez']} · ${widget.pond['cantidad']} peces',
                style: const TextStyle(
                    color: kNavy, fontWeight: FontWeight.bold, fontSize: 12),
              ),
            ),
            const SizedBox(height: 14),
            // Advertencia / recordatorio
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: Colors.amber.shade50,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Colors.amber.shade200),
              ),
              child:
                  Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Icon(Icons.info_outline,
                    color: Colors.amber.shade700, size: 16),
                const SizedBox(width: 8),
                Expanded(
                    child: Text(
                  esPH
                      ? 'Asegúrate de que la sonda de pH esté conectada al VERO ION antes de continuar.'
                      : 'Asegúrate de que la sonda de conductividad (EC) esté conectada al VERO ION antes de continuar.',
                  style: TextStyle(
                      color: Colors.amber.shade800, fontSize: 11, height: 1.4),
                )),
              ]),
            ),
            const SizedBox(height: 14),
            const Text('Pasos a seguir:',
                style: TextStyle(
                    color: kNavyDark,
                    fontWeight: FontWeight.bold,
                    fontSize: 12)),
            const SizedBox(height: 8),
            _step('1', 'Lava la sonda con agua destilada y sécala suavemente'),
            _step('2', 'Sumerge la sonda completamente en el estanque'),
            _step('3',
                'Espera entre 10 y 15 segundos a que la lectura se estabilice'),
            _step('4',
                'Presiona el botón "Iniciar medición" para obtener el valor'),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Volver', style: TextStyle(color: kNavyDark)),
          ),
          ElevatedButton.icon(
            style: ElevatedButton.styleFrom(
              backgroundColor: esPH ? kTeal : const Color(0xFF7B4FE0),
              foregroundColor: kWhite,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12)),
            ),
            icon: const Icon(Icons.play_arrow, size: 18),
            label: const Text('Iniciar medición'),
            onPressed: () async {
              Navigator.pop(ctx);
              await _ejecutarMedicion(esPH);
            },
          ),
        ],
      ),
    );
  }

  // ── Ejecución de medición + diálogo de resultado ──────────────────────────
  Future<void> _ejecutarMedicion(bool esPH) async {
    await HapticFeedback.lightImpact();
    setState(() {
      _midiendo = true;
      modo = esPH ? 'PH' : 'EC';
      valor = '--';
      if (esPH) {
        valorPH = '--';
      } else {
        valorEC = '--';
      }
    });

    if (esPH) {
      await widget.ble.enviar('SETPH');
    } else {
      await widget.ble.enviar('SETEC');
    }
    await Future.delayed(const Duration(seconds: 1));
    await widget.ble.enviar('V');
    await Future.delayed(const Duration(milliseconds: 600));
    await widget.ble.enviar('T');

    // Espera un poco para que llegue el dato
    await Future.delayed(const Duration(seconds: 2));

    if (mounted) setState(() => _midiendo = false);

    // ── Diálogo de resultado ────────────────────────────────────────────────
    if (!mounted) return;
    final String labelPrincipal = esPH ? 'pH' : 'EC (mS/cm)';
    final Color colorPrincipal = esPH ? kTeal : const Color(0xFF7B4FE0);
    final IconData iconPrincipal = esPH ? Icons.water_drop : Icons.bolt;
    final Color estadoColor = _rangoColor(esPH ? 'ph' : 'ec', valor);
    final String estadoLabel = _rangoLabel(esPH ? 'ph' : 'ec', valor);

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: kNavyCard,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        title: Row(children: [
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
                color: colorPrincipal.withValues(alpha: 0.2),
                shape: BoxShape.circle),
            child: Icon(iconPrincipal, color: colorPrincipal, size: 20),
          ),
          const SizedBox(width: 10),
          Expanded(
              child: Text(
            'Resultado · ${widget.pond['nombre']}',
            style: const TextStyle(
                color: kWhite, fontSize: 14, fontWeight: FontWeight.bold),
          )),
        ]),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 4),
            // ── Valor principal (pH o EC) ───────────────────────────────
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 16),
              decoration: BoxDecoration(
                color: colorPrincipal.withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(18),
                border: Border.all(
                    color: colorPrincipal.withValues(alpha: 0.35), width: 1.5),
              ),
              child: Column(children: [
                Text(
                  valor == '--' ? '---' : valor,
                  style: TextStyle(
                      fontSize: 48,
                      fontWeight: FontWeight.w900,
                      color: colorPrincipal),
                ),
                Text(labelPrincipal,
                    style:
                        const TextStyle(color: Colors.white60, fontSize: 13)),
                if (estadoLabel.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                    decoration: BoxDecoration(
                      color: estadoColor.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(estadoLabel,
                        style: TextStyle(
                            color: estadoColor,
                            fontWeight: FontWeight.bold,
                            fontSize: 11)),
                  ),
                ],
              ]),
            ),
            const SizedBox(height: 12),
            // ── Temperatura ─────────────────────────────────────────────
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 16),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.05),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: Colors.white12),
              ),
              child:
                  Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                const Icon(Icons.thermostat, color: Colors.orange, size: 22),
                const SizedBox(width: 8),
                Text(
                  temp == '--' ? 'Temperatura: ---' : 'Temperatura: $temp °C',
                  style: const TextStyle(
                      color: Colors.white70,
                      fontSize: 14,
                      fontWeight: FontWeight.w600),
                ),
              ]),
            ),
            const SizedBox(height: 10),
            Text(
              '🐟 ${widget.pond['pez']} · ${widget.pond['cantidad']} peces',
              style: const TextStyle(color: Colors.white38, fontSize: 11),
            ),
            const SizedBox(height: 8),
            Text(
              esPH
                  ? 'Rango documentado del sensor: $kPhSensorRange pH'
                  : 'Rango documentado del sensor: $kEcSensorRange',
              style: const TextStyle(color: Colors.white38, fontSize: 10),
            ),
          ],
        ),
        actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        actions: [
          Row(children: [
            Expanded(
              child: OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                    foregroundColor: kTealLight,
                    side: const BorderSide(color: Colors.white24)),
                onPressed: () {
                  Navigator.pop(ctx);
                  _mostrarSelectorMedicion();
                },
                icon: const Icon(Icons.repeat, size: 16),
                label: const Text('Medir otro', style: TextStyle(fontSize: 12)),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                    backgroundColor: kTeal, foregroundColor: kWhite),
                onPressed: () => Navigator.pop(ctx),
                icon: const Icon(Icons.check, size: 16),
                label: const Text('Listo', style: TextStyle(fontSize: 12)),
              ),
            ),
          ]),
        ],
      ),
    );
  }

  Widget _step(String n, String txt) => Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Container(
              width: 20,
              height: 20,
              decoration:
                  const BoxDecoration(color: kTeal, shape: BoxShape.circle),
              child: Center(
                  child: Text(n,
                      style: const TextStyle(
                          color: kWhite,
                          fontSize: 10,
                          fontWeight: FontWeight.bold)))),
          const SizedBox(width: 8),
          Expanded(
              child: Text(txt,
                  style: const TextStyle(color: kNavyDark, fontSize: 12))),
        ]),
      );

  // ── MEJORA 1 + 4: Tarjetas con indicadores de rango y animación ──
  Widget _buildValueCards() {
    final Color phColor = _rangoColor('ph', valorPH);
    final Color ecColor = _rangoColor('ec', valorEC);
    final Color tmpColor = _rangoColor('temp', temp);
    final String phLabel = _rangoLabel('ph', valorPH);
    final String ecLabel = _rangoLabel('ec', valorEC);
    final String tmpLabel = _rangoLabel('temp', temp);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Row(
        children: [
          if (_showPhMeasurementCard) ...[
            Expanded(
                child: _valueCard(
              icon: Icons.water_drop,
              iconColor: kTeal,
              label: 'pH',
              rawValue: valorPH,
              rangoColor: phColor,
              rangoLabel: phLabel,
              fontSize: 22,
              isMidiendo: _midiendo && modo == 'PH',
            )),
            const SizedBox(width: 8),
          ],
          Expanded(
              child: _valueCard(
            icon: Icons.bolt,
            iconColor: const Color(0xFF7B4FE0),
            label: 'EC mS/cm',
            rawValue: valorEC,
            rangoColor: ecColor,
            rangoLabel: ecLabel,
            fontSize: 22,
            isMidiendo: _midiendo && modo == 'EC',
          )),
          const SizedBox(width: 8),
          Expanded(
              child: _valueCard(
            icon: Icons.thermostat,
            iconColor: Colors.orange,
            label: 'Temp °C',
            rawValue: temp,
            rangoColor: tmpColor,
            rangoLabel: tmpLabel,
            fontSize: 22,
            isMidiendo: false,
          )),
        ],
      ),
    );
  }

  Widget _valueCard(
      {required IconData icon,
      required Color iconColor,
      required String label,
      required String rawValue,
      required Color rangoColor,
      required String rangoLabel,
      required double fontSize,
      required bool isMidiendo}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
      decoration: BoxDecoration(
        color: kWhite,
        borderRadius: BorderRadius.circular(20),
        boxShadow: [
          BoxShadow(
              color: Colors.black.withValues(alpha: 0.07),
              blurRadius: 10,
              offset: const Offset(0, 3))
        ],
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.center, children: [
        Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          Container(
              padding: const EdgeInsets.all(6),
              decoration: BoxDecoration(
                  color: kTealLight, borderRadius: BorderRadius.circular(20)),
              child: Icon(icon, color: iconColor, size: 16)),
        ]),
        const SizedBox(height: 6),
        if (isMidiendo)
          const Column(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                SizedBox(height: 2),
                SizedBox(
                    height: 4,
                    child: LinearProgressIndicator(
                        backgroundColor: kLight,
                        valueColor: AlwaysStoppedAnimation<Color>(kTeal))),
                SizedBox(height: 8),
                Text('Midiendo...',
                    style: TextStyle(
                        fontSize: 14,
                        color: kNavyDark,
                        fontStyle: FontStyle.italic)),
              ])
        else
          Text(rawValue,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  fontSize: fontSize,
                  fontWeight: FontWeight.w900,
                  color:
                      double.tryParse(rawValue) != null ? rangoColor : kNavy)),
        const SizedBox(height: 4),
        Text(label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: const TextStyle(color: kNavyDark, fontSize: 10)),
        if (rangoLabel.isNotEmpty) ...[
          const SizedBox(height: 3),
          Text(rangoLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                  color: rangoColor, fontSize: 8, fontWeight: FontWeight.bold)),
        ],
      ]),
    );
  }

  String _fmtFull(String iso) {
    try {
      final dt = DateTime.parse(iso).toLocal();
      return '${dt.day.toString().padLeft(2, '0')}/${dt.month.toString().padLeft(2, '0')}/${dt.year} '
          '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}:${dt.second.toString().padLeft(2, '0')}';
    } catch (_) {
      return iso;
    }
  }

  Widget _buildChart() {
    final ecHistory = historial.where((m) => m['ec'] != null).toList();
    if (ecHistory.length < 2) {
      return Container(
        height: 80,
        alignment: Alignment.center,
        child: const Text(
            'Se necesitan al menos 2 mediciones de EC para mostrar el gráfico',
            style: TextStyle(color: kTealLight, fontSize: 10)),
      );
    }
    final rev = ecHistory.reversed.toList();
    final List<FlSpot> ecSpots = [];
    final List<String> fechas = [];

    for (int i = 0; i < rev.length; i++) {
      final String fecha = rev[i]['fecha']?.toString() ?? '';
      fechas.add(fecha);
      ecSpots.add(FlSpot(i.toDouble(), (rev[i]['ec'] as num).toDouble()));
    }

    final double minY =
        ecSpots.map((s) => s.y).reduce((a, b) => a < b ? a : b) * 0.95;
    final double maxY =
        ecSpots.map((s) => s.y).reduce((a, b) => a > b ? a : b) * 1.05;

    return Container(
      margin: const EdgeInsets.all(12),
      padding: const EdgeInsets.fromLTRB(12, 16, 16, 8),
      decoration:
          BoxDecoration(color: kWhite, borderRadius: BorderRadius.circular(20)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // ── Encabezado ──────────────────────────────────────────────────
          Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
            const Text('Historial de mediciones',
                style: TextStyle(
                    color: kNavy, fontWeight: FontWeight.bold, fontSize: 13)),
            Text('${ecHistory.length} registros EC',
                style: const TextStyle(color: kNavyDark, fontSize: 10)),
          ]),
          const SizedBox(height: 12),
          // ── Gráfico ─────────────────────────────────────────────────────
          SizedBox(
            height: 160,
            child: LineChart(
              LineChartData(
                minY: minY,
                maxY: maxY,
                clipData: const FlClipData.all(),
                gridData: FlGridData(
                  show: true,
                  drawVerticalLine: false,
                  horizontalInterval: (maxY - minY) / 4,
                  getDrawingHorizontalLine: (_) =>
                      const FlLine(color: Color(0xFFEEEEEE), strokeWidth: 1),
                ),
                borderData: FlBorderData(show: false),
                // ── Eje X: hora:min de cada punto ──────────────────────
                titlesData: FlTitlesData(
                  leftTitles: AxisTitles(
                    sideTitles: SideTitles(
                      showTitles: true,
                      reservedSize: 34,
                      getTitlesWidget: (val, meta) => Text(
                        val.toStringAsFixed(2),
                        style: const TextStyle(color: kNavyDark, fontSize: 9),
                      ),
                    ),
                  ),
                  bottomTitles: AxisTitles(
                    sideTitles: SideTitles(
                      showTitles: true,
                      reservedSize: 28,
                      interval:
                          rev.length <= 6 ? 1 : (rev.length / 4).ceilToDouble(),
                      getTitlesWidget: (val, meta) {
                        final idx = val.toInt();
                        if (idx < 0 || idx >= fechas.length)
                          return const SizedBox.shrink();
                        try {
                          final dt = DateTime.parse(fechas[idx]).toLocal();
                          return Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}',
                              style: const TextStyle(
                                  color: kNavyDark, fontSize: 8),
                            ),
                          );
                        } catch (_) {
                          return const SizedBox.shrink();
                        }
                      },
                    ),
                  ),
                  topTitles: const AxisTitles(
                      sideTitles: SideTitles(showTitles: false)),
                  rightTitles: const AxisTitles(
                      sideTitles: SideTitles(showTitles: false)),
                ),
                // ── Tooltip al tocar un punto ──────────────────────────
                lineTouchData: LineTouchData(
                  touchTooltipData: LineTouchTooltipData(
                    getTooltipColor: (_) => kNavyDark,
                    tooltipBorderRadius: BorderRadius.circular(10),
                    getTooltipItems: (spots) => spots.map((s) {
                      final idx = s.x.toInt();
                      final fechaStr = (idx >= 0 && idx < fechas.length)
                          ? _fmtFull(fechas[idx])
                          : '';
                      return LineTooltipItem(
                        'EC (mS/cm): ${s.y.toStringAsFixed(3)}\n$fechaStr',
                        const TextStyle(
                            color: kTeal,
                            fontWeight: FontWeight.bold,
                            fontSize: 11),
                      );
                    }).toList(),
                  ),
                ),
                lineBarsData: [
                  LineChartBarData(
                    spots: ecSpots,
                    isCurved: true,
                    color: kNavy,
                    barWidth: 3,
                    dotData: FlDotData(
                      show: true,
                      getDotPainter: (s, _, __, ___) => FlDotCirclePainter(
                        radius: 4,
                        color: kNavy,
                        strokeWidth: 2,
                        strokeColor: kWhite,
                      ),
                    ),
                    belowBarData: BarAreaData(
                        show: true, color: kNavy.withValues(alpha: 0.08)),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 6),
          const Text('Toca un punto para ver fecha y hora exacta',
              style: TextStyle(
                  color: Colors.black38,
                  fontSize: 9,
                  fontStyle: FontStyle.italic)),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.ble,
      builder: (context, _) {
        final bool reconectando = widget.ble.reconectando;
        final bool conectando = widget.ble.conectando;
        final bool estaConectado = widget.ble.estaConectado;

        return Scaffold(
          backgroundColor: kNavy,
          appBar: AppBar(
            backgroundColor: kNavy,
            title: GestureDetector(
              onTap: () {
                taps++;
                if (taps >= 3) {
                  setState(() => verDebug = !verDebug);
                  taps = 0;
                }
              },
              child: Row(children: [
                const Text('VERO ION',
                    style: TextStyle(
                        letterSpacing: 3,
                        fontSize: 14,
                        fontWeight: FontWeight.w900,
                        color: kWhite)),
                const SizedBox(width: 8),
                if (reconectando || conectando)
                  const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: kTeal))
                else
                  Flexible(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                          border: Border.all(
                              color: reconectando ? Colors.orange : kTeal),
                          borderRadius: BorderRadius.circular(20)),
                      child: Text(
                        widget.ble.estado,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 8,
                            color: reconectando
                                ? Colors.orange.shade200
                                : kTealLight),
                      ),
                    ),
                  ),
              ]),
            ),
            actions: [
              IconButton(
                  icon: const Icon(Icons.tune, color: kWhite),
                  tooltip: 'Estadísticas y opciones',
                  onPressed: () => _showOptionsPanel()),
              IconButton(
                tooltip: reconectando
                    ? 'Reconectando automáticamente...'
                    : estaConectado
                        ? 'Desconectar'
                        : 'Buscar dispositivos BLE',
                icon: (conectando || reconectando)
                    ? SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: reconectando ? Colors.orange : kTeal))
                    : Icon(
                        estaConectado
                            ? Icons.bluetooth_connected
                            : Icons.bluetooth_searching,
                        color: estaConectado ? kTeal : kWhite,
                      ),
                onPressed: (conectando || reconectando)
                    ? null
                    : () => widget.ble.conectar(context),
              ),
            ],
          ),
          body: Column(
            children: [
              if (verDebug)
                Container(
                  height: 70,
                  color: kNavyDark,
                  width: double.infinity,
                  padding: const EdgeInsets.all(6),
                  child: ListView(
                      children: widget.ble.log.reversed
                          .map((e) => Text(e,
                              style: TextStyle(
                                  fontSize: 8,
                                  fontFamily: 'monospace',
                                  color: e.startsWith("->") ? kWhite : kTeal)))
                          .toList()),
                ),
              Expanded(
                child: SingleChildScrollView(
                  child: Column(
                    children: [
                      const SizedBox(height: 8),
                      _buildValueCards(),
                      const SizedBox(height: 12),
                      Center(
                        child: ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: kTeal,
                            foregroundColor: kWhite,
                            padding: const EdgeInsets.symmetric(
                                horizontal: 36, vertical: 14),
                            shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(20)),
                            elevation: 4,
                          ),
                          onPressed:
                              _midiendo ? null : _mostrarSelectorMedicion,
                          icon: _midiendo
                              ? const SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(
                                      strokeWidth: 2, color: kWhite))
                              : const Icon(Icons.biotech, size: 22),
                          label: Text(
                            _midiendo ? 'Midiendo...' : 'Medir',
                            style: const TextStyle(
                                fontWeight: FontWeight.bold, fontSize: 16),
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),
                      _buildChart(),
                      ...historial
                          .where((m) => m['ec'] != null)
                          .take(15)
                          .map((m) {
                        final String fecha = m['fecha']?.toString() ?? '';
                        String fechaFmt = fecha;
                        String horaFmt = '';
                        try {
                          final dt = DateTime.parse(fecha).toLocal();
                          fechaFmt =
                              '${dt.day.toString().padLeft(2, '0')}/${dt.month.toString().padLeft(2, '0')}/${dt.year}';
                          horaFmt =
                              '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}:${dt.second.toString().padLeft(2, '0')}';
                        } catch (_) {}
                        return Container(
                          margin: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 3),
                          decoration: BoxDecoration(
                            color: kWhite,
                            borderRadius: BorderRadius.circular(14),
                            boxShadow: [
                              BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.04),
                                  blurRadius: 4,
                                  offset: const Offset(0, 2))
                            ],
                          ),
                          child: ListTile(
                            dense: true,
                            leading: Container(
                              width: 36,
                              height: 36,
                              decoration: BoxDecoration(
                                color: kLight,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: const Icon(Icons.bolt,
                                  color: kNavy, size: 18),
                            ),
                            title: Text(
                              'EC: ${m['ec']?.toStringAsFixed(3) ?? '--'}   '
                              'T: ${m['temp']?.toStringAsFixed(1) ?? '--'} °C',
                              style: const TextStyle(
                                  fontSize: 11,
                                  color: kNavy,
                                  fontWeight: FontWeight.bold),
                            ),
                            subtitle: Row(children: [
                              const Icon(Icons.calendar_today,
                                  size: 9, color: kNavyDark),
                              const SizedBox(width: 3),
                              Text(fechaFmt,
                                  style: const TextStyle(
                                      fontSize: 9, color: kNavyDark)),
                              const SizedBox(width: 8),
                              const Icon(Icons.access_time,
                                  size: 9, color: kNavyDark),
                              const SizedBox(width: 3),
                              Text(horaFmt,
                                  style: const TextStyle(
                                      fontSize: 9,
                                      color: kNavyDark,
                                      fontWeight: FontWeight.w600)),
                            ]),
                          ),
                        );
                      }),
                      const SizedBox(height: 16),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  void _showOptionsPanel({int tabIndex = 0}) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => _OptionsPanel(
        initialTabIndex: tabIndex,
        pond: widget.pond,
        user: widget.user,
        historial: historial.where((m) => m['ec'] != null).toList(),
        estaConectado: _estaConectado,
        onCalibEC: () {
          Navigator.pop(ctx);
          Navigator.push(
              context,
              MaterialPageRoute(
                  builder: (_) => CalibrationWizardScreen(
                      type: 'EC',
                      pondName: widget.pond['nombre'] as String,
                      dataStream: widget.ble.rawStream,
                      onSend: widget.ble.enviar)));
        },
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// OPTIONS PANEL  (Estadísticas · Calibración · Exportar)
// ─────────────────────────────────────────────────────────────────────────────
class _OptionsPanel extends StatelessWidget {
  final Map<String, dynamic> pond;
  final Map<String, dynamic> user;
  final List<Map<String, dynamic>> historial;
  final bool estaConectado;
  final VoidCallback onCalibEC;
  final int initialTabIndex;

  const _OptionsPanel({
    required this.pond,
    required this.user,
    required this.historial,
    required this.estaConectado,
    required this.onCalibEC,
    this.initialTabIndex = 0,
  });

  // Calcula min/max/avg ignorando nulls
  Map<String, double?> _stats(String key) {
    final vals = historial
        .where((m) => m[key] != null)
        .map((m) => (m[key] as num).toDouble())
        .toList();
    if (vals.isEmpty) return {'min': null, 'max': null, 'avg': null};
    vals.sort();
    final avg = vals.reduce((a, b) => a + b) / vals.length;
    return {'min': vals.first, 'max': vals.last, 'avg': avg};
  }

  static const Map<String, Map<String, List<double>>> _rangos = {
    'Bocachico': {
      'ph': [6.5, 8.5],
      'ec': [0.1, 1.0],
      'temp': [24.0, 30.0]
    },
    'Cachama': {
      'ph': [6.5, 8.0],
      'ec': [0.1, 1.5],
      'temp': [26.0, 32.0]
    },
    'Tilapia Roja': {
      'ph': [6.0, 9.0],
      'ec': [0.2, 2.0],
      'temp': [25.0, 32.0]
    },
    'Tilapia Negra': {
      'ph': [6.0, 9.0],
      'ec': [0.2, 2.0],
      'temp': [25.0, 32.0]
    },
    'Mojarra': {
      'ph': [6.5, 8.5],
      'ec': [0.1, 1.5],
      'temp': [24.0, 30.0]
    },
  };

  Color _avgColor(String variable, double? avg) {
    if (avg == null) return Colors.white38;
    final pez = pond['pez'].toString();
    final rango = _rangos.entries
        .firstWhere((e) => pez.contains(e.key.split(' ')[0]),
            orElse: () => _rangos.entries.first)
        .value;
    final r = rango[variable] ?? [0.0, 999.0];
    if (avg < r[0] || avg > r[1]) return Colors.red.shade400;
    final margin = (r[1] - r[0]) * 0.12;
    if (avg < r[0] + margin || avg > r[1] - margin)
      return Colors.orange.shade400;
    return Colors.green.shade400;
  }

  String _genReporte() {
    final ec = _stats('ec');
    final tmp = _stats('temp');
    final now = DateTime.now();
    final fecha =
        '${now.day}/${now.month}/${now.year} ${now.hour}:${now.minute.toString().padLeft(2, '0')}';
    return '''
📊 INFORME VERO ION — UNAD ECBTI
═══════════════════════════════════
📅 Fecha: $fecha
🐟 Estanque: ${pond['nombre']}
   Especie:  ${pond['pez']} (${pond['cantidad']} peces)
   Registros: ${historial.length} mediciones
═══════════════════════════════════
  Conductividad EC (mS/cm)
    • Mínimo : ${ec['min']?.toStringAsFixed(3) ?? '--'}
    • Máximo : ${ec['max']?.toStringAsFixed(3) ?? '--'}
    • Promedio: ${ec['avg']?.toStringAsFixed(3) ?? '--'}

  Temperatura (°C)
    • Mínimo : ${tmp['min']?.toStringAsFixed(1) ?? '--'}
    • Máximo : ${tmp['max']?.toStringAsFixed(1) ?? '--'}
    • Promedio: ${tmp['avg']?.toStringAsFixed(1) ?? '--'}
═══════════════════════════════════
Generado por VERO ION · UNAD
''';
  }

  Widget _statCard(BuildContext ctx, String title, IconData icon,
      Map<String, double?> s, String variable) {
    final color = _avgColor(variable, s['avg']);
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
          color: kNavyCard, borderRadius: BorderRadius.circular(16)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Icon(icon, color: kTeal, size: 16),
          const SizedBox(width: 8),
          Text(title,
              style: const TextStyle(
                  color: kWhite, fontWeight: FontWeight.bold, fontSize: 13)),
          const Spacer(),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
                color: color.withValues(alpha: 0.18),
                borderRadius: BorderRadius.circular(8)),
            child: Text(
              s['avg'] != null
                  ? 'Prom: ${s['avg']!.toStringAsFixed(2)}'
                  : 'Sin datos',
              style: TextStyle(
                  color: color, fontSize: 10, fontWeight: FontWeight.bold),
            ),
          ),
        ]),
        const SizedBox(height: 12),
        Row(children: [
          _mini('MÍN', s['min'], Colors.blue.shade300),
          const SizedBox(width: 10),
          _mini('MÁX', s['max'], Colors.orange.shade300),
          const SizedBox(width: 10),
          _mini('PROM', s['avg'], color),
        ]),
      ]),
    );
  }

  Widget _mini(String label, double? val, Color c) => Expanded(
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 8),
          decoration: BoxDecoration(
              color: c.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: c.withValues(alpha: 0.3))),
          child: Column(children: [
            Text(val != null ? val.toStringAsFixed(2) : '--',
                style: TextStyle(
                    color: c, fontWeight: FontWeight.w800, fontSize: 16)),
            Text(label,
                style: const TextStyle(
                    color: Colors.white38, fontSize: 9, letterSpacing: 0.5)),
          ]),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final ec = _stats('ec');
    final tmp = _stats('temp');

    return DefaultTabController(
      length: 3,
      initialIndex: initialTabIndex,
      child: DraggableScrollableSheet(
        initialChildSize: 0.80,
        minChildSize: 0.5,
        maxChildSize: 0.95,
        builder: (_, controller) => Container(
          decoration: const BoxDecoration(
            color: kNavyDark,
            borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
          ),
          child: Column(
            children: [
              // Handle
              const SizedBox(height: 12),
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                      color: kTeal.withValues(alpha: 0.5),
                      borderRadius: BorderRadius.circular(2)),
                ),
              ),
              const SizedBox(height: 12),

              // ── TabBar Superior ───────────────────────────────────────────────
              Container(
                margin: const EdgeInsets.symmetric(horizontal: 16),
                decoration: BoxDecoration(
                  color: kNavyCard,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: TabBar(
                  indicator: BoxDecoration(
                    color: kTeal,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  indicatorSize: TabBarIndicatorSize.tab,
                  labelColor: kWhite,
                  unselectedLabelColor: Colors.white54,
                  labelStyle: const TextStyle(
                      fontWeight: FontWeight.bold, fontSize: 12),
                  unselectedLabelStyle: const TextStyle(
                      fontWeight: FontWeight.normal, fontSize: 12),
                  padding: const EdgeInsets.all(4),
                  tabs: const [
                    Tab(
                        icon: Icon(Icons.bar_chart_rounded, size: 18),
                        text: 'Estadísticas'),
                    Tab(
                        icon: Icon(Icons.science_outlined, size: 18),
                        text: 'Calibración'),
                    Tab(
                        icon: Icon(Icons.cloud_sync_outlined, size: 18),
                        text: 'Respaldo'),
                  ],
                ),
              ),
              const SizedBox(height: 12),

              // ── TabBarView ───────────────────────────────────────────────────
              Expanded(
                child: TabBarView(
                  children: [
                    // ── TAB 1: ESTADÍSTICAS ────────────────────────────────────
                    ListView(
                      controller: controller,
                      padding: const EdgeInsets.fromLTRB(20, 0, 20, 32),
                      children: [
                        const SizedBox(height: 8),
                        Row(children: [
                          Container(
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                                color: kTeal.withValues(alpha: 0.15),
                                borderRadius: BorderRadius.circular(14)),
                            child: const Icon(Icons.bar_chart_rounded,
                                color: kTeal, size: 22),
                          ),
                          const SizedBox(width: 14),
                          Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text('Resumen del Estanque',
                                    style: TextStyle(
                                        color: kWhite,
                                        fontWeight: FontWeight.w800,
                                        fontSize: 16)),
                                Text(
                                    '${pond['nombre']} · ${historial.length} registros',
                                    style: const TextStyle(
                                        color: kTealLight, fontSize: 11)),
                              ]),
                        ]),
                        const SizedBox(height: 16),
                        _statCard(context, 'Conductividad EC (mS/cm)',
                            Icons.bolt, ec, 'ec'),
                        _statCard(context, 'Temperatura (°C)', Icons.thermostat,
                            tmp, 'temp'),
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: kTeal.withValues(alpha: 0.08),
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(
                                color: kTeal.withValues(alpha: 0.25)),
                          ),
                          child: Row(children: [
                            const Icon(Icons.info_outline,
                                color: kTeal, size: 16),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'Rangos óptimos configurados para ${pond['pez']}',
                                style: const TextStyle(
                                    color: kTealLight,
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold),
                              ),
                            ),
                          ]),
                        ),
                      ],
                    ),

                    // ── TAB 2: CALIBRACIÓN ─────────────────────────────────────
                    ListView(
                      controller: controller,
                      padding: const EdgeInsets.fromLTRB(20, 0, 20, 32),
                      children: [
                        const SizedBox(height: 8),
                        Row(children: [
                          Container(
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                                color: kTeal.withValues(alpha: 0.15),
                                borderRadius: BorderRadius.circular(14)),
                            child: const Icon(Icons.science,
                                color: kTeal, size: 22),
                          ),
                          const SizedBox(width: 14),
                          const Expanded(
                            child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text('Calibración de Sondas',
                                      style: TextStyle(
                                          color: kWhite,
                                          fontWeight: FontWeight.w800,
                                          fontSize: 16)),
                                  Text('Ajuste de precisión VERO ION',
                                      style: TextStyle(
                                          color: kTealLight, fontSize: 11)),
                                ]),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 4),
                            decoration: BoxDecoration(
                              color: estaConectado
                                  ? kTeal.withValues(alpha: 0.2)
                                  : Colors.orange.withValues(alpha: 0.2),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                  color: estaConectado ? kTeal : Colors.orange),
                            ),
                            child:
                                Row(mainAxisSize: MainAxisSize.min, children: [
                              CircleAvatar(
                                  radius: 4,
                                  backgroundColor:
                                      estaConectado ? kTeal : Colors.orange),
                              const SizedBox(width: 6),
                              Text(
                                estaConectado ? 'Conectado' : 'Sin BLE',
                                style: TextStyle(
                                    color:
                                        estaConectado ? kTeal : Colors.orange,
                                    fontSize: 10,
                                    fontWeight: FontWeight.bold),
                              ),
                            ]),
                          ),
                        ]),
                        const SizedBox(height: 14),
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: kNavyCard,
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(color: Colors.white12),
                          ),
                          child: const Row(children: [
                            Icon(Icons.lightbulb_outline,
                                color: Colors.amber, size: 18),
                            SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                'Para garantizar mediciones óptimas en el cultivo, calibra tu sonda de EC usando una solución estándar.',
                                style: TextStyle(
                                    color: Colors.white70,
                                    fontSize: 11,
                                    height: 1.4),
                              ),
                            ),
                          ]),
                        ),
                        const SizedBox(height: 16),

                        // ── Card Calibrar EC ──────────────────────────────────
                        Container(
                          padding: const EdgeInsets.all(16),
                          decoration: BoxDecoration(
                            color: kNavyCard,
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(
                                color: const Color(0xFF7B4FE0)
                                    .withValues(alpha: 0.4),
                                width: 1.5),
                          ),
                          child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(children: [
                                  Container(
                                    padding: const EdgeInsets.all(10),
                                    decoration: BoxDecoration(
                                        color: const Color(0xFF7B4FE0)
                                            .withValues(alpha: 0.2),
                                        shape: BoxShape.circle),
                                    child: const Icon(Icons.bolt,
                                        color: Color(0xFF7B4FE0), size: 22),
                                  ),
                                  const SizedBox(width: 12),
                                  const Expanded(
                                    child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text('Sonda de Conductividad (EC)',
                                              style: TextStyle(
                                                  color: kWhite,
                                                  fontWeight: FontWeight.bold,
                                                  fontSize: 15)),
                                          Text('Solución patrón 1413 µS/cm',
                                              style: TextStyle(
                                                  color: Colors.white54,
                                                  fontSize: 11)),
                                        ]),
                                  ),
                                ]),
                                const SizedBox(height: 14),
                                SizedBox(
                                  width: double.infinity,
                                  child: ElevatedButton.icon(
                                    style: ElevatedButton.styleFrom(
                                      backgroundColor: estaConectado
                                          ? const Color(0xFF7B4FE0)
                                          : Colors.white10,
                                      foregroundColor: estaConectado
                                          ? kWhite
                                          : Colors.white38,
                                      padding: const EdgeInsets.symmetric(
                                          vertical: 14),
                                      shape: RoundedRectangleBorder(
                                          borderRadius:
                                              BorderRadius.circular(14)),
                                    ),
                                    icon: const Icon(Icons.play_arrow_rounded,
                                        size: 20),
                                    label: const Text(
                                        'Iniciar Calibración de EC',
                                        style: TextStyle(
                                            fontWeight: FontWeight.bold,
                                            fontSize: 13)),
                                    onPressed: estaConectado ? onCalibEC : null,
                                  ),
                                ),
                              ]),
                        ),
                      ],
                    ),

                    // ── TAB 3: EXPORTAR Y RESPALDO ─────────────────────────────
                    ListView(
                      controller: controller,
                      padding: const EdgeInsets.fromLTRB(20, 0, 20, 32),
                      children: [
                        const SizedBox(height: 8),
                        Row(children: [
                          Container(
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                                color: kTeal.withValues(alpha: 0.15),
                                borderRadius: BorderRadius.circular(14)),
                            child: const Icon(Icons.share_outlined,
                                color: kTeal, size: 22),
                          ),
                          const SizedBox(width: 14),
                          const Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text('Reportes y Respaldo',
                                    style: TextStyle(
                                        color: kWhite,
                                        fontWeight: FontWeight.w800,
                                        fontSize: 16)),
                                Text('Compartir informes y sincronizar datos',
                                    style: TextStyle(
                                        color: kTealLight, fontSize: 11)),
                              ]),
                        ]),
                        const SizedBox(height: 16),

                        // Compartir Informe
                        SizedBox(
                          width: double.infinity,
                          child: ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFF25D366),
                              foregroundColor: kWhite,
                              padding: const EdgeInsets.symmetric(vertical: 15),
                              shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(14)),
                            ),
                            icon: const Icon(Icons.share),
                            label: const Text('Compartir informe por WhatsApp',
                                style: TextStyle(
                                    fontWeight: FontWeight.bold, fontSize: 14)),
                            onPressed: historial.isEmpty
                                ? null
                                : () async {
                                    final reporte = _genReporte();
                                    await Clipboard.setData(
                                        ClipboardData(text: reporte));
                                    if (context.mounted) {
                                      ScaffoldMessenger.of(context)
                                          .showSnackBar(
                                        SnackBar(
                                          backgroundColor:
                                              const Color(0xFF25D366),
                                          behavior: SnackBarBehavior.floating,
                                          shape: RoundedRectangleBorder(
                                              borderRadius:
                                                  BorderRadius.circular(12)),
                                          duration: const Duration(seconds: 4),
                                          content: const Row(children: [
                                            Icon(Icons.check_circle,
                                                color: kWhite),
                                            SizedBox(width: 10),
                                            Expanded(
                                                child: Text(
                                                    '¡Informe copiado al portapapeles! Pégalo en WhatsApp o email.',
                                                    style: TextStyle(
                                                        fontWeight:
                                                            FontWeight.bold,
                                                        fontSize: 12))),
                                          ]),
                                        ),
                                      );
                                    }
                                  },
                          ),
                        ),
                        const SizedBox(height: 6),
                        const Text(
                            'Genera un reporte resumido formateado para enviar a tu equipo técnico',
                            textAlign: TextAlign.center,
                            style:
                                TextStyle(color: Colors.white38, fontSize: 10)),

                        const SizedBox(height: 20),
                        const Divider(color: Colors.white10),
                        const SizedBox(height: 14),

                        // Respaldo JSON
                        const Row(children: [
                          Icon(Icons.cloud_sync_outlined,
                              color: kTealLight, size: 16),
                          SizedBox(width: 8),
                          Text('Copia de Seguridad (Backup)',
                              style: TextStyle(
                                  color: kTealLight,
                                  fontSize: 12,
                                  fontWeight: FontWeight.bold)),
                        ]),
                        const SizedBox(height: 8),
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: kNavyCard,
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(color: Colors.white10),
                          ),
                          child: const Text(
                            'Exporta todos los estanques e historial de mediciones a un archivo JSON seguro para respaldar en Google Drive o importar en otro dispositivo.',
                            style: TextStyle(
                                color: Colors.white70,
                                fontSize: 11,
                                height: 1.4),
                          ),
                        ),
                        const SizedBox(height: 14),
                        SizedBox(
                          width: double.infinity,
                          child: ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFF1A73E8),
                              foregroundColor: kWhite,
                              padding: const EdgeInsets.symmetric(vertical: 14),
                              shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(14)),
                            ),
                            icon: const Icon(Icons.backup_outlined),
                            label: const Text('Exportar Backup JSON',
                                style: TextStyle(
                                    fontWeight: FontWeight.bold, fontSize: 13)),
                            onPressed: () async {
                              try {
                                final userId = user['id'] as String;
                                final profile =
                                    await SupabaseRepository.getProfile(userId);
                                final data =
                                    await SupabaseRepository.exportAllData(
                                  userId,
                                  profile,
                                );
                                final filePath =
                                    await DBHelper.saveBackupFile(data);
                                if (context.mounted) {
                                  await Share.shareXFiles(
                                    [XFile(filePath)],
                                    subject: 'VERO ION – Backup de datos',
                                    text:
                                        'Respaldo VERO ION – ${data['exportedAt']}',
                                  );
                                }
                              } catch (e) {
                                if (context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(
                                        content: Text('Error al exportar: $e'),
                                        backgroundColor: Colors.red),
                                  );
                                }
                              }
                            },
                          ),
                        ),
                        const SizedBox(height: 10),
                        SizedBox(
                          width: double.infinity,
                          child: ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: kNavyCard,
                              foregroundColor: kTealLight,
                              side: const BorderSide(color: kTeal, width: 1.2),
                              padding: const EdgeInsets.symmetric(vertical: 14),
                              shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(14)),
                            ),
                            icon: const Icon(Icons.restore_outlined),
                            label: const Text('Importar Backup JSON',
                                style: TextStyle(
                                    fontWeight: FontWeight.bold, fontSize: 13)),
                            onPressed: () => _showImportDialog(context),
                          ),
                        ),
                      ],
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

  void _showImportDialog(BuildContext ctx) {
    final ctrl = TextEditingController();
    bool loading = false;
    showDialog(
      context: ctx,
      builder: (dCtx) => StatefulBuilder(
        builder: (context, setS) => AlertDialog(
          backgroundColor: kNavyDark,
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          title: const Row(children: [
            Icon(Icons.restore_outlined, color: kTeal, size: 20),
            SizedBox(width: 8),
            Text('Importar backup',
                style: TextStyle(
                    color: kWhite, fontSize: 15, fontWeight: FontWeight.bold)),
          ]),
          content: SizedBox(
            width: double.maxFinite,
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                    color: kTeal.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(10)),
                child: const Text(
                  '1. Abre tu backup .json en Google Drive o WhatsApp\n'
                  '2. Selecciónalo todo (longpress → Seleccionar todo)\n'
                  '3. Cópialo y pégalo aquí abajo',
                  style:
                      TextStyle(color: kTealLight, fontSize: 11, height: 1.5),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: ctrl,
                maxLines: 6,
                style: const TextStyle(
                    color: kWhite, fontSize: 11, fontFamily: 'monospace'),
                decoration: InputDecoration(
                  hintText: '{ "version": 2, "users": [...] }',
                  hintStyle:
                      const TextStyle(color: Colors.white24, fontSize: 10),
                  filled: true,
                  fillColor: kNavyCard,
                  border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide.none),
                  suffixIcon: IconButton(
                    icon: const Icon(Icons.content_paste, color: kTeal),
                    tooltip: 'Pegar desde portapapeles',
                    onPressed: () async {
                      final d = await Clipboard.getData(Clipboard.kTextPlain);
                      if (d?.text != null) setS(() => ctrl.text = d!.text!);
                    },
                  ),
                ),
              ),
            ]),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(dCtx),
                child: const Text('Cancelar',
                    style: TextStyle(color: Colors.white38))),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                  backgroundColor: kTeal,
                  foregroundColor: kWhite,
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12))),
              onPressed: loading
                  ? null
                  : () async {
                      if (ctrl.text.trim().isEmpty) return;
                      setS(() => loading = true);
                      try {
                        final jsonData = jsonDecode(ctrl.text.trim())
                            as Map<String, dynamic>;
                        if (!jsonData.containsKey('meds'))
                          throw Exception(
                              'Archivo no válido – falta clave "meds"');
                        final res = await SupabaseRepository.importData(
                          jsonData,
                          user['id'] as String,
                        );
                        if (ctx.mounted) {
                          Navigator.pop(dCtx);
                          ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(
                            backgroundColor: kTeal,
                            behavior: SnackBarBehavior.floating,
                            shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12)),
                            duration: const Duration(seconds: 5),
                            content: Row(children: [
                              const Icon(Icons.check_circle, color: kWhite),
                              const SizedBox(width: 10),
                              Expanded(
                                  child: Text(
                                '✅ Importado en tu cuenta: ${res.ponds} estanques · ${res.meds} mediciones',
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold, fontSize: 12),
                              )),
                            ]),
                          ));
                        }
                      } catch (e) {
                        setS(() => loading = false);
                        if (ctx.mounted) {
                          ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(
                              content: Text('Error: $e'),
                              backgroundColor: Colors.red));
                        }
                      }
                    },
              child: loading
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                          color: kWhite, strokeWidth: 2))
                  : const Text('Importar',
                      style: TextStyle(fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// BLE SCANNER BOTTOM SHEET
// Panel profesional para escanear y seleccionar dispositivos BLE
// ─────────────────────────────────────────────────────────────────────────────
class _BleScannerSheet extends StatefulWidget {
  final Future<void> Function(BluetoothDevice) onDeviceSelected;
  const _BleScannerSheet({required this.onDeviceSelected});
  @override
  State<_BleScannerSheet> createState() => _BleScannerSheetState();
}

class _BleScannerSheetState extends State<_BleScannerSheet> {
  final Map<String, ScanResult> _found = {}; // deviceId → última señal
  StreamSubscription<List<ScanResult>>? _scanSub;
  bool _scanning = false;
  String? _connecting; // id del dispositivo que se está conectando

  @override
  void initState() {
    super.initState();
    _startScan();
  }

  @override
  void dispose() {
    _scanSub?.cancel();
    FlutterBluePlus.stopScan();
    super.dispose();
  }

  Future<void> _startScan() async {
    setState(() {
      _found.clear();
      _scanning = true;
    });
    _scanSub = FlutterBluePlus.scanResults.listen((results) {
      if (!mounted) return;
      setState(() {
        for (final r in results) {
          _found[r.device.remoteId.str] = r;
        }
      });
    });
    await FlutterBluePlus.startScan(timeout: const Duration(seconds: 10));
    await Future.delayed(const Duration(seconds: 10));
    if (mounted) setState(() => _scanning = false);
  }

  // Barras de señal según RSSI
  Widget _rssiBar(int rssi) {
    // rssi típicamente: -40 (excelente) a -90 (débil)
    final int bars = rssi >= -55
        ? 4
        : rssi >= -67
            ? 3
            : rssi >= -80
                ? 2
                : 1;
    return Row(
      children: List.generate(
          4,
          (i) => Container(
                width: 4,
                height: 6.0 + i * 3.0,
                margin: const EdgeInsets.only(right: 2),
                decoration: BoxDecoration(
                  color: i < bars ? kTeal : kTeal.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(2),
                ),
              )),
    );
  }

  bool _esConocido(ScanResult r) {
    final name = r.device.platformName.isNotEmpty
        ? r.device.platformName
        : r.advertisementData.advName;
    return name.contains('UPA_QA') ||
        name.contains('VERO') ||
        name.contains('ESP32');
  }

  @override
  Widget build(BuildContext context) {
    final results = _found.values.toList()
      ..sort((a, b) => b.rssi.compareTo(a.rssi)); // más fuerte primero

    return DraggableScrollableSheet(
      initialChildSize: 0.65,
      minChildSize: 0.4,
      maxChildSize: 0.92,
      builder: (_, controller) => Container(
        decoration: const BoxDecoration(
          color: kNavyDark,
          borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
        ),
        child: Column(
          children: [
            // ── Handle ──────────────────────────────────────────────────
            const SizedBox(height: 12),
            Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                    color: kTeal.withValues(alpha: 0.5),
                    borderRadius: BorderRadius.circular(2))),
            const SizedBox(height: 16),

            // ── Header ──────────────────────────────────────────────────
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Row(
                children: [
                  Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                          color: kTeal.withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(14)),
                      child: const Icon(Icons.bluetooth_searching,
                          color: kTeal, size: 22)),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('Dispositivos BLE',
                            style: TextStyle(
                                color: kWhite,
                                fontWeight: FontWeight.w800,
                                fontSize: 17)),
                        Text(
                            _scanning
                                ? 'Escaneando...'
                                : '${results.length} dispositivos encontrados',
                            style: const TextStyle(
                                color: kTealLight, fontSize: 11)),
                      ],
                    ),
                  ),
                  // Botón re-escanear
                  GestureDetector(
                    onTap: _scanning ? null : _startScan,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 8),
                      decoration: BoxDecoration(
                        color: _scanning ? kNavyCard : kTeal,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: _scanning
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(
                                  strokeWidth: 2, color: kTeal))
                          : const Row(children: [
                              Icon(Icons.refresh, color: kWhite, size: 14),
                              SizedBox(width: 4),
                              Text('Nuevo scan',
                                  style: TextStyle(
                                      color: kWhite,
                                      fontSize: 11,
                                      fontWeight: FontWeight.bold)),
                            ]),
                    ),
                  ),
                ],
              ),
            ),

            // ── Barra de progreso del scan ───────────────────────────────
            if (_scanning)
              Padding(
                padding: const EdgeInsets.only(top: 12, left: 20, right: 20),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: const LinearProgressIndicator(
                    backgroundColor: kNavyCard,
                    valueColor: AlwaysStoppedAnimation<Color>(kTeal),
                    minHeight: 3,
                  ),
                ),
              ),

            const SizedBox(height: 12),
            const Divider(color: Colors.white10, height: 1),

            // ── Lista de dispositivos ────────────────────────────────────
            Expanded(
              child: results.isEmpty
                  ? Center(
                      child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(Icons.bluetooth_disabled,
                                color: kTealLight.withValues(alpha: 0.4),
                                size: 52),
                            const SizedBox(height: 12),
                            const Text('Buscando dispositivos BLE...',
                                style:
                                    TextStyle(color: kTealLight, fontSize: 13)),
                            const SizedBox(height: 6),
                            const Text(
                                'Asegúrate de que el Bluetooth\ndel celular esté activado',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                    color: Colors.white38, fontSize: 11)),
                          ]),
                    )
                  : ListView.builder(
                      controller: controller,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 16, vertical: 8),
                      itemCount: results.length,
                      itemBuilder: (_, i) {
                        final r = results[i];
                        final bool conocido = _esConocido(r);
                        final bool isConnecting =
                            _connecting == r.device.remoteId.str;
                        final String name = r.device.platformName.isEmpty
                            ? 'Desconocido'
                            : r.device.platformName;
                        return GestureDetector(
                          onTap: _connecting != null
                              ? null
                              : () async {
                                  setState(() =>
                                      _connecting = r.device.remoteId.str);
                                  await widget.onDeviceSelected(r.device);
                                },
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 200),
                            margin: const EdgeInsets.only(bottom: 10),
                            padding: const EdgeInsets.all(14),
                            decoration: BoxDecoration(
                              color: conocido
                                  ? kTeal.withValues(alpha: 0.12)
                                  : kNavyCard,
                              borderRadius: BorderRadius.circular(18),
                              border: Border.all(
                                color: conocido ? kTeal : Colors.white10,
                                width: conocido ? 1.5 : 1,
                              ),
                            ),
                            child: Row(
                              children: [
                                // Ícono BLE
                                Container(
                                  width: 44,
                                  height: 44,
                                  decoration: BoxDecoration(
                                    color: conocido
                                        ? kTeal.withValues(alpha: 0.2)
                                        : Colors.white.withValues(alpha: 0.05),
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                  child: Icon(
                                    conocido ? Icons.sensors : Icons.bluetooth,
                                    color: conocido ? kTeal : Colors.white54,
                                    size: 22,
                                  ),
                                ),
                                const SizedBox(width: 14),
                                // Nombre y MAC
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Row(children: [
                                        Flexible(
                                          child: Text(
                                            name,
                                            style: TextStyle(
                                              color: conocido
                                                  ? kWhite
                                                  : Colors.white70,
                                              fontWeight: conocido
                                                  ? FontWeight.w800
                                                  : FontWeight.w500,
                                              fontSize: 14,
                                            ),
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                        if (conocido) ...[
                                          const SizedBox(width: 6),
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                                horizontal: 6, vertical: 2),
                                            decoration: BoxDecoration(
                                                color: kTeal,
                                                borderRadius:
                                                    BorderRadius.circular(8)),
                                            child: const Text('VERO ION',
                                                style: TextStyle(
                                                    color: kWhite,
                                                    fontSize: 8,
                                                    fontWeight:
                                                        FontWeight.bold)),
                                          ),
                                        ],
                                      ]),
                                      const SizedBox(height: 3),
                                      Text(r.device.remoteId.str,
                                          style: const TextStyle(
                                              color: Colors.white38,
                                              fontSize: 10,
                                              fontFamily: 'monospace')),
                                    ],
                                  ),
                                ),
                                // RSSI + botón conectar
                                Column(
                                  crossAxisAlignment: CrossAxisAlignment.end,
                                  children: [
                                    _rssiBar(r.rssi),
                                    const SizedBox(height: 4),
                                    Text('${r.rssi} dBm',
                                        style: const TextStyle(
                                            color: Colors.white38,
                                            fontSize: 9)),
                                    const SizedBox(height: 6),
                                    isConnecting
                                        ? const SizedBox(
                                            width: 18,
                                            height: 18,
                                            child: CircularProgressIndicator(
                                                strokeWidth: 2, color: kTeal))
                                        : Container(
                                            padding: const EdgeInsets.symmetric(
                                                horizontal: 10, vertical: 5),
                                            decoration: BoxDecoration(
                                              color: conocido
                                                  ? kTeal
                                                  : Colors.white10,
                                              borderRadius:
                                                  BorderRadius.circular(10),
                                            ),
                                            child: Text('CONECTAR',
                                                style: TextStyle(
                                                  color: conocido
                                                      ? kWhite
                                                      : Colors.white54,
                                                  fontSize: 9,
                                                  fontWeight: FontWeight.bold,
                                                  letterSpacing: 0.5,
                                                )),
                                          ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
            ),

            // ── Aviso ────────────────────────────────────────────────────
            Padding(
              padding: EdgeInsets.only(
                  bottom: MediaQuery.of(context).viewInsets.bottom + 16,
                  left: 20,
                  right: 20),
              child: const Text(
                '⚡ Toca un dispositivo para conectar · Solo se muestran dispositivos BLE activos',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white24, fontSize: 10),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────
// CALIBRATION WIZARD SCREEN
// ─────────────────────────────────────────────
class CalibrationWizardScreen extends StatefulWidget {
  final String type; // 'PH' o 'EC'
  final String pondName;
  final Stream<String> dataStream;
  final Future<void> Function(String) onSend;
  const CalibrationWizardScreen(
      {super.key,
      required this.type,
      required this.pondName,
      required this.dataStream,
      required this.onSend});
  @override
  State<CalibrationWizardScreen> createState() =>
      _CalibrationWizardScreenState();
}

class _CalibrationWizardScreenState extends State<CalibrationWizardScreen> {
  int _step = 0;
  bool _sending = false;
  final List<String> _log = [];
  StreamSubscription<String>? _sub;

  List<Map<String, String>> get _steps => widget.type == 'PH'
      ? [
          {
            'cmd': 'enterph',
            'title': 'Paso 1 – Preparar la sonda',
            'icon': 'enter',
            'body': 'Lava la sonda con agua destilada y sécala suavemente.\n'
                'Prepara la solución buffer pH 7.00 e introduce la sonda.\n'
                'Espera 30 segundos hasta que la lectura se estabilice.',
          },
          {
            'cmd': 'calph',
            'title': 'Paso 2 – Registrar punto pH 7.00',
            'icon': 'cal',
            'body': 'La sonda está estabilizada en solución pH 7.00.\n'
                'Presiona para registrar el primer punto de calibración en la memoria del sensor.',
          },
          {
            'cmd': 'calph',
            'title': 'Paso 3 – Registrar punto pH 4.00',
            'icon': 'cal2',
            'body': 'Retira la sonda, lávala con agua destilada y sécala.\n'
                'Sumérgela en la solución buffer pH 4.00 y espera 30 segundos.\n'
                'Presiona para registrar el segundo punto de calibración.',
          },
          {
            'cmd': 'exitph',
            'title': 'Paso 4 – Guardar calibración',
            'icon': 'exit',
            'body': 'Ambos puntos (pH 7.00 y pH 4.00) fueron registrados correctamente.\n'
                'Presiona para guardar la calibración de 2 puntos y volver al modo de medición normal.',
          },
        ]
      : [
          {
            'cmd': 'enterec',
            'title': 'Paso 1 – Preparar la sonda',
            'icon': 'enter',
            'body': 'Lava la sonda de conductividad con agua destilada.\n'
                'Prepara la solución patrón de conductividad (1413 µS/cm).\n'
                'Introduce la sonda y espera 30 segundos a que se estabilice.',
          },
          {
            'cmd': 'calec',
            'title': 'Paso 2 – Registrar punto EC',
            'icon': 'cal',
            'body': 'La sonda está estabilizada en la solución patrón.\n'
                'Presiona para registrar el punto de calibración EC en la memoria del sensor.',
          },
          {
            'cmd': 'exitec',
            'title': 'Paso 3 – Guardar calibración',
            'icon': 'exit',
            'body': 'El punto de conductividad fue registrado correctamente.\n'
                'Presiona para guardar la calibración EC y volver al modo de medición normal.',
          },
        ];

  @override
  void initState() {
    super.initState();
    _sub = widget.dataStream.listen((data) {
      if (mounted) setState(() => _log.add(data));
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  Future<void> _doStep() async {
    if (_step >= _steps.length) return;
    setState(() => _sending = true);
    await widget.onSend(_steps[_step]['cmd']!);
    await Future.delayed(const Duration(milliseconds: 900));
    if (mounted)
      setState(() {
        _step++;
        _sending = false;
      });
  }

  IconData _iconFor(String key) {
    if (key == 'enter') return Icons.science;
    if (key == 'cal') return Icons.check_circle_outline;
    if (key == 'cal2') return Icons.looks_two_outlined;
    return Icons.save_alt;
  }

  String get _btnLabel {
    if (_step == 0) return 'COMENZAR CALIBRACIÓN';
    if (_step == _steps.length - 1) return 'GUARDAR Y FINALIZAR';
    return 'SIGUIENTE PASO';
  }

  @override
  Widget build(BuildContext context) {
    final bool done = _step >= _steps.length;
    final String title = widget.type == 'PH' ? 'pH' : 'EC (mS/cm)';
    return Scaffold(
      backgroundColor: kNavy,
      appBar: AppBar(
        backgroundColor: kNavyDark,
        title: Text('Calibrar $title · ${widget.pondName}',
            style: const TextStyle(fontSize: 13)),
      ),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            // ── Step indicator ──
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: List.generate(_steps.length * 2 - 1, (i) {
                if (i.isOdd) {
                  final idx = i ~/ 2;
                  return Expanded(
                      child: Container(
                          height: 3, color: _step > idx ? kTeal : kNavyCard));
                }
                final idx = i ~/ 2;
                final isDone = _step > idx;
                final isActive = _step == idx;
                return AnimatedContainer(
                  duration: const Duration(milliseconds: 300),
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: isDone
                        ? kTeal
                        : isActive
                            ? kNavyCard
                            : kNavyDark,
                    shape: BoxShape.circle,
                    border: Border.all(
                        color: (isDone || isActive) ? kTeal : kNavyCard,
                        width: 2),
                  ),
                  child: Center(
                    child: isDone
                        ? const Icon(Icons.check, color: kWhite, size: 18)
                        : Text('${idx + 1}',
                            style: TextStyle(
                                color: isActive ? kTeal : Colors.white38,
                                fontWeight: FontWeight.bold)),
                  ),
                );
              }),
            ),
            const SizedBox(height: 20),
            // ── Main card ──
            if (!done) ..._buildStepCard() else _buildDoneCard(),
            const SizedBox(height: 16),
            // ── Response log ──
            Expanded(
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                    color: kNavyDark, borderRadius: BorderRadius.circular(16)),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      const Icon(Icons.terminal, color: kTealLight, size: 12),
                      const SizedBox(width: 6),
                      const Text('Respuesta del dispositivo',
                          style: TextStyle(
                              color: kTealLight,
                              fontSize: 11,
                              fontWeight: FontWeight.bold)),
                      const Spacer(),
                      Text('${_log.length} msgs',
                          style: const TextStyle(
                              color: Colors.white24, fontSize: 9)),
                    ]),
                    const Divider(color: Colors.white12, height: 10),
                    Expanded(
                      child: _log.isEmpty
                          ? const Center(
                              child: Text('Esperando respuesta del VERO ION...',
                                  style: TextStyle(
                                      color: Colors.white24, fontSize: 11)))
                          : ListView(
                              reverse: true,
                              children: _log.reversed
                                  .map((e) => Padding(
                                        padding: const EdgeInsets.symmetric(
                                            vertical: 1),
                                        child: Text('▶ $e',
                                            style: const TextStyle(
                                                color: kTealLight,
                                                fontSize: 11,
                                                fontFamily: 'monospace')),
                                      ))
                                  .toList(),
                            ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildStepCard() {
    final s = _steps[_step];
    return [
      Container(
        width: double.infinity,
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
            color: kWhite, borderRadius: BorderRadius.circular(20)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                      color: kTealLight,
                      borderRadius: BorderRadius.circular(12)),
                  child: Icon(_iconFor(s['icon']!), color: kTeal, size: 22)),
              const SizedBox(width: 12),
              Expanded(
                  child: Text(s['title']!,
                      style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          color: kNavy,
                          fontSize: 15))),
            ]),
            const SizedBox(height: 16),
            Text(s['body']!,
                style: const TextStyle(color: kNavyDark, height: 1.5)),
            const SizedBox(height: 16),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                  color: kNavy, borderRadius: BorderRadius.circular(10)),
              child: Row(children: [
                const Icon(Icons.send, color: kTeal, size: 14),
                const SizedBox(width: 8),
                Text('Comando: ${s['cmd']}',
                    style: const TextStyle(
                        color: kTealLight,
                        fontSize: 12,
                        fontFamily: 'monospace')),
              ]),
            ),
          ],
        ),
      ),
      const SizedBox(height: 14),
      SizedBox(
        width: double.infinity,
        child: ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: kTeal,
            foregroundColor: kWhite,
            padding: const EdgeInsets.symmetric(vertical: 15),
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          ),
          onPressed: _sending ? null : _doStep,
          child: _sending
              ? const SizedBox(
                  width: 20,
                  height: 20,
                  child:
                      CircularProgressIndicator(color: kWhite, strokeWidth: 2))
              : Text(_btnLabel,
                  style: const TextStyle(
                      fontWeight: FontWeight.bold, letterSpacing: 0.5)),
        ),
      ),
    ];
  }

  Widget _buildDoneCard() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(24),
      decoration:
          BoxDecoration(color: kWhite, borderRadius: BorderRadius.circular(20)),
      child: Column(
        children: [
          const Icon(Icons.verified, color: kTeal, size: 56),
          const SizedBox(height: 14),
          Text('Calibración ${widget.type} completada',
              style: const TextStyle(
                  fontWeight: FontWeight.bold, color: kNavy, fontSize: 17)),
          const SizedBox(height: 8),
          Text(
              'La sonda de ${widget.type == 'PH' ? 'pH' : 'conductividad'} fue calibrada correctamente.\nYa puedes realizar mediciones precisas.',
              textAlign: TextAlign.center,
              style:
                  const TextStyle(color: kNavyDark, height: 1.5, fontSize: 13)),
          const SizedBox(height: 20),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                  backgroundColor: kTeal,
                  foregroundColor: kWhite,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16))),
              icon: const Icon(Icons.arrow_back),
              label: const Text('VOLVER AL ESTANQUE',
                  style: TextStyle(fontWeight: FontWeight.bold)),
              onPressed: () => Navigator.pop(context),
            ),
          ),
        ],
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// BLE BANNER (Barra inferior de estado BLE en PondsScreen)
// ─────────────────────────────────────────────────────────────────────────────
class _BleBanner extends StatelessWidget {
  final BleController ble;
  final VoidCallback onTap;

  const _BleBanner({required this.ble, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final bool conectado = ble.estaConectado;
    final bool reconectando = ble.reconectando;

    final Color bgColor = reconectando
        ? Colors.orange.shade900
        : conectado
            ? const Color(0xFF0E3A33)
            : const Color(0xFF1E2B3A);
    final Color textColor = reconectando
        ? Colors.orange.shade200
        : conectado
            ? kTealLight
            : Colors.white70;
    final IconData icon = reconectando
        ? Icons.sync
        : conectado
            ? Icons.bluetooth_connected
            : Icons.bluetooth_searching;

    return Material(
      color: bgColor,
      child: InkWell(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(
            children: [
              if (reconectando || ble.conectando)
                const SizedBox(
                    width: 18,
                    height: 18,
                    child:
                        CircularProgressIndicator(strokeWidth: 2, color: kTeal))
              else
                Icon(icon,
                    color: conectado
                        ? kTeal
                        : (reconectando ? Colors.orange : Colors.white54),
                    size: 20),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  ble.estado,
                  style: TextStyle(
                      color: textColor,
                      fontSize: 12,
                      fontWeight: FontWeight.bold),
                ),
              ),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: (conectado ? kTeal : Colors.white24)
                      .withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                      color: conectado ? kTeal : Colors.white30, width: 1),
                ),
                child: Text(
                  conectado ? 'CONECTADO' : 'CONECTAR ↗',
                  style: TextStyle(
                      color: conectado ? kTeal : kWhite,
                      fontSize: 10,
                      fontWeight: FontWeight.bold),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
