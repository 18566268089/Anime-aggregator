import 'dart:ui';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/image_cache.dart';
import '../../core/models.dart';
import '../../core/providers.dart';
import '../../core/theme.dart';

class GalleryReaderPage extends ConsumerStatefulWidget {
  final GalleryItemModel gallery;

  const GalleryReaderPage({super.key, required this.gallery});

  @override
  ConsumerState<GalleryReaderPage> createState() => _GalleryReaderPageState();
}

class _GalleryReaderPageState extends ConsumerState<GalleryReaderPage> {
  final List<GalleryPageInfoModel> _pages = [];
  final Map<int, String> _resolvedUrls = {};
  final Set<int> _resolving = {};

  final PageController _pageCtrl = PageController();
  bool _loadingMeta = true;
  bool _loadingMorePages = false;
  bool _hasMorePages = false;
  int _listPage = 1;
  int _currentIndex = 0;
  bool _verticalMode = true;
  bool _showOverlay = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadDetail(listPage: 1);
  }

  @override
  void dispose() {
    _pageCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadDetail({required int listPage}) async {
    if (listPage == 1) {
      setState(() {
        _loadingMeta = true;
        _error = null;
      });
    } else {
      if (_loadingMorePages) return;
      setState(() => _loadingMorePages = true);
    }
    try {
      final client = ref.read(gatewayClientProvider);
      final baseUrl = ref.read(connectionProvider).activeEndpoint;
      final mode = ref.read(settingsProvider).effectiveSafetyMode;
      final detail = await client.getGalleryDetail(
        gid: widget.gallery.gid,
        token: widget.gallery.token,
        source: widget.gallery.source,
        page: listPage,
        safetyMode: mode,
      );
      if (!mounted) return;
      setState(() {
        final existing = _pages.map((p) => p.pageNum).toSet();
        for (final p in detail.pages) {
          if (!existing.contains(p.pageNum)) {
            _pages.add(p);
          }
          final directUrl = p.resolveImageUrl(baseUrl);
          if (directUrl != null && directUrl.isNotEmpty) {
            _resolvedUrls[p.pageNum] = directUrl;
          }
        }
        _pages.sort((a, b) => a.pageNum.compareTo(b.pageNum));
        _listPage = detail.currentListPage;
        _hasMorePages = detail.hasMorePages;
        _loadingMeta = false;
        _loadingMorePages = false;
      });
      _ensureResolvedAround(0);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loadingMeta = false;
        _loadingMorePages = false;
      });
    }
  }

  void _ensureResolvedAround(int idx) {
    for (int i = idx; i <= idx + 2 && i < _pages.length; i++) {
      _resolvePage(_pages[i]);
    }
    if (idx >= _pages.length - 5 && _hasMorePages && !_loadingMorePages) {
      _loadDetail(listPage: _listPage + 1);
    }
  }

  Future<void> _resolvePage(GalleryPageInfoModel page) async {
    if (_resolvedUrls.containsKey(page.pageNum) ||
        _resolving.contains(page.pageNum)) {
      return;
    }
    _resolving.add(page.pageNum);
    try {
      final imgUrl = await ref.read(gatewayClientProvider).resolveGalleryPageImage(
            gid: widget.gallery.gid,
            pageToken: page.pageToken,
            pageNum: page.pageNum,
          );
      if (mounted) {
        setState(() {
          _resolvedUrls[page.pageNum] = imgUrl;
        });
      }
    } catch (_) {
      // Allow manual retry tap
    } finally {
      _resolving.remove(page.pageNum);
    }
  }

  void _goPage(int target) {
    if (target < 0 || target >= _pages.length) return;
    setState(() => _currentIndex = target);
    _ensureResolvedAround(target);
    if (!_verticalMode && _pageCtrl.hasClients) {
      _pageCtrl.jumpToPage(target);
    }
  }

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(connectionProvider);
    final totalDisplay = widget.gallery.pageCount > 0
        ? widget.gallery.pageCount
        : _pages.length;

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
            _goPage(_currentIndex - 1),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
            _goPage(_currentIndex + 1),
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.of(context).pop(),
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          backgroundColor: Colors.black,
          body: Stack(
            children: [
              if (_loadingMeta)
                const Center(
                  child: CircularProgressIndicator(color: AppColors.violet),
                )
              else if (_error != null)
                Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.error_outline_rounded,
                          size: 42,
                          color: AppColors.rose,
                        ),
                        const SizedBox(height: 10),
                        Text(
                          '图集解析失败：$_error',
                          textAlign: TextAlign.center,
                          style: const TextStyle(color: Colors.white70),
                        ),
                        const SizedBox(height: 14),
                        FilledButton(
                          onPressed: () => _loadDetail(listPage: 1),
                          child: const Text('重试'),
                        ),
                      ],
                    ),
                  ),
                )
              else if (_verticalMode)
                GestureDetector(
                  onTap: () => setState(() => _showOverlay = !_showOverlay),
                  child: ListView.builder(
                    padding: const EdgeInsets.symmetric(vertical: 56),
                    itemCount: _pages.length + (_hasMorePages ? 1 : 0),
                    itemBuilder: (_, idx) {
                      if (idx >= _pages.length) {
                        if (!_loadingMorePages) {
                          WidgetsBinding.instance.addPostFrameCallback(
                            (_) => _loadDetail(listPage: _listPage + 1),
                          );
                        }
                        return const Padding(
                          padding: EdgeInsets.all(24),
                          child: Center(
                            child: CircularProgressIndicator(
                              color: AppColors.violet,
                            ),
                          ),
                        );
                      }
                      final p = _pages[idx];
                      _ensureResolvedAround(idx);
                      return _ReaderPageTile(
                        page: p,
                        imageUrl: _resolvedUrls[p.pageNum],
                        apiToken: conn.config.apiToken,
                        interactive: false,
                        onRetry: () => _resolvePage(p),
                      );
                    },
                  ),
                )
              else
                PageView.builder(
                  controller: _pageCtrl,
                  itemCount: _pages.length,
                  onPageChanged: (idx) {
                    setState(() => _currentIndex = idx);
                    _ensureResolvedAround(idx);
                  },
                  itemBuilder: (_, idx) {
                    final p = _pages[idx];
                    _ensureResolvedAround(idx);
                    return GestureDetector(
                      onTap: () => setState(() => _showOverlay = !_showOverlay),
                      child: _ReaderPageTile(
                        page: p,
                        imageUrl: _resolvedUrls[p.pageNum],
                        apiToken: conn.config.apiToken,
                        interactive: true,
                        onRetry: () => _resolvePage(p),
                      ),
                    );
                  },
                ),

              // Top frosted HUD
              if (_showOverlay)
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: SafeArea(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(16),
                        child: BackdropFilter(
                          filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 6,
                            ),
                            color: AppColors.bgSurface.withValues(alpha: 0.78),
                            child: Row(
                              children: [
                                IconButton(
                                  icon: const Icon(Icons.arrow_back_rounded),
                                  onPressed: () => Navigator.of(context).pop(),
                                ),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        widget.gallery.titleJpn.isNotEmpty
                                            ? widget.gallery.titleJpn
                                            : widget.gallery.title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      Text(
                                        '${widget.gallery.category} · 已加载 ${_pages.length} / $totalDisplay 页',
                                        style: const TextStyle(
                                          fontSize: 11,
                                          color: AppColors.textSecondary,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                TextButton.icon(
                                  onPressed: () => setState(
                                    () => _verticalMode = !_verticalMode,
                                  ),
                                  icon: Icon(
                                    _verticalMode
                                        ? Icons.view_day_rounded
                                        : Icons.menu_book_rounded,
                                    size: 16,
                                  ),
                                  label: Text(
                                    _verticalMode ? '条漫' : '翻页',
                                    style: const TextStyle(fontSize: 12),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),

              // Bottom page slider in horizontal mode
              if (_showOverlay && !_verticalMode && _pages.length > 1)
                Positioned(
                  bottom: 0,
                  left: 0,
                  right: 0,
                  child: SafeArea(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(16),
                        child: BackdropFilter(
                          filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 8,
                            ),
                            color: AppColors.bgSurface.withValues(alpha: 0.8),
                            child: Row(
                              children: [
                                Text(
                                  '${_currentIndex + 1} / ${_pages.length}',
                                  style: const TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                Expanded(
                                  child: Slider(
                                    value: _currentIndex
                                        .clamp(0, _pages.length - 1)
                                        .toDouble(),
                                    min: 0,
                                    max: (_pages.length - 1).toDouble(),
                                    activeColor: AppColors.violet,
                                    onChanged: (v) => _goPage(v.round()),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ReaderPageTile extends StatelessWidget {
  final GalleryPageInfoModel page;
  final String? imageUrl;
  final String apiToken;
  final bool interactive;
  final VoidCallback onRetry;

  const _ReaderPageTile({
    required this.page,
    required this.imageUrl,
    required this.apiToken,
    required this.interactive,
    required this.onRetry,
  });

  @override
  Widget build(BuildContext context) {
    if (imageUrl == null) {
      return SizedBox(
        height: interactive ? double.infinity : 420,
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(
                strokeWidth: 2,
                color: AppColors.violet,
              ),
              const SizedBox(height: 8),
              Text(
                '解析第 ${page.pageNum} 页...',
                style: const TextStyle(color: Colors.white54, fontSize: 12),
              ),
            ],
          ),
        ),
      );
    }

    final img = CachedNetworkImage(
      imageUrl: imageUrl!,
      cacheManager: GatewayImageCacheManager.instance,
      httpHeaders: {'X-API-Token': apiToken},
      fit: BoxFit.contain,
      placeholder: (_, _) => SizedBox(
        height: interactive ? double.infinity : 420,
        child: const Center(
          child: CircularProgressIndicator(
            strokeWidth: 2,
            color: AppColors.violet,
          ),
        ),
      ),
      errorWidget: (_, _, _) => SizedBox(
        height: interactive ? double.infinity : 260,
        child: Center(
          child: TextButton.icon(
            onPressed: onRetry,
            icon: const Icon(Icons.refresh_rounded, color: Colors.white70),
            label: Text(
              '第 ${page.pageNum} 页加载失败，点此重试',
              style: const TextStyle(color: Colors.white70),
            ),
          ),
        ),
      ),
    );

    if (interactive) {
      return InteractiveViewer(minScale: 0.9, maxScale: 4.5, child: Center(child: img));
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: img,
    );
  }
}
