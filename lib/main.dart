import 'dart:io';
import 'dart:convert';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:nsd/nsd.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
import 'package:permission_handler/permission_handler.dart';

void main() => runApp(const SyncApp());

class SyncApp extends StatelessWidget {
  const SyncApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'SyncApp',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF007AFF)),
        useMaterial3: true,
      ),
      home: const MainScreen(),
    );
  }
}

class MainScreen extends StatefulWidget {
  const MainScreen({super.key});

  @override
  State<MainScreen> createState() => _MainScreenState();
}

class _MainScreenState extends State<MainScreen> {
  HttpServer? _servidor;
  Registration? _registroMdns;
  Discovery? _descubrimiento;
  List<Service> _dispositivosEnRed = [];
  bool _buscando = false;

  String _miNombre = '';
  String _miPin = '1234';
  String _rutaDescarga = ''; 
  List<String> _nombresVinculados = [];

  // ==========================================
  // NUEVO SISTEMA DE PROGRESO MÚLTIPLE
  // ==========================================
  // Usamos Mapas para rastrear múltiples transferencias a la vez
  final Map<String, double?> _progresosArchivos = {}; 
  final Map<String, String> _nombresArchivos = {};
  final Map<String, int> _bytesRecibidosPorLote = {};
  final Map<String, List<String>> _apksPorLote = {};

  final String _tipoServicio = '_syncapp._tcp';
  final int _puerto = 8080;

  @override
  void initState() {
    super.initState();
    _configurarApp();
  }

  @override
  void dispose() {
    _servidor?.close();
    if (_registroMdns != null) unregister(_registroMdns!);
    if (_descubrimiento != null) stopDiscovery(_descubrimiento!);
    super.dispose();
  }

  Future<void> _configurarApp() async {
    if (Platform.isAndroid) {
      if (await Permission.manageExternalStorage.isDenied) {
        await Permission.manageExternalStorage.request();
      }
      // Por si acaso estás probando en Android 10 o menor:
      if (await Permission.storage.isDenied) {
        await Permission.storage.request();
      }
    }
    final prefs = await SharedPreferences.getInstance();
    
    String defaultPath = '';
    if (Platform.isAndroid) {
      defaultPath = '/storage/emulated/0/Download';
    } else {
      defaultPath = (await getApplicationDocumentsDirectory()).path;
    }

    setState(() {
      _miNombre = prefs.getString('mi_nombre') ?? 'Dispositivo_${Platform.operatingSystem}';
      _miPin = prefs.getString('mi_pin') ?? '1234';
      _nombresVinculados = prefs.getStringList('vinculados') ?? [];
      _rutaDescarga = prefs.getString('ruta_descarga') ?? defaultPath;
    });

    if (!prefs.containsKey('mi_nombre')) {
      await prefs.setString('mi_nombre', _miNombre);
      await prefs.setString('mi_pin', _miPin);
    }

    await _iniciarServidor();
    _iniciarBusqueda();
  }

  Future<void> _apagarAntenaYSalir() async {
  // Cerramos servidor y mDNS
  await _servidor?.close();
  if (_registroMdns != null) await unregister(_registroMdns!);
  if (_descubrimiento != null) await stopDiscovery(_descubrimiento!);
  
  // Cerramos la app en Android
  SystemNavigator.pop();
}

  Future<void> _seleccionarCarpeta() async {
    String? selectedDirectory = await FilePicker.getDirectoryPath();

    if (selectedDirectory != null) {
      final prefs = await SharedPreferences.getInstance();
      setState(() {
        _rutaDescarga = selectedDirectory;
      });
      await prefs.setString('ruta_descarga', selectedDirectory);
      _notificar('Carpeta de destino actualizada');
    }
  }

