import 'package:flutter/material.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import '../models/water_sample.dart';
import '../services/storage_service.dart';
import '../services/auth_service.dart';
import 'analysis_report_screen.dart';
import 'pdf_preview_screen.dart';

class FieldLogScreen extends StatefulWidget {
  const FieldLogScreen({super.key});

  @override
  State<FieldLogScreen> createState() => _FieldLogScreenState();
}

class _FieldLogScreenState extends State<FieldLogScreen> {
  final StorageService _storageService = StorageService();
  String _searchQuery = '';
  WaterSafetyStatus? _filterStatus;
  WaterSourceType? _filterSource;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return StreamBuilder<List<WaterSample>>(
      stream: _storageService.samplesStream,
      initialData: _storageService.allSamples,
      builder: (context, snapshot) {
        final allSamples = snapshot.data ?? [];
        final filteredSamples = _storageService.filterSamples(
          allSamples,
          query: _searchQuery,
          statusFilter: _filterStatus,
          sourceFilter: _filterSource,
        );

        return Scaffold(
          appBar: AppBar(
            title: const Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Catatan Lapangan', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 17)),
                Text('Database Titik Sumber Air Darurat', style: TextStyle(fontSize: 11, color: Colors.grey)),
              ],
            ),
            actions: [
              IconButton(
                icon: const Icon(Icons.download_rounded),
                tooltip: 'Ekspor Semua ke CSV',
                onPressed: () async {
                  try {
                    final file = await _storageService.exportAndSaveCSV(
                      customSamples: filteredSamples,
                    );
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text('CSV tersimpan di: ${file.path}'),
                        duration: const Duration(seconds: 6),
                        action: SnackBarAction(
                          label: 'Buka Folder',
                          onPressed: () => StorageService.openFileLocation(file.path),
                        ),
                      ),
                    );
                  } catch (e) {
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text('Gagal mengekspor CSV: $e'),
                        backgroundColor: Colors.red.shade800,
                      ),
                    );
                  }
                },
              ),
            ],
          ),
          body: Column(
            children: [
              // Search & Filter Box
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                child: Column(
                  children: [
                    TextField(
                      onChanged: (val) => setState(() => _searchQuery = val),
                      decoration: InputDecoration(
                        hintText: 'Cari lokasi, desa, ID sampel...',
                        prefixIcon: const Icon(Icons.search, size: 20),
                        isDense: true,
                        filled: true,
                        fillColor: isDark ? Colors.white.withValues(alpha: 0.06) : Colors.black.withValues(alpha: 0.04),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide.none,
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          FilterChip(
                            label: const Text('Semua'),
                            selected: _filterStatus == null,
                            onSelected: (_) => setState(() => _filterStatus = null),
                          ),
                          const SizedBox(width: 6),
                          FilterChip(
                            label: const Text('⚠️ Bahaya / Tercemar'),
                            selected: _filterStatus == WaterSafetyStatus.danger,
                            selectedColor: const Color(0xFFEF4444).withValues(alpha: 0.2),
                            onSelected: (sel) => setState(() => _filterStatus = sel ? WaterSafetyStatus.danger : null),
                          ),
                          const SizedBox(width: 6),
                          FilterChip(
                            label: const Text('✓ Layak Minum'),
                            selected: _filterStatus == WaterSafetyStatus.safe,
                            selectedColor: const Color(0xFF10B981).withValues(alpha: 0.2),
                            onSelected: (sel) => setState(() => _filterStatus = sel ? WaterSafetyStatus.safe : null),
                          ),
                          const SizedBox(width: 6),
                          FilterChip(
                            label: const Text('⚡ Perlu Filter'),
                            selected: _filterStatus == WaterSafetyStatus.moderate,
                            selectedColor: const Color(0xFFF59E0B).withValues(alpha: 0.2),
                            onSelected: (sel) => setState(() => _filterStatus = sel ? WaterSafetyStatus.moderate : null),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),

              // Firestore Error Banner
              if (snapshot.hasError)
                Container(
                  margin: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: const Color(0xFFEF4444).withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: const Color(0xFFEF4444).withValues(alpha: 0.4),
                    ),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Icon(
                        Icons.error_outline_rounded,
                        color: Color(0xFFEF4444),
                        size: 20,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'Error Stream Firestore:',
                              style: TextStyle(
                                color: Color(0xFFEF4444),
                                fontWeight: FontWeight.bold,
                                fontSize: 13,
                              ),
                            ),
                            const SizedBox(height: 4),
                            SelectableText(
                              '${snapshot.error}',
                              style: const TextStyle(
                                color: Color(0xFFEF4444),
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),

              // List of Samples
              Expanded(
                child: RefreshIndicator(
                  onRefresh: () async {
                    final hasInternet = await _storageService.checkInternetConnection();
                    if (hasInternet) {
                      await _storageService.syncPendingSamples();
                    } else {
                      await _storageService.loadSamplesFromFirestore();
                    }
                    if (mounted) setState(() {});
                  },
                  child: filteredSamples.isEmpty
                      ? ListView(
                          children: [
                            const SizedBox(height: 80),
                            Center(
                              child: snapshot.hasError
                                  ? Padding(
                                      padding: const EdgeInsets.symmetric(horizontal: 24.0),
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          const Icon(Icons.cloud_off_rounded, size: 48, color: Color(0xFFEF4444)),
                                          const SizedBox(height: 12),
                                          const Text(
                                            'Gagal memuat data dari Firestore',
                                            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
                                          ),
                                          const SizedBox(height: 6),
                                          SelectableText(
                                            '${snapshot.error}',
                                            textAlign: TextAlign.center,
                                            style: const TextStyle(color: Color(0xFFEF4444), fontSize: 12),
                                          ),
                                        ],
                                      ),
                                    )
                                  : const Text('Tidak ada catatan pengujian air yang cocok.'),
                            ),
                          ],
                        )
                      : ListView.builder(
                          padding: const EdgeInsets.all(16.0),
                          itemCount: filteredSamples.length,
                          itemBuilder: (context, index) {
                            final sample = filteredSamples[index];
                            return _buildSampleCard(context, sample, isDark);
                          },
                        ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildSampleCard(BuildContext context, WaterSample sample, bool isDark) {
    final isDanger = sample.safetyStatus == WaterSafetyStatus.danger;
    final isSafe = sample.safetyStatus == WaterSafetyStatus.safe;
    final statusColor = isDanger
        ? const Color(0xFFEF4444)
        : (isSafe ? const Color(0xFF10B981) : const Color(0xFFF59E0B));

    final reading = sample.readings.isNotEmpty ? sample.readings.first : null;
    final canDelete = sample.isOwnedBy(AuthService().operatorId);

    return Card(
      elevation: 0,
      margin: const EdgeInsets.only(bottom: 12),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: statusColor.withValues(alpha: 0.35), width: 1.2),
      ),
      child: InkWell(
        onTap: () {
          Navigator.push(
            context,
            MaterialPageRoute(
              builder: (_) => AnalysisReportScreen(sample: sample),
            ),
          );
        },
        borderRadius: BorderRadius.circular(14),
        child: Padding(
          padding: const EdgeInsets.all(14.0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      sample.locationName,
                      style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14.5),
                    ),
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (sample.isPendingSync) ...[
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                          decoration: BoxDecoration(
                            color: const Color(0xFFF59E0B).withValues(alpha: 0.15),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(color: const Color(0xFFF59E0B).withValues(alpha: 0.5)),
                          ),
                          child: const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.cloud_upload_outlined, size: 11, color: Color(0xFFD97706)),
                              SizedBox(width: 3),
                              Text(
                                'Belum terkirim',
                                style: TextStyle(
                                  color: Color(0xFFD97706),
                                  fontWeight: FontWeight.w800,
                                  fontSize: 10.5,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 6),
                      ],
                      if (sample.isSimulated) ...[
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                          decoration: BoxDecoration(
                            color: const Color(0xFF0284C7).withValues(alpha: 0.15),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(color: const Color(0xFF0284C7).withValues(alpha: 0.4)),
                          ),
                          child: const Text(
                            'Simulasi',
                            style: TextStyle(
                              color: Color(0xFF0284C7),
                              fontWeight: FontWeight.w800,
                              fontSize: 10.5,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                      ],
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          color: statusColor.withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(color: statusColor.withValues(alpha: 0.4)),
                        ),
                        child: Text(
                          'WQI: ${sample.waterQualityIndex.toStringAsFixed(0)}/100',
                          style: TextStyle(
                            color: statusColor,
                            fontWeight: FontWeight.w800,
                            fontSize: 11,
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),
                      IconButton(
                        icon: const Icon(
                          Icons.picture_as_pdf_rounded,
                          size: 20,
                          color: Color(0xFF0284C7),
                          semanticLabel: 'Ekspor Laporan PDF',
                        ),
                        tooltip: 'Ekspor Laporan PDF',
                        constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                        onPressed: () {
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => PdfPreviewScreen(sample: sample),
                            ),
                          );
                        },
                      ),
                      if (canDelete)
                        IconButton(
                          icon: const Icon(
                            Icons.delete_outline,
                            size: 20,
                            color: Color(0xFFEF4444),
                            semanticLabel: 'Hapus sampel',
                          ),
                          tooltip: 'Hapus sampel',
                          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                          onPressed: () => _confirmDeleteSample(sample),
                        ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Icon(Icons.water_drop_outlined, size: 14, color: Colors.grey[600]),
                  const SizedBox(width: 4),
                  Text(sample.sourceType.label, style: const TextStyle(fontSize: 11.5, color: Colors.grey)),
                  const SizedBox(width: 10),
                  Icon(Icons.schedule, size: 14, color: Colors.grey[600]),
                  const SizedBox(width: 4),
                  Text(
                    '${sample.timestamp.day}/${sample.timestamp.month} ${sample.timestamp.hour.toString().padLeft(2, '0')}:${sample.timestamp.minute.toString().padLeft(2, '0')}',
                    style: const TextStyle(fontSize: 11.5, color: Colors.grey),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Row(
                children: [
                  Icon(Icons.person_outline_rounded, size: 14, color: Colors.grey[600]),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      'Petugas: ${sample.operatorName}',
                      style: TextStyle(fontSize: 11, color: isDark ? Colors.white60 : Colors.black54),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              if (reading != null)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: isDark ? Colors.white.withValues(alpha: 0.04) : Colors.black.withValues(alpha: 0.03),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        'Analisis: ${reading.analyte.title}',
                        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                      ),
                      Text(
                        '${reading.measuredValue.toStringAsFixed(4)} ${reading.unit} (${reading.isExceeded ? "Tercemar" : "Aman"})',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          color: reading.isExceeded ? const Color(0xFFEF4444) : const Color(0xFF10B981),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _confirmDeleteSample(WaterSample sample) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Hapus Sampel?'),
        content: Text(
          'Hapus sampel ${sample.locationName}? Tindakan ini tidak bisa dibatalkan.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Batal'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Hapus'),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;

    try {
      await _storageService.deleteSample(sample.id);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Sampel dihapus')),
      );
    } on FirebaseException catch (e) {
      if (!mounted) return;
      final message = e.code == 'permission-denied'
          ? 'Anda tidak punya izin menghapus sampel ini'
          : 'Gagal menghapus sampel: ${e.message ?? e.code}';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(message),
          backgroundColor: Colors.red,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Gagal menghapus sampel: $e'),
          backgroundColor: Colors.red,
        ),
      );
    }
  }
}
