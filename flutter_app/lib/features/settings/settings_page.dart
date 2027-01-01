import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/gateway_client.dart';
import '../../core/local_prefs.dart';
import '../../core/models.dart';
import '../../core/providers.dart';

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
  UpdateCheckModel? _updateInfo;
  UpdatePullModel? _pullResult;

  @override
  void dispose() {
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
        const SnackBar(content: Text('连接配置已保存并重新测速')),
      );
    }
  }

  Future<void> _editSiteCredentials(SiteConfigItem site) async {
    final ctrls = {
      for (final f in site.credentialFields) f: TextEditingController(),
    };
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('${site.displayName} 凭据配置'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: site.credentialFields
              .map(
                (field) => Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: TextField(
                    controller: ctrls[field],
                    decoration: InputDecoration(
                      labelText: field,
                      hintText: '留空则保持不变或清除',
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ),
              )
              .toList(),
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
        // Always try gateway first (works over Tailscale even when phone cannot reach GitHub directly)
        info = await ref
            .read(gatewayClientProvider)
            .checkUpdates(clientVersion: kAppVersion);
      } catch (_) {
        info = await GatewayClient.checkGithubDirectly(
          repo: kGithubRepo,
          clientVersion: kAppVersion,
        );
      }
      if (mounted) {
        setState(() => _updateInfo = info);
      }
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
        if (res.updated) {
          await _checkUpdates();
        }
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

    return Scaffold(
      appBar: AppBar(
        title: const Text('系统与安全设置'),
        actions: [
          IconButton(
            tooltip: '重新拉取网关设置',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: () async {
              await ref.read(connectionProvider.notifier).probeNow();
              await ref.read(settingsProvider.notifier).load();
            },
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(14),
        children: [
          // 1. Gateway Connection Card (LAN + Tailscale auto-probe)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.lan_rounded),
                      const SizedBox(width: 8),
                      Text(
                        '聚合网关连接（LAN / Tailscale 自动择优）',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      Chip(
                        avatar: Icon(
                          conn.probe?.reachable == true
                              ? Icons.check_circle
                              : Icons.error_outline,
                          color: conn.probe?.reachable == true
                              ? Colors.green
                              : Colors.redAccent,
                          size: 18,
                        ),
                        label: Text(
                          conn.probing
                              ? '正在探测节点...'
                              : conn.probe?.reachable == true
                                  ? '已连接 ${conn.activeEndpoint} (${conn.probe!.latencyMs}ms)'
                                  : '未连通 ${conn.activeEndpoint}',
                        ),
                      ),
                      if (conn.probe?.reachable == true)
                        Chip(
                          label: Text(
                            conn.probe!.booruBridgeOk
                                ? 'booru-bridge 正常'
                                : 'booru-bridge 离线',
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _endpointsCtrl,
                    maxLines: 3,
                    decoration: const InputDecoration(
                      labelText: '候选网关地址（每行一个，优先内网 IP，其次 Tailscale 100.x.x.x）',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _tokenCtrl,
                    obscureText: true,
                    decoration: const InputDecoration(
                      labelText: '私有访问密钥 (X-API-Token)',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Align(
                    alignment: Alignment.centerRight,
                    child: FilledButton.icon(
                      onPressed: _saveConnection,
                      icon: const Icon(Icons.save_rounded),
                      label: const Text('保存并测速连接'),
                    ),
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(height: 12),

          // 2. Safety Mode & Hard/Soft Blacklist Card
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.shield_rounded),
                      const SizedBox(width: 8),
                      Text(
                        '内容分级隔离与全局屏蔽词',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  SegmentedButton<SafetyMode>(
                    segments: SafetyMode.values
                        .map(
                          (m) => ButtonSegment(
                            value: m,
                            label: Text(m.labelZh),
                          ),
                        )
                        .toList(),
                    selected: {settings.effectiveSafetyMode},
                    onSelectionChanged: (sel) {
                      ref
                          .read(settingsProvider.notifier)
                          .setSafetyMode(sel.first);
                    },
                  ),
                  const SizedBox(height: 10),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.lock_rounded, color: Colors.green),
                    title: const Text('后端硬编码全局黑名单（不可关闭）'),
                    subtitle: Text(
                      '已强制生效 ${data?.hardBlacklistCount ?? conn.probe?.hardBlacklistCount ?? 48} 条合规底线规则，涵盖全档安全模式。',
                    ),
                  ),
                  const Divider(),
                  Text('自定义软屏蔽词', style: Theme.of(context).textTheme.titleSmall),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _softTagCtrl,
                          decoration: const InputDecoration(
                            hintText: '输入要屏蔽的标签（如 monochrome）',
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
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: (data?.softBlockedTags ?? []).map((t) {
                      return InputChip(
                        label: Text(t),
                        onDeleted: () {
                          final next = List<String>.from(
                            data?.softBlockedTags ?? [],
                          )..remove(t);
                          ref
                              .read(settingsProvider.notifier)
                              .replaceSoftBlockedTags(next);
                        },
                      );
                    }).toList(),
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(height: 12),

          // 3. Site Sources Toggle & Credentials
          if (data != null)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.public_rounded),
                        const SizedBox(width: 8),
                        Text(
                          '多源图站开关与凭据管理',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    ...data.sites.map((site) {
                      return ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          '${site.displayName}${site.nsfwOnly ? ' (仅成人向)' : ''}',
                        ),
                        subtitle: Text(
                          '协议: ${site.protocol} · 限流 ${site.rateLimitMs}ms${site.hasCredentials ? ' · 已配凭据' : ''}',
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (site.credentialFields.isNotEmpty)
                              IconButton(
                                tooltip: '配置 API Key / 账号',
                                icon: Icon(
                                  site.hasCredentials
                                      ? Icons.vpn_key_rounded
                                      : Icons.vpn_key_outlined,
                                ),
                                onPressed: () => _editSiteCredentials(site),
                              ),
                            Switch(
                              value: site.enabled,
                              onChanged: (val) => ref
                                  .read(settingsProvider.notifier)
                                  .updateSite(
                                    siteKey: site.siteKey,
                                    enabled: val,
                                  ),
                            ),
                          ],
                        ),
                      );
                    }),
                  ],
                ),
              ),
            ),

          const SizedBox(height: 12),

          // 4. Platform-Specific Settings (Windows Save Archive / Android Privacy)
          if (isWindows)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Windows 本地归档下载配置',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: _winDirCtrl,
                      decoration: const InputDecoration(
                        labelText: '本地保存根目录',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: _winTplCtrl,
                      decoration: const InputDecoration(
                        labelText: '子路径与文件名模板',
                        helperText: '支持 {rating} {artist} {source} {id} {ext}',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.centerRight,
                      child: FilledButton.tonal(
                        onPressed: _saveConnection,
                        child: const Text('保存归档路径'),
                      ),
                    ),
                  ],
                ),
              ),
            ),

          if (isAndroid)
            Card(
              child: SwitchListTile(
                secondary: const Icon(Icons.privacy_tip_rounded),
                title: const Text('Android 防截屏与后台任务预览模糊 (FLAG_SECURE)'),
                subtitle: const Text('切后台时隐藏多任务缩略图，保护隐私'),
                value: conn.config.androidFlagSecure,
                onChanged: (val) {
                  ref.read(connectionProvider.notifier).updateConfig(
                        conn.config.copyWith(androidFlagSecure: val),
                        reprobe: false,
                      );
                },
              ),
            ),

          const SizedBox(height: 12),

          // 5. Gateway WebP Thumbnail LRU Cache
          Card(
            child: ListTile(
              leading: const Icon(Icons.storage_rounded),
              title: const Text('网关 WebP 缩略图本地磁盘缓存'),
              subtitle: Text(
                '已缓存 ${cacheStats['fileCount'] ?? 0} 张 · ${cacheStats['sizeMb'] ?? 0} MB / 上限 ${cacheStats['maxGb'] ?? 5} GB (TTL ${cacheStats['ttlDays'] ?? 7} 天)',
              ),
              trailing: FilledButton.tonal(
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
            ),
          ),

          const SizedBox(height: 12),

          // 6. GitHub Hosted Self-Update Card (Backend Git Pull + Client Release APK/EXE)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.system_update_alt_rounded),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '软件更新与代码拉取（GitHub 托管）',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '当前客户端版本: v$kAppVersion · 托管仓库: $kGithubRepo',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  if (_updateInfo != null) ...[
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        if (_updateInfo!.currentCommit != null)
                          Chip(
                            label: Text(
                              '本地提交: ${_updateInfo!.currentCommit}',
                            ),
                          ),
                        if (_updateInfo!.remoteCommit != null)
                          Chip(
                            label: Text(
                              'GitHub 最新: ${_updateInfo!.remoteCommit}',
                            ),
                          ),
                        Chip(
                          avatar: Icon(
                            _updateInfo!.hasBackendUpdate
                                ? Icons.download_for_offline_rounded
                                : Icons.check_circle_outline,
                            size: 18,
                            color: _updateInfo!.hasBackendUpdate
                                ? Colors.amber
                                : Colors.green,
                          ),
                          label: Text(
                            _updateInfo!.hasBackendUpdate
                                ? '后端可更新 (落后 ${_updateInfo!.behindCommits} 个提交)'
                                : '后端代码已是最新',
                          ),
                        ),
                        if (_updateInfo!.latestReleaseTag != null)
                          Chip(
                            avatar: Icon(
                              _updateInfo!.hasClientUpdate
                                  ? Icons.new_releases_rounded
                                  : Icons.verified_rounded,
                              size: 18,
                              color: _updateInfo!.hasClientUpdate
                                  ? Colors.lightBlueAccent
                                  : Colors.green,
                            ),
                            label: Text(
                              '最新 Release: ${_updateInfo!.latestReleaseTag}',
                            ),
                          ),
                      ],
                    ),
                    if (_updateInfo!.remoteCommitMessage != null) ...[
                      const SizedBox(height: 6),
                      Text(
                        '最新提交说明: ${_updateInfo!.remoteCommitMessage}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                    if (_updateInfo!.warning != null) ...[
                      const SizedBox(height: 6),
                      Text(
                        _updateInfo!.warning!,
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ],
                  ],
                  if (_pullResult != null) ...[
                    const SizedBox(height: 10),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: Theme.of(context)
                            .colorScheme
                            .surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _pullResult!.message,
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                          if (_pullResult!.output.isNotEmpty) ...[
                            const SizedBox(height: 4),
                            Text(
                              _pullResult!.output,
                              style: const TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 11,
                              ),
                            ),
                          ],
                          if (_pullResult!.depsChanged)
                            const Padding(
                              padding: EdgeInsets.only(top: 4),
                              child: Text(
                                '提示: 检测到依赖清单有变更，重启前请更新 pip / npm 依赖。',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: Colors.amber,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.icon(
                        onPressed: _checkingUpdate ? null : _checkUpdates,
                        icon: _checkingUpdate
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(Icons.refresh_rounded),
                        label: const Text('检查 GitHub 更新'),
                      ),
                      FilledButton.tonalIcon(
                        onPressed: (_pullingUpdate ||
                                conn.probe?.reachable != true)
                            ? null
                            : _pullBackendUpdates,
                        icon: _pullingUpdate
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(Icons.cloud_download_rounded),
                        label: const Text('拉取后端最新代码 (Git Pull)'),
                      ),
                      OutlinedButton.icon(
                        onPressed: () {
                          final platform = isAndroid
                              ? 'android'
                              : (isWindows ? 'windows' : 'other');
                          final matched = _updateInfo?.assets
                              .where((a) => a.platform == platform)
                              .toList();
                          String targetUrl;
                          if (matched != null && matched.isNotEmpty) {
                            final asset = matched.first;
                            if (asset.proxyDownloadUrl != null &&
                                asset.proxyDownloadUrl!.isNotEmpty) {
                              final base = conn.activeEndpoint.endsWith('/')
                                  ? conn.activeEndpoint.substring(
                                      0, conn.activeEndpoint.length - 1)
                                  : conn.activeEndpoint;
                              targetUrl = '$base${asset.proxyDownloadUrl}';
                            } else {
                              targetUrl = asset.downloadUrl;
                            }
                          } else {
                            targetUrl = _updateInfo?.latestReleaseUrl ??
                                'https://github.com/$kGithubRepo/releases';
                          }
                          _openExternalUrl(targetUrl);
                        },
                        icon: const Icon(Icons.download_rounded),
                        label: Text(
                          _updateInfo?.hasClientUpdate == true
                              ? '经网关中转下载新版 (${_updateInfo!.latestReleaseTag})'
                              : '查看 / 下载 GitHub Release',
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
