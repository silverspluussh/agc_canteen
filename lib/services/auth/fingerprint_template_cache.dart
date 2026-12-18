import '../database/app_database.dart';

/// In-memory cache of active fingerprint templates, grouped by the owner's
/// department.
///
/// Building the cache reads the whole bio-data table and resolves each row's
/// department through its parent entity (see
/// [AppDatabase.activeBioDataDepartments]). That is far too much work to repeat
/// on every tap, so it is built lazily once per snapshot and reused until
/// something changes.
///
/// Call [invalidate] whenever bio-data or the entities that resolve a
/// template's department change: after a sync pull, and after a local
/// enrollment.
class FingerprintTemplateCache {
  final AppDatabase _db;

  Future<_FingerprintSnapshot>? _snapshot;

  FingerprintTemplateCache({required AppDatabase db}) : _db = db;

  /// Active templates whose owner belongs to [departmentId].
  Future<List<BioDataEntry>> forDepartment(int departmentId) async {
    final snapshot = await _load();
    return snapshot.byDepartment[departmentId] ?? const [];
  }

  /// Every active template, including rows whose owner has no department.
  ///
  /// Used only as a fallback when no department is known — the normal path is
  /// [forDepartment].
  Future<List<BioDataEntry>> all() async => (await _load()).all;

  /// Active templates whose owner is authorized for group orders, optionally
  /// narrowed to [departmentId].
  ///
  /// Only staff-type and contractor owners with `allowGroupOrder == true` are
  /// eligible. Dependents and visitors are excluded.
  Future<List<BioDataEntry>> forGroupOrder({int? departmentId}) async {
    final snapshot = await _load();
    if (departmentId == null) return snapshot.groupOrderAll;
    return snapshot.groupOrderByDepartment[departmentId] ?? const [];
  }

  /// Drops the snapshot so the next read rebuilds from the database.
  void invalidate() => _snapshot = null;

  Future<_FingerprintSnapshot> _load() => _snapshot ??= _build();

  Future<_FingerprintSnapshot> _build() async {
    final entries = await _db.getActiveBioData();
    if (entries.isEmpty) {
      return const _FingerprintSnapshot(
        all: [],
        byDepartment: {},
        groupOrderAll: [],
        groupOrderByDepartment: {},
      );
    }

    final departments = await _db.activeBioDataDepartments();
    final eligibleStaff = await _db.groupOrderEligibleStaffIds();
    final eligibleContractors = await _db
        .groupOrderEligibleContractorStaffIds();
    final byDepartment = <int, List<BioDataEntry>>{};
    final groupOrderAll = <BioDataEntry>[];
    final groupOrderByDepartment = <int, List<BioDataEntry>>{};

    bool isGroupOrderEligible(BioDataEntry entry) {
      final staffId = entry.staffId;
      if (staffId != null) return eligibleStaff.contains(staffId);
      final contractorId = entry.contractorStaffId;
      if (contractorId != null) {
        return eligibleContractors.contains(contractorId);
      }
      return false;
    }

    for (final entry in entries) {
      final departmentId = departments[entry.id];
      if (departmentId != null) {
        byDepartment.putIfAbsent(departmentId, () => []).add(entry);
      }
      if (!isGroupOrderEligible(entry)) continue;
      groupOrderAll.add(entry);
      if (departmentId != null) {
        groupOrderByDepartment.putIfAbsent(departmentId, () => []).add(entry);
      }
    }

    return _FingerprintSnapshot(
      all: entries,
      byDepartment: byDepartment,
      groupOrderAll: groupOrderAll,
      groupOrderByDepartment: groupOrderByDepartment,
    );
  }
}

class _FingerprintSnapshot {
  const _FingerprintSnapshot({
    required this.all,
    required this.byDepartment,
    required this.groupOrderAll,
    required this.groupOrderByDepartment,
  });

  final List<BioDataEntry> all;
  final Map<int, List<BioDataEntry>> byDepartment;
  final List<BioDataEntry> groupOrderAll;
  final Map<int, List<BioDataEntry>> groupOrderByDepartment;
}
