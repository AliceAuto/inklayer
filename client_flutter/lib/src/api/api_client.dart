import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../models/doc.dart';

/// 面向用户展示的 API 错误，[message] 为中文提示。
class ApiException implements Exception {
  const ApiException(this.message, {this.statusCode, this.code});

  final String message;
  final int? statusCode;
  final String? code;

  @override
  String toString() => message;
}

/// Document created by a managed PDF import.
class ImportedDoc {
  const ImportedDoc({
    required this.docId,
    required this.path,
    required this.pageCount,
  });

  final String docId;
  final String path;
  final int pageCount;
}

/// One explicit edit-session lease returned by the engine.
class EditSession {
  const EditSession({
    required this.sessionId,
    required this.docId,
    required this.epoch,
    required this.inkRev,
    required this.leaseMs,
    required this.stateVector,
  });

  final String sessionId;
  final String docId;
  final int epoch;
  final int inkRev;
  final int leaseMs;
  final String stateVector;
}

class EditSessionEnd {
  const EditSessionEnd({
    required this.sessionId,
    required this.docId,
    required this.flushed,
    this.epoch,
    this.inkRev,
  });

  final String sessionId;
  final String docId;
  final bool flushed;
  final int? epoch;
  final int? inkRev;
}

/// Vessel PDF HTTP 客户端。
///
/// 所有请求自动携带 Bearer 令牌，并将网络、超时与非 2xx 响应统一转换为
/// [ApiException]，便于界面直接显示中文错误。
class ApiClient {
  ApiClient({
    required String baseUrl,
    required String token,
    http.Client? httpClient,
    this.timeout = defaultTimeout,
  }) : baseUrl = normalizeBaseUrl(baseUrl),
       token = token.trim(),
       _http = httpClient ?? http.Client() {
    final uri = Uri.tryParse(this.baseUrl);
    if (uri == null ||
        !uri.hasScheme ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      throw ArgumentError.value(
        baseUrl,
        'baseUrl',
        '服务端地址必须是完整的 http:// 或 https:// 地址',
      );
    }
  }

  static const String defaultBaseUrl = 'http://127.0.0.1:7801';
  static const Duration defaultTimeout = Duration(seconds: 15);
  static const Duration _manifestTimeout = Duration(seconds: 60);
  static const Duration _scanTimeout = Duration(seconds: 120);

  final String baseUrl;
  final String token;
  final Duration timeout;
  final http.Client _http;

  /// 去除首尾空白与末尾斜杠；为空时回退到本机默认地址。
  static String normalizeBaseUrl(String raw) {
    var url = raw.trim();
    if (url.isEmpty) {
      return defaultBaseUrl;
    }
    while (url.endsWith('/')) {
      url = url.substring(0, url.length - 1);
    }
    return url.isEmpty ? defaultBaseUrl : url;
  }

  Map<String, String> get _headers => {
    'Accept': 'application/json',
    if (token.isNotEmpty) 'Authorization': 'Bearer $token',
  };

  Map<String, String> _headersForVault(String? vaultId, {bool json = false}) =>
      {
        ..._headers,
        if (json) 'Content-Type': 'application/json',
        if (vaultId != null && vaultId.isNotEmpty) 'X-InkLayer-Vault': vaultId,
      };

  Uri _uri(String path, [Map<String, String>? query]) {
    final base = Uri.parse('$baseUrl$path');
    if (query == null || query.isEmpty) {
      return base;
    }
    return base.replace(queryParameters: query);
  }

  /// 检查令牌与服务端可用性（只取一条文档）。
  Future<void> validate() async {
    final response = await _send(
      () => _http.get(
        _uri('/api/v1/docs', const {'limit': '1'}),
        headers: _headers,
      ),
      action: '验证连接',
    );
    _decodeJson(response, action: '验证连接');
  }

  /// 拉取服务端已注册的 vault 列表（Obsidian 插件实例）。
  Future<List<VaultSummary>> listVaults() async {
    final response = await _send(
      () => _http.get(_uri('/api/v1/vaults'), headers: _headers),
      action: '加载仓库列表',
    );
    final decoded = _decodeJson(response, action: '加载仓库列表');
    final map = _asMap(decoded, action: '加载仓库列表');
    final raw = map['vaults'];
    if (raw is! List) {
      return const <VaultSummary>[];
    }
    final vaults = <VaultSummary>[];
    for (final item in raw) {
      if (item is Map) {
        vaults.add(VaultSummary.fromJson(Map<String, dynamic>.from(item)));
      }
    }
    return List.unmodifiable(vaults);
  }

