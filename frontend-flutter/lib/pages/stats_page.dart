import 'dart:math';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import '../api.dart';
import '../local_db.dart';
import '../local_stats.dart';
import '../log.dart';
import '../sync_service.dart';
import '../theme.dart';
import '../utils/money.dart';

/// 统计：店铺胶囊选择 + 周期胶囊（今日/本月/上月/滚动月/自定义） + 日/月/年视图
/// 总览卡（含日均） + 折线图 + 商品排行 + 按店结账
class StatsPage extends StatefulWidget {
  const StatsPage({super.key});
  @override
  State<StatsPage> createState() => _StatsPageState();
}

class _StatsPageState extends State<StatsPage> {
  List<Map<String, dynamic>> _clients = [];
  String? _clientId;
  String _clientName = '全部店铺';
  String _kind = 'sale'; // sale=出货 | purchase=进货（统计报表切换）
  bool get _isBuy => _kind == 'purchase';

  String _mode = 'range';
  String _quick = 'rolling';
  DateTime? _customStart;
  DateTime? _customEnd;
  String _firstDate = ''; // 最早一笔记账日（/stats/years first_date，"全部"区间起点）

  List<String> _years = [];
  String? _year;
  int _month = DateTime.now().month;

  Map<String, dynamic> _summary = {};
  List<dynamic> _days = [];
  List<dynamic> _months = [];
  /// 全部店铺+出货：按店按日序列（/stats/daily shop_days，多色折线数据源；本地聚合同形）
  List<dynamic> _shopDays = [];
  List<dynamic> _clientsStats = [];
  /// 出货明细（商品级，原生本地聚合；Web 由 /sales 直连）——统计页「出货明细」分区
  List<Map<String, dynamic>> _saleDetail = [];
  List<dynamic> _itemsStats = [];
  List<dynamic> _cats = [];
  bool _loading = true;
  bool _loadedOnce = false; // 已渲染过一次统计（此后 WS 通知/下拉刷新静默更新，不再空白闪烁）
  bool _canSeeProfit = true; // 店员看不到毛利（后端 can_see_profit=false 时隐藏）

  // 主题语义色（Theme.of(context).extension<TaozhuColors>()）
  TaozhuColors get _c => Theme.of(context).extension<TaozhuColors>()!;
  Color get _primary => _c.primary;
  Color get _surface => _c.card;
  Color get _sub => _c.textSub;
  Color get _main => _c.textMain;
  Color get _danger => _c.danger;
  Color get _success => _c.success;
  Color get _line => _c.divider;

  @override
  void initState() {
    super.initState();
    // 本地优先：页面加载不访问网络；同步完成后（version 通知）再刷新统计数据
    SyncService.version.addListener(_onSync);
    _bootstrap();
  }

  @override
  void dispose() {
    SyncService.version.removeListener(_onSync);
    super.dispose();
  }

  void _onSync() {
    if (mounted) {
      // 同步完成：本地库店铺镜像可能更新（新增/改名/删除），刷新店铺选择器后重拉统计
      _loadClients();
      _load(network: true);
    }
  }

  /// 店铺选择器数据源：优先本地库镜像（零网络、同步完成自动刷新），空则回退 HTTP 缓存。
  /// 原生端页面加载不发网络请求（本地优先铁律），Web 直连在 _bootstrap 里刷新。
  Future<void> _loadClients() async {
    var list = await LocalDb.getAllByName('clients');
    if (list.isEmpty) {
      final cachedClients = await Api.instance.getCached('/clients');
      if (cachedClients != null) {
        list = ((cachedClients['clients'] as List?) ?? []).cast<Map<String, dynamic>>();
      }
    }
    if (!mounted) return;
    setState(() => _clients = list.cast<Map<String, dynamic>>());
  }

  Future<void> _bootstrap() async {
    final now = DateTime.now();
    _year = '$now.year';
    final cachedClients = await Api.instance.getCached('/clients');
    if (cachedClients != null) {
      _clients = ((cachedClients['clients'] as List?) ?? []).cast<Map<String, dynamic>>();
    }
    final cachedYears = await Api.instance.getCachedRaw('/stats/years');
    if (cachedYears != null) {
      _years = ((cachedYears['years'] as List?) ?? []).map((e) => '$e').toList();
      _firstDate = '${cachedYears['first_date'] ?? ''}';
    }
    // 统计本地优先加载（有缓存秒开）；网络刷新只由同步完成/下拉触发，页面加载不发请求
    if (kIsWeb) {
      // Web 无本地缓存语义，直连服务器刷新
      try {
        final results = await Future.wait([
          Api.instance.get('/clients'),
          Api.instance.get('/stats/years'),
        ]);
        await Api.instance.setCache('/clients', results[0]);
        await Api.instance.setCache('/stats/years', results[1]);
        if (!mounted) return;
        _clients = ((results[0]['clients'] as List?) ?? []).cast<Map<String, dynamic>>();
        _years = ((results[1]['years'] as List?) ?? []).map((e) => '$e').toList();
        _firstDate = '${results[1]['first_date'] ?? ''}';
        if (_years.isNotEmpty && !_years.contains(_year)) _year = _years.last;
      } catch (e) {
        appLog('net', '统计店铺/年份刷新失败: ${e.toString().split('\n').first}', level: 'error');
      }
    } else {
      // 原生：本地库店铺镜像为权威（同步驱动刷新），页面加载零网络
      await _loadClients();
      final localY = await localYears(clientId: _clientId);
      _years = (localY['years'] as List?)?.map((e) => '$e').toList() ?? [];
      _firstDate = '${localY['first_date'] ?? ''}';
      if (_years.isNotEmpty && !_years.contains(_year)) _year = _years.last;
    }
    await _load(network: kIsWeb);
  }

