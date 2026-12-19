import 'dart:async';
import 'package:agc_canteen/models/sync.model.dart';
import 'package:drift/drift.dart';
import 'package:logger/logger.dart';
import '../../core/network/network_api_dio.dart';
import '../database/app_database.dart';
import '../auth/fingerprint_template_cache.dart';
import 'sync_mutex.dart';

class RemoteToLocalSyncService {
  final NetworkAPI _networkAPI;
  final AppDatabase _db;
  final Logger _logger;
  final Future<bool> Function()? _isOnline;
  final List<SyncJob> _jobs = [];

  /// Serialises bio-data writes against the upload service, which marks the same
  /// rows as synced. Injected as a shared instance in production.
  final SyncMutex _bioDataLock;

  /// Invalidated after every pull: synced bio-data, and the entities its
  /// department scoping resolves through, may have changed.
  final FingerprintTemplateCache? _templateCache;

  RemoteToLocalSyncService({
    required NetworkAPI networkAPI,
    required AppDatabase db,
    Logger? logger,
    Future<bool> Function()? isOnline,
    SyncMutex? bioDataLock,
    FingerprintTemplateCache? templateCache,
  }) : _networkAPI = networkAPI,
       _db = db,
       _logger = logger ?? Logger(),
       _isOnline = isOnline,
       _bioDataLock = bioDataLock ?? SyncMutex(),
       _templateCache = templateCache {
    // Light: everything the POS needs to order and authenticate.
    _jobs.add(SyncJob(name: 'posDevice', group: SyncGroup.light, execute: _syncPosDevice));
    _jobs.add(SyncJob(name: 'staff', group: SyncGroup.light, execute: _syncStaff));
    _jobs.add(SyncJob(name: 'mealTypes', group: SyncGroup.light, execute: _syncMealTypes));
    _jobs.add(SyncJob(name: 'bioData', group: SyncGroup.light, execute: _syncBioData));
    _jobs.add(SyncJob(name: 'workFunctions', group: SyncGroup.light, execute: _syncWorkFunctions));
    // Heavy: changes rarely; pulled manually or on the daily reconcile.
    _jobs.add(SyncJob(name: 'departments', group: SyncGroup.heavy, execute: _syncDepartments));
    _jobs.add(SyncJob(name: 'cards', group: SyncGroup.heavy, execute: _syncCards));
    _jobs.add(SyncJob(name: 'visitors', group: SyncGroup.heavy, execute: _syncVisitors));
    _jobs.add(SyncJob(name: 'contractorStaff', group: SyncGroup.heavy, execute: _syncContractorStaff));
    _jobs.add(SyncJob(name: 'dependents', group: SyncGroup.heavy, execute: _syncDependents));
    _jobs.add(SyncJob(name: 'shifts', group: SyncGroup.heavy, execute: _syncShifts));
  }

  void registerSyncJob(String name, SyncTask execute,
      {SyncGroup group = SyncGroup.light}) {
    _jobs.add(SyncJob(name: name, group: group, execute: execute));
  }

  /// The in-flight whole-sync run, if any.
  Future<void>? _currentRun;

  /// Guards a full run so two triggers cannot execute the same jobs at once.
  ///
  /// Startup fires syncDepartmentsOnly() and syncAll() back to back, and the
  /// manual sync screen can be opened while a background run is still going.
  /// Without this, the same job ran concurrently with itself and interleaved
  /// upserts and delete-not-in passes over the same tables — which is exactly
  /// how a partial page can delete rows a concurrent job just wrote.
  ///
  /// Concurrent callers coalesce: they wait for the run in flight and then
  /// perform a single follow-up run rather than piling up.
  /// Whether the terminal currently has a usable connection. Defaults to true
  /// when no probe was injected, so tests/legacy callers keep running.
  Future<bool> get isOnline async {
    if (_isOnline == null) return true;
    try {
      return await _isOnline();
    } catch (e) {
      _logger.w('RemoteToLocalSyncService: connectivity probe failed ($e)');
      return false;
    }
  }

  /// Pulls every dataset. Used by the manual "Download All" button and the
  /// daily reconcile.
  ///
  /// Returns `true` only when the pull actually ran to completion with a
  /// connection. `false` means it was skipped (offline, or the link dropped
  /// mid-run), so callers never record a success that did not happen.
  Future<bool> syncAll({bool background = true}) =>
      _runGroup((_) => true, background: background);

  /// Pulls only the light datasets the POS needs to keep trading: staff, meal
  /// types, work functions and bio-data. This is what the periodic pull loop
  /// refreshes. Returns `false` when skipped offline (see [syncAll]).
  Future<bool> syncLight({bool background = true}) =>
      _runGroup((job) => job.group == SyncGroup.light, background: background);

  /// Pulls only the heavy datasets (departments, shifts, visitors, contractor
  /// staff, dependents, NFC cards). Returns `false` when skipped offline.
  Future<bool> syncHeavy({bool background = true}) =>
      _runGroup((job) => job.group == SyncGroup.heavy, background: background);

  Future<bool> _runGroup(
    bool Function(SyncJob job) test, {
    required bool background,
  }) async {
    // Skip the whole run while offline: every job would fail at the socket and
    // the scheduler would log a wall of errors on each tick. Reconnect triggers
    // a catch-up run.
    if (!await isOnline) {
      _logger.i('RemoteToLocalSyncService: offline, skipping sync');
      return false;
    }

    if (background) {
      unawaited(_guardedRun(test));
      return true;
    }
    return _guardedRun(test);
  }

  Future<bool> _guardedRun(bool Function(SyncJob job) test) async {
    // Check-and-set with no await in between, so two callers cannot both pass.
    while (_currentRun != null) {
      await _currentRun;
    }

    final run = _runAll(test);
    _currentRun = run;

    try {
      return await run;
    } finally {
      _currentRun = null;
      _templateCache?.invalidate();
    }
  }

  /// Runs [action] once any in-flight whole-sync run has finished.
  ///
  /// A single-entity refresh triggered while the full sync is mid-flight used to
  /// race it over the same tables. The result of [action] is returned so callers
  /// (and the manual sync screen) can tell success from failure.
  Future<T> _afterCurrentRun<T>(Future<T> Function() action) async {
    while (_currentRun != null) {
      await _currentRun;
    }

    return action();
  }

  /// Runs the selected jobs. Returns `false` if the connection dropped before
  /// every job could run, so a partial pull is never mistaken for a full one.
  Future<bool> _runAll(bool Function(SyncJob job) test) async {
    _logger.i('RemoteToLocalSyncService: starting sync');
    var ranToCompletion = true;
    for (final job in _jobs.where(test)) {
      // Re-check before each job: a link that drops mid-run must stop the
      // remaining network work rather than firing it into a dead socket.
      if (!await isOnline) {
        _logger.w(
          'RemoteToLocalSyncService: connection lost before ${job.name}, '
          'stopping sync',
        );
        ranToCompletion = false;
        break;
      }
      try {
        final updated = await job.execute();
        _logger.i(
          'RemoteToLocalSyncService: ${job.name} sync ${updated ? "updated" : "skipped"}',
        );
      } catch (e) {
        _logger.w('RemoteToLocalSyncService: ${job.name} sync failed ($e)');
      }
    }
    _logger.i('RemoteToLocalSyncService: sync completed');
    return ranToCompletion;
  }

