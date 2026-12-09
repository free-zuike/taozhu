/// 本地统计聚合（原生端零网络：所有统计从本地镜像计算，秒开；Web 无本地库 → 直连 API）。
/// 与后端 /stats/* 响应字段同形，页面渲染零改动。去单据化后主记录=行级（sale_items/purchase_items）。
import 'local_db.dart';
import 'utils/money.dart';

/// 本地镜像按区间+店铺聚合出货/毛利/收款/进货/欠款（与 /stats/summary 同形）
/// kind='purchase'：换成进货口径（无店铺维度、无毛利/欠款，sales_total=进货额）
Future<Map<String, dynamic>?> localSummary(String start, String end, String? clientId, {String kind = 'sale'}) async {
  final isBuy = kind == 'purchase';
  final rows = await LocalDb.getAll(isBuy ? 'purchase_items' : 'sale_items');
  final pays = await LocalDb.getAll('payments');
  final buys = await LocalDb.getAll('purchase_items');
  final sel = clientId ?? '';
  final inRange = (String h) => h.isNotEmpty && h.compareTo(start) >= 0 && h.compareTo(end) <= 0;
  double sold = 0, gross = 0, paid = 0, purchase = 0, debt = 0;
  var count = 0;
  if (!isBuy) {
    // 未回款 = 截止 end 累计出货（按各店抹零配置分组向下取整） − 累计收款（逐笔先舍入再累加），
    // 与服务端 /stats/summary debt 口径一致
    final cfgById = <String, ({String stage, String unit, double? carry})>{
      for (final c in await LocalDb.getAllByName('clients'))
        '${c['id']}': normalizeRoundConfig(c['round_stage'], c['round_unit'], c['round_carry']),
    };
    final debtRows = rows.where((r) {
      final h = '${r['happened_at'] ?? ''}';
      return (sel.isEmpty || '${r['client_id'] ?? ''}' == sel) && h.isNotEmpty && h.compareTo(end) <= 0;
    }).toList();
    final saleDebt = sel.isNotEmpty
        ? salesSideRoundedLocal(debtRows, cfgById[sel]?.stage ?? 'none', cfgById[sel]?.unit ?? 'yuan', cfgById[sel]?.carry)
        : salesSideRoundedByClient(debtRows, cfgById).values.fold(0.0, (a, b) => a + b);
    final paidDebt = pays.where((p) {
      final h = '${p['happened_at'] ?? ''}';
      return (sel.isEmpty || '${p['client_id'] ?? ''}' == sel) && h.isNotEmpty && h.compareTo(end) <= 0;
    }).fold(0.0, (s, p) => s + Money.round(((p['amount'] as num?)?.toDouble() ?? 0) + ((p['waived'] as num?)?.toDouble() ?? 0)));
    debt = saleDebt - paidDebt;
  }
  for (final r in rows) {
    if (!isBuy) {
      final cid = '${r['client_id'] ?? ''}';
      if (sel.isNotEmpty && cid != sel) continue;
    }
    final h = '${r['happened_at'] ?? ''}';
    final amt = (r['amount'] as num?)?.toDouble() ?? 0;
    if (!inRange(h)) continue;
    sold += amt;
    count++;
    if (!isBuy) {
      final qty = (r['quantity'] as num?)?.toDouble() ?? 0;
      gross += (((r['sale_price'] as num?)?.toDouble() ?? 0) - ((r['cost_price'] as num?)?.toDouble() ?? 0)) * qty;
    }
  }
  for (final p in pays) {
    if (isBuy) break;
    final cid = '${p['client_id'] ?? ''}';
    if (sel.isNotEmpty && cid != sel) continue;
    final amt = ((p['amount'] as num?)?.toDouble() ?? 0) + ((p['waived'] as num?)?.toDouble() ?? 0);
    final h = '${p['happened_at'] ?? ''}';
    if (inRange(h)) paid += amt;
  }
  for (final b in buys) {
    final h = '${b['happened_at'] ?? ''}';
    if (inRange(h)) purchase += (b['amount'] as num?)?.toDouble() ?? 0;
  }
  return {
    'sales_total': _r(sold), 'gross_profit': _r(gross), 'paid_total': _r(isBuy ? 0 : paid),
    'purchase_total': _r(isBuy ? sold : purchase), 'debt': _r(isBuy ? 0 : debt), 'sales_count': count, 'can_see_profit': true,
  };
}