  String _fmtDate(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  DateTime _monthEnd(int y, int m) => DateTime(y, m + 1, 0);

  /// 选中店铺的每月起始日（1=自然月，可设 1-28）
  int get _msd {
    if (_clientId != null) {
      final c = _clients.where((x) => '${x['id']}' == _clientId).firstOrNull;
      final v = c?['month_start_day'];
      if (v is num && v.toInt() >= 1 && v.toInt() <= 28) return v.toInt();
    }
    return 1;
  }

  /// 某月周期（按起始日）：[起始日, 次月起始日)；起始日=1 时按自然月
  (String, String) _periodOf(int startDay, DateTime anchor) {
    if (startDay <= 1) {
      final first = DateTime(anchor.year, anchor.month, 1);
      final last = DateTime(anchor.year, anchor.month + 1, 0);
      return (_fmtDate(first), _fmtDate(last));
    }
    final thisStart = DateTime(anchor.year, anchor.month, startDay);
    final (s, e) = anchor.day >= startDay
        ? (thisStart, DateTime(anchor.year, anchor.month + 1, startDay))
        : (DateTime(anchor.year, anchor.month - 1, startDay), thisStart);
    return (_fmtDate(s), _fmtDate(e.subtract(const Duration(days: 1))));
  }

  (String, String) get _range {
    final now = DateTime.now();
    switch (_quick) {
      case 'today':
        final d = _fmtDate(now);
        return (d, d);
      case 'year':
        // 今年：1月1日到今天
        return (_fmtDate(DateTime(now.year, 1, 1)), _fmtDate(now));
      case 'all':
        // 全部：最早一笔记账日到今天
        final f = _firstDate.isEmpty ? _fmtDate(DateTime(now.year, 1, 1)) : _firstDate;
        return (f, _fmtDate(now));
      case 'custom':
        if (_customStart != null && _customEnd != null) {
          return (_fmtDate(_customStart!), _fmtDate(_customEnd!));
        }
        return (_fmtDate(DateTime(now.year, now.month, 1)), _fmtDate(now));
      default:
        // 当月（1 号至今天；用户要求「当月」而非近 30 天窗口）
        return (_fmtDate(DateTime(now.year, now.month, 1)), _fmtDate(now));
    }
  }

  (String, String) get _viewRange {
    if (_mode == 'month') {
      return (_fmtDate(DateTime(int.parse(_year!), _month, 1)), _fmtDate(_monthEnd(int.parse(_year!), _month)));
    }
    return _range;
  }

  /// 区间天数（含首尾）
  int get _spanDays {
    final (s, e) = _viewRange;
    final a = DateTime.tryParse(s);
    final b = DateTime.tryParse(e);
    if (a == null || b == null) return 1;
    return max(1, b.difference(a).inDays + 1);
  }

  /// 本地聚合映射（与请求路径一一对应，返回与后端接口同形 Map）
  Future<Map<String, dynamic>?> _localFor(String path, String start, String end) async {
    final cid = _clientId;
    if (path.startsWith('/stats/summary')) return localSummary(start, end, cid, kind: _kind);
    if (path.startsWith('/stats/daily')) return localDaily(start, end, cid, kind: _kind);
    if (path.startsWith('/stats/items')) return localItems(start, end, cid, kind: _kind);
    if (path.startsWith('/stats/categories')) return localCategories(start, end, cid, kind: _kind);
    if (path.startsWith('/stats/clients')) return localClientStats(start, end);
    if (path.startsWith('/stats/monthly')) return localMonthly(_year ?? '', cid, kind: _kind);
    return null;
  }

  Future<void> _load({bool network = false}) async {
    try {
    final (start, end) = _viewRange;
    final cq = _clientId != null && !_isBuy ? '&client_id=$_clientId' : '';
    final kq = '&kind=$_kind';
    final isYear = _mode == 'year';
    final paths = isYear
        ? ['/stats/monthly?year=$_year$kq']
        : [
            '/stats/summary?start=$start&end=$end$cq$kq',
            '/stats/daily?start=$start&end=$end$cq$kq',
            '/stats/items?start=$start&end=$end$cq$kq',
            '/stats/categories?start=$start&end=$end$cq$kq',
            if (_clientId == null && !_isBuy) '/stats/clients?start=$start&end=$end',
          ];
    // 本地优先：有缓存先渲染（秒开不转圈）；网络刷新仅同步完成/下拉/Web 直连时执行，
    // 页面加载不发请求（本地优先铁律：只有同步才访问网络获取数据）
    final cached = await Future.wait(paths.map((p) => Api.instance.getCachedRaw(p)));
    if (cached.any((x) => x != null)) {
      if (!mounted) return;
      _applyStats(isYear, cached);
      _loadedOnce = true;
    } else if (!_loadedOnce) {
      // 仅首次（从未渲染过）显示 loading；已有数据时静默刷新，避免页面空白跳动
      setState(() => _loading = true);
    }
    // 原生：本地镜像即时聚合（本地优先，零网络秒开；数据由同步驱动刷新，切换店铺/周期立即重算。
    // 注意：页面首载也必须执行本地聚合（不能提前 return），否则统计一直空白需手动点击才显示）
    if (!kIsWeb) {
      final local = await Future.wait(paths.map((p) => _localFor(p, start, end)));
      final detail = await localSaleDetail(start, end, _clientId, kind: _kind);
      if (!mounted) return;
      // 本地有数据：用本地镜像（本地优先）；本地空（未同步过）继续走网络兜底，避免"打开统计没数据"
      final hasLocal = local.any((x) => x != null && '${x}'.trim() != '[]' && '${x}'.trim() != '{}');
      setState(() {
        _saleDetail = detail;
      });
      _applyStats(isYear, local);
      _loadedOnce = true;
      _loading = false;
      if (hasLocal) return;
    }
    try {
      final results = await Future.wait(paths.map((p) => Api.instance.get(p)));
      for (var i = 0; i < paths.length; i++) {
        if (results[i].isNotEmpty) await Api.instance.setCache(paths[i], results[i]);
      }
      // Web 明细：直连行级数组组装（出货 /sales、进货 /purchases；原生走本地镜像同构字段）
      final detail = <Map<String, dynamic>>[];
      try {
        final d = await Api.instance.get(
            _isBuy
                ? '/purchases?date_from=$start&date_to=$end&limit=1000'
                : '/sales?client_id=${_clientId ?? ''}&date_from=$start&date_to=$end&limit=1000');
        final rowsKey = _isBuy ? 'purchase_items' : 'sale_items';
        for (final r in ((d[rowsKey] as List?) ?? []).cast<Map<String, dynamic>>()) {
          final h = '${r['happened_at'] ?? ''}';
          if (h.isEmpty) continue;
          detail.add(<String, dynamic>{
            'date': h.substring(0, 10),
            'client_name': _isBuy ? '' : '${r['client_name'] ?? ''}',
            'name': '${r['item_name'] ?? ''}',
            'quantity': (r['quantity'] as num?)?.toDouble() ?? 0,
            'unit': '${r['unit'] ?? ''}',
            'amount': (r['amount'] as num?)?.toDouble() ?? 0,
          });
        }
        detail.sort((a, b) => '${a['date']}'.compareTo('${b['date']}'));
      } catch (_) {}
      if (!mounted) return;
      setState(() => _saleDetail = detail);
      _applyStats(isYear, results);
      _loadedOnce = true;
    } catch (_) {
      // 离线：有缓存已展示缓存，无缓存显示空态；错误已记日志，不再弹提示
      if (!mounted) return;
      if (!cached.any((x) => x != null)) {
        setState(() => _loading = false);
      }
    }
    } catch (e) {
      // 任何加载异常复位 loading，不再转圈
      debugPrint('统计加载异常: ${e.toString().split('\n').first}');
    } finally {
      if (mounted && _loading) setState(() => _loading = false);
    }
  }

  /// 把一批统计响应应用到页面状态（缓存与网络结果共用）
  void _applyStats(bool isYear, List<Map<String, dynamic>?> results) {
    if (isYear) {
      final r = results.firstOrNull;
      setState(() {
        _months = ((r?['months'] as List?) ?? []);
        _days = [];
        _itemsStats = [];
        _cats = [];
        _canSeeProfit = (r?['can_see_profit'] as bool?) ?? true;
        _loading = false;
      });
      return;
    }
    setState(() {
      _summary = results[0] ?? _summary;
      _days = ((results[1]?['days'] as List?) ?? []);
      _shopDays = ((results[1]?['shop_days'] as List?) ?? []);
      _itemsStats = ((results[2]?['items'] as List?) ?? []).cast<Map<String, dynamic>>();
      _cats = ((results[3]?['categories'] as List?) ?? []).cast<Map<String, dynamic>>();
      _clientsStats = results.length > 4 ? ((results[4]?['clients'] as List?) ?? []) : [];
      _canSeeProfit = (results[0]?['can_see_profit'] as bool?) ?? true;
      _loading = false;
    });
  }

  double _num(Object? v) => (v is num ? v.toDouble() : double.tryParse('$v') ?? 0);

  Future<void> _pickShop() async {
    final picked = await showDialog<String?>(
      context: context,
      builder: (ctx) => Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360, maxHeight: 480),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('选择店铺', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 16)),
              ),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    _shopItem(ctx, null, '全部店铺'),
                    for (final c in _clients) _shopItem(ctx, '${c['id']}', '${c['name']}'),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (picked != _clientId) {
      setState(() {
        _clientId = picked;
        _clientName = picked == null
            ? '全部店铺'
            : (_clients.where((c) => '${c['id']}' == picked).map((c) => '${c['name']}').firstOrNull ?? '全部店铺');
      });
      _load(network: true);
    }
  }

  Widget _shopItem(BuildContext ctx, String? id, String name) {
    final active = _clientId == id;
    return ListTile(
      dense: true,
      leading: Icon(active ? Icons.check_circle : Icons.store_outlined,
          color: active ? _primary : _sub),
      title: Text(name,
          style: TextStyle(
            color: active ? _primary : _main,
            fontWeight: active ? FontWeight.w600 : FontWeight.w400,
          )),
      onTap: () => Navigator.pop(ctx, id),
    );
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final (start, end) = _viewRange;
    return Scaffold(
    
      // 无 AppBar：顶部整块露出主题背景
      body: Stack(
        children: [
          Positioned.fill(child: themePageBackground(context)),
          SafeArea(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : RefreshIndicator(
                    onRefresh: _load,
                    child: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  // 出货 / 进货 统计切换
                  SizedBox(
                    width: double.infinity,
                    child: SegmentedButton<String>(
                      segments: const [
                        ButtonSegment(value: 'sale', label: Text('出货')),
                        ButtonSegment(value: 'purchase', label: Text('进货')),
                      ],
                      selected: {_kind},
                      onSelectionChanged: (s) {
                        setState(() => _kind = s.first);
                        _load(network: true);
                      },
                    ),
                  ),
                  const SizedBox(height: 12),
                  // 店铺胶囊（全宽，店名完整显示，不再被右侧按钮挤压）；进货视图无店铺维度隐藏
                  if (!_isBuy) ...[
                    InkWell(
                      borderRadius: BorderRadius.circular(20),
                      onTap: _pickShop,
                      child: Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                        decoration: BoxDecoration(
                          // 透明：露出主题背景图案
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(color: _primary.withOpacity(0.35)),
                        ),
                        child: Row(
                          children: [
                            Icon(Icons.store_outlined, size: 18, color: _primary),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(_clientName,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontWeight: FontWeight.w600, fontSize: 15, color: _main)),
                            ),
                            Text('切换', style: TextStyle(fontSize: 12, color: _primary)),
                            const SizedBox(width: 2),
                            Icon(Icons.expand_more, size: 18, color: _sub),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                  ],
                  // 快捷区间：统一一行（今日 / 当月 / 自定义），无重复模式切换
                  _quickBar(),
                  const SizedBox(height: 6),
                  Text('$start ~ $end（${_spanDays} 天${_mode == 'range' && _msd > 1 ? ' · 每月 $_msd 日起算' : ''}）',
                      style: TextStyle(color: _sub, fontSize: 12)),
                  const SizedBox(height: 12),
                  const SizedBox(height: 20),
                  _sectionTitle(_isBuy
                      ? (_quick == 'year' || _quick == 'all' ? '月度进货趋势' : '每日进货趋势')
                      : (_quick == 'year' || _quick == 'all' ? '月度出货趋势' : '每日出货趋势')),
                  const SizedBox(height: 8),
                  _lineChart(),
                  const SizedBox(height: 20),
                  _sectionTitle(_isBuy ? '分类排行（进货额）' : '分类排行（出货额）'),
                  const SizedBox(height: 8),
                  for (final (i, c) in _cats.indexed)
                    // 分类排行只显示出货/进货金额：不同分类下商品计数单位不同（斤/盒/件），数量跨分类合计无意义
                    // 名称居中显示（用户要求）
                    _rankCardCenter(i + 1, _c.warning, '${c['category']}', '¥${fmtMoney(_num(c['amount']))}'),
                  if (_cats.isEmpty) _empty('该区间暂无分类数据', Icons.category_outlined),
                  if (!_isBuy) ...[
                    const SizedBox(height: 20),
                    _sectionTitle('商品出货排行（数量 · 金额）'),
                    const SizedBox(height: 8),
                    // 商品出货重量排行：按 商品+单位 聚合数量降序（用户"添加实际商品出货重量的排行"）
                    for (final (i, it) in _itemRank().indexed)
                      _rankCard(
                        i + 1,
                        _c.warning,
                        '${it['name'] ?? ''}',
                        '${(it['quantity'] as double).toStringAsFixed(2)}${it['unit'] ?? ''}${_canSeeProfit ? ' · 毛利 ¥${fmtMoney(_num(it['gross']))}' : ''}',
                        '¥${fmtMoney(_num(it['amount']))}',
                      ),
                    if (_itemRank().isEmpty) _empty('该区间暂无商品出货数据', Icons.inventory_2_outlined),
                  ],
                  if (!_isBuy && _clientId == null && _mode != 'year') ...[
                    const SizedBox(height: 20),
                    _sectionTitle('按店结账（元）'),
                    const SizedBox(height: 8),
                    for (final (i, c) in _clientsStats.indexed) _clientStatCard(i, c),
                    if (_clientsStats.isEmpty) _empty('该区间暂无数据', Icons.store_outlined),
                  ],
                ],
              ),
            ),
            ),
        ],
      ),
    );
  }

  /// 商品出货排行：按 商品+单位 聚合（同商品同单位数量相加），数量降序——
  /// 用户"实际商品出货重量的排行"（不同单位分开，避免斤/盒混算）
  List<Map<String, dynamic>> _itemRank() {
    final agg = <String, Map<String, dynamic>>{};
    for (final d in _saleDetail) {
      final key = '${d['name'] ?? ''}\u0000${d['unit'] ?? ''}';
      final prev = agg[key];
      if (prev == null) {
        agg[key] = {
          'name': d['name'] ?? '',
          'unit': d['unit'] ?? '',
          'quantity': _num(d['quantity']),
          'amount': _num(d['amount']),
          'gross': (_num(d['sale_price']) - _num(d['cost_price'])) * _num(d['quantity']),
        };
      } else {
        prev['quantity'] = (prev['quantity'] as double) + _num(d['quantity']);
        prev['amount'] = (prev['amount'] as double) + _num(d['amount']);
        prev['gross'] = (prev['gross'] as double) + (_num(d['sale_price']) - _num(d['cost_price'])) * _num(d['quantity']);
      }
    }
    final list = agg.values.toList()
      ..sort((a, b) => (b['quantity'] as double).compareTo(a['quantity'] as double));
    return list.take(20).toList();
  }

  // ── 周期胶囊（对齐小程序：今天 / 当月 / 今年 / 全部 / 自定义，自定义在最后）──
  Widget _quickBar() {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        _pill('今天', 'today'),
        _pill('当月', 'rolling'),
        _pill('今年', 'year'),
        _pill('全部', 'all'),
        _pill('自定义', 'custom', icon: Icons.date_range),
      ],
    );
  }

  Widget _pill(String label, String value, {IconData? icon}) {
    final active = _quick == value;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 160),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () {
          if (value == 'custom') {
            _pickRange();
            return;
          }
          setState(() => _quick = value);
          _load(network: true);
        },
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(
            color: active ? _primary : _surface,
            borderRadius: BorderRadius.circular(16),
            border: active ? null : Border.all(color: _line),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 14, color: active ? Colors.white : _sub),
                const SizedBox(width: 4),
              ],
              Text(label,
                  style: TextStyle(
                    color: active ? Colors.white : _main,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                    fontSize: 13,
                  )),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _pickRange() async {
    final now = DateTime.now();
    final picked = await showDateRangePicker(
      context: context,
      firstDate: DateTime(now.year - 3),
      lastDate: DateTime(now.year + 1, 12, 31),
      initialDateRange: DateTimeRange(
        start: _customStart ?? DateTime(now.year, now.month, 1),
        end: _customEnd ?? now,
      ),
    );
    if (picked != null) {
      setState(() {
        _quick = 'custom';
        _customStart = picked.start;
        _customEnd = picked.end;
      });
      _load(network: true);
    }
  }

  Widget _monthBar() {
    return Row(
      children: [
        const Text('年：', style: TextStyle(fontWeight: FontWeight.w600)),
        DropdownButton<String>(
          value: _year,
          items: _years.map((y) => DropdownMenuItem(value: y, child: Text('$y'))).toList(),
          onChanged: (v) {
            setState(() => _year = v);
            _load(network: true);
          },
        ),
        const SizedBox(width: 16),
        const Text('月：', style: TextStyle(fontWeight: FontWeight.w600)),
        DropdownButton<int>(
          value: _month,
          items: [for (int i = 1; i <= 12; i++) DropdownMenuItem(value: i, child: Text('$i月'))],
          onChanged: (v) {
            setState(() => _month = v!);
            _load(network: true);
          },
        ),
      ],
    );
  }

  Widget _yearBar() {
    return Row(
      children: [
        const Text('年份：', style: TextStyle(fontWeight: FontWeight.w600)),
        DropdownButton<String>(
          value: _year,
          items: _years.map((y) => DropdownMenuItem(value: y, child: Text('$y 年'))).toList(),
          onChanged: (v) {
            setState(() => _year = v);
            _load(network: true);
          },
        ),
      ],
    );
  }

  Widget _summaryCards() {
    final sales = _mode == 'year'
        ? _months.fold<double>(0, (s, x) => s + _num(x['sales_total']))
        : _num(_summary['sales_total']);
    final gross = _mode == 'year'
        ? _months.fold<double>(0, (s, x) => s + _num(x['gross_profit']))
        : _num(_summary['gross_profit']);
    final paid = _mode == 'year'
        ? _months.fold<double>(0, (s, x) => s + _num(x['paid_total']))
        : _num(_summary['paid_total']);
    // 进货视图：进货额 + 笔数（无毛利/收款/欠款维度）；年期汇总=12 月舍入值求和有尾差，
    // 统一按当前舍入口径（与服务器统计/单月展示一致）
    final data = _isBuy
        ? <String, double>{
            '进货': Money.round(sales),
            if (_mode != 'year') '天数': _days.length.toDouble(),
          }
        : <String, double>{
            '出货': Money.round(sales),
            if (_canSeeProfit) '毛利': Money.round(gross),
            '收款': Money.round(paid),
            if (_mode != 'year') '进货': Money.round(_num(_summary['purchase_total'])),
            if (_mode != 'year') '欠款': Money.round(_num(_summary['debt'])),
          };
    final w = MediaQuery.of(context).size.width;
    final itemW = (w.clamp(200.0, 900.0) - 16 * 2 - 12) / 2;
    return Wrap(
      spacing: 12,
      runSpacing: 12,
      children: [
        for (final e in data.entries)
          SizedBox(
            width: itemW,
            child: Card(
              color: Colors.transparent, // 透明：露出主题背景图案
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
                side: BorderSide(color: _primary.withOpacity(0.25)),
              ),
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(e.key, style: TextStyle(color: _sub, fontSize: 13)),
                    const SizedBox(height: 6),
                    Text('¥${fmtMoney(e.value)}',
                        style: TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                          color: e.key == '欠款' && e.value > 0
                              ? _danger
                              : _main,
                        )),
                    if (e.key == '出货' || e.key == '进货')
                      Text('日均 ¥${fmtMoney(sales / _spanDays)}',
                          style: TextStyle(color: _sub, fontSize: 12)),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// 区块标题：主色竖条 + 加粗文字
  Widget _sectionTitle(String t) {
    return Row(
      children: [
        Container(
          width: 4,
          height: 14,
          decoration: BoxDecoration(color: _primary, borderRadius: BorderRadius.circular(2)),
        ),
        const SizedBox(width: 8),
        Text(t, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15)),
      ],
    );
  }

  /// 排行卡片：序号底色块 + 标题/副标题 + 金额（圆角 12，亮白/暗 #1C1C1E）
  /// 分类排行卡片：分类名称垂直居中（用户要求"垂直居中"——非水平居中；名称保持左对齐，
  /// 在卡片高度内上下居中，与序号/金额垂直对齐）
  Widget _rankCardCenter(int rank, Color color, String title, String amount) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: _surface,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center, // 垂直居中（用户要求）
        children: [
          Container(
            width: 30,
            height: 30,
            decoration: BoxDecoration(color: color.withOpacity(0.12), borderRadius: BorderRadius.circular(9)),
            child: Center(
              child: Text('$rank',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: color)),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: _main)),
          ),
          const SizedBox(width: 8),
          Text(amount,
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: color)),
        ],
      ),
    );
  }

  Widget _rankCard(int rank, Color color, String title, String subtitle, String amount,
      {Color? amountColor}) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: _surface,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Container(
            width: 30,
            height: 30,
            decoration: BoxDecoration(color: color.withOpacity(0.12), borderRadius: BorderRadius.circular(9)),
            child: Center(
              child: Text('$rank',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: color)),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: _main)),
                const SizedBox(height: 2),
                Text(subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: _sub)),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Text(amount,
              style: TextStyle(
                  fontSize: 14, fontWeight: FontWeight.w700, color: amountColor ?? _primary)),
        ],
      ),
    );
  }

  /// 按店结账卡片：本区间出货/收款/毛利 + 该店**全部历史**欠款。
  /// 欠款不按区间重算——否则老欠款在"本月/今日"视图里显示 0（用户"为什么有些是显示0"）。
  Widget _clientStatCard(int i, Map<String, dynamic> c) {
    final cSales = _num(c['sales_total']);
    final cPaid = _num(c['paid_total']);
    final cGross = _num(c['gross_profit']);
    final cDebt = c['debt'] != null ? _num(c['debt']) : cSales - cPaid;
    final noTxn = cSales == 0 && cPaid == 0 && cGross == 0;
    return _rankCard(
      i + 1,
      _success,
      '${c['name']}',
      noTxn
          ? '本期无出货/收款'
          : '出货 ¥${fmtMoney(cSales)} · 已收 ¥${fmtMoney(cPaid)}${_canSeeProfit ? ' · 毛利 ¥${fmtMoney(cGross)}' : ''}',
      '欠 ¥${fmtByUnit(cDebt, displayUnitOf(c['round_stage'], c['round_unit']))}',
      amountColor: cDebt > 0 ? _danger : _success,
    );
  }

  /// 空态：图标 + 文案
  Widget _empty(String text, IconData icon) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 20),
      child: Column(
        children: [
          Icon(icon, size: 36, color: const Color(0xFFD0D5DD)),
          const SizedBox(height: 10),
          Text(text, style: TextStyle(color: _sub)),
        ],
      ),
    );
  }

  // ── 折线图（自绘） ──
  Widget _lineChart() {
    // 数据源：今年/全部=按天聚合为按月（折线点/标签按月，避免几百天挤爆——用户"日期越来越挤"）；
    // 当月/自定义=按天（点位每天不变，底部标签每 5 天抽稀显示）
    final monthlyView = _quick == 'year' || _quick == 'all';
    final agg = <String, double>{};
    for (final d in _days) {
      final day = '${d['day'] ?? ''}';
      final k = monthlyView ? (day.length >= 7 ? day.substring(0, 7) : '') : day;
      if (k.isEmpty) continue;
      agg[k] = (agg[k] ?? 0) + _num(d['sales_total']);
    }
    final keys = agg.keys.toList()..sort();
    final buckets = <Map<String, dynamic>>[
      for (final k in keys) <String, dynamic>{'k': k, 'sales_total': agg[k]},
    ];
    if (buckets.isEmpty) {
      return _empty('该区间暂无数据', Icons.show_chart);
    }
    final values = buckets.map<double>((x) => _num(x['sales_total'])).toList();
    final labels = buckets.map((x) => '${x['k']}').toList();
    // 全部店铺+出货：每店一条彩色折线（最多 6 家 + 其余合计灰线，避免店铺多时线条挤爆不可读）
    final series = (_clientId == null && !_isBuy) ? _shopSeries(buckets, monthlyView) : const <({String name, Color color, double total, List<double> values})>[];
    final useMulti = series.isNotEmpty;
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 16, 12, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(left: 4),
              child: Text('${_isBuy ? '进货' : '出货'} ¥${fmtMoney(values.fold<double>(0, (a, b) => a + b))}',
                  style: TextStyle(fontWeight: FontWeight.w700, fontSize: 15, color: _main)),
            ),
            const SizedBox(height: 8),
            SizedBox(
              height: 140,
              width: double.infinity,
              child: useMulti
                  ? CustomPaint(
                      painter: _MultiLinePainter(
                        [for (final s in series) s.values],
                        [for (final s in series) s.color],
                      ))
                  : CustomPaint(painter: _LineChartPainter(values, _primary)),
            ),
            if (useMulti) ...[
              const SizedBox(height: 8),
              _chartLegend(series),
            ],
            const SizedBox(height: 4),
            // 底部日期标签：每天一个且与折线点对齐（用户"日期和点对不上"反馈——Wrap 换行
            // 会错位；改为等距一行，每格 FittedBox 缩放保持点在正下方）
            Row(
              children: [
                for (final l in labels)
                  Expanded(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        // 按天视图抽稀：每 5 天显示日期（1/6/11/16/21/26/31…），其余格留空保持点位对齐；
                        // 按月视图（今年/全部）每点都显示月份
                        monthlyView || _labelVisible(l) ? _shortLabel(l) : '',
                        style: TextStyle(fontSize: 9, color: _sub),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 多店折线配色（深浅主题下均可辨识，固定色板与主题主色区分开）
  static const List<Color> _seriesColors = [
    Color(0xFF409EFF), Color(0xFFF59E0B), Color(0xFF10B981),
    Color(0xFF8B5CF6), Color(0xFFEF4444), Color(0xFFEC4899), Color(0xFF64748B),
  ];

  /// 全部店铺+出货：把 shop_days 按店聚合到折线桶（按天/按月），区间总额降序，
  /// 最多 6 家 + 其余合计为「其他」灰线（多店可读性优先）
  List<({String name, Color color, double total, List<double> values})> _shopSeries(
      List<Map<String, dynamic>> buckets, bool monthlyView) {
    final byShop = <String, Map<String, double>>{};
    final nameOf = <String, String>{};
    for (final s in _shopDays) {
      final cid = '${s['client_id'] ?? ''}';
      if (cid.isEmpty) continue;
      final day = '${s['day'] ?? ''}';
      final k = monthlyView ? (day.length >= 7 ? day.substring(0, 7) : '') : day;
      if (k.isEmpty) continue;
      nameOf[cid] = '${s['client_name'] ?? ''}';
      (byShop[cid] ??= {})[k] = ((byShop[cid]?[k]) ?? 0) + _num(s['sales_total']);
    }
    final list = <({String name, double total, List<double> values})>[];
    for (final e in byShop.entries) {
      final vs = [for (final b in buckets) e.value['${b['k']}'] ?? 0.0];
      list.add((
        name: nameOf[e.key] == '' ? e.key : nameOf[e.key]!,
        total: vs.fold<double>(0, (a, b) => a + b),
        values: vs,
      ));
    }
    list.sort((a, b) => b.total.compareTo(a.total));
    final shown = list.take(6).toList();
    final out = <({String name, Color color, double total, List<double> values})>[
      for (var i = 0; i < shown.length; i++)
        (name: shown[i].name, color: _seriesColors[i], total: shown[i].total, values: shown[i].values),
    ];
    if (list.length > 6) {
      final rest = <double>[];
      for (var i = 0; i < buckets.length; i++) {
        rest.add(list.skip(6).fold<double>(0, (a, s) => a + s.values[i]));
      }
      out.add((
        name: '其他',
        color: _seriesColors[6],
        total: rest.fold<double>(0, (a, b) => a + b),
        values: rest,
      ));
    }
    return out;
  }

  /// 多店图例：色点 + 店名 + 区间合计（与折线配色一一对应）
  Widget _chartLegend(List<({String name, Color color, double total, List<double> values})> series) {
    return Wrap(
      spacing: 12,
      runSpacing: 4,
      children: [
        for (final s in series)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(width: 8, height: 8, decoration: BoxDecoration(color: s.color, shape: BoxShape.circle)),
              const SizedBox(width: 4),
              Text('${s.name} ¥${fmtMoney(s.total)}', style: TextStyle(fontSize: 10, color: _sub)),
            ],
          ),
      ],
    );
  }

  /// 按天标签抽稀：日 %5==1（1/6/11/16/21/26/31）才显示，其余格留空保持折线点位对齐
  bool _labelVisible(String s) {
    if (s.length < 10) return true;
    final d = int.tryParse(s.substring(8, 10)) ?? 0;
    return d % 5 == 1;
  }

  String _shortLabel(String s) {
    if (s.length >= 10) {
      final m = int.tryParse(s.substring(5, 7)) ?? 0;
      final d = int.tryParse(s.substring(8, 10)) ?? 0;
      return '$m/$d';
    }
    if (s.length >= 7) {
      final m = int.tryParse(s.substring(5, 7)) ?? 0;
      return '$m月';
    }
    return s;
  }
}

