import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import '../models/electrochemical_test.dart';
import '../models/water_sample.dart';
import '../models/device_status.dart';
import '../services/potentiostat_service.dart';
import '../services/water_analyzer_service.dart';
import '../services/storage_service.dart';
import '../services/auth_service.dart';
import '../services/location_service.dart';
import '../services/map_cache_service.dart';
import '../widgets/high_contrast_scope.dart';
import '../widgets/live_voltammogram_chart.dart';
import '../widgets/connection_badge.dart';
import '../widgets/offline_indicator_badge.dart';
import 'analysis_report_screen.dart';

class LiveMeasurementScreen extends StatefulWidget {
  final ScanParameters? initialParameters;
  final bool autoStart;

  const LiveMeasurementScreen({
    super.key,
    this.initialParameters,
    this.autoStart = false,
  });

  @override
  State<LiveMeasurementScreen> createState() => _LiveMeasurementScreenState();
}

class _LiveMeasurementScreenState extends State<LiveMeasurementScreen> {
  final PotentiostatService _potentiostatService = PotentiostatService();
  final WaterAnalyzerService _analyzerService = WaterAnalyzerService();
  final StorageService _storageService = StorageService();
  final AuthService _authService = AuthService();
  final LocationService _locationService = LocationService();
  final MapController _miniMapController = MapController();

  late ScanParameters _parameters;
  final TextEditingController _locationController = TextEditingController(text: 'Posko Pengungsian 01');
  WaterSourceType _selectedSource = WaterSourceType.well;

  double? _lat;
  double? _lng;
  bool _isLoadingLocation = false;

  bool _showBaseline = true;
  final double _simulatedContaminantLevel = 0.042; // default simulated concentration in mg/L

  StreamSubscription? _stateSub;
  StreamSubscription? _liveDataSub;
  StreamSubscription? _serialMsgSub;
  final List<VoltammogramPoint> _livePoints = [];
  List<DetectedPeak> _detectedPeaks = [];

  ScanExecutionState _currentState = ScanExecutionState.idle;
  double _scanProgress = 0.0;
  bool? _lastLedIsClean;

