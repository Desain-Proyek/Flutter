import 'dart:async';
import 'dart:convert';
import 'dart:math';
import '../models/electrochemical_test.dart';
import '../models/device_status.dart';
import 'wifi_ws_transport.dart';

/// Status of an active potentiostat run
enum ScanExecutionState {
  idle,
  deposition, // Pre-concentration / stripping phase
  equilibration, // Quiet time
  scanning, // Potential sweep in progress
  completed,
  aborted,
}

/// Potentiostat hardware controller (ESP32 Wi-Fi SoftAP WebSocket `ws://192.168.4.1:81`)
/// and electrochemical simulation engine.
class PotentiostatService {
  static final PotentiostatService _instance = PotentiostatService._internal();
  factory PotentiostatService() => _instance;

  PotentiostatService._internal() {
    _initWifiListeners();
  }

  /// Default ESP32 SoftAP Wi-Fi Hotspot IP address & WebSocket port.
  static const String defaultEsp32Host = '192.168.4.1';
  static const int defaultEsp32Port = 81;
  static const String defaultApSsid = 'PortaStat-AP';

  /// ESP32 GPIO pin for water quality status LED (D17 / GPIO17: HIGH = clean, LOW = dirty).
  static const int waterQualityLedPin = 17;

  bool? _lastLedIsClean;
  bool? get lastLedIsClean => _lastLedIsClean;

  final WifiWsTransport _wifiTransport = WifiWsTransport();
  StreamSubscription<String>? _wifiLineSub;
  StreamSubscription<String>? _wifiErrorSub;

  DeviceStatus _deviceStatus = const DeviceStatus();
  DeviceStatus get deviceStatus => _deviceStatus;

  ScanExecutionState _executionState = ScanExecutionState.idle;
  ScanExecutionState get executionState => _executionState;

  final StreamController<DeviceStatus> _deviceStatusController =
      StreamController<DeviceStatus>.broadcast();
  Stream<DeviceStatus> get deviceStatusStream => _deviceStatusController.stream;

  final StreamController<VoltammogramPoint> _liveDataController =
      StreamController<VoltammogramPoint>.broadcast();
  Stream<VoltammogramPoint> get liveDataStream => _liveDataController.stream;

  final StreamController<ScanExecutionState> _stateController =
      StreamController<ScanExecutionState>.broadcast();
  Stream<ScanExecutionState> get stateStream => _stateController.stream;

  final StreamController<double> _progressController =
      StreamController<double>.broadcast();
  Stream<double> get progressStream => _progressController.stream;

  final StreamController<String> _hardwareMessageController =
      StreamController<String>.broadcast();
  Stream<String> get hardwareMessageStream => _hardwareMessageController.stream;

  /// Backwards-compatible alias for hardware notifications.
  Stream<String> get serialMessageStream => _hardwareMessageController.stream;

  Timer? _scanTimer;
  Timer? _pingTimer;
  Timer? _continuousCaptureTimer;
  Timer? _offlineBufferReconnectTimer;
  DateTime? _hardwareScanStartedAt;

  /// Remember last Wi-Fi host/port for automatic reconnect after ESP32 ADC2 offline scan.
  String _lastWifiHost = defaultEsp32Host;
  int _lastWifiPort = defaultEsp32Port;
  bool _awaitingOfflineAdc2Buffer = false;
  bool _isReconnectingForBuffer = false;

  /// Duration (in seconds) to capture continuous `DacVoltage<<Current` streams per test run.
  static const double continuousCaptureDurationSec = 4.0;

  final List<VoltammogramPoint> _currentScanPoints = [];
  List<VoltammogramPoint> get currentScanPoints =>
      List.unmodifiable(_currentScanPoints);

  ScanParameters _activeParams = ScanParameters.presetFor(TargetAnalyte.lead);
  ScanParameters get activeParams => _activeParams;

  /// True when an active Wi-Fi WebSocket connection to the ESP32 is open.
  bool get isWifiConnected =>
      _wifiTransport.isOpen &&
      _deviceStatus.connectionState == HardwareConnectionState.connected;

