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
