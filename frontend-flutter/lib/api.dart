/// API 封装：服务器地址可手动设置 + token + 401/426 处理（http 包，三端通用）
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart' show MediaType;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:shared_preferences/shared_preferences.dart';
import 'log.dart';
import 'system_proxy.dart';
import 'version.dart';

/// 全局共享 HTTP 客户端（连接池 keep-alive）：同一服务器连接复用，减少重复 DNS 解析与 TLS
/// 握手（对齐参考实现 dio 的连接复用；http 顶层函数每次新建连接=弱网下"动不动解析失败"根因）。
final http.Client _sharedHttpClient = http.Client();

/// 设备唯一 id（首次生成存本地）：设备管理按台上报/区分（x-device-id 头）
String? _devIdCache;
Future<String> deviceId() async {
  if (_devIdCache != null) return _devIdCache!;
  final p = await SharedPreferences.getInstance();
  var id = p.getString('taozhu_device_id') ?? '';
  if (id.isEmpty) {
    final rnd = Random();
    id = 'dev-${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}-'
        '${List.generate(8, (_) => rnd.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
    await p.setString('taozhu_device_id', id);
  }
  _devIdCache = id;
  return id;
}

/// GET 请求短缓存条目：进行中的 Future + 完成结果/错误（3 秒内复用）
class _GetEntry {
  _GetEntry(this.fut);
  final Future<Map<String, dynamic>> fut;
  Map<String, dynamic>? result;
  Object? error;
  bool done = false;
  DateTime? doneAt;
}

class Api {
  Api._();
  static final Api instance = Api._();

  /// 强制更新回调（服务端 426 / latest-version.min_supported 触发）：由 App 启动处注册，
  /// 弹出不可关闭的更新窗；参数 = 最低需更新到的最新版本号。Web 端无强制更新（部署即新），不注册。
  static void Function(String latest)? onForceUpdate;

  static const _tokenKey = 'taozhu_token';
  static const _baseKey = 'taozhu_api_base';
  static const _roleKey = 'taozhu_role';
  static const _usernameKey = 'taozhu_username';
  static const _accountKey = 'taozhu_account';
  static const _uidKey = 'taozhu_uid';
  static const _avatarKey = 'taozhu_avatar';
  static const _cachePrefix = 'taozhu_cache_';
  // 无内置默认地址：个人部署模式，登录页必须显式填写自己的服务器地址
  // （Web 生产构建通过 --dart-define=API_BASE 注入默认值，留空即连；App 不注入 → 必填）
  static const _envBase = String.fromEnvironment('API_BASE');

  /// 网络层离线标记：最近一次请求因网络异常失败 → true。
  /// 页面加载据此跳过无意义的网络刷新（本地优先：无网络时只用本地缓存/本地库，不发请求）
  static bool _offlineMarked = false;
  static bool get isOffline => _offlineMarked;

  /// 规范化服务器地址：去空格/尾斜杠，缺协议头自动补 https://
  static String _norm(String raw) {
    var b = raw.trim().replaceAll(RegExp(r'/+$'), '');
    if (b.isNotEmpty && !b.startsWith('http://') && !b.startsWith('https://')) {
      b = 'https://$b';
    }
    return b;
  }

  Future<String> _base() async {
    final p = await SharedPreferences.getInstance();
    final stored = p.getString(_baseKey);
    if (stored != null && stored.isNotEmpty) return _norm(stored);
    return _norm(_envBase);
  }

  Future<String?> _token() async {
    final p = await SharedPreferences.getInstance();
    return p.getString(_tokenKey);
  }

  /// 供图片加载等场景读 token（如 Image.network 的 Authorization 头）
  Future<String?> getTokenValue() => _token();

  Future<void> setToken(String t) async {
    (await SharedPreferences.getInstance()).setString(_tokenKey, t);
  }

  Future<void> clearToken() async {
    (await SharedPreferences.getInstance()).remove(_tokenKey);
  }

  Future<bool> hasToken() async => (await _token())?.isNotEmpty ?? false;