  /// Removes local rows the server no longer has — but only when this pull is
  /// provably the whole dataset.
  ///
  /// These endpoints are read one page at a time (`limit` + `offset: 0`). When
  /// the server holds more rows than the page, everything past it is missing from
  /// [remoteIds], and `deleteXNotIn` then treated those perfectly valid rows as
  /// deleted: data disappeared on every sync and came back only if the operator
  /// happened to filter differently.
  ///
  /// A short page proves we saw everything, so purging is safe. A full page means
  /// there may be more, so the cleanup is skipped and the gap is logged instead of
  /// silently destroying rows.
  Future<void> _purgeMissingRows({
    required String label,
    required int received,
    required int limit,
    required Set<int> remoteIds,
    required Future<int> Function(Set<int>) purge,
  }) async {
    if (received >= limit) {
      _logger.w(
        'RemoteToLocalSyncService: $label pull filled its page ($received of $limit); '
        'skipping stale-row cleanup because rows beyond this page would be deleted',
      );
      return;
    }

    final deleted = await purge(remoteIds);

    if (deleted > 0) {
      _logger.i('RemoteToLocalSyncService: removed $deleted stale $label records');
    }
  }

  /// Runs a single-category pull only when the terminal has a connection.
  ///
  /// Every pull entry point funnels through here (or [_runGroup]) so no network
  /// work can start offline — whether the trigger is the scheduler, the Sync
  /// screen, or a startup call.
  Future<bool> _pullOne(Future<bool> Function() job) async {
    if (!await isOnline) {
      _logger.i('RemoteToLocalSyncService: offline, skipping pull');
      return false;
    }
    return _afterCurrentRun(job);
  }

  Future<bool> syncStaffOnly() => _pullOne(_syncStaff);

  Future<bool> syncMealTypesOnly() => _pullOne(_syncMealTypes);

  Future<bool> syncBioDataOnly() => _pullOne(_syncBioData);

  /// Refreshes the cached list of orderable work functions. Safe to call often;
  /// the server returns only functions that can be ordered right now.
  Future<bool> syncWorkFunctionsOnly() => _pullOne(_syncWorkFunctions);

  Future<bool> syncCardsOnly() => _pullOne(_syncCards);

  Future<bool> syncVisitorsOnly() => _pullOne(_syncVisitors);

  Future<bool> syncContractorStaffOnly() => _pullOne(_syncContractorStaff);

  Future<bool> syncDependentsOnly() => _pullOne(_syncDependents);

  Future<bool> syncShiftsOnly() => _pullOne(_syncShifts);

  Future<bool> syncDepartmentsOnly() => _pullOne(_syncDepartments);

  // ─── Departments Sync ──────────────────────────────────────

  Future<bool> _syncDepartments() async {
    try {
      _logger.i('RemoteToLocalSyncService: fetching remote departments...');

      final responseData = await _networkAPI.getData(
        '/hr/departments',
        builder: (data) => data,
        queryParameters: {'limit': 100, 'offset': 0},
      );

      List<dynamic>? list;
      if (responseData is List) {
        list = responseData;
      } else if (responseData is Map && responseData['data'] is List) {
        list = responseData['data'] as List<dynamic>;
      }

      if (list == null || list.isEmpty) {
        _logger.w('RemoteToLocalSyncService: no remote departments available');
        return false;
      }

      _logger.i(
        'RemoteToLocalSyncService: received ${list.length} remote departments, upserting...',
      );

      await _db.transaction(() async {
        final remoteIds = <int>{};
        for (final item in list!) {
          if (item is Map<String, dynamic>) {
            await _upsertDepartmentData(item);
            final id = _safeParseInt(item['id']);
            if (id != null && id != 0) remoteIds.add(id);
          }
        }
        await _purgeMissingRows(
          label: 'department',
          received: list?.length ?? 0,
          limit: 100,
          remoteIds: remoteIds,
          purge: _db.deleteDepartmentsNotIn,
        );
      });

      _logger.i('RemoteToLocalSyncService: departments sync completed');
      return true;
    } catch (e) {
      _logger.w(
        'RemoteToLocalSyncService: departments fetch failed ($e), keeping local data',
      );
      return false;
    }
  }

  Future<void> _upsertDepartmentData(Map<String, dynamic> map) async {
    try {
      final id = _safeParseInt(map['id']) ?? 0;
      if (id == 0) return;

      final now = DateTime.now().toIso8601String();

      final companion = DepartmentsCompanion(
        id: Value(id),
        name: Value(map['name'] as String? ?? ''),
        syncStatus: const Value(2),
        syncUpdatedAt: Value(now),
      );

      await _db.insertDepartment(companion, mode: InsertMode.insertOrReplace);
    } catch (e, stack) {
      _logger.e(
        'RemoteToLocalSyncService: failed to upsert department: $e',
        stackTrace: stack,
      );
    }
  }

  // ─── Staff Sync ────────────────────────────────────────────

  Future<bool> _syncStaff() async {
    try {
      _logger.i('RemoteToLocalSyncService: fetching remote staff...');

      final posDevices = await _db.getAllPosDevices();
      final posKitchenId = posDevices.isNotEmpty
          ? posDevices.first.kitchenId
          : null;

      final responseData = await _networkAPI.getData(
        '/hr/staff/sync',
        queryParameters: {
          // 'active': 'true',
          // 'limit':2500,
          // 'offset':0,
          if (posKitchenId != null && posKitchenId != 0)
            'kitchenId': posKitchenId,
        },
        builder: (data) => data,
      );

  
      List<dynamic>? staffList;
      if (responseData is List) {
        staffList = responseData;
      } else if (responseData is Map && responseData['data'] is List) {
        staffList = responseData['data'] as List<dynamic>;
      } else if (responseData is Map && responseData['staffs'] is List) {
        staffList = responseData['staffs'] as List<dynamic>;
      }

      if (staffList == null) {
        _logger.w('RemoteToLocalSyncService: no remote staff data available');
        return false;
      }

      _logger.i(
        'RemoteToLocalSyncService: received ${staffList.length} remote staff records, upserting...',
      );

      await _db.transaction(() async {
        final remoteIds = <int>{};
        for (final item in staffList!) {
          if (item is Map<String, dynamic>) {
            // Deactivated staff are neither stored nor kept: excluding them
            // from remoteIds lets the purge below remove stale locals. An
            // empty-but-successful response therefore purges all locals;
            // only a failed fetch (exception above) keeps them.
            if (!_isActivePerson(item)) continue;
            await _upsertStaffData(item);
            final id = _safeParseInt(item['id']);
            if (id != null && id != 0) remoteIds.add(id);
          }
        }
        final deleted = await _db.deleteStaffNotIn(remoteIds);
        if (deleted > 0) {
          _logger.i(
            'RemoteToLocalSyncService: removed $deleted stale staff records',
          );
        }
      });

      _logger.i('RemoteToLocalSyncService: staff sync completed');
      return true;
    } catch (e) {
      _logger.w(
        'RemoteToLocalSyncService: staff fetch failed ($e), keeping local data',
      );
      return false;
    }
  }

