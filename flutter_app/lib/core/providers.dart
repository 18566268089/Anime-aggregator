import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'gateway_client.dart';
import 'local_prefs.dart';
import 'models.dart';

const _privacyChannel = MethodChannel('anime_aggregator/privacy');

Future<void> applyAndroidFlagSecure(bool enabled) async {
  if (kIsWeb || !Platform.isAndroid) return;
  try {
    await _privacyChannel.invokeMethod('setSecureFlag', {'enabled': enabled});
  } catch (_) {}
}

class ConnectionStateModel {
  final ClientConfig config;
  final String activeEndpoint;
  final HealthProbeResult? probe;
  final bool probing;

  const ConnectionStateModel({
    required this.config,
    required this.activeEndpoint,
    this.probe,
    this.probing = false,
  });

  ConnectionStateModel copyWith({
    ClientConfig? config,
    String? activeEndpoint,
    HealthProbeResult? probe,
    bool? probing,
  }) =>
      ConnectionStateModel(
        config: config ?? this.config,
        activeEndpoint: activeEndpoint ?? this.activeEndpoint,
        probe: probe ?? this.probe,
        probing: probing ?? this.probing,
      );
}

class ConnectionNotifier extends StateNotifier<ConnectionStateModel> {
  final LocalPrefsStore _store = LocalPrefsStore();

  ConnectionNotifier({bool autoInit = true})
      : super(
          ConnectionStateModel(
            config: ClientConfig.defaults(),
            activeEndpoint: ClientConfig.defaults().endpoints.first,
            probing: autoInit,
          ),
        ) {
    if (autoInit) {
      init();
    }
  }

  Future<void> init() async {
    final loaded = await _store.load();
    await applyAndroidFlagSecure(loaded.androidFlagSecure);
    state = state.copyWith(
      config: loaded,
      activeEndpoint: loaded.endpoints.first,
      probing: true,
    );
    await probeNow();
  }

  Future<void> probeNow() async {
    state = state.copyWith(probing: true);
    final res = await GatewayClient.probeFastestEndpoint(state.config.endpoints);
    state = state.copyWith(
      activeEndpoint: res?.endpoint ?? state.config.endpoints.first,
      probe: res,
      probing: false,
    );
  }

  Future<void> updateConfig(ClientConfig next, {bool reprobe = true}) async {
    await _store.save(next);
    await applyAndroidFlagSecure(next.androidFlagSecure);
    state = state.copyWith(
      config: next,
      activeEndpoint: next.endpoints.isNotEmpty
          ? next.endpoints.first
          : state.activeEndpoint,
    );
    if (reprobe) {
      await probeNow();
    }
  }
}

final connectionProvider =
    StateNotifierProvider<ConnectionNotifier, ConnectionStateModel>(
  (ref) => ConnectionNotifier(),
);

final gatewayClientProvider = Provider<GatewayClient>((ref) {
  final conn = ref.watch(connectionProvider);
  return GatewayClient(
    baseUrl: conn.activeEndpoint,
    apiToken: conn.config.apiToken,
  );
});

class SettingsState {
  final AppSettingsModel? data;
  final bool loading;
  final String? error;
  final SafetyMode effectiveSafetyMode;
  final bool blurMaskEnabled;

  const SettingsState({
    this.data,
    this.loading = false,
    this.error,
    this.effectiveSafetyMode = SafetyMode.sfw,
    this.blurMaskEnabled = true,
  });

  SettingsState copyWith({
    AppSettingsModel? data,
    bool? loading,
    String? error,
    SafetyMode? effectiveSafetyMode,
    bool? blurMaskEnabled,
  }) =>
      SettingsState(
        data: data ?? this.data,
        loading: loading ?? this.loading,
        error: error,
        effectiveSafetyMode: effectiveSafetyMode ?? this.effectiveSafetyMode,
        blurMaskEnabled: blurMaskEnabled ?? this.blurMaskEnabled,
      );
}

class SettingsNotifier extends StateNotifier<SettingsState> {
  final Ref _ref;

  SettingsNotifier(this._ref) : super(const SettingsState());

  Future<void> load() async {
    state = state.copyWith(loading: true, error: null);
    try {
      final client = _ref.read(gatewayClientProvider);
      final data = await client.getSettings();
      state = SettingsState(
        data: data,
        loading: false,
        effectiveSafetyMode: data.safetyMode,
        blurMaskEnabled: data.safetyMode != SafetyMode.nsfw,
      );
    } catch (e) {
      state = state.copyWith(loading: false, error: e.toString());
    }
  }

