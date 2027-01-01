enum ContentRating {
  general,
  sensitive,
  questionable,
  explicit;

  static ContentRating fromString(String? raw) {
    switch ((raw ?? '').toLowerCase()) {
      case 'general':
      case 'safe':
      case 'g':
      case 's':
        return ContentRating.general;
      case 'sensitive':
      case 'sketchy':
        return ContentRating.sensitive;
      case 'questionable':
      case 'q':
        return ContentRating.questionable;
      case 'explicit':
      case 'e':
      case 'nsfw':
        return ContentRating.explicit;
      default:
        return ContentRating.questionable;
    }
  }

  bool get isSensitiveOrAbove => this != ContentRating.general;
  bool get shouldBlurInMixed =>
      this == ContentRating.questionable || this == ContentRating.explicit;

  String get labelZh {
    switch (this) {
      case ContentRating.general:
        return '安全';
      case ContentRating.sensitive:
        return '擦边';
      case ContentRating.questionable:
        return '可疑';
      case ContentRating.explicit:
        return '隐私';
    }
  }
}

enum SafetyMode {
  sfw,
  mixed,
  nsfw;

  static SafetyMode fromString(String? raw) {
    switch ((raw ?? '').toLowerCase()) {
      case 'mixed':
        return SafetyMode.mixed;
      case 'nsfw':
        return SafetyMode.nsfw;
      default:
        return SafetyMode.sfw;
    }
  }

  String get labelZh {
    switch (this) {
      case SafetyMode.sfw:
        return '安全';
      case SafetyMode.mixed:
        return '遮罩';
      case SafetyMode.nsfw:
        return '直出';
    }
  }
}

enum OrientationFilter {
  any,
  portrait,
  landscape,
  square;

  String get labelZh {
    switch (this) {
      case OrientationFilter.any:
        return '不限比例';
      case OrientationFilter.portrait:
        return '竖屏';
      case OrientationFilter.landscape:
        return '横屏';
      case OrientationFilter.square:
        return '方形';
    }
  }
}

enum SortOrder {
  newest,
  score,
  random;

  String get labelZh {
    switch (this) {
      case SortOrder.newest:
        return '最新混合';
      case SortOrder.score:
        return '按评分';
      case SortOrder.random:
        return '随机发现';
    }
  }
}

enum AiFilterMode {
  all,
  exclude,
  only;

  String get labelZh {
    switch (this) {
      case AiFilterMode.all:
        return '不限';
      case AiFilterMode.exclude:
        return '排除 AI';
      case AiFilterMode.only:
        return '仅看 AI';
    }
  }
}

class AltSource {
  final String source;
  final String postUrl;
  final String originalUrl;

  const AltSource({
    required this.source,
    required this.postUrl,
    required this.originalUrl,
  });

  factory AltSource.fromJson(Map<String, dynamic> json) {
    return AltSource(
      source: (json['source'] ?? '').toString(),
      postUrl: (json['postUrl'] ?? '').toString(),
      originalUrl: (json['originalUrl'] ?? '').toString(),
    );
  }

  Map<String, dynamic> toJson() => {
        'source': source,
        'postUrl': postUrl,
        'originalUrl': originalUrl,
      };
}

class UnifiedPost {
  final String uid;
  final String source;
  final String nativeId;
  final String postUrl;
  final ContentRating rating;
  final int width;
  final int height;
  final String fileExt;
  final String? md5;
  final String? phash;
  final String thumbUrl;
  final String sampleUrl;
  final String originalUrl;
  final List<String> tags;
  final List<String> artists;
  final int score;
  final DateTime createdAt;
  final List<AltSource> altSources;
  final bool aiTagged;

  const UnifiedPost({
    required this.uid,
    required this.source,
    required this.nativeId,
    required this.postUrl,
    required this.rating,
    required this.width,
    required this.height,
    required this.fileExt,
    this.md5,
    this.phash,
    required this.thumbUrl,
    required this.sampleUrl,
    required this.originalUrl,
    required this.tags,
    required this.artists,
    required this.score,
    required this.createdAt,
    required this.altSources,
    required this.aiTagged,
  });

  double get aspectRatio {
    if (width <= 0 || height <= 0) return 0.75;
    return (width / height).clamp(0.45, 2.2);
  }