  /// Whether Wi-Fi WebSocket hardware transport is supported on this platform.
  bool get isWifiSupported => _wifiTransport.isSupported;

  // Simulator noise and baseline randomizer
  final Random _rng = Random(42);

  void _initWifiListeners() {
    _wifiLineSub = _wifiTransport.lineStream.listen(
      handleIncomingHardwareLine,
    );
    _wifiErrorSub = _wifiTransport.errorStream.listen((errMsg) {
      // During ESP32 Store-and-Forward ADC2 capture, Wi-Fi intentionally turns off
      // for ~4 seconds so GPIO27/GPIO14 (ADC2) can be sampled cleanly.
      if (_awaitingOfflineAdc2Buffer) {
        return;
      }

      _hardwareMessageController.add(errMsg);
      if (!_wifiTransport.isOpen &&
          _deviceStatus.connectionState == HardwareConnectionState.connected) {
        _deviceStatus = _deviceStatus.copyWith(
          connectionState: HardwareConnectionState.disconnected,
        );
        _deviceStatusController.add(_deviceStatus);
        if (_executionState == ScanExecutionState.scanning ||
            _executionState == ScanExecutionState.deposition ||
            _executionState == ScanExecutionState.equilibration) {
          _setExecutionState(ScanExecutionState.aborted);
        }
      }
    });
  }

  /// Connect to the ESP32 Wi-Fi WebSocket server (default `ws://192.168.4.1:81`).
  Future<bool> connectWifi({
    String host = defaultEsp32Host,
    int port = defaultEsp32Port,
  }) async {
    _scanTimer?.cancel();
    _pingTimer?.cancel();
    _continuousCaptureTimer?.cancel();

    final cleanHost = host.trim().isEmpty ? defaultEsp32Host : host.trim();
    _lastWifiHost = cleanHost;
    _lastWifiPort = port;

    _deviceStatus = _deviceStatus.copyWith(
      connectionState: HardwareConnectionState.connecting,
      serialPortOrMac: '$cleanHost:$port',
    );
    _deviceStatusController.add(_deviceStatus);

    final connected = await _wifiTransport.connect(cleanHost, port: port);
    if (!connected) {
      _deviceStatus = const DeviceStatus(
        connectionState: HardwareConnectionState.disconnected,
      );
      _deviceStatusController.add(_deviceStatus);
      return false;
    }

    _deviceStatus = DeviceStatus(
      connectionState: HardwareConnectionState.connected,
      deviceName: 'PortaStat ESP32 (Wi-Fi)',
      firmwareVersion: 'Menunggu telemetri...',
      serialPortOrMac: 'ws://$cleanHost:$port',
      isDummyCellCalibrated: _deviceStatus.isDummyCellCalibrated,
    );
    _deviceStatusController.add(_deviceStatus);

    // Send PING to request firmware & telemetry
    _wifiTransport.sendLine('PING');
    _pingTimer = Timer(const Duration(milliseconds: 1200), () {
      if (_wifiTransport.isOpen) {
        _wifiTransport.sendLine('PING');
      }
    });

    return true;
  }

  /// Disconnect from the active ESP32 Wi-Fi WebSocket.
  Future<void> disconnectWifi() async {
    _pingTimer?.cancel();
    _continuousCaptureTimer?.cancel();
    if (_wifiTransport.isOpen) {
      if (_executionState == ScanExecutionState.scanning ||
          _executionState == ScanExecutionState.deposition) {
        _wifiTransport.sendLine('STOP');
      }
      await _wifiTransport.disconnect();
    }
    _scanTimer?.cancel();
    _deviceStatus = const DeviceStatus(
      connectionState: HardwareConnectionState.disconnected,
    );
    _deviceStatusController.add(_deviceStatus);
  }

  /// Switch hardware connection state (e.g., to Simulator or Disconnected).
  void setDeviceConnection(HardwareConnectionState state) {
    if (state != HardwareConnectionState.connected && _wifiTransport.isOpen) {
      _wifiTransport.disconnect();
    }
    if (state == HardwareConnectionState.simulator) {
      _deviceStatus = const DeviceStatus(
        connectionState: HardwareConnectionState.simulator,
        deviceName: 'Simulator Internal',
        firmwareVersion: 'SimEngine v1.0',
        serialPortOrMac: 'Virtual',
      );
    } else {
      _deviceStatus = _deviceStatus.copyWith(connectionState: state);
    }
    _deviceStatusController.add(_deviceStatus);
  }