  Future<void> setSafetyMode(SafetyMode mode) async {
    final nextBlur = mode == SafetyMode.mixed
        ? true
        : (mode == SafetyMode.nsfw ? false : state.blurMaskEnabled);
    state = state.copyWith(
      effectiveSafetyMode: mode,
      blurMaskEnabled: nextBlur,
    );
    try {
      final client = _ref.read(gatewayClientProvider);
      final updated = await client.updateSettings(safetyMode: mode);
      state = SettingsState(
        data: updated,
        loading: false,
        effectiveSafetyMode: updated.safetyMode,
        blurMaskEnabled: nextBlur,
      );
    } catch (e) {
      state = state.copyWith(error: e.toString());
    }
  }

  Future<void> setBlurMaskEnabled(bool enabled) async {
    state = state.copyWith(blurMaskEnabled: enabled);
    if (state.effectiveSafetyMode != SafetyMode.sfw) {
      await setSafetyMode(enabled ? SafetyMode.mixed : SafetyMode.nsfw);
    }
  }

  Future<void> addSoftBlockedTag(String tag) async {
    final norm = tag.trim().toLowerCase().replaceAll(' ', '_');
    if (norm.isEmpty) return;
    final current = List<String>.from(state.data?.softBlockedTags ?? []);
    if (!current.contains(norm)) {
      current.add(norm);
      await replaceSoftBlockedTags(current);
    }
  }

  Future<void> replaceSoftBlockedTags(List<String> tags) async {
    try {
      final client = _ref.read(gatewayClientProvider);
      final updated = await client.updateSettings(softBlockedTags: tags);
      state = state.copyWith(data: updated, error: null);
    } catch (e) {
      state = state.copyWith(error: e.toString());
    }
  }

  Future<void> setHardBlacklistEnabled(bool enabled) async {
    try {
      final client = _ref.read(gatewayClientProvider);
      final updated = await client.updateSettings(
        hardBlacklistEnabled: enabled,
      );
      state = state.copyWith(data: updated, error: null);
    } catch (e) {
      state = state.copyWith(error: e.toString());
    }
  }

  Future<void> updateSite({
    required String siteKey,
    bool? enabled,
    bool? nsfwEnabled,
    Map<String, String>? credentials,
  }) async {
    try {
      final client = _ref.read(gatewayClientProvider);
      final updated = await client.updateSettings(
        sites: [
          {
            'siteKey': siteKey,
            'enabled': ?enabled,
            'nsfwEnabled': ?nsfwEnabled,
            'credentials': ?credentials,
          },
        ],
      );
      state = state.copyWith(data: updated, error: null);
    } catch (e) {
      state = state.copyWith(error: e.toString());
    }
  }

  Future<void> clearCache() async {
    try {
      final client = _ref.read(gatewayClientProvider);
      await client.clearCache();
      await load();
    } catch (e) {
      state = state.copyWith(error: e.toString());
    }
  }
}

final settingsProvider =
    StateNotifierProvider<SettingsNotifier, SettingsState>(
  (ref) => SettingsNotifier(ref),
);

class SearchState {
  final String rawQuery;
  final List<String> includeTags;
  final List<String> excludeTags;
  final List<String> selectedSources;
  final List<ContentRating> selectedRatings;
  final OrientationFilter orientation;
  final int? minWidth;
  final int? minHeight;
  final SortOrder sort;
  final AiFilterMode aiFilter;
  final List<UnifiedPost> items;
  final Map<String, String> nextCursors;
  final List<SearchWarning> warnings;
  final bool loading;
  final bool loadingMore;
  final String? error;
  final int dedupedCount;
  final int filteredOutCount;
  final List<String> resolvedTags;
  final String? autoCorrectedNote;

  const SearchState({
    this.rawQuery = '',
    this.includeTags = const [],
    this.excludeTags = const [],
    this.selectedSources = const [],
    this.selectedRatings = const [],
    this.orientation = OrientationFilter.any,
    this.minWidth,
    this.minHeight,
    this.sort = SortOrder.newest,
    this.aiFilter = AiFilterMode.all,
    this.items = const [],
    this.nextCursors = const {},
    this.warnings = const [],
    this.loading = false,
    this.loadingMore = false,
    this.error,
    this.dedupedCount = 0,
    this.filteredOutCount = 0,
    this.resolvedTags = const [],
    this.autoCorrectedNote,
  });

