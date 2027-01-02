import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/file_saver.dart';
import '../../core/models.dart';
import '../../core/providers.dart';
import '../../core/theme.dart';
import '../search/post_card.dart';
import '../viewer/image_viewer_page.dart';

class ArtistsPage extends ConsumerStatefulWidget {
  const ArtistsPage({super.key});

  @override
  ConsumerState<ArtistsPage> createState() => _ArtistsPageState();
}

class _ArtistsPageState extends ConsumerState<ArtistsPage> {
  List<FollowedArtistItem> _artists = const [];
  List<UnifiedPost> _items = const [];
  int? _selectedArtistId;
  bool _loading = false;
  bool _syncing = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadFeed());
  }

  Future<void> _loadFeed() async {
    final conn = ref.read(connectionProvider);
    if (conn.probe?.reachable != true) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final client = ref.read(gatewayClientProvider);
      final mode = ref.read(settingsProvider).effectiveSafetyMode;
      final res = await client.getArtistFeed(
        artistId: _selectedArtistId,
        safetyMode: mode,
      );
      if (!mounted) return;
      setState(() {
        _artists = res.artists;
        _items = res.items;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  Future<void> _syncNow() async {
    if (_syncing) return;
    setState(() => _syncing = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final client = ref.read(gatewayClientProvider);
      final total = await client.syncArtists(artistId: _selectedArtistId);
      await _loadFeed();
      if (mounted) {
        messenger.showSnackBar(
          SnackBar(content: Text('追更同步完成，共抓取 $total 张作品')),
        );
      }
    } catch (e) {
      if (mounted) {
        messenger.showSnackBar(SnackBar(content: Text('同步失败: $e')));
      }
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  Future<void> _openFollowDialog() async {
    String source = 'yandere';
    final handleCtrl = TextEditingController();
    final nameCtrl = TextEditingController();

    final created = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlgState) => AlertDialog(
          backgroundColor: AppColors.bgSurface,
          title: const Text('关注新画师'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '选择平台',
                  style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
                ),
                const SizedBox(height: 6),
                DropdownButtonFormField<String>(
                  initialValue: source,
                  dropdownColor: AppColors.bgElevated,
                  decoration: const InputDecoration(isDense: true),
                  items: const [
                    DropdownMenuItem(value: 'yandere', child: Text('Yande.re (免登)')),
                    DropdownMenuItem(value: 'safebooru', child: Text('Safebooru (免登)')),
                    DropdownMenuItem(value: 'konachan', child: Text('Konachan (免登)')),
                    DropdownMenuItem(value: 'danbooru', child: Text('Danbooru')),
                    DropdownMenuItem(value: 'pixiv', child: Text('Pixiv (填 user_id)')),
                    DropdownMenuItem(value: 'x', child: Text('X / Twitter (填 @handle)')),
                    DropdownMenuItem(value: 'wallhaven', child: Text('Wallhaven')),
                  ],
                  onChanged: (v) {
                    if (v != null) setDlgState(() => source = v);
                  },
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: handleCtrl,
                  decoration: InputDecoration(
                    labelText: switch (source) {
                      'pixiv' => 'Pixiv 画师 UID (例如 123456)',
                      'x' => 'X 用户名 (例如 @wlopwangling)',
                      _ => '画师标准标签 (例如 wlop / mika_pikazo)',
                    },
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(
                    labelText: '备注昵称（可选）',
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('关注并立即同步'),
            ),
          ],
        ),
      ),
    );

    final handle = handleCtrl.text.trim();
    final display = nameCtrl.text.trim();
    handleCtrl.dispose();
    nameCtrl.dispose();

    if (created != true || handle.isEmpty) return;

    setState(() => _syncing = true);
    try {
      await ref.read(gatewayClientProvider).followArtist(
            source: source,
            artistHandle: handle,
            displayName: display.isEmpty ? null : display,
          );
      await _loadFeed();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('关注失败: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  Future<void> _unfollow(FollowedArtistItem artist) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.bgSurface,
        title: const Text('取消关注画师？'),
        content: Text('确定取消关注「${artist.displayName}」(${artist.source}) 吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('确认取关'),
          ),
        ],
      ),
    );
    if (confirm != true) return;
    await ref.read(gatewayClientProvider).unfollowArtist(artist.id);
    if (_selectedArtistId == artist.id) {
      _selectedArtistId = null;
    }
    await _loadFeed();
  }

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(connectionProvider);
    final settings = ref.watch(settingsProvider);
    final favs = ref.watch(favoritesProvider);

    final isDesktop =
        !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);
    final columns =
        isDesktop ? conn.config.desktopColumns : conn.config.mobileColumns;

    return Scaffold(
      backgroundColor: AppColors.bgObsidian,
      body: SafeArea(
        child: CustomScrollView(
          slivers: [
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
                            '画师追更流',
                            style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '已关注 ${_artists.length} 位画师 · 每 30 分钟自动同步新作',
                            style: const TextStyle(
                              fontSize: 12,
                              color: AppColors.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: '立即同步全部画师',
                      icon: _syncing
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: AppColors.violet,
                              ),
                            )
                          : const Icon(Icons.sync_rounded),
                      onPressed: _syncing ? null : _syncNow,
                    ),
                    const SizedBox(width: 4),
                    FilledButton.icon(
                      onPressed: _openFollowDialog,
                      icon: const Icon(Icons.person_add_alt_1_rounded, size: 17),
                      label: const Text('关注'),
                      style: FilledButton.styleFrom(
                        backgroundColor: AppColors.violet,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),

            // Followed artists horizontal strip
            if (_artists.isNotEmpty)
              SliverToBoxAdapter(
                child: SizedBox(
                  height: 44,
                  child: ListView.separated(
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    scrollDirection: Axis.horizontal,
                    itemCount: _artists.length + 1,
                    separatorBuilder: (_, _) => const SizedBox(width: 8),
                    itemBuilder: (_, idx) {
                      if (idx == 0) {
                        final selected = _selectedArtistId == null;
                        return ChoiceChip(
                          label: const Text('全部动态'),
                          selected: selected,
                          onSelected: (_) {
                            setState(() => _selectedArtistId = null);
                            _loadFeed();
                          },
                        );
                      }
                      final a = _artists[idx - 1];
                      final selected = _selectedArtistId == a.id;
                      return InputChip(
                        label: Text(
                          '${a.displayName} (${a.source}·${a.postCount})',
                          style: const TextStyle(fontSize: 12),
                        ),
                        selected: selected,
                        onSelected: (_) {
                          setState(() => _selectedArtistId = a.id);
                          _loadFeed();
                        },
                        onDeleted: () => _unfollow(a),
                      );
                    },
                  ),
                ),
              ),

            const SliverToBoxAdapter(child: SizedBox(height: 10)),

            if (_error != null)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  child: Text(
                    '加载失败: $_error',
                    style: const TextStyle(color: AppColors.rose, fontSize: 12.5),
                  ),
                ),
              ),

            if (_loading && _items.isEmpty)
              const SliverFillRemaining(
                child: Center(
                  child: CircularProgressIndicator(color: AppColors.violet),
                ),
              )
            else if (_artists.isEmpty)
              SliverFillRemaining(
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.brush_rounded,
                          size: 46,
                          color: AppColors.textMuted,
                        ),
                        const SizedBox(height: 12),
                        const Text(
                          '还没有关注画师',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 6),
                        const Text(
                          '支持免登追更 Yande.re / Safebooru / Konachan 画师，\n在设置填入凭据后亦可追更 Pixiv 与 X 画师。',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 12.5,
                            color: AppColors.textSecondary,
                          ),
                        ),
                        const SizedBox(height: 16),
                        FilledButton.icon(
                          onPressed: _openFollowDialog,
                          icon: const Icon(Icons.add_rounded),
                          label: const Text('添加第一位关注画师'),
                        ),
                      ],
                    ),
                  ),
                ),
              )
            else if (_items.isEmpty)
              const SliverFillRemaining(
                child: Center(
                  child: Text(
                    '当前安全模式下暂无同步作品，点击右上角同步刷新',
                    style: TextStyle(color: AppColors.textSecondary),
                  ),
                ),
              )
            else
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(10, 0, 10, 18),
                sliver: SliverMasonryGrid.count(
                  crossAxisCount: columns,
                  mainAxisSpacing: 8,
                  crossAxisSpacing: 8,
                  childCount: _items.length,
                  itemBuilder: (_, idx) {
                    final post = _items[idx];
                    return PostCard(
                      post: post,
                      baseUrl: conn.activeEndpoint,
                      apiToken: conn.config.apiToken,
                      safetyMode: settings.effectiveSafetyMode,
                      blurMaskEnabled: settings.blurMaskEnabled,
                      isFavorite: favs.uidSet.contains(post.uid),
                      collections: favs.collections,
                      onTap: () {
                        Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => ImageViewerPage(
                              posts: _items,
                              initialIndex: idx,
                            ),
                          ),
                        );
                      },
                      onToggleFavorite: () => ref
                          .read(favoritesProvider.notifier)
                          .toggleFavorite(post),
                      onFavoriteToCollection: (col) => ref
                          .read(favoritesProvider.notifier)
                          .toggleFavorite(post, collectionName: col),
                      onSaveOriginal: () async {
                        final messenger = ScaffoldMessenger.of(context);
                        try {
                          final path = await saveOriginalPost(
                            client: ref.read(gatewayClientProvider),
                            config: conn.config,
                            post: post,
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