  /// Trigger 10 kOhm Dummy Cell calibration (`CAL` over Wi-Fi WebSocket or instant check in Simulator).
  void runDummyCellCalibration() {
    if (isWifiConnected) {
      _wifiTransport.sendLine('CAL');
      _hardwareMessageController.add(
        'Mengirim perintah kalibrasi Dummy Cell 10 kΩ (CAL) ke ESP32 via Wi-Fi...',
      );
    } else if (_deviceStatus.connectionState ==
        HardwareConnectionState.simulator) {
      _deviceStatus = _deviceStatus.copyWith(isDummyCellCalibrated: true);
      _deviceStatusController.add(_deviceStatus);
      _hardwareMessageController.add(
        'Kalibrasi Dummy Cell 10 kΩ (Simulator) terverifikasi: 10000.0 Ω (Linear).',
      );
    } else {
      _hardwareMessageController.add(
        'Hubungkan ke Wi-Fi Hotspot ESP32 (192.168.4.1) terlebih dahulu untuk kalibrasi hardware.',
      );
    }
  }

  /// Send water quality LED state to ESP32 (`D17` / `GPIO17`):
  /// `LED,1` when water is clean (LED ON), `LED,0` when water is dirty (LED OFF).
  void setWaterQualityLed({required bool isClean}) {
    _lastLedIsClean = isClean;
    if (isWifiConnected) {
      _wifiTransport.sendLine('LED,${isClean ? 1 : 0}');
    }
  }

  /// Format the outbound `START,...` command sent to the ESP32 over Wi-Fi WebSocket.
  static String formatStartCommand(ScanParameters params) {
    return 'START,'
        '${params.technique.shortName},'
        '${params.startPotentialV.toStringAsFixed(3)},'
        '${params.endPotentialV.toStringAsFixed(3)},'
        '${params.scanRateMvPerSec.toStringAsFixed(1)},'
        '${params.stepPotentialMv.toStringAsFixed(1)},'
        '${params.pulseAmplitudeMv.toStringAsFixed(1)},'
        '${params.frequencyHz.toStringAsFixed(1)},'
        '${params.quietTimeSec.toStringAsFixed(1)},'
        '${params.depositionTimeSec.toStringAsFixed(1)},'
        '${params.depositionPotentialV.toStringAsFixed(3)}';
  }

