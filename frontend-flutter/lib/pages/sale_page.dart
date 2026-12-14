import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../api.dart';
import '../local_db.dart';
import '../local_freq.dart';
import '../log.dart';
import '../sync_service.dart';
import '../theme.dart';
import '../utils/ai_local.dart';
import '../utils/money.dart';
import '../utils/biz_date.dart';
import '../widgets/date_field.dart';
import '../widgets/center_sheet.dart';
import '../widgets/number_pad_field.dart';
import 'attachment_viewer.dart';
import 'router.dart';

class SalePage extends StatefulWidget {
  const SalePage({super.key, this.editId, this.initDate, this.dateRows, this.clientId, this.shareBytes, this.shareMime});
  /// 非空 = 编辑已有出货单（从账本进入），提交走 PATCH
  final String? editId;
  /// 新建模式预填日期（如从账本日期栏补录当天出货）；编辑模式忽略
  final String? initDate;
  /// 从账本日期栏进入：该日全部商品明细行（直接平铺编辑，保存逐行走行级 diff）
  final List<Map<String, dynamic>>? dateRows;
  /// dateRows 模式指定店铺（该日记录同店；缺省取首行店铺）
  final String? clientId;
  /// 微信/系统分享图片 → App：图片字节+真实 MIME（进入即自动识别填行，可修改后保存）
  final Uint8List? shareBytes;
  final String? shareMime;
  @override
  State<SalePage> createState() => _SalePageState();
}

class _ItemOption {
  final String id;
  final String name;
  final String category;
  final String countUnit; // 商品计数单位（袋/个…，空=不折）
  final List<Map<String, dynamic>> prices;
  /// 价格组售价（店铺等级→取价档；取价优先级 识别→最近成交→等级价→商品库）
  final List<Map<String, dynamic>> groupPrices;
  _ItemOption(this.id, this.name, this.category, this.prices,
      {this.countUnit = '', List<Map<String, dynamic>>? groupPrices})
      : groupPrices = groupPrices ?? const [];
}

class _Row {
  String? itemId;
  String? priceId;
  double quantity = 0;
  /// 退货行：数量/金额为负（库存加回、欠款减少；日期按行独立，可补录前几天）
  bool isReturn = false;
  double salePrice = 0;
  String happenedAt = ''; // 该行商品的独立日期（空=用单据日期）
  /// 明细行 id（编辑模式加载原单时保存；行级附件锚点，空=新建未提交行）
  String rowId = '';
  /// 日期栏批量直编：该行所属原出货单号（该日可能多单，各行保留各自单号，不能统一挂新单）
  String origSaleId = '';
  /// 行原备注（直编/编辑保存时保留，避免 payload 缺 note 清空服务端行备注）
  String note = '';
  final noteCtrl = TextEditingController(); // 行备注输入（对齐小程序 row-note）
  /// 保存时构建的商品行 payload（去单据化：逐行入队 sale_item 用）
  Map<String, dynamic>? itemsPayload;
  // 输入框控制器：行重建时保留已输入内容（无 controller 时下拉切换/刷新会丢输入）
  final nameCtrl = TextEditingController();
  final unitCtrl = TextEditingController();
  final qtyCtrl = TextEditingController();
  final saleCtrl = TextEditingController();
  final costCtrl = TextEditingController(); // 手动进价（留空=跟随最近进货价；填写覆盖）
}

class _SalePageState extends State<SalePage> {
  List<Map<String, dynamic>> _clients = [];
  List<_ItemOption> _items = [];
  /// 商品输入联想：当前联想行 + 候选（输入包含匹配，最多 6 条；点击选择后清空）
  _Row? _suggestFor;
  List<_ItemOption> _suggests = [];
  /// 点输入框外部后延迟收起联想列表：手指按下候选时取消，避免"按住稍久/列表随键盘移动"
  /// 导致候选先消失、点击落空（用户反馈自动匹配商品点不上）
  Timer? _suggestClearTimer;
  /// 候选上的原始指针手势：点候选时输入法/焦点变化会吞掉 InkWell 的 onTap（首次联想点不上、
  /// 重新输入后点得上），这里用 pointer down/up 自己判定并选中，绕开输入法焦点与布局变化。
  Offset? _suggestDownAt;
  bool _suggestDragged = false;
  // 商品下拉菜单项缓存：行组件不再每次 build 重建 items（目录大时明显降卡顿）
  List<DropdownMenuItem<String>> _itemMenus = [];
  String? _clientId;
  /// 初始空行必须预生成 rowId（否则首行保存后无行 id，历史页长按删除会误判为整单）
  late final List<_Row> _rows = [_newRow()];
  late final _dateCtrl = TextEditingController(text: _initDate());
  final _noteCtrl = TextEditingController();
  bool _busy = false;
  Map<String, double> _lastQty = {}; // price_id → 上次数量（选单位自动带出）
  /// 编辑模式原单行 id 集合（保存时对被删行发 sale_item delete，防"删除的行服务端复活"）
  Set<String> _origItemIds = {};
  /// 原单号映射（行 id → 原 sale_id；批量直编该日多单时删行按各自原单补位）
  Map<String, String> _rowSaleId = {};
  /// Web 新建保存后服务端返回的真实单据 id（识别原图附件须挂它，否则 Web 端查不到）
  String _webSaleId = '';
  /// 店员：不显示/不提交进价（后端强制跟随最近进货价）
  bool _isStaff = false;
  /// 本页已装载的本地进货行（原生跟随最近进货价用，避免每行重复全表读）
  List<Map<String, dynamic>>? _buyRowsCache;

  /// 该日全部真实单据 id（dateRows 批量直编：识别记账/编辑页凭证挂单据级真实单 id，
  /// 查看器批量模式须一并查——此前只查 _saleId 临时单 id 导致"批量编辑暂无附件"）
  List<String> get _orderIds => [
        for (final r in _rows)
          if (r.origSaleId.isNotEmpty) r.origSaleId,
      ].toSet().toList();

  bool get _editing => widget.editId != null;

  /// 新建模式表单默认日期：优先 initDate（如账本日期栏补录当天），否则今天；编辑模式忽略
  String _initDate() {
    if (!_editing) {
      final d = widget.initDate ?? '';
      if (d.length >= 10) return d.substring(0, 10);
    }
    return _today();
  }

  /// 单据 id：编辑模式用原单 id；新建模式提前生成（附件/提交都挂在这个 id 上）
  late final String _saleId =
      _editing ? widget.editId! : 's${DateTime.now().millisecondsSinceEpoch}${Random().nextInt(0x7fffffff)}';

  /// 今日日期（YYYY-MM-DD，业务时区 UTC+8），表单默认值；可改=补录历史日期
  static String _today() => bizTodayISO();

  /// 批量直编模式（账本某日进入：该日全部行平铺，按原单分组 PATCH）
  bool get isDateRows => widget.dateRows != null && widget.dateRows!.isNotEmpty;

  @override
  void dispose() {
    _suggestClearTimer?.cancel();
    _dateCtrl.dispose();
    _noteCtrl.dispose();
    for (final r in _rows) {
      r.nameCtrl.dispose();
      r.unitCtrl.dispose();
      r.qtyCtrl.dispose();
      r.saleCtrl.dispose();
      r.costCtrl.dispose();
      r.noteCtrl.dispose();
    }
    // 未提交退出（取消）：清理本单全部附件（识别即挂载的原图 + 手动添加的整单凭证）。
    // 新增单据的 id 永远不会存在 → 已上传到云端的引用一并入队删除，否则服务器残留
    // 指向不存在单据的孤儿引用（in-use 永远算在用、各端反复下载）。
    // 编辑已有单据 / 批量直编（真实单据 id）取消不清理——附件属于已保存单据。
    if (!_submitted && !_editing && !isDateRows) {
      unawaited(SyncService.discardUnsavedOrderAttachments('sale', _saleId));
      _pendingGroups.clear();
    }
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _load();
    _maybeShare();
    Api.instance.getRole().then((r) {
      if (mounted) setState(() => _isStaff = r == 'staff');
    });
  }

  /// 微信/系统分享图片进入：等商品/店铺目录就绪后自动识别填行（草稿，用户可修改后保存）
  Future<void> _maybeShare() async {
    final sb = widget.shareBytes;
    if (sb == null || widget.editId != null) return;
    try {
      // 等 _load 完成（需要 _items/_clients 就绪才能匹配填行）；_load 未跑完最多等 3s
      var waited = 0;
      while (_items.isEmpty && _clients.isEmpty && waited < 3000) {
        await Future.delayed(const Duration(milliseconds: 100));
        waited += 100;
      }
      if (!mounted) return;
      await _parseBytes(sb, widget.shareMime ?? 'image/jpeg');
      appLog('op', '分享图片识别：出货 ${sb.length} 字节，已填行待确认保存');
    } catch (e) {
      appLog('error', '分享图片识别失败：${e.toString().replaceFirst('Exception: ', '')}');
      if (mounted) toast(context, e.toString().replaceFirst('Exception: ', ''));
    }
  }

  /// 识别图片字节 → 填行草稿 + 原图立即挂为本单凭证（拍照/相册/分享共用）。
  /// App 本地优先：识别即挂载（副本+引用表+入队上传），打开凭证查看器立即可见；
  /// 用户取消/不提交 → dispose 清理挂载（引用+上传队列+副本，不留垃圾）。
  Future<void> _parseBytes(Uint8List bytes, String mime) async {
    // AI 预处理：魔数嗅探真实格式 + 超大图压缩转 JPEG（智谱 1210"图片输入格式/解析错误"兜底）
    final prep = await aiPreparePhoto(bytes, mime);
    final pb = prep.bytes;
    final pm = prep.mime;
    final ext = pm.contains('png') ? 'png' : (pm.contains('webp') ? 'webp' : 'jpg');
    toast(context, '识别中…');
    // App 本地直连 AI 服务商（用户要求：参考项目本地直连，不经服务器代理）；Web 保持服务器
    // （浏览器 CORS 限制无法直连服务商域名）
    if (kIsWeb) {
      final d = await Api.instance.uploadPhoto('/ai/parse-photo?purpose=sale', pb, 'photo.$ext', pm);
      final items = (d['items'] as List?) ?? [];
      final rowIds = await _fillFromDrafts(items, '${d['client'] ?? ''}', '${d['date'] ?? ''}');
      setState(() => _pendingPhoto = pb); // Web 无本地库：保存成功后直传（多批组含 bytes）
      _pendingGroups.add({'file': '${md5.convert(pb).toString()}.jpg', 'rowIds': rowIds, 'bytes': pb});
      final tip = items.length == rowIds.length
          ? '识别完成：${items.length} 项已填行（AI 可能多识/漏识，请核对后提交）'
          : '识别到 ${items.length} 项，实际填入 ${rowIds.length} 行（差 ${items.length - rowIds.length} 项——AI 可能多识/漏识，请对照原图增删）';
      toast(context, tip);
      return;
    }
    final inv = await aiParsePhoto(pb, pm, purpose: 'sale');
    final rowIds = await _fillFromDrafts(_draftsToMaps(inv), inv.client, inv.date);
    await _attachRecognized(bytes); // App 本地：立即挂单据级，取消时 dispose 清理（凭证保留原图）
    // 识别行数 vs 实际填行数诊断（模型漏读/匹配失败一目了然——用户"扫描图片经常少一行"）
    final tip = inv.items.length == rowIds.length
        ? '识别完成：${inv.items.length} 项已填行（AI 可能多识/漏识，请核对后提交）'
        : '识别到 ${inv.items.length} 项，实际填入 ${rowIds.length} 行（差 ${inv.items.length - rowIds.length} 项——AI 可能多识/漏识，请对照原图增删）';
    toast(context, tip);
  }

  /// AI 草稿（本地直连 AiInvoice）→ 填行 Map 列表（对齐服务器返回形态）
  List<Map<String, dynamic>> _draftsToMaps(AiInvoice inv) => [
        for (final d in inv.items)
          {'name': d.name, 'unit': d.unit, 'quantity': d.quantity, 'price': d.price},
      ];

  /// 识别原图立即挂为本单凭证（App 本地优先）：写公共目录副本 + **挂单据级一份**
  /// （entity=sale/{_saleId}，对齐 Web 直传与 2026-10-04 定稿"单据级一份全商品行共享可见"——
  /// 顶部整单凭证与行级入口（orderIds 聚合单据级）都能看到，计数一份不虚高）；
  /// 不立即上传——提交成功后才入队上传（_uploadPending），取消退出=纯本地清理零网络。
  Future<void> _attachRecognized(Uint8List bytes) async {
    try {
      final fileName = '${md5.convert(bytes).toString()}.jpg';
      final root = await getApplicationDocumentsDirectory();
      final adir = Directory('${root.path}/attachments');
      if (!adir.existsSync()) adir.createSync(recursive: true);
      final af = File('${adir.path}/$fileName');
      if (!af.existsSync()) await af.writeAsBytes(bytes);
      _pendingPhoto = bytes; // 兼容标记（log/UI 判断有识别图）
      _pendingGroups.add({'file': fileName, 'rowIds': <String>[]});
      // 单据级挂载一份（_saleId=客户端生成正式 id，提交前后不变）
      await SyncService.clearTombstone(entity: 'sale', id: _saleId, file: fileName);
      await LocalDb.upsertOne('attachment_refs', {
        'id': 'sale/$_saleId/$fileName',
        'entity': 'sale',
        'entity_id': _saleId,
        'file': fileName,
        'key': 'taozhu/images/attachments/$fileName',
      });
      SyncService.version.notifyListeners();
    } catch (_) {}
  }

  /// 识别批次附件：每次拍照/分享识别=一组 {file, rowIds}（图挂到该次识别填充的商品行，行级对应
  /// "批对批"；提交后逐行入队上传；取消退出遍历清理）。AI 文字/语音无图不记录。
  final List<Map<String, dynamic>> _pendingGroups = [];

  bool _submitted = false; // 已提交成功（取消退出时据此清理识别挂载）
  bool _recognitionFilling = false; // 识别填行中：单位回调不覆盖识别单价（商品库单位触发 onUnitChanged 的防护）

