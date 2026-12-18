/// Resolves the department a POS scan should run against.
///
/// A terminal that serves a single department auto-resolves to it, so the
/// operator never has to choose. A selected department always wins. On a
/// multi-department terminal with no selection the scan runs unscoped; callers
/// that need a narrower candidate pool apply their own eligibility filter
/// (for example, group orders only search staff authorized for group orders).
int? resolveScanDepartmentId({
  required int? selectedDepartmentId,
  required List<int> departmentIds,
}) {
  if (selectedDepartmentId != null) return selectedDepartmentId;
  if (departmentIds.length == 1) return departmentIds.first;
  return null;
}
