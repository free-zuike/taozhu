import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import '../api.dart';
import '../local_db.dart';
import '../log.dart';
import '../sync_service.dart';
import '../theme.dart';
import '../utils/money.dart';
import '../utils/download.dart';
import '../utils/trades_csv.dart';
import '../widgets/center_sheet.dart';
import 'router.dart';

class ClientsPage extends StatefulWidget {
  const ClientsPage({super.key});
  @override
  State<ClientsPage> createState() => _ClientsPageState();
}

class _ClientsPageState extends State<ClientsPage> {
  TaozhuColors get _c => Theme.of(context).extension<TaozhuColors>()!;
  List<Map<String, dynamic>> _clients = [];
  List<Map<String, dynamic>> _cats = [];
  List<Map<String, dynamic>> _priceGroups = []; // 价格组（店铺等级→取价档）
  Map<String, String> _catNameById = {}; // 本地分类 id → 名称（列表行显示分类用）
  bool _loading = true;
  Timer? _searchTimer;

  @override
  void initState() {
    super.initState();
    SyncService.version.addListener(_onSync);
    _load();
    _loadCats();
    _loadPriceGroups();
  }

  @override
  void dispose() {
    SyncService.version.removeListener(_onSync);
    _searchTimer?.cancel();
    super.dispose();
  }

  void _onSync() {
    if (mounted) {
      _load();
      _loadCats(); // 同步完成后刷新分类（本地库补全后，无网时店铺分类也不空白）
      _loadPriceGroups();
    }
  }

  /// 价格组加载：原生本地镜像（同步驱动），Web 直连服务器
  Future<void> _loadPriceGroups() async {
    var rows = <Map<String, dynamic>>[];
    if (kIsWeb) {
      try {
        final d = await Api.instance.get('/price-groups');
        rows = ((d['price_groups'] as List?) ?? []).cast<Map<String, dynamic>>();
      } catch (_) {
        return;
      }
    } else {
      rows = await LocalDb.getAll('price_groups');
    }
    if (mounted) setState(() {
      _priceGroups = rows..sort((a, b) => ((a['sort'] as num?)?.toInt() ?? 0).compareTo((b['sort'] as num?)?.toInt() ?? 0));
    });
  }

  Future<void> _loadCats() async {
    // 原生：本地镜像（同步驱动）；Web：直连服务器
    var rows = <Map<String, dynamic>>[];
    if (kIsWeb) {
      try {
        final d = await Api.instance.get('/categories?type=client');
        rows = ((d['categories'] as List?) ?? []).cast<Map<String, dynamic>>();
      } catch (_) {
        return;
      }
    } else {
      rows = (await LocalDb.getAll('categories'))
          .where((x) => '${x['type'] ?? ''}' == 'client')
          .toList();
    }
    if (mounted) setState(() {
      _cats = rows;
      // 本地分类 id → 名称映射（列表行显示分类用；本地镜像无 category_name 字段，需反查）
      _catNameById = {
        for (final x in rows) '${x['id']}': '${x['name'] ?? ''}',
      };
    });
  }

  List<Map<String, dynamic>> get _topCats =>
      _cats.where((c) => c['parent_id'] == null || '${c['parent_id']}' == '').toList();
  List<Map<String, dynamic>> _subCatsOf(String topId) =>
      _cats.where((c) => '${c['parent_id']}' == topId).toList();

