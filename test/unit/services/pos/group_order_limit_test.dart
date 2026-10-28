import 'package:agc_canteen/services/pos/group_order_limit.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('checkGroupOrderLimit', () {
    test('allows any count when no maximum is configured', () {
      expect(
        checkGroupOrderLimit(requested: 100, maxOrderCount: null).allowed,
        isTrue,
      );
    });

    test('treats zero as no maximum', () {
      expect(
        checkGroupOrderLimit(requested: 100, maxOrderCount: 0).allowed,
        isTrue,
      );
    });

    test('allows a count equal to the maximum', () {
      expect(
        checkGroupOrderLimit(requested: 10, maxOrderCount: 10).allowed,
        isTrue,
      );
    });

    test('blocks a count above the maximum', () {
      final decision = checkGroupOrderLimit(requested: 11, maxOrderCount: 10);

      expect(decision.allowed, isFalse);
      expect(decision.message, 'Group orders are limited to 10 vouchers.');
    });

    test('uses singular copy for a maximum of one', () {
      final decision = checkGroupOrderLimit(requested: 2, maxOrderCount: 1);

      expect(decision.allowed, isFalse);
      expect(decision.message, 'Group orders are limited to 1 voucher.');
    });
  });
}