  @override
  void initState() {
    super.initState();
    _parameters = widget.initialParameters ?? ScanParameters.presetFor(TargetAnalyte.custom);

    _currentState = _potentiostatService.executionState;
    _livePoints.addAll(_potentiostatService.currentScanPoints);

    _stateSub = _potentiostatService.stateStream.listen((state) {
      if (mounted) {
        setState(() {
          _currentState = state;
          if (state == ScanExecutionState.completed) {
            _analyzeFinishedScan();
          }
        });
      }
    });

    _liveDataSub = _potentiostatService.liveDataStream.listen((point) {
      if (mounted) {
        setState(() {
          _livePoints.add(point);
          // Live peak detection updates periodically
          if (_livePoints.length % 8 == 0) {
            _detectedPeaks = _analyzerService.detectPeaks(
              points: _livePoints,
              params: _parameters,
            );
          }
        });
      }
    });

    _potentiostatService.progressStream.listen((progress) {
      if (mounted) {
        setState(() => _scanProgress = progress);
      }
    });

    _serialMsgSub = _potentiostatService.serialMessageStream.listen((msg) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(msg)),
        );
      }
    });

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (widget.autoStart) {
        _handleStartScan();
      }
      _fetchCurrentLocation(showFeedback: false);
    });
  }

  @override
  void dispose() {
    _stateSub?.cancel();
    _liveDataSub?.cancel();
    _serialMsgSub?.cancel();
    _locationController.dispose();
    super.dispose();
  }

  Future<void> _fetchCurrentLocation({bool showFeedback = true}) async {
    setState(() => _isLoadingLocation = true);
    final pos = await _locationService.getCurrentPosition();
    if (mounted) {
      setState(() {
        _isLoadingLocation = false;
        if (pos != null && (pos.latitude != 0.0 || pos.longitude != 0.0)) {
          _lat = pos.latitude;
          _lng = pos.longitude;
        }
      });

      if (_lat != null && _lng != null) {
        _miniMapController.move(LatLng(_lat!, _lng!), 15.0);
        if (showFeedback) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Lokasi terdeteksi: ${_lat!.toStringAsFixed(5)}, ${_lng!.toStringAsFixed(5)}'),
              duration: const Duration(seconds: 3),
            ),
          );
        }
      } else if (showFeedback) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Lokasi tidak tersedia'),
            backgroundColor: Color(0xFFD97706),
          ),
        );
      }
    }
  }

  void _handleStartScan() {
    setState(() {
      _livePoints.clear();
      _detectedPeaks.clear();
      _scanProgress = 0.0;
      _lastLedIsClean = null;
    });

    _potentiostatService.startScan(
      _parameters,
      simulatedContaminantConcentration: _simulatedContaminantLevel,
    );
  }

  void _handleStopScan() {
    _potentiostatService.stopScan();
  }

  Future<void> _analyzeFinishedScan() async {
    // Jika belum ada koordinat, coba ambil lokasi otomatis saat scan selesai
    if (_lat == null || _lng == null) {
      final pos = await _locationService.getCurrentPosition();
      if (pos != null && (pos.latitude != 0.0 || pos.longitude != 0.0)) {
        if (mounted) {
          setState(() {
            _lat = pos.latitude;
            _lng = pos.longitude;
          });
        }
      }
    }

    if ((_lat == null || _lng == null) && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Lokasi tidak tersedia'),
          backgroundColor: Color(0xFFD97706),
        ),
      );
    }

    _detectedPeaks = _analyzerService.detectPeaks(
      points: _livePoints,
      params: _parameters,
    );

    final sample = _analyzerService.buildSampleResult(
      locationName: _locationController.text.trim().isEmpty
          ? 'Titik Lapangan #${DateTime.now().millisecond}'
          : _locationController.text.trim(),
      sourceType: _selectedSource,
      params: _parameters,
      points: List.of(_livePoints),
      latitude: _lat,
      longitude: _lng,
      operatorName: _authService.operatorDisplayName,
      operatorId: _authService.operatorId,
      operatorEmail: _authService.operatorEmail,
    );

    final isClean = sample.safetyStatus == WaterSafetyStatus.safe;
    _potentiostatService.setWaterQualityLed(isClean: isClean);
    if (mounted) {
      setState(() => _lastLedIsClean = isClean);
    }

    await _storageService.saveSample(sample);

    final isPending = !_storageService.isInternetConnected || _storageService.isFromCache;
    final message = isPending
        ? 'Pengujian selesai. Tersimpan di perangkat.'
        : 'Pengujian Elektrokimia Selesai!';

    // Show completion snackbar with action
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        action: SnackBarAction(
          label: 'Buka Laporan',
          onPressed: () {
            Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => AnalysisReportScreen(sample: sample)),
            );
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final isScanning = _currentState == ScanExecutionState.scanning ||
        _currentState == ScanExecutionState.deposition;

    return Scaffold(
      appBar: AppBar(
        title: const Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Uji Elektrokimia PortaStat',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            ),
            Text(
              'Deteksi Otomatis Kualitas Air',
              style: TextStyle(fontSize: 11, color: Colors.grey),
            ),
          ],
        ),
        actions: [
          const OfflineIndicatorBadge(compact: true),
          const SizedBox(width: 8),
          StreamBuilder<DeviceStatus>(
            stream: _potentiostatService.deviceStatusStream,
            initialData: _potentiostatService.deviceStatus,
            builder: (context, snapshot) {
              return Padding(
                padding: const EdgeInsets.only(right: 12.0),
                child: ConnectionBadge(status: snapshot.data ?? const DeviceStatus()),
              );
            },
          ),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const OfflineStatusBar(),
            // Sample Info bar (Location & Source)
            _buildSampleMetadataCard(isDark, isScanning),
            const SizedBox(height: 12),

            // Live Voltammogram Chart Screen
            _buildChartSection(isDark, isScanning),
            const SizedBox(height: 12),

            // Live Scan Progress & State Indicator
            if (isScanning || _currentState == ScanExecutionState.completed)
              _buildProgressCard(isDark),
            if (isScanning || _currentState == ScanExecutionState.completed)
              const SizedBox(height: 12),

            // Hardware LED D17 Status Indicator (ON = Clean, OFF = Dirty)
            if (_currentState == ScanExecutionState.completed && _lastLedIsClean != null) ...[
              _buildLedStatusCard(_lastLedIsClean!, isDark),
              const SizedBox(height: 12),
            ],

            // Live Peak Results Summary
            if (_detectedPeaks.isNotEmpty)
              _buildLivePeaksCard(isDark),
            if (_detectedPeaks.isNotEmpty)
              const SizedBox(height: 12),

            const SizedBox(height: 8),

            // Action Buttons Bar
            _buildActionControlButtons(isScanning),
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }

  Widget _buildSampleMetadataCard(bool isDark, bool isScanning) {
    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: isDark ? Colors.white12 : Colors.black12),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12.0),
        child: Column(
          children: [
            Row(
              children: [
                const Icon(Icons.location_on_outlined, size: 20, color: Color(0xFF0284C7)),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: _locationController,
                    enabled: !isScanning,
                    decoration: const InputDecoration(
                      isDense: true,
                      border: InputBorder.none,
                      hintText: 'Nama Lokasi / Titik Sampel Air...',
                      hintStyle: TextStyle(fontSize: 13),
                    ),
                    style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
                  ),
                ),
                IconButton(
                  icon: _isLoadingLocation
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.my_location_rounded, color: Color(0xFF0284C7)),
                  tooltip: 'Gunakan lokasi saya (GPS)',
                  onPressed: isScanning ? null : () => _fetchCurrentLocation(),
                ),
              ],
            ),
            // Indikator Koordinat & Info Koreksi
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
              child: Row(
                children: [
                  Icon(
                    Icons.gps_fixed_rounded,
                    size: 13,
                    color: _lat != null ? const Color(0xFF0284C7) : Colors.grey,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      _lat != null && _lng != null
                          ? 'Koordinat: ${_lat!.toStringAsFixed(5)}, ${_lng!.toStringAsFixed(5)}'
                          : 'Lokasi belum disetel (Tekan GPS atau ketuk peta)',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: _lat != null ? const Color(0xFF0284C7) : Colors.grey,
                        fontWeight: _lat != null ? FontWeight.w600 : FontWeight.normal,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (_lat != null)
                    InkWell(
                      onTap: isScanning
                          ? null
                          : () {
                              setState(() {
                                _lat = null;
                                _lng = null;
                              });
                            },
                      child: const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                        child: Text('Reset', style: TextStyle(fontSize: 11, color: Colors.red)),
                      ),
                    ),
                ],
              ),
            ),
            // Peta Mini untuk Koreksi Manual Titik Sampel
            Container(
              height: 130,
              width: double.infinity,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: isDark ? Colors.white12 : Colors.black12,
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: Stack(
                children: [
                  FlutterMap(
                    mapController: _miniMapController,
                    options: MapOptions(
                      initialCenter: _lat != null && _lng != null
                          ? LatLng(_lat!, _lng!)
                          : const LatLng(-6.9175, 107.6191),
                      initialZoom: _lat != null ? 15.0 : 11.0,
                      onTap: isScanning
                          ? null
                          : (tapPosition, point) {
                              setState(() {
                                _lat = point.latitude;
                                _lng = point.longitude;
                              });
                              _miniMapController.move(point, _miniMapController.camera.zoom);
                            },
                    ),
                    children: [
                      TileLayer(
                        urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                        userAgentPackageName: 'com.example.despro',
                        tileProvider: MapCacheService().tileProvider,
                      ),
                      if (_lat != null && _lng != null)
                        MarkerLayer(
                          markers: [
                            Marker(
                              point: LatLng(_lat!, _lng!),
                              width: 32,
                              height: 32,
                              child: const Icon(
                                Icons.location_pin,
                                color: Color(0xFFEF4444),
                                size: 32,
                              ),
                            ),
                          ],
                        ),
                    ],
                  ),
                  Positioned(
                    bottom: 6,
                    left: 6,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.65),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: const Text(
                        '💡 Ketuk peta untuk koreksi manual pin',
                        style: TextStyle(color: Colors.white, fontSize: 10),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 16),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text('Tipe Sumber Air:', style: TextStyle(fontSize: 12, color: Colors.grey)),
                DropdownButton<WaterSourceType>(
                  value: _selectedSource,
                  isDense: true,
                  underline: const SizedBox(),
                  onChanged: isScanning
                      ? null
                      : (val) {
                          if (val != null) setState(() => _selectedSource = val);
                        },
                  items: WaterSourceType.values.map((src) {
                    return DropdownMenuItem(
                      value: src,
                      child: Text(src.label, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                    );
                  }).toList(),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildChartSection(bool isDark, bool isScanning) {
    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: isDark ? Colors.white12 : Colors.black12),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12.0),
        child: Column(
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Row(
                  children: [
                    Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: isScanning ? const Color(0xFF10B981) : Colors.grey,
                      ),
                    ),
                    const SizedBox(width: 8),
                    const Text(
                      'Voltammogram I-V Real-Time',
                      style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                    ),
                  ],
                ),
                Row(
                  children: [
                    Text(
                      'Baseline',
                      style: TextStyle(fontSize: 11, color: isDark ? Colors.white60 : Colors.black54),
                    ),
                    Switch(
                      value: _showBaseline,
                      onChanged: (v) => setState(() => _showBaseline = v),
                      activeThumbColor: const Color(0xFF0284C7),
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 8),
            // Custom Canvas Chart
            SizedBox(
              height: 260,
              width: double.infinity,
              child: LiveVoltammogramChart(
                points: _livePoints,
                detectedPeaks: _detectedPeaks,
                technique: _parameters.technique,
                showBaseline: _showBaseline,
                isScanning: isScanning,
                isHighContrast: HighContrastScope.of(context),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              '💡 Tips: Sentuh dan geser jari pada grafik untuk inspeksi nilai potensial (V) & arus (μA).',
              style: TextStyle(fontSize: 10.5, color: isDark ? Colors.white54 : Colors.black45),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildProgressCard(bool isDark) {
    String stateLabel = 'Menyiapkan...';
    Color stateColor = const Color(0xFF0284C7);

    switch (_currentState) {
      case ScanExecutionState.deposition:
        stateLabel = 'Tahap Deposisi / Stripping (${_parameters.depositionTimeSec.toStringAsFixed(0)}s)...';
        stateColor = const Color(0xFFD97706);
        break;
      case ScanExecutionState.scanning:
        stateLabel = 'Menyapu Potensial (${_parameters.startPotentialV}V ➔ ${_parameters.endPotentialV}V)...';
        stateColor = const Color(0xFF10B981);
        break;
      case ScanExecutionState.completed:
        stateLabel = 'Pengujian Selesai - Analisis Puncak Siap';
        stateColor = const Color(0xFF059669);
        break;
      case ScanExecutionState.aborted:
        stateLabel = 'Pengujian Dibatalkan';
        stateColor = const Color(0xFFEF4444);
        break;
      default:
        break;
    }

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: stateColor.withValues(alpha: isDark ? 0.15 : 0.08),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: stateColor.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                stateLabel,
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5, color: stateColor),
              ),
              Text(
                '${(_scanProgress * 100).toStringAsFixed(0)}%',
                style: TextStyle(fontWeight: FontWeight.w800, fontSize: 12.5, color: stateColor),
              ),
            ],
          ),
          const SizedBox(height: 6),
          LinearProgressIndicator(
            value: _scanProgress,
            backgroundColor: stateColor.withValues(alpha: 0.2),
            valueColor: AlwaysStoppedAnimation<Color>(stateColor),
            borderRadius: BorderRadius.circular(4),
          ),
        ],
      ),
    );
  }

  Widget _buildLedStatusCard(bool isClean, bool isDark) {
    final color = isClean ? const Color(0xFF10B981) : const Color(0xFFEF4444);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: color.withValues(alpha: isDark ? 0.16 : 0.08),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Row(
        children: [
          Icon(
            isClean ? Icons.lightbulb_rounded : Icons.lightbulb_outline_rounded,
            color: color,
            size: 22,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  isClean ? 'LED D17: NYALA — Air Bersih' : 'LED D17: MATI — Air Kotor / Tercemar',
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 13,
                    color: color,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  isClean
                      ? 'Pin GPIO17 (D17) HIGH: sampel memenuhi batas aman.'
                      : 'Pin GPIO17 (D17) LOW: terdeteksi kontaminan / perlu penanganan.',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: isDark ? Colors.white70 : Colors.black54,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLivePeaksCard(bool isDark) {
    return Card(
      elevation: 0,
      color: const Color(0xFFE11D48).withValues(alpha: isDark ? 0.12 : 0.06),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: const Color(0xFFE11D48).withValues(alpha: 0.3)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.analytics_rounded, color: Color(0xFFE11D48), size: 18),
                SizedBox(width: 8),
                Text(
                  'Deteksi Puncak Redoks Elektrokimia:',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFFE11D48)),
                ),
              ],
            ),
            const SizedBox(height: 8),
            ..._detectedPeaks.map((peak) {
              final analyte = peak.matchedAnalyte ?? _parameters.analyte;
              final isExceeded = peak.estimatedConcentrationMgL > analyte.whoThreshold;

              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 4.0),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${analyte.title} (Ep: ${peak.potentialV.toStringAsFixed(2)} V)',
                          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5),
                        ),
                        Text(
                          'Tinggi Arus Net: ${peak.netHeightMicroA.toStringAsFixed(2)} μA',
                          style: const TextStyle(fontSize: 11, color: Colors.grey),
                        ),
                      ],
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(
                        color: isExceeded ? const Color(0xFFEF4444) : const Color(0xFF10B981),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        '${peak.estimatedConcentrationMgL.toStringAsFixed(4)} mg/L',
                        style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 12),
                      ),
                    ),
                  ],
                ),
              );
            }),
          ],
        ),
      ),
    );
  }

  Widget _buildActionControlButtons(bool isScanning) {
    if (isScanning) {
      return FilledButton.icon(
        onPressed: _handleStopScan,
        icon: const Icon(Icons.stop_circle_outlined, size: 22),
        label: const Text('Hentikan Pengujian', style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
        style: FilledButton.styleFrom(
          backgroundColor: const Color(0xFFEF4444),
          minimumSize: const Size.fromHeight(50),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        ),
      );
    }

    if (_currentState == ScanExecutionState.completed && _livePoints.isNotEmpty) {
      return Row(
        children: [
          Expanded(
            child: OutlinedButton.icon(
              onPressed: _handleStartScan,
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('Uji Ulang'),
              style: OutlinedButton.styleFrom(
                minimumSize: const Size.fromHeight(48),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            flex: 2,
            child: FilledButton.icon(
              onPressed: () {
                final latestSample = _storageService.allSamples.first;
                Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => AnalysisReportScreen(sample: latestSample)),
                );
              },
              icon: const Icon(Icons.assignment_turned_in_rounded),
              label: const Text('Lihat Laporan & Mitigasi'),
              style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFF0284C7),
                minimumSize: const Size.fromHeight(48),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
            ),
          ),
        ],
      );
    }

    return FilledButton.icon(
      onPressed: _handleStartScan,
      icon: const Icon(Icons.play_arrow_rounded, size: 24),
      label: Text(
        _parameters.analyte == TargetAnalyte.custom
            ? 'Mulai Uji Elektrokimia'
            : 'Mulai Uji Elektrokimia (${_parameters.analyte.symbol})',
        style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
      ),
      style: FilledButton.styleFrom(
        backgroundColor: const Color(0xFF0284C7),
        minimumSize: const Size.fromHeight(52),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
    );
  }
}
