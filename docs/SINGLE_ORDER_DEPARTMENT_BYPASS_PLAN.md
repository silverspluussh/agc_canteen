# Single Order Department Bypass — Implementation & Technical Specification Plan

**Status:** Proposed / Ready for Implementation  
**Target:** `agc_canteen` (Flutter POS)  
**Reference Document:** `docs/FINGERPRINT_AUTH_PERFORMANCE_PLAN.md`  
**Date:** October 2026  

---

## 1. Executive Summary

In current canteen operations, the Single Order flow ([SingleAuthPosPage](file:///Users/emmanueldevi/Documents/TechnoSmart/AGC/agc_canteen/lib/views/auth/single_auth_pos.dart)) requires the operator or employee to select a department before scanning a fingerprint or tapping an NFC card. 

While this restriction was originally introduced to minimize 1:N fingerprint search pools, it introduces significant friction in high-volume canteen queues. Stakeholders have requested to **completely remove department selection from the Single Order flow**, making single-voucher generation a true **tap-and-go** process. 

**Group Orders** ([GroupOrderAuthPos](file:///Users/emmanueldevi/Documents/TechnoSmart/AGC/agc_canteen/lib/views/auth/group_order_auth_pos.dart)) also make department selection **optional**. To keep unscoped scans fast and unambiguous, group-order scans always filter candidates to staff/contractor owners with `allowGroupOrder == true` before running biometric verification.

---

## 2. Context & Architectural Feasibility

### 2.1 The Underlying Services Already Support Unscoped Scans
The application's core auth stack was designed with optional `departmentId` parameters:
- `PosAuthService.authenticateWithFingerprint({int? departmentId})`
- `PosAuthService.authenticateWithNfc({int? departmentId})`
- `FingerprintAuthService.authenticate({int? departmentId})`:
  ```dart
  final rows = departmentId == null
      ? await _templateCache.all()
      : await _templateCache.forDepartment(departmentId);
  ```
- `NfcAuthService.readCard({int? departmentId})` / `AppDatabase.getCardByTagId(tagId, {int? departmentId})`:
  ```dart
  final query = select(cards)..where((t) => t.tagId.equals(tagId));
  if (departmentId != null) {
    query.where((t) => t.departmentId.equals(departmentId));
  }
  return query.getSingleOrNull();
  ```

Passing `departmentId: null` for Single Orders requires **no breaking backend or database schema migrations**.

### 2.2 Performance Mitigation in Native Android Code
Running an unscoped 1:N fingerprint search across all enrolled templates carries a theoretical latency risk. However, the existing implementation already contains performance mitigations:
1. **In-Memory Cache**: Active templates are cached in `_templateCache.all()`, avoiding repetitive SQLite disk reads.
2. **Native Batch Execution**: The entire template collection is sent in one MethodChannel invocation to Kotlin (`verifyBatch`).
3. **Early-Exit Short Circuit**:
   ```kotlin
   // FingerprintPlugin.kt (line 384)
   if (bestScore >= 95) break
   ```
   For clean prints, the comparison stops immediately upon reaching a score $\ge 95$ without scanning the entire list.
4. **NFC Card Lookups are Instant**:
   Hardware NFC UIDs (`tagId`) are unique. Without a department filter, NFC authentication executes a single indexed SQLite lookup in $< 5\text{ ms}$.

---

## 3. Scope of Changes

### 3.1 Files to Modify

| File | Change Summary |
|---|---|
| [lib/views/auth/single_auth_pos.dart](file:///Users/emmanueldevi/Documents/TechnoSmart/AGC/agc_canteen/lib/views/auth/single_auth_pos.dart) | • Remove `_selectedDepartmentId` state variable and department auto-select listeners.<br>• Remove `DepartmentSearchField` widget and `"Select Department"` header.<br>• Remove `_resolveDepartmentForScan()` gating.<br>• Call `authenticate(departmentId: null)` and `authenticateWithNfc(departmentId: null)`.<br>• Enable Biometric and Card buttons immediately once the reader initializes. |

### 3.2 Files Left Intact (No Changes Required)

| File | Reason |
|---|---|
| [lib/views/auth/group_order_auth_pos.dart](file:///Users/emmanueldevi/Documents/TechnoSmart/AGC/agc_canteen/lib/views/auth/group_order_auth_pos.dart) | Department is optional; scans always pass `groupOrderOnly: true` so only staff/contractor owners with `allowGroupOrder == true` are candidates. |
| [lib/views/auth/scan_department.dart](file:///Users/emmanueldevi/Documents/TechnoSmart/AGC/agc_canteen/lib/views/auth/scan_department.dart) | Shared resolution helper: selected department wins, single department auto-resolves, multi-department with no selection is unscoped. |
| [lib/controllers/auth_controller.dart](file:///Users/emmanueldevi/Documents/TechnoSmart/AGC/agc_canteen/lib/controllers/auth_controller.dart) | Already accepts optional `int? departmentId`. |
| [lib/services/auth/pos_auth_service.dart](file:///Users/emmanueldevi/Documents/TechnoSmart/AGC/agc_canteen/lib/services/auth/pos_auth_service.dart) | Already accepts optional `int? departmentId`. |
| [test/unit/views/scan_department_test.dart](file:///Users/emmanueldevi/Documents/TechnoSmart/AGC/agc_canteen/test/unit/views/scan_department_test.dart) | Validates group order department resolution behavior. |

---

## 4. UI Comparison (Single Order Page)

### Before (Current)
```
+-------------------------------------------------------+
|  [Group Order]                     (Reload)  (Settings)|
+-------------------------------------------------------+
|                Generate Meal Voucher                  |
|                  Select Department                    |
|             [ PosModeIndicator (General) ]            |
|       [ Dropdown: Select Department / Search... ]     |
|                                                       |
|                  (( Biometric Glow ))                 |
|                                                       |
|        [ Biometric Login ]       [ Tap Card ]         |
|   (Buttons disabled until department is chosen)       |
+-------------------------------------------------------+
```

### After (Proposed)
```
+-------------------------------------------------------+
|  [Group Order]                     (Reload)  (Settings)|
+-------------------------------------------------------+
|                Generate Meal Voucher                  |
|             [ PosModeIndicator (General) ]            |
|                                                       |
|                                                       |
|                  (( Biometric Glow ))                 |
|                                                       |
|                                                       |
|        [ Biometric Login ]       [ Tap Card ]         |
|         (Ready immediately — tap and go!)             |
+-------------------------------------------------------+
```

---

## 5. Risk Assessment & Operational Safeguards

1. **Unregistered Finger Scan (Worst-Case Search)**:
   - *Behavior*: If an unregistered person places their finger, the native loop scans 100% of the active templates before failing (~1.0–1.8 seconds on large template sets).
   - *Safeguard*: The UI displays the existing `Scanning...` progress indicator with a red **Cancel** button, allowing the cashier or user to abort.
2. **False Acceptance Protection**:
   - The verification threshold remains locked at **80** (with **95** for early acceptance), preventing loose cross-matches even in a larger pool.
3. **Audit Trail Integrity**:
   - The person's resolved department is still recorded via their entity linkage (`staff.departmentId`, `contractorStaff.departmentId`, etc.) in the activity log and order sync payload, ensuring backcharge reporting is unaffected.

---

## 6. Implementation & Verification Checklist

- [ ] **Code Update**: Modify `single_auth_pos.dart` to remove the department dropdown and trigger unscoped authentication.
- [ ] **Single Order Biometrics**: Verify single fingerprint scan matches correctly and issues voucher.
- [ ] **Single Order NFC**: Verify single NFC tap matches card and issues voucher without department prompt.
- [x] **Group Order Department Optional + Eligibility Filter**: Verify `/group-order` runs with or without a department and only matches staff/contractor owners authorized for group orders; quota checks remain enforced.
- [ ] **Sync Verification**: Verify generated orders sync properly with `/pos/order/create-bulk`.
