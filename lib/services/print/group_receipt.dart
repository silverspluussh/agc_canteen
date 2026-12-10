import 'dart:typed_data';

/// Text lines for a single group-order receipt.
///
/// The POS stores one order row per voucher so sync, quota and reporting keep
/// working, but the operator only needs one printed proof of the group. Every
/// voucher code is listed so the sheet can still be reconciled.
List<String> buildGroupReceiptLines({
  required String header,
  required String staffName,
  required String mealType,
  required DateTime time,
  required List<String> orderCodes,
  String? description,
}) {
  String pad(int n) => n.toString().padLeft(2, '0');
  final date =
      '${time.year}-${pad(time.month)}-${pad(time.day)} '
      '${pad(time.hour)}:${pad(time.minute)}';
  final mealLabel = mealType.isEmpty
      ? ''
      : mealType[0].toUpperCase() + mealType.substring(1).replaceAll('_', ' ');

  final lines = <String>[
    '====================',
    header,
    '    [GROUP ORDER]',
    '====================',
    'Time:     $date',
    'Staff:    $staffName',
    'Meal:     $mealLabel',
    'Vouchers: ${orderCodes.length}',
    '--------------------',
  ];

  if (description != null && description.trim().isNotEmpty) {
    lines.add('Description: $description');
    lines.add('--------------------');
  }

  lines.add('Voucher Codes');
  for (var i = 0; i < orderCodes.length; i++) {
    lines.add('${i + 1}. ${orderCodes[i]}');
  }
  lines.add('--------------------');
  lines.add('     THANK YOU!');
  lines.add('');

  return lines;
}

/// ESC/POS bytes for [buildGroupReceiptLines], ready to send to the printer.
Uint8List buildGroupReceiptBytes({
  required String header,
  required String staffName,
  required String mealType,
  required DateTime time,
  required List<String> orderCodes,
  String? description,
}) {
  final lines = buildGroupReceiptLines(
    header: header,
    staffName: staffName,
    mealType: mealType,
    time: time,
    orderCodes: orderCodes,
    description: description,
  );

  const init = [0x1B, 0x40];
  const center = [0x1B, 0x61, 0x01];
  const left = [0x1B, 0x61, 0x00];

  final b = BytesBuilder()..add(init);
  b.add(center);
  for (final line in lines.take(4)) {
    b.add('$line\n'.codeUnits);
  }
  b.add(left);
  for (final line in lines.skip(4)) {
    b.add('$line\n'.codeUnits);
  }

  return Uint8List.fromList(b.toBytes());
}
