import 'dart:io';
import 'dart:convert';
import 'dart:async';
import 'dart:math';
import 'dart:collection';
import 'package:flutter/material.dart';
import 'package:nsd/nsd.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:crypto/crypto.dart';
import 'package:android_intent_plus/android_intent.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:video_thumbnail/video_thumbnail.dart';
import 'package:image/image.dart' as img;

void main() => runApp(const SyncApp());

class CancelToken {
  bool isCancelled = false;
  void cancel() {
    isCancelled = true;
  }
}

class CancelledException implements Exception {
  final String message;
  CancelledException([this.message = 'Transferencia cancelada por el usuario']);
  @override
  String toString() => message;
}

// ==========================================
// NUEVAS CLASES Y MODELOS (Explorador)
// ==========================================
class FileItem {
  final String nombre;
  final bool esDirectorio;
  final String ruta;
  final int tamano;
  final DateTime fechaModificacion;

  FileItem({required this.nombre, required this.esDirectorio, required this.ruta, required this.tamano, required this.fechaModificacion});

  factory FileItem.fromJson(Map<String, dynamic> json) {
    return FileItem(
      nombre: json['nombre'],
      esDirectorio: json['esDirectorio'],
      ruta: json['ruta'],
      tamano: json['tamano'],
      fechaModificacion: DateTime.parse(json['fechaModificacion']),
    );
  }
}

class CacheDirectorio {
  final List<FileItem> items;
  final DateTime timestamp;
  CacheDirectorio(this.items) : timestamp = DateTime.now();
  bool get isValid => DateTime.now().difference(timestamp).inSeconds < 30;
}

// Verifica si un archivo está completamente liberado por el sistema operativo
  Future<bool> _verificarArchivoListo(String ruta, {int maxIntentos = 15}) async {
    final archivo = File(ruta);

    for (int i = 0; i < maxIntentos; i++) {
      try {
        if (await archivo.exists()) {
          // Intentamos abrir el archivo. Si el SO aún lo está escribiendo/bloqueando, esto fallará.
          final acceso = await archivo.open(mode: FileMode.read);
          await acceso.close();
          
          // Verificamos que no sea un archivo corrupto de 0 bytes
          final tamano = await archivo.length();
          if (tamano > 0) {
            return true; // ¡El archivo está 100% listo!
          }
        }
      } catch (e) {
        // Aún está bloqueado. El bucle esperará e intentará de nuevo.
      }
      await Future.delayed(const Duration(milliseconds: 200)); // Espera 200ms entre intentos
    }
    return false; // Se agotó el tiempo (algo salió mal con el almacenamiento)
  }

enum FileFilter { todos, apk, imagenes, videos, documentos }
enum SortBy { nombre, tamano, fecha }