class _LineChartPainter extends CustomPainter {
  final List<double> values;
  final Color color;
  _LineChartPainter(this.values, this.color);

  @override
  void paint(Canvas canvas, Size size) {
    if (values.isEmpty) return;
    final maxV = values.reduce((a, b) => a > b ? a : b);
    final range = maxV <= 0 ? 1.0 : maxV;
    final n = values.length;
    final dx = n <= 1 ? size.width : size.width / (n - 1);
    double yAt(int i) => size.height - 4 - (values[i] / range) * (size.height - 10);

    final path = Path();
    for (int i = 0; i < n; i++) {
      final x = i * dx;
      final y = yAt(i);
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    // 面积填充
    final fill = Path.from(path)
      ..lineTo((n - 1) * dx, size.height)
      ..lineTo(0, size.height)
      ..close();
    canvas.drawPath(fill, Paint()..color = color.withOpacity(0.12)..style = PaintingStyle.fill);
    canvas.drawPath(path,
        Paint()..color = color..strokeWidth = 2.5..style = PaintingStyle.stroke..strokeJoin = StrokeJoin.round);
    // 数据点
    for (int i = 0; i < n; i++) {
      final c = Offset(i * dx, yAt(i));
      canvas.drawCircle(c, 3.2, Paint()..color = Colors.white);
      canvas.drawCircle(c, 3.2, Paint()..color = color..style = PaintingStyle.stroke..strokeWidth = 1.6);
    }
  }

  @override
  bool shouldRepaint(covariant _LineChartPainter oldDelegate) =>
      oldDelegate.values.length != values.length ||
      (values.isNotEmpty && oldDelegate.values.first != values.first) ||
      (values.isNotEmpty && oldDelegate.values.last != values.last);
}

/// 多店折线：多条不同色线 + 数据点，统一按全局最大值缩放（店铺间可比）
class _MultiLinePainter extends CustomPainter {
  final List<List<double>> series;
  final List<Color> colors;
  _MultiLinePainter(this.series, this.colors);