  Future<void> _upsertStaffData(Map<String, dynamic> staffMap) async {
    try {
      final staffId = _safeParseInt(staffMap['id']) ?? 0;
      if (staffId == 0) return;

      final now = DateTime.now().toIso8601String();
      final existing = await _db.getStaff(staffId);

      final fullName = staffMap['fullName'] as String? ?? '';
      final firstName =
          staffMap['first_name'] as String? ??
          staffMap['firstName'] as String? ??
          fullName.split(' ').first;
      final lastName =
          staffMap['last_name'] as String? ??
          staffMap['lastName'] as String? ??
          (fullName.contains(' ') ? fullName.split(' ').skip(1).join(' ') : '');

      final departmentMap = staffMap['department'] as Map<String, dynamic>?;
      final departmentId = _safeParseInt(departmentMap?['id']);

      final shiftMap = staffMap['shift'] as Map<String, dynamic>?;
      final shiftId = _safeParseInt(shiftMap?['id']);

      final manualQuota = _activeManualQuota(staffMap['quotas']);

      final companion = StaffCompanion(
        id: Value(staffId),
        empId: Value(
          staffMap['emp_id'] as String? ?? staffMap['empId'] as String? ?? '',
        ),
        firstName: Value(firstName),
        lastName: Value(lastName),
        employeeType: Value(
          staffMap['employee_type'] as String? ??
              staffMap['employeeType'] as String? ??
              '',
        ),
        companyId: Value.absentIfNull(
          _safeParseInt(staffMap['company_id']) ??
              _safeParseInt(staffMap['companyId']),
        ),
        departmentId: Value.absentIfNull(departmentId),
        shiftId: Value.absentIfNull(shiftId),
        manualDailyQuota: Value(manualQuota?.daily ?? 0),
        manualMonthlyQuota: Value(manualQuota?.monthly ?? 0),
        quotaPeriodStart: Value.absentIfNull(manualQuota?.periodStart),
        quotaPeriodEnd: Value.absentIfNull(manualQuota?.periodEnd),
        jobTitle: Value.absentIfNull(
          staffMap['job_title'] as String? ?? staffMap['jobTitle'] as String?,
        ),
        empStatus: Value.absentIfNull(
          staffMap['emp_status'] as String? ?? staffMap['empStatus'] as String?,
        ),
        allowGroupOrder: Value.absentIfNull(
          staffMap['allow_group_order'] as bool? ?? staffMap['allowGroupOrder'] as bool?,
        ),
        maxOrderCount: Value.absentIfNull(
          staffMap['max_order_count'] as int? ?? staffMap['maxOrderCount'] as int?,
        ),
        syncStatus: const Value(2),
        syncUpdatedAt: Value(now),
      );

      if (existing != null) {
        await _db.updateStaff(staffId, companion);
      } else {
        await _db.insertStaff(companion, mode: InsertMode.insertOrReplace);
      }
    } catch (e, stack) {
      _logger.e(
        'RemoteToLocalSyncService: failed to upsert staff: $e',
        stackTrace: stack,
      );
    }
  }

  // ─── Meal Types Sync ───────────────────────────────────────

  Future<bool> _syncMealTypes() async {
    try {
      _logger.i('RemoteToLocalSyncService: fetching remote meal types...');

      final responseData = await _networkAPI.getData(
        '/caterer/meal-types',
        builder: (data) => data,
        queryParameters: {'active': 'true',  'limit':30,
          'offset':0},
      );

      List<dynamic>? mealTypesList;
      if (responseData is List) {
        mealTypesList = responseData;
      } else if (responseData is Map && responseData['data'] is List) {
        mealTypesList = responseData['data'] as List<dynamic>;
      }

      if (mealTypesList == null || mealTypesList.isEmpty) {
        _logger.w('RemoteToLocalSyncService: no remote meal types available');
        return false;
      }

      _logger.i(
        'RemoteToLocalSyncService: received ${mealTypesList.length} remote meal types, replacing local...',
      );

      await _db.transaction(() async {
        final remoteIds = <int>{};
        for (final item in mealTypesList!) {
          if (item is Map<String, dynamic>) {
            await _upsertMealTypeData(item);
            final id = _safeParseInt(item['id']);
            if (id != null && id != 0) remoteIds.add(id);
          }
        }
        await _purgeMissingRows(
          label: 'meal type',
          received: mealTypesList?.length ?? 0,
          limit: 30,
          remoteIds: remoteIds,
          purge: _db.deleteMealTypesNotIn,
        );
      });

      _logger.i('RemoteToLocalSyncService: meal types sync completed');
      return true;
    } catch (e) {
      _logger.w(
        'RemoteToLocalSyncService: meal types fetch failed ($e), keeping local data',
      );
      return false;
    }
  }

  Future<void> _upsertMealTypeData(Map<String, dynamic> mealTypeMap) async {
    try {
      final id = _safeParseInt(mealTypeMap['id']) ?? 0;
      if (id == 0) return;

      final now = DateTime.now().toIso8601String();

      final companion = MealTypesCompanion(
        id: Value(id),
        name: Value(mealTypeMap['name'] as String? ?? ''),
        status: Value(mealTypeMap['status'] as String? ?? 'active'),
        beginTime: Value(mealTypeMap['beginTime'] as String? ?? ''),
        endTime: Value(mealTypeMap['endTime'] as String? ?? ''),
        price: Value(_safeParseDouble(mealTypeMap['price']) ?? 0),
        remarks: Value.absentIfNull(mealTypeMap['remarks'] as String?),
        createdAt: Value(mealTypeMap['created_at'] as String? ?? now),
        updatedAt: Value(mealTypeMap['updated_at'] as String? ?? now),
        syncStatus: const Value(2),
        syncUpdatedAt: Value(now),
      );

      await _db.insertMealType(companion, mode: InsertMode.insertOrReplace);
    } catch (e, stack) {
      _logger.e(
        'RemoteToLocalSyncService: failed to upsert meal type: $e',
        stackTrace: stack,
      );
    }
  }

  // ─── Bio-Data Sync ────────────────────────────────────────────

  Future<bool> _syncBioData() =>
      _bioDataLock.synchronized(_syncBioDataInner);

  Future<bool> _syncBioDataInner() async {
    try {
      _logger.i('RemoteToLocalSyncService: fetching remote bio-data...');

      final posDevices = await _db.getAllPosDevices();
      final posKitchenId = posDevices.isNotEmpty
          ? posDevices.first.kitchenId
          : null;
      _logger.i('RemoteToLocalSyncService: kitchen id $posKitchenId');

      final responseData = await _networkAPI.getData(
        '/hr/bio-data/sync',
        queryParameters: {
          if (posKitchenId != null && posKitchenId != 0)
            'kitchenId': posKitchenId,
        
        },
        builder: (data) => data,
      );

      List<dynamic>? bioDataList;
              

      if (responseData is List) {
        bioDataList = responseData;
      } else if (responseData is Map && responseData['data'] is List) {
        bioDataList = responseData['data'] as List<dynamic>;
      }

      if (bioDataList == null || bioDataList.isEmpty) {
        _logger.w('RemoteToLocalSyncService: no remote bio-data available');
        return false;
      }

      _logger.i(
        'RemoteToLocalSyncService: received ${bioDataList.length } remote bio-data records, upserting...',
      );

      await _db.transaction(() async {
        final remoteIds = <int>{};
        for (final item in bioDataList!) {
          if (item is Map<String, dynamic>) {
            await _upsertBioData(item);
            final id = _safeParseInt(item['id']);
            if (id != null && id != 0) remoteIds.add(id);
          }
        }
        final deleted = await _db.deleteStaffBioDataNotIn(remoteIds);
        if (deleted > 0) {
          _logger.i(
            'RemoteToLocalSyncService: removed $deleted stale staff bio-data records',
          );
        }
      });

      _logger.i('RemoteToLocalSyncService: bio-data sync completed');
      return true;
    } catch (e) {
      _logger.w(
        'RemoteToLocalSyncService: bio-data fetch failed ($e), keeping local data',
      );
      return false;
    }
  }

  Future<void> _upsertBioData(Map<String, dynamic> bioDataMap) async {
    try {
      final id = bioDataMap['id'];
      if (id == null) return;

      final intId = id is int ? id : int.tryParse(id.toString()) ?? 0;
      if (intId == 0) return;

      // Preserve pending local revocations/enrollments. Overwriting an
      // unsynced soft-delete would re-activate a fingerprint the operator
      // already removed on this device.
      final existing = await _db.getBioData(intId);
      if (existing != null && existing.syncStatus != 2) {
        _logger.i(
          'RemoteToLocalSyncService: skipping upsert for locally pending bio-data id=$intId',
        );
        return;
      }

      final now = DateTime.now().toIso8601String();

      final companion = BioDataEntriesCompanion(
        id: Value(intId),
        staffId: Value.absentIfNull(_safeParseInt(bioDataMap['staffId'])),
        dependentId: Value.absentIfNull(
          _safeParseInt(bioDataMap['dependentId']),
        ),
        contractorStaffId: Value.absentIfNull(
          _safeParseInt(bioDataMap['contractorStaffId']),
        ),
        visitorId: Value.absentIfNull(_safeParseInt(bioDataMap['visitorId'])),
        finger: Value(bioDataMap['finger']?.toString() ?? ''),
        dataBase64: Value(bioDataMap['data']?.toString() ?? ''),
        isActive: Value(bioDataMap['isActive'] as bool? ?? true),
        departmentId: Value.absentIfNull(_safeParseInt(bioDataMap['departmentId'])),
        departmentName: Value.absentIfNull(bioDataMap['departmentName'] as String?),
        personnelName: Value.absentIfNull(bioDataMap['personnelName'] as String?),
        createdAt: Value(bioDataMap['createdAt']?.toString() ?? now),
        updatedAt: Value(bioDataMap['updatedAt']?.toString() ?? now),
        syncStatus: const Value(2),
        syncUpdatedAt: Value(now),
      );

      await _db.upsertBioData(companion);
    } catch (e, stack) {
      _logger.e(
        'RemoteToLocalSyncService: failed to upsert bio-data: $e',
        stackTrace: stack,
      );
    }
  }

