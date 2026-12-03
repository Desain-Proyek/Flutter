import 'dart:math';
import '../models/device_status.dart';
import '../models/electrochemical_test.dart';
import '../models/water_sample.dart';
import 'potentiostat_service.dart';

/// Service that processes electrochemical data and assesses water safety
class WaterAnalyzerService {
  static final WaterAnalyzerService _instance = WaterAnalyzerService._internal();
  factory WaterAnalyzerService() => _instance;
  WaterAnalyzerService._internal();

  /// Light moving-average smoothing to suppress ADC quantization/electrical noise.
  List<double> _smoothCurrents(List<VoltammogramPoint> points, {int radius = 2}) {
    final n = points.length;
    if (n < 15) {
      return points.map((p) => p.currentMicroA).toList();
    }
    return List<double>.generate(n, (i) {
      final start = max(0, i - radius);
      final end = min(n - 1, i + radius);
      double sum = 0.0;
      for (int j = start; j <= end; j++) {
        sum += points[j].currentMicroA;
      }
      return sum / (end - start + 1);
    });
  }

  /// Estimate adaptive noise floor from median step-to-step variation and signal span.
  double _adaptivePeakThreshold(List<double> currents) {
    if (currents.length < 15) return 0.15;

    final minVal = currents.reduce(min);
    final maxVal = currents.reduce(max);
    final span = (maxVal - minVal).abs();

    final diffs = <double>[];
    for (int i = 1; i < currents.length; i++) {
      diffs.add((currents[i] - currents[i - 1]).abs());
    }
    diffs.sort();
    final medianDiff = diffs[diffs.length ~/ 2];

    return max(0.15, max(medianDiff * 2.5, span * 0.18));
  }

  /// Analyze raw voltammogram data to find redox peaks and convert to concentration
  List<DetectedPeak> detectPeaks({
    required List<VoltammogramPoint> points,
    required ScanParameters params,
  }) {
    if (points.length < 5) return [];

    final currents = _smoothCurrents(points);
    final minProminence = _adaptivePeakThreshold(currents);
    final List<DetectedPeak> detected = [];

    // Find local maxima with adaptive minimum peak prominence
    for (int i = 2; i < currents.length - 2; i++) {
      final pPrev2 = currents[i - 2];
      final pPrev1 = currents[i - 1];
      final pCurr = currents[i];
      final pNext1 = currents[i + 1];
      final pNext2 = currents[i + 2];

      // Local maximum condition
      if (pCurr > pPrev1 && pCurr > pPrev2 && pCurr > pNext1 && pCurr > pNext2) {
        // Calculate estimated linear baseline
        final double baseline = (pPrev2 + pNext2) / 2.0;
        final double netHeight = pCurr - baseline;

        if (netHeight > minProminence) {
          final potential = points[i].potentialV;

          // Match with target analyte or identify based on peak potential
          TargetAnalyte? matched = params.analyte;
          if (params.analyte == TargetAnalyte.custom) {
            matched = _matchAnalyteFromPotential(potential);
          }

          // Sensitivity calibration factor (μA / (mg/L))
          // Off-the-shelf carbon/gold SPE typically gives ~60-120 μA per mg/L
          const double sensitivitySlope = 110.0;
          final double estimatedConc = (netHeight / sensitivitySlope).clamp(0.0001, 100.0);

          detected.add(DetectedPeak(
            potentialV: potential,
            peakCurrentMicroA: pCurr,
            baselineMicroA: baseline,
            netHeightMicroA: netHeight,
            matchedAnalyte: matched,
            estimatedConcentrationMgL: estimatedConc,
          ));
        }
      }
    }

    if (detected.length <= 1) return detected;

    // Sort strongest peak first and keep only the single primary peak
    // so noisy multi-cycle hardware sweeps don't flood the UI.
    detected.sort((a, b) => b.netHeightMicroA.compareTo(a.netHeightMicroA));
    return [detected.first];
  }

  /// Match peak potential in auto/raw mode to Copper (Tembaga) only.
  TargetAnalyte? _matchAnalyteFromPotential(double potential) {
    final diff = (potential - TargetAnalyte.copper.typicalRedoxPeakV).abs();
    if (diff < 0.25) {
      return TargetAnalyte.copper;
    }
    return null;
  }

  /// Calculate Water Quality Index (WQI) score from 0 to 100
  /// 100 = Pristine / Safe
  /// < 70 = Moderate Alert
  /// < 50 = Contaminated / Hazard
  double calculateWQI(List<ContaminantReading> readings) {
    if (readings.isEmpty) return 92.0;

    double score = 100.0;
    for (final r in readings) {
      final double ratio = r.measuredValue / (r.thresholdLimit > 0 ? r.thresholdLimit : 0.01);
      if (ratio > 1.0) {
        // Exceeded standard limit
        final penalty = min(50.0, 30.0 + (ratio - 1.0) * 20.0);
        score -= penalty;
      } else {
        // Within safe limit, minor reduction for proximity to limit
        score -= ratio * 5.0;
      }
    }

    return score.clamp(10.0, 100.0);
  }

