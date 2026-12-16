import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../api/api_client.dart';
import '../platform/config_store.dart';
import '../platform/device_identity.dart';
import '../platform/incoming_pdf.dart';
import '../platform/updates.dart';
import '../ui/connect_page.dart';
import '../ui/library_panel.dart';
import '../sync/control_client.dart';
import '../ui/theme.dart';
import '../ui/app_logo.dart';
import '../viewer/viewer_page.dart';

/// 应用根组件：加载本地配置与主题，在连接页和主工作区之间切换。
class AppShell extends StatefulWidget {
  const AppShell({
    super.key,
    this.configStore,
    this.themeModeStore,
    this.clientFactory,
    this.onOpenDoc,
    this.enableControlChannel = true,
    this.initialDeepLink,
  });

  /// 可注入的本地配置存储（测试用）。
  final ConfigStore? configStore;

  /// 可注入的主题设置存储（测试用）。
  final ThemeModeStore? themeModeStore;

  /// 可注入的 API 客户端工厂（测试用）。
  final ApiClient Function(Config config)? clientFactory;

  /// 为后续 Viewer 预留：打开指定文档时回调，同时保留内置占位视图。
  final ValueChanged<String>? onOpenDoc;

  /// Tests disable the long-lived control socket so they never touch a real
  /// local server; production always enables it.
  final bool enableControlChannel;

