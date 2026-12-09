import 'dart:async';
import 'dart:math';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../api.dart';
import '../local_db.dart';
import '../log.dart';
import '../sync_service.dart';
import '../theme.dart';
import '../utils/money.dart';
import '../widgets/number_pad_field.dart';
import '../widgets/center_sheet.dart';
import 'router.dart';

/// 价格输入框回显：去尾零（3.00→3、3.50→3.5），不跟随舍入位数；空值保持空
String _priceText(Object? v) {
  if (v == null || '$v'.isEmpty) return '';
  final d = v is num ? v.toDouble() : double.tryParse('$v');
  return d == null ? '$v' : fmtPrice(d);
}

/// 数量/规格输入框回显：去尾零但不做舍入（0.125 保持 0.125）
String _numText(Object? v) {
  if (v == null || '$v'.isEmpty) return '';
  final d = v is num ? v.toDouble() : double.tryParse('$v');
  return d == null ? '$v' : fmtNumInput(d);
}

class ItemsPage extends StatefulWidget {
  const ItemsPage({super.key});
  @override
  State<ItemsPage> createState() => _ItemsPageState();
}

class _ItemsPageState extends State<ItemsPage> {
  TaozhuColors get _c => Theme.of(context).extension<TaozhuColors>()!;
  List<Map<String, dynamic>> _items = [];
  /// 本次会话内已删除商品 id（内存兜底）：本地库删除失败/未生效时，
  /// _load 读回也会被过滤，保证「点击删除」后 UI 一定消失（离线场景也生效）
  final Set<String> _deletedIds = {};
  /// 持久删除集合 key（SharedPreferences 独立存储）：本地库只读/写失败时删除标记仍跨重启保留
  static const _delKey = kDeletedItemsKey;
  bool _loading = true;
  bool _isStaff = false; // 店员不可见进价
  Timer? _searchTimer;
  final TextEditingController _searchCtrl = TextEditingController(); // 搜索词常驻：编辑/新增返回后恢复上次搜索结果

  @override
  void initState() {
    super.initState();
    Api.instance.getRole().then((r) {
      if (mounted) setState(() => _isStaff = r == 'staff');
    });
    SyncService.version.addListener(_onSync);
    _load();
  }

