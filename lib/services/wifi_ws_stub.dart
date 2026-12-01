import 'dart:async';
import 'wifi_ws_transport.dart';

/// Fallback no-op implementation for platforms without `dart:io` WebSocket support.
WifiWsTransport createWifiWsTransport() => _StubWifiWsTransport();

class _StubWifiWsTransport implements WifiWsTransport {
  final StreamController<String> _lineController =
      StreamController<String>.broadcast();
  final StreamController<String> _errorController =
      StreamController<String>.broadcast();

  @override
  bool get isSupported => false;

  @override
  bool get isOpen => false;

  @override
  String? get connectedEndpoint => null;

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
    _errorController.add(
      'Koneksi Wi-Fi WebSocket langsung hanya didukung pada aplikasi Windows/Android.',
    );
    return false;
  }

  @override
  bool sendLine(String line) => false;

  @override
  Future<void> disconnect() async {}

  @override
  void dispose() {
    _lineController.close();
    _errorController.close();
  }
}
