import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart' show ChangeNotifier, kIsWeb;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'api.dart';
import 'theme.dart';
import 'avatar_cache.dart';
import 'local_db.dart';
import 'log.dart';
import 'utils/ai_local.dart';
import 'utils/money.dart';

/// 商品持久删除集合 key（SharedPreferences 独立存储）：本地库只读/写失败时删除标记跨重启保留，
/// 且 pushPending 合并该集合推送服务端（绕过只读队列）。与 items_page 共用。
const kDeletedItemsKey = 'taozhu_deleted_items';

/// 待上传附件队列 key（SharedPreferences JSON 数组 [{entity,id,fileName}]）：
/// 页面添加附件先落本地副本再入队，sync() 编排统一上传（附件上传是同步引擎一部分）。
const kPendingUploadsKey = 'taozhu_pending_uploads';
/// 在用附件列表客户端缓存（仅 pushPending 兜底解析历史 attachment 删除变更用，降 /in-use 触发频次）
const _kInUseCacheKey = 'taozhu_inuse_cache';
const _kInUseCacheTsKey = 'taozhu_inuse_cache_ts';
const _kInUseCacheTtlMs = 5 * 60 * 1000;

/// pull apply 失败记录 key（SharedPreferences JSON 数组，上限 50 条）：
/// 单条 apply 失败不阻塞整页游标——记录错误跳过，后续同实体 apply 成功自动清除（对齐 SyncErrorStore）。
const kPullErrorsKey = 'taozhu_pull_errors';

/// 同步服务（增量式）：本地库增量 upsert/delete + 变更队列批量推送。
///
/// 流程：
/// - 启动/回前台 → fullSync（首次）或 pullChanges（增量），合并到本地库
/// - 写本地优先 → 入 local_changes 队列 → debounce 250ms 触发 pushPending
/// - push 成功移除队列；失败留队列下次重试
/// - 任一同步动作完成后 bump version（页面监听后重读本地库，实现"本地优先 + 后台静默刷新"）
///
/// Web 端禁用（本地库无意义）；移动/桌面端启用。
class SyncService {
  SyncService._();
  static const _cursorKey = 'taozhu_sync_cursor';
  static const _deviceIdKey = 'taozhu_device_id';
  static const _fullDoneKey = 'taozhu_sync_full_done';
  static const _lastSyncKey = 'taozhu_sync_last_at';
  static const _selectedClientKey = 'taozhu_selected_client_id';

  /// 同步版本号：任何 full/pull/push 完成后 +1。页面监听它，版本变化后从本地库重读展示。
  static final ChangeNotifier version = ChangeNotifier();

  /// 同步状态通知器（idle=空闲 / syncing=同步中）：「我的」页进入应用时实时显示同步进度
  static final ChangeNotifier status = ChangeNotifier();
  static String _status = 'idle';
  static String get syncStatus => _status;
  static void _setStatus(String s) {
    if (_status == s) return;
    _status = s;
    status.notifyListeners();
  }

  /// 库存变更通知器：库存盘点/调整/记单后触发，库存页与「我的」页低库存红字监听后刷新（无需重启 App）
  static final ChangeNotifier stockChanged = ChangeNotifier();
  /// 触发库存变更通知（stocks_page 保存/盘点成功后调用）
  static void notifyStockChanged() => stockChanged.notifyListeners();

  /// AI 配置变更通知器：服务器广播 ai_config（其他端改了服务商/能力绑定）→ AI 设置页监听后重新拉取
  static final ChangeNotifier aiConfigChanged = ChangeNotifier();

  /// 对账单模板变更通知器：服务器广播 stmt_templates（其他端设计器保存/重置）→ 对账单/模板设置页监听后重拉
  static final ChangeNotifier stmtTemplatesChanged = ChangeNotifier();

  static String? _deviceId;
  static bool _syncing = false;
  static bool _syncRunning = false; // sync() 互斥（区别于 _syncing: pullChanges 内部专用）
  static DateTime? _syncBackoffUntil; // 服务端不可用(额度耗尽/503/超时/断网)时自动同步退避截止时间
  static Timer? _debounce;

  /// 最近一次同步是否失败（full/pull/push 任一异常置 true；sync() 开始时清除，结束后供 UI 如实显示）
  static bool _lastSyncFailed = false;
  static bool get lastSyncFailed => _lastSyncFailed;

  /// 设备 ID（首次生成随机 UUID，持久化；pull/push 用）
  static Future<String> deviceId() async {
    if (_deviceId != null) return _deviceId!;
    try {
      final p = await SharedPreferences.getInstance();
      var id = p.getString(_deviceIdKey);
      if (id == null || id.isEmpty) {
        id = _genUuid();
        await p.setString(_deviceIdKey, id);
      }
      _deviceId = id;
      return id;
    } catch (_) {
      // 本地存储异常也不能让同步流程抛（转圈永不释放的根因之一）
      final fallback = _genUuid();
      _deviceId = fallback;
      return fallback;
    }
  }

  /// 生成简易 UUID（时间戳 padLeft(16) + 16 位随机，保证正好 32 字符不越界）
  static String _genUuid() {
    final r = Random();
    final hex = DateTime.now().microsecondsSinceEpoch.toRadixString(16).padLeft(16, '0');
    final rand = List.generate(16, (_) => r.nextInt(16).toRadixString(16)).join();
    return '$hex$rand';
  }

  /// 是否已完成首次全量同步
  static Future<bool> isFullDone() async {
    final p = await SharedPreferences.getInstance();
    return p.getBool(_fullDoneKey) ?? false;
  }