  String resolveUrl(String baseUrl, String relativeOrAbs) {
    if (relativeOrAbs.startsWith('http://') ||
        relativeOrAbs.startsWith('https://')) {
      return relativeOrAbs;
    }
    final cleanBase =
        baseUrl.endsWith('/') ? baseUrl.substring(0, baseUrl.length - 1) : baseUrl;
    final cleanPath =
        relativeOrAbs.startsWith('/') ? relativeOrAbs : '/$relativeOrAbs';
    return '$cleanBase$cleanPath';
  }

  factory UnifiedPost.fromJson(Map<String, dynamic> json) {
    return UnifiedPost(
      uid: (json['uid'] ?? '').toString(),
      source: (json['source'] ?? '').toString(),
      nativeId: (json['nativeId'] ?? '').toString(),
      postUrl: (json['postUrl'] ?? '').toString(),
      rating: ContentRating.fromString(json['rating']?.toString()),
      width: (json['width'] as num?)?.toInt() ?? 0,
      height: (json['height'] as num?)?.toInt() ?? 0,
      fileExt: (json['fileExt'] ?? 'jpg').toString(),
      md5: json['md5']?.toString(),
      phash: json['phash']?.toString(),
      thumbUrl: (json['thumbUrl'] ?? '').toString(),
      sampleUrl: (json['sampleUrl'] ?? '').toString(),
      originalUrl: (json['originalUrl'] ?? '').toString(),
      tags: (json['tags'] as List<dynamic>? ?? [])
          .map((e) => e.toString())
          .toList(),
      artists: (json['artists'] as List<dynamic>? ?? [])
          .map((e) => e.toString())
          .toList(),
      score: (json['score'] as num?)?.toInt() ?? 0,
      createdAt: DateTime.tryParse(json['createdAt']?.toString() ?? '') ??
          DateTime.now(),
      altSources: (json['altSources'] as List<dynamic>? ?? [])
          .map((e) => AltSource.fromJson(Map<String, dynamic>.from(e as Map)))
          .toList(),
      aiTagged: json['aiTagged'] == true,
    );
  }

  Map<String, dynamic> toJson() => {
        'uid': uid,
        'source': source,
        'nativeId': nativeId,
        'postUrl': postUrl,
        'rating': rating.name,
        'width': width,
        'height': height,
        'fileExt': fileExt,
        'md5': md5,
        'phash': phash,
        'thumbUrl': thumbUrl,
        'sampleUrl': sampleUrl,
        'originalUrl': originalUrl,
        'tags': tags,
        'artists': artists,
        'score': score,
        'createdAt': createdAt.toIso8601String(),
        'altSources': altSources.map((e) => e.toJson()).toList(),
        'aiTagged': aiTagged,
      };
}

class SearchWarning {
  final String source;
  final String code;
  final String message;

  const SearchWarning({
    required this.source,
    required this.code,
    required this.message,
  });

  factory SearchWarning.fromJson(Map<String, dynamic> json) => SearchWarning(
        source: (json['source'] ?? '').toString(),
        code: (json['code'] ?? '').toString(),
        message: (json['message'] ?? '').toString(),
      );
}

class SearchResponseModel {
  final List<UnifiedPost> items;
  final Map<String, String> nextCursors;
  final List<SearchWarning> warnings;
  final SafetyMode appliedSafetyMode;
  final int totalBeforeDedup;
  final int dedupedCount;
  final int filteredOutCount;
  final List<String> resolvedTags;
  final String? autoCorrectedNote;

  const SearchResponseModel({
    required this.items,
    required this.nextCursors,
    required this.warnings,
    required this.appliedSafetyMode,
    required this.totalBeforeDedup,
    required this.dedupedCount,
    required this.filteredOutCount,
    this.resolvedTags = const [],
    this.autoCorrectedNote,
  });

  factory SearchResponseModel.fromJson(Map<String, dynamic> json) {
    final rawCursors = (json['nextCursors'] as Map<String, dynamic>? ?? {});
    return SearchResponseModel(
      items: (json['items'] as List<dynamic>? ?? [])
          .map((e) => UnifiedPost.fromJson(Map<String, dynamic>.from(e as Map)))
          .toList(),
      nextCursors:
          rawCursors.map((k, v) => MapEntry(k.toString(), v.toString())),
      warnings: (json['warnings'] as List<dynamic>? ?? [])
          .map(
            (e) =>
                SearchWarning.fromJson(Map<String, dynamic>.from(e as Map)),
          )
          .toList(),
      appliedSafetyMode:
          SafetyMode.fromString(json['appliedSafetyMode']?.toString()),
      totalBeforeDedup: (json['totalBeforeDedup'] as num?)?.toInt() ?? 0,
      dedupedCount: (json['dedupedCount'] as num?)?.toInt() ?? 0,
      filteredOutCount: (json['filteredOutCount'] as num?)?.toInt() ?? 0,
      resolvedTags: (json['resolvedTags'] as List<dynamic>? ?? [])
          .map((e) => e.toString())
          .toList(),
      autoCorrectedNote: json['autoCorrectedNote']?.toString(),
    );
  }
}

