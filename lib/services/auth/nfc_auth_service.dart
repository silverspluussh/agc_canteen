import 'dart:async';
import 'package:agc_canteen/core/enums/employee_type.enum.dart';
import 'package:agc_canteen/core/utils/app_log.dart';
import 'package:agc_canteen/services/nfc/nfc_service.dart';
import '../database/app_database.dart';

class NfcAuthService {
  final AppDatabase _db;
  final NfcService _nfc;
  Completer<Card?>? _pendingCompleter;
  StreamSubscription<Map<String, dynamic>>? _subscription;

  NfcAuthService({required AppDatabase db, required NfcService nfc})
    : _db = db,
      _nfc = nfc;

  /// Waits for one NFC tag, looks up the card in the local DB,
  /// and returns the matching [Card] record (with assignedToId + assignedToType).
  /// Optionally filters by [departmentId] to narrow the lookup.
  /// When [groupOrderOnly] is true the card's owner must be authorized for
  /// group orders (staff-type or contractor with `allowGroupOrder == true`).
  Future<Card?> readCard({
    int? departmentId,
    bool groupOrderOnly = false,
  }) async {
    _pendingCompleter?.complete(null);
    await _subscription?.cancel();
    appLog('[NfcAuth] Waiting for NFC tap...', name: 'NFC_AUTH');

    final stream = _nfc.tagStream;
    final completer = Completer<Card?>();
    _pendingCompleter = completer;

    _subscription = stream.listen(
      (tag) async {
        final code = tag['tagId'] as String;

        var match = await _db.getCardByTagId(code, departmentId: departmentId);

        if (match != null &&
            groupOrderOnly &&
            !await _isGroupOrderEligible(match)) {
          appLog(
            '[NfcAuth] Card id=${match.id} is not authorized for group orders',
            name: 'NFC_AUTH',
          );
          match = null;
        }

        if (match != null) {
          appLog(
            '[NfcAuth] Card matched: id=${match.id}, assignedToId=${match.assignedToId}, type=${match.assignedToType}',
            name: 'NFC_AUTH',
          );
        } else {
          appLog('[NfcAuth] No card found for code=$code', name: 'NFC_AUTH');
        }

        await _subscription?.cancel();
        if (!completer.isCompleted) completer.complete(match);
        if (_pendingCompleter == completer) _pendingCompleter = null;
      },
      onError: (error) {
        appLog('[NfcAuth] Stream error: $error', name: 'NFC_AUTH');
        if (!completer.isCompleted) completer.complete(null);
        if (_pendingCompleter == completer) _pendingCompleter = null;
      },
    );

    return completer.future;
  }

  Future<bool> _isGroupOrderEligible(Card card) async {
    final id = card.assignedToId;
    if (id == null) return false;

    final type = EmployeeType.tryParse(card.assignedToType);
    if (type == EmployeeType.contractor) {
      return (await _db.getContractorStaff(id))?.allowGroupOrder == true;
    }
    if (type?.isStaffType ?? false) {
      return (await _db.getStaff(id))?.allowGroupOrder == true;
    }
    if (type == null) {
      final staff = await _db.getStaff(id);
      if (staff != null) return staff.allowGroupOrder == true;
      final contractor = await _db.getContractorStaff(id);
      return contractor?.allowGroupOrder == true;
    }
    return false;
  }

  /// Cancels an in-progress NFC read.
  void cancel() {
    _subscription?.cancel();
    _subscription = null;
    _pendingCompleter?.complete(null);
    _pendingCompleter = null;
  }
}