  /// 重置同步进度（切换账号/清除数据时调用）：清掉"已全量同步"标记与增量游标，
  /// 下次同步强制重新全量拉取（否则新账号只会做增量 pull，游标之前的服务器数据永远拉不到）。
  /// 设备 id 保留（pull 排除本设备回声依赖它）。
  static Future<void> resetSyncState() async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.remove(_fullDoneKey);
      await p.remove(_cursorKey);
      await p.remove(_lastSyncKey);
    } catch (_) {}
    _lastSyncFailed = false;
    // 换账号/重新登录时清掉上一账号遗留的自动同步退避：否则登录后 BottomShell 的自动同步
    // 被静默跳过（无日志、也不拉数据），用户只能手动进同步面板检查/下拉
    _syncBackoffUntil = null;
    _status = 'idle';
  }

  /// 记录本次同步时间并通知监听者（本地库已被服务端数据刷新）
  static Future<void> _markSynced() async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_lastSyncKey, DateTime.now().toIso8601String());
    version.notifyListeners();
  }

  /// 拉取「在用附件」列表（服务端 /attachments/in-use），带客户端缓存：
  /// 5 分钟内复用，避免每次同步都触发服务端对 attachment_refs 全表扫（D1 读额度主要消耗源）。
  /// 删除传播主路径走变更流（attachment delete 变更），本缓存只影响收敛兜底时效，安全。
  /// 返回 fresh=false 表示本次来自缓存：调用方不得把「列表里没有」当成「服务器没有」——
  /// 刚上传成功的引用在旧缓存里必然缺席，误判会导致每次同步重传同一附件（日志反复"上传成功"）。
  static Future<({List<Map<String, dynamic>> list, bool fresh})> _fetchInUse(
      {bool force = false}) async {
    final p = await SharedPreferences.getInstance();
    if (!force) {
      final age = DateTime.now().millisecondsSinceEpoch - (p.getInt(_kInUseCacheTsKey) ?? 0);
      final raw = p.getString(_kInUseCacheKey);
      if (raw != null && raw.isNotEmpty) {
        try {
          final list =
              (jsonDecode(raw) as List?)?.cast<Map<String, dynamic>>() ?? [];
          // 非空列表缓存 5 分钟；空列表只缓存 60 秒——零附件账号不必每次同步都打服务器
          // （省 D1），又不让"他端刚上传的附件"因空缓存迟迟不下载。
          if (age < (list.isEmpty ? 60 * 1000 : _kInUseCacheTtlMs)) {
            return (list: list, fresh: false);
          }
        } catch (_) {}
      }
    }
    Map<String, dynamic> d = {};
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        d = await Api.instance.get('/attachments/in-use').timeout(const Duration(seconds: 25));
        break;
      } catch (e) {
        if (attempt < 2) {
          await Future.delayed(Duration(seconds: 1 << attempt));
        } else {
          rethrow;
        }
      }
    }
    final list = ((d['attachments'] as List?) ?? []).cast<Map<String, dynamic>>();
    try {
      await p.setString(_kInUseCacheKey, jsonEncode(list));
      await p.setInt(_kInUseCacheTsKey, DateTime.now().millisecondsSinceEpoch);
    } catch (_) {}
    return (list: list, fresh: true);
  }

  /// 上传成功后作废客户端 in-use 缓存（下一次必须向服务器取新鲜列表；
  /// pushPending 的历史附件删除兜底按它解析 entity/id，缓存旧了会漏解析）。
  static Future<void> _invalidateInUseCache() async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.remove(_kInUseCacheKey);
      await p.remove(_kInUseCacheTsKey);
    } catch (_) {}
  }

  /// 补齐本地缺失的附件副本（beecount 模式：本地 attachment_refs 是权威，同步只补文件）：
  /// - 本地引用表由变更流（attachment upsert/delete）+ 全量同步（/sync/full attachments）
  ///   + 本机增删维护，不再每轮用 /attachments/in-use 全量覆盖本地表 → 不需要删除墓碑；
  /// - 每条引用带服务器真实 key（旧格式含实体段），本地 attachments/{file} 不存在就按 key 下载
  ///   （同图一份：同 file 多引用只下一次）；
  /// - 并发 4 + 指数退避重试 3 次；单张失败静默跳过（下次同步再补），不阻塞同步主流程。
  static Future<void> downloadInUseAttachments() async {
    if (kIsWeb) return;
    try {
      final refs = await LocalDb.getAll('attachment_refs');
      if (refs.isEmpty) return;
      final root = await getApplicationDocumentsDirectory();
      final byFile = <String, String>{};
      for (final r in refs) {
        final file = '${r['file'] ?? ''}'.split('/').last;
        if (file.isEmpty) continue;
        final key = '${r['key'] ?? ''}'.isNotEmpty ? '${r['key']}' : 'taozhu/images/attachments/$file';
        byFile.putIfAbsent(file, () => key);
      }
      if (byFile.isEmpty) return;
      final missing = <MapEntry<String, String>>[];
      for (final e in byFile.entries) {
        if (!File('${root.path}/attachments/${e.key}').existsSync()) missing.add(e);
      }
      if (missing.isEmpty) return;
      var downloaded = 0;
      Future<bool> one(MapEntry<String, String> e) async {
        final file = e.key;
        final key = e.value;
        final target = File('${root.path}/attachments/$file');
        Object? lastError;
        for (var attempt = 0; attempt < 3; attempt++) {
          try {
            final bytes = await Api.instance.getRaw('/attachments/$key').timeout(const Duration(seconds: 12));
            if (bytes.isNotEmpty) {
              if (!target.parent.existsSync()) target.parent.createSync(recursive: true);
              await target.writeAsBytes(bytes);
              return true;
            }
          } catch (err) {
            lastError = err;
            if (attempt < 2) await Future.delayed(Duration(seconds: 1 << attempt));
          }
        }
        // 单张失败跳过：下次同步再补（本地引用保留，可能只是网络抖动；
        // 云端文件确实缺失的坏引用由服务端悬空引用自愈清理）
        appLog('sync', '附件下载失败 $file: $lastError', level: 'error');
        return false;
      }
      var idx = 0;
      while (idx < missing.length) {
        final batch = missing.skip(idx).take(4).toList();
        final results = await Future.wait(batch.map(one));
        downloaded += results.where((r) => r).length;
        idx += 4;
      }
      if (downloaded > 0) {
        appLog('sync', '已补齐附件本地副本 $downloaded 张', level: 'info');
        // 下载完成通知页面重读本地附件（账本图标/缩略图即时显示，不必手动刷新/多次同步）
        version.notifyListeners();
      }
    } catch (_) {}
  }

  /// 附件上传入队：页面添加附件后先落本地副本，再登记待上传（联网后由 sync() 编排统一上传）。
  /// 上传是同步引擎一部分，页面不直连云端；失败条目保留队列，下次同步自动重试。
  /// 即时上传防重入：一批上传进行中时不再重复触发（避免连续添加附件并发轰炸）
  static bool _attUploadLock = false;

  static Future<void> enqueueAttachmentUpload({
    required String entity,
    required String id,
    required String fileName,
  }) async {
    if (kIsWeb) return; // Web 无本地副本，页面直传云端
    // ① 本地引用表先登记：图标/计数无需等上传+同步（本地优先：离线添加也立即可见）。
    // 必须先于待传队列写入——上传前过滤按本地引用行判定待传条目是否失效，
    // 队列条目存在时引用行必须已存在，否则并发同步会把它误判成"已删"清掉。
    // 行 id 用 entity/id/fileName（与 /sync/full attachments 的 id 拼法一致，幂等覆盖）；
    // key 按新格式内容 key 命名（同图一份；旧库/存量格式由全量同步以服务器真实 key 刷新覆盖）
    try {
      await LocalDb.upsertOne('attachment_refs', {
        'id': '${entity.trim()}/${id.trim()}/${fileName.trim()}',
        'entity': entity.trim(),
        'entity_id': id.trim(),
        'file': fileName.trim(),
        'key': 'taozhu/images/attachments/$fileName',
      });
    } catch (_) {}
    // ② 待上传队列登记
    try {
      final p = await SharedPreferences.getInstance();
      final list = p.getStringList(kPendingUploadsKey) ?? [];
      final entry = jsonEncode({'entity': entity, 'id': id, 'fileName': fileName});
      if (!list.contains(entry)) {
        list.add(entry);
        await p.setStringList(kPendingUploadsKey, list);
      }
    } catch (_) {}
    version.notifyListeners(); // 账本附件图标计数/列表即时联动（无需等下一次同步）
    // 即时上传：添加附件后立即触发一轮上传（不再等手动同步才传）——
    // 上传实时反馈；失败保留队列，由同步/下次重试兜底（离线可挂图不变）
    if (!_attUploadLock) {
      _attUploadLock = true;
      unawaited(uploadPendingAttachments().whenComplete(() => _attUploadLock = false));
    }
  }

  /// 待推送的附件删除变更三元组（entity/entity_id/basename）：fullSync 覆盖本地引用表时
  /// 跳过它们（本端 echo 被 pull 过滤，收不到自己的删除变更，不跳会复活本地已删引用）。
  static Future<Set<String>> _pendingAttachmentDeleteTriples() async {
    final out = <String>{};
    if (kIsWeb) return out;
    try {
      for (final ch in await LocalDb.getPendingChanges()) {
        if ('${ch['entity_type'] ?? ''}' != 'attachment') continue;
        if ('${ch['action'] ?? ''}'.toLowerCase() != 'delete') continue;
        final p = ch['payload'];
        if (p is! Map) continue;
        final e = '${p['entity'] ?? ''}';
        final i = '${p['id'] ?? p['entity_id'] ?? ''}';
        final key = '${p['file_key'] ?? p['key'] ?? ''}';
        final f = '${p['file'] ?? key.split('/').last}'.split('/').last;
        if (e.isNotEmpty && i.isNotEmpty && f.isNotEmpty) out.add('$e/$i/$f');
      }
    } catch (_) {}
    return out;
  }

  /// 仍在推送队列里的附件删除变更对应的实体集合（"entity/id"）：
  /// 本地已删但云端引用还没删的窗口期，页面合成云端计数时跳过这些实体（防图标复活）。
  /// 替代已废弃的 deleted_attachments 墓碑表（beecount 模式：待推送队列即本地意图）。
  static Future<Set<String>> pendingAttachmentDeleteEntities() async {
    final out = <String>{};
    for (final t in await _pendingAttachmentDeleteTriples()) {
      final parts = t.split('/');
      if (parts.length >= 3) out.add('${parts[0]}/${parts[1]}');
    }
    return out;
  }

  /// 删除附件时调用：从待上传队列移除对应条目（否则已删引用会在下次上传时"复活"——
  /// 服务器同内容幂等同 key，删除后队列残留条目再传一遍 = 引用又写回服务器）
  static Future<void> removePendingUpload({
    required String entity,
    required String id,
    required String fileName,
  }) async {
    try {
      final p = await SharedPreferences.getInstance();
      final list = p.getStringList(kPendingUploadsKey) ?? [];
      final entry = jsonEncode({'entity': entity, 'id': id, 'fileName': fileName});
      if (!list.contains(entry)) return;
      final next = list.where((e) => e != entry).toList();
      await p.setStringList(kPendingUploadsKey, next);
    } catch (_) {}
  }

  /// 未保存单据取消（记单页 dispose）：清理本单全部附件引用/本地副本/待传队列，
  /// 并对**已上传到云端**的引用入队 delete 变更（离线可重试）——否则服务器残留指向
  /// "从未保存的单据 id"的孤儿引用：in-use 永远算在用、各端反复下载、孤儿扫描也不清理。
  /// 未保存单据取消时按本地引用清理本单附件（从未入队的识别图同样清理）。
  static Future<void> discardUnsavedOrderAttachments(String entity, String id) async {
    if (kIsWeb) return;
    try {
      // 安全阀：单据本身还在本地库（已保存/待推送）→ 这不是"未保存取消"，绝不能清附件。
      // （此前调用方只看 _submitted 标记，而原生保存路径从未置位 → 保存后退出页面把
      //   已保存单据的附件删光，0.17.520~522 微信分享图片记账附件丢失的根因）
      final orderStore = _storeOf(entity);
      if (orderStore.isNotEmpty && await LocalDb.getOne(orderStore, id) != null) return;
      final refs = await LocalDb.getAll('attachment_refs');
      final mine = refs.where((r) =>
          '${r['entity'] ?? ''}' == entity && '${r['entity_id'] ?? ''}' == id).toList();
      if (mine.isEmpty) return;
      final removedFiles = <String>{};
      for (final r in mine) {
        final file = '${r['file'] ?? ''}'.split('/').last;
        if (file.isEmpty) continue;
        removedFiles.add(file);
        final key = '${r['key'] ?? ''}'.isNotEmpty
            ? '${r['key']}'
            : 'taozhu/images/attachments/$file';
        await LocalDb.deleteOne('attachment_refs', '$entity/$id/$file');
        await removePendingUpload(entity: entity, id: id, fileName: file);
        // 云端已上传的引用 → 入队删除（attachment delete 变更，离线可重试）；
        // 入队失败（本地只读等）→ 直连兜底删除
        try {
          await enqueueChange(
            entityType: 'attachment',
            entitySyncId: key,
            action: 'delete',
            payload: {'file_key': key, 'entity': entity, 'id': id},
          );
        } catch (_) {
          try {
            await Api.instance.delete('/attachments?key=$key&entity=$entity&id=$id');
          } catch (_) {}
        }
      }
      // 本地副本：无其他引用（同图可能被其他单据共享）才删
      final remain = await LocalDb.getAll('attachment_refs');
      final root = await getApplicationDocumentsDirectory();
      for (final f in removedFiles) {
        if (remain.any((r) => '${r['file'] ?? ''}'.split('/').last == f)) continue;
        final ff = File('${root.path}/attachments/$f');
        if (ff.existsSync()) await ff.delete();
      }
      appLog('sync',
          '未保存单据附件清理：$entity/$id 移除 ${mine.length} 条引用（已上传的入队删除云端）', level: 'info');
    } catch (_) {}
  }

  // ---------- 回收站：本地快照 / 离线恢复 / 联网对账 ----------

  static const _voidedStore = 'voided_orders';

  /// 删除单据前在本地归档快照（离线可恢复）。返回本地回收站 id——删除变更 payload 带上
  /// trash_id，服务端归档用同一 id，联网后就能按 id 精确对账（恢复/彻底删除）。
  /// **必须在删除本地行/附件引用之前调用**（快照要含明细与附件引用）。
  static Future<String> archiveLocalVoid(String entityType, String id, {String reason = ''}) async {
    if (kIsWeb) return '';
    try {
      final orderStore = _storeOf(entityType);
      if (orderStore.isEmpty) return '';
      final order = await LocalDb.getOne(orderStore, id);
      if (order == null) return '';
      final items = ((order['items'] as List?) ?? const []).cast<Map<String, dynamic>>();
      final lineEntity = entityType == 'sale' ? 'sale_item'
          : entityType == 'purchase' ? 'purchase_item' : '';
      final lineIds = {for (final it in items) '${it['id'] ?? ''}'}.where((x) => x.isNotEmpty).toSet();
      final refs = <Map<String, dynamic>>[];
      for (final r in await LocalDb.getAll('attachment_refs')) {
        final e = '${r['entity'] ?? ''}';
        final eid = '${r['entity_id'] ?? ''}';
        final mine = (e == entityType && eid == id) ||
            (lineEntity.isNotEmpty && e == lineEntity && lineIds.contains(eid));
        if (!mine) continue;
        refs.add({'entity': e, 'entity_id': eid, 'file': '${r['file'] ?? ''}', 'key': '${r['key'] ?? ''}'});
      }
      final trashId = 'tv${DateTime.now().microsecondsSinceEpoch}';
      await LocalDb.upsertOne(_voidedStore, {
        'id': trashId,
        'entity_type': entityType,
        'payload': order,
        'attachments': refs,
        'reason': reason,
        'client_id': '${order['client_id'] ?? ''}',
        'total': (order['total'] as num?)?.toDouble() ?? (order['amount'] as num?)?.toDouble() ?? 0,
        'voided_at': DateTime.now().toIso8601String(),
        'voided_by': await Api.instance.getUsername(),
        'state': 'archived',
      });
      return trashId;
    } catch (_) {
      return '';
    }
  }

  /// 离线恢复：按本地快照重建单据/明细/附件引用，标记 restored_pending。
  /// 联网后 reconcileTrash() 调服务端 restore（进货批次账等由服务端重放，成本口径正确）。
  static Future<void> restoreLocalVoid(String trashId) async {
    if (kIsWeb) return;
    try {
      final snap = await LocalDb.getOne(_voidedStore, trashId);
      if (snap == null) return;
      if ('${snap['state'] ?? ''}' == 'restored_pending') return;
      final entityType = '${snap['entity_type'] ?? ''}';
      final payload = ((snap['payload'] as Map?) ?? const {}).cast<String, dynamic>();
      final id = '${payload['id'] ?? ''}';
      final orderStore = _storeOf(entityType);
      if (id.isEmpty || orderStore.isEmpty) return;
      await LocalDb.upsertOne(orderStore, payload);
      final lineStore = entityType == 'sale' ? 'sale_items'
          : entityType == 'purchase' ? 'purchase_items' : '';
      final orderKey = entityType == 'sale' ? 'sale_id'
          : entityType == 'purchase' ? 'purchase_id' : '';
      if (lineStore.isNotEmpty) {
        for (final it in ((payload['items'] as List?) ?? const []).cast<Map<String, dynamic>>()) {
          final rid = '${it['id'] ?? ''}';
          if (rid.isEmpty) continue;
          final row = Map<String, dynamic>.from(it);
          row[orderKey] = id;
          if ('${row['client_id'] ?? ''}'.isEmpty) row['client_id'] = '${payload['client_id'] ?? ''}';
          await LocalDb.upsertOne(lineStore, row);
        }
      }
      for (final a in ((snap['attachments'] as List?) ?? const []).cast<Map<String, dynamic>>()) {
        final e = '${a['entity'] ?? ''}';
        final eid = '${a['entity_id'] ?? ''}';
        final file = '${a['file'] ?? ''}'.split('/').last;
        if (e.isEmpty || eid.isEmpty || file.isEmpty) continue;
        await LocalDb.upsertOne('attachment_refs', {
          'id': '$e/$eid/$file',
          'entity': e,
          'entity_id': eid,
          'file': file,
          'key': '${a['key'] ?? 'taozhu/images/attachments/$file'}',
        });
      }
      await LocalDb.upsertOne(_voidedStore, {...snap, 'state': 'restored_pending'});
      version.notifyListeners();
      appLog('sync', '回收站本地恢复：$entityType/$id（待联网确认）', level: 'info');
    } catch (_) {}
  }

  /// 本地彻底删除：标记 purged_pending（联网后删服务端归档；未推送的删除改为不归档硬删）。
  static Future<void> purgeLocalVoid(String trashId) async {
    if (kIsWeb) return;
    try {
      final snap = await LocalDb.getOne(_voidedStore, trashId);
      if (snap == null) return;
      await LocalDb.upsertOne(_voidedStore, {...snap, 'state': 'purged_pending'});
    } catch (_) {}
  }

  static Future<void> removeLocalVoid(String trashId) async {
    if (kIsWeb) return;
    try {
      await LocalDb.deleteOne(_voidedStore, trashId);
    } catch (_) {}
  }

  /// 联网对账：把本地"已恢复/已彻底删除"的回收站快照落到服务端。
  /// - restored_pending：按 单据 id 查服务端归档 → 有则 POST restore（409=服务端已存在→删归档行）；
  ///   无归档 = 删除变更尚未推送 → 取消待推送删除即可（服务端从未删过这张单）。
  /// - purged_pending：有归档 → DELETE /trash/:id（附件清理有 entityExists 防误删）；
  ///   无归档 → 把待推送删除改成 no_archive（服务端不再归档、直接硬删）。
  static Future<void> reconcileTrash() async {
    if (kIsWeb) return;
    try {
      final all = await LocalDb.getAll(_voidedStore);
      final pending = all.where((x) {
        final s = '${x['state'] ?? ''}';
        return s == 'restored_pending' || s == 'purged_pending';
      }).toList();
      if (pending.isEmpty) return;
      final changes = await LocalDb.getPendingChanges();
      for (final snap in pending) {
        final trashId = '${snap['id'] ?? ''}';
        final state = '${snap['state'] ?? ''}';
        final entityType = '${snap['entity_type'] ?? ''}';
        final payload = ((snap['payload'] as Map?) ?? const {}).cast<String, dynamic>();
        final orderId = '${payload['id'] ?? ''}';
        if (trashId.isEmpty || orderId.isEmpty) continue;
        String? serverId;
        try {
          final d = await Api.instance.get(
              '/trash/find?entity_type=$entityType&entity_id=${Uri.encodeQueryComponent(orderId)}');
          final sid = '${d['id'] ?? ''}';
          serverId = sid.isEmpty ? null : sid;
        } catch (_) {
          return; // 网络失败：保留 pending，下次同步再对账
        }
        if (state == 'restored_pending') {
          if (serverId != null) {
            try {
              await Api.instance.post('/trash/$serverId/restore');
            } catch (e) {
              final msg = '$e';
              if (msg.contains('409') || msg.contains('已存在')) {
                // 单据已存在（他端已恢复/同 id 新单）→ 删归档行（附件有 entityExists 保护）
                try {
                  await Api.instance.delete('/trash/$serverId');
                } catch (_) {
                  return; // 删归档失败：保留 pending，下次再对账
                }
              } else {
                return; // 其他失败：保留 pending
              }
            }
          } else {
            var hadPendingDelete = false;
            for (final ch in changes) {
              if ('${ch['entity_type'] ?? ''}' == entityType &&
                  '${ch['entity_sync_id'] ?? ''}' == orderId &&
                  '${ch['action'] ?? ''}' == 'delete') {
                final cid = ch['id'];
                if (cid is int) {
                  await LocalDb.removePendingChange(cid);
                  hadPendingDelete = true;
                }
              }
            }
            if (!hadPendingDelete) {
              // 归档已过期/被清理：服务端没有这张单了 → 推一次快照让它回来
              await enqueueChange(entityType: entityType, entitySyncId: orderId, payload: payload);
              if (entityType == 'purchase') {
                appLog('sync', '回收站恢复：进货归档已不在服务端，已按快照重推（批次成本需人工核对）',
                    level: 'error');
              }
            }
          }
          await LocalDb.deleteOne(_voidedStore, trashId);
        } else {
          if (serverId != null) {
            try {
              await Api.instance.delete('/trash/$serverId');
            } catch (_) {
              return; // 保留 pending
            }
          } else {
            // 未推送的删除：改成"不归档、直接硬删"，避免服务端又建一条回收站记录
            for (final ch in changes) {
              if ('${ch['entity_type'] ?? ''}' == entityType &&
                  '${ch['entity_sync_id'] ?? ''}' == orderId &&
                  '${ch['action'] ?? ''}' == 'delete') {
                final cid = ch['id'];
                if (cid is int) {
                  await LocalDb.removePendingChange(cid);
                  await enqueueChange(
                      entityType: entityType, entitySyncId: orderId, action: 'delete',
                      payload: {'no_archive': true});
                }
              }
            }
          }
          await LocalDb.deleteOne(_voidedStore, trashId);
        }
      }
      version.notifyListeners();
    } catch (_) {}
  }

  /// 上传前过滤失效的待传条目：本地引用行已不存在（附件已删 / 删行删单 / 取消未保存单据都会清引用行）
  /// → 该条目不该再上传（否则已删附件被上传复活）。新建未保存单据/行添加附件时已写本地引用行 →
  /// 不会被误判（不再依赖已废弃的删除墓碑）。仅返回仍有效的条目（并同步把失效条目清出队列）。
  static Future<List<String>> _filterStalePendingUploads(List<String> entries) async {
    if (kIsWeb) return entries;
    try {
      final localRefIds = <String>{};
      for (final r in await LocalDb.getAll('attachment_refs')) {
        final e = '${r['entity'] ?? ''}';
        final i = '${r['entity_id'] ?? ''}';
        final f = '${r['file'] ?? ''}'.split('/').last;
        if (e.isNotEmpty && i.isNotEmpty && f.isNotEmpty) localRefIds.add('$e/$i/$f');
      }
      // 本地引用表为空（从未同步/库被清）→ 不做过滤（宁留勿丢：可能实体/引用尚未拉回）
      if (localRefIds.isEmpty) return entries;
      final stale = <String>[];
      final kept = <String>[];
      for (final entry in entries) {
        try {
          final m = jsonDecode(entry) as Map<String, dynamic>;
          final triple = '${m['entity'] ?? ''}/${m['id'] ?? ''}/${'${m['fileName'] ?? ''}'.split('/').last}';
          if (localRefIds.contains(triple)) {
            kept.add(entry);
          } else {
            stale.add(entry);
            appLog('sync', '附件队列清理：本地引用已不存在，移除待传 $triple', level: 'info');
          }
        } catch (_) {
          kept.add(entry); // 脏条目保留让原有解析逻辑处理
        }
      }
      if (stale.isNotEmpty) {
        try {
          // 只从"当前队列"里移除判定为失效的条目，不用过滤时的旧快照整表覆盖：
          // 过滤期间用户新加入的附件条目不能被这次重写吞掉。
          final p = await SharedPreferences.getInstance();
          final staleSet = stale.toSet();
          final cur = p.getStringList(kPendingUploadsKey) ?? [];
          final next = cur.where((e) => !staleSet.contains(e)).toList();
          if (next.length != cur.length) await p.setStringList(kPendingUploadsKey, next);
        } catch (_) {}
      }
      return kept;
    } catch (_) {
      return entries; // 过滤失败时按原样上传（宁留勿丢）
    }
  }

  /// 同步编排第一步：上传待传附件（对齐参考 sync()：push 前先传附件，引用先写云端）。
  /// 并发 4 + 指数退避重试 3 次；单张失败静默保留队列，下次同步再传；不阻塞主流程。
  static Future<int> uploadPendingAttachments() async {
    if (kIsWeb) return 0;
    List<String> entries;
    try {
      final p = await SharedPreferences.getInstance();
      entries = p.getStringList(kPendingUploadsKey) ?? [];
    } catch (_) {
      return 0;
    }
    if (entries.isEmpty) return 0;
    // 实体存在性过滤：对应行/单已从本地库删除（删行重录/删单/他端删除同步后）的残留条目不重传——
    // 否则每次 sync 上传又写回服务器引用，而服务器 in-use 自愈（实体已删引清）再删 = "一直重复推送"
    entries = await _filterStalePendingUploads(entries);
    if (entries.isEmpty) return 0;
    var uploaded = 0;
    final failed = <String>[];
    Future<void> one(String entry) async {
      Map<String, dynamic> item;
      try {
        item = jsonDecode(entry) as Map<String, dynamic>;
      } catch (_) {
        return; // 脏条目直接丢弃
      }
      final entity = '${item['entity'] ?? ''}';
      final id = '${item['id'] ?? ''}';
      final fileName = '${item['fileName'] ?? ''}';
      if (entity.isEmpty || id.isEmpty || fileName.isEmpty) return;
      try {
        final root = await getApplicationDocumentsDirectory();
        // 本地副本按内容存公共目录 attachments/{file}（同图一份，对齐参考实现）；
        // 旧版按实体目录存的存量副本（attachments/{entity}/{id}/{file}）兼容回退
        var f = File('${root.path}/attachments/$fileName');
        if (!f.existsSync()) {
          final old = File('${root.path}/attachments/$entity/$id/$fileName');
          if (old.existsSync()) f = old;
        }
        if (!f.existsSync()) {
          // 本地副本缺失：不静默丢弃——记日志并保留队列（可能是路径/挂载不一致，待排查；
          // 宁留勿丢：若此时清空整队列，其他待传附件也一并丢失 = "待推送 0 但服务器没收齐"）
          appLog('sync', '附件本地副本缺失，暂不上传：$entity/$id/$fileName（保留队列，待核实）', level: 'error');
          failed.add(entry);
          return;
        }
        final bytes = await f.readAsBytes();
        Object? lastError;
        for (var attempt = 0; attempt < 3; attempt++) {
          try {
            await Api.instance
                .uploadPhoto('/attachments?entity=$entity&id=$id', bytes, fileName)
                .timeout(const Duration(seconds: 20));
            uploaded++;
            appLog('sync', '附件上传成功：$entity/$id/$fileName', level: 'info');
            // 客户端 in-use 缓存同步作废：刚上传的引用若被旧缓存"漏列"，同步第④步的
            // downloadInUseAttachments 会把它误判为本地独有 → 重新入队 → 每次同步重传。
            await _invalidateInUseCache();
            // 在途上传期间用户删了附件/取消了未保存单据（本地引用行已删）→ 补发删除变更。
            // 否则这次在途上传会在"删除"之后把引用重新写回服务器（删了又出现）。
            try {
              final still = await LocalDb.getOne(
                  'attachment_refs', '${entity.trim()}/${id.trim()}/${fileName.trim()}');
              if (still == null) {
                final key = 'taozhu/images/attachments/$fileName';
                await enqueueChange(
                  entityType: 'attachment',
                  entitySyncId: key,
                  action: 'delete',
                  payload: {'file_key': key, 'entity': entity, 'id': id},
                );
              }
            } catch (_) {}
            // 上传成功立即清队列（对齐参考架构：上传即成功，无 in-use 二次确认）：
            // 服务器引用已落（POST 已写引用表+变更流），本端引用行已在入队时写本地，
            // 不再等待 downloadInUseAttachments 确认——否则成功条目恒留队列，
            // 每次同步重传（"同一条显示很多遍"+本地引用残留 47 vs 服务器 32 根因）
            await removePendingUpload(entity: entity, id: id, fileName: fileName);
            return;
          } catch (e) {
            lastError = e;
            if (attempt < 2) await Future.delayed(Duration(seconds: 1 << attempt));
          }
        }
        failed.add(entry);
        appLog('sync', '附件上传失败 $entity/$id/$fileName: $lastError', level: 'error');
      } catch (_) {
        failed.add(entry);
      }
    }
    // 并发 4 分批上传
    var idx = 0;
    while (idx < entries.length) {
      final batch = entries.skip(idx).take(4).toList();
      await Future.wait(batch.map(one));
      idx += 4;
    }
    // 成功条目已在单张成功回调里立即清队列；失败条目保留重试（宁留勿丢，幂等）。
    // downloadInUseAttachments 另有服务器 in-use 兜底清理（覆盖"服务器已收到但客户端没
    // 收到响应/清队列前被杀"的残留条目）。
    if (uploaded > 0) appLog('sync', '已上传附件 $uploaded 张', level: 'info');
    return uploaded;
  }

  /// 上次成功同步时间（null=从未同步过）
  static Future<String?> lastSyncAt() async {
    try {
      final p = await SharedPreferences.getInstance();
      return p.getString(_lastSyncKey);
    } catch (_) {
      return null;
    }
  }

  /// 当前选择的店铺 id（账本页选中后持久化；同步面板按店铺隔离同步时读取）
  static Future<String?> selectedClientId() async {
    try {
      final p = await SharedPreferences.getInstance();
      return p.getString(_selectedClientKey);
    } catch (_) {
      return null;
    }
  }

  /// 记录当前选择的店铺（账本页切换/新建店铺时调用）
  static Future<void> saveSelectedClientId(String id) async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString(_selectedClientKey, id);
    } catch (_) {}
    // 通知监听者（如「我的」页统计卡）：店铺切换后实时刷新，无需退出重进
    selectedClientChanged.notifyListeners();
  }

  /// 当前店铺切换通知器（ledger_page 切换/新建店铺时触发）
  static final ChangeNotifier selectedClientChanged = ChangeNotifier();

  /// 本地待推送变更数（local_changes 队列）
  static Future<int> pendingCount() async {
    if (kIsWeb) return 0;
    try {
      return (await LocalDb.getPendingChanges()).length;
    } catch (_) {
      return 0;
    }
  }

  /// 同步应用失败条数（pull 单条 apply 失败持久化记录）——「我的」页同步状态显示不一致用
  static Future<int> pullErrorCount() async {
    try {
      final p = await SharedPreferences.getInstance();
      return (p.getStringList(kPullErrorsKey) ?? []).length;
    } catch (_) {
      return 0;
    }
  }

  /// 待上传附件数（入队未成功上传、保留队列下次同步重试）——「我的」页同步状态显示不一致用
  static Future<int> pendingUploadCount() async {
    try {
      final p = await SharedPreferences.getInstance();
      return (p.getStringList(kPendingUploadsKey) ?? []).length;
    } catch (_) {
      return 0;
    }
  }

  /// 队列里待推送的"删除"实体 id 集合（delete action 或 upsert 带非空 deleted_at）：
  /// 推送落地前，列表页网络刷新要用它过滤，防止"刚删的又出现"（服务端还没收到删除）。
  static Future<Set<String>> pendingDeletedIds(String entityType) async {
    if (kIsWeb) return {};
    try {
      final pending = await LocalDb.getPendingChanges();
      return pending
          .where((c) => '${c['entity_type']}' == entityType)
          .where((c) {
            if ('${c['action']}' == 'delete') return true;
            final payload = c['payload'];
            if (payload is Map) {
              final dt = payload['deleted_at'];
              return dt != null && '$dt'.isNotEmpty;
            }
            return false;
          })
          .map((c) => '${c['entity_sync_id']}')
          .toSet();
    } catch (_) {
      return {};
    }
  }

  /// 首次全量同步（新设备/重装）：拉全部实体一次到位，比逐条 pull 快。
  /// 本地优先保护：putAll 会先清空本地 store 再写服务器快照——若存在**未推送成功**的本地
  /// upsert（push 失败/离线录入），服务器快照不含这些新记录，清空会抹掉本地数据。
  /// 因此覆盖前先收集本地待推送实体版本，覆盖后按本地版本合并回写（本地未推送=权威）。
  static Future<int> fullSync() async {
    if (kIsWeb) return 0;
    try {
      // 覆盖前收集：本地待推送 upsert 的实体当前本地版本（仅 upsert；delete 语义=本地也要删，无需保护）
      final pendingLocal = await _pendingUpsertRows();
      final d = await Api.instance.get('/sync/full');
      if (d == null) return 0;
      final clients = (d['clients'] as List?) ?? [];
      final items = (d['items'] as List?) ?? [];
      final categories = (d['categories'] as List?) ?? [];
      final accounts = (d['payment_accounts'] as List?) ?? [];
      final priceGroups = (d['price_groups'] as List?) ?? [];
      final sales = (d['sales'] as List?) ?? [];
      final purchases = (d['purchases'] as List?) ?? [];
      final payments = (d['payments'] as List?) ?? [];
      final stockRows = (d['stocks'] as List?) ?? [];
      // 去单据化主结构：行级商品记录（每条商品=一条主记录）
      final saleItemRows = (d['sale_items'] as List?) ?? [];
      final purchaseItemRows = (d['purchase_items'] as List?) ?? [];
      final lossRows = (d['loss_records'] as List?) ?? [];
      final adjRows = (d['stock_adjustments'] as List?) ?? [];
      await LocalDb.putAll('clients', clients.cast<Map<String, dynamic>>());
      await LocalDb.putAll('items', items.cast<Map<String, dynamic>>());
      await LocalDb.putAll('categories', categories.cast<Map<String, dynamic>>());
      await LocalDb.putAll('payment_accounts', accounts.cast<Map<String, dynamic>>());
      await LocalDb.putAll('price_groups', priceGroups.cast<Map<String, dynamic>>());
      // 整单镜像仍写（历史/展示兼容），行级主记录另存，页面按行读取
      await LocalDb.putAll('sales', sales.cast<Map<String, dynamic>>());
      await LocalDb.putAll('purchases', purchases.cast<Map<String, dynamic>>());
      await LocalDb.putAll('payments', payments.cast<Map<String, dynamic>>());
      await LocalDb.putAll('sale_items', saleItemRows.cast<Map<String, dynamic>>());
      await LocalDb.putAll('purchase_items', purchaseItemRows.cast<Map<String, dynamic>>());
      await LocalDb.putAll('stocks', stockRows.cast<Map<String, dynamic>>());
      await LocalDb.putAll('loss_records', lossRows.cast<Map<String, dynamic>>());
      await LocalDb.putAll('stock_adjustments', adjRows.cast<Map<String, dynamic>>());
      // 附件引用（beecount 模式）：全量同步用服务器结构化引用（/sync/full attachments）重建本地
      // attachment_refs；此后由变更流（attachment upsert/delete）+ 本机增删维护，不再靠
      // /attachments/in-use 全量覆盖，也不需要删除墓碑。
      // 旧版服务端没有该字段（null）→ 保留本地旧引用表不动。
      final rawAttach = d['attachments'];
      var attachCount = 0;
      if (rawAttach is List) {
        final attachRows = <Map<String, dynamic>>[];
        final attachIds = <String>{};
        for (final raw in rawAttach) {
          if (raw is! Map) continue;
          final e = '${raw['entity'] ?? ''}';
          final eid = '${raw['entity_id'] ?? ''}';
          final key = '${raw['key'] ?? ''}';
          final file = '${raw['file'] ?? key.split('/').last}'.split('/').last;
          if (e.isEmpty || eid.isEmpty || file.isEmpty) continue;
          final id = '$e/$eid/$file';
          if (!attachIds.add(id)) continue;
          attachRows.add({
            'id': id,
            'entity': e,
            'entity_id': eid,
            'file': file,
            'key': key.isNotEmpty ? key : 'taozhu/images/attachments/$file',
          });
        }
        // 本地待推送的附件删除变更：服务器引用还在，但本端已删且自己的 echo 被 pull 过滤
        // 收不到 → 覆盖时会把它重新写回本地表（附件图标复活），必须跳过
        try {
          final delTriples = await _pendingAttachmentDeleteTriples();
          if (delTriples.isNotEmpty) {
            attachRows.removeWhere((r) => delTriples.contains('${r['entity']}/${r['entity_id']}/${r['file']}'));
          }
        } catch (_) {}
        // 本地待上传的附件（还没传成功，服务器列表没有）覆盖后补回，别丢
        try {
          final pp = await SharedPreferences.getInstance();
          final pend = (pp.getStringList(kPendingUploadsKey) ?? [])
              .map((e) => jsonDecode(e))
              .whereType<Map<String, dynamic>>()
              .map((m) => '${m['entity'] ?? ''}/${m['id'] ?? ''}/${'${m['fileName'] ?? ''}'.split('/').last}')
              .toSet();
          if (pend.isNotEmpty) {
            for (final r in await LocalDb.getAll('attachment_refs')) {
              final id = '${r['entity'] ?? ''}/${r['entity_id'] ?? ''}/${'${r['file'] ?? ''}'.split('/').last}';
              if (!pend.contains(id) || attachIds.contains(id)) continue;
              attachIds.add(id);
              attachRows.add(r);
            }
          }
        } catch (_) {}
        attachCount = attachRows.length;
        await LocalDb.putAll('attachment_refs', attachRows);
      }
      // 合并回写：本地未推送的 upsert（服务器没有/旧值）以本地版本覆盖，离线录入不丢
      for (final e in pendingLocal.entries) {
        if (e.value.isEmpty) continue;
        await LocalDb.upsertList(e.key, e.value);
      }
      final cursor = d['server_cursor'] as int? ?? 0;
      final p = await SharedPreferences.getInstance();
      await p.setInt(_cursorKey, cursor);
      await p.setBool(_fullDoneKey, true);
      await _markSynced();
      // 在用附件本地副本补齐已统一在 sync() 编排末尾执行（全量/增量同一入口）
      // 全量同步数量含全部实体（含行级商品记录与库存）——与同步面板各 store 合计口径一致，
      // 此前漏 sale_items/purchase_items/stocks 导致"同步日志拉取 N 条"与面板数字对不上
      final total = clients.length + items.length + categories.length + accounts.length + priceGroups.length +
          sales.length + purchases.length + payments.length +
          saleItemRows.length + purchaseItemRows.length + stockRows.length + lossRows.length + adjRows.length;
      // 全量同步成功日志：新设备/换账号（新老板）登录的自动拉取也要有明确日志可查
      //（此前只在 sync() 末尾记一句聚合日志；若自动同步被退避/并发跳过则完全无日志）
      final detail = <String>[
        if (clients.isNotEmpty) '店铺 ${clients.length}',
        if (items.isNotEmpty) '商品 ${items.length}',
        if (categories.isNotEmpty) '分类 ${categories.length}',
        if (accounts.isNotEmpty) '收款账户 ${accounts.length}',
        if (sales.isNotEmpty) '出货单 ${sales.length}',
        if (saleItemRows.isNotEmpty) '出货明细 ${saleItemRows.length}',
        if (purchases.isNotEmpty) '进货单 ${purchases.length}',
        if (purchaseItemRows.isNotEmpty) '进货明细 ${purchaseItemRows.length}',
        if (payments.isNotEmpty) '收款 ${payments.length}',
        if (stockRows.isNotEmpty) '库存 ${stockRows.length}',
        if (attachCount > 0) '附件引用 $attachCount',
      ].join('、');
      appLog('sync', '全量同步完成：拉取 $total 条${detail.isEmpty ? '（服务器暂无数据）' : '（$detail）'}', level: 'info');
      return total;
    } catch (e) {
      _lastSyncFailed = true;
      final msg = _friendlyError(e);
      appLog('sync', '全量同步失败：$msg', level: 'error');
      // 读额度耗尽(服务端 503+「额度」)等不可用 → 进入退避，避免自动同步持续重拉烧穿 D1 读额度
      _maybeEnterBackoff(e, msg);
      return 0;
    }
  }

  /// 收集本地待推送 upsert 的实体当前版本（按 store 分组；仅 upsert——delete 无需保护）。
  /// fullSync 覆盖前调用；覆盖后用返回结果合并回写未推送成功的新增/修改。
  static Future<Map<String, List<Map<String, dynamic>>>> _pendingUpsertRows() async {
    final out = <String, List<Map<String, dynamic>>>{};
    try {
      final pending = await LocalDb.getPendingChanges();
      final want = <String, Set<String>>{};
      for (final ch in pending) {
        if ('${ch['action'] ?? 'upsert'}' != 'upsert') continue;
        final store = _storeOf('${ch['entity_type'] ?? ''}');
        if (store.isEmpty) continue;
        final id = '${ch['entity_sync_id'] ?? ''}';
        if (id.isEmpty) continue;
        (want[store] ??= {}).add(id);
      }
      for (final e in want.entries) {
        final rows = <Map<String, dynamic>>[];
        for (final id in e.value) {
          final row = await LocalDb.getOne(e.key, id);
          if (row != null) rows.add(row);
        }
        out[e.key] = rows;
      }
    } catch (_) {}
    return out;
  }

  /// 增量拉取（按游标；排除自己设备回声）：upsert/delete 合并到本地库
  static Future<int> pullChanges() async {
    if (kIsWeb) return 0;
    if (_syncing) return 0;
    _syncing = true;
    try {
      final p = await SharedPreferences.getInstance();
      var since = p.getInt(_cursorKey) ?? 0;
      final did = await deviceId();
      var total = 0;
      final pulledTypes = <String, int>{}; // 拉取明细：实体类型 → 条数（同步日志可读）
      var hasMore = true;
      // 本地待推送删除的实体（删除尚未落地前，pull 不得把它们恢复，否则"删了又出现"）
      // 值类型是 Future<Set<String>>：putIfAbsent 缓存的是"查询未来的结果"，调用处 double await 解包
      final pendingDelete = <String, Future<Set<String>>>{};
      Future<Set<String>> pendingOf(String t) =>
          pendingDelete.putIfAbsent(t, () => pendingDeletedIds(t));
      while (hasMore) {
        final d = await Api.instance.get('/sync/pull?since=$since&limit=500&device_id=$did');
        if (d == null) break;
        final changes = (d['changes'] as List?) ?? [];
        for (final raw in changes) {
          final ch = raw as Map<String, dynamic>;
          final entityType = '${ch['entity_type'] ?? ''}';
          final id = '${ch['entity_sync_id'] ?? ''}';
          final action = '${ch['action'] ?? 'upsert'}';
          final payload = ch['payload'] as Map<String, dynamic>? ?? {};
          var applied = false;
          try {
            // 附件变更（对齐参考架构：附件是一等实体，上传=upsert 变更/删除=delete 变更，
            // 客户端按变更流维护本地引用表，不依赖 in-use 全量快照覆盖）
            if (entityType == 'attachment') {
              final key = '${payload['file_key'] ?? payload['key'] ?? ''}';
              if (key.isNotEmpty) {
                if (action == 'delete') {
                  // 其他端删了附件 → 本地同步删对应副本（引用变更流驱动跨端删除）
                  final root = await getApplicationDocumentsDirectory();
                  // 优先用 payload 携带的 entity/id（新客户端），否则三前缀解析 key（兼容历史根级前缀）
                  final entity = '${payload['entity'] ?? ''}';
                  final eid = '${payload['id'] ?? ''}';
                  final parsed = (entity.isNotEmpty && eid.isNotEmpty)
                      ? {'entity': entity, 'id': eid}
                      : _parseAttachmentKey(key);
                  if (parsed != null) {
                    final pEntity = '${parsed['entity'] ?? ''}';
                    final pId = '${parsed['id'] ?? ''}';
                    final baseFile = key.split('/').last;
                    // 本地待上传队列同步移除（同实体同文件）：其他端已删，本端残留待传条目
                    // 不应再传回去（否则删除被上传复活）
                    try {
                      await removePendingUpload(entity: pEntity, id: pId, fileName: baseFile);
                    } catch (_) {}
                    // 同步删除本地引用行（beecount 模式：本地表由变更流增量维护，
                    // 不再被 in-use 全量覆盖 → 无需墓碑防复活）
                    try {
                      await LocalDb.deleteOne('attachment_refs', '$pEntity/$pId/$baseFile');
                    } catch (_) {}
                    // 本地副本清理：平铺目录 attachments/{file}（同图一份）在该文件无其他引用
                    // 且不在待上传队列时才删；历史嵌套目录（attachments/{entity}/{id}/{file}）一并清
                    try {
                      final remain = await LocalDb.getAll('attachment_refs');
                      final stillUsed = remain.any((r) =>
                          '${r['file'] ?? ''}'.split('/').last == baseFile);
                      var pendingUse = false;
                      try {
                        final prefs = await SharedPreferences.getInstance();
                        pendingUse = (prefs.getStringList(kPendingUploadsKey) ?? []).any((e) {
                          try {
                            final m = jsonDecode(e) as Map<String, dynamic>;
                            return '${m['fileName'] ?? ''}'.split('/').last == baseFile;
                          } catch (_) {
                            return false;
                          }
                        });
                      } catch (_) {}
                      if (!stillUsed && !pendingUse) {
                        final flat = File('${root.path}/attachments/$baseFile');
                        if (flat.existsSync()) flat.deleteSync();
                      }
                    } catch (_) {}
                    final f = File('${root.path}/attachments/$pEntity/$pId/$baseFile');
                    if (f.existsSync()) f.deleteSync();
                    // 缓存作废：下一次 in-use 必须取服务器新鲜列表（旧缓存还会带回已删引用）
                    await _invalidateInUseCache();
                  }
                } else {
                  // upsert：他端上传附件 → 本地写引用行（下载由 downloadInUseAttachments 补齐）
                  final entity = '${payload['entity'] ?? ''}';
                  final eid = '${payload['id'] ?? ''}';
                  if (entity.isNotEmpty && eid.isNotEmpty) {
                    final file = '${payload['file'] ?? key.split('/').last}';
                    await LocalDb.upsertOne('attachment_refs', {
                      'id': '$entity/$eid/$file',
                      'entity': entity,
                      'entity_id': eid,
                      'file': file,
                      'key': key,
                    });
                    await _invalidateInUseCache();
                  }
                }
              }
              applied = true;
            } else if (entityType == 'stock_threshold') {
              // 安全库存阈值（stocks.min_stock）：按 商品+单位 更新本地 stocks 行，
              // 无行则插临时行（id 用 thr: 前缀；下次全量同步以服务端 stocks 行为准）
              final itemId = '${payload['item_id'] ?? ''}';
              final unit = '${payload['unit'] ?? ''}';
              final minStock = (payload['min_stock'] as num?)?.toDouble();
              if (action != 'delete' && itemId.isNotEmpty && unit.isNotEmpty && minStock != null) {
                final stocks = await LocalDb.getAll('stocks');
                final cur = stocks
                    .where((x) => '${x['item_id'] ?? ''}' == itemId && '${x['unit'] ?? ''}' == unit)
                    .firstOrNull;
                await LocalDb.upsertOne('stocks', {
                  ...?cur,
                  'id': cur?['id'] ?? 'thr:$itemId::$unit',
                  'item_id': itemId,
                  'unit': unit,
                  'min_stock': minStock,
                });
              }
              applied = true;
            } else {
              final store = _storeOf(entityType);
              if (store.isEmpty) continue;
              // 行级商品记录（去单据化）：sale_item/purchase_item 双写行级 store + 单据镜像 items
              // （账本/进货历史按行级渲染：只写镜像则跨端增删改残留，全量同步才生效）
              if (entityType == 'sale_item' || entityType == 'purchase_item') {
                final rowStore = entityType == 'sale_item' ? 'sale_items' : 'purchase_items';
                final orderStore = entityType == 'sale_item' ? 'sales' : 'purchases';
                final orderId = '${payload['${entityType == 'sale_item' ? 'sale_id' : 'purchase_id'}'] ?? ''}';
                final rowId = id;
                final order = await LocalDb.getOne(orderStore, orderId);
                if (action == 'delete') {
                  // 删行：行级 store 同步删 + 从单据镜像 items 移除该行；空则删单据（防空壳）
                  await LocalDb.deleteOne(rowStore, rowId);
                  if (order != null) {
                    final items = ((order['items'] as List?) ?? []).cast<Map<String, dynamic>>();
                    final updated = items.where((it) => '${it['id']}' != rowId).toList();
                    if (updated.isEmpty) {
                      await LocalDb.deleteOne(orderStore, orderId);
                    } else {
                      final merged = Map<String, dynamic>.from(order)..['items'] = updated;
                      await LocalDb.upsertOne(orderStore, merged);
                    }
                  }
                } else {
                  // upsert：行级 store 同步写 + 单据镜像合并该行；单据不存在则按订单头建仓（兼容历史整单 pull 已先行建单）
                  await LocalDb.upsertOne(rowStore, payload);
                  final items = ((order?['items'] as List?) ?? []).cast<Map<String, dynamic>>();
                  final others = items.where((it) => '${it['id']}' != rowId).toList();
                  others.add(payload);
                  final merged = Map<String, dynamic>.from(order ?? {})..['items'] = others;
                  if (order == null) {
                    merged['id'] = orderId;
                    merged['client_id'] = payload['client_id'] ?? '';
                    merged['client_name'] = payload['client_name'] ?? '';
                    merged['happened_at'] = payload['happened_at'] ?? '';
                    merged['note'] = payload['note'] ?? '';
                  }
                  await LocalDb.upsertOne(orderStore, merged);
                }
                applied = true;
              } else if (action == 'delete') {
                // 先清本地附件副本再删镜像：行级目录清理需读镜像 items 拿明细行 id，
                // 镜像先删则读不到 → attachments/sale_item/{lineId}/ 漏删残留孤儿副本
                await cleanupLocalAttachmentsOf(entityType, id);
                await LocalDb.deleteOne(store, id);
                // 整单删除：行级 store 同步删（账本/进货历史按行级渲染，残留会显示到全量同步）
                if (entityType == 'sale' || entityType == 'purchase') {
                  final rowStore = entityType == 'sale' ? 'sale_items' : 'purchase_items';
                  final fk = entityType == 'sale' ? 'sale_id' : 'purchase_id';
                  for (final r in await LocalDb.getAll(rowStore)) {
                    if ('${r[fk] ?? ''}' == id) {
                      final rid = '${r['id'] ?? ''}';
                      if (rid.isNotEmpty) await LocalDb.deleteOne(rowStore, rid);
                    }
                  }
                }
                applied = true;
              } else {
                // 软删（client/item deleted_at 非空）→ 本地删行（历史单据有快照不丢）
                final deletedAt = payload['deleted_at'];
                if (deletedAt != null && '$deletedAt'.isNotEmpty) {
                  await LocalDb.deleteOne(store, id);
                  applied = true;
                } else {
                  // 本地已软删但推送尚未落地：跳过 upsert，保留本地删除状态
                  if (await (await pendingOf(entityType)).contains(id)) continue;
                  // 本地删除兜底：本地已有该实体且已软删（tombstone），服务端活跃记录不得覆盖——
                  // 本地删除是权威，即使服务端删除未生效（推送被拒/后端旧版），重启也不复活
                  final local = await LocalDb.getOne(store, id);
                  if (local != null && '${local['deleted_at'] ?? ''}'.isNotEmpty) continue;
                  await LocalDb.upsertOne(store, payload);
                  // 整单 upsert（服务端快照含 items）：行级 store 按快照对齐——
                  // 跨端删行/改行后残留的旧行随快照消失，不必等全量同步
                  if (entityType == 'sale' || entityType == 'purchase') {
                    final rowStore = entityType == 'sale' ? 'sale_items' : 'purchase_items';
                    final fk = entityType == 'sale' ? 'sale_id' : 'purchase_id';
                    final kept = <String>{};
                    for (final raw in ((payload['items'] as List?) ?? [])) {
                      final r = (raw as Map).cast<String, dynamic>();
                      final rid = '${r['id'] ?? ''}';
                      if (rid.isEmpty) continue;
                      kept.add(rid);
                      await LocalDb.upsertOne(rowStore, r);
                    }
                    for (final old in await LocalDb.getAll(rowStore)) {
                      final oid = '${old['id'] ?? ''}';
                      if ('${old[fk] ?? ''}' == id && oid.isNotEmpty && !kept.contains(oid)) {
                        await LocalDb.deleteOne(rowStore, oid);
                      }
                    }
                  }
                  applied = true;
                }
              }
            }
            if (applied) {
              total++;
              // 按实体类型累计（同步完成日志可读：拉取了什么内容）
              (pulledTypes[entityType] ??= 0);
              pulledTypes[entityType] = pulledTypes[entityType]! + 1;
              // 同实体此前 apply 失败记录自动清除（对齐参考 SyncErrorStore：新 change 应用成功即 resolve）
              await _clearPullError(entityType, id);
            }
          } catch (e) {
            // 单条 apply 失败不阻塞整页：记录错误并跳过，游标照常推进（对齐参考 SyncErrorStore）
            await _recordPullError(entityType, id, e);
          }
        }
        final newCursor = d['server_cursor'] as int? ?? since;
        // 推进本地游标再拉下一页；游标无进展立即退出，防止服务端异常导致死循环
        if (newCursor <= since) break;
        since = newCursor;
        await p.setInt(_cursorKey, since);
        hasMore = d['has_more'] == true;
        if (changes.isEmpty) break;
      }
      // 空拉取也是一次成功同步：流程正常结束（未走 catch）即刷新"上次同步时间"，避免时间停在有数据变更的那次
      await _markSynced();
      // 拉取明细日志（对齐用户需求：详细推送了什么交易/附件，而非只有"拉取 N 条"）
      if (total > 0) {
        final detail = pulledTypes.entries
            .map((e) => '${e.key} ${e.value} 条')
            .join('、');
        appLog('sync', '增量拉取 $total 条：$detail', level: 'info');
      }
      return total;
    } catch (e) {
      _lastSyncFailed = true;
      final msg = _friendlyError(e);
      appLog('sync', '增量拉取失败：$msg', level: 'error');
      // 读额度耗尽(服务端 503+「额度」)等不可用 → 进入退避，避免自动同步持续重拉烧穿 D1 读额度
      _maybeEnterBackoff(e, msg);
      return 0;
    } finally {
      _syncing = false;
    }
  }

  /// 推送本地待同步队列（批量 POST /sync/push）；成功移除，失败留队列。
  /// 分批推送（每批 ≤50 条）：Workers 免费计划单请求 CPU 超限会稳定返回 503，
  /// 一次推 300+ 条=死循环（"同步一直在重复上传，全部503/队列越堆越多"根因）。
  static Future<int> pushPending() async {
    if (kIsWeb) return 0;
    try {
      final pending = await LocalDb.getPendingChanges();
      // 本地库只读/队列写不进时，删除标记已存 SharedPreferences（元素格式 `id@固定时间戳`）：
      // 合并为待推送变更（绕只读队列）。updated_at 用固定 ts——同一删除每次推送都是同一时间戳，
      // 服务端 LWW 判定幂等（不再每次产生新变更流 → 修"一直同步/日志刷屏"）
      final extra = <Map<String, dynamic>>[];
      var delEntries = <String>[];
      try {
        final p = await SharedPreferences.getInstance();
        delEntries = p.getStringList(kDeletedItemsKey) ?? [];
        for (final entry in delEntries) {
          final sep = entry.lastIndexOf('@');
          final did = sep > 0 ? entry.substring(0, sep) : entry;
          final ts = sep > 0 ? entry.substring(sep + 1) : DateTime.now().toUtc().toIso8601String();
          extra.add({
            'entity_type': 'item', 'entity_sync_id': did, 'action': 'upsert',
            'updated_at': ts, 'payload': {'id': did, 'deleted_at': ts},
          });
        }
      } catch (_) {}
      if (pending.isEmpty && extra.isEmpty) return 0;
      // 附件删除变更兜底收敛：旧客户端入队的删除变更 payload 只有 md5-only 内容 key（解析不出
      // 实体）→ 服务器按"共用图保护"拒绝（400）；LWW/其他原因被拒也会留队列。此类变更若一直
      // push 失败，pendingDel 过滤会让本地引用表永远少 N 条（同步面板"本地91/服务器95"差 4 的根因）。
      // 放在分批推送前统一处理一次（若放批循环内=每批基于同一 pending 快照重复处理同一条
      // →"附件删除兜底成功"日志刷屏）：服务器 in-use 仍有该 key → 用规范化三元组直连删除；
      // in-use 已无该 key → 服务器已删/无此引用，本地队列残留直接清掉。
      final skipIds = <int>{};
      try {
        final attachDeletes = pending
            .where((x) => '${x['entity_type'] ?? ''}' == 'attachment' && '${x['action'] ?? ''}' == 'delete')
            .toList();
        if (attachDeletes.isNotEmpty) {
          final inUseList = (await _fetchInUse(force: true)).list;
          for (final x in attachDeletes) {
            final sid = '${x['entity_sync_id'] ?? ''}';
            // 优先用 payload 携带的 entity/id（新客户端删除带三元组），否则用服务器 in-use 匹配
            final p = (x['payload'] as Map<String, dynamic>?) ?? {};
            var e = '${p['entity'] ?? ''}'.trim();
            var i = '${p['id'] ?? ''}'.trim();
            if (e.isEmpty || i.isEmpty) {
              final match = inUseList
                  .where((a) => '${a['key'] ?? ''}' == sid || '${a['file'] ?? ''}' == sid.split('/').last)
                  .firstOrNull;
              if (match != null) {
                e = '${match['entity'] ?? ''}';
                i = '${match['id'] ?? ''}';
              }
            }
            if (e.isNotEmpty && i.isNotEmpty) {
              try {
                await Api.instance.delete('/attachments?key=$sid&entity=$e&id=$i');
                appLog('sync', '附件删除兜底成功：$sid（$e/$i）', level: 'info');
                final id = x['id'];
                if (id is int) { await LocalDb.removePendingChange(id); skipIds.add(id); }
                continue;
              } catch (_) {}
            }
            // 服务器 in-use 已无该引用（此前已删成功/引用本就不存在）→ 本地队列残留直接清掉
            appLog('sync', '附件删除已在服务器生效，清理本地残留变更：$sid', level: 'info');
            final id = x['id'];
            if (id is int) { await LocalDb.removePendingChange(id); skipIds.add(id); }
          }
        }
      } catch (_) {}
      final pendingLeft = pending
          .where((x) {
        final id0 = x['id'];
        return !(id0 is int && skipIds.contains(id0));
      }).toList();
      final did = await deviceId();
      // 分批：extra（删除标记，数量少、固定时间戳幂等）单独一批，pending 每 50 条一批
      const batchSize = 50;
      final batchStarts = <int>[]; // pendingLeft 每批起始下标（extra 批 = -1）
      final batches = <List<Map<String, dynamic>>>[];
      if (extra.isNotEmpty) { batches.add(extra); batchStarts.add(-1); }
      for (var start = 0; start < pendingLeft.length; start += batchSize) {
        final batchPending = pendingLeft.skip(start).take(batchSize).toList();
        batchStarts.add(start);
        batches.add(batchPending.map((x) {
          final m = Map<String, dynamic>.from(x);
          m.remove('id'); // 队列内部 id 不传服务端
          return m;
        }).toList());
      }
      var totalAccepted = 0;
      for (var bi = 0; bi < batches.length; bi++) {
        final batch = batches[bi];
        final startIdx = batchStarts[bi];
        final isExtraBatch = startIdx < 0;
        final d = await Api.instance.post('/sync/push', {'device_id': did, 'changes': batch});
        if (d == null) return totalAccepted;
        final accepted = d['accepted'] as int? ?? 0;
        totalAccepted += accepted;
        // 推送明细日志：按实体类型聚合条数（逐条记录在批量添加 16 单=数百行 sale_item 时会刷爆
        // 300 条日志上限，用户"16 个交易弄出 300 多条日志"——聚合保留可读性，不再逐行刷屏）
        final byType = <String, int>{};
        for (final ch in batch) {
          final t = '${ch['entity_type'] ?? ''}';
          byType[t] = (byType[t] ?? 0) + 1;
        }
        final detail = byType.entries.map((e) => '${e.key} ${e.value} 条').join('、');
        appLog('sync', '推送 ${batch.length} 条：$detail（本批）', level: 'info');
        appLog('sync', '本轮第 ${bi + 1}/${batches.length} 批推送 ${batch.length} 条，服务器接受 $accepted 条', level: 'info');
        // 被拒变更（服务器逐条返回 items[].ok=false，原因：LWW 旧/apply_failed/权限/空 id 等）
        // → 清除本地队列并记错误日志——否则"待同步 N"永远显示且每次同步重复推送（用户反馈）
        if (accepted < batch.length && startIdx >= 0) {
          final items = (d['items'] as List?) ?? [];
          final rejectedItems = items.whereType<Map>().where((m) => m['ok'] != true).toList();
          for (final m in rejectedItems) {
            final rtype = '${m['entity_type'] ?? ''}';
            final rid = '${m['entity_sync_id'] ?? ''}';
            final reason = '${m['reason'] ?? ''}';
            for (var k = 0; k < batch.length; k++) {
              final q = batch[k];
              if ('${q['entity_type'] ?? ''}' == rtype && '${q['entity_sync_id'] ?? ''}' == rid) {
                final pq = pendingLeft[startIdx + k];
                final pqid = pq['id'];
                if (pqid is int) await LocalDb.removePendingChange(pqid);
              }
            }
            appLog('sync', '推送被拒已清除队列：$rtype/$rid（$reason）', level: 'error');
          }
        }
        if (isExtraBatch) {
          // 持久删除集合：仅清除"本地库已确实删掉/软删落库"的条目；
          // 本地库只读导致 tombstone 未写入、行仍活跃的条目必须保留（含原时间戳）——
          // 否则重启后 _load 失去过滤依据，已删商品复活（服务端已删也不影响：集合仅本地过滤用）
          if (accepted >= batch.length) {
            try {
              final stillLocal = <String>[];
              for (final entry in delEntries) {
                final sep = entry.lastIndexOf('@');
                final id2 = sep > 0 ? entry.substring(0, sep) : entry;
                final local = await LocalDb.getOne('items', id2);
                if (local != null && '${local['deleted_at'] ?? ''}'.isEmpty) stillLocal.add(entry);
              }
              final p = await SharedPreferences.getInstance();
              if (stillLocal.isEmpty) {
                await p.remove(kDeletedItemsKey);
              } else if (stillLocal.length != delEntries.length) {
                await p.setStringList(kDeletedItemsKey, stillLocal);
              }
            } catch (_) {}
          }
          continue; // extra 批无本地 pending id 可移除
        }
        // 本批被接受的条目按顺序移除（服务端 accepted=应用成功数，顺序与批内一致）
        var removed = 0;
        final removedIds = <int>{};
        for (var k = 0; k < batch.length && removed < accepted; k++) {
          final pid = pendingLeft[startIdx + k];
          final lid = pid['id'];
          if (lid is int && !removedIds.contains(lid)) {
            await LocalDb.removePendingChange(lid);
            removed++;
            removedIds.add(lid);
          }
        }
        // 服务端时间校准：设备时钟偏慢会让 LWW 拒绝本设备写入（删除/改分类在服务端不生效，
        // pull 又拉回旧值）。只对**服务器明确拒绝的条目**（conflict_samples）重刷 updated_at——
        // 不再对整批 pending 重刷：503 整批失败重试若刷新时间戳= LWW 通过→服务端重复应用+
        // 重复审计（用户"审计有重复添加记录"根因）。
        final serverTime = DateTime.tryParse('${d['server_time'] ?? ''}')?.toUtc();
        final offset = serverTime?.difference(DateTime.now().toUtc());
        if (offset != null) {
          final conflictKeys = <String>{};
          for (final s in (d['conflict_samples'] as List?) ?? const <Object>[]) {
            final m = s as Map;
            final et = '${m['entity_type'] ?? ''}';
            final sid = '${m['entity_sync_id'] ?? ''}';
            if (et.isNotEmpty && sid.isNotEmpty) conflictKeys.add('$et:$sid');
          }
          if (conflictKeys.isNotEmpty) {
            for (var k = 0; k < batch.length; k++) {
              final key = '${batch[k]['entity_type'] ?? ''}:${batch[k]['entity_sync_id'] ?? ''}';
              if (!conflictKeys.contains(key)) continue;
              final pid = pendingLeft[startIdx + k];
              final lid = pid['id'];
              final ts = DateTime.tryParse('${batch[k]['updated_at'] ?? ''}');
              if (lid is int && ts != null && !removedIds.contains(lid)) {
                await LocalDb.retimePendingChange(lid, ts.toUtc().add(offset).toIso8601String());
              }
            }
          }
        }
      }
      // 推送成功后顺便拉取一次（其他设备的变更）
      await pullChanges();
      return totalAccepted;
    } catch (e) {
      _lastSyncFailed = true;
      final msg = _friendlyError(e);
      // 推送失败也要有可读日志（用户曾遇"2条没推送但只有403原文"）：记录实体类型与失败原因
      appLog('sync', '推送本地变更失败：$msg', level: 'error');
      _maybeEnterBackoff(e, msg);
      return 0;
    }
  }

  /// 异常 → 中文可读（复用 api.dart 的友好文案思路：网络/超时/服务端拒绝分开提示）
  static String _friendlyError(Object e) {
    final s = e.toString();
    if (s.contains('403')) return '服务器拒绝（403）：当前账号无权限执行此操作，请确认账号权限或重新登录';
    if (s.contains('401')) return '登录已过期（401），请重新登录';
    if (s.contains('host lookup') || s.contains('No address associated with hostname')) return '无法连接服务器（域名解析失败），请检查网络或服务器地址';
    if (s.contains('Connection refused')) return '无法连接服务器（连接被拒绝），请检查服务器地址';
    if (s.contains('Timeout')) return '连接服务器超时，请检查网络后重试';
    if (s.contains('SocketException') || s.contains('ClientException')) return '无法连接服务器，请检查网络或服务器地址';
    return s.split('\n').first;
  }

  /// 入队一条本地变更（写本地优先时调用；触发 debounce 推送）
  static Future<void> enqueueChange({
    required String entityType,
    required String entitySyncId,
    String action = 'upsert',
    required Map<String, dynamic> payload,
  }) async {
    if (kIsWeb) return;
    // 单据/明细/收款 payload 不带附件列表：附件引用由 attachment 变更流 + /sync/full attachments
    // 维护；本地旧记录若还残留历史 attachments 字段，原样推回会被服务端当"期望全集"差集误删新附件
    Map<String, dynamic> data = payload;
    if (payload.containsKey('attachments') &&
        const ['sale', 'purchase', 'payment', 'sale_item', 'purchase_item'].contains(entityType)) {
      data = Map<String, dynamic>.from(payload)..remove('attachments');
    }
    await LocalDb.addPendingChange({
      'id': DateTime.now().microsecondsSinceEpoch,
      'entity_type': entityType,
      'entity_sync_id': entitySyncId,
      'action': action,
      'payload': data,
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    });
    _schedulePush();
  }

  /// debounce 250ms 触发推送（写后批量，避免逐条请求）
  static void _schedulePush() {
    if (kIsWeb) return;
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 250), () {
      pushPending();
    });
  }

  /// App 本地主题变更 → 触发一轮完整同步（_syncTheme 检测 dirty 后推送服务器，广播 WS；
  /// Web 直连不经此钩子）。注册一次，供 ThemeConfig.onThemeLocalChanged 调用。
  static void scheduleThemeSync() {
    if (kIsWeb) return;
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 250), () {
      sync();
    });
  }

  /// 用户资料同步（对齐参考架构 syncMyProfile）：拉 /auth/me 把显示名/头像回写本地。
  /// 头像按 avatar_version 比对，有新版才下载（avatar_cache 内部 bump avatarChanged 通知页面）。
  /// 挂 sync() 编排末尾，也由 WS profile_change 事件独立触发；失败静默（保留旧缓存）。
  static Future<bool> syncMyProfile() async {
    if (kIsWeb) return false;
    try {
      final d = await Api.instance.get('/auth/me');
      final u = d['user'] as Map<String, dynamic>?;
      if (u == null) return false;
      final name = '${u['display_name'] ?? u['username'] ?? ''}';
      if (name.isNotEmpty) await Api.instance.setUsername(name);
      await Api.instance.setAccount('${u['username'] ?? ''}');
      final uid = '${u['id'] ?? ''}';
      if (uid.isNotEmpty) {
        await Api.instance.setUid(uid);
        // 主题按账号隔离（老版本升级/重启免重登时也能切入本人主题）
        try {
          await ThemeConfig.instance.ensureOwner(uid);
        } catch (_) {}
      }
      final avatarState = await syncAvatarCache(u);
      if (avatarState != null) await Api.instance.setAvatar(avatarState);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 触发一次增量拉取（账户等以服务端全量覆盖保存成功后调用：
  /// 服务端已入变更流，本机镜像需 pull 合并到最新）
  static void schedulePullNow() {
    if (kIsWeb) return;
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 200), () {
      pullChanges();
    });
  }

  /// 启动/回前台同步：首次 full，后续增量 pull + 推送待发（静默）。
  /// 同步中会通知 status 监听者（「我的」页实时显示 同步中/已同步/同步失败）。
  /// 编排对齐参考 sync()：①先上传待传附件（引用先写云端，push 单据时服务端才能带上附件）
  /// ②push 本地变更（LWW 先落服务端，避免 pull 把旧值覆盖本地排队编辑的镜像）
  /// ③全量/增量拉取 ④下载在用附件本地副本 ⑤资料同步。
  static Future<void> sync({bool manual = false, String reason = 'auto'}) async {
    if (kIsWeb) return;
    if (_syncRunning) return; // 互斥：防止重叠 sync 并发跑重活导致 UI 卡死/闪退
    // reason='enter'：登录成功/冷启动进入系统时 BottomShell 触发的自动同步——
    // 无论拉取/推送/上传是否为 0 都要在日志留一条结果（全部账号生效），
    // 便于用户直接确认"登录后是否已同步、拉了多少"，不必进同步面板核对
    final isEnter = reason == 'enter';
    // 退避：服务端不可用(额度耗尽/503/超时/断网)时暂停自动同步，避免疯狂重推烧穿 D1
    // 仅拦自动触发；用户手动点同步(manual=true)可绕过，便于 D1 恢复后主动重试
    if (!manual && _syncBackoffUntil != null && DateTime.now().isBefore(_syncBackoffUntil!)) {
      _setStatus('idle');
      return;
    }
    _syncRunning = true;
    _lastSyncFailed = false;
    _setStatus('syncing');
    var pulled = 0;
    var pushed = 0;
    try {
      // ① 上传待传附件（失败不阻塞主流程，单张静默保留队列下次再传）——记录本次上传张数
      //    与 enqueue 即时上传共用 _attUploadLock，避免两路并发重复上传同一文件
      //    （否则一路成功、另一路在途遇网络抖动超时 → 日志先「成功」后「超时」，同文件重复传）
      final uploadedAttach = _attUploadLock
          ? 0
          : await (() async {
              _attUploadLock = true;
              try {
                return await uploadPendingAttachments();
              } finally {
                _attUploadLock = false;
              }
            })();
      // ② push 本地变更（内部成功后顺带拉取一次其他设备变更）
      pushed = await pushPending();
      // ②b 回收站离线操作对账（恢复/彻底删除）：只在有 pending 本地快照时才发起请求；
      //     放在 pull 前，服务端 restore 产生的变更可在本次拉取中合并。
      await reconcileTrash();
      // ③ 全量/增量拉取：未全量过、或本地库全空（数据被清但游标残留）→ 强制全量拉齐，
      // 无需用户手动干预
      final done = await isFullDone();
      final localEmpty = done ? (await LocalDb.getAllByName('items')).isEmpty : false;
      if (!done || localEmpty) {
        pulled = await fullSync();
      } else {
        pulled = await pullChanges();
      }
      // 推送 0 条时标注原因（队列空 = 离线录入已由自动同步推送；避免误读为"没推送"）
      final pendingNow = await LocalDb.getPendingChanges();
      // 仅实际有动作才记（拉/推/传附件任一 >0）——全 0 的例行同步（WS 通知/回前台触发）静默，
      // 否则"同步完成：拉取0条、推送0条"每次同步都刷屏（用户日志页大部分都是这条）。
      // 例外：登录/进入系统触发的自动同步（isEnter）无论是否 0 条都留一条日志（全部账号可查）
      if (pulled > 0 || pushed > 0 || uploadedAttach > 0) {
        appLog('sync', '${isEnter ? '登录后自动同步' : '同步'}完成：拉取 $pulled 条、推送 $pushed 条、上传附件 $uploadedAttach 张${pushed == 0 && pendingNow.isEmpty ? '（无待推变更，此前已推送）' : ''}', level: 'info');
      } else if (isEnter) {
        appLog('sync', '登录后自动同步完成：本地已是最新（拉取 0 条、推送 0 条、上传附件 0 张）', level: 'info');
      }
      // ④ 在用附件本地副本补齐（附件不走同步流；本地副本被清理后离线不可见——违背本地优先）：
      // **await 等待附件下载完，同步中的动画/状态行才消失**（完全同步之后再消失）；
      // 单张失败内部静默跳过，下次同步自动重补，不阻塞主流程
      // 注意：同步只补齐副本，**不自动清理孤儿**（对齐参考实现：孤儿由存储清理页手动
      // 扫描删除；同步自动删曾误删在用副本——"每次同步补齐后又被删"根因）
      await downloadInUseAttachments();
      // ⑤ 资料（显示名/头像版本）同步对齐参考 sync() 编排：实体+附件完成后统一 syncMyProfile
      await syncMyProfile();
      // ⑥ 主题配置随同步上传/拉取（App 不直连写数据库；Web 直连在设置页保存）
      await _syncTheme();
      // ⑥b 金额舍入随同步上传（本地有未同步修改 → 推送服务器，不直连改库；服务端广播 WS payload 其他端应用）
      await _syncRounding();
      // ⑥c AI 配置随同步拉取（本地优先：本地已配 Key 的服务商保留本地=老板自己的配置；
      // 本地空的服务商自动拿服务器值=员工/新设备同步一次即用上老板的 Key；页面不直连服务器）
      await syncAiConfig();
      // ⑦ 僵尸附件引用清理：引用目标实体不存在（识别取消残留等）→ 删引用行+对应副本文件；
      // 在用副本不清（孤儿文件仍由存储清理页扫描）——0.17.330 曾只加逻辑未挂调用点=从未执行
      await cleanupOrphanLocalAttachments();
      // ⑧ 库存镜像刷新：stocks 不在同步实体里（服务端随进/出货实时维护 stocks 表），
      // 本地镜像只在 fullSync 写一次 → 增量同步后不更新=库存页"每次点进去没数据/旧数据"（用户反馈）。
      // 每次同步完成拉一次 /stocks 写本地镜像（行数=商品×单位，量级小；失败静默保留旧镜像）
      await _syncStocksLocal();
      // ⑨ 历史 FIFO 批次账回填（0.17.525 前 App 行级写入没有维护服务端批次）：
      // 管理员设备后台分批调用，服务端游标断点续跑；每次进程只检查一次，不阻塞同步。
      unawaited(maybeBackfillFifoLedger());
    } catch (e) {
      _lastSyncFailed = true;
      final msg = _friendlyError(e);
      appLog('sync', '同步失败: ${msg.split('\n').first}', level: 'error');
      // 任一异常都不外抛（bottom_shell 无 await 调用，抛了就成 unhandled error）；
      // 但服务端不可用(读额度耗尽 503/超时/断网)需进入退避，否则 ④~⑧ 的读取失败也会持续重拉烧穿 D1
      _maybeEnterBackoff(e, msg);
    } finally {
      _syncRunning = false;
      _setStatus(_lastSyncFailed ? 'error' : 'idle');
    }
  }

  /// 历史 FIFO 批次账回填（一次性运维，可断点续跑）：
  /// 0.17.525 之前 App 行级进货/出货没有在服务端维护 stock_batches/sale_batch_uses，
  /// 导致库存金额、Web 出货成本、盘点扣批对 App 单据失真。服务端按「商品+单位」分批重放历史，
  /// 游标存服务端 schema_meta；这里由管理员设备后台循环调用直到 done。
  /// 只在 App 进程内检查一次（服务端已完成时只是一次轻量状态读取）。
  static bool _fifoBackfillChecked = false;
  static Future<void> maybeBackfillFifoLedger() async {
    if (kIsWeb || _fifoBackfillChecked) return;
    _fifoBackfillChecked = true;
    try {
      if ((await Api.instance.getRole()) != 'admin') return;
      for (var round = 0; round < 50; round++) {
        final d = await Api.instance.post('/maintenance/fifo-backfill', {'max_groups': 10});
        final processed = (d['processed'] as num?)?.toInt() ?? 0;
        final done = d['done'] == true;
        final paused = d['paused'] == true;
        if (processed > 0) {
          appLog('sync',
              '历史成本批次回填：本轮 $processed 组${done ? '（完成）' : (paused ? '，今日额度已用完' : '，后台继续')}', level: 'info');
        }
        if (done) break;
        if (paused) {
          // D1 免费额度保护：每日写入预算用完即停，次日启动自动续跑
          appLog('sync',
              '历史成本批次回填：今日额度已用完，剩余 ${d['remaining_groups'] ?? '?'} 组，明天启动继续',
              level: 'info');
          break;
        }
        if (processed <= 0) break; // 服务端异常无进展：下次启动再续跑
      }
    } catch (e) {
      appLog('sync', '历史成本批次回填未完成（下次启动续跑）: ${_friendlyError(e)}', level: 'error');
    }
  }

  /// 推送/同步遇到服务端不可用(503/额度耗尽/超时/断网) → 进入退避，暂停自动同步一段时间，
  /// 避免疯狂重推把已烧穿的 D1 额度进一步拖垮（"一直同步/卡死闪退"根因）。
  /// 退避只拦自动触发（回前台/WS/写后防抖）；用户手动点同步仍可绕过（手动调用不检查退避）。
  static void _maybeEnterBackoff(Object e, String msg) {
    final lower = msg.toLowerCase();
    final unavailable = e is TimeoutException ||
        msg.contains('503') ||
        lower.contains('service unavailable') ||
        lower.contains('额度') ||
        lower.contains('quota') ||
        lower.contains('timeout') ||
        lower.contains('timed out') ||
        lower.contains('etimedout') ||
        lower.contains('socket') ||
        lower.contains('网络') ||
        lower.contains('network');
    if (unavailable) {
      _syncBackoffUntil = DateTime.now().add(const Duration(minutes: 5));
      appLog('sync', '检测到服务端不可用，自动同步暂停 5 分钟（防烧穿 D1）', level: 'warn');
    }
  }

  /// 库存镜像刷新（同步完成调用）：拉 /stocks 写本地 + 缓存，页面秒开用最新值。
  /// 失败静默（保留旧镜像离线可看），日志不刷屏
  static Future<void> _syncStocksLocal() async {
    try {
      final d = await Api.instance.get('/stocks').timeout(const Duration(seconds: 8));
      final rows = ((d['stocks'] as List?) ?? []).cast<Map<String, dynamic>>();
      await LocalDb.putAll('stocks', rows);
      await Api.instance.setCache('/stocks', d);
    } catch (_) {}
  }

  /// 主题配置随同步上传/拉取：本地有未同步修改（dirty）→ 上传服务器并清标记；
  /// 否则拉取服务器主题应用（他端/Web 改的跨端一致）。失败静默（本地主题仍生效）。
  static Future<void> _syncTheme() async {
    try {
      if (ThemeConfig.instance.themeDirty) {
        await ThemeConfig.instance.pushTheme();
      } else {
        await ThemeConfig.instance.pullTheme();
      }
    } catch (_) {}
  }

  /// 金额舍入随同步上传：本地有未推送修改（roundingDirty）→ PUT /settings/rounding 推送并清标记。
  /// 本地优先：保存只写本地（Money.apply）+置脏，推送失败静默保留脏标记下次再推，不阻塞、不兜底；服务端广播 WS payload。
  static Future<void> _syncRounding() async {
    if (!Money.roundingDirty) return;
    try {
      await Api.instance.put('/settings/rounding', {
        'carry': Money.carry,
        'digits': Money.digits,
      });
      await Money.clearRoundingDirty();
    } catch (_) {}
  }

  /// AI 配置随同步拉取（对齐附件/商品同步语义：页面不直连，同步获取；本地优先合并）。
  /// 老板本地配好 Key 的服务商保留本地值；本地空的服务商（员工/新设备）自动用服务器值。
  /// **只在配置有变化时（其他端改了 AI 配置→本端收到）写库并记日志；无变化静默**——不刷屏。
  static Future<void> syncAiConfig() async {
    try {
      final d = await Api.instance.get('/settings/ai?include_key=1');
      final provs = (d['providers'] as List?) ?? [];
      if (provs.isEmpty) return;
      final local = await aiLoadConfig();
      final cfg = AiLocalConfig();
      final b = (d['binding'] as Map?)?.cast<String, dynamic>() ?? {};
      cfg.binding = {
        'textProviderId': '${b['textProviderId'] ?? ''}',
        'visionProviderId': '${b['visionProviderId'] ?? ''}',
        'speechProviderId': '${b['speechProviderId'] ?? ''}',
      };
      cfg.providers = provs.whereType<Map>().map((m) {
        final mm = Map<String, dynamic>.from(m);
        final id = '${mm['id'] ?? ''}';
        final prev = local.providers.where((x) => x.id == id).firstOrNull;
        return AiProvider(
          id: id,
          name: '${mm['name'] ?? ''}',
          isBuiltIn: mm['is_built_in'] == true,
          apiKey: ((prev?.apiKey ?? '').trim().isNotEmpty) ? prev!.apiKey : '${mm['api_key'] ?? ''}',
          baseUrl: '${mm['base_url'] ?? ''}',
          textModel: '${mm['text_model'] ?? ''}',
          visionModel: '${mm['vision_model'] ?? ''}',
          audioModel: '${mm['audio_model'] ?? ''}',
        );
      }).toList();
      // 变化检测：服务商数量/关键字段 + 绑定任一不同 = 其他端有变更 → 写库并记日志；相同则静默
      final sameBinding = local.binding['textProviderId'] == cfg.binding['textProviderId'] &&
          local.binding['visionProviderId'] == cfg.binding['visionProviderId'] &&
          local.binding['speechProviderId'] == cfg.binding['speechProviderId'];
      final sameProviders = cfg.providers.length == local.providers.length &&
          cfg.providers.every((p) {
            final x = local.providers.where((q) => q.id == p.id).firstOrNull;
            return x != null &&
                x.name == p.name &&
                x.baseUrl == p.baseUrl &&
                x.apiKey == p.apiKey &&
                x.textModel == p.textModel &&
                x.visionModel == p.visionModel &&
                x.audioModel == p.audioModel;
          });
      if (sameBinding && sameProviders) return; // 无变化：静默
      await aiSaveConfig(cfg);
      // 具体变更留痕（用户"日志应显示修改了什么"）：服务商增删 + 各字段 旧→新 + 绑定变化
      final diffs = <String>[];
      for (final p in cfg.providers) {
        if (!local.providers.any((q) => q.id == p.id)) diffs.add('新增服务商「${p.name}」');
      }
      for (final x in local.providers) {
        if (!cfg.providers.any((q) => q.id == x.id)) diffs.add('删除服务商「${x.name}」');
      }
      for (final p in cfg.providers) {
        final x = local.providers.where((q) => q.id == p.id).firstOrNull;
        if (x == null) continue;
        if (x.apiKey != p.apiKey) diffs.add('「${p.name}」Key 变更');
        if (x.baseUrl != p.baseUrl) diffs.add('「${p.name}」地址 ${x.baseUrl} → ${p.baseUrl}');
        if (x.textModel != p.textModel) diffs.add('「${p.name}」文字模型 ${x.textModel} → ${p.textModel}');
        if (x.visionModel != p.visionModel) diffs.add('「${p.name}」图片模型 ${x.visionModel} → ${p.visionModel}');
        if (x.audioModel != p.audioModel) diffs.add('「${p.name}」语音模型 ${x.audioModel} → ${p.audioModel}');
      }
      if (local.binding['textProviderId'] != cfg.binding['textProviderId']) {
        diffs.add('文字绑定 ${local.binding['textProviderId']} → ${cfg.binding['textProviderId']}');
      }
      if (local.binding['visionProviderId'] != cfg.binding['visionProviderId']) {
        diffs.add('图片绑定 ${local.binding['visionProviderId']} → ${cfg.binding['visionProviderId']}');
      }
      if (local.binding['speechProviderId'] != cfg.binding['speechProviderId']) {
        diffs.add('语音绑定 ${local.binding['speechProviderId']} → ${cfg.binding['speechProviderId']}');
      }
      appLog('ai', '同步 AI 配置（他端变更）：${diffs.isEmpty ? '服务商/绑定整体更新' : diffs.join('；')}');
    } catch (e) {
      appLog('ai', '同步 AI 配置失败：${e.toString().split('\n').first}', level: 'error');
    }
  }

  /// 实体类型 → 本地 store 名映射
  static String _storeOf(String entityType) {
    switch (entityType) {
      case 'client': return 'clients';
      case 'item': return 'items';
      case 'category': return 'categories';
      case 'payment_account': return 'payment_accounts';
      case 'price_group': return 'price_groups';
      case 'sale': return 'sales';
      case 'purchase': return 'purchases';
      case 'payment': return 'payments';
     // 行级商品记录（去单据化）：同 store，行自包含（client_id/happened_at/note/amount 都在行上）
      case 'sale_item': return 'sale_items';
      case 'purchase_item': return 'purchase_items';
      case 'loss_record': return 'loss_records';
      case 'stock_adjustment': return 'stock_adjustments';
      default: return '';
    }
  }

  /// 附件 key → {entity,id}（三前缀兼容，与后端 parseAttachmentKey 同款）：
  /// taozhu/images/attachments/{entity}/{id}/{file} | taozhu/attachments/... | {entity}/{id}/{file}
  /// 历史根级前缀（如 sale/s1/a.jpg）不再匹配失败导致本地副本删不掉。
  static Map<String, String>? _parseAttachmentKey(String key) {
    final m1 = RegExp(r'^taozhu/images/attachments/([a-z_]+)/([^/]+)/[^/]+$').firstMatch(key);
    if (m1 != null) return {'entity': m1.group(1)!, 'id': m1.group(2)!};
    final m2 = RegExp(r'^(?:taozhu/attachments/)?([a-z_]+)/([^/]+)/[^/]+$').firstMatch(key);
    if (m2 != null && const ['sale', 'purchase', 'payment', 'sale_item', 'purchase_item'].contains(m2.group(1))) {
      return {'entity': m2.group(1)!, 'id': m2.group(2)!};
    }
    return null;
  }

  /// 清理某实体的本地附件引用（删除单据/商品行时调用）：删本地附件引用表该实体条目 +
  /// 待上传队列同步移除（否则残留队列条目每次同步重传 → 服务器引用复活，
  /// 被 in-use 自愈再删 = "一直重复推送附件"循环）；
  /// 公共副本文件（attachments/{file}）无其他引用时删（同图被其他行共享则保留，
  /// 孤儿文件由同步扫描/「重置本地附件副本」统一清理）。
  static Future<void> cleanupLocalAttachmentsOf(String entityType, String id) async {
    try {
      final refs = await LocalDb.getAll('attachment_refs');
      final removedFiles = <String>{};
      for (final r in refs) {
        if ('${r['entity'] ?? ''}' == entityType && '${r['entity_id'] ?? ''}' == id) {
          await LocalDb.deleteOne('attachment_refs', '${r['entity']}/${r['entity_id']}/${r['file']}');
          final f = '${r['file'] ?? ''}';
          if (f.isNotEmpty) {
            removedFiles.add(f);
            // 本地待上传队列同步移除（同实体同文件）：删除该实体后其附件不得再上传复活
            await removePendingUpload(
                entity: entityType, id: id, fileName: f.split('/').last);
          }
        }
      }
      // 平铺副本（attachments/{file}，同图一份）：删引用后若该文件无其他引用 → 删本地副本
      // （此前只删引用行不删文件=删行后副本残留，同步面板"物理副本本地多"根因）
      if (removedFiles.isNotEmpty) {
        final remaining = await LocalDb.getAll('attachment_refs');
        final still = remaining.map((r) => '${r['file'] ?? ''}').toSet();
        final root = await getApplicationDocumentsDirectory();
        for (final f in removedFiles) {
          if (still.contains(f)) continue;
          try {
            final ff = File('${root.path}/attachments/$f');
            if (ff.existsSync()) await ff.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  /// 同步完成后扫描清理本地孤儿附件副本（对齐参考实现 scanFileOrphanAttachments）：
  /// 数据源=本地 attachment_refs 表（同步时 downloadInUseAttachments 已把服务器在用三元组
  /// {entity, entity_id, file} 持久化到本地）——三元组在表内 = 在用（保留），不在表 = 孤儿（删文件）。
  /// 引用表为空（未同步/拉取失败）→ 不删任何文件（宁留勿误删——没有权威数据源不动本地副本）。
  /// 只删文件不整删目录（在用判定必须文件级；整删目录会在本地镜像 id 与目录不一致时误删在用副本）。
  /// 删除前双重保险：三元组不在表 **且** basename 也不在表（防三元组某字段与下载路径不一致时误删在用）；
  /// 删除动作与保留统计写 appLog（用户日志可直接核对清理了什么）。
  static Future<void> cleanupOrphanLocalAttachments() async {
    try {
      if (kIsWeb) return;
      // 僵尸引用清理：识别/取消残留（引用表有行但目标实体在本地库不存在，如临时单 id）——
      // 先删引用行，随后下方文件扫描会把无引用的副本文件当孤儿删掉（否则"存储清理扫不到"）。
      // 仅本地库已全量同步时执行（防未同步时误删真实在用引用）。
      if (await isFullDone()) {
        try {
          final refRows0 = await LocalDb.getAll('attachment_refs');
          if (refRows0.isNotEmpty) {
            final saleLineIds = <String>{}; final purchaseLineIds = <String>{};
            for (final s in await LocalDb.getAll('sale_items')) saleLineIds.add('${s['id'] ?? ''}');
            for (final p in await LocalDb.getAll('purchase_items')) purchaseLineIds.add('${p['id'] ?? ''}');
            bool valid(String e, String i) {
              switch (e) {
                // 单据级引用豁免：识别图/凭证挂 sale|purchase|payment/{单id} 在未提交时也是合法挂载
                // （本地单尚未落库=目标不存在，但用户还在编辑/未提交）——宁留勿删，防"清理僵尸把
                // 识别图清了"（用户复现：新增商品触发同步→清理删掉未编辑完的识别图）
                case 'sale': return true;
                case 'sale_item': return saleLineIds.contains(i);
                case 'payment': return true;
                case 'purchase': return true;
                case 'purchase_item': return purchaseLineIds.contains(i);
              }
              return true; // 未知实体宁留勿删
            }
            for (final r in refRows0) {
              final e = '${r['entity'] ?? ''}';
              final i = '${r['entity_id'] ?? ''}';
              if (e.isEmpty || i.isEmpty) continue;
              if (valid(e, i)) continue;
              await LocalDb.deleteOne('attachment_refs', '${e}/${i}/${r['file'] ?? ''}');
              appLog('sync', '清理僵尸附件引用：$e/$i（${r['file'] ?? ''}）', level: 'info');
            }
          }
        } catch (_) {}
      }
      final root = await getApplicationDocumentsDirectory();
      final base = Directory('${root.path}/attachments');
      if (!base.existsSync()) return;
      // 本地附件引用表 = 在用权威（同步时 downloadInUseAttachments 已持久化服务器在用三元组）
      final refRows = await LocalDb.getAll('attachment_refs');
      if (refRows.isEmpty) return; // 表空不清理（宁留勿误删）
      final refs = refRows
          .map((r) => '${r['entity'] ?? ''}/${r['entity_id'] ?? ''}/${r['file'] ?? ''}')
          .where((f) => !f.startsWith('/') && !f.contains('//') && f.split('/').length >= 3)
          .toSet();
      final refNames = refRows
          .map((r) => '${r['file'] ?? ''}')
          .where((f) => f.isNotEmpty)
          .toSet();
      if (refs.isEmpty || refNames.isEmpty) return;
      var scanned = 0;
      var removed = 0;
      final removedList = <String>[];
      // 扫描附件公共目录 attachments/{file}（file=md5 文件名，同图一份平铺存储）：
      // basename 不在引用表 = 孤儿 → 删文件（对齐参考实现 cleaner 只删文件；宁留勿误删）。
      // 近期新增（5 分钟内）宁留勿删：识别图"写文件 → 挂引用行"之间有毫秒窗口，
      // 同步扫描恰在窗口内会把刚生成的识别图当孤儿删（用户"扫描图片时随机清理图片"）。
      await for (final f in base.list(followLinks: false)) {
        if (f is! File) continue;
        final fileName = f.uri.pathSegments.last;
        scanned++;
        if (!refNames.contains(fileName)) {
          try {
            final mod = f.statSync().modified;
            if (DateTime.now().difference(mod) < const Duration(minutes: 5)) continue;
          } catch (_) {}
          try { f.deleteSync(); removed++; removedList.add(fileName); } catch (_) {}
        }
      }
      // 仅实际删除时才记日志（无事发生静默——用户"孤儿清理日志动不动连续几条"根因：
      // 每次同步都记一条删 0 个的日志，同步被 WS/回前台频繁触发=刷屏）。
      // 被删文件全量列出不截断（用户"日志应把扫描的全部都显示而不是有限制"）
      if (removed > 0) {
        appLog('sync', '本地孤儿附件清理：引用表 ${refs.length} 条，扫描 $scanned 文件，删除 $removed 个${removedList.isEmpty ? '' : '（' + removedList.join(', ') + '）'}', level: 'info');
      }
    } catch (_) {}
  }

  /// pull 单条 apply 失败记录（持久化，UI 可追溯）：不阻塞整页游标（对齐参考 SyncErrorStore 语义）。
  static const int _maxPullErrors = 50;

  static Future<void> _recordPullError(String entityType, String id, Object e) async {
    try {
      final p = await SharedPreferences.getInstance();
      final list = p.getStringList(kPullErrorsKey) ?? [];
      list.add(jsonEncode({
        'entity_type': entityType,
        'entity_sync_id': id,
        'error': e.toString().split('\n').first,
        'ts': DateTime.now().toIso8601String(),
      }));
      if (list.length > _maxPullErrors) list.removeRange(0, list.length - _maxPullErrors);
      await p.setStringList(kPullErrorsKey, list);
    } catch (_) {}
    appLog('sync', 'pull apply 失败 $entityType/$id: ${e.toString().split('\n').first}', level: 'error');
  }

  /// 同实体后续 apply 成功 → 清除历史失败记录（对齐参考 SyncErrorStore：新 change 应用成功即 resolve）。
  static Future<void> _clearPullError(String entityType, String id) async {
    try {
      final p = await SharedPreferences.getInstance();
      final list = p.getStringList(kPullErrorsKey) ?? [];
      final kept = list.where((x) {
        try {
          final m = jsonDecode(x) as Map<String, dynamic>;
          return '${m['entity_type']}' != entityType || '${m['entity_sync_id']}' != id;
        } catch (_) {
          return true;
        }
      }).toList();
      if (kept.length != list.length) await p.setStringList(kPullErrorsKey, kept);
    } catch (_) {}
  }
}