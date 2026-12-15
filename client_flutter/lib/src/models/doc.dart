/// JSON 模型：与 `GET /api/v1/docs` 及 `GET /api/v1/docs/{id}/manifest`
/// 的服务端返回结构保持一致。
library;

/// 一个已注册的 vault（Obsidian 插件实例）。
///
/// 文档库用它把多仓库的 PDF 分开显示；请求文档列表时通过
/// `X-InkLayer-Vault` 头把服务端绑定到选中的 vault。
class VaultSummary {
  const VaultSummary({
    required this.vaultId,
    required this.name,
    required this.docCount,
    this.root,
  });

  factory VaultSummary.fromJson(Map<String, dynamic> json) {
    final root = json['root'];
    return VaultSummary(
      vaultId: _asString(json['vault_id']),
      name: _asString(json['name']),
      root: root is String && root.isNotEmpty ? root : null,
      docCount: _asInt(json['doc_count']),
    );
  }

  final String vaultId;
  final String name;
  final String? root;
  final int docCount;

  String get label {
    if (name.trim().isNotEmpty) return name.trim();
    return vaultId.length <= 8 ? vaultId : vaultId.substring(0, 8);
  }
}

/// 文档列表项（`docs[]` 中的一项）。
class DocSummary {
  const DocSummary({
    required this.docId,
    required this.path,
    required this.byteSize,
    required this.pageCount,
    required this.epoch,
    required this.inkRev,
    required this.status,
    this.vaultPath,
    this.lastSeenAt,
  });

  factory DocSummary.fromJson(Map<String, dynamic> json) {
    final vaultPath = json['vault_path'];
    return DocSummary(
      docId: _asString(json['doc_id']),
      path: _asString(json['path']),
      vaultPath: vaultPath is String && vaultPath.isNotEmpty ? vaultPath : null,
      byteSize: _asInt(json['byte_size']),
      pageCount: _asInt(json['page_count']),
      epoch: _asInt(json['epoch']),
      inkRev: _asInt(json['ink_rev']),
      status: _asString(json['status']),
      lastSeenAt: _asNullableInt(json['last_seen_at']),
    );
  }

  final String docId;
  final String path;

  /// 服务端逻辑路径（vault 相对路径）。它不代表宿主机的真实地址；
  /// 用于按仓库目录树组织资源，可与 [path] 完全不同。
  final String? vaultPath;
  final int byteSize;
  final int pageCount;
  final int epoch;
  final int inkRev;
  final String status;
  final int? lastSeenAt;

  /// 逻辑路径：优先使用服务端 vault 相对路径，便于跨宿主组织。
  String get displayPath => vaultPath ?? path;

  /// 路径最后一段，作为列表中的文件名显示。
  String get fileName {
    final parts = displayPath
        .split(RegExp(r'[\\/]'))
        .where((part) => part.isNotEmpty)
        .toList(growable: false);
    return parts.isEmpty ? path : parts.last;
  }

  /// 文件所在目录（统一使用 `/` 分隔，便于跨平台展示）。
  String get parentPath {
    final normalized = displayPath.replaceAll('\\', '/');
    final slash = normalized.lastIndexOf('/');
    if (slash <= 0) {
      return '';
    }
    return normalized.substring(0, slash);
  }

  /// 服务端状态的中文标签。
  String get statusLabel => switch (status) {
    'live' => '可用',
    'missing' => '文件缺失',
    'quarantined' => '已隔离',
    '' => '未知',
    _ => status,
  };

  /// 是否为可用状态；缺失或隔离的文档仍展示，但提示用户。
  bool get isHealthy => status.isEmpty || status == 'live';
}

/// 文档清单（manifest）中的单页几何信息。
class ManifestPage {
  const ManifestPage({
    required this.index,
    required this.width,
    required this.height,
    required this.displayWidth,
    required this.displayHeight,
    required this.cropbox,
    required this.rotation,
    required this.objectId,
  });