// ==========================================
// APP PRINCIPAL
// ==========================================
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

  HttpClient? _httpClient;

  String _miNombre = '';
  String _miPin = '1234';
  String _rutaDescarga = ''; 
  List<String> _nombresVinculados = [];
  bool _verificarMd5 = false; 

  final Map<String, double?> _progresosArchivos = {}; 
  final Map<String, String> _nombresArchivos = {};
  final Map<String, String> _velocidades = {};
  final Map<String, String> _tiemposRestantes = {};
  final Map<String, CancelToken> _cancelTokens = {};
  final Map<String, bool> _esReanudacion = {};

  final Map<String, int> _bytesRecibidosPorLote = {};
  final Map<String, List<String>> _apksPorLote = {};

  final String _tipoServicio = '_syncapp._tcp';
  final int _puerto = 8080;

  @override
  void initState() {
    super.initState();
    _httpClient = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10)
      ..idleTimeout = const Duration(seconds: 30)
      ..maxConnectionsPerHost = 4;
    _configurarApp();
  }

  @override
  void dispose() {
    _servidor?.close(force: true);
    _httpClient?.close(force: true);
    if (_registroMdns != null) unregister(_registroMdns!);
    if (_descubrimiento != null) stopDiscovery(_descubrimiento!);
    super.dispose();
  }

  Future<void> _configurarApp() async {
    if (Platform.isAndroid) {
      if (await Permission.manageExternalStorage.isDenied) {
        await Permission.manageExternalStorage.request();
      }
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
      _verificarMd5 = prefs.getBool('verificar_md5') ?? false;
    });

    if (!prefs.containsKey('mi_nombre')) {
      await prefs.setString('mi_nombre', _miNombre);
      await prefs.setString('mi_pin', _miPin);
    }

    await _iniciarServidor();
    _iniciarBusqueda();
  }

  String _formatearVelocidad(double bytesPorSegundo) {
    if (bytesPorSegundo <= 0) return "0 B/s";
    const sufijos = ["B/s", "KB/s", "MB/s", "GB/s"];
    var i = (log(bytesPorSegundo) / log(1024)).floor();
    i = i.clamp(0, sufijos.length - 1);
    return '${(bytesPorSegundo / pow(1024, i)).toStringAsFixed(2)} ${sufijos[i]}';
  }

  String _calcularETA(int bytesRestantes, double bytesPorSegundo) {
    if (bytesPorSegundo <= 0 || bytesRestantes <= 0) return "--:--";
    int segundosTotales = (bytesRestantes / bytesPorSegundo).round();
    int min = segundosTotales ~/ 60;
    int sec = segundosTotales % 60;
    return '${min.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
  }

  Future<void> _apagarAntenaYSalir() async {
    await _servidor?.close(force: true);
    _httpClient?.close(force: true);
    if (_registroMdns != null) await unregister(_registroMdns!);
    if (_descubrimiento != null) await stopDiscovery(_descubrimiento!);
    SystemNavigator.pop();
  }

  Future<File?> _generarMiniatura(String rutaOriginal) async {
    final tempDir = await getTemporaryDirectory();
    final hash = md5.convert(utf8.encode(rutaOriginal)).toString();
    final thumbPath = '${tempDir.path}/thumb_$hash.webp'; // o .jpg si usas el Plan B
    final thumbFile = File(thumbPath);

    if (await thumbFile.exists()) return thumbFile;

    String ext = rutaOriginal.split('.').last.toLowerCase();
    try {
      if (['jpg', 'jpeg', 'png', 'webp', 'gif'].contains(ext)) {
        
        // --- PLAN A: Móviles (Ultra rápido) ---
        if (Platform.isAndroid || Platform.isIOS) {
          var result = await FlutterImageCompress.compressAndGetFile(
            rutaOriginal, thumbPath, format: CompressFormat.webp, quality: 40, minWidth: 200, minHeight: 200,
          );
          if (result != null) return File(result.path);
        } 
        // --- PLAN B: Escritorio (Windows/Mac/Linux) ---
        else {
          // Usamos decodificación pura en Dart. Es un poco más lento, pero funciona en PC.
          final bytes = await File(rutaOriginal).readAsBytes();
          final image = img.decodeImage(bytes);
          if (image != null) {
            final resized = img.copyResize(image, width: 200);
            // Guardamos como JPG porque el encoder de WebP puro de Dart es pesado
            final fallbackPath = '${tempDir.path}/thumb_$hash.jpg'; 
            final fallbackFile = File(fallbackPath);
            await fallbackFile.writeAsBytes(img.encodeJpg(resized, quality: 50));
            return fallbackFile;
          }
        }
      } else if (['mp4', 'mkv', 'avi', 'mov'].contains(ext)) {
        // video_thumbnail a veces funciona en Windows si tienes dependencias externas, 
        // pero lo limitamos a móviles por estabilidad.
        if (Platform.isAndroid || Platform.isIOS) {
          final uint8list = await VideoThumbnail.thumbnailData(
            video: rutaOriginal, imageFormat: ImageFormat.WEBP, maxHeight: 200, quality: 40,
          );
          if (uint8list != null) {
            await thumbFile.writeAsBytes(uint8list);
            return thumbFile;
          }
        }
      }
    } catch (e) {
      debugPrint("Error al generar miniatura: $e");
    }
    return null;
  }

  Future<void> _seleccionarCarpeta() async {
    String? selectedDirectory = await FilePicker.getDirectoryPath();
    if (selectedDirectory != null) {
      final prefs = await SharedPreferences.getInstance();
      setState(() => _rutaDescarga = selectedDirectory);
      await prefs.setString('ruta_descarga', selectedDirectory);
      _notificar('Carpeta de destino actualizada');
    }
  }

  Future<void> _abrirCarpetaDescargas() async {
    if (Platform.isAndroid) {
      // PLAN A: Intentar el "Deep Link" del Storage Access Framework (El código que encontraste)
      try {
        // Extraemos solo la parte de la ruta después de '0/' o 'emulated/'
        String rutaRelativa = '';
        if (_rutaDescarga.contains('/storage/emulated/0/')) {
          rutaRelativa = _rutaDescarga.split('/storage/emulated/0/').last;
        } else if (_rutaDescarga.contains('Download/')) {
           // Intento de fallback para rutas raras
           rutaRelativa = 'Download/${_rutaDescarga.split('Download/').last}';
        }

        if (rutaRelativa.isNotEmpty) {
          final String rutaCodificada = 'primary:' + rutaRelativa.replaceAll('/', '%2F');
          final String contentUri = 'content://com.android.externalstorage.documents/document/$rutaCodificada';

          final intentSaf = AndroidIntent(
            action: 'android.intent.action.VIEW',
            data: contentUri,
            type: 'vnd.android.document/directory',
            flags: <int>[0x10000000, 0x00000001, 0x00000002], // FLAG_ACTIVITY_NEW_TASK | GRANT_READ | GRANT_WRITE
          );
          
          await intentSaf.launch();
          return; // Si funcionó, terminamos aquí
        }
      } catch (e) {
        debugPrint('Plan A falló: $e');
        // Ignoramos el error silenciosamente y pasamos al Plan B
      }

      // PLAN B: El método rudo pero confiable (Abrir app nativa de descargas)
      try {
        const intentFallback = AndroidIntent(
          action: 'android.intent.action.VIEW_DOWNLOADS',
          flags: <int>[0x10000000],
        );
        await intentFallback.launch();
      } catch (e) {
        _notificar('No se pudo abrir el gestor de archivos');
      }
      
    } else {
      // Lógica para Windows, macOS y Linux
      final resultado = await OpenFilex.open(_rutaDescarga);
      if (resultado.type != ResultType.done) {
        _notificar('No se pudo abrir la carpeta: ${resultado.message}');
      }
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

  Future<void> _dispararInstaladorAsincrono(String rutaArchivo, String nombreArchivo) async {
    // 1. Verificamos activamente si el archivo está listo y libre de bloqueos
    bool estaListo = await _verificarArchivoListo(rutaArchivo);

    if (!mounted) return;

    if (!estaListo) {
      _notificar('No se puede instalar: "$nombreArchivo" está corrupto o bloqueado por el sistema.');
      return;
    }

    // 2. Si el código llega aquí, es porque el APK es 100% seguro de abrir
    bool? confirmar = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Row(children: [Icon(Icons.system_update, color: Color(0xFF007AFF)), SizedBox(width: 10), Text('Instalador detectado')]),
        content: Text('Has recibido "$nombreArchivo".\n\n¿Deseas ejecutar este archivo APK ahora?\n\nEl sistema detectará automáticamente si es una instalación nueva o una actualización.', style: const TextStyle(fontSize: 14)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Más tarde', style: TextStyle(color: Colors.grey))),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF007AFF), 
              foregroundColor: Colors.white, 
              elevation: 0, 
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8))
            ),
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Instalar / Actualizar'),
          ),
        ],
      ),
    );

    if (confirmar == true) {
      final resultado = await OpenFilex.open(rutaArchivo);
      if (resultado.type != ResultType.done && mounted) {
        _notificar('No se pudo abrir el instalador: ${resultado.message}');
      }
    }
  }

  Future<void> _iniciarServidor() async {
    try {
      _servidor = await HttpServer.bind(InternetAddress.anyIPv4, _puerto);
      String? miIp = await _obtenerMiIpLocal();
      Map<String, Uint8List> txt = {};
      if (miIp != null) txt['ip'] = Uint8List.fromList(utf8.encode(miIp));

      _registroMdns = await register(Service(name: _miNombre, type: _tipoServicio, port: _puerto, txt: txt));

      _servidor!.listen((HttpRequest peticion) async {
        peticion.response.headers.set(HttpHeaders.connectionHeader, 'keep-alive');
        final path = peticion.uri.path;

        if (peticion.method == 'POST') {
          if (path == '/vincular') {
            String body = await utf8.decoder.bind(peticion).join();
            var datos = jsonDecode(body);
            
            String nombreCliente = datos['nombre'];
            String retoUsado = datos['reto'];
            String respuestaCliente = datos['respuesta'];

            // El servidor calcula cómo debería verse la respuesta con SU propio PIN
            String respuestaEsperada = _calcularRespuestaSegura(_miPin, retoUsado);

            // Verificamos si los Hashes coinciden
            if (respuestaCliente == respuestaEsperada) {
              await _guardarVinculo(nombreCliente);
              peticion.response..statusCode = HttpStatus.ok..write('OK')..close();
            } else {
              peticion.response..statusCode = HttpStatus.unauthorized..write('No Autorizado')..close();
            }
          }
          else if (path == '/enviar') {
            // Lógica original de recibir archivos
            String nombreRaw = peticion.headers.value('x-file-name') ?? 'file_${DateTime.now().millisecondsSinceEpoch}';
String nombre = Uri.decodeComponent(nombreRaw);
            String? batchId = peticion.headers.value('x-batch-id');
            String? batchTotalStr = peticion.headers.value('x-batch-total-bytes');
            String? md5Header = peticion.headers.value('x-file-md5');

            IOSink? sink;
            File? archivo;

            try {
              archivo = File('$_rutaDescarga/$nombre');
              if (!archivo.parent.existsSync()) archivo.parent.createSync(recursive: true);
              sink = archivo.openWrite();

              if (batchId != null && batchTotalStr != null) {
                int totalBytesGlobales = int.parse(batchTotalStr);
                _bytesRecibidosPorLote.putIfAbsent(batchId, () => 0);
                _apksPorLote.putIfAbsent(batchId, () => []);

                setState(() => _nombresArchivos[batchId] = 'Recibiendo: $nombre (Lote)');

                await for (var chunk in peticion) {
                  sink.add(chunk);
                  _bytesRecibidosPorLote[batchId] = _bytesRecibidosPorLote[batchId]! + chunk.length;
                  if (totalBytesGlobales > 0) {
                    setState(() => _progresosArchivos[batchId] = _bytesRecibidosPorLote[batchId]! / totalBytesGlobales);
                  }
                }

                await sink.flush();
                await sink.close();
                if (md5Header != null) {
                  var hashCalculado = await md5.bind(archivo.openRead()).first;
                  if (hashCalculado.toString() != md5Header) {
                     await archivo.delete();
                     throw Exception("Error de integridad MD5");
                  }
                }

                peticion.response..statusCode = HttpStatus.ok..close();
                if (Platform.isAndroid && nombre.toLowerCase().endsWith('.apk')) {
                  _apksPorLote[batchId]!.add(nombre);
                }

                if (_bytesRecibidosPorLote[batchId]! >= totalBytesGlobales) {
                  List<String> apksRecibidos = _apksPorLote[batchId] ?? [];
                  if (apksRecibidos.length == 1) {
                    _dispararInstaladorAsincrono('$_rutaDescarga/${apksRecibidos.first}', apksRecibidos.first);
                  }
                  _limpiarEstadoUI(batchId);
                }
              } else {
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

                await sink.flush();
                await sink.close();
                peticion.response..statusCode = HttpStatus.ok..close();
                if (Platform.isAndroid && nombre.toLowerCase().endsWith('.apk')) {
                  _dispararInstaladorAsincrono('$_rutaDescarga/$nombre', nombre);
                }
                _limpiarEstadoUI(idTransaccion);
              }
            } catch (e) {
              await sink?.close();
              if (archivo != null && await archivo.exists()) await archivo.delete();
              peticion.response..statusCode = HttpStatus.internalServerError..write(e.toString())..close();
              if (batchId != null) _limpiarEstadoUI(batchId);
            }
          }
          // NUEVO: Renombrar
          else if (path == '/renombrar') {
            try {
              String body = await utf8.decoder.bind(peticion).join();
              var datos = jsonDecode(body);
              String oldRuta = '$_rutaDescarga/${datos['old']}';
              String newRuta = '$_rutaDescarga/${datos['new']}';
              if (FileSystemEntity.isFileSync(oldRuta)) {
                File(oldRuta).renameSync(newRuta);
              } else {
                Directory(oldRuta).renameSync(newRuta);
              }
              peticion.response..statusCode = HttpStatus.ok..close();
            } catch(e) {
              peticion.response..statusCode = HttpStatus.internalServerError..close();
            }
          }
        } 
        else if (peticion.method == 'GET') {
          // NUEVO: Entregar un reto temporal al cliente
          if (path == '/solicitar-reto') {
            String reto = _generarReto();
            peticion.response
              ..headers.contentType = ContentType.json
              ..write(jsonEncode({'reto': reto}))
              ..close();
            return;
          }
          // NUEVO: Listar Directorio Jerárquico
          if (path == '/listar-directorio') {
            String subPath = peticion.uri.queryParameters['path'] ?? '';
            Directory dir = Directory('$_rutaDescarga${subPath.isEmpty ? '' : '/$subPath'}');
            
            if (!dir.existsSync()) {
              peticion.response..statusCode = HttpStatus.notFound..close();
              return;
            }
            
            List<Map<String, dynamic>> items = [];
            for (var entity in dir.listSync()) {
              final stat = entity.statSync();
              String nombre = entity.uri.pathSegments.lastWhere((e) => e.isNotEmpty);
              items.add({
                'nombre': nombre,
                'esDirectorio': entity is Directory,
                'ruta': subPath.isEmpty ? nombre : '$subPath/$nombre',
                'tamano': stat.size,
                'fechaModificacion': stat.modified.toIso8601String()
              });
            }
            
            String jsonRespuesta = jsonEncode(items);
            if (peticion.headers.value(HttpHeaders.acceptEncodingHeader)?.contains('gzip') == true) {
              peticion.response.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
              peticion.response.headers.contentType = ContentType.json;
              peticion.response.add(gzip.encode(utf8.encode(jsonRespuesta)));
              peticion.response.close();
            } else {
              peticion.response..headers.contentType = ContentType.json..write(jsonRespuesta)..close();
            }
          }
          // NUEVO: Obtener espacio (Simulado si el SO no lo soporta nativamente)
          else if (path == '/espacio') {
            // Nota: Dart puro no expone una API multiplataforma simple para el disco total
            // Se puede calcular el tamaño de los archivos locales, o usar placeholders.
            peticion.response..headers.contentType = ContentType.json..write(jsonEncode({'libreMB': -1, 'totalMB': -1}))..close();
          }
          else if (path == '/descargar') {
            final filePath = peticion.uri.queryParameters['file'];
            if (filePath == null) {
               peticion.response..statusCode = HttpStatus.badRequest..close();
               return;
            }

            final archivo = File('$_rutaDescarga/$filePath');
            if (await archivo.exists()) {
              int start = 0;
              int fileLength = await archivo.length();
              int end = fileLength - 1;

              String? rangeHeader = peticion.headers.value(HttpHeaders.rangeHeader);
              if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
                final rangeParts = rangeHeader.substring(6).split('-');
                start = int.tryParse(rangeParts[0]) ?? 0;
                if (rangeParts.length > 1 && rangeParts[1].isNotEmpty) {
                  end = int.tryParse(rangeParts[1]) ?? end;
                }
                peticion.response.statusCode = HttpStatus.partialContent;
                peticion.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$fileLength');
              } else {
                peticion.response.statusCode = HttpStatus.ok;
              }

              peticion.response.contentLength = end - start + 1;
              try {
                 await archivo.openRead(start, end + 1).pipe(peticion.response);
              } catch (e) {
                 peticion.response.close();
              }
            } else {
              peticion.response..statusCode = HttpStatus.notFound..close();
            }
          }
          else if (path == '/thumbnail') {
            final filePath = peticion.uri.queryParameters['file'];
            if (filePath == null) {
               peticion.response..statusCode = HttpStatus.badRequest..close();
               return;
            }

            final archivoOriginal = '$_rutaDescarga/$filePath';
            final File? miniatura = await _generarMiniatura(archivoOriginal);

            if (miniatura != null && await miniatura.exists()) {
              peticion.response.headers.set(HttpHeaders.contentTypeHeader, 'image/webp');
              // Para máxima velocidad, indicamos que se puede guardar en caché web
              peticion.response.headers.set(HttpHeaders.cacheControlHeader, 'max-age=86400'); 
              await miniatura.openRead().pipe(peticion.response);
            } else {
              peticion.response..statusCode = HttpStatus.notFound..close();
            }
          }
        }
        // NUEVO: Eliminar
        else if (peticion.method == 'DELETE') {
          if (path == '/eliminar') {
            String? file = peticion.uri.queryParameters['file'];
            if (file != null) {
              try {
                final target = File('$_rutaDescarga/$file');
                if (target.existsSync()) {
                  target.deleteSync();
                } else {
                  final dir = Directory('$_rutaDescarga/$file');
                  if (dir.existsSync()) dir.deleteSync(recursive: true);
                }
                peticion.response..statusCode = HttpStatus.ok..close();
              } catch(e) {
                peticion.response..statusCode = HttpStatus.internalServerError..close();
              }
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
    if (ip == null) return;
    
    String? pinIngresado = await _mostrarDialogoPin();
    if (pinIngresado == null || pinIngresado.isEmpty) return;

    try {
      // Paso 1: Solicitar el Reto al servidor
      HttpClientRequest reqReto = await _httpClient!.get(ip, dispositivo.port!, '/solicitar-reto').timeout(const Duration(seconds: 5));
      HttpClientResponse resReto = await reqReto.close().timeout(const Duration(seconds: 5));
      
      if (resReto.statusCode != HttpStatus.ok) {
        _notificar('El dispositivo no admite vinculación segura.');
        return;
      }

      String bodyReto = await utf8.decoder.bind(resReto).join();
      String reto = jsonDecode(bodyReto)['reto'];

      // Paso 2: Calcular la respuesta segura
      String respuestaSegura = _calcularRespuestaSegura(pinIngresado, reto);

      // Paso 3: Enviar la solicitud de vinculación con la respuesta hasheada
      HttpClientRequest req = await _httpClient!.post(ip, dispositivo.port!, '/vincular').timeout(const Duration(seconds: 10));
      req.add(utf8.encode(jsonEncode({
        'nombre': _miNombre,
        'reto': reto,
        'respuesta': respuestaSegura
      })));
      
      HttpClientResponse res = await req.close().timeout(const Duration(seconds: 10));

      if (res.statusCode == HttpStatus.ok) {
        await _guardarVinculo(dispositivo.name!);
        _notificar('¡Vinculado con éxito!');
      } else {
        _notificar('PIN incorrecto o conexión rechazada');
      }
    } catch (e) {
      _notificar('Error de conexión: $e');
    }
  }

  Future<void> _enviarArchivos(Service dispositivo) async {
    // ... Mantiene la misma lógica original de envío por lotes ...
    final ip = _extraerIpSegura(dispositivo);
    if (ip == null) return;

    FilePickerResult? resultado = await FilePicker.pickFiles(allowMultiple: true, type: FileType.any);
    if (resultado == null || resultado.files.isEmpty) return;

    int totalBytesGlobales = resultado.files.fold(0, (sum, f) => sum + f.size);
    int cantidadArchivos = resultado.files.length;
    String batchId = 'tx_batch_${DateTime.now().millisecondsSinceEpoch}';
    
    final cancelToken = CancelToken();
    setState(() {
      _nombresArchivos[batchId] = 'Enviando $cantidadArchivos archivo(s)...';
      _progresosArchivos[batchId] = 0.0;
      _velocidades[batchId] = 'Calculando...';
      _tiemposRestantes[batchId] = '';
      _cancelTokens[batchId] = cancelToken;
    });

    int bytesEnviadosGlobales = 0;
    int ultimoPorcentaje = -1;
    DateTime ultimaLecturaTiempo = DateTime.now();
    int bytesRecibidosEnIntervalo = 0;

    try {
      for (var pFile in resultado.files) {
        if (pFile.path == null) continue;
        if (cancelToken.isCancelled) throw CancelledException();

        File archivoLocal = File(pFile.path!);
        HttpClientRequest req = await _httpClient!.post(ip, dispositivo.port!, '/enviar');
        req.headers.add('x-file-name', Uri.encodeComponent(pFile.name));
        req.headers.add('x-batch-id', batchId); 
        req.headers.add('x-batch-total-bytes', totalBytesGlobales.toString());
        req.contentLength = pFile.size;

        if (_verificarMd5) {
           var digest = await md5.bind(archivoLocal.openRead()).first;
           req.headers.add('x-file-md5', digest.toString());
        }
        
        await for (var chunk in archivoLocal.openRead()) {
          if (cancelToken.isCancelled) throw CancelledException();
          req.add(chunk);
          await req.flush(); 
          
          bytesEnviadosGlobales += chunk.length;
          bytesRecibidosEnIntervalo += chunk.length;
          
          DateTime ahora = DateTime.now();
          int diffMs = ahora.difference(ultimaLecturaTiempo).inMilliseconds;
          if (diffMs >= 500) { 
             double bps = (bytesRecibidosEnIntervalo / diffMs) * 1000;
             setState(() {
               _velocidades[batchId] = _formatearVelocidad(bps);
               _tiemposRestantes[batchId] = _calcularETA(totalBytesGlobales - bytesEnviadosGlobales, bps);
             });
             ultimaLecturaTiempo = ahora;
             bytesRecibidosEnIntervalo = 0;
          }

          int porcentaje = ((bytesEnviadosGlobales / totalBytesGlobales) * 100).toInt();
          if (porcentaje > ultimoPorcentaje) {
            setState(() => _progresosArchivos[batchId] = bytesEnviadosGlobales / totalBytesGlobales);
            ultimoPorcentaje = porcentaje;
          }
        }
        await req.close();
      }
      _notificar('Se enviaron $cantidadArchivos archivo(s) correctamente');
    } catch (e) {
      _notificar('Error: ${e.toString().split('\n')[0]}');
    } finally {
      _limpiarEstadoUI(batchId);
    }
  }

  // --- MODIFICACIÓN: Lanza el nuevo Explorador ---
  Future<void> _explorarRemoto(Service dispositivo) async {
    final ip = _extraerIpSegura(dispositivo);
    if (ip == null) {
      _notificar('Conexión no lista para explorar.');
      return;
    }
    
    Navigator.push(context, MaterialPageRoute(
      builder: (context) => RemoteExplorer(
        dispositivo: dispositivo,
        ip: ip,
        httpClient: _httpClient!,
        rutaLocalDescarga: _rutaDescarga,
      )
    ));
  }

  void _limpiarEstadoUI(String id) {
    setState(() {
      _nombresArchivos.remove(id);
      _progresosArchivos.remove(id);
      _velocidades.remove(id);
      _tiemposRestantes.remove(id);
      _cancelTokens.remove(id);
      _esReanudacion.remove(id);
    });
  }

  void _iniciarBusqueda() async {
    setState(() => _buscando = true);
    _descubrimiento = await startDiscovery(_tipoServicio);
    _descubrimiento!.addListener(() {
      if (mounted) setState(() => _dispositivosEnRed = _descubrimiento!.services.where((s) => s.name != _miNombre).toList());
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

  Future<void> _confirmarDesvinculacion(String nombre) async {
    bool? confirmar = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Desvincular dispositivo'),
        content: Text('¿Estás seguro de que deseas desvincular "$nombre"?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancelar')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.red.shade50, foregroundColor: Colors.red, elevation: 0),
            onPressed: () => Navigator.pop(c, true), 
            child: const Text('Desvincular')
          ),
        ],
      ),
    );

    if (confirmar == true) {
      final prefs = await SharedPreferences.getInstance();
      setState(() => _nombresVinculados.remove(nombre));
      await prefs.setStringList('vinculados', _nombresVinculados);
      _notificar('Dispositivo "$nombre" desvinculado');
    }
  }

  @override
  Widget build(BuildContext context) {
    final vinculadosOnline = _dispositivosEnRed.where((d) => _nombresVinculados.contains(d.name)).toList();
    final vinculadosOffline = _nombresVinculados.where((nombreGuardado) => !_dispositivosEnRed.any((d) => d.name == nombreGuardado)).toList();
    final nuevos = _dispositivosEnRed.where((d) => !_nombresVinculados.contains(d.name)).toList();

    return PopScope(
      canPop: false, 
      onPopInvoked: (didPop) async {
        if (didPop) return;
        final confirmar = await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
            title: const Text('¿Salir de la aplicación?'),
            content: const Text('Se apagará la antena y te desconectarás de la red.'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancelar')),
              ElevatedButton(
                style: ElevatedButton.styleFrom(backgroundColor: Colors.red.shade50, foregroundColor: Colors.red, elevation: 0),
                onPressed: () => Navigator.pop(c, true),
                child: const Text('Salir'),
              ),
            ],
          ),
        );
        if (confirmar == true) await _apagarAntenaYSalir();
      },
      child: Scaffold(
      backgroundColor: const Color(0xFFF2F2F7),
      appBar: AppBar(
        title: const Text('SyncApp', style: TextStyle(fontWeight: FontWeight.bold)),
        centerTitle: true,
        actions: [
          IconButton(
            icon: const Icon(Icons.settings_outlined),
            onPressed: _mostrarConfiguracion,
          ),
          const SizedBox(width: 8),
        ],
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
            ...vinculadosOnline.map((d) => _buildDeviceTile(d: d, nombre: d.name ?? 'Unknown', esVinculado: true, isOnline: true)),
            ...vinculadosOffline.map((nombre) => _buildDeviceTile(nombre: nombre, esVinculado: true, isOnline: false)),
            const SizedBox(height: 24),
            const Text('NUEVOS DISPOSITIVOS', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Colors.grey)),
            const Divider(),
            if (nuevos.isEmpty && _buscando) 
              const Text('Buscando dispositivos en la red...', style: TextStyle(color: Colors.grey, fontSize: 13)),
            ...nuevos.map((d) => _buildDeviceTile(d: d, nombre: d.name ?? 'Unknown', esVinculado: false, isOnline: true)),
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
              Expanded(child: Text(_rutaDescarga, style: const TextStyle(fontSize: 13), overflow: TextOverflow.ellipsis)),
              // Botón de abrir (el que agregamos antes)
              IconButton.filledTonal(
                icon: const Icon(Icons.arrow_outward_rounded, size: 18),
                style: IconButton.styleFrom(
                  backgroundColor: const Color(0xFF007AFF).withOpacity(0.1),
                  foregroundColor: const Color(0xFF007AFF),
                ),
                onPressed: _abrirCarpetaDescargas,
              ),
              const SizedBox(width: 4),
              IconButton(
                icon: const Icon(Icons.edit_outlined, size: 20, color: Colors.grey),
                onPressed: _seleccionarCarpeta,
              ),
            ],
          ),
        ],
      ),
    );
  }

  void _mostrarConfiguracion() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => Container(
        decoration: const BoxDecoration(
          color: Color(0xFFF2F2F7),
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Center(
              child: SizedBox(
                width: 40,
                height: 4,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: Colors.grey,
                    borderRadius: BorderRadius.all(Radius.circular(2)),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 20),
            const Text('Configuración', style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
            const SizedBox(height: 20),
            
            // Sección de Transferencia
            const Text('TRANSFERENCIA', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Colors.grey)),
            const SizedBox(height: 8),
            Container(
              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(12)),
              child: SwitchListTile(
                title: const Text('Verificar integridad (MD5)', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500)),
                subtitle: const Text('Comprueba que los archivos no se corrompan al enviar', style: TextStyle(fontSize: 12)),
                secondary: const Icon(Icons.security_rounded, color: Color(0xFF007AFF)),
                value: _verificarMd5,
                onChanged: (val) async {
                  setState(() => _verificarMd5 = val);
                  final prefs = await SharedPreferences.getInstance();
                  await prefs.setBool('verificar_md5', val);
                  Navigator.pop(context); // Opcional: cerrar al cambiar
                },
              ),
            ),
            const SizedBox(height: 30),
          ],
        ),
      ),
    );
  }

  Widget _buildProgressSection() {
    return Container(
      margin: const EdgeInsets.only(top: 16),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(16)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: _nombresArchivos.keys.map((id) {
          final nombre = _nombresArchivos[id]!;
          final progreso = _progresosArchivos[id];
          final vel = _velocidades[id] ?? '';
          final eta = _tiemposRestantes[id] ?? '';
          final reanudando = _esReanudacion[id] == true;
          
          return Padding(
            padding: const EdgeInsets.only(bottom: 12.0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(child: Text(nombre + (reanudando ? ' (Reanudando...)' : ''), style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500), maxLines: 1, overflow: TextOverflow.ellipsis)),
                    InkWell(onTap: () => _cancelTokens[id]?.cancel(), child: const Icon(Icons.cancel, color: Colors.redAccent, size: 20))
                  ],
                ),
                const SizedBox(height: 8),
                LinearProgressIndicator(value: progreso, minHeight: 6, borderRadius: BorderRadius.circular(3)),
                const SizedBox(height: 4),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                     Text(vel, style: const TextStyle(fontSize: 11, color: Colors.grey)),
                     if (eta.isNotEmpty) Text('Faltan: $eta', style: const TextStyle(fontSize: 11, color: Colors.grey)),
                  ],
                )
              ],
            ),
          );
        }).toList(),
      ),
    );
  }

  Widget _buildDeviceTile({Service? d, required String nombre, required bool esVinculado, required bool isOnline}) {
    return Card(
      elevation: 0,
      color: Colors.white,
      margin: const EdgeInsets.only(top: 8),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: ListTile(
        leading: Icon(Icons.devices, color: esVinculado ? (isOnline ? Colors.green : Colors.grey.shade400) : Colors.grey),
        title: Text(nombre, style: TextStyle(fontWeight: esVinculado ? FontWeight.w600 : FontWeight.normal, color: isOnline || !esVinculado ? Colors.black87 : Colors.grey)),
        subtitle: esVinculado ? Text(isOnline ? 'En línea' : 'Fuera de línea', style: TextStyle(color: isOnline ? Colors.green : Colors.red.shade300, fontSize: 12, fontWeight: FontWeight.w500)) : null,
        trailing: esVinculado 
          ? Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (isOnline && d != null) ...[
                  IconButton(icon: const Icon(Icons.folder_open), onPressed: () => _explorarRemoto(d)),
                  IconButton(icon: const Icon(Icons.send, color: Color(0xFF007AFF)), onPressed: () => _enviarArchivos(d)),
                ],
                IconButton(icon: Icon(Icons.link_off, color: Colors.red.shade300), tooltip: 'Desvincular', onPressed: () => _confirmarDesvinculacion(nombre)),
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
        title: const Row(children: [Icon(Icons.system_update, color: Color(0xFF007AFF)), SizedBox(width: 10), Text('Instalador detectado')]),
        content: Text('Has descargado "$nombreArchivo".\n\n¿Deseas ejecutar este archivo APK ahora?\n\nEl sistema detectará automáticamente si es una instalación nueva o una actualización de esta app.', style: const TextStyle(fontSize: 14)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Más tarde', style: TextStyle(color: Colors.grey))),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF007AFF), foregroundColor: Colors.white, elevation: 0, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8))),
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Instalar / Actualizar'),
          ),
        ],
      ),
    );

    if (confirmar == true) {
      final resultado = await OpenFilex.open(rutaArchivo);
      if (resultado.type != ResultType.done) _notificar('No se pudo abrir el instalador: ${resultado.message}');
    }
  }
}

