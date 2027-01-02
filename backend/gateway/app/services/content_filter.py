from __future__ import annotations

from pathlib import Path
from typing import Iterable, List, Optional, Sequence, Set, Tuple

from app.core.schemas import (
    AiFilterMode,
    ContentRating,
    OrientationFilter,
    SafetyMode,
    UnifiedPost,
)

# Code-level hard blacklist baseline (enabled by default; can be disabled via
# configuration or the runtime settings API).
_CODE_HARD_BLACKLIST: frozenset[str] = frozenset(
    {
        "loli",
        "lolicon",
        "shota",
        "shotacon",
        "cub",
        "toddlercon",
        "toddler",
        "infant",
        "baby",
        "child",
        "children",
        "underage",
        "preteen",
        "kindergarten",
        "cp",
        "pedophilia",
        "pedo",
        "child_porn",
        "young_girl",
        "young_boy",
        "bestiality",
        "zoophilia",
        "feral",
        "deepfake",
        "deepfakes",
        "real_life_deepfake",
        "celeb_fake",
        "nonconsensual_deepfake",
        "revenge_porn",
        "guro",
        "gore",
        "snuff",
        "necrophilia",
        "necro",
        "scat",
        "beheading",
        "decapitation",
        "dismemberment",
        "amputation_gore",
        "cannibalism",
        "torture",
        "rape",
        "noncon",
        "non-consensual",
        "ryona",
        "mutilation",
        "disembowelment",
    }
)

# Token-level stems checked against underscore-separated tag tokens (e.g. "cat_loli", "guro_art")
# Carefully avoids false positives like "lollipop" because token split yields ["lollipop"] != "loli".
_HARD_BLACKLIST_TOKEN_SEGMENTS: frozenset[str] = frozenset(
    {
        "loli",
        "lolicon",
        "shota",
        "shotacon",
        "cub",
        "toddlercon",
        "toddler",
        "underage",
        "pedophilia",
        "pedo",
        "bestiality",
        "zoophilia",
        "deepfake",
        "deepfakes",
        "guro",
        "gore",
        "snuff",
        "necrophilia",
        "scat",
        "beheading",
        "decapitation",
        "dismemberment",
        "cannibalism",
        "rape",
        "noncon",
        "ryona",
    }
)

# Secondary safety-net tags that should NEVER slip through SFW mode even if an upstream site mislabels rating
_SFW_DISALLOWED_TAGS: frozenset[str] = frozenset(
    {
        "nsfw",
        "r-18",
        "r18",
        "nude",
        "completely_nude",
        "sex",
        "uncensored",
        "pussy",
        "penis",
        "nipples",
        "cum",
        "hentai",
        "explicit",
        "vaginal",
        "anal",
        "fellatio",
        "paizuri",
    }
)

# Comprehensive AI-generated artwork tags across Danbooru, Gelbooru, Safebooru, Yande.re, Konachan, Xbooru, Rule34, e621
AI_GENERATED_TAGS: frozenset[str] = frozenset(
    {
        "ai-generated",
        "ai_generated",
        "ai-assisted",
        "ai_assisted",
        "ai_art",
        "ai-art",
        "ai_created",
        "generated_by_ai",
        "stable_diffusion",
        "novelai",
        "nai_diffusion",
        "midjourney",
        "niji_journey",
        "dall-e",
        "dall_e",
        "anything_v3",
        "sdxl",
        "civitai",
        "tensor.art",
        "bing_image_creator",
        "waifu_diffusion",
        "comfyui",
        "automatic1111",
    }
)


def is_ai_generated_post(post: UnifiedPost) -> bool:
    for raw in (*post.tags, *post.artists):
        nt = normalize_tag(raw)
        if nt in AI_GENERATED_TAGS:
            return True
        if nt.startswith("ai_generated") or nt.startswith("ai-generated"):
            return True
    return False


def normalize_tag(tag: str) -> str:
    return tag.strip().lower().replace(" ", "_")


def _load_hard_blacklist_from_file() -> frozenset[str]:
    file_path = Path(__file__).resolve().parents[1] / "db" / "hard_blacklist.txt"
    loaded: Set[str] = set(_CODE_HARD_BLACKLIST)
    if file_path.exists():
        for raw in file_path.read_text(encoding="utf-8").splitlines():
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            loaded.add(normalize_tag(line))
    return frozenset(loaded)


HARD_BLACKLIST: frozenset[str] = _load_hard_blacklist_from_file()

# Runtime enforcement switch. The gateway seeds this from
# Settings.hard_blacklist_enabled and updates it through PUT /api/v1/settings
# (persisted in SQLite app_settings).
_hard_blacklist_enabled: bool = True