class TagSuggestion {
  final String tag;
  final String? alias;
  final String source;
  final String category;
  final int? postCount;

  const TagSuggestion({
    required this.tag,
    this.alias,
    required this.source,
    required this.category,
    this.postCount,
  });

  factory TagSuggestion.fromJson(Map<String, dynamic> json) => TagSuggestion(
        tag: (json['tag'] ?? '').toString(),
        alias: json['alias']?.toString(),
        source: (json['source'] ?? 'local').toString(),
        category: (json['category'] ?? 'general').toString(),
        postCount: (json['postCount'] as num?)?.toInt(),
      );
}

class FavoriteItem {
  final String uid;
  final String source;
  final ContentRating rating;
  final String collectionName;
  final UnifiedPost post;
  final String createdAt;

  const FavoriteItem({
    required this.uid,
    required this.source,
    required this.rating,
    required this.collectionName,
    required this.post,
    required this.createdAt,
  });

  factory FavoriteItem.fromJson(Map<String, dynamic> json) => FavoriteItem(
        uid: (json['uid'] ?? '').toString(),
        source: (json['source'] ?? '').toString(),
        rating: ContentRating.fromString(json['rating']?.toString()),
        collectionName: (json['collectionName'] ?? 'default').toString(),
        post: UnifiedPost.fromJson(
          Map<String, dynamic>.from(json['post'] as Map),
        ),
        createdAt: (json['createdAt'] ?? '').toString(),
      );
}

class FavoritesResponseModel {
  final List<FavoriteItem> items;
  final List<String> collections;
  final int total;

  const FavoritesResponseModel({
    required this.items,
    required this.collections,
    required this.total,
  });

  factory FavoritesResponseModel.fromJson(Map<String, dynamic> json) =>
      FavoritesResponseModel(
        items: (json['items'] as List<dynamic>? ?? [])
            .map(
              (e) => FavoriteItem.fromJson(Map<String, dynamic>.from(e as Map)),
            )
            .toList(),
        collections: (json['collections'] as List<dynamic>? ?? ['default'])
            .map((e) => e.toString())
            .toList(),
        total: (json['total'] as num?)?.toInt() ?? 0,
      );
}

class SiteConfigItem {
  final String siteKey;
  final String displayName;
  final String protocol;
  final bool enabled;
  final bool nsfwEnabled;
  final bool nsfwOnly;
  final bool supportsSfw;
  final int rateLimitMs;
  final bool hasCredentials;
  final List<String> credentialFields;

  const SiteConfigItem({
    required this.siteKey,
    required this.displayName,
    required this.protocol,
    required this.enabled,
    required this.nsfwEnabled,
    required this.nsfwOnly,
    required this.supportsSfw,
    required this.rateLimitMs,
    required this.hasCredentials,
    required this.credentialFields,
  });

  factory SiteConfigItem.fromJson(Map<String, dynamic> json) => SiteConfigItem(
        siteKey: (json['siteKey'] ?? '').toString(),
        displayName: (json['displayName'] ?? '').toString(),
        protocol: (json['protocol'] ?? '').toString(),
        enabled: json['enabled'] == true,
        nsfwEnabled: json['nsfwEnabled'] == true,
        nsfwOnly: json['nsfwOnly'] == true,
        supportsSfw: json['supportsSfw'] != false,
        rateLimitMs: (json['rateLimitMs'] as num?)?.toInt() ?? 500,
        hasCredentials: json['hasCredentials'] == true,
        credentialFields: (json['credentialFields'] as List<dynamic>? ?? [])
            .map((e) => e.toString())
            .toList(),
      );
}

class AppSettingsModel {
  final SafetyMode safetyMode;
  final List<String> softBlockedTags;
  final int hardBlacklistCount;
  final bool hardBlacklistEnforced;
  final List<SiteConfigItem> sites;
  final Map<String, dynamic> cacheStats;