  Future<String?> _obtenerMiIpLocal() async {
    try {
      final interfaces = await NetworkInterface.list(type: InternetAddressType.IPv4, includeLinkLocal: false);
      for (var interfaz in interfaces) {
        for (var direccion in interfaz.addresses) {
          if (!direccion.isLoopback) return direccion.address;
        }
      }
    } catch (e) {
      debugPrint("Error IP: $e");
    }
    return null;
  }

  void _dispararInstaladorConRetraso(String ruta, String nombre) {
  // Le damos 500ms para asegurar que el SO ha liberado totalmente el archivo
  Future.delayed(const Duration(milliseconds: 500), () {
    if (mounted) {
      _preguntarInstalacionApk(ruta, nombre);
    }
  });
}

  Future<void> _iniciarServidor() async {
    try {
      _servidor = await HttpServer.bind(InternetAddress.anyIPv4, _puerto);
      
      String? miIp = await _obtenerMiIpLocal();
      Map<String, Uint8List> txt = {};
      if (miIp != null) txt['ip'] = Uint8List.fromList(utf8.encode(miIp));

      _registroMdns = await register(
        Service(name: _miNombre, type: _tipoServicio, port: _puerto, txt: txt),
      );

      _servidor!.listen((HttpRequest peticion) async {
        final path = peticion.uri.path;

        if (peticion.method == 'POST') {
          if (path == '/vincular') {
            String body = await utf8.decoder.bind(peticion).join();
            var datos = jsonDecode(body);
            if (datos['pin'] == _miPin) {
              await _guardarVinculo(datos['nombre']);
              peticion.response..statusCode = HttpStatus.ok..write('OK')..close();
            } else {
              peticion.response..statusCode = HttpStatus.unauthorized..close();
            }
          }
          else if (path == '/enviar') {
            String nombre = peticion.headers.value('x-file-name') ?? 'file_${DateTime.now().millisecondsSinceEpoch}';
            
            String? batchId = peticion.headers.value('x-batch-id');
            String? batchTotalStr = peticion.headers.value('x-batch-total-bytes');

            try {
              final archivo = File('$_rutaDescarga/$nombre');
              var sink = archivo.openWrite();

              if (batchId != null && batchTotalStr != null) {
              // --- LÓGICA DE LOTE ---
              int totalBytesGlobales = int.parse(batchTotalStr);
              _bytesRecibidosPorLote.putIfAbsent(batchId, () => 0);
              // Inicializamos la lista de APKs para este lote
              _apksPorLote.putIfAbsent(batchId, () => []);

              setState(() {
                _nombresArchivos[batchId] = 'Recibiendo: $nombre (Lote)';
              });

              await for (var chunk in peticion) {
                sink.add(chunk);
                _bytesRecibidosPorLote[batchId] = _bytesRecibidosPorLote[batchId]! + chunk.length;
                if (totalBytesGlobales > 0) {
                  setState(() => _progresosArchivos[batchId] = _bytesRecibidosPorLote[batchId]! / totalBytesGlobales);
                }
              }

              await sink.close(); 
              peticion.response..statusCode = HttpStatus.ok..close();

              // NUEVO: En lugar de disparar el instalador aquí, solo guardamos el nombre si es un APK
              if (Platform.isAndroid && nombre.toLowerCase().endsWith('.apk')) {
                _apksPorLote[batchId]!.add(nombre);
              }

              // ¿Terminó de recibir TODO el lote?
              if (_bytesRecibidosPorLote[batchId]! >= totalBytesGlobales) {
                
                // --- EVALUACIÓN DE APKS AL TERMINAR ---
                List<String> apksRecibidos = _apksPorLote[batchId] ?? [];
                
                if (apksRecibidos.length == 1) {
                  // Caso ideal: Solo un instalador en todo el lote
                  _dispararInstaladorConRetraso('$_rutaDescarga/${apksRecibidos.first}', apksRecibidos.first);
                } else if (apksRecibidos.length > 1) {
                  // Caso múltiple: Evitamos saturar a Android
                  _notificar('Se recibieron ${apksRecibidos.length} instaladores. Búscalos en la carpeta de destino.');
                } else {
                  // Archivos normales
                  _notificar('Lote guardado en: $_rutaDescarga');
                }

                // Limpieza total
                setState(() {
                  _nombresArchivos.remove(batchId);
                  _progresosArchivos.remove(batchId);
                  _bytesRecibidosPorLote.remove(batchId);
                  _apksPorLote.remove(batchId);
                });
              }
            } else {
                // --- MODO INDIVIDUAL ---
                String idTransaccion = 'rx_${DateTime.now().millisecondsSinceEpoch}_$nombre';
                int totalBytes = peticion.contentLength; 
                int bytesRecibidos = 0;

                setState(() {
                  _nombresArchivos[idTransaccion] = 'Recibiendo: $nombre';
                  _progresosArchivos[idTransaccion] = 0.0;
                });

                await for (var chunk in peticion) {
                  sink.add(chunk);
                  bytesRecibidos += chunk.length;
                  if (totalBytes > 0) {
                    setState(() => _progresosArchivos[idTransaccion] = bytesRecibidos / totalBytes);
                  }
                }

                await sink.close();
                peticion.response..statusCode = HttpStatus.ok..close();
                _notificar('Archivo guardado en: $_rutaDescarga');

                if (Platform.isAndroid && nombre.toLowerCase().endsWith('.apk')) {
                  _dispararInstaladorConRetraso('$_rutaDescarga/$nombre', nombre);
                }
                
                setState(() {
                  _nombresArchivos.remove(idTransaccion);
                  _progresosArchivos.remove(idTransaccion);
                });
              }
            } catch (e) {
              peticion.response..statusCode = HttpStatus.internalServerError..close();
              _notificar('Error al recibir archivo');
              
              // LO QUE FALTABA: Limpieza de emergencia para el Batch ID
              if (batchId != null) {
                setState(() {
                  _nombresArchivos.remove(batchId);
                  _progresosArchivos.remove(batchId);
                  _bytesRecibidosPorLote.remove(batchId);
                });
              }
            }
          }
        } 
        else if (peticion.method == 'GET') {
          if (path == '/archivos') {
            final dir = Directory(_rutaDescarga);
            if (!dir.existsSync()) dir.createSync(recursive: true);
            
            final lista = dir.listSync()
                .whereType<File>()
                .map((f) => f.path.split(Platform.pathSeparator).last)
                .toList();
            peticion.response..headers.contentType = ContentType.json..write(jsonEncode(lista))..close();
          }
          else if (path == '/descargar') {
            final nombre = peticion.uri.queryParameters['file'];
            final archivo = File('$_rutaDescarga/$nombre');
            if (await archivo.exists()) {
              // Le decimos al cliente exactamente cuántos bytes va a recibir
              peticion.response.contentLength = await archivo.length(); 
              await archivo.openRead().pipe(peticion.response);
            } else {
              peticion.response..statusCode = HttpStatus.notFound..close();
            }
          }
        }
      });
    } catch (e) {
      debugPrint("Error Servidor: $e");
    }
  }

