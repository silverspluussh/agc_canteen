import 'package:flutter/material.dart';

/// Resolves the department a POS scan should run against.
///
/// A terminal that serves a single department auto-resolves to it, so the
/// operator never has to choose. On a multi-department terminal a department
/// must be selected first: scanning without one searches every enrolled
/// fingerprint, which is both slow and ambiguous.
///
/// Returns the department id to scan with, or null when the operator still
/// needs to pick one.
int? resolveScanDepartmentId({
  required int? selectedDepartmentId,
  required List<int> departmentIds,
}) {
  if (selectedDepartmentId != null) return selectedDepartmentId;
  if (departmentIds.length == 1) return departmentIds.first;
  return null;
}

/// The outcome of gating a scan on a department selection.
sealed class ScanDepartmentResolution {
  const ScanDepartmentResolution();
}

/// The scan may start. The department id is null only when nothing is synced
/// to scope by, which matches the long-standing group-order behaviour.
final class ScanDepartmentReady extends ScanDepartmentResolution {
  const ScanDepartmentReady(this.departmentId);

  final int? departmentId;
}

/// A department must be picked before the scan can start.
final class ScanDepartmentRequired extends ScanDepartmentResolution {
  const ScanDepartmentRequired();
}

/// Resolves what a tapped scan button should do.
///
/// Only a multi-department terminal can block: with nothing synced there is
/// nothing to scope to, so the scan runs unscoped rather than refusing.
ScanDepartmentResolution resolveScanDepartment({
  required int? selectedDepartmentId,
  required List<int> departmentIds,
}) {
  final departmentId = resolveScanDepartmentId(
    selectedDepartmentId: selectedDepartmentId,
    departmentIds: departmentIds,
  );
  if (departmentId == null && departmentIds.length > 1) {
    return const ScanDepartmentRequired();
  }
  return ScanDepartmentReady(departmentId);
}

/// Tells the operator why the scan did not start, before the scan is triggered.
void showSelectDepartmentSnackBar(BuildContext context) {
  ScaffoldMessenger.maybeOf(context)?.showSnackBar(
    const SnackBar(
      content: Text('Please select a department before scanning.'),
      backgroundColor: Colors.red,
    ),
  );
}
