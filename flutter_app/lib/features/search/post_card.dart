import 'dart:io';
import 'dart:ui';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/image_cache.dart';
import '../../core/models.dart';

class PostCard extends StatefulWidget {
  final UnifiedPost post;
  final String baseUrl;
  final String apiToken;
  final SafetyMode safetyMode;
  final bool isFavorite;
  final VoidCallback onTap;
  final VoidCallback onToggleFavorite;
  final VoidCallback onSaveOriginal;
  final void Function(String tag) onBlockTag;
  final void Function(String collectionName) onFavoriteToCollection;
  final List<String> collections;

  const PostCard({
    super.key,
    required this.post,
    required this.baseUrl,
    required this.apiToken,
    required this.safetyMode,
    required this.isFavorite,
    required this.onTap,
    required this.onToggleFavorite,
    required this.onSaveOriginal,
    required this.onBlockTag,
    required this.onFavoriteToCollection,
    required this.collections,
  });

  @override
  State<PostCard> createState() => _PostCardState();
}

class _PostCardState extends State<PostCard> {
  bool _tempRevealed = false;
  bool _hovered = false;
  int _retryAttempt = 0;

  bool get _isBlurred =>
      widget.safetyMode == SafetyMode.mixed &&
      widget.post.rating.shouldBlurInMixed &&
      !_tempRevealed;

  Color _ratingColor(ContentRating r) {
    switch (r) {
      case ContentRating.general:
        return Colors.greenAccent.shade400;
      case ContentRating.sensitive:
        return Colors.amberAccent.shade400;
      case ContentRating.questionable:
        return Colors.orangeAccent;
      case ContentRating.explicit:
        return Colors.redAccent;
    }
  }