  String? _extraerIpSegura(Service dispositivo) {
    final listaIpv4 = dispositivo.addresses?.where((a) => a.type == InternetAddressType.IPv4).toList() ?? [];
    if (listaIpv4.isNotEmpty) return listaIpv4.first.address;
    if (dispositivo.txt != null && dispositivo.txt!.containsKey('ip')) {
      return utf8.decode(dispositivo.txt!['ip']!);
    }
    return null;
  }

  Future<void> _vincular(Service dispositivo) async {
    final ip = _extraerIpSegura(dispositivo);
    if (ip == null) {
      _notificar('No se pudo resolver la IP del dispositivo.');
      return;
    }

    String? pinIngresado = await _mostrarDialogoPin();
    if (pinIngresado == null) return;

    HttpClient cliente = HttpClient()..connectionTimeout = const Duration(seconds: 5);

    try {
      HttpClientRequest req = await cliente.post(ip, dispositivo.port!, '/vincular');
      req.write(jsonEncode({'nombre': _miNombre, 'pin': pinIngresado}));
      HttpClientResponse res = await req.close();

      if (res.statusCode == HttpStatus.ok) {
        await _guardarVinculo(dispositivo.name!);
        _notificar('¡Vinculado con éxito!');
      } else {
        _notificar('PIN incorrecto');
      }
    } catch (e) {
      _notificar('Error de conexión');
    }
  }

