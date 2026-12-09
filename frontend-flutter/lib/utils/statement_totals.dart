/// 对账单合计（纯计算、零依赖，可单测）：
/// perRound=true（默认）=每笔先按当前舍入口径（round 回调）舍入再累加——合计与单笔金额
/// 对账一致（digits=0/1 时原始浮点累加后 2 位会与每笔显示对不上，1.6+1.6 单显 ¥2+¥2 合计却 ¥3）；
/// perRound=false=原始浮点累加（对账单按 2 位导出的旧口径）。
/// 页面调用传 round: Money.round；测试可传 roundMoney(v, carry, digits) 构造任意口径。
library;

/// 出货合计：仅统计明细行日期在 [from,to] 内的行；行日期缺省回退单据日期。
double saleTotalOf(
  List<Map<String, dynamic>> sales,
  String from,
  String to, {
  required bool perRound,
  required double Function(double) round,
}) {
  return saleTotalsOf(sales, from, to, perRound: perRound, round: round).net;
}

/// 出货/退货拆分（退货=负金额行，数量为负）：页面"出货合计"只显示正数，
/// 退货单独显示；欠款仍按 net（正+负）计算。
({double gross, double returns, double net}) saleTotalsOf(
  List<Map<String, dynamic>> sales,
  String from,
  String to, {
  required bool perRound,
  required double Function(double) round,
}) {
  var gross = 0.0;
  var returns = 0.0;
  for (final s in sales) {
    final orderDate = _dateOf(s['happened_at']);
    for (final it in ((s['items'] as List?) ?? []).cast<Map<String, dynamic>>()) {
      final id = '${it['happened_at'] ?? ''}';
      final d = id.length >= 10 ? id.substring(0, 10) : orderDate;
      if (d.compareTo(from) >= 0 && d.compareTo(to) <= 0) {
        final v = (it['amount'] as num?)?.toDouble() ?? 0;
        final rv = perRound ? round(v) : v;
        if (rv < 0) {
          returns += rv;
        } else {
          gross += rv;
        }
      }
    }
  }
  return (gross: gross, returns: returns, net: gross + returns);
}

/// 收款/减免合计：key=amount（实收）| waived（减免）。
double payTotalOf(
  List<Map<String, dynamic>> payments,
  String key, {
  required bool perRound,
  required double Function(double) round,
}) {
  var t = 0.0;
  for (final p in payments) {
    final v = (p[key] as num?)?.toDouble() ?? 0;
    t += perRound ? round(v) : v;
  }
  return t;
}

String _dateOf(Object? v) {
  final s = '$v';
  return s.length >= 10 ? s.substring(0, 10) : s;
}