  @override
  void dispose() {
    SyncService.version.removeListener(_onSync);
    _searchTimer?.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _onSync() {
    if (mounted) _load();
  }

  /// 持久删除集合（SharedPreferences 独立存储）：本地库只读/写失败时删除标记仍跨重启保留（绕过 sembast 只读）。
  /// 元素格式 `id@ISO时间戳`：时间戳用于推送时固定 updated_at（LWW 幂等，同一删除不会每次产生新变更流）
  static Future<Set<String>> _persistentDeleted() async {
    try {
      final p = await SharedPreferences.getInstance();
      return (p.getStringList(_delKey) ?? [])
          .map((x) => x.split('@').first)
          .toSet();
    } catch (_) {
      return {};
    }
  }

  static Future<void> _persistDeletedId(String id) async {
    try {
      final p = await SharedPreferences.getInstance();
      final list = p.getStringList(_delKey) ?? [];
      final entry = '$id@${DateTime.now().toUtc().toIso8601String()}';
      if (!list.contains(entry)) {
        list.add(entry);
        await p.setStringList(_delKey, list);
      }
    } catch (_) {}
  }

  Future<void> _load({String? q}) async {
    // 未显式传词时用搜索框当前内容（编辑/新增返回、同步刷新都保持搜索状态，不再跳回全部）
    final query = (q ?? _searchCtrl.text.trim());
    final searching = query.isNotEmpty;
    // 本地库兜底：剔除 deleted_at 非空的行（旧版本全量同步可能把已软删商品写进本地库）
    List<Map<String, dynamic>> alive(List<Map<String, dynamic>> list) =>
        [for (final x in list) if ('${x['deleted_at'] ?? ''}'.isEmpty) x];
    // 本次会话已删商品（内存）+ 持久删除集合（SharedPreferences，跨重启）：任何加载路径都过滤
    final persistedDeleted = await _persistentDeleted();
    List<Map<String, dynamic>> hideDeleted(List<Map<String, dynamic>> list) =>
        [for (final x in list)
          if (!_deletedIds.contains('${x['id']}') && !persistedDeleted.contains('${x['id']}')) x];
    if (kIsWeb) {
      // Web（无本地库）：普通加载本地秒开 + 网络刷新；搜索直连服务器
      if (!searching) {
        final local = hideDeleted(alive(await LocalDb.getAllByName('items')));
        // Web 端 LocalDb 恒空：跳过空渲染，避免删除/同步通知时列表"空白→填充"跳动；仅本地有数据才先渲染
        if (local.isNotEmpty && mounted) {
          setState(() {
            _items = local;
            _loading = false;
          });
        }
      }
      // ② 网络刷新 + 写本地库（静默；失败保留本地展示）
      try {
        final d = await Api.instance
            .get(searching ? '/items?q=${Uri.encodeQueryComponent(query)}' : '/items');
        final rows = hideDeleted(alive(((d['items'] as List?) ?? []).cast<Map<String, dynamic>>()));
        // 本地已删除但尚未推送落地的商品：过滤掉再展示/写库，防止"删了又出现"
        //（推送成功后的 pull 会以 deleted_at 变化正式删除本地行）
        var visible = rows;
        if (!searching) {
          final hideIds = await SyncService.pendingDeletedIds('item');
          if (hideIds.isNotEmpty) {
            visible = rows.where((r) => !hideIds.contains('${r['id']}')).toList();
          }
          await LocalDb.upsertList('items', visible);
        }
        if (!mounted) return;
        setState(() {
          _items = visible;
          _loading = false;
        });
      } catch (_) {
        // 离线：本地缓存已展示，错误已记日志，不再弹提示
        if (!mounted || searching) return;
        setState(() => _loading = false);
      }
      return;
    }
    // 原生：列表页刷新只读本地库（同步只由「我的」页/进应用自动同步驱动）；搜索也搜本地镜像
    final local = hideDeleted(alive(await LocalDb.getAllByName('items')));
    // 本地已删除但尚未推送落地的商品：过滤掉，防止"删了又出现"（与 Web 分支口径一致）
    final hideIds = await SyncService.pendingDeletedIds('item');
    final visible = hideIds.isEmpty
        ? local
        : local.where((x) => !hideIds.contains('${x['id']}')).toList();
    if (mounted) {
      setState(() {
        _items = searching
            ? visible.where((x) => '${x['name'] ?? ''}'.contains(query)).toList()
            : visible;
        _loading = false;
      });
    }
  }

  Future<void> _delete(String id, String name) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除商品'),
        content: Text('确定删除「$name」吗？相关历史记录不受影响。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: _c.danger),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    if (kIsWeb) {
      // Web 无本地库/同步队列：直连接口软删（App 走本地优先队列）
      try {
        await Api.instance.delete('/items/$id');
        toast(context, '已删除');
      } catch (e) {
        toast(context, e.toString().replaceFirst('Exception: ', ''));
        return;
      }
    } else {
      // 本地优先删除：UI 立即反馈（内存隐藏 + 提示），本地写与队列后台尽力执行——
      // 即使本地库写入异常/挂起也不阻塞反馈与推送（异常记日志可查）
      final item = _items.where((x) => '${x['id']}' == id).firstOrNull; // 先取，随后内存移除
      _deletedIds.add(id);
      await _persistDeletedId(id); // 持久删除标记（本地库只读时仍跨重启生效，商品不再出现）
      if (mounted) setState(() => _items.removeWhere((x) => '${x['id']}' == id));
      toast(context, '已删除，正在同步');
      appLog('op', '商品 删除：「$name」');
      SyncService.version.notifyListeners();
      // ① 本地写（tombstone 先行保证重启不复活；失败仅记日志，绝不阻断后续推送）
      try {
        if (item != null) {
          // 深拷贝价格行（sembast 反序列化的嵌套 map 可能不可修改/共享引用：
          // 直接 p['active']=1 可能抛只读异常或污染内存中原始商品对象）
          final delPayload = Map<String, dynamic>.from(item);
          delPayload['deleted_at'] = DateTime.now().toIso8601String();
          final prices = [
            for (final p in ((item['prices'] as List?) ?? const []))
              Map<String, dynamic>.from(p as Map)..['active'] = 1,
          ];
          delPayload['prices'] = prices;
          await LocalDb.upsertOne('items', delPayload);
          try {
            await LocalDb.deleteOne('items', id);
          } catch (e) {
            appLog('delete', '物理删除失败 item=$id（tombstone 已写入，不影响删除）: ${e.toString().split('\n').first}', level: 'error');
          }
        }
      } catch (e) {
        appLog('delete', '删除商品本地写入异常 item=$id: ${e.toString().split('\n').first}', level: 'error');
      }
      // ② 入队推送（与本地写解耦：本地库只读/写失败也照常入队；
      // 入队本身失败时 SharedPreferences 删除集合作为兜底，pushPending 合并推送）
      try {
        final pushPayload = item != null
            ? (Map<String, dynamic>.from(item)..['deleted_at'] = DateTime.now().toIso8601String())
            : <String, dynamic>{'id': id, 'name': name, 'deleted_at': DateTime.now().toIso8601String()};
        await SyncService.enqueueChange(entityType: 'item', entitySyncId: id, payload: pushPayload);
      } catch (e) {
        appLog('delete', '删除商品入队异常 item=$id: ${e.toString().split('\n').first}', level: 'error');
      }
      // ③ 立即推送（不等 debounce 全量同步）：离线静默失败，联网后由同步流程兜底
      unawaited(SyncService.pushPending());
    }
    _load();
  }

  bool _bulking = false; // 批量调价提交防连点

