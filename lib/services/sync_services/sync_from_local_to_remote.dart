import 'dart:convert';
import 'package:agc_canteen/core/network/api_exceptions_util.dart';
import 'package:agc_canteen/models/sync.model.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:agc_canteen/core/utils/app_log.dart';
import 'package:logger/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../database/app_database.dart';
import '../auth/admin_auth_service.dart';
import '../../core/di/injection_container.dart';
import '../../core/network/network_api_dio.dart';
import '../../core/network/server_health.dart';
import 'sync_mutex.dart';

class LocalToRemoteSyncService {
  final AppDatabase _db;
  final NetworkAPI _networkAPI;
  final Connectivity _connectivity;
  final Logger _logger;

  /// Serialises bio-data writes against the download service, which upserts and
  /// deletes the same rows. Injected as a shared instance in production.
  final SyncMutex _bioDataLock;

  static const _lastSyncKey = 'last_sync_timestamp';
  static const _orderUploadBatchSize = 50;

  Future<SyncResult>? _syncOrdersInFlight;
  Future<SyncResult>? _syncBioInFlight;
  Future<SyncResult>? _syncFunctionOrdersInFlight;
  Future<SyncResult>? _syncAllInFlight;

  /// Whether the in-flight run already includes parked/exhausted rows. A manual
  /// retry must not silently reuse a background run that skipped them.
  bool _syncOrdersInFlightIncludesExhausted = false;
  bool _syncBioInFlightIncludesExhausted = false;
  bool _syncFunctionOrdersInFlightIncludesExhausted = false;
  bool _syncAllInFlightIncludesExhausted = false;

  /// Advisory server reachability probe used before an operator-requested retry.
  /// Injected so tests can run without touching the network.
  final Future<ServerStatus> Function() _serverHealthCheck;

  LocalToRemoteSyncService({
    required AppDatabase db,
    required NetworkAPI networkAPI,
    Connectivity? connectivity,
    Logger? logger,
    SyncMutex? bioDataLock,
    Future<ServerStatus> Function()? serverHealthCheck,
  }) : _db = db,
       _networkAPI = networkAPI,
       _connectivity = connectivity ?? Connectivity(),
       _logger = logger ?? createAppLogger(),
       _bioDataLock = bioDataLock ?? SyncMutex(),
       _serverHealthCheck = serverHealthCheck ?? ServerHealth.check;

  Future<DateTime?> get lastSync async {
    final prefs = await SharedPreferences.getInstance();
    final timestamp = prefs.getString(_lastSyncKey);
    return timestamp != null ? DateTime.tryParse(timestamp) : null;
  }