  /// 清除当前账号的本地数据（切换账号/退出时调用，防数据串号）：
  /// token、角色、用户名、登录账号、头像状态、接口缓存（taozhu_cache_*）、离线待同步队列
  Future<void> clearLocalData() async {
    final p = await SharedPreferences.getInstance();
    p.remove(_tokenKey);
    p.remove(_roleKey);
    p.remove(_usernameKey);
    p.remove(_accountKey);
    p.remove(_uidKey);
    p.remove(_avatarKey);
    p.remove(_refreshTokenKey);
    p.remove(_pendingKey);
    final keys = p.getKeys().where((k) => k.startsWith(_cachePrefix)).toList();
    for (final k in keys) {
      await p.remove(k);
    }
  }

  /// 只清登录态（token/角色/头像），**保留本地数据库与接口缓存（本地快照）**：
  /// 「退出登录」用——同一账号重登仍离线秒开、本地可用逻辑不丢（用户"退出登录再重新登录
  /// 失去了本地可用的逻辑"）；换账号由 clearLocalData 负责清缓存防串号。
  /// 保留 _accountKey：登录页靠它识别"上次登录的是哪个账号"，换号登录时才能清库
  /// （此前退出即清掉 → 退出后换号登录检测不到账号变化、旧账号本地库/待推送队列残留）。
  Future<void> clearAuthOnly() async {
    final p = await SharedPreferences.getInstance();
    p.remove(_tokenKey);
    p.remove(_roleKey);
    p.remove(_avatarKey);
    p.remove(_refreshTokenKey);
    // 保留 _usernameKey：本地库在，重登同账号显示名不丢；切换账号清库时一并清
    // 保留 taozhu_cache_*：接口缓存=离线可用快照，退出/失效重登不应丢失（换账号才清）
  }

  static const _refreshTokenKey = 'taozhu_refresh_token';

  /// 登录失效全局处理（对齐参考实现：401 刷新确认无效 → 自动登出，无需用户手动退出登录）：
  /// 清登录态（**保留本地库与接口缓存**，重新登录离线可用不丢）→ 回调 UI 跳登录页。
  /// 防并发：同一失效期只触发一次（多请求同时 401 只跳一次）；重新登录成功后 resetAuthExpired。
  static void Function()? onAuthExpired;
  static bool _authExpiredFired = false;
  static void resetAuthExpired() => _authExpiredFired = false;
  static Future<void> _handleAuthExpired() async {
    if (_authExpiredFired) return;
    _authExpiredFired = true;
    await Api.instance.clearAuthOnly();
    onAuthExpired?.call();
  }

  Future<void> setRefreshToken(String rt) async {
    (await SharedPreferences.getInstance()).setString(_refreshTokenKey, rt);
  }

  Future<String> getRefreshToken() async =>
      (await SharedPreferences.getInstance()).getString(_refreshTokenKey) ?? '';

  /// 双 token 静默刷新（单例防并发）：同一时刻多个请求 401 只刷一次，其余 await 同一 future。
  /// 返回三态：true=刷新成功 / false=refresh 明确无效（需重新登录）/ null=网络失败（保留登录态，下次重试）
  static Future<bool?>? _refreshing;
  static Future<bool?> _tryRefreshToken() {
    final existing = _refreshing;
    if (existing != null) return existing;
    final f = _doRefreshToken();
    _refreshing = f;
    f.whenComplete(() => _refreshing = null);
    return f;
  }

  /// 刷新结果：null=网络失败（保留 token 不清登录，调用方按网络错误处理）；
  /// true=成功；false=refresh 明确无效（400/401，清登录）。
  static Future<bool?> _doRefreshToken() async {
    final rt = await Api.instance.getRefreshToken();
    // 从未登录/本地模式/凭据已清（无 refresh）：按"未登录"处理而非"登录过期"——
    // 不触发 _handleAuthExpired 强制跳登录页，本地可用逻辑不被登录门禁打断
    if (rt.isEmpty) return null;
    try {
      final base = await Api.instance._base();
      if (base.isEmpty) return false;
      final r = await http
          .post(Uri.parse('$base/api/v1/auth/refresh'),
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode({'refresh_token': rt}))
          .timeout(const Duration(seconds: 20));
      if (r.statusCode == 200) {
        final d = jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>;
        final nt = d['token'] as String?;
        if (nt == null || nt.isEmpty) return false;
        await Api.instance.setToken(nt);
        final nrt = d['refresh_token'] as String?;
        if (nrt != null && nrt.isNotEmpty) await Api.instance.setRefreshToken(nrt);
        return true;
      }
      // 400/401=refresh 明确无效；其它状态码（5xx 等）按网络/服务异常处理不清登录
      if (r.statusCode == 400 || r.statusCode == 401) return false;
      return null;
    } catch (_) {
      // 网络/DNS/超时：不清 token、不清登录，返回 null 由调用方按网络错误处理（本地可用不丢）
      return null;
    }
  }

