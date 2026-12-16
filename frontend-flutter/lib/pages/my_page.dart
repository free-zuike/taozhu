import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:open_filex/open_filex.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:path_provider/path_provider.dart';
import '../api.dart';
import '../avatar_cache.dart';
import '../local_accounts.dart';
import '../local_db.dart';
import '../sync_service.dart';
import '../theme.dart';
import '../utils/money.dart';
import '../utils/biz_date.dart';
import '../utils/download.dart';
import '../utils/local_csv.dart';
import '../utils/update_sources.dart';
import '../utils/github_release.dart';
import '../utils/update_channel.dart';
import '../utils/pending_download.dart';
import '../version.dart';
import 'router.dart';
import 'items_page.dart';
import 'ai_settings_page.dart';
import 'theme_settings_page.dart';
import 'categories_page.dart';
import 'price_groups_page.dart';
import 'clients_page.dart';
import 'devices_page.dart';
import 'payments_page.dart';
import 'statement_page.dart';
import 'sync_panel_page.dart';
import 'stocks_page.dart';
import 'debts_page.dart';
import 'cleanup_page.dart';
import 'login_page.dart';
import 'members_page.dart';
import 'logs_page.dart';
import 'audit_page.dart';
import 'backup_page.dart';
import 'ai_assistant_page.dart';
import 'ai_tools_page.dart';
import 'ai_activity_page.dart';
import 'ai_memory_page.dart';
import 'payment_accounts_page.dart';
import 'update_sources_page.dart';
import 'trash_page.dart';
import '../widgets/user_avatar.dart';
import '../widgets/center_sheet.dart';

class MyPage extends StatefulWidget {
  const MyPage({super.key});
  @override
  State<MyPage> createState() => _MyPageState();
}

class _MyPageState extends State<MyPage> {
  /// Android 系统下载器通道（MainActivity 注入，见 build-flutter.yml ②f）
  static const _dlChannel = MethodChannel('taozhu/download');
  /// 更新下载进行中（防止重复下载）
  static bool _downloading = false;
  String _base = '';
  String _role = ''; // admin=老板 / staff=店员（登录/启动时读取）
  bool _loggedIn = false; // 是否已登录（未登录=本地模式：数据仅存本机，登录后云端同步）
  String _username = ''; // 当前账号显示名（/auth/me 刷新）
  String _avatarUrl = '';
  String _avatarToken = '';
  String _avatarLocalPath = ''; // 本地头像副本（离线也显示）
  bool _avatar = false; // 是否已设置头像
  bool _syncing = false; // SyncService 同步进行中（进入应用自动同步时实时显示）
  bool _syncError = false; // 最近一次同步失败（网络/服务器异常；不再静默谎报"已同步"）
  String _webSyncState = ''; // Web 端服务器连通检查：''=检查中 / ok / error
  int _lowStocks = -1; // 低库存数量（-1=未加载）
  int _expiringStocks = -1; // 临期数量（批次到期 ≤7 天，-1=未加载）
  /// 备份状态副标题（我的页入口直接可见；空=未加载/店员，回落默认文案）
  String _backupStatus = '';
  /// 超 7 天未备份 → 红色警示
  bool _backupWarn = false;
  int _pending = 0; // 待同步单据数（合并旧 Api 队列 + 新 SyncService 队列）
  int _pullErrors = 0; // 同步应用失败条数（pull 单条 apply 失败，持久化）——不一致直接可见
  int _pendingUploads = 0; // 待上传附件数（入队未成功上传，队列保留重试）
  String _lastSync = ''; // 上次同步时间（人类可读）
  // 统计卡（本地核算，仅老板可见）：记账天数 / 当前店铺总笔数 / 总账本结余（全部店铺出货−收款）
  int _bookDays = 0;
  int _curClientCount = 0;
  double _totalBalance = 0;
  /// 最近一次按钮点击时间戳（防连点：500ms 内忽略重复触发）
  int _lastTapAt = 0;
  /// 检查更新请求进行中（防止连点重复发请求/弹多个更新窗）
  bool _checkingUpdate = false;
  /// 更新通道（默认正式版；用户可在「我的 → 系统」切换到预发布版参与验证）
  UpdateChannel _updateChannel = UpdateChannel.stable;

  @override
  void initState() {
    super.initState();
    loadUpdateChannel().then((c) {
      if (mounted) setState(() => _updateChannel = c);
    });
    Api.instance.getBase().then((b) {
      if (mounted) setState(() => _base = b);
    });
    Api.instance.getRole().then((r) {
      if (mounted) setState(() => _role = r);
    });
    Api.instance.hasToken().then((v) {
      if (mounted) setState(() => _loggedIn = v);
    });
    // 主题跨端同步：进入我的页拉取服务器主题应用（Web/App 一致；本地有未同步修改时 pullTheme 内部跳过）
    ThemeConfig.instance.pullTheme();
    // 进入应用即监听同步状态：同步开始/结束实时刷新「同步状态」子标题，无需进面板才看到。
    // 启动同步由 BottomShell 发起，可能已在进行中 → 先读当前状态，避免错过"同步中"通知
    _syncing = SyncService.syncStatus == 'syncing';
    SyncService.version.addListener(_onSyncChanged);
    SyncService.status.addListener(_onSyncStatus);
    // 库存变更（盘点/调整/记单）后实时刷新低库存红字，无需重启 App
    SyncService.stockChanged.addListener(_onSyncChanged);
    // 店铺切换后实时刷新统计卡（本店交易笔数），无需退出重进
    SyncService.selectedClientChanged.addListener(_onSelectedClientChanged);
    // 头像跨端同步：其他端改头像（WS profile_change → syncMyProfile 下载新版）后实时刷新
    avatarChanged.addListener(_onAvatarChanged);
    _loadProfile();
    _loadLowStocks();
    _loadPending();
    _loadStats();
    _loadBackupStatus();
    if (kIsWeb) _checkWebSync();
  }

  @override
  void dispose() {
    SyncService.version.removeListener(_onSyncChanged);
    SyncService.status.removeListener(_onSyncStatus);
    SyncService.stockChanged.removeListener(_onSyncChanged);
    SyncService.selectedClientChanged.removeListener(_onSelectedClientChanged);
    avatarChanged.removeListener(_onAvatarChanged);
    super.dispose();
  }

  /// 头像本地副本变更（跨端同步下载新版/清除）后重读显示
  void _onAvatarChanged() {
    if (!mounted) return;
    avatarLocalFile().then((f) {
      Api.instance.hasAvatar().then((has) {
        if (!mounted) return;
        setState(() {
          _avatarLocalPath = f?.path ?? '';
          _avatar = f != null || has;
          // 缓存破坏：强制 Image.network 分支取新图
          _avatarUrl = '';
        });
        Api.instance.avatarUrl().then((u) {
          if (mounted) setState(() => _avatarUrl = '$u?t=${DateTime.now().millisecondsSinceEpoch}');
        });
      });
    });
  }

  void _onSyncStatus() {
    if (!mounted) return;
    setState(() {
      _syncing = SyncService.syncStatus == 'syncing';
      _syncError = SyncService.syncStatus == 'error';
    });
    // 同步结束（成功/失败）后刷新各队列计数：不一致（异常/附件待传/待推）即时可见
    if (!_syncing) _loadPending();
  }

  /// 同步完成（版本号变化）后刷新待同步数/上次同步时间/低库存/统计卡
  void _onSyncChanged() {
    _loadPending();
    _loadLowStocks();
    _loadStats();
  }

  /// 店铺切换后刷新统计卡（本店交易笔数随当前选中店铺变化）
  void _onSelectedClientChanged() {
    _loadStats();
  }

  /// Web 端进入即检查服务器连通（Web 无本地库，同步=直连服务器实时读取）
  Future<void> _checkWebSync() async {
    try {
      await Api.instance.get('/sync/stats');
      if (mounted) setState(() => _webSyncState = 'ok');
    } catch (_) {
      if (mounted) setState(() => _webSyncState = 'error');
    }
  }

  /// 同步状态子标题：进应用时实时显示（同步中 / 待同步 / 有异常 / 已同步），
  /// 不一致（应用失败/附件待传/变更待推）必须直接可见，不能只显示"同步完成"
  String _syncSubtitle() {
    if (kIsWeb) {
      switch (_webSyncState) {
        case 'ok':
          return '已同步 · Web 直连服务器实时读取';
        case 'error':
          return '无法连接服务器（详见错误日志）';
        default:
          return '正在检查服务器…';
      }
    }
    if (_syncing) return '正在同步…';
    if (_syncError) return '同步失败，请检查网络或服务器（详见日志）';
    if (_pullErrors > 0) return '$_pullErrors 条记录同步异常（点击查看详情）';
    if (_pendingUploads > 0) return '$_pendingUploads 张附件待上传';
    if (_pending > 0) return '$_pending 条待同步${_lastSync.isEmpty ? '' : ' · 上次 $_lastSync'}';
    if (_lastSync.isNotEmpty) return '已同步 · 上次 $_lastSync';
    return '尚未同步（进入应用会自动同步）';
  }

