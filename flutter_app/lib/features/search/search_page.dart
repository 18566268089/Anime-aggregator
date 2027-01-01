import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/file_saver.dart';
import '../../core/models.dart';
import '../../core/providers.dart';
import '../../core/theme.dart';
import '../diagnostics/diagnostics_sheet.dart';
import '../viewer/image_viewer_page.dart';
import 'filter_sheet.dart';
import 'post_card.dart';

enum _HomeScope { sfw, all, r18, custom }

class SearchPage extends ConsumerStatefulWidget {
  const SearchPage({super.key});

  @override
  ConsumerState<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends ConsumerState<SearchPage> {
  final TextEditingController _inputCtrl = TextEditingController();
  final ScrollController _scrollCtrl = ScrollController();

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
    setState(() {});
    _debounce?.cancel();
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      setState(() => _suggestions = []);
      return;
    }
    final lastToken = trimmed.split(RegExp(r'[\s,，、]+')).last;
    final cleanToken = (lastToken.startsWith('+') || lastToken.startsWith('-'))
        ? lastToken.substring(1)
        : lastToken;
    if (cleanToken.isEmpty) {
      setState(() => _suggestions = []);
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 240), () async {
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
    ref
        .read(searchProvider.notifier)
        .executeSearch(queryOverride: '', clearExisting: true);
  }

  void _submitSearch() {
    setState(() => _suggestions = []);
    ref.read(searchProvider.notifier).executeSearch(
          queryOverride: _inputCtrl.text.trim(),
          clearExisting: true,
        );
  }

  _HomeScope _currentScope(SettingsState settings, SearchState search) {
    if (settings.effectiveSafetyMode == SafetyMode.sfw) {
      return _HomeScope.sfw;
    }
    if (search.selectedRatings.isEmpty) {
      return _HomeScope.all;
    }
    if (search.selectedRatings.length == 1 &&
        search.selectedRatings.first == ContentRating.explicit) {
      return _HomeScope.r18;
    }
    return _HomeScope.custom;
  }

  bool _hasExtraFilters(SearchState search, _HomeScope scope) {
    return scope == _HomeScope.custom ||
        search.orientation != OrientationFilter.any ||
        search.minWidth != null ||
        search.selectedSources.isNotEmpty ||
        search.sort != SortOrder.newest ||
        search.aiFilter != AiFilterMode.all;
  }

