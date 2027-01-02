import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import '../api.dart';
import '../local_accounts.dart';
import '../local_db.dart';
import '../log.dart';
import '../sync_service.dart';
import '../theme.dart';
import '../utils/money.dart';
import '../utils/download.dart';
import '../widgets/date_field.dart';
import '../widgets/center_sheet.dart';
import '../widgets/number_pad_field.dart';
import 'router.dart';
import 'attachment_viewer.dart';
import 'sale_page.dart';
import 'payments_page.dart';
import 'sale_line_edit.dart';

/// 交易（店铺）：出货 / 收款流水，按店铺+时间范围，支持编辑删除与附件（按日期分组列表）
class LedgerPage extends StatefulWidget {
  const LedgerPage({super.key});
  @override
  State<LedgerPage> createState() => _LedgerPageState();
}

class _LedgerPageState extends State<LedgerPage> {
  List<Map<String, dynamic>> _sales = [];
  List<Map<String, dynamic>> _payments = [];
  List<Map<String, dynamic>> _clients = [];
  /// 搜索关键词（按 商品名/店铺名/备注 过滤出货+收款；本地行级过滤零网络）
  String _query = '';
  final TextEditingController _searchCtrl = TextEditingController();
  /// 分类 id → 名称（本地镜像 clients 无 category_name，按 category_id 反查 categories store 归组）
  Map<String, String> _clientCatName = {};
  String? _clientId; // 店铺维度：必选，默认第一个；无店铺时自动建「默认店铺」
  bool _isStaff = false; // 店员账号：仅当天出货视角
  bool _loading = true;
  bool _offline = false; // 本次加载走了本地缓存（无网络）
  /// 店铺选择弹层本地汇总（原生：笔数/欠款本地计算；Web 直接显示服务端字段）
  Map<String, ({int count, double debt})> _clientStat = {};
  /// 服务端权威欠款（id → debt）：店选弹层打开时拉 /clients 填充，与月度结余卡/统计口径一致
  Map<String, double> _serverDebt = {};
  /// 出货单 id → 附件数（整单级，无明细备注行用）
  Map<String, int> _saleAttachCount = {};
  /// 出货明细行 id → 附件数（行级，每行商品独立凭证）
  Map<String, int> _saleLineAttachCount = {};
  /// 收款单 id → 附件数
  Map<String, int> _payAttachCount = {};
  /// 商品 id → 分类名（出货明细行第二行显示分类，替代无实际数据的交易时间）
  Map<String, String> _itemCategory = {};
  /// 月度结余（四列式卡片；进货为全局支出、进货页可见，本卡不再展示）
  double _mIncome = 0; // 收入 = 收款（实收，未收为 0）
  double _mSold = 0; // 售出 = 出货（当前店铺）
  double _mGross = 0; // 毛利 = 售出 − 成本（当前店铺）
  double _mDebt = 0; // 未回款 = 当前累计欠款（全部出货 − 全部收款，与店铺卡/欠款看板/统计页同口径，不随区间变化）
  String _mUnit = 'fen'; // 未回款显示精度：当前店铺抹零精度（yuan/jiao/fen）；全部店铺=fen
  double _mBalance = 0; // 结余 = 毛利（售出 − 成本，不含进货）
  bool _mLoaded = false; // 月度结余是否已加载（未加载显示占位符，不闪 0）
  // 统计卡日期区间（默认本月整月；点击卡片左上方可选 起-止 日期区间：几月几日到几月几日）
  DateTime _statStart = DateTime(DateTime.now().year, DateTime.now().month, 1);
  DateTime _statEnd = DateTime(DateTime.now().year, DateTime.now().month + 1, 0);
  bool _statCustom = false; // true=用户手选区间（列表滚动不再覆盖所选区间）
  /// 日期头 GlobalKey：月份选择器跳转定位 + 滚动联动（取视口内最顶部日期头）
  final Map<String, GlobalKey> _dateHeaderKeys = {};
  /// 列表日期分组（降序）：ListView 懒挂载，远处日期头没有 context，
  /// 月份跳转需按"组索引→滚动偏移"估算后再精确对齐
  List<String> _groupDates = const [];
  /// 月份跳转进行中：期间跳过滚动联动，避免跳转途经的中间月份反复改选中年月/重算统计
  bool _monthJumping = false;
  int _monthJumpToken = 0;
  ScrollController? _flowCtrl;

  @override
  void initState() {
    super.initState();
    // 月份只由顶部月度卡选择器控制（pickMonth），滚动不再联动切月（对齐 0.17.317 用户否决"整体移动"）
    _flowCtrl = ScrollController();
    // 店员账号：仅当天出货视角（后端强制当天）
    Api.instance.getRole().then((r) {
      if (mounted) setState(() => _isStaff = r == 'staff');
    });
    // 同步完成后本地库变了 → 重新从本地读（本地优先，网络静默）
    SyncService.version.addListener(_onSync);
    _load();
    // 月度结余：页面加载即网络拉取（Web 直连；App 顺带一次静默刷新，失败保留占位不阻塞）
    _loadMonthly();
  }

  @override
  void dispose() {
    _syncDebounce?.cancel();
    _flowCtrl?.dispose();
    _searchCtrl.dispose();
    SyncService.version.removeListener(_onSync);
    super.dispose();
  }

  /// 同步通知防抖：WS 推送/多端操作可能连续触发 version 通知，
  /// 合并 500ms 内的多次通知为一次 _load（Web 端每次刷新要拉 6+ 个接口，不防抖会"一直刷新"）
  Timer? _syncDebounce;

  void _onSync() {
    if (!mounted) return;
    _syncDebounce?.cancel();
    _syncDebounce = Timer(const Duration(milliseconds: 500), () {
      if (!mounted) return;
      _load();
      _loadMonthly(); // 同步完成刷新顶部统计卡（用户"扫描添加交易后统计栏没刷新"根因：此前只 _load 列表）
      // 同步完成后后台刷新一次云端附件数（其他设备/Web 上传的附件），
      // 不在页面加载时访问网络（本地优先：离线进交易页零网络请求）
      if (!kIsWeb) _loadAttachCounts(withCloud: true);
    });
  }

  /// 加载统计卡的区间结余：
  /// 售出=区间内出货、收款=区间内收款、毛利=区间内售出−成本、结余=毛利（不含进货——进货为全局支出）；
  /// 未回款=**当前累计欠款**（全部历史出货按各店抹零配置 − 全部收款逐笔舍入，与店铺卡片/欠款看板/
  /// 统计页按店卡片同口径）。此前按"截止 end"算历史欠款：第二个月收款结清后，滑到第一个月仍显示
  /// 欠 100（已收掉的旧欠款）→ 现在任何月份/区间都显示当前真实欠款。
  /// 区间默认本月整月，可通过日期区间选择器改为任意 起-止 日期（几月几日到几月几日）。
  /// 店员无统计权限跳过；离线保留上次值。原生本地聚合秒开；Web 直连服务器同口径接口。
  Future<void> _loadMonthly() async {
    if (_isStaff) return;
    final start = _fmtDate(_statStart);
    final end = _fmtDate(_statEnd);
    final selId = _clientId == null || _clientId!.isEmpty ? null : _clientId;
    try {
      double sold = 0, paid = 0, gross = 0, debt = 0;
      if (kIsWeb) {
        final cq = selId != null ? '&client_id=$selId' : '';
        final results = await Future.wait([
          Api.instance.get('/stats/summary?start=$start&end=$end$cq').timeout(const Duration(seconds: 8)),
          Api.instance.get('/clients').timeout(const Duration(seconds: 8)),
        ]);
        final d = results[0];
        sold = (d['sales_total'] as num?)?.toDouble() ?? 0;
        paid = (d['paid_total'] as num?)?.toDouble() ?? 0;
        gross = (d['gross_profit'] as num?)?.toDouble() ?? 0;
        // 未回款=当前累计欠款：/stats/summary 的 debt 是"截止 end"的历史欠款，改取 /clients 的当前欠款
        final list = ((results[1]['clients'] as List?) ?? []).cast<Map<String, dynamic>>();
        debt = selId != null
            ? (list
                    .where((c) => '${c['id']}' == selId)
                    .map((c) => (c['debt'] as num?)?.toDouble() ?? 0)
                    .firstOrNull ??
                0)
            : list.fold<double>(0, (s, c) => s + ((c['debt'] as num?)?.toDouble() ?? 0));
      } else {
        // 本地聚合前先与服务器核对舍入配置（服务器改过 digits 时本地旧缓存会算错：
        // 三间 10 月=逐笔 1 位累加 290.9 vs 2 位 291.0 实证）；失败静默保留本地值（离线兜底）
        await Money.refresh();
        // 本地聚合（去单据化行级主记录）：出货额/毛利/收款按区间+店铺；未回款=当前累计欠款
        final rows = await LocalDb.getAll('sale_items');
        final pays = await LocalDb.getAll('payments');
        String dayOf(Object? v) {
          final h = '${v ?? ''}';
          return h.length >= 10 ? h.substring(0, 10) : h;
        }
        final inRange = (String h) => h.isNotEmpty && h.compareTo(start) >= 0 && h.compareTo(end) <= 0;
        final isSel = (String cid) => selId == null || cid == '$selId';
        for (final r in rows) {
          final h = dayOf(r['happened_at']);
          if (!isSel('${r['client_id'] ?? ''}') || !inRange(h)) continue;
          // 每笔先舍入再累加（与单笔显示一致）
          sold += Money.round((r['amount'] as num?)?.toDouble() ?? 0);
          final qty = (r['quantity'] as num?)?.toDouble() ?? 0;
          gross += Money.round((((r['sale_price'] as num?)?.toDouble() ?? 0) -
                  ((r['cost_price'] as num?)?.toDouble() ?? 0)) *
              qty);
        }
        for (final p in pays) {
          if (!isSel('${p['client_id'] ?? ''}')) continue;
          final h = dayOf(p['happened_at']);
          if (!inRange(h)) continue;
          paid += Money.round(((p['amount'] as num?)?.toDouble() ?? 0) + ((p['waived'] as num?)?.toDouble() ?? 0));
        }
        // 未回款 = 当前累计欠款（全部历史出货按各店抹零配置分组 − 全部收款逐笔舍入；不按区间/end 截断）
        final debtRows = rows.where((r) => isSel('${r['client_id'] ?? ''}')).toList();
        final paidDebt = pays
            .where((p) => isSel('${p['client_id'] ?? ''}'))
            .fold(0.0, (s, p) => s + Money.round(((p['amount'] as num?)?.toDouble() ?? 0) + ((p['waived'] as num?)?.toDouble() ?? 0)));
        if (selId != null) {
          // 单店视图：按该店自身抹零配置
          final me = await LocalDb.getOne('clients', selId);
          final cfg = normalizeRoundConfig(me?['round_stage'], me?['round_unit'], me?['round_carry']);
          // 未回款显示精度：不舍零店跟随全局舍入位数（默认到分，round_unit 只是抹零档位）；
          // 抹零店才按 round_unit（元/角/分）——此前直接用 cfg.unit，默认 none+yuan 的店显示成整数
          _mUnit = displayUnitOf(cfg.stage, cfg.unit);
          debt = salesSideRoundedLocal(debtRows, cfg.stage, cfg.unit, cfg.carry) - paidDebt;
        } else {
          // 全部店铺视图：各店按自身配置分别算出货侧再累加（None 店=逐笔舍入，行为不变）
          _mUnit = 'fen'; // 多店混精度无法统一，欠款显示到分
          final cfgById = <String, ({String stage, String unit, double? carry})>{
            for (final c in await LocalDb.getAllByName('clients'))
              '${c['id']}': normalizeRoundConfig(c['round_stage'], c['round_unit'], c['round_carry']),
          };
          debt = salesSideRoundedByClient(debtRows, cfgById).values.fold(0.0, (a, b) => a + b) - paidDebt;
        }
      }
      if (!mounted) return;
      setState(() {
        // 本地/网络值统一按当前舍入口径（与服务器统计一致；历史存储不变，展示实时换算）
        _mSold = Money.round(sold);
        _mIncome = Money.round(paid);
        _mGross = Money.round(gross);
        _mDebt = Money.round(debt);
        _mBalance = Money.round(gross); // 结余 = 毛利（售出 − 成本）
        _mLoaded = true;
      });
    } catch (_) {
      // 离线/接口失败：保留上次数据（未加载过则保持占位）
      if (mounted && !_mLoaded) setState(() => _mLoaded = true);
    }
  }

