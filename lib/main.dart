// Paradas en vivo — app de Android para que los taxistas informen
// cuántos taxis hay en cada parada.
//
// Mapa: OpenFreeMap, estilo Positron (gratis, sin clave). Si falla, OpenStreetMap.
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
import 'package:url_launcher/url_launcher.dart';
import 'package:vector_map_tiles/vector_map_tiles.dart';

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

// ───────────────────────── Mapa (OpenFreeMap Positron) ─────────────────────────

const estiloUrl = 'https://tiles.openfreemap.org/styles/positron';

Future<Style?> cargarEstiloMapa() async {
  try {
    return await StyleReader(uri: estiloUrl).read().timeout(const Duration(seconds: 10));
  } catch (_) {
    return null;
  }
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
  await cargarSitios();
  await cargarCruceros();
  await cargarEventos();
  await cargarLicencias(prefs0: await SharedPreferences.getInstance());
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
      builder: (context, child) => letraFija(context, child ?? const SizedBox()),
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: fondo,
        colorScheme: ColorScheme.fromSeed(seedColor: amarillo, brightness: Brightness.dark, primary: amarillo),
      ),
      home: dentro
          ? Inicio(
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
        counterText: '',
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
        child: CustomScrollView(slivers: [
          SliverFillRemaining(
            hasScrollBody: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 48, 24, 24),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Align(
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
            const SizedBox(height: 18),
            const Text('Código del grupo', style: TextStyle(color: Color(0xFFB9BFCC))),
            const SizedBox(height: 6),
            TextField(controller: _codigo, maxLength: 40, autocorrect: false, decoration: _deco('Te lo da quien te invita')),
            const SizedBox(height: 22),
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
            const Spacer(),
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
              ]),
            ),
          ),
        ]),
      ),
    );
  }
}

// ───────────────────────── Pantalla 1 y 2: Mapa + aviso ─────────────────────────

class MapaPage extends StatefulWidget {
  final String nombre, codigo;
  final VoidCallback salir;
  final VoidCallback? verHoy;
  const MapaPage({super.key, required this.nombre, required this.codigo, required this.salir, this.verHoy});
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
  Style? estilo;
  bool estiloFallo = false;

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
    cargarEstiloMapa().then((s) {
      if (mounted) setState(() => s == null ? estiloFallo = true : estilo = s);
    });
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
      body: LayoutBuilder(builder: (context, caja) => Stack(children: [
        FlutterMap(
          mapController: mapa,
          options: const MapOptions(initialCenter: LatLng(41.3905, 2.1650), initialZoom: 13.5, backgroundColor: Color(0xFFF2F2F0)),
          children: [
            if (estilo != null)
              VectorTileLayer(
                tileProviders: estilo!.providers,
                theme: estilo!.theme,
                sprites: estilo!.sprites,
              )
            else if (estiloFallo)
              TileLayer(
                urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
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
              TextSourceAttribution('OpenFreeMap'),
              TextSourceAttribution('OpenStreetMap'),
            ]),
          ],
        ),
        // Barra superior
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
            Row(children: [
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
            if ([for (var i = 0; i < 7; i++) totalDelDia(DateTime.now().add(Duration(days: i)))].any((n) => n > 0)) ...[
              const SizedBox(height: 10),
              _FranjaHoy(onTap: widget.verHoy),
            ],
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
          bottom: caja.maxHeight * 0.34 + 16,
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
      ])),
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


// ───────────────────────── Pestañas: Paradas · Sitios ─────────────────────────

class Inicio extends StatefulWidget {
  final String nombre, codigo;
  final VoidCallback salir;
  const Inicio({super.key, required this.nombre, required this.codigo, required this.salir});
  @override
  State<Inicio> createState() => _InicioState();
}

class _InicioState extends State<Inicio> {
  int tab = 0;
  @override
  Widget build(BuildContext context) {
    salaActual = widget.codigo;
    return Scaffold(
      body: IndexedStack(index: tab, children: [
        MapaPage(nombre: widget.nombre, codigo: widget.codigo, salir: widget.salir, verHoy: () => setState(() => tab = 2)),
        AeropuertoPage(nombre: widget.nombre, codigo: widget.codigo),
        const HoyPage(),
        const SitiosPage(),
        const BolsaPage(),
      ]),
      bottomNavigationBar: NavigationBar(
        selectedIndex: tab,
        backgroundColor: negro,
        indicatorColor: amarillo.withOpacity(0.18),
        onDestinationSelected: (i) => setState(() => tab = i),
        destinations: const [
          NavigationDestination(icon: Icon(Icons.place_outlined), selectedIcon: Icon(Icons.place, color: amarillo), label: 'Paradas'),
          NavigationDestination(icon: Icon(Icons.flight_outlined), selectedIcon: Icon(Icons.flight, color: amarillo), label: 'Aeropuerto'),
          NavigationDestination(icon: Icon(Icons.directions_boat_outlined), selectedIcon: Icon(Icons.directions_boat, color: amarillo), label: 'Hoy'),
          NavigationDestination(icon: Icon(Icons.storefront_outlined), selectedIcon: Icon(Icons.storefront, color: amarillo), label: 'Sitios'),
          NavigationDestination(icon: Icon(Icons.work_outline), selectedIcon: Icon(Icons.work, color: amarillo), label: 'Bolsa'),
        ],
      ),
    );
  }
}

// ───────────────────────── Aeropuerto: parrilla T1, T2 y Puente Aéreo ─────────────────────────
// Firebase (dentro de la sala /g/{codigo}):
//   aero/{zona}/{ent|sal|pct} = {v, who, at}   → último dato de cada cosa
//   aeroh/{zona}/{auto}       = {k, v, at}     → historial para calcular la espera
// T1: 30 filas y T2: 10 filas, cada una con A y B. Se llenan primero todas las A
// (1A…30A) y luego todas las B (1B…30B); después vuelve a 1A (es circular).
// Posición: fila si es A, fila + total de filas si es B.
// Puente Aéreo: se informa por cuadros (25, 50, 75 o 100 %).

class ZonaAero {
  final String id, nombre;
  final int filas; // 0 = se informa por cuadros
  const ZonaAero(this.id, this.nombre, this.filas);
  int get huecos => filas * 2;
  bool get porCuadros => filas == 0;
}

const zonasAero = [
  ZonaAero('t1', 'Terminal 1', 30),
  ZonaAero('t2', 'Terminal 2', 10),
  ZonaAero('pa', 'Puente Aéreo', 0),
];

class DatoAero {
  final int v;
  final String who;
  final DateTime at;
  DatoAero(this.v, this.who, this.at);
  static DatoAero? de(dynamic j) {
    if (j is! Map || j['v'] is! num || j['at'] is! num) return null;
    return DatoAero((j['v'] as num).toInt(), (j['who'] ?? '').toString(),
        DateTime.fromMillisecondsSinceEpoch((j['at'] as num).toInt()));
  }
}

class HistAero {
  final String k;
  final int v;
  final DateTime at;
  HistAero(this.k, this.v, this.at);
}

class EstadoZona {
  DatoAero? ent, sal, pct;
  List<HistAero> hist = [];
}

int posicionFila(int fila, bool b, int filas) => b ? filas + fila : fila;
String nombrePosicion(int p, int filas) => p > filas ? 'fila ${p - filas} B' : 'fila $p A';
int huecosOcupados(int sal, int ent, int huecos) => ((ent - sal) % huecos + huecos) % huecos + 1;

String _dur(int m) {
  if (m < 60) return '${m < 5 ? 5 : (m / 5).round() * 5} min';
  final r = (m / 10).round() * 10;
  final h = r ~/ 60, mm = r % 60;
  return mm == 0 ? '$h h' : '$h h $mm min';
}

String _minutos(int m) => (m < 60 ? 'unos ' : (m < 115 ? 'aprox. ' : 'unas ')) + _dur(m);

String _haceMin(DateTime t) {
  final m = DateTime.now().difference(t).inMinutes;
  if (m < 1) return 'ahora';
  if (m < 60) return 'hace $m min';
  final h = m ~/ 60;
  return h == 1 ? 'hace 1 h' : 'hace $h h';
}

/// Minutos de espera estimados, o null si hay pocos datos.
int? esperaFilas(ZonaAero z, EstadoZona e) {
  if (e.ent == null || e.sal == null) return null;
  final limite = DateTime.now().subtract(const Duration(hours: 2));
  final s = e.hist.where((h) => h.k == 'sal' && h.at.isAfter(limite)).toList()..sort((a, b) => a.at.compareTo(b.at));
  if (s.length < 2) return null;
  final min = s.last.at.difference(s.first.at).inMinutes;
  if (min < 10) return null;
  final avance = ((s.last.v - s.first.v) % z.huecos + z.huecos) % z.huecos;
  if (avance == 0) return null;
  final ritmo = avance / min; // huecos por minuto
  return (huecosOcupados(e.sal!.v, e.ent!.v, z.huecos) / ritmo).round();
}

int? esperaCuadros(EstadoZona e) {
  if (e.pct == null) return null;
  final limite = DateTime.now().subtract(const Duration(hours: 2));
  final p = e.hist.where((h) => h.k == 'pct' && h.at.isAfter(limite)).toList()..sort((a, b) => a.at.compareTo(b.at));
  if (p.length < 2) return null;
  var baja = 0;
  for (var i = 1; i < p.length; i++) {
    if (p[i].v < p[i - 1].v) baja += p[i - 1].v - p[i].v;
  }
  final min = p.last.at.difference(p.first.at).inMinutes;
  if (baja == 0 || min < 10) return null;
  return (e.pct!.v / (baja / min)).round();
}

class ServidorAero {
  final String codigo;
  ServidorAero(this.codigo);
  bool get demo => firebaseUrl.isEmpty;
  Uri _u(String p, [String q = '']) => Uri.parse('$firebaseUrl/g/${Uri.encodeComponent(codigo)}/$p.json$q');

  Future<Map<String, EstadoZona>> leer() async {
    if (demo) return _ejemplo();
    final out = {for (final z in zonasAero) z.id: EstadoZona()};
    final r = await http.get(_u('aero')).timeout(const Duration(seconds: 10));
    if (r.statusCode != 200) throw Exception('HTTP ${r.statusCode}');
    final j = jsonDecode(r.body);
    if (j is Map) {
      for (final z in zonasAero) {
        final m = j[z.id];
        if (m is Map) {
          out[z.id]!
            ..ent = DatoAero.de(m['ent'])
            ..sal = DatoAero.de(m['sal'])
            ..pct = DatoAero.de(m['pct']);
        }
      }
    }
    final desde = DateTime.now().subtract(const Duration(hours: 3)).millisecondsSinceEpoch;
    for (final z in zonasAero) {
      try {
        final h = await http.get(_u('aeroh/${z.id}', '?orderBy=%22at%22&startAt=$desde')).timeout(const Duration(seconds: 10));
        final hj = jsonDecode(h.body);
        if (hj is Map) {
          for (final v in hj.values) {
            if (v is Map && v['k'] is String && v['v'] is num && v['at'] is num) {
              out[z.id]!.hist.add(HistAero(v['k'], (v['v'] as num).toInt(), DateTime.fromMillisecondsSinceEpoch((v['at'] as num).toInt())));
            }
          }
        }
      } catch (_) {}
    }
    return out;
  }

  Future<void> enviar(String zona, Map<String, int> valores, String quien) async {
    if (demo) return;
    for (final e in valores.entries) {
      final a = await http
          .put(_u('aero/$zona/${e.key}'),
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode({'v': e.value, 'who': quien, 'at': {'.sv': 'timestamp'}}))
          .timeout(const Duration(seconds: 10));
      if (a.statusCode != 200) throw Exception('HTTP ${a.statusCode}');
      await http
          .post(_u('aeroh/$zona'),
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode({'k': e.key, 'v': e.value, 'at': {'.sv': 'timestamp'}}))
          .timeout(const Duration(seconds: 10));
    }
  }

  Map<String, EstadoZona> _ejemplo() {
    final ahora = DateTime.now();
    DatoAero d(int v, int min) => DatoAero(v, 'Ejemplo', ahora.subtract(Duration(minutes: min)));
    return {
      't1': EstadoZona()
        ..ent = d(posicionFila(12, true, 30), 4)
        ..sal = d(posicionFila(20, false, 30), 4),
      't2': EstadoZona()
        ..ent = d(posicionFila(6, false, 10), 11)
        ..sal = d(posicionFila(3, false, 10), 11),
      'pa': EstadoZona()..pct = d(75, 6),
    };
  }
}

const _azulAvion = Color(0xFF5FB3FF);
const _naranja = Color(0xFFFF9F43);
const _verde = Color(0xFF4CD08A);
const _rojo = Color(0xFFFF6B6B);

Color _colorNivel(double p) => p < 0.4 ? _verde : (p < 0.7 ? amarillo : _rojo);

class AeropuertoPage extends StatefulWidget {
  final String nombre, codigo;
  const AeropuertoPage({super.key, required this.nombre, required this.codigo});
  @override
  State<AeropuertoPage> createState() => _AeropuertoPageState();
}

class _AeropuertoPageState extends State<AeropuertoPage> {
  late final servidor = ServidorAero(widget.codigo);
  Map<String, EstadoZona> estado = {};
  bool cargando = true, error = false;
  Timer? reloj;

  @override
  void initState() {
    super.initState();
    _cargar();
    reloj = Timer.periodic(const Duration(seconds: 45), (_) => _cargar());
  }

  @override
  void dispose() {
    reloj?.cancel();
    super.dispose();
  }

  Future<void> _cargar() async {
    try {
      final e = await servidor.leer();
      if (!mounted) return;
      setState(() {
        estado = e;
        cargando = false;
        error = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        cargando = false;
        error = true;
      });
    }
  }

  Future<void> _informar() async {
    final ok = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: panel,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (_) => InformarAero(servidor: servidor, nombre: widget.nombre, estado: estado),
    );
    if (ok == true) {
      await _cargar();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Gracias, informado')));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF16181D),
      body: SafeArea(
        child: RefreshIndicator(
          color: amarillo,
          onRefresh: _cargar,
          child: ListView(padding: const EdgeInsets.fromLTRB(18, 24, 18, 24), children: [
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Expanded(
                child: FittedBox(
                  alignment: Alignment.centerLeft,
                  fit: BoxFit.scaleDown,
                  child: Text('Aeropuerto', style: TextStyle(fontSize: 30, fontWeight: FontWeight.w800, height: 1.1)),
                ),
              ),
              if (servidor.demo)
                const Padding(
                  padding: EdgeInsets.only(top: 6),
                  child: Text('Datos de ejemplo', style: TextStyle(color: textoSuave, fontSize: 13, fontWeight: FontWeight.w600)),
                ),
            ]),
            const SizedBox(height: 4),
            Text(error ? 'Sin conexión · desliza hacia abajo para reintentar' : 'Cómo está la parrilla ahora',
                style: const TextStyle(fontSize: 15, color: textoSuave)),
            const SizedBox(height: 16),
            Material(
              color: amarillo,
              borderRadius: BorderRadius.circular(16),
              child: InkWell(
                borderRadius: BorderRadius.circular(16),
                onTap: _informar,
                child: const SizedBox(
                  height: 52,
                  child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                    Icon(Icons.add, color: Colors.black),
                    SizedBox(width: 8),
                    Text('Estoy en la parrilla · informar', style: TextStyle(color: Colors.black, fontSize: 16, fontWeight: FontWeight.w800)),
                  ]),
                ),
              ),
            ),
            const SizedBox(height: 12),
            if (cargando)
              const Padding(padding: EdgeInsets.all(40), child: Center(child: CircularProgressIndicator(color: amarillo)))
            else
              for (final z in zonasAero) _TarjetaZona(z, estado[z.id] ?? EstadoZona()),
          ]),
        ),
      ),
    );
  }
}