 Future<void> _enviarArchivos(Service dispositivo) async {
    final ip = _extraerIpSegura(dispositivo);
    if (ip == null) {
      _notificar('Conexión no lista. Espera un momento.');
      return;
    }

    FilePickerResult? resultado = await FilePicker.pickFiles(
      allowMultiple: true, 
      type: FileType.any, 
    );
    if (resultado == null || resultado.files.isEmpty) return;

    // 1. Calcular el peso total de todos los archivos
    int totalBytesGlobales = 0;
    for (var f in resultado.files) {
      totalBytesGlobales += f.size;
    }

    int cantidadArchivos = resultado.files.length;
    String batchId = 'tx_batch_${DateTime.now().millisecondsSinceEpoch}';
    
    // 2. Registrar una sola barra de progreso para el lote
    setState(() {
      _nombresArchivos[batchId] = 'Enviando $cantidadArchivos archivo(s)...';
      _progresosArchivos[batchId] = 0.0;
    });

    int bytesEnviadosGlobales = 0;
    int ultimoPorcentaje = -1;

    try {
      for (var pFile in resultado.files) {
        if (pFile.path == null) continue;
        
        HttpClientRequest req = await HttpClient().post(ip, dispositivo.port!, '/enviar');
        req.headers.add('x-file-name', pFile.name);
        
        // AGREGAMOS LOS NUEVOS ENCABEZADOS AQUÍ:
        req.headers.add('x-batch-id', batchId); 
        req.headers.add('x-batch-total-bytes', totalBytesGlobales.toString());
        
        req.contentLength = pFile.size; 
        
        await for (var chunk in File(pFile.path!).openRead()) {
          req.add(chunk);
          await req.flush(); 
          
          bytesEnviadosGlobales += chunk.length;
          
          // Calcular el porcentaje en base al total de TODOS los archivos
          int porcentaje = ((bytesEnviadosGlobales / totalBytesGlobales) * 100).toInt();
          if (porcentaje > ultimoPorcentaje) {
            setState(() => _progresosArchivos[batchId] = bytesEnviadosGlobales / totalBytesGlobales);
            ultimoPorcentaje = porcentaje;
          }
        }
        await req.close();
      }
      // 4. Una sola notificación al terminar
      _notificar('Se enviaron $cantidadArchivos archivo(s) correctamente');
    } catch (e) {
      _notificar('Ocurrió un error durante el envío múltiple');
    } finally {
      setState(() {
        _nombresArchivos.remove(batchId);
        _progresosArchivos.remove(batchId);
      });
    }
  }

  Future<void> _explorarRemoto(Service dispositivo) async {
    final ip = _extraerIpSegura(dispositivo);
    if (ip == null) {
      _notificar('Conexión no lista para explorar.');
      return;
    }

    try {
      HttpClientRequest req = await HttpClient().get(ip, dispositivo.port!, '/archivos');
      HttpClientResponse res = await req.close();
      String body = await utf8.decoder.bind(res).join();
      List<String> archivos = List<String>.from(jsonDecode(body));

      if (!mounted) return;
      showModalBottomSheet(
        context: context,
        builder: (c) => ListView.builder(
          itemCount: archivos.length,
          itemBuilder: (c, i) => ListTile(
            leading: const Icon(Icons.file_present),
            title: Text(archivos[i]),
            trailing: const Icon(Icons.download),
            onTap: () => _descargarArchivo(dispositivo, archivos[i]),
          ),
        ),
      );
    } catch (e) {
      _notificar('Error al conectar con el explorador remoto');
    }
  }

