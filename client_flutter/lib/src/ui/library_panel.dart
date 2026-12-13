import 'package:material_ui/material_ui.dart';

import '../api/api_client.dart';
import '../models/doc.dart';
import 'format.dart';

/// 文档库侧栏：搜索、刷新、重新扫描以及文档选择。
///
/// 面板本身不决定宽度，由 [AppShell] 根据窗口宽度放入侧栏或抽屉。
class LibraryPanel extends StatefulWidget {
  const LibraryPanel({
    super.key,
    required this.api,
    required this.onOpenDoc,
    this.selectedDocId,
    this.onClose,
  });

  final ApiClient api;
  final ValueChanged<String> onOpenDoc;
  final String? selectedDocId;

  /// 移动端抽屉中显示关闭按钮。
  final VoidCallback? onClose;

  @override
  State<LibraryPanel> createState() => _LibraryPanelState();
}

class _LibraryPanelState extends State<LibraryPanel> {
  final TextEditingController _searchController = TextEditingController();

  List<DocSummary> _docs = const <DocSummary>[];
  bool _loading = true;
  bool _scanning = false;
  String? _error;
  String _query = '';
  int _requestSerial = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(LibraryPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.api, widget.api)) {
      _load();
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  List<DocSummary> get _visibleDocs {
    final query = _query.trim().toLowerCase();
    if (query.isEmpty) {
      return _docs;
    }
    return _docs
        .where(
          (doc) =>
              doc.fileName.toLowerCase().contains(query) ||
              doc.path.toLowerCase().contains(query),
        )
        .toList(growable: false);
  }

  Future<void> _load({bool silent = false}) async {
    final serial = ++_requestSerial;
    if (!silent && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final docs = await widget.api.listDocs();
      if (!mounted || serial != _requestSerial) {
        return;
      }
      setState(() {
        _docs = docs;
        _loading = false;
        _error = null;
      });
    } on ApiException catch (error) {
      if (!mounted || serial != _requestSerial) {
        return;
      }
      setState(() {
        _loading = false;
        _error = error.message;
      });
    } catch (error) {
      if (!mounted || serial != _requestSerial) {
        return;
      }
      setState(() {
        _loading = false;
        _error = '加载文档失败：$error';
      });
    }
  }

  Future<void> _rescan() async {
    if (_scanning) {
      return;
    }
    setState(() => _scanning = true);
    try {
      final report = await widget.api.scan();
      await _load(silent: true);
      if (!mounted) {
        return;
      }
      _showScanResult(report);
    } on ApiException catch (error) {
      if (mounted) {
        _showMessage(error.message);
      }
    } catch (error) {
      if (mounted) {
        _showMessage('重新扫描失败：$error');
      }
    } finally {
      if (mounted) {
        setState(() => _scanning = false);
      }
    }
  }

  void _showMessage(String message) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) {
      return;
    }
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(message)));
  }

  void _showScanResult(ScanReport report) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) {
      return;
    }
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(report.summary),
        action: report.errors.isEmpty
            ? null
            : SnackBarAction(
                label: '详情',
                onPressed: () => _showScanErrors(report.errors),
              ),
      ),
    );
  }

  Future<void> _showScanErrors(List<String> errors) async {
    if (!mounted) {
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        final theme = Theme.of(dialogContext);
        return AlertDialog(
          title: const Text('扫描时出错的文件'),
          content: SizedBox(
            width: 420,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 320),
              child: Scrollbar(
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: errors.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 6),
                  itemBuilder: (context, index) {
                    return Text(
                      errors[index],
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                        height: 1.4,
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('关闭'),
            ),
          ],
        );
      },
    );
  }

  void _clearSearch() {
    _searchController.clear();
    setState(() => _query = '');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return ColoredBox(
      color: scheme.surface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 8, 4),
            child: Row(
              children: [
                Expanded(
                  child: Row(
                    children: [
                      Text('文档库', style: theme.textTheme.titleMedium),
                      const SizedBox(width: 8),
                      _CountBadge(
                        count: _visibleDocs.length,
                        total: _docs.length,
                        filtered: _query.trim().isNotEmpty,
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '刷新列表',
                  onPressed: _loading ? null : () => _load(),
                  icon: _loading && _docs.isNotEmpty
                      ? SizedBox(
                          width: 15,
                          height: 15,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: scheme.primary,
                          ),
                        )
                      : const Icon(Icons.refresh_rounded, size: 19),
                ),
                IconButton(
                  tooltip: '重新扫描',
                  onPressed: _scanning ? null : _rescan,
                  icon: _scanning
                      ? SizedBox(
                          width: 15,
                          height: 15,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: scheme.primary,
                          ),
                        )
                      : const Icon(Icons.manage_search_rounded, size: 20),
                ),
                if (widget.onClose != null)
                  IconButton(
                    tooltip: '关闭文档库',
                    onPressed: widget.onClose,
                    icon: const Icon(Icons.close_rounded, size: 19),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
            child: TextField(
              controller: _searchController,
              onChanged: (value) => setState(() => _query = value),
              textInputAction: TextInputAction.search,
              style: theme.textTheme.bodyMedium,
              decoration: InputDecoration(
                hintText: '搜索文件名或路径',
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 10,
                ),
                prefixIcon: const Icon(Icons.search_rounded, size: 18),
                prefixIconConstraints: const BoxConstraints(
                  minWidth: 34,
                  minHeight: 34,
                ),
                suffixIcon: _query.isEmpty
                    ? null
                    : IconButton(
                        tooltip: '清除搜索',
                        onPressed: _clearSearch,
                        iconSize: 16,
                        icon: const Icon(Icons.close_rounded),
                      ),
                suffixIconConstraints: const BoxConstraints(
                  minWidth: 34,
                  minHeight: 34,
                ),
              ),
            ),
          ),
          Divider(
            height: 1,
            color: scheme.outlineVariant.withValues(alpha: 0.6),
          ),
          Expanded(child: _buildBody(context)),
          if (_docs.isNotEmpty) _buildFooter(theme),
        ],
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    if (_loading && _docs.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2.2),
            ),
            const SizedBox(height: 12),
            Text(
              '正在载入文档…',
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
    }

    if (_error != null && _docs.isEmpty) {
      return _StateMessage(
        icon: Icons.cloud_off_outlined,
        title: '无法加载文档库',
        message: _error!,
        action: OutlinedButton.icon(
          onPressed: () => _load(),
          icon: const Icon(Icons.refresh_rounded, size: 16),
          label: const Text('重试'),
        ),
      );
    }

    if (_docs.isEmpty) {
      return _StateMessage(
        icon: Icons.picture_as_pdf_outlined,
        title: '文档库还是空的',
        message: '把 PDF 放入服务端监听目录，然后点击右上角的“重新扫描”。',
        action: OutlinedButton.icon(
          onPressed: _scanning ? null : _rescan,
          icon: const Icon(Icons.manage_search_rounded, size: 17),
          label: Text(_scanning ? '正在扫描…' : '重新扫描'),
        ),
      );
    }

    final visible = _visibleDocs;
    if (visible.isEmpty) {
      return _StateMessage(
        icon: Icons.search_off_rounded,
        title: '没有匹配的文档',
        message: '没有找到包含“${_query.trim()}”的文件，试试其他关键词。',
        action: TextButton(onPressed: _clearSearch, child: const Text('清除搜索')),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_error != null && _docs.isNotEmpty)
          _InlineError(message: _error!, onRetry: () => _load()),
        Expanded(
          child: Scrollbar(
            child: ListView.separated(
              padding: const EdgeInsets.fromLTRB(8, 8, 8, 10),
              itemCount: visible.length,
              separatorBuilder: (_, _) => const SizedBox(height: 2),
              itemBuilder: (context, index) {
                final doc = visible[index];
                return _DocTile(
                  doc: doc,
                  selected: doc.docId == widget.selectedDocId,
                  onTap: () => widget.onOpenDoc(doc.docId),
                );
              },
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildFooter(ThemeData theme) {
    final scheme = theme.colorScheme;
    return Container(
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.6)),
        ),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      child: Row(
        children: [
          Icon(Icons.folder_outlined, size: 14, color: scheme.onSurfaceVariant),
          const SizedBox(width: 6),
          Text(
            '共 ${_docs.length} 个文档',
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          const Spacer(),
          Text(
            _loading ? '同步中…' : '已同步',
            style: theme.textTheme.labelSmall?.copyWith(
              color: scheme.onSurfaceVariant.withValues(alpha: 0.8),
              fontWeight: FontWeight.w500,
              letterSpacing: 0,
            ),
          ),
        ],
      ),
    );
  }
}

class _CountBadge extends StatelessWidget {
  const _CountBadge({
    required this.count,
    required this.total,
    required this.filtered,
  });

  final int count;
  final int total;
  final bool filtered;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final label = filtered ? '$count/$total' : '$total';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1.5),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.7)),
      ),
      child: Text(
        label,
        style: theme.textTheme.labelSmall?.copyWith(
          color: scheme.onSurfaceVariant,
          letterSpacing: 0,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}

class _DocTile extends StatelessWidget {
  const _DocTile({
    required this.doc,
    required this.selected,
    required this.onTap,
  });

  final DocSummary doc;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;

    final background = selected
        ? scheme.primaryContainer.withValues(alpha: isDark ? 0.55 : 0.65)
        : Colors.transparent;
    final borderColor = selected
        ? scheme.primary.withValues(alpha: 0.42)
        : Colors.transparent;

    return Semantics(
      selected: selected,
      button: true,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(10),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            curve: Curves.easeOut,
            padding: const EdgeInsets.fromLTRB(9, 9, 8, 9),
            decoration: BoxDecoration(
              color: background,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: borderColor),
            ),
            child: Row(
              children: [
                Container(
                  width: 36,
                  height: 38,
                  decoration: BoxDecoration(
                    color: selected
                        ? scheme.primary.withValues(alpha: 0.14)
                        : scheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(9),
                    border: Border.all(
                      color: selected
                          ? scheme.primary.withValues(alpha: 0.32)
                          : scheme.outlineVariant.withValues(alpha: 0.7),
                    ),
                  ),
                  child: Icon(
                    Icons.picture_as_pdf_outlined,
                    size: 19,
                    color: selected ? scheme.primary : scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        doc.fileName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                          color: scheme.onSurface,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Tooltip(
                        message: doc.path,
                        child: Text(
                          doc.parentPath.isEmpty ? '根目录' : doc.parentPath,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                            fontSize: 11,
                          ),
                        ),
                      ),
                      const SizedBox(height: 5),
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              '${doc.pageCount} 页 · ${formatByteSize(doc.byteSize)}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: scheme.onSurfaceVariant.withValues(
                                  alpha: 0.9,
                                ),
                                letterSpacing: 0,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          _StatusChip(
                            status: doc.status,
                            label: doc.statusLabel,
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 4),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 17,
                  color: scheme.onSurfaceVariant.withValues(
                    alpha: selected ? 0.8 : 0.42,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.status, required this.label});

  final String status;
  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;

    final color = switch (status) {
      'missing' => isDark ? const Color(0xFFE0B066) : const Color(0xFF96631C),
      'quarantined' => scheme.error,
      _ => isDark ? const Color(0xFF8BCFAB) : const Color(0xFF2F6A4F),
    };

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.32)),
      ),
      child: Text(
        label,
        style: theme.textTheme.labelSmall?.copyWith(
          color: color,
          fontSize: 10,
          letterSpacing: 0,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

class _StateMessage extends StatelessWidget {
  const _StateMessage({
    required this.icon,
    required this.title,
    required this.message,
    this.action,
  });

  final IconData icon;
  final String title;
  final String message;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 48,
              height: 48,
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(13),
                border: Border.all(
                  color: scheme.outlineVariant.withValues(alpha: 0.8),
                ),
              ),
              child: Icon(icon, size: 23, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 13),
            Text(
              title,
              textAlign: TextAlign.center,
              style: theme.textTheme.titleSmall,
            ),
            const SizedBox(height: 5),
            Text(
              message,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
                height: 1.45,
              ),
            ),
            if (action != null) ...[const SizedBox(height: 14), action!],
          ],
        ),
      ),
    );
  }
}

class _InlineError extends StatelessWidget {
  const _InlineError({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return Container(
      margin: const EdgeInsets.fromLTRB(10, 8, 10, 2),
      padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
      decoration: BoxDecoration(
        color: scheme.errorContainer.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: scheme.error.withValues(alpha: 0.24)),
      ),
      child: Row(
        children: [
          Icon(
            Icons.error_outline_rounded,
            size: 15,
            color: scheme.onErrorContainer,
          ),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              message,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onErrorContainer,
                height: 1.35,
              ),
            ),
          ),
          TextButton(
            onPressed: onRetry,
            style: TextButton.styleFrom(
              foregroundColor: scheme.onErrorContainer,
              minimumSize: const Size(0, 28),
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
            child: const Text('重试'),
          ),
        ],
      ),
    );
  }
}
