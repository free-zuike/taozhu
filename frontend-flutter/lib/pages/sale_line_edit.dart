import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import '../api.dart';
import '../local_db.dart';
import '../log.dart';
import '../sync_service.dart';
import '../theme.dart';
import '../utils/money.dart';
import '../widgets/number_pad_field.dart';
import '../widgets/date_field.dart';
import 'attachment_viewer.dart';
import 'change_category.dart';
import 'router.dart';

// 单商品编辑（账本页点明细行 / 日期栏编辑页点行共用）：
/// 弹窗修改 数量/单位/售价/日期/分类/备注（分类为商品级，全局生效），保存后返回该单最新 payload；
/// 取消/未修改/出错返回 null。
/// - Web：PATCH /sales/items/:id（行级编辑端点，服务端联动金额与单据日期）后 GET 单据刷新；
/// - 原生：更新本地库镜像 + 入同步队列（离线可保存，服务端以整单快照应用）。
Future<Map<String, dynamic>?> editSaleLine(
    BuildContext context, Map<String, dynamic> line) async {
  final order = line['order'] as Map<String, dynamic>;
  final itemId = '${line['item_id'] ?? ''}';
  if (itemId.isEmpty) return null; // 无明细（备注占位行）不在此编辑，调用方回退整单编辑

  // 进价快照仅老板可改（店员无成本数据，后端打码 0；前端不显示输入框，后端 403 兜底）
  final isAdmin = await Api.instance.getRole() == 'admin';
  final goodsId = '${line['goods_id'] ?? line['item_id'] ?? ''}';
  // 「更换商品」支持：商品已删/停用时把该行重新关联到库中商品（保存时换行 item_id）
  final allItems = kIsWeb
      ? await (() async {
          try {
            final d = await Api.instance.get('/items?limit=1000');
            return ((d['items'] as List?) ?? []).cast<Map<String, dynamic>>();
          } catch (_) {
            return <Map<String, dynamic>>[];
          }
        })()
      : await LocalDb.getAll('items');
  final goodsDeleted = goodsId.isNotEmpty && !allItems.any((x) => '${x['id']}' == goodsId);
  Map<String, dynamic>? choseItem;

  final qtyOrig = double.tryParse('${line['quantity'] ?? ''}') ?? 0;
  /// 退货行（数量为负）：数量输入框显示绝对值，保存时按开关还原符号。
  /// 此前输入框直接放 "-3" 且校验要求 >0 → 只改退货价格也提示"请输入有效的数量"。
  var isReturn = qtyOrig < 0;
  final qtyCtrl = TextEditingController(text: fmtNumInput(qtyOrig.abs()));
  final unitCtrl = TextEditingController(text: '${line['unit'] ?? ''}');
  final salePrice = (line['sale_price'] as num?)?.toDouble() ?? 0;
  final origCost = (line['cost_price'] as num?)?.toDouble() ?? 0;
  final origCountQty = (line['count_qty'] as num?)?.toDouble();
  final countCtrl = TextEditingController(
      text: origCountQty != null && origCountQty != 0 ? fmtNumInput(origCountQty.abs()) : '');
  final priceCtrl = TextEditingController(
      text: salePrice > 0 ? fmtPrice(salePrice) : '');
  final costCtrl = TextEditingController(
      text: origCost > 0 ? fmtPrice(origCost) : '');
  final happenedAt = '${line['happened_at'] ?? ''}';
  final dateCtrl = TextEditingController(
      text: happenedAt.length >= 10 ? happenedAt.substring(0, 10) : '');
  var category = '${line['category'] ?? ''}';
  final noteCtrl = TextEditingController(text: '${line['note'] ?? ''}');
  final c = Theme.of(context).extension<TaozhuColors>()!;

  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text('编辑「${line['item_name'] ?? ''}」'),
      content: StatefulBuilder(
        builder: (ctx, setDlg) => SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              NumberPadField(
                controller: qtyCtrl,
                label: '数量',
                helperText: isReturn ? '退货：库存加回、欠款减少（数量按正数填）' : null,
              ),
              Row(
                children: [
                  Checkbox(
                    value: isReturn,
                    onChanged: (v) => setDlg(() => isReturn = v ?? false),
                  ),
                  const Expanded(
                    child: Text('退货（记为负数，库存加回、欠款减少；可补录往日）',
                        style: TextStyle(fontSize: 13)),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              TextField(controller: unitCtrl, decoration: const InputDecoration(labelText: '单位（斤/件/箱…）')),
              const SizedBox(height: 8),
              NumberPadField(
                controller: countCtrl,
                label: '折合计数（可选）',
                helperText: '本单相当于多少个计数单位（如卖 3 斤 → 填 2 个），库存/备货按它统计；留空=按原单位',
              ),
              const SizedBox(height: 8),
              NumberPadField(
                controller: priceCtrl,
                label: '售价（元）',
              ),
              if (isAdmin) ...[
                const SizedBox(height: 8),
                NumberPadField(
                  controller: costCtrl,
                  label: '进价（元）',
                  helperText: '该记录当时的进货成本（历史记录补齐/更正；店员不可见）',
                ),
              ],
              const SizedBox(height: 8),
              // 日期：滚轮（与小程序 picker 一致）+ 隐藏后缀小图标（窄弹窗里 16px 图标像小点），只显示日期一行
              // filled:false 对齐弹窗内其他无填充输入框（否则日期字段一块浅灰底突出刺眼）
              DateField(
                controller: dateCtrl,
                showSuffixIcon: false,
                filled: false,
                hint: 'YYYY-MM-DD',
              ),
              const SizedBox(height: 4),
              // 商品分类（商品级，全局生效）：点击「修改分类」选择后即时保存；
              // 商品已删除时无法改分类 → 改为「更换商品」重新关联库中商品
              Row(
                children: [
                  Icon(Icons.label_outline, size: 16, color: c.textSub),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      choseItem != null
                          ? '将更换为：${choseItem?['name'] ?? ''}'
                          : (category.isEmpty ? '未分类' : category),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13,
                          color: choseItem != null ? Colors.orange : c.textMain),
                    ),
                  ),
                  TextButton(
                    onPressed: goodsDeleted
                        ? () async {
                            // 更换商品：弹目录搜索选择（该商品已删，重新关联库中商品）
                            final kwCtrl = TextEditingController();
                            var kw = '';
                            final picked = await showDialog<Map<String, dynamic>>(
                              context: context,
                              builder: (dctx) => StatefulBuilder(
                                builder: (dctx, dset) => AlertDialog(
                                  title: const Text('更换商品（当前商品已从商品库删除）'),
                                  content: SizedBox(
                                    width: 340,
                                    height: 360,
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        TextField(
                                          controller: kwCtrl,
                                          decoration: const InputDecoration(labelText: '搜索商品名称', isDense: true),
                                          onChanged: (v) => dset(() => kw = v),
                                        ),
                                        const SizedBox(height: 8),
                                        Expanded(
                                          child: ListView.builder(
                                            itemCount: allItems.length,
                                            itemBuilder: (_, idx) {
                                              final it = allItems[idx];
                                              if (kw.isNotEmpty && !'${it['name'] ?? ''}'.contains(kw)) {
                                                return const SizedBox.shrink();
                                              }
                                              return ListTile(
                                                dense: true,
                                                title: Text('${it['name'] ?? ''}',
                                                    maxLines: 1, overflow: TextOverflow.ellipsis),
                                                subtitle: '${it['category'] ?? ''}'.isNotEmpty
                                                    ? Text('${it['category']}', maxLines: 1)
                                                    : null,
                                                onTap: () => Navigator.pop(dctx, it),
                                              );
                                            },
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  actions: [
                                    TextButton(onPressed: () => Navigator.pop(dctx), child: const Text('取消')),
                                  ],
                                ),
                              ),
                            );
                            if (picked != null && ctx.mounted) {
                              setDlg(() => choseItem = picked);
                            }
                          }
                        : () async {
                            // 改分类用真实商品 id（goods_id，即 sale_items.item_id）；itemId 是明细行 id 用于行编辑端点
                            final goodsId = '${line['goods_id'] ?? line['item_id'] ?? ''}';
                            if (goodsId.isEmpty) return;
                            final cat = await changeCategory(context, goodsId,
                                itemName: '${line['item_name'] ?? ''}');
                            if (cat != null && ctx.mounted) setDlg(() => category = cat);
                          },
                    child: Text(goodsDeleted ? '更换商品' : '修改分类'),
                  ),
                ],
              ),
              // 行级附件（该条商品独立凭证）：查看/添加不阻塞编辑保存
              Row(
                children: [
                  Icon(Icons.image_outlined, size: 16, color: c.textSub),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '该条凭证附件',
                      style: TextStyle(fontSize: 13, color: c.textMain),
                    ),
                  ),
                  TextButton(
                    onPressed: () async {
                      // 凭证=行级+单据级合并展示（对齐账本行卡片）：识别原图挂单据级一份、批量上传挂行级，
                      // 此前只查单据级导致批量上传的图"编辑该条凭证附件为空"
                      await showAttachmentViewer(context, 'sale', '${order['id']}',
                          '出货凭证附件', lineIds: [itemId]);
                      if (ctx.mounted) setDlg(() {});
                    },
                    child: const Text('查看/添加'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              TextField(
                controller: noteCtrl,
                decoration: const InputDecoration(labelText: '备注（该条商品，可留空）'),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
        FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('保存')),
      ],
    ),
  );
  if (ok != true || !context.mounted) return null;

  // 校验与取值（缺省沿用原值，避免误清空破坏数据）
  // 数量框按正数输入；退货开关决定符号（负数=退货，库存加回/欠款减少）
  final qtyAbs = double.tryParse(qtyCtrl.text.trim());
  if (qtyAbs == null || !qtyAbs.isFinite || qtyAbs <= 0) {
    toast(context, '请输入有效的数量');
    return null;
  }
  final qty = isReturn ? -qtyAbs : qtyAbs;
  final unit = unitCtrl.text.trim().isEmpty ? '${line['unit'] ?? ''}' : unitCtrl.text.trim();
  final countParsed = double.tryParse(countCtrl.text.trim());
  final countQty = (countParsed != null && countParsed > 0)
      ? (isReturn ? -countParsed : countParsed)
      : null;
  // 售价 ≤ 0 或留空视为不改价（与服务端行级编辑口径一致：sale_price > 0 才生效，否则沿用原价）
  final priceParsed = double.tryParse(priceCtrl.text.trim());
  final price = (priceParsed != null && priceParsed > 0) ? priceParsed : salePrice;
  // 进价：留空=不改（保持原快照）；输入 0=清空进价；>0=更新（服务端仅老板放行）
  final costParsed = double.tryParse(costCtrl.text.trim());
  final cost = isAdmin && costParsed != null && costParsed >= 0 ? costParsed : null;
  var date = dateCtrl.text.trim();
  if (date.isEmpty) {
    date = happenedAt.length >= 10 ? happenedAt.substring(0, 10) : '';
  } else if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(date)) {
    toast(context, '日期格式应为 YYYY-MM-DD');
    return null;
  }
  // 未修改任何字段：不写库直接返回
  final origQty = double.tryParse('${line['quantity'] ?? ''}');
  final origUnit = '${line['unit'] ?? ''}';
  final origDate = happenedAt.length >= 10 ? happenedAt.substring(0, 10) : '';
  final origNote = '${line['note'] ?? ''}';
  final note = noteCtrl.text.trim();
  final unchanged =
      (origQty != null && qty == origQty) && unit == origUnit && price == salePrice &&
      (cost == null ? origCost == 0 : cost == origCost) &&
      date == origDate && note == origNote &&
      ((origCountQty == null || origCountQty == 0) ? countQty == null : (countQty != null && countQty == origCountQty));
  if (unchanged) return null;

  try {
    if (kIsWeb) {
      if (choseItem != null) {
        // 更换商品：行级端点不支持换 item_id → 整单替换（items 带原行 id + 新 item_id）
        final items0 = ((order['items'] as List?) ?? []).cast<Map<String, dynamic>>();
        final updated = <Map<String, dynamic>>[];
        for (final it in items0) {
          final itM = Map<String, dynamic>.from(it);
          if ('${it['id']}' == itemId) {
            if (choseItem != null) {
              final ci = choseItem!; // 闭包捕获变量无 promotion，显式非空断言
              itM['item_id'] = ci['id'];
              itM['item_name'] = '${ci['name'] ?? ''}';
            }
            // 换商品同时改了数量/售价/单位/日期/备注：一并应用（此前只换 item_id，其他编辑被丢掉）
            itM['quantity'] = qty;
            itM['unit'] = unit;
            itM['count_qty'] = countQty;
            itM['sale_price'] = price;
            if (cost != null) itM['cost_price'] = cost;
            itM['amount'] = qty * price;
            itM['happened_at'] = date;
            itM['note'] = note;
          }
          final iid = '${itM['item_id'] ?? ''}';
          final iunit = '${itM['unit'] ?? ''}';
          final item = allItems.where((x) => '${x['id']}' == iid).firstOrNull;
          final pr = item != null
              ? ((item['prices'] as List?) ?? []).cast<Map<String, dynamic>>()
                  .where((p) => '${p['unit']}' == iunit).firstOrNull
              : null;
          updated.add({
            'id': itM['id'],
            'price_id': pr?['id'] ?? '',
            'item_id': iid,
            'unit': iunit,
            'quantity': itM['quantity'],
            'count_qty': itM['count_qty'],
            'sale_price': itM['sale_price'],
            if (((itM['cost_price'] as num?)?.toDouble() ?? 0) > 0) 'cost_price': itM['cost_price'],
            'happened_at': itM['happened_at'],
            'note': itM['note'],
            'sort': (itM['sort'] as num?)?.toInt() ?? 0,
          });
        }
        await Api.instance.patch('/sales/${order['id']}', {'items': updated});
      } else {
        await Api.instance.patch('/sales/items/$itemId', {
          'quantity': qty,
          'unit': unit,
          'count_qty': countQty,
          'sale_price': price,
          if (cost != null) 'cost_price': cost,
          'happened_at': date,
          'note': note,
        });
      }
      // 行级编辑后服务端已联动总额/单据日期：重新拉取该单最新快照
      final d = await Api.instance.get('/sales/${order['id']}');
      toast(context, '已保存');
      return d as Map<String, dynamic>?;
    }
    // 原生：本地库镜像 + 同步队列（整单快照 upsert，服务端整体替换明细）
    final items = ((order['items'] as List?) ?? []).cast<Map<String, dynamic>>();
    final updatedItems = <Map<String, dynamic>>[];
    for (final it in items) {
      final itMap = Map<String, dynamic>.from(it);
      if ('${it['id']}' == itemId) {
        if (choseItem != null) {
          final ci = choseItem!; // 闭包捕获变量无 promotion，显式非空断言
          itMap['item_id'] = ci['id'];
          itMap['item_name'] = '${ci['name'] ?? ''}';
        }
        itMap['quantity'] = qty;
        itMap['unit'] = unit;
        itMap['count_qty'] = countQty;
        itMap['sale_price'] = price;
        if (cost != null) itMap['cost_price'] = cost; // 进价快照补齐/更正（同步整单快照含 cost_price 列）
        itMap['amount'] = qty * price;
        itMap['happened_at'] = date;
        itMap['note'] = note;
      }
      updatedItems.add(itMap);
    }
    final payload = Map<String, dynamic>.from(order)..['items'] = updatedItems;
    payload['total'] = updatedItems.fold<double>(
        0, (s, it) => s + ((it['amount'] as num?)?.toDouble() ?? 0));
    // 单据日期 = 明细最大日期（与记单页/改期口径一致）
    final dates = [
      for (final it in updatedItems)
        '${it['happened_at'] ?? ''}'.isNotEmpty
            ? '${it['happened_at']}'
            : '${payload['happened_at'] ?? ''}',
    ];
    if (dates.isNotEmpty) {
      final maxD = dates.reduce((a, b) => a.compareTo(b) >= 0 ? a : b);
      if (maxD.isNotEmpty) payload['happened_at'] = maxD;
    }
    await LocalDb.upsertOne('sales', payload);
    // 行级 store 同步更新（账本读行级 sale_items 组装：只写整单则单改日期/数量后本地列表不变）
    final edited = updatedItems.where((it) => '${it['id']}' == itemId).firstOrNull;
    if (edited != null) {
      await LocalDb.upsertOne('sale_items', Map<String, dynamic>.from(edited));
    }
    await SyncService.enqueueChange(
        entityType: 'sale', entitySyncId: '${order['id']}', action: 'upsert', payload: payload);
    toast(context, '已保存');
    // 本地数据已变：通知账本/统计页即时刷新（店铺统计/顶栏汇总不再等重启）
    SyncService.version.notifyListeners();
    return payload;
  } catch (e) {
    toast(context, e.toString().replaceFirst('Exception: ', ''));
    return null;
  }
}