  // ─── NFC Cards Sync ───────────────────────────────────────────

  Future<bool> _syncCards() async {
    try {

      final posDevices = await _db.getAllPosDevices();
      final posKitchenId = posDevices.isNotEmpty
          ? posDevices.first.kitchenId
          : null;
      final responseData = await _networkAPI.getData(
        '/hr/nfc-cards/sync',
        queryParameters: {
           if (posKitchenId != null && posKitchenId != 0)
            'kitchenId': posKitchenId       
          },
        builder: (data) => data,
      );

      List<dynamic>? list;
      if (responseData is List) {
        list = responseData;
      } else if (responseData is Map && responseData['data'] is List) {
        list = responseData['data'] as List<dynamic>;
      }

      if (list == null || list.isEmpty) {
        _logger.w('RemoteToLocalSyncService: no remote NFC cards available');
        return false;
      }

      _logger.i(
        'RemoteToLocalSyncService: received ${list.length} remote NFC cards, upserting...',
      );

      await _db.transaction(() async {
        final remoteIds = <int>{};
        for (final item in list!) {
          if (item is Map<String, dynamic>) {
            await _upsertCardData(item);
            final id = _safeParseInt(item['id']);
            if (id != null && id != 0) remoteIds.add(id);
          }
        }
        await _purgeMissingRows(
          label: 'NFC card',
          received: list?.length  ?? 0,
          limit: 100,
          remoteIds: remoteIds,
          purge: _db.deleteCardsNotIn,
        );
      });

      _logger.i('RemoteToLocalSyncService: NFC cards sync completed');
      return true;
    } catch (e) {
      _logger.w(
        'RemoteToLocalSyncService: NFC cards fetch failed ($e), keeping local data',
      );
      return false;
    }
  }

  Future<void> _upsertCardData(Map<String, dynamic> map) async {
    try {
      final id = _safeParseInt(map['id']) ?? 0;
      if (id == 0) return;

      final now = DateTime.now().toIso8601String();

      final companion = CardsCompanion(
        id: Value(id),
        tagId: Value.absentIfNull(map['tagId'] as String?),
        code: Value(_safeParseDouble(map['code']) ?? 0),
        reversedCode: Value.absentIfNull(
          _safeParseDouble(map['reversedCode']),
        ),
        status: Value(map['status'] as String? ?? 'active'),
        isAssigned: Value.absentIfNull(map['isAssigned'] as bool?),
        assignedToId: Value.absentIfNull(
          _safeParseInt(map['assignedToId']),
        ),
        assignedToType: Value.absentIfNull(
          map['assignedToType'] as String?,
        ),
        departmentId: Value.absentIfNull(_safeParseInt(map['departmentId'])),
        departmentName: Value.absentIfNull(map['departmentName'] as String?),
        personnelName: Value.absentIfNull(map['personnelName'] as String?),
        issuedDate: Value.absentIfNull(map['issuedDate'] as String?),
        createdAt: Value.absentIfNull(map['createdAt'] as String?),
        syncStatus: const Value(2),
        syncUpdatedAt: Value(now),
      );

      await _db.insertCard(companion, mode: InsertMode.insertOrReplace);
    } catch (e, stack) {
      _logger.e(
        'RemoteToLocalSyncService: failed to upsert NFC card: $e',
        stackTrace: stack,
      );
    }
  }

  // ─── PosDevice Sync ────────────────────────────────────────

  Future<bool> get isPosDeviceRegistered async {
    final devices = await _db.getAllPosDevices();
    return devices.isNotEmpty;
  }

  Future<List<Map<String, dynamic>>> fetchAllPosProfiles() async {
    if (!await isOnline) {
      _logger.i(
        'RemoteToLocalSyncService: offline, cannot fetch POS profiles',
      );
      throw Exception('No internet connection');
    }

    _logger.i('RemoteToLocalSyncService: fetching all POS device profiles...');
    final data = await _networkAPI.getData<dynamic>(
      '/pos/profiles',
      queryParameters: {'status': 'active', 'limit': 100, 'offset': 0},
      builder: (d) {
        _logger.i('fetchAllPosProfiles: $d');
        return d;
      },
    );
    if (data is List && data.isNotEmpty) {
      return data.cast<Map<String, dynamic>>();
    } else if (data is Map && data['data'] is List) {
      return (data['data'] as List).cast<Map<String, dynamic>>();
    }
    throw Exception('No POS device profiles returned from server');
  }

  Future<void> saveSelectedPosProfile(Map<String, dynamic> deviceMap) async {
    final rawId = deviceMap['id'];
    final id = rawId is int
        ? rawId
        : int.tryParse(rawId?.toString() ?? '') ?? 0;
    if (id == 0) throw Exception('Selected device profile has no id');

    final now = DateTime.now().toIso8601String();

    final kitchenMap = deviceMap['kitchen'] as Map<String, dynamic>?;
    final rawKitchenId = kitchenMap?['id'];
    final posKitchenId = rawKitchenId is int
        ? rawKitchenId
        : int.tryParse(rawKitchenId?.toString() ?? '') ?? 0;
    final posKitchenName = kitchenMap?['name']?.toString() ?? '';

    if (posKitchenId != 0) {
      await _db.insertKitchen(
        KitchensCompanion(
          id: Value(posKitchenId),
          name: Value(posKitchenName),
          minTierRequired: Value(
            _safeParseInt(kitchenMap?['minTierRequired']) ?? 1,
          ),
          status: Value(kitchenMap?['status'] as String? ?? 'active'),
          syncStatus: const Value(2),
        ),
        mode: InsertMode.insertOrReplace,
      );
      _logger.i(
        'RemoteToLocalSyncService: kitchen $posKitchenId ($posKitchenName) stored from POS selection',
      );
    }

    await _db.insertPosDevice(
      PosDevicesCompanion(
        id: Value(id),
        name: Value(deviceMap['name'] as String? ?? ''),
        serialNumber: Value(deviceMap['serialNumber'] as String? ?? ''),
        model: Value.absentIfNull(deviceMap['model'] as String?),
        status: Value(deviceMap['status'] as String? ?? 'active'),
        macAddress: Value.absentIfNull(deviceMap['macAddress'] as String?),
        kitchenId: Value.absentIfNull(posKitchenId != 0 ? posKitchenId : null),
        kitchenName: Value.absentIfNull(
          posKitchenName.isNotEmpty ? posKitchenName : null,
        ),
        createdAt: Value(deviceMap['createdAt'] as String? ?? now),
        updatedAt: Value(deviceMap['updatedAt'] as String? ?? now),
        syncStatus: const Value(2),
        syncUpdatedAt: Value(now),
      ),
      mode: InsertMode.insertOrReplace,
    );

    _logger.i(
      'RemoteToLocalSyncService: POS device profile saved from selection ($id)',
    );
  }

