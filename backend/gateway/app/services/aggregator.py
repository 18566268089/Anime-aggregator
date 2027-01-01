from __future__ import annotations

import asyncio
import random
import re
from typing import Dict, List, Optional, Set, Tuple
from urllib.parse import urlencode

from app.adapters.booru_client import BooruBridgeClient
from app.adapters.wallhaven_adapter import WallhavenAdapter
from app.core.config import Settings
from app.core.schemas import (
    ContentRating,
    SafetyMode,
    SearchRequest,
    SearchResponse,
    SearchWarning,
    SortOrder,
    UnifiedPost,
)
from app.core.security import sign_proxy_params
from app.db.sqlite import Database
from app.services.content_filter import (
    filter_post,
    normalize_tag,
    sanitize_query_tags,
)
from app.services.dedup import deduplicate_posts


RATING_META_RE = re.compile(r"^rating:(g|s|safe|general|sensitive|q|questionable|e|explicit)$", re.I)


def parse_freeform_query(
    query: str,
    include_tags: List[str],
    exclude_tags: List[str],
    ratings: List[ContentRating],
) -> Tuple[List[str], List[str], List[ContentRating]]:
    inc = list(include_tags)
    exc = list(exclude_tags)
    rats = list(ratings)

    for raw_token in (query or "").strip().split():
        tok = raw_token.strip()
        if not tok:
            continue
        m = RATING_META_RE.match(tok)
        if m:
            rv = m.group(1).lower()
            if rv in ("g", "s", "safe", "general"):
                rats.append(ContentRating.general)
            elif rv == "sensitive":
                rats.append(ContentRating.sensitive)
            elif rv in ("q", "questionable"):
                rats.append(ContentRating.questionable)
            elif rv in ("e", "explicit"):
                rats.append(ContentRating.explicit)
            continue

        if tok.startswith("-") and len(tok) > 1:
            exc.append(tok[1:])
        elif tok.startswith("+") and len(tok) > 1:
            inc.append(tok[1:])
        else:
            inc.append(tok)

    return inc, exc, list(dict.fromkeys(rats))


def apply_danbooru_two_tag_strategy(
    include_tags: List[str],
    exclude_tags: List[str],
    safety_mode: SafetyMode,
    has_credentials: bool,
) -> Tuple[List[str], List[str], List[str]]:
    """
    Danbooru free accounts allow at most 2 tags per query.
    Pick the 2 most selective tags (preferring character/specific tags over generic ones like 1girl/highres),
    and return (upstream_tags, post_filter_required_includes, post_filter_excludes).
    """
    generic_low_selectivity = {"1girl", "1boy", "solo", "highres", "absurdres", "anime", "wallpaper", "original"}

    # Sort so specific tags come first, preserving relative order among equals
    ranked_includes = sorted(
        include_tags,
        key=lambda t: (1 if t in generic_low_selectivity else 0, -len(t)),
    )

    if has_credentials:
        # Registered Danbooru accounts still have limits (up to 6 tags on Basic, 2 on Member);
        # keep upstream clean with up to 2 tags + safety rating if needed, and verify all in memory.
        max_tags = 2
    else:
        max_tags = 2

    upstream: List[str] = []
    if safety_mode == SafetyMode.sfw:
        # Reserve 1 slot for rating:general so Danbooru returns clean SFW posts
        if ranked_includes:
            upstream.append(ranked_includes[0])
        upstream.append("rating:general")
    else:
        upstream.extend(ranked_includes[:max_tags])

    upstream_set = set(upstream)
    remaining_includes = [t for t in include_tags if t not in upstream_set]
    return upstream, remaining_includes, list(exclude_tags)


