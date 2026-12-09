import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:excel/excel.dart' hide Border, BorderStyle, TextSpan;
// 前缀导入保留 excel 的 Border/BorderStyle（上方 hide 只挡无前缀名——用户"excel 打印无边框"→逐格加细边框）
import 'package:excel/excel.dart' as exc;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../api.dart';
import '../sync_service.dart';
import '../local_db.dart';
import '../local_stats.dart';
import '../log.dart';
import '../utils/download.dart';
import '../utils/money.dart';
import '../utils/open_print.dart';
import '../utils/statement_totals.dart';
import '../theme.dart';
import '../widgets/date_field.dart';
import '../widgets/tpl_preview_table.dart';
import '../statement_tmpl.dart';
import 'router.dart';
import 'statement_template_page.dart';

/// 对账单：按店铺 + 周期汇总出货/收款/期末欠款，一键复制文本发送给客户
class StatementPage extends StatefulWidget {
  const StatementPage({super.key});
  @override
  State<StatementPage> createState() => _StatementPageState();
}

class _StatementPageState extends State<StatementPage> {
  TaozhuColors get _c => Theme.of(context).extension<TaozhuColors>()!;
  List<Map<String, dynamic>> _clients = [];
  String? _clientId; // null = 全部店铺
  String _period = 'month'; // month | last | cycle | cycleLast | custom

  /// 选中店铺的每月起始日（1=自然月）
  int get _msd {
    if (_clientId != null) {
      final c = _clients.where((x) => '${x['id']}' == _clientId).firstOrNull;
      final v = c?['month_start_day'];
      if (v is num && v.toInt() >= 1 && v.toInt() <= 28) return v.toInt();
    }
    return 1;
  }

  /// 选中店铺的金额显示精度：不舍零→全局舍入位数；抹零→店铺 round_unit；全部店铺→fen。
  /// （round_unit 只是抹零档位，不能把不舍零的金额显示成整数——用户"设置不舍零，对账单却舍0"根因）
  String get _stmtUnit {
    if (_clientId != null) {
      final c = _clients.where((x) => '${x['id']}' == _clientId).firstOrNull;
      return displayUnitOf(c?['round_stage'], c?['round_unit']);
    }
    return 'fen';
  }

  /// 结账周期（按起始日）：[起始日, 次月起始日-1]；起始日=1 时按自然月
  (String, String) _cyclePeriod(int startDay, DateTime anchor) {
    if (startDay <= 1) {
      return (
        _fmt(DateTime(anchor.year, anchor.month, 1)),
        _fmt(DateTime(anchor.year, anchor.month + 1, 0)),
      );
    }
    final thisStart = DateTime(anchor.year, anchor.month, startDay);
    final (s, e) = anchor.day >= startDay
        ? (thisStart, DateTime(anchor.year, anchor.month + 1, startDay))
        : (DateTime(anchor.year, anchor.month - 1, startDay), thisStart);
    return (_fmt(s), _fmt(e.subtract(const Duration(days: 1))));
  }
  final _fromCtrl = TextEditingController();
  final _toCtrl = TextEditingController();
  List<Map<String, dynamic>> _sales = [];
  List<Map<String, dynamic>> _payments = [];
  double _debtEnd = 0;
  bool _loading = false;
  bool _loaded = false;
  /// 当前排版模板（导出/打印用）
  _XlsCfg _xls = _XlsCfg();
  /// 对账单合计口径：true（默认）=每笔先舍入再累加（与单笔金额对账一致）；false=原始浮点累加（2 位导出口径）
  bool _roundTotals = true;
  /// 全部模板（本机持久化：可添加/修改/删除；内置「标准」「旬段汇总」不可删）
  List<_XlsCfg> _templates = [];
  /// 公共库模板（renderTemplateRows 渲染成品唯一数据源；开箱即用预设 + 用户模板）
  List<XlsCfg> _pubTpls = [];
  /// 当前选中的成品样式名（默认「标准」=多栏月账单，生成后直接展示无需设计）
  String _selTplName = '标准';
  /// 排版工具条（可视化，无需进设计器）：标题对齐 + 字号
  String _tplTitleAlign = 'center'; // 标题对齐：left | center | right
  double _tplFontSize = 12; // 正文字号（标题自动 +2）

