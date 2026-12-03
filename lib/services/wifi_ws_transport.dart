import 'wifi_ws_stub.dart'
    if (dart.library.io) 'wifi_ws_io.dart';

/// Cross-platform facade for connecting to the PortaStat ESP32 over Wi-Fi WebSocket.
///
/// Default ESP32 SoftAP endpoint: `ws://192.168.4.1:81`.
abstract class WifiWsTransport {
  factory WifiWsTransport() => createWifiWsTransport();

  /// Whether native WebSocket transport is supported on this platform.
  bool get isSupported;

  /// Whether a WebSocket connection to the ESP32 is currently open.
  bool get isOpen;

  /// Currently connected endpoint (e.g. `192.168.4.1:81`), or null if disconnected.
  String? get connectedEndpoint;

  /// Stream of complete newline-delimited ASCII lines received from the ESP32.
  Stream<String> get lineStream;

  /// Stream of connection errors or unexpected disconnect messages.
  Stream<String> get errorStream;

  /// Connect to the ESP32 WebSocket server at `ws://[host]:[port]`.
  Future<bool> connect(
    String host, {
    int port = 81,
    Duration timeout = const Duration(seconds: 5),
  });

  /// Send a command line to the connected ESP32.
  bool sendLine(String line);

  /// Close the active WebSocket connection.a
  Future<void> disconnect();

  /// Release all resources.
  void dispose();
}
