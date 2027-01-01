import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models.dart';
import '../../core/providers.dart';
import '../../core/theme.dart';

Future<void> showAdvancedFilterSheet(
  BuildContext context, {
  required VoidCallback onApplied,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    useSafeArea: true,
    backgroundColor: AppColors.bgObsidian,
    builder: (_) => _AdvancedFilterSheet(onApplied: onApplied),
  );
}

class _AdvancedFilterSheet extends ConsumerStatefulWidget {
  final VoidCallback onApplied;

  const _AdvancedFilterSheet({required this.onApplied});

  @override
  ConsumerState<_AdvancedFilterSheet> createState() =>
      _AdvancedFilterSheetState();
}

class _AdvancedFilterSheetState extends ConsumerState<_AdvancedFilterSheet> {
  late Set<ContentRating> _selectedRatings;
  late bool _blurMask;
  late OrientationFilter _orientation;
  late SortOrder _sort;
  late AiFilterMode _aiFilter;
  int? _minWidth;
  int? _minHeight;
  late List<String> _selectedSources;

  @override
  void initState() {
    super.initState();
    final search = ref.read(searchProvider);
    final settings = ref.read(settingsProvider);

    if (settings.effectiveSafetyMode == SafetyMode.sfw) {
      _selectedRatings = {ContentRating.general};
    } else if (search.selectedRatings.isEmpty) {
      _selectedRatings = ContentRating.values.toSet();
    } else {
      _selectedRatings = search.selectedRatings.toSet();
    }

    _blurMask = settings.blurMaskEnabled;
    _orientation = search.orientation;
    _sort = search.sort;
    _aiFilter = search.aiFilter;
    _minWidth = search.minWidth;
    _minHeight = search.minHeight;
    _selectedSources = List<String>.from(search.selectedSources);
  }

  void _resetDefaults() {
    setState(() {
      _selectedRatings = {ContentRating.general};
      _blurMask = true;
      _orientation = OrientationFilter.any;
      _sort = SortOrder.newest;
      _aiFilter = AiFilterMode.all;
      _minWidth = null;
      _minHeight = null;
      _selectedSources = [];
    });
  }