  static String _fmt(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  @override
  void initState() {
    super.initState();
    SyncService.stmtTemplatesChanged.addListener(_onStmtTplChanged);
    _loadClients();
    _loadTemplates();
    // 合计口径移除（用户"去掉吧，全部按照上边设置的来"）：固定逐笔舍入（_roundTotals 恒 true）
    _initLoad(); // 先恢复记忆店铺，再生成对账单（避免首载默认全店数据串店）
  }

  /// 恢复全局记忆的当前店铺后生成对账单（本地 prefs 读取，秒回；无记忆则全部店铺）
  Future<void> _initLoad() async {
    try {
      final sel = await SyncService.selectedClientId();
      if (sel != null && mounted) setState(() => _clientId = sel);
    } catch (_) {}
    _applyPeriod('month');
  }

  @override
  void dispose() {
    SyncService.stmtTemplatesChanged.removeListener(_onStmtTplChanged);
    _fromCtrl.dispose();
    _toCtrl.dispose();
    super.dispose();
  }

  /// 其他端改了模板（ws 推送）→ 重拉模板列表并刷新（开着页面时即时生效）
  void _onStmtTplChanged() {
    if (!mounted) return;
    _loadTemplates().then((_) {
      if (!mounted) return;
      setState(() {});
      _load();
    });
  }

  Future<void> _loadClients() async {
    // 本地优先：店铺列表立即显示（离线/慢网不再只有"全部店铺"）
    try {
      final local = await LocalDb.getAllByName('clients');
      if (local.isNotEmpty && mounted) {
        setState(() => _clients = local);
      }
    } catch (_) {}
    // 网络刷新（静默：失败仅记日志）
    try {
      final d = await Api.instance.get('/clients').timeout(const Duration(seconds: 6));
      if (!mounted) return;
      final list = ((d['clients'] as List?) ?? []).cast<Map<String, dynamic>>();
      setState(() => _clients = list);
      LocalDb.upsertList('clients', list);
    } catch (e) {
      appLog('net', '对账单店铺列表刷新失败: ${e.toString().split('\n').first}', level: 'error');
    }
  }

  void _applyPeriod(String p) {
    setState(() {
      _period = p;
      final now = DateTime.now();
      if (p == 'month') {
        _fromCtrl.text = _fmt(DateTime(now.year, now.month, 1));
        _toCtrl.text = _fmt(now);
      } else if (p == 'last') {
        _fromCtrl.text = _fmt(DateTime(now.year, now.month - 1, 1));
        _toCtrl.text = _fmt(DateTime(now.year, now.month, 0));
      } else if (p == 'cycle' || p == 'cycleLast') {
        // 按店铺结账周期（month_start_day）：本期/上期
        final anchor = p == 'cycle' ? now : DateTime(now.year, now.month - 1, now.day.clamp(1, 28));
        final (s, e) = _cyclePeriod(_msd, anchor);
        _fromCtrl.text = s;
        _toCtrl.text = e;
      }
    });
    _load(); // 切换周期立即重新生成对账单
  }

  Future<void> _load() async {
    final from = _fromCtrl.text.trim();
    final to = _toCtrl.text.trim();
    if (from.isEmpty || to.isEmpty) {
      toast(context, '请选择起止日期');
      return;
    }
    final cid = _clientId ?? '';
    setState(() => _loading = true);
    try {
      // 对账单是纯本地可算的数据（账本/统计同源）：先构建设备数据函数，网络失败自动本地兜底
      // 本地兜底组装成整单结构（按 sale_id 分组，对齐 /sales 返回形态——saleTotalOf 取 s['items']）
      final localSalesRows = () async {
        if (kIsWeb) return <Map<String, dynamic>>[];
        final rows = await LocalDb.getAll('sale_items');
        final cq = cid.isEmpty ? '' : cid;
        return rows
            .where((r) {
              final inSel = cq.isEmpty || '${r['client_id'] ?? ''}' == cq;
              final d = '${r['happened_at'] ?? ''}';
              return inSel && d.isNotEmpty && d.compareTo(from) >= 0 && d.compareTo(to) <= 0;
            })
            .toList();
      };
      final fromSales = () async {
        final rows = await localSalesRows();
        final byOrder = <String, List<Map<String, dynamic>>>{};
        for (final r in rows) {
          final oid = '${r['sale_id'] ?? ''}';
          if (oid.isEmpty) continue;
          (byOrder[oid] ??= []).add(r);
        }
        return byOrder.entries.map((e) {
          final items = e.value..sort((a, b) => '${a['id'] ?? ''}'.compareTo('${b['id'] ?? ''}'));
          final total = items.fold<double>(0, (s, it) => s + ((it['amount'] as num?)?.toDouble() ?? 0));
          return {
            'id': e.key,
            'client_id': '${items.first['client_id'] ?? ''}',
            'client_name': '${items.first['client_name'] ?? ''}',
            'happened_at': items.map((it) => '${it['happened_at'] ?? ''}').reduce((a, b) => a.compareTo(b) >= 0 ? a : b),
            'note': '${items.first['note'] ?? ''}',
            'total': total,
            'items': items,
          };
        }).toList();
      };
      final fromPays = () async {
        if (kIsWeb) return <Map<String, dynamic>>[];
        final rows = await LocalDb.getAll('payments');
        final cq = cid.isEmpty ? '' : cid;
        return rows
            .where((r) {
              final inSel = cq.isEmpty || '${r['client_id'] ?? ''}' == cq;
              final d = '${r['happened_at'] ?? ''}';
              return inSel && d.isNotEmpty && d.compareTo(from) >= 0 && d.compareTo(to) <= 0;
            })
            .toList();
      };
      List<Map<String, dynamic>> sales;
      List<Map<String, dynamic>> payments;
      double debtEnd;
      // 并行拉数据 + 加载公共模板（成品预览/导出/打印同源）
      try {
        final results = await Future.wait([
          Api.instance.get('/sales?client_id=$cid&date_from=$from&date_to=$to&limit=1000'),
          Api.instance.get('/payments?client_id=$cid&date_from=$from&date_to=$to&limit=1000'),
          Api.instance.get('/stats/summary?start=$from&end=$to&client_id=$cid'),
        ]);
        sales = ((results[0]['sales'] as List?) ?? []).cast<Map<String, dynamic>>();
        payments = ((results[1]['payments'] as List?) ?? []).cast<Map<String, dynamic>>();
        debtEnd = ((results[2]['debt'] as num?)?.toDouble() ?? 0);
      } catch (_) {
        // 网络失败/离线：本地镜像兜底（对账单数据账本/统计页本地可全量算出——本地优先铁律）
        final local = await localSummary(from, to, cid.isEmpty ? null : cid);
        sales = await fromSales();
        payments = await fromPays();
        debtEnd = local?['debt'] as double? ?? 0;
      }
      List<XlsCfg> tpls;
      try {
        tpls = await loadTemplates();
        if (tpls.isEmpty) tpls = [XlsCfg()..name = '标准'];
      } catch (_) {
        tpls = [XlsCfg()..name = '标准'];
      }
      if (!mounted) return;
      setState(() {
        _sales = sales;
        _payments = payments;
        _debtEnd = debtEnd;
        _pubTpls = tpls;
        // 首次选中「标准」（多栏月账单开箱即用）；用户之后手动切换则在 chips 中持久化
        if (!tpls.any((t) => t.name == _selTplName)) _selTplName = tpls.first.name;
        _loading = false;
        _loaded = true;
      });
    } catch (e) {
      setState(() => _loading = false);
      toast(context, e.toString().replaceFirst('Exception: ', ''));
    }
  }

  ({double gross, double returns, double net}) get _saleTotals => saleTotalsOf(
        _sales,
        _fromCtrl.text.trim(),
        _toCtrl.text.trim(),
        perRound: _roundTotals,
        round: Money.round,
      );

  /// 出货合计（只算正数；退货单独显示，用户"总金额去除退货"）
  double get _saleTotal => _saleTotals.gross;

  /// 退货合计（负值；0=无退货）
  double get _returnTotal => _saleTotals.returns;

  double get _payTotal => payTotalOf(_payments, 'amount', perRound: _roundTotals, round: Money.round);
  double get _waivedTotal => payTotalOf(_payments, 'waived', perRound: _roundTotals, round: Money.round);

  String _date(Object? v) {
    final s = '$v';
    return s.length >= 10 ? s.substring(0, 10) : s;
  }

  String _buildText() {
    final buf = StringBuffer();
    buf.writeln('【陶朱对账单】');
    final from = _fromCtrl.text.trim();
    final to = _toCtrl.text.trim();
    final clientName = _clients.where((c) => '${c['id']}' == _clientId).map((c) => '${c['name']}').firstOrNull;
    buf.writeln('客户：${clientName ?? '全部店铺'}');
    buf.writeln('周期：$from 至 $to');
    buf.writeln('出货合计：¥${_saleTotal.toStringAsFixed(2)}（${_sales.length} 笔）');
    if (_returnTotal < 0) {
      buf.writeln('退货合计：-¥${(-_returnTotal).toStringAsFixed(2)}');
    }
    buf.writeln('收款合计：¥${_payTotal.toStringAsFixed(2)}（${_payments.length} 笔）');
    buf.writeln('期末欠款：¥${fmtByUnit(_debtEnd, _stmtUnit)}');
    buf.writeln('—— 出货明细 ——');
    for (final s in _sales) {
      buf.writeln('${_date(s['happened_at'])} 出货 ¥${(s['total'] as num?)?.toStringAsFixed(2) ?? '-'}');
    }
    buf.writeln('—— 收款明细 ——');
    for (final p in _payments) {
      final m = '${p['method'] ?? ''}';
      final w = ((p['waived'] as num?) ?? 0) > 0 ? ' 平账¥${p['waived']}' : '';
      buf.writeln('${_date(p['happened_at'])}${m.isNotEmpty ? ' $m' : ''}$w ¥${(p['amount'] as num?)?.toStringAsFixed(2) ?? '-'}');
    }
    return buf.toString();
  }

  /// 对账单数据快照（公共渲染库输入）；金额口径跟随合计口径开关（逐步舍入/原始金额）
  TemplateData _td(String clientName) => TemplateData(
        sales: _sales,
        payments: _payments,
        from: _fromCtrl.text.trim(),
        to: _toCtrl.text.trim(),
        clientName: clientName,
        debtEnd: _debtEnd,
        debtUnit: _stmtUnit,
        roundMode: _roundTotals,
        displayUnit: _stmtUnit, // 整页金额显示位数跟随店铺 round_unit（用户"0.00 仍是 2 位数"）
      );

  /// 当前选中成品样式（公共库模板；缺省第一条），应用排版工具条（标题对齐/字号）
  XlsCfg get _curPubTpl {
    final t = _pubTpls.where((t) => t.name == _selTplName).firstOrNull;
    final base = t ?? (_pubTpls.isNotEmpty ? _pubTpls.first : XlsCfg()..name = '标准');
    // 排版工具条覆盖：标题（首个非空文本行）对齐 + 全局字号（渲染时用 _previewTplRows fontSize 参数）
    if (_tplTitleAlign != 'center') {
      final copy = base.copy();
      for (final row in copy.grid) {
        final nonEmpty = row.where((c) => c.text.trim().isNotEmpty).toList();
        if (nonEmpty.isNotEmpty) {
          for (final c in nonEmpty) {
            c.align = _tplTitleAlign;
          }
          break; // 只改标题行
        }
      }
      return copy;
    }
    return base;
  }

  /// 当前店铺名（成品标题用；全部店铺时为空串由默认模板兜底）
  String get clientNameForTpl =>
      _clients.where((c) => '${c['id']}' == _clientId).map((c) => '${c['name']}').firstOrNull ?? '';

  /// 安全渲染成品（模板数据/渲染异常不整页灰屏）：渲染为空或异常 → 回退内置标准多栏账单，
/// 保证预览区永远有可见内容（旧模板残留/空模板不再显示灰框）
  /// 当前模板成品行集合（预览/图片打印共用：公共模板渲染 renderTemplateRows 唯一数据源）
  List<List<GridCell>> _currentRows() {
    final td = _td(clientNameForTpl);
    List<List<GridCell>> rows;
    try {
      rows = renderTemplateRows(_curPubTpl, td);
    } catch (_) {
      rows = const [];
    }
    // 无有效内容（空模板/旧组件模板渲染空）→ 回退内置标准模板（标题+多栏月账单）
    final hasText = rows.any((r) => r.any((c) => c.text.trim().isNotEmpty));
    if (!hasText) {
      try {
        rows = renderTemplateRows(_fallbackTpl(), td);
      } catch (_) {
        rows = const [];
      }
    }
    return rows;
  }

  Widget _renderTplSafe({double fontSize = 12}) {
    final rows = _currentRows();
    if (rows.isEmpty || !rows.any((r) => r.any((c) => c.text.trim().isNotEmpty))) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text('暂无可用模板内容，请到「模板设置」选择或创建模板', style: TextStyle(fontSize: 12)),
        ),
      );
    }
    return _previewTplRows(rows, fontSize: fontSize);
  }

  /// 图片打印：把对账单表格渲染成完整 widget（复用预览表格组件 tplPreviewTable），
  /// 固定全量尺寸包 RepaintBoundary 挂屏幕外渲染后截图（对齐参考实现生成图片报告的做法——
  /// 文字走 widget 正常渲染，中文不会丢失；预览是虚拟化 TableView 只画视口格，
  /// 直接截当前屏幕必然残缺"图片不完整"——Overlay 外给全量尺寸则视口覆盖全部行，完整）。
  /// 图片 = 完整 A4 整页（竖版 794×1123 / 横版 1123×794，可前端切换）：表格按可用宽等比缩放
  /// 放页面上部，下方自然留白——打印按实际大小不铺满（用户"图片横着占满 A4/正常竖着只占上半
  /// 部分"）；文字强制黑字（暗色主题默认浅色看不清）。
  /// 返回 PNG 字节。列宽 120 / 行高 44 / 合并单元格与预览一致（所见即所得）。
  Future<Uint8List> _renderStmtImageByWidget(List<List<GridCell>> rows, {String orientation = 'portrait'}) async {
    int rowWidth(List<GridCell> row) => row.fold<int>(0, (m, c) => m + (c.colSpan < 1 ? 1 : c.colSpan));
    final cols = rows.fold<int>(0, (m, r) => rowWidth(r) > m ? rowWidth(r) : m);
    final w = cols * 120.0;
    final h = rows.length * 44.0;
    // A4 整页（96dpi）：竖版 794×1123，横版 1123×794；表格超宽自动等比缩放，不足则原大小放上部
    final portrait = orientation != 'landscape';
    final pageW = portrait ? 794.0 : 1123.0;
    final pageH = portrait ? 1123.0 : 794.0;
    const margin = 40.0;
    final key = GlobalKey();
    final overlay = Overlay.of(context);
    late OverlayEntry entry;
    entry = OverlayEntry(
      builder: (_) => Positioned(
        left: -10000,
        top: -10000,
        child: Material(
          color: Colors.transparent,
          child: RepaintBoundary(
            key: key,
            child: SizedBox(
              width: pageW,
              height: pageH,
              child: Container(
                color: Colors.white,
                padding: const EdgeInsets.all(margin),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.topCenter,
                  child: SizedBox(
                    width: w,
                    height: h,
                    // 截图白底 + 强制黑字（不跟随主题文字色——暗色主题下默认为浅色，白底上看不清）
                    child: tplPreviewTable(rows, fontSize: 12, primary: _c.primary, textColor: Colors.black),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    overlay.insert(entry);
    try {
      await Future.delayed(const Duration(milliseconds: 400)); // 等布局/文本渲染完成
      final boundary = key.currentContext?.findRenderObject() as RenderRepaintBoundary?;
      if (boundary == null) throw Exception('表格渲染未完成');
      final image = await boundary.toImage(pixelRatio: 3.0);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) throw Exception('图片编码失败');
      return data.buffer.asUint8List();
    } finally {
      entry.remove();
    }
  }

  /// 内置标准模板（{月账单} 展开=标题+多栏月账单；渲染兜底用，保证预览有内容）
  XlsCfg _fallbackTpl() => XlsCfg()
    ..name = '标准'
    ..grid = [
      [GridCell('{月账单}', '')],
    ];

  /// 模板行集合 → 表格预览（公共渲染结果，组件/网格/正文/默认通吃；加粗/底纹/合并随格渲染）
  Widget _previewTplRows(List<List<GridCell>> rows, {double fontSize = 12}) {
    return SizedBox(
      height: 420,
      child: tplPreviewTable(rows, fontSize: fontSize, primary: _c.primary),
    );
  }

  /// 单格文本 → 单元格值：=sum 公式 → FormulaCellValue（写公式体，剥离 = 前缀）；
  /// 纯数字文本 → DoubleCellValue（Excel SUM 才能求和——用户"公式结果是0"根因：整格写成文本，
  /// SUM 忽略文本单元格返回 0）；其余（日期/标签/空）→ TextCellValue
  CellValue _cellValueOf(String text) {
    final t = text.trim();
    if (t.startsWith('=')) return FormulaCellValue(t.substring(1));
    final n = double.tryParse(t.replaceAll(',', ''));
    if (n != null) return DoubleCellValue(n);
    return TextCellValue(text);
  }

  /// 导出对账单（模板化：默认当前选中样式 → 预览 → 导出；样式在页面上方 chips 切换）
  Future<void> _exportTpl() async {
    if (!_loaded) {
      toast(context, '请先生成对账单');
      return;
    }
    final clientName = clientNameForTpl.isEmpty ? '全部店铺' : clientNameForTpl;
    List<XlsCfg> templates;
    try {
      templates = await loadTemplates();
      if (templates.isEmpty) templates = [XlsCfg()..name = '标准'];
    } catch (_) {
      templates = [XlsCfg()..name = '标准'];
    }
    // 默认跟随页面当前选中样式（开箱即用：页面上方已实时预览，此处只是确认导出）
    if (_selTplName.isNotEmpty && templates.any((t) => t.name == _selTplName)) {
      // 保持页面选择
    }
    String selName = _selTplName.isNotEmpty && templates.any((t) => t.name == _selTplName)
        ? _selTplName
        : templates.first.name;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: const Text('导出对账单'),
          scrollable: true,
          content: SizedBox(
            width: 500,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('选择样式', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                const SizedBox(height: 6),
                Wrap(spacing: 6, runSpacing: 4, children: [
                  for (final t in templates)
                    ChoiceChip(
                      label: Text(t.name, style: const TextStyle(fontSize: 12)),
                      selected: t.name == selName,
                      onSelected: (_) => setDlg(() => selName = t.name),
                    ),
                ]),
                const SizedBox(height: 10),
                Row(children: [
                  OutlinedButton.icon(
                      icon: const Icon(Icons.visibility_outlined, size: 16), label: const Text('预览'),
                      onPressed: () {
                        final sel = templates.firstWhere((t) => t.name == selName, orElse: () => templates.first);
                        showDialog<void>(
                          context: ctx,
                          builder: (c2) => AlertDialog(
                            title: Text('预览：${sel.name}'),
                            content: SizedBox(width: 560, child: _previewTplRows(renderTemplateRows(sel, _td(clientName)))),
                            actions: [TextButton(onPressed: () => Navigator.pop(c2), child: const Text('关闭'))],
                          ),
                        );
                      }),
                  const SizedBox(width: 12),
                  Text('需要调整样式？返回页面上方「样式」chips 选择', style: TextStyle(fontSize: 11, color: _c.textSub)),
                ]),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('导出')),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return;
    // 弹窗所选样式同步回页面（下次生成仍用该样式）
    if (selName != _selTplName) setState(() => _selTplName = selName);
    final sel = templates.firstWhere((t) => t.name == selName, orElse: () => templates.first);
    // 统一走 _buildExcel（唯一 Excel 生成实现：公式/数值/文本写格 + 合并 + 列宽 + 样式；
    // 与模板设置「保存并导出」同源——用户"导出 Excel 总是不同错误"根因是两套实现只改了一处）
    final excel = _buildExcel(sel, clientName);
    final bytes = excel.encode();
    if (bytes == null) {
      toast(context, '导出失败，请重试');
      return;
    }
    final name = '$clientName-${_fromCtrl.text.trim()}-${_toCtrl.text.trim()}.xlsx';
    await saveBytes(
        Uint8List.fromList(bytes), name, 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet', '陶朱对账单');
    if (kIsWeb) toast(context, '对账单已导出（浏览器下载）');
  }

  /// 导出 Excel + 排版模板管理：模板选择/自定义/另存新模板/修改/删除 + 所见即所得版式预览
  Future<void> _exportXls() async {
    if (!_loaded) {
      toast(context, '请先生成对账单');
      return;
    }
    final clientName = _clients.where((c) => '${c['id']}' == _clientId).map((c) => '${c['name']}').firstOrNull ?? '全部店铺';
    // 用公共库模板（_pubTpls，与成品预览/打印同源——用户"模板设置恢复默认了外面还是旧的/打印旧的"：
    // 旧 _XlsCfg 系统与公共库脱节，导出必须切到公共库模板渲染）
    final base = _curPubTpl.copy();
    var cfg = base;
    final nameCtrl = TextEditingController(text: cfg.name);
    final titleCtrl = TextEditingController(text: cfg.title);
    final contentCtrl = TextEditingController(text: cfg.content);

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: const Text('对账单模板'),
          scrollable: true,
          content: SizedBox(
            width: 430,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 模板列表：点选即载入该模板排版（公共库 _pubTpls，与预览/打印/模板设置一致）
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    for (final t in _pubTpls.isEmpty ? [XlsCfg()..name = '标准'] : _pubTpls)
                      ChoiceChip(
                        label: Text(t.name, style: const TextStyle(fontSize: 12)),
                        selected: t.name == cfg.name,
                        onSelected: (_) => setDlg(() {
                          cfg = t.copy();
                          nameCtrl.text = cfg.name;
                          titleCtrl.text = cfg.title;
                          contentCtrl.text = cfg.content; // 同步正文，避免陈旧文本覆盖新模板
                        }),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(labelText: '模板名', isDense: true),
                  onChanged: (v) => cfg.name = v.trim().isEmpty ? cfg.name : v.trim(),
                ),
                const SizedBox(height: 4),
                TextField(
                  controller: titleCtrl,
                  decoration: const InputDecoration(labelText: '标题（首行）', isDense: true),
                  onChanged: (v) => cfg.title = v,
                ),
                const SizedBox(height: 4),
                const Text('表头信息行',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                SwitchListTile(
                  dense: true, contentPadding: EdgeInsets.zero,
                  title: const Text('客户', style: TextStyle(fontSize: 14)),
                  value: cfg.headClient, onChanged: (v) => setDlg(() => cfg.headClient = v),
                ),
                SwitchListTile(
                  dense: true, contentPadding: EdgeInsets.zero,
                  title: const Text('账期', style: TextStyle(fontSize: 14)),
                  value: cfg.headPeriod, onChanged: (v) => setDlg(() => cfg.headPeriod = v),
                ),
                SwitchListTile(
                  dense: true, contentPadding: EdgeInsets.zero,
                  title: const Text('出货合计', style: TextStyle(fontSize: 14)),
                  value: cfg.headSaleTotal, onChanged: (v) => setDlg(() => cfg.headSaleTotal = v),
                ),
                SwitchListTile(
                  dense: true, contentPadding: EdgeInsets.zero,
                  title: const Text('收款合计', style: TextStyle(fontSize: 14)),
                  value: cfg.headPayTotal, onChanged: (v) => setDlg(() => cfg.headPayTotal = v),
                ),
                SwitchListTile(
                  dense: true, contentPadding: EdgeInsets.zero,
                  title: const Text('期末欠款', style: TextStyle(fontSize: 14)),
                  value: cfg.headDebt, onChanged: (v) => setDlg(() => cfg.headDebt = v),
                ),
                const SizedBox(height: 4),
                const Text('明细粒度',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                const SizedBox(height: 4),
                SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(value: 'detail', label: Text('逐行明细')),
                    ButtonSegment(value: 'daily', label: Text('按日汇总')),
                    ButtonSegment(value: 'item', label: Text('按商品')),
                    ButtonSegment(value: 'period', label: Text('旬段汇总')),
                  ],
                  selected: {cfg.mode},
                  onSelectionChanged: (s) => setDlg(() => cfg.mode = s.first),
                ),
                if (cfg.mode == 'detail' || cfg.mode == 'item') ...[
                  const SizedBox(height: 4),
                  const Text('出货明细列',
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                  SwitchListTile(
                    dense: true, contentPadding: EdgeInsets.zero,
                    title: const Text('日期', style: TextStyle(fontSize: 14)),
                    value: cfg.colDate, onChanged: (v) => setDlg(() => cfg.colDate = v),
                  ),
                  SwitchListTile(
                    dense: true, contentPadding: EdgeInsets.zero,
                    title: const Text('商品', style: TextStyle(fontSize: 14)),
                    value: cfg.colItem, onChanged: (v) => setDlg(() => cfg.colItem = v),
                  ),
                  SwitchListTile(
                    dense: true, contentPadding: EdgeInsets.zero,
                    title: const Text('数量', style: TextStyle(fontSize: 14)),
                    value: cfg.colQty, onChanged: (v) => setDlg(() => cfg.colQty = v),
                  ),
                  SwitchListTile(
                    dense: true, contentPadding: EdgeInsets.zero,
                    title: const Text('单价', style: TextStyle(fontSize: 14)),
                    value: cfg.colPrice, onChanged: (v) => setDlg(() => cfg.colPrice = v),
                  ),
                  SwitchListTile(
                    dense: true, contentPadding: EdgeInsets.zero,
                    title: const Text('金额', style: TextStyle(fontSize: 14)),
                    value: cfg.colAmount, onChanged: (v) => setDlg(() => cfg.colAmount = v),
                  ),
                ],
                const SizedBox(height: 8),
                // 模板正文（自由编排 + 变量占位；空=按上方结构化字段生成）
                const Text('模板正文（可插入变量；预览/导出/打印同源渲染）',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                const SizedBox(height: 4),
                TextField(
                  controller: contentCtrl,
                  maxLines: 6,
                  minLines: 3,
                  decoration: const InputDecoration(
                    isDense: true,
                    border: OutlineInputBorder(),
                    hintText: '留空 = 按上方结构化字段生成\n\n示例：\n对账单\n店铺：{店铺}\n账期：{账期}\n出货合计：{出货合计}　期末欠款：{期末欠款}\n\n明细：\n{明细}',
                  ),
                  onChanged: (v) => cfg.content = v,
                ),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 4,
                  runSpacing: 2,
                  children: [
                    for (final v in const ['店铺', '账期', '日期', '出货合计', '收款合计', '期末欠款', '出货笔数', '明细', '旬段表'])
                      ActionChip(
                        label: Text('{$v}', style: const TextStyle(fontSize: 11)),
                        visualDensity: VisualDensity.compact,
                        onPressed: () {
                          final t = contentCtrl.text;
                          final idx = contentCtrl.selection.isValid ? contentCtrl.selection.start : t.length;
                          contentCtrl.text = t.replaceRange(idx, idx, '{$v}');
                          contentCtrl.selection = TextSelection.collapsed(offset: idx + '{$v}'.length);
                          cfg.content = contentCtrl.text;
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                // 模板操作 + 预览
                Wrap(
                  spacing: 8,
                  children: [
                    OutlinedButton.icon(
                      icon: const Icon(Icons.add, size: 16),
                      label: const Text('另存为新模板'),
                      onPressed: () async {
                        final ctrl = TextEditingController(text: '${cfg.name} 副本');
                        final newName = await showDialog<String>(
                          context: ctx,
                          builder: (c3) => AlertDialog(
                            title: const Text('另存为新模板'),
                            content: TextField(
                              autofocus: true,
                              controller: ctrl,
                              decoration: const InputDecoration(labelText: '模板名'),
                              onSubmitted: (v) => Navigator.pop(c3, v.trim()),
                            ),
                            actions: [
                              TextButton(onPressed: () => Navigator.pop(c3), child: const Text('取消')),
                              FilledButton(
                                onPressed: () => Navigator.pop(c3, ctrl.text.trim()),
                                child: const Text('保存'),
                              ),
                            ],
                          ),
                        );
                        if (newName == null || newName.isEmpty) return;
                        setDlg(() {
                          cfg.name = newName;
                          nameCtrl.text = newName;
                          // 公共库另存：不存在则追加，存在则覆盖（与模板设置页同源）
                          final i = _pubTpls.indexWhere((t) => t.name == newName);
                          if (i >= 0) {
                            _pubTpls[i] = cfg;
                          } else {
                            _pubTpls.add(cfg);
                          }
                          saveTemplates(_pubTpls, cfg.name);
                        });
                      },
                    ),
                    OutlinedButton.icon(
                      icon: const Icon(Icons.delete_outline, size: 16),
                      label: const Text('删除'),
                      onPressed: () {
                        final wasBuiltin = cfg.name == '标准' || cfg.name == '多栏';
                        setDlg(() {
                          if (wasBuiltin) {
                            toast(ctx, '内置模板不可删除');
                          } else {
                            _pubTpls.removeWhere((t) => t.name == cfg.name);
                            saveTemplates(_pubTpls, _pubTpls.isNotEmpty ? _pubTpls.first.name : '标准');
                            cfg = _pubTpls.isNotEmpty ? _pubTpls.first.copy() : (XlsCfg()..name = '标准');
                            nameCtrl.text = cfg.name;
                            titleCtrl.text = cfg.title;
                            contentCtrl.text = cfg.content;
                          }
                        });
                      },
                    ),
                    OutlinedButton.icon(
                      icon: const Icon(Icons.visibility_outlined, size: 16),
                      label: const Text('预览'),
                      onPressed: () {
                        // 公共库渲染（与成品预览/打印同源）：所见即所得
                        showDialog<void>(
                          context: ctx,
                          builder: (c2) => AlertDialog(
                            title: Text('预览：${cfg.name}'),
                            content: SizedBox(
                              width: 560,
                              child: _previewTplRows(renderTemplateRows(cfg, _td(clientName)), fontSize: 12),
                            ),
                            actions: [
                              TextButton(onPressed: () => Navigator.pop(c2), child: const Text('关闭')),
                            ],
                          ),
                        );
                      },
                    ),
                    const SizedBox(width: 8),
                    Text('逐格编辑/边框/合并请到「模板设置」',
                        style: const TextStyle(fontSize: 11, color: Color(0xFF909399))),
                  ],
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('保存并导出')),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return;
    cfg.title = titleCtrl.text.trim().isEmpty ? '对账单' : titleCtrl.text.trim();
    // 公共库模板保存（用户改过的模板与模板设置页同源）
    final idx = _pubTpls.indexWhere((t) => t.name == cfg.name);
    if (idx >= 0) {
      _pubTpls[idx] = cfg;
    } else {
      _pubTpls.add(cfg);
    }
    await saveTemplates(_pubTpls, cfg.name);
    final excel = _buildExcel(cfg, clientName);
    final bytes = excel.encode();
    if (bytes == null) {
      toast(context, '导出失败，请重试');
      return;
    }
    // 导出前版式预览确认（公共库渲染，所见即所得）
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('导出预览'),
        content: SizedBox(
          width: 560,
          child: _previewTplRows(renderTemplateRows(cfg, _td(clientName)), fontSize: 12),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('导出')),
        ],
      ),
    );
    if (go != true) return;
    // 文件名 = 店铺-开始日期-结束日期（用户指定格式；saveBytes 已保证 App 端文件名不变形）
    final name = '$clientName-${_fromCtrl.text.trim()}-${_toCtrl.text.trim()}.xlsx';
    await saveBytes(
        Uint8List.fromList(bytes), name, 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet', '陶朱对账单');
    if (kIsWeb) toast(context, '对账单已导出（浏览器下载）');
  }

  /// 按排版配置生成 Excel：公共库模板渲染（renderTemplateRows，与成品预览/打印同源）逐行写入。
  /// **唯一**的 Excel 生成入口：页面「导出 Excel」(_exportTpl) 与模板设置「保存并导出」都调用本方法，
  /// 避免两套手写实现各改一处（用户"公式结果是0/总是不同错误"——历史根因：分成两套代码只改了一处）。
  Excel _buildExcel(XlsCfg cfg, String clientName) {
    final excel = Excel.createExcel();
    // 复用默认空 sheet 并改名，避免多余的 Sheet1（v0.17.142：导出只留一个"对账单"页）
    excel.rename('Sheet1', '对账单'); // excel 4.x rename 直接改名（返回 void），默认 sheet 恒存在
    final sheet = excel['对账单'];
    // 公共库渲染：导出保留 =sum 公式原文（evalSum:false）→ 公式格写 FormulaCellValue；
    // 金额格写 DoubleCellValue（纯文本数字 SUM 结果是 0——用户"公式最后显示的结果是0"根因）；
    // 其余（日期/标签/空）写文本。预览/打印仍用 evalSum:true 显示求值结果。
    final trows = renderTemplateRows(cfg, _td(clientName), evalSum: false);
    for (final row in trows) {
      sheet.appendRow([
        for (final c in row)
          _cellValueOf(c.text),
      ]);
    }
    // 合并 colSpan/rowSpan 区（标题跨列居中——Excel 与打印/预览一致，用户"打印时标题只占第一格"）
    for (var ri = 0; ri < trows.length; ri++) {
      var col = 0;
      for (final c in trows[ri]) {
        if (c.colSpan > 1 || c.rowSpan > 1) {
          final endRow = ri + (c.rowSpan > 1 ? c.rowSpan - 1 : 0);
          final endCol = col + (c.colSpan > 1 ? c.colSpan - 1 : 0);
          sheet.merge(
            CellIndex.indexByColumnRow(columnIndex: col, rowIndex: ri),
            CellIndex.indexByColumnRow(columnIndex: endCol, rowIndex: endRow),
          );
        }
        col += c.colSpan < 1 ? 1 : c.colSpan;
      }
    }
    // 逐格样式（边框/加粗/底纹/对齐/字号/数字格式）——与预览/打印同源；金额格两位小数显示。
    // 统一印刷体式：宋体 SimSun + 细边框（对齐 HTML 打印页 td 1px #666——用户"excel 打印不显示边框/和打印页不是一套"）。
    // 注意：不要因"左对齐且无样式"跳过——边框必须全格都画，否则表格线缺（打印页 td 全有边框）。
    final cellBorder = exc.Border(borderStyle: exc.BorderStyle.Thin);
    for (var ri = 0; ri < trows.length; ri++) {
      final row = trows[ri];
      var col = 0;
      for (final c in row) {
        final isNum = double.tryParse(c.text.trim().replaceAll(',', '')) != null;
        sheet.cell(CellIndex.indexByColumnRow(columnIndex: col, rowIndex: ri)).cellStyle = CellStyle(
              fontFamily: '宋体',
              horizontalAlign: c.align == 'center'
                  ? HorizontalAlign.Center
                  : (c.align == 'right' ? HorizontalAlign.Right : HorizontalAlign.Left),
              bold: c.bold,
              backgroundColorHex: c.bg == 'grey' ? ExcelColor.grey100 : ExcelColor.none,
              fontSize: c.bold ? _tplFontSize.toInt() + 2 : _tplFontSize.toInt(),
              // 金额格显示两位小数（NumFormat 枚举，非字符串）
              numberFormat: isNum ? NumFormat.standard_2 : NumFormat.standard_0,
              leftBorder: cellBorder,
              rightBorder: cellBorder,
              topBorder: cellBorder,
              bottomBorder: cellBorder,
            );
        col += c.colSpan < 1 ? 1 : c.colSpan;
      }
    }
    // 列宽：多栏（≥6 列）压缩到一页打印——8 列总宽不超 A4 可用宽度，31 号栏不会挤到第二页
    // （用户"31号那2栏和之前的不是一页了，我要一页打印出来"）；标准 2 列维持宽松
    final colCount = trows.fold<int>(0, (m, r) {
      var w = 0;
      for (final c in r) {
        w += c.colSpan < 1 ? 1 : c.colSpan;
      }
      return w > m ? w : m;
    });
    // 列宽按该列内容最长文本自适应（中文按 2 字符宽折算）——硬编码 8 会让日期
    // "2026-07-01"（10 字符宽）显示不全（用户"excel 显示不全日期"）；下限 6 上限 14
    // 防极宽/极窄，多栏（旬段 31 号 8 列）总宽仍在 A4 一页内，标准 2 列自然宽松
    for (var cc = 0; cc < colCount; cc++) {
      var maxLen = 0;
      for (final row in trows) {
        var acc = 0;
        for (final c in row) {
          final span = c.colSpan < 1 ? 1 : c.colSpan;
          if (cc >= acc && cc < acc + span) {
            final len = c.text.runes.fold<int>(0, (s, r) => s + (r > 0xFF ? 2 : 1));
            if (len > maxLen) maxLen = len;
          }
          acc += span;
        }
      }
      sheet.setColumnWidth(cc, (maxLen + 2).clamp(6, 14).toDouble());
    }
    return excel;
  }

  /// 出货明细列（按配置勾选）
  List<String> _detailCols(_XlsCfg cfg) => [
        if (cfg.colDate) '日期',
        if (cfg.colItem) '商品',
        if (cfg.colQty) '数量',
        if (cfg.colPrice) '单价',
        if (cfg.colAmount) '金额',
      ];

  /// 逐行明细：出货按明细行（行日期独立，缺省回退单据日期）+ 收款明细（固定列）
  void _sheetDetail(Sheet sheet, _XlsCfg cfg) {
    sheet.appendRow([for (final h in _detailCols(cfg)) TextCellValue(h)]);
    for (final s in _sales) {
      final orderDate = _date(s['happened_at']);
      final items = (s['items'] as List? ?? []).cast<Map<String, dynamic>>();
      if (items.isEmpty) {
        sheet.appendRow([
          if (cfg.colDate) TextCellValue(orderDate),
          if (cfg.colItem) TextCellValue('${s['note'] ?? ''}'),
          if (cfg.colQty) TextCellValue(''),
          if (cfg.colPrice) TextCellValue(''),
          if (cfg.colAmount) TextCellValue('¥${((s['total'] as num?)?.toDouble() ?? 0).toStringAsFixed(2)}'),
        ]);
      }
      for (final it in items) {
        final id = '${it['happened_at'] ?? ''}';
        final d = id.length >= 10 ? id.substring(0, 10) : orderDate;
        sheet.appendRow([
          if (cfg.colDate) TextCellValue(d),
          if (cfg.colItem) TextCellValue('${it['item_name']}'),
          if (cfg.colQty) TextCellValue('${it['quantity']}${it['unit']}'),
          if (cfg.colPrice) TextCellValue('¥${((it['sale_price'] as num?)?.toDouble() ?? 0).toStringAsFixed(2)}'),
          if (cfg.colAmount) TextCellValue('¥${((it['amount'] as num?)?.toDouble() ?? 0).toStringAsFixed(2)}'),
        ]);
      }
    }
    sheet.appendRow([TextCellValue('')]);
    sheet.appendRow([
      TextCellValue('日期'), TextCellValue('收款方式'), TextCellValue('实收'), TextCellValue('平账'),
    ]);
    for (final p in _payments) {
      final w = ((p['waived'] as num?)?.toDouble() ?? 0);
      sheet.appendRow([
        TextCellValue(_date(p['happened_at'])),
        TextCellValue('${p['method'] ?? ''}'),
        TextCellValue('¥${((p['amount'] as num?)?.toDouble() ?? 0).toStringAsFixed(2)}'),
        TextCellValue(w > 0 ? '¥${w.toStringAsFixed(2)}' : ''),
      ]);
    }
  }

  /// 按日汇总：每天销售总额（按明细行日期）
  void _sheetDaily(Sheet sheet, _XlsCfg cfg) {
    sheet.appendRow([TextCellValue('日期'), TextCellValue('金额')]);
    final byDay = _salesByDay();
    if (byDay.isEmpty) {
      sheet.appendRow([TextCellValue('本期无出货'), TextCellValue('')]);
      return;
    }
    double total = 0;
    for (final d in byDay.keys.toList()..sort()) {
      final v = byDay[d] ?? 0;
      total += v;
      sheet.appendRow([TextCellValue(d), TextCellValue('¥${v.toStringAsFixed(2)}')]);
    }
    sheet.appendRow([TextCellValue('销售总额'), TextCellValue('¥${total.toStringAsFixed(2)}')]);
  }

  /// 按商品汇总：每种商品的总数量与总金额（金额口径跟随 _roundTotals）
  void _sheetItems(Sheet sheet, _XlsCfg cfg) {
    sheet.appendRow([
      if (cfg.colItem) TextCellValue('商品'),
      if (cfg.colQty) TextCellValue('数量'),
      if (cfg.colAmount) TextCellValue('金额'),
    ]);
    final agg = <String, ({double qty, double amount})>{};
    for (final s in _sales) {
      for (final it in ((s['items'] as List?) ?? []).cast<Map<String, dynamic>>()) {
        final name = '${it['item_name'] ?? ''}';
        final prev = agg[name] ?? (qty: 0, amount: 0);
        final v = (it['amount'] as num?)?.toDouble() ?? 0;
        agg[name] = (
          qty: prev.qty + ((it['quantity'] as num?)?.toDouble() ?? 0),
          amount: prev.amount + (_roundTotals ? Money.round(v) : v),
        );
      }
    }
    if (agg.isEmpty) {
      sheet.appendRow([TextCellValue('本期无出货'), TextCellValue(''), TextCellValue('')]);
      return;
    }
    double total = 0;
    for (final e in agg.entries) {
      total += e.value.amount;
      sheet.appendRow([
        if (cfg.colItem) TextCellValue(e.key),
        if (cfg.colQty) TextCellValue(e.value.qty.toStringAsFixed(1)),
        if (cfg.colAmount) TextCellValue('¥${e.value.amount.toStringAsFixed(2)}'),
      ]);
    }
    sheet.appendRow([
      if (cfg.colItem) TextCellValue('合计'),
      if (cfg.colQty) TextCellValue(''),
      if (cfg.colAmount) TextCellValue('¥${total.toStringAsFixed(2)}'),
    ]);
  }

  /// 读取公共库模板列表到 _pubTpls（与模板设置页同源；无记录时内置标准/多栏兜底）。
  /// 此前旧 _XlsCfg 独立解析同一缓存=两套模板不一致（用户"模板设置恢复默认了外面还是旧的"）。
  /// 直接赋值：_load() 生成对账单时会再次 loadTemplates 覆盖，initState 早期 setState 不必要
  Future<void> _loadTemplates() async {
    try {
      final tpls = await loadTemplates();
      _pubTpls = tpls;
    } catch (_) {
      _pubTpls = [XlsCfg()..name = '标准'];
    }
  }

  /// 出货按日聚合（按明细行日期；行日期缺省回退单据日期）——金额口径跟随 _roundTotals
  Map<String, double> _salesByDay() {
    final byDay = <String, double>{};
    for (final s in _sales) {
      final orderDate = _date(s['happened_at']);
      for (final it in ((s['items'] as List?) ?? []).cast<Map<String, dynamic>>()) {
        final id = '${it['happened_at'] ?? ''}';
        final d = id.length >= 10 ? id.substring(0, 10) : orderDate;
        final v = (it['amount'] as num?)?.toDouble() ?? 0;
        byDay[d] = (byDay[d] ?? 0) + (_roundTotals ? Money.round(v) : v);
      }
    }
    return byDay;
  }

  /// 该月每天销售额（1日→月末逐日，无数据日=0）——旬段模板实为按日展开，非段合计
  List<double> _salesByDayOfMonth() {
    final from = _fromCtrl.text.trim();
    final y = int.tryParse(from.length >= 7 ? from.substring(0, 4) : '') ?? DateTime.now().year;
    final m = int.tryParse(from.length >= 7 ? from.substring(5, 7) : '') ?? DateTime.now().month;
    final daysInMonth = DateTime(y, m + 1, 0).day;
    final arr = List<double>.filled(daysInMonth, 0);
    for (final s in _sales) {
      final orderDate = _date(s['happened_at']);
      for (final it in ((s['items'] as List?) ?? []).cast<Map<String, dynamic>>()) {
        final id = '${it['happened_at'] ?? ''}';
        final d = id.length >= 10 ? id.substring(0, 10) : orderDate;
        if (d.length < 10) continue;
        // 仅统计账期月份内的行（跨月账期忽略非本月行）
        final dy = int.tryParse(d.substring(0, 4)) ?? 0;
        final dm = int.tryParse(d.substring(5, 7)) ?? 0;
        if (dy != y || dm != m) continue;
        final day = int.tryParse(d.substring(8, 10)) ?? 1;
        if (day < 1 || day > daysInMonth) continue;
        final v = (it['amount'] as num?)?.toDouble() ?? 0;
        arr[day - 1] += _roundTotals ? Money.round(v) : v;
      }
    }
    return arr;
  }

  /// 旬段汇总表（Excel）：按实际日期逐日展开（1日、2日、…月末，每天一行日期+销售额，无数据日=0）+ 总计
  void _sheetPeriod(Sheet sheet, _XlsCfg cfg) {
    sheet.appendRow([TextCellValue('日期'), TextCellValue('销售额')]);
    final daily = _salesByDayOfMonth();
    double total = 0;
    for (var i = 0; i < daily.length; i++) {
      final v = daily[i];
      total += v;
      sheet.appendRow([TextCellValue('${i + 1}日'), TextCellValue('¥${v.toStringAsFixed(2)}')]);
    }
    sheet.appendRow([TextCellValue('总计'), TextCellValue('¥${total.toStringAsFixed(2)}')]);
  }

  /// 导出预览文本（按排版模式：逐行明细 / 按日汇总 / 按商品汇总）
  String _previewText(String mode, String clientName) {
    final buf = StringBuffer()
      ..writeln('客户：$clientName')
      ..writeln('账期：${_fromCtrl.text.trim()} 至 ${_toCtrl.text.trim()}');
    if (mode == 'daily') {
      buf.writeln('—— 按日汇总（销售总额）——');
      final byDay = _salesByDay();
      final days = byDay.keys.toList()..sort();
      for (final d in days.take(12)) {
        buf.writeln('$d  ¥${(byDay[d] ?? 0).toStringAsFixed(2)}');
      }
      if (days.length > 12) buf.writeln('… 共 ${days.length} 天');
      final total = byDay.values.fold<double>(0, (a, b) => a + b);
      buf.writeln('销售总额 ¥${total.toStringAsFixed(2)}');
    } else if (mode == 'item') {
      buf.writeln('—— 按商品汇总 ——');
      final agg = <String, double>{};
      for (final s in _sales) {
        for (final it in ((s['items'] as List?) ?? []).cast<Map<String, dynamic>>()) {
          final n = '${it['item_name'] ?? ''}';
          agg[n] = (agg[n] ?? 0) + ((it['amount'] as num?)?.toDouble() ?? 0);
        }
      }
      var shown = 0;
      for (final e in agg.entries) {
        if (shown >= 8) break;
        buf.writeln('${e.key}  ¥${e.value.toStringAsFixed(2)}');
        shown++;
      }
      final total = agg.values.fold<double>(0, (a, b) => a + b);
      buf.writeln('共 ${agg.length} 种商品 · 总额 ¥${total.toStringAsFixed(2)}');
    } else {
      buf.writeln('—— 出货明细（${_sales.length} 笔）——');
      var shown = 0;
      for (final s in _sales) {
        if (shown >= 8) break;
        final items = (s['items'] as List? ?? []).cast<Map<String, dynamic>>();
        final first = items.isEmpty ? '${s['note'] ?? ''}' : '${items.first['item_name']} 等 ${items.length} 项';
        buf.writeln('${_date(s['happened_at'])} $first ¥${((s['total'] as num?)?.toDouble() ?? 0).toStringAsFixed(2)}');
        shown++;
      }
      if (_sales.length > 8) buf.writeln('… 共 ${_sales.length} 笔');
      buf.writeln('收款 ${_payments.length} 笔 · 期末欠款 ¥${fmtByUnit(_debtEnd, _stmtUnit)}');
    }
    return buf.toString();
  }

  /// 模板统一渲染入口（组件 → 网格 → null；null 时用正文/结构化渲染）
  List<List<_GridCell>>? _templateRows(_XlsCfg cfg, String clientName) {
    if (cfg.comps.isNotEmpty) return _renderComps(cfg, clientName);
    if (cfg.grid.isNotEmpty) return _renderGrid(cfg, clientName);
    return null;
  }

  /// 网格/组件模板预览（Excel 式：变量替换后按对齐渲染，所见即所得）
  Widget _gridPreview(_XlsCfg cfg, String clientName) {
    final rows = _templateRows(cfg, clientName) ?? [];
    return SingleChildScrollView(
      child: Table(
        border: TableBorder.all(color: Colors.black26, width: 0.5),
        defaultColumnWidth: const IntrinsicColumnWidth(),
        children: [
          for (final row in rows)
            TableRow(children: [
              for (final c in row)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                  child: Text(c.text,
                      textAlign: _alignOf(c.align), style: const TextStyle(fontSize: 11)),
                ),
            ]),
        ],
      ),
    );
  }

  static TextAlign _alignOf(String a) =>
      a == 'center' ? TextAlign.center : (a == 'right' ? TextAlign.right : TextAlign.left);

  static IconData _alignIcon(String a) =>
      a == 'center' ? Icons.format_align_center : (a == 'right' ? Icons.format_align_right : Icons.format_align_left);

  /// Excel 式网格模板编辑器：行列可调、每格可放变量（{店铺}…{明细}、{1日}…{31日}）+ 对齐（左/中/右），实时预览
  Future<void> _gridEditorDialog(BuildContext ctx, _XlsCfg cfg, String clientName) async {
    if (cfg.grid.isEmpty) {
      cfg.grid = [
        [_GridCell('对账单', 'center'), _GridCell(), _GridCell()],
        [_GridCell('店铺：{店铺}'), _GridCell(), _GridCell()],
        [_GridCell('账期：{账期}'), _GridCell(), _GridCell()],
      ];
    }
    final ctrls = <String, TextEditingController>{};
    TextEditingController ctrlFor(int r, int c) =>
        ctrls.putIfAbsent('$r-$c', () => TextEditingController(text: cfg.grid[r][c].text));
    var focusR = 0, focusC = 0;
    final genVars = const ['店铺', '账期', '日期', '出货合计', '收款合计', '期末欠款', '出货笔数', '明细', '旬段表'];
    await showDialog<void>(
      context: ctx,
      builder: (dctx) => StatefulBuilder(
        builder: (dctx, setDlg) {
          final rows = cfg.grid.length;
          final cols = cfg.grid.isEmpty ? 0 : cfg.grid[0].length;
          // 补齐矩形（初始/加列后各行等列数）
          for (final r in cfg.grid) {
            while (r.length < cols) r.add(_GridCell());
          }
          void insertVar(String v) {
            final cell = cfg.grid[focusR][focusC];
            cell.text += v;
            ctrlFor(focusR, focusC).text = cell.text;
          }
          return AlertDialog(
            title: const Text('网格模板编辑'),
            scrollable: true,
            content: SizedBox(
              width: 620,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(spacing: 6, children: [
                    OutlinedButton.icon(
                        icon: const Icon(Icons.add, size: 14), label: const Text('加行'),
                        onPressed: () => setDlg(() => cfg.grid.add([for (var c = 0; c < cols; c++) _GridCell()]))),
                    OutlinedButton.icon(
                        icon: const Icon(Icons.remove, size: 14), label: const Text('删行'),
                        onPressed: rows > 1 ? () => setDlg(() => cfg.grid.removeLast()) : null),
                    OutlinedButton.icon(
                        icon: const Icon(Icons.playlist_add, size: 14), label: const Text('加列'),
                        onPressed: () => setDlg(() { for (final r in cfg.grid) r.add(_GridCell()); })),
                    OutlinedButton.icon(
                        icon: const Icon(Icons.playlist_remove, size: 14), label: const Text('删列'),
                        onPressed: cols > 1 ? () => setDlg(() { for (final r in cfg.grid) r.removeLast(); }) : null),
                    const SizedBox(width: 8),
                    Text('点击格子选中，再插入变量/切对齐', style: TextStyle(fontSize: 11, color: _c.textSub)),
                  ]),
                  const SizedBox(height: 6),
                  // 变量插入（通用 + 按日 1-31，插入到选中格）
                  Wrap(spacing: 4, runSpacing: 2, children: [
                    for (final v in genVars)
                      ActionChip(
                        label: Text('{$v}', style: const TextStyle(fontSize: 10)),
                        visualDensity: VisualDensity.compact,
                        onPressed: () => setDlg(() => insertVar('{$v}')),
                      ),
                    ActionChip(
                      label: const Text('{N日}', style: TextStyle(fontSize: 10)),
                      visualDensity: VisualDensity.compact,
                      onPressed: () async {
                        final day = await showDialog<int>(
                          context: dctx,
                          builder: (c3) => SimpleDialog(
                            title: const Text('插入日期变量（该日销售额）'),
                            children: [
                              for (var d = 1; d <= 31; d++)
                                SimpleDialogOption(
                                  onPressed: () => Navigator.pop(c3, d),
                                  child: Text('{$d日}', style: const TextStyle(fontSize: 13)),
                                ),
                            ],
                          ),
                        );
                        if (day != null && day >= 1) setDlg(() => insertVar('{$day日}'));
                      },
                    ),
                    OutlinedButton.icon(
                        icon: const Icon(Icons.visibility_outlined, size: 14), label: const Text('预览'),
                        onPressed: () => showDialog<void>(
                            context: dctx,
                            builder: (c3) => AlertDialog(
                                title: Text('预览：${cfg.name}'),
                                content: SizedBox(width: 580, child: _gridPreview(cfg, clientName)),
                                actions: [TextButton(onPressed: () => Navigator.pop(c3), child: const Text('关闭'))]))),
                  ]),
                  const SizedBox(height: 8),
                  // 网格编辑表格：每格输入 + 对齐切换（点击格子选中后插入变量）
                  SingleChildScrollView(
                    child: Table(
                      border: TableBorder.all(color: Colors.black26, width: 0.5),
                      defaultColumnWidth: const IntrinsicColumnWidth(),
                      children: [
                        for (var r = 0; r < rows; r++)
                          TableRow(children: [
                            for (var c = 0; c < cfg.grid[r].length; c++)
                              Padding(
                                padding: const EdgeInsets.all(2),
                                child: TextField(
                                  key: ValueKey('g-$r-$c'),
                                  controller: ctrlFor(r, c),
                                  style: const TextStyle(fontSize: 12),
                                  onTap: () => setDlg(() { focusR = r; focusC = c; }),
                                  onChanged: (v) => cfg.grid[r][c].text = v,
                                  decoration: InputDecoration(
                                    isDense: true,
                                    contentPadding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                                    border: const OutlineInputBorder(),
                                    suffixIcon: IconButton(
                                      iconSize: 14,
                                      padding: EdgeInsets.zero,
                                      tooltip: '切换对齐（左/中/右）',
                                      icon: Icon(_alignIcon(cfg.grid[r][c].align), size: 14, color: _c.primary),
                                      onPressed: () => setDlg(() {
                                        cfg.grid[r][c].align = cfg.grid[r][c].align == 'left'
                                            ? 'center'
                                            : (cfg.grid[r][c].align == 'center' ? 'right' : 'left');
                                      }),
                                    ),
                                  ),
                                ),
                              ),
                          ]),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(dctx), child: const Text('完成')),
            ],
          );
        },
      ),
    );
  }

  /// 组件式模板编辑器：添加/排序/配置组件（title/fields/stats/days/detail/text）+ 实时预览
  Future<void> _compEditorDialog(BuildContext ctx, _XlsCfg cfg, String clientName) async {
    const typeNames = <String, String>{
      'title': '标题', 'fields': '信息字段', 'stats': '统计',
      'days': '按日金额表（1-31）', 'detail': '出货明细', 'text': '自定义文本',
    };
    if (cfg.comps.isEmpty) {
      cfg.comps = [
        _TmplComp(type: 'title', text: '对账单', align: 'center'),
        _TmplComp(type: 'fields'),
        _TmplComp(type: 'days'),
      ];
    }
    await showDialog<void>(
      context: ctx,
      builder: (dctx) => StatefulBuilder(
        builder: (dctx, setDlg) {
          void move(int i, int delta) {
            final ni = i + delta;
            if (ni < 0 || ni >= cfg.comps.length) return;
            final t = cfg.comps.removeAt(i);
            cfg.comps.insert(ni, t);
          }
          Future<void> addComp() async {
            final type = await showDialog<String>(
              context: dctx,
              builder: (c3) => SimpleDialog(
                title: const Text('添加组件'),
                children: [
                  for (final e in typeNames.entries)
                    SimpleDialogOption(
                      onPressed: () => Navigator.pop(c3, e.key),
                      child: Text(e.value, style: const TextStyle(fontSize: 14)),
                    ),
                ],
              ),
            );
            if (type == null) return;
            setDlg(() => cfg.comps.add(_TmplComp(type: type)));
          }
          Future<void> config(int i) async {
            final c = cfg.comps[i];
            final textCtrl = TextEditingController(text: c.text);
            var align = c.align;
            await showDialog<void>(
              context: dctx,
              builder: (c4) => StatefulBuilder(
                builder: (c4, setC) => AlertDialog(
                  title: Text('配置：${typeNames[c.type] ?? c.type}'),
                  content: Column(mainAxisSize: MainAxisSize.min, children: [
                    if (c.type == 'text' || c.type == 'title')
                      TextField(
                        controller: textCtrl,
                        maxLines: 3,
                        decoration: const InputDecoration(labelText: '内容（可含变量 {店铺}{明细}{1日}…）'),
                      ),
                    Wrap(spacing: 4, children: [
                      for (final a in const ['left', 'center', 'right'])
                        ChoiceChip(
                          label: Text(a == 'left' ? '左' : a == 'center' ? '中' : '右'),
                          selected: align == a,
                          onSelected: (_) => setC(() => align = a),
                        ),
                    ]),
                  ]),
                  actions: [
                    TextButton(onPressed: () => Navigator.pop(c4), child: const Text('取消')),
                    FilledButton(
                      onPressed: () {
                        c.text = textCtrl.text;
                        c.align = align;
                        Navigator.pop(c4);
                      },
                      child: const Text('保存'),
                    ),
                  ],
                ),
              ),
            );
            setDlg(() {});
          }
          return AlertDialog(
            title: const Text('组件模板编辑'),
            scrollable: true,
            content: SizedBox(
              width: 430,
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                Wrap(spacing: 6, runSpacing: 4, children: [
                  OutlinedButton.icon(icon: const Icon(Icons.add, size: 16), label: const Text('添加组件'), onPressed: addComp),
                  OutlinedButton.icon(
                      icon: const Icon(Icons.visibility_outlined, size: 16), label: const Text('预览'),
                      onPressed: () => showDialog<void>(
                          context: dctx,
                          builder: (c3) => AlertDialog(
                              title: Text('预览：${cfg.name}'),
                              content: SizedBox(width: 580, child: _gridPreview(cfg, clientName)),
                              actions: [TextButton(onPressed: () => Navigator.pop(c3), child: const Text('关闭'))]))),
                  const SizedBox(width: 4),
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Text('组件按顺序渲染：点条目配置、↑↓排序、×删除', style: TextStyle(fontSize: 11, color: _c.textSub)),
                  ),
                ]),
                const SizedBox(height: 4),
                for (var i = 0; i < cfg.comps.length; i++)
                  Container(
                    margin: const EdgeInsets.only(bottom: 6),
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                        color: _c.card, borderRadius: BorderRadius.circular(10), border: Border.all(color: _c.divider)),
                    child: Row(children: [
                      Expanded(
                        child: InkWell(
                          onTap: () => config(i),
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Text('${i + 1}. ${typeNames[cfg.comps[i].type] ?? cfg.comps[i].type}',
                                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: _c.textMain)),
                            if (cfg.comps[i].text.isNotEmpty)
                              Text('${cfg.comps[i].text}', maxLines: 1, overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 11, color: _c.textSub)),
                          ]),
                        ),
                      ),
                      IconButton(iconSize: 18, icon: const Icon(Icons.arrow_upward), onPressed: () => setDlg(() => move(i, -1))),
                      IconButton(iconSize: 18, icon: const Icon(Icons.arrow_downward), onPressed: () => setDlg(() => move(i, 1))),
                      IconButton(iconSize: 18, icon: const Icon(Icons.close), onPressed: () => setDlg(() => cfg.comps.removeAt(i))),
                    ]),
                  ),
              ]),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(dctx), child: const Text('完成')),
            ],
          );
        },
      ),
    );
  }

/// 版式预览（所见即所得）：标题居中 + 表头信息行 + 明细表格 + 总计——与导出/打印同源排版
  Widget _previewTable(_XlsCfg cfg, String clientName) {
    final infoRows = <String>[
      if (cfg.headClient) '客户：$clientName',
      if (cfg.headPeriod) '账期：${_fromCtrl.text.trim()} 至 ${_toCtrl.text.trim()}',
      if (cfg.headSaleTotal) '出货合计：¥${_saleTotal.toStringAsFixed(2)}（${_sales.length} 笔）',
      if (cfg.headSaleTotal && _returnTotal < 0) '退货合计：-¥${(-_returnTotal).toStringAsFixed(2)}',
      if (cfg.headPayTotal) '收款合计：¥${_payTotal.toStringAsFixed(2)}（${_payments.length} 笔）',
      if (cfg.headDebt) '期末欠款：¥${fmtByUnit(_debtEnd, _stmtUnit)}',
    ];
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Center(
            child: Text(cfg.title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
          ),
          const SizedBox(height: 6),
          for (final r in infoRows) Text(r, style: const TextStyle(fontSize: 12)),
          if (infoRows.isNotEmpty) const SizedBox(height: 8),
          _previewTableBody(cfg),
        ],
      ),
    );
  }

  /// 明细表格主体（按模板模式）：逐行明细 / 按日汇总 / 按商品汇总 / 旬段汇总
  Widget _previewTableBody(_XlsCfg cfg) {
    final textStyle = const TextStyle(fontSize: 11);
    final headStyle = const TextStyle(fontSize: 11, fontWeight: FontWeight.w700);
    TableRow row(List<String> cells, {bool head = false}) => TableRow(
          children: [
            for (final t in cells)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                child: Text(t, style: head ? headStyle : textStyle),
              ),
          ],
        );
    final rows = <TableRow>[];
    if (cfg.mode == 'period') {
      // 按实际日期逐日展开（1日、2日…月末，每天一行，无数据日=0）
      rows.add(row(['日期', '销售额'], head: true));
      final daily = _salesByDayOfMonth();
      double total = 0;
      for (var i = 0; i < daily.length; i++) {
        final v = daily[i];
        total += v;
        rows.add(row(['${i + 1}日', '¥${v.toStringAsFixed(2)}']));
      }
      rows.add(row(['总计', '¥${total.toStringAsFixed(2)}']));
    } else if (cfg.mode == 'daily') {
      rows.add(row(['日期', '金额'], head: true));
      final byDay = _salesByDay();
      final days = byDay.keys.toList()..sort();
      var shown = 0;
      for (final d in days) {
        if (shown >= 14) break;
        rows.add(row([d, '¥${(byDay[d] ?? 0).toStringAsFixed(2)}']));
        shown++;
      }
      if (days.length > 14) rows.add(row(['… 共 ${days.length} 天', '']));
      rows.add(row(['销售总额', '¥${byDay.values.fold<double>(0, (a, b) => a + b).toStringAsFixed(2)}']));
    } else if (cfg.mode == 'item') {
      rows.add(row([if (cfg.colItem) '商品', if (cfg.colQty) '数量', if (cfg.colAmount) '金额'], head: true));
      final agg = <String, ({double qty, double amount})>{};
      for (final s in _sales) {
        for (final it in ((s['items'] as List?) ?? []).cast<Map<String, dynamic>>()) {
          final name = '${it['item_name'] ?? ''}';
          final prev = agg[name] ?? (qty: 0, amount: 0);
          final v = (it['amount'] as num?)?.toDouble() ?? 0;
          agg[name] = (
            qty: prev.qty + ((it['quantity'] as num?)?.toDouble() ?? 0),
            amount: prev.amount + (_roundTotals ? Money.round(v) : v),
          );
        }
      }
      var shown = 0;
      for (final e in agg.entries) {
        if (shown >= 14) break;
        rows.add(row([
          if (cfg.colItem) e.key,
          if (cfg.colQty) e.value.qty.toStringAsFixed(1),
          if (cfg.colAmount) '¥${e.value.amount.toStringAsFixed(2)}',
        ]));
        shown++;
      }
      if (agg.length > 14) rows.add(row(['… 共 ${agg.length} 种商品', '', '']));
      rows.add(row([
        if (cfg.colItem) '合计',
        if (cfg.colQty) '',
        if (cfg.colAmount) '¥${agg.values.fold<double>(0, (a, b) => a + b.amount).toStringAsFixed(2)}',
      ]));
    } else {
      final cols = _detailCols(cfg);
      rows.add(row(cols, head: true));
      var shown = 0;
      for (final s in _sales) {
        if (shown >= 10) break;
        final orderDate = _date(s['happened_at']);
        final items = (s['items'] as List? ?? []).cast<Map<String, dynamic>>();
        if (items.isEmpty) {
          rows.add(row([
            if (cfg.colDate) orderDate,
            if (cfg.colItem) '${s['note'] ?? ''}',
            if (cfg.colQty) '',
            if (cfg.colPrice) '',
            if (cfg.colAmount) '¥${((s['total'] as num?)?.toDouble() ?? 0).toStringAsFixed(2)}',
          ]));
          shown++;
        }
        for (final it in items) {
          if (shown >= 10) break;
          final id = '${it['happened_at'] ?? ''}';
          final d = id.length >= 10 ? id.substring(0, 10) : orderDate;
          rows.add(row([
            if (cfg.colDate) d,
            if (cfg.colItem) '${it['item_name']}',
            if (cfg.colQty) '${it['quantity']}${it['unit']}',
            if (cfg.colPrice) '¥${((it['sale_price'] as num?)?.toDouble() ?? 0).toStringAsFixed(2)}',
            if (cfg.colAmount) '¥${((it['amount'] as num?)?.toDouble() ?? 0).toStringAsFixed(2)}',
          ]));
          shown++;
        }
      }
      if (_sales.length > 10) rows.add(row(['… 共 ${_sales.length} 笔出货', '', '', '', '']));
      rows.add(row(['收款 ${_payments.length} 笔 · 期末欠款 ¥${fmtByUnit(_debtEnd, _stmtUnit)}', '', '', '', '']));
    }
    return Table(
      border: TableBorder.all(color: Colors.black26, width: 0.5),
      defaultColumnWidth: const IntrinsicColumnWidth(),
      children: rows,
    );
  }

  /// 模板正文变量渲染（预览/导出/打印三端同源数据）：
  /// 单文本变量替换（正文/网格共用）：{店铺}{账期}{日期}{出货合计}{收款合计}{期末欠款}{出货笔数} + {1日}…{31日}按日
  String _replaceVars(String text, String clientName) {
    final now = DateTime.now();
    final today = '${now.year}年${now.month}月${now.day}日';
    var line = text
        .replaceAll('{店铺}', clientName)
        .replaceAll('{账期}', '${_fromCtrl.text.trim()} 至 ${_toCtrl.text.trim()}')
        .replaceAll('{日期}', today)
        .replaceAll('{出货合计}', '¥${_saleTotal.toStringAsFixed(2)}')
        .replaceAll('{退货合计}', _returnTotal < 0 ? '-¥${(-_returnTotal).toStringAsFixed(2)}' : '¥0.00')
        .replaceAll('{收款合计}', '¥${_payTotal.toStringAsFixed(2)}')
        .replaceAll('{期末欠款}', '¥${fmtByUnit(_debtEnd, _stmtUnit)}')
        .replaceAll('{出货笔数}', '${_sales.length}');
    final daily = _salesByDayOfMonth();
    for (var d = 1; d <= daily.length; d++) {
      line = line.replaceAll('{$d日}', '¥${daily[d - 1].toStringAsFixed(2)}');
    }
    return line;
  }

  /// 渲染网格模板（Excel 式：每格变量替换 + 对齐）——预览/导出/打印同源
  List<List<_GridCell>> _renderGrid(_XlsCfg cfg, String clientName) {
    return [
      for (final row in cfg.grid)
        [for (final c in row) _GridCell(_replaceVars(c.text, clientName), c.align)],
    ];
  }

  /// 渲染组件式模板（每个组件展开为表格行块；预览/导出/打印同源）
  List<List<_GridCell>> _renderComps(_XlsCfg cfg, String clientName) {
    final now = DateTime.now();
    final today = '${now.year}年${now.month}月${now.day}日';
    final rows = <List<_GridCell>>[];
    final daily = _salesByDayOfMonth();
    for (final c in cfg.comps) {
      switch (c.type) {
        case 'title':
          rows.add([_GridCell(_replaceVars(c.text.isEmpty ? '对账单' : c.text, clientName), c.align)]);
          break;
        case 'fields':
          rows.add([_GridCell('店铺：$clientName', 'left')]);
          rows.add([_GridCell('账期：${_fromCtrl.text.trim()} 至 ${_toCtrl.text.trim()}', 'left')]);
          rows.add([_GridCell('日期：$today', 'left')]);
          break;
        case 'stats':
          rows.add([
            _GridCell('出货合计\n¥${_saleTotal.toStringAsFixed(2)}', 'center'),
            _GridCell('收款合计\n¥${_payTotal.toStringAsFixed(2)}', 'center'),
            _GridCell('期末欠款\n¥${fmtByUnit(_debtEnd, _stmtUnit)}', 'center'),
          ]);
          break;
        case 'days':
          rows.add([_GridCell('日期', 'center'), _GridCell('销售额', 'center')]);
          double total = 0;
          for (var i = 0; i < daily.length; i++) {
            final v = daily[i];
            total += v;
            rows.add([_GridCell('${i + 1}日', 'left'), _GridCell('¥${v.toStringAsFixed(2)}', 'right')]);
          }
          rows.add([_GridCell('总计', 'right'), _GridCell('¥${total.toStringAsFixed(2)}', 'right')]);
          break;
        case 'detail':
          rows.add([_GridCell('日期', 'center'), _GridCell('商品', 'center'), _GridCell('数量', 'center'), _GridCell('金额', 'center')]);
          for (final s in _sales) {
            final orderDate = _date(s['happened_at']);
            final items = ((s['items'] as List?) ?? []).cast<Map<String, dynamic>>();
            if (items.isEmpty) {
              rows.add([
                _GridCell(orderDate, 'left'),
                _GridCell('${s['note'] ?? '（无明细）'}', 'left'),
                _GridCell('', 'left'),
                _GridCell('¥${((s['total'] as num?)?.toDouble() ?? 0).toStringAsFixed(2)}', 'right'),
              ]);
              continue;
            }
            for (final it in items) {
              final id = '${it['happened_at'] ?? ''}';
              final d = id.length >= 10 ? id.substring(0, 10) : orderDate;
              rows.add([
                _GridCell(d, 'left'),
                _GridCell('${it['item_name'] ?? ''}', 'left'),
                _GridCell('${it['quantity'] ?? ''}${it['unit'] ?? ''}', 'center'),
                _GridCell('¥${((it['amount'] as num?)?.toDouble() ?? 0).toStringAsFixed(2)}', 'right'),
              ]);
            }
          }
          break;
        default: // text：自定义文本（可含变量、可换行）
          for (final ln in _replaceVars(c.text, clientName).split('\n')) {
            rows.add([_GridCell(ln, c.align)]);
          }
      }
    }
    return rows;
  }

  /// 变量：{店铺}{账期}{日期}{出货合计}{收款合计}{期末欠款}{出货笔数}{明细}{旬段表}{1日}…{31日}
  /// 返回渲染后的逐行文本；{明细} 每件商品一行、{旬段表} 逐日汇总文本。
  List<String> _renderContentLines(String content, String clientName) {
    final out = <String>[];
    for (final raw in content.split('\n')) {
      var line = _replaceVars(raw, clientName);
      if (line.contains('{明细}')) {
        final items = _detailLines();
        line = line.replaceAll('{明细}',
            items.isEmpty ? '（本期无出货明细）' : items.join('\n'));
      }
      if (line.contains('{旬段表}')) {
        // 按实际日期逐日展开：1日 ¥x、2日 ¥y …（无数据日=0），末行总计
        final daily = _salesByDayOfMonth();
        double total = 0;
        final parts = <String>[];
        for (var i = 0; i < daily.length; i++) {
          total += daily[i];
          if (daily[i] != 0 || parts.isEmpty) {
            parts.add('${i + 1}日 ¥${daily[i].toStringAsFixed(2)}');
          }
        }
        parts.add('总计 ¥${total.toStringAsFixed(2)}');
        line = line.replaceAll('{旬段表}', parts.join('、'));
      }
      out.add(line);
    }
    return out;
  }

  /// 出货明细行（每件商品一行：日期 商品 数量单位 金额；无明细的单据补备注/占位）——{明细} 变量展开数据源
  List<String> _detailLines() {
    final out = <String>[];
    for (final s in _sales) {
      final orderDate = _date(s['happened_at']);
      final items = ((s['items'] as List?) ?? []).cast<Map<String, dynamic>>();
      if (items.isEmpty) {
        final note = '${s['note'] ?? ''}'.trim();
        out.add('$orderDate ${note.isEmpty ? '（无明细）' : note} '
            '¥${((s['total'] as num?)?.toDouble() ?? 0).toStringAsFixed(2)}');
        continue;
      }
      for (final it in items) {
        final id = '${it['happened_at'] ?? ''}';
        final d = id.length >= 10 ? id.substring(0, 10) : orderDate;
        out.add('$d ${it['item_name']} ${it['quantity']}${it['unit']} '
            '¥${((it['amount'] as num?)?.toDouble() ?? 0).toStringAsFixed(2)}');
      }
    }
    return out;
  }

  /// 我的分享管理：列出历史分享链接（含到期/已过期），可随时取消（删除）
  Future<void> _manageShares() async {
    List<Map<String, dynamic>> shares = [];
    try {
      final d = await Api.instance.get('/share');
      shares = ((d['shares'] as List?) ?? []).cast<Map<String, dynamic>>();
    } catch (e) {
      toast(context, '获取分享列表失败：${e.toString().replaceFirst('Exception: ', '')}');
      return;
    }
    if (!mounted) return;
    String fmtExp(String? e) {
      if (e == null) return '永久有效';
      final d = DateTime.tryParse(e);
      return d == null ? '未知' : '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')} 到期';
    }

    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('我的分享（可取消）'),
        content: SizedBox(
          width: double.maxFinite,
          height: 340,
          child: shares.isEmpty
              ? Center(child: Text('暂无分享记录', style: TextStyle(color: _c.textSub)))
              : ListView(
                  children: [
                    for (final s in shares)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '${s['expired'] == true ? '已过期 · ' : ''}${fmtExp('${s['expires_at']}')}',
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                      color: s['expired'] == true
                                          ? _c.textSub
                                          : null,
                                    ),
                                  ),
                                  Text('${s['url']}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 11, color: _c.textSub)),
                                ],
                              ),
                            ),
                            IconButton(
                              tooltip: '复制链接',
                              icon: const Icon(Icons.copy_outlined, size: 18),
                              onPressed: () async {
                                await Clipboard.setData(ClipboardData(text: '${s['url']}'));
                                toast(ctx, '链接已复制');
                              },
                            ),
                            if (s['expired'] != true)
                              IconButton(
                                tooltip: '延期',
                                icon: Icon(Icons.update_outlined, size: 18, color: _c.primary),
                                onPressed: () async {
                                  const opts = [('+3 天', 3), ('+7 天', 7), ('+30 天', 30), ('永久', 0)];
                                  final sel = await showDialog<String>(
                                    context: ctx,
                                    builder: (dctx) => SimpleDialog(
                                      title: const Text('延长分享有效期'),
                                      children: [
                                        for (final o in opts)
                                          SimpleDialogOption(
                                            onPressed: () => Navigator.pop(dctx, '${o.$2}'),
                                            child: Text(o.$1, style: const TextStyle(fontSize: 15)),
                                          ),
                                      ],
                                    ),
                                  );
                                  if (sel == null) return;
                                  try {
                                    final body = sel == '0'
                                        ? {'permanent': true}
                                        : {'extend_days': int.parse(sel)};
                                    await Api.instance.patch('/share/${s['token']}', body);
                                    toast(ctx, '已延期');
                                    if (ctx.mounted) Navigator.pop(ctx);
                                    _manageShares();
                                  } catch (e) {
                                    toast(ctx, '延期失败：${e.toString().replaceFirst('Exception: ', '')}');
                                  }
                                },
                              ),
                            IconButton(
                              tooltip: '取消分享',
                              icon: Icon(Icons.delete_outline, size: 18, color: _c.danger),
                              onPressed: () async {
                                try {
                                  await Api.instance.delete('/share/${s['token']}');
                                  toast(ctx, '已取消该分享');
                                  if (ctx.mounted) Navigator.pop(ctx);
                                  _manageShares();
                                } catch (e) {
                                  toast(ctx, '取消失败：${e.toString().replaceFirst('Exception: ', '')}');
                                }
                              },
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
        ),
        actions: [
          FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
        ],
      ),
    );
  }

  /// 生成可分享的对账单页面链接（可选失效时间：3 天 / 7 天 / 1 个月 / 永久）
  Future<void> _share() async {
    if (!_loaded) {
      toast(context, '请先生成对账单');
      return;
    }
    const ttlOptions = [('3 天', 72), ('7 天', 168), ('1 个月', 720), ('永久', 0)];
    final sel = await showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('分享对账单（设置失效时间）'),
        children: [
          for (final o in ttlOptions)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, '${o.$2}'),
              child: Text(o.$1, style: const TextStyle(fontSize: 15)),
            ),
        ],
      ),
    );
    if (sel == null) return;
    final clientName = _clients.where((c) => '${c['id']}' == _clientId).map((c) => '${c['name']}').firstOrNull ?? '全部店铺';
    final payload = jsonEncode({
      'client': clientName,
      'from': _fromCtrl.text.trim(),
      'to': _toCtrl.text.trim(),
      'debt': _debtEnd,
      // 出货合计/退货合计（分享页按此展示；旧版本分享页不认这两个字段则回退明细净额）
      'sale_gross': _saleTotal,
      'sale_returns': _returnTotal < 0 ? -_returnTotal : 0,
      'sales': _sales.map((s) {
        final items = (s['items'] as List? ?? []).cast<Map<String, dynamic>>();
        return {
          'date': _date(s['happened_at']),
          'name': s['client_name'] ?? clientName,
          'items': items.map((it) {
            final q = (it['quantity'] as num?)?.toDouble() ?? 0;
            final qText = q == q.roundToDouble() ? '${q.abs().toInt()}' : '${q.abs()}';
            return '${it['item_name']} ${q < 0 ? '退货 ' : '×'}$qText${it['unit']}';
          }).join('、'),
          'amount': s['total'],
        };
      }).toList(),
      'payments': _payments.map((p) => {
            'date': _date(p['happened_at']),
            'method': p['method'] ?? '',
            'amount': p['amount'],
            'waived': p['waived'] ?? 0,
          }).toList(),
    });
    try {
      final d = await Api.instance.post('/share', {'payload': payload, 'ttl_hours': int.parse(sel)});
      final url = '${d['url'] ?? ''}';
      if (!mounted) return;
      final action = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('分享链接已生成'),
          content: Text('对方用浏览器打开即可查看对账单：\n\n$url\n\n链接在选定时间后自动失效。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, 'copy'), child: const Text('复制链接')),
            FilledButton(onPressed: () => Navigator.pop(ctx, 'ok'), child: const Text('好')),
          ],
        ),
      );
      if (action == 'copy') {
        await Clipboard.setData(ClipboardData(text: url));
        toast(context, '链接已复制');
      }
    } catch (e) {
      toast(context, '生成分享失败：${e.toString().replaceFirst('Exception: ', '')}');
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = _c;
    return Scaffold(
      appBar: AppBar(
        flexibleSpace: appBarBackground(context), // 顶部露出主题背景（无标题文字）
        actions: [
          IconButton(
            tooltip: '我的分享',
            icon: const Icon(Icons.link_outlined),
            onPressed: _manageShares,
          ),
          IconButton(
            tooltip: '分享对账单',
            icon: const Icon(Icons.share_outlined),
            onPressed: _share,
          ),
        ],
      ),
      body: Stack(
        children: [
          Positioned.fill(child: themePageBackground(context)),
          ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  DropdownButtonFormField<String?>(
                    initialValue: _clientId,
                    decoration: const InputDecoration(labelText: '店铺'),
                    items: [
                      const DropdownMenuItem<String?>(value: null, child: Text('全部店铺')),
                      ..._clients
                          .map((c) => DropdownMenuItem<String?>(
                              value: '${c['id']}', child: Text('${c['name']}')))
                          .toList(),
                    ],
                    onChanged: (v) {
                      setState(() => _clientId = v);
                      _load(); // 切换店铺立即按新店铺重新拉取
                    },
                  ),
                  const SizedBox(height: 12),
                  SegmentedButton<String>(
                    segments: [
                      const ButtonSegment(value: 'month', label: Text('本月')),
                      const ButtonSegment(value: 'last', label: Text('上月')),
                      if (_msd > 1) ...[
                        const ButtonSegment(value: 'cycle', label: Text('账期本期')),
                        const ButtonSegment(value: 'cycleLast', label: Text('账期上期')),
                      ],
                      const ButtonSegment(value: 'custom', label: Text('自定义')),
                    ],
                    selected: {_period},
                    onSelectionChanged: (s) => _applyPeriod(s.first),
                  ),
                  const SizedBox(height: 12),
                  // 账期（自定义时）：日期选择器竖排，避免并排截断日期
                  DateField(
                    controller: _fromCtrl,
                    label: '开始日期',
                    lastDate: DateTime(DateTime.now().year + 5, 12, 31),
                  ),
                  const SizedBox(height: 8),
                  DateField(
                    controller: _toCtrl,
                    label: '结束日期',
                    lastDate: DateTime(DateTime.now().year + 5, 12, 31),
                  ),
                  const SizedBox(height: 12),
                  FilledButton(
                    style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(46)),
                    onPressed: _loading ? null : _load,
                    child: Text(_loading ? '生成中…' : '生成对账单'),
                  ),
                ],
              ),
            ),
          ),
          if (_loaded) ...[
            // 合计口径已移除（用户"去掉吧，全部按照上边设置的来"）：统一按金额舍入口径（逐笔舍入）
            // 成品对账单（开箱即用）：样式 chips 切换 → 下方直接渲染模板成品，导出/打印同源
            const SizedBox(height: 12),
            const Text('对账单样式', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 15)),
            const SizedBox(height: 6),
            Wrap(spacing: 6, runSpacing: 4, children: [
              for (final t in _pubTpls.isEmpty ? [XlsCfg()..name = '标准'] : _pubTpls)
                ChoiceChip(
                  label: Text(t.name, style: const TextStyle(fontSize: 12)),
                  selected: t.name == _selTplName,
                  onSelected: (_) {
                    setState(() => _selTplName = t.name);
                    // 手动切换的样式在此持久化（下次进入沿用；与模板管理页选中名同键）
                    SharedPreferences.getInstance().then((p) => p.setString('taozhu_stmt_xls_name', t.name));
                  },
                ),
            ]),
            // 排版工具条（可视化，无需写代码）：标题对齐 + 字号
            const SizedBox(height: 6),
            Wrap(spacing: 6, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
              Text('标题：', style: TextStyle(fontSize: 12, color: c.textSub)),
              SegmentedButton<String>(
                style: ButtonStyle(
                  visualDensity: VisualDensity.compact,
                  textStyle: WidgetStateProperty.all(const TextStyle(fontSize: 12)),
                ),
                segments: const [
                  ButtonSegment(value: 'left', label: Text('左对齐')),
                  ButtonSegment(value: 'center', label: Text('居中')),
                  ButtonSegment(value: 'right', label: Text('右对齐')),
                ],
                selected: {_tplTitleAlign},
                onSelectionChanged: (s) => setState(() => _tplTitleAlign = s.first),
              ),
              const SizedBox(width: 8),
              Text('字号：', style: TextStyle(fontSize: 12, color: c.textSub)),
              SegmentedButton<double>(
                style: ButtonStyle(
                  visualDensity: VisualDensity.compact,
                  textStyle: WidgetStateProperty.all(const TextStyle(fontSize: 12)),
                ),
                segments: const [
                  ButtonSegment(value: 10, label: Text('小')),
                  ButtonSegment(value: 12, label: Text('中')),
                  ButtonSegment(value: 14, label: Text('大')),
                ],
                selected: {_tplFontSize},
                onSelectionChanged: (s) => setState(() => _tplFontSize = s.first),
              ),
            ]),
            const SizedBox(height: 10),
            Card(
              elevation: 0,
              color: c.card,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: BorderSide(color: c.divider),
              ),
              clipBehavior: Clip.antiAlias,
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: _renderTplSafe(fontSize: _tplFontSize),
              ),
            ),
            if (_pubTpls.any((t) => t.name != _selTplName && t.name == '模板设置'))
              Text('样式不足？请在下方「自定义模板」微调', style: TextStyle(fontSize: 11, color: c.textSub)),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(child: _statCard('出货合计', '${fmtMoney(_saleTotal)}', c.danger)),
                const SizedBox(width: 12),
                Expanded(child: _statCard('收款合计（实收）', '${fmtMoney(_payTotal)}', c.success)),
              ],
            ),
            if (_returnTotal < 0) ...[
              const SizedBox(height: 12),
              _statCard('退货合计', '-${fmtMoney(-_returnTotal)}', c.warning),
            ],
            if (_waivedTotal > 0) ...[
              const SizedBox(height: 12),
              _statCard('减免合计（平账）', '${fmtMoney(_waivedTotal)}', c.warning),
            ],
            const SizedBox(height: 12),
            _statCard('期末欠款（累计）', '${fmtByUnit(_debtEnd, _stmtUnit)}',
                _debtEnd > 0 ? c.danger : c.success),
            const SizedBox(height: 12),
            // 出货/收款明细已移除：对账单聚焦统计 + 成品预览，逐笔明细通过模板 {明细} 变量/导出查看
            // （用户"有必要显示出货明细和收款明细吗"——不需要，删掉主视图两栏）
            const SizedBox(height: 8),
            // 导出 Excel（选模板 → 预览 → 导出；模板自定义在「模板设置」）
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                minimumSize: const Size.fromHeight(46),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
              onPressed: _exportTpl,
              icon: const Icon(Icons.table_chart_outlined, size: 18),
              label: const Text('导出 Excel'),
            ),
            const SizedBox(height: 8),
            // 模板设置（独立页：组件/网格/正文模板新增、编辑、排序、预览）
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                minimumSize: const Size.fromHeight(46),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
              onPressed: () async {
                // 从模板设置返回后重载模板列表（用户"模板设置恢复默认了外面还是旧的"——
                // 此前 push 不 await，返回后 _pubTpls 未刷新）
                await Navigator.of(context)
                    .push(MaterialPageRoute(builder: (_) => const StatementTemplatePage()));
                if (!mounted) return;
                final tpls = await loadTemplates();
                setState(() => _pubTpls = tpls);
                _load();
              },
              icon: const Icon(Icons.widgets_outlined, size: 18),
              label: const Text('模板设置'),
            ),
            const SizedBox(height: 8),
            // 打印（按当前模板：逐单明细/每日汇总/旬段汇总 → 服务端渲染）
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                minimumSize: const Size.fromHeight(46),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
              onPressed: _printCurrent,
              icon: const Icon(Icons.print_outlined, size: 18),
              label: const Text('图片打印（按当前模板）'),
            ),
          ],
        ],
      ),
        ],
      ),
    );
  }

  /// 按当前样式图片打印（对账单统一打印入口）：**widget 全量渲染对账单表格 → RepaintBoundary 截图 PNG**——
  /// 所见即所得且全量完整（预览是虚拟化表格只画视口，截屏残缺——用户"图片不完整，只有一部分"；
  /// 屏幕外全量尺寸渲染无此限制，文字走 widget 渲染中文正常）；Web 新窗口打开图片（浏览器可直接打印/右键保存），
  /// 原生端保存图片用看图软件打印。
  Future<void> _printCurrent() async {
    if (!_loaded) {
      toast(context, '请先生成对账单');
      return;
    }
    try {
      final rows = _currentRows();
      if (rows.isEmpty || !rows.any((r) => r.any((c) => c.text.trim().isNotEmpty))) {
        toast(context, '暂无可用模板内容，请到「模板设置」选择或创建模板');
        return;
      }
      final bytes = await _renderStmtImageByWidget(rows, orientation: _curPubTpl.orientation);
      final clientName = clientNameForTpl.isEmpty ? '全部店铺' : clientNameForTpl;
      // 文件名带账期月份（用户"店铺几月份账单"——原只到店铺名）
      final from = _fromCtrl.text.trim();
      final ym = RegExp(r'^(\d{4})-(\d{2})').firstMatch(from);
      final ymText = ym != null ? '${ym.group(1)}年${int.parse(ym.group(2)!)}月' : '';
      final name = '${clientName.replaceAll(' ', '')}$ymText账单.png';
      if (kIsWeb) {
        // Web：新窗口打开 PNG（浏览器可打印/右键保存；比隐藏 iframe 自动打印稳定——用户反馈打印弹不出来）
        openPrintImageBytes(bytes);
        return;
      }
      // 原生端：保存图片（系统分享面板）→ 用看图软件打开即可打印（平台无直接打印 API）
      await saveBytes(bytes, name, 'image/png', '对账单图片（用看图软件打开可打印）');
      toast(context, '对账单图片已生成，用看图软件打开即可打印');
    } catch (e) {
      toast(context, '对账单图片生成失败：${e.toString().replaceFirst('Exception: ', '')}');
    }
  }

  Widget _statCard(String label, String value, Color color) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: TextStyle(color: _c.textSub, fontSize: 13)),
            const SizedBox(height: 6),
            Text(value, style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: color)),
          ],
        ),
      ),
    );
  }
}

