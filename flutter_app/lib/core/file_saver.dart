import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'gateway_client.dart';
import 'local_prefs.dart';
import 'models.dart';

const _mediaChannel = MethodChannel('anime_aggregator/privacy');

String _sanitizeSegment(String input, {String fallback = 'unknown'}) {
  final cleaned = input
      .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_')
      .replaceAll(RegExp(r'\s+'), '_')
      .trim();
  return cleaned.isEmpty ? fallback : cleaned;
}

String renderWindowsSavePath(
  UnifiedPost post,
  String baseDir,
  String template,
) {
  final artist = post.artists.isNotEmpty
      ? _sanitizeSegment(post.artists.first)
      : 'unknown_artist';
  final rel = template
      .replaceAll('{rating}', _sanitizeSegment(post.rating.name))
      .replaceAll('{artist}', artist)
      .replaceAll('{source}', _sanitizeSegment(post.source))
      .replaceAll('{id}', _sanitizeSegment(post.nativeId))
      .replaceAll('{ext}', _sanitizeSegment(post.fileExt, fallback: 'jpg'));
  final parts = rel.split(RegExp(r'[/\\]+')).where((e) => e.isNotEmpty).toList();
  return p.joinAll([baseDir, ...parts]);
}

Future<String> saveOriginalPost({
  required GatewayClient client,
  required ClientConfig config,
  required UnifiedPost post,
}) async {
  final bytes = await client.downloadProxyBytes(post.originalUrl);
  if (bytes.isEmpty) {
    throw Exception('下载的图片内容为空');
  }

  if (!kIsWeb && Platform.isWindows) {
    final fullPath = renderWindowsSavePath(
      post,
      config.windowsSaveDir,
      config.windowsSaveTemplate,
    );
    final file = File(fullPath);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes, flush: true);
    return fullPath;
  }

  if (!kIsWeb && Platform.isAndroid) {
    final fileName =
        '${_sanitizeSegment(post.source)}_${_sanitizeSegment(post.nativeId)}.${_sanitizeSegment(post.fileExt, fallback: 'jpg')}';
    final mime = switch (post.fileExt.toLowerCase()) {
      'png' => 'image/png',
      'webp' => 'image/webp',
      'gif' => 'image/gif',
      _ => 'image/jpeg',
    };
    final savedUri = await _mediaChannel.invokeMethod<String>('saveToGallery', {
      'bytes': bytes,
      'fileName': fileName,
      'mimeType': mime,
    });
    return savedUri ?? '相册/AnimeAggregator/$fileName';
  }

  throw UnsupportedError('当前平台暂不支持保存');
}

class BatchArchiveResult {
  final int succeeded;
  final int failed;
  final String targetSummary;

  const BatchArchiveResult({
    required this.succeeded,
    required this.failed,
    required this.targetSummary,
  });
}

/// Batch downloads posts into organized folders (Windows: `{windowsSaveDir}/{folderName}/...`,
/// Android: Pictures/AnimeAggregator).
Future<BatchArchiveResult> batchArchivePosts({
  required GatewayClient client,
  required ClientConfig config,
  required List<UnifiedPost> posts,
  required String folderName,
  void Function(int done, int total)? onProgress,
}) async {
  int ok = 0;
  int fail = 0;
  final safeFolder = _sanitizeSegment(folderName, fallback: 'archive');
  final isWin = !kIsWeb && Platform.isWindows;
  final archiveDir = isWin ? p.join(config.windowsSaveDir, safeFolder) : '';

  for (int i = 0; i < posts.length; i++) {
    final post = posts[i];
    try {
      if (isWin) {
        final bytes = await client.downloadProxyBytes(post.originalUrl);
        if (bytes.isEmpty) throw Exception('empty');
        final fileName =
            '${_sanitizeSegment(post.rating.name)}_${_sanitizeSegment(post.source)}_${_sanitizeSegment(post.nativeId)}.${_sanitizeSegment(post.fileExt, fallback: 'jpg')}';
        final outFile = File(p.join(archiveDir, fileName));
        await outFile.parent.create(recursive: true);
        await outFile.writeAsBytes(bytes, flush: true);
      } else {
        await saveOriginalPost(client: client, config: config, post: post);
      }
      ok++;
    } catch (_) {
      fail++;
    }
    onProgress?.call(i + 1, posts.length);
  }

  return BatchArchiveResult(
    succeeded: ok,
    failed: fail,
    targetSummary: isWin ? archiveDir : '系统相册/AnimeAggregator',
  );
}
