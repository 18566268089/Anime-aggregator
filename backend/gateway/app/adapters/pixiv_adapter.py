from __future__ import annotations

import base64
import hashlib
import re
import secrets
import time
from datetime import datetime, timezone
from typing import Any, Dict, List, Optional, Tuple
from urllib.parse import parse_qs, quote, urlencode, urlparse

import httpx

from app.core.config import Settings
from app.core.schemas import AiFilterMode, ContentRating, SafetyMode, UnifiedPost

# Official Pixiv mobile app OAuth client credentials (publicly documented by pixivpy)
_PIXIV_CLIENT_ID = "MOBrBDS8blbauoSck0ZfDbtuzpyT"
_PIXIV_CLIENT_SECRET = "lsACyCD94feDUtGTScpQ0v7uP5h2aW57"
_PIXIV_HASH_SECRET = "28c1fdd170a5204386cb1313c7077b34f83e4aaf4aa829ce78c231e05b0bae2c"
_PIXIV_OAUTH_URL = "https://oauth.secure.pixiv.net/auth/token"
_PIXIV_LOGIN_URL = "https://app-api.pixiv.net/web/v1/login"
_PIXIV_REDIRECT_URI = "https://app-api.pixiv.net/web/v1/callbacks/auth/pixiv"
_PIXIV_API_BASE = "https://app-api.pixiv.net"
_PIXIV_UA = "PixivAndroidApp/5.0.234 (Android 11; Pixel 5)"
_PIXIV_WEB_HEADERS = {
    "User-Agent": (
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
        "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    ),
    "Referer": "https://www.pixiv.net/",
    "Accept": "application/json, text/plain, */*",
    "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8",
}
_PXIMG_CROP_RE = re.compile(r"/c/[^/]+/img-master/")


def _upgrade_pximg_url(thumb_url: str) -> str:
    """Upgrades cropped Pixiv square thumbnails (/c/250x250.../img-master/..._square1200.jpg) to full-aspect master1200."""
    if not thumb_url:
        return ""
    upgraded = _PXIMG_CROP_RE.sub("/img-master/", thumb_url)
    upgraded = upgraded.replace("_square1200.", "_master1200.").replace("_custom1200.", "_master1200.")
    return upgraded


def _map_pixiv_web_item(raw: Dict[str, Any], *, from_ranking: bool = False) -> Optional[UnifiedPost]:
    illust_id = str(raw.get("illust_id" if from_ranking else "id") or "")
    if not illust_id:
        return None
    raw_url = str(raw.get("url") or "")
    if not raw_url:
        return None
    sample_url = _upgrade_pximg_url(raw_url)
    content_type_obj = raw.get("illust_content_type")
    sexual_flag = content_type_obj.get("sexual", 0) if isinstance(content_type_obj, dict) else 0
    x_restrict = int(raw.get("xRestrict") or sexual_flag or 0)
    rating = ContentRating.explicit if x_restrict >= 1 else ContentRating.general

    raw_tags = raw.get("tags") or []
    tags: List[str] = []
    for t in raw_tags:
        nt = str(t).strip().lower().replace(" ", "_")
        if nt and nt not in tags:
            tags.append(nt)

    ai_type = int(raw.get("aiType") or raw.get("illust_ai_type") or 0)
    if ai_type == 2 and "ai-generated" not in tags:
        tags.append("ai-generated")

    artist = str(raw.get("user_name" if from_ranking else "userName") or "").strip()
    artists = [artist] if artist else []

    created_at = datetime.now(timezone.utc)
    ts = raw.get("illust_upload_timestamp")
    if isinstance(ts, (int, float)) and ts > 0:
        created_at = datetime.fromtimestamp(float(ts), tz=timezone.utc)
    else:
        created_raw = str(raw.get("createDate") or raw.get("date") or "").strip()
        if created_raw:
            try:
                created_at = datetime.fromisoformat(created_raw.replace("Z", "+00:00"))
            except ValueError:
                m = re.match(r"(\d{4})年(\d{1,2})月(\d{1,2})日\s*(\d{1,2}):(\d{2})", created_raw)
                if m:
                    created_at = datetime(
                        int(m.group(1)),
                        int(m.group(2)),
                        int(m.group(3)),
                        int(m.group(4)),
                        int(m.group(5)),
                        tzinfo=timezone.utc,
                    )

    return UnifiedPost(
        uid=f"pixiv:{illust_id}",
        source="pixiv",
        native_id=illust_id,
        post_url=f"https://www.pixiv.net/artworks/{illust_id}",
        thumb_url=raw_url,
        sample_url=sample_url or raw_url,
        original_url=sample_url or raw_url,
        width=int(raw.get("width") or 0),
        height=int(raw.get("height") or 0),
        file_ext=_extract_ext(sample_url or raw_url),
        md5=None,
        rating=rating,
        tags=tags,
        artists=artists,
        score=int(raw.get("total_score") or raw.get("bookmarkCount") or 0),
        created_at=created_at,
    )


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
        # temporary PKCE login states: state_id -> (code_verifier, expires_at)
        self._pkce_states: Dict[str, Tuple[str, float]] = {}

    def start_pkce_login(self) -> Dict[str, str]:
        """Generates a Pixiv OAuth 2.0 PKCE login URL and stores the verifier for 10 minutes."""
        now = time.time()
        # Evict expired states
        expired = [k for k, (_, exp) in self._pkce_states.items() if exp < now]
        for k in expired:
            self._pkce_states.pop(k, None)

        verifier = secrets.token_urlsafe(32)
        digest = hashlib.sha256(verifier.encode("ascii")).digest()
        challenge = base64.urlsafe_b64encode(digest).decode("ascii").rstrip("=")
        state_id = secrets.token_urlsafe(16)
        self._pkce_states[state_id] = (verifier, now + 600.0)

        qs = urlencode(
            {
                "code_challenge": challenge,
                "code_challenge_method": "S256",
                "client": "pixiv-android",
            }
        )
        return {
            "stateId": state_id,
            "loginUrl": f"{_PIXIV_LOGIN_URL}?{qs}",
            "callbackPrefix": "pixiv://account/login",
        }

    @staticmethod
    def extract_oauth_code(raw_input: str) -> str:
        """Accepts either a raw authorization code or a full `pixiv://account/login?code=...` callback URL."""
        text = raw_input.strip()
        if "code=" in text:
            parsed = urlparse(text)
            qs = parse_qs(parsed.query)
            if qs.get("code"):
                return qs["code"][0].strip()
            m = re.search(r"code=([^&\s]+)", text)
            if m:
                return m.group(1).strip()
        return text

    async def exchange_pkce_code(self, *, state_id: str, raw_code: str) -> Dict[str, Any]:
        """Exchanges a captured Pixiv OAuth authorization code for a refresh_token."""
        entry = self._pkce_states.get(state_id)
        if not entry:
            raise ValueError("登录会话已过期，请重新点击「登录 Pixiv」再试。")
        verifier, expires_at = entry
        if time.time() > expires_at:
            self._pkce_states.pop(state_id, None)
            raise ValueError("登录会话已超时，请重新发起登录。")

        code = self.extract_oauth_code(raw_code)
        if not code:
            raise ValueError("未检测到有效的 Pixiv 授权 code。")

        headers = _pixiv_auth_headers()
        resp = await self._client.post(
            _PIXIV_OAUTH_URL,
            headers=headers,
            data={
                "client_id": _PIXIV_CLIENT_ID,
                "client_secret": _PIXIV_CLIENT_SECRET,
                "code": code,
                "code_verifier": verifier,
                "grant_type": "authorization_code",
                "include_policy": "true",
                "redirect_uri": _PIXIV_REDIRECT_URI,
            },
            timeout=15.0,
        )
        if resp.status_code != 200:
            raise RuntimeError(
                f"Pixiv 换取 Token 失败 (HTTP {resp.status_code}): {resp.text[:200]}"
            )
        data = resp.json()
        refresh_token = str(data.get("refresh_token") or "").strip()
        access_token = str(data.get("access_token") or "").strip()
        if not refresh_token:
            raise RuntimeError("Pixiv 响应中缺少 refresh_token。")

        # Consume PKCE state & pre-warm access_token cache
        self._pkce_states.pop(state_id, None)
        if access_token:
            expires_in = float(data.get("expires_in") or 3600)
            self._token_cache[refresh_token] = (access_token, time.time() + expires_in)

        user = data.get("user") or {}
        return {
            "refreshToken": refresh_token,
            "userId": str(user.get("id") or ""),
            "userName": str(user.get("name") or ""),
            "account": str(user.get("account") or ""),
        }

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

    async def _search_public_web(
        self,
        *,
        include_tags: List[str],
        page: int,
        timeout_seconds: float,
        ai_filter: AiFilterMode,
    ) -> Tuple[List[UnifiedPost], Optional[str]]:
        if include_tags:
            word = " ".join(t.replace("_", " ") for t in include_tags[:4])
            encoded = quote(word, safe="")
            params: Dict[str, Any] = {
                "word": word,
                "order": "date_d",
                "mode": "all",
                "p": max(1, page),
                "s_mode": "s_tag",
                "type": "all",
                "lang": "zh",
            }
            if ai_filter == AiFilterMode.exclude:
                params["ai_type"] = 1
            resp = await self._client.get(
                f"https://www.pixiv.net/ajax/search/artworks/{encoded}",
                headers=_PIXIV_WEB_HEADERS,
                params=params,
                timeout=timeout_seconds,
            )
            resp.raise_for_status()
            body = (resp.json() or {}).get("body") or {}
            raw_list = (body.get("illustManga") or {}).get("data") or []
            posts: List[UnifiedPost] = []
            for raw in raw_list:
                if not isinstance(raw, dict) or raw.get("isAdContainer"):
                    continue
                mapped = _map_pixiv_web_item(raw, from_ranking=False)
                if mapped is not None:
                    posts.append(mapped)
            next_cursor = str(page + 1) if len(posts) >= 20 else None
            return posts, next_cursor

        resp = await self._client.get(
            "https://www.pixiv.net/ranking.php",
            headers=_PIXIV_WEB_HEADERS,
            params={"mode": "daily", "content": "illust", "p": max(1, page), "format": "json"},
            timeout=timeout_seconds,
        )
        resp.raise_for_status()
        payload = resp.json() or {}
        posts = []
        for raw in payload.get("contents") or []:
            if not isinstance(raw, dict):
                continue
            mapped = _map_pixiv_web_item(raw, from_ranking=True)
            if mapped is not None:
                posts.append(mapped)
        next_cursor = str(page + 1) if payload.get("next") else None
        return posts, next_cursor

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
            return await self._search_public_web(
                include_tags=include_tags,
                page=page,
                timeout_seconds=timeout_seconds,
                ai_filter=ai_filter,
            )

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
            uid = user_id.strip()
            prof = await self._client.get(
                f"https://www.pixiv.net/ajax/user/{uid}/profile/all",
                headers=_PIXIV_WEB_HEADERS,
                timeout=10.0,
            )
            prof.raise_for_status()
            illusts_dict = ((prof.json() or {}).get("body") or {}).get("illusts") or {}
            ids = list(illusts_dict.keys())[:limit]
            if not ids:
                return [], None
            params = [("ids[]", i) for i in ids]
            params.append(("work_category", "illust"))
            params.append(("is_first_page", "1"))
            det = await self._client.get(
                f"https://www.pixiv.net/ajax/user/{uid}/profile/illusts",
                headers=_PIXIV_WEB_HEADERS,
                params=params,
                timeout=10.0,
            )
            det.raise_for_status()
            works = ((det.json() or {}).get("body") or {}).get("works") or {}
            posts: List[UnifiedPost] = []
            display_name: Optional[str] = None
            for i in ids:
                raw = works.get(i)
                if not isinstance(raw, dict):
                    continue
                if not display_name:
                    display_name = (raw.get("userName") or "").strip() or None
                mapped = _map_pixiv_web_item(raw, from_ranking=False)
                if mapped is not None:
                    posts.append(mapped)
            return posts, display_name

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
        posts = []
        display_name = None
        for raw in (payload.get("illusts") or [])[:limit]:
            if not display_name:
                display_name = ((raw.get("user") or {}).get("name") or "").strip() or None
            mapped = _map_pixiv_illust(raw)
            if mapped is not None:
                posts.append(mapped)
        return posts, display_name
