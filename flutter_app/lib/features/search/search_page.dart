import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';

import '../../core/file_saver.dart';
import '../../core/models.dart';
import '../../core/providers.dart';
import '../diagnostics/diagnostics_sheet.dart';
import '../viewer/image_viewer_page.dart';
import 'post_card.dart';

class SearchPage extends ConsumerStatefulWidget {
  const SearchPage({super.key});

  @override
  ConsumerState<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends ConsumerState<SearchPage> {
  final TextEditingController _inputCtrl = TextEditingController();
  final ScrollController _scrollCtrl = ScrollController();
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();

  Timer? _debounce;
  List<TagSuggestion> _suggestions = [];
  bool _initialLoaded = false;

  @override
  void initState() {
    super.initState();
    _scrollCtrl.addListener(_onScroll);
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _inputCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scrollCtrl.hasClients) return;
    if (_scrollCtrl.position.pixels >=
        _scrollCtrl.position.maxScrollExtent - 480) {
      ref.read(searchProvider.notifier).loadMore();
    }
  }

  void _onQueryChanged(String value) {
    _debounce?.cancel();
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      setState(() => _suggestions = []);
      return;
    }
    final lastToken = trimmed.split(RegExp(r'\s+')).last;
    final cleanToken = lastToken.startsWith('+') || lastToken.startsWith('-')
        ? lastToken.substring(1)
        : lastToken;
    if (cleanToken.isEmpty) {
      setState(() => _suggestions = []);
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 260), () async {
      try {
        final client = ref.read(gatewayClientProvider);
        final list = await client.autocomplete(cleanToken);
        if (mounted) setState(() => _suggestions = list);
      } catch (_) {}
    });
  }

  void _applySuggestion(TagSuggestion s, {bool exclude = false}) {
    if (exclude) {
      ref.read(searchProvider.notifier).addExcludeTag(s.tag);
    } else {
      ref.read(searchProvider.notifier).addIncludeTag(s.tag);
    }
    _inputCtrl.clear();
    setState(() => _suggestions = []);
    ref.read(searchProvider.notifier).executeSearch(queryOverride: '');
  }

  void _submitSearch() {
    setState(() => _suggestions = []);
    ref
        .read(searchProvider.notifier)
        .executeSearch(queryOverride: _inputCtrl.text.trim());
  }

  Future<void> _handleSave(UnifiedPost post) async {
    try {
      final path = await saveOriginalPost(
        client: ref.read(gatewayClientProvider),
        config: ref.read(connectionProvider).config,
        post: post,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已保存原图: $path')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('保存失败: $e')),
        );
      }
    }
  }

  Future<void> _triggerBossKey() async {
    await ref.read(settingsProvider.notifier).setSafetyMode(SafetyMode.sfw);
    await ref.read(searchProvider.notifier).executeSearch();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('已一键切换至 SFW 纯一般向安全模式'),
          duration: Duration(seconds: 2),
        ),
      );
    }
  }

  void _adjustColumns(int delta) {
    final conn = ref.read(connectionProvider);
    final isDesktop =
        !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);
    if (isDesktop) {
      final next = (conn.config.desktopColumns + delta).clamp(2, 9);
      ref.read(connectionProvider.notifier).updateConfig(
            conn.config.copyWith(desktopColumns: next),
            reprobe: false,
          );
    } else {
      final next = (conn.config.mobileColumns + delta).clamp(2, 4);
      ref.read(connectionProvider.notifier).updateConfig(
            conn.config.copyWith(mobileColumns: next),
            reprobe: false,
          );
    }
  }

  Future<void> _selectQuickRatingPreset(List<ContentRating> ratings) async {
    final wantsAdult = ratings.any((r) => r != ContentRating.general);
    final currentSafety = ref.read(settingsProvider).effectiveSafetyMode;
    // Automatically lift SFW lock when user explicitly picks an adult rating filter
    if (wantsAdult && currentSafety == SafetyMode.sfw) {
      await ref.read(settingsProvider.notifier).setSafetyMode(SafetyMode.nsfw);
    }
    ref
        .read(searchProvider.notifier)
        .updateFilters(selectedRatings: ratings);
    await ref
        .read(searchProvider.notifier)
        .executeSearch(clearExisting: true);
  }

  bool _sameRatingSet(List<ContentRating> a, List<ContentRating> b) {
    if (a.length != b.length) return false;
    return a.toSet().containsAll(b);
  }

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(connectionProvider);
    final settings = ref.watch(settingsProvider);
    final search = ref.watch(searchProvider);
    final favs = ref.watch(favoritesProvider);

    // Auto-run initial load once gateway probe succeeds
    if (!_initialLoaded && !conn.probing && conn.probe?.reachable == true) {
      _initialLoaded = true;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        await ref.read(settingsProvider.notifier).load();
        await ref.read(favoritesProvider.notifier).load();
        await ref.read(searchProvider.notifier).executeSearch();
      });
    }

    final isDesktop =
        !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);
    final columns = isDesktop
        ? conn.config.desktopColumns
        : conn.config.mobileColumns;

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyB): _triggerBossKey,
      },
      child: Focus(
        autofocus: false,
        child: Scaffold(
          key: _scaffoldKey,
          endDrawer: _FilterDrawer(
            onApply: () {
              Navigator.of(context).pop();
              ref.read(searchProvider.notifier).executeSearch();
            },
          ),
          body: SafeArea(
            child: Column(
              children: [
                // Top Search & Safety Toolbar
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
                  child: Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _inputCtrl,
                          onChanged: _onQueryChanged,
                          onSubmitted: (_) => _submitSearch(),
                          decoration: InputDecoration(
                            hintText: '搜索中/英标签（例：初音未来、+白丝 -monochrome）',
                            prefixIcon: const Icon(Icons.search_rounded),
                            suffixIcon: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (_inputCtrl.text.isNotEmpty)
                                  IconButton(
                                    icon: const Icon(Icons.clear, size: 18),
                                    onPressed: () {
                                      _inputCtrl.clear();
                                      setState(() => _suggestions = []);
                                    },
                                  ),
                                IconButton(
                                  tooltip: '搜索',
                                  icon: const Icon(Icons.arrow_forward_rounded),
                                  onPressed: _submitSearch,
                                ),
                              ],
                            ),
                            filled: true,
                            isDense: true,
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(14),
                              borderSide: BorderSide.none,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      // Quick Safety Mode selector
                      PopupMenuButton<SafetyMode>(
                        tooltip: '切换内容安全分级',
                        initialValue: settings.effectiveSafetyMode,
                        onSelected: (mode) async {
                          await ref
                              .read(settingsProvider.notifier)
                              .setSafetyMode(mode);
                          await ref
                              .read(searchProvider.notifier)
                              .executeSearch();
                        },
                        itemBuilder: (_) => SafetyMode.values
                            .map(
                              (m) => PopupMenuItem(
                                value: m,
                                child: Text(m.labelZh),
                              ),
                            )
                            .toList(),
                        child: Chip(
                          avatar: Icon(
                            settings.effectiveSafetyMode == SafetyMode.sfw
                                ? Icons.shield_rounded
                                : settings.effectiveSafetyMode ==
                                        SafetyMode.mixed
                                    ? Icons.blur_on_rounded
                                    : Icons.whatshot_rounded,
                            size: 16,
                          ),
                          label: Text(settings.effectiveSafetyMode.labelZh),
                        ),
                      ),
                      const SizedBox(width: 4),
                      if (isDesktop)
                        IconButton(
                          tooltip: '老板键 (B)：一键切回 SFW',
                          icon: const Icon(Icons.security_rounded),
                          onPressed: _triggerBossKey,
                        ),
                      IconButton(
                        tooltip: '网络诊断',
                        icon: Badge(
                          smallSize: 8,
                          backgroundColor: conn.probe?.reachable == true
                              ? Colors.green
                              : Colors.redAccent,
                          child: const Icon(Icons.monitor_heart_outlined),
                        ),
                        onPressed: () => showNetworkDiagnosticsSheet(context),
                      ),
                      IconButton(
                        tooltip: '高级筛选',
                        icon: const Icon(Icons.tune_rounded),
                        onPressed: () =>
                            _scaffoldKey.currentState?.openEndDrawer(),
                      ),
                    ],
                  ),
                ),

                // Autocomplete dropdown
                if (_suggestions.isNotEmpty)
                  Container(
                    margin: const EdgeInsets.symmetric(horizontal: 12),
                    constraints: const BoxConstraints(maxHeight: 220),
                    decoration: BoxDecoration(
                      color: Theme.of(context).colorScheme.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(12),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.2),
                          blurRadius: 10,
                        ),
                      ],
                    ),
                    child: ListView.separated(
                      shrinkWrap: true,
                      itemCount: _suggestions.length,
                      separatorBuilder: (_, _) => const Divider(height: 1),
                      itemBuilder: (_, idx) {
                        final s = _suggestions[idx];
                        return ListTile(
                          dense: true,
                          title: Text(s.tag),
                          subtitle: s.alias != null
                              ? Text('别名: ${s.alias}')
                              : Text(
                                  '${s.source} · ${s.category}${s.postCount != null ? ' (${s.postCount})' : ''}',
                                ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                tooltip: '+包含',
                                icon: const Icon(Icons.add_circle_outline,
                                    size: 18),
                                onPressed: () => _applySuggestion(s),
                              ),
                              IconButton(
                                tooltip: '-排除',
                                icon: const Icon(Icons.remove_circle_outline,
                                    size: 18),
                                onPressed: () =>
                                    _applySuggestion(s, exclude: true),
                              ),
                            ],
                          ),
                          onTap: () => _applySuggestion(s),
                        );
                      },
                    ),
                  ),

                // Quick Content Rating Preset Strip (1-tap SFW / Adult / R18 filtering)
                SizedBox(
                  height: 38,
                  child: ListView(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    scrollDirection: Axis.horizontal,
                    children: [
                      (
                        '全部分级',
                        const <ContentRating>[],
                      ),
                      (
                        '仅一般向',
                        const [ContentRating.general],
                      ),
                      (
                        '擦边 / 可疑',
                        const [
                          ContentRating.sensitive,
                          ContentRating.questionable,
                        ],
                      ),
                      (
                        '仅 R18 成人',
                        const [ContentRating.explicit],
                      ),
                      (
                        '成人全部 (可疑+R18)',
                        const [
                          ContentRating.questionable,
                          ContentRating.explicit,
                        ],
                      ),
                    ].map((preset) {
                      final selected =
                          _sameRatingSet(search.selectedRatings, preset.$2);
                      return Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: ChoiceChip(
                          label: Text(
                            preset.$1,
                            style: const TextStyle(fontSize: 12),
                          ),
                          visualDensity: VisualDensity.compact,
                          selected: selected,
                          onSelected: (_) =>
                              _selectQuickRatingPreset(preset.$2),
                        ),
                      );
                    }).toList(),
                  ),
                ),

                // Active include/exclude tag chips + column zoom controls
                if (search.includeTags.isNotEmpty ||
                    search.excludeTags.isNotEmpty ||
                    isDesktop)
                  Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                    child: Row(
                      children: [
                        Expanded(
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              children: [
                                ...search.includeTags.map(
                                  (t) => Padding(
                                    padding: const EdgeInsets.only(right: 6),
                                    child: InputChip(
                                      label: Text('+$t'),
                                      onDeleted: () {
                                        ref
                                            .read(searchProvider.notifier)
                                            .removeIncludeTag(t);
                                        ref
                                            .read(searchProvider.notifier)
                                            .executeSearch();
                                      },
                                    ),
                                  ),
                                ),
                                ...search.excludeTags.map(
                                  (t) => Padding(
                                    padding: const EdgeInsets.only(right: 6),
                                    child: InputChip(
                                      label: Text('-$t'),
                                      backgroundColor: Theme.of(context)
                                          .colorScheme
                                          .errorContainer,
                                      onDeleted: () {
                                        ref
                                            .read(searchProvider.notifier)
                                            .removeExcludeTag(t);
                                        ref
                                            .read(searchProvider.notifier)
                                            .executeSearch();
                                      },
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        if (isDesktop) ...[
                          IconButton(
                            tooltip: '减少列数',
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.zoom_in_rounded, size: 18),
                            onPressed: () => _adjustColumns(-1),
                          ),
                          Text('$columns列',
                              style: Theme.of(context).textTheme.labelSmall),
                          IconButton(
                            tooltip: '增加列数',
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.zoom_out_rounded, size: 18),
                            onPressed: () => _adjustColumns(1),
                          ),
                        ],
                      ],
                    ),
                  ),

                // Connection / Error / Warning banner (always visible even when stale items exist)
                if (search.loading && search.items.isNotEmpty)
                  const LinearProgressIndicator(minHeight: 2),
                if (conn.probe != null && !conn.probe!.reachable)
                  MaterialBanner(
                    content: Text(
                      '未连接到本地聚合网关 (${conn.activeEndpoint})，点击右侧「诊断」一键排查网络。',
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => showNetworkDiagnosticsSheet(context),
                        child: const Text('一键诊断'),
                      ),
                      TextButton(
                        onPressed: () =>
                            ref.read(connectionProvider.notifier).probeNow(),
                        child: const Text('重试连接'),
                      ),
                    ],
                  ),
                if (search.error != null && search.items.isNotEmpty)
                  Container(
                    width: double.infinity,
                    margin:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: Theme.of(context).colorScheme.errorContainer,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            '最新检索失败（当前显示旧结果）: ${search.error}',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: Theme.of(context)
                                  .colorScheme
                                  .onErrorContainer,
                            ),
                          ),
                        ),
                        TextButton(
                          onPressed: () =>
                              showNetworkDiagnosticsSheet(context),
                          child: const Text('诊断'),
                        ),
                      ],
                    ),
                  ),
                if (search.warnings.isNotEmpty)
                  Container(
                    width: double.infinity,
                    margin:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: Theme.of(context)
                          .colorScheme
                          .secondaryContainer
                          .withValues(alpha: 0.6),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      '部分源站提示: ${search.warnings.map((w) => '${w.source}(${w.code})').join(' · ')}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),

                // Main Masonry Waterfall Grid (with Desktop Ctrl+Scroll column zoom)
                Expanded(
                  child: Listener(
                    onPointerSignal: (signal) {
                      if (isDesktop &&
                          signal is PointerScrollEvent &&
                          HardwareKeyboard.instance.isControlPressed) {
                        _adjustColumns(signal.scrollDelta.dy > 0 ? 1 : -1);
                      }
                    },
                    child: RefreshIndicator(
                      onRefresh: () =>
                          ref.read(searchProvider.notifier).executeSearch(),
                      child: search.loading && search.items.isEmpty
                          ? const Center(child: CircularProgressIndicator())
                          : search.error != null && search.items.isEmpty
                              ? Center(
                                  child: Padding(
                                    padding: const EdgeInsets.all(24),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        const Icon(Icons.cloud_off_rounded,
                                            size: 48),
                                        const SizedBox(height: 12),
                                        Text('检索失败: ${search.error}'),
                                        const SizedBox(height: 12),
                                        FilledButton(
                                          onPressed: _submitSearch,
                                          child: const Text('重试'),
                                        ),
                                      ],
                                    ),
                                  ),
                                )
                              : search.items.isEmpty
                                  ? Center(
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          const Icon(
                                              Icons.image_search_rounded,
                                              size: 52),
                                          const SizedBox(height: 12),
                                          const Text('暂无匹配结果，试试输入“初音未来”或放宽筛选条件'),
                                          const SizedBox(height: 12),
                                          FilledButton.tonal(
                                            onPressed: () {
                                              _inputCtrl.text = '初音未来';
                                              _submitSearch();
                                            },
                                            child: const Text('搜一下“初音未来”'),
                                          ),
                                        ],
                                      ),
                                    )
                                  : MasonryGridView.count(
                                      controller: _scrollCtrl,
                                      padding: const EdgeInsets.all(10),
                                      crossAxisCount: columns,
                                      mainAxisSpacing: 8,
                                      crossAxisSpacing: 8,
                                      itemCount: search.items.length +
                                          (search.loadingMore ? 1 : 0),
                                      itemBuilder: (ctx, idx) {
                                        if (idx >= search.items.length) {
                                          return const Padding(
                                            padding: EdgeInsets.all(16),
                                            child: Center(
                                              child:
                                                  CircularProgressIndicator(),
                                            ),
                                          );
                                        }
                                        final post = search.items[idx];
                                        return PostCard(
                                          post: post,
                                          baseUrl: conn.activeEndpoint,
                                          apiToken: conn.config.apiToken,
                                          safetyMode:
                                              settings.effectiveSafetyMode,
                                          isFavorite:
                                              favs.uidSet.contains(post.uid),
                                          collections: favs.collections,
                                          onTap: () {
                                            Navigator.of(context).push(
                                              MaterialPageRoute<void>(
                                                builder: (_) => ImageViewerPage(
                                                  posts: search.items,
                                                  initialIndex: idx,
                                                  onTagSelected: (tag) {
                                                    ref
                                                        .read(searchProvider
                                                            .notifier)
                                                        .addIncludeTag(tag);
                                                    ref
                                                        .read(searchProvider
                                                            .notifier)
                                                        .executeSearch();
                                                  },
                                                ),
                                              ),
                                            );
                                          },
                                          onToggleFavorite: () => ref
                                              .read(favoritesProvider.notifier)
                                              .toggleFavorite(post),
                                          onFavoriteToCollection: (col) => ref
                                              .read(favoritesProvider.notifier)
                                              .toggleFavorite(
                                                post,
                                                collectionName: col,
                                              ),
                                          onSaveOriginal: () =>
                                              _handleSave(post),
                                          onBlockTag: (tag) async {
                                            final messenger =
                                                ScaffoldMessenger.of(ctx);
                                            await ref
                                                .read(settingsProvider.notifier)
                                                .addSoftBlockedTag(tag);
                                            await ref
                                                .read(searchProvider.notifier)
                                                .executeSearch();
                                            if (ctx.mounted) {
                                              messenger.showSnackBar(
                                                SnackBar(
                                                    content:
                                                        Text('已加入屏蔽词: $tag')),
                                              );
                                            }
                                          },
                                        );
                                      },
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

class _FilterDrawer extends ConsumerWidget {
  final VoidCallback onApply;

  const _FilterDrawer({required this.onApply});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final search = ref.watch(searchProvider);
    final settings = ref.watch(settingsProvider);
    final sites = settings.data?.sites ?? [];

    return Drawer(
      width: 320,
      child: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text('高级筛选', style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 16),
            Text('内容安全分级', style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 8),
            SegmentedButton<SafetyMode>(
              segments: SafetyMode.values
                  .map(
                    (m) => ButtonSegment(
                      value: m,
                      label: Text(m.labelZh, style: const TextStyle(fontSize: 12)),
                    ),
                  )
                  .toList(),
              selected: {settings.effectiveSafetyMode},
              onSelectionChanged: (sel) {
                ref.read(settingsProvider.notifier).setSafetyMode(sel.first);
                if (sel.first == SafetyMode.sfw) {
                  ref
                      .read(searchProvider.notifier)
                      .updateFilters(selectedRatings: const []);
                }
              },
            ),
            const SizedBox(height: 18),
            Text('内容分级精确筛选（勾选 R18 自动解除 SFW 锁定）',
                style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: ContentRating.values.map((r) {
                final selected = search.selectedRatings.contains(r);
                return FilterChip(
                  label: Text(r.labelZh),
                  selected: selected,
                  onSelected: (val) {
                    final next = List<ContentRating>.from(search.selectedRatings);
                    if (val) {
                      next.add(r);
                      if (r != ContentRating.general &&
                          settings.effectiveSafetyMode == SafetyMode.sfw) {
                        ref
                            .read(settingsProvider.notifier)
                            .setSafetyMode(SafetyMode.nsfw);
                      }
                    } else {
                      next.remove(r);
                    }
                    ref
                        .read(searchProvider.notifier)
                        .updateFilters(selectedRatings: next);
                  },
                );
              }).toList(),
            ),
            const SizedBox(height: 18),
            Text('排序方式', style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: SortOrder.values
                  .map(
                    (s) => ChoiceChip(
                      label: Text(s.labelZh),
                      selected: search.sort == s,
                      onSelected: (_) => ref
                          .read(searchProvider.notifier)
                          .updateFilters(sort: s),
                    ),
                  )
                  .toList(),
            ),
            const SizedBox(height: 18),
            Text('画面比例', style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: OrientationFilter.values
                  .map(
                    (o) => ChoiceChip(
                      label: Text(o.labelZh),
                      selected: search.orientation == o,
                      onSelected: (_) => ref
                          .read(searchProvider.notifier)
                          .updateFilters(orientation: o),
                    ),
                  )
                  .toList(),
            ),
            const SizedBox(height: 18),
            Text('最低分辨率', style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                ('不限', null, null),
                ('720p+', 1280, 720),
                ('1080p+', 1920, 1080),
                ('2K+', 2560, 1440),
              ].map((preset) {
                final selected = search.minWidth == preset.$2;
                return ChoiceChip(
                  label: Text(preset.$1),
                  selected: selected,
                  onSelected: (_) => ref
                      .read(searchProvider.notifier)
                      .updateFilters(
                        minWidth: preset.$2,
                        minHeight: preset.$3,
                        clearMinRes: preset.$2 == null,
                      ),
                );
              }).toList(),
            ),
            const SizedBox(height: 18),
            Text('本次检索源站（留空则按全局启用）',
                style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: sites.map((site) {
                final disabledBySfw =
                    settings.effectiveSafetyMode == SafetyMode.sfw &&
                        site.nsfwOnly;
                final selected = search.selectedSources.contains(site.siteKey);
                return FilterChip(
                  label: Text(site.displayName),
                  selected: selected,
                  onSelected: disabledBySfw
                      ? null
                      : (val) {
                          final next = List<String>.from(search.selectedSources);
                          if (val) {
                            next.add(site.siteKey);
                          } else {
                            next.remove(site.siteKey);
                          }
                          ref
                              .read(searchProvider.notifier)
                              .updateFilters(selectedSources: next);
                        },
                );
              }).toList(),
            ),
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: onApply,
              icon: const Icon(Icons.check_rounded),
              label: const Text('应用并刷新检索'),
            ),
          ],
        ),
      ),
    );
  }
}