  /// Parse a single frame received from the ESP32 over Wi-Fi WebSocket.
  ///
  /// Supported frames:
  /// - `<DacVoltage><<Current>` (ESP32 DevKitC V4 DAC25/ADC33 56Ω shunt format)
  /// - `STATUS,<name>,<fw>,<bat%>,<tempC>,<wear%>,<cal0or1>`
  /// - `STATE,<IDLE|DEPOSITION|EQUILIBRATION|SCANNING|COMPLETED|ABORTED>,<progress0to1>`
  /// - `DATA,<potentialV>,<currentMicroA>,<timeSec>,<cycle>`
  /// - `CAL_OK,<ohm>` / `CAL_ERR,<reason>`
  /// - `ERR,<message>`
  /// - Fallback raw CSV: `<potentialV>,<currentMicroA>[,<timeSec>,<cycle>]`
  /// - Fallback JSON: `{"v": -0.45, "i": 5.2, "t": 1.2, "c": 1}`
  void handleIncomingHardwareLine(String rawLine) {
    final line = rawLine.trim();
    if (line.isEmpty) return;

    // 0. Support ESP32 DevKitC V4 continuous format: "<DacVoltage><<Current>"
    if (line.contains('<<')) {
      final parts = line.split('<<');
      if (parts.length == 2) {
        final v = double.tryParse(parts[0].trim());
        final rawCurrent = double.tryParse(parts[1].trim());
        if (v != null && rawCurrent != null) {
          if (_deviceStatus.firmwareVersion == 'Menunggu telemetri...' ||
              _deviceStatus.deviceName == '-') {
            _deviceStatus = _deviceStatus.copyWith(
              connectionState: HardwareConnectionState.connected,
              deviceName: 'ESP32 DevKitC V4 (Wi-Fi)',
              firmwareVersion: 'DAC25/ADC33 (56Ω Shunt)',
            );
            _deviceStatusController.add(_deviceStatus);
          }

          if (_executionState == ScanExecutionState.scanning ||
              _executionState == ScanExecutionState.deposition) {
            if (_executionState == ScanExecutionState.deposition) {
              _setExecutionState(ScanExecutionState.scanning);
            }
            final scaledCurrent =
                (rawCurrent.abs() > 0 && rawCurrent.abs() < 1.0)
                    ? rawCurrent * 1000.0
                    : rawCurrent;
            _emitContinuousHardwarePoint(
              potentialV: v,
              currentMicroA: scaledCurrent,
            );
          }
        }
      }
      return;
    }

    if (line.contains('ESP32 Analog Triangle Wave')) {
      _deviceStatus = _deviceStatus.copyWith(
        connectionState: HardwareConnectionState.connected,
        deviceName: 'ESP32 DevKitC V4 (Wi-Fi)',
        firmwareVersion: 'DAC25/ADC33 (Triangle 1Hz)',
      );
      _deviceStatusController.add(_deviceStatus);
      return;
    }

    // 1. JSON fallback support: {"v": -0.45, "i": 12.3, "t": 1.5}
    if (line.startsWith('{') && line.endsWith('}')) {
      try {
        final map = jsonDecode(line) as Map<String, dynamic>;
        final v = (map['v'] ?? map['potential'] ?? map['potential_v']) as num?;
        final i = (map['i'] ?? map['current'] ?? map['current_ua']) as num?;
        if (v != null && i != null) {
          final elapsed = (map['t'] ?? map['timestamp_s']) as num?;
          final cycle = (map['c'] ?? map['cycle']) as num?;
          _emitHardwarePoint(
            potentialV: v.toDouble(),
            currentMicroA: i.toDouble(),
            timestampSec: elapsed?.toDouble(),
            cycleIndex: cycle?.toInt() ?? 1,
          );
        }
      } catch (_) {}
      return;
    }

    final parts = line.split(',').map((s) => s.trim()).toList();
    if (parts.isEmpty) return;

    final header = parts[0].toUpperCase();

    switch (header) {
      case 'STATUS':
        final name = parts.length > 1 && parts[1].isNotEmpty
            ? parts[1]
            : _deviceStatus.deviceName;
        final fw = parts.length > 2 && parts[2].isNotEmpty
            ? parts[2]
            : _deviceStatus.firmwareVersion;
        final bat = parts.length > 3 ? int.tryParse(parts[3]) : null;
        final temp = parts.length > 4 ? double.tryParse(parts[4]) : null;
        final wear = parts.length > 5 ? double.tryParse(parts[5]) : null;
        final cal = parts.length > 6
            ? (parts[6] == '1' || parts[6].toLowerCase() == 'true')
            : _deviceStatus.isDummyCellCalibrated;

        _deviceStatus = _deviceStatus.copyWith(
          connectionState: HardwareConnectionState.connected,
          deviceName: name,
          firmwareVersion: fw,
          batteryPercent: bat ?? _deviceStatus.batteryPercent,
          boardTemperatureC: temp ?? _deviceStatus.boardTemperatureC,
          electrodeWearPercent: wear ?? _deviceStatus.electrodeWearPercent,
          isDummyCellCalibrated: cal,
        );
        _deviceStatusController.add(_deviceStatus);
        break;

      case 'STATE':
        if (parts.length > 1) {
          final phase = parts[1].toUpperCase();
          if (parts.length > 2) {
            final prog = double.tryParse(parts[2]);
            if (prog != null) {
              _progressController.add(prog.clamp(0.0, 1.0));
            }
          }
          switch (phase) {
            case 'IDLE':
              _setExecutionState(ScanExecutionState.idle);
              break;
            case 'DEPOSITION':
              _setExecutionState(ScanExecutionState.deposition);
              break;
            case 'EQUILIBRATION':
              _setExecutionState(ScanExecutionState.equilibration);
              break;
            case 'SCANNING':
              _setExecutionState(ScanExecutionState.scanning);
              break;
            case 'BUFFERING':
            case 'SCANNING_OFFLINE':
              // ESP32 is pausing Wi-Fi to read ADC2 pins (GPIO27/GPIO14) into RAM
              final durationSec = parts.length > 2
                  ? (double.tryParse(parts[2]) ?? 4.0)
                  : 4.0;
              _beginOfflineAdc2BufferWait(durationSec);
              break;
            case 'COMPLETED':
            case 'DONE':
              _awaitingOfflineAdc2Buffer = false;
              _offlineBufferReconnectTimer?.cancel();
              _completeScan();
              break;
            case 'ABORTED':
            case 'STOPPED':
              _awaitingOfflineAdc2Buffer = false;
              _offlineBufferReconnectTimer?.cancel();
              _setExecutionState(ScanExecutionState.aborted);
              break;
          }
        }
        break;

      case 'DATA':
        if (parts.length >= 3) {
          final v = double.tryParse(parts[1]);
          final i = double.tryParse(parts[2]);
          final t = parts.length > 3 ? double.tryParse(parts[3]) : null;
          final c = parts.length > 4 ? int.tryParse(parts[4]) : null;
          if (v != null && i != null) {
            _emitHardwarePoint(
              potentialV: v,
              currentMicroA: i,
              timestampSec: t,
              cycleIndex: c ?? 1,
            );
          }
        }
        break;

      case 'CAL_OK':
        final resistance = parts.length > 1 ? parts[1] : '10000';
        _deviceStatus = _deviceStatus.copyWith(isDummyCellCalibrated: true);
        _deviceStatusController.add(_deviceStatus);
        _hardwareMessageController.add(
          'Kalibrasi Dummy Cell 10 kΩ Berhasil (Terukur: $resistance Ω).',
        );
        break;

      case 'CAL_ERR':
        final reason =
            parts.length > 1 ? parts.sublist(1).join(', ') : 'Deviasi arus TIA';
        _deviceStatus = _deviceStatus.copyWith(isDummyCellCalibrated: false);
        _deviceStatusController.add(_deviceStatus);
        _hardwareMessageController.add('Kalibrasi Dummy Cell Gagal: $reason');
        break;

      case 'ERR':
      case 'ERROR':
        final msg = parts.length > 1
            ? parts.sublist(1).join(', ')
            : 'Kesalahan perangkat keras ESP32';
        _hardwareMessageController.add('Peringatan Hardware ESP32: $msg');
        break;

      default:
        if (parts.length >= 2) {
          final v = double.tryParse(parts[0]);
          final i = double.tryParse(parts[1]);
          final t = parts.length > 2 ? double.tryParse(parts[2]) : null;
          final c = parts.length > 3 ? int.tryParse(parts[3]) : null;
          if (v != null && i != null) {
            _emitHardwarePoint(
              potentialV: v,
              currentMicroA: i,
              timestampSec: t,
              cycleIndex: c ?? 1,
            );
          }
        }
        break;
    }
  }

