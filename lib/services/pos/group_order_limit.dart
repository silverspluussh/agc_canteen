class GroupOrderLimitDecision {
  final bool allowed;
  final String? message;

  const GroupOrderLimitDecision._({required this.allowed, this.message});

  const GroupOrderLimitDecision.allowed() : this._(allowed: true);

  const GroupOrderLimitDecision.blocked(String message)
    : this._(allowed: false, message: message);
}

GroupOrderLimitDecision checkGroupOrderLimit({
  required int requested,
  int? maxOrderCount,
}) {
  if (maxOrderCount == null || maxOrderCount <= 0) {
    return const GroupOrderLimitDecision.allowed();
  }
  if (requested <= maxOrderCount) {
    return const GroupOrderLimitDecision.allowed();
  }
  final unit = maxOrderCount == 1 ? 'voucher' : 'vouchers';
  return GroupOrderLimitDecision.blocked(
    'Group orders are limited to $maxOrderCount $unit.',
  );
}