class _TarjetaZona extends StatelessWidget {
  final ZonaAero z;
  final EstadoZona e;
  const _TarjetaZona(this.z, this.e);

  @override
  Widget build(BuildContext context) {
    DateTime? ultimo;
    for (final d in [e.ent, e.sal, e.pct]) {
      if (d != null && (ultimo == null || d.at.isAfter(ultimo))) ultimo = d.at;
    }
    final viejo = ultimo != null && DateTime.now().difference(ultimo).inMinutes > 90;

    String grande = '--';
    Color color = gris;
    String linea1 = 'Sin datos todavía';
    String linea2 = 'Sé el primero en informar';
    Widget barra;
    int? espera;
    String esperaTexto;

    if (z.porCuadros) {
      final p = e.pct?.v;
      if (p != null) {
        grande = '$p%';
        color = viejo ? gris : _naranja;
        linea1 = 'llena · ${p ~/ 25} de 4 cuadros';
        linea2 = 'informado por los compañeros';
      }
      barra = Row(children: [
        for (var k = 0; k < 4; k++) ...[
          if (k > 0) const SizedBox(width: 6),
          Expanded(
            child: Container(
              height: 24,
              decoration: BoxDecoration(
                color: p != null && (k + 1) * 25 <= p ? color : const Color(0xFF343843),
                borderRadius: BorderRadius.circular(7),
              ),
            ),
          ),
        ],
      ]);
      espera = esperaCuadros(e);
      esperaTexto = espera == null
          ? 'Pocos datos, informa tú'
          : 'entre ${_dur((espera * 0.75).round())} y ${_dur((espera * 1.25).round())}';
    } else {
      double frac = 0;
      if (e.ent != null && e.sal != null) {
        final oc = huecosOcupados(e.sal!.v, e.ent!.v, z.huecos);
        frac = oc / z.huecos;
        grande = '${(frac * 100).round()}%';
        color = viejo ? gris : _colorNivel(frac);
        final filas = oc / 2;
        linea1 = 'llena · ${filas == filas.roundToDouble() ? filas.toInt() : filas.toString().replaceAll('.', ',')} de ${z.filas} filas';
      }
      if (e.ent != null || e.sal != null) {
        linea2 = [
          if (e.ent != null) 'entra ${nombrePosicion(e.ent!.v, z.filas)}',
          if (e.sal != null) 'sale ${nombrePosicion(e.sal!.v, z.filas)}',
        ].join(' · ');
        if (e.ent == null || e.sal == null) linea1 = 'Falta un dato para el %';
      }
      barra = ClipRRect(
        borderRadius: BorderRadius.circular(99),
        child: Container(
          height: 10,
          color: const Color(0xFF343843),
          alignment: Alignment.centerLeft,
          child: FractionallySizedBox(widthFactor: frac.clamp(0.0, 1.0), child: Container(color: color)),
        ),
      );
      espera = esperaFilas(z, e);
      esperaTexto = espera == null ? 'Pocos datos, informa tú' : _minutos(espera);
    }

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: panel, borderRadius: BorderRadius.circular(16)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Icon(Icons.flight, color: _azulAvion, size: 20),
          const SizedBox(width: 10),
          Expanded(child: Text(z.nombre, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700))),
          if (ultimo != null)
            Text(viejo ? 'dato antiguo · ${_haceMin(ultimo)}' : _haceMin(ultimo),
                style: const TextStyle(fontSize: 12, color: textoSuave)),
        ]),
        const SizedBox(height: 10),
        Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
          SizedBox(
            width: 96,
            child: FittedBox(
              alignment: Alignment.centerLeft,
              fit: BoxFit.scaleDown,
              child: Text(grande, style: TextStyle(fontSize: 38, fontWeight: FontWeight.w800, height: 1, color: color)),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(linea1, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13, color: Colors.white, fontWeight: FontWeight.w600)),
              Text(linea2, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13, color: textoSuave)),
            ]),
          ),
        ]),
        const SizedBox(height: 10),
        barra,
        const SizedBox(height: 10),
        Row(children: [
          const Icon(Icons.schedule, color: textoSuave, size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Text.rich(
              TextSpan(children: [
                if (espera != null) const TextSpan(text: 'Si entras ahora: '),
                TextSpan(text: esperaTexto, style: TextStyle(fontWeight: espera != null ? FontWeight.w700 : FontWeight.w400)),
              ]),
              style: TextStyle(fontSize: 14, color: espera != null ? Colors.white : textoSuave),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ]),
      ]),
    );
  }
}

class InformarAero extends StatefulWidget {
  final ServidorAero servidor;
  final String nombre;
  final Map<String, EstadoZona> estado;
  const InformarAero({super.key, required this.servidor, required this.nombre, required this.estado});
  @override
  State<InformarAero> createState() => _InformarAeroState();
}

class _InformarAeroState extends State<InformarAero> {
  int zona = 0;
  int? entFila, salFila, pct;
  bool entB = false, salB = false, enviando = false;

  ZonaAero get z => zonasAero[zona];

  void _cambiarZona(int i) => setState(() {
        zona = i;
        entFila = salFila = pct = null;
        entB = salB = false;
      });

  /// Al tocar − o + por primera vez, empieza en el último dato conocido.
  (int, bool) _inicio(DatoAero? d) {
    if (d == null) return (1, false);
    final b = d.v > z.filas;
    return (b ? d.v - z.filas : d.v, b);
  }

  void _mover(bool entrada, int paso) => setState(() {
        int? f = entrada ? entFila : salFila;
        if (f == null) {
          final (fi, b) = _inicio(entrada ? widget.estado[z.id]?.ent : widget.estado[z.id]?.sal);
          f = fi;
          if (entrada) {
            entB = b;
          } else {
            salB = b;
          }
        } else {
          f = (f - 1 + paso) % z.filas + 1;
          if (f <= 0) f += z.filas;
        }
        if (entrada) {
          entFila = f;
        } else {
          salFila = f;
        }
      });

  bool get listo => z.porCuadros ? pct != null : (entFila != null || salFila != null);