  void _emitHardwarePoint({
    required double potentialV,
    required double currentMicroA,
    double? timestampSec,
    int cycleIndex = 1,
  }) {
    if (_executionState != ScanExecutionState.scanning) {
      _setExecutionState(ScanExecutionState.scanning);
    }

    _hardwareScanStartedAt ??= DateTime.now();
    final elapsedSec = timestampSec ??
        (DateTime.now().difference(_hardwareScanStartedAt!).inMilliseconds /
            1000.0);

    final point = VoltammogramPoint(
      potentialV: potentialV,
      currentMicroA: currentMicroA,
      timestampSec: elapsedSec,
      cycleIndex: cycleIndex,
    );

    _currentScanPoints.add(point);
    _liveDataController.add(point);

    final span =
        (_activeParams.endPotentialV - _activeParams.startPotentialV).abs();
    if (span > 0.001) {
      final sweepProgress =
          ((potentialV - _activeParams.startPotentialV).abs() / span)
              .clamp(0.0, 1.0);
      _progressController.add(0.25 + (sweepProgress * 0.75));
    }
  }

  void _emitContinuousHardwarePoint({
    required double potentialV,
    required double currentMicroA,
  }) {
    _hardwareScanStartedAt ??= DateTime.now();
    final elapsedSec =
        DateTime.now().difference(_hardwareScanStartedAt!).inMilliseconds /
            1000.0;

    final point = VoltammogramPoint(
      potentialV: potentialV,
      currentMicroA: currentMicroA,
      timestampSec: elapsedSec,
      cycleIndex: (elapsedSec.floor()) + 1,
    );

    _currentScanPoints.add(point);
    _liveDataController.add(point);

    final progress =
        (elapsedSec / continuousCaptureDurationSec).clamp(0.0, 1.0);
    _progressController.add(progress);

    if (elapsedSec >= continuousCaptureDurationSec) {
      _continuousCaptureTimer?.cancel();
      _completeScan();
    }
  }

