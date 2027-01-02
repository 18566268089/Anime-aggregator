from __future__ import annotations

import hashlib
import time
from datetime import datetime, timezone
from typing import Any, Dict, List, Optional, Tuple

import httpx

from app.core.config import Settings
from app.core.schemas import AiFilterMode, ContentRating, SafetyMode, UnifiedPost

# Official Pixiv mobile app OAuth client credentials (publicly documented by pixivpy)
_PIXIV_CLIENT_ID = "MOBrBDS8blbauoSck0ZfDbtuzpyT"
_PIXIV_CLIENT_SECRET = "lsACyCD94feDUtGTScpQ0v7uP5h2aW57"
_PIXIV_HASH_SECRET = "28c1fdd170a5204386cb1313c7077b34f83e4aaf4aa829ce78c231e05b0bae2c"
_PIXIV_OAUTH_URL = "https://oauth.secure.pixiv.net/auth/token"
_PIXIV_API_BASE = "https://app-api.pixiv.net"
_PIXIV_UA = "PixivAndroidApp/5.0.234 (Android 11; Pixel 5)"


def _pixiv_auth_headers() -> Dict[str, str]:
    now_iso = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S+00:00")
    client_hash = hashlib.md5((now_iso + _PIXIV_HASH_SECRET).encode("utf-8")).hexdigest()
    return {
        "User-Agent": _PIXIV_UA,
        "App-OS": "android",
        "App-OS-Version": "11",
        "App-Version": "5.0.234",
        "X-Client-Time": now_iso,
        "X-Client-Hash": client_hash,
    }


def _extract_ext(url: str) -> str:
    clean = url.split("?")[0]
    parts = clean.rsplit(".", 1)
    return parts[1].lower() if len(parts) == 2 and len(parts[1]) <= 5 else "jpg"


def _map_pixiv_illust(raw: Dict[str, Any]) -> Optional[UnifiedPost]:
    illust_id = str(raw.get("id") or "")
    if not illust_id:
        return None

    image_urls = raw.get("image_urls") or {}
    thumb_url = image_urls.get("medium") or image_urls.get("square_medium") or image_urls.get("large") or ""
    sample_url = image_urls.get("large") or thumb_url
    original_url = (raw.get("meta_single_page") or {}).get("original_image_url") or ""
    if not original_url:
        meta_pages = raw.get("meta_pages") or []
        if meta_pages:
            original_url = (meta_pages[0].get("image_urls") or {}).get("original") or ""
    if not original_url:
        original_url = sample_url or thumb_url
    if not original_url:
        return None

    x_restrict = int(raw.get("x_restrict") or 0)
    sanity = int(raw.get("sanity_level") or 2)
    if x_restrict >= 1:
        rating = ContentRating.explicit
    elif sanity >= 6:
        rating = ContentRating.questionable
    elif sanity >= 4:
        rating = ContentRating.sensitive
    else:
        rating = ContentRating.general

    tags: List[str] = []
    for t in raw.get("tags") or []:
        tr = (t.get("translated_name") or "").strip().lower().replace(" ", "_")
        nm = (t.get("name") or "").strip().lower().replace(" ", "_")
        if tr and tr not in tags:
            tags.append(tr)
        if nm and nm not in tags:
            tags.append(nm)

    # Pixiv native AI marker: illust_ai_type == 2 means AI-generated
    if int(raw.get("illust_ai_type") or 0) == 2 and "ai-generated" not in tags:
        tags.append("ai-generated")
    if x_restrict == 2 and "guro" not in tags:
        # R-18G marker -> caught by hard blacklist when appropriate
        tags.append("r-18g")

    user = raw.get("user") or {}
    artist_name = (user.get("name") or user.get("account") or "").strip()
    artists = [artist_name] if artist_name else []

    return UnifiedPost(
        uid=f"pixiv:{illust_id}",
        source="pixiv",
        native_id=illust_id,
        post_url=f"https://www.pixiv.net/artworks/{illust_id}",
        thumb_url=thumb_url or original_url,
        sample_url=sample_url or original_url,
        original_url=original_url,
        width=int(raw.get("width") or 0),
        height=int(raw.get("height") or 0),
        file_ext=_extract_ext(original_url),
        md5=None,
        rating=rating,
        tags=tags,
        artists=artists,
        score=int(raw.get("total_bookmarks") or 0),
        created_at=str(raw.get("create_date") or datetime.now(timezone.utc).isoformat()),
    )


