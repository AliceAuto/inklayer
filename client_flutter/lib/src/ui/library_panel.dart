import 'dart:async';

import 'package:file_picker/file_picker.dart';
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
    this.refreshNonce = 0,
  });

  final ApiClient api;
  final ValueChanged<String> onOpenDoc;
  final String? selectedDocId;

  /// Mobile drawer close button.
  final VoidCallback? onClose;

  /// Increment to reload the document list (e.g. after a share-sheet import).
  final int refreshNonce;

  @override
  State<LibraryPanel> createState() => _LibraryPanelState();
}

class _LibraryPanelState extends State<LibraryPanel> {
  final TextEditingController _searchController = TextEditingController();

  List<DocSummary> _docs = const <DocSummary>[];
  List<VaultSummary> _vaults = const <VaultSummary>[];
  String? _vaultId;
  bool _loading = true;
  bool _scanning = false;
  bool _importing = false;
  bool _treeMode = true;
  bool _vaultInitialized = false;
  final Set<String> _collapsedFolders = <String>{};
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
      _vaultId = null;
      _vaultInitialized = false;
      _load();
      return;
    }
    if (oldWidget.refreshNonce != widget.refreshNonce) {
      _load(silent: true);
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
      var vaults = _vaults;
      try {
        vaults = await widget.api.listVaults();
      } catch (_) {
        // 旧服务端没有 vault 接口时保持“全部文档”视图。
      }
      var vaultId = _vaultId;
      if (vaultId != null &&
          vaults.isNotEmpty &&
          !vaults.any((vault) => vault.vaultId == vaultId)) {
        vaultId = null;
      }
      // Server resources are organized by vault-relative paths. Select the
      // most recently active vault on first load so the default view is the
      // resource tree, not a tree of host filesystem paths.
      if (!_vaultInitialized) {
        _vaultInitialized = true;
        if (vaultId == null && vaults.isNotEmpty) {
          vaultId = vaults.first.vaultId;
        }
      }
      final docs = await widget.api.listDocs(vaultId: vaultId);
      if (!mounted || serial != _requestSerial) {
        return;
      }
      setState(() {
        _vaults = vaults;
        _vaultId = vaultId;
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
      final report = await widget.api.scan(vaultId: _vaultId);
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

  Future<void> _importPdf() async {
    if (_importing) return;
    PlatformFile? file;
    try {
      file = await FilePicker.pickFile(
        dialogTitle: '导入 PDF',
        type: FileType.custom,
        allowedExtensions: const <String>['pdf'],
      );
    } catch (error) {
      if (mounted) _showMessage('无法打开文件选择器：$error');
      return;
    }
    if (file == null) return;
    setState(() => _importing = true);
    _showMessage('正在导入 ${file.name}…');
    try {
      final bytes = await file.readAsBytes();
      final doc = await widget.api.importPdf(
        name: file.name,
        bytes: bytes,
        vaultId: _vaultId,
      );
      await _load(silent: true);
      if (!mounted) return;
      _showMessage('已导入 ${doc.path}');
      widget.onOpenDoc(doc.docId);
    } on ApiException catch (error) {
      if (mounted) _showMessage(error.message);
    } catch (error) {
      if (mounted) _showMessage('导入失败：$error');
    } finally {
      if (mounted) setState(() => _importing = false);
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

  void _toggleTreeMode() {
    if (_vaultId == null) return;
    setState(() => _treeMode = !_treeMode);
  }

  void _handleMenuAction(_LibraryAction action) {
    switch (action) {
      case _LibraryAction.toggleView:
        _toggleTreeMode();
      case _LibraryAction.refresh:
        unawaited(_load());
      case _LibraryAction.scan:
        unawaited(_rescan());
      case _LibraryAction.close:
        widget.onClose?.call();
    }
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
            child: LayoutBuilder(
              builder: (context, constraints) {
                // Narrow drawers keep one primary action plus an overflow menu
                // so the header never drops or clips its controls.
                final dense = constraints.maxWidth < 330;
                return Row(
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
                    if (!dense) ...[
                      IconButton(
                        tooltip: _vaultId == null
                            ? '选择仓库后可按文件夹组织'
                            : (_treeMode ? '切换为平铺视图' : '切换为文件夹视图'),
                        onPressed: _vaultId == null ? null : _toggleTreeMode,
                        icon: Icon(
                          _treeMode
                              ? Icons.view_list_rounded
                              : Icons.account_tree_outlined,
                          size: 19,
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
                      IconButton(
                        tooltip: '导入 PDF',
                        onPressed: _importing ? null : _importPdf,
                        icon: _importing
                            ? SizedBox(
                                width: 15,
                                height: 15,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: scheme.primary,
                                ),
                              )
                            : const Icon(Icons.upload_file_rounded, size: 20),
                      ),
                      if (widget.onClose != null)
                        IconButton(
                          tooltip: '关闭文档库',
                          onPressed: widget.onClose,
                          icon: const Icon(Icons.close_rounded, size: 19),
                        ),
                    ] else ...[
                      IconButton(
                        tooltip: '导入 PDF',
                        onPressed: _importing ? null : _importPdf,
                        icon: _importing
                            ? SizedBox(
                                width: 15,
                                height: 15,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: scheme.primary,
                                ),
                              )
                            : const Icon(Icons.upload_file_rounded, size: 20),
                      ),
                      PopupMenuButton<_LibraryAction>(
                        tooltip: '更多操作',
                        iconSize: 20,
                        position: PopupMenuPosition.under,
                        onSelected: _handleMenuAction,
                        itemBuilder: (context) => [
                          PopupMenuItem<_LibraryAction>(
                            value: _LibraryAction.toggleView,
                            enabled: _vaultId != null,
                            child: ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: Icon(
                                _treeMode
                                    ? Icons.view_list_rounded
                                    : Icons.account_tree_outlined,
                                size: 19,
                              ),
                              title: Text(
                                _treeMode ? '平铺视图' : '文件夹视图',
                              ),
                            ),
                          ),
                          PopupMenuItem<_LibraryAction>(
                            value: _LibraryAction.refresh,
                            enabled: !_loading,
                            child: const ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: Icon(Icons.refresh_rounded, size: 19),
                              title: Text('刷新列表'),
                            ),
                          ),
                          PopupMenuItem<_LibraryAction>(
                            value: _LibraryAction.scan,
                            enabled: !_scanning,
                            child: const ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: Icon(
                                Icons.manage_search_rounded,
                                size: 20,
                              ),
                              title: Text('重新扫描'),
                            ),
                          ),
                          if (widget.onClose != null) ...[
                            const PopupMenuDivider(),
                            PopupMenuItem<_LibraryAction>(
                              value: _LibraryAction.close,
                              child: const ListTile(
                                dense: true,
                                contentPadding: EdgeInsets.zero,
                                leading: Icon(Icons.close_rounded, size: 19),
                                title: Text('关闭文档库'),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ],
                );
              },
            ),
          ),
          if (_vaults.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 2, 12, 0),
              child: Container(
                height: 36,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest.withValues(alpha: 0.45),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.folder_outlined,
                      size: 16,
                      color: scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: DropdownButtonHideUnderline(
                        child: DropdownButton<String>(
                          isExpanded: true,
                          isDense: true,
                          value: _vaultId ?? '',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurface,
                          ),
                          items: [
                            const DropdownMenuItem(
                              value: '',
                              child: Text('全部仓库'),
                            ),
                            for (final vault in _vaults)
                              DropdownMenuItem(
                                value: vault.vaultId,
                                child: Text(
                                  '${vault.label} · ${vault.docCount}',
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                          ],
                          onChanged: _loading
                              ? null
                              : (value) {
                                  setState(() {
                                    _vaultInitialized = true;
                                    _vaultId = (value == null || value.isEmpty)
                                        ? null
                                        : value;
                                    _collapsedFolders.clear();
                                  });
                                  _load();
                                },
                        ),
                      ),
                    ),
                  ],
                ),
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

    final list = _treeMode && _vaultId != null
        ? _buildTreeList(context, visible)
        : ListView.separated(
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
          );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_error != null && _docs.isNotEmpty)
          _InlineError(message: _error!, onRetry: () => _load()),
        Expanded(child: Scrollbar(child: list)),
      ],
    );
  }

  Widget _buildTreeList(BuildContext context, List<DocSummary> docs) {
    final root = _buildFolderTree(docs);
    final entries = <_TreeEntry>[];
    void walk(_FolderNode node, int depth) {
      final folders = node.folders.values.toList(growable: false)
        ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
      for (final folder in folders) {
        entries.add(_TreeEntry.folder(folder, depth));
        if (!_collapsedFolders.contains(folder.path)) {
          walk(folder, depth + 1);
        }
      }
      final files = node.docs.toList(growable: false)
        ..sort(
          (a, b) =>
              a.fileName.toLowerCase().compareTo(b.fileName.toLowerCase()),
        );
      for (final doc in files) {
        entries.add(_TreeEntry.doc(doc, depth));
      }
    }

    walk(root, 0);
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 10),
      itemCount: entries.length,
      itemBuilder: (context, index) {
        final entry = entries[index];
        final folder = entry.folder;
        if (folder != null) {
          final collapsed = _collapsedFolders.contains(folder.path);
          return Padding(
            padding: EdgeInsets.only(left: entry.depth * 14.0, bottom: 2),
            child: _FolderTile(
              name: folder.name,
              count: folder.count,
              collapsed: collapsed,
              onTap: () {
                setState(() {
                  if (!_collapsedFolders.add(folder.path)) {
                    _collapsedFolders.remove(folder.path);
                  }
                });
              },
            ),
          );
        }
        final doc = entry.doc!;
        return Padding(
          padding: EdgeInsets.only(left: entry.depth * 14.0, bottom: 2),
          child: _DocTile(
            doc: doc,
            selected: doc.docId == widget.selectedDocId,
            onTap: () => widget.onOpenDoc(doc.docId),
            showPath: false,
          ),
        );
      },
    );
  }

  _FolderNode _buildFolderTree(List<DocSummary> docs) {
    final root = _FolderNode(name: '', path: '');
    for (final doc in docs) {
      final normalized = doc.displayPath.replaceAll(RegExp(r'\\'), '/');
      final parts = normalized
          .split('/')
          .where((part) => part.isNotEmpty)
          .toList(growable: false);
      var node = root;
      var path = '';
      for (var index = 0; index < parts.length - 1; index += 1) {
        final name = parts[index];
        path = path.isEmpty ? name : '$path/$name';
        node = node.folders.putIfAbsent(
          name,
          () => _FolderNode(name: name, path: path),
        );
      }
      node.docs.add(doc);
    }
    return root;
  }

  Widget _buildFooter(ThemeData theme) {
    final scheme = theme.colorScheme;
    final filtered = _query.trim().isNotEmpty;
    final visible = _visibleDocs.length;
    return Container(
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.6)),
        ),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      child: Row(
        children: [
          Icon(
            filtered ? Icons.filter_list_rounded : Icons.folder_outlined,
            size: 14,
            color: scheme.onSurfaceVariant,
          ),
          const SizedBox(width: 6),
          Text(
            filtered ? '匹配 $visible / ${_docs.length} 个文档' : '共 ${_docs.length} 个文档',
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          const Spacer(),
          Container(
            width: 6,
            height: 6,
            margin: const EdgeInsets.only(right: 5),
            decoration: BoxDecoration(
              color: _loading ? scheme.primary : scheme.tertiary,
              shape: BoxShape.circle,
            ),
          ),
          Text(
            _loading ? '载入中…' : '已就绪',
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

class _FolderNode {
  _FolderNode({required this.name, required this.path});

  final String name;
  final String path;
  final Map<String, _FolderNode> folders = <String, _FolderNode>{};
  final List<DocSummary> docs = <DocSummary>[];

  int get count {
    var total = docs.length;
    for (final folder in folders.values) {
      total += folder.count;
    }
    return total;
  }
}

class _TreeEntry {
  const _TreeEntry._({this.folder, this.doc, required this.depth});

  factory _TreeEntry.folder(_FolderNode folder, int depth) =>
      _TreeEntry._(folder: folder, depth: depth);

  factory _TreeEntry.doc(DocSummary doc, int depth) =>
      _TreeEntry._(doc: doc, depth: depth);

  final _FolderNode? folder;
  final DocSummary? doc;
  final int depth;
}

class _FolderTile extends StatelessWidget {
  const _FolderTile({
    required this.name,
    required this.count,
    required this.collapsed,
    required this.onTap,
  });

  final String name;
  final int count;
  final bool collapsed;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
          child: Row(
            children: [
              AnimatedRotation(
                turns: collapsed ? 0 : 0.25,
                duration: const Duration(milliseconds: 120),
                child: Icon(
                  Icons.chevron_right_rounded,
                  size: 17,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: 2),
              Icon(
                collapsed ? Icons.folder_outlined : Icons.folder_open_outlined,
                size: 18,
                color: scheme.primary.withValues(alpha: 0.85),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: scheme.onSurface,
                  ),
                ),
              ),
              Text(
                '$count',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  letterSpacing: 0,
                ),
              ),
            ],
          ),
        ),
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
    this.showPath = true,
  });

  final DocSummary doc;
  final bool selected;
  final VoidCallback onTap;
  final bool showPath;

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
                      if (showPath) ...[
                        const SizedBox(height: 2),
                        Tooltip(
                          message: doc.displayPath,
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
                      ],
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

enum _LibraryAction { toggleView, refresh, scan, close }