  @override
  void paint(Canvas canvas, Size size) {
    if (series.isEmpty || series.first.isEmpty) return;
    var maxV = 0.0;
    for (final s in series) {
      for (final v in s) {
        if (v > maxV) maxV = v;
      }
    }
    final range = maxV <= 0 ? 1.0 : maxV;
    final n = series.first.length;
    final dx = n <= 1 ? size.width : size.width / (n - 1);
    double yAt(double v) => size.height - 4 - (v / range) * (size.height - 10);
    for (var si = 0; si < series.length; si++) {
      final color = colors[si % colors.length];
      final path = Path();
      for (var i = 0; i < n; i++) {
        final x = i * dx;
        final y = yAt(series[si][i]);
        if (i == 0) {
          path.moveTo(x, y);
        } else {
          path.lineTo(x, y);
        }
      }
      canvas.drawPath(path,
          Paint()..color = color..strokeWidth = 2.2..style = PaintingStyle.stroke..strokeJoin = StrokeJoin.round);
      for (var i = 0; i < n; i++) {
        final c = Offset(i * dx, yAt(series[si][i]));
        canvas.drawCircle(c, 2.6, Paint()..color = Colors.white);
        canvas.drawCircle(c, 2.6, Paint()..color = color..style = PaintingStyle.stroke..strokeWidth = 1.4);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _MultiLinePainter oldDelegate) =>
      oldDelegate.series.length != series.length ||
      (series.isNotEmpty && oldDelegate.series.first.length != series.first.length);
}