  Future<void> _enviar() async {
    setState(() => enviando = true);
    final v = <String, int>{
      if (z.porCuadros && pct != null) 'pct': pct!,
      if (!z.porCuadros && entFila != null) 'ent': posicionFila(entFila!, entB, z.filas),
      if (!z.porCuadros && salFila != null) 'sal': posicionFila(salFila!, salB, z.filas),
    };
    try {
      await widget.servidor.enviar(z.id, v, widget.nombre);
      if (mounted) Navigator.pop(context, true);
    } catch (_) {
      if (!mounted) return;
      setState(() => enviando = false);
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('No se pudo enviar. Revisa la conexión.')));
    }
  }

  Widget _seg(List<String> textos, int? elegido, void Function(int) tocar) => Row(children: [
        for (var i = 0; i < textos.length; i++) ...[
          if (i > 0) const SizedBox(width: 6),
          Expanded(
            child: Material(
              color: elegido == i ? amarillo : Colors.transparent,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: BorderSide(color: elegido == i ? amarillo : const Color(0xFF343843)),
              ),
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => tocar(i),
                child: SizedBox(
                  height: 42,
                  child: Center(
                    child: Text(textos[i],
                        style: TextStyle(
                            fontSize: 15, fontWeight: FontWeight.w700, color: elegido == i ? Colors.black : textoSuave)),
                  ),
                ),
              ),
            ),
          ),
        ],
      ]);

  Widget _botonPM(String t, VoidCallback f) => Material(
        color: const Color(0xFF2B2F38),
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: f,
          child: SizedBox(width: 46, height: 46, child: Center(child: Text(t, style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w700)))),
        ),
      );

  Widget _campo(String titulo, String ayuda, bool entrada) {
    final f = entrada ? entFila : salFila;
    final b = entrada ? entB : salB;
    return Column(children: [
      Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(color: const Color(0xFF16181D), borderRadius: BorderRadius.circular(14)),
        child: Row(children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(titulo, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
              Text(ayuda, style: const TextStyle(fontSize: 12, color: textoSuave)),
            ]),
          ),
          _botonPM('−', () => _mover(entrada, -1)),
          SizedBox(
            width: 56,
            child: Text(f == null ? '—' : '$f',
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w800, color: amarillo)),
          ),
          _botonPM('+', () => _mover(entrada, 1)),
        ]),
      ),
      const SizedBox(height: 6),
      _seg(['A', 'B'], f == null ? null : (b ? 1 : 0), (i) {
        if (f == null) _mover(entrada, 0);
        setState(() {
          if (entrada) {
            entB = i == 1;
          } else {
            salB = i == 1;
          }
        });
      }),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(18, 10, 18, 18 + MediaQuery.of(context).viewInsets.bottom),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Center(
              child: Container(
                width: 44,
                height: 5,
                margin: const EdgeInsets.only(bottom: 12),
                decoration: BoxDecoration(color: const Color(0xFF4A4F5C), borderRadius: BorderRadius.circular(3)),
              ),
            ),
            const Text('Informar la parrilla', style: TextStyle(fontSize: 24, fontWeight: FontWeight.w800)),
            const SizedBox(height: 4),
            Text(z.porCuadros ? '¿Cómo de llena está ahora?' : 'Pon lo que sepas. Con uno de los dos ya ayuda.',
                style: const TextStyle(fontSize: 15, color: textoSuave)),
            const SizedBox(height: 12),
            _seg(const ['T1', 'T2', 'Puente Aéreo'], zona, _cambiarZona),
            const SizedBox(height: 14),
            if (z.porCuadros)
              GridView.count(
                crossAxisCount: 2,
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                mainAxisSpacing: 10,
                crossAxisSpacing: 10,
                childAspectRatio: 1.8,
                children: [
                  for (final p in const [25, 50, 75, 100])
                    Material(
                      color: pct == p ? amarillo : const Color(0xFF16181D),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                        side: BorderSide(color: pct == p ? amarillo : const Color(0xFF343843)),
                      ),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(16),
                        onTap: () => setState(() => pct = p),
                        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                          Row(mainAxisSize: MainAxisSize.min, children: [
                            for (var k = 0; k < 4; k++)
                              Container(
                                width: 14,
                                height: 14,
                                margin: const EdgeInsets.symmetric(horizontal: 2),
                                decoration: BoxDecoration(
                                  color: k < p ~/ 25
                                      ? (pct == p ? Colors.black : _naranja)
                                      : (pct == p ? Colors.black26 : const Color(0xFF343843)),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                              ),
                          ]),
                          const SizedBox(height: 8),
                          Text('$p%',
                              style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800, color: pct == p ? Colors.black : Colors.white)),
                        ]),
                      ),
                    ),
                ],
              )
            else ...[
              _campo('Entro en la fila', 'donde te pones tú', true),
              const SizedBox(height: 12),
              _campo('Sale la fila', 'la que sale a la terminal', false),
            ],
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              height: 52,
              child: FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: amarillo,
                  foregroundColor: Colors.black,
                  disabledBackgroundColor: const Color(0xFF343843),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                ),
                onPressed: listo && !enviando ? _enviar : null,
                child: Text(enviando ? 'Enviando…' : 'Enviar', style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

// ───────────────────────── Hoy: cruceros, ferias, conciertos y deporte ─────────────────────────
// assets/cruceros.json: PDF mensuales de "Previsión de cruceros" del Port de Barcelona.
// assets/eventos.json: ferias, congresos, conciertos y fútbol (webs oficiales y de entradas).

class Crucero {
  final String buque, terminal, muelle;
  final int eslora;
  final DateTime entrada, salida;
  Crucero(this.buque, this.eslora, this.entrada, this.salida, this.terminal, this.muelle);

  String get tamano => eslora >= 290 ? 'Grande' : (eslora >= 200 ? 'Mediano' : (eslora > 0 ? 'Pequeño' : ''));
  String get lugar {
    final m = muelle == 'ADOSSAT' ? 'Moll Adossat' : (muelle == 'BARCELONA' ? 'Moll de Barcelona' : muelle);
    return 'Terminal $terminal · $m';
  }
}

List<Crucero> cruceros = [];

Future<void> cargarCruceros() async {
  try {
    final j = jsonDecode(await rootBundle.loadString('assets/cruceros.json')) as List;
    cruceros = [
      for (final c in j)
        Crucero(c['b'], (c['l'] as num).toInt(), DateTime.parse(c['i']), DateTime.parse(c['s']), c['t'], c['m'])
    ];
  } catch (_) {
    cruceros = [];
  }
}

DateTime _soloDia(DateTime d) => DateTime(d.year, d.month, d.day);

/// Cruceros que están en el puerto algún momento de ese día.
List<Crucero> crucerosDelDia(DateTime dia) {
  final d = _soloDia(dia);
  final l = cruceros.where((c) => !_soloDia(c.entrada).isAfter(d) && !_soloDia(c.salida).isBefore(d)).toList();
  l.sort((a, b) {
    final ha = _soloDia(a.entrada) == d ? a.entrada : d;
    final hb = _soloDia(b.entrada) == d ? b.entrada : d;
    return ha.compareTo(hb);
  });
  return l;
}

DateTime? get ultimoDiaCruceros =>
    cruceros.isEmpty ? null : cruceros.map((c) => c.salida).reduce((a, b) => a.isAfter(b) ? a : b);

class Evento {
  final String tipo, nombre, lugar;
  final DateTime desde, hasta;
  final String? hora;
  Evento(this.tipo, this.nombre, this.lugar, this.desde, this.hasta, this.hora);
  String get corto {
    final i = nombre.indexOf(' (');
    return i > 0 ? nombre.substring(0, i) : nombre;
  }
}

List<Evento> eventos = [];

Future<void> cargarEventos() async {
  try {
    final j = jsonDecode(await rootBundle.loadString('assets/eventos.json')) as List;
    eventos = [
      for (final e in j)
        Evento(e['t'], e['n'], e['l'], DateTime.parse(e['d']), DateTime.parse(e['f'] ?? e['d']), e['h'])
    ];
  } catch (_) {
    eventos = [];
  }
}

List<Evento> eventosDelDia(DateTime dia, String tipo) {
  final d = _soloDia(dia);
  final l = eventos.where((e) => e.tipo == tipo && !e.desde.isAfter(d) && !e.hasta.isBefore(d)).toList();
  l.sort((a, b) => (a.hora ?? '99').compareTo(b.hora ?? '99'));
  return l;
}

int totalDelDia(DateTime dia) =>
    crucerosDelDia(dia).length + eventos.where((e) => !e.desde.isAfter(_soloDia(dia)) && !e.hasta.isBefore(_soloDia(dia))).length;

String _hora(DateTime d) => '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
const _diasCortos = ['LUN', 'MAR', 'MIÉ', 'JUE', 'VIE', 'SÁB', 'DOM'];
const _meses = ['enero', 'febrero', 'marzo', 'abril', 'mayo', 'junio', 'julio', 'agosto', 'septiembre', 'octubre', 'noviembre', 'diciembre'];

const _diasCortos2 = ['lun', 'mar', 'mié', 'jue', 'vie', 'sáb', 'dom'];
const _azul = Color(0xFF5AA9F0);
const _rosa = Color(0xFFF0607A);

/// Mantiene el diseño aunque el móvil tenga la letra grande.
Widget letraFija(BuildContext context, Widget child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
          textScaler: MediaQuery.of(context).textScaler.clamp(minScaleFactor: 0.9, maxScaleFactor: 1.0)),
      child: child,
    );

class _FranjaHoy extends StatelessWidget {
  final VoidCallback? onTap;
  const _FranjaHoy({this.onTap});
  @override
  Widget build(BuildContext context) {
    // Hoy, o el próximo día con algo (hasta 7 días).
    var ahora = _soloDia(DateTime.now());
    var etiqueta = 'Hoy';
    for (var i = 0; i < 7; i++) {
      final d = DateTime(ahora.year, ahora.month, ahora.day + i);
      if (totalDelDia(d) > 0) {
        if (i == 1) etiqueta = 'Mañana';
        if (i > 1) etiqueta = 'Próximo: ${_diasCortos2[d.weekday - 1]} ${d.day}';
        ahora = d;
        break;
      }
    }
    final n = crucerosDelDia(ahora).length;
    final partes = <String>[
      if (n > 0) n == 1 ? '1 crucero' : '$n cruceros',
      for (final e in [...eventosDelDia(ahora, 'feria'), ...eventosDelDia(ahora, 'deporte'), ...eventosDelDia(ahora, 'concierto')])
        e.hora != null ? '${e.corto} ${e.hora}' : e.corto,
    ];
    return letraFija(
      context,
      Material(
        color: amarillo,
        borderRadius: BorderRadius.circular(16),
        elevation: 4,
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            child: Row(children: [
              const Icon(Icons.calendar_today_outlined, color: Colors.black, size: 24),
              const SizedBox(width: 12),
              Expanded(
                child: Text.rich(
                  TextSpan(children: [
                    TextSpan(text: etiqueta, style: const TextStyle(fontWeight: FontWeight.w800)),
                    TextSpan(text: ' · ${partes.join(' · ')}'),
                  ]),
                  style: const TextStyle(color: Colors.black, fontSize: 15, height: 1.3),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 6),
              const Icon(Icons.chevron_right, color: Colors.black),
            ]),
          ),
        ),
      ),
    );
  }
}

class HoyPage extends StatefulWidget {
  const HoyPage({super.key});
  @override
  State<HoyPage> createState() => _HoyPageState();
}

class _HoyPageState extends State<HoyPage> {
  int elegido = 0; // 0 = hoy

  @override
  Widget build(BuildContext context) {
    final hoy = _soloDia(DateTime.now());
    final dias = [for (var i = 0; i < 7; i++) DateTime(hoy.year, hoy.month, hoy.day + i)];
    final dia = dias[elegido];
    final barcos = crucerosDelDia(dia);
    final ferias = eventosDelDia(dia, 'feria');
    final otros = [...eventosDelDia(dia, 'deporte'), ...eventosDelDia(dia, 'concierto')]
      ..sort((a, b) => (a.hora ?? '99').compareTo(b.hora ?? '99'));
    final ultimo = ultimoDiaCruceros;
    final sinDatos = ultimo == null || dia.isAfter(_soloDia(ultimo));

    return letraFija(
      context,
      Scaffold(
        backgroundColor: const Color(0xFF16181D),
        body: SafeArea(
          child: ListView(padding: const EdgeInsets.fromLTRB(18, 24, 18, 24), children: [
            const FittedBox(
              alignment: Alignment.centerLeft,
              fit: BoxFit.scaleDown,
              child: Text('Hoy en Barcelona', style: TextStyle(fontSize: 30, fontWeight: FontWeight.w800, height: 1.1)),
            ),
            const SizedBox(height: 4),
            const Text('Dónde va a haber trabajo', style: TextStyle(fontSize: 15, color: textoSuave)),
            const SizedBox(height: 18),
            Row(children: [
              for (var i = 0; i < 7; i++) ...[
                if (i > 0) const SizedBox(width: 6),
                Expanded(child: _DiaBoton(dia: dias[i], elegido: i == elegido, onTap: () => setState(() => elegido = i))),
              ],
            ]),
            const SizedBox(height: 22),
            const _Seccion(Icons.directions_boat_outlined, _azul, 'Cruceros'),
            if (sinDatos)
              const _Aviso('Aún no tenemos la previsión de cruceros de este día.')
            else if (barcos.isEmpty)
              const _Aviso('Este día no hay cruceros en el puerto.')
            else
              for (final c in barcos) _FilaCrucero(c, dia),
            if (ferias.isNotEmpty) ...[
              const SizedBox(height: 10),
              const _Seccion(Icons.work_outline, amarillo, 'Ferias y congresos'),
              for (final e in ferias) _FilaEvento(e, dia),
            ],
            if (otros.isNotEmpty) ...[
              const SizedBox(height: 10),
              const _Seccion(Icons.music_note_outlined, _rosa, 'Conciertos y deporte'),
              for (final e in otros) _FilaEvento(e, dia),
            ],
            const SizedBox(height: 14),
            Text(
              'Cruceros: Port de Barcelona'
              '${ultimo != null ? ' (hasta el ${ultimo.day}/${ultimo.month})' : ''}. '
              'Resto: webs oficiales y de entradas. Pueden cambiar.',
              style: const TextStyle(color: textoSuave, fontSize: 12),
            ),
          ]),
        ),
      ),
    );
  }
}

class _DiaBoton extends StatelessWidget {
  final DateTime dia;
  final bool elegido;
  final VoidCallback onTap;
  const _DiaBoton({required this.dia, required this.elegido, required this.onTap});
  @override
  Widget build(BuildContext context) {
    final hay = totalDelDia(dia) > 0;
    final fg = elegido ? Colors.black : Colors.white;
    return Material(
      color: elegido ? amarillo : panel,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: elegido ? amarillo : const Color(0xFF343843)),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(_diasCortos[dia.weekday - 1],
                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: elegido ? Colors.black : textoSuave)),
            ),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text('${dia.day}', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: fg)),
            ),
            const SizedBox(height: 3),
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(
                color: hay ? (elegido ? Colors.black : amarillo) : Colors.transparent,
                shape: BoxShape.circle,
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

class _Aviso extends StatelessWidget {
  final String texto;
  const _Aviso(this.texto);
  @override
  Widget build(BuildContext context) => Container(
        width: double.infinity,
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(color: panel, borderRadius: BorderRadius.circular(14)),
        child: Text(texto, style: const TextStyle(color: textoSuave, fontSize: 14)),
      );
}

class _Seccion extends StatelessWidget {
  final IconData icono;
  final Color color;
  final String titulo;
  const _Seccion(this.icono, this.color, this.titulo);
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Row(children: [
          Icon(icono, color: color, size: 22),
          const SizedBox(width: 10),
          Text(titulo, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
        ]),
      );
}

/// Tarjeta común: hora a la izquierda, icono de color, título y detalle.
class _Tarjeta2 extends StatelessWidget {
  final String izquierda, titulo, detalle;
  final IconData icono;
  final Color color;
  final VoidCallback onTap;
  const _Tarjeta2({required this.izquierda, required this.titulo, required this.detalle, required this.icono, required this.color, required this.onTap});
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Material(
          color: panel,
          borderRadius: BorderRadius.circular(14),
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              child: Row(children: [
                SizedBox(
                  width: 56,
                  child: FittedBox(
                    alignment: Alignment.centerLeft,
                    fit: BoxFit.scaleDown,
                    child: Text(izquierda, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: amarillo)),
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(color: color.withOpacity(0.18), borderRadius: BorderRadius.circular(10)),
                  child: Icon(icono, color: color, size: 22),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(titulo, maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
                    const SizedBox(height: 2),
                    Text(detalle, maxLines: 2, overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 13, color: textoSuave)),
                  ]),
                ),
              ]),
            ),
          ),
        ),
      );
}