  void startScan(
    ScanParameters params, {
    double simulatedContaminantConcentration = 0.045,
  }) {
    if (_executionState == ScanExecutionState.scanning ||
        _executionState == ScanExecutionState.deposition ||
        _executionState == ScanExecutionState.equilibration) {
      return;
    }

    _activeParams = params;
    _currentScanPoints.clear();
    _scanTimer?.cancel();
    _continuousCaptureTimer?.cancel();
    _hardwareScanStartedAt = DateTime.now();

    // PATH 1: Real Hardware over ESP32 Wi-Fi WebSocket
    if (isWifiConnected) {
      final cmd = formatStartCommand(params);
      final sent = _wifiTransport.sendLine(cmd);
      if (!sent) {
        _hardwareMessageController.add(
          'Gagal mengirim perintah START ke ESP32 melalui Wi-Fi.',
        );
        _setExecutionState(ScanExecutionState.aborted);
        return;
      }

      if (params.depositionTimeSec > 0 &&
          (params.technique == ElectrochemicalTechnique.differentialPulse ||
              params.technique == ElectrochemicalTechnique.squareWave)) {
        _setExecutionState(ScanExecutionState.deposition);
      } else {
        _setExecutionState(ScanExecutionState.scanning);
      }
      _progressController.add(0.0);
      return;
    }

    if (_deviceStatus.connectionState != HardwareConnectionState.simulator) {
      _hardwareMessageController.add(
        'Wi-Fi ESP32 belum terhubung. Sambungkan ke Hotspot $defaultApSsid ($defaultEsp32Host) atau gunakan Mode Simulator.',
      );
      return;
    }

    // PATH 2: Internal Electrochemical Physics Simulator
    if (params.depositionTimeSec > 0 &&
        (params.technique == ElectrochemicalTechnique.differentialPulse ||
            params.technique == ElectrochemicalTechnique.squareWave)) {
      _setExecutionState(ScanExecutionState.deposition);
      double depositionElapsed = 0;
      const stepMs = 100;

      _scanTimer = Timer.periodic(const Duration(milliseconds: stepMs), (timer) {
        depositionElapsed += stepMs / 1000.0;
        final progress =
            (depositionElapsed / params.depositionTimeSec).clamp(0.0, 1.0);
        _progressController.add(progress * 0.25);

        if (depositionElapsed >= params.depositionTimeSec) {
          timer.cancel();
          _startPotentialSweep(params, simulatedContaminantConcentration);
        }
      });
    } else {
      _startPotentialSweep(params, simulatedContaminantConcentration);
    }
  }