  const AppSettingsModel({
    required this.safetyMode,
    required this.softBlockedTags,
    required this.hardBlacklistCount,
    required this.hardBlacklistEnforced,
    required this.sites,
    required this.cacheStats,
  });

  factory AppSettingsModel.fromJson(Map<String, dynamic> json) =>
      AppSettingsModel(
        safetyMode: SafetyMode.fromString(json['safetyMode']?.toString()),
        softBlockedTags: (json['softBlockedTags'] as List<dynamic>? ?? [])
            .map((e) => e.toString())
            .toList(),
        hardBlacklistCount:
            (json['hardBlacklistCount'] as num?)?.toInt() ?? 0,
        hardBlacklistEnforced: json['hardBlacklistEnforced'] != false,
        sites: (json['sites'] as List<dynamic>? ?? [])
            .map(
              (e) =>
                  SiteConfigItem.fromJson(Map<String, dynamic>.from(e as Map)),
            )
            .toList(),
        cacheStats: Map<String, dynamic>.from(
          (json['cacheStats'] as Map?) ?? {},
        ),
      );
}

class HealthProbeResult {
  final String endpoint;
  final bool reachable;
  final bool booruBridgeOk;
  final int latencyMs;
  final int hardBlacklistCount;
  final String? errorMessage;

  const HealthProbeResult({
    required this.endpoint,
    required this.reachable,
    required this.booruBridgeOk,
    required this.latencyMs,
    required this.hardBlacklistCount,
    this.errorMessage,
  });
}

class SiteDiagnosticItem {
  final String siteKey;
  final String displayName;
  final bool enabled;
  final bool ok;
  final int latencyMs;
  final int itemCount;
  final String statusNote;

  const SiteDiagnosticItem({
    required this.siteKey,
    required this.displayName,
    required this.enabled,
    required this.ok,
    required this.latencyMs,
    required this.itemCount,
    required this.statusNote,
  });

  factory SiteDiagnosticItem.fromJson(Map<String, dynamic> json) =>
      SiteDiagnosticItem(
        siteKey: (json['siteKey'] ?? '').toString(),
        displayName: (json['displayName'] ?? '').toString(),
        enabled: json['enabled'] == true,
        ok: json['ok'] == true,
        latencyMs: (json['latencyMs'] as num?)?.toInt() ?? 0,
        itemCount: (json['itemCount'] as num?)?.toInt() ?? 0,
        statusNote: (json['statusNote'] ?? '').toString(),
      );
}

class DiagnosticsModel {
  final bool gatewayOk;
  final String gatewayVersion;
  final bool booruBridgeOk;
  final String? proxyConfigured;
  final bool? proxyReachable;
  final SafetyMode safetyMode;
  final String? sampleThumbUrl;
  final List<SiteDiagnosticItem> sites;

  const DiagnosticsModel({
    required this.gatewayOk,
    required this.gatewayVersion,
    required this.booruBridgeOk,
    this.proxyConfigured,
    this.proxyReachable,
    required this.safetyMode,
    this.sampleThumbUrl,
    required this.sites,
  });

  factory DiagnosticsModel.fromJson(Map<String, dynamic> json) =>
      DiagnosticsModel(
        gatewayOk: json['gatewayOk'] == true,
        gatewayVersion: (json['gatewayVersion'] ?? '').toString(),
        booruBridgeOk: json['booruBridgeOk'] == true,
        proxyConfigured: json['proxyConfigured']?.toString(),
        proxyReachable: json['proxyReachable'] as bool?,
        safetyMode: SafetyMode.fromString(json['safetyMode']?.toString()),
        sampleThumbUrl: json['sampleThumbUrl']?.toString(),
        sites: (json['sites'] as List<dynamic>? ?? [])
            .map(
              (e) => SiteDiagnosticItem.fromJson(
                Map<String, dynamic>.from(e as Map),
              ),
            )
            .toList(),
      );
}

class ImageProxyCheckResult {
  final bool ok;
  final int latencyMs;
  final int statusCode;
  final int bytes;
  final String? cacheStatus;
  final String? errorMessage;

  const ImageProxyCheckResult({
    required this.ok,
    required this.latencyMs,
    required this.statusCode,
    required this.bytes,
    this.cacheStatus,
    this.errorMessage,
  });
}

class ReleaseAssetInfo {
  final String name;
  final String downloadUrl;
  final String? proxyDownloadUrl;
  final int sizeBytes;
  final String platform;