// Genera una cadena aleatoria de un solo uso (Nonce)
  String _generarReto() {
    final random = Random.secure();
    final values = List<int>.generate(32, (i) => random.nextInt(256));
    return base64UrlEncode(values);
  }

  // Calcula el Hash SHA-256 de la combinación del PIN y el Reto
  String _calcularRespuestaSegura(String pin, String reto) {
    var bytes = utf8.encode(pin + reto);
    var digest = sha256.convert(bytes);
    return digest.toString();
  }

// ==========================================
// NUEVO WIDGET: EXPLORADOR REMOTO
// ==========================================
class RemoteExplorer extends StatefulWidget {
  final Service dispositivo;
  final String ip;
  final HttpClient httpClient;
  final String rutaLocalDescarga;

  const RemoteExplorer({
    Key? key, 
    required this.dispositivo, 
    required this.ip, 
    required this.httpClient,
    required this.rutaLocalDescarga
  }) : super(key: key);

  @override
  State<RemoteExplorer> createState() => _RemoteExplorerState();
}

class _RemoteExplorerState extends State<RemoteExplorer> {
  List<String> _rutaActual = [];
  Map<String, CacheDirectorio> _cache = {};
  List<FileItem> _itemsActuales = [];
  bool _isLoading = false;
  
  bool _isGridView = false;
  bool _isMultiSelect = false;
  Set<String> _seleccionados = {};
  