  /// 拉取文档列表，[limit] 会被限制在 1..200。
  ///
  /// [vaultId] 非空时只返回绑定到该 vault 的文档。
  Future<List<DocSummary>> listDocs({int limit = 200, String? vaultId}) async {
    final capped = limit < 1 ? 1 : (limit > 200 ? 200 : limit);
    final response = await _send(
      () => _http.get(
        _uri('/api/v1/docs', {'limit': '$capped'}),
        headers: _headersForVault(vaultId),
      ),
      action: '加载文档列表',
    );
    final decoded = _decodeJson(response, action: '加载文档列表');
    final map = _asMap(decoded, action: '加载文档列表');
    final rawDocs = map['docs'];
    if (rawDocs is! List) {
      throw const ApiException('加载文档列表失败：服务端返回的数据格式不正确。');
    }
    final docs = <DocSummary>[];
    for (final item in rawDocs) {
      if (item is Map) {
        docs.add(DocSummary.fromJson(Map<String, dynamic>.from(item)));
      }
    }
    return List.unmodifiable(docs);
  }

  /// 触发服务端重新扫描监听目录；[vaultId] 非空时只扫描该 vault 根目录。
  Future<ScanReport> scan({String? vaultId}) async {
    final response = await _send(
      () => _http.post(
        _uri('/api/v1/docs/scan'),
        headers: _headersForVault(vaultId),
      ),
      action: '重新扫描',
      timeoutOverride: _scanTimeout,
    );
    final decoded = _decodeJson(response, action: '重新扫描');
    return ScanReport.fromJson(_asMap(decoded, action: '重新扫描'));
  }

  /// Import a PDF from the device into managed storage.
  ///
  /// Uses the resumable chunked upload API so large PDFs never have to fit in
  /// one request. [onProgress] receives 0..1 after each accepted chunk.
  Future<ImportedDoc> importPdf({
    required String name,
    required Uint8List bytes,
    String? vaultId,
    bool replace = false,
    void Function(double progress)? onProgress,
  }) async {
    if (bytes.isEmpty) {
      throw const ApiException('所选 PDF 为空，无法导入。');
    }
    final fileName = name.trim().isEmpty ? 'document.pdf' : name.trim();
    String? uploadId;
    try {
      final initResponse = await _send(
        () => _http.post(
          _uri('/api/v1/uploads'),
          headers: _headersForVault(vaultId, json: true),
          body: jsonEncode(<String, Object?>{
            'name': fileName,
            'total_bytes': bytes.length,
            'replace': replace,
          }),
        ),
        action: '初始化导入',
        timeoutOverride: const Duration(seconds: 30),
      );
      final initMap = _asMap(
        _decodeJson(initResponse, action: '初始化导入'),
        action: '初始化导入',
      );
      uploadId = _asString(initMap['upload_id']);
      if (uploadId.isEmpty) {
        throw const ApiException('导入失败：服务端没有返回上传 ID。');
      }
      final reportedChunk = _asInt(initMap['chunk_size']);
      final chunkSize = reportedChunk <= 0
          ? 4 * 1024 * 1024
          : math.min(reportedChunk, 16 * 1024 * 1024);
      var offset = 0;
      while (offset < bytes.length) {
        final end = math.min(offset + chunkSize, bytes.length);
        final chunk = Uint8List.sublistView(bytes, offset, end);
        final response = await _send(
          () => _http.put(
            _uri('/api/v1/uploads/$uploadId/chunk', <String, String>{
              'offset': '$offset',
            }),
            headers: <String, String>{
              ..._headers,
              'Content-Type': 'application/pdf',
            },
            body: chunk,
          ),
          action: '上传 PDF',
          timeoutOverride: const Duration(minutes: 2),
        );
        _decodeJson(response, action: '上传 PDF');
        offset = end;
        onProgress?.call(offset / bytes.length);
      }
      final completeResponse = await _send(
        () => _http.post(
          _uri('/api/v1/uploads/$uploadId/complete'),
          headers: _headers,
        ),
        action: '完成导入',
        timeoutOverride: const Duration(minutes: 2),
      );
      final map = _asMap(
        _decodeJson(completeResponse, action: '完成导入'),
        action: '完成导入',
      );
      final docId = _asString(map['doc_id']);
      if (docId.isEmpty) {
        throw const ApiException('导入完成，但服务端没有返回文档 ID。');
      }
      return ImportedDoc(
        docId: docId,
        path: _asString(map['path']),
        pageCount: _asInt(map['page_count']),
      );
    } on ApiException {
      await _abortImport(uploadId);
      rethrow;
    } catch (error) {
      await _abortImport(uploadId);
      throw ApiException('导入 PDF 失败：$error');
    }
  }

