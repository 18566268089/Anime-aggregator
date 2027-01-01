import 'dart:async';
import 'dart:io';

import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

class _BoundedTimeoutHttpClient extends http.BaseClient {
  final Duration timeout;
  final http.Client _inner;

  _BoundedTimeoutHttpClient({
    this.timeout = const Duration(seconds: 12),
  }) : _inner = IOClient(
          HttpClient()
            ..connectionTimeout = const Duration(seconds: 6)
            ..idleTimeout = const Duration(seconds: 15)
            ..maxConnectionsPerHost = 12,
        );

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    return _inner.send(request).timeout(
      timeout,
      onTimeout: () => throw TimeoutException(
        '图片加载超时 (${timeout.inSeconds}s)',
        timeout,
      ),
    );
  }

  @override
  void close() {
    _inner.close();
    super.close();
  }
}

/// Custom image cache manager with strict connect/request timeouts so dropped
/// Tailscale / mobile sockets fail fast with a retry button instead of spinning forever.
class GatewayImageCacheManager {
  static const key = 'animeAggregatorImageCache';

  static final CacheManager instance = CacheManager(
    Config(
      key,
      stalePeriod: const Duration(days: 5),
      maxNrOfCacheObjects: 600,
      fileService: HttpFileService(
        httpClient: _BoundedTimeoutHttpClient(
          timeout: const Duration(seconds: 12),
        ),
      ),
    ),
  );
}
