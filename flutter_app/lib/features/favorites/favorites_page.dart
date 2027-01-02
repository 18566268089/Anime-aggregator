import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/file_saver.dart';
import '../../core/image_cache.dart';
import '../../core/models.dart';
import '../../core/providers.dart';
import '../../core/theme.dart';
import '../search/post_card.dart';
import '../viewer/image_viewer_page.dart';

class FavoritesPage extends ConsumerStatefulWidget {
  const FavoritesPage({super.key});

  @override
  ConsumerState<FavoritesPage> createState() => _FavoritesPageState();
}

class _FavoritesPageState extends ConsumerState<FavoritesPage> {
  final TextEditingController _searchCtrl = TextEditingController();
  bool _archiving = false;
  String _archiveStatus = '';

  Future<void> _batchArchiveCurrent(
    List<FavoriteItem> items,
    String folderName,
  ) async {
    if (_archiving || items.isEmpty) return;
    setState(() {
      _archiving = true;
      _archiveStatus = '0 / ${items.length}';
    });
    final messenger = ScaffoldMessenger.of(context);
    try {
      final res = await batchArchivePosts(
        client: ref.read(gatewayClientProvider),
        config: ref.read(connectionProvider).config,
        posts: items.map((e) => e.post).toList(),
        folderName: folderName == 'all' ? 'all_favorites' : folderName,
        onProgress: (done, total) {
          if (mounted) {
            setState(() => _archiveStatus = '$done / $total');
          }
        },
      );
      if (mounted) {
        messenger.showSnackBar(
          SnackBar(
            content: Text(
              '批量归档完成：成功 ${res.succeeded} 张，失败 ${res.failed} 张\n目录: ${res.targetSummary}',
            ),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _archiving = false;
          _archiveStatus = '';
        });
      }
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (ref.read(connectionProvider).probe?.reachable == true) {
        ref.read(favoritesProvider.notifier).load();
      }
    });
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(connectionProvider);
    final settings = ref.watch(settingsProvider);
    final favs = ref.watch(favoritesProvider);