  Future<void> _openOrigin() async {
    final uri = Uri.tryParse(widget.post.postUrl);
    if (uri != null) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  Future<void> _showDesktopContextMenu(Offset globalPos) async {
    final selected = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        globalPos.dx,
        globalPos.dy,
        globalPos.dx + 1,
        globalPos.dy + 1,
      ),
      items: [
        PopupMenuItem(
          value: 'fav',
          child: Text(widget.isFavorite ? '取消收藏' : '加入默认收藏'),
        ),
        const PopupMenuItem(value: 'save', child: Text('保存原图到本地目录')),
        const PopupMenuItem(value: 'copy_tags', child: Text('复制全部标签')),
        const PopupMenuItem(value: 'open', child: Text('浏览器打开原站')),
        if (widget.post.tags.isNotEmpty)
          PopupMenuItem(
            value: 'block',
            child: Text('屏蔽标签: ${widget.post.tags.first}'),
          ),
      ],
    );
    if (!mounted || selected == null) return;
    switch (selected) {
      case 'fav':
        widget.onToggleFavorite();
        break;
      case 'save':
        widget.onSaveOriginal();
        break;
      case 'copy_tags':
        await Clipboard.setData(
          ClipboardData(text: widget.post.tags.join(' ')),
        );
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('已复制标签到剪贴板')),
          );
        }
        break;
      case 'open':
        await _openOrigin();
        break;
      case 'block':
        if (widget.post.tags.isNotEmpty) {
          widget.onBlockTag(widget.post.tags.first);
        }
        break;
    }
  }

  Future<void> _showMobileQuickSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.download_rounded),
              title: const Text('保存原图至系统相册'),
              onTap: () {
                Navigator.pop(ctx);
                widget.onSaveOriginal();
              },
            ),
            ListTile(
              leading: Icon(
                widget.isFavorite ? Icons.favorite : Icons.favorite_border,
                color: widget.isFavorite ? Colors.pinkAccent : null,
              ),
              title: const Text('收藏到指定分类'),
              onTap: () async {
                Navigator.pop(ctx);
                final col = await _pickCollectionDialog();
                if (col != null) {
                  widget.onFavoriteToCollection(col);
                }
              },
            ),
            ListTile(
              leading: const Icon(Icons.open_in_new),
              title: const Text('打开原站页面'),
              onTap: () {
                Navigator.pop(ctx);
                _openOrigin();
              },
            ),
            if (widget.post.tags.isNotEmpty)
              ListTile(
                leading: const Icon(Icons.block, color: Colors.redAccent),
                title: Text('一键屏蔽标签 (${widget.post.tags.first})'),
                onTap: () {
                  Navigator.pop(ctx);
                  widget.onBlockTag(widget.post.tags.first);
                },
              ),
          ],
        ),
      ),
    );
  }

  Future<String?> _pickCollectionDialog() async {
    final controller = TextEditingController();
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('选择或新建收藏分类'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: widget.collections
                  .map(
                    (c) => ActionChip(
                      label: Text(c),
                      onPressed: () => Navigator.pop(ctx, c),
                    ),
                  )
                  .toList(),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              decoration: const InputDecoration(
                labelText: '或输入新分类名',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              final text = controller.text.trim();
              Navigator.pop(ctx, text.isEmpty ? 'default' : text);
            },
            child: const Text('确定'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final thumbUrl = widget.post.resolveUrl(widget.baseUrl, widget.post.thumbUrl);
    final isDesktop = !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);

    return MouseRegion(
      onEnter: isDesktop ? (_) => setState(() => _hovered = true) : null,
      onExit: isDesktop ? (_) => setState(() => _hovered = false) : null,
      child: GestureDetector(
        onTap: () {
          if (_isBlurred) {
            setState(() => _tempRevealed = true);
          } else {
            widget.onTap();
          }
        },
        onLongPress: !isDesktop ? _showMobileQuickSheet : null,
        onSecondaryTapDown: isDesktop
            ? (details) => _showDesktopContextMenu(details.globalPosition)
            : null,
        child: Card(
          clipBehavior: Clip.antiAlias,
          elevation: _hovered ? 6 : 1,
          margin: EdgeInsets.zero,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          child: AspectRatio(
            aspectRatio: widget.post.aspectRatio,
            child: Stack(
              fit: StackFit.expand,
              children: [
                CachedNetworkImage(
                  key: ValueKey('${widget.post.uid}_$_retryAttempt'),
                  imageUrl: thumbUrl,
                  cacheManager: GatewayImageCacheManager.instance,
                  httpHeaders: {'X-API-Token': widget.apiToken},
                  memCacheWidth: 480,
                  fit: BoxFit.cover,
                  fadeInDuration: const Duration(milliseconds: 120),
                  placeholder: (_, _) => Container(
                    color: Theme.of(context).colorScheme.surfaceContainerHighest,
                    child: const Center(
                      child: SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    ),
                  ),
                  errorWidget: (_, _, err) => Container(
                    color: Theme.of(context).colorScheme.surfaceContainerHighest,
                    padding: const EdgeInsets.all(8),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Icon(Icons.wifi_off_rounded, size: 24),
                        const SizedBox(height: 4),
                        Text(
                          err.toString().contains('Timeout')
                              ? '加载超时'
                              : '加载失败',
                          style: const TextStyle(fontSize: 11),
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 4),
                        TextButton.icon(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 2,
                            ),
                          ),
                          onPressed: () async {
                            await GatewayImageCacheManager.instance
                                .removeFile(thumbUrl);
                            if (mounted) {
                              setState(() => _retryAttempt++);
                            }
                          },
                          icon: const Icon(Icons.refresh_rounded, size: 14),
                          label: const Text('重试', style: TextStyle(fontSize: 11)),
                        ),
                      ],
                    ),
                  ),
                ),

                // Mixed-mode Gaussian blur veil for questionable/explicit items
                if (_isBlurred)
                  BackdropFilter(
                    filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                    child: Container(
                      color: Colors.black.withValues(alpha: 0.42),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          const Icon(
                            Icons.visibility_off_rounded,
                            color: Colors.white70,
                            size: 28,
                          ),
                          const SizedBox(height: 6),
                          Text(
                            '${widget.post.rating.labelZh} · 点击临时解锁',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),

                // Top badges: Source + Rating dot + AltSources count
                Positioned(
                  top: 6,
                  left: 6,
                  right: 6,
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.62),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 7,
                              height: 7,
                              decoration: BoxDecoration(
                                color: _ratingColor(widget.post.rating),
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 4),
                            Text(
                              widget.post.source,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 10,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            if (widget.post.altSources.isNotEmpty) ...[
                              const SizedBox(width: 4),
                              Text(
                                '+${widget.post.altSources.length}',
                                style: const TextStyle(
                                  color: Colors.lightBlueAccent,
                                  fontSize: 10,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      const Spacer(),
                      InkWell(
                        onTap: widget.onToggleFavorite,
                        borderRadius: BorderRadius.circular(16),
                        child: Container(
                          padding: const EdgeInsets.all(5),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.55),
                            shape: BoxShape.circle,
                          ),
                          child: Icon(
                            widget.isFavorite
                                ? Icons.favorite_rounded
                                : Icons.favorite_border_rounded,
                            size: 16,
                            color: widget.isFavorite
                                ? Colors.pinkAccent
                                : Colors.white,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),

                // Desktop hover resolution & score bar
                if (_hovered || (widget.post.width > 0 && !isDesktop))
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.bottomCenter,
                          end: Alignment.topCenter,
                          colors: [
                            Colors.black.withValues(alpha: 0.72),
                            Colors.transparent,
                          ],
                        ),
                      ),
                      child: Row(
                        children: [
                          if (widget.post.width > 0 && widget.post.height > 0)
                            Text(
                              '${widget.post.width}×${widget.post.height}',
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 10,
                              ),
                            ),
                          const Spacer(),
                          if (widget.post.score > 0)
                            Text(
                              '★ ${widget.post.score}',
                              style: const TextStyle(
                                color: Colors.amberAccent,
                                fontSize: 10,
                              ),
                            ),
                        ],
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
