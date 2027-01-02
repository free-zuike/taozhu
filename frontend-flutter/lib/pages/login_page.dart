import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'dart:io';
import 'package:path_provider/path_provider.dart';
import '../api.dart';
import '../local_db.dart';
import '../log.dart';
import '../sync_service.dart';
import '../theme.dart';
import '../utils/money.dart';
import '../version.dart';
import '../widgets/bottom_shell.dart';
import 'router.dart';

class LoginPage extends StatefulWidget {
  const LoginPage({super.key});
  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  final _baseCtrl = TextEditingController();
  final _userCtrl = TextEditingController();
  final _passCtrl = TextEditingController();
  final _codeCtrl = TextEditingController();
  bool _initialized = true;
  bool _busy = false;
  bool _needTotp = false; // 该账号已开启两步验证，等待输入验证码

  @override
  void initState() {
    super.initState();
    _check();
  }

  Future<void> _check() async {
    try {
      final d = await Api.instance.get('/auth/bootstrap/status');
      setState(() => _initialized = d['initialized'] == true);
    } catch (_) {
      setState(() => _initialized = true);
    }
    _baseCtrl.text = kIsWeb ? Uri.base.origin : await Api.instance.getBase();
  }

  Future<void> _submit() async {
    // Web：自动使用当前访问的域名作为服务器地址（自部署/fork 都正确）；App/桌面手动填写
    final base = kIsWeb ? Uri.base.origin : _baseCtrl.text.trim();
    if (base.isEmpty) {
      _toast('请先填写服务器地址（必填）：您自己的服务器，如 https://您的域名');
      return;
    }
    if (_userCtrl.text.trim().isEmpty || _passCtrl.text.isEmpty) {
      _toast('请输入邮箱 / 账号和密码');
      return;
    }
    setState(() => _busy = true);
    try {
      await Api.instance.setBase(base);
      final d = _initialized
          ? await Api.instance.post('/auth/login', {
              'username': _userCtrl.text.trim(),
              'password': _passCtrl.text,
              if (_needTotp) 'code': _codeCtrl.text.trim(),
            })
          : await Api.instance.post('/auth/bootstrap', {
              'username': _userCtrl.text.trim(),
              'password': _passCtrl.text,
            });
      // 两步验证：密码正确但缺验证码 → 显示验证码输入框，再次提交
      if (d['need_totp'] == true) {
        if (mounted) setState(() => _needTotp = true);
        _toast('该账号已开启两步验证，请输入验证码');
        return;
      }
      // 账号切换检测：先读本地已存账号（旧账号），登录成功后再覆盖——
      // 上一账号本地库（含待同步队列/同步游标）必须清空，否则新账号
      // 带着旧账号数据/队列（如老板未推送的变更在店员账号下推送 403）= 数据串号
      final prevAccount = await Api.instance.getAccount();
      await Api.instance.setToken(d['token'] as String);
      // 双 token：refresh_token 本地保存（access 过期后静默刷新用；旧版单 token 无此字段跳过）
      final rt = d['refresh_token'] as String?;
      if (rt != null && rt.isNotEmpty) await Api.instance.setRefreshToken(rt);
      final role = '${(d['user'] as Map?)?['role'] ?? ''}';
      await Api.instance.setRole(role);
      // 登录账号本地缓存（离线时账号设置页也显示）
      final newAccount = '${(d['user'] as Map?)?['username'] ?? ''}';
      await Api.instance.setAccount(newAccount);
      if (prevAccount.isNotEmpty && prevAccount != newAccount) {
        await _clearAccountLocalData();
        await Api.instance.setAccount(newAccount);
      }
      // 登录名/头像状态以 /auth/me 为准（登录响应不含头像）
      try {
        final me = await Api.instance.get('/auth/me');
        final mu = me['user'] as Map?;
        if (mu != null) {
          await Api.instance.setUsername('${mu['display_name'] ?? mu['username'] ?? ''}');
          await Api.instance.setAccount('${mu['username'] ?? ''}');
          await Api.instance.setAvatar(mu['avatar'] != null);
          final uid = '${mu['id'] ?? ''}';
          await Api.instance.setUid(uid);
          // 主题按账号隔离：换号登录时重置本地主题并拉当前账号自己的主题
          //（本地主题存储是设备级的，此前店员登录会沿用老板的主题）
          try {
            await ThemeConfig.instance.ensureOwner(uid);
          } catch (_) {}
        }
      } catch (_) {}
      Api.resetAuthExpired(); // 登录成功后复位失效标志——下次登录态失效可再次自动跳转
      if (!mounted) return;
      appLog('auth', '登录成功：$newAccount${role.isNotEmpty ? '（${role == 'admin' ? '老板' : '店员'}）' : ''}', level: 'info');
      // 金额舍入口径初始化：读本地缓存 + 后台拉服务器配置（记单/统计/收款本地计算用同口径）
      Money.ensure();
      Navigator.of(context)
          .pushReplacement(MaterialPageRoute(builder: (_) => const BottomShell()));
    } catch (e) {
      _toast(e.toString().replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    toast(context, msg);
  }

  /// 账号切换时清空上一账号本地数据：本地库 + 附件本地副本 + 同步进度游标。
  /// 关键：本地库清空后同步进度必须一并重置，否则新账号登录只做增量 pull，
  /// 游标之前的服务器数据（大部分历史）永远拉不到，造成"假同步、数据拉不全"；
  /// 且旧账号待同步队列残留会在新账号下推送（403）= 数据串号。
  Future<void> _clearAccountLocalData() async {
    await LocalDb.clearAll();
    if (!kIsWeb) {
      try {
        final root = await getApplicationDocumentsDirectory();
        final dir = Directory('${root.path}/attachments');
        if (dir.existsSync()) await dir.delete(recursive: true);
      } catch (_) {}
    }
    await SyncService.resetSyncState();
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).extension<TaozhuColors>()!;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: Stack(
        children: [
          Positioned.fill(child: themePageBackground(context)),
          Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 36),
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(20),
                boxShadow: dark
                    ? null
                    : [BoxShadow(color: Colors.black.withOpacity(0.06), blurRadius: 24, offset: const Offset(0, 8))],
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // 品牌区
                  Center(
                    child: Container(
                      width: 64,
                      height: 64,
                      decoration: BoxDecoration(
                        color: c.primary.withOpacity(0.12),
                        borderRadius: BorderRadius.circular(18),
                      ),
                      child: Icon(Icons.storefront, size: 34, color: c.primary),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text('陶朱',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 30, fontWeight: FontWeight.w800, color: c.textMain)),
                  const SizedBox(height: 6),
                  Text('出货 · 进货 · 收款 · 库存',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: c.textSub, fontSize: 13)),
                  const SizedBox(height: 28),
                  if (kIsWeb) ...[
                    // Web：自动使用当前访问的域名，无需填写
                    Text('当前服务器：${Uri.base.origin}',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: c.textSub, fontSize: 12)),
                    const SizedBox(height: 14),
                  ] else ...[
                    _field(_baseCtrl, Icons.dns_outlined, '服务器地址', '您的服务器地址，如 https://xxx.com'),
                    const SizedBox(height: 14),
                  ],
                  AutofillGroup(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _field(_userCtrl, Icons.person_outline, '邮箱 / 账号', null,
                            autofill: const [AutofillHints.username]),
                        const SizedBox(height: 14),
                        TextField(
                          controller: _passCtrl,
                          obscureText: true,
                          enableSuggestions: false,
                          autocorrect: false,
                          // 密码管理器（Bitwarden 等）依赖 autocomplete 识别可填充字段
                          autofillHints: const [AutofillHints.password],
                          style: TextStyle(color: c.textMain),
                          decoration: _dec(Icons.lock_outline, '密码', null),
                          onSubmitted: (_) => _submit(),
                        ),
                      ],
                    ),
                  ),
                  if (_needTotp) ...[
                    const SizedBox(height: 14),
                    TextField(
                      controller: _codeCtrl,
                      keyboardType: TextInputType.number,
                      maxLength: 6,
                      autofillHints: const [AutofillHints.oneTimeCode],
                      style: TextStyle(color: c.textMain),
                      decoration: _dec(Icons.security_outlined, '两步验证码', '验证器 App 里的 6 位数字'),
                      onSubmitted: (_) => _submit(),
                    ),
                  ],
                  const SizedBox(height: 26),
                  FilledButton(
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(48),
                      backgroundColor: c.primary,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                      textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                    ),
                    onPressed: _busy ? null : _submit,
                    child: Text(_busy
                        ? '登录中…'
                        : _needTotp
                            ? '验证并登录'
                            : (_initialized ? '登录' : '创建账号并登录')),
                  ),
                  if (!_initialized) ...[
                    const SizedBox(height: 12),
                    Text('首次使用：以上为老板账号，创建后即可登录',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: c.warning, fontSize: 13)),
                  ],
                  const SizedBox(height: 16),
                  Text('v$APP_VERSION',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: c.textSub, fontSize: 12)),
                ],
              ),
            ),
          ),
        ),
      ),
        ],
      ),
    );
  }

  InputDecoration _dec(IconData icon, String label, String? hint) {
    final c = Theme.of(context).extension<TaozhuColors>()!;
    return InputDecoration(
      labelText: label,
      hintText: hint,
      prefixIcon: Icon(icon, size: 20, color: c.textSub),
      filled: true,
      fillColor: c.field,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide.none,
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide.none,
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: c.primary, width: 1.4),
      ),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
    );
  }

  Widget _field(TextEditingController ctrl, IconData icon, String label, String? hint,
      {List<String>? autofill}) {
    final c = Theme.of(context).extension<TaozhuColors>()!;
    return TextField(
      controller: ctrl,
      autofillHints: autofill,
      style: TextStyle(color: c.textMain),
      decoration: _dec(icon, label, hint),
    );
  }
}