void _mapa(BuildContext context, String q) =>
    abrir(context, Uri.parse('https://www.google.com/maps/search/?api=1&query=${Uri.encodeComponent(q)}'));

class _FilaCrucero extends StatelessWidget {
  final Crucero c;
  final DateTime dia;
  const _FilaCrucero(this.c, this.dia);
  @override
  Widget build(BuildContext context) {
    final llegaHoy = _soloDia(c.entrada) == dia;
    final saleHoy = _soloDia(c.salida) == dia;
    final muelle = c.muelle == 'ADOSSAT' ? 'Moll Adossat' : (c.muelle == 'BARCELONA' ? 'Moll de Barcelona' : c.muelle);
    final sale = saleHoy
        ? 'sale a las ${_hora(c.salida)}'
        : 'sale el ${_diasCortos2[c.salida.weekday - 1]} ${c.salida.day} a las ${_hora(c.salida)}';
    final tam = c.tamano.isNotEmpty ? '${c.tamano} · ' : '';
    return _Tarjeta2(
      izquierda: llegaHoy ? _hora(c.entrada) : 'Ya está',
      titulo: '${c.buque} · Terminal ${c.terminal}',
      detalle: '$tam$muelle · $sale',
      icono: Icons.directions_boat_outlined,
      color: _azul,
      onTap: () => _mapa(context, 'Terminal ${c.terminal} cruceros Port de Barcelona'),
    );
  }
}

class _FilaEvento extends StatelessWidget {
  final Evento e;
  final DateTime dia;
  const _FilaEvento(this.e, this.dia);
  @override
  Widget build(BuildContext context) {
    final varios = e.hasta.isAfter(e.desde);
    final m = e.hasta.month == e.desde.month ? '' : ' ${_meses[e.desde.month - 1].substring(0, 3)}';
    final detalle = varios
        ? '${e.lugar} · del ${e.desde.day}$m al ${e.hasta.day} ${_meses[e.hasta.month - 1].substring(0, 3)}'
        : (e.hora != null ? e.lugar : '${e.lugar} · hora por confirmar');
    final feria = e.tipo == 'feria';
    return _Tarjeta2(
      izquierda: e.hora ?? (varios ? 'Día ${dia.difference(e.desde).inDays + 1}' : '--:--'),
      titulo: e.nombre,
      detalle: detalle,
      icono: feria ? Icons.work_outline : (e.tipo == 'deporte' ? Icons.sports_soccer : Icons.music_note_outlined),
      color: feria ? amarillo : _rosa,
      onTap: () => _mapa(context, '${e.lugar} Barcelona'),
    );
  }
}

// ───────────────────────── Sitios de interés ─────────────────────────
// Datos en assets/sitios.json (negocios reales, información de sus webs).

class Categoria {
  final String id, nombre, icono;
  final Color color;
  Categoria(this.id, this.nombre, this.icono, this.color);
}

class Sitio {
  final String id, nombre, sub, desc, dir, zona, tel, whatsapp, web, horario;
  final List<String> cats;
  final bool taxi;
  Sitio(Map j)
      : id = '${j['id'] ?? ''}',
        nombre = '${j['nombre'] ?? ''}',
        sub = '${j['sub'] ?? ''}',
        desc = '${j['desc'] ?? ''}',
        dir = '${j['dir'] ?? ''}',
        zona = '${j['zona'] ?? ''}',
        tel = '${j['tel'] ?? ''}',
        whatsapp = '${j['whatsapp'] ?? ''}',
        web = '${j['web'] ?? ''}',
        horario = '${j['horario'] ?? ''}',
        cats = [for (final c in (j['cats'] as List? ?? const [])) '$c'],
        taxi = j['taxi'] == true;
}

List<Categoria> categorias = [];
List<Sitio> sitios = [];

Future<void> cargarSitios() async {
  try {
    final j = jsonDecode(await rootBundle.loadString('assets/sitios.json')) as Map;
    categorias = [
      for (final c in (j['categorias'] as List))
        Categoria('${c['id']}', '${c['nombre']}', '${c['icono']}', Color(int.tryParse('${c['color']}') ?? 0xFFFFCF1A)),
    ];
    sitios = [for (final s in (j['sitios'] as List)) if (s is Map) Sitio(s)];
  } catch (_) {}
}

IconData iconoCategoria(String i) => switch (i) {
      'build' => Icons.build_outlined,
      'cleaning' => Icons.cleaning_services_outlined,
      'taxi' => Icons.local_taxi_outlined,
      'fuel' => Icons.local_gas_station_outlined,
      'docs' => Icons.description_outlined,
      'coffee' => Icons.local_cafe_outlined,
      _ => Icons.storefront_outlined,
    };

Future<void> abrir(BuildContext context, Uri uri) async {
  try {
    final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!ok) throw Exception();
  } catch (_) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('No se ha podido abrir.')));
    }
  }
}

String sinAcentos(String t) {
  const a = 'áàäâéèëêíìïîóòöôúùüûñç·';
  const b = 'aaaaeeeeiiiioooouuuunc.';
  final l = t.toLowerCase();
  final out = StringBuffer();
  for (final ch in l.split('')) {
    final i = a.indexOf(ch);
    out.write(i >= 0 ? b[i] : ch);
  }
  return out.toString();
}

class SitiosPage extends StatefulWidget {
  const SitiosPage({super.key});
  @override
  State<SitiosPage> createState() => _SitiosPageState();
}

class _SitiosPageState extends State<SitiosPage> {
  final _q = TextEditingController();
  String q = '';

  List<Sitio> get resultados {
    final palabras = sinAcentos(q).split(' ').where((w) => w.isNotEmpty).toList();
    return sitios.where((s) {
      final t = sinAcentos('${s.nombre} ${s.sub} ${s.desc} ${s.zona} ${s.dir}');
      return palabras.every(t.contains);
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    final buscando = q.trim().isNotEmpty;
    final res = buscando ? resultados : const <Sitio>[];
    return Scaffold(
      backgroundColor: const Color(0xFF16181D),
      body: SafeArea(
        child: ListView(padding: const EdgeInsets.fromLTRB(18, 20, 18, 24), children: [
          const Text('Sitios de interés', style: TextStyle(fontSize: 32, fontWeight: FontWeight.w800, height: 1.1)),
          const SizedBox(height: 4),
          const Text('Talleres y servicios para el taxi', style: TextStyle(fontSize: 15, color: textoSuave)),
          const SizedBox(height: 16),
          TextField(
            controller: _q,
            onChanged: (v) => setState(() => q = v),
            textInputAction: TextInputAction.search,
            decoration: InputDecoration(
              hintText: 'Buscar: baterías, tapicería, taxímetro…',
              prefixIcon: const Icon(Icons.search, color: textoSuave),
              suffixIcon: buscando
                  ? IconButton(
                      tooltip: 'Borrar',
                      icon: const Icon(Icons.close, color: textoSuave),
                      onPressed: () => setState(() {
                        _q.clear();
                        q = '';
                      }),
                    )
                  : null,
              filled: true,
              fillColor: panel,
              enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: const BorderSide(color: Color(0xFF343843))),
              focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: const BorderSide(color: amarillo)),
            ),
          ),
          const SizedBox(height: 16),
          if (buscando) ...[
            Text(res.length == 1 ? '1 resultado' : '${res.length} resultados', style: const TextStyle(color: textoSuave, fontSize: 14)),
            const SizedBox(height: 10),
            if (res.isEmpty)
              const Padding(
                padding: EdgeInsets.only(top: 24),
                child: Text('No hay nada con esa búsqueda. Prueba con otra palabra o mira las categorías.',
                    textAlign: TextAlign.center, style: TextStyle(color: textoSuave, fontSize: 15)),
              ),
            for (final s in res) FilaSitio(s),
          ] else ...[
            GridView.count(
              crossAxisCount: 2,
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              mainAxisSpacing: 12,
              crossAxisSpacing: 12,
              childAspectRatio: 1.0,
              children: [for (final c in categorias) _Tarjeta(c)],
            ),
            const SizedBox(height: 18),
            if (sitios.any((s) => s.taxi)) ...[
              const Text('Especial taxistas', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
              const SizedBox(height: 8),
              for (final s in sitios.where((s) => s.taxi)) FilaSitio(s),
            ],
            const SizedBox(height: 16),
            const Text('Información de las webs de cada negocio. ¿Conoces un sitio que deba estar aquí? Díselo al grupo.',
                style: TextStyle(color: textoSuave, fontSize: 13)),
          ],
        ]),
      ),
    );
  }
}

class _Tarjeta extends StatelessWidget {
  final Categoria c;
  const _Tarjeta(this.c);
  @override
  Widget build(BuildContext context) {
    final n = sitios.where((s) => s.cats.contains(c.id)).length;
    return Material(
      color: panel,
      borderRadius: BorderRadius.circular(18),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => CategoriaPage(c))),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(color: c.color.withOpacity(0.18), borderRadius: BorderRadius.circular(12)),
              child: Icon(iconoCategoria(c.icono), color: c.color),
            ),
            const SizedBox(height: 14),
            Text(c.nombre, maxLines: 2, overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, height: 1.15)),
            const SizedBox(height: 2),
            Text(n == 0 ? 'Próximamente' : (n == 1 ? '1 sitio' : '$n sitios'),
                maxLines: 1,
                style: const TextStyle(fontSize: 13, color: textoSuave)),
          ]),
        ),
      ),
    );
  }
}

class CategoriaPage extends StatefulWidget {
  final Categoria c;
  const CategoriaPage(this.c, {super.key});
  @override
  State<CategoriaPage> createState() => _CategoriaPageState();
}

class _CategoriaPageState extends State<CategoriaPage> {
  String? filtro;
  @override
  Widget build(BuildContext context) {
    final todos = sitios.where((s) => s.cats.contains(widget.c.id)).toList();
    final subs = <String>{for (final s in todos) s.sub}.toList();
    final lista = filtro == null ? todos : todos.where((s) => s.sub == filtro).toList();
    return Scaffold(
      backgroundColor: const Color(0xFF16181D),
      appBar: AppBar(title: Text(widget.c.nombre), backgroundColor: const Color(0xFF16181D)),
      body: todos.isEmpty
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(32),
                child: Text('Aún no hay sitios en esta categoría.\n¿Conoces alguno de confianza? Díselo al grupo.',
                    textAlign: TextAlign.center, style: TextStyle(color: textoSuave, fontSize: 16, height: 1.4)),
              ),
            )
          : ListView(padding: const EdgeInsets.fromLTRB(18, 4, 18, 24), children: [
              if (subs.length > 1)
                SizedBox(
                  height: 44,
                  child: ListView(scrollDirection: Axis.horizontal, children: [
                    _chip('Todos', filtro == null, () => setState(() => filtro = null)),
                    for (final sub in subs) _chip(sub, filtro == sub, () => setState(() => filtro = sub)),
                  ]),
                ),
              const SizedBox(height: 8),
              for (final s in lista) FilaSitio(s),
            ]),
    );
  }

  Widget _chip(String t, bool on, VoidCallback tap) => Padding(
        padding: const EdgeInsets.only(right: 8),
        child: ChoiceChip(
          label: Text(t),
          selected: on,
          onSelected: (_) => tap(),
          selectedColor: amarillo,
          labelStyle: TextStyle(color: on ? Colors.black : Colors.white, fontWeight: FontWeight.w600),
          backgroundColor: const Color(0xFF1F2229),
          showCheckmark: false,
        ),
      );
}