  /// 刷新失败（网络层）的可读提示：从未登录（无 refresh 凭据）→ 引导登录；已登录 → 网络问题
  static Future<String> _authFailMsg() async {
    final rt = await Api.instance.getRefreshToken();
    return rt.isEmpty ? '未登录：该操作需登录，可在「我的」页登录' : '无法连接服务器（登录校验超时），请检查网络后重试';
  }

  /// 网络异常 → 中文可读文案（SocketException/超时等原始堆栈用户看不懂）。
  /// 提取 hostname 提示域名问题；区分：域名解析失败 / 连接被拒 / 网络不可达 / 超时。
  static String _friendlyNetError(Object e, String path) {
    final s = e.toString();
    // 域名解析失败：Failed host lookup / No address associated with hostname
    final hostMatch = RegExp(r"host lookup: '([^']+)'|No address associated with hostname, errno = \d+").firstMatch(s);
    if (s.contains('host lookup') || s.contains('No address associated with hostname')) {
      final host = hostMatch?.group(1) ?? '';
      return host.isEmpty ? '无法连接服务器（域名解析失败），请检查网络或服务器地址' : '无法连接服务器（域名解析失败：$host），请检查网络或服务器地址';
    }
    if (s.contains('Connection refused') || s.contains('connection refused')) {
      return '无法连接服务器（服务器拒绝连接），请检查服务器地址';
    }
    if (s.contains('TimeoutException') || s.contains('timed out') || s.contains('Timeout')) {
      return '连接服务器超时，请检查网络后重试';
    }
    if (s.contains('SocketException') || s.contains('ClientException') || s.contains('HttpException')) {
      return '无法连接服务器，请检查网络或服务器地址';
    }
    return s.split('\n').first;
  }

  /// 当前账号角色（登录时缓存；老板=admin / 店员=staff）
  Future<void> setRole(String role) async {
    (await SharedPreferences.getInstance()).setString(_roleKey, role);
  }

  Future<String> getRole() async =>
      (await SharedPreferences.getInstance()).getString(_roleKey) ?? '';

  /// 当前账号登录名（登录/改用户名时缓存；我的页面显示）
  Future<void> setUsername(String u) async {
    (await SharedPreferences.getInstance()).setString(_usernameKey, u);
  }

  Future<String> getUsername() async =>
      (await SharedPreferences.getInstance()).getString(_usernameKey) ?? '';

  /// 登录账号（邮箱，不可改；离线时账号设置页也显示缓存值）
  Future<void> setAccount(String u) async {
    (await SharedPreferences.getInstance()).setString(_accountKey, u);
  }

  Future<String> getAccount() async =>
      (await SharedPreferences.getInstance()).getString(_accountKey) ?? '';

  /// 当前账号 id（/auth/me 的 user.id；主题按用户隔离、WS 按用户过滤用）
  Future<void> setUid(String id) async {
    (await SharedPreferences.getInstance()).setString(_uidKey, id);
  }

  Future<String> getUid() async =>
      (await SharedPreferences.getInstance()).getString(_uidKey) ?? '';

  /// 是否已设置头像（/auth/me 刷新）
  Future<void> setAvatar(bool has) async {
    (await SharedPreferences.getInstance()).setBool(_avatarKey, has);
  }

  Future<bool> hasAvatar() async =>
      (await SharedPreferences.getInstance()).getBool(_avatarKey) ?? false;

  /// 头像图片 URL（需 Authorization 头读取）
  Future<String> avatarUrl() async => '${await _base()}/api/v1/auth/avatar';