  /// 日期区间选择弹层：统计卡支持选「几月几日 到 几月几日」（默认本月整月）。
  /// 快捷按钮：本月 / 上月（恢复"列表滚动联动月份"）；手选起止日期=自定义区间
  ///（自定义区间下滚动列表不再覆盖所选区间，点卡片可重选或切回本月/上月）。
  Future<void> _pickStatRange() async {
    final startCtrl = TextEditingController(text: _fmtDate(_statStart));
    final endCtrl = TextEditingController(text: _fmtDate(_statEnd));
    final res = await showDialog<({DateTime start, DateTime end, bool custom})>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('选择统计日期区间'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(spacing: 8, runSpacing: 4, children: [
                OutlinedButton(
                  onPressed: () {
                    final now = DateTime.now();
                    Navigator.pop(ctx, (
                      start: DateTime(now.year, now.month, 1),
                      end: DateTime(now.year, now.month + 1, 0),
                      custom: false,
                    ));
                  },
                  child: const Text('本月'),
                ),
                OutlinedButton(
                  onPressed: () {
                    final now = DateTime.now();
                    final d = DateTime(now.year, now.month - 1, 1);
                    Navigator.pop(ctx, (
                      start: d,
                      end: DateTime(d.year, d.month + 1, 0),
                      custom: false,
                    ));
                  },
                  child: const Text('上月'),
                ),
              ]),
              const SizedBox(height: 10),
              DateField(controller: startCtrl, label: '开始日期'),
              const SizedBox(height: 8),
              DateField(controller: endCtrl, label: '结束日期'),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
            onPressed: () {
              final a = DateTime.tryParse(startCtrl.text.trim());
              final b = DateTime.tryParse(endCtrl.text.trim());
              if (a == null || b == null) {
                toast(ctx, '日期格式：YYYY-MM-DD');
                return;
              }
              Navigator.pop(ctx, (
                start: a.isAfter(b) ? b : a,
                end: a.isAfter(b) ? a : b,
                custom: true,
              ));
            },
            child: const Text('确定'),
          ),
        ],
      ),
    );
    if (res == null || !mounted) return;
    setState(() {
      _statStart = res.start;
      _statEnd = res.end;
      _statCustom = res.custom;
    });
    _loadMonthly();
    // 列表滚到区间内第一条记录（无记录则不动）
    final s = _fmtDate(res.start);
    final e = _fmtDate(res.end);
    final hit = _groupDates.where((d) => d.compareTo(s) >= 0 && d.compareTo(e) <= 0).firstOrNull;
    if (hit != null) _jumpToDatePrefix(hit);
  }

  /// 选中日期（或月份前缀）后让列表滚到该日期第一条。
  /// ListView 懒挂载 → 远处日期头没有 context，`ensureVisible` 直接找不到；
  /// 因此先按"日期组索引比例"估算滚动位置，再根据已挂载的最近日期头修正（最多 4 轮），
  /// 最后 ensureVisible 精确对齐。此前直接 ensureVisible，选远月份时列表纹丝不动（用户反馈）。
  void _jumpToDatePrefix(String prefix) {
    final token = ++_monthJumpToken;
    _monthJumping = true;
    WidgetsBinding.instance.addPostFrameCallback((_) => _jumpStep(prefix, token, 0));
  }

  void _jumpStep(String prefix, int token, int round) {
    if (!mounted || token != _monthJumpToken) return;
    final ctrl = _flowCtrl;
    if (ctrl == null || !ctrl.hasClients) {
      _monthJumping = false;
      return;
    }
    // 目标月已挂载：精确滚动到该月第一条（动画结束后恢复滚动联动）
    final target = _dateHeaderKeys.entries
        .where((e) => e.key.startsWith(prefix) && e.value.currentContext != null)
        .map((e) => e.value.currentContext!)
        .firstOrNull;
    if (target != null) {
      _monthJumping = true;
      Scrollable.ensureVisible(target, duration: const Duration(milliseconds: 300), alignment: 0.0)
          .whenComplete(() {
        if (token == _monthJumpToken) _monthJumping = false;
      });
      return;
    }
    final dates = _groupDates;
    final targetIdx = dates.indexWhere((d) => d.startsWith(prefix));
    if (targetIdx < 0) {
      _monthJumping = false; // 该月没有记录
      return;
    }
    if (round >= 5) {
      _monthJumping = false;
      return;
    }
    final pos = ctrl.position;
    final max = pos.maxScrollExtent;
    if (!max.isFinite || max <= 0) {
      // 布局尚未完成/内容不滚动：再等一帧重试
      if (round < 5) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _jumpStep(prefix, token, round + 1));
      } else {
        _monthJumping = false;
      }
      return;
    }
    // 找一个已挂载、离目标最近日期头，用它的真实滚动偏移校正估算
    int? nearIdx;
    double? nearOffset;
    for (final e in _dateHeaderKeys.entries) {
      final ctx = e.value.currentContext;
      if (ctx == null) continue;
      final idx = dates.indexOf(e.key);
      if (idx < 0) continue;
      final ro = ctx.findRenderObject();
      if (ro == null) continue;
      final viewport = RenderAbstractViewport.of(ro);
      final offset = viewport.getOffsetToReveal(ro, 0.0).offset;
      if (nearIdx == null || (idx - targetIdx).abs() < (nearIdx - targetIdx).abs()) {
        nearIdx = idx;
        nearOffset = offset;
      }
    }
    // 平均每组高度（组高不一，靠下一轮用新挂载的日期头继续收敛）
    final avg = max / dates.length;
    final estimate = nearIdx == null
        ? max * targetIdx / dates.length
        : nearOffset! + (targetIdx - nearIdx) * avg;
    pos.jumpTo(estimate.clamp(pos.minScrollExtent, max).toDouble());
    WidgetsBinding.instance.addPostFrameCallback((_) => _jumpStep(prefix, token, round + 1));
  }

  /// 交易列表与顶部统计联动：滚动时按视口内最顶部日期头切统计月份（对齐 0.17.316 联动，
  /// 0.17.317 因"整体移动滑动变月"移除；用户现明确要求恢复联动）
  bool _syncMonthWithScroll(ScrollNotification n) {
    if (n is ScrollStartNotification || n is ScrollUpdateNotification || n is ScrollEndNotification) {
      _syncMonthFromViewport();
    }
    return false;
  }

  void _syncMonthFromViewport() {
    if (_monthJumping) return; // 月份跳转途经的中间日期头不参与联动
    if (_statCustom) return; // 用户手选了日期区间：滚动列表不覆盖所选区间（点卡片可重选/切回本月）
    double? bestTop;
    String? bestDate;
    for (final e in _dateHeaderKeys.entries) {
      final ctx = e.value.currentContext;
      if (ctx == null) continue;
      final box = ctx.findRenderObject();
      if (box is! RenderBox) continue;
      final top = box.localToGlobal(Offset.zero).dy;
      if (top > -40 && top < 120 && (bestTop == null || top < bestTop)) {
        bestTop = top;
        bestDate = e.key;
      }
    }
    if (bestDate == null || bestDate.length < 7) return;
    final y = int.tryParse(bestDate.substring(0, 4));
    final m = int.tryParse(bestDate.substring(5, 7));
    if (y == null || m == null) return;
    if (y != _statStart.year || m != _statStart.month || _statEnd.day != DateTime(y, m + 1, 0).day) {
      _statStart = DateTime(y, m, 1);
      _statEnd = DateTime(y, m + 1, 0);
      _loadMonthly();
    }
  }

  static String _fmtDate(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  /// 时间范围 → (起始, 结束)：仅顶部统计卡用（区间结余/毛利按所选起止日期）；
  /// 列表始终显示全部数据（对齐参考实现在同一页看所有交易，用户"切换了月份其他月份都不见了"反馈）
  (String, String)? _rangeDates() => (_fmtDate(_statStart), _fmtDate(_statEnd));

  String _dateQuery() => ''; // （进货独立 tab，本页不再使用）

  /// 出货/收款查询：店铺必选（列表显示全部时间，不按月过滤）；进货不按店铺
  String _clientQuery() {
    final params = <String>[];
    if (_clientId != null) params.add('client_id=$_clientId');
    return params.isEmpty ? '' : '?${params.join('&')}';
  }

  /// Web 端商品目录（分类映射用）：拉 /items/summary（含 category），失败返回空。
  /// 结果缓存 60s——WS 频繁通知时页面每次刷新都调 _load，商品目录不常变，反复全量拉会拖慢 Web 交易页
  static List<Map<String, dynamic>>? _webItemsCache;
  static DateTime _webItemsCacheAt = DateTime.fromMillisecondsSinceEpoch(0);
  static const _webItemsCacheTtl = Duration(seconds: 60);

  Future<List<Map<String, dynamic>>> _webItems() async {
    if (kIsWeb &&
        _webItemsCache != null &&
        DateTime.now().difference(_webItemsCacheAt) < _webItemsCacheTtl) {
      return _webItemsCache!;
    }
    try {
      final d = await Api.instance.get('/items/summary');
      _webItemsCache = ((d['items'] as List?) ?? []).cast<Map<String, dynamic>>();
      _webItemsCacheAt = DateTime.now();
      return _webItemsCache!;
    } catch (_) {
      return _webItemsCache ?? [];
    }
  }

  /// 本地优先加载（同步只由「我的」页/进应用自动同步驱动，页面刷新不再访问网络）：
  /// ① 读本地库镜像（按当前店铺+范围过滤）立即展示——有就秒开，空就显示空态；
  /// ② 同步完成后 SyncService.version 通知会再来 _load 一次（本地数据自动更新）；
  /// ③ Web 无本地库，仍直连服务器读取。
  Future<void> _load() async {
    try {
    final firstLocal = await LocalDb.getAllByName('clients');
    // 形式层切换：优先从行级 sale_items store 读取并组装（sale_items → 按 sale_id 分组 → 假整单），
    // 让渲染代码零改动地切到行记录；sales 整单 store 仅 Web/旧数据兜底。
    final rowSales = await LocalDb.getAll('sale_items');
    final allSales = rowSales.isNotEmpty
        ? _assembleFromRows(rowSales)
        : await LocalDb.getAll('sales');
    final allPays = await LocalDb.getAll('payments');
    // 商品分类映射（明细行第二行显示分类）：原生读本地库镜像，Web 拉简化目录
    final items = kIsWeb
        ? await _webItems()
        : await LocalDb.getAllByName('items');
    _itemCategory = {
      for (final it in items) '${it['id']}': '${it['category'] ?? ''}',
    };
    // 店铺分类名映射（原生本地 clients 镜像缺 category_name，按 category_id 反查 categories）
    final cats = kIsWeb ? <Map<String, dynamic>>[] : await LocalDb.getAllByName('categories');
    _clientCatName = {
      for (final cat in cats) '${cat['id']}': '${cat['name'] ?? ''}',
    };
    // 店铺选择弹层的笔数/欠款用本地全量汇总（与后端口径一致：笔数=出货单数，欠款=Σ出货-Σ收款）
    _clientStat = _localStats(allSales, allPays, firstLocal);
    var sales = allSales;
    var payments = allPays;
    // 选中店铺校验：当前 id 已被删除/不存在 → 回退第一个存档店铺（否则按已删店铺过滤出现"交易不显示"）
    if (firstLocal.isEmpty) {
      _clientId = null; // 无店铺：显示全部（空态提示建店）
    } else if (_clientId != null && !firstLocal.any((c) => '${c['id']}' == _clientId)) {
      _clientId = '${firstLocal.first['id']}';
      await SyncService.saveSelectedClientId(_clientId!);
    } else if (_clientId == null) {
      // 恢复上次选择的店铺（而非每次默认第一个）
      final saved = await SyncService.selectedClientId();
      _clientId = saved != null && firstLocal.any((c) => '${c['id']}' == saved)
          ? saved
          : '${firstLocal.first['id']}';
      await SyncService.saveSelectedClientId(_clientId!);
      // 顶部月度统计重算：页面刚打开时 _loadMonthly 在店铺恢复前跑过一遍（_clientId 还是
      // null=全部店铺），这里把统计切到恢复出来的当前店铺（否则打开一直是"全部"数据）
      _loadMonthly();
    }
    if (_clientId != null) {
      sales = _filterByClient(sales, _clientId!);
      payments = _filterByClient(payments, _clientId!);
    }
    // 附件计数：渲染前先把本地引用表计数算好（零网络、首帧图标即有，杜绝"先无后有"闪烁——
    // 此前渲染先行、云端 counts 返回才 setState，打开页面图标必然晚到；此处传本次加载数据，
    // 冷启动首次 State 未就绪也能按本次列表统计）；渲染后仍拉云端 counts 精确校正
    // （Web 上传/其他端新增的附件本地表没同步到 → 图标不显示，App 也以云端为准）
    if (!kIsWeb) await _loadAttachCounts(sales: sales, payments: payments);
    // Web 无本地库（本地渲染恒空）：跳过"先渲染空列表"，直接网络加载并保留旧列表——
    // 否则每次 WS 通知重载都会"空白→填充"跳动；原生保持本地优先渲染
    if (!kIsWeb && mounted) {
      setState(() {
        _clients = firstLocal;
        _sales = sales;
        _payments = payments;
        _loading = false;
        // Web 无本地库（firstLocal 恒空）：不能据此判离线，否则刷新时误闪「离线数据」横幅；
        // 离线与否交给 _loadNetwork 的网络成败决定（true 离线时才显示提示）
        _offline = kIsWeb ? false : firstLocal.isEmpty;
      });
    }
    if (kIsWeb) await _loadNetwork(firstLocal);
    _loadAttachCounts(withCloud: true);
    } catch (e) {
      // 任何加载异常：复位 loading 不再转圈（保留上次数据或空态）
      debugPrint('账本加载异常: ${e.toString().split('\n').first}');
    } finally {
      if (mounted && _loading) setState(() => _loading = false);
    }
  }

  /// 行记录 → 假整单数组（同 sale_id 归并；行自带头部字段 client_id/client_name/happened_at/note）
  static List<Map<String, dynamic>> _assembleFromRows(List<Map<String, dynamic>> rows) {
    final byOrder = <String, List<Map<String, dynamic>>>{};
    final meta = <String, Map<String, dynamic>>{};
    for (final r in rows) {
      final oid = '${r['sale_id'] ?? ''}';
      if (oid.isEmpty) continue;
      (byOrder[oid] ??= []).add(r);
      // 整单日期 = 行最大日期（改行/单日期后按最新日期归组与过滤，与服务器聚合一致）
      final prev = meta[oid];
      final h = '${r['happened_at'] ?? ''}';
      final ph = '${prev?['happened_at'] ?? ''}';
      final note = '${r['note'] ?? ''}';
      final pn = '${prev?['note'] ?? ''}';
      // 店铺/店名：空串也回退上一行（与小程序 || 语义一致，避免脏行归组/统计两端不一致）
      final cid = '${r['client_id'] ?? ''}';
      final cname = '${r['client_name'] ?? ''}';
      final pcid = '${prev?['client_id'] ?? ''}';
      final pcname = '${prev?['client_name'] ?? ''}';
      meta[oid] = {
        'id': oid,
        'client_id': cid.isNotEmpty ? cid : pcid,
        'client_name': cname.isNotEmpty ? cname : pcname,
        'happened_at': ph.compareTo(h) >= 0 ? ph : h,
        'note': pn.isNotEmpty ? pn : note,
      };
    }
    return byOrder.entries.map((e) {
      // 行序=提交/插入顺序（sort 字段，服务端 PATCH 按数组序写索引）；旧数据无 sort=0 回退 id 数字段
      // （si{微秒}{随机数} 随机数位数不定，字符串比较在微秒相近时乱序 → 数字段比较=创建序）
      final items = e.value..sort((a, b) {
        final sa = (a['sort'] as num?)?.toInt() ?? 0;
        final sb = (b['sort'] as num?)?.toInt() ?? 0;
        if (sa != sb) return sa.compareTo(sb);
        return _rowIdNumeric('${a['id'] ?? ''}').compareTo(_rowIdNumeric('${b['id'] ?? ''}'));
      });
      final m = meta[e.key]!;
      final total = items.fold<double>(0, (s, it) => s + ((it['amount'] as num?)?.toDouble() ?? 0));
      return {...m, 'total': total, 'items': items};
    }).toList();
  }

  /// 单据/明细行 id → 数值比较键：明细行 id 形如 si{微秒}{随机}、单据 id 形如 s{毫秒}{随机}
  /// （s 前缀无 i——旧正则 `^(?:si|pi)?(\d+)$` 匹配不到 s 前缀 → 回退字符串比较，
  /// 位数不同时字典序失真=同日同店多单批次乱序根因）；统一提取数字段中「时间戳段」
  /// （s/p=毫秒 13 位、si/pi=微秒 16 位）补前导零，字典序=时间序。随机尾位数不定（1-10 位）
  /// 不能参与比较——完整数字段补零会按位数分组（21位<22位<23位）主导字典序=补录批次乱序根因
  static Comparable _rowIdNumeric(String id) {
    final m = RegExp(r'^(s|p|si|pi|sl|pl)?(\d+)$').firstMatch(id.trim());
    if (m != null) {
      final prefix = m.group(1) ?? '';
      final digits = m.group(2)!;
      final tsLen = prefix.contains('i') ? 16 : 13;
      final core = digits.length >= tsLen ? digits.substring(0, tsLen) : digits;
      return core.padLeft(24, '0');
    }
    return id;
  }

  /// 统计当前可见出货明细行/收款单的附件数：本地副本目录优先（原生，零网络），云端批量 counts 精确覆盖。
  /// 出货按明细行（sale_item，每行商品独立凭证）；收款按单据。
  /// sales/payments 缺省用当前 State 数据；渲染前调用需传本次加载结果——
  /// 否则冷启动首次加载时 State 还是空列表，本地计数落空，图标仍会后到（闪烁）。
  Future<void> _loadAttachCounts({
    bool withCloud = false,
    List<Map<String, dynamic>>? sales,
    List<Map<String, dynamic>>? payments,
  }) async {
    final srcSales = sales ?? _sales;
    final srcPayments = payments ?? _payments;
    final saleLineIds = [
      for (final s in srcSales)
        for (final it in ((s['items'] as List?) ?? []) as List)
          '${(it as Map)['id'] ?? ''}',
    ].where((x) => x.isNotEmpty).toSet().toList();
    // 无明细（备注行）整单附件仍按单据级展示
    final saleOrderIds = srcSales.map((s) => '${s['id']}').whereType<String>().where((x) => x.isNotEmpty).toSet().toList();
    final payIds = srcPayments.map((p) => '${p['id']}').whereType<String>().where((x) => x.isNotEmpty).toSet().toList();
    final counts = <String, Map<String, int>>{
      'sale_item': {}, 'sale': {},
      'payment': {},
    };
    // ① 本地副本（原生）：按本地附件引用表计数（每实体一条引用=一个附件；同图共享一份文件，
    //    文件存公共目录 attachments/{file}，不再按实体目录逐行复制）
    if (!kIsWeb && (saleLineIds.isNotEmpty || payIds.isNotEmpty || saleOrderIds.isNotEmpty)) {
      try {
        final refs = await LocalDb.getAll('attachment_refs');
        for (final r in refs) {
          final ent = '${r['entity'] ?? ''}';
          final eid = '${r['entity_id'] ?? ''}';
          if (ent.isEmpty || eid.isEmpty) continue;
          if (ent == 'sale_item' || ent == 'sale' || ent == 'payment') {
            final ids = ent == 'sale_item' ? saleLineIds : (ent == 'sale' ? saleOrderIds : payIds);
            if (ids.contains(eid)) counts[ent]![eid] = (counts[ent]![eid] ?? 0) + 1;
          }
        }
      } catch (_) {}
    }
    // ② 云端批量 counts（一次一个实体；仅同步完成后台刷新或 Web 直连时执行，页面加载不发请求）
    // 本地删除走变更流异步（云端引用还没删），直接覆盖会把刚删的附件数"复活"回图标——
    // 合并时跳过「本地已无引用且删除变更仍在待推送队列」的实体（删除意图=权威，云端旧值不覆盖）
    final tombstoned = await SyncService.pendingAttachmentDeleteEntities();
    if (withCloud || kIsWeb) {
      Future<void> fetch(String entity, List<String> ids) async {
        if (ids.isEmpty) return;
        try {
          final d = await Api.instance
              .post('/attachments/counts', {'entity': entity, 'ids': ids})
              .timeout(const Duration(seconds: 3));
          final m = (d['counts'] as Map?) ?? {};
          for (final e in m.entries) {
            final n = (e.value as num?)?.toInt() ?? 0;
            if (n > 0) {
              final id = '${e.key}';
              if (counts[entity]![id] == null && tombstoned.contains('$entity/$id')) continue;
              counts[entity]![id] = n;
            }
          }
        } catch (_) {}
      }
      await Future.wait([
        fetch('sale_item', saleLineIds),
        fetch('sale', saleOrderIds),
        fetch('payment', payIds),
      ]);
    }
    if (!mounted) return;
    setState(() {
      _saleLineAttachCount = counts['sale_item']!;
      _saleAttachCount = counts['sale']!;
      _payAttachCount = counts['payment']!;
    });
  }

  /// Web 端直连服务器（无本地库）：拉店铺/出货/收款并刷新视图
  Future<void> _loadNetwork(List<Map<String, dynamic>> firstLocal) async {
    try {
      final cr = await Api.instance.get('/clients');
      var clients = ((cr['clients'] as List?) ?? []).cast<Map<String, dynamic>>();
      if (clients.isEmpty) clients = [await Api.instance.post('/clients', {'name': '默认店铺'})];
      if (!mounted) return;
      if (_clientId == null || !clients.any((c) => '${c['id']}' == _clientId)) {
        // 已选店铺不存在（被删）→ 恢复上次选择，否则取第一个
        final saved = await SyncService.selectedClientId();
        _clientId = saved != null && clients.any((c) => '${c['id']}' == saved)
            ? saved
            : '${clients.first['id']}';
        await SyncService.saveSelectedClientId(_clientId!);
        // Web 无本地库：店铺恢复走网络加载路径（_load 分支拿不到店铺）；
        // 顶部月度统计在店铺恢复前按"全部店铺"跑过，这里切回当前店铺重算
        _loadMonthly();
      }
      final results = await Future.wait([
        Api.instance.get('/sales${_clientQuery()}'),
        Api.instance.get('/payments${_clientQuery()}'),
      ]);
      if (!mounted) return;
      final netSales = ((results[0]['sales'] as List?) ?? []).cast<Map<String, dynamic>>();
      final netPays = ((results[1]['payments'] as List?) ?? []).cast<Map<String, dynamic>>();
      // 镜像写库（增量 upsert，不删本地未推送的单；Web 端 LocalDb 空操作）
      await Future.wait([
        LocalDb.upsertList('clients', clients),
        LocalDb.upsertList('sales', netSales),
        LocalDb.upsertList('payments', netPays),
      ]);
      if (!mounted) return;
      setState(() {
        _clients = clients;
        _sales = _filterByClient(netSales, _clientId!);
        _payments = _filterByClient(netPays, _clientId!);
        _loading = false;
        _offline = false;
      });
    } catch (_) {
      // 网络失败：Web 无本地库（无法离线展示）→ 复位 loading 显示空态/错误，不显示"离线数据"横幅；
      // 原生已有本地数据展示，静默即可；本地也无数据时标记离线态
      if (!mounted) return;
      setState(() {
        _loading = false;
        if (!kIsWeb && firstLocal.isEmpty) _offline = true;
      });
    }
  }

  /// 本地全量汇总：商品数量 = 出货明细行数（去单据化：一张单多商品 = 多行，与「我的」页本店交易口径一致）；
  /// 欠款 = Σ出货总额（按各店抹零配置分组向下取整） − Σ收款金额（每笔先舍入再累加，与后端口径一致）
  Map<String, ({int count, double debt})> _localStats(
      List<Map<String, dynamic>> sales, List<Map<String, dynamic>> pays,
      List<Map<String, dynamic>> clients) {
    final cfgById = <String, ({String stage, String unit, double? carry})>{
      for (final c in clients) '${c['id']}': normalizeRoundConfig(c['round_stage'], c['round_unit'], c['round_carry']),
    };
    final saleByClient = <String, List<Map<String, dynamic>>>{};
    final saleCnt = <String, int>{};
    for (final s in sales) {
      final id = '${s['client_id']}';
      saleByClient.putIfAbsent(id, () => []).add(s);
      saleCnt[id] = (saleCnt[id] ?? 0) + (((s['items'] as List?) ?? []).length);
    }
    final saleSum = <String, double>{};
    for (final e in saleByClient.entries) {
      final cfg = cfgById[e.key] ?? (stage: 'none', unit: 'yuan', carry: null);
      // 整单视图：每张单的 total 即出货合计（单内行金额），按店配置分组（txn=单合计/day=日合计/total=一次）向下取整
      saleSum[e.key] = salesSideRoundedLocal(
        e.value.map((o) => <String, dynamic>{
          'sale_id': o['id'],
          'happened_at': o['happened_at'],
          'amount': o['total'],
        }).toList(),
        cfg.stage, cfg.unit, cfg.carry,
      );
    }
    final paySum = <String, double>{};
    for (final p in pays) {
      final id = '${p['client_id']}';
      // 每笔先舍入再累加（与单笔显示一致）
      paySum[id] = (paySum[id] ?? 0) + Money.round((p['amount'] as num?)?.toDouble() ?? 0);
    }
    // 商品数量 = 出货明细行数（收款只是出货的一部分，不计入——与「我的」页本店交易口径一致）；
    // 欠款 = Σ出货 − Σ收款
    return {
      for (final id in {...saleSum.keys, ...paySum.keys})
        id: (count: (saleCnt[id] ?? 0),
            debt: ((saleSum[id] ?? 0) - (paySum[id] ?? 0)).toDouble()),
    };
  }

  /// 店铺选择弹层的商品数量（= 出货明细行数；与「我的」页本店交易口径一致）。
  /// 原生优先本地实时聚合（删除/修改出货后立即收敛）；服务端 sale_count（clients 镜像快照字段）
  /// 仅 Web 无本地聚合时兜底——否则删除出货后镜像行已删但快照字段旧值不变，"删了笔数还在"
  String _statCount(Map<String, dynamic> c) {
    final local = _clientStat['${c['id']}']?.count;
    if (local != null) return '$local';
    final v = (c['sale_count'] as num?)?.toInt();
    if (v != null) return '$v';
    return '${_clientStat['${c['id']}']?.count ?? 0}';
  }

  /// 店铺选择弹层的欠款（服务端权威优先：与月度结余/统计口径一致；本地镜像兜底离线）
  double _statDebt(Map<String, dynamic> c) {
    final server = _serverDebt['${c['id']}'];
    if (server != null) return server;
    final v = (c['debt'] as num?)?.toDouble();
    if (v != null) return v;
    return _clientStat['${c['id']}']?.debt ?? 0;
  }

  String _date(Object? v) {
    final s = '$v';
    return s.length >= 10 ? s.substring(0, 10) : s;
  }

  /// 本地记录按当前店铺过滤（列表始终显示全部数据可上下滑动，对齐参考实现在同一页看所有交易；
  /// 月份切换只影响顶部统计卡，不再过滤列表——用户"切换了月份其他月份都不见了"反馈）
  List<Map<String, dynamic>> _filterByClient(List<Map<String, dynamic>> rows, String clientId) {
    return rows.where((x) => '${x['client_id']}' == clientId).toList();
  }

  /// 统计卡（三列 + 点击切换日期区间）：
  /// 售出=区间内出货（当前店铺）/ 未回款=当前累计欠款（全部历史，当前店铺）/ 结余=毛利（区间售出−成本）。
  /// 左侧日期区间支持选任意「几月几日 到 几月几日」（默认本月整月）；滚动列表联动月份仅在未手选区间时生效。
  /// 网络值优先，本地兜底按所选区间+当前店铺算售出/毛利/欠款。
  Widget _monthlyCard(TaozhuColors c) {
    // 本地快照（所选日期区间，当前店铺）：明细日期空→单据日期
    final rangeStart = _statStart;
    final rangeEnd = _statEnd;
    final monthStart = _fmtDate(rangeStart);
    final monthEnd = _fmtDate(rangeEnd);
    bool inMonth(String d) => d.isNotEmpty && d.compareTo(monthStart) >= 0 && d.compareTo(monthEnd) <= 0;
    double localSold = 0; // 售出=出货（每笔先舍入再累加，与单笔显示一致）
    for (final s in _sales) {
      if (_clientId != null && '${s['client_id']}' != _clientId) continue;
      final orderDate = _date('${s['happened_at'] ?? ''}');
      final items = ((s['items'] as List?) ?? []).cast<Map<String, dynamic>>();
      for (final it in items) {
        final d = _date('${it['happened_at'] ?? ''}');
        final use = d.isNotEmpty ? d : orderDate;
        if (!inMonth(use)) continue;
        // 每笔先舍入再累加（与单笔显示一致）
        localSold += Money.round((it['amount'] as num?)?.toDouble() ?? 0);
      }
    }
    // 本地毛利兜底：售出 − 成本（明细行 sale_price/cost_price）
    double localGross = 0;
    for (final s in _sales) {
      if (_clientId != null && '${s['client_id']}' != _clientId) continue;
      final orderDate = _date('${s['happened_at'] ?? ''}');
      final items = ((s['items'] as List?) ?? []).cast<Map<String, dynamic>>();
      for (final it in items) {
        final d = _date('${it['happened_at'] ?? ''}');
        final use = d.isNotEmpty ? d : orderDate;
        if (!inMonth(use)) continue;
        // 每笔先舍入再累加（与单笔显示一致）
        final qty = (it['quantity'] as num?)?.toDouble() ?? 0;
        localGross += Money.round((((it['sale_price'] as num?)?.toDouble() ?? 0) - ((it['cost_price'] as num?)?.toDouble() ?? 0)) * qty);
      }
    }
    // 网络值（精确，含其他设备写入）优先；未加载时本地快照兜底
    final sold = _mLoaded ? _mSold : localSold;
    final gross = _mLoaded ? _mGross : localGross;
    // 未回款=当前累计欠款（全部历史出货−收款，不随区间变化）；未加载时本地全量兜底
    double localDebt = 0;
    if (!_mLoaded) {
      double s = 0, p = 0;
      for (final sale in _sales) {
        if (_clientId != null && '${sale['client_id']}' != _clientId) continue;
        for (final it in ((sale['items'] as List?) ?? const []).cast<Map<String, dynamic>>()) {
          s += Money.round((it['amount'] as num?)?.toDouble() ?? 0);
        }
      }
      for (final pay in _payments) {
        if (_clientId != null && '${pay['client_id']}' != _clientId) continue;
        p += Money.round(((pay['amount'] as num?)?.toDouble() ?? 0) + ((pay['waived'] as num?)?.toDouble() ?? 0));
      }
      localDebt = s - p;
    }
    final debt = _mLoaded ? _mDebt : localDebt;
    final balance = _mLoaded ? _mBalance : localGross; // 结余 = 毛利（售出 − 成本，不含进货）
    // 左侧区间显示：整月用「年份 + N月」原样式；自定义区间显示 年(起-止) + M.D-M.D
    final sameMonthRange = rangeStart.year == rangeEnd.year && rangeStart.month == rangeEnd.month;
    final fullMonthRange = sameMonthRange &&
        rangeStart.day == 1 &&
        rangeEnd.day == DateTime(rangeStart.year, rangeStart.month + 1, 0).day;
    final yearLabel = rangeStart.year == rangeEnd.year
        ? '${rangeStart.year}年'
        : '${rangeStart.year}-${rangeEnd.year}年';
    final bigLabel = fullMonthRange
        ? '${rangeStart.month}月'
        : '${rangeStart.month}.${rangeStart.day}-${rangeEnd.month}.${rangeEnd.day}';

    Widget col(String label, double value, Color color, {String? unit}) {
      return Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: TextStyle(fontSize: 11, color: c.textSub)),
            const SizedBox(height: 3),
            Text(unit == null ? '¥${fmtMoney(value)}' : '¥${fmtByUnit(value, unit)}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: color)),
          ],
        ),
      );
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(14, 8, 10, 12),
      // 透明：与店铺选择合成一块，露出主题背景图案
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          // 左侧：统计日期区间（点击选择 几月几日 到 几月几日；整月显示 年份+N月）
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: _pickStatRange,
            child: Padding(
              padding: const EdgeInsets.only(right: 12),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 136),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(yearLabel,
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.textSub)),
                    const SizedBox(height: 1),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(bigLabel,
                                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: c.primary)),
                          ),
                        ),
                        const SizedBox(width: 2),
                        Icon(Icons.expand_more, size: 16, color: c.textSub),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(fullMonthRange ? '点击切换区间' : '自定义区间', style: TextStyle(fontSize: 10, color: c.textSub)),
                  ],
                ),
              ),
            ),
          ),
          Container(width: 1, height: 40, color: c.divider),
          const SizedBox(width: 10),
          // 右侧：三列统计（售出/未回款/结余——收入=收款在收款流水页有记录，顶部不再占用；
          // 结余=毛利（售出−成本，不含进货）。三列留白更多，金额大时也不挤）
          Expanded(
            child: Row(
              children: [
                col('售出', sold, c.primary),
                const SizedBox(width: 3),
                col('未回款', debt, debt > 0 ? c.warning : c.textSub, unit: _mUnit),
                const SizedBox(width: 3),
                col('结余', balance, balance >= 0 ? c.success : c.danger),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 店选弹层：全部店铺（名称 + 交易笔数 + 欠款），底部新增店铺
  Future<void> _showLedgerPicker() async {
    // 本地优先：弹层立即用本地镜像展示（零网络秒开，不等待服务器）；
    // 服务端权威欠款异步刷新（后台拉取，下次打开弹层即命中，失败静默本地兜底）
    _fetchServerDebt();
    final selected = await showCenterSheet<String>(
      context: context,
      maxHeightFactor: 0.8,
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 14),
            child: Text('选择店铺', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 16)),
          ),
          Flexible(
            child: ListView(
              shrinkWrap: true,
              children: [
                // 按店铺分类分组（食堂/档口等）：分类标题 + 组内店铺（店铺管理在「我的」页，这里只选店）
                ..._clientGroups().entries.map((g) => [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 10, 16, 2),
                        child: Text(g.key,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: Theme.of(context).extension<TaozhuColors>()!.textSub,
                            )),
                      ),
                      for (final c in g.value)
                        _storeTile(ctx, c),
                    ]).expand((x) => x),
              ],
            ),
          ),
        ],
      ),
    );
    if (selected != null && selected != (_clientId ?? '')) {
      setState(() => _clientId = selected.isEmpty ? null : selected);
      SyncService.saveSelectedClientId(_clientId ?? '');
      _load();
      // 店铺切换后：月度结余收入按新店铺重算（支出=进货全店不变）
      _loadMonthly();
    }
  }

  /// 后台拉取服务端权威欠款（弹层已打开也不阻塞；完成后更新 State，下次打开即命中）
  Future<void> _fetchServerDebt() async {
    try {
      final d = await Api.instance.get('/clients');
      final list = (d['clients'] as List?) ?? [];
      if (mounted) {
        setState(() {
          _serverDebt = {
            for (final c in list.cast<Map<String, dynamic>>())
              '${c['id']}': ((c['debt'] as num?)?.toDouble() ?? 0),
          };
        });
      }
    } catch (_) {}
  }

  /// 店铺按分类分组（食堂/档口等；未分类归入"未分类"）
  Map<String, List<Map<String, dynamic>>> _clientGroups() {
    final grouped = <String, List<Map<String, dynamic>>>{};
    for (final c in _clients) {
      final server = '${c['category_name'] ?? ''}'.trim();
      var cn = server;
      if (cn.isEmpty) {
        // 本地镜像缺 category_name：按 category_id 反查本地分类名
        cn = (_clientCatName['${c['category_id'] ?? ''}'] ?? '').trim();
      }
      (grouped[cn.isEmpty ? '未分类' : cn] ??= []).add(c);
    }
    return grouped;
  }

  Widget _storeTile(BuildContext ctx, Map<String, dynamic> c) {
    return ListTile(
      leading: CircleAvatar(
        radius: 18,
        backgroundColor: const Color(0xFF409EFF).withOpacity(0.12),
        child: const Icon(Icons.storefront, size: 18, color: Color(0xFF409EFF)),
      ),
      title: Text('${c['name']}',
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
      subtitle: _isStaff
          ? null // 店员不显示商品数量/欠款（经营数据）
          : Text(
              '商品 ${_statCount(c)} 件 · 欠 ¥${fmtByUnit(_statDebt(c), displayUnitOf(c['round_stage'], c['round_unit']))}',
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).brightness == Brightness.dark
                    ? const Color(0xFF9CA3AF)
                    : const Color(0x8A000000),
              ),
            ),
      trailing: '${c['id']}' == _clientId
          ? const Icon(Icons.check_circle, color: Color(0xFF409EFF), size: 20)
          : null,
      onTap: () => Navigator.pop(ctx, '${c['id']}'),
    );
  }

  /// 记单场景快速新增店铺（对话框，创建后自动选中）
  Future<void> _addClientQuick() async {
    final nameCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('新增店铺'),
        content: TextField(
          controller: nameCtrl,
          autofocus: true,
          decoration: const InputDecoration(labelText: '店铺名称 *'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('创建')),
        ],
      ),
    );
    if (ok != true) return;
    final name = nameCtrl.text.trim();
    if (name.isEmpty) {
      toast(context, '请输入店铺名称');
      return;
    }
    try {
      if (kIsWeb) {
        // Web 无本地库/同步队列：直连服务端
        final d = await Api.instance.post('/clients', {'name': name});
        final id = '${d['id'] ?? ''}';
        if (mounted && id.isNotEmpty) {
          _clientId = id;
          SyncService.saveSelectedClientId(id);
        }
        toast(context, '已创建店铺「$name」');
        _load();
        return;
      }
      // 原生本地优先：本地建档 + 队列推送（店铺是同步实体，离线可用）
      final id = 'c${DateTime.now().millisecondsSinceEpoch}${Random().nextInt(0x7fffffff)}';
      final payload = {
        'id': id, 'name': name, 'contact': '', 'phone': '', 'note': '',
        'start_date': '', 'end_date': '', 'month_start_day': 1,
        'category_id': '', 'deleted_at': null,
      };
      await LocalDb.upsertOne('clients', payload);
      await SyncService.enqueueChange(entityType: 'client', entitySyncId: id, payload: payload);
      if (mounted) {
        _clientId = id;
        SyncService.saveSelectedClientId(id);
      }
      toast(context, '已创建店铺「$name」，正在同步');
      _load();
    } catch (e) {
      toast(context, e.toString().replaceFirst('Exception: ', ''));
    }
  }

  Future<bool> _confirm(String title, String message) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFFF56C6C)),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    return ok == true;
  }

  void _editSale(Map<String, dynamic> s) {
    Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => SalePage(editId: '${s['id']}')))
        .then((_) => _load());
  }

  /// 点明细行 → 只编辑当前商品（数量/售价/单位/日期，弹窗即时保存）；
  /// item_id 空（无明细占位/旧数据未带行 id）不再静默跳整单——按商品名从单内定位编辑。
  Future<void> _editSaleLine(Map<String, dynamic> l) async {
    final order = l['order'] as Map<String, dynamic>;
    if ('${l['item_id'] ?? ''}'.isEmpty) {
      // 尝试按商品名在单内定位明细行 id（旧数据兜底）；定位不到才回退整单编辑
      final name = '${l['item_name'] ?? ''}';
      String? found;
      for (final it in ((order['items'] as List?) ?? []).cast<Map<String, dynamic>>()) {
        if ('${it['item_name']}' == name) {
          found = '${it['id'] ?? ''}';
          if (found.isNotEmpty) break;
        }
      }
      if (found != null && found.isNotEmpty) {
        final copy = Map<String, dynamic>.from(l)..['item_id'] = found;
        await editSaleLine(context, copy);
        _load();
        return;
      }
      _editSale(order);
      return;
    }
    await editSaleLine(context, l);
    _load();
  }

  /// 删除单条出货商品行（长按商品行触发）：Web 直连 DELETE /sales/items/:id；
  /// 原生 = 本地镜像删该行 + 行级 delete 入队（去单据化：同步实体是 sale_item 商品行，不再推整单快照）。
  /// 只有无明细（备注占位行）才回退整单删除。
  Future<void> _deleteSaleLine(Map<String, dynamic> l) async {
    final order = l['order'] as Map<String, dynamic>;
    final itemId = '${l['item_id'] ?? ''}';
    final name = '${l['item_name'] ?? ''}'.isNotEmpty ? '「${l['item_name']}」' : '该商品';
    if (itemId.isEmpty) {
      await _deleteSaleOrder(order);
      return;
    }
    final ok = await _confirm('删除商品', '确定删除 $name 这一行吗？仅删除该商品，其他商品保留；库存自动回滚。');
    if (!ok) return;
    try {
      if (kIsWeb) {
        final r = await Api.instance.delete('/sales/items/$itemId');
        // 服务端已级联：删的是最后一行时该条出货记录整体消失（无空壳单）
        if (r is Map && r['order_deleted'] == true) {
          toast(context, '已删除该商品（本条记录已无商品）');
          appLog('op', '出货 删除商品行：该条出货记录最后一行，整单一并删除');
          SyncService.version.notifyListeners();
          _load();
          _loadMonthly(); // 删除后顶部月度统计卡同步刷新
          return;
        }
      } else {
        // 原生：本地镜像 items 移除该行
        final items = ((order['items'] as List?) ?? []).cast<Map<String, dynamic>>();
        final updatedItems = items.where((it) => '${it['id']}' != itemId).toList();
        if (updatedItems.isEmpty) {
          // 删的是该条记录最后一商品 → 整条记录删除（不留空壳单，与 Web 级联语义一致）
          // 本地回收站快照先落（离线可恢复）；删除变更带 trash_id 供联网对账
          final trashId = await SyncService.archiveLocalVoid('sale', '${order['id']}');
          await SyncService.cleanupLocalAttachmentsOf('sale_item', itemId);
          await SyncService.cleanupLocalAttachmentsOf('sale', '${order['id']}');
          await _deleteSaleRowsOf('${order['id']}', items);
          await LocalDb.deleteOne('sales', '${order['id']}');
          await SyncService.enqueueChange(
              entityType: 'sale', entitySyncId: '${order['id']}', action: 'delete',
              payload: {'trash_id': trashId});
          unawaited(SyncService.pushPending()); // 立即推送：删除即时生效，服务端笔数/库存收敛
          toast(context, '已删除该商品（本条记录已无商品）');
          appLog('op', '出货 删除商品行：该条出货记录最后一行，整单一并删除');
          SyncService.version.notifyListeners();
          _load();
          _loadMonthly(); // 删除后顶部月度统计卡同步刷新
          return;
        }
        // 非末行：该行凭证附件副本一并清（attachments/sale_item/{itemId}/），再镜像移除该行
        await SyncService.cleanupLocalAttachmentsOf('sale_item', itemId);
        // 行级 store 同步删（账本按行级渲染：只改整单镜像则删除后仍显示到全量同步）
        await LocalDb.deleteOne('sale_items', itemId);
        final payload = Map<String, dynamic>.from(order)..['items'] = updatedItems;
        payload['total'] = updatedItems.fold<double>(
            0, (s, it) => s + ((it['amount'] as num?)?.toDouble() ?? 0));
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
        // 去单据化：删除走行级 sale_item delete（服务端删行 + 空则级联整条）
        await SyncService.enqueueChange(
            entityType: 'sale_item', entitySyncId: itemId, action: 'delete', payload: {
          'id': itemId, 'sale_id': '${order['id']}', 'client_id': '${order['client_id'] ?? ''}',
        });
        unawaited(SyncService.pushPending()); // 立即推送：删除即时生效，服务端笔数/库存收敛
      }
      toast(context, '已删除该商品');
      appLog('op', '出货 删除商品行：$name（${order['client_name'] ?? ''} ${_date(order['happened_at'])}）');
      SyncService.version.notifyListeners();
      _load();
      _loadMonthly(); // 删除后顶部月度统计卡同步刷新
    } catch (e) {
      toast(context, e.toString().replaceFirst('Exception: ', ''));
    }
  }

  /// 日期栏 → 直接进入出货记单页批量直编：该日全部商品行平铺（行内直接改数量/价格/备注、
  /// 可批量加附件、可改日期），保存按行走行级 diff；不再经"行列表+单点编辑"界面
  Future<void> _openBatchEdit(String date, List<Map<String, dynamic>> lines) async {
    await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => SalePage(initDate: date, dateRows: lines, clientId: _clientId)));
    _load();
    _loadMonthly();
  }

  /// 删除某条记录（无明细占位行 <-> 删除该条记录全部；有明细时走行级删除）
  Future<void> _deleteSaleOrder(Map<String, dynamic> order) async {
    final orderId = '${order['id']}';
    final name = '${order['client_name'] ?? ''}';
    final ok = await _confirm('删除记录', '确定删除 ${_date(order['happened_at'])} 对 $name 的这条记录吗？该记录下全部商品一并删除，库存自动回滚。');
    if (!ok) return;
    try {
      if (kIsWeb) {
        await Api.instance.delete('/sales/$orderId');
      } else {
        // 原生：先落本地回收站快照（离线可恢复）→ 清附件副本 → 删本地行 → 入同步队列
        final trashId = await SyncService.archiveLocalVoid('sale', orderId);
        await SyncService.cleanupLocalAttachmentsOf('sale', orderId);
        await _deleteSaleRowsOf(orderId, ((order['items'] as List?) ?? []).cast<Map<String, dynamic>>());
        await LocalDb.deleteOne('sales', orderId);
        await SyncService.enqueueChange(
            entityType: 'sale', entitySyncId: orderId, action: 'delete',
            payload: {'trash_id': trashId});
        unawaited(SyncService.pushPending()); // 立即推送：删除即时生效，服务端笔数/库存收敛
      }
      toast(context, '已删除该记录');
      appLog('op', '出货 删除记录：${order['client_name'] ?? ''} ${_date(order['happened_at'])}');
      SyncService.version.notifyListeners();
      _load();
      _loadMonthly(); // 删除后顶部月度统计卡同步刷新（此前只 _load 不重算统计=删除后统计没变）
    } catch (e) {
      toast(context, e.toString().replaceFirst('Exception: ', ''));
    }
  }

  /// 整单删除：行级 store 同步删（账本按行级渲染，只删整单镜像则删除后仍显示到全量同步）
  Future<void> _deleteSaleRowsOf(String orderId, List<Map<String, dynamic>> items) async {
    for (final it in items) {
      final rid = '${it['id'] ?? ''}';
      if (rid.isNotEmpty) await LocalDb.deleteOne('sale_items', rid);
    }
  }

  Future<void> _editPayment(Map<String, dynamic> p) async {
    final amountCtrl = TextEditingController(
        text: fmtPrice(((p['amount'] as num?)?.toDouble() ?? 0)));
    final dateCtrl = TextEditingController(text: _date(p['happened_at']));
    final noteCtrl = TextEditingController(text: '${p['note'] ?? ''}');
    var method = '${p['method'] ?? ''}';
    String? clientId = '${p['client_id']}';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('编辑收款'),
        content: StatefulBuilder(
          builder: (ctx, setDlg) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButtonFormField<String>(
                initialValue: clientId,
                decoration: const InputDecoration(labelText: '店铺'),
                items: _clients
                    .map((c) => DropdownMenuItem(value: '${c['id']}', child: Text('${c['name']}')))
                    .toList(),
                onChanged: (v) => setDlg(() => clientId = v),
              ),
              const SizedBox(height: 8),
              NumberPadField(
                controller: amountCtrl,
                label: '金额（元）',
              ),
              const SizedBox(height: 8),
              DateField(controller: dateCtrl, label: '日期（YYYY-MM-DD）', filled: false),
              const SizedBox(height: 8),
              InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () async {
                  final picked = await pickAccount(ctx, current: method);
                  if (picked != null && ctx.mounted) setDlg(() => method = picked);
                },
                child: InputDecorator(
                  decoration: const InputDecoration(labelText: '收款方式（账户）'),
                  child: Text(method.isEmpty ? '点击选择' : method,
                      style: TextStyle(color: Theme.of(ctx).brightness == Brightness.dark ? Colors.white : Colors.black)),
                ),
              ),
              const SizedBox(height: 8),
              TextField(controller: noteCtrl, decoration: const InputDecoration(labelText: '备注')),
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
    final amount = double.tryParse(amountCtrl.text.trim());
    if (clientId == null) {
      toast(context, '请选择店铺');
      return;
    }
    if (amount == null || amount <= 0) {
      toast(context, '请输入有效金额');
      return;
    }
    try {
      if (kIsWeb) {
        await Api.instance.patch('/payments/${p['id']}', {
          'client_id': clientId,
          'amount': amount,
          'happened_at': dateCtrl.text.trim(),
          'method': method,
          'note': noteCtrl.text.trim(),
        });
        toast(context, '已保存');
        _load();
        return;
      }
      // 原生本地优先：本地镜像更新 + 队列推送（保留原字段，避免丢 waived 等）
      final payload = Map<String, dynamic>.from(p)
        ..['client_id'] = clientId
        ..['amount'] = amount
        ..['happened_at'] = dateCtrl.text.trim()
        ..['method'] = method
        ..['note'] = noteCtrl.text.trim();
      await LocalDb.upsertOne('payments', payload);
      await SyncService.enqueueChange(entityType: 'payment', entitySyncId: '${p['id']}', payload: payload);
      toast(context, '已保存，正在同步');
      appLog('op', '收款 修改：${_clientNameOf(p)} ¥$amount（${dateCtrl.text.trim()}）');
      SyncService.version.notifyListeners();
      _load();
    } catch (e) {
      toast(context, e.toString().replaceFirst('Exception: ', ''));
    }
  }

  /// 收款记录所属店铺名：同步 payload 不含 client_name（本地镜像无此字段），用本地店铺镜像反查
  String _clientNameOf(Map<String, dynamic> p) {
    final direct = '${p['client_name'] ?? ''}'.trim();
    if (direct.isNotEmpty) return direct;
    final id = '${p['client_id'] ?? ''}';
    if (id.isEmpty) return '';
    return _clients.where((c) => '${c['id']}' == id).firstOrNull?['name'] as String? ?? '';
  }

  Future<void> _deletePayment(Map<String, dynamic> p) async {
    if (!await _confirm('撤销收款', '确定撤销 ${_date('${p['happened_at']}')} ${_clientNameOf(p)} 的收款（¥${fmtMoney((p['amount'] as num?)?.toDouble() ?? 0)}）吗？')) {
      return;
    }
    try {
      if (kIsWeb) {
        await Api.instance.delete('/payments/${p['id']}');
      } else {
        // 原生本地优先：先清附件副本再本地删行 + 队列推送 delete + 立即推送（删除即时生效，防复活）
        await SyncService.cleanupLocalAttachmentsOf('payment', '${p['id']}');
        await LocalDb.deleteOne('payments', '${p['id']}');
        await SyncService.enqueueChange(
            entityType: 'payment', entitySyncId: '${p['id']}', action: 'delete', payload: {});
        unawaited(SyncService.pushPending());
      }
      toast(context, '已撤销，正在同步');
      appLog('op', '收款 撤销：${_clientNameOf(p)} ¥${fmtMoney((p['amount'] as num?)?.toDouble() ?? 0)}（${_date('${p['happened_at']}')}）');
      SyncService.version.notifyListeners();
      _load();
    } catch (e) {
      toast(context, e.toString().replaceFirst('Exception: ', ''));
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).extension<TaozhuColors>()!;
    return DefaultTabController(
      length: 2,
      child: Scaffold(
    
        // 去掉空 AppBar（统计卡直接顶到安全区下，对齐小程序：不再有统计栏上方的空背景条）
        body: Stack(
          children: [
            Positioned.fill(child: themePageBackground(context)),
            SafeArea(
          bottom: false,
          child: Column(
          children: [
            if (_offline)
              Container(
                width: double.infinity,
                color: const Color(0xFFE6A23C).withOpacity(0.12),
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: const Row(
                  children: [
                    Icon(Icons.wifi_off, size: 16, color: Color(0xFFE6A23C)),
                    SizedBox(width: 8),
                    Expanded(
                      child: Text('离线数据：当前无法连接服务器，显示本地缓存，可能不是最新',
                          style: TextStyle(fontSize: 12, color: Color(0xFFB88230))),
                    ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // 店铺选择（宽度减少，与搜索同一行——用户"搜索不要单独一行太占位置"）+
                  // 搜索（无独立行，缩窄并排）
                  if (_clients.isNotEmpty)
                    Row(
                      children: [
                        Material(
                          color: Colors.transparent,
                          child: InkWell(
                            borderRadius: BorderRadius.circular(12),
                            onTap: _showLedgerPicker,
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                              // 透明：露出主题背景
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(Icons.store_outlined, size: 18, color: c.primary),
                                  const SizedBox(width: 4),
                                  ConstrainedBox(
                                    constraints: const BoxConstraints(maxWidth: 96),
                                    child: Text(
                                      _clients
                                              .where((cs) => '${cs['id']}' == _clientId)
                                              .map((cs) => '${cs['name']}')
                                              .firstOrNull ??
                                          '选择店铺',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w600,
                                        color: c.textMain,
                                      ),
                                    ),
                                  ),
                                  Icon(Icons.keyboard_arrow_down, size: 18, color: c.textSub),
                                ],
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: TextField(
                            controller: _searchCtrl,
                            style: TextStyle(color: c.textMain),
                            decoration: InputDecoration(
                              prefixIcon: const Icon(Icons.search, size: 18),
                              hintText: '搜索商品 / 店铺 / 备注',
                              hintStyle: TextStyle(color: c.textSub, fontSize: 13),
                              isDense: true,
                            ),
                            onChanged: (v) => setState(() => _query = v.trim()),
                          ),
                        ),
                      ],
                    ),
                  // 月度结余卡（三列：支出=进货/收入=出货/结余=出货−进货）：
                  // 点击进入全部月份流式页；店员无统计权限不显示
                  if (!_isStaff) ...[
                    const SizedBox(height: 8),
                    _monthlyCard(c),
                  ],
                  // 出货/收款 TabBar（对齐小程序 seg：店铺+月度结余卡 → 出货/收款 → 列表）
                  TabBar(
                    tabs: _isStaff
                        ? const [Tab(text: '出货')]
                        : const [Tab(text: '出货'), Tab(text: '收款')],
                    labelColor: c.primary,
                    unselectedLabelColor: c.textSub,
                    labelStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                    unselectedLabelStyle: const TextStyle(fontSize: 14),
                    indicator: BoxDecoration(
                      color: c.primary.withOpacity(0.12),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    indicatorSize: TabBarIndicatorSize.label,
                  ),
                  const SizedBox(height: 8),
                  // 列表跟随顶部月份选择器（选几月显示几月），无独立时间筛选
                  if (_isStaff)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text('今日送货记录', style: TextStyle(fontSize: 12, color: c.textSub)),
                    ),
                ],
              ),
            ),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : TabBarView(children: _isStaff
                      ? [
                          _buildSaleFlow('今日暂无出货记录'),
                        ]
                      : [
                          _buildSaleFlow('暂无偿付记录'),
                          _buildList('暂无收款记录', _filteredPayments, _paymentCard,
                              (p) => ((p['amount'] as num?)?.toDouble() ?? 0),
                              emptyActionLabel: '＋ 去收款',
                              onEmptyAction: () => Navigator.of(context)
                                  .push(MaterialPageRoute(builder: (_) => const PaymentsPage()))
                                  .then((_) => _load())),
                    ]),
            ),
          ],
        ),
        ),
      ],
      ),
      ),
    );
  }

  /// 收款列表按搜索关键词过滤（店铺名/备注/收款方式）
  List<Map<String, dynamic>> get _filteredPayments {
    if (_query.isEmpty) return _payments;
    final q = _query.toLowerCase();
    return _payments.where((p) {
      final hit = '${p['client_name'] ?? ''}'.toLowerCase().contains(q) ||
          '${p['note'] ?? ''}'.toLowerCase().contains(q) ||
          '${p['method'] ?? ''}'.toLowerCase().contains(q);
      return hit;
    }).toList();
  }

  Widget _buildList(
    String emptyText,
    List<Map<String, dynamic>> rows,
    Widget Function(Map<String, dynamic>) card,
    double Function(Map<String, dynamic>) amountOf, {
    String? emptyActionLabel,
    VoidCallback? onEmptyAction,
  }) {
    final c = Theme.of(context).extension<TaozhuColors>()!;
    if (rows.isEmpty) {
      return ListView(
        children: [
          Padding(
            padding: const EdgeInsets.all(48),
            child: Column(
              children: [
                const Icon(Icons.receipt_long_outlined, size: 40, color: Color(0xFFD0D5DD)),
                const SizedBox(height: 12),
                Text(emptyText, style: TextStyle(color: c.textSub)),
                if (emptyActionLabel != null) ...[
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: c.primary,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                    ),
                    onPressed: onEmptyAction,
                    icon: const Icon(Icons.add, size: 18),
                    label: Text(emptyActionLabel),
                  ),
                ],
              ],
            ),
          ),
        ],
      );
    }
    // 按日期分组（流水：日期组头 + 行）——按日期降序，最新日期在最上方
    final sortedRows = rows.toList()
      ..sort((a, b) => _date(b['happened_at']).compareTo(_date(a['happened_at'])));
    final grouped = <String, List<Map<String, dynamic>>>{};
    for (final r in sortedRows) {
      final d = _date(r['happened_at']);
      (grouped[d] ??= []).add(r);
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
      children: [
        for (final e in grouped.entries) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 14, 4, 2),
            child: Row(
              children: [
                Text(_weekday(e.key),
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: c.textMain,
                    )),
                const Spacer(),
                Text(
                  // 合计按"每笔舍入后累加"（与单笔显示一致）：digits=0/1 时原始浮点累加再舍入会与每笔金额对不上
                  '${e.value.length} 笔 · 合计 ¥${fmtMoney(e.value.fold<double>(0, (s, r) => s + Money.round(amountOf(r))))}',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: c.textSub,
                  ),
                ),
              ],
            ),
          ),
          for (final r in e.value) card(r),
        ],
      ],
    );
  }

  /// 日期 → "2026-09-09 周三"
  String _weekday(String date) {
    final d = DateTime.tryParse(date);
    if (d == null) return date;
    const wd = ['一', '二', '三', '四', '五', '六', '日'];
    return '$date 周${wd[d.weekday - 1]}';
  }

  /// 出货流水（商品明细铺开）：按明细行日期分组，每行一条商品
  /// （三行卡片：①商品名称+备注 ②商品分类+附件 ③进价·售价·数量）；点行编辑该商品，附件图标直达凭证。
  Widget _buildSaleFlow(String emptyText) {
    final c = Theme.of(context).extension<TaozhuColors>()!;
    // 展开为明细行：行日期回退单据日期；无明细的单据显示备注/占位
    final lines = <Map<String, dynamic>>[];
    for (final s in _sales) {
      final orderDate = _date(s['happened_at']);
      final orderNote = '${s['note'] ?? ''}'.trim();
      final items = (s['items'] as List? ?? []).cast<Map<String, dynamic>>();
      if (items.isEmpty) {
        lines.add({
          'date': orderDate, 'order': s, 'client_name': '${s['client_name'] ?? ''}',
          'item_name': '（无明细）',
          'quantity': '', 'unit': '', 'amount': ((s['total'] as num?)?.toDouble() ?? 0),
          'item_id': '', 'goods_id': '', 'sale_price': null, 'cost_price': null, 'qty_num': 0,
          'note': orderNote,
          'happened_at': '${s['happened_at'] ?? orderDate}',
        });
      }
      for (final it in items) {
        final id = '${it['happened_at'] ?? ''}';
        // 分类：优先用本地商品目录映射（商品分类修改后即时生效），
        // 明细行自带快照（后端 join 时旧值）仅作本地目录缺该商品时的兜底
        final dirCat = _itemCategory['${it['item_id'] ?? ''}'] ?? '';
        final catInline = '${it['item_category'] ?? it['category'] ?? ''}'.trim();
        // 备注：有明细的行只显示行级 note（对齐小程序/Web 直显行备注——用户"商品备注删除后保存
        // 删除不掉"=行备注清空后回退显示整单备注的假象）；无明细（备注占位行）单独显示整单 note
        final lineNote = '${it['note'] ?? ''}'.trim();
        lines.add({
          'date': id.length >= 10 ? id.substring(0, 10) : orderDate,
          'order': s,
          'client_name': '${s['client_name'] ?? ''}',
          'item_name': '${it['item_name'] ?? ''}',
          'category': dirCat.isNotEmpty ? dirCat : catInline,
          'quantity': '${it['quantity'] ?? ''}',
          'unit': '${it['unit'] ?? ''}',
          'amount': ((it['amount'] as num?)?.toDouble() ?? 0),
          'item_id': '${it['id'] ?? ''}',          // 明细行 id（行级编辑/删除端点用）
          'goods_id': '${it['item_id'] ?? ''}',    // 真实商品 id（改分类等商品级操作用）
          'sale_price': (it['sale_price'] as num?)?.toDouble(),
          'cost_price': (it['cost_price'] as num?)?.toDouble(),
          'qty_num': (it['quantity'] as num?)?.toDouble() ?? 0,
          'sort': (it['sort'] as num?)?.toInt() ?? 0, // 行序（识别批次/插入序；批量直编按它还原顺序）
          'note': lineNote,
          'happened_at': id.isEmpty ? '${s['happened_at'] ?? orderDate}' : id,
        });
      }
    }
    // 搜索过滤：按商品名/店铺名/备注（本地行级）
    if (_query.isNotEmpty) {
      final q = _query.toLowerCase();
      lines.removeWhere((l) {
        final hit = '${l['item_name'] ?? ''}'.toLowerCase().contains(q) ||
            '${l['client_name'] ?? ''}'.toLowerCase().contains(q) ||
            '${l['note'] ?? ''}'.toLowerCase().contains(q);
        return !hit;
      });
    }
    if (lines.isEmpty) {
      return ListView(
        children: [
          Padding(
            padding: const EdgeInsets.all(48),
            child: Column(
              children: [
                const Icon(Icons.receipt_long_outlined, size: 40, color: Color(0xFFD0D5DD)),
                const SizedBox(height: 12),
                Text(emptyText, style: TextStyle(color: c.textSub)),
                const SizedBox(height: 16),
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: c.primary,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                  onPressed: () => Navigator.of(context)
                      .push(MaterialPageRoute(builder: (_) => const SalePage()))
                      .then((_) => _load()),
                  icon: const Icon(Icons.add, size: 18),
                  label: const Text('＋ 记一笔出货'),
                ),
              ],
            ),
          ),
        ],
      );
    }
    // 按行日期分组（日期降序：最新日期在最上方；同日按批次，第一批在最上方——用户定稿）。
    // 批次序=订单创建序（订单 id 数字段）→ 批内=行 sort（扫描/录入序）→ 行 id 数字段。
    // 注意：**不要按 sort 全局交错**（每单 sort 都 0 起，全局排会 A1,B1,C1… 交错——fix-sort 后全乱根因）。
    // 不按店名排序（店名键会把同日多店批次打散）。
    lines.sort((a, b) {
      final x = '${b['date']}'.compareTo('${a['date']}');
      if (x != 0) return x;
      final oa = _rowIdNumeric('${(a['order'] as Map?)?['id'] ?? ''}');
      final ob = _rowIdNumeric('${(b['order'] as Map?)?['id'] ?? ''}');
      final zo = oa.compareTo(ob);
      if (zo != 0) return zo;
      final sa = (a['sort'] as num?)?.toInt() ?? 0;
      final sb = (b['sort'] as num?)?.toInt() ?? 0;
      if (sa != sb) return sa.compareTo(sb);
      return _rowIdNumeric('${a['item_id'] ?? ''}').compareTo(_rowIdNumeric('${b['item_id'] ?? ''}'));
    });
    final grouped = <String, List<Map<String, dynamic>>>{};
    for (final l in lines) {
      (grouped['${l['date']}'] ??= []).add(l);
    }
    // 月份选择跳转用（ListView 懒挂载，未挂载日期头没有 context）
    _groupDates = grouped.keys.toList(growable: false);
    return NotificationListener<ScrollNotification>(
      onNotification: _syncMonthWithScroll,
      child: ListView(
        controller: _flowCtrl,
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
        children: [
          for (final e in grouped.entries) ...[
            // 日期栏 = 该日全部明细的编辑入口（点行编辑对应商品；不跨日期改期）
            // GlobalKey：滚动联动月份（取视口内最顶部日期头 → 顶部月份跟随切换）
            KeyedSubtree(
              key: _dateHeaderKeys.putIfAbsent(e.key, GlobalKey.new),
              child: InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () => _openBatchEdit(e.key, e.value),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(4, 12, 4, 2),
                  child: Row(
                    children: [
                      Icon(Icons.edit_calendar_outlined, size: 15, color: c.primary),
                      const SizedBox(width: 4),
                      Text(_weekday(e.key),
                          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: c.textMain)),
                      const Spacer(),
                      Text(
                        // 合计按"每笔舍入后累加"（与单笔显示一致）：digits=0/1 时原始浮点累加再舍入会与每笔金额对不上；
                        // 单店视图按该店铺 round_unit 显示位数（用户"当天总价跟店铺管理的位数"）；全部店铺混合走全局
                        _clientId == null
                            ? '${e.value.length} 件 · 合计 ¥${fmtMoney(e.value.fold<double>(0, (s, l) => s + Money.round((l['amount'] as num?)?.toDouble() ?? 0)))}'
                            : '${e.value.length} 件 · 合计 ¥${fmtByUnit(e.value.fold<double>(0, (s, l) => s + Money.round((l['amount'] as num?)?.toDouble() ?? 0)), _clientUnit(_clientId!))}',
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.textSub),
                      ),
                      const SizedBox(width: 2),
                      Icon(Icons.chevron_right, size: 16, color: c.textSub),
                    ],
                  ),
                ),
              ),
            ),
            for (final l in e.value) _saleLineTile(c, l),
          ],
        ],
      ),
    );
  }

  /// 店铺显示精度：**只有选了抹零**（txn/day/total）才按 round_unit 显示位数；
  /// 不抹零（none/默认）= 原始显示（全局 fmtMoney，用户"不抹零不就是原始显示吗"）。
  /// 所有店铺 round_unit 默认 'yuan'——若直接按它显示会把没设抹零的店也变整元（用户"所有店铺都变了"）。
  String? _clientUnit(String clientId) {
    final c = _clients.where((x) => '${x['id']}' == clientId).firstOrNull;
    final stage = '${c?['round_stage'] ?? ''}';
    if (stage != 'txn' && stage != 'day' && stage != 'total') return null;
    final u = '${c?['round_unit'] ?? ''}';
    return (u == 'yuan' || u == 'jiao') ? u : null;
  }

  /// 交易行金额：按该行所属店铺 round_unit 显示（用户"商品的重量*售价的价格按店铺管理的位数"）
  String _fmtLineAmt(num v, Map<String, dynamic> l) {
    final cid = '${(l['order'] as Map?)?['client_id'] ?? l['client_id'] ?? ''}';
    final unit = _clientUnit(cid);
    return unit == null ? fmtMoney(v) : fmtByUnit(v, unit);
  }

  Widget _saleLineTile(TaozhuColors c, Map<String, dynamic> l) {
    final order = l['order'] as Map<String, dynamic>;
    final clientName = '${l['client_name'] ?? ''}';
    final itemName = '${l['item_name'] ?? ''}';
    final qty = '${l['quantity'] ?? ''}';
    final unit = '${l['unit'] ?? ''}';
    final showStore = _clientId == null && clientName.isNotEmpty; // 全部店铺时带店名
    final salePrice = l['sale_price'] as num?;
    final costPrice = l['cost_price'] as num?;
    final qtyNum = (l['qty_num'] as num?)?.toDouble() ?? 0;
    final note = '${l['note'] ?? ''}'.trim();
    // 分类：优先行级 item_category（服务器聚合/同步 payload 字段），本地旧镜像无该字段回退 category
    final category = '${l['item_category'] ?? l['category'] ?? ''}'.trim();
    // 行级附件：明细行独立凭证；无明细（备注占位行）回退整单附件；
    // 有明细但该行无独立附件也回退该单（识别原图只挂第一个商品行，其他行共用同一张图）
    final lineId = '${l['item_id'] ?? ''}';
    final lineAttach = lineId.isEmpty ? 0 : (_saleLineAttachCount[lineId] ?? 0);
    final attachCount = lineAttach > 0
        ? lineAttach
        : (_saleAttachCount['${order['id']}'] ?? 0);
    // 单行盈亏 = (售价 − 进价快照) × 数量；仅老板可见（店员成本被后端打码为 0 不参与计算）
    double? profit;
    if (!_isStaff && salePrice != null && costPrice != null && qtyNum > 0) {
      profit = (salePrice.toDouble() - costPrice.toDouble()) * qtyNum;
    }
    final bg = profit == null
        ? c.card
        : (profit >= 0 ? Color.lerp(c.card, c.success, 0.08) : Color.lerp(c.card, c.danger, 0.08));
    final border = profit == null
        ? c.primary.withOpacity(0.2)
        : (profit >= 0 ? c.success.withOpacity(0.4) : c.danger.withOpacity(0.4));
    // 背景折线方向：盈利=从左下角到右上角（上升），亏损=从右上角到左下角（下降）；无盈亏=平线
    final trendUp = profit == null ? null : profit >= 0;
    // 第三行：进价 · 重量 · 售价（用户"售价和重量修改一下顺序"：重量在前售价在后；老板看进价，
    // 店员无进价数据只显示重量·售价）
    // 无明细坏行（服务端 item_id 空 JOIN 失败）：不显示"售价¥0.00"，给清晰标记且可长按删除
    final isDirtyLine = itemName.trim().isEmpty;
    // 退货行（数量<0）：显示"退货 3斤"而不是"重量-3斤"，金额显示 -¥9.00
    final qtyD = double.tryParse(qty);
    final isReturn = qtyD != null && qtyD < 0;
    final qtyText = isReturn && qty.startsWith('-') ? qty.substring(1) : qty;
    final priceLine = StringBuffer();
    if (isDirtyLine) {
      priceLine.write('（无明细 · 长按删除该脏行）');
    } else {
      // 进价仅 >0 才显示（未设置进价不显示）
      if (!_isStaff && costPrice != null && costPrice > 0) priceLine.write('进价 ¥${fmtPrice(costPrice.toDouble())} · ');
      // 用户定稿：重量在前（带字面「重量」标签），× 连接售价在后
      if (qty.isNotEmpty) {
        priceLine.write('${isReturn ? '退货' : '重量'}$qtyText$unit × 售价 ¥${fmtPrice(salePrice?.toDouble() ?? 0)}');
      } else {
        priceLine.write('售价 ¥${fmtPrice(salePrice?.toDouble() ?? 0)}');
      }
    }
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      // 点行 = 只编辑当前商品（数量/售价/单位/日期）；长按 = 删除该商品行（不是整单）
      onTap: () => _editSaleLine(l),
      onLongPress: () => _deleteSaleLine(l),
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 2),
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: border),
        ),
        child: Stack(
          children: [
            // 背景装饰折线：方向随盈亏（升=左下→右上，降=右上→左下），放在背景层不占布局空间
            Positioned.fill(
              child: IgnorePointer(
                child: CustomPaint(
                  painter: _CardBgLinePainter(color: c.primary, trendUp: trendUp),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 6, 2, 6),
              child: Row(
                children: [
                  CircleAvatar(
                    radius: 14,
                    backgroundColor: c.primary.withOpacity(0.12),
                    child: Icon(Icons.storefront, size: 14, color: c.primary),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // ① 商品名称 + 备注（备注在商品名称后边）
                        Text.rich(
                          TextSpan(children: [
                            TextSpan(
                              text: showStore ? '$clientName · $itemName' : itemName,
                              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: c.textMain),
                            ),
                            if (note.isNotEmpty)
                              TextSpan(
                                text: '  $note',
                                style: TextStyle(fontSize: 11, color: c.textSub),
                              ),
                          ]),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        // ② 商品分类 + 附件（分类在前，附件常驻入口：点开查看/添加该行独立凭证）
                        Row(
                          children: [
                            Icon(Icons.label_outline, size: 12, color: c.textSub),
                            const SizedBox(width: 3),
                            Flexible(
                              child: Text(
                                category.isEmpty ? '未分类' : category,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 11, color: c.textSub),
                              ),
                            ),
                            const SizedBox(width: 8),
                            InkWell(
                              borderRadius: BorderRadius.circular(6),
                              onTap: () async {
                                // 行级有独立附件看行级；行级空回退该单（识别原图挂首个商品行，后端
                                // GET entity=sale 会叠加该单全部行级附件，此处能看到同一张图）
                                final isLine = lineAttach > 0;
                                await showAttachmentViewer(
                                  context,
                                  isLine ? 'sale_item' : 'sale',
                                  isLine ? lineId : '${order['id']}',
                                  isLine ? '出货明细行附件' : '出货单附件',
                                  // 整单凭证入口：批量挂到该单全部明细行（每行一份）
                                  lineIds: isLine
                                      ? const []
                                      : [
                                          for (final it
                                              in ((order['items'] as List?) ?? []))
                                            if (it is Map &&
                                                '${it['id'] ?? ''}'.isNotEmpty)
                                              '${it['id'] ?? ''}'
                                        ],
                                );
                                // 附件增删后立即刷新计数，避免图标残留/缺失（无需手动下拉）
                                _loadAttachCounts();
                              },
                              child: Padding(
                                padding: const EdgeInsets.all(2),
                                child: Row(mainAxisSize: MainAxisSize.min, children: [
                                  Icon(Icons.image_outlined, size: 15,
                                      color: attachCount > 0 ? c.primary : c.textSub.withOpacity(0.5)),
                                  if (attachCount > 0) ...[
                                    const SizedBox(width: 2),
                                    Text('$attachCount',
                                        style: TextStyle(fontSize: 10, color: c.primary)),
                                  ],
                                ]),
                              ),
                            ),
                          ],
                        ),
                        // ③ 进价 · 售价 · 数量单位（允许换行，进价不被截断）
                        Text(priceLine.toString(),
                            style: TextStyle(fontSize: 12, color: c.textSub)),
                      ],
                    ),
                  ),
                  Text(
                      '${isReturn ? '-¥' : '¥'}${_fmtLineAmt(((l['amount'] as num?)?.toDouble() ?? 0).abs(), l)}',
                      style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700,
                          color: isReturn ? c.warning : c.danger)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _paymentCard(Map<String, dynamic> p) {
    final method = (p['method'] as String? ?? '').trim();
    final note = (p['note'] as String? ?? '').trim();
    final waived = ((p['waived'] as num?) ?? 0) > 0;
    final meta = [
      if (method.isNotEmpty) method,
      if (waived) '平账 ¥${fmtMoney(p['waived'])}',
      if (note.isNotEmpty) note,
    ].join(' · ');
    final c = Theme.of(context).extension<TaozhuColors>()!;
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 3),
      elevation: 0,
      color: c.card,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: c.success.withOpacity(0.3)),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        // 交互与出货统一：点击=编辑、长按=删除（撤销），不再有三点菜单
        onTap: () => _editPayment(p),
        onLongPress: () => _deletePayment(p),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
          child: Row(children: [
            CircleAvatar(
              radius: 16,
              backgroundColor: c.success.withOpacity(0.12),
              child: Icon(Icons.check_circle_outline, size: 16, color: c.success),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(_clientNameOf(p),
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: c.textMain)),
                if (meta.isNotEmpty)
                  Text(meta,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: c.textSub)),
              ]),
            ),
            Text('¥${fmtMoney(p['amount'])}',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: c.success)),
            // 附件直接可见：有附件才显示图标+数量，点图标全屏查看全部凭证图片（左右滑动切换）
            if ((_payAttachCount['${p['id']}'] ?? 0) > 0)
              InkWell(
                borderRadius: BorderRadius.circular(6),
                onTap: () async {
                  await showAttachmentViewer(context, 'payment', '${p['id']}', '收款凭证');
                  _loadAttachCounts();
                },
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Icon(Icons.image_outlined, size: 20, color: c.success),
                    const SizedBox(width: 2),
                    Text('${_payAttachCount['${p['id']}'] ?? 0}',
                        style: TextStyle(fontSize: 11, color: c.success, fontWeight: FontWeight.w700)),
                  ]),
                ),
              ),
          ]),
        ),
      ),
    );
  }
}

