import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'wifi_ws_transport.dart';

WifiWsTransport createWifiWsTransport() => _IoWifiWsTransport();

/// Native `dart:io` WebSocket implementation for Windows, Android, macOS, and Linux.
class _IoWifiWsTransport implements WifiWsTransport {
  WebSocket? _socket;
  StreamSubscription? _socketSub;
  String? _connectedEndpoint;
  bool _manualDisconnect = false;

  final StreamController<String> _lineController =
      StreamController<String>.broadcast();
  final StreamController<String> _errorController =
      StreamController<String>.broadcast();

  @override
  bool get isSupported => true;

  @override
  bool get isOpen =>
      _socket != null && _socket!.readyState == WebSocket.open;

  @override
  String? get connectedEndpoint => _connectedEndpoint;

  @override
  Stream<String> get lineStream => _lineController.stream;

  @override
  Stream<String> get errorStream => _errorController.stream;

  @override
  Future<bool> connect(
    String host, {
    int port = 81,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    await disconnect();
    _manualDisconnect = false;

    final cleanHost = host
        .trim()
        .replaceFirst(RegExp(r'^wss?://', caseSensitive: false), '')
        .replaceFirst(RegExp(r'^https?://', caseSensitive: false), '')
        .split('/')
        .first;

    if (cleanHost.isEmpty) {
      _errorController.add('Alamat IP ESP32 tidak valid.');
      return false;
    }

    final uri = 'ws://$cleanHost:$port';
    try {
      final ws = await WebSocket.connect(uri).timeout(timeout);
      ws.pingInterval = const Duration(seconds: 5);

      _socket = ws;
      _connectedEndpoint = '$cleanHost:$port';

      _socketSub = ws.listen(
        (dynamic message) {
          String payload;
          if (message is String) {
            payload = message;
          } else if (message is List<int>) {
            payload = utf8.decode(message, allowMalformed: true);
          } else {
            return;
          }

          for (final rawLine in payload.split('\n')) {
            final line = rawLine.trim();
            if (line.isNotEmpty) {
              _lineController.add(line);
            }
          }
        },
        onError: (Object err) {
          final endpoint = _connectedEndpoint ?? uri;
          _cleanupSocket();
          if (!_manualDisconnect) {
            _errorController.add('Koneksi Wi-Fi ($endpoint) terputus: $err');
          }
        },
        onDone: () {
          final endpoint = _connectedEndpoint ?? uri;
          _cleanupSocket();
          if (!_manualDisconnect) {
            _errorController.add('Koneksi Wi-Fi ESP32 ($endpoint) terputus.');
          }
        },
        cancelOnError: true,
      );

      return true;
    } on TimeoutException {
      _errorController.add(
        'Waktu koneksi habis ke $uri. Pastikan perangkat terhubung ke Wi-Fi Hotspot ESP32 (PortaStat-AP).',
      );
      return false;
    } catch (e) {
      _errorController.add(
        'Gagal terhubung ke $uri. Pastikan Wi-Fi terhubung ke Hotspot ESP32 (192.168.4.1).',
      );
      return false;
    }
  }

  @override
  bool sendLine(String line) {
    if (!isOpen) return false;
    try {
      _socket!.add(line.trim());
      return true;
    } catch (e) {
      _errorController.add('Gagal mengirim perintah ke ESP32: $e');
      return false;
    }
  }

  void _cleanupSocket() {
    _socketSub?.cancel();
    _socketSub = null;
    _socket = null;
    _connectedEndpoint = null;
  }

  @override
  Future<void> disconnect() async {
    _manualDisconnect = true;
    final ws = _socket;
    _cleanupSocket();
    if (ws != null) {
      try {
        await ws.close();
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    disconnect();
    _lineController.close();
    _errorController.close();
  }
}