  Future<void> _abortImport(String? uploadId) async {
    if (uploadId == null || uploadId.isEmpty) return;
    try {
      await _http
          .delete(
            _uri('/api/v1/uploads/${Uri.encodeComponent(uploadId)}'),
            headers: _headers,
          )
          .timeout(const Duration(seconds: 5));
    } catch (_) {
      // Best-effort cleanup; the server also expires abandoned uploads.
    }
  }

  /// 获取文档清单（页几何信息）。
  Future<DocManifest> manifest(String docId) async {
    final id = docId.trim();
    if (id.isEmpty) {
      throw const ApiException('文档 ID 为空，无法打开清单。');
    }
    final response = await _send(
      () => _http.get(
        _uri('/api/v1/docs/${Uri.encodeComponent(id)}/manifest'),
        headers: _headers,
      ),
      action: '加载文档清单',
      timeoutOverride: _manifestTimeout,
    );
    final decoded = _decodeJson(response, action: '加载文档清单');
    return DocManifest.fromJson(_asMap(decoded, action: '加载文档清单'));
  }

  /// Render one page (including baked ink) to PNG bytes.
  ///
  /// [crop] is `[x, y, width, height]` in canonical PDF points. The server
  /// flushes pending ink first, so the result matches what has been committed
  /// to the PDF.
  Future<Uint8List> pagePng({
    required String docId,
    required int page,
    required List<double> crop,
    double scale = 2.0,
    bool transparent = true,
    bool includeInk = true,
    bool annotations = true,
  }) async {
    if (crop.length != 4 || crop[2] <= 0 || crop[3] <= 0) {
      throw const ApiException('导出区域无效。');
    }
    final response = await _send(
      () => _http.get(
        _uri('/api/v1/docs/${Uri.encodeComponent(docId)}/crop', {
          'page': '$page',
          'rect': crop.map((value) => value.toStringAsFixed(3)).join(','),
          'scale': scale.toStringAsFixed(2),
          'format': 'png',
          'ink': includeInk ? '1' : '0',
          'annotations': annotations ? '1' : '0',
          'bg': transparent ? 'transparent' : 'white',
        }),
        headers: _headers,
      ),
      action: '导出页面 PNG',
      timeoutOverride: const Duration(seconds: 60),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final payload = _errorPayload(response);
      throw ApiException(
        _statusMessage(response.statusCode, '导出页面 PNG', payload.message),
        statusCode: response.statusCode,
        code: payload.code,
      );
    }
    return response.bodyBytes;
  }