/// 对账单排版模板（前端自定义，本机持久化）：标题/表头信息行/明细粒度/明细列
/// mode：detail=逐行明细 | daily=按日汇总 | item=按商品汇总 | period=旬段汇总（1-10/11-20/21-30/31 日 8 列）
/// 网格单元格：文本（可含 {变量} 占位，如 {店铺}、{1日}…{31日}）+ 对齐（left/center/right）
class _GridCell {
  _GridCell([this.text = '', this.align = 'left']);
  String text;
  String align;
  Map<String, dynamic> toJson() => {'t': text, 'a': align};
  _GridCell.fromJson(Map<String, dynamic> j)
      : text = '${j['t'] ?? ''}',
        align = '${j['a'] ?? 'left'}';
}

/// 对账单模板组件（组件式设计器）：按顺序渲染成表格块，预览/导出/打印同源
/// type：title=标题 | fields=信息字段（店铺/账期/日期）| stats=统计（出货/收款/欠款）
///       days=按日金额表（1-31 日逐行，自动当月天数）| detail=出货明细表 | text=自定义文本（可含变量）
class _TmplComp {
  _TmplComp({this.type = 'text', this.text = '', this.align = 'left'});
  String type;
  String text;
  String align; // left | center | right
  Map<String, dynamic> toJson() => {'t': type, 'x': text, 'a': align};
  _TmplComp.fromJson(Map<String, dynamic> j)
      : type = '${j['t'] ?? 'text'}',
        text = '${j['x'] ?? ''}',
        align = '${j['a'] ?? 'left'}';
}