  String _espacioLibre = "Calculando...";
  Timer? _espacioTimer;
  
  FileFilter _filtroActivo = FileFilter.todos;
  SortBy _ordenActivo = SortBy.nombre;
  bool _ordenAscendente = true;
  
  bool _isSearching = false;
  String _searchQuery = "";
  final TextEditingController _searchController = TextEditingController();

  bool _esMultimedia(String nombre) {
    String ext = nombre.split('.').last.toLowerCase();
    return ['jpg', 'jpeg', 'png', 'webp', 'gif', 'mp4', 'mkv', 'avi', 'mov'].contains(ext);
  }

  // Variables para la cola de descargas
  Queue<String> _colaDescargas = Queue();
  int _descargasActivas = 0;
  double _progresoLoteGeneral = 0;
  bool _mostrandoProgresoLote = false;
  CancelToken? _cancelLote;

  @override
  void initState() {
    super.initState();
    _cargarPreferencias();
    _cargarDirectorio(forzarRefresh: true);
    _obtenerEspacio();
    _espacioTimer = Timer.periodic(const Duration(seconds: 60), (_) => _obtenerEspacio());
  }

  @override
  void dispose() {
    _espacioTimer?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _cargarPreferencias() async {
    final prefs = await SharedPreferences.getInstance();
    setState(() {
      _isGridView = prefs.getBool('explorer_is_grid') ?? false;
      List<String>? ultimaRuta = prefs.getStringList('ultima_ruta_${widget.dispositivo.name}');
      if (ultimaRuta != null) _rutaActual = ultimaRuta;
    });
  }

  Future<void> _guardarRuta() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('ultima_ruta_${widget.dispositivo.name}', _rutaActual);
  }