  /// 同步状态图标/颜色：异常（失败/记录异常/附件待传）用警示色，正常=同步图标，待推送=上传图标
  (IconData, Color, bool) _syncStatusVisual() {
    final c = Theme.of(context).extension<TaozhuColors>()!;
    if (kIsWeb) {
      return _webSyncState == 'error'
          ? (Icons.error_outline, c.danger, true)
          : (Icons.sync_alt, c.primary, false);
    }
    if (_syncing) return (Icons.sync, c.primary, false);
    if (_syncError || _pullErrors > 0) return (Icons.error_outline, c.danger, true);
    if (_pendingUploads > 0) return (Icons.image_outlined, c.warning, true);
    if (_pending > 0) return (Icons.cloud_upload_outlined, c.warning, true);
    return (Icons.sync_alt, c.primary, false);
  }

  /// 以 /auth/me 刷新显示名/头像（登录后、改资料后调用；离线保留本地缓存）
  Future<void> _loadProfile() async {
    _username = await Api.instance.getUsername();
    _avatar = await Api.instance.hasAvatar();
    _avatarLocalPath = (await avatarLocalFile())?.path ?? '';
    // 时间戳缓存破坏：改头像后 Image.network 立即显示新图
    _avatarUrl = '${await Api.instance.avatarUrl()}?t=${DateTime.now().millisecondsSinceEpoch}';
    _avatarToken = await Api.instance.getTokenValue() ?? '';
    try {
      final d = await Api.instance.get('/auth/me');
      final u = d['user'] as Map?;
      if (u == null) return;
      // 显示名（默认取登录账号 @ 前部分）；登录账号本身不可改
      final name = '${u['display_name'] ?? u['username'] ?? ''}';
      await Api.instance.setUsername(name);
      await Api.instance.setAccount('${u['username'] ?? ''}');
      await Api.instance.setAvatar(u['avatar'] != null);
      // 头像缓存后台校验（版本驱动：传入已拉取的 profile，避免重复请求 /auth/me）：
      // 服务器有新版→下载覆盖本地；无→清本地；离线→保留旧缓存
      final avatarSync = await syncAvatarCache(u.cast<String, dynamic>());
      if (avatarSync != null) {
        await Api.instance.setAvatar(avatarSync);
      }
      final localPath = (await avatarLocalFile())?.path ?? '';
      if (!mounted) return;
      setState(() {
        _username = name;
        _avatar = avatarSync ?? (u['avatar'] != null);
        _avatarLocalPath = localPath;
      });
    } catch (_) {
      if (mounted) setState(() {});
    }
  }

  Future<void> _loadLowStocks() async {
    try {
      final d = await Api.instance.get('/stocks?below=1');
      final a = await Api.instance.get('/stocks/alerts?days=7');
      if (!mounted) return;
      setState(() {
        _lowStocks = ((d['stocks'] as List?) ?? []).length;
        _expiringStocks = ((a['expiring'] as List?) ?? []).length;
      });
    } catch (_) {
      _lowStocks = 0;
      _expiringStocks = 0;
    }
  }

  /// 导出全部流水 CSV（出货 / 进货 / 收款）：
  /// 原生端本地生成（离线可用，读本地镜像；店员成本/进价打码）；
  /// Web 无本地库 → 服务端生成（带审计）。
  Future<void> _exportTransactionsCsv() async {
    try {
      if (kIsWeb) {
        final bytes = await Api.instance.getRaw('/export/transactions.csv');
        await saveBytes(Uint8List.fromList(bytes),
            'taozhu-transactions-${bizTodayISO()}.csv', 'text/csv', '陶朱流水导出');
      } else {
        final r = await buildLocalTransactionsCsv(isStaff: await localIsStaff());
        await saveBytes(Uint8List.fromList(utf8.encode(r.csv)),
            'taozhu-transactions-${bizTodayISO()}.csv', 'text/csv', '陶朱流水导出');
        if (mounted && r.truncated) {
          toast(context, '流水 CSV 已导出（${r.rows} 行，已达上限）');
          return;
        }
      }
      if (mounted) toast(context, '流水 CSV 已导出');
    } catch (e) {
      if (mounted) toast(context, e.toString().replaceFirst('Exception: ', ''));
    }
  }

  /// 备份状态（我的页入口直接可见）：取云端最新备份算距今天数，>7 天红色警示；
  /// 最近一次运行 failed → 无论距上次成功多久都直接红字「上次备份失败」（曾连续失败 6 天
  /// 却只显示灰色「上次备份：5 天前」，跑挂了看不出来——失败必须比"有点久"更显眼）。
  /// 店员（接口 403）/离线/未备份 → 回落默认文案，不阻塞页面。
  Future<void> _loadBackupStatus() async {
    try {
      final d = await Api.instance.get('/backup/files');
      // 最近一次运行状态与文件列表并行取：failed 覆盖天数文案（runs/latest 按开始时间倒序，
      // 若最新 run 是 failed，则最新成功文件必然早于它，覆盖语义正确）
      Map? run;
      try {
        run = (await Api.instance.get('/backup/runs/latest'))['run'] as Map?;
      } catch (_) {
        // 店员 403 / 离线：无运行状态，走天数文案
      }
      if (run?['status'] == 'failed') {
        if (mounted) setState(() {
          _backupStatus = '上次备份失败，点此查看详情';
          _backupWarn = true;
        });
        return;
      }
      if (run?['status'] == 'running') {
        if (mounted) setState(() {
          _backupStatus = '正在备份…';
          _backupWarn = false;
        });
        return;
      }
      final list = ((d['files'] as List?) ?? []).cast<Map<String, dynamic>>();
      if (!mounted) return;
      if (list.isEmpty) {
        setState(() {
          _backupStatus = '尚未备份，点此立即备份到云端';
          _backupWarn = false;
        });
        return;
      }
      final created = DateTime.tryParse('${list.first['created_at'] ?? ''}');
      if (created == null) return;
      final local = created.toLocal();
      final now = DateTime.now();
      final days = DateTime(now.year, now.month, now.day)
          .difference(DateTime(local.year, local.month, local.day))
          .inDays;
      final d2 = days < 0 ? 0 : days;
      final hm = '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
      String status;
      var warn = false;
      if (d2 <= 0) {
        status = '上次备份：今天 $hm';
      } else if (d2 == 1) {
        status = '上次备份：昨天 $hm';
      } else if (d2 > 7) {
        status = '已 $d2 天未备份，建议立即备份';
        warn = true;
      } else {
        status = '上次备份：$d2 天前';
      }
      if (mounted) setState(() {
        _backupStatus = status;
        _backupWarn = warn;
      });
    } catch (_) {
      // 店员 403 / 离线：保持默认文案
    }
  }

  Future<void> _loadPending() async {
    try {
      // 三个队列合并：旧 Api.pendingList（SharedPreferences）+ 新 SyncService（LocalDb.local_changes）
      // + pull 应用失败（持久化）+ 待上传附件（入队未成功）——"同步完成"≠一切正常，不一致必须可见
      final legacy = await Api.instance.pendingList();
      final changes = await LocalDb.getPendingChanges();
      final lastSync = await SyncService.lastSyncAt();
      final pullErrors = await SyncService.pullErrorCount();
      final pendingUploads = await SyncService.pendingUploadCount();
      if (!mounted) return;
      setState(() {
        _pending = legacy.length + changes.length;
        _pullErrors = pullErrors;
        _pendingUploads = pendingUploads;
        if (lastSync != null && lastSync.isNotEmpty) _lastSync = _fmtSyncTime(lastSync);
      });
    } catch (_) {}
  }

