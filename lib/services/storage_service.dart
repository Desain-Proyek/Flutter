import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

import '../models/water_sample.dart';
import '../models/electrochemical_test.dart';

/// Service managing water sample history and Firestore persistence.
class StorageService {
  // ============================================================
  // SINGLETON
  // ============================================================

  static final StorageService _instance = StorageService._internal();

  factory StorageService() => _instance;

  StorageService._internal() {
    _startConnectivityMonitoring();
  }

  // ============================================================
  // FIRESTORE
  // ============================================================

  final FirebaseFirestore _firestore = FirebaseFirestore.instance;

  static const String _collectionName = 'water_samples';

  // ============================================================
  // LOCAL CACHE, PENDING QUEUE & CONNECTIVITY STATE
  // ============================================================

  final List<WaterSample> _samples = [];
  final Map<String, WaterSample> _pendingQueue = {};

  final StreamController<List<WaterSample>> _samplesController =
      StreamController<List<WaterSample>>.broadcast();
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _firestoreSub;
  bool _isFirestoreStreamInitialized = false;

  /// Get all samples currently loaded in local memory.
  List<WaterSample> get allSamples => List.unmodifiable(_samples);

  /// Number of samples waiting to be synchronized to the server.
  int get pendingCount => _samples.where((s) => s.isPendingSync).length;

  bool _isFromCache = false;
  bool _isInternetConnected = true;
  Timer? _connectivityTimer;

  /// Whether the latest stream or query snapshot was served from the local cache.
  bool get isFromCache => _isFromCache;

  /// Whether internet connection is currently reachable.
  bool get isInternetConnected => _isInternetConnected;

  /// True if the system is currently operating in offline mode
  /// (internet unreachable, cache-backed, or pending sync).
  bool get isOffline =>
      !_isInternetConnected || _isFromCache || pendingCount > 0;

  /// Reactive notifier for offline state changes across the app.
  final ValueNotifier<bool> isOfflineNotifier = ValueNotifier<bool>(false);

  /// Notifier for background sync failures (e.g. permission-denied during sync).
  final ValueNotifier<String?> lastSyncError = ValueNotifier<String?>(null);

  void _updateOfflineState() {
    final currentStatus = isOffline;
    if (isOfflineNotifier.value != currentStatus) {
      isOfflineNotifier.value = currentStatus;
    }
  }

  /// Merge remote/cached Firestore samples with any locally queued pending samples
  /// so unsynced offline data is never wiped out by incoming snapshots.
  void _mergeAndEmitSamples(List<WaterSample> incomingSamples) {
    final Map<String, WaterSample> mergedById = {};

    for (final sample in incomingSamples) {
      if (_pendingQueue.containsKey(sample.id) && !sample.isPendingSync) {
        // Server confirmed this sample — remove from pending queue.
        _pendingQueue.remove(sample.id);
      }
      mergedById[sample.id] = sample;
    }

    // Preserve all still-pending local samples on top of remote data.
    for (final entry in _pendingQueue.entries) {
      mergedById[entry.key] = entry.value;
    }

    final mergedList = mergedById.values.toList()
      ..sort((a, b) => b.timestamp.compareTo(a.timestamp));

    _samples
      ..clear()
      ..addAll(mergedList);

    _updateOfflineState();
    if (!_samplesController.isClosed) {
      _samplesController.add(List<WaterSample>.unmodifiable(_samples));
    }
  }

  void _emitCurrentSamples() {
    _updateOfflineState();
    if (!_samplesController.isClosed) {
      _samplesController.add(List<WaterSample>.unmodifiable(_samples));
    }
  }

