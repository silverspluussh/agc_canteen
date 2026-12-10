import 'package:agc_canteen/core/network/server_health.dart';
import 'package:agc_canteen/services/database/app_database.dart';
import 'package:agc_canteen/services/sync_services/sync_from_local_to_remote.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../../../helpers/mocks.dart';
import '../../../helpers/shared_prefs.dart';
import '../../../helpers/test_database.dart';

/// Parked vouchers must become recoverable without hammering the server.
///
/// - a fresh parked row is skipped until the cooldown
/// - an old parked row is retried automatically
/// - an operator retry re-arms it immediately, but only while online and the
///   server is actually reachable
void main() {
  late AppDatabase db;
  late MockNetworkAPI network;
  late MockConnectivity connectivity;

  setUp(() {
    initMockSharedPreferences();
    db = createTestDatabase();
    network = MockNetworkAPI();
    connectivity = MockConnectivity();
  });

  tearDown(() async {
    await db.close();
  });

  Future<void> insertOrder({
    required int id,
    required int syncStatus,
    required int syncAttempts,
    String? syncUpdatedAt,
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
      ),
    );
  }

  void stubOnline({bool online = true}) {
    when(
      () => connectivity.checkConnectivity(),
    ).thenAnswer((_) async => [online ? ConnectivityResult.wifi : ConnectivityResult.none]);
  }

  void stubPushAccepted() {
    when(
      () => network.postData<dynamic>(
        any(),
        data: any(named: 'data'),
        builder: any(named: 'builder'),
      ),
    ).thenAnswer((_) async => <String, dynamic>{});
  }

  Future<LocalToRemoteSyncService> buildService({
    ServerStatus health = ServerStatus.ok,
    Future<ServerStatus> Function()? healthCheck,
  }) async {
    await seedPosDevice(db);
    await seedMealType(db);
    return LocalToRemoteSyncService(
      db: db,
      networkAPI: network,
      connectivity: connectivity,
      serverHealthCheck: healthCheck ?? () async => health,
    );
  }

  group('background sync', () {
    test('skips a freshly parked order', () async {
      stubOnline();
      await insertOrder(id: 1, syncStatus: 4, syncAttempts: 5, syncUpdatedAt: DateTime.now().toIso8601String());
      final service = await buildService();

      final result = await service.syncSingleOrders();

      expect(result.pushed, isEmpty);
      verifyNever(
        () => network.postData<dynamic>(
          any(),
          data: any(named: 'data'),
          builder: any(named: 'builder'),
        ),
      );
      expect((await db.getOrder(1))!.syncStatus, 4);
    });

    test('re-pushes a parked order once the cooldown expires', () async {
      stubOnline();
      stubPushAccepted();
      final old = DateTime.now().subtract(const Duration(hours: 2)).toIso8601String();
      await insertOrder(id: 1, syncStatus: 4, syncAttempts: 5, syncUpdatedAt: old);
      final service = await buildService();

      final result = await service.syncSingleOrders();

      expect(result.pushed['orders'], 1);
      verify(
        () => network.postData<dynamic>(
          any(),
          data: any(named: 'data'),
          builder: any(named: 'builder'),
        ),
      ).called(1);
      expect((await db.getOrder(1))!.syncStatus, 2);
    });
  });

  group('operator retry', () {
    test('re-arms and pushes a fresh parked order', () async {
      stubOnline();
      stubPushAccepted();
      await insertOrder(id: 1, syncStatus: 4, syncAttempts: 5, syncUpdatedAt: DateTime.now().toIso8601String());
      final service = await buildService();

      final result = await service.retryFailedOrders();

      expect(result.pushed['orders'], 1);
      expect((await db.getOrder(1))!.syncStatus, 2);
    });

    test('does nothing offline and leaves the attempt counter untouched', () async {
      stubOnline(online: false);
      var healthChecks = 0;
      await insertOrder(id: 1, syncStatus: 4, syncAttempts: 5, syncUpdatedAt: DateTime.now().toIso8601String());
      final service = await buildService(
        healthCheck: () async {
          healthChecks++;
          return ServerStatus.ok;
        },
      );

      final result = await service.retryFailedOrders();

      expect(result.errors.single, 'No internet connection');
      expect(healthChecks, 0, reason: 'no probe without connectivity');
      verifyNever(
        () => network.postData<dynamic>(
          any(),
          data: any(named: 'data'),
          builder: any(named: 'builder'),
        ),
      );
      final order = await db.getOrder(1);
      expect(order!.syncStatus, 4);
      expect(order.syncAttempts, 5);
    });

    test('does not re-arm while the server is unreachable', () async {
      stubOnline();
      await insertOrder(id: 1, syncStatus: 4, syncAttempts: 5, syncUpdatedAt: DateTime.now().toIso8601String());
      final service = await buildService(health: ServerStatus.unreachable);

      final result = await service.retryFailedOrders();

      expect(result.errors.single, contains('Server unreachable'));
      verifyNever(
        () => network.postData<dynamic>(
          any(),
          data: any(named: 'data'),
          builder: any(named: 'builder'),
        ),
      );
      final order = await db.getOrder(1);
      expect(order!.syncStatus, 4);
      expect(order.syncAttempts, 5);
    });
  });
}
