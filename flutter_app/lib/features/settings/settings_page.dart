import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

import '../../core/gateway_client.dart';
import '../../core/local_prefs.dart';
import '../../core/models.dart';
import '../../core/providers.dart';
import '../../core/theme.dart';
import '../diagnostics/diagnostics_sheet.dart';

const _nativeChannel = MethodChannel('anime_aggregator/privacy');

class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({super.key});

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage> {
  final TextEditingController _endpointsCtrl = TextEditingController();
  final TextEditingController _tokenCtrl = TextEditingController();
  final TextEditingController _winDirCtrl = TextEditingController();
  final TextEditingController _winTplCtrl = TextEditingController();
  final TextEditingController _softTagCtrl = TextEditingController();

  bool _syncedControllers = false;
  bool _checkingUpdate = false;
  bool _pullingUpdate = false;
  bool _downloadingUpdate = false;
  double? _downloadProgress;
  String _downloadStatus = '';
  String? _downloadedApkPath;
  CancelToken? _downloadCancelToken;
  UpdateCheckModel? _updateInfo;
  UpdatePullModel? _pullResult;
  WD14StatusModel? _wd14Status;
  bool _loadingWd14 = false;
  Timer? _wd14PollTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadWd14Status());
  }

  Future<void> _loadWd14Status() async {
    if (ref.read(connectionProvider).probe?.reachable != true) return;
    if (_loadingWd14) return;
    setState(() => _loadingWd14 = true);
    try {
      final st = await ref.read(gatewayClientProvider).getWd14Status();
      if (!mounted) return;
      setState(() {
        _wd14Status = st;
        _loadingWd14 = false;
      });
      if (st.downloadState == 'downloading') {
        _wd14PollTimer ??= Timer.periodic(
          const Duration(seconds: 2),
          (_) => _loadWd14Status(),
        );
      } else {
        _wd14PollTimer?.cancel();
        _wd14PollTimer = null;
      }
    } catch (_) {
      if (mounted) setState(() => _loadingWd14 = false);
    }
  }

  Future<void> _startWd14Download() async {
    try {
      final st = await ref.read(gatewayClientProvider).startWd14Download();
      if (!mounted) return;
      setState(() => _wd14Status = st);
      _wd14PollTimer ??= Timer.periodic(
        const Duration(seconds: 2),
        (_) => _loadWd14Status(),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('触发模型下载失败: $e')),
        );
      }
    }
  }

  @override
  void dispose() {
    _wd14PollTimer?.cancel();
    _downloadCancelToken?.cancel();
    _endpointsCtrl.dispose();
    _tokenCtrl.dispose();
    _winDirCtrl.dispose();
    _winTplCtrl.dispose();
    _softTagCtrl.dispose();
    super.dispose();
  }

  void _syncFromConfig() {
    final cfg = ref.read(connectionProvider).config;
    _endpointsCtrl.text = cfg.endpoints.join('\n');
    _tokenCtrl.text = cfg.apiToken;
    _winDirCtrl.text = cfg.windowsSaveDir;
    _winTplCtrl.text = cfg.windowsSaveTemplate;
  }

  Future<void> _saveConnection() async {
    final lines = _endpointsCtrl.text
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (lines.isEmpty) return;
    final curr = ref.read(connectionProvider).config;
    await ref.read(connectionProvider.notifier).updateConfig(
          curr.copyWith(
            endpoints: lines,
            apiToken: _tokenCtrl.text.trim(),
            windowsSaveDir: _winDirCtrl.text.trim(),
            windowsSaveTemplate: _winTplCtrl.text.trim(),
          ),
        );
    await ref.read(settingsProvider.notifier).load();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('连接与保存配置已更新并完成测速')),
      );
    }
  }

  bool _pixivLoggingIn = false;

  Future<void> _startInAppPixivLogin() async {
    if (_pixivLoggingIn) return;
    setState(() => _pixivLoggingIn = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final client = ref.read(gatewayClientProvider);
      final oauth = await client.startPixivOAuth();
      final stateId = oauth['stateId'] ?? '';
      final loginUrl = oauth['loginUrl'] ?? '';
      if (stateId.isEmpty || loginUrl.isEmpty) {
        throw Exception('未能生成 Pixiv 登录链接');
      }

      String? capturedCode;
      final isAndroid = !kIsWeb && Platform.isAndroid;

      if (isAndroid) {
        capturedCode = await _nativeChannel.invokeMethod<String>(
          'openPixivLogin',
          {'loginUrl': loginUrl},
        );
      } else {
        final uri = Uri.tryParse(loginUrl);
        if (uri != null) {
          await launchUrl(uri, mode: LaunchMode.externalApplication);
        }
        if (!mounted) return;
        final codeCtrl = TextEditingController();
        capturedCode = await showDialog<String>(
          context: context,
          builder: (ctx) => AlertDialog(
            backgroundColor: AppColors.bgCard,
            title: const Text('完成 Pixiv 浏览器登录'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '已在浏览器打开 Pixiv 官方登录页。\n登录完成后按 F12 → 网络，复制跳转到 pixiv://account/login?code=... 的链接或 code 粘贴到下方：',
                  style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: codeCtrl,
                  decoration: const InputDecoration(
                    labelText: '回调链接或 code',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, codeCtrl.text.trim()),
                child: const Text('换取并保存 Token'),
              ),
            ],
          ),
        );
        codeCtrl.dispose();
      }

      if (capturedCode == null || capturedCode.trim().isEmpty) {
        return;
      }

      final msg = await client.exchangePixivOAuth(
        stateId: stateId,
        code: capturedCode.trim(),
      );
      await ref.read(settingsProvider.notifier).load();
      if (mounted) {
        messenger.showSnackBar(SnackBar(content: Text(msg)));
      }
    } catch (e) {
      if (mounted) {
        messenger.showSnackBar(
          SnackBar(content: Text('Pixiv 登录失败: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _pixivLoggingIn = false);
    }
  }

  Future<void> _editSiteCredentials(SiteConfigItem site) async {
    final ctrls = {
      for (final f in site.credentialFields) f: TextEditingController(),
    };
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.bgCard,
        title: Text('${site.displayName} 凭据配置'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (site.siteKey == 'pixiv') ...[
              FilledButton.icon(
                onPressed: () {
                  Navigator.pop(ctx, false);
                  _startInAppPixivLogin();
                },
                icon: const Icon(Icons.login_rounded, size: 17),
                label: const Text('弹窗登录 Pixiv（自动获取并回填）'),
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.violet,
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                '或手动粘贴已有 refresh_token：',
                style: TextStyle(fontSize: 11.5, color: AppColors.textMuted),
              ),
              const SizedBox(height: 8),
            ],
            ...site.credentialFields.map(
              (field) => Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: TextField(
                  controller: ctrls[field],
                  decoration: InputDecoration(
                    labelText: field,
                    hintText: '留空则保持不变',
                    border: const OutlineInputBorder(),
                  ),
                ),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('保存凭据'),
          ),
        ],
      ),
    );
    if (saved == true) {
      final creds = <String, String>{};
      for (final entry in ctrls.entries) {
        final v = entry.value.text.trim();
        if (v.isNotEmpty) creds[entry.key] = v;
      }
      await ref.read(settingsProvider.notifier).updateSite(
            siteKey: site.siteKey,
            credentials: creds,
          );
    }
    for (final c in ctrls.values) {
      c.dispose();
    }
  }

  Future<void> _checkUpdates() async {
    if (_checkingUpdate) return;
    setState(() {
      _checkingUpdate = true;
      _pullResult = null;
    });
    try {
      UpdateCheckModel info;
      try {
        info = await ref
            .read(gatewayClientProvider)
            .checkUpdates(clientVersion: kAppVersion);
      } catch (_) {
        info = await GatewayClient.checkGithubDirectly(
          repo: kGithubRepo,
          clientVersion: kAppVersion,
        );
      }
      if (mounted) setState(() => _updateInfo = info);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('检查更新失败: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _checkingUpdate = false);
    }
  }

  Future<void> _pullBackendUpdates() async {
    if (_pullingUpdate) return;
    setState(() => _pullingUpdate = true);
    try {
      final res =
          await ref.read(gatewayClientProvider).pullBackendUpdates();
      if (mounted) {
        setState(() => _pullResult = res);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(res.message)),
        );
        if (res.updated) await _checkUpdates();
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('拉取更新失败: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _pullingUpdate = false);
    }
  }

  Future<void> _openExternalUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri != null) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  Future<void> _downloadAndInstallInApp(ReleaseAssetInfo asset) async {
    if (_downloadingUpdate) return;
    final isAndroid = !kIsWeb && Platform.isAndroid;
    final isWindows = !kIsWeb && Platform.isWindows;
    final cancelToken = CancelToken();

    setState(() {
      _downloadingUpdate = true;
      _downloadProgress = 0.0;
      _downloadStatus = '正在经网关下载 ${asset.name}...';
      _downloadCancelToken = cancelToken;
    });

    try {
      String savePath;
      if (isAndroid) {
        final dir = await _nativeChannel.invokeMethod<String>('getUpdatesDir');
        if (dir == null || dir.isEmpty) {
          throw Exception('无法获取应用更新缓存目录');
        }
        savePath = p.join(dir, asset.name);
      } else if (isWindows) {
        final dir = Directory(
          p.join(ref.read(connectionProvider).config.windowsSaveDir, 'updates'),
        );
        await dir.create(recursive: true);
        savePath = p.join(dir.path, asset.name);
      } else {
        await _openExternalUrl(asset.downloadUrl);
        return;
      }

      final url = (asset.proxyDownloadUrl != null &&
              asset.proxyDownloadUrl!.isNotEmpty)
          ? asset.proxyDownloadUrl!
          : asset.downloadUrl;

      await ref.read(gatewayClientProvider).downloadUpdateAsset(
        relativeOrAbsUrl: url,
        savePath: savePath,
        cancelToken: cancelToken,
        onProgress: (received, total) {
          if (!mounted) return;
          final effectiveTotal = total > 0 ? total : asset.sizeBytes;
          final ratio = effectiveTotal > 0
              ? (received / effectiveTotal).clamp(0.0, 1.0)
              : null;
          final recMb = (received / (1024 * 1024)).toStringAsFixed(1);
          final totMb = effectiveTotal > 0
              ? (effectiveTotal / (1024 * 1024)).toStringAsFixed(1)
              : '?';
          setState(() {
            _downloadProgress = ratio;
            _downloadStatus = ratio != null
                ? '应用内下载中：$recMb / $totMb MB (${(ratio * 100).toStringAsFixed(0)}%)'
                : '应用内下载中：$recMb MB';
          });
        },
      );

      if (!mounted) return;
      setState(() {
        _downloadingUpdate = false;
        _downloadProgress = 1.0;
        _downloadedApkPath = savePath;
        _downloadStatus = '下载完成：$savePath';
      });

      if (isAndroid) {
        await _triggerAndroidApkInstall(savePath);
      } else if (isWindows) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Windows 更新包已下载至: $savePath')),
        );
      }
    } catch (e) {
      if (!mounted) return;
      final cancelled = e is DioException && e.type == DioExceptionType.cancel;
      setState(() {
        _downloadingUpdate = false;
        _downloadProgress = null;
        _downloadStatus = cancelled ? '已取消下载' : '应用内下载失败: $e';
      });
    }
  }

  Future<void> _triggerAndroidApkInstall(String apkPath) async {
    try {
      final status = await _nativeChannel.invokeMethod<String>(
        'installApk',
        {'path': apkPath},
      );
      if (!mounted) return;
      if (status == 'PERMISSION_REQUIRED') {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('请开启「允许安装未知来源应用」，返回后点击「立即安装」即可'),
            duration: Duration(seconds: 4),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('调起安装器失败: $e')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(connectionProvider);
    final settings = ref.watch(settingsProvider);

    if (!_syncedControllers) {
      _syncedControllers = true;
      _syncFromConfig();
    }

    final isAndroid = !kIsWeb && Platform.isAndroid;
    final isWindows = !kIsWeb && Platform.isWindows;
    final data = settings.data;
    final cacheStats = data?.cacheStats ?? {};
    final online = conn.probe?.reachable == true;

    return Scaffold(
      backgroundColor: AppColors.bgObsidian,
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(14, 14, 14, 24),
          children: [
            Row(
              children: [
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '系统与安全设置',
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      SizedBox(height: 2),
                      Text(
                        '4 大核心分组 · 连接、安全、图源、OTA 更新',
                        style: TextStyle(
                          fontSize: 12,
                          color: AppColors.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '重新拉取网关配置',
                  icon: const Icon(Icons.refresh_rounded),
                  onPressed: () async {
                    await ref.read(connectionProvider.notifier).probeNow();
                    await ref.read(settingsProvider.notifier).load();
                  },
                ),
              ],
            ),

            const SizedBox(height: 14),

            // 1. Gateway Connection Card
            _SettingsGroupCard(
              icon: Icons.lan_rounded,
              title: '1. 网关连接（LAN / Tailscale 自动择优）',
              badge: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: (online ? AppColors.emerald : AppColors.rose)
                      .withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  online ? '● ${conn.probe!.latencyMs}ms' : '● 离线',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: online ? AppColors.emerald : AppColors.rose,
                  ),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '当前节点：${conn.activeEndpoint}',
                    style: const TextStyle(
                      fontSize: 12,
                      color: AppColors.textSecondary,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _endpointsCtrl,
                    maxLines: 2,
                    style: const TextStyle(fontSize: 12.5, fontFamily: 'monospace'),
                    decoration: const InputDecoration(
                      labelText: '候选地址（每行一个：内网 IP 优先，其次 Tailscale）',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _tokenCtrl,
                    obscureText: true,
                    style: const TextStyle(fontSize: 12.5),
                    decoration: const InputDecoration(
                      labelText: '访问密钥 (X-API-Token)',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: _saveConnection,
                          icon: const Icon(Icons.save_rounded, size: 17),
                          label: const Text('保存并测速'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      OutlinedButton.icon(
                        onPressed: () => showNetworkDiagnosticsSheet(context),
                        icon: const Icon(Icons.monitor_heart_outlined, size: 17),
                        label: const Text('诊断'),
                      ),
                    ],
                  ),
                ],
              ),
            ),

            const SizedBox(height: 12),

            // 2. Safety & Blacklist Card
            _SettingsGroupCard(
              icon: Icons.shield_rounded,
              title: '2. 安全合规与自定义屏蔽词',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(
                      '后端硬黑名单（${data?.hardBlacklistCount ?? 0} 条）',
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    subtitle: Text(
                      (data?.hardBlacklistEnforced ?? true)
                          ? '当前已启用：强制屏蔽未成年、极端暴力、Deepfake 等标签'
                          : '当前已关闭：后端不再执行硬黑名单拦截',
                      style: const TextStyle(
                        fontSize: 11,
                        color: AppColors.textMuted,
                      ),
                    ),
                    value: data?.hardBlacklistEnforced ?? true,
                    onChanged: data == null
                        ? null
                        : (value) async {
                            if (!value) {
                              final ok = await showDialog<bool>(
                                context: context,
                                builder: (ctx) => AlertDialog(
                                  title: const Text('关闭硬黑名单？'),
                                  content: const Text(
                                    '关闭后，后端将不再过滤涉未成年、极端血腥、真实人物换脸等硬黑名单标签。请确认你了解并自行承担相关风险。',
                                  ),
                                  actions: [
                                    TextButton(
                                      onPressed: () =>
                                          Navigator.of(ctx).pop(false),
                                      child: const Text('取消'),
                                    ),
                                    FilledButton(
                                      onPressed: () => Navigator.of(ctx).pop(true),
                                      child: const Text('确认关闭'),
                                    ),
                                  ],
                                ),
                              );
                              if (ok != true || !mounted) return;
                            }
                            await ref
                                .read(settingsProvider.notifier)
                                .setHardBlacklistEnabled(value);
                          },
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _softTagCtrl,
                          style: const TextStyle(fontSize: 13),
                          decoration: const InputDecoration(
                            hintText: '添加自定义软屏蔽词（如 monochrome）',
                            isDense: true,
                            border: OutlineInputBorder(),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.tonal(
                        onPressed: () async {
                          final v = _softTagCtrl.text.trim();
                          if (v.isEmpty) return;
                          _softTagCtrl.clear();
                          await ref
                              .read(settingsProvider.notifier)
                              .addSoftBlockedTag(v);
                        },
                        child: const Text('添加'),
                      ),
                    ],
                  ),
                  if ((data?.softBlockedTags ?? []).isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: data!.softBlockedTags
                          .map(
                            (t) => InputChip(
                              visualDensity: VisualDensity.compact,
                              label: Text(t, style: const TextStyle(fontSize: 12)),
                              onDeleted: () {
                                final next =
                                    List<String>.from(data.softBlockedTags)
                                      ..remove(t);
                                ref
                                    .read(settingsProvider.notifier)
                                    .replaceSoftBlockedTags(next);
                              },
                            ),
                          )
                          .toList(),
                    ),
                  ],
                  if (isAndroid) ...[
                    const Divider(height: 20),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text(
                        '防截屏与后台任务防窥 (FLAG_SECURE)',
                        style: TextStyle(fontSize: 13),
                      ),
                      subtitle: const Text(
                        '默认关闭以方便日常截图；需要隐私保护时开启',
                        style: TextStyle(fontSize: 11, color: AppColors.textMuted),
                      ),
                      value: conn.config.androidFlagSecure,
                      onChanged: (val) => ref
                          .read(connectionProvider.notifier)
                          .updateConfig(
                            conn.config.copyWith(androidFlagSecure: val),
                            reprobe: false,
                          ),
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text(
                        '启动应用生物识别锁（指纹 / 面容 / 设备锁）',
                        style: TextStyle(fontSize: 13),
                      ),
                      subtitle: const Text(
                        '开启后每次启动 App 需通过系统指纹或设备密码解锁',
                        style: TextStyle(fontSize: 11, color: AppColors.textMuted),
                      ),
                      value: conn.config.androidBiometricLock,
                      onChanged: (val) async {
                        if (val) {
                          final ok = await _nativeChannel.invokeMethod<bool>(
                            'authenticateBiometric',
                            {
                              'title': '启用生物识别应用锁',
                              'subtitle': '请先验证一次指纹或设备锁以确认开启',
                            },
                          );
                          if (ok != true) return;
                        }
                        await ref
                            .read(connectionProvider.notifier)
                            .updateConfig(
                              conn.config.copyWith(androidBiometricLock: val),
                              reprobe: false,
                            );
                      },
                    ),
                  ],
                ],
              ),
            ),

            const SizedBox(height: 12),

            // 3b. Local WD14 ONNX Auto-Tagger Engine
            _SettingsGroupCard(
              icon: Icons.auto_awesome_rounded,
              title: '本地 WD14 / WD v3 AI 打标引擎 (ONNX)',
              badge: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: ((_wd14Status?.ready == true)
                          ? AppColors.emerald
                          : AppColors.amber)
                      .withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  _wd14Status == null
                      ? '未检测'
                      : _wd14Status!.ready
                          ? '已就绪'
                          : _wd14Status!.downloadState == 'downloading'
                              ? '下载中 ${(_wd14Status!.downloadProgress * 100).round()}%'
                              : '待下载模型',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: (_wd14Status?.ready == true)
                        ? AppColors.emerald
                        : AppColors.amber,
                  ),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '模型：${_wd14Status?.modelRepo ?? 'SmilingWolf/wd-vit-tagger-v3'}\n'
                    '推理运行时：${_wd14Status?.runtimeAvailable == true ? 'onnxruntime 已安装' : '未安装'} · '
                    '加速后端：${_wd14Status?.availableProviders.join(', ') ?? '-'}',
                    style: const TextStyle(
                      fontSize: 12,
                      color: AppColors.textSecondary,
                      height: 1.45,
                    ),
                  ),
                  if (_wd14Status?.downloadState == 'downloading') ...[
                    const SizedBox(height: 8),
                    LinearProgressIndicator(
                      value: _wd14Status!.downloadProgress.clamp(0.0, 1.0),
                      color: AppColors.violet,
                      backgroundColor: AppColors.bgElevated,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _wd14Status!.downloadMessage,
                      style: const TextStyle(
                        fontSize: 11,
                        color: AppColors.textMuted,
                      ),
                    ),
                  ],
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      if (_wd14Status?.modelPresent != true)
                        FilledButton.icon(
                          onPressed: _wd14Status?.downloadState == 'downloading'
                              ? null
                              : _startWd14Download,
                          icon: const Icon(Icons.cloud_download_rounded, size: 16),
                          label: const Text('一键下载模型 (~350MB)'),
                        ),
                      OutlinedButton.icon(
                        onPressed: _loadingWd14 ? null : _loadWd14Status,
                        icon: const Icon(Icons.refresh_rounded, size: 16),
                        label: const Text('刷新状态'),
                      ),
                    ],
                  ),
                ],
              ),
            ),

            const SizedBox(height: 12),

            // 3. Site Sources & Credentials
            if (data != null)
              _SettingsGroupCard(
                icon: Icons.public_rounded,
                title: '3. 图源开关与 API Key 管理',
                badge: Text(
                  '已启用 ${data.sites.where((s) => s.enabled).length}/${data.sites.length}',
                  style: const TextStyle(
                    fontSize: 11,
                    color: AppColors.textSecondary,
                  ),
                ),
                child: Column(
                  children: data.sites.map((site) {
                    return ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        '${site.displayName}${site.nsfwOnly ? ' (隐私向)' : ''}',
                        style: const TextStyle(fontSize: 13),
                      ),
                      subtitle: Text(
                        '${site.protocol}${site.hasCredentials ? ' · 已配凭据' : ''}',
                        style: const TextStyle(
                          fontSize: 11,
                          color: AppColors.textMuted,
                        ),
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (site.siteKey == 'pixiv')
                            TextButton(
                              onPressed:
                                  _pixivLoggingIn ? null : _startInAppPixivLogin,
                              style: TextButton.styleFrom(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 4,
                                ),
                                minimumSize: Size.zero,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                              child: Text(
                                _pixivLoggingIn
                                    ? '登录中...'
                                    : (site.hasCredentials ? '重登' : '登录'),
                                style: const TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          if (site.credentialFields.isNotEmpty)
                            IconButton(
                              tooltip: '配置 API Key',
                              icon: Icon(
                                site.hasCredentials
                                    ? Icons.vpn_key_rounded
                                    : Icons.vpn_key_outlined,
                                size: 18,
                                color: site.hasCredentials
                                    ? AppColors.emerald
                                    : AppColors.textSecondary,
                              ),
                              onPressed: () => _editSiteCredentials(site),
                            ),
                          Switch(
                            value: site.enabled,
                            onChanged: (val) => ref
                                .read(settingsProvider.notifier)
                                .updateSite(siteKey: site.siteKey, enabled: val),
                          ),
                        ],
                      ),
                    );
                  }).toList(),
                ),
              ),

            if (isWindows) ...[
              const SizedBox(height: 12),
              _SettingsGroupCard(
                icon: Icons.folder_rounded,
                title: 'Windows 本地归档目录',
                child: Column(
                  children: [
                    TextField(
                      controller: _winDirCtrl,
                      decoration: const InputDecoration(
                        labelText: '本地保存根目录',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _winTplCtrl,
                      decoration: const InputDecoration(
                        labelText: '文件模板 ({rating}/{artist}/{source}_{id}.{ext})',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.centerRight,
                      child: FilledButton.tonal(
                        onPressed: _saveConnection,
                        child: const Text('保存路径'),
                      ),
                    ),
                  ],
                ),
              ),
            ],

            const SizedBox(height: 12),

            // 4. GitHub Hosted OTA Update & Cache Card
            _SettingsGroupCard(
              icon: Icons.system_update_alt_rounded,
              title: '4. GitHub 在线更新与磁盘缓存',
              badge: Text(
                'v$kAppVersion',
                style: const TextStyle(
                  fontSize: 11,
                  color: Color(0xFFA599FF),
                  fontWeight: FontWeight.w600,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Cache strip
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '网关 WebP 缩略图缓存：${cacheStats['fileCount'] ?? 0} 张 · ${cacheStats['sizeMb'] ?? 0} MB / ${cacheStats['maxGb'] ?? 5} GB',
                          style: const TextStyle(
                            fontSize: 12,
                            color: AppColors.textSecondary,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: () async {
                          final messenger = ScaffoldMessenger.of(context);
                          await ref.read(settingsProvider.notifier).clearCache();
                          if (context.mounted) {
                            messenger.showSnackBar(
                              const SnackBar(content: Text('已清理网关缩略图缓存')),
                            );
                          }
                        },
                        child: const Text('清理'),
                      ),
                    ],
                  ),
                  const Divider(height: 16),
                  Text(
                    '托管仓库：$kGithubRepo',
                    style: const TextStyle(
                      fontSize: 11.5,
                      color: AppColors.textMuted,
                    ),
                  ),
                  if (_updateInfo != null) ...[
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        if (_updateInfo!.currentCommit != null)
                          Chip(
                            visualDensity: VisualDensity.compact,
                            label: Text(
                              '后端 ${_updateInfo!.currentCommit}',
                              style: const TextStyle(fontSize: 11),
                            ),
                          ),
                        if (_updateInfo!.latestReleaseTag != null)
                          Chip(
                            visualDensity: VisualDensity.compact,
                            label: Text(
                              '最新 Release ${_updateInfo!.latestReleaseTag}',
                              style: const TextStyle(fontSize: 11),
                            ),
                          ),
                        Chip(
                          visualDensity: VisualDensity.compact,
                          label: Text(
                            _updateInfo!.hasBackendUpdate
                                ? '后端可更新 (落后 ${_updateInfo!.behindCommits} 提交)'
                                : '后端已是最新',
                            style: const TextStyle(fontSize: 11),
                          ),
                        ),
                      ],
                    ),
                    if (_updateInfo!.warning != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Text(
                          _updateInfo!.warning!,
                          style: const TextStyle(
                            fontSize: 11.5,
                            color: AppColors.rose,
                          ),
                        ),
                      ),
                  ],
                  if (_pullResult != null)
                    Container(
                      width: double.infinity,
                      margin: const EdgeInsets.only(top: 8),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: AppColors.bgObsidian,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        _pullResult!.message,
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                  if (_downloadingUpdate || _downloadStatus.isNotEmpty)
                    Container(
                      width: double.infinity,
                      margin: const EdgeInsets.only(top: 8),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: AppColors.bgObsidian,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _downloadStatus,
                            style: const TextStyle(fontSize: 12),
                          ),
                          if (_downloadingUpdate) ...[
                            const SizedBox(height: 6),
                            LinearProgressIndicator(
                              value: _downloadProgress,
                              color: AppColors.violet,
                            ),
                          ],
                          if (!_downloadingUpdate &&
                              isAndroid &&
                              _downloadedApkPath != null) ...[
                            const SizedBox(height: 8),
                            FilledButton.icon(
                              onPressed: () => _triggerAndroidApkInstall(
                                _downloadedApkPath!,
                              ),
                              icon: const Icon(
                                Icons.install_mobile_rounded,
                                size: 17,
                              ),
                              label: const Text('立即调用系统安装器更新'),
                            ),
                          ],
                        ],
                      ),
                    ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.icon(
                        onPressed: (_checkingUpdate || _downloadingUpdate)
                            ? null
                            : _checkUpdates,
                        icon: _checkingUpdate
                            ? const SizedBox(
                                width: 15,
                                height: 15,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(Icons.refresh_rounded, size: 17),
                        label: const Text('检查更新'),
                      ),
                      FilledButton.tonalIcon(
                        onPressed:
                            (_pullingUpdate || _downloadingUpdate || !online)
                                ? null
                                : _pullBackendUpdates,
                        icon: const Icon(Icons.cloud_download_rounded, size: 17),
                        label: const Text('拉取后端 (Git Pull)'),
                      ),
                      Builder(
                        builder: (_) {
                          final platform = isAndroid
                              ? 'android'
                              : (isWindows ? 'windows' : 'other');
                          final matched = _updateInfo?.assets
                              .where((a) => a.platform == platform)
                              .toList();
                          final hasAsset =
                              matched != null && matched.isNotEmpty;
                          if (_downloadingUpdate) {
                            return OutlinedButton.icon(
                              onPressed: () => _downloadCancelToken?.cancel(),
                              icon: const Icon(Icons.close_rounded, size: 17),
                              label: const Text('取消下载'),
                            );
                          }
                          if (hasAsset) {
                            return FilledButton.icon(
                              onPressed: () =>
                                  _downloadAndInstallInApp(matched.first),
                              icon: const Icon(
                                Icons.system_update_rounded,
                                size: 17,
                              ),
                              label: Text(
                                _updateInfo?.hasClientUpdate == true
                                    ? '应用内更新 (${_updateInfo!.latestReleaseTag})'
                                    : '重下安装包 (${_updateInfo!.latestReleaseTag ?? ''})',
                              ),
                            );
                          }
                          return OutlinedButton.icon(
                            onPressed: () => _openExternalUrl(
                              _updateInfo?.latestReleaseUrl ??
                                  'https://github.com/$kGithubRepo/releases',
                            ),
                            icon: const Icon(Icons.open_in_new_rounded, size: 16),
                            label: const Text('Releases'),
                          );
                        },
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SettingsGroupCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final Widget? badge;
  final Widget child;

  const _SettingsGroupCard({
    required this.icon,
    required this.title,
    this.badge,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.bgCard,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 18, color: const Color(0xFFA599FF)),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              ?badge,
            ],
          ),
          const SizedBox(height: 12),
          child,
        ],
      ),
    );
  }
}