class FilaSitio extends StatelessWidget {
  final Sitio s;
  const FilaSitio(this.s, {super.key});
  @override
  Widget build(BuildContext context) {
    final cat = categorias.firstWhere((c) => s.cats.contains(c.id), orElse: () => Categoria('', '', '', amarillo));
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: panel,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => FichaSitio(s))),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(children: [
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(color: cat.color.withOpacity(0.18), borderRadius: BorderRadius.circular(12)),
                child: Icon(iconoCategoria(cat.icono), color: cat.color),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(s.nombre, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                  Text([s.sub, if (s.zona.isNotEmpty) s.zona].join(' · '),
                      style: const TextStyle(fontSize: 14, color: textoSuave)),
                ]),
              ),
              if (s.taxi)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(color: amarillo, borderRadius: BorderRadius.circular(99)),
                  child: const Text('Taxi', style: TextStyle(color: Colors.black, fontSize: 12, fontWeight: FontWeight.w700)),
                ),
              const Icon(Icons.chevron_right, color: textoSuave),
            ]),
          ),
        ),
      ),
    );
  }
}

class FichaSitio extends StatelessWidget {
  final Sitio s;
  const FichaSitio(this.s, {super.key});

  Widget _dato(IconData i, String t) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(i, size: 20, color: textoSuave),
          const SizedBox(width: 10),
          Expanded(child: Text(t, style: const TextStyle(fontSize: 15, height: 1.35))),
        ]),
      );

  Widget _boton(String t, IconData i, VoidCallback f, {bool principal = false}) => SizedBox(
        height: 52,
        child: FilledButton.icon(
          onPressed: f,
          icon: Icon(i, size: 20),
          label: Text(t, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
          style: FilledButton.styleFrom(
            backgroundColor: principal ? amarillo : const Color(0xFF1F2229),
            foregroundColor: principal ? Colors.black : Colors.white,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final mapa = Uri.https('www.google.com', '/maps/search/', {
      'api': '1',
      'query': s.dir.isNotEmpty ? '${s.nombre}, ${s.dir}' : '${s.nombre} Barcelona',
    });
    return Scaffold(
      backgroundColor: const Color(0xFF16181D),
      appBar: AppBar(backgroundColor: const Color(0xFF16181D)),
      body: ListView(padding: const EdgeInsets.fromLTRB(18, 0, 18, 24), children: [
        Text(s.sub, style: const TextStyle(color: textoSuave, fontSize: 15)),
        const SizedBox(height: 4),
        Text(s.nombre, style: const TextStyle(fontSize: 30, fontWeight: FontWeight.w800, height: 1.1)),
        if (s.taxi) ...[
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerLeft,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(color: amarillo, borderRadius: BorderRadius.circular(99)),
              child: const Text('Servicio especial para taxis',
                  style: TextStyle(color: Colors.black, fontSize: 13, fontWeight: FontWeight.w700)),
            ),
          ),
        ],
        const SizedBox(height: 16),
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(color: panel, borderRadius: BorderRadius.circular(16)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(s.desc, style: const TextStyle(fontSize: 15, height: 1.45, color: Color(0xFFCFD3DC))),
            const SizedBox(height: 14),
            if (s.dir.isNotEmpty) _dato(Icons.place_outlined, s.dir) else if (s.zona.isNotEmpty) _dato(Icons.place_outlined, s.zona),
            if (s.horario.isNotEmpty) _dato(Icons.schedule, s.horario),
            if (s.tel.isNotEmpty) _dato(Icons.call_outlined, s.tel),
          ]),
        ),
        const SizedBox(height: 16),
        Row(children: [
          Expanded(child: _boton('Cómo llegar', Icons.near_me_outlined, () => abrir(context, mapa), principal: true)),
          if (s.tel.isNotEmpty) ...[
            const SizedBox(width: 10),
            Expanded(child: _boton('Llamar', Icons.call_outlined, () => abrir(context, Uri(scheme: 'tel', path: s.tel)))),
          ],
        ]),
        const SizedBox(height: 10),
        Row(children: [
          if (s.whatsapp.isNotEmpty)
            Expanded(
                child: _boton('WhatsApp', Icons.chat_outlined,
                    () => abrir(context, Uri.parse('https://wa.me/34${s.whatsapp}')))),
          if (s.whatsapp.isNotEmpty && s.web.isNotEmpty) const SizedBox(width: 10),
          if (s.web.isNotEmpty)
            Expanded(child: _boton('Web', Icons.language, () => abrir(context, Uri.parse(s.web)))),
        ]),
      ]),
    );
  }
}


// ───────────────────────── Bolsa: Licencias y Trabajo ─────────────────────────
// Trabajo: anuncios gratis entre taxistas (busco taxista / busco taxi).
// Firebase: /g/{sala}/trab/{id}. Los anuncios propios se recuerdan en el móvil (mis_trab_ids).
// Turnos como en la bolsa oficial del AMB: Mañana, Tarde, Noche, Indiferente (+ 24 h).

class BolsaPage extends StatefulWidget {
  const BolsaPage({super.key});
  @override
  State<BolsaPage> createState() => _BolsaPageState();
}

class _BolsaPageState extends State<BolsaPage> {
  int apartado = 0; // 0 = Licencias, 1 = Trabajo

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF16181D),
      body: SafeArea(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 20, 18, 10),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Bolsa', style: TextStyle(fontSize: 30, fontWeight: FontWeight.w800, height: 1.1)),
              const SizedBox(height: 4),
              const Text('Anuncios entre taxistas. Sin intermediarios ni comisiones.',
                  style: TextStyle(color: textoSuave, fontSize: 15, height: 1.4)),
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(4),
                decoration: BoxDecoration(color: const Color(0xFF1F2229), borderRadius: BorderRadius.circular(12)),
                child: Row(children: [
                  for (var i = 0; i < 2; i++)
                    Expanded(
                      child: Material(
                        color: apartado == i ? amarillo : Colors.transparent,
                        borderRadius: BorderRadius.circular(9),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(9),
                          onTap: () => setState(() => apartado = i),
                          child: SizedBox(
                            height: 40,
                            child: Center(
                              child: Text(i == 0 ? 'Licencias' : 'Trabajo',
                                  style: TextStyle(
                                      fontSize: 15, fontWeight: FontWeight.w700, color: apartado == i ? Colors.black : textoSuave)),
                            ),
                          ),
                        ),
                      ),
                    ),
                ]),
              ),
            ]),
          ),
          Expanded(
            child: IndexedStack(index: apartado, children: const [
              LicenciasPage(embebida: true),
              TrabajoPage(),
            ]),
          ),
        ]),
      ),
    );
  }
}

const turnosTrabajo = ['Mañana', 'Tarde', 'Noche', '24 h', 'Indiferente'];

class AnuncioTrabajo {
  final String id, tipo, turno, zona, hora, vehiculo, dias, condiciones, credencial, nombre, tel;
  final bool experiencia;
  final int anios;
  final DateTime fecha;
  final bool mio, ejemplo;
  AnuncioTrabajo({
    required this.id,
    required this.tipo,
    required this.turno,
    this.zona = '',
    this.hora = '',
    this.vehiculo = '',
    this.dias = '',
    this.condiciones = '',
    this.credencial = '',
    required this.nombre,
    required this.tel,
    this.experiencia = false,
    this.anios = 0,
    required this.fecha,
    this.mio = false,
    this.ejemplo = false,
  });

  bool get buscoTaxista => tipo == 'taxista';

  factory AnuncioTrabajo.fromJson(String id, Map j, {bool mio = false}) => AnuncioTrabajo(
        id: id,
        tipo: '${j['tipo'] ?? 'taxista'}',
        turno: '${j['turno'] ?? 'Indiferente'}',
        zona: '${j['zona'] ?? ''}',
        hora: '${j['hora'] ?? ''}',
        vehiculo: '${j['vehiculo'] ?? ''}',
        dias: '${j['dias'] ?? ''}',
        condiciones: '${j['condiciones'] ?? ''}',
        credencial: '${j['credencial'] ?? ''}',
        nombre: '${j['nombre'] ?? ''}',
        tel: '${j['tel'] ?? ''}',
        experiencia: j['exp'] == true,
        anios: (j['anios'] as num?)?.toInt() ?? 0,
        fecha: DateTime.tryParse('${j['fecha'] ?? ''}') ?? DateTime.now(),
        mio: mio,
      );

  Map<String, dynamic> toJson() => {
        'tipo': tipo, 'turno': turno, 'zona': zona, 'hora': hora, 'vehiculo': vehiculo, 'dias': dias,
        'condiciones': condiciones, 'credencial': credencial, 'nombre': nombre, 'tel': tel,
        'exp': experiencia, 'anios': anios, 'fecha': fecha.toIso8601String(),
      };

  String get titulo {
    final t = turno == '24 h' ? 'Taxi 24 h' : (turno == 'Indiferente' ? 'Cualquier turno' : 'Turno de ${turno.toLowerCase()}');
    return zona.isNotEmpty ? '$t · relevo en $zona' : t;
  }

  String get detalle {
    if (buscoTaxista) {
      return [if (vehiculo.isNotEmpty) vehiculo, if (hora.isNotEmpty) 'relevo a las $hora', if (dias.isNotEmpty) dias].join(' · ');
    }
    return [
      experiencia ? (anios > 0 ? '$anios años de experiencia' : 'Con experiencia') : 'Sin experiencia',
      if (credencial.isNotEmpty) 'credencial $credencial',
      if (dias.isNotEmpty) dias,
    ].join(' · ');
  }
}

List<AnuncioTrabajo> _ejemplosTrabajo() => [
      AnuncioTrabajo(
          id: 'ej1', tipo: 'taxista', turno: 'Noche', zona: 'Sants', hora: '18:00', vehiculo: 'Corolla híbrido', dias: 'L a V',
          nombre: 'Jordi', tel: '', fecha: DateTime.now().subtract(const Duration(hours: 3)), ejemplo: true),
      AnuncioTrabajo(
          id: 'ej2', tipo: 'taxi', turno: 'Mañana', zona: 'Eixample', experiencia: true, anios: 8,
          nombre: 'Marta', tel: '', fecha: DateTime.now().subtract(const Duration(days: 1)), ejemplo: true),
    ];

List<AnuncioTrabajo> trabajos = _ejemplosTrabajo();

Future<void> sincronizarTrabajos() async {
  if (!_hayServidor) return;
  final r = await http.get(_uriSala('trab')).timeout(const Duration(seconds: 10));
  if (r.statusCode != 200) return;
  final j = jsonDecode(r.body);
  final mios = _misIds('mis_trab_ids');
  final reales = <AnuncioTrabajo>[];
  if (j is Map) {
    for (final e in j.entries) {
      if (e.value is Map) reales.add(AnuncioTrabajo.fromJson('${e.key}', e.value as Map, mio: mios.contains(e.key)));
    }
  }
  // Los anuncios de más de 60 días se ocultan solos.
  final limite = DateTime.now().subtract(const Duration(days: 60));
  reales.removeWhere((a) => a.fecha.isBefore(limite));
  reales.sort((a, b) => b.fecha.compareTo(a.fecha));
  trabajos = reales.isEmpty ? _ejemplosTrabajo() : reales;
}

class TrabajoPage extends StatefulWidget {
  const TrabajoPage({super.key});
  @override
  State<TrabajoPage> createState() => _TrabajoPageState();
}

class _TrabajoPageState extends State<TrabajoPage> {
  String tipo = 'todos'; // todos | taxista | taxi
  String turno = 'todos';

  @override
  void initState() {
    super.initState();
    _recargar();
  }

  Future<void> _recargar() async {
    try {
      await sincronizarTrabajos();
    } catch (_) {}
    if (mounted) setState(() {});
  }

