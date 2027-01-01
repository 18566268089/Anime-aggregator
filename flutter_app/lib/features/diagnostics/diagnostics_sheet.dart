import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/gateway_client.dart';
import '../../core/image_cache.dart';
import '../../core/local_prefs.dart';
import '../../core/models.dart';
import '../../core/providers.dart';
import '../../core/theme.dart';

Future<void> showNetworkDiagnosticsSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    useSafeArea: true,
    backgroundColor: AppColors.bgObsidian,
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
  HealthProbeResult? _bestProbe;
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
    final best = healthy.isNotEmpty ? healthy.first : null;

    if (mounted) {
      setState(() {
        _endpointResults = probes;
        _bestProbe = best;
      });
    }

    if (best == null) {
      if (mounted) {
        setState(() {
          _serverError =
              '所有候选网关地址均无法连通（请检查手机与电脑是否同 Wi-Fi，或外网时 Tailscale 是否在线）';
          _running = false;
          _finishedAt = DateTime.now();
        });
      }
      return;
    }

    if (best.endpoint != conn.activeEndpoint || conn.probe?.reachable != true) {
      await ref.read(connectionProvider.notifier).probeNow();
    }

    final client = GatewayClient(
      baseUrl: best.endpoint,
      apiToken: conn.config.apiToken,
    );

    try {
      final diag = await client.runDiagnostics();
      if (mounted) setState(() => _serverDiag = diag);

      if (diag.sampleThumbUrl != null && diag.sampleThumbUrl!.isNotEmpty) {
        final imgRes = await client.testImageProxy(diag.sampleThumbUrl!);
        if (mounted) setState(() => _imageCheck = imgRes);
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
    buf.writeln('=== Anime Aggregator v$kAppVersion 网络诊断报告 ===');
    buf.writeln('诊断时间: ${_finishedAt?.toIso8601String() ?? '-'}');
    buf.writeln('选中节点: ${_bestProbe?.endpoint ?? '无可用节点'}');
    buf.writeln('\n[1. 候选节点]');
    for (final p in _endpointResults) {
      buf.writeln(
        '- ${p.endpoint}: ${p.reachable ? 'OK (${p.latencyMs}ms)' : 'FAIL (${p.latencyMs}ms) ${p.errorMessage ?? ''}'}',
      );
    }
    if (_serverError != null) buf.writeln('\n[错误] $_serverError');
    if (_serverDiag != null) {
      final d = _serverDiag!;
      buf.writeln(
        '\n[2. 网关] v${d.gatewayVersion} bridge=${d.booruBridgeOk} proxy(${d.proxyConfigured})=${d.proxyReachable}',
      );
      if (_imageCheck != null) {
        final ic = _imageCheck!;
        buf.writeln(
          '[3. 图片反代] ok=${ic.ok} HTTP ${ic.statusCode} ${ic.latencyMs}ms ${ic.bytes}B cache=${ic.cacheStatus}',
        );
      }
      buf.writeln('[4. 图源]');
      for (final s in d.sites.where((e) => e.enabled)) {
        buf.writeln(
          '- ${s.displayName}: ${s.ok ? 'OK' : 'WARN'} (${s.latencyMs}ms, ${s.itemCount}) ${s.statusNote}',
        );
      }
    }
    return buf.toString();
  }

  @override
  Widget build(BuildContext context) {
    final gwOk = _bestProbe?.reachable == true && _serverError == null;
    final proxyOk = _serverDiag != null && _serverDiag!.proxyReachable != false;
    final imgOk = _imageCheck?.ok == true;
    final allHealthy = gwOk && proxyOk && imgOk;

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.85,
      minChildSize: 0.55,
      maxChildSize: 0.95,
      builder: (_, scrollCtrl) => Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 12, 8),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        '网络链路诊断中心',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        _running
                            ? '正在逐段实测客户端 → 网关 → 代理 → 图片反代...'
                            : allHealthy
                                ? '● 全部链路健康 · 缩略图 ${_imageCheck!.latencyMs}ms (${_imageCheck!.cacheStatus ?? 'OK'})'
                                : '● 检测到部分链路异常，请查看下方红/黄节点',
                        style: TextStyle(
                          fontSize: 12,
                          color: _running
                              ? AppColors.textSecondary
                              : (allHealthy
                                  ? AppColors.emerald
                                  : AppColors.amber),
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '复制诊断报告',
                  icon: const Icon(Icons.copy_rounded, size: 19),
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
                IconButton(
                  icon: const Icon(Icons.close_rounded),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
          ),
          if (_running)
            const LinearProgressIndicator(
              minHeight: 2,
              color: AppColors.violet,
            ),
          Expanded(
            child: ListView(
              controller: scrollCtrl,
              padding: const EdgeInsets.all(14),
              children: [
                // 4-Node Visual Pipeline Topology
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: AppColors.bgCard,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: AppColors.borderSubtle),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        '实时访问拓扑',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            child: _TopoNode(
                              icon: Icons.smartphone_rounded,
                              title: '客户端',
                              sub: 'v$kAppVersion',
                              status: _TopoStatus.ok,
                            ),
                          ),
                          const _TopoArrow(),
                          Expanded(
                            child: _TopoNode(
                              icon: Icons.dns_rounded,
                              title: '本地网关',
                              sub: _bestProbe != null
                                  ? '${_bestProbe!.latencyMs}ms'
                                  : (_running ? '检测中' : '离线'),
                              status: _running
                                  ? _TopoStatus.pending
                                  : (gwOk ? _TopoStatus.ok : _TopoStatus.fail),
                            ),
                          ),
                          const _TopoArrow(),
                          Expanded(
                            child: _TopoNode(
                              icon: Icons.public_rounded,
                              title: '电脑代理',
                              sub: _serverDiag == null
                                  ? '-'
                                  : (_serverDiag!.proxyReachable == true
                                      ? '端口通'
                                      : (_serverDiag!.proxyReachable == false
                                          ? '不通'
                                          : 'TUN直连')),
                              status: _serverDiag == null
                                  ? _TopoStatus.pending
                                  : (proxyOk
                                      ? _TopoStatus.ok
                                      : _TopoStatus.fail),
                            ),
                          ),
                          const _TopoArrow(),
                          Expanded(
                            child: _TopoNode(
                              icon: Icons.image_rounded,
                              title: '图片反代',
                              sub: _imageCheck == null
                                  ? '-'
                                  : (_imageCheck!.ok
                                      ? (_imageCheck!.cacheStatus ?? 'OK')
                                      : '失败'),
                              status: _imageCheck == null
                                  ? _TopoStatus.pending
                                  : (imgOk ? _TopoStatus.ok : _TopoStatus.fail),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),

                const SizedBox(height: 12),

                if (_serverError != null)
                  Container(
                    margin: const EdgeInsets.only(bottom: 12),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: AppColors.rose.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: AppColors.rose.withValues(alpha: 0.4),
                      ),
                    ),
                    child: Text(
                      _serverError!,
                      style: const TextStyle(
                        fontSize: 12.5,
                        color: Color(0xFFFDA4AF),
                      ),
                    ),
                  ),

                // Candidate Nodes Card
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: AppColors.bgCard,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: AppColors.borderSubtle),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        '候选节点测速（LAN / Tailscale）',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 10),
                      ..._endpointResults.map((p) {
                        final isSelected = p.endpoint == _bestProbe?.endpoint;
                        return Container(
                          margin: const EdgeInsets.only(bottom: 8),
                          padding: const EdgeInsets.all(11),
                          decoration: BoxDecoration(
                            color: isSelected
                                ? AppColors.emerald.withValues(alpha: 0.1)
                                : AppColors.bgObsidian,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: isSelected
                                  ? AppColors.emerald.withValues(alpha: 0.35)
                                  : AppColors.borderSubtle,
                            ),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                p.reachable
                                    ? Icons.check_circle_rounded
                                    : Icons.cancel_rounded,
                                size: 18,
                                color: p.reachable
                                    ? AppColors.emerald
                                    : AppColors.rose,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      p.endpoint,
                                      style: const TextStyle(
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    Text(
                                      p.reachable
                                          ? '${isSelected ? '当前首选 · ' : ''}booru-bridge ${p.booruBridgeOk ? '在线' : '离线'}'
                                          : (p.errorMessage ?? '无法访问'),
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: p.reachable
                                            ? AppColors.emerald
                                            : AppColors.textMuted,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              Text(
                                p.reachable ? '${p.latencyMs}ms' : '超时',
                                style: TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                  color: p.reachable
                                      ? AppColors.emerald
                                      : AppColors.textMuted,
                                ),
                              ),
                            ],
                          ),
                        );
                      }),
                    ],
                  ),
                ),

                const SizedBox(height: 12),

                // Upstream Sites Table
                if (_serverDiag != null)
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: AppColors.bgCard,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: AppColors.borderSubtle),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          '上游图源健康状态',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 10),
                        ..._serverDiag!.sites
                            .where((s) => s.enabled)
                            .map(
                              (s) => Container(
                                margin: const EdgeInsets.only(bottom: 6),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 11,
                                  vertical: 8,
                                ),
                                decoration: BoxDecoration(
                                  color: AppColors.bgObsidian,
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Row(
                                  children: [
                                    Container(
                                      width: 7,
                                      height: 7,
                                      decoration: BoxDecoration(
                                        color: s.ok
                                            ? AppColors.emerald
                                            : AppColors.amber,
                                        shape: BoxShape.circle,
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Text(
                                      s.displayName,
                                      style: const TextStyle(fontSize: 12.5),
                                    ),
                                    const Spacer(),
                                    Flexible(
                                      child: Text(
                                        s.ok
                                            ? '${s.latencyMs}ms · ${s.itemCount}条'
                                            : s.statusNote,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: s.ok
                                              ? AppColors.textSecondary
                                              : AppColors.amber,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                      ],
                    ),
                  ),
              ],
            ),
          ),

          // Sticky Bottom Actions
          Container(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 14),
            decoration: const BoxDecoration(
              color: AppColors.bgSurface,
              border: Border(top: BorderSide(color: AppColors.borderSubtle)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _running ? null : _runAll,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(44),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    icon: const Icon(Icons.refresh_rounded, size: 18),
                    label: const Text('重新诊断'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton.tonalIcon(
                    onPressed: _running
                        ? null
                        : () async {
                            final nav = Navigator.of(context);
                            final messenger = ScaffoldMessenger.of(context);
                            await GatewayImageCacheManager.instance
                                .emptyCache();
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
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(44),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    icon: const Icon(Icons.cleaning_services_rounded, size: 17),
                    label: const Text('清缓存重试'),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

enum _TopoStatus { ok, fail, pending }

class _TopoNode extends StatelessWidget {
  final IconData icon;
  final String title;
  final String sub;
  final _TopoStatus status;

  const _TopoNode({
    required this.icon,
    required this.title,
    required this.sub,
    required this.status,
  });

  @override
  Widget build(BuildContext context) {
    final color = switch (status) {
      _TopoStatus.ok => AppColors.emerald,
      _TopoStatus.fail => AppColors.rose,
      _TopoStatus.pending => AppColors.textMuted,
    };
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Column(
        children: [
          Icon(icon, size: 18, color: color),
          const SizedBox(height: 4),
          Text(
            title,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: color,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            sub,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 10,
              color: AppColors.textSecondary,
            ),
          ),
        ],
      ),
    );
  }
}

class _TopoArrow extends StatelessWidget {
  const _TopoArrow();

  @override
  Widget build(BuildContext context) {
    return const Padding(
      padding: EdgeInsets.symmetric(horizontal: 2),
      child: Icon(
        Icons.chevron_right_rounded,
        size: 16,
        color: AppColors.textMuted,
      ),
    );
  }
}