  const ReleaseAssetInfo({
    required this.name,
    required this.downloadUrl,
    this.proxyDownloadUrl,
    required this.sizeBytes,
    required this.platform,
  });

  factory ReleaseAssetInfo.fromJson(Map<String, dynamic> json) =>
      ReleaseAssetInfo(
        name: (json['name'] ?? '').toString(),
        downloadUrl: (json['downloadUrl'] ?? '').toString(),
        proxyDownloadUrl: json['proxyDownloadUrl']?.toString(),
        sizeBytes: (json['sizeBytes'] as num?)?.toInt() ?? 0,
        platform: (json['platform'] ?? 'other').toString(),
      );
}

class UpdateCheckModel {
  final String repo;
  final String repoUrl;
  final String releasesUrl;
  final String branch;
  final bool gitAvailable;
  final String? currentCommit;
  final String? remoteCommit;
  final String? remoteCommitMessage;
  final int behindCommits;
  final bool hasBackendUpdate;
  final String? currentClientVersion;
  final String? latestReleaseTag;
  final String? latestReleaseName;
  final String? latestReleaseNotes;
  final String? latestReleaseUrl;
  final String? latestReleasePublishedAt;
  final bool hasClientUpdate;
  final List<ReleaseAssetInfo> assets;
  final String? warning;

  const UpdateCheckModel({
    required this.repo,
    required this.repoUrl,
    required this.releasesUrl,
    required this.branch,
    required this.gitAvailable,
    this.currentCommit,
    this.remoteCommit,
    this.remoteCommitMessage,
    required this.behindCommits,
    required this.hasBackendUpdate,
    this.currentClientVersion,
    this.latestReleaseTag,
    this.latestReleaseName,
    this.latestReleaseNotes,
    this.latestReleaseUrl,
    this.latestReleasePublishedAt,
    required this.hasClientUpdate,
    required this.assets,
    this.warning,
  });

  factory UpdateCheckModel.fromJson(Map<String, dynamic> json) =>
      UpdateCheckModel(
        repo: (json['repo'] ?? '').toString(),
        repoUrl: (json['repoUrl'] ?? '').toString(),
        releasesUrl: (json['releasesUrl'] ?? '').toString(),
        branch: (json['branch'] ?? 'main').toString(),
        gitAvailable: json['gitAvailable'] == true,
        currentCommit: json['currentCommit']?.toString(),
        remoteCommit: json['remoteCommit']?.toString(),
        remoteCommitMessage: json['remoteCommitMessage']?.toString(),
        behindCommits: (json['behindCommits'] as num?)?.toInt() ?? 0,
        hasBackendUpdate: json['hasBackendUpdate'] == true,
        currentClientVersion: json['currentClientVersion']?.toString(),
        latestReleaseTag: json['latestReleaseTag']?.toString(),
        latestReleaseName: json['latestReleaseName']?.toString(),
        latestReleaseNotes: json['latestReleaseNotes']?.toString(),
        latestReleaseUrl: json['latestReleaseUrl']?.toString(),
        latestReleasePublishedAt: json['latestReleasePublishedAt']?.toString(),
        hasClientUpdate: json['hasClientUpdate'] == true,
        assets: (json['assets'] as List<dynamic>? ?? [])
            .map(
              (e) =>
                  ReleaseAssetInfo.fromJson(Map<String, dynamic>.from(e as Map)),
            )
            .toList(),
        warning: json['warning']?.toString(),
      );
}

class UpdatePullModel {
  final bool success;
  final bool updated;
  final String? previousCommit;
  final String? currentCommit;
  final String message;
  final String output;
  final bool restartRequired;
  final bool depsChanged;

  const UpdatePullModel({
    required this.success,
    required this.updated,
    this.previousCommit,
    this.currentCommit,
    required this.message,
    required this.output,
    required this.restartRequired,
    required this.depsChanged,
  });

  factory UpdatePullModel.fromJson(Map<String, dynamic> json) =>
      UpdatePullModel(
        success: json['success'] == true,
        updated: json['updated'] == true,
        previousCommit: json['previousCommit']?.toString(),
        currentCommit: json['currentCommit']?.toString(),
        message: (json['message'] ?? '').toString(),
        output: (json['output'] ?? '').toString(),
        restartRequired: json['restartRequired'] == true,
        depsChanged: json['depsChanged'] == true,
      );
}