  Future<void> _saveLastSync() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_lastSyncKey, DateTime.now().toIso8601String());
  }

  Future<bool> get isOnline async {
    final results = await _connectivity.checkConnectivity();
    return results.contains(ConnectivityResult.mobile) ||
        results.contains(ConnectivityResult.wifi) ||
        results.contains(ConnectivityResult.ethernet);
  }

  /// Runs all local-to-remote sync functions.
  ///
  /// Single-flight: the periodic scheduler, manual Sync screen and post-write
  /// triggers can all call this at once, and overlapping runs would re-push the
  /// same pending rows. Concurrent callers share the run in flight, except that
  /// a broader [includeExhausted] request waits for the current run and then
  /// performs its own pass so parked rows are not skipped.
  Future<SyncResult> syncAll({bool includeExhausted = false}) {
    final inFlight = _syncAllInFlight;
    if (inFlight != null) {
      if (!includeExhausted || _syncAllInFlightIncludesExhausted) {
        return inFlight;
      }
      return inFlight.then((_) => syncAll(includeExhausted: true));
    }
    _syncAllInFlightIncludesExhausted = includeExhausted;
    return _syncAllInFlight =
        _syncAllImpl(includeExhausted: includeExhausted).whenComplete(() {
      _syncAllInFlight = null;
      _syncAllInFlightIncludesExhausted = false;
    });
  }

  Future<SyncResult> _syncAllImpl({required bool includeExhausted}) async {
    final pushed = <String, int>{};
    final errors = <String>[];

    if (!await isOnline) {
      return SyncResult(
        pushed: pushed,
        pulled: {},
        errors: ['No internet connection'],
      );
    }

    try {
      final orderResult = await syncSingleOrders(
        includeExhausted: includeExhausted,
      );
      pushed.addAll(orderResult.pushed);
      errors.addAll(orderResult.errors);

      final bioResult = await syncBioData(includeExhausted: includeExhausted);
      pushed.addAll(bioResult.pushed);
      errors.addAll(bioResult.errors);

      final functionOrderResult = await syncFunctionOrders(
        includeExhausted: includeExhausted,
      );
      pushed.addAll(functionOrderResult.pushed);
      errors.addAll(functionOrderResult.errors);

      await _saveLastSync();
    } catch (e) {
      errors.add(e.toString());
    }

    return SyncResult(pushed: pushed, pulled: {}, errors: errors);
  }

  /// Gate for operator-requested retries: never re-arm or touch the server
  /// without internet, and skip the attempt while the API itself is unreachable
  /// so a server outage does not burn through the retry budget.
  Future<SyncResult?> _retryGate() async {
    if (!await isOnline) {
      return const SyncResult(
        pushed: <String, int>{},
        pulled: <String, int>{},
        errors: ['No internet connection'],
      );
    }
    final status = await _serverHealthCheck();
    if (status != ServerStatus.ok) {
      return SyncResult(
        pushed: const <String, int>{},
        pulled: const <String, int>{},
        errors: ['Server unreachable (${status.name})'],
      );
    }
    return null;
  }

  /// Re-arms parked orders and pushes them immediately. Only runs while online
  /// and the server is reachable.
  Future<SyncResult> retryFailedOrders() async {
    final gate = await _retryGate();
    if (gate != null) return gate;
    await _db.rearmFailedOrders();
    return syncSingleOrders(includeExhausted: true);
  }

  /// Re-arms parked function orders and pushes them immediately.
  Future<SyncResult> retryFailedFunctionOrders() async {
    final gate = await _retryGate();
    if (gate != null) return gate;
    await _db.rearmFailedFunctionOrders();
    return syncFunctionOrders(includeExhausted: true);
  }

  /// Re-arms parked bio-data rows and pushes them immediately.
  Future<SyncResult> retryFailedBioData() async {
    final gate = await _retryGate();
    if (gate != null) return gate;
    await _db.rearmFailedBioData();
    return syncBioData(includeExhausted: true);
  }

  Future<SyncResult> syncSingleOrders({bool includeExhausted = false}) {
    final inFlight = _syncOrdersInFlight;
    if (inFlight != null) {
      if (!includeExhausted || _syncOrdersInFlightIncludesExhausted) {
        return inFlight;
      }
      return inFlight.then((_) => syncSingleOrders(includeExhausted: true));
    }
    _syncOrdersInFlightIncludesExhausted = includeExhausted;
    return _syncOrdersInFlight = _syncSingleOrdersImpl(
      includeExhausted: includeExhausted,
    ).whenComplete(() {
      _syncOrdersInFlight = null;
      _syncOrdersInFlightIncludesExhausted = false;
    });
  }

  /// Pushes function orders. Mirrors [syncSingleOrders]: batch first, then fall
  /// back to per-row pushes so one rejected order cannot block the batch.
  ///
  /// The uuid is the server's idempotency key, so a retried batch is safe.
  Future<SyncResult> syncFunctionOrders({bool includeExhausted = false}) {
    final inFlight = _syncFunctionOrdersInFlight;
    if (inFlight != null) {
      if (!includeExhausted || _syncFunctionOrdersInFlightIncludesExhausted) {
        return inFlight;
      }
      return inFlight.then(
        (_) => syncFunctionOrders(includeExhausted: true),
      );
    }
    _syncFunctionOrdersInFlightIncludesExhausted = includeExhausted;
    return _syncFunctionOrdersInFlight = _syncFunctionOrdersImpl(
      includeExhausted: includeExhausted,
    ).whenComplete(() {
      _syncFunctionOrdersInFlight = null;
      _syncFunctionOrdersInFlightIncludesExhausted = false;
    });
  }

  Future<SyncResult> _syncFunctionOrdersImpl({
    required bool includeExhausted,
  }) async {
    final pushed = <String, int>{};
    final pulled = <String, int>{};
    final errors = <String>[];

    if (!await isOnline) {
      return SyncResult(
        pushed: pushed,
        pulled: pulled,
        errors: ['No internet connection'],
      );
    }

    try {
      final orders = await _db.getUnsyncedFunctionOrders(
        includeExhausted: includeExhausted,
      );
      if (orders.isEmpty) {
        return SyncResult(pushed: pushed, pulled: pulled, errors: errors);
      }

      final posDevices = await _db.getAllPosDevices();
      final posId = posDevices.firstOrNull?.id;
      final kitchenId = posDevices.firstOrNull?.kitchenId;
      final mealTypeByName = {
        for (final t in await _db.getAllMealTypes()) t.name.toLowerCase(): t.id,
      };

      final payloads = <Map<String, dynamic>>[];
      final rows = <FunctionOrder>[];

      for (final order in orders) {
        final isGuest = order.isGuest;
        final mealTypeId = mealTypeByName[order.mealType.toLowerCase()];

        // Registered vouchers need a resolvable meal type + POS/kitchen; guest
        // vouchers are anonymous and carry no person or meal reference.
        if (!isGuest &&
            (mealTypeId == null || posId == null || kitchenId == null)) {
          _logger.w(
            'Skipping function order ${order.orderCode}: incomplete data',
          );
          errors.add(
            'Function order ${order.orderCode}: incomplete data, not synced',
          );
          await _db.markFunctionOrderFailed(
            order.id,
            error: 'Incomplete data (mealType/pos/kitchen)',
          );
          continue;
        }

        final payload = <String, dynamic>{
          'functionId': order.functionId,
          'uuid': order.uuid,
          'voucherCode': order.orderCode,
          'quantity': order.quantity,
          'description': order.description ?? '',
          'status': order.status,
          'createdAt': order.createdAt,
        };

        if (isGuest) {
          payload['isGuest'] = true;
          if (order.guestName != null) payload['guestName'] = order.guestName;
        } else {
          payload['employeeType'] = order.employeeType;
          payload['orderedBy'] = order.orderedById;
          payload['mealTypeId'] = mealTypeId;
          payload['kitchenId'] = kitchenId;
          payload['posProfileId'] = posId;
        }

        payloads.add(payload);
        rows.add(order);
      }

      if (payloads.isEmpty) {
        return SyncResult(pushed: pushed, pulled: pulled, errors: errors);
      }

      for (var i = 0; i < payloads.length; i += _orderUploadBatchSize) {
        final end = (i + _orderUploadBatchSize < payloads.length)
            ? i + _orderUploadBatchSize
            : payloads.length;
        final batchPayloads = payloads.sublist(i, end);
        final batchRows = rows.sublist(i, end);

        try {
          await _networkAPI.postData(
            '/hr/function-order/create-bulk',
            data: {'functionOrders': batchPayloads},
            builder: (data) => data,
          );
          for (final row in batchRows) {
            await _db.markFunctionOrderSynced(row.id);
          }
          pushed['functionOrders'] =
              (pushed['functionOrders'] ?? 0) + batchRows.length;
        } catch (e) {
          _logger.w(
            'Function order batch ${i ~/ _orderUploadBatchSize + 1} failed ($e) — retrying per order',
          );
          await _pushFunctionOrdersIndividually(
            batchPayloads,
            batchRows,
            pushed,
            errors,
          );
        }
      }
      await _saveLastSync();
    } catch (e) {
      errors.add(e.toString());
    }
    return SyncResult(pushed: pushed, pulled: pulled, errors: errors);
  }

  Future<void> _pushFunctionOrdersIndividually(
    List<Map<String, dynamic>> payloads,
    List<FunctionOrder> rows,
    Map<String, int> pushed,
    List<String> errors,
  ) async {
    for (var i = 0; i < payloads.length; i++) {
      final row = rows[i];
      try {
        await _networkAPI.postData(
          '/hr/function-order/create-bulk',
          data: {'functionOrders': [payloads[i]]},
          builder: (data) => data,
        );
        await _db.markFunctionOrderSynced(row.id);
        pushed['functionOrders'] = (pushed['functionOrders'] ?? 0) + 1;
      } on APIException catch (e) {
        _logger.w('Function order ${row.orderCode} rejected: ${e.message}');
        errors.add('Function order ${row.orderCode}: ${e.message}');
        await _db.markFunctionOrderFailed(row.id, error: e.message);
      } catch (e) {
        errors.add('Function order ${row.orderCode}: $e');
        await _db.markFunctionOrderFailed(row.id, error: e.toString());
      }
    }
  }

  Future<SyncResult> _syncSingleOrdersImpl({
    required bool includeExhausted,
  }) async {
    final pushed = <String, int>{};
    final pulled = <String, int>{};
    final errors = <String>[];

    if (!await isOnline) {
      return SyncResult(
        pushed: pushed,
        pulled: pulled,
        errors: ['No internet connection'],
      );
    }

    try {
      final orders = await _db.getUnsyncedOrders(
        includeExhausted: includeExhausted,
      );
      if (orders.isEmpty) {
        return SyncResult(pushed: pushed, pulled: pulled, errors: errors);
      }

      final posDevices = await _db.getAllPosDevices();
      final posId = posDevices.firstOrNull?.id;
      final kitchenId = posDevices.firstOrNull?.kitchenId;
      final mealTypeByName = {
        for (final t in await _db.getAllMealTypes()) t.name.toLowerCase(): t.id,
      };

      final List<Map<String, dynamic>> payloads = [];
      final List<Order> ordersToSync = [];
      for (final order in orders) {
        final payload = _buildSingleOrderPayload(
          order,
          posId: posId,
          kitchenId: kitchenId,
          mealTypeByName: mealTypeByName,
        );
        if (payload == null) {
          // Incomplete data (unresolved meal type, or no POS/kitchen) would make
          // the server reject the whole batch — isolate it instead.
          _logger.w(
            'Skipping order ${order.orderCode}: incomplete data (mealType/pos/kitchen)',
          );
          errors.add('Order ${order.orderCode}: incomplete data, not synced');
          await _db.markOrderFailed(
            order.id,
            error: 'Incomplete data (mealType/pos/kitchen)',
          );
          continue;
        }
        payloads.add(payload);
        ordersToSync.add(order);
      }

      if (payloads.isEmpty) {
        return SyncResult(pushed: pushed, pulled: pulled, errors: errors);
      }

      for (var i = 0; i < payloads.length; i += _orderUploadBatchSize) {
        final end = (i + _orderUploadBatchSize < payloads.length)
            ? i + _orderUploadBatchSize
            : payloads.length;
        final batchPayloads = payloads.sublist(i, end);
        final batchOrders = ordersToSync.sublist(i, end);

        try {
          await _networkAPI.postData(
            '/pos/order/create-bulk',
            data: {'orders': batchPayloads},
            builder: (data) {
              return data;
            },
          );
          for (final order in batchOrders) {
            await _db.markOrderSynced(order.id);
          }
          pushed['orders'] = (pushed['orders'] ?? 0) + batchOrders.length;
        } on APIException catch (e) {
          _logger.w('Bulk batch ${i ~/ _orderUploadBatchSize + 1} failed (${e.message}) — retrying per order');
          await _pushOrdersIndividually(batchPayloads, batchOrders, pushed, errors);
        } catch (e) {
          _logger.w('Bulk batch ${i ~/ _orderUploadBatchSize + 1} failed ($e) — retrying per order');
          await _pushOrdersIndividually(batchPayloads, batchOrders, pushed, errors);
        }
      }
      await _saveLastSync();
    } catch (e) {
      errors.add(e.toString());
    }
    return SyncResult(pushed: pushed, pulled: pulled, errors: errors);
  }

  /// Sends orders one-by-one. Used when a batch is rejected (e.g. 422) so a
  /// single bad order doesn't block the rest of the batch.
  Future<void> _pushOrdersIndividually(
    List<Map<String, dynamic>> payloads,
    List<Order> orders,
    Map<String, int> pushed,
    List<String> errors,
  ) async {
    for (var i = 0; i < payloads.length; i++) {
      final order = orders[i];
      try {
        await _networkAPI.postData(
          '/pos/order/create-bulk',
          data: {'orders': [payloads[i]]},
          builder: (data) {
            return data;
          },
        );
        await _db.markOrderSynced(order.id);
        pushed['orders'] = (pushed['orders'] ?? 0) + 1;
      } on APIException catch (e) {
        errors.add('Order ${order.orderCode}: ${e.message}');
        await _db.markOrderFailed(order.id, error: e.message);
      } catch (e) {
        errors.add('Order ${order.orderCode}: $e');
        await _db.markOrderFailed(order.id, error: '$e');
      }
    }
  }

  // ─── BioData Sync ──────────────────────────────────────────

  Future<SyncResult> syncBioData({bool includeExhausted = false}) {
    final inFlight = _syncBioInFlight;
    if (inFlight != null) {
      if (!includeExhausted || _syncBioInFlightIncludesExhausted) {
        return inFlight;
      }
      return inFlight.then((_) => syncBioData(includeExhausted: true));
    }
    _syncBioInFlightIncludesExhausted = includeExhausted;
    return _syncBioInFlight = _bioDataLock
        .synchronized(
          () => _syncBioDataImpl(includeExhausted: includeExhausted),
        )
        .whenComplete(() {
      _syncBioInFlight = null;
      _syncBioInFlightIncludesExhausted = false;
    });
  }

  Future<SyncResult> _syncBioDataImpl({
    required bool includeExhausted,
  }) async {
    final pushed = <String, int>{};
    final errors = <String>[];

    if (!await isOnline) {
      return SyncResult(
        pushed: pushed,
        pulled: {},
        errors: ['No internet connection'],
      );
    }

    try {
      final unsynced = await _db.getUnsyncedBioData(
        includeExhausted: includeExhausted,
      );
      if (unsynced.isEmpty) {
        return SyncResult(pushed: pushed, pulled: {}, errors: errors);
      }

      // Revoke deactivated templates first. Never send them through
      // create-bulk — that would re-enroll a fingerprint the operator removed.
      final toRevoke = unsynced.where((e) => !e.isActive).toList();
      for (final entry in toRevoke) {
        try {
          await _networkAPI.deleteData(
            '/hr/bio-data/delete/${entry.id}',
            builder: (data) => data,
          );
          await _db.deleteBioData(entry.id);
          pushed['bio_data_deleted'] =
              (pushed['bio_data_deleted'] ?? 0) + 1;
        } on NotFoundException {
          // Already absent remotely — finish the local revocation.
          await _db.deleteBioData(entry.id);
          pushed['bio_data_deleted'] =
              (pushed['bio_data_deleted'] ?? 0) + 1;
        } catch (e) {
          _logger.w('Failed to revoke bio-data ${entry.id}: $e');
          errors.add('BioData delete ${entry.id}: $e');
          await _db.markBioDataFailed(entry.id);
        }
      }

      final toCreate = unsynced.where((e) => e.isActive).toList();
      if (toCreate.isEmpty) {
        await _saveLastSync();
        return SyncResult(pushed: pushed, pulled: {}, errors: errors);
      }

      // Group by entity type + entity ID
      final byStaff = <int, List<BioDataEntry>>{};
      final byDependent = <int, List<BioDataEntry>>{};
      final byContractorStaff = <int, List<BioDataEntry>>{};
      final byVisitor = <int, List<BioDataEntry>>{};

      for (final entry in toCreate) {
        if (entry.staffId != null) {
          byStaff.putIfAbsent(entry.staffId!, () => []).add(entry);
        } else if (entry.dependentId != null) {
          byDependent.putIfAbsent(entry.dependentId!, () => []).add(entry);
        } else if (entry.contractorStaffId != null) {
          byContractorStaff
              .putIfAbsent(entry.contractorStaffId!, () => [])
              .add(entry);
        } else if (entry.visitorId != null) {
          byVisitor.putIfAbsent(entry.visitorId!, () => []).add(entry);
        }
      }

      Future<void> pushGroup({
        required Map<int, List<BioDataEntry>> groups,
        required String employeeType,
      }) async {
        for (final referenceId in groups.keys) {
          final entries = groups[referenceId]!;
          final payload = {
            'referenceId': referenceId,
            'employeeType': employeeType,
            'bioDatas': entries
                // uuid is the server-side idempotency key and must be the value
                // minted when the capture was stored locally, not a fresh one per
                // attempt, or every retry inserts a duplicate fingerprint.
                .map((e) => {
                      'finger': e.finger,
                      'data': e.dataBase64,
                      if (e.uuid != null) 'uuid': e.uuid,
                    })
                .toList(),
          };

          try {
            await _networkAPI.postData(
              '/hr/bio-data/create-bulk',
              data: payload,
              builder: (data) => data,
            );
            for (final entry in entries) {
              await _db.markBioDataSynced(entry.id);
            }
            pushed['bio_data'] = (pushed['bio_data'] ?? 0) + entries.length;
          } catch (e) {
            _logger.w(
              'Failed to push bio-data for $employeeType $referenceId: $e',
            );
            errors.add('BioData $employeeType $referenceId: $e');
            for (final entry in entries) {
              await _db.markBioDataFailed(entry.id, error: e.toString());
            }
          }
        }
      }

      // Push staff bio-data — look up each staff's actual employeeType
      for (final staffId in byStaff.keys) {
        final entries = byStaff[staffId]!;
        final staff = await _db.getStaff(staffId);
        final employeeType = staff?.employeeType ?? 'permanent';
        final payload = {
          'referenceId': staffId,
          'employeeType': employeeType,
          'bioDatas': entries
              .map((e) => {
                    'finger': e.finger,
                    'data': e.dataBase64,
                    if (e.uuid != null) 'uuid': e.uuid,
                  })
              .toList(),
        };

        try {
          await _networkAPI.postData(
            '/hr/bio-data/create-bulk',
            data: payload,
            builder: (data) => data,
          );
          for (final entry in entries) {
            await _db.markBioDataSynced(entry.id);
          }
          pushed['bio_data'] = (pushed['bio_data'] ?? 0) + entries.length;
        } catch (e) {
          _logger.w('Failed to push bio-data for staff $staffId: $e');
          errors.add('BioData staff $staffId: $e');
          for (final entry in entries) {
            await _db.markBioDataFailed(entry.id, error: e.toString());
          }
        }
      }

      await pushGroup(groups: byDependent, employeeType: 'dependent');
      await pushGroup(groups: byContractorStaff, employeeType: 'contractor');
      await pushGroup(groups: byVisitor, employeeType: 'visitor');

      await _saveLastSync();
    } catch (e) {
      errors.add(e.toString());
    }

    return SyncResult(pushed: pushed, pulled: {}, errors: errors);
  }

  Future<int> _resolveOrderedBy() async {
    try {
      final cachedEmail = await getIt<AdminAuthService>().getCachedEmail();
      if (cachedEmail != null) {
        final allUsers = await _db.getAllUsers();
        final match = allUsers.where(
          (u) => (u.email?.toLowerCase() ?? '') == cachedEmail.toLowerCase(),
        );
        if (match.isNotEmpty) {
          return match.first.id;
        }
      }
    } catch (_) {}
    return 0;
  }

  Map<String, dynamic>? _buildSingleOrderPayload(
    Order order, {
    required int? posId,
    required int? kitchenId,
    required Map<String, int> mealTypeByName,
  }) {
    final mealTypeId = mealTypeByName[order.mealType.toLowerCase()];
    if (mealTypeId == null || posId == null || kitchenId == null) {
      return null;
    }

    return {
      'orderCode': order.orderCode,
      'uuid': order.uuid,
      'employeeType': order.employeeType,
      'orderType': order.orderType,
      'mealTypeId': mealTypeId,
      'total': order.total,
      'orderedBy': order.orderedById,
      'description': order.description ?? '',
      'isAlaCarte': false,
      'posProfileId': posId,
      'kitchenId': kitchenId,
      // total is advisory: the server reprices from the meal type.
      'createdAt': order.createdAt,
    };
  }

  Map<String, dynamic> _rowToMap(dynamic row) {
    final encoded = const JsonEncoder().convert(row.toJson());
    return const JsonDecoder().convert(encoded) as Map<String, dynamic>;
  }

  Map<String, dynamic> _toJsonMap(Map<String, dynamic> record) {
    final copy = Map<String, dynamic>.from(record);
    copy.remove('sync_status');
    copy.remove('sync_updated_at');
    return copy;
  }
}