class AggregatorService:
    def __init__(
        self,
        settings: Settings,
        db: Database,
        booru_client: BooruBridgeClient,
        wallhaven: WallhavenAdapter,
    ) -> None:
        self.settings = settings
        self.db = db
        self.booru_client = booru_client
        self.wallhaven = wallhaven

    def _make_proxy_url(self, raw_url: str, source: str, kind: str) -> str:
        sig = sign_proxy_params(
            url=raw_url,
            source=source,
            kind=kind,
            secret=self.settings.api_token,
        )
        qs = urlencode({"url": raw_url, "source": source, "kind": kind, "sig": sig})
        return f"/api/v1/proxy/image?{qs}"

    def _rewrite_post_urls(self, post: UnifiedPost) -> UnifiedPost:
        rewritten = post.model_copy(deep=True)
        rewritten.thumb_url = self._make_proxy_url(post.thumb_url, post.source, "thumb")
        rewritten.sample_url = self._make_proxy_url(post.sample_url, post.source, "sample")
        rewritten.original_url = self._make_proxy_url(post.original_url, post.source, "original")
        return rewritten

    async def _resolve_aliases(self, tags: List[str]) -> List[str]:
        resolved: List[str] = []
        for t in tags:
            mapped = await self.db.resolve_alias(t)
            resolved.append(mapped if mapped else t)
        return resolved

    async def _query_single_source(
        self,
        *,
        site_key: str,
        runtime_cfg: Dict,
        include_tags: List[str],
        exclude_tags: List[str],
        safety_mode: SafetyMode,
        page: int,
        per_source_limit: int,
    ) -> Tuple[str, List[UnifiedPost], Optional[str], Optional[SearchWarning]]:
        creds = runtime_cfg["credentials"]
        rate_limit_ms = runtime_cfg["rate_limit_ms"]
        timeout = self.settings.source_timeout_seconds

        try:
            if site_key == "wallhaven":
                posts, next_cursor = await asyncio.wait_for(
                    self.wallhaven.search(
                        include_tags=include_tags,
                        exclude_tags=exclude_tags,
                        page=page,
                        safety_mode=safety_mode,
                        credentials=creds,
                        timeout_seconds=timeout,
                    ),
                    timeout=timeout + 0.5,
                )
                return site_key, posts, next_cursor, None

            # Booru family via booru-bridge
            extra_required_includes: List[str] = []
            fetch_limit = per_source_limit

            if site_key == "danbooru":
                has_creds = bool(creds.get("username") and creds.get("api_key"))
                upstream_tags, extra_required_includes, _ = apply_danbooru_two_tag_strategy(
                    include_tags, exclude_tags, safety_mode, has_creds
                )
                # Fetch more posts when in-memory secondary tag filtering is needed
                if extra_required_includes or exclude_tags:
                    fetch_limit = 100
            else:
                upstream_tags = list(include_tags)
                if safety_mode == SafetyMode.sfw and site_key not in ("safebooru", "e621"):
                    # Gelbooru/Moebooru support rating:safe / rating:general
                    upstream_tags.append("rating:safe")
                for ex in exclude_tags[:5]:
                    upstream_tags.append(f"-{ex}")

            posts, next_cursor = await asyncio.wait_for(
                self.booru_client.search_site(
                    site=site_key,
                    tags=upstream_tags,
                    page=page,
                    limit=fetch_limit,
                    safety_mode=safety_mode,
                    credentials=creds,
                    rate_limit_ms=rate_limit_ms,
                    timeout_seconds=timeout,
                ),
                timeout=timeout + 0.8,
            )

            # Danbooru in-memory secondary filtering for remaining tags beyond 2-tag limit
            if extra_required_includes:
                req_set = {normalize_tag(t) for t in extra_required_includes}
                posts = [
                    p
                    for p in posts
                    if req_set.issubset({normalize_tag(t) for t in p.tags})
                ]

            return site_key, posts, next_cursor, None

        except asyncio.TimeoutError:
            return (
                site_key,
                [],
                None,
                SearchWarning(
                    source=site_key,
                    code="timeout",
                    message=f"{site_key} timed out after {timeout:.1f}s",
                ),
            )
        except Exception as exc:
            return (
                site_key,
                [],
                None,
                SearchWarning(
                    source=site_key,
                    code="upstream_error",
                    message=f"{site_key}: {exc}",
                ),
            )

    async def search(self, req: SearchRequest) -> SearchResponse:
        global_safety = await self.db.get_safety_mode()
        # Use requested safety mode if provided, otherwise persisted global mode
        safety_mode = req.safety_mode or global_safety

        raw_inc, raw_exc, requested_ratings = parse_freeform_query(
            req.query, req.include_tags, req.exclude_tags, req.ratings
        )
        # Resolve Chinese/Japanese aliases to standard Booru English tags
        resolved_inc = await self._resolve_aliases(raw_inc)
        resolved_exc = await self._resolve_aliases(raw_exc)

        clean_inc, clean_exc, rejected_hard = sanitize_query_tags(resolved_inc, resolved_exc)
        warnings: List[SearchWarning] = []

        if rejected_hard:
            warnings.append(
                SearchWarning(
                    source="safety_guard",
                    code="hard_blacklist_rejected",
                    message="Blocked prohibited query tags by immutable global safety policy.",
                )
            )
            # If user ONLY queried hard-blacklisted tags, return empty immediately
            if not clean_inc:
                return SearchResponse(
                    items=[],
                    next_cursors={},
                    warnings=warnings,
                    applied_safety_mode=safety_mode,
                )

        site_map = await self.db.get_site_runtime_map()
        requested_sources = req.sources if req.sources else [
            k for k, v in site_map.items() if v["enabled"]
        ]

        active_sources: List[str] = []
        for sk in requested_sources:
            cfg = site_map.get(sk)
            if not cfg:
                continue
            meta = cfg["meta"]
            if safety_mode == SafetyMode.sfw and meta.nsfw_only:
                # Physical isolation: never hit pure-NSFW sites in SFW mode
                continue
            active_sources.append(sk)

        if not active_sources:
            warnings.append(
                SearchWarning(
                    source="aggregator",
                    code="no_active_sources",
                    message="No eligible sources enabled for current safety mode.",
                )
            )
            return SearchResponse(
                items=[],
                next_cursors={},
                warnings=warnings,
                applied_safety_mode=safety_mode,
            )

        per_source_limit = max(15, min(60, req.limit))
        tasks = []
        for sk in active_sources:
            page_str = req.cursors.get(sk, "1")
            try:
                page = max(1, int(page_str))
            except ValueError:
                page = 1
            tasks.append(
                self._query_single_source(
                    site_key=sk,
                    runtime_cfg=site_map[sk],
                    include_tags=clean_inc,
                    exclude_tags=clean_exc,
                    safety_mode=safety_mode,
                    page=page,
                    per_source_limit=per_source_limit,
                )
            )

        results = await asyncio.gather(*tasks, return_exceptions=True)

        soft_blocked: Set[str] = set(await self.db.get_soft_blocked_tags())
        raw_posts: List[UnifiedPost] = []
        next_cursors: Dict[str, str] = {}

        for res in results:
            if isinstance(res, Exception):
                warnings.append(
                    SearchWarning(source="aggregator", code="internal_error", message=str(res))
                )
                continue
            sk, posts, nxt, warn = res
            if warn:
                warnings.append(warn)
            if nxt:
                next_cursors[sk] = nxt
            raw_posts.extend(posts)

        # Enforce immutable hard blacklist + 3-tier safety isolation + user soft filters
        filtered_posts: List[UnifiedPost] = []
        filtered_out = 0
        for p in raw_posts:
            if filter_post(
                p,
                safety_mode=safety_mode,
                soft_blocked_tags=soft_blocked,
                requested_ratings=requested_ratings,
                exclude_tags=clean_exc,
                orientation=req.orientation,
                min_width=req.min_width,
                min_height=req.min_height,
            ):
                filtered_posts.append(p)
            else:
                filtered_out += 1

        total_before_dedup = len(filtered_posts)
        deduped_posts, deduped_count = deduplicate_posts(filtered_posts)

        # Sorting & multi-source balanced interleaving
        if req.sort == SortOrder.score:
            deduped_posts.sort(key=lambda p: (p.score, p.created_at), reverse=True)
        elif req.sort == SortOrder.random:
            random.shuffle(deduped_posts)
        else:
            # Sort each source newest-first, then round-robin interleave so every responsive site is represented
            buckets: Dict[str, List[UnifiedPost]] = {}
            for p in deduped_posts:
                buckets.setdefault(p.source, []).append(p)
            for b in buckets.values():
                b.sort(key=lambda p: p.created_at, reverse=True)
            interleaved: List[UnifiedPost] = []
            keys = sorted(buckets.keys(), key=lambda k: buckets[k][0].created_at, reverse=True)
            idx = 0
            while len(interleaved) < len(deduped_posts):
                added_any = False
                for k in keys:
                    if idx < len(buckets[k]):
                        interleaved.append(buckets[k][idx])
                        added_any = True
                if not added_any:
                    break
                idx += 1
            deduped_posts = interleaved

        # Limit total response size & rewrite all image URLs to local signed proxy endpoints
        sliced = deduped_posts[: req.limit]
        proxied_items = [self._rewrite_post_urls(p) for p in sliced]

        return SearchResponse(
            items=proxied_items,
            next_cursors=next_cursors,
            warnings=warnings,
            applied_safety_mode=safety_mode,
            total_before_dedup=total_before_dedup,
            deduped_count=deduped_count,
            filtered_out_count=filtered_out,
        )
