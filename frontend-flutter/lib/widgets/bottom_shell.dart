import 'dart:async';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import '../api.dart';
import '../realtime_sync.dart';
import '../share_inbox.dart';
import '../sync_service.dart';
import '../log.dart';
import '../theme.dart';
import '../version.dart';
import '../utils/github_release.dart';
import 'center_sheet.dart';
import 'force_update_dialog.dart';
import '../pages/sale_page.dart';
import '../pages/my_page.dart';
import '../pages/purchase_page.dart';
import '../pages/purchase_history_page.dart';
import '../pages/ledger_page.dart';
import '../pages/stats_page.dart';

/// 底部悬浮胶囊导航（对齐移动记账信息架构）：
/// 交易（流水，账本=店铺胶囊筛选，出货·收款）/ 统计 / 中央「记一笔」/ 进货（记录，独立不分店）/ 我的
class BottomShell extends StatefulWidget {
  const BottomShell({super.key});
  @override
  State<BottomShell> createState() => _BottomShellState();
}

class _BottomShellState extends State<BottomShell> with WidgetsBindingObserver {
  int _index = 0;
  bool _isStaff = false; // 店员：无统计权限，隐藏统计 tab

  // 懒构建：只有切到的 tab 才实例化（避免 IndexedStack 预构建全部页面 →
  // 启动瞬间 4 个页面同时 initState 并发发网络请求导致"重复请求 + 挂起"）。
  // 已构建的 tab 保留状态（IndexedStack 持有），切回不重载。
  // 店员无统计/进货权限（用户定稿）：底部只显示 交易/记一笔/我的，但页面数组保持全量
  // （导航索引不变：0 交易、1 统计(隐藏)、2 进货(隐藏)、3 我的——隐藏 tab 永不跳转即可）
  final List<Widget> _pages = const [
    LedgerPage(),
    StatsPage(),
    PurchaseHistoryPage(),
    MyPage(),
  ];
  late final List<bool> _built = [true, false, false, false];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 服务端 426 强制更新门禁 → 弹不可关闭的更新窗（Web 部署即新不注册）
    if (!kIsWeb) {
      Api.onForceUpdate = (latest) {
        if (mounted) showForceUpdateDialog(context, latest);
      };
    }
    Api.instance.getRole().then((r) {
      if (mounted) setState(() => _isStaff = r == 'staff');
    });
    // 启动同步：首次 full，后续增量 pull + 推送待发（静默）
    // reason='enter'：登录/冷启动进入系统 → 同步结果无论是否 0 条都写一条日志（登录后自动同步完成）
    SyncService.sync(reason: 'enter');
    if (kIsWeb) {
      // Web 无本地同步流程（sync() 直接 return）：也记一条，登录后日志页可确认
      appLog('sync', 'Web 端直连服务器：登录后无需本地同步（数据实时读取）', level: 'info');
    }
    // Web 无本地同步流程（sync() 直接 return）：补拉一次 /auth/me 确认当前账号 id，
    // 主题归属（按账号隔离）+ WS 主题广播过滤都依赖 uid（老会话/升级后直接进主界面时补齐）
    if (kIsWeb) unawaited(_bootstrapWebSession());
    // 实时同步：保持 WebSocket 连接，服务端有变更立即拉取（断线自动重连）
    RealtimeSync.instance.start();
    // 微信/系统「分享图片 → 陶朱」：领取待处理分享并自动识别记账（可修改后保存）
    ShareInbox.init(_handleSharedImage);
    // 强制更新检查：启动延迟静默查 latest-version 的 min_supported，当前版本低于最低支持 →
    // 弹不可关闭的更新窗（更新检查属网络动作，网络失败/Web 静默跳过，不违背本地优先）
    _checkForceUpdate();
  }

  /// Web 启动补齐当前账号 id + 主题归属（主题按账号隔离；Web 无 syncMyProfile 流程）
  Future<void> _bootstrapWebSession() async {
    try {
      if (!await Api.instance.hasToken()) return;
      final d = await Api.instance.get('/auth/me');
      final u = d['user'] as Map?;
      final uid = '${u?['id'] ?? ''}';
      if (uid.isEmpty) return;
      await Api.instance.setUid(uid);
      if (u != null) {
        await Api.instance.setUsername('${u['display_name'] ?? u['username'] ?? ''}');
        await Api.instance.setAccount('${u['username'] ?? ''}');
        await Api.instance.setAvatar(u['avatar'] != null);
      }
      await ThemeConfig.instance.ensureOwner(uid);
      if (mounted) setState(() {});
    } catch (_) {}
  }

  /// 收到分享图片：弹窗选「出货/进货」→ 打开对应记单页自动识别填行（草稿可修改，确认后才保存）
  Future<void> _handleSharedImage(Uint8List bytes, String mime) async {
    if (!mounted) return;
    final kind = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('分享图片记账'),
        content: const Text('识别为哪类单据？识别结果可修改后再保存'),
        actions: [
          // 店员不记进货（用户定稿）：分享图片记账弹窗隐藏「进货」选项
          if (!_isStaff)
            TextButton(
              onPressed: () => Navigator.pop(ctx, 'purchase'),
              child: const Text('进货'),
            ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, 'sale'),
            child: const Text('出货'),
          ),
        ],
      ),
    );
    if (kind == null || !mounted) return;
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => kind == 'sale'
          ? SalePage(shareBytes: bytes, shareMime: mime)
          : PurchasePage(shareBytes: bytes, shareMime: mime),
    ));
  }

  /// 切换 tab：首次切到才构建页面（懒加载防启动并发请求）
  void _selectTab(int i) {
    setState(() {
      _built[i] = true;
      _index = i;
    });
  }

  /// 启动强制更新检查：直连 GitHub 取最新版本（用户定案不走服务器代理），
  /// 本地内置 MIN_SUPPORTED_VERSION 常量（与 src/version.ts 同步）——低于最低支持弹不可关闭更新窗
  Future<void> _checkForceUpdate() async {
    if (kIsWeb) return;
    await Future.delayed(const Duration(milliseconds: 1500));
    if (!mounted) return;
    try {
      final d = await fetchLatestRelease();
      final latest = '${d['latest'] ?? ''}';
      if (latest.isEmpty) return; // GitHub 不可达：静默（更新检查路径仍会再次触发）
      if (versionBelow(APP_VERSION, MIN_SUPPORTED_VERSION)) {
        await showForceUpdateDialog(context, latest);
      }
    } catch (_) {
      // 网络失败静默：同步/检查更新路径仍会再次触发
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    RealtimeSync.instance.stop();
    super.dispose();
  }

  /// 回到前台：立即重连 WS 并触发一次同步（不等退避——退避在 8/20/60s 大间隔时跨端刷新
  /// 要等很多秒，用户"备注修改跨端很多秒才刷新"）；同步时机其余由 WS 事件驱动
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      RealtimeSync.instance.reconnectNow();
    }
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final c = Theme.of(context).extension<TaozhuColors>()!;
    // 悬浮胶囊四周/下方露出的 Scaffold 底部区域跟随主题——用户"胶囊下方白色边框长条"：
    // 亮色默认 0xFFF6F7F9 纯白平板与页面渐变不衔接、暗色固定 0xFF17181C 死黑；
    // 统一用页面背景同源色（亮=渐变顶部 lerp(primary,white,0.84)、暗=主题深调非死黑）
    final navColor = dark
        ? Color.lerp(c.primary, Colors.black, 0.45)
        : Color.lerp(c.primary, Colors.white, 0.84);
    return Scaffold(
      backgroundColor: navColor,
      body: IndexedStack(
        index: _index,
        // 懒构建：未切到的 tab 先不放（占位），切到时才实例化——避免启动时全部页面并发 initState 发请求
        children: [
          for (var i = 0; i < _pages.length; i++)
            _built[i] ? _pages[i] : const SizedBox.shrink(),
        ],
      ),
      bottomNavigationBar: Stack(
        children: [
          // 底部区域=页面渐变底部同色（衔接 body，非 themePageBackground 渐变顶部白段——
          // 底部仅 76px 高，铺全屏渐变只显示顶部白色段=用户"胶囊下方一条白渐变线"）
          Positioned.fill(
            child: Container(
              color: dark ? const Color(0xFF101216) : Color.lerp(c.primary, Colors.white, 0.62),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Container(
              height: 64,
              decoration: BoxDecoration(
                // 胶囊：夜晚=中性深色半透明（透出背景图案，不用主题色调=用户"悬浮导航为什么是设置的颜色"）；
                // 白天=浅色半透明
                color: dark
                    ? Colors.black.withValues(alpha: 0.65)
                    : Color.lerp(c.primary, Colors.white, 0.96)!.withValues(alpha: 0.9),
                borderRadius: BorderRadius.circular(28),
                boxShadow: [
                  BoxShadow(color: Colors.black.withOpacity(dark ? 0.25 : 0.08), blurRadius: 16, offset: const Offset(0, 4)),
                ],
              ),
              child: Row(
                children: [
                  _navItem(0, Icons.receipt_long_outlined, '交易'),
                  if (!_isStaff) _navItem(1, Icons.bar_chart_outlined, '统计'),
                  _centerButton(),
                  // 店员不记进货（用户定稿：店员无进货权限）：隐藏进货 tab；"我的"仍在最后
                  if (!_isStaff) _navItem(2, Icons.shopping_cart_outlined, '进货'),
                  _navItem(_isStaff ? 2 : 3, Icons.person_outline, '我的'),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _navItem(int i, IconData icon, String label) {
    final c = Theme.of(context).extension<TaozhuColors>()!;
    final active = _index == i;
    final color = active ? c.primary : c.textSub;
    return Expanded(
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () => _selectTab(i),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, color: color, size: 24),
            const SizedBox(height: 2),
            Text(label,
                style: TextStyle(fontSize: 11, color: color, fontWeight: active ? FontWeight.w600 : FontWeight.w400)),
          ],
        ),
      ),
    );
  }

  Widget _centerButton() {
    final c = Theme.of(context).extension<TaozhuColors>()!;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: GestureDetector(
        onTap: _showQuickBook,
        child: Container(
          width: 52,
          height: 52,
          decoration: BoxDecoration(
            color: c.primary,
            shape: BoxShape.circle,
            boxShadow: [BoxShadow(color: c.primary.withOpacity(0.4), blurRadius: 10, offset: const Offset(0, 3))],
          ),
          child: const Icon(Icons.add, color: Colors.white, size: 30),
        ),
      ),
    );
  }

  void _showQuickBook() {
    showCenterSheet<void>(
      context: context,
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 14),
            child: Text('记一笔', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 16)),
          ),
          ListTile(
            leading: const Icon(Icons.storefront, color: Color(0xFF409EFF)),
            title: const Text('出货记单'),
            subtitle: const Text('给店铺送货'),
            onTap: () {
              Navigator.pop(ctx);
              Navigator.of(context).push(MaterialPageRoute(builder: (_) => const SalePage()));
            },
          ),
          // 店员不记进货（用户定稿）：记一笔弹窗隐藏「进货记单」
          if (!_isStaff)
            ListTile(
              leading: const Icon(Icons.shopping_cart, color: Color(0xFF67C23A)),
              title: const Text('进货记单'),
              subtitle: const Text('从供应商进货'),
              onTap: () {
                Navigator.pop(ctx);
                Navigator.of(context).push(MaterialPageRoute(builder: (_) => const PurchasePage()));
              },
            ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }
}