  factory ManifestPage.fromJson(Map<String, dynamic> json) {
    return ManifestPage(
      index: _asInt(json['index']),
      width: _asDouble(json['width']),
      height: _asDouble(json['height']),
      displayWidth: _asDouble(json['display_width']),
      displayHeight: _asDouble(json['display_height']),
      cropbox: _asDoubleList(json['cropbox']),
      rotation: _asInt(json['rotation']),
      objectId: _asString(json['object_id']),
    );
  }

  /// 1 起始的页码，与服务端公开 API 一致。
  final int index;
  final double width;
  final double height;
  final double displayWidth;
  final double displayHeight;
  final List<double> cropbox;
  final int rotation;
  final String objectId;
}

/// 文档清单，供后续阅读器渲染使用。
class DocManifest {
  const DocManifest({
    required this.docId,
    required this.path,
    required this.pageCount,
    required this.pages,
    required this.pageBoxSig,
    required this.contentHash,
    required this.epoch,
    required this.inkRev,
    required this.pdfSize,
    required this.status,
  });

  factory DocManifest.fromJson(Map<String, dynamic> json) {
    final rawPages = json['pages'];
    final pages = <ManifestPage>[];
    if (rawPages is List) {
      for (final item in rawPages) {
        if (item is Map) {
          pages.add(ManifestPage.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    final pageCount = _asInt(json['page_count']);
    return DocManifest(
      docId: _asString(json['doc_id']),
      path: _asString(json['path']),
      pageCount: pageCount > 0 ? pageCount : pages.length,
      pages: List.unmodifiable(pages),
      pageBoxSig: _asString(json['page_box_sig']),
      contentHash: _asString(json['content_hash']),
      epoch: _asInt(json['epoch']),
      inkRev: _asInt(json['ink_rev']),
      pdfSize: _asInt(json['pdf_size']),
      status: _asString(json['status']),
    );
  }

  final String docId;
  final String path;
  final int pageCount;
  final List<ManifestPage> pages;
  final String pageBoxSig;
  final String contentHash;
  final int epoch;
  final int inkRev;
  final int pdfSize;
  final String status;
}

/// 重新扫描的统计结果。
class ScanReport {
  const ScanReport({
    this.added = 0,
    this.updated = 0,
    this.skipped = 0,
    this.missing = 0,
    this.errors = const <String>[],
  });

  factory ScanReport.fromJson(Map<String, dynamic> json) {
    final rawErrors = json['errors'];
    return ScanReport(
      added: _asInt(json['added']),
      updated: _asInt(json['updated']),
      skipped: _asInt(json['skipped']),
      missing: _asInt(json['missing']),
      errors: rawErrors is List
          ? List.unmodifiable(rawErrors.map((item) => item.toString()))
          : const <String>[],
    );
  }

  final int added;
  final int updated;
  final int skipped;
  final int missing;
  final List<String> errors;

  int get total => added + updated + skipped;

  /// 扫描结果的中文摘要。
  String get summary {
    final base =
        '扫描完成：新增 $added，更新 $updated，跳过 $skipped'
        '${missing > 0 ? '，缺失 $missing' : ''}';
    if (errors.isEmpty) {
      return base;
    }
    return '$base，${errors.length} 个文件出错';
  }
}

String _asString(Object? value) {
  if (value == null) {
    return '';
  }
  return value.toString();
}

int _asInt(Object? value) {
  if (value is int) {
    return value;
  }
  if (value is num) {
    return value.toInt();
  }
  if (value is String) {
    return int.tryParse(value) ?? 0;
  }
  return 0;
}

int? _asNullableInt(Object? value) {
  if (value == null) {
    return null;
  }
  if (value is int) {
    return value;
  }
  if (value is num) {
    return value.toInt();
  }
  if (value is String) {
    return int.tryParse(value);
  }
  return null;
}

double _asDouble(Object? value) {
  if (value is double) {
    return value;
  }
  if (value is num) {
    return value.toDouble();
  }
  if (value is String) {
    return double.tryParse(value) ?? 0;
  }
  return 0;
}

List<double> _asDoubleList(Object? value) {
  if (value is List) {
    return List.unmodifiable(value.map(_asDouble));
  }
  return const <double>[];
}