  void _startPotentialSweep(ScanParameters params, double concentration) {
    _setExecutionState(ScanExecutionState.scanning);

    final double eStart = params.startPotentialV;
    final double eEnd = params.endPotentialV;
    final double stepV = (params.stepPotentialMv / 1000.0).abs() *
        (eEnd > eStart ? 1.0 : -1.0);
    final double scanRateVPerSec =
        (params.scanRateMvPerSec <= 0 ? 50.0 : params.scanRateMvPerSec) /
            1000.0;

    final int intervalMs =
        ((stepV.abs() / scanRateVPerSec) * 1000).round().clamp(15, 100);

    double currentPotential = eStart;
    bool isForwardSweep = true;
    int cycle = 1;
    double elapsedTime = 0.0;

    _scanTimer = Timer.periodic(Duration(milliseconds: intervalMs), (timer) {
      elapsedTime += intervalMs / 1000.0;

      final currentMicroA = _calculateSimulatedCurrent(
        technique: params.technique,
        analyte: params.analyte,
        potential: currentPotential,
        time: elapsedTime,
        concentration: concentration,
        isForward: isForwardSweep,
      );

      final point = VoltammogramPoint(
        potentialV: currentPotential,
        currentMicroA: currentMicroA,
        timestampSec: elapsedTime,
        cycleIndex: cycle,
      );

      _currentScanPoints.add(point);
      _liveDataController.add(point);

      if (params.technique == ElectrochemicalTechnique.cyclicVoltammetry) {
        if (isForwardSweep) {
          currentPotential += stepV;
          if ((stepV > 0 && currentPotential >= eEnd) ||
              (stepV < 0 && currentPotential <= eEnd)) {
            isForwardSweep = false;
          }
        } else {
          currentPotential -= stepV;
          if ((stepV > 0 && currentPotential <= eStart) ||
              (stepV < 0 && currentPotential >= eStart)) {
            timer.cancel();
            _completeScan();
            return;
          }
        }
      } else if (params.technique ==
          ElectrochemicalTechnique.chronoamperometry) {
        if (elapsedTime >= 15.0) {
          timer.cancel();
          _completeScan();
          return;
        }
      } else {
        currentPotential += stepV;
        if ((stepV > 0 && currentPotential >= eEnd) ||
            (stepV < 0 && currentPotential <= eEnd)) {
          timer.cancel();
          _completeScan();
          return;
        }
      }

      final double sweepProgress =
          ((currentPotential - eStart) / (eEnd - eStart)).abs().clamp(0.0, 1.0);
      _progressController.add(0.25 + (sweepProgress * 0.75));
    });
  }

  /// Accurate electrochemical physics simulator (Gaussian peak + capacitive baseline + Cottrell decay)
  double _calculateSimulatedCurrent({
    required ElectrochemicalTechnique technique,
    required TargetAnalyte analyte,
    required double potential,
    required double time,
    required double concentration,
    required bool isForward,
  }) {
    final double baseline =
        0.5 + (0.2 * potential) + ((_rng.nextDouble() - 0.5) * 0.05);

    switch (technique) {
      case ElectrochemicalTechnique.differentialPulse:
      case ElectrochemicalTechnique.squareWave:
        final double peakPotential = analyte.typicalRedoxPeakV;
        final double peakWidth =
            (technique == ElectrochemicalTechnique.squareWave) ? 0.06 : 0.08;
        final double peakHeight = (concentration * 120.0).clamp(0.1, 150.0);
        final double deltaE = potential - peakPotential;
        final double gaussian =
            peakHeight * exp(-(deltaE * deltaE) / (2 * peakWidth * peakWidth));
        final double secondaryPeak =
            1.2 * exp(-pow(potential - 0.25, 2) / 0.02);

        return baseline + gaussian + secondaryPeak;

      case ElectrochemicalTechnique.cyclicVoltammetry:
        final double eAnodic = analyte.typicalRedoxPeakV + 0.03;
        final double eCathodic = analyte.typicalRedoxPeakV - 0.03;
        final double ip = (concentration * 60.0).clamp(2.0, 80.0);

        double redoxCurrent = 0.0;
        if (isForward) {
          if (potential < eAnodic) {
            redoxCurrent = ip / (1.0 + exp(-(potential - eAnodic) / 0.035));
          } else {
            redoxCurrent = ip / sqrt(1.0 + ((potential - eAnodic) / 0.04));
          }
        } else {
          if (potential > eCathodic) {
            redoxCurrent = -ip / (1.0 + exp((potential - eCathodic) / 0.035));
          } else {
            redoxCurrent = -ip / sqrt(1.0 + ((eCathodic - potential) / 0.04));
          }
        }
        return baseline + redoxCurrent;

      case ElectrochemicalTechnique.chronoamperometry:
        final double cottrell = (concentration * 40.0) / sqrt(max(0.2, time));
        return cottrell +
            (0.3 * exp(-time / 2.0)) +
            ((_rng.nextDouble() - 0.5) * 0.03);
    }
  }