  /// 拉取当前头像图片字节；未设置（404）返回 null；网络异常抛错（供本地缓存用）
  Future<List<int>?> getAvatarBytes() async {
    final base = await _base();
    if (base.isEmpty) throw Exception('未配置服务器地址');
    final url = '$base/api/v1/auth/avatar';
    final headers = <String, String>{};
    final t = await _token();
    if (t != null && t.isNotEmpty) headers['Authorization'] = 'Bearer $t';
    headers['x-client'] = kIsWeb ? 'taozhu-web' : 'taozhu-app'; // 操作端标识（审计/设备）
    headers['x-device-id'] = await deviceId(); // 设备唯一 id（设备管理按台上报）
    var res = await http.get(Uri.parse(url), headers: headers);
    if (res.statusCode == 404) return null;
    if (res.statusCode == 401) {
      // 双 token 静默刷新后重放一次；刷新网络失败(null)不清登录，明确无效(false)才清
      final refreshed = await _tryRefreshToken();
      if (refreshed == true) {
        final nt = await _token();
        if (nt != null && nt.isNotEmpty) headers['Authorization'] = 'Bearer $nt';
        res = await http.get(Uri.parse(url), headers: headers);
        if (res.statusCode == 404) return null;
      } else if (refreshed == false) {
        await _handleAuthExpired();
        throw Exception('登录已过期，请重新登录');
      } else {
        throw Exception(await _authFailMsg());
      }
    }
    if (res.statusCode >= 200 && res.statusCode < 300) return res.bodyBytes;
    throw Exception('获取头像失败(${res.statusCode})');
  }

  Future<void> setBase(String u) async {
    (await SharedPreferences.getInstance()).setString(_baseKey, _norm(u));
  }

  Future<String> getBase() => _base();

  /// 通用请求：成功返回 data map；失败抛 Exception（message 为后端 error 或通用文案）
  /// GET 去重 + 3 秒短缓存：进行中的同 path 请求共享同一个 Future；完成后 3 秒内再次请求
  /// 直接复用结果——消除 Web 端多页面/同步完成回调导致的"先后重复请求"（同一接口几秒内
  /// 只发一次）。写操作（POST/PUT/PATCH/DELETE）不缓存。
  static final Map<String, _GetEntry> _getCache = {};

  /// 让相关 GET 短缓存失效（写操作后立即刷新列表用）。
  /// 典型：回收站恢复/彻底删除后不失效 → 20 秒内重新拉到旧列表，条目"还在"、
  /// 再点删除服务器已无该记录 → 报"回收站记录不存在"。
  /// 按 path 前缀匹配（含 query 变体）；空串=清空全部。
  void invalidateGetCache(String pathPrefix) {
    if (pathPrefix.isEmpty) {
      _getCache.clear();
      return;
    }
    _getCache.removeWhere((k, _) => k == pathPrefix || k.startsWith(pathPrefix));
  }

  Future<Map<String, dynamic>> request(
    String path, {
    String method = 'GET',
    Map<String, dynamic>? body,
  }) {
    if (method == 'GET' && body == null) {
      final now = DateTime.now();
      final ex = _getCache[path];
      if (ex != null) {
        if (!ex.done) return ex.fut; // 进行中：共享同一个 Future
        if (now.difference(ex.doneAt!) < const Duration(seconds: 20)) {
          if (ex.error != null) throw ex.error!;
          return Future.value(ex.result);
        }
        _getCache.remove(path); // 缓存过期，重新请求
      }
      final created = _requestInner(path, method: method, body: body);
      final entry = _GetEntry(created);
      _getCache[path] = entry;
      created.then((r) {
        entry.result = r;
        entry.done = true;
        entry.doneAt = DateTime.now();
      }, onError: (Object e) {
        entry.error = e;
        entry.done = true;
        entry.doneAt = DateTime.now();
      });
      return created;
    }
    return _requestInner(path, method: method, body: body).then((r) {
      // 写操作成功后让所有 GET 短缓存失效：否则删除/恢复/新增后 20 秒内重新拉到旧列表
      //（回收站"删了还在、再点报已不存在"、Web 端删商品/客户"删了还在"的根因）。
      // 缓存只用于几秒内同页去重，清空代价极小。
      _getCache.clear();
      return r;
    });
  }

