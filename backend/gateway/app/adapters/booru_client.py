from __future__ import annotations

import base64
from datetime import datetime, timezone
from typing import Any, Dict, List, Optional, Tuple
from urllib.parse import urlencode

import httpx

from app.core.config import Settings
from app.core.schemas import ContentRating, SafetyMode, TagSuggestion, UnifiedPost
from app.services.content_filter import parse_rating

try:
    from curl_cffi.requests import AsyncSession as CurlAsyncSession

    HAS_CURL_CFFI = True
except Exception:
    CurlAsyncSession = None
    HAS_CURL_CFFI = False


class BooruBridgeClient:
    """Communicates with the local Node.js booru-bridge service, with curl_cffi TLS fallback for Cloudflare-protected sites."""

    def __init__(self, settings: Settings) -> None:
        self.settings = settings
        self.base_url = settings.booru_bridge_url.rstrip("/")
        self.default_timeout = settings.source_timeout_seconds
        # trust_env=False ensures 127.0.0.1 calls NEVER get routed through HTTP_PROXY
        self._client = httpx.AsyncClient(
            base_url=self.base_url,
            trust_env=False,
            timeout=httpx.Timeout(self.default_timeout + 1.0, connect=2.0),
        )

    async def close(self) -> None:
        await self._client.aclose()

    async def health(self) -> Dict[str, Any]:
        resp = await self._client.get("/health", timeout=2.0)
        resp.raise_for_status()
        return resp.json()

    async def _danbooru_curl_fallback(
        self,
        *,
        tags: List[str],
        page: int,
        limit: int,
        credentials: Dict[str, str],
        timeout_seconds: float,
    ) -> Tuple[List[UnifiedPost], Optional[str]]:
        if not HAS_CURL_CFFI or CurlAsyncSession is None:
            raise RuntimeError("danbooru: HTTP 403 Forbidden (curl_cffi unavailable)")
        params: Dict[str, Any] = {"limit": min(limit, 100), "page": max(1, page)}
        if tags:
            params["tags"] = " ".join(tags)
        headers: Dict[str, str] = {"Accept": "application/json"}
        if credentials.get("username") and credentials.get("api_key"):
            token = base64.b64encode(
                f"{credentials['username']}:{credentials['api_key']}".encode("utf-8")
            ).decode("ascii")
            headers["Authorization"] = f"Basic {token}"

        proxies = (
            {"http": self.settings.effective_proxy, "https": self.settings.effective_proxy}
            if self.settings.effective_proxy
            else None
        )
        url = f"https://danbooru.donmai.us/posts.json?{urlencode(params)}"
        async with CurlAsyncSession(impersonate="chrome124", proxies=proxies, timeout=timeout_seconds) as s:
            resp = await s.get(url, headers=headers)
            if resp.status_code >= 400:
                raise RuntimeError(f"danbooru curl_cffi HTTP {resp.status_code}")
            data = resp.json()

        posts: List[UnifiedPost] = []
        if isinstance(data, list):
            for p in data:
                original_url = p.get("file_url") or p.get("large_file_url") or ""
                pid = p.get("id")
                if not pid or not original_url:
                    continue
                try:
                    created_at = datetime.fromisoformat(str(p.get("created_at", "")).replace("Z", "+00:00"))
                except ValueError:
                    created_at = datetime.now(timezone.utc)
                posts.append(
                    UnifiedPost(
                        uid=f"danbooru:{pid}",
                        source="danbooru",
                        native_id=str(pid),
                        post_url=f"https://danbooru.donmai.us/posts/{pid}",
                        rating=parse_rating(p.get("rating"), default=ContentRating.questionable),
                        width=int(p.get("image_width") or 0),
                        height=int(p.get("image_height") or 0),
                        file_ext=str(p.get("file_ext") or "jpg"),
                        md5=p.get("md5"),
                        thumb_url=p.get("preview_file_url") or p.get("large_file_url") or original_url,
                        sample_url=p.get("large_file_url") or original_url,
                        original_url=original_url,
                        tags=str(p.get("tag_string") or "").split(),
                        artists=str(p.get("tag_string_artist") or "").split(),
                        score=int(p.get("score") or 0),
                        created_at=created_at,
                    )
                )
        return posts, (str(page + 1) if posts else None)

    async def search_site(
        self,
        *,
        site: str,
        tags: List[str],
        page: int,
        limit: int,
        safety_mode: SafetyMode,
        credentials: Dict[str, str],
        rate_limit_ms: int,
        timeout_seconds: float,
    ) -> Tuple[List[UnifiedPost], Optional[str]]:
        payload = {
            "site": site,
            "tags": tags,
            "page": page,
            "limit": limit,
            "safetyMode": safety_mode.value,
            "credentials": credentials,
            "rateLimitMs": rate_limit_ms,
            "timeoutMs": int(timeout_seconds * 1000),
        }
        resp = await self._client.post(
            "/search",
            json=payload,
            timeout=timeout_seconds + 0.5,
        )
        data = resp.json()
        if resp.status_code >= 400:
            err_msg = data.get("error") or f"booru-bridge HTTP {resp.status_code}"
            # If Danbooru blocked Node fetch TLS with 403, retry transparently with curl_cffi Chrome TLS
            if site == "danbooru" and "403" in str(err_msg):
                return await self._danbooru_curl_fallback(
                    tags=tags,
                    page=page,
                    limit=limit,
                    credentials=credentials,
                    timeout_seconds=timeout_seconds,
                )
            raise RuntimeError(err_msg)

        posts: List[UnifiedPost] = []
        for item in data.get("posts", []):
            try:
                created_raw = item.get("createdAt")
                created_at = (
                    datetime.fromisoformat(str(created_raw).replace("Z", "+00:00"))
                    if created_raw
                    else datetime.now(timezone.utc)
                )
            except ValueError:
                created_at = datetime.now(timezone.utc)

            posts.append(
                UnifiedPost(
                    uid=item["uid"],
                    source=item["source"],
                    native_id=str(item["nativeId"]),
                    post_url=item["postUrl"],
                    rating=parse_rating(item.get("rating"), default=ContentRating.questionable),
                    width=int(item.get("width") or 0),
                    height=int(item.get("height") or 0),
                    file_ext=str(item.get("fileExt") or "jpg"),
                    md5=item.get("md5"),
                    thumb_url=item["thumbUrl"],
                    sample_url=item["sampleUrl"],
                    original_url=item["originalUrl"],
                    tags=list(item.get("tags") or []),
                    artists=list(item.get("artists") or []),
                    score=int(item.get("score") or 0),
                    created_at=created_at,
                )
            )
        return posts, data.get("nextCursor")

    async def autocomplete(self, q: str, limit: int = 10) -> List[TagSuggestion]:
        try:
            resp = await self._client.get(
                "/autocomplete",
                params={"q": q, "limit": limit},
                timeout=2.5,
            )
            if resp.status_code == 200:
                data = resp.json()
                items = [
                    TagSuggestion(
                        tag=s["tag"],
                        source=s.get("source", "danbooru"),
                        category=s.get("category", "general"),
                        post_count=s.get("postCount"),
                    )
                    for s in data.get("suggestions", [])
                    if s.get("tag")
                ]
                if items:
                    return items
        except Exception:
            pass

        # Fallback via curl_cffi Chrome TLS if Cloudflare blocked Node fetch
        if HAS_CURL_CFFI and CurlAsyncSession is not None:
            try:
                proxies = (
                    {"http": self.settings.effective_proxy, "https": self.settings.effective_proxy}
                    if self.settings.effective_proxy
                    else None
                )
                qs = urlencode({"search[query]": q, "search[type]": "tag_query", "limit": limit})
                async with CurlAsyncSession(impersonate="chrome124", proxies=proxies, timeout=2.5) as s:
                    resp = await s.get(f"https://danbooru.donmai.us/autocomplete.json?{qs}")
                    if resp.status_code == 200:
                        cat_map = {0: "general", 1: "artist", 3: "copyright", 4: "character", 5: "meta"}
                        return [
                            TagSuggestion(
                                tag=it.get("value") or it.get("label"),
                                source="danbooru",
                                category=cat_map.get(it.get("category"), "general"),
                                post_count=it.get("post_count"),
                            )
                            for it in resp.json()
                            if it.get("value") or it.get("label")
                        ]
            except Exception:
                pass
        return []