/// 每日聚合（与 /stats/daily 同形）：days: [{day, sales_total, gross_profit, paid_total}]；kind=purchase 换进货口径。
/// 全部店铺+出货：另附 shop_days 按店按日序列（[{client_id, client_name, day, sales_total}]，多色折线用）
Future<Map<String, dynamic>> localDaily(String start, String end, String? clientId, {String kind = 'sale'}) async {
  final isBuy = kind == 'purchase';
  final rows = await LocalDb.getAll(isBuy ? 'purchase_items' : 'sale_items');
  final pays = await LocalDb.getAll('payments');
  final byDay = <String, Map<String, double>>{};
  void acc(String day, String k, double v) {
    (byDay[day] ??= {'sales_total': 0, 'gross_profit': 0, 'paid_total': 0})[k] =
        (byDay[day]![k] ?? 0) + v;
  }
  // 全部店铺+出货：按店按日累加（多色折线数据源；与服务端 /stats/daily shop_days 同形）
  final allShops = !isBuy && clientId == null;
  final shopDay = <String, Map<String, double>>{}; // cid → day → amount
  for (final r in rows) {
    if (!isBuy && clientId != null && '${r['client_id'] ?? ''}' != clientId) continue;
    final h = '${r['happened_at'] ?? ''}';
    if (h.isEmpty || h.compareTo(start) < 0 || h.compareTo(end) > 0) continue;
    final day = h.substring(0, 10);
    final amt = (r['amount'] as num?)?.toDouble() ?? 0;
    acc(day, 'sales_total', amt);
    if (allShops) {
      final cid = '${r['client_id'] ?? ''}';
      if (cid.isNotEmpty) {
        (shopDay[cid] ??= {})[day] = ((shopDay[cid]?[day]) ?? 0) + amt;
      }
    }
    if (!isBuy) {
      acc(day, 'gross_profit', ((r['sale_price'] as num?)?.toDouble() ?? 0) - ((r['cost_price'] as num?)?.toDouble() ?? 0) * ((r['quantity'] as num?)?.toDouble() ?? 0));
    }
  }
  for (final p in pays) {
    if (isBuy) break;
    if (clientId != null && '${p['client_id'] ?? ''}' != clientId) continue;
    final h = '${p['happened_at'] ?? ''}';
    if (h.isEmpty || h.compareTo(start) < 0 || h.compareTo(end) > 0) continue;
    acc(h.substring(0, 10), 'paid_total', ((p['amount'] as num?)?.toDouble() ?? 0) + ((p['waived'] as num?)?.toDouble() ?? 0));
  }
  final days = byDay.entries.map((e) => <String, dynamic>{
    'day': e.key, 'sales_total': _r(e.value['sales_total'] ?? 0),
    'gross_profit': _r(e.value['gross_profit'] ?? 0), 'paid_total': _r(e.value['paid_total'] ?? 0),
  }).toList()..sort((a, b) => '${a['day']}'.compareTo('${b['day']}'));
  var shopDays = <Map<String, dynamic>>[];
  if (allShops && shopDay.isNotEmpty) {
    final clients = await LocalDb.getAllByName('clients');
    final nameOf = {for (final c in clients) '${c['id']}': '${c['name'] ?? ''}'};
    for (final e in shopDay.entries) {
      for (final de in e.value.entries) {
        shopDays.add(<String, dynamic>{
          'client_id': e.key, 'client_name': nameOf[e.key] ?? '',
          'day': de.key, 'sales_total': _r(de.value),
        });
      }
    }
    shopDays.sort((a, b) => '${a['day']}'.compareTo('${b['day']}') == 0
        ? '${a['client_id']}'.compareTo('${b['client_id']}')
        : '${a['day']}'.compareTo('${b['day']}'));
  }
  return {'days': days, if (shopDays.isNotEmpty) 'shop_days': shopDays};
}