  Future<Map<String, dynamic>> _requestInner(
    String path, {
    required String method,
    Map<String, dynamic>? body,
  }) async {
    final base = await _base();
    if (base.isEmpty) {
      throw Exception('未配置服务器地址：请在登录页填写您的服务器地址（如 https://您的域名）');
    }
    final url = '$base/api/v1$path';
    final headers = {'Content-Type': 'application/json'};
    final t = await _token();
    if (t != null && t.isNotEmpty) headers['Authorization'] = 'Bearer $t';
    headers['x-app-version'] = APP_VERSION;
    headers['x-client'] = kIsWeb ? 'taozhu-web' : 'taozhu-app'; // 操作端标识（审计/设备）
    headers['x-device-id'] = await deviceId(); // 设备唯一 id（设备管理按台上报）

    // 发起一次请求（按方法分发）；20s 超时防止网络不可达时页面无限转圈。
    // 用全局共享 Client（连接池 keep-alive，对齐参考实现 dio 的连接复用）：
    // 同一服务器连接复用 → 后续请求不再重新 DNS 解析 + TLS 握手（此前 http 顶层函数
    // 每次新建连接=每次都重新解析，弱网下"动不动域名解析失败"根因之一）
    Future<http.Response> doReq() async {
      switch (method) {
        case 'POST':
          return _sharedHttpClient.post(Uri.parse(url), headers: headers, body: jsonEncode(body ?? {}))
              .timeout(const Duration(seconds: 20));
        case 'PUT':
          return _sharedHttpClient.put(Uri.parse(url), headers: headers, body: jsonEncode(body ?? {}))
              .timeout(const Duration(seconds: 20));
        case 'PATCH':
          return _sharedHttpClient.patch(Uri.parse(url), headers: headers, body: jsonEncode(body ?? {}))
              .timeout(const Duration(seconds: 20));
        case 'DELETE':
          return (body == null
                  ? _sharedHttpClient.delete(Uri.parse(url), headers: headers)
                  : _sharedHttpClient.delete(Uri.parse(url), headers: headers, body: jsonEncode(body)))
              .timeout(const Duration(seconds: 20));
        default:
          return _sharedHttpClient.get(Uri.parse(url), headers: headers)
              .timeout(const Duration(seconds: 20));
      }
    }

    // 网络异常自动重试（最多 3 次，递增退避 500ms/1s）：
    // TLS 握手瞬时中断/DNS 瞬时解析失败（弱网/切网，浏览器也靠重试恢复）等偶发失败重试恢复。
    // 重试不设过多：单请求最坏 = 连接 10s + 总 20s 超时 × 3 次 ≈ 60s，避免慢请求卡住后续（串行同步）
    Future<http.Response> retry() async {
      var attempts = 0;
      while (true) {
        try {
          return await doReq();
        } catch (e) {
          attempts++;
          // 走系统代理时请求失败 → 上报熔断（连续失败自动降级直连，坏代理不再全挂）
          try {
            if (SystemProxy.enabled) SystemProxy.markFail();
          } catch (_) {}
          if (attempts >= 3) {
            // 最终失败记网络错误日志（日志页可查真实失败类型：解析失败/拒绝/超时——定位用）
            try {
              appLog('net', '请求最终失败（重试3次）：${_friendlyNetError(e, url)} | $url', level: 'error');
            } catch (_) {}
            rethrow;
          }
          await Future.delayed(Duration(milliseconds: attempts == 1 ? 500 : 1000));
        }
      }
    }

    http.Response res;
    try {
      res = await retry();
    } catch (e) {
      // 网络/DNS/连接异常：记离线标志（供下载源探测等兜底判断），记日志，页面只给友好提示
      // 原始异常（SocketException/ClientException 堆栈）用户看不懂 → 转中文可读文案
      _offlineMarked = true;
      appLog('net', '$method $path → ${_friendlyNetError(e, path)}', level: 'error');
      throw Exception(_friendlyNetError(e, path));
    }
    if (_offlineMarked) _offlineMarked = false;

    if (res.statusCode == 401) {
      // 双 token 静默刷新：access 过期 → 用 refresh_token 换新后重放原请求一次（单例防并发：
      // 多请求同时 401 只刷一次）。无 refresh_token（旧版 7 天单 token 会话）→ 登录过期。
      // 区分刷新失败原因：网络失败（null）→ 保留登录态按网络错误处理（域名抖动不清登录，
      // 本地可用不丢——用户"这不就失去了本地可用的意义吗"）；refresh 明确无效（false）才清登录。
      final refreshed = await _tryRefreshToken();
      if (refreshed == true) {
        final nt = await _token();
        if (nt != null && nt.isNotEmpty) headers['Authorization'] = 'Bearer $nt';
        res = await retry();
      } else if (refreshed == false) {
        await _handleAuthExpired();
        throw Exception('登录已过期，请重新登录');
      } else {
        // refresh 网络失败：不清登录，按网络错误提示（保留 token，网络恢复后自动重试）
        throw Exception('无法连接服务器（登录校验超时），请检查网络后重试');
      }
    }
    if (res.statusCode == 426) {
      // 服务端强制更新门禁：当前版本已低于最低支持版本 → 触发全局更新窗
      String latest = '';
      try {
        final d = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
        latest = '${d['latest'] ?? ''}';
      } catch (_) {}
      onForceUpdate?.call(latest);
      throw Exception(latest.isEmpty ? '当前版本已停用，请更新到最新版本' : '当前版本已停用，必须更新到 v$latest');
    }
    if (res.statusCode >= 200 && res.statusCode < 300) {
      if (res.bodyBytes.isEmpty) return {};
      return jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
    }
    String msg = '请求失败(${res.statusCode})';
    try {
      final d = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
      if (d['error'] is String) msg = d['error'] as String;
    } catch (_) {}
    appLog('http', '$method $path → ${res.statusCode}: $msg', level: 'error');
    throw Exception(msg);
  }

