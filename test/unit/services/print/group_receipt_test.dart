import 'dart:convert';

import 'package:agc_canteen/services/print/group_receipt.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const codes = ['ORD-ST-261204-000123', 'ORD-ST-261204-000124'];

  List<String> build({String? description}) => buildGroupReceiptLines(
    header: 'AGCL CANTEEN',
    staffName: 'Jane Doe',
    mealType: 'lunch',
    time: DateTime(2026, 12, 4, 12, 30),
    orderCodes: codes,
    description: description,
  );

  test('lists every voucher code and the total count', () {
    final lines = build();

    expect(lines, contains('Vouchers: 2'));
    expect(lines.where((line) => line.contains('ORD-')), [
      '1. ${codes[0]}',
      '2. ${codes[1]}',
    ]);
  });

  test('shows the meal label and time', () {
    final lines = build();

    expect(lines, contains('Meal:     Lunch'));
    expect(lines, contains('Time:     2026-12-04 12:30'));
  });

  test('prints a description only when one is supplied', () {
    expect(
      build(description: 'Finance team'),
      contains('Description: Finance team'),
    );
    expect(build().where((line) => line.startsWith('Description:')), isEmpty);
  });

  test('the ESC/POS bytes contain the human-readable receipt', () {
    final text = utf8.decode(
      buildGroupReceiptBytes(
        header: 'AGCL CANTEEN',
        staffName: 'Jane Doe',
        mealType: 'lunch',
        time: DateTime(2026, 12, 4, 12, 30),
        orderCodes: codes,
      ),
    );

    expect(text, contains('[GROUP ORDER]'));
    expect(text, contains('Vouchers: 2'));
    expect(text, contains('1. ${codes[0]}'));
    expect(text, contains('2. ${codes[1]}'));
  });
}