  /// 批量调价（老板）：选商品 → 规则（字段/百分比或固定值/价格组联动）→
  /// 预览（原价→新价）→ 确认执行。
  /// 本地优先：原生读/写本地商品目录 + 同步队列（离线可用，联网自动推送）；Web 直连服务端。
  Future<void> _bulkPrice() async {
    if (_bulking) return;
    try {
      final List<Map<String, dynamic>> items;
      if (kIsWeb) {
        final d = await Api.instance.get('/items');
        items = ((d['items'] as List?) ?? []).cast<Map<String, dynamic>>();
      } else {
        items = (await LocalDb.getAllByName('items'))
            .where((x) => '${x['deleted_at'] ?? ''}'.isEmpty)
            .toList();
      }
      final groupNames = <String, String>{};
      if (!kIsWeb) {
        for (final g in await LocalDb.getAll('price_groups')) {
          groupNames['${g['id'] ?? ''}'] = '${g['name'] ?? ''}';
        }
      }
      /// 与服务器 calcNewPrice 同规则：百分比/固定值，两位小数
      double calcNew(double old, String mode, double value) {
        final v = mode == 'percent' ? old * (1 + value / 100) : old + value;
        return (v * 100).round() / 100;
      }
      if (items.isEmpty) {
        toast(context, '暂无商品');
        return;
      }
      final cats = <String>{};
      for (final it in items) {
        final c = '${it['category'] ?? ''}';
        if (c.isNotEmpty) cats.add(c);
      }
      final catList = cats.toList()..sort();
      // 弹窗内部状态
      var step = 0; // 0=选商品 1=规则+预览 2=预览清单
      var cat = '';
      var searchQ = '';
      final selIds = <String>{};
      var field = 'sale_price';
      var mode = 'percent';
      final valueCtrl = TextEditingController(text: '10');
      var applyGroup = true;
      var previewRows = <Map<String, dynamic>>[];
      var previewGroup = <Map<String, dynamic>>[];
      var previewBusy = false;
      var executing = false;
      List<Map<String, dynamic>> filtered() => [
            for (final it in items)
              if ((cat.isEmpty || '${it['category'] ?? ''}' == cat) &&
                  (searchQ.isEmpty || '${it['name'] ?? ''}'.contains(searchQ)))
                it
          ];
      final saved = await showCenterSheet<bool>(
        context: context,
        maxHeightFactor: 0.92,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDlg) {
            final list = filtered();
            Future<void> doPreview() async {
              setDlg(() { previewBusy = true; previewRows = []; previewGroup = []; });
              final val = double.tryParse(valueCtrl.text.trim()) ?? 0;
              try {
                if (kIsWeb) {
                  final ids = selIds.toList();
                  final pv = await Api.instance.post('/items/bulk-price/preview', {
                    'item_ids': ids, 'field': field, 'mode': mode,
                    'value': val,
                    'apply_group_prices': applyGroup,
                  });
                  setDlg(() {
                    previewRows = ((pv['rows'] as List?) ?? []).cast<Map<String, dynamic>>();
                    previewGroup = ((pv['group_rows'] as List?) ?? []).cast<Map<String, dynamic>>();
                    previewBusy = false;
                    step = 2;
                  });
                } else {
                  // 本地优先：按本地商品目录（含 prices/group_prices）即时预览，零网络
                  final rows = <Map<String, dynamic>>[];
                  final groupRows = <Map<String, dynamic>>[];
                  for (final it in items) {
                    if (!selIds.contains('${it['id']}')) continue;
                    final iid = '${it['id']}';
                    final iname = '${it['name'] ?? ''}';
                    for (final pr in ((it['prices'] as List?) ?? const []).cast<Map<String, dynamic>>()) {
                      if (pr['active'] == 0) continue;
                      final oldSale = (pr['sale_price'] as num?)?.toDouble() ?? 0;
                      final oldBuy = (pr['purchase_price'] as num?)?.toDouble() ?? 0;
                      rows.add({
                        'price_id': '${pr['id'] ?? ''}', 'item_id': iid, 'item_name': iname,
                        'unit': '${pr['unit'] ?? ''}',
                        'old_sale': oldSale,
                        'new_sale': field == 'purchase_price' ? oldSale : calcNew(oldSale, mode, val),
                        'old_purchase': oldBuy,
                        'new_purchase': field == 'sale_price' ? oldBuy : calcNew(oldBuy, mode, val),
                      });
                    }
                    if (applyGroup) {
                      for (final g in ((it['group_prices'] as List?) ?? const []).cast<Map<String, dynamic>>()) {
                        final old = (g['sale_price'] as num?)?.toDouble() ?? 0;
                        groupRows.add({
                          'price_id': '${g['id'] ?? ''}', 'item_id': iid, 'item_name': iname,
                          'unit': '${g['unit'] ?? ''}', 'group_id': '${g['group_id'] ?? ''}',
                          'group_name': groupNames['${g['group_id'] ?? ''}'] ?? '',
                          'old': old, 'new': calcNew(old, mode, val),
                        });
                      }
                    }
                  }
                  setDlg(() {
                    previewRows = rows;
                    previewGroup = groupRows;
                    previewBusy = false;
                    step = 2;
                  });
                }
              } catch (e) {
                setDlg(() => previewBusy = false);
                toast(context, e.toString().replaceFirst('Exception: ', ''));
              }
            }
            Future<void> doExec() async {
              setDlg(() => executing = true);
              try {
                final val = double.tryParse(valueCtrl.text.trim()) ?? 0;
                if (kIsWeb) {
                  await Api.instance.post('/items/bulk-price', {
                    'item_ids': selIds.toList(), 'field': field, 'mode': mode,
                    'value': val,
                    'apply_group_prices': applyGroup,
                  });
                } else {
                  // 本地优先：逐商品改本地价格目录 + 入同步队列（离线可用，联网自动推送）
                  for (final it in items) {
                    if (!selIds.contains('${it['id']}')) continue;
                    final updated = Map<String, dynamic>.from(it);
                    updated['prices'] = [
                      for (final pr in ((it['prices'] as List?) ?? const []).cast<Map<String, dynamic>>())
                        if (pr['active'] == 0)
                          pr
                        else
                          {
                            ...pr,
                            'sale_price': field == 'purchase_price'
                                ? pr['sale_price']
                                : calcNew((pr['sale_price'] as num?)?.toDouble() ?? 0, mode, val),
                            'purchase_price': field == 'sale_price'
                                ? pr['purchase_price']
                                : calcNew((pr['purchase_price'] as num?)?.toDouble() ?? 0, mode, val),
                          },
                    ];
                    if (applyGroup) {
                      updated['group_prices'] = [
                        for (final g in ((it['group_prices'] as List?) ?? const []).cast<Map<String, dynamic>>())
                          {
                            ...g,
                            'sale_price':
                                calcNew((g['sale_price'] as num?)?.toDouble() ?? 0, mode, val),
                          },
                      ];
                    }
                    await LocalDb.upsertOne('items', updated);
                    await SyncService.enqueueChange(
                        entityType: 'item', entitySyncId: '${it['id']}', payload: updated);
                  }
                  unawaited(SyncService.pushPending());
                }
                toast(context, '批量调价完成（${selIds.length} 个商品${kIsWeb ? '' : '，本地'}）');
                Navigator.pop(ctx, true);
              } catch (e) {
                setDlg(() => executing = false);
                toast(context, e.toString().replaceFirst('Exception: ', ''));
              }
            }
            Widget stepTitle(String t) => Padding(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  child: Text(t, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 16)),
                );
            return Column(
              children: [
                stepTitle(step == 0 ? '批量调价 · 选商品' : (step == 1 ? '批量调价 · 规则' : '批量调价 · 预览')),
                if (step == 0) ...[
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Row(
                      children: [
                        if (catList.isNotEmpty) ...[
                          DropdownButton<String>(
                            value: cat,
                            isDense: true,
                            items: [const DropdownMenuItem(value: '', child: Text('全部分类')),
                              for (final c in catList) DropdownMenuItem(value: c, child: Text(c))],
                            onChanged: (v) => setDlg(() => cat = v ?? ''),
                          ),
                          const SizedBox(width: 8),
                        ],
                        Expanded(
                          child: TextField(
                            decoration: const InputDecoration(hintText: '搜索商品', isDense: true),
                            onChanged: (v) => setDlg(() => searchQ = v),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                    child: Row(
                      children: [
                        TextButton(
                          onPressed: () => setDlg(() {
                            if (selIds.length == list.length) {
                              selIds.clear();
                            } else {
                              selIds
                                ..clear()
                                ..addAll(list.map((x) => '${x['id']}'));
                            }
                          }),
                          child: Text(selIds.length == list.length ? '取消全选' : '全选', style: const TextStyle(fontSize: 13)),
                        ),
                        const Spacer(),
                        Text('已选 ${selIds.length} 个商品', style: const TextStyle(fontSize: 12, color: Colors.grey)),
                      ],
                    ),
                  ),
                  Flexible(
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: list.length,
                      itemBuilder: (_, i) {
                        final it = list[i];
                        final id = '${it['id']}';
                        final prices = ((it['prices'] as List?) ?? []).cast<Map<String, dynamic>>();
                        final summary = prices.map((p) => '${p['unit']} ¥${fmtMoney((p['sale_price'] as num?)?.toDouble() ?? 0)}').join('、');
                        return CheckboxListTile(
                          dense: true,
                          value: selIds.contains(id),
                          title: Text('${it['name']}', style: const TextStyle(fontSize: 13.5)),
                          subtitle: summary.isNotEmpty ? Text(summary, style: const TextStyle(fontSize: 11, color: Colors.grey), maxLines: 1, overflow: TextOverflow.ellipsis) : null,
                          onChanged: (v) => setDlg(() {
                            if (v == true) {
                              selIds.add(id);
                            } else {
                              selIds.remove(id);
                            }
                          }),
                        );
                      },
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: FilledButton(
                      style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(46)),
                      onPressed: selIds.isEmpty ? null : () => setDlg(() => step = 1),
                      child: const Text('下一步：调价规则'),
                    ),
                  ),
                ],
                if (step == 1) ...[
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                    child: Row(
                      children: [
                        const Text('调价字段', style: TextStyle(fontSize: 13)),
                        const Spacer(),
                        SegmentedButton<String>(
                          segments: const [
                            ButtonSegment(value: 'sale_price', label: Text('售价')),
                            ButtonSegment(value: 'purchase_price', label: Text('进价')),
                            ButtonSegment(value: 'both', label: Text('都调')),
                          ],
                          selected: {field},
                          onSelectionChanged: (s) => setDlg(() => field = s.first),
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                    child: Row(
                      children: [
                        const Text('调价方式', style: TextStyle(fontSize: 13)),
                        const Spacer(),
                        SegmentedButton<String>(
                          segments: const [
                            ButtonSegment(value: 'percent', label: Text('百分比 %')),
                            ButtonSegment(value: 'fixed', label: Text('固定值')),
                          ],
                          selected: {mode},
                          onSelectionChanged: (s) => setDlg(() => mode = s.first),
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                    child: Row(
                      children: [
                        Expanded(
                          child: NumberPadField(
                            controller: valueCtrl,
                            label: mode == 'percent' ? '调整百分比（+上浮 / −下调）' : '调整金额（+加 / −减）',
                          ),
                        ),
                      ],
                    ),
                  ),
                  SwitchListTile(
                    dense: true,
                    value: applyGroup,
                    title: const Text('价格组售价联动（零售/批发/VIP 同规则）', style: TextStyle(fontSize: 13)),
                    onChanged: (v) => setDlg(() => applyGroup = v),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Row(
                      children: [
                        TextButton(onPressed: () => setDlg(() => step = 0), child: const Text('上一步')),
                        const Spacer(),
                        FilledButton(
                          style: FilledButton.styleFrom(minimumSize: const Size(160, 46)),
                          onPressed: previewBusy ? null : doPreview,
                          child: const Text('预览调价'),
                        ),
                      ],
                    ),
                  ),
                ],
                if (step == 2) ...[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
                    child: Text(
                      '共 ${previewRows.length} 条价格行${previewGroup.isNotEmpty ? ' + 价格组 ${previewGroup.length} 条' : ''}，'
                      '确认后执行（可上一步修改规则）',
                      style: const TextStyle(fontSize: 12, color: Colors.grey),
                    ),
                  ),
                  Flexible(
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: previewRows.length + previewGroup.length,
                      itemBuilder: (_, i) {
                        if (i < previewRows.length) {
                          final r = previewRows[i];
                          final isPurchase = field == 'purchase_price';
                          final oldV = isPurchase ? (r['old_purchase'] as num?)?.toDouble() ?? 0 : (r['old_sale'] as num?)?.toDouble() ?? 0;
                          final newV = isPurchase ? (r['new_purchase'] as num?)?.toDouble() ?? 0 : (r['new_sale'] as num?)?.toDouble() ?? 0;
                          return Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 3),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Text('${r['item_name']}（${r['unit']}）',
                                      style: const TextStyle(fontSize: 13), maxLines: 1, overflow: TextOverflow.ellipsis),
                                ),
                                Text('¥${fmtMoney(oldV)} → ', style: const TextStyle(fontSize: 13, color: Colors.grey)),
                                Text('¥${fmtMoney(newV)}', style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700)),
                              ],
                            ),
                          );
                        }
                        final g = previewGroup[i - previewRows.length];
                        return Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text('${g['item_name']}（${g['unit']}·${g['group_name']}）',
                                    style: const TextStyle(fontSize: 12, color: Colors.grey), maxLines: 1, overflow: TextOverflow.ellipsis),
                              ),
                              Text('¥${fmtMoney((g['old'] as num?)?.toDouble() ?? 0)} → ¥${fmtMoney((g['new'] as num?)?.toDouble() ?? 0)}',
                                  style: const TextStyle(fontSize: 12, color: Colors.grey)),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Row(
                      children: [
                        TextButton(onPressed: () => setDlg(() => step = 1), child: const Text('上一步')),
                        const Spacer(),
                        FilledButton(
                          style: FilledButton.styleFrom(minimumSize: const Size(160, 46)),
                          onPressed: executing ? null : doExec,
                          child: Text(executing ? '执行中…' : '确认执行'),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            );
          },
        ),
      );
      valueCtrl.dispose();
      if (saved == true) _load(); // 执行成功返回后刷新商品列表
    } catch (e) {
      toast(context, e.toString().replaceFirst('Exception: ', ''));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        flexibleSpace: appBarBackground(context), // 顶部露出主题背景（无标题文字）
        actions: [
          // 店员只读（隐藏新增入口）；新增统一在右上角（与店铺管理一致）
          if (!_isStaff)
            IconButton(
              tooltip: '新增商品',
              icon: const Icon(Icons.add),
              onPressed: () async {
                await Navigator.of(context).push(MaterialPageRoute(builder: (_) => const _ItemEditPage()));
                _load();
              },
            ),
          // 批量调价（老板）：一次选多个商品按百分比/固定值整体调价（价格组联动可选）
          if (!_isStaff)
            IconButton(
              tooltip: '批量调价',
              icon: const Icon(Icons.price_change_outlined),
              onPressed: _bulkPrice,
            ),
        ],
      ),
      body: Stack(
        children: [
          Positioned.fill(child: themePageBackground(context)),
          Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: TextField(
              controller: _searchCtrl,
              decoration: InputDecoration(
                prefixIcon: const Icon(Icons.search, size: 20),
                hintText: '搜索商品（名称关键字）',
                isDense: true,
              ),
              onChanged: (v) {
                _searchTimer?.cancel();
                _searchCtrl.text = v; // 常驻搜索词（返回后恢复用）
                final q = v.trim();
                _searchTimer =
                    Timer(const Duration(milliseconds: 350), () => _load(q: q));
              },
            ),
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : RefreshIndicator(
                    onRefresh: _load,
                    child: ListView(
                      padding: const EdgeInsets.all(16),
                      children: [
                  for (final it in _items)
                    Card(
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12), side: BorderSide(color: _c.divider)),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(12, 12, 8, 12),
                        child: Row(
                          children: [
                            Container(
                              width: 44,
                              height: 44,
                              decoration: BoxDecoration(
                                  color: _c.primary.withValues(alpha: 0.12),
                                  borderRadius: BorderRadius.circular(10)),
                              child: const Icon(Icons.inventory_2_outlined, color: Color(0xFF409EFF), size: 22),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(children: [
                                    Text('${it['name']}',
                                        style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 15)),
                                    const SizedBox(width: 8),
                                    Text('${it['category_name'] ?? ''}${((it['category_name'] as String?) ?? '').isEmpty ? (it['category'] ?? '') : ''}',
                                        style: TextStyle(color: _c.textSub)),
                                  ]),
                                  const SizedBox(height: 6),
                                  for (final p in (it['prices'] as List? ?? []))
                                    Padding(
                                      padding: const EdgeInsets.symmetric(vertical: 2),
                                      child: Text(
                                          _isStaff
                                              ? '${p['unit']}：售价 ¥${fmtPrice((p['sale_price'] as num?)?.toDouble() ?? 0)}'
                                              : '${p['unit']}：进价 ¥${fmtPrice((p['purchase_price'] as num?)?.toDouble() ?? 0)} → 售价 ¥${fmtPrice((p['sale_price'] as num?)?.toDouble() ?? 0)}',
                                          style: TextStyle(color: _c.textSub, fontSize: 13)),
                                    ),
                                ],
                              ),
                            ),
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (!_isStaff) ...[
                                  IconButton(
                                    icon: Icon(Icons.edit_outlined, size: 20, color: _c.primary),
                                    tooltip: '编辑',
                                    onPressed: () async {
                                      await Navigator.of(context)
                                          .push(MaterialPageRoute(builder: (_) => _ItemEditPage(item: it)));
                                      _load();
                                    },
                                  ),
                                  IconButton(
                                    icon: Icon(Icons.delete_outline, color: _c.danger),
                                    onPressed: () => _delete('${it['id']}', '${it['name']}'),
                                  ),
                                ],
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  if (_items.isEmpty)
                    Padding(
                      padding: const EdgeInsets.all(32),
                      child: Center(child: Text('暂无商品，点右上角 ＋ 添加', style: TextStyle(color: _c.textSub))),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
        ],
      ),
    );
  }
}

class _ItemEditPage extends StatefulWidget {
  const _ItemEditPage({this.item});
  /// 非空 = 编辑已有商品（含价格组增删改），保存走 PATCH /items 相关接口
  final Map<String, dynamic>? item;
  @override
  State<_ItemEditPage> createState() => _ItemEditPageState();
}

class _ItemEditPageState extends State<_ItemEditPage> {
  TaozhuColors get _c => Theme.of(context).extension<TaozhuColors>()!;
  final _nameCtrl = TextEditingController();
  late final List<Map<String, TextEditingController>> _priceRows;
  late final List<String?> _priceIds; // 与 _priceRows 平行：null=新增行（编辑模式下用于区分增/改/删）
  /// 价格组售价：与 _priceRows 平行——每组 [{groupId, ctrl, id}]（ctrl=该价格组售价输入）
  late final List<List<Map<String, dynamic>>> _groupPriceRows;
  final _countUnitCtrl = TextEditingController(); // 计数单位（袋/个…备货统计用；空=不折）
  List<Map<String, dynamic>> _cats = []; // 一级+二级全量（type=item）
  List<Map<String, dynamic>> _priceGroups = []; // 价格组（店铺等级→取价档）
  String? _topId; // 一级分类
  String? _subId; // 二级分类（依赖一级，可选）
  String? _pendingCid; // 编辑回显：_loadCats 完成后按 parent_id 反推一级/二级
  bool _busy = false;

  bool get _editing => widget.item != null;

  static Map<String, TextEditingController> _newRow(
      [String unit = '', String buy = '', String sell = '', String per = '']) => {
        'unit': TextEditingController(text: unit),
        'buy': TextEditingController(text: buy),
        'sell': TextEditingController(text: sell),
        'per': TextEditingController(text: per),
      };

  /// 该单位行的价格组售价输入列表（每价格组一个 controller + 对应组价行 id）
  List<Map<String, dynamic>> _newGroupRow() => [
        for (final g in _priceGroups)
          {'groupId': '${g['id']}', 'ctrl': TextEditingController(), 'id': null},
      ];

  @override
  void initState() {
    super.initState();
    final item = widget.item;
    if (item != null) {
      _nameCtrl.text = '${item['name'] ?? ''}';
      _countUnitCtrl.text = '${item['count_unit'] ?? ''}';
      final cid = '${item['category_id'] ?? ''}';
      _pendingCid = cid.isEmpty ? null : cid;
      final prices = ((item['prices'] as List?) ?? []).cast<Map<String, dynamic>>();
      if (prices.isEmpty) {
        _priceRows = [_newRow()];
        _priceIds = [null];
      } else {
        _priceRows = prices
            .map((p) => _newRow(
                  '${p['unit'] ?? ''}',
                  _priceText(p['purchase_price']),
                  _priceText(p['sale_price']),
                  _numText(p['per']),
                ))
            .toList();
        _priceIds = prices
            .map((p) => '${p['id'] ?? ''}'.isEmpty ? null : '${p['id']}')
            .toList();
      }
    } else {
      _priceRows = [_newRow()];
      _priceIds = [null];
    }
    _groupPriceRows = [for (final _ in _priceRows) <Map<String, dynamic>>[]];
    _loadCats();
    _loadPriceGroups();
  }

  /// 价格组加载：原生读本地镜像，Web 直连服务器（组价编辑依赖组列表）
  Future<void> _loadPriceGroups() async {
    var groups = <Map<String, dynamic>>[];
    if (kIsWeb) {
      try {
        final d = await Api.instance.get('/price-groups');
        groups = ((d['price_groups'] as List?) ?? []).cast<Map<String, dynamic>>();
      } catch (_) {}
    } else {
      groups = await LocalDb.getAll('price_groups');
    }
    if (!mounted) return;
    setState(() {
      _priceGroups = groups..sort((a, b) => ((a['sort'] as num?)?.toInt() ?? 0).compareTo((b['sort'] as num?)?.toInt() ?? 0));
      // 按组列表重建每行的组价输入（编辑回显：item.group_prices 按 unit+group_id 匹配填入）
      final item = widget.item;
      final orig = ((item?['group_prices'] as List?) ?? []).cast<Map<String, dynamic>>();
      for (int i = 0; i < _groupPriceRows.length; i++) {
        final unit = _priceRows[i]['unit']!.text.trim();
        _groupPriceRows[i] = [
          for (final g in _priceGroups)
            () {
              final match = orig.where((x) => '${x['unit']}' == unit && '${x['group_id']}' == '${g['id']}').firstOrNull;
              return {
                'groupId': '${g['id']}',
                'ctrl': TextEditingController(text: match != null ? _priceText(match['sale_price']) : ''),
                'id': match != null ? '${match['id']}' : null,
              };
            }(),
        ];
      }
    });
  }

  Future<void> _loadCats() async {
    var cats = <Map<String, dynamic>>[];
    // 页面加载零网络（项目铁律）：原生只读本地分类镜像，绝不访问网络；
    // 仅 Web（无本地库）直连服务器
    if (kIsWeb) {
      try {
        final d = await Api.instance.get('/categories?type=item');
        final net = ((d['categories'] as List?) ?? []).cast<Map<String, dynamic>>();
        if (net.isNotEmpty) {
          cats = net;
          await LocalDb.upsertList('categories', net);
        }
      } catch (_) {
        // Web 网络失败：分类留空，编辑页不阻塞
      }
    } else {
      cats = [for (final c in await LocalDb.getAll('categories')) if ('${c['type'] ?? ''}' == 'item') c];
    }
    if (!mounted) return;
    setState(() {
      _cats = cats; // 一级+二级全量
      // 编辑回显：按 category_id 反推一级/二级
      if (_pendingCid != null) {
        final c = cats.where((x) => '${x['id']}' == _pendingCid).firstOrNull;
        final pid = '${c?['parent_id'] ?? ''}';
        if (pid.isNotEmpty) {
          _topId = pid;
          _subId = _pendingCid;
        } else if (c != null) {
          _topId = _pendingCid;
          _subId = null;
        }
        _pendingCid = null;
      }
    });
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _countUnitCtrl.dispose();
    for (final r in _priceRows) {
      r['unit']?.dispose();
      r['buy']?.dispose();
      r['sell']?.dispose();
      r['per']?.dispose();
    }
    for (final gs in _groupPriceRows) {
      for (final g in gs) {
        (g['ctrl'] as TextEditingController?)?.dispose();
      }
    }
    super.dispose();
  }

  Future<void> _save() async {
    final name = _nameCtrl.text.trim();
    if (name.isEmpty) {
      toast(context, '请填写商品名称');
      return;
    }
    // 收集有效价格行（带 priceId 标记：null=新增）
    final rows = <Map<String, dynamic>>[];
    for (int i = 0; i < _priceRows.length; i++) {
      final unit = _priceRows[i]['unit']!.text.trim();
      final buy = double.tryParse(_priceRows[i]['buy']!.text) ?? 0;
      final sell = double.tryParse(_priceRows[i]['sell']!.text) ?? 0;
      final per = double.tryParse(_priceRows[i]['per']!.text) ?? 0;
      if (unit == '' || (buy <= 0 && sell <= 0)) continue;
      rows.add({'unit': unit, 'buy': buy, 'sell': sell, 'per': per > 0 ? per : 0, 'priceId': _priceIds[i]});
    }
    if (rows.isEmpty) {
      toast(context, '请至少填写一个单位价格');
      return;
    }
    // 收集价格组售价：{unit, group_id, sale_price, id?}（单位行 × 每价格组；售价>0 才算有效）
    final groupRows = <Map<String, dynamic>>[];
    for (int i = 0; i < _priceRows.length; i++) {
      final unit = _priceRows[i]['unit']!.text.trim();
      if (unit.isEmpty) continue;
      final gs = i < _groupPriceRows.length ? _groupPriceRows[i] : const <Map<String, dynamic>>[];
      for (final g in gs) {
        final price = double.tryParse((g['ctrl'] as TextEditingController).text) ?? 0;
        if (price <= 0) continue;
        groupRows.add({
          'unit': unit,
          'group_id': '${g['groupId']}',
          'sale_price': price,
          'id': g['id'] as String?,
        });
      }
    }
    final countUnit = _countUnitCtrl.text.trim();
    setState(() => _busy = true);
    final selId = _subId ?? _topId;
    final catName = selId == null
        ? ''
        : _cats.where((c) => '${c['id']}' == selId).map((c) => '${c['name']}').firstOrNull ?? '';
    if (kIsWeb) {
      // Web 无本地库/同步队列：直连服务端。新增 POST /items（含价格组整体提交）；
      // 编辑 PATCH /items/:id 改名称分类 + 价格组差量（新增行 POST /items/:id/prices、已有行 PATCH /item-prices/:id、被移除行 DELETE /item-prices/:id）
      try {
        if (_editing) {
          final itemId = '${widget.item!['id']}';
          await Api.instance.patch('/items/$itemId', {
            'name': name, 'category': catName, 'category_id': selId ?? '', 'count_unit': countUnit,
          });
          for (final r in rows) {
            final pid = r['priceId'] as String?;
            if (pid == null || pid.isEmpty) {
              await Api.instance.post('/items/$itemId/prices', {
                'unit': r['unit'], 'purchase_price': r['buy'], 'sale_price': r['sell'], 'per': r['per'],
              });
            } else {
              await Api.instance.patch('/item-prices/$pid', {
                'unit': r['unit'], 'purchase_price': r['buy'], 'sale_price': r['sell'], 'per': r['per'],
              });
            }
          }
          final origIds = ((widget.item!['prices'] as List?) ?? [])
              .map((p) => '${(p as Map)['id'] ?? ''}').where((x) => x.isNotEmpty).toSet();
          final kept = rows.map((r) => r['priceId'] as String?).whereType<String>().toSet();
          for (final pid in origIds.difference(kept)) {
            await Api.instance.delete('/item-prices/$pid');
          }
          // 价格组售价差量：新增/更新/删除
          final origGroupIds = ((widget.item!['group_prices'] as List?) ?? [])
              .map((p) => '${(p as Map)['id'] ?? ''}').where((x) => x.isNotEmpty).toSet();
          final keptGroupIds = groupRows.map((g) => g['id'] as String?).whereType<String>().toSet();
          for (final g in groupRows) {
            final gid = g['id'] as String?;
            if (gid == null || gid.isEmpty) {
              await Api.instance.post('/items/$itemId/group-prices', {
                'unit': g['unit'], 'group_id': g['group_id'], 'sale_price': g['sale_price'],
              });
            } else {
              await Api.instance.patch('/item-group-prices/$gid', {
                'unit': g['unit'], 'group_id': g['group_id'], 'sale_price': g['sale_price'],
              });
            }
          }
          for (final gid in origGroupIds.difference(keptGroupIds)) {
            await Api.instance.delete('/item-group-prices/$gid');
          }
        } else {
          await Api.instance.post('/items', {
            'name': name, 'category': catName, 'category_id': selId ?? '', 'count_unit': countUnit,
            'prices': [
              for (final r in rows)
                {'unit': r['unit'], 'purchase_price': r['buy'], 'sale_price': r['sell'], 'per': r['per']},
            ],
            'group_prices': [
              for (final g in groupRows)
                {'unit': g['unit'], 'group_id': g['group_id'], 'sale_price': g['sale_price']},
            ],
          });
        }
        toast(context, _editing ? '已保存' : '已添加');
        if (mounted) Navigator.pop(context, true);
      } catch (e) {
        toast(context, e.toString().replaceFirst('Exception: ', ''));
      } finally {
        if (mounted) setState(() => _busy = false);
      }
      return;
    }
    // 原生：写本地优先：构建完整 item payload（含 prices + group_prices）→ 落本地库 → 入队列 → debounce push
    final itemId = _editing ? '${widget.item!['id']}' : 'i${DateTime.now().millisecondsSinceEpoch}${Random().nextInt(0x7fffffff)}';
    final pricesPayload = <Map<String, dynamic>>[];
    for (final r in rows) {
      final pid = (r['priceId'] as String?) ?? 'pr${DateTime.now().microsecondsSinceEpoch}${Random().nextInt(0x7fffffff)}';
      pricesPayload.add({
        'id': pid, 'item_id': itemId, 'unit': r['unit'],
        'purchase_price': r['buy'], 'sale_price': r['sell'], 'per': r['per'], 'active': 1,
      });
    }
    final groupPricesPayload = <Map<String, dynamic>>[];
    for (final g in groupRows) {
      final gid = (g['id'] as String?) ?? 'gpr${DateTime.now().microsecondsSinceEpoch}${Random().nextInt(0x7fffffff)}';
      groupPricesPayload.add({
        'id': gid, 'item_id': itemId, 'unit': g['unit'],
        'group_id': g['group_id'], 'sale_price': g['sale_price'],
      });
    }
    final payload = {
      'id': itemId, 'name': name, 'category': catName,
      'category_id': selId ?? '', 'count_unit': countUnit, 'deleted_at': null,
      'prices': pricesPayload,
      'group_prices': groupPricesPayload,
    };
    await LocalDb.upsertOne('items', payload);
    await SyncService.enqueueChange(entityType: 'item', entitySyncId: itemId, payload: payload);
    toast(context, _editing ? '已保存，正在同步' : '已添加，正在同步');
    if (mounted) Navigator.pop(context, true);
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        flexibleSpace: appBarBackground(context)), // 顶部露出主题背景（无标题文字）
      body: Stack(
        children: [
          Positioned.fill(child: themePageBackground(context)),
          ListView(
            padding: const EdgeInsets.all(16),
            children: [
          TextField(controller: _nameCtrl, decoration: const InputDecoration(labelText: '商品名称 *')),
          const SizedBox(height: 12),
          DropdownButtonFormField<String>(
            key: ValueKey('top-$_topId'),
            initialValue: _topId,
            decoration: const InputDecoration(labelText: '分类（一级，可选）'),
            hint: const Text('选择一级分类'),
            items: _cats
                .where((c) => '${c['parent_id'] ?? ''}'.isEmpty)
                .map((c) => DropdownMenuItem(value: '${c['id']}', child: Text('${c['name']}')))
                .toList(),
            onChanged: (v) => setState(() {
              _topId = v;
              _subId = null; // 切换一级后二级重置
            }),
          ),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(
            key: ValueKey('sub-$_topId-$_subId'),
            initialValue: _subId,
            decoration: const InputDecoration(labelText: '分类（二级，可选）'),
            hint: Text(_topId == null ? '先选一级分类' : '选择二级分类（可选）'),
            items: _cats
                .where((c) => '${c['parent_id']}' == _topId)
                .map((c) => DropdownMenuItem(value: '${c['id']}', child: Text('${c['name']}')))
                .toList(),
            onChanged: _topId == null ? null : (v) => setState(() => _subId = v),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _countUnitCtrl,
            decoration: const InputDecoration(
              labelText: '计数单位（可选）',
              helperText: '备货按它统计：进货按大单位/卖货按小单位时，库存折算成它显示剩余量（如 1 箱折成 40 袋 → 填「袋」）。留空=不换算',
            ),
          ),
          const SizedBox(height: 16),
          const Text('单位价格（可多组，如 斤/包/箱）', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 8),
          for (int i = 0; i < _priceRows.length; i++)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _priceRows[i]['unit'],
                            decoration: const InputDecoration(labelText: '单位'),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: NumberPadField(
                            controller: _priceRows[i]['buy']!,
                            label: '进价',
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: NumberPadField(
                            controller: _priceRows[i]['sell']!,
                            label: '售价',
                          ),
                        ),
                        // 单位|进价|售价 后不再放删除图标（窄屏挤压输入框显示不全，用户要求去掉）；
                        // 删除该价格行改为长按卡片触发
                        const SizedBox(width: 36),
                      ],
                    ),
                    const SizedBox(height: 4),
                    NumberPadField(
                      controller: _priceRows[i]['per']!,
                      label: '每单位折合计数单位数（可选）',
                      helperText: '1 箱=40 袋就填 40；记单时会自动带出、也可改；用于库存备货折算与比价',
                    ),
                    if (_priceGroups.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      const Divider(height: 1),
                      const SizedBox(height: 6),
                      Text('价格组售价（按店铺等级带出；留空=不设）',
                          style: TextStyle(fontSize: 12, color: _c.textSub)),
                      const SizedBox(height: 6),
                      for (int gi = 0; gi < (i < _groupPriceRows.length ? _groupPriceRows[i].length : 0); gi++)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: NumberPadField(
                            controller: _groupPriceRows[i][gi]['ctrl'] as TextEditingController,
                            label: '${_priceGroups[gi]['name']}',
                          ),
                        ),
                    ],
                  ],
                ),
              ),
            ),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: () => setState(() {
                _priceRows.add(_newRow());
                _priceIds.add(null);
                _groupPriceRows.add(_newGroupRow());
              }),
              icon: const Icon(Icons.add),
              label: const Text('添加价格组'),
            ),
          ),
          const SizedBox(height: 12),
          FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
            onPressed: _busy ? null : _save,
            child: Text(_busy ? '保存中…' : '保存'),
          ),
            ],
          ),
        ],
      ),
    );
  }
}