  Future<void> _load({String q = ''}) async {
    final searching = q.isNotEmpty;
    if (kIsWeb) {
      // Web（无本地库）：普通加载本地秒开 + 网络刷新；搜索直连服务器
      if (!searching) {
        final local = await LocalDb.getAllByName('clients');
        // Web 端 LocalDb 恒空：跳过空渲染，避免 WS 通知时列表"空白→填充"跳动；仅本地有数据才先渲染
        if (local.isNotEmpty && mounted) {
          setState(() {
            _clients = local;
            _loading = false;
          });
        }
      }
      // ② 网络刷新 + 写本地库（静默；失败保留本地展示）
      try {
        final d = await Api.instance
            .get(searching ? '/clients?q=${Uri.encodeQueryComponent(q)}' : '/clients');
        final rows = ((d['clients'] as List?) ?? []).cast<Map<String, dynamic>>();
        // 本地已删除但尚未推送落地的店铺：过滤掉再展示/写库，防止"删了又出现"
        var visible = rows;
        if (!searching) {
          final hideIds = await SyncService.pendingDeletedIds('client');
          if (hideIds.isNotEmpty) {
            visible = rows.where((r) => !hideIds.contains('${r['id']}')).toList();
          }
          await LocalDb.upsertList('clients', visible);
        }
        if (!mounted) return;
        setState(() {
          _clients = visible;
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
    final local = await LocalDb.getAllByName('clients');
    // 本地计算各店欠款（Σ出货 − Σ收款，与服务端口径一致）：同步 payload 不含 sales_total/paid_total，
    // 列表行欠款若直接读这两个字段恒为 0
    if (!kIsWeb) {
      final s = <String, double>{};
      final p = <String, double>{};
      try {
        // 各店抹零配置（同步 payload 已含 round_stage/round_unit/round_carry；旧端/手工改库缺省=不抹零跟随全局）
        final cfgById = <String, ({String stage, String unit, double? carry})>{
          for (final c in local) '${c['id']}': normalizeRoundConfig(c['round_stage'], c['round_unit'], c['round_carry']),
        };
        // 出货侧按各店自身抹零配置分组（none=逐笔先舍入再累加；txn/day/total=组合计向下取整），
        // 与服务端 /clients debt 口径一致——勿原始 SUM 后一次舍入（尾数进位放大 427.8 vs 428）
        s.addAll(salesSideRoundedByClient(await LocalDb.getAll('sale_items'), cfgById));
        for (final x in await LocalDb.getAll('payments')) {
          final id = '${x['client_id']}';
          p[id] = (p[id] ?? 0) + Money.round(((x['amount'] as num?)?.toDouble() ?? 0) + ((x['waived'] as num?)?.toDouble() ?? 0));
        }
      } catch (_) {}
      _clientDebt = {
        for (final id in {...s.keys, ...p.keys}) id: (s[id] ?? 0) - (p[id] ?? 0),
      };
      // 各店第一笔记账日期（出货行/收款最早日期，与服务端 MIN(happened_at) 口径一致）
      final firstMap = <String, String>{};
      void take(String cid, String h) {
        if (cid.isEmpty || h.isEmpty) return;
        final d = h.length >= 10 ? h.substring(0, 10) : h;
        final cur = firstMap[cid];
        if (cur == null || d.compareTo(cur) < 0) firstMap[cid] = d;
      }
      try {
        for (final x in await LocalDb.getAll('sale_items')) {
          take('${x['client_id']}', '${x['happened_at'] ?? ''}');
        }
        for (final x in await LocalDb.getAll('payments')) {
          take('${x['client_id']}', '${x['happened_at'] ?? ''}');
        }
      } catch (_) {}
      _clientFirstDate = firstMap;
    }
    if (mounted) {
      setState(() {
        _clients = searching ? local.where((x) => '${x['name'] ?? ''}'.contains(q)).toList() : local;
        _loading = false;
      });
    }
  }

  /// 各店欠款（原生本地计算 map；Web 直接用服务端字段）
  Map<String, double> _clientDebt = {};

  /// 各店第一笔记账日期（原生本地聚合）：店铺行里缓存的 first_book_date 是上次拉 /clients
  /// 时的服务端旧值，改了某笔记录日期后不会自动更新，因此展示/天数都以本地聚合为准
  Map<String, String> _clientFirstDate = {};

  double _debt(Map<String, dynamic> c) {
    final server = ((c['sales_total'] as num?)?.toDouble() ?? 0) - ((c['paid_total'] as num?)?.toDouble() ?? 0);
    return _clientDebt['${c['id']}'] ?? server;
  }

  /// 店铺是否启用抹零（txn/day/total）；不抹零（none）= 原始金额显示
  bool _isRound(Map<String, dynamic> c) {
    final stage = '${c['round_stage'] ?? ''}';
    return stage == 'txn' || stage == 'day' || stage == 'total';
  }

  /// 记账起始日：本地聚合优先（原生），服务端字段兜底（Web 直连 /clients 返回 first_book_date）
  String _firstDateOf(Map<String, dynamic> c) {
    final local = _clientFirstDate['${c['id']}'];
    if (local != null && local.isNotEmpty) return local;
    return '${c['first_book_date'] ?? ''}';
  }

  /// 记账天数（今天 − 第一笔记账日期 + 1）
  int _bookDays(String firstDate) {
    final f = DateTime.tryParse(firstDate);
    if (f == null) return 0;
    final now = DateTime.now();
    final d = DateTime(now.year, now.month, now.day)
        .difference(DateTime(f.year, f.month, f.day))
        .inDays + 1;
    return d < 1 ? 1 : d;
  }

  Future<void> _edit([Map<String, dynamic>? c]) async {
    final nameCtrl = TextEditingController(text: c?['name'] as String? ?? '');
    final dayCtrl = TextEditingController(
        text: '${(((c?['month_start_day'] as num?) ?? 1)).toInt()}');
    String? selTopId;
    String? selSubId;
    // 店铺结账抹零配置（round_stage/round_unit/round_carry；编辑时取当前值，新增默认跟随全局）
    String selStage = c?['round_stage'] as String? ?? 'none';
    String selUnit = c?['round_unit'] as String? ?? 'yuan';
    double? selCarry = (c?['round_carry'] as num?)?.toDouble() ?? Money.carry;
    // 价格组（店铺等级→取价档；记单按等级带出该商品组价）
    String selGroup = c?['price_group_id'] as String? ?? '';
    // 编辑时按当前分类反推一级/二级
    final curId = c?['category_id'] as String? ?? '';
    if (curId.isNotEmpty) {
      final cur = _cats.where((x) => '${x['id']}' == curId).firstOrNull;
      if (cur != null && cur['parent_id'] != null && '${cur['parent_id']}' != '') {
        selTopId = '${cur['parent_id']}';
        selSubId = curId;
      } else if (cur != null) {
        selTopId = curId;
      }
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(c == null ? '新增店铺' : '编辑店铺'),
        content: StatefulBuilder(
          builder: (ctx, setDlg) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(controller: nameCtrl, decoration: const InputDecoration(labelText: '店铺名称 *')),
              const SizedBox(height: 8),
              // 每月起始日：直接填数字（1-28，1=自然月），结账周期从该日起算
              TextField(
                controller: dayCtrl,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: '每月起始日', helperText: '填 1-28，1=自然月'),
              ),
              const SizedBox(height: 8),
              if (_topCats.isNotEmpty) ...[
                const SizedBox(height: 8),
                DropdownButtonFormField<String>(
                  initialValue: selTopId,
                  decoration: const InputDecoration(labelText: '分类（可选）'),
                  hint: const Text('选择分类'),
                  items: _topCats
                      .map((x) => DropdownMenuItem(value: '${x['id']}', child: Text('${x['name']}')))
                      .toList(),
                  onChanged: (v) => setDlg(() {
                    selTopId = v;
                    selSubId = null;
                  }),
                ),
                if (selTopId != null && _subCatsOf(selTopId!).isNotEmpty) ...[
                  const SizedBox(height: 8),
                  DropdownButtonFormField<String>(
                    initialValue: selSubId,
                    decoration: const InputDecoration(labelText: '子分类（可选）'),
                    hint: const Text('如 火锅店/中餐'),
                    items: _subCatsOf(selTopId!)
                        .map((x) => DropdownMenuItem(value: '${x['id']}', child: Text('${x['name']}')))
                        .toList(),
                    onChanged: (v) => setDlg(() => selSubId = v),
                  ),
                ],
              ] else ...[
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text('暂无店铺分类，可先在「我的 → 分类管理」创建',
                      style: TextStyle(color: _c.textSub, fontSize: 12)),
                ),
              ],
              // 店铺结账抹零方式/精度：按店配置可随时改（不写死），欠款按此口径计算；
              // 不抹零=按实际金额显示，抹零精度无意义 → 禁用且不显示默认值（用户"不抹零就不该有抹零精度"）
              const SizedBox(height: 8),
              DropdownButtonFormField<String>(
                initialValue: selStage,
                decoration: const InputDecoration(labelText: '抹零方式', hintText: '不抹零=账单按实际金额显示'),
                items: const [
                  DropdownMenuItem(value: 'none', child: Text('不抹零（按实际金额显示）')),
                  DropdownMenuItem(value: 'txn', child: Text('每单抹零（每张出货单合计向下取整）')),
                  DropdownMenuItem(value: 'day', child: Text('按天抹零（每天合计向下取整）')),
                  DropdownMenuItem(value: 'total', child: Text('结账抹零（月末一次向下取整）')),
                ],
                onChanged: (v) => setDlg(() {
                  selStage = v ?? 'none';
                  if (selStage == 'none') selUnit = 'yuan'; // 不抹零时精度不生效，保存用默认值
                }),
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<String>(
                initialValue: selStage == 'none' ? null : selUnit,
                decoration: InputDecoration(
                    labelText: '抹零精度',
                    helperText: selStage == 'none' ? '不抹零=按实际金额显示（精度不生效）' : '取整到：元（不要小数）/ 角 / 分'),
                items: const [
                  DropdownMenuItem(value: 'yuan', child: Text('元（账单金额不要小数）')),
                  DropdownMenuItem(value: 'jiao', child: Text('角（显示到 1 位小数）')),
                  DropdownMenuItem(value: 'fen', child: Text('分（显示到 2 位小数）')),
                ],
                onChanged: selStage == 'none'
                    ? null
                    : (v) => setDlg(() => selUnit = v ?? 'yuan'),
              ),
              const SizedBox(height: 8),
              // 进位临界：欠款/结账逐笔舍入按该店进位（0.5=四舍五入、0.6=5舍6入）；未配置跟随全局
              DropdownButtonFormField<String>(
                initialValue: (selCarry == 0.5 || selCarry == 0.6) ? '${selCarry}' : null,
                decoration: const InputDecoration(labelText: '进位临界', helperText: '欠款逐笔按此进位'),
                hint: const Text('跟随全局'),
                items: const [
                  DropdownMenuItem(value: '0.5', child: Text('四舍五入（尾数≥5 进）')),
                  DropdownMenuItem(value: '0.6', child: Text('5舍6入（尾数 5 舍、≥6 进）')),
                ],
                onChanged: (v) => setDlg(() => selCarry = v == null ? null : double.tryParse(v)),
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<String>(
                initialValue: selGroup.isEmpty ? null : selGroup,
                decoration: const InputDecoration(labelText: '价格组（等级，可选）'),
                hint: const Text('不设=按默认价'),
                items: [
                  for (final g in _priceGroups)
                    DropdownMenuItem(value: '${g['id']}', child: Text('${g['name']}')),
                ],
                onChanged: (v) => setDlg(() => selGroup = v ?? ''),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('保存')),
        ],
      ),
    );
    if (ok != true) return;
    final name = nameCtrl.text.trim();
    if (name.isEmpty) {
      toast(context, '请填写店铺名称');
      return;
    }
    final msd = int.tryParse(dayCtrl.text.trim());
    if (msd == null || msd < 1 || msd > 28) {
      toast(context, '每月起始日须为 1-28 的整数');
      return;
    }
    final categoryId = selSubId ?? selTopId;
    if (kIsWeb) {
      // Web 无本地库/同步队列：直连服务端（App 走本地优先队列）
      try {
        if (c == null) {
          await Api.instance.post('/clients', {
            'name': name, 'month_start_day': msd, 'category_id': categoryId ?? '',
            'round_stage': selStage, 'round_unit': selUnit, 'round_carry': selCarry, 'price_group_id': selGroup,
          });
        } else {
          await Api.instance.patch('/clients/${c['id']}', {
            'name': name, 'month_start_day': msd, 'category_id': categoryId ?? '',
            'round_stage': selStage, 'round_unit': selUnit, 'round_carry': selCarry, 'price_group_id': selGroup,
          });
        }
        toast(context, '已保存');
      } catch (e) {
        toast(context, e.toString().replaceFirst('Exception: ', ''));
        return;
      }
      _load();
      return;
    }
    // 写本地优先
    if (c == null) {
      final id = 'c${DateTime.now().millisecondsSinceEpoch}${Random().nextInt(0x7fffffff)}';
      final payload = {
        'id': id, 'name': name, 'contact': '', 'phone': '', 'note': '',
        'start_date': '', 'end_date': '', 'month_start_day': msd,
        'round_stage': selStage, 'round_unit': selUnit, 'round_carry': selCarry,
        'category_id': categoryId ?? '', 'price_group_id': selGroup, 'deleted_at': null,
      };
      await LocalDb.upsertOne('clients', payload);
      await SyncService.enqueueChange(entityType: 'client', entitySyncId: id, payload: payload);
    } else {
      final payload = Map<String, dynamic>.from(c);
      payload['name'] = name;
      payload['month_start_day'] = msd;
      payload['category_id'] = categoryId ?? '';
      payload['round_stage'] = selStage;
      payload['round_unit'] = selUnit;
      payload['round_carry'] = selCarry;
      payload['price_group_id'] = selGroup;
      await LocalDb.upsertOne('clients', payload);
      await SyncService.enqueueChange(entityType: 'client', entitySyncId: '${c['id']}', payload: payload);
    }
    toast(context, '已保存，正在同步');
    _load();
  }

  Future<void> _delete(Map<String, dynamic> c) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除店铺'),
        content: Text('确定删除「${c['name']}」吗？历史记账不受影响。'),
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
        await Api.instance.delete('/clients/${c['id']}');
        toast(context, '已删除');
      } catch (e) {
        toast(context, e.toString().replaceFirst('Exception: ', ''));
        return;
      }
    } else {
      // 软删：本地删行 + 队列推送 upsert 带 deleted_at（服务端软删，历史单据引用不断）
      final delPayload = Map<String, dynamic>.from(c);
      delPayload['deleted_at'] = DateTime.now().toIso8601String();
      await LocalDb.deleteOne('clients', '${c['id']}');
      await SyncService.enqueueChange(entityType: 'client', entitySyncId: '${c['id']}', payload: delPayload);
      toast(context, '已删除，正在同步');
      appLog('op', '店铺 删除：「${c['name']}」');
      SyncService.version.notifyListeners();
    }
    _load();
  }