  SearchState copyWith({
    String? rawQuery,
    List<String>? includeTags,
    List<String>? excludeTags,
    List<String>? selectedSources,
    List<ContentRating>? selectedRatings,
    OrientationFilter? orientation,
    int? minWidth,
    bool clearMinRes = false,
    int? minHeight,
    SortOrder? sort,
    AiFilterMode? aiFilter,
    List<UnifiedPost>? items,
    Map<String, String>? nextCursors,
    List<SearchWarning>? warnings,
    bool? loading,
    bool? loadingMore,
    String? error,
    bool clearError = false,
    int? dedupedCount,
    int? filteredOutCount,
    List<String>? resolvedTags,
    String? autoCorrectedNote,
    bool clearAutoNote = false,
  }) {
    return SearchState(
      rawQuery: rawQuery ?? this.rawQuery,
      includeTags: includeTags ?? this.includeTags,
      excludeTags: excludeTags ?? this.excludeTags,
      selectedSources: selectedSources ?? this.selectedSources,
      selectedRatings: selectedRatings ?? this.selectedRatings,
      orientation: orientation ?? this.orientation,
      minWidth: clearMinRes ? null : (minWidth ?? this.minWidth),
      minHeight: clearMinRes ? null : (minHeight ?? this.minHeight),
      sort: sort ?? this.sort,
      aiFilter: aiFilter ?? this.aiFilter,
      items: items ?? this.items,
      nextCursors: nextCursors ?? this.nextCursors,
      warnings: warnings ?? this.warnings,
      loading: loading ?? this.loading,
      loadingMore: loadingMore ?? this.loadingMore,
      error: clearError ? null : (error ?? this.error),
      dedupedCount: dedupedCount ?? this.dedupedCount,
      filteredOutCount: filteredOutCount ?? this.filteredOutCount,
      resolvedTags: resolvedTags ?? this.resolvedTags,
      autoCorrectedNote: clearAutoNote
          ? null
          : (autoCorrectedNote ?? this.autoCorrectedNote),
    );
  }
}

class SearchNotifier extends StateNotifier<SearchState> {
  final Ref _ref;

  SearchNotifier(this._ref) : super(const SearchState());

  void addIncludeTag(String tag) {
    final t = tag.trim();
    if (t.isEmpty || state.includeTags.contains(t)) return;
    state = state.copyWith(includeTags: [...state.includeTags, t]);
  }

  void removeIncludeTag(String tag) {
    state = state.copyWith(
      includeTags: state.includeTags.where((e) => e != tag).toList(),
    );
  }

  void addExcludeTag(String tag) {
    final t = tag.trim();
    if (t.isEmpty || state.excludeTags.contains(t)) return;
    state = state.copyWith(excludeTags: [...state.excludeTags, t]);
  }

  void removeExcludeTag(String tag) {
    state = state.copyWith(
      excludeTags: state.excludeTags.where((e) => e != tag).toList(),
    );
  }

  void updateFilters({
    List<String>? selectedSources,
    List<ContentRating>? selectedRatings,
    OrientationFilter? orientation,
    int? minWidth,
    int? minHeight,
    bool clearMinRes = false,
    SortOrder? sort,
    AiFilterMode? aiFilter,
  }) {
    state = state.copyWith(
      selectedSources: selectedSources,
      selectedRatings: selectedRatings,
      orientation: orientation,
      minWidth: minWidth,
      minHeight: minHeight,
      clearMinRes: clearMinRes,
      sort: sort,
      aiFilter: aiFilter,
    );
  }

  Future<void> executeSearch({
    String? queryOverride,
    bool clearExisting = false,
  }) async {
    final q = queryOverride ?? state.rawQuery;
    state = state.copyWith(
      rawQuery: q,
      items: clearExisting ? const [] : state.items,
      loading: true,
      clearError: true,
      nextCursors: {},
    );
    try {
      final client = _ref.read(gatewayClientProvider);
      final safetyMode = _ref.read(settingsProvider).effectiveSafetyMode;
      final resp = await client.search(
        query: q,
        includeTags: state.includeTags,
        excludeTags: state.excludeTags,
        sources: state.selectedSources,
        safetyMode: safetyMode,
        ratings: state.selectedRatings,
        orientation: state.orientation,
        minWidth: state.minWidth,
        minHeight: state.minHeight,
        sort: state.sort,
        aiFilter: state.aiFilter,
        limit: 40,
      );
      state = state.copyWith(
        items: resp.items,
        nextCursors: resp.nextCursors,
        warnings: resp.warnings,
        loading: false,
        dedupedCount: resp.dedupedCount,
        filteredOutCount: resp.filteredOutCount,
        resolvedTags: resp.resolvedTags,
        autoCorrectedNote: resp.autoCorrectedNote,
        clearAutoNote: resp.autoCorrectedNote == null,
      );
    } catch (e) {
      state = state.copyWith(loading: false, error: e.toString());
    }
  }

