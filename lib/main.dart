// Paradas en vivo — app de Android para que los taxistas informen
// cuántos taxis hay en cada parada.
//
// Mapa: OpenStreetMap con estilo oscuro de CARTO (gratis, sin tarjeta).
// Datos: Firebase Realtime Database por REST (plan gratuito).
// La URL de la base de datos se pasa al compilar:
//   flutter build apk --dart-define=FIREBASE_URL=https://xxxx.firebasedatabase.app
// Sin URL, la app funciona en "modo demo" (datos solo en el móvil).

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart' hide Path;
import 'package:shared_preferences/shared_preferences.dart';

// ───────────────────────── Configuración ─────────────────────────

const firebaseUrl = String.fromEnvironment('FIREBASE_URL');
const radioParada = 100.0; // metros de la geovalla
const datoAntiguo = Duration(minutes: 15);
const refresco = Duration(seconds: 15);

class Parada {
  final String id;
  final String nombre;
  final LatLng pos;
  const Parada(this.id, this.nombre, this.pos);
}

// Paradas oficiales de Barcelona (Open Data BCN, CC BY 4.0), en assets/paradas.json.
// Se regeneran al compilar con tool/paradas_bcn.py.
List<Parada> paradas = const [
  Parada('pcat', 'Plaça de Catalunya', LatLng(41.3874, 2.1697)),
];

Future<void> cargarParadas() async {
  try {
    final j = jsonDecode(await rootBundle.loadString('assets/paradas.json')) as List;
    final l = <Parada>[
      for (final p in j)
        if (p is Map && p['lat'] is num && p['lon'] is num)
          Parada(p['id'].toString(), (p['n'] ?? 'Parada de taxi').toString(),
              LatLng((p['lat'] as num).toDouble(), (p['lon'] as num).toDouble())),
    ];
    if (l.isNotEmpty) paradas = l;
  } catch (_) {}
}

// ───────────────────────── Colores del diseño ─────────────────────────

const amarillo = Color(0xFFFFCF1A);
const fondo = Color(0xFF1B1E25);
const panel = Color(0xFF20232A);
const negro = Color(0xFF0D0E11);
const gris = Color(0xFF5B6170);
const textoSuave = Color(0xFFA9B0BF);

// ───────────────────────── Datos ─────────────────────────

class Reporte {
  final int n;
  final bool mas;
  final String quien;
  final DateTime cuando;
  Reporte(this.n, this.mas, this.quien, this.cuando);

  bool get antiguo => DateTime.now().difference(cuando) > datoAntiguo;
  String get numero => mas ? '$n+' : '$n';

  static Reporte? fromJson(dynamic j) {
    if (j is! Map) return null;
    final n = j['n'], at = j['at'];
    if (n is! num || at is! num) return null;
    return Reporte(n.toInt(), j['plus'] == true, (j['who'] ?? 'Taxista').toString(),
        DateTime.fromMillisecondsSinceEpoch(at.toInt()));
  }
}

class Servidor {
  final String codigo;
  Servidor(this.codigo);
  bool get demo => firebaseUrl.isEmpty;
  final Map<String, Reporte> _local = {};

  Uri _uri(String path) => Uri.parse('$firebaseUrl/g/${Uri.encodeComponent(codigo)}/$path.json');

  Future<Map<String, Reporte>> leer() async {
    if (demo) return Map.of(_local);
    final r = await http.get(_uri('paradas')).timeout(const Duration(seconds: 10));
    if (r.statusCode != 200) throw Exception('HTTP ${r.statusCode}');
    final j = jsonDecode(r.body);
    final out = <String, Reporte>{};
    if (j is Map) {
      j.forEach((k, v) {
        final rep = Reporte.fromJson(v);
        if (rep != null) out[k.toString()] = rep;
      });
    }
    return out;
  }

  Future<void> enviar(String parada, int n, bool mas, String quien) async {
    if (demo) {
      _local[parada] = Reporte(n, mas, quien, DateTime.now());
      return;
    }
    final r = await http
        .put(_uri('paradas/$parada'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'n': n, 'plus': mas, 'who': quien, 'at': {'.sv': 'timestamp'}}))
        .timeout(const Duration(seconds: 10));
    if (r.statusCode != 200) throw Exception('HTTP ${r.statusCode}');
  }
}

