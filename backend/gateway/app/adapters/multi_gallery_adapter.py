from __future__ import annotations

import asyncio
import json
import re
import time
from typing import Any, Dict, List, Optional, Tuple
from urllib.parse import quote_plus

import httpx
from bs4 import BeautifulSoup

from app.adapters.ehentai_adapter import _is_gallery_hard_blocked
from app.core.config import Settings
from app.core.schemas import (
    ContentRating,
    GalleryDetailResponse,
    GalleryItem,
    GalleryPageInfo,
    SafetyMode,
)
from app.services.content_filter import (
    contains_hard_blacklisted_tags,
    is_rating_allowed,
    normalize_tag,
    parse_rating,
)

try:
    from curl_cffi.requests import AsyncSession as CurlAsyncSession

    HAS_CURL_CFFI = True
except Exception:
    CurlAsyncSession = None
    HAS_CURL_CFFI = False

_IMH_EXT_MAP = {"j": "jpg", "p": "png", "w": "webp", "g": "gif"}
_IMH_GID_RE = re.compile(r"/gallery/(\d+)/?")
_IMH_GTH_RE = re.compile(r"g_th\s*=\s*\$\.parseJSON\('([^']+)'\)")


class MultiGalleryAdapter:
    """
    Standard-CDN (port 443) multi-page gallery & artbook adapters:
      - `yandere_pool`: Yande.re Pools (high-res artbooks, scans, doujinshi via files.yande.re)
      - `konachan_pool`: Konachan Pools (high-res CG & wallpaper sets via konachan.com/.net)
      - `imhentai`: IMHentai manga & doujinshi galleries (via m*.imhentai.xxx port 443 CDN)
    All sources strictly enforce immutable HARD_BLACKLIST and 3-tier SafetyMode isolation.
    """

    def __init__(self, settings: Settings) -> None:
        self.settings = settings
        self._httpx = httpx.AsyncClient(
            proxy=settings.effective_proxy,
            http2=False,
            follow_redirects=True,
            timeout=httpx.Timeout(12.0, connect=4.5),
            headers={
                "User-Agent": (
                    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
                    "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
                )
            },
        )
        self._curl_session: Any = None
        # Short-lived pool detail cache: (site, pool_id) -> (expires_at, pool_json)
        self._pool_cache: Dict[Tuple[str, int], Tuple[float, Dict[str, Any]]] = {}

    async def _get_curl(self):
        if not HAS_CURL_CFFI or CurlAsyncSession is None:
            return None
        if self._curl_session is None:
            proxies = (
                {"http": self.settings.effective_proxy, "https": self.settings.effective_proxy}
                if self.settings.effective_proxy
                else None
            )
            self._curl_session = CurlAsyncSession(
                impersonate="chrome124",
                proxies=proxies,
                timeout=12,
                max_clients=16,
            )
        return self._curl_session

    async def close(self) -> None:
        await self._httpx.aclose()
        if self._curl_session is not None:
            try:
                await self._curl_session.close()
            except Exception:
                pass
            self._curl_session = None

    # ---- Moebooru Pools (Yande.re & Konachan) ----

    def _pool_base_and_source(self, source: str, safety_mode: SafetyMode) -> Tuple[str, str]:
        if source == "konachan_pool":
            base = "https://konachan.net" if safety_mode == SafetyMode.sfw else "https://konachan.com"
            return base, "konachan"
        return "https://yande.re", "yandere"

    async def _fetch_pool_json(self, base_url: str, source: str, pool_id: int) -> Optional[Dict[str, Any]]:
        key = (source, pool_id)
        cached = self._pool_cache.get(key)
        if cached and time.time() < cached[0]:
            return cached[1]
        try:
            resp = await self._httpx.get(
                f"{base_url}/pool/show.json",
                params={"id": pool_id},
                timeout=8.0,
            )
            if resp.status_code != 200:
                return None
            data = resp.json()
            if isinstance(data, dict):
                if len(self._pool_cache) > 120:
                    self._pool_cache.clear()
                self._pool_cache[key] = (time.time() + 300.0, data)
                return data
        except Exception:
            return None
        return None

    async def search_moebooru_pools(
        self,
        *,
        source: str,
        query: str,
        page: int,
        safety_mode: SafetyMode,
        soft_blocked_tags: List[str],
    ) -> Tuple[List[GalleryItem], Optional[str]]:
        base_url, _img_source = self._pool_base_and_source(source, safety_mode)
        params: Dict[str, Any] = {"page": max(1, page)}
        if query.strip():
            params["query"] = query.strip()

        resp = await self._httpx.get(f"{base_url}/pool.json", params=params, timeout=10.0)
        resp.raise_for_status()
        raw_pools = resp.json()
        if not isinstance(raw_pools, list):
            return [], None

        # Filter empty pools and fetch first 16 pool details concurrently for covers & safety validation
        candidates = [p for p in raw_pools if int(p.get("post_count") or 0) > 0][:16]
        sem = asyncio.Semaphore(6)
        soft_set = {normalize_tag(t) for t in soft_blocked_tags if t.strip()}

        async def _build_pool_card(p: Dict[str, Any]) -> Optional[GalleryItem]:
            pid = int(p.get("id") or 0)
            raw_name = str(p.get("name") or f"Pool #{pid}").replace("_", " ")
            if not pid or _is_gallery_hard_blocked(raw_name, []):
                return None
            async with sem:
                detail = await self._fetch_pool_json(base_url, source, pid)
            if not detail:
                return None
            posts = detail.get("posts") or []
            if not posts:
                return None

            allowed_posts: List[Dict[str, Any]] = []
            highest_rating = ContentRating.general
            sev = {
                ContentRating.general: 0,
                ContentRating.sensitive: 1,
                ContentRating.questionable: 2,
                ContentRating.explicit: 3,
            }
            all_tags: List[str] = []

            for post in posts:
                tags = [normalize_tag(t) for t in str(post.get("tags") or "").split() if t]
                if contains_hard_blacklisted_tags(tags):
                    continue
                if soft_set and (set(tags) & soft_set):
                    continue
                rating = parse_rating(post.get("rating"), default=ContentRating.questionable)
                if not is_rating_allowed(rating, safety_mode):
                    continue
                if sev[rating] > sev[highest_rating]:
                    highest_rating = rating
                allowed_posts.append(post)
                for t in tags[:6]:
                    if t not in all_tags and len(all_tags) < 20:
                        all_tags.append(t)

            if not allowed_posts:
                return None

            cover = allowed_posts[0]
            thumb_url = str(cover.get("preview_url") or cover.get("sample_url") or cover.get("file_url") or "")
            if not thumb_url:
                return None
            if thumb_url.startswith("//"):
                thumb_url = f"https:{thumb_url}"

            blurred = safety_mode == SafetyMode.mixed and highest_rating in (
                ContentRating.questionable,
                ContentRating.explicit,
            )

            return GalleryItem(
                source=source,
                gid=pid,
                token=source,
                title=raw_name,
                title_jpn="",
                category="Konachan 画册" if source == "konachan_pool" else "Yande.re 画册",
                thumb_url=thumb_url,
                page_count=len(allowed_posts),
                rating_score=5.0,
                content_rating=highest_rating,
                tags=all_tags,
                uploader=source,
                gallery_url=f"{base_url}/pool/show/{pid}",
                blurred=blurred,
            )

        cards = await asyncio.gather(*[_build_pool_card(p) for p in candidates])
        items = [c for c in cards if c is not None]
        next_cursor = str(page + 1) if len(raw_pools) >= 15 else None
        return items, next_cursor

    async def get_moebooru_pool_detail(
        self,
        *,
        source: str,
        gid: int,
        safety_mode: SafetyMode,
        soft_blocked_tags: List[str],
    ) -> GalleryDetailResponse:
        base_url, _img_source = self._pool_base_and_source(source, safety_mode)
        detail = await self._fetch_pool_json(base_url, source, gid)
        if not detail:
            raise ValueError("画册不存在或已被删除。")
        raw_name = str(detail.get("name") or f"Pool #{gid}").replace("_", " ")
        if _is_gallery_hard_blocked(raw_name, []):
            raise PermissionError("该画册命中安全策略黑名单，已被拦截。")

        soft_set = {normalize_tag(t) for t in soft_blocked_tags if t.strip()}
        pages: List[GalleryPageInfo] = []
        highest_rating = ContentRating.general
        sev = {
            ContentRating.general: 0,
            ContentRating.sensitive: 1,
            ContentRating.questionable: 2,
            ContentRating.explicit: 3,
        }
        cover_thumb = ""
        tags_accum: List[str] = []

        for post in detail.get("posts") or []:
            tags = [normalize_tag(t) for t in str(post.get("tags") or "").split() if t]
            if contains_hard_blacklisted_tags(tags):
                continue
            if soft_set and (set(tags) & soft_set):
                continue
            rating = parse_rating(post.get("rating"), default=ContentRating.questionable)
            if not is_rating_allowed(rating, safety_mode):
                continue
            img_url = str(post.get("sample_url") or post.get("file_url") or "")
            if not img_url:
                continue
            if img_url.startswith("//"):
                img_url = f"https:{img_url}"
            if not cover_thumb:
                cover_thumb = str(post.get("preview_url") or img_url)
                if cover_thumb.startswith("//"):
                    cover_thumb = f"https:{cover_thumb}"
            if sev[rating] > sev[highest_rating]:
                highest_rating = rating
            for t in tags[:6]:
                if t not in tags_accum and len(tags_accum) < 25:
                    tags_accum.append(t)
            pages.append(
                GalleryPageInfo(
                    page_num=len(pages) + 1,
                    page_token=str(post.get("id") or len(pages) + 1),
                    page_url=f"{base_url}/post/show/{post.get('id')}",
                    image_url=img_url,
                )
            )

        if not pages:
            raise PermissionError("当前安全模式下该画册无可用页面。")

        item = GalleryItem(
            source=source,
            gid=gid,
            token=source,
            title=raw_name,
            title_jpn="",
            category="Konachan 画册" if source == "konachan_pool" else "Yande.re 画册",
            thumb_url=cover_thumb,
            page_count=len(pages),
            rating_score=5.0,
            content_rating=highest_rating,
            tags=tags_accum,
            uploader=source,
            gallery_url=f"{base_url}/pool/show/{gid}",
            blurred=(
                safety_mode == SafetyMode.mixed
                and highest_rating in (ContentRating.questionable, ContentRating.explicit)
            ),
        )
        return GalleryDetailResponse(
            gallery=item,
            pages=pages,
            current_list_page=1,
            has_more_pages=False,
        )

    # ---- IMHentai (Standard Port 443 CDN Manga / Doujinshi) ----

    async def _imh_get_html(self, url: str) -> str:
        curl_s = await self._get_curl()
        if curl_s is not None:
            resp = await curl_s.get(url, headers={"Referer": "https://imhentai.xxx/"})
            if resp.status_code == 200:
                return resp.text
        resp2 = await self._httpx.get(url, headers={"Referer": "https://imhentai.xxx/"})
        resp2.raise_for_status()
        return resp2.text

    async def search_imhentai(
        self,
        *,
        query: str,
        page: int,
        safety_mode: SafetyMode,
        soft_blocked_tags: List[str],
    ) -> Tuple[List[GalleryItem], Optional[str], Optional[str]]:
        if safety_mode == SafetyMode.sfw:
            return (
                [],
                None,
                "「安全」模式下已自动隔离成人向漫画站 IMHentai，请切换顶部源为「Yande.re 画册」或「Konachan 画册」，或切至全部/隐私模式。",
            )

        clean_q = query.strip()
        if clean_q:
            url = f"https://imhentai.xxx/search/?key={quote_plus(clean_q)}&page={max(1, page)}"
        else:
            url = f"https://imhentai.xxx/?page={max(1, page)}"

        html = await self._imh_get_html(url)
        soup = BeautifulSoup(html, "html.parser")
        soft_set = {normalize_tag(t) for t in soft_blocked_tags if t.strip()}
        items: List[GalleryItem] = []
        seen: set[int] = set()

        for card in soup.find_all("div", class_="thumb"):
            a_link = card.find("a", href=_IMH_GID_RE)
            if not a_link:
                continue
            m = _IMH_GID_RE.search(a_link["href"])
            if not m:
                continue
            gid = int(m.group(1))
            if gid in seen:
                continue
            seen.add(gid)

            title_el = card.find("h2", class_="gallery_title")
            title = title_el.get_text(" ", strip=True) if title_el else f"Gallery #{gid}"
            if _is_gallery_hard_blocked(title, []):
                continue
            if soft_set and any(st in title.lower() for st in soft_set):
                continue

            cat_el = card.find("a", class_="thumb_cat")
            category = cat_el.get_text(strip=True) if cat_el else "Doujinshi"

            img_el = card.find("img", class_="lazy") or card.find("img")
            thumb_url = ""
            if img_el:
                thumb_url = str(img_el.get("data-src") or img_el.get("src") or "")
            if not thumb_url or thumb_url.startswith("data:"):
                continue

            items.append(
                GalleryItem(
                    source="imhentai",
                    gid=gid,
                    token="imhentai",
                    title=title,
                    title_jpn="",
                    category=category,
                    thumb_url=thumb_url,
                    page_count=0,
                    rating_score=4.5,
                    content_rating=ContentRating.explicit,
                    tags=[],
                    uploader="IMHentai",
                    gallery_url=f"https://imhentai.xxx/gallery/{gid}/",
                    blurred=(safety_mode == SafetyMode.mixed),
                )
            )

        next_cursor = str(page + 1) if len(items) >= 12 else None
        return items, next_cursor, None

    async def get_imhentai_detail(
        self,
        *,
        gid: int,
        safety_mode: SafetyMode,
        soft_blocked_tags: List[str],
    ) -> GalleryDetailResponse:
        if safety_mode == SafetyMode.sfw:
            raise PermissionError("安全模式下不可访问成人向图集。")

        url = f"https://imhentai.xxx/gallery/{gid}/"
        html = await self._imh_get_html(url)
        soup = BeautifulSoup(html, "html.parser")

        h1 = soup.find("h1")
        title = h1.get_text(" ", strip=True) if h1 else f"Gallery #{gid}"

        # Parse tags cleanly (strip badge count spans)
        tags: List[str] = []
        for a in soup.select("a.tag"):
            for span in a.find_all("span"):
                span.decompose()
            txt = a.get_text(" ", strip=True)
            if txt:
                tags.append(txt.lower())

        if _is_gallery_hard_blocked(title, tags):
            raise PermissionError("该图集命中不可关闭全局安全黑名单，已拦截。")

        soft_set = {normalize_tag(t) for t in soft_blocked_tags if t.strip()}
        if soft_set and any(normalize_tag(t) in soft_set for t in tags):
            raise PermissionError("该图集包含已屏蔽的软屏蔽标签。")

        inputs = {
            (inp.get("id") or inp.get("name") or ""): str(inp.get("value") or "")
            for inp in soup.find_all("input", type="hidden")
        }
        load_server = inputs.get("load_server", "")
        load_dir = inputs.get("load_dir", "")
        load_id = inputs.get("load_id", "")
        total_pages = int(inputs.get("load_pages") or 0)

        gth_map: Dict[str, str] = {}
        m_gth = _IMH_GTH_RE.search(html)
        if m_gth:
            try:
                gth_map = json.loads(m_gth.group(1))
            except Exception:
                gth_map = {}

        pages: List[GalleryPageInfo] = []
        if load_server and load_dir and load_id and gth_map:
            sorted_nums = sorted(int(k) for k in gth_map.keys() if k.isdigit())
            for num in sorted_nums:
                spec = str(gth_map[str(num)])
                code = spec.split(",", 1)[0].strip().lower()
                ext = _IMH_EXT_MAP.get(code, "jpg")
                img_url = f"https://m{load_server}.imhentai.xxx/{load_dir}/{load_id}/{num}.{ext}"
                pages.append(
                    GalleryPageInfo(
                        page_num=num,
                        page_token=f"{load_server}:{load_dir}:{load_id}:{ext}",
                        page_url=f"https://imhentai.xxx/view/{gid}/{num}/",
                        image_url=img_url,
                    )
                )
        elif load_server and load_dir and load_id and total_pages > 0:
            for num in range(1, total_pages + 1):
                img_url = f"https://m{load_server}.imhentai.xxx/{load_dir}/{load_id}/{num}.jpg"
                pages.append(
                    GalleryPageInfo(
                        page_num=num,
                        page_token=f"{load_server}:{load_dir}:{load_id}:jpg",
                        page_url=f"https://imhentai.xxx/view/{gid}/{num}/",
                        image_url=img_url,
                    )
                )

        if not pages:
            raise ValueError("未能解析该图集的页面图片列表。")

        cover_url = (
            f"https://m{load_server}.imhentai.xxx/{load_dir}/{load_id}/cover.jpg"
            if (load_server and load_dir and load_id)
            else pages[0].image_url or ""
        )
        item = GalleryItem(
            source="imhentai",
            gid=gid,
            token="imhentai",
            title=title,
            title_jpn="",
            category="IMHentai",
            thumb_url=cover_url,
            page_count=len(pages),
            rating_score=4.5,
            content_rating=ContentRating.explicit,
            tags=tags[:30],
            uploader="IMHentai",
            gallery_url=url,
            blurred=(safety_mode == SafetyMode.mixed),
        )
        return GalleryDetailResponse(
            gallery=item,
            pages=pages,
            current_list_page=1,
            has_more_pages=False,
        )
