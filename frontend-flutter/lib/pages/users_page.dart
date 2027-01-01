import 'package:flutter/material.dart';
import '../api.dart';
import '../theme.dart';
import '../widgets/user_avatar.dart';
import 'router.dart';

/// 账号管理（仅老板，后端 adminOnly；店员打开会收到 403 提示）。
/// embed=true 时只渲染内容（供「成员」页 Tab 嵌入，顶部自带新增按钮行）。
class UsersPage extends StatefulWidget {
  const UsersPage({super.key, this.embed = false});
  final bool embed;
  @override
  State<UsersPage> createState() => _UsersPageState();
}

class _UsersPageState extends State<UsersPage> {
  TaozhuColors get _c => Theme.of(context).extension<TaozhuColors>()!;
  List<Map<String, dynamic>> _users = [];
  bool _loading = true;
  String _base = '';
  String _token = '';

  String _avatarUrlOf(Map<String, dynamic> u) {
    final id = '${u['id'] ?? ''}';
    final ver = u['avatar_version'] ?? 0;
    return '$_base/api/v1/auth/avatar/$id?token=${Uri.encodeQueryComponent(_token)}&v=$ver';
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final d = await Api.instance.get('/users');
      final base = await Api.instance.getBase();
      final token = await Api.instance.getTokenValue() ?? '';
      if (!mounted) return;
      setState(() {
        _users = ((d['users'] as List?) ?? []).cast<Map<String, dynamic>>();
        _base = base;
        _token = token;
        _loading = false;
      });
    } catch (e) {
      setState(() => _loading = false);
      toast(context, e.toString().replaceFirst('Exception: ', ''));
    }
  }

  Future<void> _addOrEdit([Map<String, dynamic>? u]) async {
    final usernameCtrl = TextEditingController(text: u?['username'] as String? ?? '');
    final pwdCtrl = TextEditingController();
    String role = '${u?['role'] ?? 'staff'}' == 'admin' ? 'admin' : 'staff';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(u == null ? '新增账号' : '编辑账号'),
        content: StatefulBuilder(
          builder: (ctx, setDlg) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: usernameCtrl,
                keyboardType: TextInputType.emailAddress,
                decoration: const InputDecoration(
                  labelText: '邮箱（登录账号）*',
                  hintText: 'name@example.com',
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: pwdCtrl,
                obscureText: true,
                decoration: InputDecoration(
                    labelText: u == null ? '密码 *（至少 6 位）' : '新密码（留空不改）'),
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<String>(
                initialValue: role,
                decoration: const InputDecoration(labelText: '角色'),
                items: const [
                  DropdownMenuItem(value: 'staff', child: Text('店员')),
                  DropdownMenuItem(value: 'admin', child: Text('老板')),
                ],
                onChanged: (v) => setDlg(() => role = v ?? 'staff'),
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
    final username = usernameCtrl.text.trim();
    final password = pwdCtrl.text.trim();
    if (username.isEmpty) {
      toast(context, '请填写邮箱（登录账号）');
      return;
    }
    // 新增账号登录名用邮箱（与登录页「邮箱 / 账号」一致）；编辑已有非邮箱老账号允许保留原值
    final emailRe = RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$');
    if ((u == null || username != '${u['username'] ?? ''}') && !emailRe.hasMatch(username)) {
      toast(context, '请填写正确的邮箱地址（如 name@example.com）');
      return;
    }
    if (password.isNotEmpty && password.length < 6) {
      toast(context, '密码至少 6 位');
      return;
    }
    if (u == null && password.isEmpty) {
      toast(context, '请填写密码（至少 6 位）');
      return;
    }
    try {
      if (u == null) {
        await Api.instance.post('/users', {'username': username, 'password': password, 'role': role});
      } else {
        await Api.instance.patch('/users/${u['id']}', {
          'username': username,
          if (password.isNotEmpty) 'password': password,
          'role': role,
        });
      }
      toast(context, '已保存');
      _load();
    } catch (e) {
      toast(context, e.toString().replaceFirst('Exception: ', ''));
    }
  }

  Future<void> _delete(Map<String, dynamic> u) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除账号'),
        content: Text('确定删除「${u['username']}」吗？'),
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
    try {
      await Api.instance.delete('/users/${u['id']}');
      toast(context, '已删除');
      _load();
    } catch (e) {
      toast(context, e.toString().replaceFirst('Exception: ', ''));
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = _c;
    final body = _loading
        ? const Center(child: CircularProgressIndicator())
        : RefreshIndicator(
            onRefresh: _load,
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
              children: [
                for (final u in _users)
                  Container(
                    margin: const EdgeInsets.only(bottom: 10),
                    decoration: BoxDecoration(
                      color: c.card,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: c.divider),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(14, 12, 4, 12),
                      child: Row(
                        children: [
                          UserAvatar(
                            size: 44,
                            name: '${u['display_name'] ?? u['username'] ?? ''}',
                            hasAvatar: (u['has_avatar'] == true || u['avatar'] != null) && _base.isNotEmpty,
                            url: _avatarUrlOf(u),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Flexible(
                                      child: Text('${u['display_name'] ?? u['username'] ?? ''}',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                              fontSize: 15,
                                              fontWeight: FontWeight.w600,
                                              color: c.textMain)),
                                    ),
                                    const SizedBox(width: 6),
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                                      decoration: BoxDecoration(
                                        color: (u['role'] == 'admin' ? c.primary : c.textSub).withOpacity(0.12),
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                      child: Text('${u['role'] == 'admin' ? '老板' : '店员'}',
                                          style: TextStyle(
                                              fontSize: 10,
                                              fontWeight: FontWeight.w600,
                                              color: u['role'] == 'admin' ? c.primary : c.textSub)),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 3),
                                Text('${u['username'] ?? ''}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 12, color: c.textSub)),
                              ],
                            ),
                          ),
                          IconButton(
                            tooltip: '编辑',
                            visualDensity: VisualDensity.compact,
                            icon: Icon(Icons.edit_outlined, size: 19, color: c.primary),
                            onPressed: () => _addOrEdit(u),
                          ),
                          IconButton(
                            tooltip: '删除',
                            visualDensity: VisualDensity.compact,
                            icon: Icon(Icons.delete_outline, size: 19, color: c.danger),
                            onPressed: () => _delete(u),
                          ),
                        ],
                      ),
                    ),
                  ),
                if (_users.isEmpty)
                  Padding(
                    padding: const EdgeInsets.all(32),
                    child: Center(child: Text('暂无账号', style: TextStyle(color: c.textSub))),
                  ),
              ],
            ),
          );
    if (widget.embed) {
      // 「成员」页 Tab 嵌入：标题（含人数）+ 新增按钮
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 12, 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(_loading ? '成员管理' : '成员管理（${_users.length} 人）',
                      style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: c.textMain)),
                ),
                FilledButton.tonalIcon(
                  onPressed: () => _addOrEdit(),
                  icon: const Icon(Icons.person_add_alt_1, size: 17),
                  label: const Text('新增成员'),
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                  ),
                ),
              ],
            ),
          ),
          Expanded(child: body),
        ],
      );
    }
    return Scaffold(
      appBar: AppBar(
        flexibleSpace: appBarBackground(context), // 顶部露出主题背景（无标题文字）
        actions: [
          IconButton(onPressed: () => _addOrEdit(), icon: const Icon(Icons.add)),
        ],
      ),
      body: Stack(
        children: [
          Positioned.fill(child: themePageBackground(context)),
          body,
        ],
      ),
    );
  }
}