  Future<void> _load() async {
    // Web（无本地库）：直连网络刷新；原生：只读本地库镜像（同步由「我的」页/进应用驱动，页面不访问网络）
    if (kIsWeb) {
      try {
        final results = await Future.wait([
          Api.instance.get('/clients'),
          Api.instance.get('/items/summary'),
        ]);
        await Future.wait([
          Api.instance.setCache('/clients', results[0]),
          Api.instance.setCache('/items/summary', results[1]),
        ]);
        if (!mounted) return;
        final freq = await Freq.load();
        final clientFreq = await Freq.loadClients();
        final lastQty = await Freq.loadLastQty();
        final items = ((results[1]['items'] as List?) ?? [])
            .map((e) => _ItemOption(
                  e['id'] as String,
                  e['name'] as String,
                  '${e['category'] ?? ''}',
                  ((e['prices'] as List?) ?? []).cast<Map<String, dynamic>>(),
                  countUnit: '${e['count_unit'] ?? ''}',
                  groupPrices: ((e['group_prices'] as List?) ?? []).cast<Map<String, dynamic>>(),
                ))
            .toList()
          ..sort((a, b) => _freqOf(b, freq) - _freqOf(a, freq));
        final clients = (results[0]['clients'] as List?)?.cast<Map<String, dynamic>>() ?? []
          ..sort((a, b) =>
              (clientFreq['${b['id']}'] ?? 0) - (clientFreq['${a['id']}'] ?? 0));
        if (!mounted) return;
        setState(() {
          _clients = clients;
          _items = items;
          _lastQty = lastQty;
          _itemMenus = items
              .map((it) => DropdownMenuItem(value: it.id, child: Text(it.name)))
              .toList();
        });
        // 编辑模式：商品目录就绪后预填原单据明细
        if (_editing) await _loadEdit();
        else if (widget.dateRows != null) await _loadDateRows();
      } catch (e) {
        toast(context, e.toString().replaceFirst('Exception: ', ''));
      }
      return;
    }
    // 原生：本地库镜像秒开（离线可回显商品与店铺），同步完成后会再触发刷新
    final freq = await Freq.load();
    final clientFreq = await Freq.loadClients();
    final lastQty = await Freq.loadLastQty();
    final items = (await LocalDb.getAllByName('items'))
        .map((e) => _ItemOption(
              '${e['id']}',
              '${e['name'] ?? ''}',
              '${e['category'] ?? ''}',
              ((e['prices'] as List?) ?? []).cast<Map<String, dynamic>>(),
              countUnit: '${e['count_unit'] ?? ''}',
              groupPrices: ((e['group_prices'] as List?) ?? []).cast<Map<String, dynamic>>(),
            ))
        .toList()
      ..sort((a, b) => _freqOf(b, freq) - _freqOf(a, freq));
    final clients = await LocalDb.getAllByName('clients')
      ..sort((a, b) => (clientFreq['${b['id']}'] ?? 0) - (clientFreq['${a['id']}'] ?? 0));
    if (!mounted) return;
    setState(() {
      _clients = clients;
      _items = items;
      _lastQty = lastQty;
      _itemMenus = items
          .map((it) => DropdownMenuItem(value: it.id, child: Text(it.name)))
          .toList();
    });
    // 编辑模式：商品目录就绪后预填原单据明细（本地库优先，离线也能回显）
    if (_editing) await _loadEdit();
        else if (widget.dateRows != null) await _loadDateRows();
  }

  /// 折合计数（未手填时按价格行规格 per 自动算：数量×per；无 per=按原数量）
  double _autoCount(_Row row) {
    final opt = row.itemId == null ? null : _items.where((x) => x.id == row.itemId).firstOrNull;
    final price = opt?.prices.where((p) => p['id'] == row.priceId).firstOrNull;
    final per = (price?['per'] as num?)?.toDouble() ?? 0;
    return per > 0 ? (row.quantity * per * 100).round() / 100 : row.quantity;
  }

  /// 商品在本地频率表中的最大使用次数（按价格组合取峰值，0=无记录）
  int _freqOf(_ItemOption item, Map<String, int> freq) {
    var max = 0;
    for (final p in item.prices) {
      final f = freq['${p['id']}'] ?? 0;
      if (f > max) max = f;
    }
    return max;
  }

  /// 编辑模式预填：优先本地库回显（离线也能填原单），无本地副本再走网络
  Future<void> _loadEdit() async {
    Map<String, dynamic>? d;
    try {
      final sales = await LocalDb.getAll('sales');
      d = sales.where((s) => '${s['id']}' == widget.editId).firstOrNull;
    } catch (_) {}
    if (d == null && kIsWeb) {
      try {
        d = await Api.instance.get('/sales/${widget.editId}');
      } catch (_) {
        // 无网络且本地无缓存：错误已记日志，表单留空由用户重新填写
        return;
      }
    }
    if (d == null) {
      // 页面零网络铁律：原生不直连服务端；本地无副本提示先同步，不再网络兜底
      toast(context, '本地无该单据，请先在「同步状态」同步后编辑');
      return;
    }
    if (!mounted || d == null) return;
    final data = d;
    // 已删商品行名称回退：本地镜像 id→item_name（服务端 JOIN 已删商品无名称，行快照在本地 payload 落库）
    final localName = <String, String>{};
    try {
      for (final r in await LocalDb.getAll('sale_items')) {
        final rid = '${r['id'] ?? ''}';
        if (rid.isNotEmpty && '${r['item_name'] ?? ''}'.isNotEmpty) localName[rid] = '${r['item_name']}';
      }
    } catch (_) {}
    setState(() {
      _clientId = data['client_id'] as String?;
      _noteCtrl.text = '${data['note'] ?? ''}';
      final hd = '${data['happened_at'] ?? ''}';
      _dateCtrl.text = hd.length >= 10 ? hd.substring(0, 10) : _today();
      final items = ((data['items'] as List?) ?? []).cast<Map<String, dynamic>>()
        ..sort((a, b) {
          // 行序=保存写入的 sort（识别批次/插入顺序）；无 sort 旧行回退 id 数字段比较
          final sa = (a['sort'] as num?)?.toInt() ?? 0;
          final sb = (b['sort'] as num?)?.toInt() ?? 0;
          if (sa != sb) return sa.compareTo(sb);
          return _rowIdNumeric('${a['id'] ?? ''}').compareTo(_rowIdNumeric('${b['id'] ?? ''}'));
        });
      _rows.clear();
      _origItemIds = items.map((it) => '${it['id'] ?? ''}').where((x) => x.isNotEmpty).toSet();
      var skipped = 0;
      for (final it in items) {
        final itemId = '${it['item_id']}';
        final unit = '${it['unit'] ?? ''}';
        final qty = it['quantity'] is num
            ? (it['quantity'] as num).toDouble()
            : double.tryParse('${it['quantity']}') ?? 0;
        final sp = it['sale_price'] is num
            ? (it['sale_price'] as num).toDouble()
            : double.tryParse('${it['sale_price']}') ?? 0;
        final opt = _items.where((x) => x.id == itemId).firstOrNull;
        final price = opt?.prices.where((p) => '${p['unit']}' == unit).firstOrNull;
        // 商品已删/价格停用不跳过：行照常加载（名称用快照、priceId 空），保存走服务端快照直写
        if (itemId.isEmpty) {
          skipped++;
          continue;
        }
        // 行日期：仅在与单据日期不同（真正独立日期）时才保留；==单据日期视为跟随单据，
        // 置空以便改顶部日期时整单生效（否则行旧日期覆盖新单据日期导致改日期无效）
        final lineDate = '${it['happened_at'] ?? ''}';
        final keepLineDate =
            lineDate.length >= 10 && lineDate.substring(0, 10) != hd.substring(0, 10);
        _rows.add(_Row()
          ..itemId = itemId
          ..priceId = price?['id'] as String?
          ..quantity = qty
          ..isReturn = qty < 0
          ..salePrice = sp
          ..happenedAt = keepLineDate ? lineDate : ''
          ..rowId = '${it['id'] ?? ''}'
          ..origSaleId = _saleId
          ..note = '${it['note'] ?? ''}'
          ..noteCtrl.text = '${it['note'] ?? ''}'
          ..nameCtrl.text = '${it['item_name'] ?? localName['${it['id'] ?? ''}'] ?? opt?.name ?? ''}'
          ..unitCtrl.text = unit
          ..qtyCtrl.text = qty == 0 ? '' : fmtNumInput(qty)
          ..saleCtrl.text = fmtPrice(sp)
          ..costCtrl.text = ((it['cost_price'] as num?)?.toDouble() ?? 0) > 0 ? fmtPrice((it['cost_price'] as num).toDouble()) : '');
        _rowSaleId['${it['id'] ?? ''}'] = _saleId;
      }
      if (_rows.isEmpty) _rows.add(_newRow());
      if (skipped > 0) {
        toast(context, '原单 $skipped 条商品已删除或价格停用，保存后将移除');
      }
    });
  }

  /// 日期栏批量直编：从账本某日进入，直接平铺该日全部商品行（行内直接改，保存走行级 diff）。
  /// lines 字段约定（账本展开行）：item_id=明细行 id、goods_id=商品 id、quantity/sale_price/unit/happened_at
  Future<void> _loadDateRows() async {
    // 行序 = 订单创建序（order id 数字段）→ 单内 sort（识别批次/插入序）→ 行 id 数字段。
    // 用户"第一批的第一个、第二批的第一个、第三批的第一个，然后第一批的第二…"= 列优先交错
    // 根因：同日多单时每单 sort 都从 0 起，只按 sort 排会把不同单的第 0 行排一起 → 必须订单键在前
    // （与账本展开行排序全同 key 序；id 形如 si{微秒}{随机数} 随机数位数不定，字符串比较乱序
    // → 拆数字段按数值比较=创建序）
    final lines = [...(widget.dateRows ?? []).cast<Map<String, dynamic>>()]
      ..sort((a, b) {
        final oa = _rowIdNumeric('${(a['order'] as Map?)?['id'] ?? ''}');
        final ob = _rowIdNumeric('${(b['order'] as Map?)?['id'] ?? ''}');
        final zo = oa.compareTo(ob);
        if (zo != 0) return zo;
        final sa = (a['sort'] as num?)?.toInt() ?? 0;
        final sb = (b['sort'] as num?)?.toInt() ?? 0;
        if (sa != sb) return sa.compareTo(sb);
        return _rowIdNumeric('${a['item_id'] ?? ''}').compareTo(_rowIdNumeric('${b['item_id'] ?? ''}'));
      });
    if (lines.isEmpty) return;
    final firstOrder = (lines.first['order'] as Map?) ?? const <String, dynamic>{};
    // 已删商品行名称回退：本地镜像 id→item_name（服务端 JOIN 已删商品无名称，行快照在本地 payload 落库）
    final localName = <String, String>{};
    try {
      for (final r in await LocalDb.getAll('sale_items')) {
        final rid = '${r['id'] ?? ''}';
        if (rid.isNotEmpty && '${r['item_name'] ?? ''}'.isNotEmpty) localName[rid] = '${r['item_name']}';
      }
    } catch (_) {}
    setState(() {
      _clientId = widget.clientId ?? '${firstOrder['client_id'] ?? _clientId}';
      _noteCtrl.text = '';
      final hd = widget.initDate ?? _today();
      _dateCtrl.text = hd.length >= 10 ? hd.substring(0, 10) : _today();
      _rows.clear();
      _origItemIds = lines.map((l) => '${l['item_id'] ?? ''}').where((x) => x.isNotEmpty).toSet();
      var skipped = 0;
      for (final it in lines) {
        final rowId = '${it['item_id'] ?? ''}';
        final itemId = '${it['goods_id'] ?? ''}'.isNotEmpty ? '${it['goods_id']}' : rowId;
        final unit = '${it['unit'] ?? ''}';
        // 该行原出货单号（该日可能多单，各行保留各自单号——批量直编不能统一挂新单）
        final origSaleId = '${(it['order'] as Map?)?['id'] ?? ''}';
        if (rowId.isNotEmpty && origSaleId.isNotEmpty) _rowSaleId[rowId] = origSaleId;
        // 数量兼容 num 与字符串（账本展开行 quantity 为 num，历史/其它来源可能是字符串）
        final rawQty = it['quantity'];
        final qty = rawQty is num
            ? rawQty.toDouble()
            : (double.tryParse('$rawQty') ??
                (it['qty_num'] is num
                    ? (it['qty_num'] as num).toDouble()
                    : double.tryParse('${it['qty_num']}') ?? 0));
        final sp = (it['sale_price'] is num)
            ? (it['sale_price'] as num).toDouble()
            : (double.tryParse('${it['sale_price']}') ?? 0);
        final opt = _items.where((x) => x.id == itemId).firstOrNull;
        final price = opt?.prices.where((p) => '${p['unit']}' == unit).firstOrNull;
        // 商品已删/价格停用不跳过：行照常加载（名称用快照、priceId 空），保存走服务端快照直写
        if (itemId.isEmpty) {
          skipped++;
          continue;
        }
        final lineDate = '${it['happened_at'] ?? ''}';
        final keepLineDate = lineDate.length >= 10 && lineDate.substring(0, 10) != hd.substring(0, 10);
        _rows.add(_Row()
          ..itemId = itemId
          ..priceId = price?['id'] as String?
          ..quantity = qty
          ..isReturn = qty < 0
          ..salePrice = sp
          ..happenedAt = keepLineDate ? lineDate : ''
          ..rowId = rowId
          ..origSaleId = origSaleId
          ..note = '${it['note'] ?? ''}'
          ..noteCtrl.text = '${it['note'] ?? ''}'
          ..nameCtrl.text = '${it['item_name'] ?? localName[rowId] ?? opt?.name ?? ''}'
          ..unitCtrl.text = unit
          ..qtyCtrl.text = qty == 0 ? '' : fmtNumInput(qty)
          ..saleCtrl.text = fmtPrice(sp)
          ..costCtrl.text = ((it['cost_price'] as num?)?.toDouble() ?? 0) > 0 ? fmtPrice((it['cost_price'] as num).toDouble()) : '');
      }
      if (_rows.isEmpty) _rows.add(_newRow());
      if (skipped > 0) toast(context, '该日 $skipped 条商品已删除或价格停用，保存后将移除');
    });
  }