  /// Ask the server control plane to open a document on another device.
  ///
  /// This is used by a local `vesselpdf://...&target=android` link: the link
  /// is resolved locally, but the actual wake-up is relayed through the server.
  Future<({String requestId, int delivered, bool queued})> controlOpen({
    required String docId,
    required int page,
    required String target,
    String intent = 'edit',
    String source = 'link',
  }) async {
    final response = await _send(
      () => _http.post(
        _uri('/api/v1/control/open'),
        headers: <String, String>{
          ..._headers,
          'Content-Type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{
          'doc_id': docId,
          'page': page,
          'target': target,
          'intent': intent,
          'source': source,
        }),
      ),
      action: '发送跨设备打开请求',
    );
    final map = _asMap(
      _decodeJson(response, action: '发送跨设备打开请求'),
      action: '发送跨设备打开请求',
    );
    return (
      requestId: _asString(map['request_id']),
      delivered: _asInt(map['delivered']),
      queued: map['queued'] == true,
    );
  }

  /// Follow a signed `/edit` capability link.
  ///
  /// The target server is taken from the link. No bearer token is sent to an
  /// unknown origin; the signature itself authorizes this one control request.
  Future<void> followSignedEditLink({
    required String server,
    required String docId,
    required int page,
    required String target,
    required String intent,
    required int expiresAt,
    required String signature,
  }) async {
    final base = server.trim().replaceAll(RegExp(r'/+$'), '');
    final parsed = Uri.tryParse(base);
    if (parsed == null ||
        !parsed.hasScheme ||
        (parsed.scheme != 'http' && parsed.scheme != 'https') ||
        parsed.host.isEmpty) {
      throw const ApiException('签名链接中的服务端地址无效。');
    }
    final uri = Uri.parse('$base/edit').replace(
      queryParameters: <String, String>{
        'doc': docId,
        'page': '$page',
        'target': target,
        'intent': intent,
        'exp': '$expiresAt',
        'sig': signature,
      },
    );
    final response = await _send(
      () => _http.get(
        uri,
        headers: const <String, String>{'Accept': 'text/html'},
      ),
      action: '打开签名编辑链接',
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ApiException(
        '签名链接无效或已过期（${response.statusCode}）。',
        statusCode: response.statusCode,
      );
    }
  }

  /// Current state of a cross-device control request.
  Future<String> controlRequestState(String requestId) async {
    final response = await _send(
      () => _http.get(
        _uri('/api/v1/control/requests/${Uri.encodeComponent(requestId)}'),
        headers: _headers,
      ),
      action: '查询远程打开状态',
    );
    final map = _asMap(
      _decodeJson(response, action: '查询远程打开状态'),
      action: '查询远程打开状态',
    );
    return map['state']?.toString() ?? 'queued';
  }

  /// Target client report: opened / editing / ended.
  Future<void> reportControlStatus(
    String requestId,
    String status, {
    String? clientId,
  }) async {
    if (requestId.isEmpty) return;
    final response = await _send(
      () => _http.post(
        _uri(
          '/api/v1/control/requests/${Uri.encodeComponent(requestId)}/status',
        ),
        headers: <String, String>{
          ..._headers,
          'Content-Type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{
          'status': status,
          'client_id': clientId,
        }),
      ),
      action: '上报远程打开状态',
    );
    _decodeJson(response, action: '上报远程打开状态');
  }

  /// 开始一次显式编辑会话。服务端不可用/旧版本不支持时调用方应容错。
  Future<EditSession> beginSession(String docId, {String? clientId}) async {
    final id = docId.trim();
    final response = await _send(
      () => _http.post(
        _uri('/api/v1/docs/${Uri.encodeComponent(id)}/sessions'),
        headers: <String, String>{
          ..._headers,
          'Content-Type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{'client_id': clientId}),
      ),
      action: '开始编辑会话',
    );
    final map = _asMap(
      _decodeJson(response, action: '开始编辑会话'),
      action: '开始编辑会话',
    );
    return EditSession(
      sessionId: _asString(map['session_id']),
      docId: _asString(map['doc_id']),
      epoch: _asInt(map['epoch']),
      inkRev: _asInt(map['ink_rev']),
      leaseMs: _asInt(map['lease_ms']),
      stateVector: _asString(map['state_vector']),
    );
  }

  Future<void> heartbeatSession(String sessionId) async {
    final response = await _send(
      () => _http.post(
        _uri('/api/v1/sessions/${Uri.encodeComponent(sessionId)}/heartbeat'),
        headers: _headers,
      ),
      action: '刷新编辑会话',
    );
    _decodeJson(response, action: '刷新编辑会话');
  }

  Future<EditSessionEnd> endSession(
    String sessionId, {
    bool flush = true,
  }) async {
    final response = await _send(
      () => _http.post(
        _uri(
          '/api/v1/sessions/${Uri.encodeComponent(sessionId)}/end',
          <String, String>{'flush': flush ? '1' : '0'},
        ),
        headers: _headers,
      ),
      action: '结束编辑会话',
      timeoutOverride: const Duration(seconds: 30),
    );
    final map = _asMap(
      _decodeJson(response, action: '结束编辑会话'),
      action: '结束编辑会话',
    );
    return EditSessionEnd(
      sessionId: _asString(map['session_id']),
      docId: _asString(map['doc_id']),
      flushed: map['flushed'] == true,
      epoch: map['epoch'] is num ? (map['epoch'] as num).toInt() : null,
      inkRev: map['ink_rev'] is num ? (map['ink_rev'] as num).toInt() : null,
    );
  }

  /// 释放底层 HTTP 连接。
  void close() => _http.close();

  Future<http.Response> _send(
    Future<http.Response> Function() request, {
    required String action,
    Duration? timeoutOverride,
  }) async {
    final effectiveTimeout = timeoutOverride ?? timeout;
    try {
      return await request().timeout(effectiveTimeout);
    } on TimeoutException {
      throw ApiException(
        '$action超时（${effectiveTimeout.inSeconds} 秒）。'
        '请确认服务端已启动，且地址可以访问。',
      );
    } on http.ClientException catch (error) {
      throw ApiException('无法连接到服务端，$action失败：${error.message}');
    }
  }

  static String _asString(Object? value) => value?.toString() ?? '';

  static int _asInt(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse('$value') ?? 0;
  }

  Object? _decodeJson(http.Response response, {required String action}) {
    final status = response.statusCode;
    if (status == 401) {
      throw const ApiException(
        '访问令牌无效或已失效，请检查后重新输入。',
        statusCode: 401,
        code: 'E_UNAUTHORIZED',
      );
    }
    if (status == 403) {
      throw const ApiException('没有访问权限（403），请确认令牌是否具备该权限。', statusCode: 403);
    }
    if (status < 200 || status >= 300) {
      final payload = _errorPayload(response);
      throw ApiException(
        _statusMessage(status, action, payload.message),
        statusCode: status,
        code: payload.code,
      );
    }
    if (response.bodyBytes.isEmpty) {
      return null;
    }
    try {
      return jsonDecode(utf8.decode(response.bodyBytes));
    } on FormatException {
      throw ApiException('$action失败：服务端返回了无法解析的数据。');
    }
  }

  Map<String, dynamic> _asMap(Object? value, {required String action}) {
    if (value is Map<String, dynamic>) {
      return value;
    }
    if (value is Map) {
      return Map<String, dynamic>.from(value);
    }
    throw ApiException('$action失败：服务端返回的数据格式不正确。');
  }

  ({String? code, String? message}) _errorPayload(http.Response response) {
    try {
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is Map) {
        final error = decoded['error'];
        if (error is Map) {
          return (
            code: error['code']?.toString(),
            message: error['message']?.toString(),
          );
        }
        return (code: null, message: decoded['message']?.toString());
      }
    } on FormatException {
      // 非 JSON 错误体，按纯文本处理。
    }
    final text = utf8.decode(response.bodyBytes, allowMalformed: true).trim();
    return (code: null, message: text.isEmpty ? null : text);
  }

  String _statusMessage(int status, String action, String? detail) {
    final clipped = _clip(detail);
    return switch (status) {
      400 => '请求无效（400）${_detailSuffix(clipped, fallback: '请检查输入后重试。')}',
      404 => '未找到文档或接口（404）${_detailSuffix(clipped)}',
      409 => '文档状态冲突（409）${_detailSuffix(clipped)}',
      422 => '文档无法处理（422）${_detailSuffix(clipped)}',
      423 => '文档正在处理中（423），请稍后重试。',
      503 => '服务端暂时不可用（503），请稍后重试。',
      >= 500 => '服务端内部错误（$status）${_detailSuffix(clipped)}',
      _ => '$action失败（$status）${_detailSuffix(clipped)}',
    };
  }

  String _detailSuffix(String? detail, {String fallback = '请稍后重试。'}) {
    if (detail == null || detail.trim().isEmpty) {
      return '：$fallback';
    }
    return '：$detail';
  }

  String? _clip(String? text) {
    final trimmed = text?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      return null;
    }
    if (trimmed.length <= 240) {
      return trimmed;
    }
    return '${trimmed.substring(0, 237)}...';
  }
}