  String get _rutaString => _rutaActual.join('/');

  Future<void> _obtenerEspacio() async {
    try {
      HttpClientRequest req = await widget.httpClient.get(widget.ip, widget.dispositivo.port!, '/espacio').timeout(const Duration(seconds: 5));
      HttpClientResponse res = await req.close().timeout(const Duration(seconds: 5));
      String body = await utf8.decoder.bind(res).join();
      var data = jsonDecode(body);
      if(mounted) {
        setState(() {
          if(data['libreMB'] == -1) _espacioLibre = "Espacio remoto desconocido";
          else _espacioLibre = "${data['libreMB']} MB Libres";
        });
      }
    } catch(e) {
      if(mounted) setState(() => _espacioLibre = "Error al obtener espacio");
    }
  }

  Future<void> _cargarDirectorio({bool forzarRefresh = false}) async {
    setState(() => _isLoading = true);
    final ruta = _rutaString;
    
    if (!forzarRefresh && _cache.containsKey(ruta) && _cache[ruta]!.isValid) {
      setState(() {
        _itemsActuales = _cache[ruta]!.items;
        _isLoading = false;
      });
      return;
    }

    try {
      HttpClientRequest req = await widget.httpClient.get(widget.ip, widget.dispositivo.port!, '/listar-directorio?path=${Uri.encodeComponent(ruta)}')
          .timeout(const Duration(seconds: 15));
      HttpClientResponse res = await req.close().timeout(const Duration(seconds: 15));
      
      if (res.statusCode == HttpStatus.ok) {
        String body = await utf8.decoder.bind(res).join();
        List<dynamic> jsonList = jsonDecode(body);
        List<FileItem> items = jsonList.map((e) => FileItem.fromJson(e)).toList();
        
        _cache[ruta] = CacheDirectorio(items);
        if (mounted && _rutaString == ruta) {
          setState(() {
            _itemsActuales = items;
            _isLoading = false;
          });
        }
      } else {
        throw Exception("Error ${res.statusCode}");
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Error al cargar carpeta: $e')));
        setState(() => _isLoading = false);
      }
    }
  }

  String _formatSize(int bytes) {
    if (bytes <= 0) return "0 B";
    const suffixes = ["B", "KB", "MB", "GB"];
    int i = (log(bytes) / log(1024)).floor();
    return '${(bytes / pow(1024, i)).toStringAsFixed(2)} ${suffixes[i]}';
  }

  List<FileItem> get _itemsFiltrados {
    var list = _itemsActuales.where((item) {
      if (_searchQuery.isNotEmpty && !item.nombre.toLowerCase().contains(_searchQuery.toLowerCase())) return false;
      if (_filtroActivo != FileFilter.todos && !item.esDirectorio) {
        String ext = item.nombre.split('.').last.toLowerCase();
        if (_filtroActivo == FileFilter.apk && ext != 'apk') return false;
        if (_filtroActivo == FileFilter.imagenes && !['jpg','jpeg','png','gif'].contains(ext)) return false;
        if (_filtroActivo == FileFilter.videos && !['mp4','mkv','avi'].contains(ext)) return false;
        if (_filtroActivo == FileFilter.documentos && !['pdf','txt','doc','docx'].contains(ext)) return false;
      }
      return true;
    }).toList();

    list.sort((a, b) {
      if (a.esDirectorio && !b.esDirectorio) return -1;
      if (!a.esDirectorio && b.esDirectorio) return 1;
      int cmp = 0;
      if (_ordenActivo == SortBy.nombre) cmp = a.nombre.compareTo(b.nombre);
      else if (_ordenActivo == SortBy.tamano) cmp = a.tamano.compareTo(b.tamano);
      else if (_ordenActivo == SortBy.fecha) cmp = a.fechaModificacion.compareTo(b.fechaModificacion);
      return _ordenAscendente ? cmp : -cmp;
    });
    return list;
  }