  Future<void> _descargarArchivo(Service dispositivo, String nombre) async {
    Navigator.pop(context);
    final ip = _extraerIpSegura(dispositivo);
    if (ip == null) {
      _notificar('Error: Dirección IP perdida.');
      return;
    }

    String batchId = 'dl_${DateTime.now().millisecondsSinceEpoch}_$nombre';
    
    setState(() {
      _nombresArchivos[batchId] = 'Descargando: $nombre';
      _progresosArchivos[batchId] = null; // null activa la barra indeterminada si no se sabe el tamaño
    });

    try {
      HttpClientRequest req = await HttpClient().get(ip, dispositivo.port!, '/descargar?file=$nombre');
      HttpClientResponse res = await req.close();
      
      int totalBytes = res.contentLength; 
      int bytesRecibidos = 0;
      final archivo = File('$_rutaDescarga/$nombre');
      var sink = archivo.openWrite();

      await for (var chunk in res) {
        sink.add(chunk);
        bytesRecibidos += chunk.length;
        if (totalBytes > 0) {
          setState(() {
            _progresosArchivos[batchId] = bytesRecibidos / totalBytes;
          });
        }
      }
      
      await sink.close();
      _notificar('Guardado en: $_rutaDescarga');
      if (Platform.isAndroid && nombre.toLowerCase().endsWith('.apk')) {
        // Le damos un pequeñísimo respiro al sistema de archivos para asegurar 
        // que el archivo esté completamente liberado por Dart antes de que Android lo lea.
        Future.delayed(const Duration(milliseconds: 500), () {
          _preguntarInstalacionApk('$_rutaDescarga/$nombre', nombre);
        });
      }

    } catch (e) {
      _notificar('Error al descargar');
    } finally {
      setState(() {
        _nombresArchivos.remove(batchId);
        _progresosArchivos.remove(batchId);
      });
    }
  }

  void _iniciarBusqueda() async {
    setState(() => _buscando = true);
    _descubrimiento = await startDiscovery(_tipoServicio);
    _descubrimiento!.addListener(() {
      if (mounted) {
        setState(() {
          _dispositivosEnRed = _descubrimiento!.services.where((s) => s.name != _miNombre).toList();
        });
      }
    });
  }

  Future<void> _guardarVinculo(String nombre) async {
    if (!_nombresVinculados.contains(nombre)) {
      final prefs = await SharedPreferences.getInstance();
      setState(() => _nombresVinculados.add(nombre));
      await prefs.setStringList('vinculados', _nombresVinculados);
    }
  }