  /// Cold-start `inklayer://open?...` URL (Windows argv / Android intent).
  final String? initialDeepLink;

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> with WidgetsBindingObserver {
  static const double _compactBreakpoint = 780;

  late final ConfigStore _configStore;
  late final ThemeModeStore _themeStore;
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  final GlobalKey<ScaffoldMessengerState> _messengerKey =
      GlobalKey<ScaffoldMessengerState>();

  Config? _config;
  ApiClient? _client;
  ThemeMode _themeMode = ThemeMode.system;
  bool _booted = false;
  String? _selectedDocId;
  int? _requestedPage;
  String? _openRequestId;
  ControlClient? _control;
  int _controlGeneration = 0;
  static const MethodChannel _deepLinkChannel = MethodChannel(
    'app.inklayer.flutter/deeplink',
  );
  OpenDocumentRequest? _pendingExternalOpen;
  IncomingPdf? _pendingIncomingPdf;
  bool _importingIncomingPdf = false;
  bool _libraryVisible = true;
  int _libraryRevision = 0;
  bool _readOnly = false;
  final Map<String, DateTime> _recentLinks = <String, DateTime>{};
  ReleaseInfo? _updateInfo;
  String? _dismissedVersion;
  Timer? _updateTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _configStore = widget.configStore ?? ConfigStore();
    _themeStore = widget.themeModeStore ?? ThemeModeStore();
    _installDeepLinks();
    _installIncomingPdfs();
    _bootstrap();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    IncomingPdfSource.stop();
    _updateTimer?.cancel();
    _control?.dispose();
    _client?.close();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_checkUpdate());
      unawaited(_control?.ensureConnected() ?? Future<void>.value());
    }
  }

  Future<void> _bootstrap() async {
    final config = await _configStore.load();
    final mode = await _themeStore.load();
    if (!mounted) {
      return;
    }
    setState(() {
      _config = config;
      _themeMode = mode;
      _booted = true;
      if (config.hasToken) {
        _client = _createClient(config);
      }
    });
    if (config.hasToken) {
      _startUpdatePolling();
      unawaited(_checkUpdate());
      unawaited(_startControl());
      _consumePendingExternalOpen();
      unawaited(_consumeIncomingPdf());
    }
  }

  void _startUpdatePolling() {
    _updateTimer?.cancel();
    _updateTimer = Timer.periodic(const Duration(minutes: 2), (_) {
      unawaited(_checkUpdate());
    });
  }

  Future<void> _checkUpdate() async {
    final config = _config;
    if (config == null || !config.hasToken) return;
    final info = await fetchFlutterRelease(config.serverUrl, config.token);
    if (!mounted || info == null) return;
    debugPrint('[updates] installed=$appVersion latest=${info.version}');
    if (!isNewerVersion(info.version) || info.version == _dismissedVersion) {
      return;
    }
    setState(() => _updateInfo = info);
  }

  /// Manual check with immediate feedback, so "no prompt" is never ambiguous:
  /// the user can see whether the server is reachable and which version it has.
  Future<void> _checkUpdateManually() async {
    final config = _config;
    if (config == null || !config.hasToken) {
      _showMessage('请先连接服务端');
      return;
    }
    _showMessage('正在检查更新…');
    final info = await fetchFlutterRelease(config.serverUrl, config.token);
    if (!mounted) return;
    if (info == null) {
      _showMessage('检查更新失败，请确认服务端可访问');
      return;
    }
    if (!isNewerVersion(info.version)) {
      _showMessage('已是最新版本 ${info.version}');
      return;
    }
    setState(() {
      _updateInfo = info;
      _dismissedVersion = null;
    });
    _showMessage('发现新版本 ${info.version}');
  }

  Future<void> _downloadUpdate() async {
    final info = _updateInfo;
    final config = _config;
    if (info == null || config == null) return;
    final file = pickPlatformFile(info);
    if (file == null) {
      _showMessage('当前平台没有可用的更新包。');
      return;
    }
    final url = releaseDownloadUrl(config.serverUrl, config.token, file);
    final opened = await launchUrl(
      Uri.parse(url),
      mode: LaunchMode.externalApplication,
    );
    if (!opened && mounted) {
      _showMessage('无法打开下载链接：$url');
    }
  }

  void _dismissUpdate() {
    final info = _updateInfo;
    if (info == null) return;
    setState(() {
      _dismissedVersion = info.version;
      _updateInfo = null;
    });
  }

  ApiClient _createClient(Config config) {
    final factory = widget.clientFactory;
    if (factory != null) {
      return factory(config);
    }
    return ApiClient(baseUrl: config.serverUrl, token: config.token);
  }

  void _showMessage(String message) {
    final messenger = _messengerKey.currentState;
    if (messenger == null) {
      return;
    }
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _changeThemeMode(ThemeMode mode) async {
    if (mode == _themeMode) {
      return;
    }
    setState(() => _themeMode = mode);
    try {
      await _themeStore.save(mode);
    } catch (error) {
      _showMessage('主题设置保存失败：$error');
    }
  }

  void _handleConnected(Config config) {
    setState(() {
      _config = config;
      _selectedDocId = null;
      _client?.close();
      _client = _createClient(config);
      _updateInfo = null;
      _dismissedVersion = null;
    });
    _startUpdatePolling();
    unawaited(_checkUpdate());
    unawaited(_startControl());
    _consumePendingExternalOpen();
    unawaited(_consumeIncomingPdf());
  }

  void _installDeepLinks() {
    _deepLinkChannel.setMethodCallHandler((call) async {
      if (call.method == 'link' && call.arguments is String) {
        _receiveDeepLink(call.arguments as String);
      } else if (call.method == 'bringToFront') {
        unawaited(_bringToFront());
      }
      return null;
    });
    final initial = widget.initialDeepLink;
    if (initial != null && initial.isNotEmpty) {
      _receiveDeepLink(initial);
    }
    // Android delivers a cold-start intent separately from the argv path.
    unawaited(() async {
      try {
        final link = await _deepLinkChannel.invokeMethod<String>(
          'getInitialLink',
        );
        if (link != null && link.isNotEmpty) _receiveDeepLink(link);
      } catch (_) {
        // Desktop and widget tests have no Android plugin.
      }
    }());
  }

  void _receiveDeepLink(String raw) {
    final request = OpenDocumentRequest.tryParseLink(raw);
    if (request == null) return;
    _applyExternalOpen(request);
  }

  void _installIncomingPdfs() {
    unawaited(IncomingPdfSource.listen(_handleIncomingPdf));
    unawaited(() async {
      final pdf = await IncomingPdfSource.takeInitial();
      if (pdf != null) _handleIncomingPdf(pdf);
    }());
  }

  void _handleIncomingPdf(IncomingPdf pdf) {
    if (!mounted) return;
    _pendingIncomingPdf = pdf;
    unawaited(_consumeIncomingPdf());
  }

  Future<void> _consumeIncomingPdf() async {
    if (_importingIncomingPdf) return;
    final pdf = _pendingIncomingPdf;
    final config = _config;
    final client = _client;
    if (pdf == null || config == null || !config.hasToken || client == null) {
      return;
    }
    _pendingIncomingPdf = null;
    _importingIncomingPdf = true;
    _showMessage('正在导入 ${pdf.name}…');
    try {
      final bytes = await File(pdf.path).readAsBytes();
      final doc = await client.importPdf(name: pdf.name, bytes: bytes);
      if (!mounted) return;
      setState(() {
        _selectedDocId = doc.docId;
        _requestedPage = 1;
        _openRequestId = null;
        _readOnly = false;
        _libraryRevision += 1;
      });
      _showMessage('已导入 ${doc.path}');
      await _deleteIncomingFile(pdf.path);
    } on ApiException catch (error) {
      if (mounted) _showMessage(error.message);
      await _deleteIncomingFile(pdf.path);
    } catch (error) {
      if (mounted) _showMessage('导入 PDF 失败：$error');
      await _deleteIncomingFile(pdf.path);
    } finally {
      _importingIncomingPdf = false;
      if (_pendingIncomingPdf != null) {
        unawaited(_consumeIncomingPdf());
      }
    }
  }

  Future<void> _deleteIncomingFile(String path) async {
    try {
      await File(path).delete();
    } catch (_) {
      // Cache cleanup is best-effort.
    }
  }

  bool _targetIsLocal(String target) {
    if (target == 'local') return true;
    final kind = deviceKindName();
    if (target == kind || (target == 'pc' && kind == 'pc')) return true;
    final client = _control?.clientId;
    return client != null && client.toLowerCase() == target;
  }

  void _applyExternalOpen(OpenDocumentRequest request) {
    if (!mounted) {
      _pendingExternalOpen = request;
      return;
    }
    if (_config?.hasToken != true) {
      _pendingExternalOpen = request;
      return;
    }
    final target = (request.target ?? '').trim().toLowerCase();
    final key =
        '${request.docId}:${request.page}:$target:${request.intent ?? ''}';
    final now = DateTime.now();
    final previous = _recentLinks[key];
    if (previous != null && now.difference(previous).inMilliseconds < 1000) {
      return;
    }
    _recentLinks[key] = now;
    if (_recentLinks.length > 32) {
      _recentLinks.removeWhere(
        (_, time) => now.difference(time).inSeconds > 10,
      );
    }
    if (target.isNotEmpty && target != 'local' && !_targetIsLocal(target)) {
      _pendingExternalOpen = null;
      unawaited(_forwardExternalOpen(request, target));
      return;
    }
    _pendingExternalOpen = null;
    _handleControlOpen(request);
  }

  Future<void> _forwardExternalOpen(
    OpenDocumentRequest request,
    String target,
  ) async {
    final client = _client;
    if (client == null) {
      _pendingExternalOpen = request;
      return;
    }
    final signedServer = request.server;
    final signature = request.signature;
    final expiresAt = request.expiresAt;
    if (signedServer != null &&
        signedServer.isNotEmpty &&
        signature != null &&
        signature.isNotEmpty &&
        expiresAt != null) {
      try {
        await client.followSignedEditLink(
          server: signedServer,
          docId: request.docId,
          page: request.page,
          target: target,
          intent: request.intent ?? 'edit',
          expiresAt: expiresAt,
          signature: signature,
        );
        if (mounted) _showMessage('已通过签名链接发送到 $target');
      } catch (error) {
        if (mounted) _showMessage('签名链接唤起失败：$error');
      }
      return;
    }
    try {
      final result = await client.controlOpen(
        docId: request.docId,
        page: request.page,
        target: target,
        intent: request.intent ?? 'edit',
        source: request.source ?? 'deeplink',
      );
      if (!mounted) return;
      _showMessage(
        result.delivered > 0
            ? '已发送到 $target'
            : '目标 $target 不在线，已排队（5 分钟内上线后打开）',
      );
      if (result.requestId.isNotEmpty) {
        unawaited(_watchRemoteRequest(result.requestId, target));
      }
    } catch (error) {
      if (mounted) _showMessage('跨设备唤起失败：$error');
    }
  }

  Future<void> _watchRemoteRequest(String requestId, String target) async {
    final client = _client;
    if (client == null) return;
    var last = '';
    for (var attempt = 0; attempt < 30; attempt += 1) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      if (!mounted) return;
      try {
        final state = await client.controlRequestState(requestId);
        if (state != last) {
          last = state;
          if (state == 'opened' || state == 'editing') {
            _showMessage(
              state == 'editing' ? '$target 已开始编辑' : '$target 已打开文档',
            );
          }
          if (state == 'editing' || state == 'ended') return;
        }
      } catch (_) {
        // The request may be expired or the client disconnected.
        return;
      }
    }
  }

  void _consumePendingExternalOpen() {
    final request = _pendingExternalOpen;
    if (request == null || _config?.hasToken != true) return;
    _pendingExternalOpen = null;
    _applyExternalOpen(request);
  }

  Future<void> _bringToFront() async {
    try {
      await _deepLinkChannel.invokeMethod<void>('bringToFront');
    } catch (_) {
      // Android may reject background activity starts; Windows restores the
      // existing HWND and brings it to the foreground.
    }
  }

  Future<void> _startControl() async {
    if (!widget.enableControlChannel) return;
    final config = _config;
    if (config == null || !config.hasToken) {
      _controlGeneration += 1;
      _control?.dispose();
      _control = null;
      return;
    }
    final generation = ++_controlGeneration;
    final previous = _control;
    _control = null;
    previous?.dispose();
    final deviceName = await ensureDeviceName();
    if (!mounted ||
        generation != _controlGeneration ||
        _config?.serverUrl != config.serverUrl ||
        _config?.token != config.token) {
      return;
    }
    final control = ControlClient(
      serverUrl: config.serverUrl,
      token: config.token,
      clientId: deviceName,
      kind: deviceKindName(),
      onOpen: _handleControlOpen,
    );
    _control = control;
    unawaited(control.connect());
  }

  void _stopControl() {
    _controlGeneration += 1;
    _control?.dispose();
    _control = null;
  }

  void _handleControlOpen(OpenDocumentRequest request) {
    if (!mounted) return;
    _scaffoldKey.currentState?.closeDrawer();
    setState(() {
      _selectedDocId = request.docId;
      _requestedPage = request.page;
      _openRequestId = request.requestId;
      _readOnly = request.intent == 'view';
    });
    final client = _client;
    if (client != null && request.requestId.isNotEmpty) {
      unawaited(
        client
            .reportControlStatus(request.requestId, 'opened')
            .catchError((_) {}),
      );
    }
    unawaited(_bringToFront());
  }

  Future<void> _confirmDisconnect(BuildContext hostContext) async {
    final confirmed = await showDialog<bool>(
      context: hostContext,
      builder: (dialogContext) {
        final scheme = Theme.of(dialogContext).colorScheme;
        return AlertDialog(
          icon: Icon(Icons.logout_rounded, color: scheme.onSurfaceVariant),
          title: const Text('断开连接？'),
          content: const Text('访问令牌将从本机安全存储中移除，服务器地址会保留，方便下次连接。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('断开连接'),
            ),
          ],
        );
      },
    );
    if (confirmed != true || !mounted) {
      return;
    }

    try {
      await _configStore.clearToken();
    } catch (error) {
      _showMessage('断开连接失败：$error');
      return;
    }
    if (!mounted) {
      return;
    }
    _updateTimer?.cancel();
    _updateTimer = null;
    _stopControl();
    setState(() {
      _config = _config?.copyWith(token: '');
      _selectedDocId = null;
      _requestedPage = null;
      _openRequestId = null;
      _client?.close();
      _client = null;
      _updateInfo = null;
    });
  }

  void _handleOpenDoc(String docId) {
    setState(() {
      _selectedDocId = docId;
      _requestedPage = null;
      _openRequestId = null;
      _readOnly = false;
    });
    _scaffoldKey.currentState?.closeDrawer();
    widget.onOpenDoc?.call(docId);
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Vessel PDF',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light,
      darkTheme: AppTheme.dark,
      themeMode: _themeMode,
      scaffoldMessengerKey: _messengerKey,
      home: Builder(builder: _buildHome),
    );
  }

  Widget _buildHome(BuildContext context) {
    final config =
        _config ??
        const Config(serverUrl: ConfigStore.defaultServerUrl, token: '');
    final client = _client;

    if (!_booted) {
      return const _BootScreen();
    }
    if (!config.hasToken || client == null) {
      return ConnectPage(
        store: _configStore,
        initialConfig: config,
        onConnected: _handleConnected,
        clientFactory: widget.clientFactory,
      );
    }
    return _buildWorkspace(context, config, client);
  }

  Widget _buildWorkspace(
    BuildContext context,
    Config config,
    ApiClient client,
  ) {
    final width = MediaQuery.sizeOf(context).width;
    final compact = width < _compactBreakpoint;
    final tablet = MediaQuery.sizeOf(context).shortestSide >= 600;
    final sidebarWidth = math.min(380.0, math.max(300.0, width * 0.27));

    Widget buildLibrary({bool drawer = false}) {
      return LibraryPanel(
        api: client,
        selectedDocId: _selectedDocId,
        onOpenDoc: _handleOpenDoc,
        onClose: drawer ? () => _scaffoldKey.currentState?.closeDrawer() : null,
        refreshNonce: _libraryRevision,
      );
    }

    final selected = _selectedDocId;
    final viewer = selected == null
        ? _ViewerPlaceholder(
            docId: null,
            onOpenLibrary: compact
                ? () => _scaffoldKey.currentState?.openDrawer()
                : null,
          )
        : ViewerPage(
            key: ValueKey<String>(selected),
            api: client,
            config: config,
            docId: selected,
            onClose: () => setState(() {
              _selectedDocId = null;
              _requestedPage = null;
              _openRequestId = null;
              _readOnly = false;
            }),
            onUpdateAvailable: () => unawaited(_checkUpdate()),
            forceTouchPan: tablet,
            initialPage: _requestedPage,
            openRequestId: _openRequestId,
            readOnly: _readOnly,
          );

    return PopScope(
      canPop: _selectedDocId == null,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && _selectedDocId != null) {
          setState(() {
            _selectedDocId = null;
            _requestedPage = null;
            _openRequestId = null;
          });
        }
      },
      child: Scaffold(
        key: _scaffoldKey,
        drawer: compact
            ? Drawer(
                width: math.min(352.0, width * 0.9),
                child: SafeArea(child: buildLibrary(drawer: true)),
              )
            : null,
        body: SafeArea(
          bottom: false,
          child: Column(
            children: [
              if (_updateInfo != null)
                _UpdateBanner(
                  info: _updateInfo!,
                  onDownload: () => unawaited(_downloadUpdate()),
                  onDismiss: _dismissUpdate,
                ),
              _TopBar(
                serverUrl: config.serverUrl,
                themeMode: _themeMode,
                selectedDocId: _selectedDocId,
                compact: compact,
                libraryVisible: _libraryVisible,
                onOpenLibrary: compact
                    ? () => _scaffoldKey.currentState?.openDrawer()
                    : () => setState(() => _libraryVisible = !_libraryVisible),
                onThemeModeChanged: _changeThemeMode,
                onDisconnect: () => _confirmDisconnect(context),
                onCheckUpdate: () => unawaited(_checkUpdateManually()),
              ),
              Expanded(
                child: compact
                    ? viewer
                    : Row(
                        children: [
                          AnimatedSize(
                            duration: const Duration(milliseconds: 180),
                            curve: Curves.easeOutCubic,
                            alignment: Alignment.centerLeft,
                            clipBehavior: Clip.hardEdge,
                            // Keep the panel mounted while collapsed so its
                            // search/filter/scroll state survives reopening.
                            child: Visibility(
                              visible: _libraryVisible,
                              maintainState: true,
                              maintainAnimation: true,
                              child: SizedBox(
                                width: sidebarWidth,
                                child: buildLibrary(),
                              ),
                            ),
                          ),
                          if (_libraryVisible) const VerticalDivider(width: 1),
                          Expanded(child: viewer),
                        ],
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _UpdateBanner extends StatelessWidget {
  const _UpdateBanner({
    required this.info,
    required this.onDownload,
    required this.onDismiss,
  });

  final ReleaseInfo info;
  final VoidCallback onDownload;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Material(
      color: scheme.primaryContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 7, 6, 7),
        child: Row(
          children: [
            Icon(
              Icons.system_update_alt_rounded,
              size: 18,
              color: scheme.onPrimaryContainer,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'Vessel PDF v${info.version} 可用',
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: scheme.onPrimaryContainer,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  if (info.notes.isNotEmpty)
                    Text(
                      info.notes,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onPrimaryContainer.withValues(
                          alpha: 0.78,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            FilledButton.tonalIcon(
              onPressed: onDownload,
              icon: const Icon(Icons.download_rounded, size: 16),
              label: const Text('下载更新'),
              style: FilledButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 12),
              ),
            ),
            IconButton(
              tooltip: '忽略此版本',
              onPressed: onDismiss,
              iconSize: 17,
              color: scheme.onPrimaryContainer,
              icon: const Icon(Icons.close_rounded),
            ),
          ],
        ),
      ),
    );
  }
}

class _TopBar extends StatelessWidget {
  const _TopBar({
    required this.serverUrl,
    required this.themeMode,
    required this.onThemeModeChanged,
    required this.onDisconnect,
    required this.onCheckUpdate,
    required this.compact,
    required this.libraryVisible,
    this.selectedDocId,
    this.onOpenLibrary,
  });

  final String serverUrl;
  final ThemeMode themeMode;
  final ValueChanged<ThemeMode> onThemeModeChanged;
  final VoidCallback onDisconnect;
  final VoidCallback onCheckUpdate;
  final bool compact;
  final bool libraryVisible;
  final String? selectedDocId;
  final VoidCallback? onOpenLibrary;

  String get _hostLabel {
    final uri = Uri.tryParse(serverUrl);
    if (uri == null || uri.host.isEmpty) {
      return serverUrl;
    }
    final defaultPort = uri.scheme == 'https' ? 443 : 80;
    final port = uri.hasPort && uri.port != defaultPort ? ':${uri.port}' : '';
    return '${uri.host}$port';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final selected = selectedDocId;
    final narrow = MediaQuery.sizeOf(context).width < 430;
    final libraryTooltip = compact
        ? '打开文档库'
        : (libraryVisible ? '收起文档库' : '展开文档库');

    return Container(
      height: 54,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: scheme.surface,
        border: Border(
          bottom: BorderSide(
            color: scheme.outlineVariant.withValues(alpha: 0.7),
          ),
        ),
        boxShadow: [
          BoxShadow(
            color: scheme.shadow.withValues(alpha: 0.04),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Row(
        children: [
          if (onOpenLibrary != null)
            IconButton(
              tooltip: libraryTooltip,
              onPressed: onOpenLibrary,
              style: IconButton.styleFrom(
                backgroundColor: !compact && libraryVisible
                    ? scheme.primaryContainer.withValues(alpha: 0.65)
                    : null,
                foregroundColor: !compact && libraryVisible
                    ? scheme.onPrimaryContainer
                    : null,
              ),
              icon: const Icon(Icons.library_books_outlined, size: 20),
            ),
          Padding(
            padding: EdgeInsets.only(
              left: onOpenLibrary != null ? 2 : 4,
              right: 2,
            ),
            child: AppLogo(size: narrow ? 24 : 27),
          ),
          if (!narrow) ...[
            const SizedBox(width: 8),
            Text(
              'Vessel PDF',
              style: theme.textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w700,
                letterSpacing: -0.2,
              ),
            ),
          ],
          if (selected != null && !compact && !narrow) ...[
            Container(
              height: 20,
              width: 1,
              margin: const EdgeInsets.symmetric(horizontal: 12),
              color: scheme.outlineVariant,
            ),
            Icon(
              Icons.description_outlined,
              size: 15,
              color: scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                _shortDocId(selected),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
          const Spacer(),
          Tooltip(
            message: '服务端：$serverUrl',
            child: Container(
              height: 26,
              padding: const EdgeInsets.symmetric(horizontal: 9),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(
                  color: scheme.outlineVariant.withValues(alpha: 0.8),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: scheme.tertiary,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 6),
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: compact ? 60 : 170),
                    child: Text(
                      compact ? '在线' : _hostLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontWeight: FontWeight.w500,
                        letterSpacing: 0,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 4),
          IconButton(
            tooltip: '检查更新',
            onPressed: onCheckUpdate,
            icon: const Icon(Icons.system_update_alt_rounded, size: 18),
          ),
          PopupMenuButton<ThemeMode>(
            tooltip: '切换主题',
            iconSize: 19,
            padding: const EdgeInsets.all(7),
            position: PopupMenuPosition.under,
            icon: Icon(themeModeIcon(themeMode)),
            onSelected: onThemeModeChanged,
            itemBuilder: (context) {
              return [
                for (final mode in ThemeMode.values)
                  CheckedPopupMenuItem<ThemeMode>(
                    value: mode,
                    checked: mode == themeMode,
                    child: Row(
                      children: [
                        Icon(themeModeIcon(mode), size: 17),
                        const SizedBox(width: 9),
                        Text(themeModeLabel(mode)),
                      ],
                    ),
                  ),
              ];
            },
          ),
          IconButton(
            tooltip: '断开连接',
            onPressed: onDisconnect,
            icon: const Icon(Icons.logout_rounded, size: 18),
          ),
          const SizedBox(width: 2),
        ],
      ),
    );
  }

  static String _shortDocId(String docId) {
    if (docId.length <= 22) {
      return docId;
    }
    return '${docId.substring(0, 12)}…${docId.substring(docId.length - 6)}';
  }
}

class _ViewerPlaceholder extends StatelessWidget {
  const _ViewerPlaceholder({this.docId, this.onOpenLibrary});

  final String? docId;
  final VoidCallback? onOpenLibrary;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final selected = docId;

    return Stack(
      fit: StackFit.expand,
      children: [
        Positioned.fill(
          child: CustomPaint(
            painter: _DotGridPainter(
              color: scheme.outlineVariant.withValues(
                alpha: isDark ? 0.20 : 0.45,
              ),
            ),
          ),
        ),
        Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 180),
                child: Column(
                  key: ValueKey(selected ?? 'empty'),
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 70,
                      height: 70,
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [
                            scheme.surfaceContainerLow,
                            scheme.surfaceContainerHigh,
                          ],
                        ),
                        borderRadius: BorderRadius.circular(19),
                        border: Border.all(
                          color: scheme.outlineVariant.withValues(alpha: 0.9),
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: scheme.shadow.withValues(alpha: 0.08),
                            blurRadius: 18,
                            offset: const Offset(0, 8),
                          ),
                        ],
                      ),
                      child: Icon(
                        selected == null
                            ? Icons.menu_book_outlined
                            : Icons.picture_as_pdf_outlined,
                        size: 31,
                        color: scheme.primary,
                      ),
                    ),
                    const SizedBox(height: 20),
                    Text(
                      selected == null ? '选择 PDF 开始书写' : '文档已选择',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.headlineSmall?.copyWith(
                        fontSize: 20,
                        letterSpacing: -0.3,
                      ),
                    ),
                    const SizedBox(height: 7),
                    Text(
                      selected == null
                          ? '从文档库中选择一个 PDF 文件，手写内容会自动保存到服务端。'
                          : '阅读器视图将在后续版本接入，当前已完成文档库与连接层。',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: scheme.onSurfaceVariant,
                        height: 1.55,
                      ),
                    ),
                    if (selected != null) ...[
                      const SizedBox(height: 14),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerHigh,
                          borderRadius: BorderRadius.circular(7),
                          border: Border.all(
                            color: scheme.outlineVariant.withValues(alpha: 0.8),
                          ),
                        ),
                        child: Text(
                          selected,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                            fontSize: 11,
                          ),
                        ),
                      ),
                    ],
                    if (onOpenLibrary != null) ...[
                      const SizedBox(height: 20),
                      OutlinedButton.icon(
                        onPressed: onOpenLibrary,
                        icon: const Icon(
                          Icons.library_books_outlined,
                          size: 17,
                        ),
                        label: const Text('打开文档库'),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _DotGridPainter extends CustomPainter {
  _DotGridPainter({required this.color});

  static const double _spacing = 26;

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = color;
    for (var x = _spacing / 2; x < size.width; x += _spacing) {
      for (var y = _spacing / 2; y < size.height; y += _spacing) {
        canvas.drawCircle(Offset(x, y), 1.05, paint);
      }
    }
  }

  @override
  bool shouldRepaint(_DotGridPainter oldDelegate) {
    return oldDelegate.color != color;
  }
}

class _BootScreen extends StatelessWidget {
  const _BootScreen();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return Scaffold(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const AppLogo(size: 46),
            const SizedBox(height: 16),
            Text(
              'Vessel PDF',
              style: theme.textTheme.titleMedium?.copyWith(letterSpacing: -0.2),
            ),
            const SizedBox(height: 14),
            SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(
                strokeWidth: 2.2,
                color: scheme.primary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