// ───────────────────────── Estadísticas (anónimas) ─────────────────────────
// /s/u/{id}: alta de cada instalación (solo la fecha).
// /s/d/{AAAA-MM-DD}/{id}: true si ese móvil abrió la app ese día.
// /s/r/{AAAA-MM-DD}/{id}: nº de reportes que hizo ese día.
// No se guarda ni el nombre ni la ubicación.

String hoy([DateTime? d]) {
  final t = d ?? DateTime.now();
  return '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';
}

class Estadisticas {
  final SharedPreferences prefs;
  Estadisticas(this.prefs);

  String get id {
    var v = prefs.getString('uid');
    if (v == null) {
      final r = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
      v = 'u$r${Object().hashCode.toRadixString(36)}';
      prefs.setString('uid', v);
    }
    return v;
  }

  Uri _u(String p, [String q = '']) => Uri.parse('$firebaseUrl/s/$p.json$q');

  Future<void> _put(String p, Object v) async {
    if (firebaseUrl.isEmpty) return;
    try {
      await http.put(_u(p), headers: {'Content-Type': 'application/json'}, body: jsonEncode(v)).timeout(const Duration(seconds: 10));
    } catch (_) {}
  }

  /// Llamar al abrir la app: da de alta (una vez) y marca el día como activo.
  Future<void> abrir() async {
    if (prefs.getBool('alta') != true) {
      await _put('u/$id', {'alta': {'.sv': 'timestamp'}});
      prefs.setBool('alta', true);
    }
    final d = hoy();
    if (prefs.getString('activo') != d) {
      await _put('d/$d/$id', true);
      prefs.setString('activo', d);
    }
  }

  Future<void> reporte() async {
    final d = hoy();
    final n = (prefs.getString('repDia') == d ? prefs.getInt('repN') ?? 0 : 0) + 1;
    prefs.setString('repDia', d);
    prefs.setInt('repN', n);
    await _put('r/$d/$id', n);
  }

  Future<int> _contar(String p) async {
    final r = await http.get(_u(p, '?shallow=true')).timeout(const Duration(seconds: 10));
    final j = jsonDecode(r.body);
    return j is Map ? j.length : 0;
  }

  Future<int> _sumar(String p) async {
    final r = await http.get(_u(p)).timeout(const Duration(seconds: 10));
    final j = jsonDecode(r.body);
    if (j is! Map) return 0;
    return j.values.fold<int>(0, (a, v) => a + (v is num ? v.toInt() : 0));
  }

  /// Altas totales, activos hoy, activos por día (últimos 7) y reportes por día.
  Future<Map<String, dynamic>> resumen() async {
    final altas = await _contar('u');
    final dias = <Map<String, Object>>[];
    for (var i = 0; i < 7; i++) {
      final d = hoy(DateTime.now().subtract(Duration(days: i)));
      dias.add({'dia': d, 'activos': await _contar('d/$d'), 'reportes': await _sumar('r/$d')});
    }
    return {'altas': altas, 'dias': dias};
  }
}

late Estadisticas stats;

// ───────────────────────── Notificaciones ─────────────────────────

final notis = FlutterLocalNotificationsPlugin();
final avisoPendiente = ValueNotifier<String?>(null);

Future<void> iniciarNotificaciones() async {
  await notis.initialize(
    const InitializationSettings(android: AndroidInitializationSettings('@mipmap/ic_launcher')),
    onDidReceiveNotificationResponse: (r) => avisoPendiente.value = r.payload,
  );
  final lanzada = await notis.getNotificationAppLaunchDetails();
  if (lanzada?.didNotificationLaunchApp == true) {
    avisoPendiente.value = lanzada!.notificationResponse?.payload;
  }
}

Future<void> notificarLlegada(Parada p) => notis.show(
      p.id.hashCode,
      'Estás en ${p.nombre}',
      '¿Cuántos taxis hay? Toca para informar.',
      const NotificationDetails(
        android: AndroidNotificationDetails('llegadas', 'Llegada a una parada',
            channelDescription: 'Aviso al entrar en una parada',
            importance: Importance.max,
            priority: Priority.high),
      ),
      payload: p.id,
    );

