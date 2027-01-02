import 'dart:io';
import 'dart:ui';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/file_saver.dart';
import '../../core/image_cache.dart';
import '../../core/models.dart';
import '../../core/providers.dart';
import '../../core/theme.dart';

class ImageViewerPage extends ConsumerStatefulWidget {
  final List<UnifiedPost> posts;
  final int initialIndex;
  final void Function(String tag)? onTagSelected;

  const ImageViewerPage({
    super.key,
    required this.posts,
    required this.initialIndex,
    this.onTagSelected,
  });

  @override
  ConsumerState<ImageViewerPage> createState() => _ImageViewerPageState();
}

class _ImageViewerPageState extends ConsumerState<ImageViewerPage> {
  late final PageController _pageCtrl;
  late int _currentIndex;
  bool _loadOriginal = false;
  bool _showOverlay = true;
  bool _showInspector = false;
  bool _forceBlurMask = false;
  bool _saving = false;
  bool _aiTagging = false;
  final Map<String, List<String>> _aiAddedTags = {};

  @override
  void initState() {
    super.initState();
    _currentIndex = widget.initialIndex;
    _pageCtrl = PageController(initialPage: widget.initialIndex);
  }

  @override
  void dispose() {
    _pageCtrl.dispose();
    super.dispose();
  }

  UnifiedPost get _currentPost => widget.posts[_currentIndex];

  void _prev() {
    if (_currentIndex > 0) {
      _pageCtrl.previousPage(
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOut,
      );
    }
  }

  void _next() {
    if (_currentIndex < widget.posts.length - 1) {
      _pageCtrl.nextPage(
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOut,
      );
    }
  }

