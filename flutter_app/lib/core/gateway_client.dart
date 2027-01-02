import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import 'models.dart';

class GatewayClient {
  final String baseUrl;
  final String apiToken;
  late final Dio _dio;

  GatewayClient({
    required this.baseUrl,
    required this.apiToken,
  }) {
    _dio = Dio(
      BaseOptions(
        baseUrl: _normalizeBase(baseUrl),
        connectTimeout: const Duration(seconds: 10),
        receiveTimeout: const Duration(seconds: 22),
        headers: {
          'X-API-Token': apiToken,
          'Accept': 'application/json',
        },
      ),
    );
  }

  static String _normalizeBase(String url) {
    final trimmed = url.trim();
    if (trimmed.endsWith('/')) {
      return trimmed.substring(0, trimmed.length - 1);
    }
    return trimmed;
  }

  static Future<List<HealthProbeResult>> probeAllEndpoints(
    List<String> candidates,
  ) async {
    final clean = candidates
        .map((e) => _normalizeBase(e))
        .where((e) => e.startsWith('http://') || e.startsWith('https://'))
        .toList();
    if (clean.isEmpty) return const [];
    return Future.wait(clean.map(_probeSingle));
  }

  /// Concurrently probes candidate LAN / Tailscale endpoints and returns the fastest healthy one.
  static Future<HealthProbeResult?> probeFastestEndpoint(
    List<String> candidates,
  ) async {
    final results = await probeAllEndpoints(candidates);
    if (results.isEmpty) return null;
    final reachable = results.where((r) => r.reachable).toList()
      ..sort((a, b) => a.latencyMs.compareTo(b.latencyMs));
    return reachable.isNotEmpty ? reachable.first : results.first;
  }

  static String _friendlyDioError(Object e) {
    if (e is DioException) {
      switch (e.type) {
        case DioExceptionType.connectionTimeout:
          return '连接超时（检查 Wi-Fi 网段或 Tailscale 是否开启）';
        case DioExceptionType.receiveTimeout:
          return '响应超时（网关处理过慢或链路丢包）';
        case DioExceptionType.connectionError:
          return '无法连接（网关未启动、防火墙拦截或网络不通）';
        case DioExceptionType.badResponse:
          return 'HTTP ${e.response?.statusCode ?? 'error'}';
        default:
          return e.message ?? e.type.name;
      }
    }
    return e.toString();
  }

  static Future<HealthProbeResult> _probeSingle(String endpoint) async {
    final sw = Stopwatch()..start();
    final dio = Dio(
      BaseOptions(
        baseUrl: endpoint,
        connectTimeout: const Duration(milliseconds: 2500),
        receiveTimeout: const Duration(milliseconds: 3000),
      ),
    );
    try {
      final resp = await dio.get<Map<String, dynamic>>('/api/v1/health');
      sw.stop();
      final data = resp.data ?? {};
      final ok = resp.statusCode == 200 && data['status'] == 'ok';
      return HealthProbeResult(
        endpoint: endpoint,
        reachable: ok,
        booruBridgeOk: data['booruBridgeOk'] == true,
        latencyMs: sw.elapsedMilliseconds,
        hardBlacklistCount: (data['hardBlacklistCount'] as num?)?.toInt() ?? 0,
        errorMessage: ok ? null : 'HTTP ${resp.statusCode}',
      );
    } catch (e) {
      sw.stop();
      return HealthProbeResult(
        endpoint: endpoint,
        reachable: false,
        booruBridgeOk: false,
        latencyMs: sw.elapsedMilliseconds,
        hardBlacklistCount: 0,
        errorMessage: _friendlyDioError(e),
      );
    } finally {
      dio.close();
    }
  }

  Future<SearchResponseModel> search({
    String query = '',
    List<String> includeTags = const [],
    List<String> excludeTags = const [],
    List<String> sources = const [],
    SafetyMode? safetyMode,
    List<ContentRating> ratings = const [],
    OrientationFilter orientation = OrientationFilter.any,
    int? minWidth,
    int? minHeight,
    SortOrder sort = SortOrder.newest,
    AiFilterMode aiFilter = AiFilterMode.all,
    int limit = 40,
    Map<String, String> cursors = const {},
  }) async {
    final payload = <String, dynamic>{
      'query': query,
      'includeTags': includeTags,
      'excludeTags': excludeTags,
      'sources': sources,
      if (safetyMode != null) 'safetyMode': safetyMode.name,
      'ratings': ratings.map((e) => e.name).toList(),
      'orientation': orientation.name,
      if (minWidth != null && minWidth > 0) 'minWidth': minWidth,
      if (minHeight != null && minHeight > 0) 'minHeight': minHeight,
      'sort': sort.name,
      'aiFilter': aiFilter.name,
      'limit': limit,
      'cursors': cursors,
    };
    final resp = await _dio.post<Map<String, dynamic>>(
      '/api/v1/search',
      data: payload,
    );
    return SearchResponseModel.fromJson(resp.data ?? {});
  }

