import 'package:flutter/material.dart';
import '../models/device_status.dart';
import '../services/potentiostat_service.dart';

/// Connection badge with interactive bottom sheet for ESP32 Wi-Fi Hotspot (SoftAP)
/// WebSocket connection (`ws://192.168.4.1:81`) and internal simulator switching.
class ConnectionBadge extends StatelessWidget {
  final DeviceStatus status;

  const ConnectionBadge({super.key, required this.status});

  /// Open the ESP32 Wi-Fi & Simulator modal bottom sheet from anywhere in the app.
  static void showConnectionModal(BuildContext context) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => const _Esp32WifiConnectionSheet(),
    );
  }

  @override
  Widget build(BuildContext context) {
    Color badgeColor;
    IconData iconData;

    switch (status.connectionState) {
      case HardwareConnectionState.connected:
        badgeColor = const Color(0xFF10B981);
        iconData = Icons.wifi_rounded;
        break;
      case HardwareConnectionState.simulator:
        badgeColor = const Color(0xFF0284C7);
        iconData = Icons.science_outlined;
        break;
      case HardwareConnectionState.connecting:
      case HardwareConnectionState.scanning:
        badgeColor = const Color(0xFFF59E0B);
        iconData = Icons.wifi_find_rounded;
        break;
      case HardwareConnectionState.disconnected:
        badgeColor = const Color(0xFFEF4444);
        iconData = Icons.wifi_off_rounded;
        break;
    }

    return InkWell(
      onTap: () => showConnectionModal(context),
      borderRadius: BorderRadius.circular(20),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: badgeColor.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: badgeColor.withValues(alpha: 0.35)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(iconData, color: badgeColor, size: 16),
            const SizedBox(width: 6),
            Text(
              status.connectionState.label,
              style: TextStyle(
                color: badgeColor,
                fontWeight: FontWeight.w700,
                fontSize: 12,
              ),
            ),
            const SizedBox(width: 6),
            Container(
              width: 1,
              height: 12,
              color: badgeColor.withValues(alpha: 0.3),
            ),
            const SizedBox(width: 6),
            Icon(
              status.batteryPercent != null
                  ? Icons.battery_5_bar_rounded
                  : Icons.battery_unknown_rounded,
              color: badgeColor,
              size: 14,
            ),
            Text(
              status.batteryPercent != null ? '${status.batteryPercent}%' : '-',
              style: TextStyle(
                color: badgeColor,
                fontWeight: FontWeight.bold,
                fontSize: 11,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Esp32WifiConnectionSheet extends StatefulWidget {
  const _Esp32WifiConnectionSheet();

  @override
  State<_Esp32WifiConnectionSheet> createState() =>
      _Esp32WifiConnectionSheetState();
}

class _Esp32WifiConnectionSheetState extends State<_Esp32WifiConnectionSheet> {
  final PotentiostatService _service = PotentiostatService();
  late final TextEditingController _hostController;
  late final TextEditingController _portController;

  bool _isConnecting = false;
  String? _feedbackMessage;
  bool _isErrorFeedback = false;

  @override
  void initState() {
    super.initState();
    _hostController = TextEditingController(
      text: PotentiostatService.defaultEsp32Host,
    );
    _portController = TextEditingController(
      text: PotentiostatService.defaultEsp32Port.toString(),
    );
  }

  @override
  void dispose() {
    _hostController.dispose();
    _portController.dispose();
    super.dispose();
  }

  Future<void> _connectWifi() async {
    if (_isConnecting) return;
    final host = _hostController.text.trim().isEmpty
        ? PotentiostatService.defaultEsp32Host
        : _hostController.text.trim();
    final port = int.tryParse(_portController.text.trim()) ??
        PotentiostatService.defaultEsp32Port;

    setState(() {
      _isConnecting = true;
      _feedbackMessage = 'Menghubungkan ke ws://$host:$port...';
      _isErrorFeedback = false;
    });

    final ok = await _service.connectWifi(host: host, port: port);
    if (!mounted) return;

    setState(() {
      _isConnecting = false;
      if (ok) {
        _isErrorFeedback = false;
        _feedbackMessage =
            'Terhubung ke ESP32 Wi-Fi (ws://$host:$port). Siap menerima data!';
      } else {
        _isErrorFeedback = true;
        _feedbackMessage =
            'Gagal terhubung ke ws://$host:$port. Pastikan Wi-Fi perangkat sudah tersambung ke Hotspot "${PotentiostatService.defaultApSsid}".';
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;

    return StreamBuilder<DeviceStatus>(
      stream: _service.deviceStatusStream,
      initialData: _service.deviceStatus,
      builder: (context, snapshot) {
        final status = snapshot.data ?? const DeviceStatus();
        final isWifiConnected =
            status.connectionState == HardwareConnectionState.connected;
        final isSimulator =
            status.connectionState == HardwareConnectionState.simulator;

        return SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(20, 16, 20, 24 + bottomInset),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    'Koneksi Wi-Fi ESP32 PortaStat',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
              Text(
                status.deviceName == '-' && status.serialPortOrMac == '-'
                    ? 'Perangkat aktif: Tidak ada'
                    : 'Perangkat aktif: ${status.deviceName} (${status.serialPortOrMac})',
                style: const TextStyle(fontSize: 12.5, color: Colors.grey),
              ),
              const SizedBox(height: 14),

              // Section 1: ESP32 SoftAP Wi-Fi Hotspot WebSocket
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: isDark
                      ? const Color(0xFF1E293B)
                      : const Color(0xFFF8FAFC),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: isWifiConnected
                        ? const Color(0xFF10B981).withValues(alpha: 0.55)
                        : (isDark ? Colors.white12 : Colors.black12),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Expanded(
                          child: Row(
                            children: [
                              Icon(
                                Icons.wifi_tethering_rounded,
                                size: 20,
                                color: Color(0xFF0284C7),
                              ),
                              SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'Hotspot Wi-Fi ESP32 (SoftAP)',
                                  style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 13.5,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (isWifiConnected)
                          TextButton(
                            onPressed: () async {
                              await _service.disconnectWifi();
                              if (!mounted) return;
                              setState(() {
                                _feedbackMessage = 'Koneksi Wi-Fi ESP32 diputus.';
                                _isErrorFeedback = false;
                              });
                            },
                            child: const Text(
                              'Putuskan',
                              style: TextStyle(
                                color: Colors.red,
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '1. Sambungkan Wi-Fi HP/Laptop ke SSID "${PotentiostatService.defaultApSsid}" (tanpa internet).\n'
                      '2. Tekan Hubungkan untuk menyambung ke server WebSocket ESP32.',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: isDark ? Colors.white70 : const Color(0xFF475569),
                        height: 1.35,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          flex: 3,
                          child: TextField(
                            controller: _hostController,
                            enabled: !isWifiConnected && !_isConnecting,
                            decoration: InputDecoration(
                              labelText: 'IP Address ESP32',
                              hintText: '192.168.4.1',
                              isDense: true,
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(10),
                              ),
                            ),
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          flex: 1,
                          child: TextField(
                            controller: _portController,
                            enabled: !isWifiConnected && !_isConnecting,
                            keyboardType: TextInputType.number,
                            decoration: InputDecoration(
                              labelText: 'Port',
                              hintText: '81',
                              isDense: true,
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(10),
                              ),
                            ),
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        onPressed:
                            isWifiConnected || _isConnecting ? null : _connectWifi,
                        icon: _isConnecting
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              )
                            : Icon(
                                isWifiConnected
                                    ? Icons.check_circle_rounded
                                    : Icons.wifi_rounded,
                                size: 18,
                              ),
                        label: Text(
                          isWifiConnected
                              ? 'Terhubung ke ESP32 (${status.serialPortOrMac})'
                              : (_isConnecting
                                  ? 'Menghubungkan...'
                                  : 'Hubungkan ke Wi-Fi ESP32'),
                          style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 13,
                          ),
                        ),
                        style: FilledButton.styleFrom(
                          backgroundColor: isWifiConnected
                              ? const Color(0xFF10B981)
                              : const Color(0xFF0284C7),
                          minimumSize: const Size.fromHeight(44),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),

              // Section 2: Simulator Mode Option
              ListTile(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                  side: BorderSide(
                    color: isSimulator
                        ? const Color(0xFF0284C7).withValues(alpha: 0.5)
                        : (isDark ? Colors.white12 : Colors.black12),
                  ),
                ),
                leading: const CircleAvatar(
                  backgroundColor: Color(0xFF0284C7),
                  child: Icon(Icons.science_outlined, color: Colors.white),
                ),
                title: const Text(
                  'Mode Simulator Elektrokimia',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13.5),
                ),
                subtitle: const Text(
                  'Simulasi respons redoks internal tanpa hardware ESP32.',
                  style: TextStyle(fontSize: 12),
                ),
                trailing: isSimulator
                    ? const Icon(Icons.check_circle, color: Color(0xFF10B981))
                    : OutlinedButton(
                        onPressed: () {
                          _service.setDeviceConnection(
                            HardwareConnectionState.simulator,
                          );
                          Navigator.pop(context);
                        },
                        child: const Text(
                          'Aktifkan',
                          style: TextStyle(fontSize: 12),
                        ),
                      ),
                onTap: () {
                  _service.setDeviceConnection(
                    HardwareConnectionState.simulator,
                  );
                  Navigator.pop(context);
                },
              ),

              if (_feedbackMessage != null) ...[
                const SizedBox(height: 10),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: (_isErrorFeedback
                            ? const Color(0xFFEF4444)
                            : const Color(0xFF10B981))
                        .withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    _feedbackMessage!,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: _isErrorFeedback
                          ? const Color(0xFFEF4444)
                          : const Color(0xFF10B981),
                    ),
                  ),
                ),
              ],

              const SizedBox(height: 12),

              // Section 3: 10 kOhm Dummy Cell Calibration Trigger
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () {
                        _service.runDummyCellCalibration();
                        setState(() {
                          _isErrorFeedback = false;
                          _feedbackMessage = isWifiConnected
                              ? 'Perintah CAL dikirim ke ESP32 via Wi-Fi...'
                              : 'Kalibrasi Dummy Cell 10 kΩ (Simulator) selesai.';
                        });
                      },
                      icon: Icon(
                        status.isDummyCellCalibrated
                            ? Icons.verified_rounded
                            : Icons.tune_rounded,
                        size: 18,
                        color: status.isDummyCellCalibrated
                            ? const Color(0xFF10B981)
                            : const Color(0xFF0284C7),
                      ),
                      label: Text(
                        status.isDummyCellCalibrated
                            ? 'Dummy Cell 10 kΩ Terkalibrasi'
                            : 'Uji Kalibrasi Dummy Cell (10 kΩ)',
                        style: const TextStyle(fontSize: 12.5),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}
