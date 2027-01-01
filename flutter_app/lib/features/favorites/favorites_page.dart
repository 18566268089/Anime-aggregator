import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';

import '../../core/file_saver.dart';
import '../../core/providers.dart';
import '../search/post_card.dart';
import '../viewer/image_viewer_page.dart';

class FavoritesPage extends ConsumerStatefulWidget {
  const FavoritesPage({super.key});

  @override
  ConsumerState<FavoritesPage> createState() => _FavoritesPageState();
}

class _FavoritesPageState extends ConsumerState<FavoritesPage> {
  final TextEditingController _searchCtrl = TextEditingController();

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

    final collectionChips = ['all', ...favs.collections];

    return Scaffold(
      appBar: AppBar(
        title: Text('云端收藏夹 (${favs.items.length})'),
        actions: [
          IconButton(
            tooltip: '刷新收藏',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: () => ref.read(favoritesProvider.notifier).load(),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
            child: TextField(
              controller: _searchCtrl,
              onSubmitted: (val) =>
                  ref.read(favoritesProvider.notifier).load(query: val.trim()),
              decoration: InputDecoration(
                hintText: '在收藏夹内按标签筛选...',
                prefixIcon: const Icon(Icons.search_rounded),
                suffixIcon: _searchCtrl.text.isNotEmpty
                    ? IconButton(
                        icon: const Icon(Icons.clear),
                        onPressed: () {
                          _searchCtrl.clear();
                          ref.read(favoritesProvider.notifier).load(query: '');
                        },
                      )
                    : null,
                isDense: true,
                filled: true,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ),
          SizedBox(
            height: 44,
            child: ListView.separated(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              scrollDirection: Axis.horizontal,
              itemCount: collectionChips.length,
              separatorBuilder: (_, _) => const SizedBox(width: 8),
              itemBuilder: (_, idx) {
                final col = collectionChips[idx];
                final selected = favs.selectedCollection == col;
                return ChoiceChip(
                  label: Text(col == 'all' ? '全部' : col),
                  selected: selected,
                  onSelected: (_) => ref
                      .read(favoritesProvider.notifier)
                      .load(collection: col),
                );
              },
            ),
          ),
          const SizedBox(height: 6),
          Expanded(
            child: favs.loading && favs.items.isEmpty
                ? const Center(child: CircularProgressIndicator())
                : favs.items.isEmpty
                    ? const Center(
                        child: Text('当前分组与安全模式下暂无收藏作品'),
                      )
                    : MasonryGridView.count(
                        padding: const EdgeInsets.all(10),
                        crossAxisCount: columns,
                        mainAxisSpacing: 8,
                        crossAxisSpacing: 8,
                        itemCount: favs.items.length,
                        itemBuilder: (_, idx) {
                          final item = favs.items[idx];
                          final posts = favs.items.map((e) => e.post).toList();
                          return PostCard(
                            post: item.post,
                            baseUrl: conn.activeEndpoint,
                            apiToken: conn.config.apiToken,
                            safetyMode: settings.effectiveSafetyMode,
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
                                .toggleFavorite(
                                  item.post,
                                  collectionName: col,
                                ),
                            onSaveOriginal: () async {
                              try {
                                final path = await saveOriginalPost(
                                  client: ref.read(gatewayClientProvider),
                                  config: conn.config,
                                  post: item.post,
                                );
                                if (context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(content: Text('原图已保存: $path')),
                                  );
                                }
                              } catch (e) {
                                if (context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(content: Text('保存失败: $e')),
                                  );
                                }
                              }
                            },
                            onBlockTag: (tag) async {
                              await ref
                                  .read(settingsProvider.notifier)
                                  .addSoftBlockedTag(tag);
                            },
                          );
                        },
                      ),
          ),
        ],
      ),
    );
  }
}