  Future<void> _selectScope(_HomeScope target) async {
    final settings = ref.read(settingsProvider);
    if (target == _HomeScope.sfw) {
      await ref.read(settingsProvider.notifier).setSafetyMode(SafetyMode.sfw);
      ref
          .read(searchProvider.notifier)
          .updateFilters(selectedRatings: const []);
    } else if (target == _HomeScope.all) {
      final mode =
          settings.blurMaskEnabled ? SafetyMode.mixed : SafetyMode.nsfw;
      await ref.read(settingsProvider.notifier).setSafetyMode(mode);
      ref
          .read(searchProvider.notifier)
          .updateFilters(selectedRatings: const []);
    } else if (target == _HomeScope.r18) {
      final mode =
          settings.blurMaskEnabled ? SafetyMode.mixed : SafetyMode.nsfw;
      await ref.read(settingsProvider.notifier).setSafetyMode(mode);
      ref
          .read(searchProvider.notifier)
          .updateFilters(selectedRatings: const [ContentRating.explicit]);
    }
    await ref
        .read(searchProvider.notifier)
        .executeSearch(clearExisting: true);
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
          SnackBar(content: Text('原图已保存: $path')),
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
    await _selectScope(_HomeScope.sfw);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('已一键切换至「安全」模式'),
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

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(connectionProvider);
    final settings = ref.watch(settingsProvider);
    final search = ref.watch(searchProvider);
    final favs = ref.watch(favoritesProvider);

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
    final online = conn.probe?.reachable == true;
    final scope = _currentScope(settings, search);
    final hasExtra = _hasExtraFilters(search, scope);

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyB): _triggerBossKey,
      },
      child: Focus(
        autofocus: false,
        child: Scaffold(
          backgroundColor: AppColors.bgObsidian,
          body: SafeArea(
            child: Column(
              children: [
                // === Clean 2-Row Obsidian Header ===
                Container(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
                  decoration: const BoxDecoration(
                    color: AppColors.bgObsidian,
                    border: Border(
                      bottom: BorderSide(color: AppColors.borderSubtle),
                    ),
                  ),
                  child: Column(
                    children: [
                      // Row 1: Full-width pill search bar + integrated status dot + filter button
                      Row(
                        children: [
                          Expanded(
                            child: Container(
                              height: 44,
                              decoration: BoxDecoration(
                                color: AppColors.bgInput,
                                borderRadius: BorderRadius.circular(14),
                                border: Border.all(color: AppColors.borderSubtle),
                              ),
                              child: Row(
                                children: [
                                  // Tappable Live Connection Dot -> Diagnostics
                                  InkWell(
                                    onTap: () =>
                                        showNetworkDiagnosticsSheet(context),
                                    borderRadius: BorderRadius.circular(14),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 12,
                                        vertical: 10,
                                      ),
                                      child: Container(
                                        width: 9,
                                        height: 9,
                                        decoration: BoxDecoration(
                                          color: online
                                              ? AppColors.emerald
                                              : AppColors.rose,
                                          shape: BoxShape.circle,
                                          boxShadow: [
                                            BoxShadow(
                                              color: (online
                                                      ? AppColors.emerald
                                                      : AppColors.rose)
                                                  .withValues(alpha: 0.6),
                                              blurRadius: 6,
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                  Expanded(
                                    child: TextField(
                                      controller: _inputCtrl,
                                      onChanged: _onQueryChanged,
                                      onSubmitted: (_) => _submitSearch(),
                                      style: const TextStyle(fontSize: 13.5),
                                      decoration: const InputDecoration(
                                        hintText: '搜索角色、作品或中文标签（如 初音未来）',
                                        hintStyle: TextStyle(
                                          fontSize: 13,
                                          color: AppColors.textMuted,
                                        ),
                                        border: InputBorder.none,
                                        isDense: true,
                                        contentPadding:
                                            EdgeInsets.symmetric(vertical: 10),
                                      ),
                                    ),
                                  ),
                                  if (_inputCtrl.text.isNotEmpty)
                                    IconButton(
                                      visualDensity: VisualDensity.compact,
                                      icon: const Icon(
                                        Icons.close_rounded,
                                        size: 17,
                                        color: AppColors.textMuted,
                                      ),
                                      onPressed: () {
                                        _inputCtrl.clear();
                                        setState(() => _suggestions = []);
                                        _submitSearch();
                                      },
                                    ),
                                  IconButton(
                                    tooltip: '搜索',
                                    visualDensity: VisualDensity.compact,
                                    icon: const Icon(
                                      Icons.search_rounded,
                                      size: 20,
                                      color: AppColors.textSecondary,
                                    ),
                                    onPressed: _submitSearch,
                                  ),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          // Filter Sheet Trigger (with violet indicator dot when custom filters active)
                          InkWell(
                            borderRadius: BorderRadius.circular(14),
                            onTap: () => showAdvancedFilterSheet(
                              context,
                              onApplied: () => ref
                                  .read(searchProvider.notifier)
                                  .executeSearch(clearExisting: true),
                            ),
                            child: Container(
                              width: 44,
                              height: 44,
                              decoration: BoxDecoration(
                                color: hasExtra
                                    ? AppColors.violetSoft
                                    : AppColors.bgInput,
                                borderRadius: BorderRadius.circular(14),
                                border: Border.all(
                                  color: hasExtra
                                      ? AppColors.violet
                                      : AppColors.borderSubtle,
                                ),
                              ),
                              child: Stack(
                                alignment: Alignment.center,
                                children: [
                                  Icon(
                                    Icons.tune_rounded,
                                    size: 20,
                                    color: hasExtra
                                        ? const Color(0xFFA599FF)
                                        : AppColors.textPrimary,
                                  ),
                                  if (hasExtra)
                                    Positioned(
                                      top: 8,
                                      right: 8,
                                      child: Container(
                                        width: 7,
                                        height: 7,
                                        decoration: const BoxDecoration(
                                          color: AppColors.violet,
                                          shape: BoxShape.circle,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                          if (isDesktop) ...[
                            const SizedBox(width: 8),
                            InkWell(
                              borderRadius: BorderRadius.circular(14),
                              onTap: _triggerBossKey,
                              child: Container(
                                height: 44,
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 12),
                                decoration: BoxDecoration(
                                  color: AppColors.bgInput,
                                  borderRadius: BorderRadius.circular(14),
                                  border:
                                      Border.all(color: AppColors.borderSubtle),
                                ),
                                child: const Row(
                                  children: [
                                    Icon(Icons.shield_outlined, size: 16),
                                    SizedBox(width: 6),
                                    Text(
                                      '老板键 (B)',
                                      style: TextStyle(fontSize: 12),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),

                      const SizedBox(height: 8),

                      // Row 2: Unified [ 安全 | 全部 | 隐私 ] + Independent Blur Switch + Latency Pill
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(3),
                            decoration: BoxDecoration(
                              color: AppColors.bgInput,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: AppColors.borderSubtle),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                _ScopeButton(
                                  label: '安全',
                                  active: scope == _HomeScope.sfw,
                                  activeBg:
                                      AppColors.emerald.withValues(alpha: 0.22),
                                  activeFg: AppColors.emerald,
                                  onTap: () => _selectScope(_HomeScope.sfw),
                                ),
                                _ScopeButton(
                                  label: '全部',
                                  active: scope == _HomeScope.all,
                                  activeBg: AppColors.violet,
                                  activeFg: Colors.white,
                                  onTap: () => _selectScope(_HomeScope.all),
                                ),
                                _ScopeButton(
                                  label: '隐私',
                                  active: scope == _HomeScope.r18,
                                  activeBg: AppColors.rose,
                                  activeFg: Colors.white,
                                  onTap: () => _selectScope(_HomeScope.r18),
                                ),
                              ],
                            ),
                          ),
                          const Spacer(),
                          // Quick 1-Tap Exclude-AI Toggle Pill (synced with Filter Sheet)
                          InkWell(
                            borderRadius: BorderRadius.circular(10),
                            onTap: () {
                              final nextAi =
                                  search.aiFilter == AiFilterMode.exclude
                                      ? AiFilterMode.all
                                      : AiFilterMode.exclude;
                              ref
                                  .read(searchProvider.notifier)
                                  .updateFilters(aiFilter: nextAi);
                              ref
                                  .read(searchProvider.notifier)
                                  .executeSearch(clearExisting: true);
                            },
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 6,
                              ),
                              decoration: BoxDecoration(
                                color: search.aiFilter == AiFilterMode.exclude
                                    ? AppColors.emerald.withValues(alpha: 0.18)
                                    : (search.aiFilter == AiFilterMode.only
                                        ? AppColors.violetSoft
                                        : AppColors.bgInput),
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(
                                  color: search.aiFilter == AiFilterMode.exclude
                                      ? AppColors.emerald.withValues(alpha: 0.45)
                                      : (search.aiFilter == AiFilterMode.only
                                          ? AppColors.violet
                                          : AppColors.borderSubtle),
                                ),
                              ),
                              child: Text(
                                search.aiFilter == AiFilterMode.exclude
                                    ? '已去AI'
                                    : (search.aiFilter == AiFilterMode.only
                                        ? '仅AI'
                                        : '去AI'),
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight:
                                      search.aiFilter != AiFilterMode.all
                                          ? FontWeight.w600
                                          : FontWeight.w500,
                                  color: search.aiFilter == AiFilterMode.exclude
                                      ? AppColors.emerald
                                      : (search.aiFilter == AiFilterMode.only
                                          ? const Color(0xFFC4B5FD)
                                          : AppColors.textSecondary),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          // Independent Blur Toggle (only when not in strict Safe mode)
                          if (scope != _HomeScope.sfw) ...[
                            InkWell(
                              borderRadius: BorderRadius.circular(10),
                              onTap: () => ref
                                  .read(settingsProvider.notifier)
                                  .setBlurMaskEnabled(
                                    !settings.blurMaskEnabled,
                                  ),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 9,
                                  vertical: 6,
                                ),
                                decoration: BoxDecoration(
                                  color: settings.blurMaskEnabled
                                      ? AppColors.amber.withValues(alpha: 0.16)
                                      : AppColors.bgInput,
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(
                                    color: settings.blurMaskEnabled
                                        ? AppColors.amber.withValues(alpha: 0.45)
                                        : AppColors.borderSubtle,
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      settings.blurMaskEnabled
                                          ? Icons.visibility_off_rounded
                                          : Icons.visibility_rounded,
                                      size: 13,
                                      color: settings.blurMaskEnabled
                                          ? AppColors.amber
                                          : AppColors.textSecondary,
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      settings.blurMaskEnabled
                                          ? '遮罩开'
                                          : '遮罩关',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w600,
                                        color: settings.blurMaskEnabled
                                            ? AppColors.amber
                                            : AppColors.textSecondary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                          ],
                          // Compact Diagnostics / Latency Pill
                          InkWell(
                            borderRadius: BorderRadius.circular(10),
                            onTap: () => showNetworkDiagnosticsSheet(context),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 9,
                                vertical: 6,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.white.withValues(alpha: 0.05),
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Text(
                                online
                                    ? '⚡ ${conn.probe!.latencyMs}ms'
                                    : '诊断',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: online
                                      ? AppColors.textSecondary
                                      : AppColors.rose,
                                ),
                              ),
                            ),
                          ),
                          if (isDesktop) ...[
                            const SizedBox(width: 6),
                            IconButton(
                              tooltip: '减少列数',
                              visualDensity: VisualDensity.compact,
                              icon: const Icon(Icons.remove_rounded, size: 16),
                              onPressed: () => _adjustColumns(-1),
                            ),
                            Text(
                              '$columns列',
                              style: const TextStyle(
                                fontSize: 11,
                                color: AppColors.textSecondary,
                              ),
                            ),
                            IconButton(
                              tooltip: '增加列数',
                              visualDensity: VisualDensity.compact,
                              icon: const Icon(Icons.add_rounded, size: 16),
                              onPressed: () => _adjustColumns(1),
                            ),
                          ],
                        ],
                      ),

                      // Gentle Smart-Search Auto-Correction Hint
                      if (search.autoCorrectedNote != null)
                        Container(
                          margin: const EdgeInsets.only(top: 8),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color: AppColors.violetSoft,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: AppColors.violet.withValues(alpha: 0.3),
                            ),
                          ),
                          child: Row(
                            children: [
                              const Icon(
                                Icons.auto_awesome_rounded,
                                size: 14,
                                color: Color(0xFFC4B5FD),
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  search.autoCorrectedNote!,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 11.5,
                                    color: Color(0xFFE9D5FF),
                                  ),
                                ),
                              ),
                              Text(
                                '${search.items.length} 张',
                                style: const TextStyle(
                                  fontSize: 11,
                                  color: Color(0xFFC4B5FD),
                                ),
                              ),
                            ],
                          ),
                        ),

                      // Active Include / Exclude Tag Chips
                      if (search.includeTags.isNotEmpty ||
                          search.excludeTags.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 7),
                          child: SizedBox(
                            height: 30,
                            child: ListView(
                              scrollDirection: Axis.horizontal,
                              children: [
                                ...search.includeTags.map(
                                  (t) => Padding(
                                    padding: const EdgeInsets.only(right: 6),
                                    child: InputChip(
                                      visualDensity: VisualDensity.compact,
                                      label: Text(
                                        '+$t',
                                        style: const TextStyle(fontSize: 11),
                                      ),
                                      onDeleted: () {
                                        ref
                                            .read(searchProvider.notifier)
                                            .removeIncludeTag(t);
                                        ref
                                            .read(searchProvider.notifier)
                                            .executeSearch(clearExisting: true);
                                      },
                                    ),
                                  ),
                                ),
                                ...search.excludeTags.map(
                                  (t) => Padding(
                                    padding: const EdgeInsets.only(right: 6),
                                    child: InputChip(
                                      visualDensity: VisualDensity.compact,
                                      backgroundColor:
                                          AppColors.rose.withValues(alpha: 0.2),
                                      label: Text(
                                        '-$t',
                                        style: const TextStyle(fontSize: 11),
                                      ),
                                      onDeleted: () {
                                        ref
                                            .read(searchProvider.notifier)
                                            .removeExcludeTag(t);
                                        ref
                                            .read(searchProvider.notifier)
                                            .executeSearch(clearExisting: true);
                                      },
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

                // Autocomplete Dropdown
                if (_suggestions.isNotEmpty)
                  Container(
                    margin: const EdgeInsets.fromLTRB(12, 6, 12, 0),
                    constraints: const BoxConstraints(maxHeight: 220),
                    decoration: BoxDecoration(
                      color: AppColors.bgCard,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: AppColors.borderSubtle),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.35),
                          blurRadius: 16,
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
                          title: Text(
                            s.tag,
                            style: const TextStyle(fontSize: 13),
                          ),
                          subtitle: Text(
                            s.alias != null
                                ? '中文映射: ${s.alias}'
                                : '${s.source} · ${s.category}',
                            style: const TextStyle(
                              fontSize: 11,
                              color: AppColors.textMuted,
                            ),
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                tooltip: '+包含',
                                icon: const Icon(
                                  Icons.add_circle_outline_rounded,
                                  size: 18,
                                ),
                                onPressed: () => _applySuggestion(s),
                              ),
                              IconButton(
                                tooltip: '-排除',
                                icon: const Icon(
                                  Icons.remove_circle_outline_rounded,
                                  size: 18,
                                ),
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

                // Loading Progress Bar
                if (search.loading && search.items.isNotEmpty)
                  const LinearProgressIndicator(
                    minHeight: 2,
                    color: AppColors.violet,
                  ),

                // Offline or Error Banner (Clean & Actionable)
                if (conn.probe != null && !conn.probe!.reachable)
                  Container(
                    margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: AppColors.rose.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: AppColors.rose.withValues(alpha: 0.4),
                      ),
                    ),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.cloud_off_rounded,
                          size: 18,
                          color: AppColors.rose,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '未连接到网关 (${conn.activeEndpoint})',
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                        TextButton(
                          onPressed: () => showNetworkDiagnosticsSheet(context),
                          child: const Text('诊断'),
                        ),
                        TextButton(
                          onPressed: () =>
                              ref.read(connectionProvider.notifier).probeNow(),
                          child: const Text('重试'),
                        ),
                      ],
                    ),
                  ),

                if (search.error != null && search.items.isNotEmpty)
                  Container(
                    margin: const EdgeInsets.fromLTRB(12, 6, 12, 0),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: AppColors.rose.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            '刷新失败: ${search.error}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 11.5),
                          ),
                        ),
                        TextButton(
                          onPressed: () => showNetworkDiagnosticsSheet(context),
                          child: const Text('诊断'),
                        ),
                      ],
                    ),
                  ),

                // Main Masonry Waterfall Grid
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
                          ? const Center(
                              child: CircularProgressIndicator(
                                color: AppColors.violet,
                              ),
                            )
                          : search.error != null && search.items.isEmpty
                              ? Center(
                                  child: Padding(
                                    padding: const EdgeInsets.all(24),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        const Icon(
                                          Icons.cloud_off_rounded,
                                          size: 46,
                                          color: AppColors.textMuted,
                                        ),
                                        const SizedBox(height: 12),
                                        Text(
                                          '检索失败: ${search.error}',
                                          textAlign: TextAlign.center,
                                          style: const TextStyle(
                                            color: AppColors.textSecondary,
                                          ),
                                        ),
                                        const SizedBox(height: 14),
                                        Wrap(
                                          spacing: 10,
                                          children: [
                                            FilledButton(
                                              onPressed: _submitSearch,
                                              child: const Text('重试'),
                                            ),
                                            OutlinedButton(
                                              onPressed: () =>
                                                  showNetworkDiagnosticsSheet(
                                                context,
                                              ),
                                              child: const Text('网络诊断'),
                                            ),
                                          ],
                                        ),
                                      ],
                                    ),
                                  ),
                                )
                              : search.items.isEmpty
                                  ? Center(
                                      child: Padding(
                                        padding: const EdgeInsets.all(24),
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            const Icon(
                                              Icons.image_search_rounded,
                                              size: 48,
                                              color: AppColors.textMuted,
                                            ),
                                            const SizedBox(height: 12),
                                            const Text(
                                              '暂无匹配画作，试试换个关键词或放宽筛选',
                                              style: TextStyle(
                                                color: AppColors.textSecondary,
                                              ),
                                            ),
                                            const SizedBox(height: 14),
                                            Wrap(
                                              spacing: 8,
                                              children: [
                                                '初音未来',
                                                '原神',
                                                '星空',
                                                '白丝',
                                              ]
                                                  .map(
                                                    (kw) => ActionChip(
                                                      label: Text(kw),
                                                      onPressed: () {
                                                        _inputCtrl.text = kw;
                                                        _submitSearch();
                                                      },
                                                    ),
                                                  )
                                                  .toList(),
                                            ),
                                          ],
                                        ),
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
                                          blurMaskEnabled:
                                              settings.blurMaskEnabled,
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
                                                        .executeSearch(
                                                          clearExisting: true,
                                                        );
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
                                                .executeSearch(
                                                  clearExisting: true,
                                                );
                                            if (ctx.mounted) {
                                              messenger.showSnackBar(
                                                SnackBar(
                                                  content:
                                                      Text('已加入屏蔽词: $tag'),
                                                ),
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

class _ScopeButton extends StatelessWidget {
  final String label;
  final bool active;
  final Color activeBg;
  final Color activeFg;
  final VoidCallback onTap;

  const _ScopeButton({
    required this.label,
    required this.active,
    required this.activeBg,
    required this.activeFg,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(9),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 5),
        decoration: BoxDecoration(
          color: active ? activeBg : Colors.transparent,
          borderRadius: BorderRadius.circular(9),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: active ? FontWeight.w700 : FontWeight.w500,
            color: active ? activeFg : AppColors.textSecondary,
          ),
        ),
      ),
    );
  }
}
