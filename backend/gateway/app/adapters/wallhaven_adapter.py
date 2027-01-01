from __future__ import annotations

from datetime import datetime, timezone
from typing import Dict, List, Optional, Tuple

import httpx

from app.core.config import Settings
from app.core.schemas import AiFilterMode, ContentRating, SafetyMode, UnifiedPost


class WallhavenAdapter:
    """Wallhaven REST API v1 adapter (converts underscore booru tags to space tokens)."""

    BASE_URL = "https://wallhaven.cc/api/v1/search"

    def __init__(self, settings: Settings) -> None:
        self.settings = settings
        proxy = settings.effective_proxy
        self._client = httpx.AsyncClient(
            proxy=proxy,
            timeout=httpx.Timeout(settings.source_timeout_seconds, connect=2.5),
            headers={
                "User-Agent": "AnimeAggregator/0.1 (Windows; SelfHosted)",
                "Accept": "application/json",
            },
        )

    async def close(self) -> None:
        await self._client.aclose()

    @staticmethod
    def _purity_mask(
        safety_mode: SafetyMode,
        has_api_key: bool,
        requested_ratings: Optional[List[ContentRating]] = None,
    ) -> str:
        # Bitmask: SFW | Sketchy | NSFW
        if safety_mode == SafetyMode.sfw:
            return "100"
        if requested_ratings:
            want_sfw = ContentRating.general in requested_ratings
            want_sketchy = (
                ContentRating.sensitive in requested_ratings
                or ContentRating.questionable in requested_ratings
            )
            want_nsfw = ContentRating.explicit in requested_ratings and has_api_key
            mask = f"{'1' if want_sfw else '0'}{'1' if want_sketchy else '0'}{'1' if want_nsfw else '0'}"
            if mask != "000":
                return mask
        if has_api_key:
            return "111"
        return "110"

    @staticmethod
    def _map_purity(purity: str) -> ContentRating:
        p = (purity or "").lower()
        if p == "sfw":
            return ContentRating.general
        if p == "sketchy":
            return ContentRating.questionable
        if p == "nsfw":
            return ContentRating.explicit
        return ContentRating.questionable

    async def search(
        self,
        *,
        include_tags: List[str],
        exclude_tags: List[str],
        page: int,
        safety_mode: SafetyMode,
        credentials: Dict[str, str],
        timeout_seconds: float,
        requested_ratings: Optional[List[ContentRating]] = None,
        ai_filter: AiFilterMode = AiFilterMode.all,
    ) -> Tuple[List[UnifiedPost], Optional[str]]:
        if ai_filter == AiFilterMode.only:
            # Wallhaven search API does not offer an AI-only filter mode
            return [], None
        api_key = (credentials.get("api_key") or "").strip()
        # Wallhaven uses space-separated natural words; convert underscores to spaces
        q_parts: List[str] = []
        for t in include_tags:
            token = t.replace("_", " ").strip()
            if token:
                q_parts.append(f"+{token}" if " " not in token else f'+"{token}"')
        for t in exclude_tags:
            token = t.replace("_", " ").strip()
            if token:
                q_parts.append(f"-{token}" if " " not in token else f'-"{token}"')

        params: Dict[str, str] = {
            "categories": "010",  # Anime category focus
            "purity": self._purity_mask(safety_mode, bool(api_key), requested_ratings),
            "ai_art_filter": "1" if ai_filter == AiFilterMode.exclude else "0",
            "sorting": "date_added",
            "order": "desc",
            "page": str(max(1, page)),
        }
        if q_parts:
            params["q"] = " ".join(q_parts)
        if api_key:
            params["apikey"] = api_key

        resp = await self._client.get(self.BASE_URL, params=params, timeout=timeout_seconds)
        resp.raise_for_status()
        payload = resp.json()
        items = payload.get("data") or []
        meta = payload.get("meta") or {}

        posts: List[UnifiedPost] = []
        for item in items:
            wid = str(item.get("id") or "")
            original_url = item.get("path") or ""
            if not wid or not original_url:
                continue
            thumbs = item.get("thumbs") or {}
            thumb_url = thumbs.get("large") or thumbs.get("original") or thumbs.get("small") or original_url
            created_str = item.get("created_at")
            try:
                created_at = (
                    datetime.strptime(created_str, "%Y-%m-%d %H:%M:%S").replace(tzinfo=timezone.utc)
                    if created_str
                    else datetime.now(timezone.utc)
                )
            except ValueError:
                created_at = datetime.now(timezone.utc)

            file_type = str(item.get("file_type") or "image/jpeg")
            ext = "png" if "png" in file_type else ("webp" if "webp" in file_type else "jpg")
            purity = str(item.get("purity") or "sfw")

            # Wallhaven search endpoint doesn't return full tag list; attach base tags + queried include_tags
            tags = ["wallpaper", "anime", f"purity:{purity}"]
            for inc in include_tags:
                if inc not in tags:
                    tags.append(inc)

            posts.append(
                UnifiedPost(
                    uid=f"wallhaven:{wid}",
                    source="wallhaven",
                    native_id=wid,
                    post_url=item.get("url") or f"https://wallhaven.cc/w/{wid}",
                    rating=self._map_purity(purity),
                    width=int(item.get("dimension_x") or 0),
                    height=int(item.get("dimension_y") or 0),
                    file_ext=ext,
                    md5=None,
                    thumb_url=thumb_url,
                    sample_url=original_url,
                    original_url=original_url,
                    tags=tags,
                    artists=[],
                    score=int(item.get("favorites") or 0),
                    created_at=created_at,
                )
            )

        last_page = int(meta.get("last_page") or page)
        next_cursor = str(page + 1) if posts and page < last_page else None
        return posts, next_cursor