  Widget _chip(String t, bool on, VoidCallback f) => Expanded(
        child: Material(
          color: on ? amarillo : const Color(0xFF1F2229),
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10), side: BorderSide(color: on ? amarillo : const Color(0xFF343843))),
          child: InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: f,
            child: SizedBox(
              height: 40,
              child: Center(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Text(t, style: TextStyle(color: on ? Colors.black : Colors.white, fontWeight: FontWeight.w700, fontSize: 13)),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

  Widget _fila(List<Widget> c) => Row(children: [
        for (var i = 0; i < c.length; i++) ...[if (i > 0) const SizedBox(width: 6), c[i]],
      ]);

  @override
  Widget build(BuildContext context) {
    final lista = trabajos.where((a) {
      if (tipo != 'todos' && a.tipo != tipo) return false;
      if (turno != 'todos' && a.turno != turno) return false;
      return true;
    }).toList();
    return RefreshIndicator(
      color: amarillo,
      onRefresh: _recargar,
      child: ListView(padding: const EdgeInsets.fromLTRB(18, 4, 18, 24), children: [
        SizedBox(
          height: 52,
          child: FilledButton.icon(
            onPressed: () async {
              final ok = await Navigator.push<bool>(context, MaterialPageRoute(builder: (_) => const PublicarTrabajoPage()));
              if (ok == true) _recargar();
            },
            icon: const Icon(Icons.add),
            label: const Text('Publicar anuncio', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
            style: FilledButton.styleFrom(
                backgroundColor: amarillo, foregroundColor: Colors.black,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16))),
          ),
        ),
        const SizedBox(height: 12),
        _fila([
          _chip('Todos', tipo == 'todos', () => setState(() => tipo = 'todos')),
          _chip('Busco taxista', tipo == 'taxista', () => setState(() => tipo = 'taxista')),
          _chip('Busco taxi', tipo == 'taxi', () => setState(() => tipo = 'taxi')),
        ]),
        const SizedBox(height: 6),
        _fila([
          _chip('Todos', turno == 'todos', () => setState(() => turno = 'todos')),
          _chip('Mañana', turno == 'Mañana', () => setState(() => turno = 'Mañana')),
          _chip('Tarde', turno == 'Tarde', () => setState(() => turno = 'Tarde')),
          _chip('Noche', turno == 'Noche', () => setState(() => turno = 'Noche')),
          _chip('24 h', turno == '24 h', () => setState(() => turno = '24 h')),
        ]),
        if (lista.isEmpty)
          const Padding(
            padding: EdgeInsets.only(top: 28),
            child: Text('Ahora mismo no hay anuncios con estos filtros.',
                textAlign: TextAlign.center, style: TextStyle(color: textoSuave, fontSize: 15)),
          ),
        for (final a in lista) _TarjetaTrabajo(a, onCambio: _recargar),
        const SizedBox(height: 16),
        Center(
          child: TextButton.icon(
            onPressed: () => abrir(context,
                Uri.parse('https://taxi.amb.cat/es/professionals-del-sector/treballar-al-taxi/borsa-de-treball/ofertes-de-treball')),
            icon: const Icon(Icons.open_in_new, size: 18, color: textoSuave),
            label: const Text('Ver también la bolsa oficial del AMB', style: TextStyle(color: textoSuave)),
          ),
        ),
      ]),
    );
  }
}

class _TarjetaTrabajo extends StatelessWidget {
  final AnuncioTrabajo a;
  final VoidCallback onCambio;
  const _TarjetaTrabajo(this.a, {required this.onCambio});
  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Material(
        color: panel,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: () async {
            await Navigator.push(context, MaterialPageRoute(builder: (_) => FichaTrabajo(a)));
            onCambio();
          },
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                  decoration: BoxDecoration(
                      color: a.buscoTaxista ? amarillo : const Color(0xFF2C3E66), borderRadius: BorderRadius.circular(6)),
                  child: Text(a.buscoTaxista ? 'BUSCO TAXISTA' : 'BUSCO TAXI',
                      style: TextStyle(
                          fontSize: 11, fontWeight: FontWeight.w800, color: a.buscoTaxista ? Colors.black : const Color(0xFF9FC0FF))),
                ),
                const Spacer(),
                if (a.ejemplo) const _Etiqueta('EJEMPLO'),
                if (a.mio) const _Etiqueta('TUYO', fondo: amarillo, texto: Colors.black),
              ]),
              const SizedBox(height: 8),
              Text(a.titulo, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
              if (a.detalle.isNotEmpty) ...[
                const SizedBox(height: 3),
                Text(a.detalle, maxLines: 2, overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Color(0xFFCFD3DC), fontSize: 14)),
              ],
              const SizedBox(height: 8),
              Row(children: [
                Expanded(
                  child: Text('${a.nombre.isEmpty ? 'Taxista' : a.nombre} · ${haceCuanto(a.fecha)}',
                      style: const TextStyle(color: textoSuave, fontSize: 13)),
                ),
                const Text('Ver anuncio ›', style: TextStyle(color: amarillo, fontWeight: FontWeight.w700)),
              ]),
            ]),
          ),
        ),
      ),
    );
  }
}

class FichaTrabajo extends StatelessWidget {
  final AnuncioTrabajo a;
  const FichaTrabajo(this.a, {super.key});

  Widget _fila(String k, String v) => Container(
        padding: const EdgeInsets.symmetric(vertical: 10),
        decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: Color(0xFF2F333C)))),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(k, style: const TextStyle(color: textoSuave, fontSize: 15)),
          const SizedBox(width: 16),
          Expanded(
              child: Text(v, textAlign: TextAlign.right, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700))),
        ]),
      );

  @override
  Widget build(BuildContext context) {
    void contacto(Uri u) {
      if (a.ejemplo || a.tel.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Es un anuncio de ejemplo.')));
        return;
      }
      abrir(context, u);
    }

    return Scaffold(
      backgroundColor: const Color(0xFF16181D),
      appBar: AppBar(backgroundColor: const Color(0xFF16181D), title: const Text('Anuncio'), actions: [
        if (a.ejemplo) const Padding(padding: EdgeInsets.only(right: 16), child: Center(child: _Etiqueta('EJEMPLO'))),
      ]),
      body: ListView(padding: const EdgeInsets.fromLTRB(18, 0, 18, 24), children: [
        Text(a.buscoTaxista ? 'Busco taxista' : 'Busco taxi para trabajar', style: const TextStyle(color: textoSuave, fontSize: 15)),
        const SizedBox(height: 4),
        Text(a.titulo, style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w800, height: 1.15)),
        const SizedBox(height: 14),
        Container(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
          decoration: BoxDecoration(color: panel, borderRadius: BorderRadius.circular(16)),
          child: Column(children: [
            _fila('Turno', a.turno),
            if (a.zona.isNotEmpty) _fila('Zona de relevo', a.zona),
            if (a.hora.isNotEmpty) _fila('Hora de relevo', a.hora),
            if (a.vehiculo.isNotEmpty) _fila('Vehículo', a.vehiculo),
            if (a.dias.isNotEmpty) _fila('Días', a.dias),
            if (!a.buscoTaxista) _fila('Experiencia', a.experiencia ? (a.anios > 0 ? '${a.anios} años' : 'Sí') : 'No'),
            if (a.credencial.isNotEmpty) _fila('Credencial', a.credencial),
            if (a.condiciones.isNotEmpty) _fila('Condiciones', a.condiciones),
          ]),
        ),
        const SizedBox(height: 14),
        Text('${a.nombre.isEmpty ? 'Taxista' : a.nombre} · publicado ${haceCuanto(a.fecha)}',
            style: const TextStyle(color: textoSuave, fontSize: 14)),
        const SizedBox(height: 14),
        Row(children: [
          Expanded(
            child: SizedBox(
              height: 52,
              child: FilledButton.icon(
                onPressed: () => contacto(Uri(scheme: 'tel', path: a.tel)),
                icon: const Icon(Icons.call_outlined),
                label: const Text('Llamar', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                style: FilledButton.styleFrom(
                    backgroundColor: amarillo, foregroundColor: Colors.black,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14))),
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: SizedBox(
              height: 52,
              child: FilledButton.icon(
                onPressed: () => contacto(Uri.parse('https://wa.me/34${a.tel.replaceAll(' ', '')}')),
                icon: const Icon(Icons.chat_outlined),
                label: const Text('WhatsApp', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFF1F2229), foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14))),
              ),
            ),
          ),
        ]),
        if (a.mio) ...[
          const SizedBox(height: 10),
          TextButton.icon(
            onPressed: () async {
              try {
                await http.delete(_uriSala('trab/${a.id}')).timeout(const Duration(seconds: 10));
                await _guardarIds('mis_trab_ids', _misIds('mis_trab_ids')..remove(a.id));
              } catch (_) {}
              if (context.mounted) Navigator.pop(context);
            },
            icon: const Icon(Icons.delete_outline, color: Color(0xFFFF8A80)),
            label: const Text('Borrar mi anuncio', style: TextStyle(color: Color(0xFFFF8A80))),
          ),
        ],
        const SizedBox(height: 10),
        const Text('Trato directo entre taxistas. El conductor debe tener su permiso de taxista en regla.',
            style: TextStyle(color: textoSuave, fontSize: 13, height: 1.4)),
      ]),
    );
  }
}

class PublicarTrabajoPage extends StatefulWidget {
  const PublicarTrabajoPage({super.key});
  @override
  State<PublicarTrabajoPage> createState() => _PublicarTrabajoPageState();
}

class _PublicarTrabajoPageState extends State<PublicarTrabajoPage> {
  String tipo = 'taxista';
  String turno = 'Noche';
  bool experiencia = true, enviando = false;
  final zona = TextEditingController(), hora = TextEditingController(), vehiculo = TextEditingController();
  final dias = TextEditingController(), condiciones = TextEditingController(), anios = TextEditingController();
  final credencial = TextEditingController(), nombre = TextEditingController(), tel = TextEditingController();
  String? error;

  Widget _seg(List<String> ops, String actual, void Function(String) f, {List<String>? valores}) => Row(children: [
        for (var i = 0; i < ops.length; i++) ...[
          if (i > 0) const SizedBox(width: 6),
          Expanded(
            child: Material(
              color: (valores?[i] ?? ops[i]) == actual ? amarillo : const Color(0xFF1F2229),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                  side: BorderSide(color: (valores?[i] ?? ops[i]) == actual ? amarillo : const Color(0xFF343843))),
              child: InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () => setState(() => f(valores?[i] ?? ops[i])),
                child: SizedBox(
                  height: 44,
                  child: Center(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: Text(ops[i],
                            style: TextStyle(
                                color: (valores?[i] ?? ops[i]) == actual ? Colors.black : Colors.white,
                                fontWeight: FontWeight.w700)),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ]);

  Widget _etiqueta(String t) => Padding(
        padding: const EdgeInsets.only(top: 14, bottom: 6),
        child: Text(t, style: const TextStyle(color: Color(0xFFB9BFCC), fontSize: 14)),
      );

  Widget _campo(String etiqueta, TextEditingController c, String pista, {bool numero = false}) =>
      Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        _etiqueta(etiqueta),
        TextField(
          controller: c,
          keyboardType: numero ? TextInputType.number : TextInputType.text,
          inputFormatters: numero ? [FilteringTextInputFormatter.digitsOnly] : null,
          decoration: InputDecoration(
            hintText: pista,
            filled: true,
            fillColor: const Color(0xFF1C1E24),
            enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: Color(0xFF343843))),
            focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: amarillo)),
          ),
        ),
      ]);

  Future<void> _publicar() async {
    if (nombre.text.trim().isEmpty || tel.text.trim().length < 9) {
      setState(() => error = 'Pon tu nombre y un teléfono válido.');
      return;
    }
    if (!_hayServidor) {
      setState(() => error = 'Sin conexión con el servidor. Inténtalo más tarde.');
      return;
    }
    setState(() => enviando = true);
    final id = 't${DateTime.now().millisecondsSinceEpoch}';
    final a = AnuncioTrabajo(
      id: id,
      tipo: tipo,
      turno: turno,
      zona: zona.text.trim(),
      hora: tipo == 'taxista' ? hora.text.trim() : '',
      vehiculo: tipo == 'taxista' ? vehiculo.text.trim() : '',
      dias: dias.text.trim(),
      condiciones: condiciones.text.trim(),
      credencial: tipo == 'taxi' ? credencial.text.trim() : '',
      nombre: nombre.text.trim(),
      tel: tel.text.trim(),
      experiencia: tipo == 'taxi' && experiencia,
      anios: tipo == 'taxi' && experiencia ? int.tryParse(anios.text) ?? 0 : 0,
      fecha: DateTime.now(),
    );
    try {
      final r = await http
          .put(_uriSala('trab/$id'), headers: {'Content-Type': 'application/json'}, body: jsonEncode(a.toJson()))
          .timeout(const Duration(seconds: 10));
      if (r.statusCode != 200) throw Exception('HTTP ${r.statusCode}');
      await _guardarIds('mis_trab_ids', _misIds('mis_trab_ids')..add(id));
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Anuncio publicado. Ya lo ven tus compañeros.')));
      Navigator.pop(context, true);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        enviando = false;
        error = 'No se pudo publicar. Revisa la conexión.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final taxista = tipo == 'taxista';
    return Scaffold(
      backgroundColor: const Color(0xFF16181D),
      appBar: AppBar(backgroundColor: const Color(0xFF16181D), title: const Text('Publicar anuncio')),
      body: ListView(padding: const EdgeInsets.fromLTRB(18, 0, 18, 32), children: [
        _etiqueta('¿Qué buscas?'),
        _seg(const ['Busco taxista', 'Busco taxi'], tipo, (v) => tipo = v, valores: const ['taxista', 'taxi']),
        _etiqueta('Turno'),
        _seg(const ['Mañana', 'Tarde', 'Noche'], turno, (v) => turno = v),
        const SizedBox(height: 6),
        _seg(const ['24 h', 'Indiferente'], turno, (v) => turno = v),
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(child: _campo(taxista ? 'Zona de relevo' : 'Zona preferida', zona, 'Ej.: Sants')),
          if (taxista) ...[
            const SizedBox(width: 10),
            Expanded(child: _campo('Hora de relevo', hora, '18:00')),
          ],
        ]),
        if (taxista)
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Expanded(child: _campo('Vehículo', vehiculo, 'Corolla híbrido')),
            const SizedBox(width: 10),
            Expanded(child: _campo('Días', dias, 'L a V')),
          ])
        else ...[
          _etiqueta('Experiencia en el taxi'),
          _seg(const ['Sí', 'No'], experiencia ? 'Sí' : 'No', (v) => experiencia = v == 'Sí'),
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (experiencia) ...[
              Expanded(child: _campo('Años', anios, '8', numero: true)),
              const SizedBox(width: 10),
            ],
            Expanded(child: _campo('Credencial (opcional)', credencial, '74000', numero: true)),
          ]),
          _campo('Días disponibles', dias, 'L a V'),
        ],
        _campo('Condiciones', condiciones, 'Ej.: a porcentaje, fijo, días de fiesta…'),
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(child: _campo('Tu nombre', nombre, 'Jordi')),
          const SizedBox(width: 10),
          Expanded(child: _campo('Teléfono', tel, '6XX XXX XXX', numero: true)),
        ]),
        if (error != null) Padding(padding: const EdgeInsets.only(top: 12), child: Text(error!, style: const TextStyle(color: Color(0xFFFF8A80)))),
        const SizedBox(height: 18),
        SizedBox(
          height: 56,
          child: FilledButton(
            onPressed: enviando ? null : _publicar,
            style: FilledButton.styleFrom(
                backgroundColor: amarillo, foregroundColor: Colors.black,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14))),
            child: Text(enviando ? 'Publicando…' : 'Publicar anuncio', style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
          ),
        ),
        const SizedBox(height: 10),
        const Text('Tu teléfono se verá en el anuncio y puedes borrarlo cuando quieras. Los anuncios se ocultan solos a los 60 días.',
            style: TextStyle(color: textoSuave, fontSize: 13, height: 1.4)),
      ]),
    );
  }
}