  /// 本地核算统计卡（仅老板）：记账天数（当前店铺最早一笔记账至今）/ 当前店铺总笔数 / 店铺结余。
  /// 店铺结余 = 当前店铺全部月份毛利（售出 − 成本，不含进货——进货为全局支出，与交易页月度结余口径一致）。
  /// 原生读本地库镜像；Web 无本地库 → 直连服务器拉全量核算（数据量有限）。
  Future<void> _loadStats() async {
    try {
      List<Map<String, dynamic>> sales = [];
      List<Map<String, dynamic>> pays = [];
      if (kIsWeb) {
        final results = await Future.wait([
          Api.instance.get('/sales'),
          Api.instance.get('/payments'),
        ]);
        sales = ((results[0]['sales'] as List?) ?? []).cast<Map<String, dynamic>>();
        pays = ((results[1]['payments'] as List?) ?? []).cast<Map<String, dynamic>>();
      } else {
        sales = await LocalDb.getAll('sales');
        pays = await LocalDb.getAll('payments');
      }
      if (!mounted) return;
      // 当前店铺（统计卡三项都按当前店铺口径；此前记账天数混入其他店铺/进货日期，天数偏大）
      final selId = await SyncService.selectedClientId();
      final curId = selId == null || selId.isEmpty ? null : selId;
      // 记账天数：当前店铺最早一笔记账（出货行/收款），与店铺卡片 first_book_date 口径一致。
      // 进货是全局记录（无店铺归属），不计入"当前店铺"的记账天数。
      var first = '';
      void take(String cid, String h) {
        if (curId != null && cid != curId) return;
        if (h.isEmpty) return;
        final d = h.length >= 10 ? h.substring(0, 10) : h;
        if (first.isEmpty || d.compareTo(first) < 0) first = d;
      }
      if (kIsWeb) {
        // Web 无本地行级库：用已拉取的出货/收款明细（行级日期可能早于整单日期）
        for (final s in sales) {
          final cid = '${s['client_id'] ?? ''}';
          take(cid, '${s['happened_at'] ?? ''}');
          for (final it in ((s['items'] as List?) ?? []).cast<Map<String, dynamic>>()) {
            take(cid, '${it['happened_at'] ?? ''}');
          }
        }
      } else {
        try {
          for (final r in await LocalDb.getAll('sale_items')) {
            take('${r['client_id'] ?? ''}', '${r['happened_at'] ?? ''}');
          }
        } catch (_) {}
      }
      for (final p in pays) take('${p['client_id'] ?? ''}', '${p['happened_at'] ?? ''}');
      var days = 0;
      final f = DateTime.tryParse(first);
      if (f != null) {
        final now = DateTime.now();
        days = DateTime(now.year, now.month, now.day)
                .difference(DateTime(f.year, f.month, f.day))
                .inDays +
            1;
        if (days < 1) days = 1;
      }
      // 店铺结余 = 当前店铺全部月份毛利（售出 − 成本，不含进货）
      // 与交易页月度结余同源：行级 sale_items（整单嵌套 items 可能缺 cost_price 快照导致两端对不上，实证差异）
      await Money.refresh(); // 同步服务器舍入配置（与交易页/服务器口径一致，避免本地旧 digits 算错）
      // 本店交易数量 = 商品数量（当前店铺出货明细行数，一张单多商品=多行——用户"应该是商品的数量"）
      // 直读行级 sale_items（去单据化主记录，账本/统计/对账同源）：整单镜像 items 是派生缓存，
      // 批量直编等路径漏更新会导致"删了行笔数还在"——行级删即收敛，不依赖镜像一致性
      int curCount = 0;
      if (selId == null || selId.isEmpty) {
        curCount = 0;
      } else if (kIsWeb) {
        curCount = sales
            .where((s) => '${s['client_id']}' == selId)
            .fold<int>(0, (sum, s) => sum + (((s['items'] as List?) ?? []).length));
      } else {
        try {
          final si = await LocalDb.getAll('sale_items');
          curCount = si.where((r) => '${r['client_id'] ?? ''}' == selId).length;
        } catch (_) {}
      }
      // 毛利 = Σ(售出单价 − 成本单价) × 数量（行级 sale_items，与交易页本地聚合同源）；
      // Web 无本地库 → 服务器 /sales 行级 sale_items 分支兜底
      // 毛利 = Σ(售出单价 − 成本单价) × 数量（行级 sale_items，与交易页本地聚合同源）；
      // 每笔先按舍入口径 round 再累加（与交易页 ledger_page 逐行 round 完全一致——
      // 先累加再一次性 round 会因逐笔舍入差 0.1：如 carry=0.6/digits=1 时 290.9 vs 291.0）
      var grossProfit = 0.0;
      if (kIsWeb) {
        for (final s in sales) {
          if (selId != null && '${s['client_id']}' != selId) continue;
          final items = ((s['items'] as List?) ?? []).cast<Map<String, dynamic>>();
          for (final it in items) {
            final qty = (it['quantity'] as num?)?.toDouble() ?? 0;
            grossProfit += Money.round((((it['sale_price'] as num?)?.toDouble() ?? 0) - ((it['cost_price'] as num?)?.toDouble() ?? 0)) * qty);
          }
        }
      } else {
        try {
          final si = await LocalDb.getAll('sale_items');
          for (final r in si) {
            if (selId != null && '${r['client_id']}' != '$selId') continue;
            final qty = (r['quantity'] as num?)?.toDouble() ?? 0;
            grossProfit += Money.round((((r['sale_price'] as num?)?.toDouble() ?? 0) - ((r['cost_price'] as num?)?.toDouble() ?? 0)) * qty);
          }
        } catch (_) {}
      }
      setState(() {
        _bookDays = days;
        _curClientCount = curCount;
        _totalBalance = Money.round(grossProfit);
      });
    } catch (_) {}
  }

