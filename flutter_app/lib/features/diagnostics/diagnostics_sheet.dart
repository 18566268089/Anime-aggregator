import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/gateway_client.dart';
import '../../core/image_cache.dart';
import '../../core/local_prefs.dart';
import '../../core/models.dart';
import '../../core/providers.dart';

Future<void> showNetworkDiagnosticsSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    useSafeArea: true,
    builder: (_) => const _DiagnosticsSheet(),
  );
}

class _DiagnosticsSheet extends ConsumerStatefulWidget {
  const _DiagnosticsSheet();

  @override
  ConsumerState<_DiagnosticsSheet> createState() => _DiagnosticsSheetState();
}

class _DiagnosticsSheetState extends ConsumerState<_DiagnosticsSheet> {
  bool _running = false;
  List<HealthProbeResult> _endpointResults = const [];
  String? _selectedEndpoint;
  DiagnosticsModel? _serverDiag;
  String? _serverError;
  ImageProxyCheckResult? _imageCheck;
  DateTime? _finishedAt;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _runAll());
  }

  Future<void> _runAll() async {
    if (_running) return;
    setState(() {
      _running = true;
      _serverDiag = null;
      _serverError = null;
      _imageCheck = null;
    });

    final conn = ref.read(connectionProvider);
    final probes = await GatewayClient.probeAllEndpoints(conn.config.endpoints);
    final healthy = probes.where((p) => p.reachable).toList()
      ..sort((a, b) => a.latencyMs.compareTo(b.latencyMs));
    final bestEndpoint =
        healthy.isNotEmpty ? healthy.first.endpoint : conn.activeEndpoint;

    if (mounted) {
      setState(() {
        _endpointResults = probes;
        _selectedEndpoint = bestEndpoint;
      });
    }

    if (healthy.isEmpty) {
      if (mounted) {
        setState(() {
          _serverError = '所有候选网关地址均无法连通（请检查手机 Tailscale 是否在线、Wi-Fi 是否同网段、电脑后端是否运行）';
          _running = false;
          _finishedAt = DateTime.now();
        });
      }
      return;
    }

    // Also sync active endpoint if a faster/reachable one was found
    if (bestEndpoint != conn.activeEndpoint || conn.probe?.reachable != true) {
      await ref.read(connectionProvider.notifier).probeNow();
    }

    final client = GatewayClient(
      baseUrl: bestEndpoint,
      apiToken: conn.config.apiToken,
    );

    try {
      final diag = await client.runDiagnostics();
      if (mounted) {
        setState(() => _serverDiag = diag);
      }

      if (diag.sampleThumbUrl != null && diag.sampleThumbUrl!.isNotEmpty) {
        final imgRes = await client.testImageProxy(diag.sampleThumbUrl!);
        if (mounted) {
          setState(() => _imageCheck = imgRes);
        }
      }
    } catch (e) {
      if (mounted) {
        final msg = e.toString();
        setState(() {
          _serverError = msg.contains('401')
              ? 'X-API-Token 鉴权失败 (HTTP 401)：请检查设置页密钥是否与电脑 .env 一致'
              : '后端诊断接口异常: $msg';
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _running = false;
          _finishedAt = DateTime.now();
        });
      }
    }
  }

  String _buildPlainTextReport() {
    final buf = StringBuffer();
    buf.writeln('=== Anime Aggregator 网络诊断报告 ===');
    buf.writeln('客户端版本: v$kAppVersion');
    buf.writeln('诊断时间: ${_finishedAt?.toIso8601String() ?? '-'}');
    buf.writeln('当前选中节点: ${_selectedEndpoint ?? '-'}');
    buf.writeln('\n[1. 候选节点连通性]');
    for (final p in _endpointResults) {
      buf.writeln(
        '- ${p.endpoint}: ${p.reachable ? 'OK (${p.latencyMs}ms, bridge=${p.booruBridgeOk})' : 'FAIL (${p.latencyMs}ms) ${p.errorMessage ?? ''}'}',
      );
    }
    if (_serverError != null) {
      buf.writeln('\n[2. 网关诊断错误]\n$_serverError');
    }
    if (_serverDiag != null) {
      final d = _serverDiag!;
      buf.writeln('\n[2. 网关与电脑代理]');
      buf.writeln(
        '- Gateway v${d.gatewayVersion} | booru-bridge: ${d.booruBridgeOk} | proxy(${d.proxyConfigured ?? 'none'}): ${d.proxyReachable} | safety: ${d.safetyMode.name}',
      );
      buf.writeln('\n[3. 缩略图反代通道实测]');
      if (_imageCheck != null) {
        final ic = _imageCheck!;
        buf.writeln(
          '- ${ic.ok ? 'OK' : 'FAIL'} | HTTP ${ic.statusCode} | ${ic.latencyMs}ms | ${ic.bytes} bytes | cache=${ic.cacheStatus ?? '-'} ${ic.errorMessage ?? ''}',
        );
      } else {
        buf.writeln('- 未获得测试样本图');
      }
      buf.writeln('\n[4. 图源连通性]');
      for (final s in d.sites.where((e) => e.enabled)) {
        buf.writeln(
          '- ${s.displayName}: ${s.ok ? 'OK' : 'WARN'} (${s.latencyMs}ms, ${s.itemCount}条) ${s.statusNote}',
        );
      }
    }
    return buf.toString();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.82,
      minChildSize: 0.5,
      maxChildSize: 0.95,
      builder: (_, scrollCtrl) => Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Row(
              children: [
                const Icon(Icons.monitor_heart_rounded),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '网络与加载诊断中心',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      Text(
                        _running
                            ? '正在逐项检测节点、Token、图源与缩略图通道...'
                            : '快速定位连不上网关 / 图片转圈加载不出的具体原因',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '复制诊断报告',
                  icon: const Icon(Icons.copy_rounded),
                  onPressed: _running
                      ? null
                      : () async {
                          final messenger = ScaffoldMessenger.of(context);
                          await Clipboard.setData(
                            ClipboardData(text: _buildPlainTextReport()),
                          );
                          if (context.mounted) {
                            messenger.showSnackBar(
                              const SnackBar(content: Text('已复制诊断报告到剪贴板')),
                            );
                          }
                        },
                ),
              ],
            ),
          ),
          if (_running) const LinearProgressIndicator(),
          Expanded(
            child: ListView(
              controller: scrollCtrl,
              padding: const EdgeInsets.all(14),
              children: [
                // Stage 1: Candidate Endpoints
                _SectionCard(
                  title: '1. 手机 → 电脑网关连通性（LAN / Tailscale）',
                  icon: Icons.router_rounded,
                  child: Column(
                    children: _endpointResults.map((p) {
                      return ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(
                          p.reachable
                              ? Icons.check_circle_rounded
                              : Icons.cancel_rounded,
                          color: p.reachable ? Colors.green : cs.error,
                        ),
                        title: Text(p.endpoint),
                        subtitle: Text(
                          p.reachable
                              ? '连通正常 · 延迟 ${p.latencyMs}ms · booru-bridge ${p.booruBridgeOk ? '正常' : '离线'}'
                              : '失败 (${p.latencyMs}ms) · ${p.errorMessage ?? '无法访问'}',
                        ),
                      );
                    }).toList(),
                  ),
                ),
                const SizedBox(height: 10),

                // Stage 2: Gateway & PC Proxy
                _SectionCard(
                  title: '2. 鉴权与电脑端服务健康状态',
                  icon: Icons.dns_rounded,
                  child: _serverError != null
                      ? Row(
                          children: [
                            Icon(Icons.error_rounded, color: cs.error),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                _serverError!,
                                style: TextStyle(color: cs.error),
                              ),
                            ),
                          ],
                        )
                      : _serverDiag == null
                          ? const Text('等待节点连通后检测...')
                          : Column(
                              children: [
                                _StatusRow(
                                  ok: _serverDiag!.gatewayOk,
                                  label:
                                      'FastAPI 网关 (v${_serverDiag!.gatewayVersion}) + Token 鉴权',
                                  detail: '通过',
                                ),
                                _StatusRow(
                                  ok: _serverDiag!.booruBridgeOk,
                                  label: 'Node.js booru-bridge (3100)',
                                  detail: _serverDiag!.booruBridgeOk
                                      ? '在线'
                                      : '未运行（请检查 dev-start.ps1）',
                                ),
                                _StatusRow(
                                  ok: _serverDiag!.proxyReachable != false,
                                  label:
                                      '电脑代理 (${_serverDiag!.proxyConfigured ?? '未配置/直连'})',
                                  detail: _serverDiag!.proxyReachable == true
                                      ? '端口可达'
                                      : (_serverDiag!.proxyReachable == false
                                          ? '代理端口不通，检查电脑 VPN！'
                                          : '使用系统 TUN 直连'),
                                ),
                              ],
                            ),
                ),
                const SizedBox(height: 10),

                // Stage 3: Image Proxy Channel Test
                _SectionCard(
                  title: '3. 缩略图反代下载通道实测',
                  icon: Icons.image_rounded,
                  child: _imageCheck == null
                      ? Text(_running ? '正在实测拉取 1 张缩略图...' : '暂无测试结果')
                      : _StatusRow(
                          ok: _imageCheck!.ok,
                          label: _imageCheck!.ok
                              ? '图片传输正常 (${(_imageCheck!.bytes / 1024).toStringAsFixed(1)} KB)'
                              : '缩略图拉取失败',
                          detail: _imageCheck!.ok
                              ? 'HTTP ${_imageCheck!.statusCode} · ${_imageCheck!.latencyMs}ms · 缓存 ${_imageCheck!.cacheStatus ?? '-'}'
                              : (_imageCheck!.errorMessage ??
                                  'HTTP ${_imageCheck!.statusCode}'),
                        ),
                ),
                const SizedBox(height: 10),

                // Stage 4: Per-Site Upstream Health
                if (_serverDiag != null)
                  _SectionCard(
                    title: '4. 各图源实时连通状态',
                    icon: Icons.public_rounded,
                    child: Column(
                      children: _serverDiag!.sites
                          .where((s) => s.enabled)
                          .map(
                            (s) => _StatusRow(
                              ok: s.ok,
                              label: '${s.displayName} (${s.latencyMs}ms)',
                              detail: s.ok
                                  ? '正常 · 返回 ${s.itemCount} 条'
                                  : s.statusNote,
                            ),
                          )
                          .toList(),
                    ),
                  ),
              ],
            ),
          ),

          // Action Bar
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 8, 14, 14),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: _running ? null : _runAll,
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  label: const Text('重新诊断'),
                ),
                FilledButton.tonalIcon(
                  onPressed: _running
                      ? null
                      : () async {
                          final nav = Navigator.of(context);
                          final messenger = ScaffoldMessenger.of(context);
                          await GatewayImageCacheManager.instance.emptyCache();
                          await ref
                              .read(connectionProvider.notifier)
                              .probeNow();
                          await ref
                              .read(searchProvider.notifier)
                              .executeSearch(clearExisting: true);
                          if (context.mounted) {
                            nav.pop();
                            messenger.showSnackBar(
                              const SnackBar(
                                content: Text('已清理本地图片缓存并重新测速刷新'),
                              ),
                            );
                          }
                        },
                  icon: const Icon(Icons.cleaning_services_rounded, size: 18),
                  label: const Text('清图缓存并重试加载'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SectionCard extends StatelessWidget {
  final String title;
  final IconData icon;
  final Widget child;

  const _SectionCard({
    required this.title,
    required this.icon,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, size: 18),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    title,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            child,
          ],
        ),
      ),
    );
  }
}

class _StatusRow extends StatelessWidget {
  final bool ok;
  final String label;
  final String detail;

  const _StatusRow({
    required this.ok,
    required this.label,
    required this.detail,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            ok ? Icons.check_circle_rounded : Icons.warning_amber_rounded,
            size: 16,
            color: ok ? Colors.green : Colors.orangeAccent,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: const TextStyle(fontSize: 13)),
                Text(
                  detail,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