class _XlsCfg {
  _XlsCfg();

  String name = '标准';
  String title = '陶朱对账单';
  /// 模板正文（自由编排，支持变量占位：{店铺}{账期}{日期}{出货合计}{收款合计}{期末欠款}{出货笔数}{明细}{旬段表}{1日}…{31日}）；
  /// 空 = 用下方结构化字段（表头信息行/明细粒度/明细列）生成
  String content = '';
  /// Excel 式网格模板（行×列单元格，每格可放变量 + 对齐；非空时优先于 content/结构化渲染）
  List<List<_GridCell>> grid = [];
  /// 组件式模板（有序组件列表：title/fields/stats/days/detail/text；非空时优先于 grid/content 渲染）
  List<_TmplComp> comps = [];
  bool headClient = true;
  bool headPeriod = true;
  bool headSaleTotal = true;
  bool headPayTotal = true;
  bool headDebt = true;
  String mode = 'detail'; // detail | daily | item | period
  bool colDate = true;
  bool colItem = true;
  bool colQty = true;
  bool colPrice = true;
  bool colAmount = true;

  Map<String, dynamic> toJson() => {
        'name': name,
        'title': title,
        'content': content,
        'grid': [
          for (final row in grid) [for (final c in row) c.toJson()],
        ],
        'comps': [for (final c in comps) c.toJson()],
        'headClient': headClient,
        'headPeriod': headPeriod,
        'headSaleTotal': headSaleTotal,
        'headPayTotal': headPayTotal,
        'headDebt': headDebt,
        'mode': mode,
        'colDate': colDate,
        'colItem': colItem,
        'colQty': colQty,
        'colPrice': colPrice,
        'colAmount': colAmount,
      };