/// 商品排行（与 /stats/items 同形）：items: [{name, unit, quantity, amount}]（按 商品+单位 分组）；kind=purchase 换进货
Future<Map<String, dynamic>> localItems(String start, String end, String? clientId, {String kind = 'sale'}) async {
  final isBuy = kind == 'purchase';
  final rows = await LocalDb.getAll(isBuy ? 'purchase_items' : 'sale_items');
  final items = await LocalDb.getAllByName('items');
  final nameOf = {for (final it in items) '${it['id']}': '${it['name'] ?? ''}'};
  final agg = <String, Map<String, dynamic>>{};
  for (final r in rows) {
    if (!isBuy && clientId != null && '${r['client_id'] ?? ''}' != clientId) continue;
    final h = '${r['happened_at'] ?? ''}';
    if (h.isEmpty || h.compareTo(start) < 0 || h.compareTo(end) > 0) continue;
    final itemId = '${r['item_id'] ?? ''}';
    final unit = '${r['unit'] ?? ''}';
    final key = '$itemId|$unit';
    final a = agg[key] ??= {'item_id': itemId, 'unit': unit, 'quantity': 0.0, 'amount': 0.0};
    final qty = (r['quantity'] as num?)?.toDouble() ?? 0;
    a['quantity'] = (a['quantity'] as double) + qty;
    a['amount'] = (a['amount'] as double) + ((r['amount'] as num?)?.toDouble() ?? 0);
  }
  final items2 = agg.values.map((a) => <String, dynamic>{
    'name': nameOf['${a['item_id']}'] ?? '',
    'unit': a['unit'],
    'quantity': _r(a['quantity'] as double),
    'amount': _r(a['amount'] as double),
  }).toList()..sort((a, b) => ((b['amount'] as num) - (a['amount'] as num)).toInt());
  return {'items': items2};
}

/// 分类聚合（与 /stats/categories 同形）：categories: [{category, quantity, amount}]；kind=purchase 换进货
Future<Map<String, dynamic>> localCategories(String start, String end, String? clientId, {String kind = 'sale'}) async {
  final isBuy = kind == 'purchase';
  final rows = await LocalDb.getAll(isBuy ? 'purchase_items' : 'sale_items');
  final items = await LocalDb.getAllByName('items');
  final catOf = <String, String>{};
  for (final it in items) {
    final c = '${it['category'] ?? ''}';
    if (c.isNotEmpty) catOf['${it['id']}'] = c;
  }
  final agg = <String, Map<String, dynamic>>{};
  for (final r in rows) {
    if (!isBuy && clientId != null && '${r['client_id'] ?? ''}' != clientId) continue;
    final h = '${r['happened_at'] ?? ''}';
    if (h.isEmpty || h.compareTo(start) < 0 || h.compareTo(end) > 0) continue;
    final cat = catOf['${r['item_id'] ?? ''}']?.trim().isNotEmpty == true
        ? catOf['${r['item_id'] ?? ''}']!
        : ('${r['item_category'] ?? ''}'.trim().isNotEmpty ? '${r['item_category']}' : '未分类');
    final a = agg[cat] ??= {'quantity': 0.0, 'amount': 0.0};
    a['quantity'] = (a['quantity'] as double) + ((r['quantity'] as num?)?.toDouble() ?? 0);
    a['amount'] = (a['amount'] as double) + ((r['amount'] as num?)?.toDouble() ?? 0);
  }
  final cats = agg.entries.map((e) => <String, dynamic>{
    'category': e.key,
    'quantity': _r(e.value['quantity'] as double),
    'amount': _r(e.value['amount'] as double),
  }).toList()..sort((a, b) => ((b['amount'] as num) - (a['amount'] as num)).toInt());
  return {'categories': cats};
}