  void _startConnectivityMonitoring() {
    checkInternetConnection();
    // Monitor connection every 2 seconds for real-time automatic detection & auto-reconnect
    _connectivityTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      checkInternetConnection();
    });
  }

  bool _isCheckingConnectivity = false;
  bool _isSyncingPending = false;

  /// Actively test internet reachability to high-availability DNS hosts.
  Future<bool> checkInternetConnection() async {
    if (_isCheckingConnectivity) return _isInternetConnected;
    _isCheckingConnectivity = true;

    bool connected = false;
    try {
      final results = await InternetAddress.lookup('dns.google')
          .timeout(const Duration(milliseconds: 1500));
      connected = results.isNotEmpty && results[0].rawAddress.isNotEmpty;
    } catch (_) {
      connected = false;
    } finally {
      _isCheckingConnectivity = false;
    }

    final wasOffline = !_isInternetConnected;
    _isInternetConnected = connected;
    _updateOfflineState();

    // Auto-reconnect triggered: transition from offline to online,
    // or online with unsynced samples still waiting in the queue.
    if (connected && (wasOffline || _pendingQueue.isNotEmpty)) {
      debugPrint(
        '[StorageService] Internet available (wasOffline=$wasOffline, pending=${_pendingQueue.length}). Syncing...',
      );
      _onAutoReconnect();
    }

    return connected;
  }

  /// Manually or automatically synchronize all pending offline samples to Firestore.
  Future<void> syncPendingSamples() async {
    await _onAutoReconnect();
  }

  /// Automatically called as soon as internet connection is restored or pending samples exist.
  Future<void> _onAutoReconnect() async {
    if (_isSyncingPending) return;
    _isSyncingPending = true;

    try {
      try {
        await _firestore.enableNetwork();
      } catch (_) {}

      // Ensure user is signed in before writing to Firestore
      var user = FirebaseAuth.instance.currentUser;
      if (user == null) {
        try {
          final cred = await FirebaseAuth.instance.signInAnonymously();
          user = cred.user;
        } catch (e) {
          debugPrint('[StorageService] Anonymous sign-in on auto-reconnect failed: $e');
          return;
        }
      }

      // Automatically synchronize all pending offline samples to Firestore
      final pendingList = _pendingQueue.values.toList();
      for (final pending in pendingList) {
        try {
          // Ensure operatorId/userId matches the authenticated Firebase UID
          final effectiveUid = user?.uid;
          final sampleToSync = (effectiveUid != null &&
                  (pending.operatorId == null ||
                      pending.operatorId == 'offline_volunteer'))
              ? pending.copyWith(operatorId: effectiveUid)
              : pending;

          await _firestore
              .collection(_collectionName)
              .doc(sampleToSync.id)
              .set(sampleToSync.toMap())
              .timeout(const Duration(seconds: 10));

          _pendingQueue.remove(sampleToSync.id);
          final idx = _samples.indexWhere((s) => s.id == sampleToSync.id);
          if (idx != -1) {
            _samples[idx] = sampleToSync.copyWith(isPendingSync: false);
          }
          _emitCurrentSamples();
        } on FirebaseException catch (e) {
          debugPrint('[StorageService] Auto-sync Firebase error for ${pending.id} (${e.code}): ${e.message}');
          if (e.code == 'permission-denied') {
            _pendingQueue.remove(pending.id);
            _samples.removeWhere((s) => s.id == pending.id);
            lastSyncError.value =
                'Izin ditolak: Gagal menyinkronkan sampel ${pending.locationName}.';
            _emitCurrentSamples();
          }
        } catch (e) {
          debugPrint('[StorageService] Auto-sync error for ${pending.id}: $e');
        }
      }

      // Ensure real-time listener is active and pull fresh data from Firestore
      _ensureFirestoreStream();
      await loadSamplesFromFirestore();
    } catch (e) {
      debugPrint('[StorageService] Error during auto-reconnect: $e');
    } finally {
      _isSyncingPending = false;
      _updateOfflineState();
    }
  }

  // ============================================================
  // FIRESTORE - SAVE
  // ============================================================

  /// Save a water sample to Firestore.
  ///
  /// Does not await the server on the main path so that offline mode does not hang.
  Future<void> saveSample(WaterSample sample) async {
    final user = FirebaseAuth.instance.currentUser;
    final operatorUid = user?.uid ?? sample.operatorId ?? 'offline_volunteer';

    final pendingSample = sample.copyWith(
      isPendingSync: true,
      operatorId: operatorUid,
    );

    // Queue locally and update memory + UI stream immediately so offline mode never hangs.
    _pendingQueue[sample.id] = pendingSample;
    _samples.removeWhere((existing) => existing.id == sample.id);
    _samples.insert(0, pendingSample);
    _emitCurrentSamples();

    // If internet is unreachable or user is not signed in yet, keep in pending queue
    // and let _onAutoReconnect() push it once online & authenticated.
    if (!_isInternetConnected || user == null) {
      debugPrint('[StorageService] Saved sample ${sample.id} locally in offline queue.');
      // Also write to Firestore local persistence when authenticated so it survives app restarts.
      if (user != null) {
        _writeToFirestoreInBackground(pendingSample);
      }
      return;
    }

    // Online & authenticated: write to Firestore without blocking the UI.
    _writeToFirestoreInBackground(pendingSample);
  }

  void _writeToFirestoreInBackground(WaterSample pendingSample) {
    _firestore
        .collection(_collectionName)
        .doc(pendingSample.id)
        .set(pendingSample.toMap())
        .then((_) {
      _pendingQueue.remove(pendingSample.id);
      final idx = _samples.indexWhere((s) => s.id == pendingSample.id);
      if (idx != -1) {
        _samples[idx] = pendingSample.copyWith(isPendingSync: false);
      }
      _emitCurrentSamples();
    }).catchError((error) {
      debugPrint('[StorageService] Background sync error for ${pendingSample.id}: $error');
      final isPermission = error is FirebaseException && error.code == 'permission-denied';
      if (isPermission) {
        _pendingQueue.remove(pendingSample.id);
        _samples.removeWhere((existing) => existing.id == pendingSample.id);
        lastSyncError.value =
            'Izin ditolak: Gagal menyinkronkan sampel ${pendingSample.locationName}.';
      } else {
        // Network or offline error: keep in pending queue for auto-reconnect
        _isInternetConnected = false;
      }
      _emitCurrentSamples();
    });
  }

  // ============================================================
  // FIRESTORE - STREAM (REAL-TIME)
  // ============================================================

  Future<void> _ensureFirestoreStream() async {
    if (_isFirestoreStreamInitialized) return;
    _isFirestoreStreamInitialized = true;

    var user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      try {
        final cred = await FirebaseAuth.instance.signInAnonymously();
        user = cred.user;
      } catch (e) {
        debugPrint('[StorageService] Anonymous sign-in attempt failed: $e');
        _isInternetConnected = false;
        _updateOfflineState();
      }
    }

    _firestoreSub?.cancel();
    _firestoreSub = _firestore
        .collection(_collectionName)
        .orderBy('timestamp', descending: true)
        .snapshots(includeMetadataChanges: true)
        .listen(
      (snapshot) {
        _isFromCache = snapshot.metadata.isFromCache;

        if (snapshot.metadata.isFromCache &&
            snapshot.docs.isEmpty &&
            _samples.isNotEmpty) {
          _emitCurrentSamples();
          return;
        }

        final samples = snapshot.docs.map((doc) {
          return WaterSample.fromMap(
            doc.id,
            doc.data(),
            isPendingSync: doc.metadata.hasPendingWrites,
          );
        }).toList();

        _mergeAndEmitSamples(samples);
      },
      onError: (e) {
        debugPrint('Firestore stream error: $e');
        _isInternetConnected = false;
        _isFirestoreStreamInitialized = false;
        _emitCurrentSamples();
      },
    );
  }

  /// Real-time stream of all water samples (Firestore + local pending offline queue),
  /// ordered newest first.
  Stream<List<WaterSample>> get samplesStream async* {
    _ensureFirestoreStream();
    yield List<WaterSample>.unmodifiable(_samples);
    yield* _samplesController.stream;
  }

  // ============================================================
  // FIRESTORE - LOAD ALL
  // ============================================================

  /// Load all water samples from Firestore.
  ///
  /// The samples are sorted by timestamp, newest first.
  Future<List<WaterSample>> loadSamplesFromFirestore() async {
    final user = FirebaseAuth.instance.currentUser;

    if (user == null) {
      try {
        await FirebaseAuth.instance.signInAnonymously();
      } catch (e) {
        debugPrint('[StorageService] Anonymous sign-in attempt failed: $e');
        _isInternetConnected = false;
        _updateOfflineState();
      }
    }

    try {
      final snapshot = await _firestore
          .collection(_collectionName)
          .orderBy('timestamp', descending: true)
          .get();

      _isFromCache = snapshot.metadata.isFromCache;

      if (snapshot.metadata.isFromCache && snapshot.docs.isEmpty) {
        _emitCurrentSamples();
        return List.unmodifiable(_samples);
      }

      final samples = snapshot.docs.map((doc) {
        return WaterSample.fromMap(
          doc.id,
          doc.data(),
          isPendingSync: doc.metadata.hasPendingWrites,
        );
      }).toList();

      _mergeAndEmitSamples(samples);

      return List.unmodifiable(_samples);
    } catch (e) {
      debugPrint('Firestore get error: $e');
      _isInternetConnected = false;
      _emitCurrentSamples();
      return List.unmodifiable(_samples);
    }
  }

  // ============================================================
  // FIRESTORE - LOAD SINGLE SAMPLE
  // ============================================================

  /// Load one water sample from Firestore by ID.
  Future<WaterSample?> getSampleById(String id) async {
    final document = await _firestore
        .collection(_collectionName)
        .doc(id)
        .get();

    if (!document.exists) {
      return null;
    }

    final sample = WaterSample.fromMap(
      document.id,
      document.data()!,
      isPendingSync: document.metadata.hasPendingWrites,
    );

    // Update local cache.
    _samples.removeWhere(
      (existing) => existing.id == sample.id,
    );

    _samples.insert(0, sample);

    return sample;
  }

  // ============================================================
  // FIRESTORE - DELETE
  // ============================================================

  /// Delete a water sample from Firestore and local cache.
  Future<void> deleteSample(String id) async {
    try {
      await _firestore
          .collection(_collectionName)
          .doc(id)
          .delete()
          .timeout(const Duration(seconds: 10));

      _pendingQueue.remove(id);
      _samples.removeWhere(
        (sample) => sample.id == id,
      );
      _emitCurrentSamples();
    } on FirebaseException catch (e) {
      debugPrint('Firestore deleteSample error (${e.code}): ${e.message}');
      rethrow;
    } catch (e) {
      debugPrint('Firestore deleteSample error: $e');
      rethrow;
    }
  }

  /// Delete all water samples owned by the currently signed-in user from Firestore.
  ///
  /// Returns the number of deleted documents.
  Future<int> deleteAllMySamples() async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) {
      throw StateError('Belum login');
    }

    try {
      final snapshot = await _firestore
          .collection(_collectionName)
          .where('userId', isEqualTo: uid)
          .get(const GetOptions(source: Source.server))
          .timeout(const Duration(seconds: 15));

      final docs = snapshot.docs;
      if (docs.isEmpty) {
        _pendingQueue.removeWhere((_, s) => s.operatorId == uid);
        _samples.removeWhere((s) => s.operatorId == uid);
        _emitCurrentSamples();
        return 0;
      }

      const int chunkSize = 400;
      for (var i = 0; i < docs.length; i += chunkSize) {
        final batch = _firestore.batch();
        final end = (i + chunkSize < docs.length) ? i + chunkSize : docs.length;
        for (var j = i; j < end; j++) {
          batch.delete(docs[j].reference);
        }
        await batch.commit().timeout(const Duration(seconds: 15));
      }

      _pendingQueue.removeWhere((_, s) => s.operatorId == uid);
      _samples.removeWhere((s) => s.operatorId == uid);
      _emitCurrentSamples();
      return docs.length;
    } on FirebaseException catch (e) {
      debugPrint('Firestore deleteAllMySamples error (${e.code}): ${e.message}');
      rethrow;
    } catch (e) {
      debugPrint('Firestore deleteAllMySamples error: $e');
      rethrow;
    }
  }

  // ============================================================
  // SEARCH & FILTER
  // ============================================================

  /// Filter any list of samples by query, safety status, water source, analyte, date range, and location.
  List<WaterSample> filterSamples(
    List<WaterSample> sourceList, {
    String? query,
    WaterSafetyStatus? statusFilter,
    WaterSourceType? sourceFilter,
    TargetAnalyte? analyteFilter,
    DateTimeRange? dateRange,
    String? locationFilter,
  }) {
    return sourceList.where((sample) {
      // --------------------------------------------------------
      // 1. TEXT SEARCH
      // --------------------------------------------------------
      if (query != null && query.isNotEmpty) {
        final q = query.toLowerCase();
        final matchLocation = sample.locationName.toLowerCase().contains(q);
        final matchId = sample.id.toLowerCase().contains(q);
        final matchNotes = (sample.fieldNotes ?? '').toLowerCase().contains(q);
        if (!matchLocation && !matchId && !matchNotes) {
          return false;
        }
      }

      // --------------------------------------------------------
      // 2. SAFETY STATUS FILTER
      // --------------------------------------------------------
      if (statusFilter != null && sample.safetyStatus != statusFilter) {
        return false;
      }

      // --------------------------------------------------------
      // 3. SOURCE FILTER
      // --------------------------------------------------------
      if (sourceFilter != null && sample.sourceType != sourceFilter) {
        return false;
      }

      // --------------------------------------------------------
      // 4. ANALYTE FILTER
      // --------------------------------------------------------
      if (analyteFilter != null) {
        final hasReading = sample.readings.any((r) => r.analyte == analyteFilter);
        final hasPreset = sample.scanParameters.analyte == analyteFilter;
        if (!hasReading && !hasPreset) {
          return false;
        }
      }

      // --------------------------------------------------------
      // 5. DATE RANGE FILTER
      // --------------------------------------------------------
      if (dateRange != null) {
        final start = DateTime(
          dateRange.start.year,
          dateRange.start.month,
          dateRange.start.day,
          0,
          0,
          0,
        );
        final end = DateTime(
          dateRange.end.year,
          dateRange.end.month,
          dateRange.end.day,
          23,
          59,
          59,
        );
        if (sample.timestamp.isBefore(start) || sample.timestamp.isAfter(end)) {
          return false;
        }
      }

      // --------------------------------------------------------
      // 6. LOCATION FILTER
      // --------------------------------------------------------
      if (locationFilter != null &&
          locationFilter.isNotEmpty &&
          locationFilter != 'Semua Lokasi') {
        if (sample.locationName.toLowerCase() != locationFilter.toLowerCase()) {
          return false;
        }
      }

      return true;
    }).toList();
  }

  /// Search samples from the currently loaded local cache.
  List<WaterSample> searchSamples({
    String? query,
    WaterSafetyStatus? statusFilter,
    WaterSourceType? sourceFilter,
    TargetAnalyte? analyteFilter,
    DateTimeRange? dateRange,
    String? locationFilter,
  }) {
    return filterSamples(
      _samples,
      query: query,
      statusFilter: statusFilter,
      sourceFilter: sourceFilter,
      analyteFilter: analyteFilter,
      dateRange: dateRange,
      locationFilter: locationFilter,
    );
  }

  // ============================================================
  // CSV EXPORT
  // ============================================================

  /// Generate CSV string for tabular field reports.
  String exportToCSV({List<WaterSample>? customSamples}) {
    final buffer = StringBuffer();
    final targetSamples = customSamples ?? _samples;

    buffer.writeln(
      'Sample_ID,Location,Source_Type,Timestamp,'
      'WQI_Score,Status,Analyte,Measured_mgL,'
      'Threshold_mgL,Exceeded,Data_Simulasi',
    );

    for (final sample in targetSamples) {
      final simLabel = sample.isSimulated ? 'Data simulasi' : 'Real';
      if (sample.readings.isEmpty) {
        buffer.writeln(
          '${sample.id},'
          '"${sample.locationName}",'
          '${sample.sourceType.name},'
          '${sample.timestamp.toIso8601String()},'
          '${sample.waterQualityIndex.toStringAsFixed(1)},'
          '${sample.safetyStatus.name},'
          '${sample.scanParameters.analyte.name},'
          '0.0000,'
          '0.0000,'
          'false,'
          '$simLabel',
        );
      } else {
        for (final reading in sample.readings) {
          buffer.writeln(
            '${sample.id},'
            '"${sample.locationName}",'
            '${sample.sourceType.name},'
            '${sample.timestamp.toIso8601String()},'
            '${sample.waterQualityIndex.toStringAsFixed(1)},'
            '${sample.safetyStatus.name},'
            '${reading.analyte.name},'
            '${reading.measuredValue.toStringAsFixed(4)},'
            '${reading.thresholdLimit.toStringAsFixed(4)},'
            '${reading.isExceeded},'
            '$simLabel',
          );
        }
      }
    }

    return buffer.toString();
  }

  /// Get user's Downloads directory across platforms with fallback.
  Future<Directory> getDownloadsDirectory() async {
    String dirPath;
    if (Platform.isWindows) {
      final userProfile = Platform.environment['USERPROFILE'];
      if (userProfile != null && userProfile.isNotEmpty) {
        dirPath = '$userProfile\\Downloads';
      } else {
        dirPath = Directory.current.path;
      }
    } else if (Platform.isMacOS || Platform.isLinux) {
      final home = Platform.environment['HOME'];
      if (home != null && home.isNotEmpty) {
        dirPath = '$home/Downloads';
      } else {
        dirPath = Directory.current.path;
      }
    } else {
      dirPath = Directory.current.path;
    }

    final dir = Directory(dirPath);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// Export samples to a CSV file and save it directly to the Downloads folder.
  Future<File> exportAndSaveCSV({
    List<WaterSample>? customSamples,
    String? fileName,
  }) async {
    final content = exportToCSV(customSamples: customSamples);
    final dir = await getDownloadsDirectory();

    String finalFileName;
    if (fileName != null && fileName.trim().isNotEmpty) {
      var sanitized = fileName.trim().replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
      if (!sanitized.toLowerCase().endsWith('.csv')) {
        sanitized = '$sanitized.csv';
      }
      finalFileName = sanitized;
    } else {
      final now = DateTime.now();
      final dateStr =
          '${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}_${now.hour.toString().padLeft(2, '0')}${now.minute.toString().padLeft(2, '0')}${now.second.toString().padLeft(2, '0')}';
      finalFileName = 'Catatan_Lapangan_$dateStr.csv';
    }

    final filePath = '${dir.path}${Platform.pathSeparator}$finalFileName';
    final file = File(filePath);
    await file.writeAsString(content, flush: true);
    return file;
  }

  /// Open file location in File Explorer / Finder and highlight the file.
  static Future<void> openFileLocation(String filePath) async {
    try {
      final file = File(filePath);
      final exists = await file.exists();
      final cleanPath = filePath.replaceAll('/', '\\');

      if (Platform.isWindows) {
        if (exists) {
          await Process.run('explorer.exe', ['/select,', cleanPath]);
        } else {
          final parentDir = file.parent.path.replaceAll('/', '\\');
          await Process.run('explorer.exe', [parentDir]);
        }
      } else if (Platform.isMacOS) {
        if (exists) {
          await Process.run('open', ['-R', filePath]);
        } else {
          await Process.run('open', [file.parent.path]);
        }
      } else if (Platform.isLinux) {
        await Process.run('xdg-open', [file.parent.path]);
      }
    } catch (e) {
      debugPrint('Gagal membuka lokasi file: $e');
    }
  }
}