  /// 选中商品：填入名称/分类，带出默认单位与售价
  void _selectItem(_Row row, _ItemOption item) {
    row.itemId = item.id;
    row.nameCtrl.text = item.name;
    final price = item.prices.where((p) => (p['active'] as num?) != 0).firstOrNull ?? item.prices.firstOrNull;
    if (price != null) {
      row.priceId = price['id'] as String?;
      row.unitCtrl.text = '${price['unit'] ?? ''}';
      row.salePrice = (price['sale_price'] as num?)?.toDouble() ?? 0;
      row.saleCtrl.text = row.salePrice > 0 ? fmtPrice(row.salePrice) : '';
    }
    unawaited(_applyCostByOrder(row, item));
  }

  // ── 进价（成本）自动带出：来源顺序可配置（出货页 AppBar「进价顺序」入口调整）────
  // 候选源：recent_txn=本店最近出货该商品成本快照 / recent_purchase=最近一次进货价 /
  //         group=价格组（按行单位匹配价格行）进价 / item=商品库默认进价；
  // 进价输入框留空时按配置顺序取第一个有效值填入（可视可改可清空，清空提交仍走 FIFO）。
  static const _costOrderKey = 'costSourceOrder';
  static const _costSources = [
    ('recent_txn', '最近本店交易成本'),
    ('recent_purchase', '最近一次进货价'),
    ('group', '价格组（同单位）进价'),
    ('item', '商品库默认进价'),
  ];

  Future<List<String>> _costOrder() async {
    final sp = await SharedPreferences.getInstance();
    final raw = sp.getStringList(_costOrderKey);
    if (raw != null && raw.isNotEmpty && raw.every((x) => _costSources.any((s) => s.$1 == x))) return raw;
    return const ['recent_txn', 'recent_purchase', 'group', 'item'];
  }

  Future<void> _saveCostOrder(List<String> order) async {
    final sp = await SharedPreferences.getInstance();
    await sp.setStringList(_costOrderKey, order);
  }

  Future<double> _costFrom(_Row row, _ItemOption item, String src) async {
    switch (src) {
      case 'recent_txn':
        final sales = await LocalDb.getAll('sales');
        final clientOf = {for (final s in sales) '${s['id'] ?? ''}': '${s['client_id'] ?? ''}'};
        final rows = await LocalDb.getAll('sale_items');
        final mine = rows.where((r) {
          final cid = '${r['client_id'] ?? ''}'.isNotEmpty
              ? '${r['client_id']}'
              : (clientOf['${r['sale_id'] ?? ''}'] ?? '');
          return cid == _clientId && '${r['item_id'] ?? ''}' == item.id;
        }).toList()
          ..sort((a, b) => '${b['happened_at'] ?? ''}'.compareTo('${a['happened_at'] ?? ''}'));
        if (mine.isEmpty) return 0;
        return (mine.first['cost_price'] as num?)?.toDouble() ?? 0;
      case 'recent_purchase':
        final rows = await LocalDb.getAll('purchase_items');
        final mine = rows.where((r) => '${r['item_id'] ?? ''}' == item.id).toList()
          ..sort((a, b) => '${b['happened_at'] ?? ''}'.compareTo('${a['happened_at'] ?? ''}'));
        if (mine.isEmpty) return 0;
        return (mine.first['purchase_price'] as num?)?.toDouble() ?? 0;
      case 'group':
        final unit = row.unitCtrl.text.trim();
        final p = item.prices.where((x) => '${x['unit']}' == unit).firstOrNull ?? item.prices.firstOrNull;
        return (p?['purchase_price'] as num?)?.toDouble() ?? 0;
      case 'item':
        final p = item.prices.where((x) => (x['active'] as num?) != 0).firstOrNull ?? item.prices.firstOrNull;
        return (p?['purchase_price'] as num?)?.toDouble() ?? 0;
    }
    return 0;
  }

  /// 进价框留空时按配置顺序带出（有值不覆盖；首个有效值填入，用户可再改/清空）
  Future<void> _applyCostByOrder(_Row row, _ItemOption item) async {
    try {
      if (row.costCtrl.text.trim().isNotEmpty) return;
      if (row.itemId == null) return;
      for (final src in await _costOrder()) {
        final v = await _costFrom(row, item, src);
        if (v > 0) {
          row.costCtrl.text = fmtPrice(v);
          if (mounted) setState(() {});
          return;
        }
      }
    } catch (_) {}
  }