  Future<void> _applyAndClose() async {
    final nav = Navigator.of(context);
    final wantsOnlyGeneral =
        _selectedRatings.length == 1 && _selectedRatings.contains(ContentRating.general);
    final wantsAll =
        _selectedRatings.isEmpty || _selectedRatings.length == ContentRating.values.length;

    if (wantsOnlyGeneral) {
      await ref.read(settingsProvider.notifier).setSafetyMode(SafetyMode.sfw);
      ref.read(searchProvider.notifier).updateFilters(
            selectedRatings: const [],
            orientation: _orientation,
            minWidth: _minWidth,
            minHeight: _minHeight,
            clearMinRes: _minWidth == null,
            sort: _sort,
            aiFilter: _aiFilter,
            selectedSources: _selectedSources,
          );
    } else {
      final nextMode = _blurMask ? SafetyMode.mixed : SafetyMode.nsfw;
      await ref.read(settingsProvider.notifier).setSafetyMode(nextMode);
      ref.read(searchProvider.notifier).updateFilters(
            selectedRatings: wantsAll ? const [] : _selectedRatings.toList(),
            orientation: _orientation,
            minWidth: _minWidth,
            minHeight: _minHeight,
            clearMinRes: _minWidth == null,
            sort: _sort,
            aiFilter: _aiFilter,
            selectedSources: _selectedSources,
          );
    }

    if (mounted) {
      nav.pop();
      widget.onApplied();
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    final sites = settings.data?.sites ?? [];
    final isOnlySafe =
        _selectedRatings.length == 1 && _selectedRatings.contains(ContentRating.general);

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.85,
      minChildSize: 0.55,
      maxChildSize: 0.95,
      builder: (_, scrollCtrl) => Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 12, 10),
            child: Row(
              children: [
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '高级筛选与源站',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: AppColors.textPrimary,
                        ),
                      ),
                      SizedBox(height: 2),
                      Text(
                        '与首页「安全 / 全部 / 隐私」双向同步，以最后操作为准',
                        style: TextStyle(
                          fontSize: 12,
                          color: AppColors.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close_rounded),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView(
              controller: scrollCtrl,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              children: [
                // 1. Unified Content Scope + Blur Switch Card
                _FilterCard(
                  title: '内容分级范围',
                  trailingText: '安全模式物理隔离',
                  child: Column(
                    children: [
                      Row(
                        children: ContentRating.values.map((r) {
                          final selected = _selectedRatings.contains(r);
                          final activeColor = r == ContentRating.explicit
                              ? AppColors.rose
                              : (r == ContentRating.questionable
                                  ? AppColors.amber
                                  : (r == ContentRating.general
                                      ? AppColors.emerald
                                      : AppColors.violet));
                          return Expanded(
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 3),
                              child: InkWell(
                                borderRadius: BorderRadius.circular(12),
                                onTap: () {
                                  setState(() {
                                    if (selected) {
                                      if (_selectedRatings.length > 1) {
                                        _selectedRatings.remove(r);
                                      }
                                    } else {
                                      _selectedRatings.add(r);
                                    }
                                  });
                                },
                                child: Container(
                                  padding: const EdgeInsets.symmetric(vertical: 10),
                                  decoration: BoxDecoration(
                                    color: selected
                                        ? activeColor.withValues(alpha: 0.2)
                                        : AppColors.bgObsidian,
                                    borderRadius: BorderRadius.circular(12),
                                    border: Border.all(
                                      color: selected
                                          ? activeColor.withValues(alpha: 0.7)
                                          : AppColors.borderSubtle,
                                    ),
                                  ),
                                  alignment: Alignment.center,
                                  child: Text(
                                    selected ? '${r.labelZh} ✓' : r.labelZh,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: selected
                                          ? FontWeight.w700
                                          : FontWeight.w500,
                                      color: selected
                                          ? AppColors.textPrimary
                                          : AppColors.textSecondary,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          );
                        }).toList(),
                      ),
                      if (!isOnlySafe) ...[
                        const Divider(height: 22),
                        Row(
                          children: [
                            const Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '敏感 / 隐私默认模糊遮罩',
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                      color: AppColors.textPrimary,
                                    ),
                                  ),
                                  SizedBox(height: 2),
                                  Text(
                                    '开启后可疑与隐私图默认高斯打码，轻触单张解锁',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: AppColors.textMuted,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Switch(
                              value: _blurMask,
                              onChanged: (v) => setState(() => _blurMask = v),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),

                const SizedBox(height: 12),

                // 2. AI Artwork Filter Card
                _FilterCard(
                  title: 'AI 生成作品筛选',
                  trailingText: '支持剔除 AI 绘图标注作品',
                  child: Row(
                    children: AiFilterMode.values.map((m) {
                      final active = _aiFilter == m;
                      final icon = switch (m) {
                        AiFilterMode.all => Icons.all_inclusive_rounded,
                        AiFilterMode.exclude => Icons.brush_rounded,
                        AiFilterMode.only => Icons.auto_awesome_rounded,
                      };
                      return Expanded(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 3),
                          child: _OptionPill(
                            icon: icon,
                            label: m.labelZh,
                            selected: active,
                            onTap: () => setState(() => _aiFilter = m),
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                ),

                const SizedBox(height: 12),

                // 3. Sort Order
                _FilterCard(
                  title: '排序方式',
                  child: Row(
                    children: SortOrder.values.map((s) {
                      final active = _sort == s;
                      return Expanded(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 3),
                          child: _OptionPill(
                            label: s.labelZh,
                            selected: active,
                            onTap: () => setState(() => _sort = s),
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                ),

                const SizedBox(height: 12),

                // 3. Orientation
                _FilterCard(
                  title: '画面比例',
                  child: Row(
                    children: OrientationFilter.values.map((o) {
                      final active = _orientation == o;
                      final icon = switch (o) {
                        OrientationFilter.any => Icons.grid_view_rounded,
                        OrientationFilter.portrait => Icons.crop_portrait_rounded,
                        OrientationFilter.landscape =>
                          Icons.crop_landscape_rounded,
                        OrientationFilter.square => Icons.crop_square_rounded,
                      };
                      return Expanded(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 3),
                          child: _OptionPill(
                            icon: icon,
                            label: o.labelZh,
                            selected: active,
                            onTap: () => setState(() => _orientation = o),
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                ),

                const SizedBox(height: 12),

                // 4. Minimum Resolution
                _FilterCard(
                  title: '最低画质',
                  child: Row(
                    children: [
                      ('不限', null, null),
                      ('720p+', 1280, 720),
                      ('1080p+', 1920, 1080),
                      ('2K+', 2560, 1440),
                    ].map((preset) {
                      final active = _minWidth == preset.$2;
                      return Expanded(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 3),
                          child: _OptionPill(
                            label: preset.$1,
                            selected: active,
                            onTap: () => setState(() {
                              _minWidth = preset.$2;
                              _minHeight = preset.$3;
                            }),
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                ),

                const SizedBox(height: 12),

                // 5. Source Grid with Status Dots
                _FilterCard(
                  title: '本次检索图源',
                  trailingText: '留空 = 全部已启用',
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: sites.map((site) {
                      final disabledBySafe = isOnlySafe && site.nsfwOnly;
                      final selected = _selectedSources.contains(site.siteKey);
                      final zeroKeyReady = const {
                        'safebooru',
                        'yandere',
                        'konachan',
                        'xbooru',
                        'wallhaven',
                      }.contains(site.siteKey);
                      final readyDot = zeroKeyReady || site.hasCredentials;
                      return InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: disabledBySafe
                            ? null
                            : () {
                                setState(() {
                                  if (selected) {
                                    _selectedSources.remove(site.siteKey);
                                  } else {
                                    _selectedSources.add(site.siteKey);
                                  }
                                });
                              },
                        child: Opacity(
                          opacity: disabledBySafe ? 0.35 : 1,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 11,
                              vertical: 8,
                            ),
                            decoration: BoxDecoration(
                              color: selected
                                  ? AppColors.violetSoft
                                  : AppColors.bgObsidian,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: selected
                                    ? AppColors.violet
                                    : AppColors.borderSubtle,
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Container(
                                  width: 7,
                                  height: 7,
                                  decoration: BoxDecoration(
                                    color: readyDot
                                        ? AppColors.emerald
                                        : AppColors.textMuted,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  site.displayName,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: selected
                                        ? FontWeight.w600
                                        : FontWeight.w400,
                                    color: selected
                                        ? Colors.white
                                        : AppColors.textSecondary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                ),

                const SizedBox(height: 18),
              ],
            ),
          ),

          // Sticky Bottom Action Bar
          Container(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 14),
            decoration: const BoxDecoration(
              color: AppColors.bgSurface,
              border: Border(top: BorderSide(color: AppColors.borderSubtle)),
            ),
            child: Row(
              children: [
                OutlinedButton(
                  onPressed: _resetDefaults,
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(84, 44),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  child: const Text('重置'),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton(
                    onPressed: _applyAndClose,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(44),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    child: const Text(
                      '应用筛选并刷新',
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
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

class _FilterCard extends StatelessWidget {
  final String title;
  final String? trailingText;
  final Widget child;

  const _FilterCard({
    required this.title,
    this.trailingText,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.bgCard,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: AppColors.textPrimary,
                ),
              ),
              const Spacer(),
              if (trailingText != null)
                Text(
                  trailingText!,
                  style: const TextStyle(
                    fontSize: 11,
                    color: AppColors.textMuted,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 10),
          child,
        ],
      ),
    );
  }
}

class _OptionPill extends StatelessWidget {
  final IconData? icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _OptionPill({
    this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 6),
        decoration: BoxDecoration(
          color: selected ? AppColors.violet : AppColors.bgObsidian,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected ? AppColors.violet : AppColors.borderSubtle,
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(
                icon,
                size: 13,
                color: selected ? Colors.white : AppColors.textSecondary,
              ),
              const SizedBox(width: 4),
            ],
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  color: selected ? Colors.white : AppColors.textSecondary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
