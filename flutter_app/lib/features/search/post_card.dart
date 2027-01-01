import 'dart:io';
import 'dart:ui';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/image_cache.dart';
import '../../core/models.dart';
import '../../core/theme.dart';

class PostCard extends StatefulWidget {
  final UnifiedPost post;
  final String baseUrl;
  final String apiToken;
  final SafetyMode safetyMode;
  final bool blurMaskEnabled;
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
    required this.blurMaskEnabled,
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
      widget.safetyMode != SafetyMode.sfw &&
      widget.blurMaskEnabled &&
      widget.post.rating.shouldBlurInMixed &&
      !_tempRevealed;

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
      backgroundColor: AppColors.bgSurface,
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
                color: widget.isFavorite ? AppColors.rose : null,
              ),
              title: const Text('收藏到指定画册'),
              onTap: () async {
                Navigator.pop(ctx);
                final col = await _pickCollectionDialog();
                if (col != null) {
                  widget.onFavoriteToCollection(col);
                }
              },
            ),
            ListTile(
              leading: const Icon(Icons.open_in_new_rounded),
              title: const Text('浏览器打开原站'),
              onTap: () {
                Navigator.pop(ctx);
                _openOrigin();
              },
            ),
            if (widget.post.tags.isNotEmpty)
              ListTile(
                leading: const Icon(Icons.block_rounded, color: AppColors.rose),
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
    final res = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.bgCard,
        title: const Text('选择或新建画册'),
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
                labelText: '或输入新画册名',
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
    controller.dispose();
    return res;
  }

  @override
  Widget build(BuildContext context) {
    final thumbUrl = widget.post.resolveUrl(widget.baseUrl, widget.post.thumbUrl);
    final isDesktop =
        !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);
    final isExplicit = widget.post.rating == ContentRating.explicit;
    final isQuestionable = widget.post.rating == ContentRating.questionable;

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
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: _hovered
                  ? AppColors.violet.withValues(alpha: 0.7)
                  : AppColors.borderSubtle,
              width: _hovered ? 1.5 : 0.8,
            ),
          ),
          clipBehavior: Clip.antiAlias,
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
                  fadeInDuration: const Duration(milliseconds: 140),
                  placeholder: (_, _) => Container(
                    color: AppColors.bgCard,
                    child: const Center(
                      child: SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: AppColors.violet,
                        ),
                      ),
                    ),
                  ),
                  errorWidget: (_, _, err) => Container(
                    color: AppColors.bgCard,
                    padding: const EdgeInsets.all(10),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Icon(
                          Icons.wifi_off_rounded,
                          size: 22,
                          color: AppColors.textMuted,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          err.toString().contains('Timeout') ? '加载超时' : '加载失败',
                          style: const TextStyle(
                            fontSize: 11,
                            color: AppColors.textSecondary,
                          ),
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
                          icon: const Icon(Icons.refresh_rounded, size: 13),
                          label: const Text('重试', style: TextStyle(fontSize: 11)),
                        ),
                      ],
                    ),
                  ),
                ),

                // Discreet Frosted Blur Veil when Blur Mask is ON
                if (_isBlurred)
                  BackdropFilter(
                    filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                    child: Container(
                      color: Colors.black.withValues(alpha: 0.45),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Container(
                            width: 36,
                            height: 36,
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.14),
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(
                              Icons.visibility_off_rounded,
                              color: Colors.white,
                              size: 18,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            '${widget.post.rating.labelZh} · 轻触解锁',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 11,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),

                // Minimal Rating Badge ONLY on non-general cards (zero clutter on SFW!)
                if (isExplicit || isQuestionable)
                  Positioned(
                    top: 7,
                    left: 7,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: (isExplicit ? AppColors.rose : AppColors.amber)
                            .withValues(alpha: 0.88),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        widget.post.rating.labelZh,
                        style: TextStyle(
                          color: isExplicit ? Colors.white : Colors.black,
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),

                // Multi-source count badge if deduped across sites
                if (widget.post.altSources.isNotEmpty)
                  Positioned(
                    top: 7,
                    right: 7,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.55),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        '+${widget.post.altSources.length} 源',
                        style: const TextStyle(
                          color: Color(0xFF7DD3FC),
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),

                // Sleek Bottom Gradient with Source + Resolution + Frosted Heart Button
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(8, 16, 6, 6),
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.bottomCenter,
                        end: Alignment.topCenter,
                        colors: [
                          Colors.black.withValues(alpha: 0.72),
                          Colors.black.withValues(alpha: 0.18),
                          Colors.transparent,
                        ],
                      ),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                widget.post.source,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 10,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              if (widget.post.width > 0 &&
                                  widget.post.height > 0)
                                Text(
                                  '${widget.post.width}×${widget.post.height}',
                                  style: TextStyle(
                                    color: Colors.white.withValues(alpha: 0.65),
                                    fontSize: 9.5,
                                  ),
                                ),
                            ],
                          ),
                        ),
                        InkWell(
                          onTap: widget.onToggleFavorite,
                          borderRadius: BorderRadius.circular(16),
                          child: Container(
                            width: 28,
                            height: 28,
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.48),
                              shape: BoxShape.circle,
                            ),
                            child: Icon(
                              widget.isFavorite
                                  ? Icons.favorite_rounded
                                  : Icons.favorite_border_rounded,
                              size: 15,
                              color: widget.isFavorite
                                  ? AppColors.rose
                                  : Colors.white.withValues(alpha: 0.85),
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
        ),
      ),
    );
  }
}