/// 按月聚合（与 /stats/monthly 同形）：months: [{month, sales_total, gross_profit}]；kind=purchase 换进货
Future<Map<String, dynamic>> localMonthly(String year, String? clientId, {String kind = 'sale'}) async {
  final isBuy = kind == 'purchase';
  final rows = await LocalDb.getAll(isBuy ? 'purchase_items' : 'sale_items');
  final agg = <String, Map<String, double>>{};
  for (final r in rows) {
    if (!isBuy && clientId != null && '${r['client_id'] ?? ''}' != clientId) continue;
    final h = '${r['happened_at'] ?? ''}';
    if (h.length < 7 || !h.startsWith(year)) continue;
    final month = h.substring(0, 7);
    final a = agg[month] ??= {'sales_total': 0, 'gross_profit': 0};
    a['sales_total'] = (a['sales_total'] ?? 0) + ((r['amount'] as num?)?.toDouble() ?? 0);
    if (!isBuy) {
      a['gross_profit'] = (a['gross_profit'] ?? 0) +
          (((r['sale_price'] as num?)?.toDouble() ?? 0) - ((r['cost_price'] as num?)?.toDouble() ?? 0)) * ((r['quantity'] as num?)?.toDouble() ?? 0);
    }
  }
  final months = agg.entries.map((e) => <String, dynamic>{
    'month': e.key, 'sales_total': _r(e.value['sales_total'] ?? 0), 'gross_profit': _r(e.value['gross_profit'] ?? 0),
  }).toList()..sort((a, b) => '${a['month']}'.compareTo('${b['month']}'));
  return {'months': months};
}

/// 按店结账（与 /stats/clients 同形；含欠款与毛利）。
/// 欠款=各店按自身抹零配置（round_stage/round_unit/round_carry）算出货侧累计 − 收款逐笔舍入（与服务端 /stats/clients 口径一致）
Future<Map<String, dynamic>> localClientStats(String start, String end) async {
  final rows = await LocalDb.getAll('sale_items');
  final pays = await LocalDb.getAll('payments');
  final clients = await LocalDb.getAllByName('clients');
  final nameOf = {for (final c in clients) '${c['id']}': '${c['name'] ?? ''}'};
  final cfgById = <String, ({String stage, String unit, double? carry})>{
    for (final c in clients) '${c['id']}': normalizeRoundConfig(c['round_stage'], c['round_unit'], c['round_carry']),
  };
  final allSales = salesSideRoundedByClient(rows, cfgById);
  final agg = <String, Map<String, double>>{};
  for (final r in rows) {
    final cid = '${r['client_id'] ?? ''}';
    final h = '${r['happened_at'] ?? ''}';
    if (h.isEmpty) continue;
    final a = agg[cid] ??= {'sales_total': 0, 'paid_total': 0, 'gross_profit': 0, 'all_sales': 0, 'all_paid': 0};
    if (h.compareTo(start) >= 0 && h.compareTo(end) <= 0) {
      a['sales_total'] = (a['sales_total'] ?? 0) + Money.round((r['amount'] as num?)?.toDouble() ?? 0);
      a['gross_profit'] = (a['gross_profit'] ?? 0) +
          Money.round((((r['sale_price'] as num?)?.toDouble() ?? 0) - ((r['cost_price'] as num?)?.toDouble() ?? 0)) * ((r['quantity'] as num?)?.toDouble() ?? 0));
    }
  }
  for (final e in agg.entries) {
    e.value['all_sales'] = allSales[e.key] ?? 0;
  }
  for (final p in pays) {
    final cid = '${p['client_id'] ?? ''}';
    final h = '${p['happened_at'] ?? ''}';
    if (h.isEmpty) continue;
    final amt = ((p['amount'] as num?)?.toDouble() ?? 0) + ((p['waived'] as num?)?.toDouble() ?? 0);
    final a = agg[cid] ??= {'sales_total': 0, 'paid_total': 0, 'gross_profit': 0, 'all_sales': 0, 'all_paid': 0};
    a['all_paid'] = (a['all_paid'] ?? 0) + Money.round(amt);
    if (h.compareTo(start) >= 0 && h.compareTo(end) <= 0) a['paid_total'] = (a['paid_total'] ?? 0) + Money.round(amt);
  }
  final list = agg.entries
      // 已删店铺/脏行（client_id 查不到名称）不展示：否则「按店结账」出现空名/全 0 行
      .where((e) => (nameOf[e.key] ?? '').isNotEmpty)
      .map((e) => <String, dynamic>{
        'id': e.key, 'name': nameOf[e.key] ?? '',
        'sales_total': _r(e.value['sales_total'] ?? 0), 'paid_total': _r(e.value['paid_total'] ?? 0),
        'gross_profit': _r(e.value['gross_profit'] ?? 0),
        'debt': _r((e.value['all_sales'] ?? 0) - (e.value['all_paid'] ?? 0)),
      }).toList()..sort((a, b) => ((b['sales_total'] as num) - (a['sales_total'] as num)).toInt());
  return {'clients': list};
}

