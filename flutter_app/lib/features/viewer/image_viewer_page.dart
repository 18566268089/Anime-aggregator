import 'dart:ui';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/file_saver.dart';
import '../../core/image_cache.dart';
import '../../core/models.dart';
import '../../core/providers.dart';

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
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
      );
    }
  }

  void _next() {
    if (_currentIndex < widget.posts.length - 1) {
      _pageCtrl.nextPage(
        duration: const Duration(milliseconds: 220),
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

  Future<void> _bossKey() async {
    await ref.read(settingsProvider.notifier).setSafetyMode(SafetyMode.sfw);
    if (mounted) {
      Navigator.of(context).pop();
      ref.read(searchProvider.notifier).executeSearch();
    }
  }

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(connectionProvider);
    final favs = ref.watch(favoritesProvider);
    final post = _currentPost;
    final isFav = favs.uidSet.contains(post.uid);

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
                                color: Colors.white,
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

                // Optional Spacebar quick privacy blur mask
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
                            '安全遮罩已开启 · 按 Space 或点击恢复',
                            style: TextStyle(color: Colors.white70, fontSize: 16),
                          ),
                        ),
                      ),
                    ),
                  ),

                // Top Bar
                if (_showOverlay)
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    child: Container(
                      padding: EdgeInsets.only(
                        top: MediaQuery.of(context).padding.top + 4,
                        left: 8,
                        right: 8,
                        bottom: 8,
                      ),
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            Colors.black.withValues(alpha: 0.78),
                            Colors.transparent,
                          ],
                        ),
                      ),
                      child: Row(
                        children: [
                          IconButton(
                            color: Colors.white,
                            icon: const Icon(Icons.arrow_back_rounded),
                            onPressed: () => Navigator.of(context).pop(),
                          ),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '${post.source} #${post.nativeId} (${_currentIndex + 1}/${widget.posts.length})',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                Text(
                                  '${post.width}×${post.height} · ${post.rating.labelZh} · ${post.fileExt.toUpperCase()}',
                                  style: const TextStyle(
                                    color: Colors.white70,
                                    fontSize: 12,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          TextButton(
                            onPressed: () =>
                                setState(() => _loadOriginal = !_loadOriginal),
                            child: Text(
                              _loadOriginal ? '原图中' : '切原图',
                              style: TextStyle(
                                color: _loadOriginal
                                    ? Colors.amberAccent
                                    : Colors.white70,
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: '收藏 (F)',
                            color: isFav ? Colors.pinkAccent : Colors.white,
                            icon: Icon(
                              isFav
                                  ? Icons.favorite_rounded
                                  : Icons.favorite_border_rounded,
                            ),
                            onPressed: _toggleFavorite,
                          ),
                          IconButton(
                            tooltip: '保存原图 (S)',
                            color: Colors.white,
                            icon: _saving
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: Colors.white,
                                    ),
                                  )
                                : const Icon(Icons.download_rounded),
                            onPressed: _saveCurrent,
                          ),
                          IconButton(
                            tooltip: '标签与详情',
                            color: Colors.white,
                            icon: Icon(
                              _showInspector
                                  ? Icons.info_rounded
                                  : Icons.info_outline_rounded,
                            ),
                            onPressed: () =>
                                setState(() => _showInspector = !_showInspector),
                          ),
                        ],
                      ),
                    ),
                  ),

                // Collapsible Bottom Inspector (Tags, AltSources, Open Origin)
                if (_showInspector)
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: Container(
                      constraints: const BoxConstraints(maxHeight: 300),
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: Colors.grey.shade900.withValues(alpha: 0.94),
                        borderRadius: const BorderRadius.vertical(
                          top: Radius.circular(18),
                        ),
                      ),
                      child: SingleChildScrollView(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Text(
                                  '标签 (${post.tags.length}) · 快捷键: ←/→ F S Space Esc B',
                                  style: const TextStyle(
                                    color: Colors.white70,
                                    fontSize: 12,
                                  ),
                                ),
                                const Spacer(),
                                TextButton.icon(
                                  onPressed: () async {
                                    final uri = Uri.tryParse(post.postUrl);
                                    if (uri != null) {
                                      await launchUrl(
                                        uri,
                                        mode: LaunchMode.externalApplication,
                                      );
                                    }
                                  },
                                  icon: const Icon(Icons.open_in_new, size: 16),
                                  label: const Text('原站'),
                                ),
                              ],
                            ),
                            if (post.altSources.isNotEmpty) ...[
                              const SizedBox(height: 6),
                              Wrap(
                                spacing: 6,
                                children: post.altSources
                                    .map(
                                      (alt) => ActionChip(
                                        avatar: const Icon(Icons.link, size: 14),
                                        label: Text('同图源: ${alt.source}'),
                                        onPressed: () async {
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
                                    )
                                    .toList(),
                              ),
                            ],
                            const SizedBox(height: 8),
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: post.tags.take(40).map((t) {
                                return ActionChip(
                                  label: Text(
                                    t,
                                    style: const TextStyle(fontSize: 12),
                                  ),
                                  onPressed: () {
                                    Navigator.of(context).pop();
                                    widget.onTagSelected?.call(t);
                                  },
                                );
                              }).toList(),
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
