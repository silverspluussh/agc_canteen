import 'package:agc_canteen/services/database/app_database.dart';
// drift exports isNull/isNotNull too, which collide with package:matcher.
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../../helpers/test_database.dart';

/// Pins the invariant behind the phantom "pending" counters: the number shown
/// on the Sync screen must always equal the number of rows the push loop will
/// actually pick up. Parked rows (status 4 / attempt cap) stay hidden until the
/// cooldown expires, then rejoin the queue automatically.
void main() {
  late AppDatabase db;

  setUp(() {
    db = createTestDatabase();
  });

  tearDown(() async {
    await db.close();
  });

  Future<void> insertOrder({
    required int id,
    int syncStatus = 0,
    int syncAttempts = 0,
    String? syncUpdatedAt,
    String? lastSyncError,
  }) async {
    final now = DateTime.now().toIso8601String();
    await db.insertOrder(
      OrdersCompanion.insert(
        id: Value(id),
        uuid: 'uuid-$id',
        orderCode: 'ORD-$id',
        status: 'completed',
        orderType: 'single',
        mealType: 'breakfast',
        total: 1,
        groupCount: 1,
        orderedById: 1,
        employeeType: 'permanent',
        createdAt: now,
        updatedAt: now,
        syncStatus: Value(syncStatus),
        syncAttempts: Value(syncAttempts),
        syncUpdatedAt: Value.absentIfNull(syncUpdatedAt),
        lastSyncError: Value.absentIfNull(lastSyncError),
      ),
    );
  }

  group('orders', () {
    test('count and fetch agree for pending, synced, retryable and parked rows', () async {
      await insertOrder(id: 1);
      await insertOrder(id: 2, syncStatus: 2, syncAttempts: 1);
      await insertOrder(id: 3, syncStatus: 3, syncAttempts: 2);
      await insertOrder(
        id: 4,
        syncStatus: 4,
        syncAttempts: 5,
        syncUpdatedAt: DateTime.now().toIso8601String(),
        lastSyncError: 'boom',
      );

      final pushable = await db.getUnsyncedOrders();
      expect(pushable.map((o) => o.id), unorderedEquals([1, 3]));
      expect(await db.countUnsyncedOrders(), pushable.length);

      final failed = await db.getFailedOrders();
      expect(failed.map((o) => o.id), [4]);
      expect(await db.countFailedOrders(), failed.length);
      expect(failed.single.lastSyncError, 'boom');
    });

    test('a parked row rejoins the queue once the cooldown expires', () async {
      final old = DateTime.now().subtract(const Duration(hours: 2)).toIso8601String();
      await insertOrder(id: 1, syncStatus: 4, syncAttempts: 5, syncUpdatedAt: old, lastSyncError: 'server down');

      expect((await db.getUnsyncedOrders()).map((o) => o.id), contains(1));
      expect(await db.countUnsyncedOrders(), 1);
      expect(await db.countFailedOrders(), 0, reason: 'an auto-retryable row is pending, not failed');
      expect(await db.getFailedOrders(), isEmpty);
    });

    test('manual mode returns every non-synced row', () async {
      await insertOrder(id: 1);
      await insertOrder(id: 2, syncStatus: 2);
      await insertOrder(id: 3, syncStatus: 4, syncAttempts: 5, syncUpdatedAt: DateTime.now().toIso8601String());

      final all = await db.getUnsyncedOrders(includeExhausted: true);
      expect(all.map((o) => o.id), unorderedEquals([1, 3]));
    });

    test('re-arming resets status and attempt budget', () async {
      await insertOrder(id: 1, syncStatus: 4, syncAttempts: 5, syncUpdatedAt: DateTime.now().toIso8601String());

      await db.rearmFailedOrders();

      final order = await db.getOrder(1);
      expect(order!.syncStatus, 3);
      expect(order.syncAttempts, 0);
    });
  });

  group('function orders', () {
    Future<void> insertFunctionOrder({
      required int id,
      int syncStatus = 0,
      int syncAttempts = 0,
      String? syncUpdatedAt,
    }) async {
      final now = DateTime.now().toIso8601String();
      await db.insertFunctionOrder(
        FunctionOrdersCompanion.insert(
          id: Value(id),
          uuid: 'fn-uuid-$id',
          orderCode: 'FN-$id',
          functionId: 1,
          functionName: 'Launch',
          status: 'completed',
          mealType: 'breakfast',
          orderedById: 1,
          employeeType: 'permanent',
          createdAt: now,
          updatedAt: now,
          syncStatus: Value(syncStatus),
          syncAttempts: Value(syncAttempts),
          syncUpdatedAt: Value.absentIfNull(syncUpdatedAt),
        ),
      );
    }

    test('count and fetch agree and parked rows recover after cooldown', () async {
      await insertFunctionOrder(id: 1);
      await insertFunctionOrder(id: 2, syncStatus: 2);
      await insertFunctionOrder(id: 3, syncStatus: 4, syncAttempts: 5, syncUpdatedAt: DateTime.now().toIso8601String());

      expect((await db.getUnsyncedFunctionOrders()).map((o) => o.id), [1]);
      expect(await db.countUnsyncedFunctionOrders(), (await db.getUnsyncedFunctionOrders()).length);
      expect(await db.countFailedFunctionOrders(), 1);

      await db.rearmFailedFunctionOrders();
      final recovered = await db.getFunctionOrder(3);
      expect(recovered!.syncStatus, 3);
      expect(recovered.syncAttempts, 0);
    });
  });

  group('bio data', () {
    Future<void> insertBioData({
      required int id,
      int syncStatus = 0,
      int syncAttempts = 0,
      String? syncUpdatedAt,
    }) async {
      final now = DateTime.now().toIso8601String();
      await db.insertBioData(
        BioDataEntriesCompanion.insert(
          id: Value(id),
          finger: 'thumb',
          dataBase64: 'template-$id',
          createdAt: now,
          updatedAt: now,
          syncStatus: Value(syncStatus),
          syncAttempts: Value(syncAttempts),
          syncUpdatedAt: Value.absentIfNull(syncUpdatedAt),
        ),
      );
    }

    test('count and fetch agree and parked rows recover after cooldown', () async {
      await insertBioData(id: 1);
      await insertBioData(id: 2, syncStatus: 2);
      await insertBioData(id: 3, syncStatus: 4, syncAttempts: 5, syncUpdatedAt: DateTime.now().toIso8601String());

      expect((await db.getUnsyncedBioData()).map((e) => e.id), [1]);
      expect(await db.countUnsyncedBioData(), (await db.getUnsyncedBioData()).length);
      expect(await db.countFailedBioData(), 1);

      await db.rearmFailedBioData();
      final recovered = await db.getBioData(3);
      expect(recovered!.syncStatus, 3);
      expect(recovered.syncAttempts, 0);
    });
  });
}