  void _entrarDirectorio(String nombre) {
    setState(() {
      _rutaActual.add(nombre);
      _searchQuery = "";
      _searchController.clear();
      _isSearching = false;
      _seleccionados.clear();
    });
    _guardarRuta();
    _cargarDirectorio();
  }

  void _irAIndex(int index) {
    setState(() {
      _rutaActual = _rutaActual.sublist(0, index + 1);
      _seleccionados.clear();
    });
    _guardarRuta();
    _cargarDirectorio();
  }

  void _toggleVista() async {
    final prefs = await SharedPreferences.getInstance();
    setState(() {
      _isGridView = !_isGridView;
      prefs.setBool('explorer_is_grid', _isGridView);
    });
  }

  // --- LÓGICA DE DESCARGA MÚLTIPLE ---
  void _descargarSeleccion() {
    if (_seleccionados.isEmpty) return;
    for (String ruta in _seleccionados) {
      _colaDescargas.add(ruta);
    }
    setState(() {
      _isMultiSelect = false;
      _seleccionados.clear();
      _mostrandoProgresoLote = true;
      _progresoLoteGeneral = 0.0;
      _cancelLote = CancelToken();
    });
    _procesarCola();
  }

  Future<void> _procesarCola() async {
    while (_descargasActivas < 3 && _colaDescargas.isNotEmpty) {
      if (_cancelLote?.isCancelled == true) {
        _colaDescargas.clear();
        setState(() => _mostrandoProgresoLote = false);
        break;
      }
      
      String rutaItem = _colaDescargas.removeFirst();
      _descargasActivas++;
      
      _iniciarDescargaUnitaria(rutaItem).then((_) {
        _descargasActivas--;
        if (_colaDescargas.isEmpty && _descargasActivas == 0) {
           if(mounted) {
             setState(() => _mostrandoProgresoLote = false);
             ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Descarga por lotes finalizada')));
           }
        } else {
           _procesarCola();
        }
      }).catchError((e) {
        _descargasActivas--;
        _procesarCola();
      });
    }
  }

  Future<void> _iniciarDescargaUnitaria(String rutaRemota) async {
    final nombreArchivo = rutaRemota.split('/').last; // Extraemos el nombre
    final rutaLocal = '${widget.rutaLocalDescarga}/$rutaRemota';
    final archivoLocal = File(rutaLocal);
    
    if (!archivoLocal.parent.existsSync()) archivoLocal.parent.createSync(recursive: true);
    
    IOSink? sink;
    try {
      HttpClientRequest req = await widget.httpClient.get(widget.ip, widget.dispositivo.port!, '/descargar?file=${Uri.encodeComponent(rutaRemota)}')
          .timeout(const Duration(seconds: 15));
      HttpClientResponse res = await req.close().timeout(const Duration(seconds: 15));
      
      if (res.statusCode == HttpStatus.ok) {
        sink = archivoLocal.openWrite();
        await for (var chunk in res) {
           if (_cancelLote?.isCancelled == true) throw CancelledException();
           sink.add(chunk);
        }
        await sink.flush();
        await sink.close();

        // NUEVO: Si es un APK, lanzamos el instalador
        if (Platform.isAndroid && nombreArchivo.toLowerCase().endsWith('.apk')) {
           _dispararInstaladorDesdeExplorador(rutaLocal, nombreArchivo);
        }
      }
    } catch (e) {
      await sink?.close();
      rethrow;
    }
  }