  Future<bool> _syncPosDevice() async {
    try {
      final devices = await _db.getAllPosDevices();
      if (devices.isNotEmpty) {
        _logger.i(
          'RemoteToLocalSyncService: POS device already registered, skipping auto-fetch',
        );
        return true;
      }

      _logger.i(
        'RemoteToLocalSyncService: no local POS device, skipping sync (needs manual selection)',
      );
      return false;
    } catch (e) {
      _logger.w('RemoteToLocalSyncService: POS device sync failed ($e)');
      return false;
    }
  }

  // ─── Visitors Sync ─────────────────────────────────────────

  Future<bool> _syncVisitors() =>
      _bioDataLock.synchronized(_syncVisitorsInner);

  Future<bool> _syncVisitorsInner() async {
    try {
      _logger.i('RemoteToLocalSyncService: fetching remote visitors...');
      final posDevices = await _db.getAllPosDevices();
      final posKitchenId = posDevices.isNotEmpty
          ? posDevices.first.kitchenId
          : null;

      final responseData = await _networkAPI.getData(
        '/hr/visitor/sync',
        builder: (data) => data,
        queryParameters: {
        
          if (posKitchenId != null && posKitchenId != 0)
            'kitchenId': posKitchenId,
        },
      );

      List<dynamic>? list;
      if (responseData is List) {
        list = responseData;
      } else if (responseData is Map && responseData['visitors'] is List) {
        list = responseData['visitors'] as List<dynamic>;
      }

      if (list == null) {
        _logger.w('RemoteToLocalSyncService: no remote visitors available');
        return false;
      }

      await _db.transaction(() async {
        final remoteIds = <int>{};
        for (final item in list!) {
          if (item is Map<String, dynamic>) {
            // Inactive visitors are excluded from remoteIds so the purge
            // below removes stale locals. Empty-but-successful purges all.
            if (!_isActivePerson(item)) continue;
            await _upsertVisitorData(item);
            final id = _safeParseInt(item['id']);
            if (id != null && id != 0) remoteIds.add(id);
          }
        }
        final deleted = await _db.deleteVisitorsNotIn(remoteIds);
        if (deleted > 0) {
          _logger.i(
            'RemoteToLocalSyncService: removed $deleted stale visitors',
          );
        }
      });

      _logger.i('RemoteToLocalSyncService: visitors sync completed');
      return true;
    } catch (e) {
      _logger.w('RemoteToLocalSyncService: visitors fetch failed ($e)');
      return false;
    }
  }

  Future<void> _upsertVisitorData(Map<String, dynamic> map) async {
    try {
      final id = _safeParseInt(map['id']) ?? 0;
      if (id == 0) return;

      final now = DateTime.now().toIso8601String();
      final companion = VisitorsCompanion(
        id: Value(id),
        name: Value(map['name'] as String? ?? ''),
        gender: Value.absentIfNull(map['gender'] as String?),
        startDate: Value.absentIfNull(map['startDate'] as String?),
        endTime: Value.absentIfNull(map['endDate'] as String?),
        dailyQuota: Value.absentIfNull(
          _safeParseInt(map['dailyQuota']) ?? _safeParseInt(map['daily_quota']),
        ),
        company: Value.absentIfNull(map['company'] as String?),
        companyId: Value.absentIfNull(_safeParseInt(map['companyId'])),
        department: Value.absentIfNull(map['department'] as String?),
        departmentId: Value.absentIfNull(_safeParseInt(map['departmentId'])),
        syncStatus: const Value(2),
        syncUpdatedAt: Value(now),
      );

      await _db.insertVisitor(companion, mode: InsertMode.insertOrReplace);

      // Upsert kitchens
      final visitorKitchens = map['kitchens'] as List<dynamic>?;
      if (visitorKitchens != null) {
        await _db.deleteVisitorKitchensByVisitor(id);
        for (final kitchen in visitorKitchens) {
          if (kitchen is Map<String, dynamic>) {
            final kitchenId = _safeParseInt(kitchen['id']);
            if (kitchenId != null) {
              await _db.insertVisitorKitchen(
                VisitorKitchensCompanion(
                  visitorId: Value(id),
                  kitchenId: Value(kitchenId),
                ),
              );
            }
          }
        }
      }

      // Upsert bioData — only replace synced remote templates; keep local
      // unsynced enrollments/revocations so a pull cannot re-activate deleted prints.
      final visitorBioData = map['bioData'] as List<dynamic>?;
      if (visitorBioData != null) {
        await _db.deleteSyncedBioDataByVisitor(id);
        for (final bio in visitorBioData) {
          if (bio is Map<String, dynamic>) {
            final bioId = _safeParseInt(bio['id']) ?? 0;
            if (bioId == 0) continue;
            final existingBio = await _db.getBioData(bioId);
            if (existingBio != null && existingBio.syncStatus != 2) {
              continue;
            }
            await _db.upsertBioData(
              BioDataEntriesCompanion(
                id: Value(bioId),
                visitorId: Value(id),
                finger: Value(bio['finger']?.toString() ?? ''),
                dataBase64: Value(bio['data']?.toString() ?? ''),
                isActive: Value(bio['isActive'] as bool? ?? true),
                departmentId: Value.absentIfNull(_safeParseInt(bio['departmentId'])),
                departmentName: Value.absentIfNull(bio['departmentName'] as String?),
                personnelName: Value.absentIfNull(bio['personnelName'] as String?),
                createdAt: Value(bio['createdAt']?.toString() ?? now),
                updatedAt: Value(bio['updatedAt']?.toString() ?? now),
                syncStatus: const Value(2),
                syncUpdatedAt: Value(now),
              ),
            );
          }
        }
      }
    } catch (e, stack) {
      _logger.e(
        'RemoteToLocalSyncService: failed to upsert visitor: $e',
        stackTrace: stack,
      );
    }
  }

  // ─── ContractorStaff Sync ──────────────────────────────────

  /// Page size for the contractor staff pull. The server slices the result;
  /// we loop until a short (or non-advancing) page proves we saw everything.
  static const int _contractorStaffPageSize = 200;

  Future<bool> _syncContractorStaff() =>
      _bioDataLock.synchronized(_syncContractorStaffInner);

  Future<bool> _syncContractorStaffInner() async {
    try {
      _logger.i(
        'RemoteToLocalSyncService: fetching remote contractor staff...',
      );

      final posDevices = await _db.getAllPosDevices();
      final posKitchenId = posDevices.isNotEmpty
          ? posDevices.first.kitchenId
          : null;

      final remoteIds = <int>{};
      final activeIds = <int>{};
      var offset = 0;
      var received = 0;
      var upserted = 0;
      var failed = 0;
      var skipped = 0;
      var reachedEnd = false;

      while (true) {
        final responseData = await _networkAPI.getData(
          '/hr/contractor-staff/sync',
          queryParameters: {
            if (posKitchenId != null && posKitchenId != 0)
              'kitchenId': posKitchenId,
            'limit': _contractorStaffPageSize,
            'offset': offset,
          },
          builder: (data) => data,
        );

        final page = _extractContractorStaffList(responseData);
        if (page == null) {
          // Unexpected envelope: keep whatever we have locally rather than
          // purging on a partial read.
          _logger.w(
            'RemoteToLocalSyncService: unexpected contractor staff payload '
            '(${responseData.runtimeType})',
          );
          return false;
        }
        if (page.isEmpty) {
          reachedEnd = true;
          break;
        }

        received += page.length;
        var newThisPage = 0;

        await _db.transaction(() async {
          for (final item in page) {
            if (item is! Map<String, dynamic>) continue;
            // Track every id the server returned, even if the local upsert
            // fails: purge must only remove rows the server no longer has.
            final id = _safeParseInt(item['id']);
            if (id != null && id != 0 && remoteIds.add(id)) {
              newThisPage++;
            }
            // Inactive rows are never stored and are excluded from the purge
            // keep-set (activeIds) so stale locals are removed below.
            if (!_isActivePerson(item)) {
              skipped++;
              continue;
            }
            if (id != null && id != 0) activeIds.add(id);
            if (await _upsertContractorStaffData(item)) {
              upserted++;
            } else {
              failed++;
            }
          }
        });

        // A short page means the end. A full page that added no new ids means
        // the server ignored `offset` (older build) and already returned
        // everything — also the end, and safe to purge.
        if (page.length < _contractorStaffPageSize || newThisPage == 0) {
          reachedEnd = true;
          break;
        }

        offset += _contractorStaffPageSize;
      }

      var deleted = 0;
      if (reachedEnd) {
        deleted = await _db.deleteContractorStaffNotIn(activeIds);
      }

      _logger.i(
        'RemoteToLocalSyncService: contractor staff sync completed '
        '(received=$received, upserted=$upserted, failed=$failed, '
        'skipped=$skipped, removed=$deleted, complete=$reachedEnd)',
      );
      return true;
    } catch (e, stack) {
      _logger.e(
        'RemoteToLocalSyncService: contractor staff fetch failed ($e)',
        stackTrace: stack,
      );
      return false;
    }
  }

