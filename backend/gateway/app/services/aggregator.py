from __future__ import annotations

import asyncio
import json
import random
import re
import time
from typing import Dict, List, Optional, Set, Tuple
from urllib.parse import urlencode

import httpx

from app.adapters.booru_client import BooruBridgeClient
from app.adapters.pixiv_adapter import PixivAdapter
from app.adapters.wallhaven_adapter import WallhavenAdapter
from app.core.config import Settings
from app.core.schemas import (
    AiFilterMode,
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
from app.services.image_proxy import ImageProxyService


RATING_META_RE = re.compile(r"^rating:(g|s|safe|general|sensitive|q|questionable|e|explicit)$", re.I)
STRAY_PUNCT_RE = re.compile(r"^[\s:：,，。、;；!！?？\"'“”‘’#]+|[\s:：,，。、;；!！?？\"'“”‘’#]+$")
PAREN_SUFFIX_RE = re.compile(r"_\([^)]+\)$")


def clean_query_token(raw: str) -> str:
    return STRAY_PUNCT_RE.sub("", (raw or "").strip())


def strip_tag_paren_suffix(tag: str) -> str:
    return PAREN_SUFFIX_RE.sub("", tag)


def parse_freeform_query(
    query: str,
    include_tags: List[str],
    exclude_tags: List[str],
    ratings: List[ContentRating],
) -> Tuple[List[str], List[str], List[ContentRating]]:
    inc = [t for t in (clean_query_token(x) for x in include_tags) if t]
    exc = [t for t in (clean_query_token(x) for x in exclude_tags) if t]
    rats = list(ratings)

    # Split by whitespace OR Chinese/English commas/semicolons
    for raw_token in re.split(r"[\s,，、;；]+", (query or "").strip()):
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
            cleaned = clean_query_token(tok[1:])
            if cleaned:
                exc.append(cleaned)
        elif tok.startswith("+") and len(tok) > 1:
            cleaned = clean_query_token(tok[1:])
            if cleaned:
                inc.append(cleaned)
        else:
            cleaned = clean_query_token(tok)
            if cleaned:
                inc.append(cleaned)

    return inc, exc, list(dict.fromkeys(rats))


def _upstream_rating_tag(
    site_key: str,
    safety_mode: SafetyMode,
    requested_ratings: List[ContentRating],
) -> Optional[str]:
    """Computes an upstream Booru rating filter tag so adult/SFW queries return relevant posts immediately."""
    if safety_mode == SafetyMode.sfw:
        if site_key == "danbooru":
            return "rating:general"
        if site_key not in ("safebooru", "e621"):
            return "rating:safe"
        return None

    if not requested_ratings:
        return None

    rset = set(requested_ratings)
    if rset == {ContentRating.explicit}:
        return "rating:explicit"
    if rset == {ContentRating.questionable} or rset == {ContentRating.sensitive, ContentRating.questionable}:
        return "rating:questionable"
    if rset == {ContentRating.general}:
        return "rating:general" if site_key == "danbooru" else "rating:safe"
    if ContentRating.general not in rset and site_key != "safebooru":
        # User wants adult/non-general content (e.g., questionable + explicit)
        return "-rating:general" if site_key == "danbooru" else "-rating:safe"
    return None


def apply_danbooru_two_tag_strategy(
    include_tags: List[str],
    exclude_tags: List[str],
    safety_mode: SafetyMode,
    has_credentials: bool,
    rating_tag: Optional[str] = None,
) -> Tuple[List[str], List[str], List[str]]:
    """
    Danbooru free accounts allow at most 2 tags per query.
    Pick the 2 most selective tags, reserving 1 slot for rating tag when requested,
    and return (upstream_tags, post_filter_required_includes, post_filter_excludes).
    """
    generic_low_selectivity = {"1girl", "1boy", "solo", "highres", "absurdres", "anime", "wallpaper", "original"}
    ranked_includes = sorted(
        include_tags,
        key=lambda t: (1 if t in generic_low_selectivity else 0, -len(t)),
    )

    effective_rating = "rating:general" if safety_mode == SafetyMode.sfw else rating_tag
    upstream: List[str] = []
    if effective_rating:
        if ranked_includes:
            upstream.append(ranked_includes[0])
        upstream.append(effective_rating)
    else:
        upstream.extend(ranked_includes[:2])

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
        image_proxy: Optional[ImageProxyService] = None,
        pixiv: Optional[PixivAdapter] = None,
    ) -> None:
        self.settings = settings
        self.db = db
        self.booru_client = booru_client
        self.wallhaven = wallhaven
        self.image_proxy = image_proxy
        self.pixiv = pixiv

        # Short circuit breaker: skip sites that recently returned 401/403 so they don't stall every search
        self._cooldown_until: Dict[str, Tuple[float, str]] = {}
        self._cooldown_seconds = 180.0

        # Short-lived in-memory search cache (TTL 45s) for snappy back/forward & repeat queries
        self._search_cache: Dict[str, Tuple[float, SearchResponse]] = {}
        self._search_cache_ttl = 45.0

    def invalidate_caches(self) -> None:
        self._cooldown_until.clear()
        self._search_cache.clear()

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

    async def _translate_non_ascii_to_tag(self, term: str) -> Optional[str]:
        """Auto-translates unknown Chinese/Japanese query terms to English Booru tags and caches them in SQLite."""
        # Detect Japanese kana vs Chinese
        has_kana = any("\u3040" <= ch <= "\u30ff" for ch in term)
        src_lang = "ja" if has_kana else "zh-CN"
        translated: str = ""

        async with httpx.AsyncClient(
            proxy=self.settings.effective_proxy,
            timeout=httpx.Timeout(4.0, connect=2.5),
            headers={"User-Agent": "AnimeAggregator/2.0"},
        ) as client:
            # Provider 1: MyMemory (reliable over shared VPN nodes, no 429)
            try:
                resp = await client.get(
                    "https://api.mymemory.translated.net/get",
                    params={"q": term, "langpair": f"{src_lang}|en"},
                )
                if resp.status_code == 200:
                    candidate = (
                        (resp.json() or {})
                        .get("responseData", {})
                        .get("translatedText", "")
                        .strip()
                    )
                    if candidate and candidate.isascii() and "MYMEMORY WARNING" not in candidate.upper():
                        translated = candidate
            except Exception:
                pass

            # Provider 2: Google Translate public gtx endpoint fallback
            if not translated:
                try:
                    resp = await client.get(
                        "https://translate.googleapis.com/translate_a/single",
                        params={
                            "client": "gtx",
                            "sl": "auto",
                            "tl": "en",
                            "dt": "t",
                            "q": term,
                        },
                    )
                    if resp.status_code == 200:
                        payload = resp.json()
                        candidate = "".join(
                            seg[0] for seg in (payload[0] or []) if seg and seg[0]
                        ).strip()
                        if candidate and candidate.isascii():
                            translated = candidate
                except Exception:
                    pass

        if not translated:
            return None

        # Strip leading English articles ("the ", "a ", "an ") before building Booru slug
        cleaned_en = re.sub(r"^(the|a|an)\s+", "", translated.strip(), flags=re.IGNORECASE)
        slug = re.sub(r"[^a-zA-Z0-9]+", "_", cleaned_en.lower()).strip("_")
        if not slug:
            return None

        # Resolve exact popular Booru tag via autocomplete if available
        try:
            ac = await self.booru_client.autocomplete(slug, limit=3)
            if ac and ac[0].tag:
                slug = ac[0].tag
        except Exception:
            pass

        await self.db.save_tag_alias(term, slug)
        return slug

    async def _resolve_aliases(self, tags: List[str]) -> Tuple[List[str], bool]:
        resolved: List[str] = []
        changed = False
        for t in tags:
            cleaned = clean_query_token(t)
            if not cleaned:
                continue
            if cleaned != t:
                changed = True
            # 1. Unspaced Chinese compound split (e.g. "初音白丝")
            compound = await self.db.resolve_compound_aliases(cleaned)
            if compound:
                for ctag in compound:
                    if ctag not in resolved:
                        resolved.append(ctag)
                changed = True
                continue
            # 2. Local dictionary (exact / prefix / substring)
            mapped = await self.db.resolve_alias(cleaned)
            if mapped:
                if mapped not in resolved:
                    resolved.append(mapped)
                if mapped != cleaned.lower():
                    changed = True
                continue
            # 3. Auto-translate unknown non-ASCII (Chinese/Japanese) query term -> English Booru tag
            if not cleaned.isascii():
                translated_tag = await self._translate_non_ascii_to_tag(cleaned)
                if translated_tag:
                    if translated_tag not in resolved:
                        resolved.append(translated_tag)
                    changed = True
                    continue
            if cleaned not in resolved:
                resolved.append(cleaned)
        return resolved, changed

    async def _query_single_source(
        self,
        *,
        site_key: str,
        runtime_cfg: Dict,
        include_tags: List[str],
        exclude_tags: List[str],
        safety_mode: SafetyMode,
        requested_ratings: List[ContentRating],
        ai_filter: AiFilterMode,
        page: int,
        per_source_limit: int,
    ) -> Tuple[str, List[UnifiedPost], Optional[str], Optional[SearchWarning]]:
        now = time.time()
        cd = self._cooldown_until.get(site_key)
        if cd and now < cd[0]:
            return (
                site_key,
                [],
                None,
                SearchWarning(
                    source=site_key,
                    code="cooldown",
                    message=cd[1],
                ),
            )

        creds = runtime_cfg["credentials"]
        rate_limit_ms = min(runtime_cfg["rate_limit_ms"], 350)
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
                        requested_ratings=requested_ratings,
                        ai_filter=ai_filter,
                    ),
                    timeout=timeout + 0.5,
                )
                return site_key, posts, next_cursor, None

            if site_key == "pixiv":
                if self.pixiv is None:
                    return site_key, [], None, None
                posts, next_cursor = await asyncio.wait_for(
                    self.pixiv.search(
                        include_tags=include_tags,
                        exclude_tags=exclude_tags,
                        page=page,
                        safety_mode=safety_mode,
                        credentials=creds,
                        timeout_seconds=max(timeout, 4.5),
                        ai_filter=ai_filter,
                    ),
                    timeout=max(timeout, 4.5) + 0.8,
                )
                return site_key, posts, next_cursor, None

            rating_tag = _upstream_rating_tag(site_key, safety_mode, requested_ratings)
            extra_required_includes: List[str] = []
            fetch_limit = per_source_limit

            if site_key == "danbooru":
                has_creds = bool(creds.get("username") and creds.get("api_key"))
                upstream_tags, extra_required_includes, _ = apply_danbooru_two_tag_strategy(
                    include_tags, exclude_tags, safety_mode, has_creds, rating_tag=rating_tag
                )
                if extra_required_includes or exclude_tags:
                    fetch_limit = 100
            else:
                upstream_tags = list(include_tags)
                if rating_tag:
                    upstream_tags.append(rating_tag)
                if ai_filter == AiFilterMode.only:
                    ai_tag = "ai_generated" if site_key in ("gelbooru", "rule34", "safebooru", "xbooru") else "ai-generated"
                    if ai_tag not in upstream_tags:
                        upstream_tags.append(ai_tag)
                elif ai_filter == AiFilterMode.exclude:
                    upstream_tags.append("-ai-generated")
                    upstream_tags.append("-ai_generated")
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
                timeout=timeout + 0.7,
            )

            # Cross-site compatibility fallback: if tag with _(series) suffix returns empty on
            # Moebooru/Gelbooru sites (e.g. hu_tao_(genshin_impact)), retry with base name (hu_tao).
            if not posts and site_key in ("yandere", "konachan", "xbooru", "safebooru", "gelbooru", "rule34"):
                simplified = [strip_tag_paren_suffix(t) for t in upstream_tags]
                if simplified != upstream_tags:
                    posts, next_cursor = await asyncio.wait_for(
                        self.booru_client.search_site(
                            site=site_key,
                            tags=simplified,
                            page=page,
                            limit=fetch_limit,
                            safety_mode=safety_mode,
                            credentials=creds,
                            rate_limit_ms=rate_limit_ms,
                            timeout_seconds=timeout,
                        ),
                        timeout=timeout + 0.7,
                    )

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
            msg = str(exc)
            # Engage short cooldown for auth/Cloudflare rejections so future searches stay fast
            if "401" in msg or "403" in msg:
                self._cooldown_until[site_key] = (
                    time.time() + self._cooldown_seconds,
                    f"{site_key} 需要凭据或受风控限制（已暂停 3 分钟以加速检索）",
                )
            return (
                site_key,
                [],
                None,
                SearchWarning(
                    source=site_key,
                    code="upstream_error",
                    message=f"{site_key}: {msg}",
                ),
            )

    async def search(self, req: SearchRequest) -> SearchResponse:
        global_safety = await self.db.get_safety_mode()
        safety_mode = req.safety_mode or global_safety

        # Cache lookup for non-random repeat queries
        cache_key = ""
        if req.sort != SortOrder.random:
            cache_key = json.dumps(
                {
                    "m": safety_mode.value,
                    "q": req.query,
                    "i": req.include_tags,
                    "e": req.exclude_tags,
                    "s": req.sources,
                    "r": [r.value for r in req.ratings],
                    "o": req.orientation.value,
                    "w": req.min_width,
                    "h": req.min_height,
                    "so": req.sort.value,
                    "ai": req.ai_filter.value,
                    "l": req.limit,
                    "c": req.cursors,
                },
                sort_keys=True,
            )
            cached = self._search_cache.get(cache_key)
            if cached and time.time() < cached[0]:
                return cached[1]

        raw_inc, raw_exc, requested_ratings = parse_freeform_query(
            req.query, req.include_tags, req.exclude_tags, req.ratings
        )
        resolved_inc, inc_changed = await self._resolve_aliases(raw_inc)
        resolved_exc, _ = await self._resolve_aliases(raw_exc)

        clean_inc, clean_exc, rejected_hard = sanitize_query_tags(resolved_inc, resolved_exc)
        warnings: List[SearchWarning] = []
        auto_note: Optional[str] = None
        if inc_changed and clean_inc:
            auto_note = f"已自动匹配标准标签：{' '.join(clean_inc)}"

        if rejected_hard:
            warnings.append(
                SearchWarning(
                    source="safety_guard",
                    code="hard_blacklist_rejected",
                    message="Blocked prohibited query tags by immutable global safety policy.",
                )
            )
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

        only_non_general_requested = bool(requested_ratings) and (
            ContentRating.general not in requested_ratings
        )
        only_explicit_requested = set(requested_ratings) == {ContentRating.explicit}

        active_sources: List[str] = []
        for sk in requested_sources:
            # Dedicated adapters: `x` feeds Artists Tab, `ehentai` feeds Galleries Tab
            if sk in ("x", "ehentai"):
                continue
            cfg = site_map.get(sk)
            if not cfg:
                continue
            meta = cfg["meta"]
            if (
                sk == "pixiv"
                and only_explicit_requested
                and not (cfg["credentials"].get("refresh_token") or self.settings.pixiv_refresh_token)
            ):
                warnings.append(
                    SearchWarning(
                        source="pixiv",
                        code="pixiv_r18_requires_token",
                        message="Pixiv 免登通道仅返回公开全年龄作品；如需检索隐私/R-18 请在设置填入 Pixiv refresh_token。",
                    )
                )
                continue
            if safety_mode == SafetyMode.sfw and meta.nsfw_only:
                continue
            if safety_mode != SafetyMode.sfw and only_non_general_requested and sk == "safebooru":
                continue
            if (
                safety_mode != SafetyMode.sfw
                and only_explicit_requested
                and sk == "wallhaven"
                and not cfg["credentials"].get("api_key")
            ):
                continue
            active_sources.append(sk)

        if not active_sources:
            warnings.append(
                SearchWarning(
                    source="aggregator",
                    code="no_active_sources",
                    message="No eligible sources enabled for current safety mode and rating filter.",
                )
            )
            return SearchResponse(
                items=[],
                next_cursors={},
                warnings=warnings,
                applied_safety_mode=safety_mode,
            )

        per_source_limit = max(15, min(50, req.limit))

        async def _fanout(inc_list: List[str]):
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
                        include_tags=inc_list,
                        exclude_tags=clean_exc,
                        safety_mode=safety_mode,
                        requested_ratings=requested_ratings,
                        ai_filter=req.ai_filter,
                        page=page,
                        per_source_limit=per_source_limit,
                    )
                )
            return await asyncio.gather(*tasks, return_exceptions=True)

        results = await _fanout(clean_inc)

        soft_blocked: Set[str] = set(await self.db.get_soft_blocked_tags())

        def _collect(res_list):
            collected_posts: List[UnifiedPost] = []
            collected_cursors: Dict[str, str] = {}
            collected_warns: List[SearchWarning] = []
            for res in res_list:
                if isinstance(res, Exception):
                    collected_warns.append(
                        SearchWarning(source="aggregator", code="internal_error", message=str(res))
                    )
                    continue
                sk, posts, nxt, warn = res
                if warn:
                    collected_warns.append(warn)
                if nxt:
                    collected_cursors[sk] = nxt
                collected_posts.extend(posts)
            filt: List[UnifiedPost] = []
            fout = 0
            for p in collected_posts:
                if filter_post(
                    p,
                    safety_mode=safety_mode,
                    soft_blocked_tags=soft_blocked,
                    requested_ratings=requested_ratings,
                    exclude_tags=clean_exc,
                    orientation=req.orientation,
                    min_width=req.min_width,
                    min_height=req.min_height,
                    ai_filter=req.ai_filter,
                ):
                    filt.append(p)
                else:
                    fout += 1
            return filt, fout, collected_cursors, collected_warns

        filtered_posts, filtered_out, next_cursors, run_warns = _collect(results)

        # Smart Zero-Result Fallback #1: Merge multi-word English phrase into underscore tag (e.g. "hatsune miku" -> "hatsune_miku")
        if not filtered_posts and len(clean_inc) >= 2 and all(t.isascii() for t in clean_inc):
            merged_tag = "_".join(clean_inc)
            fb_results = await _fanout([merged_tag])
            fb_posts, fb_out, fb_cursors, fb_warns = _collect(fb_results)
            if fb_posts:
                clean_inc = [merged_tag]
                filtered_posts, filtered_out, next_cursors, run_warns = fb_posts, fb_out, fb_cursors, fb_warns
                auto_note = f"已自动合并英文短语标签：{merged_tag}"

        # Smart Zero-Result Fallback #2: Autocomplete / wildcard resolution for single ASCII keyword (e.g. "ganyu" -> "ganyu_(genshin_impact)")
        if not filtered_posts and len(clean_inc) == 1 and clean_inc[0].isascii() and "*" not in clean_inc[0]:
            term = clean_inc[0]
            ac_suggestions = await self.booru_client.autocomplete(term, limit=5)
            candidate_tag: Optional[str] = None
            for s in ac_suggestions:
                if s.tag and s.tag != term:
                    candidate_tag = s.tag
                    break
            fallback_tags = [candidate_tag] if candidate_tag else [f"*{term}*"]
            fb_results = await _fanout(fallback_tags)
            fb_posts, fb_out, fb_cursors, fb_warns = _collect(fb_results)
            if fb_posts:
                clean_inc = fallback_tags
                filtered_posts, filtered_out, next_cursors, run_warns = fb_posts, fb_out, fb_cursors, fb_warns
                auto_note = f"精确词无结果，已自动模糊匹配：{fallback_tags[0]}"

        warnings.extend(run_warns)

        # Attach cached visual pHashes so Tier-2 perceptual deduplication catches cross-site duplicates
        if self.image_proxy is not None:
            for p in filtered_posts:
                if not p.phash:
                    cached_phash = self.image_proxy.get_cached_phash(p.thumb_url)
                    if cached_phash:
                        p.phash = cached_phash

        total_before_dedup = len(filtered_posts)
        deduped_posts, deduped_count = deduplicate_posts(filtered_posts)

        if req.sort == SortOrder.score:
            deduped_posts.sort(key=lambda p: (p.score, p.created_at), reverse=True)
        elif req.sort == SortOrder.random:
            random.shuffle(deduped_posts)
        else:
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

        sliced = deduped_posts[: req.limit]

        # Pre-warm top 12 thumbnails in background immediately so phone fetches hit RAM/Disk cache!
        if self.image_proxy is not None and sliced:
            self.image_proxy.schedule_prewarm(
                [(p.thumb_url, p.source) for p in sliced],
                limit=12,
            )

        proxied_items = [self._rewrite_post_urls(p) for p in sliced]
        response = SearchResponse(
            items=proxied_items,
            next_cursors=next_cursors,
            warnings=warnings,
            applied_safety_mode=safety_mode,
            total_before_dedup=total_before_dedup,
            deduped_count=deduped_count,
            filtered_out_count=filtered_out,
            resolved_tags=clean_inc,
            auto_corrected_note=auto_note,
        )

        if cache_key and proxied_items:
            if len(self._search_cache) > 64:
                self._search_cache.clear()
            self._search_cache[cache_key] = (time.time() + self._search_cache_ttl, response)

        return response