class PixivAdapter:
    """Async Pixiv App API adapter using OAuth refresh_token."""

    def __init__(self, settings: Settings) -> None:
        self.settings = settings
        self._client = httpx.AsyncClient(
            proxy=settings.effective_proxy,
            timeout=httpx.Timeout(10.0, connect=4.0),
            follow_redirects=True,
        )
        # token cache keyed by refresh_token -> (access_token, expires_at)
        self._token_cache: Dict[str, Tuple[str, float]] = {}

    async def close(self) -> None:
        await self._client.aclose()

    async def _get_access_token(self, refresh_token: str) -> str:
        cached = self._token_cache.get(refresh_token)
        if cached and time.time() < cached[1] - 60:
            return cached[0]

        headers = _pixiv_auth_headers()
        resp = await self._client.post(
            _PIXIV_OAUTH_URL,
            headers=headers,
            data={
                "client_id": _PIXIV_CLIENT_ID,
                "client_secret": _PIXIV_CLIENT_SECRET,
                "grant_type": "refresh_token",
                "refresh_token": refresh_token.strip(),
                "include_policy": "true",
            },
        )
        if resp.status_code != 200:
            raise RuntimeError(f"Pixiv OAuth failed (HTTP {resp.status_code}): check refresh_token")
        data = resp.json()
        access_token = data.get("access_token")
        expires_in = float(data.get("expires_in") or 3600)
        if not access_token:
            raise RuntimeError("Pixiv OAuth returned empty access_token")
        self._token_cache[refresh_token] = (access_token, time.time() + expires_in)
        return access_token

    async def search(
        self,
        *,
        include_tags: List[str],
        exclude_tags: List[str],
        page: int,
        safety_mode: SafetyMode,
        credentials: Dict[str, str],
        timeout_seconds: float = 5.0,
        ai_filter: AiFilterMode = AiFilterMode.all,
    ) -> Tuple[List[UnifiedPost], Optional[str]]:
        refresh_token = (credentials.get("refresh_token") or self.settings.pixiv_refresh_token or "").strip()
        if not refresh_token:
            raise RuntimeError("Pixiv requires refresh_token in Settings -> Sources")

        access_token = await self._get_access_token(refresh_token)
        headers = {
            **_pixiv_auth_headers(),
            "Authorization": f"Bearer {access_token}",
        }
        offset = max(0, (page - 1) * 30)

        if include_tags:
            word = " ".join(t.replace("_", " ") for t in include_tags[:4])
            params: Dict[str, Any] = {
                "word": word,
                "search_target": "partial_match_for_tags",
                "sort": "date_desc",
                "filter": "for_android",
                "offset": offset,
            }
            if ai_filter == AiFilterMode.exclude:
                params["search_ai_type"] = 1
            endpoint = f"{_PIXIV_API_BASE}/v1/search/illust"
        else:
            mode = "day" if safety_mode == SafetyMode.sfw else "day_r18"
            params = {
                "mode": mode,
                "filter": "for_android",
                "offset": offset,
            }
            endpoint = f"{_PIXIV_API_BASE}/v1/illust/ranking"

        resp = await self._client.get(endpoint, headers=headers, params=params, timeout=timeout_seconds)
        resp.raise_for_status()
        payload = resp.json()
        posts: List[UnifiedPost] = []
        for raw in payload.get("illusts") or []:
            mapped = _map_pixiv_illust(raw)
            if mapped is not None:
                posts.append(mapped)
        next_cursor = str(page + 1) if payload.get("next_url") else None
        return posts, next_cursor

    async def fetch_user_illusts(
        self,
        *,
        user_id: str,
        credentials: Dict[str, str],
        limit: int = 24,
    ) -> Tuple[List[UnifiedPost], Optional[str]]:
        refresh_token = (credentials.get("refresh_token") or self.settings.pixiv_refresh_token or "").strip()
        if not refresh_token:
            raise RuntimeError("Pixiv artist sync requires refresh_token in Settings -> Sources")

        access_token = await self._get_access_token(refresh_token)
        headers = {
            **_pixiv_auth_headers(),
            "Authorization": f"Bearer {access_token}",
        }
        resp = await self._client.get(
            f"{_PIXIV_API_BASE}/v1/user/illusts",
            headers=headers,
            params={"user_id": user_id.strip(), "type": "illust", "filter": "for_android"},
            timeout=10.0,
        )
        resp.raise_for_status()
        payload = resp.json()
        posts: List[UnifiedPost] = []
        display_name: Optional[str] = None
        for raw in (payload.get("illusts") or [])[:limit]:
            if not display_name:
                display_name = ((raw.get("user") or {}).get("name") or "").strip() or None
            mapped = _map_pixiv_illust(raw)
            if mapped is not None:
                posts.append(mapped)
        return posts, display_name