  /// Wait while ESP32 turns off Wi-Fi to sample ADC2 (GPIO27/GPIO14) into RAM,
  /// then automatically reconnect and send `FETCH` to download all buffered points.
  void _beginOfflineAdc2BufferWait(double durationSec) {
    _awaitingOfflineAdc2Buffer = true;
    _isReconnectingForBuffer = false;
    _offlineBufferReconnectTimer?.cancel();
    _setExecutionState(ScanExecutionState.scanning);

    _hardwareMessageController.add(
      'ESP32 sedang mengukur ADC2 (${durationSec.toStringAsFixed(0)} detik). Wi-Fi akan tersambung ulang otomatis...',
    );

    final started = DateTime.now();
    final waitBeforeReconnectMs = ((durationSec * 1000).round() - 300).clamp(1500, 15000);
    const maxTotalWaitMs = 22000;

    _offlineBufferReconnectTimer = Timer.periodic(
      const Duration(milliseconds: 500),
      (timer) async {
        if (!_awaitingOfflineAdc2Buffer) {
          timer.cancel();
          return;
        }

        final elapsedMs = DateTime.now().difference(started).inMilliseconds;
        // Animate progress up to 85% during ESP32 ADC2 capture
        final captureProg = (elapsedMs / (durationSec * 1000.0)).clamp(0.0, 1.0);
        _progressController.add(captureProg * 0.85);

        if (elapsedMs > maxTotalWaitMs) {
          timer.cancel();
          _awaitingOfflineAdc2Buffer = false;
          _isReconnectingForBuffer = false;
          _hardwareMessageController.add(
            'Gagal menyambung kembali ke Wi-Fi ESP32 setelah pengukuran. Pastikan masih terhubung ke $defaultApSsid.',
          );
          _setExecutionState(ScanExecutionState.aborted);
          return;
        }

        if (elapsedMs >= waitBeforeReconnectMs && !_isReconnectingForBuffer) {
          _isReconnectingForBuffer = true;
          final reconnected = await _wifiTransport.connect(
            _lastWifiHost,
            port: _lastWifiPort,
            timeout: const Duration(seconds: 2),
          );
          _isReconnectingForBuffer = false;

          if (reconnected) {
            timer.cancel();
            _deviceStatus = _deviceStatus.copyWith(
              connectionState: HardwareConnectionState.connected,
              serialPortOrMac: 'ws://$_lastWifiHost:$_lastWifiPort',
            );
            _deviceStatusController.add(_deviceStatus);
            _wifiTransport.sendLine('FETCH');
          }
        }
      },
    );
  }

  void stopScan() {
    _scanTimer?.cancel();
    _continuousCaptureTimer?.cancel();
    _offlineBufferReconnectTimer?.cancel();
    _awaitingOfflineAdc2Buffer = false;
    if (isWifiConnected) {
      _wifiTransport.sendLine('STOP');
    }
    _setExecutionState(ScanExecutionState.aborted);
  }

  void _completeScan() {
    _continuousCaptureTimer?.cancel();
    _offlineBufferReconnectTimer?.cancel();
    _awaitingOfflineAdc2Buffer = false;
    _progressController.add(1.0);
    _setExecutionState(ScanExecutionState.completed);
  }

  void _setExecutionState(ScanExecutionState state) {
    _executionState = state;
    _stateController.add(_executionState);
  }

  void dispose() {
    _scanTimer?.cancel();
    _pingTimer?.cancel();
    _continuousCaptureTimer?.cancel();
    _offlineBufferReconnectTimer?.cancel();
    _wifiLineSub?.cancel();
    _wifiErrorSub?.cancel();
    _wifiTransport.dispose();
    _deviceStatusController.close();
    _liveDataController.close();
    _stateController.close();
    _progressController.close();
    _hardwareMessageController.close();
  }
}