    final isDesktop =
        !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);
    final columns = isDesktop
        ? conn.config.desktopColumns
        : conn.config.mobileColumns;

    final collectionNames = ['all', ...favs.collections];

    return Scaffold(
      backgroundColor: AppColors.bgObsidian,
      body: SafeArea(
        child: CustomScrollView(
          slivers: [
            // Clean Header
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 12, 10),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            '云端同步收藏夹',
                            style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'Windows & Android 实时一致 · 共 ${favs.items.length} 张作品',
                            style: const TextStyle(
                              fontSize: 12,
                              color: AppColors.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (favs.items.isNotEmpty)
                      TextButton.icon(
                        onPressed: _archiving
                            ? null
                            : () => _batchArchiveCurrent(
                                  favs.items,
                                  favs.selectedCollection,
                                ),
                        icon: _archiving
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: AppColors.violet,
                                ),
                              )
                            : const Icon(Icons.drive_folder_upload_rounded,
                                size: 17),
                        label: Text(
                          _archiving ? _archiveStatus : '批量归档',
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                    IconButton(
                      tooltip: '刷新收藏',
                      icon: const Icon(Icons.refresh_rounded),
                      onPressed: () =>
                          ref.read(favoritesProvider.notifier).load(),
                    ),
                  ],
                ),
              ),
            ),

            // Search Input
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
                    onSubmitted: (val) => ref
                        .read(favoritesProvider.notifier)
                        .load(query: val.trim()),
                    style: const TextStyle(fontSize: 13),
                    decoration: InputDecoration(
                      hintText: '在收藏夹内按标签筛选...',
                      hintStyle: const TextStyle(
                        fontSize: 12.5,
                        color: AppColors.textMuted,
                      ),
                      prefixIcon: const Icon(
                        Icons.search_rounded,
                        size: 19,
                        color: AppColors.textMuted,
                      ),
                      suffixIcon: _searchCtrl.text.isNotEmpty
                          ? IconButton(
                              icon: const Icon(Icons.close_rounded, size: 17),
                              onPressed: () {
                                _searchCtrl.clear();
                                ref
                                    .read(favoritesProvider.notifier)
                                    .load(query: '');
                              },
                            )
                          : null,
                      border: InputBorder.none,
                      contentPadding: const EdgeInsets.symmetric(vertical: 11),
                    ),
                  ),
                ),
              ),
            ),

            // Cover-Card Collection Album Strip
            SliverToBoxAdapter(
              child: SizedBox(
                height: 112,
                child: ListView.separated(
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  scrollDirection: Axis.horizontal,
                  itemCount: collectionNames.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 10),
                  itemBuilder: (_, idx) {
                    final col = collectionNames[idx];
                    final selected = favs.selectedCollection == col;
                    final colItems = col == 'all'
                        ? favs.items
                        : favs.items
                            .where((e) => e.collectionName == col)
                            .toList();
                    return _AlbumCoverCard(
                      title: col == 'all' ? '全部收藏' : col,
                      count: colItems.length,
                      selected: selected,
                      previewPosts:
                          colItems.take(2).map((e) => e.post).toList(),
                      baseUrl: conn.activeEndpoint,
                      apiToken: conn.config.apiToken,
                      onTap: () => ref
                          .read(favoritesProvider.notifier)
                          .load(collection: col),
                    );
                  },
                ),
              ),
            ),

            const SliverToBoxAdapter(child: SizedBox(height: 12)),

            // Favorites Masonry Grid
            if (favs.loading && favs.items.isEmpty)
              const SliverFillRemaining(
                child: Center(
                  child: CircularProgressIndicator(color: AppColors.violet),
                ),
              )
            else if (favs.items.isEmpty)
              const SliverFillRemaining(
                child: Center(
                  child: Text(
                    '当前画册与安全模式下暂无收藏作品',
                    style: TextStyle(color: AppColors.textSecondary),
                  ),
                ),
              )
            else
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(10, 0, 10, 16),
                sliver: SliverMasonryGrid.count(
                  crossAxisCount: columns,
                  mainAxisSpacing: 8,
                  crossAxisSpacing: 8,
                  childCount: favs.items.length,
                  itemBuilder: (_, idx) {
                    final item = favs.items[idx];
                    final posts = favs.items.map((e) => e.post).toList();
                    return PostCard(
                      post: item.post,
                      baseUrl: conn.activeEndpoint,
                      apiToken: conn.config.apiToken,
                      safetyMode: settings.effectiveSafetyMode,
                      blurMaskEnabled: settings.blurMaskEnabled,
                      isFavorite: true,
                      collections: favs.collections,
                      onTap: () {
                        Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => ImageViewerPage(
                              posts: posts,
                              initialIndex: idx,
                            ),
                          ),
                        );
                      },
                      onToggleFavorite: () => ref
                          .read(favoritesProvider.notifier)
                          .toggleFavorite(item.post),
                      onFavoriteToCollection: (col) => ref
                          .read(favoritesProvider.notifier)
                          .toggleFavorite(item.post, collectionName: col),
                      onSaveOriginal: () async {
                        final messenger = ScaffoldMessenger.of(context);
                        try {
                          final path = await saveOriginalPost(
                            client: ref.read(gatewayClientProvider),
                            config: conn.config,
                            post: item.post,
                          );
                          if (context.mounted) {
                            messenger.showSnackBar(
                              SnackBar(content: Text('原图已保存: $path')),
                            );
                          }
                        } catch (e) {
                          if (context.mounted) {
                            messenger.showSnackBar(
                              SnackBar(content: Text('保存失败: $e')),
                            );
                          }
                        }
                      },
                      onBlockTag: (tag) => ref
                          .read(settingsProvider.notifier)
                          .addSoftBlockedTag(tag),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _AlbumCoverCard extends StatelessWidget {
  final String title;
  final int count;
  final bool selected;
  final List<UnifiedPost> previewPosts;
  final String baseUrl;
  final String apiToken;
  final VoidCallback onTap;

  const _AlbumCoverCard({
    required this.title,
    required this.count,
    required this.selected,
    required this.previewPosts,
    required this.baseUrl,
    required this.apiToken,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(16),
      onTap: onTap,
      child: Container(
        width: 148,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: AppColors.bgCard,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: selected ? AppColors.violet : AppColors.borderSubtle,
            width: selected ? 1.6 : 1,
          ),
        ),
        child: Column(
          children: [
            Expanded(
              child: previewPosts.isEmpty
                  ? Container(
                      color: AppColors.bgInput,
                      alignment: Alignment.center,
                      child: const Icon(
                        Icons.collections_outlined,
                        color: AppColors.textMuted,
                        size: 24,
                      ),
                    )
                  : Row(
                      children: List.generate(2, (i) {
                        if (i >= previewPosts.length) {
                          return Expanded(
                            child: Container(color: AppColors.bgInput),
                          );
                        }
                        final post = previewPosts[i];
                        final url = post.resolveUrl(baseUrl, post.thumbUrl);
                        return Expanded(
                          child: Padding(
                            padding: EdgeInsets.only(left: i == 1 ? 1.5 : 0),
                            child: CachedNetworkImage(
                              imageUrl: url,
                              cacheManager: GatewayImageCacheManager.instance,
                              httpHeaders: {'X-API-Token': apiToken},
                              memCacheWidth: 240,
                              fit: BoxFit.cover,
                              height: double.infinity,
                              errorWidget: (_, _, _) =>
                                  Container(color: AppColors.bgInput),
                            ),
                          ),
                        );
                      }),
                    ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: selected ? Colors.white : AppColors.textPrimary,
                      ),
                    ),
                  ),
                  Text(
                    '$count',
                    style: const TextStyle(
                      fontSize: 11,
                      color: AppColors.textMuted,
                    ),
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
