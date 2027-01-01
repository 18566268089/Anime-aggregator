from __future__ import annotations

from typing import Dict, List, Optional, Tuple

from app.core.schemas import AltSource, UnifiedPost


def _quality_rank(post: UnifiedPost) -> Tuple[int, int, int]:
    """Higher tuple wins as primary card: pixel area, tag richness, score."""
    pixels = max(0, post.width) * max(0, post.height)
    return (pixels, len(post.tags), post.score)


def hamming_distance_hex(h1: Optional[str], h2: Optional[str]) -> Optional[int]:
    """64-bit hex pHash Hamming distance helper (Phase 3 cross-site perceptual dedup)."""
    if not h1 or not h2:
        return None
    try:
        return (int(h1, 16) ^ int(h2, 16)).bit_count()
    except ValueError:
        return None


def deduplicate_posts(posts: List[UnifiedPost], phash_threshold: int = 5) -> Tuple[List[UnifiedPost], int]:
    """
    Two-tier deduplication:
      1. Exact MD5 match across sources -> keep highest-res/richest-tag entry as primary,
         append duplicates to alt_sources and merge union of tags/artists.
      2. Optional pHash match (Hamming distance <= phash_threshold) when both posts carry phash.
    Returns (deduped_posts, duplicates_merged_count).
    """
    md5_index: Dict[str, int] = {}
    uid_seen: set[str] = set()
    kept: List[UnifiedPost] = []
    merged_count = 0

    def merge_into(primary_idx: int, incoming: UnifiedPost) -> None:
        nonlocal merged_count
        merged_count += 1
        current = kept[primary_idx]

        # Decide which one is better as primary
        if _quality_rank(incoming) > _quality_rank(current):
            winner, loser = incoming.model_copy(deep=True), current
        else:
            winner, loser = current, incoming

        # Preserve existing alt_sources from both
        alt_urls = {a.post_url for a in winner.alt_sources}
        alt_urls.add(winner.post_url)

        for existing_alt in loser.alt_sources:
            if existing_alt.post_url not in alt_urls:
                winner.alt_sources.append(existing_alt)
                alt_urls.add(existing_alt.post_url)

        if loser.post_url not in alt_urls:
            winner.alt_sources.append(
                AltSource(
                    source=loser.source,
                    post_url=loser.post_url,
                    original_url=loser.original_url,
                )
            )
            alt_urls.add(loser.post_url)

        # Merge tags & artists while keeping order
        existing_tags = set(winner.tags)
        for t in loser.tags:
            if t not in existing_tags:
                winner.tags.append(t)
                existing_tags.add(t)

        existing_artists = set(winner.artists)
        for a in loser.artists:
            if a not in existing_artists:
                winner.artists.append(a)
                existing_artists.add(a)

        kept[primary_idx] = winner

    for post in posts:
        if post.uid in uid_seen:
            merged_count += 1
            continue
        uid_seen.add(post.uid)

        md5_key = post.md5.strip().lower() if post.md5 else None
        if md5_key and md5_key in md5_index:
            merge_into(md5_index[md5_key], post)
            continue

        # Tier 2: pHash check if available
        matched_idx: Optional[int] = None
        if post.phash:
            for idx, existing in enumerate(kept):
                dist = hamming_distance_hex(post.phash, existing.phash)
                if dist is not None and dist <= phash_threshold:
                    matched_idx = idx
                    break
        if matched_idx is not None:
            merge_into(matched_idx, post)
            continue

        new_idx = len(kept)
        kept.append(post.model_copy(deep=True))
        if md5_key:
            md5_index[md5_key] = new_idx

    return kept, merged_count