  // 便捷方法
  Future<Map<String, dynamic>> get(String path) => request(path);

  /// 原始字节请求（全库备份导出等）：成功返回 bodyBytes，失败抛 Exception
  Future<List<int>> getRaw(String path) async {
    final base = await _base();
    if (base.isEmpty) throw Exception('未配置服务器地址');
    final url = '$base/api/v1$path';
    final headers = {'Content-Type': 'application/json'};
    final t = await _token();
    if (t != null && t.isNotEmpty) headers['Authorization'] = 'Bearer $t';
    headers['x-app-version'] = APP_VERSION;
    headers['x-client'] = kIsWeb ? 'taozhu-web' : 'taozhu-app'; // 操作端标识（审计/设备）
    headers['x-device-id'] = await deviceId(); // 设备唯一 id（设备管理按台上报）
    final res0 = await http.get(Uri.parse(url), headers: headers);
    var res = res0;
    if (res.statusCode == 401) {
      // 双 token 静默刷新后重放一次（备份导出等原始字节请求）；刷新网络失败不清登录
      final refreshed = await _tryRefreshToken();
      if (refreshed == true) {
        final nt = await _token();
        if (nt != null && nt.isNotEmpty) headers['Authorization'] = 'Bearer $nt';
        res = await http.get(Uri.parse(url), headers: headers);
      } else if (refreshed == false) {
        await _handleAuthExpired();
        throw Exception('登录已过期，请重新登录');
      } else {
        throw Exception(await _authFailMsg());
      }
    }
    if (res.statusCode >= 200 && res.statusCode < 300) return res.bodyBytes;
    String msg = '请求失败(${res.statusCode})';
    try {
      final d = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
      if (d['error'] is String) msg = d['error'] as String;
    } catch (_) {}
    appLog('http', 'GET $path → ${res.statusCode}: $msg', level: 'error');
    throw Exception(msg);
  }
  Future<Map<String, dynamic>> post(String path, [Map<String, dynamic>? body]) =>
      request(path, method: 'POST', body: body);
  Future<Map<String, dynamic>> put(String path, [Map<String, dynamic>? body]) =>
      request(path, method: 'PUT', body: body);
  Future<Map<String, dynamic>> patch(String path, [Map<String, dynamic>? body]) =>
      request(path, method: 'PATCH', body: body);
  Future<Map<String, dynamic>> delete(String path) => request(path, method: 'DELETE');
  Future<Map<String, dynamic>> deleteBody(String path, Map<String, dynamic> body) =>
      request(path, method: 'DELETE', body: body);