  /// 「进价顺序」设置弹窗（记录出货时直接调整带出顺序，保存本地生效，两端各自存储）
  Future<void> _showCostOrderDlg() async {
    final c = Theme.of(context).extension<TaozhuColors>()!;
    final order = [...await _costOrder()];
    await showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('进价自动带出顺序（进价留空时按顺序取第一个有效值）',
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: c.textMain)),
                const SizedBox(height: 10),
                for (var i = 0; i < order.length; i++) ...[
                  Row(
                    children: [
                      Text('${i + 1}.',
                          style: TextStyle(fontSize: 14, color: c.textSub, fontWeight: FontWeight.w600)),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(_costSources.firstWhere((s) => s.$1 == order[i]).$2,
                            style: TextStyle(fontSize: 14, color: c.textMain)),
                      ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.arrow_upward, size: 18),
                        onPressed: i == 0
                            ? null
                            : () => setDlg(() {
                                  final t = order[i - 1];
                                  order[i - 1] = order[i];
                                  order[i] = t;
                                }),
                      ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.arrow_downward, size: 18),
                        onPressed: i == order.length - 1
                            ? null
                            : () => setDlg(() {
                                  final t = order[i + 1];
                                  order[i + 1] = order[i];
                                  order[i] = t;
                                }),
                      ),
                    ],
                  ),
                  if (i < order.length - 1) const Divider(height: 1),
                ],
                const SizedBox(height: 10),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                        onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: () async {
                        await _saveCostOrder(order);
                        if (ctx.mounted) Navigator.pop(ctx);
                        toast(context, '进价带出顺序已保存');
                      },
                      child: const Text('保存'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 选中商品带出「当前店铺最近一次」的单位/单价（不同店铺单价不同——用户需求）：
  /// 本地 sale_items 该店铺该商品最近一笔的 unit/sale_price 优先；无历史才用商品库默认
  /// 店铺价格组 id（本地镜像/Web 直连；无等级返回空）
  Future<String> _clientPriceGroupId() async {
    if (_clientId == null) return '';
    if (kIsWeb) {
      try {
        final d = await Api.instance.get('/clients/${_clientId!}');
        return '${(d['client'] as Map?)?['price_group_id'] ?? ''}';
      } catch (_) {
        return '';
      }
    }
    try {
      final c = await LocalDb.getOne('clients', _clientId!);
      return '${c?['price_group_id'] ?? ''}';
    } catch (_) {
      return '';
    }
  }

  /// 等级价（优先级 识别→最近成交→等级价→商品库）：该店铺价格组对应该商品该单位的售价。
  /// 返回是否带出（单位匹配行内当前单位；无等级/未设组价返回 false 走商品库兜底）
  Future<bool> _applyGroupPrice(_Row row, _ItemOption item, {String? unit}) async {
    try {
      if (_clientId == null) return false;
      final groupId = await _clientPriceGroupId();
      if (groupId.isEmpty) return false;
      final targetUnit = (unit ?? row.unitCtrl.text.trim());
      final gp = item.groupPrices
          .where((x) => '${x['group_id'] ?? ''}' == groupId && '${x['unit'] ?? ''}' == targetUnit)
          .firstOrNull;
      if (gp == null) return false;
      final sp = (gp['sale_price'] is num)
          ? (gp['sale_price'] as num).toDouble()
          : double.tryParse('${gp['sale_price']}') ?? 0;
      if (sp <= 0) return false;
      final pr = item.prices.where((p) => '${p['unit']}' == targetUnit).firstOrNull;
      row.priceId = pr?['id'] as String?;
      row.unitCtrl.text = targetUnit;
      row.salePrice = sp;
      row.saleCtrl.text = fmtPrice(sp);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _selectItemRecent(_Row row, _ItemOption item) async {
    try {
      final rows = await LocalDb.getAll('sale_items');
      final sales = await LocalDb.getAll('sales');
      final clientOf = {for (final s in sales) '${s['id'] ?? ''}': '${s['client_id'] ?? ''}'};
      final mine = rows.where((r) {
        final cid = '${r['client_id'] ?? ''}'.isNotEmpty
            ? '${r['client_id']}'
            : (clientOf['${r['sale_id'] ?? ''}'] ?? '');
        return cid == _clientId && '${r['item_id'] ?? ''}' == item.id;
      }).toList()
        ..sort((a, b) {
          // "最近成交"按录入先后（created_at → 发生日期 → id 时间序）：
          // 补录历史日期的单不应把真正最近一次成交价挤掉
          final ca = '${a['created_at'] ?? ''}';
          final cb = '${b['created_at'] ?? ''}';
          if (ca.isNotEmpty && cb.isNotEmpty) {
            final c = cb.compareTo(ca);
            if (c != 0) return c;
          }
          final ha = '${a['happened_at'] ?? ''}';
          final hb = '${b['happened_at'] ?? ''}';
          if (ha != hb) return hb.compareTo(ha);
          return '${b['id'] ?? ''}'.compareTo('${a['id'] ?? ''}');
        });
      if (mine.isNotEmpty) {
        final last = mine.first;
        final unit = '${last['unit'] ?? ''}';
        final sp = (last['sale_price'] is num)
            ? (last['sale_price'] as num).toDouble()
            : double.tryParse('${last['sale_price']}') ?? 0;
        if (unit.isNotEmpty && sp > 0) {
          final pr = item.prices.where((p) => '${p['unit']}' == unit).firstOrNull;
          row.priceId = pr?['id'] as String?;
          row.unitCtrl.text = unit;
          row.salePrice = sp;
          row.saleCtrl.text = fmtPrice(sp);
          unawaited(_applyCostByOrder(row, item));
          return;
        }
      }
    } catch (_) {}
    // 无该店铺最近成交（或价格无效）→ 等级价（该店铺价格组对应该商品售价）
    if (await _applyGroupPrice(row, item)) return;
    _selectItem(row, item);
  }

  /// 选中某条联想候选：pointer up 与 InkWell.onTap 双通道都调这里，
  /// 先清空联想列表再读价格，重复调用有幂等保护（不会被后到的 onTap 二次触发）。
  Future<void> _pickSuggestAt(_Row row, int si) async {
    if (_suggestFor != row || si < 0 || si >= _suggests.length) return;
    final opt = _suggests[si];
    _suggestClearTimer?.cancel();
    _suggestDownAt = null;
    setState(() {
      _suggestFor = null;
      _suggests = const [];
    });
    await _selectItemRecent(row, opt);
    if (mounted) setState(() {}); // 价格/合计刷新（异步读最近价）
  }

  /// 名称输入变化：精确匹配到已有商品 → 关联（**不覆盖识别/手填的价格与单位**——
  /// AI 识别填行改错名时只关联商品，识别价保留）；否则视为新商品名（可点「新增」入库）
  void _onNameChanged(_Row row, String v) {
    final name = v.trim();
    // 输入联想：包含匹配候选（最多 6 条）；空输入清空。精确匹配到商品时下方仍可点选（已关联则无碍）
    if (name.isNotEmpty) {
      setState(() {
        _suggestFor = row;
        _suggests = _items.where((x) => x.name.contains(name)).take(6).toList();
      });
    } else {
      setState(() {
        _suggestFor = null;
        _suggests = const [];
      });
    }
    final match = _items.where((x) => x.name == name).firstOrNull;
    if (match != null) {
      if (row.itemId != match.id) {
        // 行上还没有有效价格（全新行）→ 带出商品库默认价；已有识别/手填价 → 只关联商品与价格 id
        final hasPrice = (row.salePrice > 0) || row.saleCtrl.text.trim().isNotEmpty;
        if (!hasPrice) {
          unawaited(_selectItemRecent(row, match));
        } else {
          row.itemId = match.id;
          row.nameCtrl.text = match.name;
          final pr = row.unitCtrl.text.trim().isNotEmpty
              ? match.prices.where((p) => '${p['unit']}' == row.unitCtrl.text).firstOrNull
              : match.prices.where((p) => (p['active'] as num?) != 0).firstOrNull ?? match.prices.firstOrNull;
          if (pr != null) row.priceId = pr['id'] as String?;
        }
        setState(() {});
      }
      return;
    }
    if (row.itemId != null) {
      row.itemId = null;
      row.priceId = null;
    }
    setState(() {});
  }

  /// 单位输入变化：匹配到该商品的价格组合 → 带出默认售价；否则保持手动售价
  void _onUnitChanged(_Row row, String v) {
    if (_recognitionFilling) return; // 识别填行中（商品库单位赋值触发）：不覆盖识别单价
    final unit = v.trim();
    final item = _items.where((x) => x.id == row.itemId).firstOrNull;
    final price = item?.prices.where((p) => '${p['unit']}' == unit).firstOrNull;
    row.unitCtrl.text = unit; // 保持用户输入（含非预设单位）
    if (price != null) {
      row.priceId = price['id'] as String?;
      // 行已有售价（识别/手填）不覆盖：改单位只换价格组合 id，单价保留原值（手写识别场景）
      if (row.salePrice <= 0 && row.saleCtrl.text.trim().isEmpty) {
        row.salePrice = (price['sale_price'] as num?)?.toDouble() ?? 0;
        row.saleCtrl.text = row.salePrice > 0 ? fmtPrice(row.salePrice) : '';
      }
      unawaited(_applyCostByOrder(row, item!));
    } else {
      row.priceId = null; // 自定义单位：价格手动填
    }
    setState(() {});
  }

  /// 创建商品：Web 直连 POST /items；原生本地生成 id 落库+入队（离线可用，队列推送跨端生效）
  /// 新建商品入库：category=分类名称（冗余快照，商品行/列表直接显示）、categoryId=分类 id
  /// （后端按 id 关联分类；两者都写，避免商品页/交易行把 id 当名称显示）
  Future<String?> _createItem(String name,
      {String unit = '', double price = 0, String category = '', String categoryId = ''}) async {
    final u = unit.isEmpty ? '件' : unit;
    try {
      String id, pid;
      if (kIsWeb) {
        final d = await Api.instance.post('/items', {
          'name': name,
          'category': category,
          if (categoryId.isNotEmpty) 'category_id': categoryId,
          'prices': [
            {'unit': u, 'purchase_price': 0, 'sale_price': price > 0 ? price : 0},
          ],
        });
        id = '${d['id'] ?? ''}';
        if (id.isEmpty) return null;
        // 后端 POST /items 返回 prices 为价格 ID 字符串数组（如 ["pr…"]），取第一个作为新价格组合 id
        pid = '${(d['prices'] as List?)?.firstOrNull ?? ''}';
        _items.add(_ItemOption(id, name, category, [
          {'id': pid, 'unit': u, 'purchase_price': 0, 'sale_price': price > 0 ? price : 0, 'active': 1},
        ]));
        return id;
      }
      // 原生本地优先：本地生成 id → 内存目录 + 落库 + 入队（等不到 pull 时记单/改分类也能立即用）
      id = 'it${DateTime.now().millisecondsSinceEpoch}${Random().nextInt(0x7fffffff)}';
      pid = 'pr${DateTime.now().microsecondsSinceEpoch}${Random().nextInt(0x7fffffff)}';
      _items.add(_ItemOption(id, name, category, [
        {'id': pid, 'unit': u, 'purchase_price': 0, 'sale_price': price > 0 ? price : 0, 'active': 1},
      ]));
      await LocalDb.upsertOne('items', {
        'id': id,
        'name': name,
        'category': category,
        'category_id': categoryId.isEmpty ? null : categoryId,
        'deleted_at': null,
        'prices': [
          {'id': pid, 'item_id': id, 'unit': u, 'purchase_price': 0, 'sale_price': price > 0 ? price : 0, 'active': 1},
        ],
      });
      await SyncService.enqueueChange(entityType: 'item', entitySyncId: id, payload: {
        'id': id,
        'name': name,
        'category': category,
        'category_id': categoryId.isEmpty ? null : categoryId,
        'deleted_at': null,
        'prices': [
          {'id': pid, 'item_id': id, 'unit': u, 'purchase_price': 0, 'sale_price': price > 0 ? price : 0, 'active': 1},
        ],
      });
      return id;
    } catch (e) {
      toast(context, e.toString().replaceFirst('Exception: ', ''));
      return null;
    }
  }

  /// 修改该行商品的分类（点击交易修改时设置）；存入商品库全局生效（Web PATCH / 原生本地+同步）
  Future<void> _changeCategory(_Row row) async {
    final itemId = row.itemId;
    if (itemId == null) return;
    // 商品分类目录（两级）：页面零网络铁律——原生只读本地镜像、绝不访问网络；
    // 仅 Web（无本地库）直连服务器
    var cats = await LocalDb.getAll('categories');
    cats = cats.where((x) => '${x['type'] ?? ''}' == 'item').toList()
      ..sort((a, b) => ((a['sort'] as num?)?.toInt() ?? 0).compareTo((b['sort'] as num?)?.toInt() ?? 0));
    if (kIsWeb) {
      try {
        final d = await Api.instance.get('/categories?type=item');
        cats = ((d['categories'] as List?) ?? []).cast<Map<String, dynamic>>();
      } catch (_) {}
    }
    final parents = cats.where((x) => (x['parent_id'] as String? ?? '').isEmpty).toList();
    final childOf = (String pid) => cats.where((x) => '${x['parent_id']}' == pid).toList();
    final selected = await showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('选择商品分类'),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, ''),
            child: const Text('无分类', style: TextStyle(fontSize: 15)),
          ),
          for (final p in parents) ...[
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, '${p['id']}'),
              child: Text('${p['name']}',
                  style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
            ),
            for (final ch in childOf('${p['id']}'))
              SimpleDialogOption(
                onPressed: () => Navigator.pop(ctx, '${ch['id']}'),
                child: Padding(
                  padding: const EdgeInsets.only(left: 16),
                  child: Text('${ch['name']}', style: const TextStyle(fontSize: 15)),
                ),
              ),
          ],
          const SizedBox(height: 8),
        ],
      ),
    );
    if (selected == null || !mounted) return;
    final catName = selected.isEmpty
        ? ''
        : '${cats.where((x) => '${x['id']}' == selected).firstOrNull?['name'] ?? ''}';
    try {
      if (kIsWeb) {
        await Api.instance.patch('/items/$itemId', {
          'category': catName,
          'category_id': selected.isEmpty ? null : selected,
        });
      } else {
        var stored = (await LocalDb.getAllByName('items'))
            .where((x) => '${x['id']}' == itemId).firstOrNull;
        if (stored == null) {
          // 本地优先：不访问网络。全量同步后本地仍无该商品 = 商品已从商品库删除
          //（历史明细里的商品名是快照），改分类无意义——提示准确原因，不再引导反复全量同步
          toast(context, '该商品已从商品库删除（历史明细仍显示原名称），无法修改分类');
          return;
        }
        final updated = Map<String, dynamic>.from(stored)
          ..['category'] = catName
          ..['category_id'] = selected.isEmpty ? null : selected;
        await LocalDb.upsertOne('items', updated);
        await SyncService.enqueueChange(
            entityType: 'item', entitySyncId: itemId, action: 'upsert', payload: updated);
      }
      // 更新内存中该商品的分类，行内即时显示
      final idx = _items.indexWhere((x) => x.id == itemId);
      if (idx >= 0) {
        final it = _items[idx];
        _items[idx] = _ItemOption(it.id, it.name, catName, it.prices,
            countUnit: it.countUnit, groupPrices: it.groupPrices);
      }
      setState(() {});
      toast(context, '已更新分类');
    } catch (e) {
      toast(context, e.toString().replaceFirst('Exception: ', ''));
    }
  }

  /// 新增商品入库：在线创建（仅老板；店员提示找老板添加）→ 加入本地目录并选中
  Future<bool> _quickAddItem(_Row row, String name) async {
    // 分类选择（对齐提交弹窗：下拉选择现有商品分类，可无分类；原生本地镜像/Web 直连）
    var cats = await LocalDb.getAll('categories');
    cats = cats.where((x) => '${x['type'] ?? ''}' == 'item').toList()
      ..sort((a, b) => ((a['sort'] as num?)?.toInt() ?? 0).compareTo((b['sort'] as num?)?.toInt() ?? 0));
    if (kIsWeb) {
      try {
        final d = await Api.instance.get('/categories?type=item');
        cats = ((d['categories'] as List?) ?? []).cast<Map<String, dynamic>>();
      } catch (_) {}
    }
    String category = '';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: Text('新增商品「$name」'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('分类', style: TextStyle(fontSize: 13, color: Theme.of(ctx).extension<TaozhuColors>()!.textSub)),
              const SizedBox(height: 6),
              DropdownButton<String>(
                value: category,
                isExpanded: true,
                items: [
                  const DropdownMenuItem(value: '', child: Text('无分类')),
                  // 两级结构（对齐 _changeCategory）：父分类 + 缩进子分类
                  for (final p in cats.where((x) => (x['parent_id'] as String? ?? '').isEmpty))
                    ...[
                      DropdownMenuItem(value: '${p['id']}', child: Text('${p['name'] ?? ''}')),
                      for (final ch in cats.where((x) => '${x['parent_id']}' == '${p['id']}'))
                        DropdownMenuItem(
                          value: '${ch['id']}',
                          child: Padding(
                            padding: const EdgeInsets.only(left: 24),
                            child: Text('${ch['name'] ?? ''}'),
                          ),
                        ),
                    ],
                ],
                onChanged: (v) => setDlg(() => category = v ?? ''),
              ),
              const SizedBox(height: 8),
              Text('单位与售价可在下方明细行直接填写', style: TextStyle(fontSize: 12, color: Theme.of(ctx).extension<TaozhuColors>()!.textSub)),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('添加商品')),
          ],
        ),
      ),
    );
    if (ok != true) return false;
    // category 变量存的是分类 id（Dropdown value）→ 解析名称为快照 + 传 id 关联
    final catName = category.isEmpty
        ? ''
        : '${cats.where((x) => '${x['id']}' == category).firstOrNull?['name'] ?? ''}';
    final id = await _createItem(name,
        unit: row.unitCtrl.text.trim(), price: row.salePrice,
        category: catName, categoryId: category);
    if (id == null) return false;
    final opt = _items.where((x) => x.id == id).firstOrNull;
    if (opt != null) _selectItem(row, opt);
    setState(() {});
    toast(context, '已添加商品「$name」');
    return true;
  }

  /// 修改某一行商品的独立日期（不影响其他行）。统一紧凑滚轮（对齐小程序 picker mode=date，不占屏幕）
  Future<void> _pickRowDate(_Row row) async {
    final cur = DateTime.tryParse(row.happenedAt.trim().isEmpty ? _dateCtrl.text.trim() : row.happenedAt.trim());
    final now = DateTime.now();
    final picked = await pickThemeDateCompact(
      context,
      initial: cur ?? now,
      firstDate: DateTime(now.year - 5),
      lastDate: DateTime(now.year + 5, 12, 31),
    );
    if (picked == null) return;
    setState(() => row.happenedAt =
        '${picked.year.toString().padLeft(4, '0')}-${picked.month.toString().padLeft(2, '0')}-${picked.day.toString().padLeft(2, '0')}');
  }

  /// 正数出货合计（退货不计入——用户要求"总金额去除退货、显示其他"）
  double get _grossTotal => _rows.fold(0, (s, r) => s + (r.quantity > 0 ? r.quantity * r.salePrice : 0));
  /// 退货合计（负值）
  double get _returnTotal => _rows.fold(0, (s, r) => s + (r.quantity < 0 ? r.quantity * r.salePrice : 0));

  /// AI 拍照识别：拍照或从相册选图 → 后端解析 → 匹配已有商品填行
  // 识别原图：识别成功暂存本地，提交交易成功后才上传为本单附件（避免取消/放弃留孤儿附件）
  Uint8List? _pendingPhoto;

  Future<void> _aiParse() async {
    try {
      final source = await showDialog<ImageSource>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('图片识别'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.photo_camera_outlined, color: Color(0xFF409EFF)),
                title: const Text('拍照'),
                onTap: () => Navigator.pop(ctx, ImageSource.camera),
              ),
              ListTile(
                leading: const Icon(Icons.photo_library_outlined, color: Color(0xFF67C23A)),
                title: const Text('从相册选择'),
                onTap: () => Navigator.pop(ctx, ImageSource.gallery),
              ),
            ],
          ),
        ),
      );
      if (source == null) return;
      final picked = await ImagePicker()
          .pickImage(source: source, maxWidth: 1600, imageQuality: 85);
      if (picked == null) return;
      final bytes = await picked.readAsBytes();
      // 按真实 MIME 上传（相册 PNG 若标成 JPEG，后端/模型会解析失败 1210）
      final mime = picked.mimeType ?? 'image/jpeg';
      await _parseBytes(bytes, mime);
    } catch (e) {
      toast(context, e.toString().replaceFirst('Exception: ', ''));
    }
  }

  /// 提交成功后上传识别原图为本单凭证（失败静默，可稍后在凭证处手动添加）。
  /// 文件名用内容 md5（与云端 R2 key 同名：本地副本=云端 basename，下载覆盖不重复，
  /// 本地/服务器计数与引用表一致）；挂载**单据级一份**（entity=sale/{saleId}，对齐参考实现
  /// =交易级单记录：一张识别图=一条附件记录，全商品行共享可见——账本/编辑页按单据级计数与回退）。
  /// 多页扫描多次识别=同单多张单据级图，行级/整单查看器均可见（此前逐行挂 sale_item
  /// 每行一条引用导致 9 行=9 条待上传/服务器计数虚高/删除一条复活其他；0.17.353 回归单据级）。
  Future<void> _uploadPending(String saleId, List<_Row> rows) async {
    final groups = List<Map<String, dynamic>>.from(_pendingGroups);
    if (groups.isEmpty) return;
    _pendingPhoto = null;
    try {
      if (kIsWeb) {
        for (final g in groups) {
          final bytes = g['bytes'] as Uint8List?;
          if (bytes == null) continue;
          await Api.instance.uploadPhoto('/attachments?entity=sale&id=$saleId', bytes, '${g['file'] ?? 'photo.jpg'}');
        }
        if (mounted) toast(context, '识别图片已存为本单凭证');
        _pendingGroups.clear();
        return;
      }
      for (final g in groups) {
        final file = '${g['file'] ?? ''}';
        if (file.isEmpty) continue;
        // 单据级一份（sale/{saleId}，全商品行共享可见=对齐 Web 直传/用户"全行可见"诉求；
        // 多页扫描多次识别=同单多张单据级图，行级/整单查看器均可见）
        await SyncService.enqueueAttachmentUpload(entity: 'sale', id: saleId, fileName: file);
      }
      _pendingGroups.clear();
      if (mounted) toast(context, '识别图片已存为本单凭证（联网后自动上传）');
    } catch (_) {
      _pendingGroups.clear();
    }
  }

  /// AI 文字记账：输入一句话（如"白菜50斤 3元一斤，土豆30斤 2元一斤"）→ 解析填行
  Future<void> _aiText() async {
    final ctrl = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('文字记账'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLines: 3,
          decoration: const InputDecoration(
            hintText: '例：白菜50斤 3元一斤，土豆30斤 2元一斤，萝卜20斤 1.5元一斤',
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text.trim()), child: const Text('识别')),
        ],
      ),
    );
    if (text == null || text.isEmpty) return;
    toast(context, '识别中…');
    try {
      // App 本地直连（用户要求）；Web 保持服务器（CORS 限制）
      if (kIsWeb) {
        final d = await Api.instance.post('/ai/parse-text?purpose=sale', {'text': text});
        await _fillFromDrafts((d['items'] as List?) ?? [], '${d['client'] ?? ''}', '${d['date'] ?? ''}');
      } else {
        final inv = await aiParseText(text, purpose: 'sale');
        await _fillFromDrafts(_draftsToMaps(inv), inv.client, inv.date);
      }
    } catch (e) {
      toast(context, e.toString().replaceFirst('Exception: ', ''));
    }
  }

  /// AI 语音记账：录音 → 语音转文字 → 解析填行
  Future<void> _aiVoice() async {
    try {
      _VoiceRecorder.takeContext = context;
      final rec = _VoiceRecorder();
      final audio = await rec.take();
      _VoiceRecorder.takeContext = null;
      if (audio == null) return;
      toast(context, '识别中…');
      // App 本地直连（用户要求）；Web 保持服务器（CORS 限制）
      if (kIsWeb) {
        final d = await Api.instance.uploadAudio('/ai/parse-voice?purpose=sale', audio.bytes, audio.name, audio.mime);
        final text = '${d['text'] ?? ''}';
        if (text.isNotEmpty) toast(context, '语音识别：$text');
        await _fillFromDrafts((d['items'] as List?) ?? [], '${d['client'] ?? ''}', '${d['date'] ?? ''}');
      } else {
        final inv = await aiParseVoice(audio.bytes, audio.mime, purpose: 'sale');
        await _fillFromDrafts(_draftsToMaps(inv), inv.client, inv.date);
      }
    } catch (e) {
      toast(context, e.toString().replaceFirst('Exception: ', ''));
    }
  }

  /// 识别结果 → 填店铺/日期 + 匹配已有商品填行（拍照/文字/语音共用）。
  /// 返回本次实际填充的商品行 id 列表（识别图按批次挂行=行级附件"批对批"；文字/语音无图可忽略返回值）
  Future<List<String>> _fillFromDrafts(List<dynamic> items, [String client = '', String date = '']) async {
    // 识别快于目录加载（本地镜像空/Web 网络慢）→ 先等 _items 就绪再匹配，
    // 防"库里有商品却报新增"（用户"扫描后显示新增，删除重输就好了"根因）
    if (_items.isEmpty) {
      var waited = 0;
      while (_items.isEmpty && waited < 2000) {
        await Future.delayed(const Duration(milliseconds: 100));
        waited += 100;
      }
    }
    _recognitionFilling = true; // 填行期间 unitCtrl 赋值触发 onUnitChanged 时不覆盖识别单价
    final recentNeeded = <_Row>[]; // 识别无价的行：循环后异步带出店铺最近价（try 外声明=finally 可见）
    try {
    // 购货单位：识别出的客户/店铺名匹配页面店铺列表（不自动新增——手写店铺名识别可能出错，避免污染店铺列表）
    if (client.isNotEmpty) {
      final m = _clients.where((cl) {
        final n = '${cl['name'] ?? ''}';
        return n.isNotEmpty && (n == client || n.contains(client) || client.contains(n));
      }).firstOrNull;
      if (m != null) {
        setState(() => _clientId = '${m['id'] ?? ''}');
      } else {
        toast(context, '识别到店铺「$client」，店铺列表未找到（可在店铺管理中先添加）');
      }
    }
    // 日期：识别出的单据日期（YYYY-MM-DD）
    if (date.isNotEmpty && RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(date)) {
      _dateCtrl.text = date;
    }
    if (items.isEmpty) {
      toast(context, '未识别到商品，请手动填写');
      return <String>[];
    }
    var filled = 0;
    var unmatched = 0;
    final rowIds = <String>[];
    for (final raw in items) {
      final name = '${raw['name'] ?? ''}'.trim();
      final qty = (raw['quantity'] as num?)?.toDouble() ?? 0;
      final price = (raw['price'] as num?)?.toDouble() ?? 0;
      final unit = '${raw['unit'] ?? ''}'.trim();
      // 识别匹配商品：**精确优先**；无精确时仅当"识别名≥2字且包含候选恰好1个"才关联——
      // 防"肝"误联"牛肝菌"（contains 双向匹配把短名强行联想成长名商品=伪胡编根源，用户抓证）
      _ItemOption? match;
      final exact = _items.where((it) => it.name == name).toList();
      if (exact.isNotEmpty) {
        match = exact.first;
      } else if (name.length >= 2) {
        final contains = _items.where((it) => it.name.contains(name) || name.contains(it.name)).toList();
        if (contains.length == 1) match = contains.first; // 多候选=歧义，不猜
      }
      Map<String, dynamic>? pr;
      if (match != null) {
        if (unit.isNotEmpty) {
          pr = match.prices.where((p) => '${p['unit']}' == unit).firstOrNull;
        }
        pr ??= match.prices.firstOrNull;
      }
      setState(() {
        // 识别填充行不固化日期：置空=跟随单据日期（用户改顶部日期后整单生效）；
        // 需要独立日期再点行内日期单独改（_pickRowDate）
        final row = (_rows.length == 1 && _rows.first.itemId == null && _rows.first.nameCtrl.text.trim().isEmpty)
            ? _rows.first
            : (_rows..add(_newRow())).last;
        if (row.rowId.isNotEmpty) rowIds.add(row.rowId);
        if (match != null && pr != null) {
          row.itemId = match.id;
          row.priceId = pr!['id'] as String?;
          row.quantity = qty;
          row.isReturn = qty < 0;
          row.salePrice = price > 0 ? price : (pr!['sale_price'] as num).toDouble();
          row.nameCtrl.text = match.name; // 识别命中商品库：名称也回填（否则输入框空白）
          row.unitCtrl.text = '${pr!['unit'] ?? unit}'; // 单位按商品管理（手写识别单位不可信，仅无商品库单位时兜底）
          row.qtyCtrl.text = qty == 0 ? '' : fmtNumInput(qty);
          if (price <= 0) recentNeeded.add(row); // 识别无价：待店铺最近价覆盖
          row.saleCtrl.text = fmtPrice(price > 0 ? price : (pr!['sale_price'] as num).toDouble());
        } else {
          // 识别出但商品库没有：名称/单位/数量/单价照填（提交时老板自动入库/店员提示添加）
          unmatched++;
          row.nameCtrl.text = name;
          row.unitCtrl.text = unit;
          row.quantity = qty;
          row.isReturn = qty < 0;
          row.salePrice = price;
          row.qtyCtrl.text = qty == 0 ? '' : fmtNumInput(qty);
          row.saleCtrl.text = fmtPrice(price);
        }
        filled++;
      });
    }
    toast(context,
        filled > 0
            ? '${client.isEmpty ? '' : '识别店铺「$client」·'}已导入 $filled 项商品${unmatched > 0 ? '（$unmatched 项不在商品库，名称已填入待确认）' : ''}'
            : '识别结果未匹配到已有商品，请手动填写');
    return rowIds;
    } finally {
      _recognitionFilling = false;
      if (recentNeeded.isNotEmpty) unawaited(_applyRecentPrices(recentNeeded));
    }
  }

  /// 识别无价的行：异步带出当前店铺最近一次该商品的单价（用户定案优先级 识别>店铺最近>商品库兜底；
  /// 覆盖只改价，单位保持商品库单位）
  Future<void> _applyRecentPrices(List<_Row> rows) async {
    try {
      if (rows.isEmpty || _clientId == null) return;
      final sales = await LocalDb.getAll('sales');
      final clientOf = {for (final s in sales) '${s['id'] ?? ''}': '${s['client_id'] ?? ''}'};
      final all = await LocalDb.getAll('sale_items');
      final items = _items;
      var changed = false;
      for (final row in rows) {
        if (row.itemId == null) continue;
        final mine = all.where((r) {
          final cid = '${r['client_id'] ?? ''}'.isNotEmpty
              ? '${r['client_id']}'
              : (clientOf['${r['sale_id'] ?? ''}'] ?? '');
          return cid == _clientId && '${r['item_id'] ?? ''}' == row.itemId;
        }).toList()
          ..sort((a, b) => '${b['happened_at'] ?? ''}'.compareTo('${a['happened_at'] ?? ''}'));
        if (mine.isEmpty) {
          // 无该店铺最近成交 → 等级价（该店铺价格组对应该商品售价）
          final item = items.where((x) => x.id == row.itemId).firstOrNull;
          if (item != null && await _applyGroupPrice(row, item)) changed = true;
          continue;
        }
        final sp = (mine.first['sale_price'] is num)
            ? (mine.first['sale_price'] as num).toDouble()
            : double.tryParse('${mine.first['sale_price']}') ?? 0;
        if (sp > 0) {
          row.salePrice = sp;
          row.saleCtrl.text = fmtPrice(sp);
          changed = true;
        }
      }
      if (changed && mounted) setState(() {});
    } catch (_) {}
  }

  /// 原生离线 FIFO 成本：本地流水派生批次（进货建批 → 出货/报损按时间序消耗），逐行消耗返回