  /// ISO 时间 → 人类可读（如 9月11日 19:05）
  static String _fmtSyncTime(String iso) {
    final t = DateTime.tryParse(iso)?.toLocal();
    if (t == null) return iso;
    return '${t.month}月${t.day}日 ${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  }

  /// 更新说明逐行渲染（GitHub release body 是 markdown，逐行清洗展示）：
  /// ① 先按原始换行拆行；② 每行内再用中文分号「；」/英文「;」拆成多条（commit 用①…②…揉一行，
  /// 拆开后一条更新占一行）；③ 列表项加 • 前缀、标题加粗，清洗 markdown 符号；空行留间隔。
  static List<Widget> _renderNotes(String notes, TaozhuColors c) {
    final widgets = <Widget>[];
    // 拆出行：先按换行，再按分号拆（避免"一条更新"挤在一行）
    final lines = notes
        .split('\n')
        .expand((l) => l.split(RegExp(r'[；;]')))
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .toList();
    for (final line in lines) {
      // 清洗 markdown 符号：加粗/链接/行内代码等
      String text = line
          .replaceAll(RegExp(r'\*\*(.+?)\*\*'), r'$1')
          .replaceAll(RegExp(r'\*(.+?)\*'), r'$1')
          .replaceAll(RegExp(r'`(.+?)`'), r'$1')
          .replaceAll(RegExp(r'\[(.+?)\]\(.+?\)'), r'$1')
          .replaceAll(RegExp(r'^#+\s*'), '')
          .replaceAll(RegExp(r'^[-*\d.\s]+'), '')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
      if (text.isEmpty) continue;
      final isTitle = RegExp(r'^#+\s').hasMatch(line);
      final isList = line.startsWith('-') || line.startsWith('*') || line.startsWith('·');
      widgets.add(Padding(
        padding: EdgeInsets.only(left: isList ? 8 : 0, top: 2, bottom: 2),
        child: Text(
          isList ? '• $text' : text,
          style: TextStyle(
            fontSize: isTitle ? 13 : 12,
            color: isTitle ? c.textMain : c.textSub,
            fontWeight: isTitle ? FontWeight.w700 : FontWeight.w400,
            height: 1.4,
          ),
        ),
      ));
    }
    return widgets;
  }

  /// 修复历史批次顺序（仅老板）：
  /// ① fix-sort：旧版本保存时服务端用数组索引覆盖了客户端 sort，导致批次内顺序错乱，按创建时间重排每单 sort；
  /// ② fix-id：小程序/Web 保存走的 POST /sales 服务端生成 32 位 hex 单 id（无时间戳），客户端按
  /// 「订单 id 数字段」还原批次创建序时提取失败 → 与 App 录入批次混排乱序，按创建时间重写为 s/p{毫秒}{随机}。
  Future<void> _fixSort() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('修复历史批次顺序'),
        content: const Text(
            '① 按创建时间重新排定每笔出货/进货的批次内顺序（0,1,2…），修复旧版本保存时顺序错乱；\n'
            '② 把小程序/Web 创建的批次 id 统一为时间戳格式（恢复批次创建顺序，与 App 录入批次混排不乱）。\n\n'
            '执行后请在同步页做一次全量同步，列表顺序即可恢复。\n\n确认执行？'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFFEF4444)),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('执行修复'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await Api.instance.post('/sales/fix-sort', {});
      await Api.instance.post('/purchases/fix-sort', {});
      await Api.instance.post('/sales/fix-id', {});
      await Api.instance.post('/purchases/fix-id', {});
      toast(context, '已修复，请做一次全量同步');
      SyncService.notifyStockChanged();
    } catch (e) {
      toast(context, e.toString().replaceFirst('Exception: ', ''));
    }
  }

  /// 退出登录：只清登录态（token/缓存），保留本地库与待同步队列——
  /// 同一账号重登离线秒开、本地数据不丢；串号由登录时账号检测+切换账号全清兜底
  Future<void> _logout() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('退出登录'),
        content: const Text('仅清除登录状态，本地数据与离线记录全部保留——重新登录同账号即可离线秒开，无需重新下载。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFFF56C6C)),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('退出登录'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await Api.instance.clearAuthOnly();
    if (!mounted) return;
    Navigator.of(context)
        .pushAndRemoveUntil(MaterialPageRoute(builder: (_) => const LoginPage()), (r) => false);
  }

  /// 切换账号：清空当前账号本地数据（token/缓存/离线队列/本地库）后回登录页，防账号数据串号
  Future<void> _switchAccount() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('切换账号'),
        content: const Text('将清除当前账号的本地缓存与离线数据（不会影响服务器数据），返回登录页。\n\n换账号登录后数据互相隔离。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('切换账号')),
        ],
      ),
    );
    if (ok != true) return;
    await _clearAccountData();
    if (!mounted) return;
    Navigator.of(context)
        .pushAndRemoveUntil(MaterialPageRoute(builder: (_) => const LoginPage()), (r) => false);
  }

  /// 清除当前账号本地数据：token/角色/接口缓存/离线队列 + 本地数据库 + 附件本地副本
  Future<void> _clearAccountData() async {
    await Api.instance.clearLocalData();
    await LocalDb.clearAll();
    await _clearLocalAttachments(); // 附件本地副本（防止退出后残留、换账号串号显示）
    // 关键：本地库清空后同步进度必须一并重置，否则新账号登录只做增量 pull，
    // 游标之前的服务器数据（大部分历史）永远拉不到，造成"假同步、数据拉不全"
    await SyncService.resetSyncState();
  }

  /// 清空本地附件副本目录（attachments/{entity}/{id}/）：退出/切换账号时调用，
  /// 防止旧账号附件残留（附件查看器本地副本优先会直接显示，且清理页此前扫不到）
  Future<void> _clearLocalAttachments() async {
    if (kIsWeb) return;
    try {
      final root = await getApplicationDocumentsDirectory();
      final dir = Directory('${root.path}/attachments');
      if (dir.existsSync()) await dir.delete(recursive: true);
    } catch (_) {}
  }

  /// 版本号比较：a < b ?（四段 x.y.z.w）
  static bool _older(String a, String b) {
    final pa = a.split('.').map((s) => int.tryParse(s) ?? 0).toList();
    final pb = b.split('.').map((s) => int.tryParse(s) ?? 0).toList();
    for (var i = 0; i < 4; i++) {
      final x = i < pa.length ? pa[i] : 0;
      final y = i < pb.length ? pb[i] : 0;
      if (x != y) return x < y;
    }
    return false;
  }

  /// 切换更新通道：默认正式版；打开预发布后才会收到 bugfix 独立分支产出的 prerelease。
  /// 设置只存本机（SharedPreferences），不影响其它设备，也不改变服务端的强制更新门禁。
  Future<void> _pickUpdateChannel() async {
    final picked = await showDialog<UpdateChannel>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('更新版本通道'),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, UpdateChannel.stable),
            child: const ListTile(
              leading: Icon(Icons.verified_outlined),
              title: Text('正式版（默认）'),
              subtitle: Text('只接收已确认的正式 Release，稳定优先'),
            ),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, UpdateChannel.preview),
            child: const ListTile(
              leading: Icon(Icons.science_outlined),
              title: Text('预发布版'),
              subtitle: Text('抢先接收 bugfix 预发布版本用于验证，可能不稳定'),
            ),
          ),
        ],
      ),
    );
    if (picked == null) return;
    await saveUpdateChannel(picked);
    if (!mounted) return;
    setState(() => _updateChannel = picked);
    toast(context, '已切换为${updateChannelLabel(picked)}，可点「检查更新」立即查看');
  }

  /// 下载测试版：常驻入口，打开 GitHub Releases 页（含预发布版）。
  /// 解决「第一版预发布只能手动装」的死结：正式版用户也能在此手动获取内测 APK，
  /// 无需先切通道。仅老板/非员工可见，避免员工误装未验证版本。
  Future<void> _openTestRelease() async {
    final url = Uri.parse('https://github.com/free-zuike/taozhu/releases');
    if (await canLaunchUrl(url)) {
      await launchUrl(url, mode: LaunchMode.externalApplication);
    } else {
      if (!mounted) return;
      await Clipboard.setData(ClipboardData(text: url.toString()));
      toast(context, '已复制 GitHub Releases 链接');
    }
  }

  /// 检查更新：直连 GitHub Release API（用户定案：不走服务器代理——服务器代查多一跳，
  /// 国内网络反而更不稳；APK 下载已有镜像加速，检查只需拿到版本号与更新日志）
  Future<void> _checkUpdate() async {
    // 更新下载进行中：不重复弹更新/重复下载
    if (_downloading) {
      toast(context, '更新正在后台下载中，下拉通知栏可查看进度');
      return;
    }
    // 检查请求进行中：忽略重复点击
    if (_checkingUpdate) return;
    _checkingUpdate = true;
    try {
      await _checkUpdate0();
    } finally {
      _checkingUpdate = false;
    }
  }

  Future<void> _checkUpdate0() async {
    // Web 端特殊处理：版本由部署方控制，刷新不升级（fork 实例需重新部署）。仅如实提示版本号
    if (kIsWeb) {
      try {
        final d = await fetchLatestRelease(channel: _updateChannel);
        final ver = '${d['latest'] ?? ''}';
        toast(context, ver.isEmpty
            ? '当前部署版本 v$APP_VERSION'
            : _older(APP_VERSION, ver)
                ? '官方最新 v$ver（当前部署 v$APP_VERSION）：此部署未包含新版，需在服务器重新部署后刷新'
                : '当前已是最新版本 v$APP_VERSION');
      } catch (_) {
        toast(context, '检查更新失败，请稍后再试');
      }
      return;
    }
    final releaseUrl = 'https://github.com/free-zuike/taozhu/releases/latest';
    // 首查失败自动重试（有新版时 GitHub 探测偶发失败，多点几次能出——把"人手多点"改成自动）
    var d = <String, dynamic>{};
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        d = await fetchLatestRelease(channel: _updateChannel);
        if ('${d['latest'] ?? ''}'.isNotEmpty) break;
      } catch (_) {}
      if (attempt < 2) await Future.delayed(const Duration(milliseconds: 600));
    }
    try {
      final ver = '${d['latest'] ?? ''}';
      final ready = d['ready'] != false; // null/true 均视为就绪（备源无法确认资产）
      if (ver.isEmpty) {
        // 后端也未能获取（GitHub 不可达）——手动兜底
        if (!mounted) return;
        final copy = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('检查更新失败'),
            content: Text('暂时无法获取最新版本（更新源网络受限）。\n当前版本 v$APP_VERSION\n\n可手动打开 GitHub Release 页查看并下载 APK。'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
              FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('复制链接')),
            ],
          ),
        );
        if (copy == true) {
          await Clipboard.setData(ClipboardData(text: releaseUrl));
          toast(context, '已复制 GitHub Release 链接');
        }
        return;
      }
      if (!_older(APP_VERSION, ver)) {
        toast(context, '当前已是最新版本 v$APP_VERSION');
        return;
      }
      if (!ready) {
        // 语义：没有安装文件就不提示新版本。source=backup 说明 GitHub 探测超时走了备源（无法确认安装包）——
        // 提示"更新源连接问题"（如开启代理导致），而非误导性的"安装文件未就绪"
        if (!mounted) return;
        final fromBackup = '${d['source'] ?? ''}' == 'backup';
        toast(context, fromBackup
            ? '暂时无法连接更新源（GitHub），请稍后重试；如开启了代理可尝试关闭后直连'
            : '官方有 v$ver，但安装文件尚未就绪，暂无可用更新');
        return;
      }
      if (!mounted) return;
      final notes = '${d['notes'] ?? ''}'.trim();
      final isAndroid = defaultTargetPlatform == TargetPlatform.android;
      final isDesktop = defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.linux;
      // 本地已有该版本安装包（下载完未安装）→ 直接引导安装，不再重复下载
      final localApk = (isAndroid || isDesktop) ? await _findLocalApk(ver) : null;
      // 有未完成下载记录 → 更新弹窗改叫「继续下载」，明确告诉用户可从断点接着下
      final pending = await loadPendingDownload();
      final hasPending = pending?.ver == ver && localApk == null;
      if (!mounted) return;
      final action = await showDialog<String>(
        context: context,
        builder: (ctx) {
          final c = Theme.of(ctx).extension<TaozhuColors>()!;
          return AlertDialog(
            title: const Text('发现新版本'),
            content: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('当前 v$APP_VERSION → 最新 v$ver',
                      style: const TextStyle(fontWeight: FontWeight.w600)),
                  if (hasPending) ...[
                    const SizedBox(height: 6),
                    const Text('检测到上次中断的下载，点「继续下载」从断点接着下',
                        style: TextStyle(fontSize: 12, color: Colors.blue)),
                  ],
                  if ('${d['channel'] ?? 'stable'}' == 'preview') ...[
                    const SizedBox(height: 6),
                    const Text('⚠️ 预发布版本（更新通道=预发布）：仅供验证，可能不稳定',
                        style: TextStyle(fontSize: 12, color: Colors.orange)),
                  ],
                  if (notes.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    const Text('更新内容', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                    const SizedBox(height: 4),
                    // 更新说明逐行渲染：识别标题/列表项/普通文本，去掉 markdown 符号（好看易读）
                    ..._renderNotes(notes, c),
                  ] else ...[
                    const SizedBox(height: 10),
                    const Text('更新内容', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                    const SizedBox(height: 4),
                    Text('（更新日志暂未获取到，可更新后查看版本说明）',
                        style: TextStyle(fontSize: 12, color: c.textSub, height: 1.5)),
                  ],
                  const SizedBox(height: 10),
                  if (localApk != null) ...[
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                      decoration: BoxDecoration(
                        color: c.success.withOpacity(0.1),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(children: [
                        Icon(Icons.check_circle, size: 16, color: c.success),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text('本地已有 v$ver 安装包，可直接安装（无需重新下载）',
                              style: TextStyle(fontSize: 12, color: c.success)),
                        ),
                      ]),
                    ),
                    const SizedBox(height: 10),
                  ],
                  Text(
                    isAndroid
                        ? '点击「立即更新」后在后台下载：下拉通知栏可见进度，完成或失败都会在这里提示，可继续使用或退出应用。'
                        : isDesktop
                            ? '点击「立即更新」将在应用内下载安装包（含进度），完成后引导解压覆盖安装。'
                            : '点击「复制下载链接」后粘贴到浏览器下载。',
                    style: TextStyle(fontSize: 12, color: c.textSub),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, 'cancel'), child: const Text('取消')),
              if (localApk != null)
                FilledButton(onPressed: () => Navigator.pop(ctx, 'installLocal'), child: const Text('直接安装')),
              if (isAndroid || isDesktop) ...[
                TextButton(onPressed: () => Navigator.pop(ctx, 'pick'), child: const Text('选择下载源')),
                FilledButton(onPressed: () => Navigator.pop(ctx, 'update'),
                    child: Text(hasPending ? '继续下载' : '立即更新')),
              ] else
                FilledButton(onPressed: () => Navigator.pop(ctx, 'copy'), child: const Text('复制下载链接')),
            ],
          );
        },
      );
      if (action == 'update') {
        if (isAndroid) {
          await _downloadAndInstall(ver);
        } else if (isDesktop) {
          await _downloadDesktop(ver);
        }
      } else if (action == 'pick') {
        await _pickSource(ver);
      } else if (action == 'copy') {
        await Clipboard.setData(ClipboardData(text: releaseUrl));
        toast(context, '已复制下载链接');
      } else if (action == 'installLocal') {
        // 调起系统安装器（Android APK）；桌面包引导手动解压
        final path = localApk;
        if (path == null || path.isEmpty) return;
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('安装此安装包？'),
            content: Text(path.split(Platform.pathSeparator).last),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
              FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('安装')),
            ],
          ),
        );
        if (ok != true) return;
        final result = await OpenFilex.open(path);
        if (result.type != ResultType.done) {
          toast(context, '调起安装失败：${result.message}');
        } else if (!isAndroid) {
          toast(context, '已打开安装包目录，请手动解压覆盖安装');
        }
      }
    } catch (e) {
      toast(context, '检查更新失败：${e.toString().replaceFirst('Exception: ', '')}');
    }
  }

  /// 手动选择本次更新的下载源：点击立即弹窗（中间弹出），内部异步并行探测候选源
  /// （官方直连 + 已启用镜像），逐个填充可达性与耗时；点选后只用该源下载（failed 时不轮换其他源）。
  Future<void> _pickSource(String ver) async {
    final custom = await loadUpdateSources();
    final specified = specifiedSource;
    final prefixes = [
      if (specified.isNotEmpty) specified, // 指定的镜像优先（官方直连在国内网络多数不可达）
      '',
      for (final s in custom)
        if (s['enabled'] == true && '${s['url'] ?? ''}' != specified) '${s['url'] ?? ''}',
    ];
    // 结果容器（弹窗内共享）：null=探测中，否则为耗时 ms
    final results = <(String, int?)>[];
    // 先弹窗（0 延迟），再后台探测逐个填充——避免此前"等到全部探测完才显示"的 2 秒白屏
    final picked = await showCenterSheet<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          // 首次构建时启动探测（不阻塞弹窗出现）
          if (results.isEmpty) {
            Future.microtask(() async {
              final r = await Future.wait(prefixes.map((p) async {
                final ms = await probeDownloadSource(p, ver: ver);
                return (p, ms);
              }));
              if (ctx.mounted) {
                setSheet(() => results.addAll(r.where((x) => !results.contains(x))));
              }
            });
          }
          final c = Theme.of(ctx).extension<TaozhuColors>()!;
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
                child: Text('选择下载源（已探测可达性）',
                    style: TextStyle(fontWeight: FontWeight.w600, color: c.textMain)),
              ),
              Flexible(
                child: results.isEmpty
                    ? const Padding(
                        padding: EdgeInsets.symmetric(vertical: 24),
                        child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
                      )
                    : ListView(
                        shrinkWrap: true,
                        children: [
                          for (final (p, ms) in results)
                            ListTile(
                              enabled: ms != null,
                              leading: Icon(ms == null ? Icons.block : Icons.check_circle, size: 20,
                                  color: ms == null ? c.danger : c.success),
                              title: Text(p.isEmpty ? 'GitHub 官方直连' : p,
                                  maxLines: 1, overflow: TextOverflow.ellipsis),
                              subtitle: Text(ms == null ? '不可达（网络受限）' : '可达 · ${ms}ms'),
                              onTap: ms == null ? null : () => Navigator.pop(ctx, p),
                            ),
                        ],
                      ),
              ),
              const SizedBox(height: 6),
            ],
          );
        },
      ),
    );
    if (picked == null) return;
    // 桌面端不走 Android DownloadManager（MethodChannel 不存在，旧实现会报「启动下载失败」）
    if (defaultTargetPlatform == TargetPlatform.android) {
      await _downloadAndInstall(ver, forcedPrefix: picked);
    } else {
      await _downloadDesktop(ver, forcedPrefix: picked);
    }
  }

  /// 构建中就绪自动重试：每 30 秒查一次，安装包就绪后提醒（最多约 2 分钟）
  Future<void> _waitForReady(String ver) async {
    for (var i = 0; i < 4; i++) {
      await Future.delayed(const Duration(seconds: 30));
      if (!mounted) return;
      try {
        final d = await fetchLatestRelease(channel: _updateChannel);
        if ('${d['latest'] ?? ''}' == ver && d['ready'] != false) {
          toast(context, 'v$ver 安装包已就绪，可以更新了');
          return;
        }
      } catch (_) {}
    }
  }

  /// 查找本地已下载的该版本安装包（下载完未安装、再次点更新时不再重复下载）：
  /// Android 走系统 DownloadManager 记录 + 应用下载目录（与清理页同通道）；桌面扫下载/临时目录。
  /// 只认「真实文件大小 ≥ 最小可信值且 zip 结构完整」的安装包——未下完/被拦截页污染的残留
  /// 一律不提供"直接安装"（用户反馈：没下完退出 App，下次登录误显示已下载完成，装上却是坏包）
  Future<String?> _findLocalApk(String ver) async {
    try {
      if (kIsWeb) return null;
      final matches = <String>[];
      if (defaultTargetPlatform == TargetPlatform.android) {
        final list = await _dlChannel.invokeMethod<List>('listCache') ?? const [];
        for (final item in list.cast<Map>()) {
          final name = '${item['name'] ?? ''}';
          if (name.contains('-$ver') && name.toLowerCase().endsWith('.apk')) {
            matches.add('${item['path'] ?? ''}');
          }
        }
      } else {
        Future<void> scan(Directory? dir) async {
          if (dir == null || !await dir.exists()) return;
          await for (final f in dir.list(followLinks: false)) {
            final name = f.uri.pathSegments.last;
            if (name.contains('-$ver') && name.toLowerCase().endsWith('.apk')) {
              matches.add(f.path);
            }
          }
        }
        await scan(await getDownloadsDirectory());
        await scan(await getTemporaryDirectory());
      }
      for (final p in matches) {
        if (p.isEmpty) continue;
        try {
          final f = File(p);
          if (!await f.exists()) continue;
          // 真实落盘大小（DownloadManager 记录的总大小可能在未下完时就已写全，不能信记录）
          if (await f.length() < minTrustedBytes) continue;
          if (!await _apkLooksValid(f)) continue;
          return p;
        } catch (_) {}
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// APK（zip）完整性快速校验：文件头 PK\x03\x04 + 文件尾 EOCD 标记（PK\x05\x06）。
  /// 下载中断/镜像拦截页残留的坏文件必然缺尾，两个签名都过才算完整。
  Future<bool> _apkLooksValid(File f) async {
    try {
      final raf = await f.open();
      try {
        final head = await raf.read(4);
        if (head.length != 4 || head[0] != 0x50 || head[1] != 0x4B || head[2] != 0x03 || head[3] != 0x04) {
          return false;
        }
        // EOCD 固定 22 字节 + 最多 64KB 注释；从文件尾向前扫签名，命中即完整 zip
        final len = await raf.length();
        final tailStart = len > 64 * 1024 + 22 ? len - 64 * 1024 - 22 : 0;
        await raf.setPosition(tailStart);
        final tail = await raf.read(len - tailStart);
        for (var i = tail.length - 22; i >= 0; i--) {
          if (tail[i] == 0x50 && tail[i + 1] == 0x4B && tail[i + 2] == 0x05 && tail[i + 3] == 0x06) {
            return true;
          }
        }
        return false;
      } finally {
        await raf.close();
      }
    } catch (_) {
      return false;
    }
  }

  /// Android：应用内更新走系统下载器（DownloadManager）——
  /// 后台下载、通知栏（下滑栏）实时进度、退出应用仍继续，完成后引导安装。
  /// 源列表 = 官方 GitHub 直连（第一优先）+ 用户手动启用的自定义镜像（「下载源管理」页配置）；
  /// [forcedPrefix] 非空 = 手动指定本次只用该源（「选择下载源」后调用），失败不轮换；
  /// 下载前轻量探测可用源（Content-Length ≥ 1MB 防拦截页误判），选最快可用交给系统下载器；
  /// 下载失败自动换下一个源；下载完成会校验安装包大小，异常（代理拦截页）删除并换源重试；
  /// 用户手动取消（CANCELED）立即停止，不换源重试。
  Future<void> _downloadAndInstall(String ver, {String? forcedPrefix}) async {
    _downloading = true;
    final fileName = 'taozhu-update-$ver.apk';
    // 先尝试接上「上次中断」的系统下载：DownloadManager 自己会断点续传，旧实现一进来
    // 就删文件 + remove 记录，把正在重试的下载取消掉；随后 15 分钟轮询又因切页 unmount
    // 直接退出，App 再也想不起来这个下载 → 用户看到「下载中断后不再继续」。
    // 用户手动「选择下载源」时不恢复旧下载：明确指定新源 = 想换个源从头重下
    if (forcedPrefix != null) await clearPendingDownload();
    final saved = forcedPrefix == null ? await loadPendingDownload() : null;
    int? resumeId;
    if (saved != null && saved.ver == ver && saved.androidId != null) {
      try {
        final st = await _dlChannel.invokeMethod<Map>('status', {'id': saved.androidId}) ?? const {};
        final s = (st['status'] as int?) ?? -1;
        // 1=PENDING / 2=RUNNING / 4=PAUSED（等网络/WiFi）：都还活着，直接恢复轮询
        if (s == 1 || s == 2 || s == 4) resumeId = saved.androidId;
      } catch (_) {}
      if (resumeId == null) await clearPendingDownload();
    }
    if (resumeId == null) {
      // 只有全新下载才清理残留（未下完的坏包 / 被镜像拦截页污染的假文件）
      try {
        final dir = await getDownloadsDirectory();
        final stale = File('${dir?.path}/$fileName');
        if (await stale.exists()) await stale.delete();
      } catch (_) {}
      try {
        await _dlChannel.invokeMethod('deleteFiles', {'names': [fileName]});
      } catch (_) {}
    }
    final custom = await loadUpdateSources();
    final specified = specifiedSource;
    final prefixes = forcedPrefix != null
        ? [forcedPrefix]
        : [
            if (specified.isNotEmpty) specified, // 指定的镜像优先（官方直连差）
            '', // 官方 GitHub 直连
            for (final s in custom)
              if (s['enabled'] == true && '${s['url'] ?? ''}' != specified) '${s['url'] ?? ''}',
          ];
    // 拆包下载：按设备 ABI 选对应 APK（arm64-v8a / armeabi-v7a / x86_64）；查不到 ABI 时回退 universal 命名
    String apkName;
    try {
      final abi = await _dlChannel.invokeMethod<String>('abi');
      apkName = (abi == null || abi.isEmpty)
          ? 'taozhu-app-$ver.apk'
          : 'taozhu-app-$ver-$abi.apk';
    } catch (_) {
      apkName = 'taozhu-app-$ver.apk';
    }
    final base = 'https://github.com/free-zuike/taozhu/releases/download/taozhu-v$ver/$apkName';
    try {
      // 下载前并行轻量探测（HEAD Range 0-0），过滤不可达源，避免直接失败；
      // 置顶源（用户指定镜像）可达时固定第一优先
      // 恢复已有下载时无需再探测（省 10s，也避免弱网时把全部源误判为不可达）
      var usable = resumeId == null
          ? await _probeSources(prefixes, pinned: forcedPrefix ?? specified, ver: ver)
          : <String>[];
      if (resumeId == null && usable.isEmpty) {
        toast(context, '所有下载源均不可达，请稍后重试或从 GitHub Release 页手动下载');
        return;
      }
      var urlIdx = 0;
      while (resumeId != null || urlIdx < usable.length) {
        final int id;
        final rid = resumeId;
        if (rid != null) {
          id = rid;
          resumeId = null; // 只恢复一次；若仍失败则回到正常换源流程
          if (mounted) toast(context, '已继续上次中断的下载，下拉通知栏查看进度');
        } else {
          final enq = await _dlChannel
              .invokeMethod<int>('enqueue', {'url': '${usable[urlIdx]}$base', 'fileName': fileName});
          if (enq == null) {
            urlIdx++;
            continue;
          }
          id = enq;
          await savePendingDownload(PendingDownload(
            ver: ver, fileName: fileName, url: '${usable[urlIdx]}$base', androidId: id,
          ));
          if (mounted) {
            toast(context,
                urlIdx == 0 ? '已在后台开始下载，下拉通知栏查看进度' : '该下载源失败，已自动切换下一个源…');
          }
        }
        var failed = false;
        // 轮询系统下载状态（每 3 秒，上限 15 分钟；通知栏本身也在实时显示进度）
        for (var i = 0; i < 300; i++) {
          await Future.delayed(const Duration(seconds: 3));
          if (!mounted) return;
          final Map st;
          try {
            st = await _dlChannel.invokeMethod<Map>('status', {'id': id}) ?? const {};
          } catch (_) {
            continue;
          }
          final status = (st['status'] as int?) ?? -1;
          if (status == 8) {
            // DownloadManager.STATUS_SUCCESSFUL —— 但代理/镜像可能把拦截页当 200 下完：
            // 先校验文件大小，小于安装包最小可信值 = 下载到的是假文件 → 删除并换下一个源；
            // 大小过关再验 zip 结构（PK 头+EOCD 尾），结构损坏同样按假文件处理
            final dir = await getDownloadsDirectory();
            final file = File('${dir?.path}/$fileName');
            int size = 0;
            try {
              if (file.existsSync()) size = await file.length();
            } catch (_) {}
            if (size < minTrustedBytes || !await _apkLooksValid(file)) {
              try {
                if (file.existsSync()) await file.delete();
              } catch (_) {}
              failed = true;
              break;
            }
            await clearPendingDownload();
            await _installFromDownloads(fileName, size);
            return;
          }
          if (status == -1 || status == 12) {
            // -1 = 下载记录已消失（通知栏取消，DownloadManager 移除记录）｜
            // 12 = DownloadManager.STATUS_CANCELED。用户手动取消 → 立即停止，不换源
            await clearPendingDownload();
            toast(context, '已取消下载');
            return;
          }
          if (status == 16) {
            // DownloadManager.STATUS_FAILED → 旧记录作废，换下一个可用源重试
            await clearPendingDownload();
            failed = true;
            break;
          }
        }
        if (failed) {
          if (usable.isEmpty) {
            // 恢复的旧下载最终失败：重新探测源，自动换源从头再下一次，不把用户卡在「已中断」
            usable = await _probeSources(prefixes, pinned: forcedPrefix ?? specified, ver: ver);
            urlIdx = 0;
          } else {
            urlIdx++;
          }
          continue;
        }
        // 轮询到上限（大文件/慢网）或页面已销毁：不清除 pending，下载仍在系统后台继续；
        // 下次点「继续下载」按 id 接回同一个下载，而不是从头重来。
        return;
      }
      await clearPendingDownload();
      toast(context, '下载失败（所有可用源均失败），请稍后重试或从 GitHub Release 页手动下载');
    } catch (e) {
      toast(context, '启动下载失败：${e.toString().replaceFirst('Exception: ', '')}');
    } finally {
      _downloading = false;
    }
  }

  /// 并行轻量探测下载源可用性（HEAD + Range，Content-Length 需 ≥ 1MB 防拦截页误判），
  /// 按响应耗时升序返回（最快源优先，避免固定顺序导致"第一次不是最快的"）。
  /// 入参为下载前缀列表（'' = 官方直连），探测函数内部拼完整资产 URL。
  /// [pinned] 非空 = 置顶源（「下载源管理」指定的镜像）：可达时固定第一位，不被耗时排序挤掉。
  Future<List<String>> _probeSources(List<String> prefixes, {String pinned = '', String? ver}) async {
    final results = await Future.wait(prefixes.map((p) async {
      final ms = await probeDownloadSource(p, ver: ver);
      return ms == null ? null : (p, ms);
    }));
    final usable = <(String, int)>[];
    for (final r in results) {
      if (r != null) usable.add(r);
    }
    usable.sort((a, b) => a.$2.compareTo(b.$2));
    final list = [for (final r in usable) r.$1];
    // 置顶源可达 → 移到第一位（用户指定镜像时优先用它下载，失败再自动换源）
    if (pinned.isNotEmpty && list.contains(pinned)) {
      list.remove(pinned);
      list.insert(0, pinned);
    }
    return list;
  }

  /// 下载完成后引导安装（文件在应用下载目录，由系统 DownloadManager 写入；size 已通过 ≥1MB 校验）
  Future<void> _installFromDownloads(String fileName, int size) async {
    if (!mounted) return;
    final install = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('更新下载完成'),
        content: Text('安装包已就绪（$fileName · ${(size / 1048576).toStringAsFixed(1)}MB）。\n立即安装？'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('稍后')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('立即安装')),
        ],
      ),
    );
    if (install != true) return;
    try {
      final dir = await getDownloadsDirectory();
      final file = File('${dir?.path}/$fileName');
      if (!file.existsSync()) {
        toast(context, '未找到安装包，请从通知栏或下载目录打开');
        return;
      }
      final result = await OpenFilex.open(file.path);
      if (result.type != ResultType.done) {
        toast(context, '调起安装失败：${result.message}');
      }
    } catch (e) {
      toast(context, '安装失败：${e.toString().replaceFirst('Exception: ', '')}');
    }
  }

  /// 桌面端（Windows/macOS/Linux）：应用内下载对应系统安装包（前台进度条），
  /// 直链失败自动换镜像，保存到下载目录后引导解压覆盖安装。
  Future<void> _downloadDesktop(String ver, {String? forcedPrefix}) async {
    final fileName = switch (defaultTargetPlatform) {
      TargetPlatform.windows => 'taozhu-windows-$ver.zip',
      TargetPlatform.macOS => 'taozhu-macos-$ver.zip',
      TargetPlatform.linux => 'taozhu-linux-$ver.zip',
      _ => '',
    };
    if (fileName.isEmpty) {
      toast(context, '当前平台暂不支持应用内下载');
      return;
    }
    final urls = [
      'https://github.com/free-zuike/taozhu/releases/download/taozhu-v$ver/$fileName',
      'https://gh-proxy.com/https://github.com/free-zuike/taozhu/releases/download/taozhu-v$ver/$fileName',
      'https://ghfast.top/https://github.com/free-zuike/taozhu/releases/download/taozhu-v$ver/$fileName',
    ];
    // 断点续传：上次中断的 .part 与源 URL 一起保留。只有同一个源才允许 Range 续传——
    // 不同镜像返回的内容不一定逐字节一致，跨源拼接会产出坏包；换源一律从头开始。
    // 用户手动「选择下载源」= 明确要换个源重下，此时清进度、只用指定源。
    if (forcedPrefix != null) await clearPendingDownload();
    final pending = forcedPrefix == null ? await loadPendingDownload() : null;
    final canResume = pending != null &&
        pending.ver == ver && pending.fileName == fileName && pending.url.isNotEmpty;
    final official = urls.first;
    final ordered = forcedPrefix != null
        ? <String>[forcedPrefix.isEmpty ? official : '$forcedPrefix$official']
        : <String>[...urls];
    if (canResume && ordered.contains(pending!.url)) {
      ordered.remove(pending.url);
      ordered.insert(0, pending.url);
    }
    var downloaded = 0;
    var total = 0;
    final progress = ValueNotifier<double>(0);
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('正在下载更新'),
        content: ValueListenableBuilder<double>(
          valueListenable: progress,
          builder: (_, v, __) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              LinearProgressIndicator(value: v >= 1 ? null : v),
              const SizedBox(height: 12),
              Text(
                total > 0 && v < 1
                    ? '${(v * 100).toStringAsFixed(0)}% · ${(downloaded / 1048576).toStringAsFixed(1)} / ${(total / 1048576).toStringAsFixed(1)} MB'
                    : v >= 1
                        ? '下载完成…'
                        : '准备下载…',
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 13),
              ),
            ],
          ),
        ),
      ),
    );
    try {
      final dir = await getDownloadsDirectory();
      if (dir == null) throw Exception('找不到下载目录');
      final file = File('${dir.path}/$fileName');
      final part = File('${dir.path}/$fileName.part');
      var ok = false;
      for (var i = 0; i < ordered.length; i++) {
        final url = ordered[i];
        // 只有首选源（与上次中断同一个源）才允许 Range 续传；
        // 换源或服务端不支持 Range 一律从头写，避免拼出坏包
        var offset = 0;
        if (i == 0 && canResume && url == pending!.url && await part.exists()) {
          offset = await part.length();
        }
        downloaded = 0;
        total = 0;
        progress.value = 0;
        final client = http.Client();
        try {
          final req = http.Request('GET', Uri.parse(url));
          if (offset > 0) req.headers['Range'] = 'bytes=$offset-';
          final res = await client.send(req);
          final code = res.statusCode;
          final remaining = res.contentLength ?? 0;
          // 206=断点续传成功；200=服务端忽略 Range，从头重下；其它状态/拦截页 → 换源
          if ((code != 200 && code != 206) || (code == 200 && remaining < 1000000)) {
            client.close();
            continue;
          }
          final appending = code == 206 && offset > 0;
          final baseBytes = appending ? offset : 0;
          total = baseBytes + remaining;
          downloaded = baseBytes;
          // 先记下本轮所用源，中断后下次仍用同一个源续传
          await savePendingDownload(PendingDownload(ver: ver, fileName: fileName, url: url));
          final sink = part.openWrite(mode: appending ? FileMode.append : FileMode.write);
          try {
            await for (final chunk in res.stream) {
              downloaded += chunk.length;
              if (total > 0) progress.value = (downloaded / total).clamp(0.0, 1.0).toDouble();
              sink.add(chunk);
            }
            await sink.flush();
          } finally {
            await sink.close();
          }
          ok = true;
        } catch (_) {
          // 网络中断：保留 .part 与进度记录，下次点「继续下载」从已落盘字节续传
        } finally {
          client.close();
        }
        if (ok) break;
      }
      if (!ok) {
        if (mounted) Navigator.of(context, rootNavigator: true).pop();
        toast(context, '下载中断，已保留进度；再点「继续下载」会从断点接着下');
        return;
      }
      // 完整落盘后才改成正式文件名：未下完的 .part 永远不会被当成可安装的成品
      final size = await part.length();
      if (size < 1000000) {
        await part.delete();
        await clearPendingDownload();
        if (mounted) Navigator.of(context, rootNavigator: true).pop();
        toast(context, '下载内容异常（疑似拦截页），已清除进度，请重试');
        return;
      }
      if (await file.exists()) await file.delete();
      await part.rename(file.path);
      await clearPendingDownload();
      progress.value = 1;
      if (mounted) Navigator.of(context, rootNavigator: true).pop();
      if (!mounted) return;
      final act = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('下载完成'),
          content: Text('安装包已保存到下载目录：\n$fileName\n\n桌面版更新需手动操作：解压后覆盖替换旧程序即可。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, 'open'), child: const Text('打开文件夹')),
            FilledButton(onPressed: () => Navigator.pop(ctx, 'ok'), child: const Text('好')),
          ],
        ),
      );
      if (act == 'open') await _revealFile(file);
    } catch (e) {
      if (mounted) Navigator.of(context, rootNavigator: true).pop();
      toast(context, '下载失败：${e.toString().replaceFirst('Exception: ', '')}');
    }
  }

  /// 在系统文件管理器中显示该文件（Windows explorer / macOS 访达 / Linux xdg-open）
  Future<void> _revealFile(File f) async {
    try {
      if (defaultTargetPlatform == TargetPlatform.windows) {
        await Process.run('explorer', ['/select,', f.path]);
      } else if (defaultTargetPlatform == TargetPlatform.macOS) {
        await Process.run('open', ['-R', f.path]);
      } else {
        await Process.run('xdg-open', [f.parent.path]);
      }
    } catch (_) {
      toast(context, '已保存到下载目录，可手动打开');
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).extension<TaozhuColors>()!;
    return Scaffold(
    
      // 无 AppBar：顶部整块露出主题背景（SafeArea 避让状态栏）
      body: Stack(
        children: [
          Positioned.fill(child: themePageBackground(context)),
          SafeArea(
            child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _userHeader(),
          const SizedBox(height: 18),
          // 账号与同步（账号卡下方、经营上方）：同步状态 + 成员（账号设置+账号管理，移到同步下方）
          _card([
            // 同步状态：图标/颜色随状态区分（异常=红色警示，附件/变更待传=橙色，正常=同步图标）
            (() {
              final (icon, color, warn) = _syncStatusVisual();
              return _item(icon, color, '同步状态', _syncSubtitle(),
                  () => goPage(context, const SyncPanelPage()), warn: warn);
            })(),
            _item(Icons.people_outline, c.primary, '成员', '账号设置 · 店员/老板账号',
                () => Navigator.of(context)
                    .push(MaterialPageRoute(builder: (_) => const MembersPage()))
                    .then((_) => _loadProfile())),
            _item(Icons.devices_outlined, c.primary, '设备管理', '登录设备列表，可删除',
                () => Navigator.of(context)
                    .push(MaterialPageRoute(builder: (_) => const DevicesPage()))),
          ]),
          const SizedBox(height: 18),
          // AI 助手区（对话 + 工具权限/最近活动/本地记忆，对齐参考 App Agent 体系）
          _groupTitle('AI 助手'),
          _card([
            _item(Icons.smart_toy_outlined, c.primary, 'AI 助手',
                '问经营数据 / 一句话记一笔（落单经授权确认）',
                () => goPage(context, const AiAssistantPage())),
            _item(Icons.tune_outlined, c.primary, '工具权限',
                '控制 AI 哪些操作要询问（落单/记忆默认询问）',
                () => goPage(context, const AiToolsPage())),
            _item(Icons.history_outlined, c.primary, '最近活动',
                'AI 执行记录：查询 / 落单 / 记忆',
                () => goPage(context, const AiActivityPage())),
            _item(Icons.bookmark_outline, c.primary, '本地记忆',
                '记住的事项：查看 / 遗忘 / 清空',
                () => goPage(context, const AiMemoryPage())),
          ]),
          const SizedBox(height: 18),
          // 店员账号：仅送货视角，隐藏经营类功能（收款/对账/店铺管理）
          if (_role != 'staff') ...[
            _groupTitle('经营'),
            _card([
              _item(Icons.store_outlined, c.primary, '店铺管理', '店铺列表、新增、编辑',
                  () => goPage(context, const ClientsPage())),
              _item(Icons.payments_outlined, c.success, '收款结账', '登记收款、查看收款历史',
                  () => goPage(context, const PaymentsPage())),
              _item(Icons.account_balance_wallet_outlined, c.primary, '收款账户', '收款方式预设：现金/微信/支付宝…（独立页管理）',
                  () => goPage(context, const PaymentAccountsPage())),
              _item(Icons.description_outlined, c.warning, '对账单', '按店铺+周期生成对账明细，一键复制发送',
                  () => goPage(context, const StatementPage())),
            ]),
            const SizedBox(height: 18),
          ],
          _groupTitle('商品与库存'),
          _card([
            _item(Icons.inventory_2_outlined, c.primary, '库存',
                _lowStocks > 0 || _expiringStocks > 0
                    ? '有 $_lowStocks 项库存不足${_expiringStocks > 0 ? '、$_expiringStocks 项临期' : ''}，点击查看'
                    : '进货/出货自动维护，盘点与预警',
                () => goPage(context, const StocksPage()),
                warn: _lowStocks > 0 || _expiringStocks > 0),
            _item(Icons.sell_outlined, c.primary, '商品管理', '商品与多单位价格', () => goPage(context, const ItemsPage())),
            _item(Icons.account_balance_wallet_outlined, c.danger, '欠款看板', '每店欠款与账期（超 30 天标红）',
                () => goPage(context, const DebtsPage())),
            _item(Icons.label_outline, c.primary, '分类管理', '商品分类 / 店铺分类（两级）',
                () => goPage(context, const CategoriesPage())),
            _item(Icons.local_offer_outlined, c.primary, '价格组', '店铺分级定价：零售/批发/VIP…（记单按等级带价）',
                () => goPage(context, const PriceGroupsPage())),
          ]),
          const SizedBox(height: 18),
          _groupTitle('系统'),
          _card([
            if (_role != 'staff')
              _item(Icons.backup_outlined, c.primary, '数据备份',
                  _backupStatus.isEmpty ? '导出全库存档 / 从备份合并恢复' : _backupStatus,
                  () => goPage(context, const BackupPage()),
                  warn: _backupWarn),
            if (_role != 'staff')
              _item(Icons.auto_awesome_outlined, c.primary, 'AI 识别设置', '配置 AI 记账 Key 与模型（拍照/文字/语音识别）',
                  () => goPage(context, const AiSettingsPage())),
            // 金额舍入入口已移除（用户定稿）：进位临界/精度全部在「店铺管理 → 编辑店铺」的金额规则里按店设置
            _item(Icons.palette_outlined, c.primary, '主题设置', '配色主题 / 明暗模式 / 背景（静态主题）',
                () => goPage(context, const ThemeSettingsPage())),
            _item(Icons.system_update_alt_outlined, c.primary, '检查更新',
                kIsWeb ? 'Web 版随部署更新' : '对比最新版本，应用内下载安装', _checkUpdate),
            _item(Icons.science_outlined, c.primary, '更新版本通道',
                '当前：${updateChannelLabel(_updateChannel)}（预发布版可抢先验证 bug 修复）',
                _pickUpdateChannel),
            if (_role != 'staff')
              _item(Icons.download_outlined, c.primary, '下载测试版',
                  '获取内测预发布 APK（GitHub Releases，含预发布版）', _openTestRelease),
            _item(Icons.dns_outlined, c.primary, '下载源管理', '官方 GitHub 直连 + 自定义镜像（手动测试启用）',
                () => goPage(context, const UpdateSourcesPage())),
            _item(Icons.cleaning_services_outlined, c.primary, '存储清理', '查看并删除安装包/临时文件，释放空间',
                () => goPage(context, const CleanupPage())),
            _item(Icons.receipt_long_outlined, c.primary, '日志',
                '操作记录与错误（全部 / 错误 / 正常 / Debug）',
                () => goPage(context, const LogsPage())),
            if (_role != 'staff')
              _item(Icons.reorder_outlined, c.primary, '修复历史批次顺序',
                  '旧版本保存的批次内顺序错乱时，按创建时间重排后全量同步生效', _fixSort),
            if (_role != 'staff')
              _item(Icons.manage_search_outlined, c.primary, '操作审计',
                  '登录 / 删除 / 修改 / 导入导出等关键操作留痕（仅老板）',
                  () => goPage(context, const AuditPage())),
            _item(Icons.table_chart_outlined, c.primary, '导出全账本流水 CSV',
                '全部店铺出货 / 进货 / 收款；单店导出在「店铺」页，店员自动打码成本',
                _exportTransactionsCsv),
            if (_role != 'staff')
              _item(Icons.restore_from_trash_outlined, c.primary, '回收站',
                  '作废/红冲的单据快照：查看原因、恢复入账或彻底删除',
                  () => goPage(context, const TrashPage())),
          ]),
          const SizedBox(height: 24),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size.fromHeight(48),
                    foregroundColor: c.danger,
                    side: BorderSide(color: c.danger),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                  onPressed: _loggedIn ? _logout : () => Navigator.of(context)
                      .push(MaterialPageRoute(builder: (_) => const LoginPage())),
                  child: Text(_loggedIn ? '退出登录' : '登录'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton(
                  style: FilledButton.styleFrom(
                    minimumSize: const Size.fromHeight(48),
                    backgroundColor: c.primary,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                  onPressed: _switchAccount,
                  child: const Text('切换账号'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Center(
            child: Text('陶朱 v$APP_VERSION',
                style: TextStyle(color: c.textSub, fontSize: 12)),
          ),
          const SizedBox(height: 16),
        ],
        ),
      ),
      ],
      ),
    );
  }

  /// 统计卡：记账天数 / 当前店铺总笔数 / 总账本结余（本地核算，三格并排）
  Widget _vsep(TaozhuColors c) => Container(width: 1, height: 30, color: c.divider);

  /// 顶部用户块：头像+名字/角色/地址 与 记账天数/本店交易/店铺结余 合成一块。
  /// 背景透明——直接露出底部主题背景图案（手势退出时透过能看到店铺等选项与背景）。
  Widget _userHeader() {
    final c = Theme.of(context).extension<TaozhuColors>()!;
    Widget cell(String label, String value, {Color? color}) {
      return Expanded(
        child: Column(
          children: [
            Text(value,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 17, fontWeight: FontWeight.w800, color: color ?? c.textMain)),
            const SizedBox(height: 4),
            Text(label, style: TextStyle(fontSize: 11, color: c.textSub)),
          ],
        ),
      );
    }

    final h = DateTime.now().hour;
    final greeting = h >= 5 && h < 12
        ? '早上好'
        : h >= 12 && h < 18
            ? '下午好'
            : h >= 18 && h < 23
                ? '晚上好'
                : '夜深了，注意休息';

    // 问候图标：早晨日出 / 中午太阳 / 晚上月亮 / 夜深安睡
    final greetingIcon = h >= 5 && h < 12
        ? Icons.wb_twilight
        : h >= 12 && h < 18
            ? Icons.wb_sunny
            : h >= 18 && h < 23
                ? Icons.nightlight_round
                : Icons.bedtime;

    return Container(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Column(
        children: [
          // 头像：居中、放大（顶部）
          Container(
            width: 88,
            height: 88,
            clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(
              color: c.primary.withOpacity(0.12),
              shape: BoxShape.circle,
            ),
            child: UserAvatar(
              size: 88,
              name: _username,
              localPath: _avatarLocalPath.isEmpty ? null : _avatarLocalPath,
              hasAvatar: _avatar && _avatarUrl.isNotEmpty,
              url: _avatarUrl,
              token: _avatarToken,
            ),
          ),
          const SizedBox(height: 12),
          // 问候语（带时段图标）+ 用户名同一排，居中
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(greetingIcon, size: 18, color: c.primary),
              const SizedBox(width: 6),
              Text(greeting,
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: c.primary)),
              const SizedBox(width: 10),
              Flexible(
                child: Text(
                  _username.isEmpty ? (_role == 'staff' ? '店员账号' : '老板账号') : _username,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: c.textMain),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '${_role == 'staff' ? '店员' : '老板'} · ${_base.isEmpty ? '未设置服务器地址' : _base}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 12, color: c.textSub),
          ),
          // 未登录：本地模式引导（登录 = 云端同步开关，不强制——用户"不打算用云端同步也要能进去用"）
          if (!_loggedIn) ...[
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: () => Navigator.of(context)
                  .push(MaterialPageRoute(builder: (_) => const LoginPage())),
              icon: const Icon(Icons.login, size: 18),
              label: const Text('登录（启用云端同步）'),
            ),
            const SizedBox(height: 4),
            Text('当前为本地模式：数据仅保存在本机；登录后可多端同步共享',
                textAlign: TextAlign.center, style: TextStyle(fontSize: 12, color: c.textSub)),
          ],
          // 统计三列（仅老板）：本地核算秒开；Web 直连核算
          if (_role != 'staff') ...[
            const SizedBox(height: 16),
            Container(height: 1, color: c.divider),
            const SizedBox(height: 12),
            Row(
              children: [
                cell('记账天数', '$_bookDays'),
                _vsep(c),
                cell('本店交易', '$_curClientCount'),
                _vsep(c),
                cell('店铺结余', '¥${fmtMoney(_totalBalance)}',
                    color: _totalBalance >= 0 ? c.success : c.danger),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _groupTitle(String t) {
    final c = Theme.of(context).extension<TaozhuColors>()!;
    return Padding(
      padding: const EdgeInsets.only(left: 4, bottom: 8),
      child: Text(t, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: c.textSub)),
    );
  }

  /// 分组圆角卡（内嵌多个功能项，自动加分隔线）
  Widget _card(List<Widget> tiles) {
    final c = Theme.of(context).extension<TaozhuColors>()!;
    return Container(
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        children: [
          for (int i = 0; i < tiles.length; i++) ...[
            if (i > 0) Divider(height: 1, indent: 56, color: c.divider),
            tiles[i],
          ],
        ],
      ),
    );
  }

  Widget _item(IconData icon, Color color, String title, String subtitle, VoidCallback onTap,
      {bool warn = false}) {
    final c = Theme.of(context).extension<TaozhuColors>()!;
    return ListTile(
      leading: Container(
        width: 36,
        height: 36,
        decoration: BoxDecoration(color: color.withOpacity(0.12), borderRadius: BorderRadius.circular(10)),
        child: Icon(icon, size: 20, color: color),
      ),
      title: Text(title,
          style: TextStyle(fontSize: 15, color: warn ? c.danger : c.textMain,
              fontWeight: warn ? FontWeight.w600 : null)),
      subtitle: Text(subtitle,
          style: TextStyle(fontSize: 12, color: warn ? c.danger : c.textSub)),
      trailing: Icon(Icons.chevron_right, color: c.textSub),
      // 防连点：500ms 内重复点击忽略（避免连续 push 页面/重复触发网络请求）
      onTap: () {
        final now = DateTime.now().millisecondsSinceEpoch;
        if (now - _lastTapAt < 500) return;
        _lastTapAt = now;
        onTap();
      },
    );
  }
}