  /// 读本地缓存（TTL 内返回缓存，未命中/过期返回 null）——下拉等常用数据秒开
  Future<Map<String, dynamic>?> getCached(String path, {Duration ttl = const Duration(minutes: 10)}) async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString('$_cachePrefix$path');
    if (raw == null) return null;
    try {
      final d = jsonDecode(raw) as Map<String, dynamic>;
      final savedAt = DateTime.tryParse('${d['_t'] ?? ''}');
      if (savedAt != null && DateTime.now().difference(savedAt) < ttl) {
        return d['data'] as Map<String, dynamic>;
      }
    } catch (_) {}
    return null;
  }

  /// 读本地缓存（忽略 TTL，任意旧数据都返回）——离线兜底用
  Future<Map<String, dynamic>?> getCachedRaw(String path) async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString('$_cachePrefix$path');
    if (raw == null) return null;
    try {
      final d = jsonDecode(raw) as Map<String, dynamic>;
      return d['data'] as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  /// 网络优先 + 离线兜底：成功则写本地快照（永不过期）；网络失败读任意旧缓存并标记 offline；
  /// 既无网络又无缓存时抛出原始异常
  Future<({Map<String, dynamic> data, bool offline})> getWithFallback(String path) async {
    try {
      final d = await get(path);
      await setCache(path, d);
      return (data: d, offline: false);
    } catch (e) {
      final cached = await getCachedRaw(path);
      if (cached != null) return (data: cached, offline: true);
      rethrow;
    }
  }

  /// 写本地缓存
  Future<void> setCache(String path, Map<String, dynamic> data) async {
    final p = await SharedPreferences.getInstance();
    await p.setString(
        '$_cachePrefix$path', jsonEncode({'_t': DateTime.now().toIso8601String(), 'data': data}));
  }

  /// multipart 图片上传（AI 拍照识别：POST /ai/parse-photo，字段 photo）
  Future<Map<String, dynamic>> uploadPhoto(
      String path, Uint8List bytes, String filename, [String mime = '']) async {
    return _uploadMultipart(path, 'photo', bytes, filename, mime);
  }

  /// multipart 音频上传（AI 语音记账：POST /ai/parse-voice，字段 audio）
  Future<Map<String, dynamic>> uploadAudio(
      String path, Uint8List bytes, String filename, String mime) async {
    final base = await _base();
    if (base.isEmpty) {
      throw Exception('未配置服务器地址：请在登录页填写您的服务器地址（如 https://您的域名）');
    }
    final url = '$base/api/v1$path';
    final req = http.MultipartRequest('POST', Uri.parse(url));
    req.files.add(http.MultipartFile.fromBytes('audio', bytes, filename: filename, contentType: MediaType.parse(mime.isEmpty ? 'audio/webm' : mime)));
    final t = await _token();
    if (t != null && t.isNotEmpty) req.headers['Authorization'] = 'Bearer $t';
    http.Response res;
    try {
      final streamed = await req.send();
      res = await http.Response.fromStream(streamed);
    } catch (e) {
      // multipart 发送失败：原始 SocketException/ClientException 用户看不懂 → 中文可读
      throw Exception(_friendlyNetError(e, path));
    }
    if (res.statusCode == 401) {
      // 双 token 静默刷新后重发一次（上传请求 multipart 可重新 send）；刷新网络失败不清登录
      final refreshed = await _tryRefreshToken();
      if (refreshed == true) {
        final nt = await _token();
        if (nt != null && nt.isNotEmpty) req.headers['Authorization'] = 'Bearer $nt';
        try {
          final streamed = await req.send();
          res = await http.Response.fromStream(streamed);
        } catch (e) {
          throw Exception(_friendlyNetError(e, path));
        }
      } else if (refreshed == false) {
        await _handleAuthExpired();
        throw Exception('登录已过期，请重新登录');
      } else {
        throw Exception(await _authFailMsg());
      }
    }
    if (res.statusCode >= 200 && res.statusCode < 300) {
      if (res.bodyBytes.isEmpty) return {};
      return jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
    }
    String msg = '请求失败(${res.statusCode})';
    try {
      final d = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
      if (d['error'] is String) msg = d['error'] as String;
    } catch (_) {}
    appLog('http', 'POST $path → ${res.statusCode}: $msg', level: 'error');
    throw Exception(msg);
  }

  /// 通用 multipart 单文件上传（photo/audio 等）
  Future<Map<String, dynamic>> _uploadMultipart(
      String path, String field, Uint8List bytes, String filename, [String mime = '']) async {
    final base = await _base();
    if (base.isEmpty) {
      throw Exception('未配置服务器地址：请在登录页填写您的服务器地址（如 https://您的域名）');
    }
    final url = '$base/api/v1$path';
    final req = http.MultipartRequest('POST', Uri.parse(url));
    // 显式传真实 MIME（默认 http 包按 filename 扩展名推断，PNG 标成 JPEG 会让后端/模型解析失败）
    final mediaType = mime.isEmpty
        ? (filename.toLowerCase().endsWith('.png')
            ? MediaType('image', 'png')
            : (filename.toLowerCase().endsWith('.webp') ? MediaType('image', 'webp') : MediaType('image', 'jpeg')))
        : MediaType.parse(mime);
    req.files.add(http.MultipartFile.fromBytes(
      field,
      bytes,
      filename: filename,
      contentType: mediaType,
    ));
    final t = await _token();
    if (t != null && t.isNotEmpty) req.headers['Authorization'] = 'Bearer $t';
    http.Response res;
    try {
      final streamed = await req.send();
      res = await http.Response.fromStream(streamed);
    } catch (e) {
      // multipart 发送失败：原始 SocketException/ClientException 用户看不懂 → 中文可读
      throw Exception(_friendlyNetError(e, path));
    }
    if (res.statusCode == 401) {
      // 双 token 静默刷新后重发一次（上传请求 multipart 可重新 send）；刷新网络失败不清登录
      final refreshed = await _tryRefreshToken();
      if (refreshed == true) {
        final nt = await _token();
        if (nt != null && nt.isNotEmpty) req.headers['Authorization'] = 'Bearer $nt';
        try {
          final streamed = await req.send();
          res = await http.Response.fromStream(streamed);
        } catch (e) {
          throw Exception(_friendlyNetError(e, path));
        }
      } else if (refreshed == false) {
        await _handleAuthExpired();
        throw Exception('登录已过期，请重新登录');
      } else {
        throw Exception(await _authFailMsg());
      }
    }
    if (res.statusCode == 426) {
      // 服务端强制更新门禁：当前版本已低于最低支持版本 → 触发全局更新窗
      String latest = '';
      try {
        final d = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
        latest = '${d['latest'] ?? ''}';
      } catch (_) {}
      onForceUpdate?.call(latest);
      throw Exception(latest.isEmpty ? '当前版本已停用，请更新到最新版本' : '当前版本已停用，必须更新到 v$latest');
    }
    if (res.statusCode >= 200 && res.statusCode < 300) {
      if (res.bodyBytes.isEmpty) return {};
      return jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
    }
    String msg = '请求失败(${res.statusCode})';
    try {
      final d = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
      if (d['error'] is String) msg = d['error'] as String;
    } catch (_) {}
    appLog('http', 'POST $path → ${res.statusCode}: $msg', level: 'error');
    throw Exception(msg);
  }

  // ---------- 离线记账队列（断网记单缓存，恢复后重放） ----------

  static const _pendingKey = 'taozhu_pending';

  /// 待同步队列（本地，[{id, type, body, ts}]）
  Future<List<Map<String, dynamic>>> pendingList() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(_pendingKey);
    if (raw == null || raw.isEmpty) return [];
    try {
      return ((jsonDecode(raw) as List?) ?? []).cast<Map<String, dynamic>>();
    } catch (_) {
      return [];
    }
  }

  /// 网络失败时把单据存入待同步队列
  Future<void> pendingAdd(String type, Map<String, dynamic> body) async {
    final list = await pendingList();
    list.add({
      'id': '${DateTime.now().millisecondsSinceEpoch}${list.length}',
      'type': type, // sale | purchase | payment
      'body': body,
      'ts': DateTime.now().toIso8601String(),
    });
    final p = await SharedPreferences.getInstance();
    await p.setString(_pendingKey, jsonEncode(list));
  }

  Future<void> pendingRemove(String id) async {
    final list = await pendingList();
    list.removeWhere((x) => '${x['id']}' == id);
    final p = await SharedPreferences.getInstance();
    await p.setString(_pendingKey, jsonEncode(list));
  }

  /// 重放待同步队列；返回成功条数
  Future<int> syncPending() async {
    final list = await pendingList();
    if (list.isEmpty) return 0;
    var ok = 0;
    for (final item in list) {
      final type = '${item['type']}';
      final path = type == 'purchase' ? '/purchases' : (type == 'payment' ? '/payments' : '/sales');
      try {
        await post(path, (item['body'] as Map?)?.cast<String, dynamic>());
        await pendingRemove('${item['id']}');
        ok++;
      } catch (_) {
        // 单条失败跳过（网络或校验），保留队列
      }
    }
    return ok;
  }
}