// ───────────────────────── App ─────────────────────────

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await iniciarNotificaciones();
  await cargarParadas();
  final prefs = await SharedPreferences.getInstance();
  stats = Estadisticas(prefs);
  runApp(App(prefs: prefs));
}

class App extends StatefulWidget {
  final SharedPreferences prefs;
  const App({super.key, required this.prefs});
  @override
  State<App> createState() => _AppState();
}

class _AppState extends State<App> {
  late String nombre = widget.prefs.getString('nombre') ?? '';
  late String codigo = widget.prefs.getString('codigo') ?? '';

  @override
  Widget build(BuildContext context) {
    final dentro = nombre.isNotEmpty && codigo.isNotEmpty;
    return MaterialApp(
      title: 'Paradas en vivo',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: fondo,
        colorScheme: ColorScheme.fromSeed(seedColor: amarillo, brightness: Brightness.dark, primary: amarillo),
      ),
      home: dentro
          ? MapaPage(
              nombre: nombre,
              codigo: codigo,
              salir: () async {
                await widget.prefs.remove('codigo');
                setState(() => codigo = '');
              })
          : EntradaPage(
              nombreInicial: nombre,
              entrar: (n, c) async {
                await widget.prefs.setString('nombre', n);
                await widget.prefs.setString('codigo', c);
                setState(() {
                  nombre = n;
                  codigo = c;
                });
              }),
    );
  }
}

// ───────────────────────── Pantalla 3: Entrada ─────────────────────────

class EntradaPage extends StatefulWidget {
  final String nombreInicial;
  final void Function(String nombre, String codigo) entrar;
  const EntradaPage({super.key, required this.nombreInicial, required this.entrar});
  @override
  State<EntradaPage> createState() => _EntradaPageState();
}

class _EntradaPageState extends State<EntradaPage> {
  late final _nombre = TextEditingController(text: widget.nombreInicial);
  final _codigo = TextEditingController();
  String? _error;