  void _notificar(String msg) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<String?> _mostrarDialogoPin() {
    TextEditingController controller = TextEditingController();
    return showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Ingrese PIN'),
        content: TextField(
          controller: controller,
          keyboardType: TextInputType.number,
          maxLength: 4,
          decoration: const InputDecoration(hintText: '4 dígitos'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancelar')),
          ElevatedButton(onPressed: () => Navigator.pop(c, controller.text), child: const Text('Aceptar')),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // 1. Vinculados que ESTÁN en la red (En línea)
    final vinculadosOnline = _dispositivosEnRed.where((d) => _nombresVinculados.contains(d.name)).toList();
    
    // 2. Vinculados que NO ESTÁN en la red (Fuera de línea)
    final vinculadosOffline = _nombresVinculados.where((nombreGuardado) => 
      !_dispositivosEnRed.any((d) => d.name == nombreGuardado)
    ).toList();

    // 3. Nuevos dispositivos no vinculados
    final nuevos = _dispositivosEnRed.where((d) => !_nombresVinculados.contains(d.name)).toList();

    return PopScope(
      canPop: false, // Bloquea el cierre automático
      onPopInvoked: (didPop) async {
        if (didPop) return;

        // Mostrar diálogo de confirmación
        final confirmar = await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
            title: const Text('¿Salir de la aplicación?'),
            content: const Text('Se apagará la antena y te desconectarás de la red.'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('Cancelar'),
              ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.red.shade50,
                  foregroundColor: Colors.red,
                  elevation: 0,
                ),
                onPressed: () => Navigator.pop(c, true),
                child: const Text('Salir'),
              ),
            ],
          ),
        );

        if (confirmar == true) {
          await _apagarAntenaYSalir();
        }
      },
      child: Scaffold(
      backgroundColor: const Color(0xFFF2F2F7),
      appBar: AppBar(
        title: const Text('SyncApp', style: TextStyle(fontWeight: FontWeight.bold)),
        centerTitle: true,
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildMyDeviceCard(),
            const SizedBox(height: 12),
            _buildStorageCard(),
            
            if (_nombresArchivos.isNotEmpty) _buildProgressSection(),
            
            const SizedBox(height: 24),
            const Text('DISPOSITIVOS VINCULADOS', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Colors.grey)),
            const Divider(),
            if (vinculadosOnline.isEmpty && vinculadosOffline.isEmpty) 
              const Text('No hay dispositivos vinculados.', style: TextStyle(color: Colors.grey, fontSize: 13)),
            
            // Renderizamos los que están en línea
            ...vinculadosOnline.map((d) => _buildDeviceTile(
              d: d, 
              nombre: d.name ?? 'Unknown', 
              esVinculado: true, 
              isOnline: true
            )),
            
            // Renderizamos los que están fuera de línea
            ...vinculadosOffline.map((nombre) => _buildDeviceTile(
              nombre: nombre, 
              esVinculado: true, 
              isOnline: false
            )),

            const SizedBox(height: 24),
            const Text('NUEVOS DISPOSITIVOS', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Colors.grey)),
            const Divider(),
            if (nuevos.isEmpty && _buscando) 
              const Text('Buscando dispositivos en la red...', style: TextStyle(color: Colors.grey, fontSize: 13)),
            