  Future<void> loadMore() async {
    if (state.loading || state.loadingMore || state.nextCursors.isEmpty) return;
    state = state.copyWith(loadingMore: true, clearError: true);
    try {
      final client = _ref.read(gatewayClientProvider);
      final safetyMode = _ref.read(settingsProvider).effectiveSafetyMode;
      final resp = await client.search(
        query: state.rawQuery,
        includeTags: state.includeTags,
        excludeTags: state.excludeTags,
        sources: state.selectedSources,
        safetyMode: safetyMode,
        ratings: state.selectedRatings,
        orientation: state.orientation,
        minWidth: state.minWidth,
        minHeight: state.minHeight,
        sort: state.sort,
        aiFilter: state.aiFilter,
        limit: 40,
        cursors: state.nextCursors,
      );
      final existingUids = state.items.map((e) => e.uid).toSet();
      final merged = [
        ...state.items,
        ...resp.items.where((e) => !existingUids.contains(e.uid)),
      ];
      state = state.copyWith(
        items: merged,
        nextCursors: resp.nextCursors,
        warnings: resp.warnings,
        loadingMore: false,
      );
    } catch (e) {
      state = state.copyWith(loadingMore: false, error: e.toString());
    }
  }
}

final searchProvider = StateNotifierProvider<SearchNotifier, SearchState>(
  (ref) => SearchNotifier(ref),
);

class FavoritesState {
  final List<FavoriteItem> items;
  final List<String> collections;
  final String selectedCollection;
  final String query;
  final bool loading;
  final String? error;

  const FavoritesState({
    this.items = const [],
    this.collections = const ['default'],
    this.selectedCollection = 'all',
    this.query = '',
    this.loading = false,
    this.error,
  });

  Set<String> get uidSet => items.map((e) => e.uid).toSet();

  FavoritesState copyWith({
    List<FavoriteItem>? items,
    List<String>? collections,
    String? selectedCollection,
    String? query,
    bool? loading,
    String? error,
  }) =>
      FavoritesState(
        items: items ?? this.items,
        collections: collections ?? this.collections,
        selectedCollection: selectedCollection ?? this.selectedCollection,
        query: query ?? this.query,
        loading: loading ?? this.loading,
        error: error,
      );
}

class FavoritesNotifier extends StateNotifier<FavoritesState> {
  final Ref _ref;

  FavoritesNotifier(this._ref) : super(const FavoritesState());

  Future<void> load({String? collection, String? query}) async {
    final targetCollection = collection ?? state.selectedCollection;
    final targetQuery = query ?? state.query;
    state = state.copyWith(
      loading: true,
      selectedCollection: targetCollection,
      query: targetQuery,
      error: null,
    );
    try {
      final client = _ref.read(gatewayClientProvider);
      final safety = _ref.read(settingsProvider).effectiveSafetyMode;
      final resp = await client.listFavorites(
        collection: targetCollection == 'all' ? null : targetCollection,
        query: targetQuery,
        safetyMode: safety,
      );
      state = state.copyWith(
        items: resp.items,
        collections: resp.collections,
        loading: false,
      );
    } catch (e) {
      state = state.copyWith(loading: false, error: e.toString());
    }
  }

  Future<bool> toggleFavorite(
    UnifiedPost post, {
    String collectionName = 'default',
  }) async {
    final client = _ref.read(gatewayClientProvider);
    final isFav = state.uidSet.contains(post.uid);
    if (isFav) {
      await client.deleteFavorite(post.uid);
      state = state.copyWith(
        items: state.items.where((e) => e.uid != post.uid).toList(),
      );
      return false;
    } else {
      final item =
          await client.addFavorite(post, collectionName: collectionName);
      final cols = List<String>.from(state.collections);
      if (!cols.contains(collectionName)) cols.add(collectionName);
      state = state.copyWith(
        items: [item, ...state.items.where((e) => e.uid != post.uid)],
        collections: cols,
      );
      return true;
    }
  }
}

final favoritesProvider =
    StateNotifierProvider<FavoritesNotifier, FavoritesState>(
  (ref) => FavoritesNotifier(ref),
);