  /// Classify overall safety status
  WaterSafetyStatus evaluateSafety(List<ContaminantReading> readings, double wqi) {
    final bool hasToxicExceedance = readings.any((r) => r.isExceeded);

    if (hasToxicExceedance || wqi < 50.0) {
      return WaterSafetyStatus.danger;
    } else if (wqi < 75.0) {
      return WaterSafetyStatus.moderate;
    } else {
      return WaterSafetyStatus.safe;
    }
  }

  /// Generate a complete WaterSample record from a finished test run
  WaterSample buildSampleResult({
    required String locationName,
    required WaterSourceType sourceType,
    required ScanParameters params,
    required List<VoltammogramPoint> points,
    double? latitude,
    double? longitude,
    String? fieldNotes,
    String operatorName = 'Relawan Posko',
    String? operatorId,
    String? operatorEmail,
  }) {
    final peaks = detectPeaks(points: points, params: params);

    // Build contaminant reading (in raw/custom mode, report only Copper / Tembaga
    // to determine safe vs unsafe without cluttering with other metals).
    // Never fabricate concentration if no peak is detected.
    final List<ContaminantReading> readings;
    if (params.analyte == TargetAnalyte.custom) {
      final copperPeaks =
          peaks.where((p) => p.matchedAnalyte == TargetAnalyte.copper).toList();
      final selectedPeak = copperPeaks.isNotEmpty
          ? copperPeaks.reduce((a, b) => a.netHeightMicroA >= b.netHeightMicroA ? a : b)
          : (peaks.isNotEmpty
              ? peaks.reduce((a, b) => a.netHeightMicroA >= b.netHeightMicroA ? a : b)
              : null);

      final conc = selectedPeak?.estimatedConcentrationMgL ?? 0.0;
      final threshold = TargetAnalyte.copper.whoThreshold;
      readings = [
        ContaminantReading(
          analyte: TargetAnalyte.copper,
          measuredValue: conc,
          unit: TargetAnalyte.copper.unit,
          thresholdLimit: threshold,
          isExceeded: selectedPeak != null && conc > threshold,
          peakPotentialV:
              selectedPeak?.potentialV ?? TargetAnalyte.copper.typicalRedoxPeakV,
          peakCurrentMicroA: selectedPeak?.peakCurrentMicroA ?? 0.0,
        ),
      ];
    } else if (peaks.isNotEmpty) {
      final peak = peaks.first;
      final analyte = peak.matchedAnalyte ?? params.analyte;
      final conc = peak.estimatedConcentrationMgL;
      final threshold = analyte.whoThreshold;
      readings = [
        ContaminantReading(
          analyte: analyte,
          measuredValue: conc,
          unit: analyte.unit,
          thresholdLimit: threshold,
          isExceeded: threshold > 0 && conc > threshold,
          peakPotentialV: peak.potentialV,
          peakCurrentMicroA: peak.peakCurrentMicroA,
        ),
      ];
    } else {
      readings = [
        ContaminantReading(
          analyte: params.analyte,
          measuredValue: 0.0,
          unit: params.analyte.unit,
          thresholdLimit: params.analyte.whoThreshold,
          isExceeded: false,
          peakPotentialV: params.analyte.typicalRedoxPeakV,
          peakCurrentMicroA: 0.0,
        ),
      ];
    }

    final wqi = calculateWQI(readings);
    final status = evaluateSafety(readings, wqi);

    String? effectiveNotes = fieldNotes;
    if (peaks.isEmpty) {
      const noPeakNote = 'Tidak ada puncak terdeteksi';
      effectiveNotes =
          (effectiveNotes != null && effectiveNotes.trim().isNotEmpty)
              ? '$effectiveNotes\n$noPeakNote'
              : noPeakNote;
    }

    final bool isSimulated = PotentiostatService().deviceStatus.connectionState ==
        HardwareConnectionState.simulator;

    final now = DateTime.now();
    final sampleId = 'PS-${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}-${now.hour}${now.minute}${now.second}';

    // Pastikan koordinat 0,0 tidak disimpan
    final validLat = (latitude == 0.0 && longitude == 0.0) ? null : latitude;
    final validLng = (latitude == 0.0 && longitude == 0.0) ? null : longitude;

    return WaterSample(
      id: sampleId,
      locationName: locationName,
      latitude: validLat,
      longitude: validLng,
      sourceType: sourceType,
      timestamp: now,
      safetyStatus: status,
      waterQualityIndex: wqi,
      readings: readings,
      rawScanData: points,
      scanParameters: params,
      fieldNotes: effectiveNotes,
      operatorName: operatorName,
      operatorId: operatorId,
      operatorEmail: operatorEmail,
      isSimulated: isSimulated,
    );
  }
}
