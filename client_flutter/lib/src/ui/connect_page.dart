import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../api/api_client.dart';
import '../platform/config_store.dart';

/// 连接页：输入服务端地址与访问令牌，验证成功后回调 [onConnected]。
class ConnectPage extends StatefulWidget {
  const ConnectPage({
    super.key,
    required this.store,
    required this.initialConfig,
    required this.onConnected,
    this.clientFactory,
  });

  final ConfigStore store;
  final Config initialConfig;
  final ValueChanged<Config> onConnected;

  /// 测试或后续替换网络实现时注入；默认创建真实 [ApiClient]。
  final ApiClient Function(Config config)? clientFactory;

  @override
  State<ConnectPage> createState() => _ConnectPageState();
}

class _ConnectPageState extends State<ConnectPage> {
  late final TextEditingController _urlController;
  late final TextEditingController _tokenController;
  final FocusNode _tokenFocus = FocusNode();

  bool _obscureToken = true;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _urlController = TextEditingController(
      text: widget.initialConfig.serverUrl,
    );
    _tokenController = TextEditingController(text: widget.initialConfig.token);
  }

  @override
  void dispose() {
    _urlController.dispose();
    _tokenController.dispose();
    _tokenFocus.dispose();
    super.dispose();
  }

  ApiClient _createClient(Config config) {
    final factory = widget.clientFactory;
    if (factory != null) {
      return factory(config);
    }
    return ApiClient(baseUrl: config.serverUrl, token: config.token);
  }

  Future<void> _submit() async {
    if (_busy) {
      return;
    }
    FocusScope.of(context).unfocus();

    final rawUrl = _urlController.text.trim();
    final url = rawUrl.isEmpty
        ? ConfigStore.defaultServerUrl
        : ApiClient.normalizeBaseUrl(rawUrl);
    final uri = Uri.tryParse(url);
    if (uri == null ||
        uri.host.isEmpty ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      setState(() {
        _error = '请输入有效的服务端地址，例如 http://127.0.0.1:7801。';
      });
      return;
    }

    final token = _tokenController.text.trim();
    if (token.isEmpty) {
      setState(() {
        _error = '请输入访问令牌。令牌可在服务端启动日志中查看。';
      });
      return;
    }

    final config = Config(serverUrl: url, token: token);
    setState(() {
      _busy = true;
      _error = null;
    });

    final client = _createClient(config);
    try {
      await client.validate();
      try {
        await widget.store.save(config);
      } catch (_) {
        // 安全存储不可用时仍允许本次连接，避免阻塞使用。
      }
      if (!mounted) {
        return;
      }
      widget.onConnected(config);
    } on ApiException catch (error) {
      if (mounted) {
        setState(() {
          _error = '${error.message}\n服务器：$url';
        });
      }
    } on ArgumentError {
      if (mounted) {
        setState(() {
          _error = '服务端地址格式不正确，请输入完整的 http:// 或 https:// 地址。';
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() => _error = '连接失败：$error');
      }
    } finally {
      client.close();
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return Scaffold(
      body: DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              scheme.surface,
              Color.alphaBlend(
                scheme.primary.withValues(alpha: 0.07),
                scheme.surface,
              ),
              scheme.surface,
            ],
          ),
        ),
        child: Stack(
          children: [
            Positioned(
              top: -140,
              right: -110,
              child: _Glow(
                size: 340,
                color: scheme.primary.withValues(alpha: 0.10),
              ),
            ),
            Positioned(
              bottom: -170,
              left: -120,
              child: _Glow(
                size: 380,
                color: scheme.secondary.withValues(alpha: 0.09),
              ),
            ),
            SafeArea(
              child: Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 28,
                  ),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 430),
                    child: _buildCard(context),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCard(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final textTheme = theme.textTheme;

    return Container(
      padding: const EdgeInsets.fromLTRB(26, 26, 26, 22),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: 0.85),
        ),
        boxShadow: [
          BoxShadow(
            color: scheme.shadow.withValues(alpha: 0.10),
            blurRadius: 30,
            offset: const Offset(0, 14),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                width: 46,
                height: 46,
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [scheme.primary, scheme.primaryContainer],
                  ),
                  borderRadius: BorderRadius.circular(13),
                  boxShadow: [
                    BoxShadow(
                      color: scheme.primary.withValues(alpha: 0.25),
                      blurRadius: 12,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                child: Icon(
                  Icons.gesture_rounded,
                  color: scheme.onPrimary,
                  size: 24,
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Vessel PDF',
                      style: textTheme.titleLarge?.copyWith(
                        fontSize: 22,
                        letterSpacing: -0.4,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      'PDF 手写客户端',
                      style: textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 24),
          Text('连接服务器', style: textTheme.titleMedium),
          const SizedBox(height: 4),
          Text(
            '输入 Vessel PDF 服务端的地址与访问令牌。',
            style: textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
              height: 1.45,
            ),
          ),
          const SizedBox(height: 18),
          TextField(
            controller: _urlController,
            enabled: !_busy,
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.next,
            autocorrect: false,
            enableSuggestions: false,
            onSubmitted: (_) => _tokenFocus.requestFocus(),
            decoration: InputDecoration(
              labelText: '服务器地址',
              hintText: ConfigStore.defaultServerUrl,
              helperText:
                  defaultTargetPlatform == TargetPlatform.android ||
                      defaultTargetPlatform == TargetPlatform.iOS
                  ? '真机请填电脑局域网 IP（不能用 127.0.0.1）；模拟器可用 http://10.0.2.2:7801'
                  : '默认本机服务，局域网可填写服务器 IP',
              prefixIcon: Icon(Icons.dns_outlined, size: 18),
            ),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _tokenController,
            focusNode: _tokenFocus,
            enabled: !_busy,
            obscureText: _obscureToken,
            autocorrect: false,
            enableSuggestions: false,
            textInputAction: TextInputAction.go,
            onSubmitted: (_) => _submit(),
            decoration: InputDecoration(
              labelText: '访问令牌',
              hintText: 'Bearer token',
              prefixIcon: const Icon(Icons.key_outlined, size: 18),
              suffixIcon: IconButton(
                tooltip: _obscureToken ? '显示令牌' : '隐藏令牌',
                iconSize: 18,
                onPressed: () {
                  setState(() => _obscureToken = !_obscureToken);
                },
                icon: Icon(
                  _obscureToken
                      ? Icons.visibility_outlined
                      : Icons.visibility_off_outlined,
                ),
              ),
            ),
          ),
          AnimatedSize(
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            child: _error == null
                ? const SizedBox(width: double.infinity)
                : Padding(
                    padding: const EdgeInsets.only(top: 14),
                    child: _ErrorBanner(message: _error!),
                  ),
          ),
          const SizedBox(height: 20),
          SizedBox(
            height: 44,
            child: FilledButton(
              onPressed: _busy ? null : _submit,
              style: FilledButton.styleFrom(
                minimumSize: const Size.fromHeight(44),
              ),
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 150),
                child: _busy
                    ? Row(
                        key: const ValueKey('connecting'),
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: scheme.onPrimary,
                            ),
                          ),
                          const SizedBox(width: 10),
                          const Text('正在连接…'),
                        ],
                      )
                    : const Row(
                        key: ValueKey('idle'),
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.login_rounded, size: 18),
                          SizedBox(width: 8),
                          Text('连接服务器'),
                        ],
                      ),
              ),
            ),
          ),
          const SizedBox(height: 14),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                Icons.lock_outline_rounded,
                size: 14,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '地址保存在本机设置中，访问令牌写入系统安全存储，仅用于连接服务端。',
                  style: textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    height: 1.4,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ErrorBanner extends StatelessWidget {
  const _ErrorBanner({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return Semantics(
      liveRegion: true,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: scheme.errorContainer.withValues(alpha: 0.85),
          borderRadius: BorderRadius.circular(9),
          border: Border.all(color: scheme.error.withValues(alpha: 0.28)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              Icons.error_outline_rounded,
              size: 16,
              color: scheme.onErrorContainer,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                message,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onErrorContainer,
                  height: 1.45,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Glow extends StatelessWidget {
  const _Glow({required this.size, required this.color});

  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: RadialGradient(colors: [color, color.withValues(alpha: 0)]),
        ),
      ),
    );
  }
}