/// 该行加权成本；批次不足回退商品档案进价。与服务器 FIFO 同口径（离线记账联网同步后成本一致）。
double _fifoCost(
    List<Map<String, dynamic>> buyRows,
    List<Map<String, dynamic>> saleRows,
    List<Map<String, dynamic>> lossRows,
    Map<String, List<Map<String, dynamic>>> cache,
    _Row r,
    Set<String> selfRowIds,
    Map<String, dynamic>? price) {
  final key = '${r.itemId}\u0000${r.unitCtrl.text.trim()}';
  var batches = cache[key];
  if (batches == null) {
    final unit = r.unitCtrl.text.trim();
    final b = <Map<String, dynamic>>[];
    for (final p in buyRows) {
      if ('${p['item_id']}' != r.itemId || '${p['unit']}' != unit) continue;
      b.add({
        'price': (p['purchase_price'] as num?)?.toDouble() ?? 0,
        'remaining': (p['quantity'] as num?)?.toDouble() ?? 0,
        't': '${p['happened_at'] ?? ''}|${p['id'] ?? ''}',
      });
    }
    // 历史退货行（负数量）= 退回库存的批次（按该行成本价），参与后续 FIFO 消耗
    for (final s in saleRows) {
      if ('${s['item_id']}' != r.itemId || '${s['unit']}' != unit) continue;
      final q = (s['quantity'] as num?)?.toDouble() ?? 0;
      if (q >= 0) continue;
      if (selfRowIds.contains('${s['id']}')) continue;
      b.add({
        'price': (s['cost_price'] as num?)?.toDouble() ?? 0,
        'remaining': -q,
        't': '${s['happened_at'] ?? ''}|${s['id'] ?? ''}',
      });
    }
    b.sort((a, b2) => '${a['t']}'.compareTo('${b2['t']}'));
    final events = <({double qty, String t})>[];
    for (final s in saleRows) {
      if ('${s['item_id']}' != r.itemId || '${s['unit']}' != unit) continue;
      if (selfRowIds.contains('${s['id']}')) continue; // 本单行尚未写入本地，排除
      final q = (s['quantity'] as num?)?.toDouble() ?? 0;
      if (q < 0) continue; // 退货已作为批次加入上方
      events.add((qty: -q, t: '${s['happened_at'] ?? ''}|${s['id'] ?? ''}'));
    }
    for (final l in lossRows) {
      if ('${l['item_id']}' != r.itemId || '${l['unit']}' != unit) continue;
      events.add((qty: -((l['qty'] as num?)?.toDouble() ?? 0), t: '${l['happened_at'] ?? ''}|${l['id'] ?? ''}'));
    }
    events.sort((a, b2) => a.t.compareTo(b2.t));
    for (final e in events) {
      var need = -e.qty;
      for (final bb in b) {
        if (need <= 0) break;
        final rem = (bb['remaining'] as num).toDouble();
        if (rem <= 0) continue;
        final use = rem < need ? rem : need;
        bb['remaining'] = rem - use;
        need -= use;
      }
    }
    batches = b;
    cache[key] = b;
  }
  // 消耗本行（先进先出，跨批次加权）
  var need = r.quantity;
  var cost = 0.0;
  for (final bb in batches) {
    if (need <= 0) break;
    final rem = (bb['remaining'] as num).toDouble();
    if (rem <= 0) continue;
    final use = rem < need ? rem : need;
    bb['remaining'] = rem - use;
    cost += use * (bb['price'] as num);
    need -= use;
  }
  if (need <= 0 && cost > 0) return cost / r.quantity;
  return (price?['purchase_price'] as num?)?.toDouble() ?? 0;
}

  Future<void> _submit() async {
    if (_clientId == null) {
      toast(context, '请选择店铺');
      return;
    }
    // 提交前兜底匹配：行名与库中商品全等（trim）→ 自动关联（防"已存在商品显示新增"→重复入库）；
    // 命中只关联不覆盖行内数量/价格；真不在库的才进下方新增弹窗
    for (final r in _rows) {
      if (r.itemId != null) continue;
      final nm = r.nameCtrl.text.trim();
      if (nm.isEmpty) continue;
      final hit = _items.where((x) => x.name == nm).firstOrNull;
      if (hit == null) continue;
      final pr = hit.prices
          .where((p) => '${p['unit']}' == r.unitCtrl.text.trim())
          .firstOrNull ?? hit.prices.firstOrNull;
      setState(() {
        r.itemId = hit.id;
        r.priceId = pr?['id'] as String?;
        r.nameCtrl.text = hit.name;
        if (r.unitCtrl.text.trim().isEmpty && pr != null) r.unitCtrl.text = '${pr['unit'] ?? ''}';
      });
    }
    // 名称手动输入但未入库的新商品：弹窗让用户决定是否加入商品库（不再静默自动入库）
    final newNames = _rows
        .where((r) => r.nameCtrl.text.trim().isNotEmpty && r.itemId == null)
        .map((r) => r.nameCtrl.text.trim())
        .toList();
    if (newNames.isNotEmpty) {
      final role = await Api.instance.getRole();
      if (role == 'staff') {
        toast(context, '「${newNames.join('、')}」不在商品库，请让老板先添加');
        return;
      }
      // 新商品入库分类选择：读商品分类目录（原生本地镜像/Web 直连），弹窗下拉选择（可无分类）
      var cats = await LocalDb.getAll('categories');
      cats = cats.where((x) => '${x['type'] ?? ''}' == 'item').toList()
        ..sort((a, b) => ((a['sort'] as num?)?.toInt() ?? 0).compareTo((b['sort'] as num?)?.toInt() ?? 0));
      if (kIsWeb) {
        try {
          final d = await Api.instance.get('/categories?type=item');
          cats = ((d['categories'] as List?) ?? []).cast<Map<String, dynamic>>();
        } catch (_) {}
      }
      String category = '';
      final picked = await showDialog<String>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDlg) => AlertDialog(
            title: const Text('新商品入库'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('「${newNames.join('、')}」不在商品库，是否加入？\n（不加入则本次无法提交）'),
                const SizedBox(height: 12),
                Text('入库分类', style: TextStyle(fontSize: 13, color: Theme.of(ctx).extension<TaozhuColors>()!.textSub)),
                const SizedBox(height: 6),
                DropdownButton<String>(
                  value: category,
                  isExpanded: true,
                  items: [
                    const DropdownMenuItem(value: '', child: Text('无分类')),
                    // 两级结构（对齐 _changeCategory）：父分类 + 缩进子分类
                    for (final p in cats.where((x) => (x['parent_id'] as String? ?? '').isEmpty))
                      ...[
                        DropdownMenuItem(value: '${p['id']}', child: Text('${p['name'] ?? ''}')),
                        for (final ch in cats.where((x) => '${x['parent_id']}' == '${p['id']}'))
                          DropdownMenuItem(
                            value: '${ch['id']}',
                            child: Padding(
                              padding: const EdgeInsets.only(left: 24),
                              child: Text('${ch['name'] ?? ''}'),
                            ),
                          ),
                      ],
                  ],
                  onChanged: (v) => setDlg(() => category = v ?? ''),
                ),
              ],
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, 'no'), child: const Text('不加入')),
              FilledButton(onPressed: () => Navigator.pop(ctx, 'yes'), child: const Text('加入商品库')),
            ],
          ),
        ),
      );
      if (picked != 'yes') return;
      // category 变量存的是分类 id（Dropdown value）→ 解析名称为快照 + 传 id 关联
      final catName = category.isEmpty
          ? ''
          : '${cats.where((x) => '${x['id']}' == category).firstOrNull?['name'] ?? ''}';
      final created = <String, String>{};
      for (final r in _rows) {
        final name = r.nameCtrl.text.trim();
        if (name.isEmpty || r.itemId != null) continue;
        var id = created[name];
        if (id == null) {
          final nid = await _createItem(name,
              unit: r.unitCtrl.text.trim(), price: r.salePrice,
              category: catName, categoryId: category);
          if (nid == null) return;
          id = nid;
          created[name] = nid;
        }
        final opt = _items.where((x) => x.id == id).firstOrNull;
        if (opt != null) {
          setState(() {
            r.itemId = opt.id;
            final pr = opt.prices
                .where((x) => '${x['unit']}' == r.unitCtrl.text.trim())
                .firstOrNull ?? opt.prices.firstOrNull;
            r.priceId = pr?['id'] as String?;
            r.nameCtrl.text = opt.name;
          });
        }
      }
    }
    // 校验：有名称、有数量、有单位（默认件）即可提交；价格可直接手填
    for (final r in _rows) {
      final name = r.nameCtrl.text.trim();
      if (name.isEmpty && r.itemId == null) continue; // 空行忽略
      if (r.itemId == null) {
        toast(context, '「$name」尚未添加到商品库，提交失败');
        return;
      }
      if (r.quantity == 0) {
        toast(context, '请填写「${name.isNotEmpty ? name : '商品'}」的数量');
        return;
      }
      if (r.unitCtrl.text.trim().isEmpty) r.unitCtrl.text = '件';
    }
    final valid = _rows.where((r) => r.itemId != null && r.quantity != 0).toList();
    if (valid.isEmpty) {
      toast(context, '请填写完整的商品明细');
      return;
    }
    // 库存不足软提醒（不拦截，可强交；退货行不加库存，跳过）
    final lowStocks = <String>[];
    for (final r in valid) {
      if (r.quantity < 0) continue;
      final opt = _items.where((x) => x.id == r.itemId).firstOrNull;
      final price = opt?.prices.where((p) => p['id'] == r.priceId).firstOrNull;
      final stock = ((price?['stock'] as num?)?.toDouble() ?? 0);
      if (stock > 0 && r.quantity > stock) {
        lowStocks.add('${opt?.name}（${r.quantity} > 库存 $stock${price?['unit']}）');
      }
    }
    if (lowStocks.isNotEmpty) {
      toast(context, '库存不足提醒：${lowStocks.take(2).join('；')}');
    }
    setState(() => _busy = true);
    // 写本地优先：构建完整 payload → 落本地库（立即可见）→ 入待推送队列 → debounce push
    final saleId = _saleId;
    final clientName = _clients.where((c) => c['id'] == _clientId).firstOrNull?['name'] as String? ?? '';
    // 单据日期 = 明细行最大日期（行独立日期，分组/对账以最新行为准）
    final orderDate = valid
        .map((r) => r.happenedAt.trim().isEmpty ? _dateCtrl.text.trim() : r.happenedAt.trim())
        .reduce((a, b) => a.compareTo(b) >= 0 ? a : b);
    final itemsPayload = <Map<String, dynamic>>[];
    var totalCalc = 0.0;
    // 出货成本（进价快照）：手动进价（>0）优先；留空=FIFO 批次先进先出（与服务器同口径）——
    // 原生离线用本地流水派生批次（进货建批→出货/报损消耗）；Web 留空不传由服务端算
    final buyRows = kIsWeb ? null : await LocalDb.getAll('purchase_items');
    final saleRows = kIsWeb ? null : await LocalDb.getAll('sale_items');
    final lossRows = kIsWeb ? null : await LocalDb.getAll('loss_records');
    final selfRowIds = {for (final r in valid) r.rowId}; // 本单行排除（尚未写入本地，避免自耗）
    final fifoCache = <String, List<Map<String, dynamic>>>{}; // itemId\u0000unit → 剩余批次（可变）
    for (final (i, r) in valid.indexed) {
      final opt = _items.where((x) => x.id == r.itemId).firstOrNull;
      final price = opt?.prices.where((p) => p['id'] == r.priceId).firstOrNull;
      // 存储浮点原值（对齐参考项目 REAL：本地镜像/提交不取整；舍入配置只在统计/欠款/展示层换算）
      final amount = r.quantity * r.salePrice;
      totalCalc += amount;
      final manualCost = double.tryParse(r.costCtrl.text.trim()) ?? 0;
      final isRet = r.quantity < 0;
      final costPrice = isRet
          // 退货：按手动进价/档案进价恢复成本（库存加回），不走 FIFO 消耗
          ? (manualCost > 0 ? manualCost : (price?['purchase_price'] as num?)?.toDouble() ?? 0)
          : (manualCost > 0
              ? manualCost
              : (kIsWeb
                  ? (price?['purchase_price'] ?? 0)
                  : _fifoCost(buyRows!, saleRows!, lossRows!, fifoCache, r, selfRowIds, price)));
      // 折合计数由商品管理 per 统一决定（不再交易页手填）：per>0 → 数量×per；否则不折合
      final autoCount = _autoCount(r);
      // 批量直编：行保留各自原单号（该日可能多单，统一挂新单会把原单行搬走→本地/服务器错乱）
      final rowSaleId = isDateRows ? (r.origSaleId.isNotEmpty ? r.origSaleId : saleId) : saleId;
      final rowPayload = {
        'id': r.rowId, // 复用预生成的行级 id（顶栏整单凭证批量挂行依赖行 id 一致）
        'sale_id': rowSaleId,
        'client_id': _clientId,
        'item_id': r.itemId,
        'item_name': opt?.name ?? r.nameCtrl.text.trim(),
        'unit': r.unitCtrl.text.trim(),
        'quantity': r.quantity,
        'count_qty': autoCount != r.quantity ? autoCount : null,
        'sale_price': r.salePrice,
        'cost_price': costPrice,
        if (manualCost > 0) 'cost_manual': true, // 老板手动进价标记：服务端同步时用该值，不再按 FIFO 重算
        'amount': amount,
        'happened_at': r.happenedAt.trim().isEmpty ? orderDate : r.happenedAt.trim(),
        'note': r.note.trim().isEmpty ? _noteCtrl.text.trim() : r.note, // 整单备注填充空行（落地整单框，不覆盖已填行备注）
        'sort': i, // 行序=展示/插入顺序（服务端/账本按 sort 展开，插入行不再排末尾）
      };
      r.itemsPayload = rowPayload;
      itemsPayload.add(rowPayload);
    }
    final payload = {
      'id': saleId,
      'client_id': _clientId,
      'client_name': clientName,
      'happened_at': orderDate,
      'note': _noteCtrl.text.trim(),
      'total': totalCalc,
      'items': itemsPayload,
    };
    if (kIsWeb) {
      // Web 无本地库/同步队列：直连服务端。
      // 批量直编：按原单分组 PATCH（各组保留原单号，只提交组内行）；
      // 编辑：PATCH /sales/:id 全量替换；新建：POST /sales（sync_key 幂等）
      final webItems = [
        for (final (i, r) in valid.indexed)
          {
            'id': r.rowId, // 保留原行 id（服务端重建明细时不换新 id，行级附件不孤儿化）
            'price_id': r.priceId,
            'item_id': r.itemId, // 快照行（商品已删/停用）price_id 空时服务端按行内值直写
            'unit': r.unitCtrl.text.trim(),
            'quantity': r.quantity,
            'count_qty': _autoCount(r) != r.quantity ? _autoCount(r) : null,
            'sale_price': r.salePrice,
            // Web 留空=不传（服务端跟随最近进货价）；手动填 >0 才传（老板才生效）
            if ((double.tryParse(r.costCtrl.text.trim()) ?? 0) > 0) 'cost_price': double.tryParse(r.costCtrl.text.trim()),
            'happened_at': r.happenedAt.trim().isEmpty ? orderDate : r.happenedAt.trim(),
            'note': r.note.trim().isEmpty ? _noteCtrl.text.trim() : r.note,
            'sort': i, // 行序=展示顺序（服务端按 sort 存储，插入行不排末尾）
          },
      ];
      try {
        if (isDateRows) {
          final byOrder = <String, List<_Row>>{};
          for (final r in valid) {
            final oid = r.origSaleId.isNotEmpty ? r.origSaleId : saleId;
            (byOrder[oid] ??= []).add(r);
          }
          // 全局 sort 索引：按 valid 全量顺序连续递增（不是每组从 0 重计）——
          // 否则同一天多单时每单 sort 都 0,1,2…，账本按"订单 id→sort"排会交错（用户"3号4号批次乱"根因）。
          // 批次序=订单创建序，批内=全量录入序（识别/扫描实际顺序）。
          final globalSort = <String, int>{};
          for (final (gi, r) in valid.indexed) globalSort[r.rowId] = gi;
          for (final e in byOrder.entries) {
            // 批量直编只改日期/数量/价格：不传 client_id（防串改店铺归属）与整单 note（防清空），
            // items 逐行带原 id + 原行备注；sort 用全局索引保持批内录入序
            await Api.instance.patch('/sales/${e.key}', {
              'happened_at': orderDate,
              'items': [
                for (final (i, r) in e.value.indexed)
                  {
                    'id': r.rowId,
                    'price_id': r.priceId,
                    'item_id': r.itemId,
                    'unit': r.unitCtrl.text.trim(),
                    'quantity': r.quantity,
                    'sale_price': r.salePrice,
                    if ((double.tryParse(r.costCtrl.text.trim()) ?? 0) > 0) 'cost_price': double.tryParse(r.costCtrl.text.trim()),
                    'happened_at': r.happenedAt.trim().isEmpty ? orderDate : r.happenedAt.trim(),
                    'note': r.note,
                    'sort': globalSort[r.rowId] ?? i,
                  },
              ],
            });
          }
        } else if (_editing) {
          await Api.instance.patch('/sales/$saleId', {
            'client_id': _clientId, 'happened_at': orderDate, 'note': _noteCtrl.text.trim(), 'items': webItems,
          });
        } else {
          // 服务端生成单据 id（去单据化后行即主记录）：返回 id 供识别原图附件挂载——
          // 此前用本地预生成 _saleId 挂附件与真实单据 id 不一致 = Web 端附件看不到的根因
          final r = await Api.instance.post('/sales', {
            'client_id': _clientId, 'happened_at': orderDate, 'note': _noteCtrl.text.trim(),
            'sync_key': '${DateTime.now().millisecondsSinceEpoch}-${Random().nextInt(0x7fffffff)}',
            'items': webItems,
          });
          if (r is Map && '${r['id'] ?? ''}'.isNotEmpty) {
            _webSaleId = '${r['id']}';
          }
        }
        toast(context, '已保存');
        _submitted = true;
        // 提交成功后才上传识别原图附件（Web）：新建用服务端返回的真实单据 id，
        // 编辑/批量直编用现有单 id（批量直编挂真实原单）——挂错 id 会导致 Web 端"附件看不到"
        if (kIsWeb) unawaited(_uploadPending(
            _webSaleId.isNotEmpty
                ? _webSaleId
                : (isDateRows && _orderIds.isNotEmpty ? _orderIds.first : saleId),
            valid));
      } catch (e) {
        toast(context, e.toString().replaceFirst('Exception: ', ''));
      } finally {
        if (mounted) setState(() => _busy = false);
      }
      if (mounted) Navigator.pop(context, true);
      return;
    }
    // 先写本地库（列表/账本立即可见，不卡网络）：整单镜像 + 行级 store 双写——
    // 账本/统计/对账读行级 sale_items（去单据化）；批量直编不改单号，不新建整单镜像
    if (!isDateRows) await LocalDb.upsertOne('sales', payload);
    for (final r in valid) {
      final rowPayload = Map<String, dynamic>.from(r.itemsPayload ?? {});
      if (rowPayload.isNotEmpty && r.rowId.isNotEmpty) {
        await LocalDb.upsertOne('sale_items', rowPayload);
      }
    }
    // 入待推送队列：按商品行逐行入队（去单据化——同步实体是 sale_item 商品行，不再有"整单"）
    final keptIds = <String>{};
    for (final r in valid) {
      final rowPayload = Map<String, dynamic>.from(r.itemsPayload ?? {});
      if (rowPayload.isNotEmpty && r.rowId.isNotEmpty) {
        keptIds.add(r.rowId);
        await SyncService.enqueueChange(
          entityType: 'sale_item',
          entitySyncId: r.rowId,
          action: 'upsert',
          payload: rowPayload,
        );
      }
    }
    // 原生保存成功（本地已落库 + 入队）→ 立即置位"已提交"：退出页面不再走"未保存取消"的
    // 附件清理。此前 _submitted 只在 Web 分支置位，原生保存后退出会把本单凭证图当
    // "未保存附件"删光（0.17.520~522 微信分享图片记账附件丢失的根因）。
    _submitted = true;
    // 编辑/批量直编：原单行被删除的行 → 行级 delete（防"删的行服务端复活"）
    if (_editing || isDateRows) {
      final removedIds = _origItemIds.difference(keptIds);
      for (final rid in removedIds) {
        await SyncService.cleanupLocalAttachmentsOf('sale_item', rid); // 删行附件引用+本地副本（不残留）
        await LocalDb.deleteOne('sale_items', rid);
        // 同步更新整单镜像 items（我的页统计卡/同步面板的"本店笔数"按整单镜像 items 算——
        // 只删行级会导致镜像残留旧行，"删了笔数还在"；批量直编每行保留各自原单号）
        final orderId = _rowSaleId[rid] ?? saleId;
        if (orderId.isNotEmpty) {
          final order = await LocalDb.getOne('sales', orderId);
          if (order != null) {
            final oldItems = ((order['items'] as List?) ?? []).cast<Map<String, dynamic>>();
            final updated = oldItems.where((it) => '${it['id'] ?? ''}' != rid).toList();
            if (updated.isEmpty) {
              await LocalDb.deleteOne('sales', orderId);
            } else {
              await LocalDb.upsertOne('sales',
                  Map<String, dynamic>.from(order)..['items'] = updated);
            }
          }
        }
        await SyncService.enqueueChange(
          entityType: 'sale_item', entitySyncId: rid, action: 'delete',
          payload: {
            'id': rid,
            'sale_id': orderId,
            'client_id': _clientId ?? '',
          },
        );
      }
    }
    // 使用频率计数（本地，影响记单页商品排序）
    await Freq.bump(valid.map((r) => r.priceId ?? ''));
    await Freq.bumpClient(_clientId ?? '');
    for (final r in valid) {
      await Freq.saveLastQty(r.priceId ?? '', r.quantity.abs()); // 退货不污染"上次数量"（保持正数）
    }
    toast(context, _editing
        ? '已保存，正在同步'
        : '已提交，合计 ¥${fmtMoney(_grossTotal)}${_returnTotal < 0 ? '（退货 -¥${fmtMoney(-_returnTotal)}）' : ''}');
    // 关键事件实时落日志（日志页可即时查看，便于复现）＋通知账本/统计页刷新
    // （选择店铺弹层的笔数/欠款、顶部结余随本地镜像立即更新，不再等重启/同步）
    appLog('sync', '本地保存出货 ${valid.length} 行（${_editing ? '编辑' : '新增'}），已入队待推送${_pendingGroups.isNotEmpty ? '，识别图 ${_pendingGroups.length} 组待上传为行凭证' : ''}', level: 'info');
    SyncService.version.notifyListeners();
    // 提交成功后才上传识别原图附件（App 本地写完入队后）；
    // 批量直编挂真实原单 id（dateRows 无 _saleId 真实单，此前挂临时 id=账本查不到=附件不显示）
    unawaited(_uploadPending(isDateRows && _orderIds.isNotEmpty ? _orderIds.first : saleId, valid));
    if (mounted) Navigator.pop(context, true);
    if (mounted) setState(() => _busy = false);
  }

  /// 新建一行：预生成行级 id（保存时 itemsPayload 复用同一 id——
  /// 顶栏整单凭证批量挂行依赖它与保存入库的明细行一致）
  _Row _newRow() => _Row()
    ..rowId = 'si${DateTime.now().microsecondsSinceEpoch}${Random().nextInt(0x7fffffff)}';

  /// 单据/明细行 id → 排序键：提取数字段中「时间戳段」（s/p=毫秒 13 位、si/pi=微秒 16 位）
  /// 补零，字典序=时间序。随机尾位数不定（1-10 位）参与比较会按位数分组主导字典序
  /// =批次乱序根因；非标准前缀 id 回退原串比较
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

  /// 复制上一笔出货单：预填店铺与明细，可修改后提交。
  /// Web 直连 /sales?limit=1；原生零网络——读本地镜像按 happened_at 取最近一笔
  Future<void> _copyLast() async {
    try {
      Map<String, dynamic>? last;
      if (kIsWeb) {
        final d = await Api.instance.get('/sales?limit=1');
        // 去单据化主结构：优先行级 sale_items（组装最近一笔），否则整单嵌套兼容
        final rows = (d['sale_items'] as List?) ?? [];
        if (rows is List && rows.isNotEmpty) {
          final grouped = <String, List<Map<String, dynamic>>>{};
          for (final r in rows.cast<Map<String, dynamic>>()) {
            final oid = '${r['sale_id'] ?? ''}';
            if (oid.isEmpty) continue;
            (grouped[oid] ??= []).add(r);
          }
          if (grouped.isNotEmpty) {
            final lastOid = grouped.keys.last;
            final items = grouped[lastOid]!;
            last = {
              'id': lastOid, 'client_id': items.first['client_id'] ?? '',
              'client_name': items.first['client_name'] ?? '',
              'happened_at': items.first['happened_at'] ?? '',
              'note': items.first['note'] ?? '',
              'items': items,
            };
          }
        }
        last ??= ((d['sales'] as List?) ?? []).cast<Map<String, dynamic>>().firstOrNull;
      } else {
        // 本地行级主记录优先组装最近一笔；整单镜像兜底
        final rowSales = await LocalDb.getAll('sale_items');
        if (rowSales.isNotEmpty) {
          rowSales.sort((a, b) => '${b['happened_at'] ?? ''}'.compareTo('${a['happened_at'] ?? ''}'));
          final lastOid = '${rowSales.first['sale_id'] ?? ''}';
          if (lastOid.isNotEmpty) {
            final items = rowSales.where((r) => '${r['sale_id']}' == lastOid).toList();
            last = {
              'id': lastOid, 'client_id': items.first['client_id'] ?? '',
              'client_name': items.first['client_name'] ?? '',
              'happened_at': items.first['happened_at'] ?? '',
              'note': items.first['note'] ?? '',
              'items': items,
            };
          }
        }
        last ??= await (() async {
          final sales = await LocalDb.getAll('sales');
          sales.sort((a, b) => '${b['happened_at'] ?? ''}'.compareTo('${a['happened_at'] ?? ''}'));
          return sales.firstOrNull;
        })();
      }
      if (last == null) {
        toast(context, '暂无历史出货单');
        return;
      }
      final order = last!; // 已判空，安全解包（闭包内可空提升失效）
      final items = ((order['items'] as List?) ?? []).cast<Map<String, dynamic>>();
      setState(() {
        _clientId = order['client_id'] as String?;
        _rows.clear();
        for (final it in items) {
          final itemId = '${it['item_id']}';
          final unit = '${it['unit'] ?? ''}';
          final opt = _items.where((x) => x.id == itemId).firstOrNull;
          final price = opt?.prices.where((p) => '${p['unit']}' == unit).firstOrNull;
          if (opt == null || price == null) continue;
          final qty = (it['quantity'] as num?)?.toDouble() ?? 0;
          final sp = (it['sale_price'] as num?)?.toDouble() ?? 0;
          final row = _newRow()
            ..itemId = itemId
            ..priceId = price?['id'] as String?
            ..quantity = qty
            ..isReturn = qty < 0
            ..salePrice = sp
            ..happenedAt = '${it['happened_at'] ?? ''}'
            ..nameCtrl.text = '${it['item_name'] ?? opt?.name ?? ''}'
            ..unitCtrl.text = unit
            ..qtyCtrl.text = qty == 0 ? '' : fmtNumInput(qty)
            ..saleCtrl.text = fmtPrice(sp)
            ..costCtrl.text = ((it['cost_price'] as num?)?.toDouble() ?? 0) > 0 ? fmtPrice((it['cost_price'] as num).toDouble()) : '';
          _rows.add(row);
        }
        if (_rows.isEmpty) _rows.add(_newRow());
      });
      toast(context, '已复制上一笔出货单，可修改后提交');
    } catch (e) {
      toast(context, e.toString().replaceFirst('Exception: ', ''));
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).extension<TaozhuColors>()!;
    // 底部提交栏：暗色跟随主题（非固定 0xFF1C1C1E 死黑）；亮色保持原卡片白
    final navColor = Theme.of(context).brightness == Brightness.dark
        ? Color.lerp(c.primary, Colors.black, 0.45)
        : c.card;
    return Scaffold(
      extendBodyBehindAppBar: true, // body 背景延伸到 AppBar 后：顶部单层背景（对齐统计页；两层叠加=半透明渐变条）
      appBar: AppBar(
        actions: [
          IconButton(
            tooltip: '复制上一单',
            icon: const Icon(Icons.copy_all_outlined),
            onPressed: _busy ? null : _copyLast,
          ),
          IconButton(
            tooltip: '进价顺序',
            icon: const Icon(Icons.price_change_outlined),
            onPressed: _busy ? null : _showCostOrderDlg,
          ),
          PopupMenuButton<String>(
            tooltip: 'AI 记账（拍照/文字/语音）',
            icon: const Icon(Icons.auto_awesome_outlined),
            onSelected: (v) {
              if (v == 'photo') _aiParse();
              if (v == 'text') _aiText();
              if (v == 'voice') _aiVoice();
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'photo', child: ListTile(leading: Icon(Icons.camera_alt_outlined), title: Text('拍照识别'), contentPadding: EdgeInsets.zero)),
              PopupMenuItem(value: 'text', child: ListTile(leading: Icon(Icons.keyboard_outlined), title: Text('文字记账'), contentPadding: EdgeInsets.zero)),
              PopupMenuItem(value: 'voice', child: ListTile(leading: Icon(Icons.mic_outlined), title: Text('语音记账'), contentPadding: EdgeInsets.zero)),
            ],
          ),
        ],
      ),
      body: Stack(
        children: [
          Positioned.fill(child: themePageBackground(context)),
          SafeArea(
            bottom: false,
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 56, 16, 16), // top=AppBar 内容区高，防被透明 AppBar 盖
              children: [
          _infoCard(),
          const SizedBox(height: 10),
          for (int i = 0; i < _rows.length; i++) ...[
            _insertBar(i),
            _buildRow(i),
          ],
          const SizedBox(height: 10),
          // 添加商品（提交栏固定在底部悬浮）
          OutlinedButton.icon(
            onPressed: () => setState(
                () => _rows.add(_newRow()..happenedAt = _dateCtrl.text.trim())),
            icon: const Icon(Icons.add, size: 18),
            label: const Text('添加商品'),
            style: OutlinedButton.styleFrom(
              foregroundColor: c.primary,
              side: BorderSide(color: c.primary.withOpacity(0.5)),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            ),
          ),
        ],
        ),
          ),
        ],
      ),
      // 底部悬浮栏：合计 + 提交 固定可见，长单无需滚到底
      bottomNavigationBar: SafeArea(
        child: Container(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
          decoration: BoxDecoration(
            color: navColor,
            border: Border(top: BorderSide(color: c.divider)),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('合计', style: TextStyle(fontSize: 12, color: c.textSub)),
                    Text('¥${fmtMoney(_grossTotal)}',
                        style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: c.danger)),
                    if (_returnTotal < 0)
                      Text('退货 -¥${fmtMoney(-_returnTotal)}',
                          style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: c.warning)),
                  ],
                ),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  minimumSize: const Size(140, 48),
                  backgroundColor: c.primary,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                ),
                onPressed: _busy ? null : _submit,
                child: Text(_busy ? '提交中…' : (_editing ? '保存修改' : '提交出货单')),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 填充式输入框装饰（圆角 12、无边框、聚焦主色描边）
  InputDecoration _fieldDec({IconData? icon, String? label, String? hint}) {
    final c = Theme.of(context).extension<TaozhuColors>()!;
    return InputDecoration(
      labelText: label,
      hintText: hint,
      prefixIcon: icon == null ? null : Icon(icon, size: 20, color: c.textSub),
      filled: true,
      fillColor: c.field,
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
      enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: c.primary, width: 1.4),
      ),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
    );
  }

  /// 卡片（主题卡片底、radius 16）
  Widget _card(Widget child) {
    final c = Theme.of(context).extension<TaozhuColors>()!;
    return Container(
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(16),
      ),
      child: child,
    );
  }

  /// 店铺 + 日期信息卡
  Widget _infoCard() {
    final c = Theme.of(context).extension<TaozhuColors>()!;
    return _card(Padding(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          DropdownButtonFormField<String>(
            value: _clientId, // 动态 value：识别回填店铺名后随 setState 立即显示（initialValue 只生效首帧）
            decoration: _fieldDec(icon: Icons.storefront, label: '店铺'),
            items: _clients
                .map((c) => DropdownMenuItem(value: c['id'] as String, child: Text(c['name'] as String)))
                .toList(),
            onChanged: (v) => setState(() => _clientId = v),
          ),
          const SizedBox(height: 10),
          DateField(
            controller: _dateCtrl,
            icon: Icons.calendar_today_outlined,
            label: _editing ? '日期（新加商品默认）' : '日期',
            hint: '点击选择日期（可补录历史）',
            onChanged: (_) => setState(() {
              // 批量直编：改批量日期=全部行改期（行级独立日期清空统一跟随新日期，
              // 对齐小程序"批量日期（全部行改期）"；普通/编辑模式只影响新行与无独立日期的行）
              if (widget.dateRows != null && widget.dateRows!.isNotEmpty) {
                for (final r in _rows) r.happenedAt = '';
              }
            }),
          ),
          if (_editing)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text('每行商品可有自己的日期：点行内日期可单独修改，改某一行的日期不影响其他行。',
                  style: TextStyle(fontSize: 11, color: Theme.of(context).extension<TaozhuColors>()!.textSub, height: 1.4)),
            ),
          const SizedBox(height: 10),
          // 整单备注（批量直编不显示：该模式按原单分组保存，整单备注属于各自原单，改了存不上是假入口——
          // 要改备注请用每行「行备注」框）
          if (!isDateRows)
            TextField(
              controller: _noteCtrl,
              style: TextStyle(color: c.textMain),
              decoration: _fieldDec(icon: Icons.notes_outlined, label: '备注（可留空）'),
            ),
          // 整单通用附件（当天单据共用的凭证：送货单/发货单等）；行级附件在各商品行单独加。
          // 识别/分享原图已"识别即挂载"为本单凭证（App 本地/Web 保存后直传），不再显示预览卡片
          const SizedBox(height: 4),
          Card(
            margin: EdgeInsets.zero,
            elevation: 0,
            color: c.primary.withOpacity(0.06),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            child: ListTile(
              dense: true,
              visualDensity: const VisualDensity(horizontal: 0, vertical: -2),
              leading: const Icon(Icons.image_outlined, size: 20, color: Color(0xFF409EFF)),
              title: const Text('整单凭证（自动关联全部商品）', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
              subtitle: const Text('上传一张凭证自动存到该单每个商品行', style: TextStyle(fontSize: 11)),
              trailing: const Icon(Icons.chevron_right, size: 20),
              onTap: () => showAttachmentViewer(
                  context, 'sale',
                  // 批量直编：上传/查看挂真实原单 id（此前挂临时 _saleId=账本按真实单 id 查不到=附件不显示）；
                  // 查看器 orderIds 双查覆盖该日全部原单
                  _orderIds.isNotEmpty ? _orderIds.first : _saleId,
                  '出货单附件',
                  lineIds: [
                    for (final r in _rows)
                      if (r.rowId.isNotEmpty) r.rowId,
                  ],
                  orderIds: [
                    ..._orderIds,
                    if (_saleId.isNotEmpty && !_orderIds.contains(_saleId)) _saleId,
                  ]),
            ),
          ),
        ],
      ),
    ));
  }

  /// 行上方插入条：点击在该行上方插入一行（补识别漏行/调整顺序与凭证一致）。
  /// 独立细条不占行头宽度（行头放 ➕ 会挤压商品名输入框，用户反馈只显示一个字）
  /// 点击插入条：弹「补录/新商品」二选一——补录=并入上方行原单（共享整单凭证），
  /// 新商品=独立新单（附件单独挂）；对齐用户"补录和新商品插入方式显著分开"
  Future<void> _promptInsert(int i) async {
    final mode = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.merge_type),
              title: const Text('补录（并入上方原单）'),
              subtitle: const Text('补漏的商品，整单凭证共享可见'),
              onTap: () => Navigator.pop(ctx, 'merge'),
            ),
            ListTile(
              leading: const Icon(Icons.note_add_outlined),
              title: const Text('新商品（独立新单）'),
              subtitle: const Text('补的不是原单商品，单独成一单、附件单独挂'),
              onTap: () => Navigator.pop(ctx, 'new'),
            ),
          ],
        ),
      ),
    );
    if (mode == null || !mounted) return;
    setState(() {
      final row = _newRow()..happenedAt = _dateCtrl.text.trim();
      // 补录：归入上方行原单（插入位置=提交位置，整单凭证挂原单时插入行同单可见）；
      // 新商品：保持独立新单（保存时行级落库/独立成单）
      if (mode == 'merge' && i > 0 && _rows[i - 1].origSaleId.isNotEmpty) {
        row.origSaleId = _rows[i - 1].origSaleId;
        _rowSaleId[row.rowId] = row.origSaleId;
      }
      _rows.insert(i, row);
    });
  }

  Widget _insertBar(int i) {
    final c = Theme.of(context).extension<TaozhuColors>()!;
    return InkWell(
      onTap: () => _promptInsert(i),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          children: [
            Expanded(child: Divider(color: c.primary.withOpacity(0.25), height: 1)),
            const SizedBox(width: 8),
            Icon(Icons.add_circle_outline, size: 15, color: c.primary.withOpacity(0.7)),
            const SizedBox(width: 4),
            Text('在此上方插入', style: TextStyle(fontSize: 12, color: c.primary.withOpacity(0.7))),
            const SizedBox(width: 8),
            Expanded(child: Divider(color: c.primary.withOpacity(0.25), height: 1)),
          ],
        ),
      ),
    );
  }

  Widget _buildRow(int i) {
    final row = _rows[i];
    final c = Theme.of(context).extension<TaozhuColors>()!;
    final txtStyle = TextStyle(color: c.textMain);
    final item = row.itemId == null ? null : _items.where((x) => x.id == row.itemId).firstOrNull;
    final name = row.nameCtrl.text.trim();
    final unmatched = name.isNotEmpty && item == null;
    return _card(Padding(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: c.primary.withOpacity(0.12),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Center(
                  child: Text('${i + 1}',
                      style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: c.primary)),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: TextField(
                  controller: row.nameCtrl,
                  style: txtStyle,
                  decoration: _fieldDec(label: '商品名称（可输入或选择）'),
                  onChanged: (v) => _onNameChanged(row, v),
                  onTapOutside: (_) {
                    // 手指正按在候选上：不要启动收起定时器（否则按住稍久列表先消失，点击落空）
                    if (_suggestDownAt != null) return;
                    _suggestClearTimer?.cancel();
                    _suggestClearTimer = Timer(const Duration(milliseconds: 600), () {
                      if (mounted && _suggestFor == row) {
                        setState(() {
                          _suggestFor = null;
                          _suggests = const [];
                        });
                      }
                    });
                  },
                ),
              ),
              const SizedBox(width: 4),
              // 退货开关（三端一致）：数量/金额记为负数、库存加回、欠款减少；
              // 行日期可单独改（补录前一两天的退货）
              TextButton(
                onPressed: () => setState(() {
                  row.isReturn = !row.isReturn;
                  row.quantity = -row.quantity;
                  // 输入框同步符号（键盘 "-" 键/再点退货都能看到当前状态）
                  row.qtyCtrl.text = row.quantity == 0
                      ? (row.isReturn ? '-' : '')
                      : fmtNumInput(row.quantity);
                }),
                style: TextButton.styleFrom(
                  minimumSize: const Size(0, 30),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  foregroundColor: row.isReturn ? c.danger : c.textSub,
                  backgroundColor: row.isReturn ? c.danger.withOpacity(0.10) : null,
                ),
                child: Text(row.isReturn ? '退货' : '退',
                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
              ),
              const SizedBox(width: 4),
              // 行级附件：该条商品独立凭证（仅编辑已有明细行；新建未提交行无行 id）
              if (row.rowId.isNotEmpty) ...[
                const SizedBox(width: 4),
                IconButton(
                  tooltip: '该行凭证附件',
                  icon: const Icon(Icons.image_outlined, size: 20, color: Color(0xFF409EFF)),
                  onPressed: () => showAttachmentViewer(context, 'sale_item', row.rowId,
                      '出货明细行凭证', lineIds: [row.rowId],
                      // 批量直编（dateRows）：页内全部原单+本页新单一起聚合——识别图挂新单
                      // （sale/{_saleId}）在其他原单的行上也能看到；单页模式按行所属单聚合
                      orderIds: isDateRows
                          ? [..._orderIds, if (_saleId.isNotEmpty) _saleId]
                          : [row.origSaleId.isNotEmpty ? row.origSaleId : _saleId]),
                ),
              ],
              // 删除：头部只留 序号+商品名+附件+删除，商品名不被图标挤没
              IconButton(
                tooltip: '删除此商品',
                icon: Icon(Icons.delete_outline, color: c.danger),
                onPressed: _rows.length > 1 ? () => setState(() => _rows.removeAt(i)) : null,
              ),
            ],
          ),
          if (_suggestFor == row && _suggests.isNotEmpty) ...[
            const SizedBox(height: 6),
            Padding(
              padding: const EdgeInsets.only(left: 44),
              child: Container(
                decoration: BoxDecoration(
                  color: c.card,
                  border: Border.all(color: c.primary.withOpacity(0.35)),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var si = 0; si < _suggests.length; si++)
                      Listener(
                        // 原始指针判定：输入法/焦点变化会把 InkWell.onTap 吞掉（首次联想点不上，
                        // 重新输入后再点才行）；pointer down/up 不参与手势竞争，抬起即选中。
                        behavior: HitTestBehavior.opaque,
                        onPointerDown: (e) {
                          _suggestClearTimer?.cancel();
                          _suggestDownAt = e.position;
                          _suggestDragged = false;
                        },
                        onPointerMove: (e) {
                          final d = _suggestDownAt;
                          if (d != null && (e.position - d).distance > 8) _suggestDragged = true;
                        },
                        onPointerUp: (_) {
                          final dragged = _suggestDragged;
                          _suggestDownAt = null;
                          _suggestDragged = false;
                          if (!dragged) unawaited(_pickSuggestAt(row, si));
                        },
                        onPointerCancel: (_) {
                          _suggestDownAt = null;
                          _suggestDragged = false;
                        },
                        child: InkWell(
                          borderRadius: BorderRadius.circular(10),
                          onTap: () => unawaited(_pickSuggestAt(row, si)),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                            child: Row(children: [
                              Icon(Icons.inventory_2_outlined, size: 14, color: c.primary.withOpacity(0.8)),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(_suggests[si].name,
                                    style: TextStyle(fontSize: 13, color: c.textMain),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis),
                              ),
                              if (_suggests[si].category.isNotEmpty)
                                Text(_suggests[si].category,
                                    style: TextStyle(fontSize: 11, color: c.textSub)),
                            ]),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
          if (item != null)
            Padding(
              padding: const EdgeInsets.only(left: 44),
              child: InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () => _changeCategory(row),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.label_outline, size: 13, color: Color(0xFF409EFF)),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(
                          item.category.isEmpty ? '未分类（点此设置）' : '分类：${item.category}（点此修改）',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11, color: item.category.isEmpty ? c.warning : c.textSub),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          if (unmatched)
            Padding(
              padding: const EdgeInsets.only(left: 44, top: 2),
              child: Row(children: [
                Text('未在商品库：', style: TextStyle(fontSize: 12, color: c.warning)),
                InkWell(
                  onTap: () => _quickAddItem(row, name),
                  child: Text('新增商品「$name」',
                      style: TextStyle(fontSize: 12, color: c.primary, fontWeight: FontWeight.w600)),
                ),
              ]),
            ),
          const SizedBox(height: 6),
          TextField(
            controller: row.unitCtrl,
            style: txtStyle,
            decoration: _fieldDec(label: '单位（可手动填写）'),
            onChanged: (v) => _onUnitChanged(row, v),
          ),
          const SizedBox(height: 4),
          // 行独立日期：点此修改，只影响本行
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => _pickRowDate(row),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(children: [
                Icon(Icons.event_outlined, size: 16, color: c.textSub),
                const SizedBox(width: 6),
                Text('该行日期：${row.happenedAt.trim().isEmpty ? _dateCtrl.text.trim() : row.happenedAt.trim()}',
                    style: TextStyle(fontSize: 13, color: c.primary, fontWeight: FontWeight.w600)),
                const Spacer(),
                Text('点此修改（不影响其他行）', style: TextStyle(fontSize: 11, color: c.textSub)),
              ]),
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: NumberPadField(
                  controller: row.qtyCtrl,
                  style: txtStyle,
                  decoration: _fieldDec(label: '数量（负数=退货）'),
                  allowNegative: true,
                  onChanged: (v) {
                    // 符号以输入为准：负=退货（库存加回/欠款减少），正=出货；默认正数
                    final q = double.tryParse(v) ?? 0;
                    setState(() {
                      row.quantity = q;
                      row.isReturn = q < 0;
                    });
                  },
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: NumberPadField(
                  controller: row.saleCtrl,
                  style: txtStyle,
                  decoration: _fieldDec(label: '售价（负数=退货）'),
                  allowNegative: true,
                  onChanged: (v) {
                    final p = double.tryParse(v) ?? 0;
                    setState(() {
                      // 售价输负号=把这行标记为退货（数量转负、售价按绝对值）；
                      // 正数价格不强行取消退货（否则打开键盘点确定会把退货变回出货）
                      if (p < 0) {
                        row.isReturn = true;
                        final q = row.quantity.abs();
                        row.quantity = q == 0 ? 0 : -q;
                        row.qtyCtrl.text = row.quantity == 0 ? '-' : fmtNumInput(row.quantity);
                        row.saleCtrl.text = fmtPrice(p.abs());
                      }
                      row.salePrice = p.abs();
                    });
                  },
                ),
              ),
            ],
          ),
          if (!_isStaff) ...[
            const SizedBox(height: 6),
            NumberPadField(
              controller: row.costCtrl,
              style: txtStyle,
              decoration: _fieldDec(label: '进价（留空=最近进货价，填写按手动）'),
              onChanged: (v) => setState(() {}),
            ),
          ],
          // 行备注（对齐小程序 row-note）：批量直编/编辑/新建都可用，保存逐行带 note
          const SizedBox(height: 6),
          TextField(
            controller: row.noteCtrl,
            style: txtStyle,
            decoration: _fieldDec(label: '行备注（选填，如：赊账/规格说明）'),
            onChanged: (v) => setState(() => row.note = v),
          ),
          // 行上移/下移（批次内商品顺序调整；放行底部不挤商品名，保存按数组序重排 sort）
          const SizedBox(height: 6),
          Row(
            children: [
              IconButton(
                tooltip: '上移',
                icon: Icon(Icons.keyboard_arrow_up, size: 18, color: c.textSub),
                onPressed: i > 0 ? () => setState(() {
                  final r = _rows.removeAt(i);
                  _rows.insert(i - 1, r);
                }) : null,
              ),
              IconButton(
                tooltip: '下移',
                icon: Icon(Icons.keyboard_arrow_down, size: 18, color: c.textSub),
                onPressed: i < _rows.length - 1 ? () => setState(() {
                  final r = _rows.removeAt(i);
                  _rows.insert(i + 1, r);
                }) : null,
              ),
              Text('调整该行顺序', style: TextStyle(fontSize: 11, color: c.textSub)),
            ],
          ),
        ],
      ),
    ));
  }
}