// ───────────────────────── Licencias en venta ─────────────────────────
// Anuncios entre taxistas, sin intermediarios. En la demo: ejemplos de assets/licencias.json
// y los anuncios que publiques se guardan solo en este móvil hasta activar el servidor.

const diasSemana = ['Lunes', 'Martes', 'Miércoles', 'Jueves', 'Viernes'];
const diasCorto = ['L', 'M', 'X', 'J', 'V'];

class Licencia {
  final String id, dia, paridad, modelo, nombre, tel, notas;
  final int anio, km, precio;
  final bool pmr, coche, ejemplo, mia;
  final DateTime fecha;
  Licencia({
    required this.id,
    required this.dia,
    required this.paridad,
    required this.modelo,
    required this.nombre,
    required this.tel,
    required this.notas,
    required this.anio,
    required this.km,
    required this.precio,
    required this.pmr,
    required this.coche,
    required this.ejemplo,
    required this.mia,
    required this.fecha,
  });

  factory Licencia.fromJson(Map j, {bool mia = false}) => Licencia(
        id: '${j['id'] ?? ''}',
        dia: '${j['dia'] ?? ''}',
        paridad: '${j['paridad'] ?? ''}',
        modelo: '${j['modelo'] ?? ''}',
        nombre: '${j['nombre'] ?? ''}',
        tel: '${j['tel'] ?? ''}',
        notas: '${j['notas'] ?? ''}',
        anio: (j['anio'] as num?)?.toInt() ?? 0,
        km: (j['km'] as num?)?.toInt() ?? 0,
        precio: (j['precio'] as num?)?.toInt() ?? 0,
        pmr: j['pmr'] == true,
        coche: j['coche'] == true,
        ejemplo: j['ejemplo'] == true,
        mia: mia,
        fecha: DateTime.tryParse('${j['fecha'] ?? ''}') ?? DateTime.now(),
      );

  Map<String, dynamic> toJson() => {
        'id': id, 'dia': dia, 'paridad': paridad, 'modelo': modelo, 'nombre': nombre, 'tel': tel,
        'notas': notas, 'anio': anio, 'km': km, 'precio': precio, 'pmr': pmr, 'coche': coche,
        'fecha': fecha.toIso8601String(),
      };

  String get titulo => '$dia $paridad'.trim();
  String get vehiculo => !coche
      ? 'Sin coche'
      : [if (modelo.isNotEmpty) modelo, if (anio > 0) '$anio', if (km > 0) '${miles(km)} km'].join(' · ');
}

String miles(int n) {
  final s = n.toString();
  final b = StringBuffer();
  for (var i = 0; i < s.length; i++) {
    if (i > 0 && (s.length - i) % 3 == 0) b.write('.');
    b.write(s[i]);
  }
  return b.toString();
}

String haceCuanto(DateTime t) {
  final d = DateTime.now().difference(t);
  if (d.inMinutes < 60) return 'hace un momento';
  if (d.inHours < 24) return 'hace ${d.inHours} h';
  if (d.inDays == 1) return 'hace 1 día';
  if (d.inDays < 7) return 'hace ${d.inDays} días';
  final w = d.inDays ~/ 7;
  return w == 1 ? 'hace 1 semana' : 'hace $w semanas';
}

List<Licencia> licencias = [];
late SharedPreferences _prefsLic;
String salaActual = '';

Uri _uriSala(String p) => Uri.parse('$firebaseUrl/g/${Uri.encodeComponent(salaActual)}/$p.json');
bool get _hayServidor => firebaseUrl.isNotEmpty && salaActual.length >= 6;
Set<String> _misIds(String clave) => (_prefsLic.getStringList(clave) ?? []).toSet();
Future<void> _guardarIds(String clave, Set<String> ids) => _prefsLic.setStringList(clave, ids.toList());

/// Trae las licencias del servidor (las de toda la sala). Los ejemplos solo salen si no hay ninguna real.
Future<void> sincronizarLicencias() async {
  if (!_hayServidor) return;
  final r = await http.get(_uriSala('lic')).timeout(const Duration(seconds: 10));
  if (r.statusCode != 200) return;
  final j = jsonDecode(r.body);
  final mias = _misIds('mis_lic_ids');
  final reales = <Licencia>[];
  if (j is Map) {
    for (final e in j.entries) {
      if (e.value is Map) reales.add(Licencia.fromJson({...(e.value as Map), 'id': e.key}, mia: mias.contains(e.key)));
    }
  }
  reales.sort((a, b) => b.fecha.compareTo(a.fecha));
  final ejemplos = licencias.where((l) => l.ejemplo).toList();
  licencias = reales.isEmpty ? ejemplos : reales;
}

Future<void> cargarLicencias({required SharedPreferences prefs0}) async {
  _prefsLic = prefs0;
  final out = <Licencia>[];
  try {
    final mias = jsonDecode(_prefsLic.getString('mis_licencias') ?? '[]') as List;
    for (final m in mias) {
      if (m is Map) out.add(Licencia.fromJson(m, mia: true));
    }
  } catch (_) {}
  try {
    final j = jsonDecode(await rootBundle.loadString('assets/licencias.json')) as List;
    for (final m in j) {
      if (m is Map) out.add(Licencia.fromJson(m));
    }
  } catch (_) {}
  licencias = out;
}

Future<void> guardarMisLicencias() async {
  final mias = licencias.where((l) => l.mia).map((l) => l.toJson()).toList();
  await _prefsLic.setString('mis_licencias', jsonEncode(mias));
}

class LicenciasPage extends StatefulWidget {
  final bool embebida;
  const LicenciasPage({super.key, this.embebida = false});
  @override
  State<LicenciasPage> createState() => _LicenciasPageState();
}

class _LicenciasPageState extends State<LicenciasPage> {
  String? dia; // null = todos
  String par = 'todos'; // todos | Par | Impar | PMR

  @override
  void initState() {
    super.initState();
    _recargar();
  }

  Future<void> _recargar() async {
    try {
      await sincronizarLicencias();
    } catch (_) {}
    if (mounted) setState(() {});
  }

  List<Licencia> get lista => licencias.where((l) {
        if (dia != null && l.dia != dia) return false;
        if (par == 'PMR') return l.pmr;
        if (par == 'Par' || par == 'Impar') return l.paridad == par;
        return true;
      }).toList();

  Widget _filaChips(List<Widget> c) => Row(children: [
        for (var i = 0; i < c.length; i++) ...[if (i > 0) const SizedBox(width: 6), c[i]],
      ]);

  Widget _chip(String t, bool on, VoidCallback f) => Expanded(
        child: Padding(
          padding: EdgeInsets.zero,
          child: Material(
            color: on ? amarillo : const Color(0xFF1F2229),
            shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
                side: BorderSide(color: on ? amarillo : const Color(0xFF343843))),
            child: InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: f,
              child: SizedBox(
                height: 40,
                child: Center(
                    child: Text(t,
                        style: TextStyle(color: on ? Colors.black : Colors.white, fontWeight: FontWeight.w700, fontSize: 13))),
              ),
            ),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final l = lista;
    return Scaffold(
      backgroundColor: const Color(0xFF16181D),
      body: SafeArea(
        child: RefreshIndicator(
          color: amarillo,
          onRefresh: _recargar,
          child: ListView(padding: EdgeInsets.fromLTRB(18, widget.embebida ? 4 : 20, 18, 24), children: [
          if (!widget.embebida) ...[
            const Text('Licencias en venta', style: TextStyle(fontSize: 30, fontWeight: FontWeight.w800, height: 1.1)),
            const SizedBox(height: 6),
            const Text('Anuncios publicados por los propios taxistas. Trato directo entre compañeros, sin intermediarios ni comisiones.',
                style: TextStyle(color: textoSuave, fontSize: 15, height: 1.4)),
            const SizedBox(height: 16),
          ],
          SizedBox(
            height: 58,
            child: FilledButton.icon(
              onPressed: () async {
                final ok = await Navigator.push<bool>(context, MaterialPageRoute(builder: (_) => const PublicarLicenciaPage()));
                if (ok == true) setState(() {});
              },
              icon: const Icon(Icons.add),
              label: const Text('Publicar mi licencia', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
              style: FilledButton.styleFrom(
                  backgroundColor: amarillo, foregroundColor: Colors.black,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16))),
            ),
          ),
          const SizedBox(height: 14),
          _filaChips([
            _chip('Todos', dia == null, () => setState(() => dia = null)),
            for (var i = 0; i < 5; i++) _chip(diasCorto[i], dia == diasSemana[i], () => setState(() => dia = diasSemana[i])),
          ]),
          const SizedBox(height: 6),
          _filaChips([
            _chip('Par e impar', par == 'todos', () => setState(() => par = 'todos')),
            _chip('Par', par == 'Par', () => setState(() => par = 'Par')),
            _chip('Impar', par == 'Impar', () => setState(() => par = 'Impar')),
            _chip('PMR', par == 'PMR', () => setState(() => par = 'PMR')),
          ]),
          const SizedBox(height: 6),
          if (l.isEmpty)
            const Padding(
              padding: EdgeInsets.only(top: 28),
              child: Text('Ahora mismo no hay licencias con estos filtros.',
                  textAlign: TextAlign.center, style: TextStyle(color: textoSuave, fontSize: 15)),
            ),
          for (final x in l) _TarjetaLicencia(x, onCambio: _recargar),
        ]),
        ),
      ),
    );
  }
}

class _Etiqueta extends StatelessWidget {
  final String t;
  final Color fondo, texto;
  const _Etiqueta(this.t, {this.fondo = Colors.transparent, this.texto = textoSuave});
  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.only(left: 6),
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
        decoration: BoxDecoration(
            color: fondo,
            borderRadius: BorderRadius.circular(6),
            border: fondo == Colors.transparent ? Border.all(color: const Color(0xFF4A4F5C)) : null),
        child: Text(t, style: TextStyle(color: texto, fontSize: 11, fontWeight: FontWeight.w800)),
      );
}