  _XlsCfg.fromJson(Map<String, dynamic> j) {
    name = '${j['name'] ?? '标准'}';
    title = '${j['title'] ?? '陶朱对账单'}';
    content = '${j['content'] ?? ''}';
    final rawGrid = j['grid'];
    if (rawGrid is List) {
      grid = [
        for (final row in rawGrid)
          [
            for (final c in (row as List? ?? []))
              if (c is Map) _GridCell.fromJson(Map<String, dynamic>.from(c)),
          ],
      ];
    }
    final rawComps = j['comps'];
    if (rawComps is List) {
      comps = [
        for (final c in rawComps)
          if (c is Map) _TmplComp.fromJson(Map<String, dynamic>.from(c)),
      ];
    }
    headClient = j['headClient'] != false;
    headPeriod = j['headPeriod'] != false;
    headSaleTotal = j['headSaleTotal'] != false;
    headPayTotal = j['headPayTotal'] != false;
    headDebt = j['headDebt'] != false;
    mode = '${j['mode'] ?? 'detail'}';
    colDate = j['colDate'] != false;
    colItem = j['colItem'] != false;
    colQty = j['colQty'] != false;
    colPrice = j['colPrice'] != false;
    colAmount = j['colAmount'] != false;
  }

  _XlsCfg copy() => _XlsCfg.fromJson(toJson());
}