  Future<void> _dispararInstaladorDesdeExplorador(String rutaArchivo, String nombreArchivo) async {
    // 1. Verificamos activamente si el archivo está listo y libre de bloqueos
    bool estaListo = await _verificarArchivoListo(rutaArchivo);

    if (!mounted) return;

    if (!estaListo) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('No se puede instalar: "$nombreArchivo" está corrupto o bloqueado por el sistema.'))
      );
      return;
    }

    // 2. Si el código llega aquí, es porque el APK es 100% seguro de abrir
    bool? confirmar = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Row(children: [Icon(Icons.system_update, color: Color(0xFF007AFF)), SizedBox(width: 10), Text('Instalador detectado')]),
        content: Text('Has descargado "$nombreArchivo".\n\n¿Deseas ejecutar este archivo APK ahora?', style: const TextStyle(fontSize: 14)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Más tarde', style: TextStyle(color: Colors.grey))),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF007AFF), 
              foregroundColor: Colors.white, 
              elevation: 0, 
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8))
            ),
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Instalar'),
          ),
        ],
      ),
    );

    if (confirmar == true) {
      final resultado = await OpenFilex.open(rutaArchivo);
      if (resultado.type != ResultType.done && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('No se pudo abrir el instalador: ${resultado.message}')));
      }
    }
  }

  // --- MENÚ CONTEXTUAL ---
  void _mostrarMenuContextual(FileItem item) {
    HapticFeedback.selectionClick();
    showModalBottomSheet(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(item.nombre, style: const TextStyle(fontWeight: FontWeight.bold)),
              subtitle: Text(_formatSize(item.tamano)),
            ),
            const Divider(),
            if (!item.esDirectorio) ListTile(
              leading: const Icon(Icons.download),
              title: const Text('Descargar'),
              onTap: () {
                Navigator.pop(context);
                _colaDescargas.add(item.ruta);
                setState(() => _mostrandoProgresoLote = true);
                _procesarCola();
              },
            ),
            if (!item.esDirectorio) ListTile(
              leading: const Icon(Icons.visibility),
              title: const Text('Vista previa'),
              onTap: () {
                Navigator.pop(context);
                _mostrarVistaPrevia(item);
              },
            ),
            ListTile(
              leading: const Icon(Icons.edit),
              title: const Text('Renombrar remoto'),
              onTap: () {
                Navigator.pop(context);
                _renombrarRemoto(item);
              },
            ),
            ListTile(
              leading: const Icon(Icons.delete, color: Colors.red),
              title: const Text('Eliminar remoto', style: TextStyle(color: Colors.red)),
              onTap: () {
                Navigator.pop(context);
                _eliminarRemoto(item);
              },
            ),
          ],
        ),
      )
    );
  }

  Future<void> _eliminarRemoto(FileItem item) async {
    bool? confirmar = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Eliminar archivo'),
        content: Text('¿Seguro que deseas eliminar "${item.nombre}" del dispositivo remoto?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancelar')),
          ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: Colors.red), onPressed: () => Navigator.pop(c, true), child: const Text('Eliminar', style: TextStyle(color: Colors.white))),
        ],
      )
    );

    if (confirmar == true) {
      try {
        HttpClientRequest req = await widget.httpClient.delete(widget.ip, widget.dispositivo.port!, '/eliminar?file=${Uri.encodeComponent(item.ruta)}');
        HttpClientResponse res = await req.close();
        if (res.statusCode == HttpStatus.ok) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Eliminado con éxito')));
          _cargarDirectorio(forzarRefresh: true);
        } else {
          throw Exception("Error del servidor");
        }
      } catch (e) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Error al eliminar')));
      }
    }
  }

  Future<void> _renombrarRemoto(FileItem item) async {
    TextEditingController ctrl = TextEditingController(text: item.nombre);
    String? nuevoNombre = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Renombrar'),
        content: TextField(controller: ctrl, decoration: const InputDecoration(hintText: 'Nuevo nombre')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancelar')),
          ElevatedButton(onPressed: () => Navigator.pop(c, ctrl.text), child: const Text('Renombrar')),
        ],
      )
    );

    if (nuevoNombre != null && nuevoNombre.isNotEmpty && nuevoNombre != item.nombre) {
      try {
        HttpClientRequest req = await widget.httpClient.post(widget.ip, widget.dispositivo.port!, '/renombrar');
        String parentPath = _rutaString;
        String newRuta = parentPath.isEmpty ? nuevoNombre : '$parentPath/$nuevoNombre';
        
        req.add(utf8.encode(jsonEncode({'old': item.ruta, 'new': newRuta})));
        HttpClientResponse res = await req.close();
        
        if (res.statusCode == HttpStatus.ok) {
          _cargarDirectorio(forzarRefresh: true);
        } else {
          throw Exception("Falló renombrado");
        }
      } catch(e) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Error: $e')));
      }
    }
  }

  void _mostrarVistaPrevia(FileItem item) {
    String ext = item.nombre.split('.').last.toLowerCase();
    String url = 'http://${widget.ip}:${widget.dispositivo.port}/descargar?file=${Uri.encodeComponent(item.ruta)}';

    if (['jpg','jpeg','png','gif'].contains(ext)) {
      showDialog(context: context, builder: (_) => Dialog(
        backgroundColor: Colors.black,
        insetPadding: EdgeInsets.zero,
        child: Stack(
          children: [
            Center(child: InteractiveViewer(child: Image.network(url, loadingBuilder: (c, child, progress) {
              if(progress == null) return child;
              return const CircularProgressIndicator(color: Colors.white);
            }))),
            Positioned(top: 40, right: 20, child: IconButton(icon: const Icon(Icons.close, color: Colors.white, size: 30), onPressed: () => Navigator.pop(context))),
            Positioned(bottom: 40, left: 0, right: 0, child: Center(child: ElevatedButton.icon(icon: const Icon(Icons.download), label: const Text('Descargar'), onPressed: () {
              Navigator.pop(context);
              _colaDescargas.add(item.ruta);
              setState(() => _mostrandoProgresoLote = true);
              _procesarCola();
            })))
          ],
        )
      ));
    } else {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Vista previa no disponible para este formato')));
    }
  }

  Widget _buildBreadcrumbs() {
    List<Widget> crumbs = [
      InkWell(
        onTap: () {
          setState(() { _rutaActual.clear(); _seleccionados.clear(); });
          _guardarRuta();
          _cargarDirectorio();
        },
        child: const Padding(padding: EdgeInsets.symmetric(horizontal: 8, vertical: 12), child: Icon(Icons.home, size: 20, color: Color(0xFF007AFF))),
      )
    ];

    for (int i = 0; i < _rutaActual.length; i++) {
      crumbs.add(const Text(" / ", style: TextStyle(color: Colors.grey)));
      crumbs.add(InkWell(
        onTap: () => _irAIndex(i),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 12),
          child: Text(_rutaActual[i], style: const TextStyle(fontWeight: FontWeight.w500, color: Color(0xFF007AFF))),
        ),
      ));
    }

    return Container(
      height: 45,
      decoration: BoxDecoration(color: Colors.white, border: Border(bottom: BorderSide(color: Colors.grey.shade200))),
      child: ListView(scrollDirection: Axis.horizontal, children: crumbs),
    );
  }

  Widget _buildFiltrosYOrden() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      color: Colors.grey.shade50,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          PopupMenuButton<FileFilter>(
            icon: Icon(Icons.filter_list, color: _filtroActivo != FileFilter.todos ? Colors.blue : Colors.grey),
            onSelected: (val) => setState(() => _filtroActivo = val),
            itemBuilder: (c) => [
              const PopupMenuItem(value: FileFilter.todos, child: Text('Todos los archivos')),
              const PopupMenuItem(value: FileFilter.apk, child: Text('Solo APKs')),
              const PopupMenuItem(value: FileFilter.imagenes, child: Text('Imágenes')),
              const PopupMenuItem(value: FileFilter.documentos, child: Text('Documentos')),
            ],
          ),
          Text(_espacioLibre, style: const TextStyle(fontSize: 12, color: Colors.grey, fontWeight: FontWeight.bold)),
          PopupMenuButton<SortBy>(
            icon: const Icon(Icons.sort, color: Colors.grey),
            onSelected: (val) {
              if (_ordenActivo == val) {
                setState(() => _ordenAscendente = !_ordenAscendente);
              } else {
                setState(() { _ordenActivo = val; _ordenAscendente = true; });
              }
            },
            itemBuilder: (c) => [
              PopupMenuItem(value: SortBy.nombre, child: Text('Nombre ${_ordenActivo==SortBy.nombre ? (_ordenAscendente?'(A-Z)':'(Z-A)') : ''}')),
              PopupMenuItem(value: SortBy.tamano, child: Text('Tamaño ${_ordenActivo==SortBy.tamano ? (_ordenAscendente?'(+)':'(-)') : ''}')),
              PopupMenuItem(value: SortBy.fecha, child: Text('Fecha ${_ordenActivo==SortBy.fecha ? (_ordenAscendente?'(Antiguo)':'(Nuevo)') : ''}')),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildLista() {
    var items = _itemsFiltrados;
    if (items.isEmpty) return const Center(child: Text('La carpeta está vacía o ningún archivo coincide', style: TextStyle(color: Colors.grey)));

    return RefreshIndicator(
      onRefresh: () => _cargarDirectorio(forzarRefresh: true),
      child: _isGridView 
        ? GridView.builder(
            padding: const EdgeInsets.all(8),
            // MODIFICACIÓN: Cambio a "MaxCrossAxisExtent" para hacerlo responsivo en PC
            gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
              maxCrossAxisExtent: 160, // Ancho máximo de la tarjeta (en píxeles lógicos)
              childAspectRatio: 1.0,   // Ajustado a 1.0 para que sean más cuadradas, pero puedes regresar a 1.1 si las prefieres rectangulares
              crossAxisSpacing: 8, 
              mainAxisSpacing: 8
            ),
            itemCount: items.length,
            itemBuilder: (c, i) => _buildGridItem(items[i])
          )
        : ListView.builder(
            itemCount: items.length,
            itemBuilder: (c, i) => _buildListItem(items[i])
          ),
    );
  }

  // Método para determinar el icono y color según el tipo de archivo
  (IconData, Color) _obtenerIconoYColor(String nombre, bool esDirectorio) {
    if (esDirectorio) return (Icons.folder, Colors.amber);
    
    // Extraer extensión de forma segura
    String ext = nombre.contains('.') ? nombre.split('.').last.toLowerCase() : '';
    
    switch (ext) {
      case 'pdf': 
        return (Icons.picture_as_pdf, Colors.redAccent);
      case 'apk': 
        return (Icons.android, Colors.green);
      case 'jpg': case 'jpeg': case 'png': case 'gif': case 'webp': case 'svg':
        return (Icons.image, Colors.blue);
      case 'mp4': case 'mkv': case 'avi': case 'mov': 
        return (Icons.video_file, Colors.purple);
      case 'mp3': case 'wav': case 'ogg': case 'm4a': 
        return (Icons.audio_file, Colors.orange);
      case 'doc': case 'docx': case 'txt': case 'rtf':
        return (Icons.description, Colors.blueGrey);
      case 'xls': case 'xlsx': case 'csv': 
        return (Icons.table_chart, Colors.green.shade700);
      case 'ppt': case 'pptx':
        return (Icons.co_present, Colors.deepOrange);
      case 'zip': case 'rar': case '7z': case 'tar': case 'gz': 
        return (Icons.folder_zip, Colors.brown);
      default: 
        return (Icons.insert_drive_file, Colors.grey);
    }
  }

  Widget _buildListItem(FileItem item) {
    final iconData = _obtenerIconoYColor(item.nombre, item.esDirectorio);
    IconData icon = iconData.$1;
    Color iconColor = iconData.$2;

    Widget visualLeading;
    if (_esMultimedia(item.nombre)) {
      String urlThumb = 'http://${widget.ip}:${widget.dispositivo.port}/thumbnail?file=${Uri.encodeComponent(item.ruta)}';
      visualLeading = ClipRRect(
        borderRadius: BorderRadius.circular(6),
        child: Image.network(
          urlThumb,
          width: 40,
          height: 40,
          fit: BoxFit.cover,
          gaplessPlayback: true, // Evita parpadeos al hacer scroll
          errorBuilder: (c, e, s) => Icon(icon, color: iconColor, size: 36),
          frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
            if (wasSynchronouslyLoaded) return child;
            return AnimatedOpacity(
              opacity: frame == null ? 0 : 1,
              duration: const Duration(milliseconds: 300),
              curve: Curves.easeOut,
              child: child,
            );
          },
        ),
      );
    } else {
      visualLeading = Icon(icon, color: iconColor, size: 36);
    }

    return ListTile(
      // MODIFICACIÓN AQUÍ: Usamos un Row para mostrar el Checkbox y la imagen juntos
      leading: _isMultiSelect && !item.esDirectorio
        ? Row(
            mainAxisSize: MainAxisSize.min, // Importante para que el Row no ocupe todo el ancho
            children: [
              Checkbox(
                value: _seleccionados.contains(item.ruta), 
                onChanged: (v) {
                  setState(() { v == true ? _seleccionados.add(item.ruta) : _seleccionados.remove(item.ruta); });
                }
              ),
              const SizedBox(width: 8), // Un pequeño espacio de separación
              visualLeading, // <--- Aquí mantenemos la miniatura o ícono
            ],
          )
        : visualLeading,
      title: Text(item.nombre, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(item.esDirectorio ? 'Carpeta' : _formatSize(item.tamano)),
      onTap: () {
        if (item.esDirectorio) {
          // Un toque normal en una carpeta la sigue abriendo
          _entrarDirectorio(item.nombre);
        } else {
          // Un toque normal en un archivo lo selecciona/deselecciona
          setState(() {
            _isMultiSelect = true; // Entra en modo selección automáticamente
            
            if (_seleccionados.contains(item.ruta)) {
              _seleccionados.remove(item.ruta); // Si ya estaba, lo quita
              
              // Si quitamos el último elemento, apagamos el modo selección
              if (_seleccionados.isEmpty) {
                _isMultiSelect = false;
              }
            } else {
              _seleccionados.add(item.ruta); // Si no estaba, lo agrega
            }
          });
        }
      },
      onLongPress: () {
        if (!item.esDirectorio) {
          // Mantener presionado abre el menú contextual
          HapticFeedback.heavyImpact(); // Mantenemos la pequeña vibración
          _mostrarMenuContextual(item);
        }
      },
    );
  }

  Widget _buildGridItem(FileItem item) {
    final iconData = _obtenerIconoYColor(item.nombre, item.esDirectorio);
    IconData icon = iconData.$1;
    Color iconColor = iconData.$2;

    Widget centerContent;

    // Verificamos que sea multimedia y no sea una carpeta
    if (!item.esDirectorio && _esMultimedia(item.nombre)) {
      String urlThumb = 'http://${widget.ip}:${widget.dispositivo.port}/thumbnail?file=${Uri.encodeComponent(item.ruta)}';
      
      centerContent = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch, // Estira la imagen a lo ancho
        children: [
          Expanded(
            child: Container(
              color: Colors.grey.shade200, // Fondo suave mientras carga
              child: Image.network(
                urlThumb,
                fit: BoxFit.cover, // Llena el espacio sin deformarse
                gaplessPlayback: true,
                errorBuilder: (c, e, s) => Icon(icon, color: iconColor, size: 48),
                // Animación de entrada suave
                frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
                  if (wasSynchronouslyLoaded) return child;
                  return AnimatedOpacity(
                    opacity: frame == null ? 0 : 1,
                    duration: const Duration(milliseconds: 300),
                    curve: Curves.easeOut,
                    child: child,
                  );
                },
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 8.0, left: 6.0, right: 6.0, bottom: 2.0),
            child: Text(
              item.nombre, 
              maxLines: 1, 
              overflow: TextOverflow.ellipsis, 
              textAlign: TextAlign.center, 
              style: const TextStyle(fontSize: 12)
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(bottom: 6.0),
            child: Text(
              _formatSize(item.tamano), 
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.grey, fontSize: 10)
            ),
          ),
        ],
      );
    } else {
      // Diseño para carpetas y archivos comunes (Pdf, Apk, etc.)
      centerContent = Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, color: iconColor, size: 48),
            const SizedBox(height: 8),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8.0),
              child: Text(item.nombre, maxLines: 1, overflow: TextOverflow.ellipsis, textAlign: TextAlign.center, style: const TextStyle(fontSize: 13)),
            ),
            if (!item.esDirectorio) 
              Text(_formatSize(item.tamano), style: const TextStyle(color: Colors.grey, fontSize: 11)),
          ],
        ),
      );
    }

    return InkWell(
      onTap: () {
        if (item.esDirectorio) {
          // Un toque normal en una carpeta la sigue abriendo
          _entrarDirectorio(item.nombre);
        } else {
          // Un toque normal en un archivo lo selecciona/deselecciona
          setState(() {
            _isMultiSelect = true; // Entra en modo selección automáticamente
            
            if (_seleccionados.contains(item.ruta)) {
              _seleccionados.remove(item.ruta); // Si ya estaba, lo quita
              
              // Si quitamos el último elemento, apagamos el modo selección
              if (_seleccionados.isEmpty) {
                _isMultiSelect = false;
              }
            } else {
              _seleccionados.add(item.ruta); // Si no estaba, lo agrega
            }
          });
        }
      },
      onLongPress: () {
        if (!item.esDirectorio) {
          // Mantener presionado abre el menú contextual
          HapticFeedback.heavyImpact(); // Mantenemos la pequeña vibración
          _mostrarMenuContextual(item);
        }
      },
      child: Card(
        // Clip.antiAlias es CRÍTICO aquí para que la miniatura no se desborde de las esquinas redondeadas del Card
        clipBehavior: Clip.antiAlias, 
        color: _seleccionados.contains(item.ruta) ? Colors.blue.shade50 : Colors.white,
        elevation: 1,
        // Agregamos un borde azul cuando está seleccionado para que resalte más en modo Grid
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(
            color: _seleccionados.contains(item.ruta) ? const Color(0xFF007AFF) : Colors.transparent,
            width: 2,
          ),
        ),
        child: Stack(
          children: [
            centerContent,
            if (_isMultiSelect && !item.esDirectorio) 
              Positioned(
                top: 4, 
                right: 4, 
                child: Checkbox(
                  // Fondo blanco para que el checkbox no se pierda si la imagen es oscura
                  fillColor: WidgetStateProperty.resolveWith((states) => states.contains(WidgetState.selected) ? const Color(0xFF007AFF) : Colors.white),
                  checkColor: Colors.white,
                  value: _seleccionados.contains(item.ruta), 
                  onChanged: (v) {
                    setState(() { v == true ? _seleccionados.add(item.ruta) : _seleccionados.remove(item.ruta); });
                  }
                )
              )
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvoked: (didPop) {
        if (didPop) return;
        if (_isMultiSelect) {
          setState(() { _isMultiSelect = false; _seleccionados.clear(); });
        } else if (_isSearching) {
          setState(() { _isSearching = false; _searchQuery = ""; _searchController.clear(); });
        } else if (_rutaActual.isNotEmpty) {
          setState(() => _rutaActual.removeLast());
          _guardarRuta();
          _cargarDirectorio();
        } else {
          Navigator.pop(context);
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: _isSearching
            ? TextField(
                controller: _searchController,
                autofocus: true,
                decoration: const InputDecoration(hintText: 'Buscar...', border: InputBorder.none, hintStyle: TextStyle(color: Colors.black54)),
                onChanged: (v) => setState(() => _searchQuery = v),
              )
            : Text(_isMultiSelect ? '${_seleccionados.length} seleccionados' : widget.dispositivo.name ?? 'Explorador', style: const TextStyle(fontSize: 18)),
          actions: [
            if (!_isMultiSelect) IconButton(
              icon: Icon(_isSearching ? Icons.close : Icons.search),
              onPressed: () => setState(() {
                _isSearching = !_isSearching;
                if (!_isSearching) { _searchQuery = ""; _searchController.clear(); }
              }),
            ),
            if (!_isMultiSelect) IconButton(
              icon: Icon(_isGridView ? Icons.view_list : Icons.grid_view),
              onPressed: _toggleVista,
            ),
            if (_isMultiSelect) IconButton(
              icon: const Icon(Icons.select_all),
              onPressed: () {
                setState(() {
                  var archivos = _itemsActuales.where((i) => !i.esDirectorio).map((i) => i.ruta);
                  if (_seleccionados.length == archivos.length) { _seleccionados.clear(); } 
                  else { _seleccionados.addAll(archivos); }
                });
              },
            ),
            if (_isMultiSelect) IconButton(
              icon: const Icon(Icons.close),
              onPressed: () => setState(() { _isMultiSelect = false; _seleccionados.clear(); }),
            )
          ],
        ),
        body: Column(
          children: [
            _buildBreadcrumbs(),
            _buildFiltrosYOrden(),
            if (_mostrandoProgresoLote) Container(
              padding: const EdgeInsets.all(12),
              color: Colors.blue.shade50,
              child: Row(
                children: [
                   const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)),
                   const SizedBox(width: 12),
                   Expanded(child: Text('Descargando lote (${_colaDescargas.length + _descargasActivas} restantes)...', style: const TextStyle(fontSize: 13))),
                   IconButton(icon: const Icon(Icons.cancel, color: Colors.red), onPressed: () => _cancelLote?.cancel())
                ],
              ),
            ),
            Expanded(
              child: _isLoading 
                ? const Center(child: CircularProgressIndicator())
                : _buildLista(),
            ),
          ],
        ),
        floatingActionButton: _isMultiSelect && _seleccionados.isNotEmpty
          ? FloatingActionButton.extended(
              onPressed: _descargarSeleccion,
              icon: const Icon(Icons.download),
              label: Text('Descargar ${_seleccionados.length}'),
            )
          : null,
      ),
    );
  }
}