  InputDecoration _deco(String hint) => InputDecoration(
        hintText: hint,
        filled: true,
        fillColor: const Color(0xFF1C1E24),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: const BorderSide(color: Color(0xFF343843))),
        enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: const BorderSide(color: Color(0xFF343843))),
      );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF111216),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(24, 40, 24, 24),
          children: [
            Container(
              width: 72,
              height: 72,
              alignment: Alignment.centerLeft,
              child: Container(
                width: 72,
                height: 72,
                decoration: BoxDecoration(color: amarillo, borderRadius: BorderRadius.circular(20)),
                child: const Icon(Icons.local_taxi_outlined, color: Colors.black, size: 40),
              ),
            ),
            const SizedBox(height: 18),
            const Text('Paradas\nen vivo', style: TextStyle(fontSize: 46, fontWeight: FontWeight.w800, height: 1.0)),
            const SizedBox(height: 14),
            const Text('Avisa cuántos taxis hay en tu parada y mira cómo están las demás antes de ir.',
                style: TextStyle(fontSize: 17, color: Color(0xFFB9BFCC), height: 1.4)),
            const SizedBox(height: 28),
            const Text('Tu nombre o nº de licencia', style: TextStyle(color: Color(0xFFB9BFCC))),
            const SizedBox(height: 6),
            TextField(controller: _nombre, maxLength: 24, decoration: _deco('Ej.: Felipe · Lic. 1234')),
            const SizedBox(height: 6),
            const Text('Código del grupo', style: TextStyle(color: Color(0xFFB9BFCC))),
            const SizedBox(height: 6),
            TextField(controller: _codigo, maxLength: 40, autocorrect: false, decoration: _deco('Te lo da quien te invita')),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(color: const Color(0xFF1C1E24), borderRadius: BorderRadius.circular(14)),
              child: const Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Icon(Icons.place_outlined, color: amarillo),
                SizedBox(width: 12),
                Expanded(
                    child: Text(
                        'Te pediremos la ubicación para avisarte al llegar a una parada, también con la app en segundo plano. Solo se usa para eso. Contamos de forma anónima cuántos móviles usan la app cada día.',
                        style: TextStyle(color: Color(0xFFCFD3DC), height: 1.4))),
              ]),
            ),
            if (_error != null) Padding(padding: const EdgeInsets.only(top: 12), child: Text(_error!, style: const TextStyle(color: Color(0xFFFF8A80)))),
            const SizedBox(height: 24),
            SizedBox(
              height: 58,
              child: FilledButton(
                style: FilledButton.styleFrom(backgroundColor: amarillo, foregroundColor: Colors.black,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16))),
                onPressed: () {
                  final n = _nombre.text.trim(), c = _codigo.text.trim();
                  if (n.isEmpty || c.length < 6) {
                    setState(() => _error = 'Escribe tu nombre y un código de grupo de al menos 6 caracteres.');
                    return;
                  }
                  widget.entrar(n, c);
                },
                child: const Text('Entrar', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ───────────────────────── Pantalla 1 y 2: Mapa + aviso ─────────────────────────

class MapaPage extends StatefulWidget {
  final String nombre, codigo;
  final VoidCallback salir;
  const MapaPage({super.key, required this.nombre, required this.codigo, required this.salir});
  @override
  State<MapaPage> createState() => _MapaPageState();
}

class _MapaPageState extends State<MapaPage> with WidgetsBindingObserver {
  late final servidor = Servidor(widget.codigo);
  final mapa = MapController();
  Map<String, Reporte> datos = {};
  LatLng? yo;
  String? dentroDe; // parada en la que estoy
  String? preguntando; // parada del aviso abierto
  bool sinConexion = false;
  bool enPrimerPlano = true;
  StreamSubscription<Position>? _gps;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    stats.abrir();
    _cargar();
    _timer = Timer.periodic(refresco, (_) => _cargar());
    avisoPendiente.addListener(_abrirPendiente);
    _abrirPendiente();
    _iniciarGps();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    avisoPendiente.removeListener(_abrirPendiente);
    _gps?.cancel();
    _timer?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    enPrimerPlano = s == AppLifecycleState.resumed;
    if (enPrimerPlano) {
      stats.abrir();
      _cargar();
    }
  }

  void _abrirPendiente() {
    final id = avisoPendiente.value;
    if (id == null) return;
    avisoPendiente.value = null;
    if (paradas.any((p) => p.id == id)) setState(() => preguntando = id);
  }

  Future<void> _cargar() async {
    try {
      final d = await servidor.leer();
      if (mounted) setState(() { datos = d; sinConexion = false; });
    } catch (_) {
      if (mounted) setState(() => sinConexion = true);
    }
  }

  Future<void> _iniciarGps() async {
    await notis.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()?.requestNotificationsPermission();
    if (!await Geolocator.isLocationServiceEnabled()) {
      _mensaje('Activa la ubicación del móvil para recibir avisos.');
      return;
    }
    var perm = await Geolocator.checkPermission();
    if (perm == LocationPermission.denied) perm = await Geolocator.requestPermission();
    if (perm == LocationPermission.denied || perm == LocationPermission.deniedForever) {
      _mensaje('Sin permiso de ubicación no podemos avisarte al llegar a una parada.');
      return;
    }
    final ajustes = AndroidSettings(
      accuracy: LocationAccuracy.high,
      distanceFilter: 15,
      intervalDuration: const Duration(seconds: 10),
      foregroundNotificationConfig: const ForegroundNotificationConfig(
        notificationTitle: 'Paradas en vivo',
        notificationText: 'Te avisamos al llegar a una parada',
        enableWakeLock: true,
      ),
    );
    _gps = Geolocator.getPositionStream(locationSettings: ajustes).listen(_nuevaPosicion);
  }

  void _nuevaPosicion(Position p) {
    final aqui = LatLng(p.latitude, p.longitude);
    const d = Distance();
    String? ahora;
    for (final par in paradas) {
      if (d.as(LengthUnit.Meter, aqui, par.pos) <= radioParada) ahora = par.id;
    }
    final entro = ahora != null && ahora != dentroDe;
    setState(() {
      yo = aqui;
      dentroDe = ahora;
      if (ahora == null && preguntando != null && preguntando != avisoPendiente.value) preguntando = null;
    });
    if (entro) {
      final par = paradas.firstWhere((x) => x.id == ahora);
      HapticFeedback.heavyImpact();
      if (enPrimerPlano) {
        setState(() => preguntando = ahora);
      } else {
        notificarLlegada(par);
      }
    }
  }

  Future<void> _responder(int n, bool mas) async {
    final id = preguntando;
    if (id == null) return;
    setState(() => preguntando = null);
    try {
      await servidor.enviar(id, n, mas, widget.nombre);
      stats.reporte();
      _mensaje('Enviado: ${mas ? '$n+' : n} taxis. ¡Gracias!');
      _cargar();
    } catch (_) {
      _mensaje('No se pudo enviar. Revisa la conexión.');
    }
  }

  void _mensaje(String t) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t)));
  }

  String _hace(DateTime t) {
    final m = DateTime.now().difference(t).inMinutes;
    if (m < 1) return 'ahora mismo';
    if (m < 60) return 'hace $m min';
    final h = m ~/ 60;
    return h < 24 ? 'hace $h h' : 'hace ${h ~/ 24} d';
  }

  String _distancia(Parada p) {
    if (yo == null) return '';
    final m = const Distance().as(LengthUnit.Meter, yo!, p.pos);
    return m < 1000 ? '${m.round()} m · ' : '${(m / 1000).toStringAsFixed(1).replaceAll('.', ',')} km · ';
  }

  List<Parada> get _ordenadas {
    final l = List.of(paradas);
    if (yo != null) {
      const d = Distance();
      l.sort((a, b) => d.as(LengthUnit.Meter, yo!, a.pos).compareTo(d.as(LengthUnit.Meter, yo!, b.pos)));
    } else {
      // Sin GPS todavía: primero las que tienen datos más recientes
      l.sort((a, b) => (datos[b.id]?.cuando ?? DateTime(2000)).compareTo(datos[a.id]?.cuando ?? DateTime(2000)));
    }
    return l.take(12).toList();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Stack(children: [
        FlutterMap(
          mapController: mapa,
          options: const MapOptions(initialCenter: LatLng(41.3905, 2.1650), initialZoom: 13.5),
          children: [
            TileLayer(
              urlTemplate: 'https://{s}.basemaps.cartocdn.com/dark_all/{z}/{x}/{y}.png',
              subdomains: const ['a', 'b', 'c', 'd'],
              userAgentPackageName: 'com.paradasenvivo.app',
            ),
            CircleLayer(circles: [
              for (final p in paradas.where((p) => p.id == dentroDe))
                CircleMarker(
                  point: p.pos,
                  radius: radioParada,
                  useRadiusInMeter: true,
                  color: amarillo.withOpacity(dentroDe == p.id ? 0.22 : 0.10),
                  borderColor: amarillo,
                  borderStrokeWidth: 1.5,
                ),
            ]),
            MarkerLayer(markers: [
              // Paradas sin datos: punto pequeño
              for (final p in paradas.where((p) => !datos.containsKey(p.id)))
                Marker(
                  point: p.pos,
                  width: 22,
                  height: 22,
                  child: GestureDetector(
                    onTap: () => _mensaje('${p.nombre}: nadie ha informado todavía'),
                    child: Center(
                      child: Container(
                        width: 12,
                        height: 12,
                        decoration: BoxDecoration(
                            color: const Color(0xFF8A90A0), shape: BoxShape.circle, border: Border.all(color: fondo, width: 2)),
                      ),
                    ),
                  ),
                ),
              // Paradas con datos: globo con el número
              for (final p in paradas.where((p) => datos.containsKey(p.id)))
                Marker(
                  point: p.pos,
                  width: 90,
                  height: 56,
                  alignment: Alignment.topCenter,
                  child: GestureDetector(
                    onTap: () => mapa.move(p.pos, 16),
                    child: _Globo(rep: datos[p.id]),
                  ),
                ),
              if (yo != null)
                Marker(point: yo!, width: 28, height: 28, child: const _Yo()),
            ]),
            const RichAttributionWidget(attributions: [
              TextSourceAttribution('OpenStreetMap'),
              TextSourceAttribution('CARTO'),
            ]),
          ],
        ),
        // Barra superior
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Row(children: [
              _BotonNegro(
                tooltip: 'Menú',
                icon: Icons.menu,
                onTap: _menu,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Container(
                  height: 52,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  decoration: _cajaNegra,
                  child: Row(children: [
                    Container(width: 10, height: 10, decoration: BoxDecoration(
                        color: sinConexion ? gris : amarillo, shape: BoxShape.circle)),
                    const SizedBox(width: 10),
                    Text(sinConexion ? 'Sin conexión' : (servidor.demo ? 'Modo demo' : 'Paradas en vivo'),
                        style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
                  ]),
                ),
              ),
            ]),
          ),
        ),
        // Panel inferior
        DraggableScrollableSheet(
          initialChildSize: 0.34,
          minChildSize: 0.14,
          maxChildSize: 0.85,
          builder: (context, scroll) => Container(
            decoration: const BoxDecoration(
              color: panel,
              borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
              boxShadow: [BoxShadow(color: Colors.black54, blurRadius: 24)],
            ),
            child: ListView(controller: scroll, padding: const EdgeInsets.fromLTRB(18, 10, 18, 24), children: [
              Center(child: Container(width: 44, height: 5, decoration: BoxDecoration(color: const Color(0xFF4A4F5C), borderRadius: BorderRadius.circular(3)))),
              const SizedBox(height: 10),
              const Text('Paradas cercanas', style: TextStyle(fontSize: 24, fontWeight: FontWeight.w800)),
              const SizedBox(height: 4),
              for (final p in _ordenadas) _fila(p),
            ]),
          ),
        ),
        // Botón de ubicación
        Positioned(
          left: 16,
          bottom: MediaQuery.of(context).size.height * 0.34 + 16,
          child: _BotonNegro(
            tooltip: 'Centrar en mi ubicación',
            icon: Icons.my_location,
            size: 60,
            circular: true,
            onTap: () {
              if (yo != null) {
                mapa.move(yo!, 16);
              } else {
                _mensaje('Esperando señal GPS…');
              }
            },
          ),
        ),
        // Aviso (pantalla 2)
        if (preguntando != null)
          SafeArea(child: Padding(padding: const EdgeInsets.all(12), child: _aviso(paradas.firstWhere((p) => p.id == preguntando)))),
      ]),
    );
  }

  Widget _fila(Parada p) {
    final r = datos[p.id];
    final viejo = r == null || r.antiguo;
    final aqui = dentroDe == p.id;
    return InkWell(
      onTap: () => aqui ? setState(() => preguntando = p.id) : mapa.move(p.pos, 16),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 10),
        decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: Color(0xFF2F333C)))),
        child: Row(children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(color: viejo ? const Color(0xFF3A3F4B) : amarillo, borderRadius: BorderRadius.circular(12)),
            child: Icon(Icons.local_taxi_outlined, color: viejo ? const Color(0xFFCFD3DC) : Colors.black),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(p.nombre, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
              Text(
                aqui
                    ? 'Estás aquí · toca para informar'
                    : _distancia(p) + (r == null ? 'sin datos' : '${_hace(r.cuando)} · ${r.antiguo ? 'dato antiguo' : r.quien}'),
                style: TextStyle(fontSize: 14, color: aqui ? amarillo : textoSuave),
              ),
            ]),
          ),
          Text(r?.numero ?? '–',
              style: TextStyle(fontSize: 34, fontWeight: FontWeight.w800, color: viejo ? const Color(0xFF8A90A0) : amarillo)),
        ]),
      ),
    );
  }

  Widget _aviso(Parada p) {
    final botones = [for (var i = 1; i <= 9; i++) i, 10];
    return Material(
      color: const Color(0xFFFAFAFA),
      borderRadius: BorderRadius.circular(22),
      elevation: 16,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 14, 14, 4),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Container(
              width: 26,
              height: 26,
              decoration: BoxDecoration(color: Colors.black, borderRadius: BorderRadius.circular(7)),
              child: const Icon(Icons.local_taxi, color: amarillo, size: 16),
            ),
            const SizedBox(width: 8),
            const Text('Paradas en vivo', style: TextStyle(color: Colors.black, fontWeight: FontWeight.w600)),
            const Spacer(),
            const Text('ahora', style: TextStyle(color: Color(0xFF666666))),
          ]),
          const SizedBox(height: 10),
          Text('Estás en ${p.nombre}', style: const TextStyle(color: Colors.black, fontSize: 19, fontWeight: FontWeight.w600)),
          const Text('¿Cuántos taxis hay, contándote a ti?', style: TextStyle(color: Color(0xFF444444), fontSize: 16)),
          const SizedBox(height: 10),
          GridView.count(
            crossAxisCount: 5,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            mainAxisSpacing: 7,
            crossAxisSpacing: 7,
            childAspectRatio: 1.25,
            children: [
              for (final n in botones)
                FilledButton(
                  style: FilledButton.styleFrom(
                      backgroundColor: Colors.black,
                      foregroundColor: amarillo,
                      padding: EdgeInsets.zero,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))),
                  onPressed: () => _responder(n, n == 10),
                  child: Text(n == 10 ? '10+' : '$n', style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800)),
                ),
            ],
          ),
          SizedBox(
            width: double.infinity,
            height: 44,
            child: TextButton(
              onPressed: () => setState(() => preguntando = null),
              child: const Text('Ahora no', style: TextStyle(color: Color(0xFF555555), decoration: TextDecoration.underline)),
            ),
          ),
        ]),
      ),
    );
  }

  void _menu() {
    showModalBottomSheet(
      context: context,
      backgroundColor: panel,
      builder: (_) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(leading: const Icon(Icons.person_outline), title: Text(widget.nombre), subtitle: const Text('Tu nombre en los avisos')),
          ListTile(leading: const Icon(Icons.group_outlined), title: Text('Grupo: ${widget.codigo}')),
          if (servidor.demo)
            const ListTile(leading: Icon(Icons.info_outline), title: Text('Modo demo: los datos solo se guardan en este móvil')),
          if (!servidor.demo)
            ListTile(
              leading: const Icon(Icons.bar_chart),
              title: const Text('Estadísticas de uso'),
              onTap: () {
                Navigator.pop(context);
                Navigator.push(context, MaterialPageRoute(builder: (_) => const EstadisticasPage()));
              },
            ),
          ListTile(
            leading: const Icon(Icons.logout),
            title: const Text('Cambiar de grupo'),
            onTap: () {
              Navigator.pop(context);
              widget.salir();
            },
          ),
        ]),
      ),
    );
  }
}