class _TarjetaLicencia extends StatelessWidget {
  final Licencia l;
  final VoidCallback onCambio;
  const _TarjetaLicencia(this.l, {required this.onCambio});
  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Material(
        color: panel,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: () async {
            await Navigator.push(context, MaterialPageRoute(builder: (_) => FichaLicencia(l)));
            onCambio();
          },
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Expanded(child: Text(l.titulo, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800))),
                if (l.pmr) const _Etiqueta('PMR', fondo: Color(0xFF2C3E66), texto: Color(0xFF9FC0FF)),
                if (l.ejemplo) const _Etiqueta('EJEMPLO'),
                if (l.mia) const _Etiqueta('TUYO', fondo: amarillo, texto: Colors.black),
              ]),
              const SizedBox(height: 6),
              Text(l.vehiculo, style: const TextStyle(color: Color(0xFFCFD3DC), fontSize: 14)),
              const SizedBox(height: 10),
              Row(children: [
                Expanded(
                    child: Text('${miles(l.precio)} €',
                        style: const TextStyle(color: amarillo, fontSize: 22, fontWeight: FontWeight.w800))),
                const Text('Ver anuncio ›', style: TextStyle(color: amarillo, fontWeight: FontWeight.w700)),
              ]),
              const SizedBox(height: 4),
              Text('${l.nombre.isEmpty ? 'Taxista' : l.nombre} · ${haceCuanto(l.fecha)}',
                  style: const TextStyle(color: textoSuave, fontSize: 13)),
            ]),
          ),
        ),
      ),
    );
  }
}

class FichaLicencia extends StatelessWidget {
  final Licencia l;
  const FichaLicencia(this.l, {super.key});

  Widget _fila(String a, String b, {Color? color}) => Container(
        padding: const EdgeInsets.symmetric(vertical: 10),
        decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: Color(0xFF2F333C)))),
        child: Row(children: [
          Text(a, style: const TextStyle(color: textoSuave, fontSize: 15)),
          const Spacer(),
          Flexible(
              child: Text(b,
                  textAlign: TextAlign.right,
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: color ?? Colors.white))),
        ]),
      );

  @override
  Widget build(BuildContext context) {
    void contacto(Uri u) {
      if (l.ejemplo || l.tel.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Es un anuncio de ejemplo.')));
        return;
      }
      abrir(context, u);
    }

    return Scaffold(
      backgroundColor: const Color(0xFF16181D),
      appBar: AppBar(backgroundColor: const Color(0xFF16181D), title: const Text('Anuncio'), actions: [
        if (l.ejemplo) const Padding(padding: EdgeInsets.only(right: 16), child: Center(child: _Etiqueta('EJEMPLO'))),
      ]),
      body: ListView(padding: const EdgeInsets.fromLTRB(18, 0, 18, 24), children: [
        const Text('Día de fiesta', style: TextStyle(color: textoSuave, fontSize: 15)),
        const SizedBox(height: 4),
        Text(l.titulo, style: const TextStyle(fontSize: 30, fontWeight: FontWeight.w800, height: 1.1)),
        const SizedBox(height: 14),
        Container(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
          decoration: BoxDecoration(color: panel, borderRadius: BorderRadius.circular(16)),
          child: Column(children: [
            _fila('Precio', '${miles(l.precio)} €', color: amarillo),
            if (l.coche) ...[
              if (l.modelo.isNotEmpty) _fila('Modelo', l.modelo),
              if (l.anio > 0) _fila('Año', '${l.anio}'),
              if (l.km > 0) _fila('Kilómetros', miles(l.km)),
            ] else
              _fila('Vehículo', 'Sin coche'),
            _fila('Tipo', l.pmr ? 'PMR' : 'Estándar (no PMR)'),
          ]),
        ),
        const SizedBox(height: 14),
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(color: panel, borderRadius: BorderRadius.circular(16)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Vendedor: ${l.nombre.isEmpty ? 'Taxista' : l.nombre}', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
            const SizedBox(height: 4),
            Text(['Publicado ${haceCuanto(l.fecha)}', if (l.notas.isNotEmpty) l.notas].join(' · '),
                style: const TextStyle(color: Color(0xFFCFD3DC), fontSize: 14, height: 1.4)),
          ]),
        ),
        const SizedBox(height: 14),
        Row(children: [
          Expanded(
            child: SizedBox(
              height: 52,
              child: FilledButton.icon(
                onPressed: () => contacto(Uri(scheme: 'tel', path: l.tel)),
                icon: const Icon(Icons.call_outlined),
                label: const Text('Llamar', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                style: FilledButton.styleFrom(
                    backgroundColor: amarillo, foregroundColor: Colors.black,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14))),
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: SizedBox(
              height: 52,
              child: FilledButton.icon(
                onPressed: () => contacto(Uri.parse('https://wa.me/34${l.tel.replaceAll(' ', '')}')),
                icon: const Icon(Icons.chat_outlined),
                label: const Text('WhatsApp', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFF1F2229), foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14))),
              ),
            ),
          ),
        ]),
        if (l.mia) ...[
          const SizedBox(height: 10),
          TextButton.icon(
            onPressed: () async {
              licencias.removeWhere((x) => x.id == l.id);
              await guardarMisLicencias();
              if (_hayServidor) {
                try {
                  await http.delete(_uriSala('lic/${l.id}')).timeout(const Duration(seconds: 10));
                } catch (_) {}
              }
              if (context.mounted) Navigator.pop(context);
            },
            icon: const Icon(Icons.delete_outline, color: Color(0xFFFF8A80)),
            label: const Text('Borrar mi anuncio', style: TextStyle(color: Color(0xFFFF8A80))),
          ),
        ],
        const SizedBox(height: 10),
        const Text('Trato directo entre taxistas. Antes de pagar nada, revisa la documentación de la licencia con tu gestoría.',
            style: TextStyle(color: textoSuave, fontSize: 13, height: 1.4)),
      ]),
    );
  }
}

class PublicarLicenciaPage extends StatefulWidget {
  const PublicarLicenciaPage({super.key});
  @override
  State<PublicarLicenciaPage> createState() => _PublicarLicenciaPageState();
}

class _PublicarLicenciaPageState extends State<PublicarLicenciaPage> {
  String? dia;
  String paridad = 'Par';
  bool pmr = false, coche = true;
  final modelo = TextEditingController(), anio = TextEditingController(), km = TextEditingController();
  final precio = TextEditingController(), nombre = TextEditingController(), tel = TextEditingController();
  String? error;

  Widget _seg(List<String> ops, String actual, void Function(String) f) => Row(children: [
        for (var i = 0; i < ops.length; i++) ...[if (i > 0) const SizedBox(width: 6), _opcion(ops[i], actual, f)],
      ]);

  Widget _opcion(String o, String actual, void Function(String) f) => Expanded(
            child: Padding(
              padding: EdgeInsets.zero,
              child: Material(
                color: o == actual ? amarillo : const Color(0xFF1F2229),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                    side: BorderSide(color: o == actual ? amarillo : const Color(0xFF343843))),
                child: InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: () => setState(() => f(o)),
                  child: SizedBox(
                    height: 46,
                    child: Center(
                        child: Text(o,
                            style: TextStyle(
                                color: o == actual ? Colors.black : Colors.white, fontWeight: FontWeight.w700))),
                  ),
                ),
              ),
            ),
          );

  Widget _campo(String etiqueta, TextEditingController c, String pista, {bool numero = false, bool activo = true}) =>
      Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const SizedBox(height: 12),
        Text(etiqueta, style: const TextStyle(color: Color(0xFFB9BFCC), fontSize: 14)),
        const SizedBox(height: 6),
        TextField(
          controller: c,
          enabled: activo,
          keyboardType: numero ? TextInputType.number : TextInputType.text,
          inputFormatters: numero ? [FilteringTextInputFormatter.digitsOnly] : null,
          decoration: InputDecoration(
            hintText: pista,
            filled: true,
            fillColor: const Color(0xFF1C1E24),
            enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: Color(0xFF343843))),
            disabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: Color(0xFF26282E))),
            focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: amarillo)),
          ),
        ),
      ]);

  Future<void> _publicar() async {
    final p = int.tryParse(precio.text) ?? 0;
    if (dia == null || p <= 0 || nombre.text.trim().isEmpty || tel.text.trim().length < 9) {
      setState(() => error = 'Rellena el día de fiesta, el precio, tu nombre y un teléfono válido.');
      return;
    }
    final l = Licencia(
      id: 'm${DateTime.now().millisecondsSinceEpoch}',
      dia: dia!,
      paridad: paridad,
      modelo: coche ? modelo.text.trim() : '',
      nombre: nombre.text.trim(),
      tel: tel.text.trim(),
      notas: '',
      anio: coche ? int.tryParse(anio.text) ?? 0 : 0,
      km: coche ? int.tryParse(km.text) ?? 0 : 0,
      precio: p,
      pmr: pmr,
      coche: coche,
      ejemplo: false,
      mia: true,
      fecha: DateTime.now(),
    );
    var compartido = false;
    if (_hayServidor) {
      try {
        final r = await http
            .put(_uriSala('lic/${l.id}'), headers: {'Content-Type': 'application/json'}, body: jsonEncode(l.toJson()))
            .timeout(const Duration(seconds: 10));
        if (r.statusCode == 200) {
          compartido = true;
          await _guardarIds('mis_lic_ids', _misIds('mis_lic_ids')..add(l.id));
          await sincronizarLicencias();
        }
      } catch (_) {}
    }
    if (!compartido) {
      licencias.insert(0, l);
      await guardarMisLicencias();
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(compartido ? 'Anuncio publicado. Ya lo ven tus compañeros.' : 'Sin conexión: de momento solo se ve en tu móvil.')));
    Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF16181D),
      appBar: AppBar(backgroundColor: const Color(0xFF16181D), title: const Text('Publicar mi licencia')),
      body: ListView(padding: const EdgeInsets.fromLTRB(18, 0, 18, 32), children: [
        const Padding(
          padding: EdgeInsets.zero,
          child: Text('Tu anuncio lo verán los taxistas del grupo y te contactarán directamente.',
              style: TextStyle(color: textoSuave, fontSize: 15, height: 1.4)),
        ),
        const SizedBox(height: 14),
        const Padding(padding: EdgeInsets.zero, child: Text('Día de fiesta', style: TextStyle(color: Color(0xFFB9BFCC)))),
        const SizedBox(height: 6),
        _seg(diasCorto, dia == null ? '' : diasCorto[diasSemana.indexOf(dia!)], (o) => dia = diasSemana[diasCorto.indexOf(o)]),
        const SizedBox(height: 6),
        _seg(const ['Par', 'Impar'], paridad, (o) => paridad = o),
        const SizedBox(height: 14),
        const Padding(padding: EdgeInsets.zero, child: Text('Tipo y coche', style: TextStyle(color: Color(0xFFB9BFCC)))),
        const SizedBox(height: 6),
        _seg(const ['Estándar', 'PMR'], pmr ? 'PMR' : 'Estándar', (o) => pmr = o == 'PMR'),
        const SizedBox(height: 6),
        _seg(const ['Con coche', 'Sin coche'], coche ? 'Con coche' : 'Sin coche', (o) => coche = o == 'Con coche'),
        Padding(
          padding: EdgeInsets.zero,
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(flex: 3, child: _campo('Modelo del vehículo', modelo, 'Ej.: Toyota Corolla', activo: coche)),
              const SizedBox(width: 10),
              Expanded(flex: 2, child: _campo('Año', anio, '2021', numero: true, activo: coche)),
            ]),
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(child: _campo('Kilómetros', km, '280000', numero: true, activo: coche)),
              const SizedBox(width: 10),
              Expanded(child: _campo('Precio (€)', precio, '160000', numero: true)),
            ]),
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(child: _campo('Tu nombre', nombre, 'Jordi')),
              const SizedBox(width: 10),
              Expanded(child: _campo('Teléfono', tel, '6XX XXX XXX', numero: true)),
            ]),
            if (error != null) Padding(padding: const EdgeInsets.only(top: 12), child: Text(error!, style: const TextStyle(color: Color(0xFFFF8A80)))),
            const SizedBox(height: 18),
            SizedBox(
              height: 56,
              child: FilledButton(
                onPressed: _publicar,
                style: FilledButton.styleFrom(
                    backgroundColor: amarillo, foregroundColor: Colors.black,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14))),
                child: const Text('Publicar anuncio', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
              ),
            ),
            const SizedBox(height: 10),
            const Text('Tu teléfono se verá en el anuncio. Puedes borrarlo cuando quieras.',
                style: TextStyle(color: textoSuave, fontSize: 13)),
          ]),
        ),
      ]),
    );
  }
}