  /// 导出单店铺交易 CSV（该店全部出货+收款）
  Future<void> _exportClientTrades(Map<String, dynamic> c) async {
    try {
      final data = await loadTradesLocal();
      final csv = buildTradesCsv(data.sales, data.payments, onlyClientId: '${c['id']}');
      final bytes = Uint8List.fromList(utf8.encode(csv));
      await saveBytes(bytes, '${c['name']}-交易.csv', 'text/csv', '陶朱交易导出');
      if (kIsWeb) toast(context, '已导出「${c['name']}」交易 CSV');
    } catch (e) {
      toast(context, e.toString().replaceFirst('Exception: ', ''));
    }
  }

  /// 导入交易 CSV（店铺级）：[client] 指定目标店铺，选 CSV 文件解析后直接归入该店（行带店铺列忽略，强制当前店）
  Future<void> _importClientTrades(Map<String, dynamic> client) async {
    final text = await pickTradesCsv();
    if (text == null || text.trim().isEmpty) {
      toast(context, '未选择文件');
      return;
    }
    final r = await importTradesCsv(text, '${client['id']}', '${client['name']}');
    unawaited(SyncService.pushPending());
    SyncService.version.notifyListeners();
    toast(context, '已导入到「${client['name']}」：新增 ${r.ok} 条，跳过 ${r.skip} 条');
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        flexibleSpace: appBarBackground(context), // 顶部露出主题背景（无标题文字）
        actions: [
          // 店铺交易 导入/导出（用户"导入导出放在店铺管理中，按店铺级别"）——
          // 顶部不设导入/导出按钮，直接在每店铺行的 导出该店交易/导入该店交易 操作
          IconButton(onPressed: () => _edit(), icon: const Icon(Icons.add)),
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
              decoration: InputDecoration(
                prefixIcon: const Icon(Icons.search, size: 20),
                hintText: '搜索店铺（名称关键字）',
                isDense: true,
              ),
              onChanged: (v) {
                _searchTimer?.cancel();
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
                  for (final c in _clients)
                    Card(
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12), side: BorderSide(color: _c.divider)),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(12, 10, 8, 12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(children: [
                              Container(
                                width: 40,
                                height: 40,
                                decoration: BoxDecoration(
                                    color: const Color(0xFF409EFF).withValues(alpha: 0.12),
                                    borderRadius: BorderRadius.circular(10)),
                                child: const Icon(Icons.store_outlined, color: Color(0xFF409EFF), size: 22),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text('${c['name']}',
                                        style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 16),
                                        maxLines: 1, overflow: TextOverflow.ellipsis),
                                    if ('${c['category_name'] ?? ''}'.isNotEmpty ||
                                        '${_catNameById['${c['category_id'] ?? ''}'] ?? ''}'.isNotEmpty)
                                      Text(
                                        '${c['category_name'] ?? ''}'.isNotEmpty
                                            ? '${c['category_name']}'
                                            : '${_catNameById['${c['category_id'] ?? ''}']}',
                                        style: TextStyle(fontSize: 11, color: _c.textSub)),
                                  ],
                                ),
                              ),
                              IconButton(
                                icon: const Icon(Icons.edit_outlined, size: 20, color: Color(0xFF409EFF)),
                                onPressed: () => _edit(c),
                              ),
                              IconButton(
                                tooltip: '导出该店交易',
                                icon: Icon(Icons.download_outlined, size: 20, color: _c.textSub),
                                onPressed: () => _exportClientTrades(c),
                              ),
                              IconButton(
                                tooltip: '导入该店交易',
                                icon: Icon(Icons.upload_outlined, size: 20, color: _c.textSub),
                                onPressed: () => _importClientTrades(c),
                              ),
                              IconButton(
                                icon: Icon(Icons.delete_outline, size: 20, color: _c.danger),
                                onPressed: () => _delete(c),
                              ),
                            ]),
                            const SizedBox(height: 6),
                            Container(height: 1, color: _c.divider),
                            const SizedBox(height: 10),
                            // 三格统计（对齐收款账户卡布局）：记账天数 / 欠款 / 周期
                            Row(
                              children: [
                                Expanded(
                                  child: Column(children: [
                                    Text('${_bookDays(_firstDateOf(c))} 天',
                                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: _c.textMain)),
                                    const SizedBox(height: 2),
                                    Text('记账天数', style: TextStyle(fontSize: 11, color: _c.textSub)),
                                  ]),
                                ),
                                Container(width: 1, height: 28, color: _c.divider),
                                Expanded(
                                  child: Column(children: [
                                    Text(
                                      // 欠款显示按抹零方式：不抹零=原始金额（2 位），抹零=按精度（元/角/分）
                                      _isRound(c)
                                          ? '¥${fmtByUnit(_debt(c), '${c['round_unit'] ?? 'fen'}')}'
                                          : '¥${fmtMoney(_debt(c))}',
                                      style: TextStyle(
                                          fontSize: 16,
                                          fontWeight: FontWeight.w700,
                                          color: _debt(c) > 0 ? _c.danger : _c.success)),
                                    const SizedBox(height: 2),
                                    Text('欠款', style: TextStyle(fontSize: 11, color: _c.textSub)),
                                  ]),
                                ),
                                Container(width: 1, height: 28, color: _c.divider),
                                Expanded(
                                  child: Column(children: [
                                    Text(((c['month_start_day'] as num?) ?? 1) > 1
                                            ? '每月 ${c['month_start_day']} 日'
                                            : '自然月',
                                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: _c.textMain)),
                                    const SizedBox(height: 2),
                                    Text('周期', style: TextStyle(fontSize: 11, color: _c.textSub)),
                                  ]),
                                ),
                              ],
                            ),
                            if (_firstDateOf(c).isNotEmpty) ...[
                              const SizedBox(height: 6),
                              // 与「记账天数」同源：原生本地聚合优先（含本地未同步/刚改日期的记录），
                              // 不直接读店铺行里缓存的 first_book_date（上次拉 /clients 时的旧值，
                              // 改了某笔日期后不会自动更新 → 显示的"最早记录"落后于实际）
                              Text('记账起始 ${_firstDateOf(c)}',
                                  style: TextStyle(fontSize: 11, color: _c.textSub)),
                            ],
                          ],
                        ),
                      ),
                    ),
                  if (_clients.isEmpty)
                    Padding(
                      padding: const EdgeInsets.all(32),
                      child: Center(child: Text('暂无店铺，点右上角 ＋ 添加', style: TextStyle(color: _c.textSub))),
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