def set_hard_blacklist_enabled(enabled: bool) -> None:
    global _hard_blacklist_enabled
    _hard_blacklist_enabled = bool(enabled)


def is_hard_blacklist_enabled() -> bool:
    return _hard_blacklist_enabled


def is_hard_blacklisted_tag(tag: str) -> bool:
    if not _hard_blacklist_enabled:
        return False
    norm = normalize_tag(tag)
    if not norm:
        return False
    if norm in HARD_BLACKLIST:
        return True
    segments = [seg for seg in norm.replace("-", "_").split("_") if seg]
    return any(seg in _HARD_BLACKLIST_TOKEN_SEGMENTS for seg in segments)


def contains_hard_blacklisted_tags(tags: Iterable[str]) -> bool:
    return any(is_hard_blacklisted_tag(t) for t in tags)


def sanitize_query_tags(
    include_tags: Sequence[str],
    exclude_tags: Sequence[str],
) -> Tuple[List[str], List[str], List[str]]:
    """Returns (clean_include, clean_exclude, rejected_hard_tags)."""
    clean_include: List[str] = []
    rejected: List[str] = []
    for t in include_tags:
        nt = normalize_tag(t)
        if not nt:
            continue
        if is_hard_blacklisted_tag(nt):
            rejected.append(nt)
        elif nt not in clean_include:
            clean_include.append(nt)

    clean_exclude: List[str] = []
    for t in exclude_tags:
        nt = normalize_tag(t)
        if nt and nt not in clean_exclude:
            clean_exclude.append(nt)

    return clean_include, clean_exclude, rejected


def parse_rating(raw: Optional[str], default: ContentRating = ContentRating.questionable) -> ContentRating:
    if not raw:
        return default
    val = str(raw).strip().lower()
    if val in ("g", "s", "safe", "general", "sfw"):
        return ContentRating.general
    if val in ("sensitive", "sketchy"):
        return ContentRating.sensitive
    if val in ("q", "questionable", "suggestive"):
        return ContentRating.questionable
    if val in ("e", "explicit", "nsfw", "r18", "r-18"):
        return ContentRating.explicit
    return default


def is_rating_allowed(
    rating: ContentRating,
    safety_mode: SafetyMode,
    requested_ratings: Sequence[ContentRating] = (),
) -> bool:
    # Physical isolation in SFW mode: ONLY general rating is permitted
    if safety_mode == SafetyMode.sfw:
        return rating == ContentRating.general
    if requested_ratings:
        return rating in requested_ratings
    return True


def matches_orientation(width: int, height: int, orientation: OrientationFilter) -> bool:
    if orientation == OrientationFilter.any or width <= 0 or height <= 0:
        return True
    ratio = width / float(height)
    if orientation == OrientationFilter.portrait:
        return ratio < 0.92
    if orientation == OrientationFilter.landscape:
        return ratio > 1.08
    if orientation == OrientationFilter.square:
        return 0.92 <= ratio <= 1.08
    return True


def filter_post(
    post: UnifiedPost,
    *,
    safety_mode: SafetyMode,
    soft_blocked_tags: Set[str],
    requested_ratings: Sequence[ContentRating] = (),
    exclude_tags: Sequence[str] = (),
    orientation: OrientationFilter = OrientationFilter.any,
    min_width: Optional[int] = None,
    min_height: Optional[int] = None,
    ai_filter: AiFilterMode = AiFilterMode.all,
) -> bool:
    normalized_tags = {normalize_tag(t) for t in post.tags if t}

    # 1. Hard blacklist (enabled by default, optional via settings)
    if contains_hard_blacklisted_tags(normalized_tags):
        return False

    # 2. 3-tier safety mode & rating isolation
    if not is_rating_allowed(post.rating, safety_mode, requested_ratings):
        return False

    # Extra defense-in-depth for SFW mode against mislabeled explicit posts
    if safety_mode == SafetyMode.sfw and (normalized_tags & _SFW_DISALLOWED_TAGS):
        return False

    # 3. AI-generated artwork filter (exclude / only / all)
    if ai_filter == AiFilterMode.exclude and is_ai_generated_post(post):
        return False
    if ai_filter == AiFilterMode.only and not is_ai_generated_post(post):
        return False

    # 4. User soft blacklist & per-query exclude tags
    blocked = {normalize_tag(t) for t in soft_blocked_tags if t}
    blocked.update(normalize_tag(t) for t in exclude_tags if t)
    if blocked and (normalized_tags & blocked):
        return False

    # 4. Resolution & orientation filters
    if min_width and post.width and post.width < min_width:
        return False
    if min_height and post.height and post.height < min_height:
        return False
    if not matches_orientation(post.width, post.height, orientation):
        return False

    return True