  Future<List<TagSuggestion>> autocomplete(String query, {int limit = 12}) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return [];
    final resp = await _dio.get<List<dynamic>>(
      '/api/v1/tags/autocomplete',
      queryParameters: {'q': trimmed, 'limit': limit},
    );
    return (resp.data ?? [])
        .map((e) => TagSuggestion.fromJson(Map<String, dynamic>.from(e as Map)))
        .toList();
  }

  Future<FavoritesResponseModel> listFavorites({
    String? collection,
    String? query,
    SafetyMode? safetyMode,
  }) async {
    final resp = await _dio.get<Map<String, dynamic>>(
      '/api/v1/favorites',
      queryParameters: {
        if (collection != null && collection.isNotEmpty) 'collection': collection,
        if (query != null && query.isNotEmpty) 'q': query,
        if (safetyMode != null) 'safetyMode': safetyMode.name,
      },
    );
    return FavoritesResponseModel.fromJson(resp.data ?? {});
  }

  Future<FavoriteItem> addFavorite(
    UnifiedPost post, {
    String collectionName = 'default',
  }) async {
    final resp = await _dio.post<Map<String, dynamic>>(
      '/api/v1/favorites',
      data: {
        'post': post.toJson(),
        'collectionName': collectionName,
      },
    );
    return FavoriteItem.fromJson(resp.data ?? {});
  }

  Future<void> deleteFavorite(String uid) async {
    await _dio.delete('/api/v1/favorites/$uid');
  }

  Future<AppSettingsModel> getSettings() async {
    final resp = await _dio.get<Map<String, dynamic>>('/api/v1/settings');
    return AppSettingsModel.fromJson(resp.data ?? {});
  }

  Future<AppSettingsModel> updateSettings({
    SafetyMode? safetyMode,
    List<String>? softBlockedTags,
    bool? hardBlacklistEnabled,
    List<Map<String, dynamic>>? sites,
  }) async {
    final resp = await _dio.put<Map<String, dynamic>>(
      '/api/v1/settings',
      data: {
        if (safetyMode != null) 'safetyMode': safetyMode.name,
        'softBlockedTags': ?softBlockedTags,
        'hardBlacklistEnabled': ?hardBlacklistEnabled,
        'sites': ?sites,
      },
    );
    return AppSettingsModel.fromJson(resp.data ?? {});
  }

  Future<Map<String, dynamic>> clearCache() async {
    final resp = await _dio.delete<Map<String, dynamic>>('/api/v1/cache');
    return resp.data ?? {};
  }

  Future<DiagnosticsModel> runDiagnostics() async {
    final resp = await _dio.get<Map<String, dynamic>>(
      '/api/v1/diagnostics',
      options: Options(receiveTimeout: const Duration(seconds: 15)),
    );
    return DiagnosticsModel.fromJson(resp.data ?? {});
  }

  Future<ImageProxyCheckResult> testImageProxy(String relativeOrAbsUrl) async {
    final sw = Stopwatch()..start();
    final target = relativeOrAbsUrl.startsWith('http')
        ? relativeOrAbsUrl
        : '${_normalizeBase(baseUrl)}$relativeOrAbsUrl';
    try {
      final resp = await _dio.get<List<int>>(
        target,
        options: Options(
          responseType: ResponseType.bytes,
          receiveTimeout: const Duration(seconds: 12),
        ),
      );
      sw.stop();
      final bytes = resp.data?.length ?? 0;
      return ImageProxyCheckResult(
        ok: resp.statusCode == 200 && bytes > 0,
        latencyMs: sw.elapsedMilliseconds,
        statusCode: resp.statusCode ?? 0,
        bytes: bytes,
        cacheStatus: resp.headers.value('x-image-cache'),
      );
    } catch (e) {
      sw.stop();
      return ImageProxyCheckResult(
        ok: false,
        latencyMs: sw.elapsedMilliseconds,
        statusCode: 0,
        bytes: 0,
        errorMessage: _friendlyDioError(e),
      );
    }
  }

  Future<UpdateCheckModel> checkUpdates({required String clientVersion}) async {
    final resp = await _dio.get<Map<String, dynamic>>(
      '/api/v1/updates/check',
      queryParameters: {'clientVersion': clientVersion},
      options: Options(receiveTimeout: const Duration(seconds: 25)),
    );
    return UpdateCheckModel.fromJson(resp.data ?? {});
  }

  Future<UpdatePullModel> pullBackendUpdates() async {
    final resp = await _dio.post<Map<String, dynamic>>(
      '/api/v1/updates/pull',
      options: Options(receiveTimeout: const Duration(seconds: 40)),
    );
    return UpdatePullModel.fromJson(resp.data ?? {});
  }

  /// Direct fallback to public GitHub Releases API when gateway is offline.
  static Future<UpdateCheckModel> checkGithubDirectly({
    required String repo,
    required String clientVersion,
  }) async {
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 6),
        receiveTimeout: const Duration(seconds: 10),
        headers: {'Accept': 'application/vnd.github+json'},
      ),
    );
    try {
      final resp = await dio.get<Map<String, dynamic>>(
        'https://api.github.com/repos/$repo/releases/latest',
      );
      final data = resp.data ?? {};
      final tag = data['tag_name']?.toString();
      final assets = (data['assets'] as List<dynamic>? ?? [])
          .map((e) {
            final m = Map<String, dynamic>.from(e as Map);
            final name = (m['name'] ?? '').toString();
            final lower = name.toLowerCase();
            final plat = lower.endsWith('.apk')
                ? 'android'
                : (lower.contains('windows') || lower.endsWith('.exe'))
                    ? 'windows'
                    : 'other';
            return ReleaseAssetInfo(
              name: name,
              downloadUrl: (m['browser_download_url'] ?? '').toString(),
              sizeBytes: (m['size'] as num?)?.toInt() ?? 0,
              platform: plat,
            );
          })
          .where((a) => a.downloadUrl.isNotEmpty)
          .toList();

      return UpdateCheckModel(
        repo: repo,
        repoUrl: 'https://github.com/$repo',
        releasesUrl: 'https://github.com/$repo/releases',
        branch: 'main',
        gitAvailable: false,
        behindCommits: 0,
        hasBackendUpdate: false,
        currentClientVersion: clientVersion,
        latestReleaseTag: tag,
        latestReleaseName: data['name']?.toString() ?? tag,
        latestReleaseNotes: data['body']?.toString(),
        latestReleaseUrl:
            data['html_url']?.toString() ?? 'https://github.com/$repo/releases',
        latestReleasePublishedAt: data['published_at']?.toString(),
        hasClientUpdate:
            tag != null && tag.replaceFirst(RegExp(r'^[vV]'), '') != clientVersion,
        assets: assets,
      );
    } catch (e) {
      return UpdateCheckModel(
        repo: repo,
        repoUrl: 'https://github.com/$repo',
        releasesUrl: 'https://github.com/$repo/releases',
        branch: 'main',
        gitAvailable: false,
        behindCommits: 0,
        hasBackendUpdate: false,
        currentClientVersion: clientVersion,
        hasClientUpdate: false,
        assets: const [],
        warning: '直连 GitHub 查询失败: $e',
      );
    } finally {
      dio.close();
    }
  }

  Future<Uint8List> downloadProxyBytes(String relativeOrAbsUrl) async {
    final target = relativeOrAbsUrl.startsWith('http')
        ? relativeOrAbsUrl
        : '${_normalizeBase(baseUrl)}$relativeOrAbsUrl';
    final resp = await _dio.get<List<int>>(
      target,
      options: Options(
        responseType: ResponseType.bytes,
        receiveTimeout: const Duration(seconds: 60),
      ),
    );
    return Uint8List.fromList(resp.data ?? []);
  }

  Future<void> downloadUpdateAsset({
    required String relativeOrAbsUrl,
    required String savePath,
    required void Function(int received, int total) onProgress,
    CancelToken? cancelToken,
  }) async {
    final target = relativeOrAbsUrl.startsWith('http')
        ? relativeOrAbsUrl
        : '${_normalizeBase(baseUrl)}$relativeOrAbsUrl';
    await _dio.download(
      target,
      savePath,
      cancelToken: cancelToken,
      onReceiveProgress: onProgress,
      options: Options(
        receiveTimeout: const Duration(minutes: 5),
      ),
    );
  }

  // ---- Phase 3 APIs: Artists, Galleries, WD14 ----

  Future<ArtistFeedResponseModel> getArtistFeed({
    int? artistId,
    SafetyMode? safetyMode,
    int limit = 40,
  }) async {
    final resp = await _dio.get<Map<String, dynamic>>(
      '/api/v1/artists/feed',
      queryParameters: {
        'artistId': ?artistId,
        if (safetyMode != null) 'safetyMode': safetyMode.name,
        'limit': limit,
      },
    );
    return ArtistFeedResponseModel.fromJson(resp.data ?? {});
  }

  Future<FollowedArtistItem> followArtist({
    required String source,
    required String artistHandle,
    String? displayName,
  }) async {
    final resp = await _dio.post<Map<String, dynamic>>(
      '/api/v1/artists',
      data: {
        'source': source,
        'artistHandle': artistHandle,
        'displayName': ?displayName,
      },
      options: Options(receiveTimeout: const Duration(seconds: 25)),
    );
    return FollowedArtistItem.fromJson(resp.data ?? {});
  }

  Future<void> unfollowArtist(int artistId) async {
    await _dio.delete('/api/v1/artists/$artistId');
  }

  Future<int> syncArtists({int? artistId}) async {
    final resp = await _dio.post<Map<String, dynamic>>(
      '/api/v1/artists/sync',
      queryParameters: {'artistId': ?artistId},
      options: Options(receiveTimeout: const Duration(seconds: 45)),
    );
    return (resp.data?['totalSynced'] as num?)?.toInt() ?? 0;
  }

  Future<GallerySearchResponseModel> searchGalleries({
    String query = '',
    int page = 1,
    String source = 'yandere_pool',
    SafetyMode? safetyMode,
  }) async {
    final resp = await _dio.get<Map<String, dynamic>>(
      '/api/v1/galleries/search',
      queryParameters: {
        'q': query,
        'page': page,
        'source': source,
        if (safetyMode != null) 'safetyMode': safetyMode.name,
      },
      options: Options(receiveTimeout: const Duration(seconds: 25)),
    );
    return GallerySearchResponseModel.fromJson(resp.data ?? {});
  }

  Future<GalleryDetailModel> getGalleryDetail({
    required int gid,
    required String token,
    String source = 'ehentai',
    int page = 1,
    SafetyMode? safetyMode,
  }) async {
    final resp = await _dio.get<Map<String, dynamic>>(
      '/api/v1/galleries/$gid/$token',
      queryParameters: {
        'source': source,
        'page': page,
        if (safetyMode != null) 'safetyMode': safetyMode.name,
      },
      options: Options(receiveTimeout: const Duration(seconds: 25)),
    );
    return GalleryDetailModel.fromJson(resp.data ?? {});
  }

  Future<String> resolveGalleryPageImage({
    required int gid,
    required String pageToken,
    required int pageNum,
  }) async {
    final resp = await _dio.get<Map<String, dynamic>>(
      '/api/v1/galleries/$gid/$pageToken/page/$pageNum',
      options: Options(receiveTimeout: const Duration(seconds: 20)),
    );
    final rel = (resp.data?['imageUrl'] ?? '').toString();
    if (rel.startsWith('http://') || rel.startsWith('https://')) {
      return rel;
    }
    return '${_normalizeBase(baseUrl)}$rel';
  }

  Future<WD14StatusModel> getWd14Status() async {
    final resp = await _dio.get<Map<String, dynamic>>('/api/v1/ai/wd14/status');
    return WD14StatusModel.fromJson(resp.data ?? {});
  }

  Future<WD14StatusModel> startWd14Download() async {
    final resp = await _dio.post<Map<String, dynamic>>('/api/v1/ai/wd14/download');
    return WD14StatusModel.fromJson(resp.data ?? {});
  }

  Future<WD14TagResultModel> tagPostWithWd14(UnifiedPost post) async {
    final resp = await _dio.post<Map<String, dynamic>>(
      '/api/v1/ai/wd14/tag',
      data: {'post': post.toJson()},
      options: Options(receiveTimeout: const Duration(seconds: 45)),
    );
    return WD14TagResultModel.fromJson(resp.data ?? {});
  }

  Future<Map<String, String>> startPixivOAuth() async {
    final resp = await _dio.post<Map<String, dynamic>>('/api/v1/auth/pixiv/start');
    final data = resp.data ?? {};
    return {
      'stateId': (data['stateId'] ?? '').toString(),
      'loginUrl': (data['loginUrl'] ?? '').toString(),
    };
  }

  Future<String> exchangePixivOAuth({
    required String stateId,
    required String code,
  }) async {
    final resp = await _dio.post<Map<String, dynamic>>(
      '/api/v1/auth/pixiv/exchange',
      data: {'stateId': stateId, 'code': code},
      options: Options(receiveTimeout: const Duration(seconds: 25)),
    );
    return (resp.data?['message'] ?? 'Pixiv 登录成功，refresh_token 已自动保存').toString();
  }
}