  /// Accepts every envelope the server has used: a bare list, a list under
  /// `contractorStaffs`, under `data`, or nested `data.contractorStaffs`.
  List<dynamic>? _extractContractorStaffList(dynamic responseData) {
    if (responseData is List) return responseData;
    if (responseData is Map) {
      if (responseData['contractorStaffs'] is List) {
        return responseData['contractorStaffs'] as List<dynamic>;
      }
      if (responseData['data'] is List) {
        return responseData['data'] as List<dynamic>;
      }
      final inner = responseData['data'];
      if (inner is Map && inner['contractorStaffs'] is List) {
        return inner['contractorStaffs'] as List<dynamic>;
      }
    }
    return null;
  }

  Future<bool> _upsertContractorStaffData(Map<String, dynamic> map) async {
    try {
      final id = _safeParseInt(map['id']) ?? 0;
      if (id == 0) return false;

      final now = DateTime.now().toIso8601String();
      final companion = ContractorStaffTableCompanion(
        id: Value(id),
        name: Value(map['name'] as String? ?? ''),
        gender: Value.absentIfNull(map['gender'] as String?),
        contractorId: Value.absentIfNull(_safeParseInt(map['contractorId'])),
        contractorName: Value.absentIfNull(map['contractorName'] as String?),
        companyId: Value.absentIfNull(_safeParseInt(map['companyId'])),
        company: Value.absentIfNull(map['company'] as String?),
        departmentId: Value.absentIfNull(_safeParseInt(map['departmentId'])),
        department: Value.absentIfNull(map['department'] as String?),
        startDate: Value(map['startDate'] as String? ?? now),
        endDate: Value(map['endDate'] as String? ?? now),
        isCharged: Value(map['isCharged'] as bool? ?? false),
        dailyQuota: Value.absentIfNull(
          _safeParseInt(map['dailyQuota']) ?? _safeParseInt(map['daily_quota']),
        ),
        manualMonthlyQuota: Value.absentIfNull(
          _safeParseInt(map['manualMonthlyQuota']) ??
              _safeParseInt(map['manual_monthly_quota']),
        ),
        shiftId: Value.absentIfNull(
          _safeParseInt(map['shiftId']) ?? _safeParseInt(map['shift_id']),
        ),
        allowGroupOrder: Value.absentIfNull(
          map['allowGroupOrder'] as bool? ?? map['allow_group_order'] as bool?,
        ),
        maxOrderCount: Value.absentIfNull(
          _safeParseInt(map['maxOrderCount']) ??
              _safeParseInt(map['max_order_count']),
        ),
        syncStatus: const Value(2),
        syncUpdatedAt: Value(now),
      );

      await _db.insertContractorStaff(
        companion,
        mode: InsertMode.insertOrReplace,
      );

      // Upsert kitchens
      final csKitchens = map['kitchens'] as List<dynamic>?;
      if (csKitchens != null) {
        await _db.deleteContractorStaffKitchensByContractorStaff(id);
        for (final kitchen in csKitchens) {
          if (kitchen is Map<String, dynamic>) {
            final kitchenId = _safeParseInt(kitchen['id']);
            if (kitchenId != null) {
              await _db.insertContractorStaffKitchen(
                ContractorStaffKitchensCompanion(
                  contractorStaffId: Value(id),
                  kitchenId: Value(kitchenId),
                ),
              );
            }
          }
        }
      }

      // Upsert bioData — only replace synced remote templates; keep local
      // unsynced enrollments/revocations so a pull cannot re-activate deleted prints.
      final csBioData = map['bioData'] as List<dynamic>?;
      if (csBioData != null) {
        await _db.deleteSyncedBioDataByContractorStaff(id);
        for (final bio in csBioData) {
          if (bio is Map<String, dynamic>) {
            final bioId = _safeParseInt(bio['id']) ?? 0;
            if (bioId == 0) continue;
            final existingBio = await _db.getBioData(bioId);
            if (existingBio != null && existingBio.syncStatus != 2) {
              continue;
            }
            await _db.upsertBioData(
              BioDataEntriesCompanion(
                id: Value(bioId),
                contractorStaffId: Value(id),
                finger: Value(bio['finger']?.toString() ?? ''),
                dataBase64: Value(bio['data']?.toString() ?? ''),
                isActive: Value(bio['isActive'] as bool? ?? true),
                departmentId: Value.absentIfNull(_safeParseInt(bio['departmentId'])),
                departmentName: Value.absentIfNull(bio['departmentName'] as String?),
                personnelName: Value.absentIfNull(bio['personnelName'] as String?),
                createdAt: Value(bio['createdAt']?.toString() ?? now),
                updatedAt: Value(bio['updatedAt']?.toString() ?? now),
                syncStatus: const Value(2),
                syncUpdatedAt: Value(now),
              ),
            );
          }
        }
      }
      return true;
    } catch (e, stack) {
      _logger.e(
        'RemoteToLocalSyncService: failed to upsert contractor staff: $e',
        stackTrace: stack,
      );
      return false;
    }
  }

  // ─── Dependents Sync ───────────────────────────────────────

  Future<bool> _syncDependents() =>
      _bioDataLock.synchronized(_syncDependentsInner);

  Future<bool> _syncDependentsInner() async {
    try {
      _logger.i('RemoteToLocalSyncService: fetching remote dependents...');
      final posDevices = await _db.getAllPosDevices();
      final posKitchenId = posDevices.isNotEmpty
          ? posDevices.first.kitchenId
          : null;
      final responseData = await _networkAPI.getData(
        '/hr/dependent/sync',
        builder: (data) => data,
        queryParameters: {
        
          if (posKitchenId != null && posKitchenId != 0)
            'kitchenId': posKitchenId,

        },
      );

      List<dynamic>? list;
      if (responseData is List) {
        list = responseData;
      } else if (responseData is Map && responseData['data'] is List) {
        list = responseData['data'] as List<dynamic>;
      }

      if (list == null) {
        _logger.w('RemoteToLocalSyncService: no remote dependents available');
        return false;
      }

      await _db.transaction(() async {
        final remoteIds = <int>{};
        for (final item in list!) {
          if (item is Map<String, dynamic>) {
            // Inactive dependents are excluded from remoteIds so the purge
            // below removes stale locals. Empty-but-successful purges all.
            if (!_isActivePerson(item)) continue;
            await _upsertDependentData(item);
            final id = _safeParseInt(item['id']);
            if (id != null && id != 0) remoteIds.add(id);
          }
        }
        final deleted = await _db.deleteDependentsNotIn(remoteIds);
        if (deleted > 0) {
          _logger.i(
            'RemoteToLocalSyncService: removed $deleted stale dependents',
          );
        }
      });

      _logger.i('RemoteToLocalSyncService: dependents sync completed');
      return true;
    } catch (e) {
      _logger.w('RemoteToLocalSyncService: dependents fetch failed ($e)');
      return false;
    }
  }