  Future<void> _toggleFavorite() async {
    final added =
        await ref.read(favoritesProvider.notifier).toggleFavorite(_currentPost);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(added ? '已加入收藏夹' : '已取消收藏'),
          duration: const Duration(seconds: 1),
        ),
      );
    }
  }

  Future<void> _saveCurrent() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final path = await saveOriginalPost(
        client: ref.read(gatewayClientProvider),
        config: ref.read(connectionProvider).config,
        post: _currentPost,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('原图已保存: $path')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('保存失败: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _openOrigin() async {
    final uri = Uri.tryParse(_currentPost.postUrl);
    if (uri != null) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  Future<void> _runWd14AutoTag() async {
    if (_aiTagging) return;
    setState(() => _aiTagging = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final res = await ref
          .read(gatewayClientProvider)
          .tagPostWithWd14(_currentPost);
      if (!mounted) return;
      setState(() {
        _aiAddedTags[_currentPost.uid] = res.addedTags;
        _showInspector = true;
      });
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            'WD14 补标完成（${res.provider}）：新增 ${res.addedTags.length} 个标签 · 分级 ${res.inferredRating.labelZh}',
          ),
        ),
      );
    } catch (e) {
      if (mounted) {
        messenger.showSnackBar(
          SnackBar(content: Text('AI 补标未就绪或失败: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _aiTagging = false);
    }
  }

  Future<void> _bossKey() async {
    await ref.read(settingsProvider.notifier).setSafetyMode(SafetyMode.sfw);
    ref.read(searchProvider.notifier).updateFilters(selectedRatings: const []);
    if (mounted) {
      Navigator.of(context).pop();
      ref.read(searchProvider.notifier).executeSearch(clearExisting: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(connectionProvider);
    final favs = ref.watch(favoritesProvider);
    final post = _currentPost;
    final isFav = favs.uidSet.contains(post.uid);
    final isDesktop =
        !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.arrowLeft): _prev,
        const SingleActivator(LogicalKeyboardKey.arrowRight): _next,
        const SingleActivator(LogicalKeyboardKey.keyF): _toggleFavorite,
        const SingleActivator(LogicalKeyboardKey.keyS): _saveCurrent,
        const SingleActivator(LogicalKeyboardKey.space): () =>
            setState(() => _forceBlurMask = !_forceBlurMask),
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.of(context).pop(),
        const SingleActivator(LogicalKeyboardKey.keyB): _bossKey,
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          backgroundColor: Colors.black,
          body: GestureDetector(
            onVerticalDragEnd: (details) {
              if ((details.primaryVelocity ?? 0) > 650) {
                Navigator.of(context).pop();
              }
            },
            child: Stack(
              children: [
                // Immersive Canvas
                PageView.builder(
                  controller: _pageCtrl,
                  itemCount: widget.posts.length,
                  onPageChanged: (idx) => setState(() {
                    _currentIndex = idx;
                    _loadOriginal = false;
                  }),
                  itemBuilder: (_, idx) {
                    final item = widget.posts[idx];
                    final imgUrl = item.resolveUrl(
                      conn.activeEndpoint,
                      _loadOriginal ? item.originalUrl : item.sampleUrl,
                    );
                    return GestureDetector(
                      onTap: () => setState(() => _showOverlay = !_showOverlay),
                      child: InteractiveViewer(
                        minScale: 0.8,
                        maxScale: 5.0,
                        child: Center(
                          child: CachedNetworkImage(
                            imageUrl: imgUrl,
                            cacheManager: GatewayImageCacheManager.instance,
                            httpHeaders: {'X-API-Token': conn.config.apiToken},
                            fit: BoxFit.contain,
                            progressIndicatorBuilder: (_, _, prog) => Center(
                              child: CircularProgressIndicator(
                                value: prog.progress,
                                color: AppColors.violet,
                              ),
                            ),
                            errorWidget: (_, _, _) => const Icon(
                              Icons.broken_image_outlined,
                              color: Colors.white54,
                              size: 56,
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),

                // Quick Privacy Blur Mask
                if (_forceBlurMask)
                  Positioned.fill(
                    child: GestureDetector(
                      onTap: () => setState(() => _forceBlurMask = false),
                      child: BackdropFilter(
                        filter: ImageFilter.blur(sigmaX: 28, sigmaY: 28),
                        child: Container(
                          color: Colors.black.withValues(alpha: 0.65),
                          alignment: Alignment.center,
                          child: const Text(
                            '安全遮罩已开启 · 轻触或按 Space 恢复',
                            style: TextStyle(color: Colors.white70, fontSize: 15),
                          ),
                        ),
                      ),
                    ),
                  ),

                // Floating Frosted-Glass Top Bar
                if (_showOverlay)
                  Positioned(
                    top: MediaQuery.of(context).padding.top + 10,
                    left: 12,
                    right: 12,
                    child: Row(
                      children: [
                        _GlassPill(
                          onTap: () => Navigator.of(context).pop(),
                          child: const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.arrow_back_rounded,
                                  size: 16, color: Colors.white),
                              SizedBox(width: 4),
                              Text('返回', style: TextStyle(fontSize: 12)),
                            ],
                          ),
                        ),
                        const Spacer(),
                        _GlassPill(
                          child: Text(
                            '${post.source} #${post.nativeId} · ${_currentIndex + 1}/${widget.posts.length}',
                            style: const TextStyle(
                              fontSize: 12,
                              color: Colors.white,
                            ),
                          ),
                        ),
                        const Spacer(),
                        _GlassPill(
                          accent: _loadOriginal ? AppColors.amber : null,
                          onTap: () =>
                              setState(() => _loadOriginal = !_loadOriginal),
                          child: Text(
                            _loadOriginal ? '原图中' : '原图 HD',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: _loadOriginal
                                  ? AppColors.amber
                                  : Colors.white,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),

                // Floating Frosted-Glass Bottom Action Pill
                if (_showOverlay && !_showInspector)
                  Positioned(
                    bottom: MediaQuery.of(context).padding.bottom + 18,
                    left: 0,
                    right: 0,
                    child: Center(
                      child: _GlassPill(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _ActionPillItem(
                              icon: isFav
                                  ? Icons.favorite_rounded
                                  : Icons.favorite_border_rounded,
                              label: '收藏',
                              color: isFav ? AppColors.rose : Colors.white,
                              onTap: _toggleFavorite,
                            ),
                            _ActionPillItem(
                              icon: Icons.download_rounded,
                              label: _saving ? '保存中' : '保存',
                              onTap: _saveCurrent,
                            ),
                            _ActionPillItem(
                              icon: Icons.visibility_off_rounded,
                              label: '遮罩',
                              onTap: () => setState(
                                () => _forceBlurMask = !_forceBlurMask,
                              ),
                            ),
                            _ActionPillItem(
                              icon: Icons.auto_awesome_rounded,
                              label: _aiTagging ? '打标中' : 'AI补标',
                              color: _aiAddedTags.containsKey(post.uid)
                                  ? AppColors.emerald
                                  : Colors.white,
                              onTap: _runWd14AutoTag,
                            ),
                            _ActionPillItem(
                              icon: Icons.tag_rounded,
                              label: '标签',
                              onTap: () =>
                                  setState(() => _showInspector = true),
                            ),
                            _ActionPillItem(
                              icon: Icons.open_in_new_rounded,
                              label: '原站',
                              onTap: _openOrigin,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),

                // Color-Coded Tag & Meta Sheet
                if (_showInspector)
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: Container(
                      constraints: const BoxConstraints(maxHeight: 340),
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 18),
                      decoration: const BoxDecoration(
                        color: AppColors.bgSurface,
                        borderRadius: BorderRadius.vertical(
                          top: Radius.circular(22),
                        ),
                        border: Border(
                          top: BorderSide(color: AppColors.borderSubtle),
                        ),
                      ),
                      child: SingleChildScrollView(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    '作品详情 · ${post.width}×${post.height} · ${post.fileExt.toUpperCase()} · ${post.rating.labelZh}',
                                    style: const TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(Icons.close_rounded, size: 18),
                                  onPressed: () =>
                                      setState(() => _showInspector = false),
                                ),
                              ],
                            ),
                            if (post.artists.isNotEmpty) ...[
                              const SizedBox(height: 6),
                              Wrap(
                                spacing: 6,
                                runSpacing: 6,
                                children: post.artists
                                    .map(
                                      (a) => _ColorTagChip(
                                        label: '画师 · $a',
                                        color: const Color(0xFFFB923C),
                                        onTap: () {
                                          Navigator.of(context).pop();
                                          widget.onTagSelected?.call(a);
                                        },
                                      ),
                                    )
                                    .toList(),
                              ),
                            ],
                            if (post.altSources.isNotEmpty) ...[
                              const SizedBox(height: 10),
                              const Text(
                                '同图多源切换（MD5 去重合并）',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: AppColors.textMuted,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Wrap(
                                spacing: 6,
                                children: [
                                  _ColorTagChip(
                                    label: '${post.source} (主)',
                                    color: AppColors.violet,
                                    onTap: _openOrigin,
                                  ),
                                  ...post.altSources.map(
                                    (alt) => _ColorTagChip(
                                      label: alt.source,
                                      color: const Color(0xFF38BDF8),
                                      onTap: () async {
                                        final uri = Uri.tryParse(alt.postUrl);
                                        if (uri != null) {
                                          await launchUrl(
                                            uri,
                                            mode:
                                                LaunchMode.externalApplication,
                                          );
                                        }
                                      },
                                    ),
                                  ),
                                ],
                              ),
                            ],
                            const SizedBox(height: 10),
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: post.tags.take(40).map((t) {
                                final isChar = t.contains('_(');
                                return _ColorTagChip(
                                  label: t,
                                  color: isChar
                                      ? AppColors.emerald
                                      : AppColors.textSecondary,
                                  onTap: () {
                                    Navigator.of(context).pop();
                                    widget.onTagSelected?.call(t);
                                  },
                                );
                              }).toList(),
                            ),
                            if (isDesktop)
                              const Padding(
                                padding: EdgeInsets.only(top: 12),
                                child: Text(
                                  '快捷键：←/→ 切图 · F 收藏 · S 存原图 · Space 遮罩 · Esc 返回 · B 老板键',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: AppColors.textMuted,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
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

class _GlassPill extends StatelessWidget {
  final Widget child;
  final VoidCallback? onTap;
  final Color? accent;
  final EdgeInsets padding;

  const _GlassPill({
    required this.child,
    this.onTap,
    this.accent,
    this.padding = const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
  });

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(24),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
        child: Material(
          color: accent != null
              ? accent!.withValues(alpha: 0.22)
              : const Color(0xB80F1117),
          child: InkWell(
            onTap: onTap,
            child: Container(
              padding: padding,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(24),
                border: Border.all(
                  color: accent != null
                      ? accent!.withValues(alpha: 0.5)
                      : Colors.white.withValues(alpha: 0.14),
                ),
              ),
              child: child,
            ),
          ),
        ),
      ),
    );
  }
}

class _ActionPillItem extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;

  const _ActionPillItem({
    required this.icon,
    required this.label,
    this.color = Colors.white,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(18),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 16, color: color),
            const SizedBox(width: 4),
            Text(label, style: TextStyle(fontSize: 12, color: color)),
          ],
        ),
      ),
    );
  }
}

class _ColorTagChip extends StatelessWidget {
  final String label;
  final Color color;
  final VoidCallback onTap;

  const _ColorTagChip({
    required this.label,
    required this.color,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: color.withValues(alpha: 0.3)),
        ),
        child: Text(
          label,
          style: TextStyle(fontSize: 11.5, color: color),
        ),
      ),
    );
  }
}
