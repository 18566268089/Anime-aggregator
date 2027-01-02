from __future__ import annotations

import asyncio
import json
import shutil
from datetime import datetime, timezone
from typing import Any, Dict, List, Optional, Tuple

import httpx

from app.core.config import Settings
from app.core.schemas import ContentRating, UnifiedPost

# Public X web client bearer token (standard web guest/cookie header)
_X_WEB_BEARER = (
    "AAAAAAAAAAAAAAAAAAAAANRILgAAAAAAnNwIzUejRCOuH5E6I8xnZz4puTs"
    "%3D1Zv7ttfk8LF81IUq16cHjhLTvJu4FA33AGWWjCpTnA"
)


def _extract_ext(url: str) -> str:
    clean = url.split("?")[0]
    parts = clean.rsplit(".", 1)
    return parts[1].lower() if len(parts) == 2 and len(parts[1]) <= 5 else "jpg"


class XAdapter:
    """
    X (Twitter) artist media fetcher.
    Strategy:
      1. If `gallery-dl` CLI is installed locally and X cookies (`auth_token` + `ct0`) are set,
         uses `gallery-dl --dump-json` for maximum compatibility against X GraphQL hash churn.
      2. Otherwise calls X Syndication / authenticated web timeline fallback when cookies exist.
    """

    def __init__(self, settings: Settings) -> None:
        self.settings = settings
        self._client = httpx.AsyncClient(
            proxy=settings.effective_proxy,
            timeout=httpx.Timeout(12.0, connect=4.0),
            follow_redirects=True,
        )

    async def close(self) -> None:
        await self._client.aclose()

    async def fetch_artist_media(
        self,
        *,
        handle: str,
        credentials: Dict[str, str],
        limit: int = 20,
    ) -> Tuple[List[UnifiedPost], Optional[str]]:
        clean_handle = handle.strip().lstrip("@")
        if not clean_handle:
            raise ValueError("Empty X handle")

        auth_token = (credentials.get("auth_token") or "").strip()
        ct0 = (credentials.get("ct0") or "").strip()

        # Strategy 1: gallery-dl CLI (if present on host)
        gallery_dl = shutil.which("gallery-dl")
        if gallery_dl:
            posts = await self._fetch_via_gallery_dl(
                gallery_dl, clean_handle, auth_token=auth_token, ct0=ct0, limit=limit
            )
            if posts:
                return posts, f"@{clean_handle}"

        # Strategy 2: Authenticated X web timeline / syndication JSON
        if not auth_token or not ct0:
            raise RuntimeError(
                "X/Twitter artist sync requires `auth_token` and `ct0` cookies in Settings -> Sources "
                "(or install `gallery-dl` on the host)."
            )

        headers = {
            "Authorization": f"Bearer {_X_WEB_BEARER}",
            "x-csrf-token": ct0,
            "x-twitter-auth-type": "OAuth2Session",
            "x-twitter-active-user": "yes",
            "Cookie": f"auth_token={auth_token}; ct0={ct0}",
            "User-Agent": (
                "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
                "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
            ),
            "Referer": f"https://x.com/{clean_handle}/media",
        }
        # Lightweight public syndication endpoint works cleanly with cookies & proxy
        resp = await self._client.get(
            f"https://syndication.twitter.com/srv/timeline-profile/screen-name/{clean_handle}",
            headers=headers,
        )
        if resp.status_code != 200:
            raise RuntimeError(
                f"X media fetch returned HTTP {resp.status_code}. "
                "Refresh `auth_token`/`ct0` or install `gallery-dl`."
            )
        posts = self._parse_syndication_html(resp.text, clean_handle, limit=limit)
        return posts, f"@{clean_handle}"

    async def _fetch_via_gallery_dl(
        self,
        exe: str,
        handle: str,
        *,
        auth_token: str,
        ct0: str,
        limit: int,
    ) -> List[UnifiedPost]:
        args = [exe, "--dump-json", "--range", f"1-{limit}"]
        if self.settings.effective_proxy:
            args.extend(["--proxy", self.settings.effective_proxy])
        if auth_token and ct0:
            args.extend(["-o", f"cookies.auth_token={auth_token}", "-o", f"cookies.ct0={ct0}"])
        args.append(f"https://x.com/{handle}/media")

        proc = await asyncio.create_subprocess_exec(
            *args,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        try:
            stdout, _ = await asyncio.wait_for(proc.communicate(), timeout=25.0)
        except asyncio.TimeoutError:
            proc.kill()
            return []

        if proc.returncode != 0 or not stdout:
            return []

        try:
            entries = json.loads(stdout.decode("utf-8", errors="ignore"))
        except Exception:
            return []

        posts: List[UnifiedPost] = []
        for item in entries:
            if not isinstance(item, list) or len(item) < 3 or item[0] != 3:
                continue
            img_url = str(item[1] or "")
            meta: Dict[str, Any] = item[2] if isinstance(item[2], dict) else {}
            if not img_url.startswith("http"):
                continue
            tweet_id = str(meta.get("tweet_id") or meta.get("id") or len(posts))
            num = str(meta.get("num") or 1)
            uid = f"x:{tweet_id}_{num}"
            is_sensitive = bool(meta.get("sensitive"))
            posts.append(
                UnifiedPost(
                    uid=uid,
                    source="x",
                    native_id=f"{tweet_id}_{num}",
                    post_url=f"https://x.com/{handle}/status/{tweet_id}",
                    thumb_url=img_url,
                    sample_url=img_url,
                    original_url=img_url,
                    width=int(meta.get("width") or 0),
                    height=int(meta.get("height") or 0),
                    file_ext=_extract_ext(img_url),
                    md5=None,
                    rating=ContentRating.questionable if is_sensitive else ContentRating.general,
                    tags=[f"artist:{handle.lower()}"],
                    artists=[f"@{handle}"],
                    score=int(meta.get("favorite_count") or 0),
                    created_at=str(meta.get("date") or datetime.now(timezone.utc).isoformat()),
                )
            )
            if len(posts) >= limit:
                break
        return posts

    def _parse_syndication_html(self, html: str, handle: str, limit: int = 20) -> List[UnifiedPost]:
        marker = '<script id="__NEXT_DATA__" type="application/json">'
        start = html.find(marker)
        if start < 0:
            return []
        start += len(marker)
        end = html.find("</script>", start)
        if end < 0:
            return []
        try:
            data = json.loads(html[start:end])
        except Exception:
            return []

        entries = (
            data.get("props", {})
            .get("pageProps", {})
            .get("timeline", {})
            .get("entries", [])
        )
        posts: List[UnifiedPost] = []
        for entry in entries:
            tweet = (entry.get("content") or {}).get("tweet") or {}
            tweet_id = str(tweet.get("id_str") or "")
            if not tweet_id:
                continue
            media_list = (tweet.get("extended_entities") or {}).get("media") or []
            sensitive = bool(tweet.get("possibly_sensitive"))
            for idx, m in enumerate(media_list, start=1):
                if m.get("type") != "photo":
                    continue
                img_url = str(m.get("media_url_https") or "")
                if not img_url:
                    continue
                orig_info = m.get("original_info") or {}
                posts.append(
                    UnifiedPost(
                        uid=f"x:{tweet_id}_{idx}",
                        source="x",
                        native_id=f"{tweet_id}_{idx}",
                        post_url=f"https://x.com/{handle}/status/{tweet_id}",
                        thumb_url=f"{img_url}?format=jpg&name=small",
                        sample_url=f"{img_url}?format=jpg&name=large",
                        original_url=f"{img_url}?format=jpg&name=orig",
                        width=int(orig_info.get("width") or 0),
                        height=int(orig_info.get("height") or 0),
                        file_ext=_extract_ext(img_url),
                        md5=None,
                        rating=ContentRating.questionable if sensitive else ContentRating.general,
                        tags=[f"artist:{handle.lower()}"],
                        artists=[f"@{handle}"],
                        score=int(tweet.get("favorite_count") or 0),
                        created_at=str(tweet.get("created_at") or datetime.now(timezone.utc).isoformat()),
                    )
                )
                if len(posts) >= limit:
                    return posts
        return posts