  Future<void> _upsertDependentData(Map<String, dynamic> map) async {
    try {
      final id = _safeParseInt(map['id']) ?? 0;
      if (id == 0) return;

      final now = DateTime.now().toIso8601String();
      final companion = DependentsCompanion(
        id: Value(id),
        fullname: Value(map['fullName'] as String? ?? ''),
        status: Value(map['status'] as String? ?? 'active'),
        gender: Value.absentIfNull(map['gender'] as String?),
        staffId: Value.absentIfNull(_safeParseInt(map['staffId'])),
        contractorStaffId: Value.absentIfNull(
          _safeParseInt(map['contractorStaffId']),
        ),
        parentStatus: Value.absentIfNull(map['parentStatus'] as String?),
        syncStatus: const Value(2),
        syncUpdatedAt: Value(now),
      );

      await _db.insertDependent(companion, mode: InsertMode.insertOrReplace);

      // Upsert visits (renewable stay windows; quota is per visit)
      final depVisits = map['visits'] as List<dynamic>?;
      if (depVisits != null) {
        final remoteVisitIds = <int>{};
        for (final visit in depVisits) {
          if (visit is Map<String, dynamic>) {
            final visitId = _safeParseInt(visit['id']) ?? 0;
            if (visitId == 0) continue;
            remoteVisitIds.add(visitId);
            await _db.insertDependentVisit(
              DependentVisitsCompanion(
                id: Value(visitId),
                dependentId: Value(id),
                startDate: Value(visit['startDate']?.toString() ?? now),
                endDate: Value(visit['endDate']?.toString() ?? now),
                status: Value(visit['status']?.toString() ?? 'scheduled'),
                syncStatus: const Value(2),
                syncUpdatedAt: Value(now),
              ),
              mode: InsertMode.insertOrReplace,
            );
          }
        }
        await _db.deleteDependentVisitsNotIn(id, remoteVisitIds);
      }

      // Upsert kitchens
      final depKitchens = map['kitchens'] as List<dynamic>?;
      if (depKitchens != null) {
        await _db.deleteDependentKitchensByDependent(id);
        for (final kitchen in depKitchens) {
          if (kitchen is Map<String, dynamic>) {
            final kitchenId = _safeParseInt(kitchen['id']);
            if (kitchenId != null) {
              await _db.insertDependentKitchen(
                DependentKitchensCompanion(
                  dependentId: Value(id),
                  kitchenId: Value(kitchenId),
                ),
              );
            }
          }
        }
      }

      // Upsert bioData — only replace synced remote templates; keep local
      // unsynced enrollments/revocations so a pull cannot re-activate deleted prints.
      final depBioData = map['bioData'] as List<dynamic>?;
      if (depBioData != null) {
        await _db.deleteSyncedBioDataByDependent(id);
        for (final bio in depBioData) {
          if (bio is Map<String, dynamic>) {
            final bioId = _safeParseInt(bio['id']) ?? 0;
            if (bioId == 0) continue;
            final existingBio = await _db.getBioData(bioId);
            if (existingBio != null && existingBio.syncStatus != 2) {
              continue;
            }
            await _db.upsertBioData(
              BioDataEntriesCompanion(
                id: Value(bioId),
                dependentId: Value(id),
                finger: Value(bio['finger']?.toString() ?? ''),
                dataBase64: Value(bio['data']?.toString() ?? ''),
                isActive: Value(bio['isActive'] as bool? ?? true),
                departmentId: Value.absentIfNull(_safeParseInt(bio['departmentId'])),
                departmentName: Value.absentIfNull(bio['departmentName'] as String?),
                personnelName: Value.absentIfNull(bio['personnelName'] as String?),
                createdAt: Value(bio['createdAt']?.toString() ?? now),
                updatedAt: Value(bio['updatedAt']?.toString() ?? now),
                syncStatus: const Value(2),
                syncUpdatedAt: Value(now),
              ),
            );
          }
        }
      }
    } catch (e, stack) {
      _logger.e(
        'RemoteToLocalSyncService: failed to upsert dependent: $e',
        stackTrace: stack,
      );
    }
  }

  // ─── Shifts Sync ───────────────────────────────────────────

  /// Caches today's scheduled functions (date/state/guest allowance + issued
  /// counts) plus each function's issued-person set, so the POS can trade
  /// offline. The local window check still governs orderability.
  Future<bool> _syncWorkFunctions() async {
    try {
      _logger.i('RemoteToLocalSyncService: fetching work function schedule...');

      final responseData = await _networkAPI.getData(
        '/hr/work-functions/schedule',
        builder: (data) => data,
      );

      List<dynamic>? functionList;
      if (responseData is Map && responseData['data'] is Map) {
        final inner = responseData['data'];
        if (inner['workFunctions'] is List) {
          functionList = inner['workFunctions'] as List<dynamic>;
        }
      } else if (responseData is Map && responseData['workFunctions'] is List) {
        functionList = responseData['workFunctions'] as List<dynamic>;
      }

      if (functionList == null) {
        _logger.w(
          'RemoteToLocalSyncService: unexpected work function payload',
        );
        return false;
      }

      final now = DateTime.now().toIso8601String();
      final rows = <WorkFunctionsCompanion>[];
      final functionIds = <int>[];

      for (final item in functionList) {
        if (item is! Map) continue;
        final map = item;
        final id = _safeParseInt(map['id']);
        if (id == null) continue;

        rows.add(
          WorkFunctionsCompanion.insert(
            id: Value(id),
            functionName: (map['functionName'] as String?) ?? '',
            functionLocation: Value(map['functionLocation'] as String?),
            catererId: Value(_safeParseInt(map['catererId'])),
            ratePerVoucher: Value(
              _safeParseDouble(map['ratePerVoucher']) ?? 0,
            ),
            totalQuantity: Value(_safeParseInt(map['totalQuantity']) ?? 0),
            functionDate: _isoDate(map['functionDate']) ?? '',
            functionStartTime: _timeOnly(map['functionStartTime']),
            functionEndTime: _timeOnly(map['functionEndTime']),
            status: (map['status'] as String?) ?? 'scheduled',
            guestAllowance: Value(_safeParseInt(map['guestAllowance']) ?? 0),
            guestIssued: Value(_safeParseInt(map['guestIssued']) ?? 0),
            state: Value((map['state'] as String?) ?? 'closed'),
            preparedAt: Value(map['preparedAt'] as String?),
            syncStatus: const Value(2),
            syncUpdatedAt: Value(now),
          ),
        );
        functionIds.add(id);
      }

      await _db.replaceWorkFunctions(rows);

      // Offline one-per-person: cache the issued-person set per function.
      for (final id in functionIds) {
        try {
          await _syncFunctionIssuedPersons(id);
        } catch (e) {
          _logger.w(
            'RemoteToLocalSyncService: issued-person pull failed for function $id ($e)',
          );
        }
      }

      _logger.i(
        'RemoteToLocalSyncService: cached ${rows.length} work function(s)',
      );

      return true;
    } catch (e, stack) {
      _logger.e(
        'RemoteToLocalSyncService: failed to sync work functions: $e',
        stackTrace: stack,
      );
      return false;
    }
  }

  /// Pulls who already got a registered voucher for a function.
  Future<void> _syncFunctionIssuedPersons(int functionId) async {
    final responseData = await _networkAPI.getData(
      '/hr/function-orders/issued',
      queryParameters: {'functionId': functionId, 'limit': 2000, 'offset': 0},
      builder: (data) => data,
    );

    List<dynamic>? persons;
    if (responseData is Map && responseData['data'] is Map) {
      final inner = responseData['data'];
      if (inner['persons'] is List) {
        persons = inner['persons'] as List<dynamic>;
      }
    }

    if (persons == null) return;

    final rows = <FunctionIssuedPersonsCompanion>[];
    for (final item in persons) {
      if (item is! Map) continue;
      final employeeType = item['employeeType'] as String?;
      final personId = _safeParseInt(item['personId']);
      if (employeeType == null || personId == null) continue;

      rows.add(
        FunctionIssuedPersonsCompanion.insert(
          functionId: functionId,
          employeeType: employeeType,
          personId: personId,
        ),
      );
    }

    await _db.replaceIssuedPersonsForFunction(functionId, rows);
  }