            // Renderizamos los nuevos
            ...nuevos.map((d) => _buildDeviceTile(
              d: d, 
              nombre: d.name ?? 'Unknown', 
              esVinculado: false, 
              isOnline: true // Un dispositivo nuevo siempre está en línea si lo estamos viendo
            )),
          ],
        ),
      ),
      )
    );
  }

  Widget _buildMyDeviceCard() {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(16)),
      child: Row(
        children: [
          const Icon(Icons.sync, size: 40, color: Color(0xFF007AFF)),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(_miNombre, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
                Text('PIN: $_miPin • Escuchando...', style: const TextStyle(color: Colors.grey)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStorageCard() {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(16)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('UBICACIÓN DE ARCHIVOS', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Colors.grey)),
          const SizedBox(height: 8),
          Row(
            children: [
              const Icon(Icons.folder_open, color: Colors.orange),
              const SizedBox(width: 12),
              Expanded(
                child: Text(_rutaDescarga, style: const TextStyle(fontSize: 13), overflow: TextOverflow.ellipsis),
              ),
              IconButton(icon: const Icon(Icons.edit, size: 20), onPressed: _seleccionarCarpeta),
            ],
          ),
        ],
      ),
    );
  }

  // Genera dinámicamente una barra por cada transferencia activa
  Widget _buildProgressSection() {
    return Column(
      children: _nombresArchivos.keys.map((id) {
        final nombre = _nombresArchivos[id]!;
        final progreso = _progresosArchivos[id];
        
        return Padding(
          padding: const EdgeInsets.only(top: 16.0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(nombre, style: const TextStyle(fontSize: 13)),
              const SizedBox(height: 8),
              // Si progreso es null, la barra se mostrará en estado "indeterminado" (animada sin llenado)
              LinearProgressIndicator(
                value: progreso, 
                minHeight: 6, 
                borderRadius: BorderRadius.circular(3)
              ),
            ],
          ),
        );
      }).toList(),
    );
  }

  Future<void> _confirmarDesvinculacion(String nombre) async {
    bool? confirmar = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Desvincular dispositivo'),
        content: Text('¿Estás seguro de que deseas desvincular "$nombre"?\n\nTendrás que ingresar el PIN nuevamente para volver a conectarte.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false), 
            child: const Text('Cancelar')
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.red.shade50,
              foregroundColor: Colors.red,
              elevation: 0,
            ),
            onPressed: () => Navigator.pop(c, true), 
            child: const Text('Desvincular')
          ),
        ],
      ),
    );

    if (confirmar == true) {
      final prefs = await SharedPreferences.getInstance();
      setState(() {
        _nombresVinculados.remove(nombre);
      });
      await prefs.setStringList('vinculados', _nombresVinculados);
      _notificar('Dispositivo "$nombre" desvinculado');
    }
  }

  Widget _buildDeviceTile({Service? d, required String nombre, required bool esVinculado, required bool isOnline}) {
    return Card(
      elevation: 0,
      color: Colors.white,
      margin: const EdgeInsets.only(top: 8),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: ListTile(
        leading: Icon(
          Icons.devices, 
          color: esVinculado ? (isOnline ? Colors.green : Colors.grey.shade400) : Colors.grey
        ),
        title: Text(
          nombre, 
          style: TextStyle(
            fontWeight: esVinculado ? FontWeight.w600 : FontWeight.normal,
            color: isOnline || !esVinculado ? Colors.black87 : Colors.grey,
          )
        ),
        subtitle: esVinculado 
          ? Text(
              isOnline ? 'En línea' : 'Fuera de línea', 
              style: TextStyle(
                color: isOnline ? Colors.green : Colors.red.shade300, 
                fontSize: 12,
                fontWeight: FontWeight.w500
              )
            )
          : null,
        trailing: esVinculado 
          ? Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (isOnline && d != null) ...[
                  IconButton(icon: const Icon(Icons.folder_open), onPressed: () => _explorarRemoto(d)),
                  IconButton(icon: const Icon(Icons.send, color: Color(0xFF007AFF)), onPressed: () => _enviarArchivos(d)),
                ],
                // Botón de desvincular (siempre visible para dispositivos vinculados)
                IconButton(
                  icon: Icon(Icons.link_off, color: Colors.red.shade300), 
                  tooltip: 'Desvincular',
                  onPressed: () => _confirmarDesvinculacion(nombre),
                ),
              ],
            )
          : TextButton(onPressed: () => _vincular(d!), child: const Text('Vincular')),
      ),
    );
  }
  
  Future<void> _preguntarInstalacionApk(String rutaArchivo, String nombreArchivo) async {
    bool? confirmar = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Row(
          children: [
            Icon(Icons.system_update, color: Color(0xFF007AFF)),
            SizedBox(width: 10),
            Text('Instalador detectado'),
          ],
        ),
        content: Text(
          'Has descargado "$nombreArchivo".\n\n¿Deseas ejecutar este archivo APK ahora?\n\nEl sistema detectará automáticamente si es una instalación nueva o una actualización de esta app.',
          style: const TextStyle(fontSize: 14),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Más tarde', style: TextStyle(color: Colors.grey)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF007AFF),
              foregroundColor: Colors.white,
              elevation: 0,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            ),
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Instalar / Actualizar'),
          ),
        ],
      ),
    );

    if (confirmar == true) {
      // open_filex delega el archivo al sistema operativo. 
      // Si es un APK, abrirá el instalador de Android de forma fluida.
      final resultado = await OpenFilex.open(rutaArchivo);
      
      if (resultado.type != ResultType.done) {
        _notificar('No se pudo abrir el instalador: ${resultado.message}');
      }
    }
  }
}