/// 有数据年份（与 /stats/years 同形）+ 最早记账日期。
/// clientId 非空时只取该店出货/收款（进货无店铺维度，不参与）——记账天数/全部区间按当前店铺。
Future<Map<String, dynamic>> localYears({String? clientId}) async {
  final rows = await LocalDb.getAll('sale_items');
  final pays = await LocalDb.getAll('payments');
  final buys = clientId == null ? await LocalDb.getAll('purchase_items') : <Map<String, dynamic>>[];
  final years = <String>{};
  String? first;
  void add(String h) {
    if (h.length < 4) return;
    years.add(h.substring(0, 4));
    if (first == null || h.compareTo(first!) < 0) first = h;
  }
  for (final r in rows) {
    if (clientId != null && '${r['client_id'] ?? ''}' != clientId) continue;
    add('${r['happened_at'] ?? ''}');
  }
  for (final p in pays) {
    if (clientId != null && '${p['client_id'] ?? ''}' != clientId) continue;
    add('${p['happened_at'] ?? ''}');
  }
  for (final b in buys) add('${b['happened_at'] ?? ''}');
  final list = years.map((y) => int.tryParse(y)).whereType<int>().where((n) => n >= 2000).toList()..sort();
  return {'years': list, 'first_date': first?.substring(0, 10) ?? ''};
}

/// 交易明细（商品级，按日期升序每行一件）：本地镜像直算，供统计页「明细」分区；kind=purchase 换进货明细
Future<List<Map<String, dynamic>>> localSaleDetail(String start, String end, String? clientId, {String kind = 'sale'}) async {
  final isBuy = kind == 'purchase';
  final rows = await LocalDb.getAll(isBuy ? 'purchase_items' : 'sale_items');
  final clients = await LocalDb.getAllByName('clients');
  final items = await LocalDb.getAllByName('items');
  final clientName = {for (final c in clients) '${c['id']}': '${c['name'] ?? ''}'};
  final itemName = {for (final it in items) '${it['id']}': '${it['name'] ?? ''}'};
  final out = <Map<String, dynamic>>[];
  for (final r in rows) {
    if (!isBuy) {
      final cid = '${r['client_id'] ?? ''}';
      if (clientId != null && cid != clientId) continue;
    }
    final h = '${r['happened_at'] ?? ''}';
    if (h.isEmpty || h.compareTo(start) < 0 || h.compareTo(end) > 0) continue;
    final itemId = '${r['item_id'] ?? ''}';
    out.add(<String, dynamic>{
      'date': h.substring(0, 10),
      'client_name': isBuy ? '' : (clientName['${r['client_id'] ?? ''}'] ?? ''),
      'name': itemName[itemId] ?? '${r['item_name'] ?? ''}',
      'quantity': (r['quantity'] as num?)?.toDouble() ?? 0,
      'unit': '${r['unit'] ?? ''}',
      'amount': (r['amount'] as num?)?.toDouble() ?? 0,
    });
  }
  out.sort((a, b) => '${a['date']}'.compareTo('${b['date']}'));
  return out;
}

/// 金额聚合保留 2 位（负数保留符号：毛利/欠款可为负，旧实现 `>= 0 ? ... : 0` 把负数抹成 0，
/// 统计「按店结账」毛利/欠款因此显示 0）。
double _r(num? v) => ((v ?? 0) * 100).round() / 100;