// ───────────────────────── Piezas ─────────────────────────

final _cajaNegra = BoxDecoration(
  color: negro,
  borderRadius: BorderRadius.circular(16),
  boxShadow: const [BoxShadow(color: Colors.black54, blurRadius: 16, offset: Offset(0, 6))],
);

class _BotonNegro extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final double size;
  final bool circular;
  const _BotonNegro({required this.icon, required this.tooltip, required this.onTap, this.size = 52, this.circular = false});

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: negro,
        elevation: 8,
        shape: circular ? const CircleBorder() : RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        child: InkWell(
          customBorder: circular ? const CircleBorder() : RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          onTap: onTap,
          child: SizedBox(width: size, height: size, child: Icon(icon, color: Colors.white, size: 26)),
        ),
      ),
    );
  }
}

class _Globo extends StatelessWidget {
  final Reporte? rep;
  const _Globo({required this.rep});

  @override
  Widget build(BuildContext context) {
    final viejo = rep == null || rep!.antiguo;
    final c = viejo ? gris : amarillo;
    final t = viejo ? const Color(0xFFE6E6E6) : Colors.black;
    return Column(mainAxisSize: MainAxisSize.min, children: [
      Container(
        padding: const EdgeInsets.fromLTRB(9, 5, 12, 5),
        decoration: BoxDecoration(color: c, borderRadius: BorderRadius.circular(14),
            boxShadow: const [BoxShadow(color: Colors.black54, blurRadius: 10, offset: Offset(0, 4))]),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.local_taxi_outlined, size: 20, color: t),
          const SizedBox(width: 5),
          Text(rep?.numero ?? '?', style: TextStyle(fontSize: 24, fontWeight: FontWeight.w800, color: t, height: 1)),
        ]),
      ),
      CustomPaint(size: const Size(16, 8), painter: _Pico(c)),
    ]);
  }
}

