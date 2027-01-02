import 'dart:io';
import 'dart:ui';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/image_cache.dart';
import '../../core/models.dart';
import '../../core/providers.dart';
import '../../core/theme.dart';
import 'gallery_reader_page.dart';

class GalleriesPage extends ConsumerStatefulWidget {
  const GalleriesPage({super.key});

  @override
  ConsumerState<GalleriesPage> createState() => _GalleriesPageState();
}

class _GalleriesPageState extends ConsumerState<GalleriesPage> {
  static const List<(String, String)> _sources = [
    ('yandere_pool', 'Yande.re 画册'),
    ('imhentai', 'IMHentai 漫画'),
    ('konachan_pool', 'Konachan 画册'),
    ('ehentai', 'E-Hentai'),
  ];

  final TextEditingController _searchCtrl = TextEditingController();
  String _selectedSource = 'yandere_pool';
  List<GalleryItemModel> _items = const [];
  bool _loading = false;
  bool _usingExhentai = false;
  int _page = 1;
  bool _hasNext = false;
  String? _warning;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _search(reset: true));
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _search({required bool reset}) async {
    final conn = ref.read(connectionProvider);
    if (conn.probe?.reachable != true) return;
    final nextPage = reset ? 1 : _page + 1;
    setState(() {
      _loading = true;
      if (reset) _warning = null;
    });
    try {
      final mode = ref.read(settingsProvider).effectiveSafetyMode;
      final res = await ref.read(gatewayClientProvider).searchGalleries(
            query: _searchCtrl.text.trim(),
            page: nextPage,
            source: _selectedSource,
            safetyMode: mode,
          );
      if (!mounted) return;
      setState(() {
        _items = reset ? res.items : [..._items, ...res.items];
        _page = nextPage;
        _hasNext = res.nextCursor != null;
        _usingExhentai = res.usingExhentai;
        _warning = res.warning;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _warning = e.toString();
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(connectionProvider);
    final settings = ref.watch(settingsProvider);
    final isDesktop =
        !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);
    final cols = isDesktop ? 4 : 2;
    final mode = settings.effectiveSafetyMode;

    return Scaffold(
      backgroundColor: AppColors.bgObsidian,
      body: SafeArea(
        child: CustomScrollView(
          slivers: [
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 12, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              const Text(
                                '图集阅读器',
                                style: TextStyle(
                                  fontSize: 18,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: (_usingExhentai
                                          ? AppColors.violet
                                          : AppColors.emerald)
                                      .withValues(alpha: 0.16),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Text(
                                  switch (_selectedSource) {
                                    'yandere_pool' => 'Yande.re 直连',
                                    'konachan_pool' => 'Konachan 直连',
                                    'imhentai' => 'IMHentai 直连',
                                    _ => _usingExhentai
                                        ? 'ExHentai'
                                        : 'E-Hentai 表站',
                                  },
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: _usingExhentai
                                        ? AppColors.violetLight
                                        : AppColors.emerald,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 2),
                          Text(
                            mode == SafetyMode.sfw
                                ? '当前「安全」模式：仅显示 Non-H 非成人画集'
                                : '遵循全局安全分级与不可关闭黑名单过滤',
                            style: const TextStyle(
                              fontSize: 12,
                              color: AppColors.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: '刷新图集',
                      icon: const Icon(Icons.refresh_rounded),
                      onPressed: () => _search(reset: true),
                    ),
                  ],
                ),
              ),
            ),

            // Source Switcher Pills
            SliverToBoxAdapter(
              child: SizedBox(
                height: 38,
                child: ListView.separated(
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  scrollDirection: Axis.horizontal,
                  itemCount: _sources.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 8),
                  itemBuilder: (_, idx) {
                    final (key, label) = _sources[idx];
                    final selected = _selectedSource == key;
                    return ChoiceChip(
                      label: Text(label, style: const TextStyle(fontSize: 12)),
                      selected: selected,
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) {
                        if (_selectedSource == key) return;
                        setState(() {
                          _selectedSource = key;
                          _items = const [];
                          _warning = null;
                        });
                        _search(reset: true);
                      },
                    );
                  },
                ),
              ),
            ),

            const SliverToBoxAdapter(child: SizedBox(height: 8)),

            // Search bar
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
                child: Container(
                  height: 42,
                  decoration: BoxDecoration(
                    color: AppColors.bgInput,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: AppColors.borderSubtle),
                  ),
                  child: TextField(
                    controller: _searchCtrl,
                    onSubmitted: (_) => _search(reset: true),
                    style: const TextStyle(fontSize: 13),
                    decoration: InputDecoration(
                      hintText: '搜索画集 / 漫画关键词（支持中英文）...',
                      hintStyle: const TextStyle(
                        fontSize: 12.5,
                        color: AppColors.textMuted,
                      ),
                      prefixIcon: const Icon(
                        Icons.menu_book_rounded,
                        size: 19,
                        color: AppColors.textMuted,
                      ),
                      suffixIcon: IconButton(
                        icon: const Icon(Icons.search_rounded, size: 19),
                        onPressed: () => _search(reset: true),
                      ),
                      border: InputBorder.none,
                      contentPadding: const EdgeInsets.symmetric(vertical: 11),
                    ),
                  ),
                ),
              ),
            ),

            if (_warning != null)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                  child: Text(
                    _warning!,
                    style: const TextStyle(color: AppColors.amber, fontSize: 12),
                  ),
                ),
              ),

            if (_loading && _items.isEmpty)
              const SliverFillRemaining(
                child: Center(
                  child: CircularProgressIndicator(color: AppColors.violet),
                ),
              )
            else if (_items.isEmpty)
              const SliverFillRemaining(
                child: Center(
                  child: Text(
                    '暂无匹配图集，尝试更换关键词或检查网络代理',
                    style: TextStyle(color: AppColors.textSecondary),
                  ),
                ),
              )
            else
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 14),
                sliver: SliverGrid(
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: cols,
                    mainAxisSpacing: 10,
                    crossAxisSpacing: 10,
                    childAspectRatio: 0.64,
                  ),
                  delegate: SliverChildBuilderDelegate(
                    (_, idx) {
                      final g = _items[idx];
                      final blur = g.blurred && settings.blurMaskEnabled;
                      return _GalleryCoverCard(
                        gallery: g,
                        thumbUrl: g.resolveThumb(conn.activeEndpoint),
                        apiToken: conn.config.apiToken,
                        blurred: blur,
                        onTap: () {
                          Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) => GalleryReaderPage(gallery: g),
                            ),
                          );
                        },
                      );
                    },
                    childCount: _items.length,
                  ),
                ),
              ),

            if (_hasNext)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 22),
                  child: OutlinedButton(
                    onPressed: _loading ? null : () => _search(reset: false),
                    child: _loading
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text('加载下一页图集'),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _GalleryCoverCard extends StatelessWidget {
  final GalleryItemModel gallery;
  final String thumbUrl;
  final String apiToken;
  final bool blurred;
  final VoidCallback onTap;

  const _GalleryCoverCard({
    required this.gallery,
    required this.thumbUrl,
    required this.apiToken,
    required this.blurred,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Container(
        decoration: BoxDecoration(
          color: AppColors.bgSurface,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: AppColors.borderSubtle),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  CachedNetworkImage(
                    imageUrl: thumbUrl,
                    cacheManager: GatewayImageCacheManager.instance,
                    httpHeaders: {'X-API-Token': apiToken},
                    fit: BoxFit.cover,
                    placeholder: (_, _) =>
                        Container(color: AppColors.bgElevated),
                    errorWidget: (_, _, _) => const Center(
                      child: Icon(
                        Icons.broken_image_outlined,
                        color: AppColors.textMuted,
                      ),
                    ),
                  ),
                  if (blurred)
                    BackdropFilter(
                      filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                      child: Container(
                        color: Colors.black.withValues(alpha: 0.35),
                        alignment: Alignment.center,
                        child: const Icon(
                          Icons.visibility_off_rounded,
                          color: Colors.white70,
                        ),
                      ),
                    ),
                  Positioned(
                    top: 6,
                    left: 6,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.65),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        gallery.category,
                        style: const TextStyle(
                          fontSize: 10,
                          color: Colors.white,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    bottom: 6,
                    right: 6,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.7),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        gallery.pageCount > 0
                            ? '${gallery.pageCount}P · ★${gallery.ratingScore.toStringAsFixed(1)}'
                            : '点击阅读',
                        style: const TextStyle(
                          fontSize: 10,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(8),
              child: Text(
                gallery.titleJpn.isNotEmpty ? gallery.titleJpn : gallery.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  height: 1.25,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
