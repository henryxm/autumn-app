import 'package:autumn_ops/autumn_ops.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'ops_chrome.dart';

/// IP 列表状态字段语义。
enum OpsIpStatusMode {
  /// 白名单类：`forbidden` 0 启用 / 1 禁用。
  forbidden,

  /// 黑名单类：`available` 0 生效 / 1 停用（与 wall `getIps(0)` 一致）。
  available,
}

/// 启停过滤：服务端 `forbidden`/`available` 等值筛选。
enum OpsIpActiveFilter {
  all,
  active,
  inactive,
}

typedef OpsIpPageLoader = Future<OpsIpPage> Function({
  required int page,
  required int limit,
  required OpsIpActiveFilter filter,
});
typedef OpsIpToggle = Future<void> Function(String ip, {required bool enable});
typedef OpsIpAdd = Future<OpsIpUpsertResult> Function({
  String? ip,
  bool claimCurrent,
  String? clearToken,
});

/// 统一的运维 IP 列表：下拉刷新、触底静默分页、添加/认领、启用停用、删除；
/// 启停过滤在计数条右侧（文案固有宽，无「加载更多」按钮）。
class OpsIpListPanel extends StatefulWidget {
  const OpsIpListPanel({
    super.key,
    required this.title,
    required this.description,
    required this.statusMode,
    required this.loadPage,
    required this.onAdd,
    required this.onRemove,
    required this.onToggle,
    this.currentIp = '',
    this.resolveClearToken,
    this.allowClaimCurrent = true,
    this.claimCurrentHidden = false,
    this.ipInputHint = '请输入 IP 地址',
    this.requireClearTokenForCurrent = true,
    this.requireClearTokenForRemoteAdd = false,
    this.busy = false,
    this.onBusyChanged,
    this.onToast,
    this.onMembershipMayChange,
    this.header,
    this.footer,
  });

  final String title;
  final String description;
  final OpsIpStatusMode statusMode;
  final OpsIpPageLoader loadPage;
  final OpsIpAdd onAdd;
  final Future<void> Function(String ip, {String? clearToken}) onRemove;

  /// [enable]=true 表示启用（白名单取消禁用 / 黑名单设为生效）。
  final OpsIpToggle onToggle;
  final String currentIp;

  /// 删除当前访问 IP、异地/CIDR 加白等危险操作时解析清除确认令牌；返回 `null` 表示用户取消。
  final Future<String?> Function({required String reason})? resolveClearToken;
  final bool allowClaimCurrent;

  /// 为 true 时隐藏「加入当前 IP」（例如已在管理 IP 或服务端判定已在白名单）。
  final bool claimCurrentHidden;
  final String ipInputHint;
  final bool requireClearTokenForCurrent;

  /// 管理 IP：异地单 IP 或 CIDR 加白须 clearToken（认领当前 IP 除外）。
  final bool requireClearTokenForRemoteAdd;
  final bool busy;
  final ValueChanged<bool>? onBusyChanged;
  final ValueChanged<String>? onToast;

  /// 认领/添加/删除可能改变当前 IP 成员资格时回调（父页应刷新 `currentIp`）。
  final VoidCallback? onMembershipMayChange;
  final Widget? header;
  final Widget? footer;

  @override
  State<OpsIpListPanel> createState() => _OpsIpListPanelState();
}

class _OpsIpListPanelState extends State<OpsIpListPanel> {
  final _ipCtrl = TextEditingController();
  final _scroll = ScrollController();

  final List<OpsIpRow> _rows = [];
  final Set<String> _seenIps = {};
  int _page = 0;
  int _count = 0;
  bool _hasMore = true;
  bool _loading = false;
  bool _loadingMore = false;
  String? _error;
  OpsIpActiveFilter _activeFilter = OpsIpActiveFilter.all;

  static const _limit = 20;

  String get _filterActiveLabel =>
      widget.statusMode == OpsIpStatusMode.available ? '生效中' : '启用中';