class _Pico extends CustomPainter {
  final Color c;
  _Pico(this.c);
  @override
  void paint(Canvas canvas, Size s) {
    final p = Path()..moveTo(0, 0)..lineTo(s.width, 0)..lineTo(s.width / 2, s.height)..close();
    canvas.drawPath(p, Paint()..color = c);
  }

  @override
  bool shouldRepaint(_Pico o) => o.c != c;
}

class _Yo extends StatelessWidget {
  const _Yo();
  @override
  Widget build(BuildContext context) => Container(
        decoration: BoxDecoration(
          color: const Color(0xFF1A73E8),
          shape: BoxShape.circle,
          border: Border.all(color: Colors.white, width: 3),
          boxShadow: const [BoxShadow(color: Color(0x551A73E8), spreadRadius: 8)],
        ),
      );
}

// ───────────────────────── Estadísticas de uso ─────────────────────────

class EstadisticasPage extends StatefulWidget {
  const EstadisticasPage({super.key});
  @override
  State<EstadisticasPage> createState() => _EstadisticasPageState();
}

class _EstadisticasPageState extends State<EstadisticasPage> {
  Map<String, dynamic>? r;
  String? error;

  @override
  void initState() {
    super.initState();
    _cargar();
  }

  Future<void> _cargar() async {
    setState(() => error = null);
    try {
      final x = await stats.resumen();
      if (mounted) setState(() => r = x);
    } catch (_) {
      if (mounted) setState(() => error = 'No se pudieron cargar las estadísticas.');
    }
  }

