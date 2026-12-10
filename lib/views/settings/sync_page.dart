import 'package:agc_canteen/core/theme/app_colors.dart';
import 'package:agc_canteen/models/sync.model.dart';
import 'package:agc_canteen/views/widgets/app_buttons.widget.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import '../../core/di/injection_container.dart';
import '../../services/database/app_database.dart';
import '../../services/sync_services/push_scheduler.dart';
import '../../services/sync_services/sync_from_local_to_remote.dart';
import '../../services/sync_services/sync_from_remote_to_local.dart';
import '../../services/sync_services/sync_scheduler.dart';

class SyncPage extends ConsumerStatefulWidget {
  const SyncPage({super.key});

  @override
  ConsumerState<SyncPage> createState() => _SyncPageState();
}

class _SyncPageState extends ConsumerState<SyncPage>
    with SingleTickerProviderStateMixin {
  late final LocalToRemoteSyncService _uploadService;
  late final RemoteToLocalSyncService _downloadService;
  late final SyncScheduler _scheduler;
  late final PushScheduler _pushScheduler;
  late final AppDatabase _db;
  late final TabController _tabController;

  // ── Upload state ──
  int _unsyncedOrders = 0;
  int _unsyncedFunctionOrders = 0;
  int _unsyncedBioData = 0;
  int _failedOrders = 0;
  int _failedFunctionOrders = 0;
  int _failedBioData = 0;
  DateTime? _uploadLastSync;
  bool _syncingOrders = false;
  bool _syncingFunctionOrders = false;
  bool _syncingBioData = false;
  bool _syncingAllUpload = false;
  bool _retryingFailedOrders = false;
  bool _retryingFailedFunctionOrders = false;
  bool _retryingFailedBioData = false;

  // ── Download state ──
  int _staffCount = 0;
  int _mealTypeCount = 0;
  int _bioDataCount = 0;
  int _visitorCount = 0;
  int _contractorStaffCount = 0;
  int _dependentCount = 0;
  int _shiftCount = 0;
  int _cardCount = 0;
  int _departmentCount = 0;
  bool _syncingStaff = false;
  bool _syncingMealTypes = false;
  bool _syncingDownloadBioData = false;
  bool _syncingVisitors = false;
  bool _syncingContractorStaff = false;
  bool _syncingDependents = false;
  bool _syncingShifts = false;
  bool _syncingDepartments = false;
  bool _syncingCards = false;
  bool _syncingAllDownload = false;

  int get _totalUploadPending =>
      _unsyncedOrders + _unsyncedFunctionOrders + _unsyncedBioData;
  int get _totalLocalRecords =>
      _staffCount +
      _mealTypeCount +
      _bioDataCount +
      _visitorCount +
      _contractorStaffCount +
      _dependentCount +
      _shiftCount +
      _cardCount +
      _departmentCount;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
    _uploadService = getIt<LocalToRemoteSyncService>();
    _downloadService = getIt<RemoteToLocalSyncService>();
    _scheduler = getIt<SyncScheduler>();
    _pushScheduler = getIt<PushScheduler>();
    _db = getIt<AppDatabase>();
    _loadCounts();
    _loadUploadLastSync();
    _loadDownloadCounts();
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  // ── Upload counts ──────────────────────────────────────────

  Future<void> _loadCounts() async {
    final unsyncedOrders = await _db.countUnsyncedOrders();
    final unsyncedFunctionOrders = await _db.countUnsyncedFunctionOrders();
    final unsyncedBioData = await _db.countUnsyncedBioData();
    final failedOrders = await _db.countFailedOrders();
    final failedFunctionOrders = await _db.countFailedFunctionOrders();
    final failedBioData = await _db.countFailedBioData();
    if (mounted) {
      setState(() {
        _unsyncedOrders = unsyncedOrders;
        _unsyncedFunctionOrders = unsyncedFunctionOrders;
        _unsyncedBioData = unsyncedBioData;
        _failedOrders = failedOrders;
        _failedFunctionOrders = failedFunctionOrders;
        _failedBioData = failedBioData;
      });
    }
  }

  Future<void> _loadUploadLastSync() async {
    final lastSync = await _uploadService.lastSync;
    if (mounted) setState(() => _uploadLastSync = lastSync);
  }

  // ── Download counts ────────────────────────────────────────

  Future<void> _loadDownloadCounts() async {
    final staffCount = await _db.countStaff();
    final mealTypeCount = await _db.countMealTypes();
    final bioDataCount = await _db.countBioData();
    final visitorCount = await _db.countVisitors();
    final contractorStaffCount = await _db.countContractorStaff();
    final dependentCount = await _db.countDependents();
    final shiftCount = await _db.countShifts();
    final cardCount = await _db.countCards();
    final departmentCount = await _db.countDepartments();
    if (mounted) {
      setState(() {
        _staffCount = staffCount;
        _mealTypeCount = mealTypeCount;
        _bioDataCount = bioDataCount;
        _visitorCount = visitorCount;
        _contractorStaffCount = contractorStaffCount;
        _dependentCount = dependentCount;
        _shiftCount = shiftCount;
        _cardCount = cardCount;
        _departmentCount = departmentCount;
      });
    }
  }

  // ── Upload actions ─────────────────────────────────────────

  Future<void> _syncOrders() async {
    setState(() => _syncingOrders = true);
    try {
      final result = await _uploadService.syncSingleOrders();
      if (mounted) _showResultSnackBar(result, 'Orders');
    } finally {
      if (mounted) {
        setState(() => _syncingOrders = false);
        await _loadCounts();
        await _loadUploadLastSync();
      }
    }
  }

  Future<void> _syncFunctionOrders() async {
    setState(() => _syncingFunctionOrders = true);
    try {
      final result = await _uploadService.syncFunctionOrders();
      if (mounted) _showResultSnackBar(result, 'Function Vouchers');
    } finally {
      if (mounted) {
        setState(() => _syncingFunctionOrders = false);
        await _loadCounts();
        await _loadUploadLastSync();
      }
    }
  }

  Future<void> _syncBioDataUpload() async {
    setState(() => _syncingBioData = true);
    try {
      final result = await _uploadService.syncBioData();
      if (mounted) _showResultSnackBar(result, 'BioData');
    } finally {
      if (mounted) {
        setState(() => _syncingBioData = false);
        await _loadCounts();
        await _loadUploadLastSync();
      }
    }
  }

  Future<void> _syncAllUpload() async {
    setState(() => _syncingAllUpload = true);
    try {
      final result = await _uploadService.syncAll();
      if (mounted) _showResultSnackBar(result, 'All data');
    } finally {
      if (mounted) {
        setState(() => _syncingAllUpload = false);
        await _loadCounts();
        await _loadUploadLastSync();
      }
    }
  }

  Future<void> _retryFailedOrders() async {
    setState(() => _retryingFailedOrders = true);
    try {
      final result = await _uploadService.retryFailedOrders();
      if (mounted) _showResultSnackBar(result, 'Failed vouchers');
    } finally {
      if (mounted) {
        setState(() => _retryingFailedOrders = false);
        await _loadCounts();
        await _loadUploadLastSync();
      }
    }
  }

  Future<void> _retryFailedFunctionOrders() async {
    setState(() => _retryingFailedFunctionOrders = true);
    try {
      final result = await _uploadService.retryFailedFunctionOrders();
      if (mounted) {
        _showResultSnackBar(result, 'Failed function vouchers');
      }
    } finally {
      if (mounted) {
        setState(() => _retryingFailedFunctionOrders = false);
        await _loadCounts();
        await _loadUploadLastSync();
      }
    }
  }

  Future<void> _retryFailedBioData() async {
    setState(() => _retryingFailedBioData = true);
    try {
      final result = await _uploadService.retryFailedBioData();
      if (mounted) _showResultSnackBar(result, 'Failed BioData');
    } finally {
      if (mounted) {
        setState(() => _retryingFailedBioData = false);
        await _loadCounts();
        await _loadUploadLastSync();
      }
    }
  }

  // ── Download actions ───────────────────────────────────────

  Future<void> _syncDownload(
    String label,
    Future<bool> Function() fn,
    void Function(bool) setBusy,
  ) async {
    setState(() => setBusy(true));
    try {
      if (!await _downloadService.isOnline) {
        if (mounted) {
          _showDownloadSnackBar('No internet connection', ok: false);
        }
        return;
      }
      final ok = await fn();
      if (mounted) {
        _showDownloadSnackBar(
          ok ? '$label synced' : '$label failed — check connection or logs',
          ok: ok,
        );
      }
    } catch (e) {
      if (mounted) _showDownloadSnackBar('$label failed: $e', ok: false);
    } finally {
      if (mounted) {
        setState(() => setBusy(false));
        await _loadDownloadCounts();
      }
    }
  }

  Future<void> _syncAllDownload() async {
    setState(() {
      _syncingStaff = true;
      _syncingMealTypes = true;
      _syncingDownloadBioData = true;
      _syncingVisitors = true;
      _syncingContractorStaff = true;
      _syncingDependents = true;
      _syncingShifts = true;
      _syncingDepartments = true;
      _syncingCards = true;
      _syncingAllDownload = true;
    });
    try {
      if (!await _downloadService.isOnline) {
        if (mounted) _showDownloadSnackBar('No internet connection', ok: false);
        return;
      }
      await _downloadService.syncAll(background: false);
      if (mounted) _showDownloadSnackBar('All data synced');
    } catch (e) {
      if (mounted) _showDownloadSnackBar('Sync failed: $e', ok: false);
    } finally {
      if (mounted) {
        setState(() {
          _syncingStaff = false;
          _syncingMealTypes = false;
          _syncingDownloadBioData = false;
          _syncingVisitors = false;
          _syncingContractorStaff = false;
          _syncingDependents = false;
          _syncingShifts = false;
          _syncingDepartments = false;
          _syncingCards = false;
          _syncingAllDownload = false;
        });
        await _loadDownloadCounts();
      }
    }
  }

  // ── Feedback ───────────────────────────────────────────────

  void _showResultSnackBar(SyncResult result, String label) {
    final total = result.pushed.values.fold<int>(0, (s, v) => s + v);
    final ok = result.errors.isEmpty;
    final extra = result.errors.length > 1
        ? ' (+${result.errors.length - 1} more)'
        : '';
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(
          ok ? '$label: $total pushed' : '${result.errors.first}$extra',
        ),
        backgroundColor: ok ? Colors.green : Colors.red,
        duration: const Duration(seconds: 2),
      ),
    );
  }

  void _showDownloadSnackBar(String msg, {bool ok = true}) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(msg),
        backgroundColor: ok ? Colors.green : Colors.red,
        duration: const Duration(seconds: 2),
      ),
    );
  }

  // ── View order modals ──────────────────────────────────────

  Future<void> _viewUnsyncedOrders() async {
    final orders = await _db.getUnsyncedOrders();
    if (!mounted) return;
    await _showOrdersSheet(title: 'Pending Orders', orders: orders);
  }

  Future<void> _viewFailedOrders() async {
    final orders = await _db.getFailedOrders();
    if (!mounted) return;
    await _showOrdersSheet(
      title: 'Failed Orders',
      orders: orders,
      showError: true,
    );
  }

  Future<void> _showOrdersSheet({
    required String title,
    required List<Order> orders,
    bool showError = false,
  }) async {
    final staff = await _db.getAllStaff();
    final visitors = await _db.getAllVisitors();
    final dependents = await _db.getAllDependents();
    final contractors = await _db.getAllContractorStaff();
    String entityName(int id, String employeeType) {
      switch (employeeType) {
        case 'visitor':
          final v = visitors.where((e) => e.id == id).firstOrNull;
          return v?.name ?? id.toString();
        case 'dependent':
          final d = dependents.where((e) => e.id == id).firstOrNull;
          return d?.fullname ?? id.toString();
        case 'contractor':
          final c = contractors.where((e) => e.id == id).firstOrNull;
          return c?.name ?? id.toString();
        default:
          final s = staff.where((e) => e.id == id).firstOrNull;
          return s != null ? '${s.firstName} ${s.lastName}' : id.toString();
      }
    }

    if (!mounted) return;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.6,
        maxChildSize: 0.9,
        builder: (_, scrollCtrl) => Column(
          children: [
            const SizedBox(height: 8),
            Container(
              width: 40,
              height: 4,
              decoration: BoxDecoration(
                color: Colors.grey.shade300,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              title,
              style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            Text(
              '${orders.length} orders',
              style: TextStyle(fontSize: 13, color: Colors.grey.shade600),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: orders.isEmpty
                  ? Center(
                      child: Text(
                        showError
                            ? 'No failed orders'
                            : 'No pending orders',
                      ),
                    )
                  : ListView.separated(
                      controller: scrollCtrl,
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      itemCount: orders.length,
                      separatorBuilder: (_, _) => const Divider(height: 1),
                      itemBuilder: (_, i) {
                        final o = orders[i];
                        final hasError =
                            showError && o.lastSyncError != null;
                        return ListTile(
                          dense: true,
                          isThreeLine: hasError,
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 4,
                            vertical: 4,
                          ),
                          leading: CircleAvatar(
                            radius: 18,
                            backgroundColor: Colors.orange.withOpacity(0.1),
                            child: const Icon(
                              Icons.receipt_long,
                              size: 18,
                              color: Colors.orange,
                            ),
                          ),
                          title: Text(
                            o.orderCode,
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                          subtitle: Text(
                            '${o.mealType} · ${o.groupCount} item${o.groupCount != 1 ? 's' : ''} · ${entityName(o.orderedById, o.employeeType)}'
                            '${hasError ? '\n${o.lastSyncError}' : ''}',
                            style: const TextStyle(fontSize: 12),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }

  // ── Failed function orders / bio-data modals ───────────────

  Future<void> _viewFailedFunctionOrders() async {
    final orders = await _db.getFailedFunctionOrders();
    if (!mounted) return;
    _showSimpleListSheet(
      title: 'Failed Function Vouchers',
      emptyText: 'No failed function vouchers',
      rows: orders
          .map(
            (o) => (
              title: o.orderCode,
              subtitle:
                  '${o.mealType} · qty ${o.quantity}'
                  '${o.lastSyncError != null ? '\n${o.lastSyncError}' : ''}',
            ),
          )
          .toList(),
    );
  }

  Future<void> _viewFailedBioData() async {
    final entries = await _db.getFailedBioData();
    if (!mounted) return;
    _showSimpleListSheet(
      title: 'Failed BioData',
      emptyText: 'No failed BioData',
      rows: entries
          .map(
            (e) => (
              title: 'Template #${e.id}',
              subtitle:
                  '${e.finger}'
                  '${e.lastSyncError != null ? '\n${e.lastSyncError}' : ''}',
            ),
          )
          .toList(),
    );
  }

  void _showSimpleListSheet({
    required String title,
    required String emptyText,
    required List<({String title, String subtitle})> rows,
  }) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.6,
        maxChildSize: 0.9,
        builder: (_, scrollCtrl) => Column(
          children: [
            const SizedBox(height: 8),
            Container(
              width: 40,
              height: 4,
              decoration: BoxDecoration(
                color: Colors.grey.shade300,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              title,
              style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            Text(
              '${rows.length} records',
              style: TextStyle(fontSize: 13, color: Colors.grey.shade600),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: rows.isEmpty
                  ? Center(child: Text(emptyText))
                  : ListView.separated(
                      controller: scrollCtrl,
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      itemCount: rows.length,
                      separatorBuilder: (_, _) => const Divider(height: 1),
                      itemBuilder: (_, i) => ListTile(
                        dense: true,
                        title: Text(
                          rows[i].title,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        subtitle: Text(
                          rows[i].subtitle,
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  // ── Build ──────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(
        backgroundColor: cs.primary,
        foregroundColor: cs.onPrimary,
        title: const Text('Data Sync'),
        leading: BackButton(color: Colors.white),
        centerTitle: true,
        bottom: TabBar(
          controller: _tabController,
          indicatorColor: Colors.white,
          labelColor: Colors.white,
          unselectedLabelColor: cs.onPrimary.withOpacity(0.6),
          labelStyle: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
          ),
          tabs: const [
            Tab(icon: Icon(Icons.upload_rounded), text: 'Upload to Server'),
            Tab(
              icon: Icon(Icons.download_rounded),
              text: 'Download from Server',
            ),
          ],
        ),
      ),
      body: Column(
        children: [
          _buildSchedulerStatus(context, cs),
          Expanded(
            child: TabBarView(
              controller: _tabController,
              children: [_buildUploadTab(cs), _buildDownloadTab(cs)],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSchedulerStatus(BuildContext context, ColorScheme cs) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        _pushScheduler.snapshot,
        _scheduler.snapshot,
      ]),
      builder: (context, _) {
        final push = _pushScheduler.snapshot.value;
        final pull = _scheduler.snapshot.value;
        final busy = push.isSyncing || pull.isSyncing;
        final error = pull.lastError ?? push.lastError;

        late final IconData icon;
        late final Color color;
        late final String label;

        if (busy) {
          icon = Icons.sync;
          color = cs.primary;
          label = push.isSyncing && pull.isSyncing
              ? 'Uploading and downloading…'
              : push.isSyncing
                  ? 'Uploading pending work…'
                  : 'Downloading updates…';
        } else if (error != null) {
          icon = Icons.error_outline;
          color = const Color(0xFFB45309);
          label = 'Background sync issue: $error';
        } else if (pull.pullSkipped && pull.lastSyncedAt != null) {
          icon = Icons.cloud_done_outlined;
          color = const Color(0xFF2E7D32);
          label =
              'Up to date (checked ${DateFormat('hh:mm a').format(pull.lastSyncedAt!)})';
        } else if (pull.lastSyncedAt != null || push.lastSyncedAt != null) {
          icon = Icons.cloud_done_outlined;
          color = const Color(0xFF2E7D32);
          final parts = <String>[];
          if (push.lastSyncedAt != null) {
            parts.add('upload ${DateFormat('hh:mm a').format(push.lastSyncedAt!)}');
          }
          if (pull.lastSyncedAt != null) {
            parts.add(
              'download ${DateFormat('hh:mm a').format(pull.lastSyncedAt!)}',
            );
          }
          label = 'Last sync: ${parts.join(' · ')}';
        } else {
          icon = Icons.cloud_queue;
          color = cs.onSurfaceVariant;
          label = 'Background sync has not run yet';
        }

        return Material(
          color: color.withOpacity(0.08),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              children: [
                Icon(icon, size: 18, color: color),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    label,
                    style: TextStyle(fontSize: 13, color: color),
                  ),
                ),
                TextButton(
                  onPressed: busy
                      ? null
                      : () async {
                          await _pushScheduler.runNow();
                          await _scheduler.runNow();
                          await _loadCounts();
                          await _loadDownloadCounts();
                        },
                  child: const Text('Sync Now'),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  // ── Upload tab ─────────────────────────────────────────────

  Widget _buildUploadTab(ColorScheme cs) {
    final lastSyncStr = _uploadLastSync != null
        ? DateFormat('dd MMM yyyy, hh:mm a').format(_uploadLastSync!)
        : 'Never';
    final accent = const Color(0xFF1565C0); // blue

    return RefreshIndicator(
      onRefresh: () async {
        await _loadCounts();
        await _loadUploadLastSync();
      },
      child: ListView(
        padding: const EdgeInsets.all(16),
        physics: const AlwaysScrollableScrollPhysics(),
        children: [
          _buildSummaryHeader(
            cs,
            _totalUploadPending > 0
                ? '$_totalUploadPending pending item${_totalUploadPending != 1 ? 's' : ''}'
                : 'Everything is up to date',
            accent: accent,
          ),
          const SizedBox(height: 20),

          _sectionHeader('Pending Upload'),
          const SizedBox(height: 10),
          _SyncStatCard(
            icon: Icons.receipt_long_outlined,
            label: 'Vouchers',
            count: _unsyncedOrders,
            syncing: _syncingOrders,
            onSync:
                _unsyncedOrders > 0 && !_syncingAllUpload ? _syncOrders : null,
            onView: _unsyncedOrders > 0 ? _viewUnsyncedOrders : null,
          ),
          const SizedBox(height: 12),
          _SyncStatCard(
            icon: Icons.event_available_outlined,
            label: 'Function Vouchers',
            count: _unsyncedFunctionOrders,
            syncing: _syncingFunctionOrders,
            onSync: _unsyncedFunctionOrders > 0 && !_syncingAllUpload
                ? _syncFunctionOrders
                : null,
            onView: null,
          ),
          const SizedBox(height: 12),
          _SyncStatCard(
            icon: Icons.fingerprint,
            label: 'BioData',
            count: _unsyncedBioData,
            syncing: _syncingBioData,
            onSync:
                _unsyncedBioData > 0 && !_syncingAllUpload ? _syncBioDataUpload : null,
            onView: null,
          ),

          if (_failedOrders > 0 ||
              _failedFunctionOrders > 0 ||
              _failedBioData > 0) ...[
            const SizedBox(height: 24),
            _sectionHeader('Failed Uploads'),
            const SizedBox(height: 10),
            if (_failedOrders > 0) ...[
              _SyncStatCard(
                icon: Icons.error_outline,
                label: 'Failed Vouchers',
                count: _failedOrders,
                syncing: _retryingFailedOrders,
                syncLabel: 'Retry',
                onSync: _retryingFailedOrders ? null : _retryFailedOrders,
                onView: _viewFailedOrders,
              ),
              const SizedBox(height: 12),
            ],
            if (_failedFunctionOrders > 0) ...[
              _SyncStatCard(
                icon: Icons.event_busy_outlined,
                label: 'Failed Function Vouchers',
                count: _failedFunctionOrders,
                syncing: _retryingFailedFunctionOrders,
                syncLabel: 'Retry',
                onSync: _retryingFailedFunctionOrders
                    ? null
                    : _retryFailedFunctionOrders,
                onView: _viewFailedFunctionOrders,
              ),
              const SizedBox(height: 12),
            ],
            if (_failedBioData > 0)
              _SyncStatCard(
                icon: Icons.fingerprint,
                label: 'Failed BioData',
                count: _failedBioData,
                syncing: _retryingFailedBioData,
                syncLabel: 'Retry',
                onSync: _retryingFailedBioData ? null : _retryFailedBioData,
                onView: _viewFailedBioData,
              ),
          ],

          const SizedBox(height: 24),
          _sectionHeader('Last Upload'),
          const SizedBox(height: 10),
          _lastSyncInfo(cs, lastSyncStr, accent: accent),

          const SizedBox(height: 28),
          _primaryButton(
            onPressed:
                _syncingAllUpload ||
                    _syncingOrders ||
                    _syncingFunctionOrders ||
                    _syncingBioData
                ? null
                : _syncAllUpload,
            loading: _syncingAllUpload,
            label: 'Upload All',
            accent: AppColors.gold900,
          ),
          const SizedBox(height: 32),
        ],
      ),
    );
  }

  // ── Download tab ───────────────────────────────────────────

  Widget _buildDownloadTab(ColorScheme cs) {
    final accent = const Color(0xFF00695C); // teal

    return RefreshIndicator(
      onRefresh: () async => _loadDownloadCounts(),
      child: ListView(
        padding: const EdgeInsets.all(16),
        physics: const AlwaysScrollableScrollPhysics(),
        children: [
          _buildSummaryHeader(
            cs,
            '$_totalLocalRecords local records',
            accent: accent,
          ),
          const SizedBox(height: 20),

          _sectionHeader('Fetch from Remote'),
          const SizedBox(height: 10),
          _SyncStatCard(
            icon: Icons.people_outline,
            label: 'Staff',
            count: _staffCount,
            syncing: _syncingStaff,
            onSync: () => _syncDownload(
              'Staff',
              _downloadService.syncStaffOnly,
              (v) => _syncingStaff = v,
            ),
            onView: null,
          ),
          const SizedBox(height: 10),
          _SyncStatCard(
            icon: Icons.restaurant_menu,
            label: 'MealTypes',
            count: _mealTypeCount,
            syncing: _syncingMealTypes,
            onSync: () => _syncDownload(
              'Meal types',
              _downloadService.syncMealTypesOnly,
              (v) => _syncingMealTypes = v,
            ),
            onView: null,
          ),
          const SizedBox(height: 10),
          _SyncStatCard(
            icon: Icons.fingerprint,
            label: 'BioData',
            count: _bioDataCount,
            syncing: _syncingDownloadBioData,
            onSync: () => _syncDownload(
              'BioData',
              _downloadService.syncBioDataOnly,
              (v) => _syncingDownloadBioData = v,
            ),
            onView: null,
          ),
          const SizedBox(height: 10),
          _SyncStatCard(
            icon: Icons.person_add_outlined,
            label: 'Visitors',
            count: _visitorCount,
            syncing: _syncingVisitors,
            onSync: () => _syncDownload(
              'Visitors',
              _downloadService.syncVisitorsOnly,
              (v) => _syncingVisitors = v,
            ),
            onView: null,
          ),
          const SizedBox(height: 10),
          _SyncStatCard(
            icon: Icons.engineering_outlined,
            label: 'Contractor Staff',
            count: _contractorStaffCount,
            syncing: _syncingContractorStaff,
            onSync: () => _syncDownload(
              'Contractor staff',
              _downloadService.syncContractorStaffOnly,
              (v) => _syncingContractorStaff = v,
            ),
            onView: null,
          ),
          const SizedBox(height: 10),
          _SyncStatCard(
            icon: Icons.family_restroom,
            label: 'Dependents',
            count: _dependentCount,
            syncing: _syncingDependents,
            onSync: () => _syncDownload(
              'Dependents',
              _downloadService.syncDependentsOnly,
              (v) => _syncingDependents = v,
            ),
            onView: null,
          ),
          const SizedBox(height: 10),
          _SyncStatCard(
            icon: Icons.schedule,
            label: 'Shifts',
            count: _shiftCount,
            syncing: _syncingShifts,
            onSync: () => _syncDownload(
              'Shifts',
              _downloadService.syncShiftsOnly,
              (v) => _syncingShifts = v,
            ),
            onView: null,
          ),
          const SizedBox(height: 10),
          _SyncStatCard(
            icon: Icons.business_outlined,
            label: 'Departments',
            count: _departmentCount,
            syncing: _syncingDepartments,
            onSync: () => _syncDownload(
              'Departments',
              _downloadService.syncDepartmentsOnly,
              (v) => _syncingDepartments = v,
            ),
            onView: null,
          ),
          const SizedBox(height: 10),
          _SyncStatCard(
            icon: Icons.nfc,
            label: 'NFC Cards',
            count: _cardCount,
            syncing: _syncingCards,
            onSync: () => _syncDownload(
              'NFC Cards',
              _downloadService.syncCardsOnly,
              (v) => _syncingCards = v,
            ),
            onView: null,
          ),

          const SizedBox(height: 28),
          _primaryButton(
            onPressed:
                _syncingStaff ||
                    _syncingMealTypes ||
                    _syncingDownloadBioData ||
                    _syncingVisitors ||
                    _syncingContractorStaff ||
                    _syncingDependents ||
                    _syncingShifts ||
                    _syncingDepartments ||
                    _syncingCards ||
                    _syncingAllDownload
                ? null
                : _syncAllDownload,
            loading: _syncingAllDownload,
            label: 'Download All',

            accent: AppColors.gold900,
          ),
          const SizedBox(height: 32),
        ],
      ),
    );
  }

  // ── Shared widgets ─────────────────────────────────────────

  Widget _buildSummaryHeader(ColorScheme cs, String subtitle, {Color? accent}) {
    final color = accent ?? cs.primary;
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [color.withOpacity(0.85), color],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(16),
        boxShadow: [
          BoxShadow(
            color: color.withOpacity(0.3),
            blurRadius: 12,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Data Synchronization',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  subtitle,
                  style: TextStyle(color: Colors.white, fontSize: 13),
                ),
              ],
            ),
          ),
          Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              color: cs.onPrimary.withOpacity(0.2),
              borderRadius: BorderRadius.circular(14),
            ),
            child: const Icon(
              Icons.sync_rounded,
              color: Colors.white,
              size: 28,
            ),
          ),
        ],
      ),
    );
  }

  Widget _sectionHeader(String text) {
    return Padding(
      padding: const EdgeInsets.only(left: 4),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w600,
          color: Theme.of(context).colorScheme.onSurface.withOpacity(0.5),
          letterSpacing: 0.5,
        ),
      ),
    );
  }

  Widget _lastSyncInfo(ColorScheme cs, String lastSyncStr, {Color? accent}) {
    final color = accent ?? cs.primary;
    return Container(
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.outlineVariant.withOpacity(0.4)),
      ),
      padding: const EdgeInsets.all(16),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: color.withOpacity(0.1),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(Icons.history_rounded, size: 20, color: color),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Last Upload',
                  style: TextStyle(
                    fontSize: 13,
                    color: cs.onSurface.withOpacity(0.6),
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  lastSyncStr,
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 15,
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            onPressed: () async => _loadUploadLastSync(),
            icon: Icon(Icons.refresh_rounded, color: cs.primary),
            tooltip: 'Refresh',
          ),
        ],
      ),
    );
  }

  Widget _primaryButton({
    required VoidCallback? onPressed,
    required bool loading,
    required String label,
    Color? accent,
  }) {
    final color = accent ?? const Color.fromARGB(255, 251, 160, 2);
    return SizedBox(
      width: double.infinity,
      height: 60,
      child: PrimaryButton(
        onPressed: onPressed,
        color: color,
        label: loading
            ? Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.5,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Text(
                    'Syncing...',
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                      fontSize: 16,
                    ),
                  ),
                ],
              )
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.sync_rounded, color: Colors.white, size: 22),
                  const SizedBox(width: 10),
                  Text(
                    label,
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                      fontSize: 16,
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}

// ── Reusable sync stat card ──────────────────────────────────

class _SyncStatCard extends StatelessWidget {
  final IconData icon;
  final String label;
  final int count;
  final bool syncing;
  final String syncLabel;
  final VoidCallback? onSync;
  final VoidCallback? onView;

  const _SyncStatCard({
    required this.icon,
    required this.label,
    required this.count,
    required this.syncing,
    this.syncLabel = 'Sync',
    this.onSync,
    this.onView,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final hasData = count > 0;
    final accentColor = hasData ? Colors.orange : Colors.green;

    return Container(
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: accentColor.withOpacity(hasData ? 0.4 : 0.3),
          width: 1.5,
        ),
        boxShadow: [
          BoxShadow(
            color: accentColor.withOpacity(0.06),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: accentColor.withOpacity(0.1),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(icon, color: accentColor, size: 22),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label,
                      style: const TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 15,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      hasData ? '$count records' : 'Up to date',
                      style: TextStyle(
                        fontSize: 13,
                        color: accentColor,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
              if (hasData)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: accentColor.withOpacity(0.12),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Text(
                    '$count',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: accentColor,
                    ),
                  ),
                ),
              if (!hasData)
                Icon(Icons.check_circle, size: 22, color: accentColor),
            ],
          ),
          if (onSync != null || onView != null) ...[
            const SizedBox(height: 14),
            Row(
              children: [
                if (onView != null) ...[
                  Expanded(
                    child: SizedBox(
                      height: 38,
                      child: OutlinedButton.icon(
                        onPressed: onView,
                        icon: const Icon(Icons.visibility_outlined, size: 16),
                        label: const Text(
                          'View',
                          style: TextStyle(fontSize: 13),
                        ),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: accentColor,
                          side: BorderSide(color: accentColor.withOpacity(0.5)),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                ],
                if (onSync != null)
                  Expanded(
                    child: SizedBox(
                      height: 38,
                      child: ElevatedButton.icon(
                        onPressed: syncing ? null : onSync,
                        icon: syncing
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              )
                            : const Icon(
                                Icons.sync_rounded,
                                size: 16,
                                color: Colors.white,
                              ),
                        label: syncing
                            ? const SizedBox.shrink()
                            : Text(
                                syncLabel,
                                style: const TextStyle(
                                  fontSize: 13,
                                  color: Colors.white,
                                ),
                              ),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: accentColor,
                          foregroundColor: Colors.white,
                          elevation: 0,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