  String get _filterInactiveLabel =>
      widget.statusMode == OpsIpStatusMode.available ? '已停用' : '已禁用';

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    _reload();
  }

  @override
  void dispose() {
    _scroll.removeListener(_onScroll);
    _scroll.dispose();
    _ipCtrl.dispose();
    super.dispose();
  }

  void _toast(String msg) => widget.onToast?.call(msg);

  Future<bool> _confirm(String title, String body) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('确认')),
        ],
      ),
    );
    return ok == true;
  }

  Future<void> _wrapBusy(Future<void> Function() action) async {
    if (widget.busy || _loading) return;
    widget.onBusyChanged?.call(true);
    try {
      await action();
    } catch (e) {
      _toast(OpsErrorMessage.of(e));
    } finally {
      widget.onBusyChanged?.call(false);
    }
  }

  void _onScroll() {
    if (!_hasMore || _loadingMore || _loading) return;
    if (!_scroll.hasClients) return;
    final pos = _scroll.position;
    // 距底部约一屏时预取，减少「滑到底才转圈」的顿挫
    if (pos.pixels >= pos.maxScrollExtent - 120) {
      _loadMore();
    }
  }

  void _replaceRows(List<OpsIpRow> list, {required int page, required int count, required bool hasMore}) {
    _seenIps
      ..clear()
      ..addAll(list.map((e) => e.ip));
    _rows
      ..clear()
      ..addAll(list);
    _page = page;
    _count = count;
    _hasMore = hasMore && list.isNotEmpty;
  }

  void _appendRows(List<OpsIpRow> list, {required int page, required int count, required bool hasMore}) {
    var added = 0;
    for (final row in list) {
      if (_seenIps.add(row.ip)) {
        _rows.add(row);
        added++;
      }
    }
    _page = page;
    _count = count;
    // 本页无新数据或服务端声明没有更多 → 结束
    _hasMore = hasMore && added > 0;
  }

  Future<void> _reload() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final page = await widget.loadPage(page: 1, limit: _limit, filter: _activeFilter);
      if (!mounted) return;
      setState(() {
        _replaceRows(
          page.list,
          page: page.page,
          count: page.count,
          hasMore: page.hasMore,
        );
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = OpsErrorMessage.display(e);
      });
    }
  }

  Future<void> _loadMore() async {
    if (!_hasMore || _loadingMore || _loading) return;
    setState(() => _loadingMore = true);
    try {
      final next = _page + 1;
      final page = await widget.loadPage(page: next, limit: _limit, filter: _activeFilter);
      if (!mounted) return;
      setState(() {
        _appendRows(
          page.list,
          page: page.page,
          count: page.count,
          hasMore: page.hasMore,
        );
        _loadingMore = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadingMore = false);
      _toast(OpsErrorMessage.of(e));
    }
  }

  Future<void> _setFilter(OpsIpActiveFilter filter) async {
    if (_activeFilter == filter) return;
    setState(() => _activeFilter = filter);
    await _reload();
  }

  /// 添加/认领后：强制「全部」过滤，置顶该 IP，便于启停/删除。
  Future<void> _afterUpsert(OpsIpUpsertResult result) async {
    _activeFilter = OpsIpActiveFilter.all;
    await _reload();
    if (!mounted) return;
    setState(() {
      final i = _rows.indexWhere((e) => e.ip == result.row.ip);
      if (i > 0) {
        final row = _rows.removeAt(i);
        _rows.insert(0, row);
      } else if (i < 0) {
        _rows.insert(0, result.row);
        _seenIps.add(result.row.ip);
        _count = _count + 1;
      }
    });
    _toast(result.existed ? '已存在，已定位：${result.row.ip}' : '已添加：${result.row.ip}');
  }

  String _statusLabel(OpsIpRow row) {
    switch (widget.statusMode) {
      case OpsIpStatusMode.forbidden:
        return row.isForbidden ? '已禁用' : '启用中';
      case OpsIpStatusMode.available:
        return row.isBlackActive ? '生效中' : '已停用';
    }
  }

  bool _isActive(OpsIpRow row) {
    switch (widget.statusMode) {
      case OpsIpStatusMode.forbidden:
        return !row.isForbidden;
      case OpsIpStatusMode.available:
        return row.isBlackActive;
    }
  }

  String _toggleActionLabel(OpsIpRow row) {
    final active = _isActive(row);
    if (!active) return '启用';
    return widget.statusMode == OpsIpStatusMode.available ? '停用' : '禁用';
  }

  Future<void> _toggle(OpsIpRow row) async {
    final nextEnable = !_isActive(row);
    final title = _toggleActionLabel(row);
    if (!await _confirm('$title IP', '确定$title ${row.ip}？')) return;
    await _wrapBusy(() async {
      await widget.onToggle(row.ip, enable: nextEnable);
      _toast('已$title：${row.ip}');
      await _reload();
    });
  }

  Future<void> _remove(OpsIpRow row) async {
    final needToken =
        widget.requireClearTokenForCurrent && row.ip == widget.currentIp && widget.currentIp.isNotEmpty;
    if (!await _confirm(
      '删除 IP',
      needToken ? '删除的是当前访问 IP，须提供清除确认令牌。确定删除 ${row.ip}？' : '确定删除 ${row.ip}？',
    )) {
      return;
    }
    String? token;
    if (needToken) {
      token = await widget.resolveClearToken?.call(reason: '删除当前访问 IP：${row.ip}');
      if (token == null || token.isEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _toast('已取消：需要清除确认令牌');
        });
        return;
      }
    }
    await _wrapBusy(() async {
      await widget.onRemove(row.ip, clearToken: token);
      _toast('已删除：${row.ip}');
      await _reload();
      widget.onMembershipMayChange?.call();
    });
  }

  bool get _currentIpAlreadyListed {
    final ip = widget.currentIp.trim();
    if (ip.isEmpty) return false;
    return _seenIps.contains(ip);
  }

  bool _needsClearTokenForAdd(String ip) {
    if (!widget.requireClearTokenForRemoteAdd) return false;
    final current = widget.currentIp.trim();
    return ip.contains('/') || current.isEmpty || ip != current;
  }

  Future<void> _submitManualIp() async {
    final ip = _ipCtrl.text.trim();
    final check = OpsValidators.wallIp(ip);
    if (!check.ok) {
      _toast(check.error!);
      return;
    }
    String? token;
    if (_needsClearTokenForAdd(ip)) {
      token = await widget.resolveClearToken?.call(
        reason: '添加异地/网段管理 IP：$ip，须提供清除确认令牌。',
      );
      if (token == null || token.isEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _toast('已取消：需要清除确认令牌');
        });
        return;
      }
    }
    await _wrapBusy(() async {
      final result = await widget.onAdd(ip: ip, clearToken: token);
      _ipCtrl.clear();
      await _afterUpsert(result);
      widget.onMembershipMayChange?.call();
    });
  }

  String _formatTime(int? ms) {
    if (ms == null || ms <= 0) return '';
    final d = DateTime.fromMillisecondsSinceEpoch(ms).toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
  }

  Widget _buildIpInputBar(ColorScheme scheme) {
    final radius = BorderRadius.circular(12);
    return Material(
      color: scheme.surface,
      shape: RoundedRectangleBorder(
        borderRadius: radius,
        side: BorderSide(color: scheme.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        height: 48,
        child: Row(
          children: [
            Expanded(
              child: TextField(
                controller: _ipCtrl,
                enabled: !widget.busy,
                textInputAction: TextInputAction.done,
                onSubmitted: (_) {
                  if (!widget.busy) _submitManualIp();
                },
                style: const TextStyle(fontSize: 15, height: 1.2, fontFamily: 'monospace'),
                inputFormatters: [
                  FilteringTextInputFormatter.deny(RegExp(r'\s')),
                ],
                decoration: InputDecoration(
                  hintText: widget.ipInputHint,
                  hintStyle: TextStyle(
                    color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
                    fontFamily: null,
                  ),
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  disabledBorder: InputBorder.none,
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
                ),
                keyboardType: TextInputType.text,
              ),
            ),
            Container(width: 1, height: double.infinity, color: scheme.outlineVariant),
            SizedBox(
              height: double.infinity,
              child: TextButton(
                onPressed: widget.busy ? null : _submitManualIp,
                style: TextButton.styleFrom(
                  foregroundColor: scheme.primary,
                  disabledForegroundColor: scheme.onSurface.withValues(alpha: 0.38),
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  shape: const RoundedRectangleBorder(),
                ),
                child: const Text('添加', style: TextStyle(fontWeight: FontWeight.w600)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 计数条右侧过滤：按文案固有宽横排，贴右（原「加载更多」位）。
  Widget _buildFilterTrailing(ColorScheme scheme) {
    Widget chip(String label, OpsIpActiveFilter value) {
      final selected = _activeFilter == value;
      final enabled = !widget.busy && !_loading;
      return GestureDetector(
        onTap: enabled && !selected ? () => _setFilter(value) : null,
        behavior: HitTestBehavior.opaque,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              color: !enabled
                  ? scheme.onSurface.withValues(alpha: 0.38)
                  : selected
                      ? scheme.primary
                      : scheme.onSurfaceVariant,
            ),
          ),
        ),
      );
    }

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        chip('全部', OpsIpActiveFilter.all),
        chip(_filterActiveLabel, OpsIpActiveFilter.active),
        chip(_filterInactiveLabel, OpsIpActiveFilter.inactive),
      ],
    );
  }

  Widget _buildCountBar(ColorScheme scheme) {
    return OpsCountChipBar(
      loaded: _rows.length,
      total: _count,
      emptyLabel: '暂无记录',
      trailing: _buildFilterTrailing(scheme),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final showClaimCurrent = widget.allowClaimCurrent &&
        widget.currentIp.isNotEmpty &&
        !widget.claimCurrentHidden &&
        !_currentIpAlreadyListed;

    return RefreshIndicator(
      onRefresh: _reload,
      child: ListView(
        controller: _scroll,
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
        children: [
          if (widget.header != null) ...[
            widget.header!,
            const SizedBox(height: 12),
          ],
          Text(
            widget.title,
            style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 4),
          Text(
            widget.description,
            style: TextStyle(fontSize: 13, height: 1.4, color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: 12),
          _buildIpInputBar(scheme),
          if (showClaimCurrent) ...[
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton.tonalIcon(
                onPressed: widget.busy
                    ? null
                    : () => _wrapBusy(() async {
                          final result = await widget.onAdd(claimCurrent: true);
                          await _afterUpsert(result);
                          widget.onMembershipMayChange?.call();
                        }),
                icon: const Icon(Icons.my_location, size: 18),
                label: Text('加入当前 IP（${widget.currentIp}）'),
              ),
            ),
          ],
          const SizedBox(height: 12),
          _buildCountBar(scheme),
          const SizedBox(height: 8),
          if (_loading && _rows.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 40),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (_error != null && _rows.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 24),
              child: Column(
                children: [
                  Text('加载失败：$_error', textAlign: TextAlign.center),
                  const SizedBox(height: 8),
                  OutlinedButton(onPressed: _reload, child: const Text('重试')),
                ],
              ),
            )
          else if (_rows.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 36),
              child: Center(
                child: Text(
                  widget.allowClaimCurrent ? '暂无 IP，可添加或「加入当前 IP」' : '暂无 IP，请在上方输入后添加',
                  style: TextStyle(color: scheme.onSurfaceVariant),
                ),
              ),
            )
          else
            ..._rows.map(_buildRow),
          if (_loadingMore)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 16),
              child: Center(
                child: SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            )
          else if (_rows.isNotEmpty && !_hasMore)
            Padding(
              padding: const EdgeInsets.fromLTRB(0, 8, 0, 4),
              child: Center(
                child: Text(
                  '已全部加载',
                  style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant.withValues(alpha: 0.8)),
                ),
              ),
            ),
          if (widget.footer != null) ...[
            const SizedBox(height: 16),
            widget.footer!,
          ],
        ],
      ),
    );
  }

  Widget _buildRow(OpsIpRow row) {
    final scheme = Theme.of(context).colorScheme;
    final active = _isActive(row);
    final isCurrent = widget.currentIp.isNotEmpty && row.ip == widget.currentIp;
    final time = _formatTime(row.createTimeMs);
    final detailParts = <String>[
      if ((row.tag ?? '').trim().isNotEmpty) row.tag!.trim(),
      if ((row.description ?? '').trim().isNotEmpty) row.description!.trim(),
    ];
    final detail = detailParts.isEmpty ? null : detailParts.join(' · ');
    final toggleLabel = _toggleActionLabel(row);
    Widget iconBtn({
      required String tooltip,
      required IconData icon,
      required Color color,
      required VoidCallback? onPressed,
    }) {
      return SizedBox(
        width: OpsRuleRowChrome.actionSlotWidth,
        height: OpsRuleRowChrome.actionSlotWidth,
        child: IconButton(
          tooltip: tooltip,
          onPressed: onPressed,
          padding: EdgeInsets.zero,
          alignment: Alignment.center,
          style: IconButton.styleFrom(
            padding: EdgeInsets.zero,
            minimumSize: const Size(
              OpsRuleRowChrome.actionSlotWidth,
              OpsRuleRowChrome.actionSlotWidth,
            ),
            maximumSize: const Size(
              OpsRuleRowChrome.actionSlotWidth,
              OpsRuleRowChrome.actionSlotWidth,
            ),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            visualDensity: VisualDensity.compact,
          ),
          icon: Icon(icon, size: OpsRuleRowChrome.actionIconSize, color: color),
        ),
      );
    }

    return OpsRuleRowChrome(
      title: row.ip,
      detail: detail,
      dateLine: time.isEmpty ? null : time,
      active: active,
      statusLabel: _statusLabel(row),
      titleMonospace: true,
      highlightedBorder: isCurrent,
      meta: [
        if (isCurrent) const OpsMetaChip(label: '本机'),
      ],
      // 启停在 IP 行与胶囊垂直居中；删除在同列下方
      primaryAction: iconBtn(
        tooltip: toggleLabel,
        icon: active ? Icons.pause_circle_outline : Icons.play_circle_outline,
        color: scheme.onSurfaceVariant,
        onPressed: widget.busy ? null : () => _toggle(row),
      ),
      trailingAction: iconBtn(
        tooltip: '删除',
        icon: Icons.delete_outline,
        color: scheme.error.withValues(alpha: 0.85),
        onPressed: widget.busy ? null : () => _remove(row),
      ),
    );
  }
}