  Widget _cifra(String valor, String texto) => Expanded(
        child: Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(color: panel, borderRadius: BorderRadius.circular(16)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(valor, style: const TextStyle(fontSize: 40, fontWeight: FontWeight.w800, color: amarillo)),
            Text(texto, style: const TextStyle(color: textoSuave)),
          ]),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final dias = (r?['dias'] as List?)?.cast<Map>() ?? [];
    final maxAct = dias.fold<int>(1, (a, d) => (d['activos'] as int) > a ? d['activos'] as int : a);
    final media = dias.isEmpty ? 0 : (dias.fold<int>(0, (a, d) => a + (d['activos'] as int)) / dias.length).round();
    return Scaffold(
      appBar: AppBar(title: const Text('Estadísticas de uso'), backgroundColor: fondo, actions: [
        IconButton(onPressed: _cargar, icon: const Icon(Icons.refresh), tooltip: 'Actualizar'),
      ]),
      body: error != null
          ? Center(child: Text(error!))
          : r == null
              ? const Center(child: CircularProgressIndicator())
              : ListView(padding: const EdgeInsets.all(16), children: [
                  Row(children: [
                    _cifra('${r!['altas']}', 'taxistas dados de alta'),
                    const SizedBox(width: 10),
                    _cifra('${dias.first['activos']}', 'activos hoy'),
                  ]),
                  const SizedBox(height: 10),
                  Row(children: [
                    _cifra('$media', 'activos al día (media 7 días)'),
                    const SizedBox(width: 10),
                    _cifra('${dias.first['reportes']}', 'reportes hoy'),
                  ]),
                  const SizedBox(height: 22),
                  const Text('Últimos 7 días', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                  const SizedBox(height: 8),
                  for (final d in dias)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Row(children: [
                        SizedBox(width: 92, child: Text((d['dia'] as String).substring(5).split('-').reversed.join('/'), style: const TextStyle(color: textoSuave))),
                        Expanded(
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(6),
                            child: LinearProgressIndicator(
                              value: (d['activos'] as int) / maxAct,
                              minHeight: 14,
                              backgroundColor: const Color(0xFF2F333C),
                              color: amarillo,
                            ),
                          ),
                        ),
                        SizedBox(width: 110, child: Text('  ${d['activos']} activos · ${d['reportes']} rep.', textAlign: TextAlign.right)),
                      ]),
                    ),
                  const SizedBox(height: 16),
                  const Text('Datos anónimos: se cuenta cada móvil una vez al día. No se guarda ni el nombre ni la ubicación.',
                      style: TextStyle(color: textoSuave, fontSize: 13)),
                ]),
    );
  }
}