/// 录音工具：请求麦克风权限 → 弹窗开始/结束 → 返回录音字节。
/// 用于 AI 语音记账（调用后端 /ai/parse-voice：语音转文字后解析商品）。
class _VoiceRecorder {
  Future<({Uint8List bytes, String name, String mime})?> take() async {
    final perm = await Permission.microphone.request();
    if (!perm.isGranted) {
      if (takeContext != null) toast(takeContext!, '需要麦克风权限才能语音记账');
      return null;
    }
    final rec = AudioRecorder();
    final dir = await getTemporaryDirectory();
    final path = '${dir.path}/taozhu_voice_${DateTime.now().millisecondsSinceEpoch}.m4a';
    await rec.start(const RecordConfig(encoder: AudioEncoder.aacLc), path: path);
    var finished = false;
    if (takeContext != null) {
      await showDialog<void>(
        context: takeContext!,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: const Text('语音记账'),
          content: const Text('正在录音，说完点击「结束」'),
          actions: [
            FilledButton(
              onPressed: () {
                finished = true;
                Navigator.pop(ctx);
              },
              child: const Text('结束'),
            ),
          ],
        ),
      );
    }
    await rec.stop();
    if (!finished && takeContext != null) toast(takeContext!, '已停止录音');
    final bytes = await XFile(path).readAsBytes();
    return (bytes: bytes, name: 'voice.m4a', mime: 'audio/mp4');
  }

  static BuildContext? takeContext;
}