  /// Normalises H:i, H:i:s or a full ISO timestamp to H:i:ss for local
  /// string comparison against the current clock.
  String _timeOnly(dynamic value) {
    if (value == null) return '';
    final text = value.toString();
    if (text.contains('T')) {
      final time = text.substring(text.indexOf('T') + 1);
      return time.length >= 8 ? time.substring(0, 8) : time.padRight(8, ':0');
    }
    if (text.length == 5) return '$text:00';
    return text;
  }

  Future<bool> _syncShifts() async {
    try {
      _logger.i('RemoteToLocalSyncService: fetching remote shifts...');

      final responseData = await _networkAPI.getData(
        '/hr/shifts',
        builder: (data) => data,
        queryParameters: {'limit': 50, 'offset': 0},
      );

      List<dynamic>? list;
      if (responseData is List) {
        list = responseData;
      } else if (responseData is Map && responseData['shifts'] is List) {
        list = responseData['shifts'] as List<dynamic>;
      }

      if (list == null || list.isEmpty) {
        _logger.w('RemoteToLocalSyncService: no remote shifts available');
        return false;
      }

      await _db.transaction(() async {
        final remoteIds = <int>{};
        for (final item in list!) {
          if (item is Map<String, dynamic>) {
            await _upsertShiftData(item);
            final id = _safeParseInt(item['id']);
            if (id != null && id != 0) remoteIds.add(id);
          }
        }
        await _purgeMissingRows(
          label: 'shift',
          received: list?.length ?? 0,
          limit: 50,
          remoteIds: remoteIds,
          purge: _db.deleteShiftsNotIn,
        );
      });

      _logger.i('RemoteToLocalSyncService: shifts sync completed');
      return true;
    } catch (e) {
      _logger.w('RemoteToLocalSyncService: shifts fetch failed ($e)');
      return false;
    }
  }

  Future<void> _upsertShiftData(Map<String, dynamic> map) async {
    _logger.i('RemoteToLocalSyncService: upserting shift data: $map');
    try {
      final id = _safeParseInt(map['id']) ?? 0;
      if (id == 0) return;

      final now = DateTime.now().toIso8601String();
      final mealTypeIds =
          (map['mealTypeAllowed'] as List<dynamic>?)
              ?.map((e) => _safeParseInt(e['id']) ?? 0)
              .toList() ??
          [];

      final companion = ShiftsCompanion(
        id: Value(id),
        name: Value(map['name'] as String? ?? ''),
        hours: Value(_safeParseInt(map['hours']) ?? 0),
        companyId: Value.absentIfNull(_safeParseInt(map['companyId'])),
        dailyMealQuota: Value(
          _safeParseInt(map['dailyMealQuota']) ??
              _safeParseInt(map['daily_meal_quota']) ??
              0,
        ),
        workingDaysPerMonth: Value(
          _safeParseInt(map['workingDaysPerMonth']) ??
              _safeParseInt(map['working_days_per_month']) ??
              0,
        ),
        syncStatus: const Value(2),
        syncUpdatedAt: Value(now),
      );

      await _db.insertShift(
        companion,
        mealTypeIds: mealTypeIds,
        mode: InsertMode.insertOrReplace,
      );
    } catch (e, stack) {
      _logger.e(
        'RemoteToLocalSyncService: failed to upsert shift: $e',
        stackTrace: stack,
      );
    }
  }

  int? _safeParseInt(dynamic value) {
    if (value is int) return value;
    if (value is double) return value.toInt();
    if (value is String) return int.tryParse(value);
    return null;
  }

  /// Whether a synced person row is active and may be kept on the POS.
  ///
  /// The server serializes `status` as the strings 'active'/'inactive' for
  /// staff, contractor staff, visitors and dependents alike — never a boolean
  /// (`is_active` lives only on kitchen pivots / bio-data rows) and never
  /// `empStatus` (employment classification, unrelated). Contractor staff and
  /// visitors may carry a null status, in which case the stay window decides:
  /// an expired `endDate` means inactive. A wholly missing status key means an
  /// old server build — keep the row rather than purging on uncertainty, so a
  /// POS upgraded ahead of the backend never wipes its directory.
  bool _isActivePerson(Map<String, dynamic> map) {
    if (!map.containsKey('status')) return true;
    final status = map['status'] as String?;
    if (status != null) return status.trim().toLowerCase() == 'active';
    final end = map['endDate'] as String?;
    if (end == null || end.isEmpty) return true;
    final endDay = _parseDate(end);
    if (endDay == null) return true;
    return !_dateOnly(endDay).isBefore(_dateOnly(DateTime.now()));
  }

  /// The manual (no-shift) quota period covering today, if the server has one.
  ///
  /// Shift-derived staff read their allowance from the Shifts row, so only
  /// `source == 'manual'` rows are considered here. Legacy per-meal-type rows
  /// carry no period and are ignored, matching the server's own gate.
  _ManualQuota? _activeManualQuota(dynamic quotas) {
    if (quotas is! List) return null;

    final now = DateTime.now();
    final today = _dateOnly(now);

    _ManualQuota? best;

    for (final item in quotas) {
      if (item is! Map) continue;

      final source =
          (item['source'] as String?)?.trim().toLowerCase() ?? '';
      if (source != 'manual') continue;

      final start = _parseDate(item['periodStart'] ?? item['period_start']);
      final end = _parseDate(item['periodEnd'] ?? item['period_end']);

      final startDay = start == null ? null : _dateOnly(start);
      final endDay = end == null ? null : _dateOnly(end);

      // A window that has not opened yet, or has already closed, is not the
      // period in force. An open-ended window is treated as still running.
      if (startDay != null && startDay.isAfter(today)) continue;
      if (endDay != null && endDay.isBefore(today)) continue;

      // Prefer the most specific window when several overlap.
      if (best == null ||
          (startDay != null && startDay.isAfter(best.start))) {
        best = _ManualQuota(
          daily: _safeParseInt(item['dailyQuota'] ?? item['daily_quota']) ?? 0,
          monthly:
              _safeParseInt(item['monthlyQuota'] ?? item['monthly_quota']) ??
              _safeParseInt(item['total'] ?? item['totalOrderQty']) ??
              0,
          periodStart: _isoDate(item['periodStart'] ?? item['period_start']),
          periodEnd: _isoDate(item['periodEnd'] ?? item['period_end']),
          start: startDay ?? DateTime(1970),
        );
      }
    }

    return best;
  }

  DateTime? _parseDate(dynamic value) {
    if (value == null) return null;
    if (value is DateTime) return value;
    return DateTime.tryParse(value.toString());
  }

  DateTime _dateOnly(DateTime value) =>
      DateTime(value.year, value.month, value.day);

  String? _isoDate(dynamic value) {
    final parsed = _parseDate(value);
    if (parsed == null) return null;
    return '${parsed.year.toString().padLeft(4, '0')}-'
        '${parsed.month.toString().padLeft(2, '0')}-'
        '${parsed.day.toString().padLeft(2, '0')}';
  }

  double? _safeParseDouble(dynamic value) {
    if (value is double) return value;
    if (value is int) return value.toDouble();
    if (value is num) return value.toDouble();
    if (value is String) return double.tryParse(value);
    return null;
  }
}

/// A person-level quota period set directly on a staff member with no shift.
class _ManualQuota {
  const _ManualQuota({
    required this.daily,
    required this.monthly,
    required this.periodStart,
    required this.periodEnd,
    required this.start,
  });

  final int daily;
  final int monthly;
  final String? periodStart;
  final String? periodEnd;
  final DateTime start;
}