/// 卡片背景装饰折线：方向随盈亏 —— 盈利=从左下角到右上角（上升），亏损=从右上角到左下角（下降），无盈亏=平线
class _CardBgLinePainter extends CustomPainter {
  final Color color;
  final bool? trendUp; // true=上升（左下→右上），false=下降（右上→左下），null=平线
  _CardBgLinePainter({required this.color, this.trendUp});

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    final h = size.height;
    final w = size.width;
    final paint = Paint()
      ..color = color.withOpacity(0.10)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final path = Path();
    if (trendUp == null) {
      // 无盈亏：贴底平线（从左到右）
      path
        ..moveTo(0, h * 0.92)
        ..lineTo(w * 0.3, h * 0.86)
        ..lineTo(w * 0.55, h * 0.9)
        ..lineTo(w * 0.8, h * 0.85)
        ..lineTo(w, h * 0.88);
    } else if (trendUp!) {
      // 上升：从左下角 (0,h) 到右上角 (w,0)
      path
        ..moveTo(0, h)
        ..lineTo(w * 0.25, h * 0.72)
        ..lineTo(w * 0.5, h * 0.62)
        ..lineTo(w * 0.75, h * 0.35)
        ..lineTo(w, 0);
    } else {
      // 下降：从左上角 (0,0) 到右下角 (w,h)
      path
        ..moveTo(0, 0)
        ..lineTo(w * 0.25, h * 0.28)
        ..lineTo(w * 0.5, h * 0.38)
        ..lineTo(w * 0.75, h * 0.65)
        ..lineTo(w, h);
    }
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _CardBgLinePainter old) =>
      old.color != color || old.trendUp != trendUp;
}