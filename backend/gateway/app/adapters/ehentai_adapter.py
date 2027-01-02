from __future__ import annotations

import re
from typing import Any, Dict, List, Optional, Tuple

import httpx
from bs4 import BeautifulSoup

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
    is_hard_blacklisted_tag,
)

_GALLERY_LINK_RE = re.compile(r"/g/(\d+)/([0-9a-fA-F]+)/?")
_PAGE_LINK_RE = re.compile(r"/s/([0-9a-fA-F]+)/(\d+)-(\d+)")

_BROWSER_UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
    "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
)


def _normalize_eh_tag(raw: str) -> str:
    # Strip namespace prefix like "female:long hair" -> "long_hair"
    part = raw.split(":", 1)[1] if ":" in raw else raw
    return part.strip().lower().replace(" ", "_")


def _is_gallery_hard_blocked(title: str, raw_tags: List[str]) -> bool:
    tokens: List[str] = []
    for t in raw_tags:
        tokens.append(t)
        tokens.append(_normalize_eh_tag(t))
    # Also inspect title words against hard blacklist
    for word in re.findall(r"[a-zA-Z0-9_\-]+", title.lower()):
        if is_hard_blacklisted_tag(word):
            return True
    return contains_hard_blacklisted_tags(tokens)


def _gallery_rating(category: str, raw_tags: List[str]) -> ContentRating:
    cat = category.strip().lower()
    if cat == "non-h":
        return ContentRating.general
    joined = " ".join(raw_tags).lower()
    if "non-h" in joined:
        return ContentRating.sensitive
    return ContentRating.explicit


class EHentaiAdapter:
    """
    E-Hentai / ExHentai gallery search, metadata (`gdata` API), and manga page image resolver.
    - Works without login on `e-hentai.org` (through local proxy).
    - Automatically switches to `exhentai.org` when `ipb_member_id`, `ipb_pass_hash`, and `igneous` cookies are set.
    - Enforces the hard blacklist (when enabled) and SafetyMode isolation on all galleries.
    """

    def __init__(self, settings: Settings) -> None:
        self.settings = settings
        self._client = httpx.AsyncClient(
            proxy=settings.effective_proxy,
            follow_redirects=True,
            timeout=httpx.Timeout(12.0, connect=4.5),
            headers={"User-Agent": _BROWSER_UA},
        )

    async def close(self) -> None:
        await self._client.aclose()

    def _base_and_cookies(self, credentials: Dict[str, str]) -> Tuple[str, Dict[str, str]]:
        member_id = (credentials.get("ipb_member_id") or "").strip()
        pass_hash = (credentials.get("ipb_pass_hash") or "").strip()
        igneous = (credentials.get("igneous") or "").strip()
        if member_id and pass_hash and igneous:
            return (
                "https://exhentai.org",
                {
                    "ipb_member_id": member_id,
                    "ipb_pass_hash": pass_hash,
                    "igneous": igneous,
                    "nw": "1",
                },
            )
        cookies = {"nw": "1"}
        if member_id and pass_hash:
            cookies["ipb_member_id"] = member_id
            cookies["ipb_pass_hash"] = pass_hash
        return "https://e-hentai.org", cookies

    async def _fetch_gdata(self, pairs: List[Tuple[int, str]]) -> List[Dict[str, Any]]:
        if not pairs:
            return []
        # E-Hentai API accepts up to 25 galleries per request
        batch = [[gid, tok] for gid, tok in pairs[:25]]
        resp = await self._client.post(
            "https://api.e-hentai.org/api.php",
            json={
                "method": "gdata",
                "gidlist": batch,
                "namespace": 1,
            },
        )
        resp.raise_for_status()
        data = resp.json()
        return list(data.get("gmetadata") or [])

    async def search_galleries(
        self,
        *,
        query: str,
        page: int,
        safety_mode: SafetyMode,
        credentials: Dict[str, str],
        soft_blocked_tags: List[str],
    ) -> Tuple[List[GalleryItem], Optional[str]]:
        base_url, cookies = self._base_and_cookies(credentials)
        params: Dict[str, Any] = {}
        if query.strip():
            params["f_search"] = query.strip()
        if page > 1:
            params["page"] = page - 1
        # In SFW mode, restrict strictly to Non-H category (bit 256 -> exclude 1023-256 = 767)
        if safety_mode == SafetyMode.sfw:
            params["f_cats"] = 767

        resp = await self._client.get(f"{base_url}/", params=params, cookies=cookies)
        resp.raise_for_status()

        soup = BeautifulSoup(resp.text, "html.parser")
        seen: set[int] = set()
        pairs: List[Tuple[int, str]] = []
        for a in soup.find_all("a", href=True):
            m = _GALLERY_LINK_RE.search(a["href"])
            if not m:
                continue
            gid = int(m.group(1))
            tok = m.group(2)
            if gid not in seen:
                seen.add(gid)
                pairs.append((gid, tok))
            if len(pairs) >= 24:
                break

        if not pairs:
            return [], None

        meta_list = await self._fetch_gdata(pairs)
        soft_set = {t.strip().lower() for t in soft_blocked_tags if t.strip()}
        items: List[GalleryItem] = []

        for g in meta_list:
            if g.get("error"):
                continue
            gid = int(g.get("gid") or 0)
            tok = str(g.get("token") or "")
            title = str(g.get("title") or "")
            title_jpn = str(g.get("title_jpn") or "")
            category = str(g.get("category") or "Misc")
            raw_tags = [str(t) for t in (g.get("tags") or [])]

            if _is_gallery_hard_blocked(f"{title} {title_jpn}", raw_tags):
                continue

            norm_tags = [_normalize_eh_tag(t) for t in raw_tags]
            if soft_set and any(nt in soft_set for nt in norm_tags):
                continue

            rating = _gallery_rating(category, raw_tags)
            if safety_mode == SafetyMode.sfw and rating != ContentRating.general:
                continue

            blurred = safety_mode == SafetyMode.mixed and rating in (
                ContentRating.questionable,
                ContentRating.explicit,
            )

            items.append(
                GalleryItem(
                    gid=gid,
                    token=tok,
                    title=title,
                    title_jpn=title_jpn,
                    category=category,
                    thumb_url=str(g.get("thumb") or ""),
                    page_count=int(g.get("filecount") or 0),
                    rating_score=float(g.get("rating") or 0.0),
                    content_rating=rating,
                    tags=raw_tags[:30],
                    uploader=str(g.get("uploader") or ""),
                    gallery_url=f"{base_url}/g/{gid}/{tok}/",
                    blurred=blurred,
                )
            )

        next_cursor = str(page + 1) if len(pairs) >= 20 else None
        return items, next_cursor

    async def get_gallery_detail(
        self,
        *,
        gid: int,
        token: str,
        page: int,
        safety_mode: SafetyMode,
        credentials: Dict[str, str],
    ) -> GalleryDetailResponse:
        base_url, cookies = self._base_and_cookies(credentials)
        meta_list = await self._fetch_gdata([(gid, token)])
        if not meta_list or meta_list[0].get("error"):
            raise ValueError("Gallery not found or inaccessible.")
        g = meta_list[0]
        title = str(g.get("title") or "")
        title_jpn = str(g.get("title_jpn") or "")
        category = str(g.get("category") or "Misc")
        raw_tags = [str(t) for t in (g.get("tags") or [])]

        if _is_gallery_hard_blocked(f"{title} {title_jpn}", raw_tags):
            raise PermissionError("Gallery blocked by the hard blacklist.")

        rating = _gallery_rating(category, raw_tags)
        if safety_mode == SafetyMode.sfw and rating != ContentRating.general:
            raise PermissionError("Gallery restricted in SFW mode.")

        # Fetch page listing HTML (0-indexed `p` query param on E-Hentai)
        eh_page = max(0, page - 1)
        resp = await self._client.get(
            f"{base_url}/g/{gid}/{token}/",
            params={"p": eh_page} if eh_page > 0 else None,
            cookies=cookies,
        )
        resp.raise_for_status()
        soup = BeautifulSoup(resp.text, "html.parser")

        pages: List[GalleryPageInfo] = []
        seen_nums: set[int] = set()
        for a in soup.find_all("a", href=True):
            m = _PAGE_LINK_RE.search(a["href"])
            if not m:
                continue
            p_token = m.group(1)
            link_gid = int(m.group(2))
            page_num = int(m.group(3))
            if link_gid != gid or page_num in seen_nums:
                continue
            seen_nums.add(page_num)
            pages.append(
                GalleryPageInfo(
                    page_num=page_num,
                    page_token=p_token,
                    page_url=f"{base_url}/s/{p_token}/{gid}-{page_num}",
                )
            )
        pages.sort(key=lambda x: x.page_num)

        total_pages = int(g.get("filecount") or len(pages))
        has_more = bool(pages and pages[-1].page_num < total_pages)

        item = GalleryItem(
            gid=gid,
            token=token,
            title=title,
            title_jpn=title_jpn,
            category=category,
            thumb_url=str(g.get("thumb") or ""),
            page_count=total_pages,
            rating_score=float(g.get("rating") or 0.0),
            content_rating=rating,
            tags=raw_tags,
            uploader=str(g.get("uploader") or ""),
            gallery_url=f"{base_url}/g/{gid}/{token}/",
            blurred=(
                safety_mode == SafetyMode.mixed
                and rating in (ContentRating.questionable, ContentRating.explicit)
            ),
        )
        return GalleryDetailResponse(
            gallery=item,
            pages=pages,
            current_list_page=page,
            has_more_pages=has_more,
        )

    async def resolve_page_image_url(
        self,
        *,
        gid: int,
        page_token: str,
        page_num: int,
        credentials: Dict[str, str],
    ) -> str:
        base_url, cookies = self._base_and_cookies(credentials)
        resp = await self._client.get(
            f"{base_url}/s/{page_token}/{gid}-{page_num}",
            cookies=cookies,
        )
        resp.raise_for_status()
        soup = BeautifulSoup(resp.text, "html.parser")
        img = soup.find("img", id="img")
        if img and img.get("src"):
            return str(img["src"])
        raise RuntimeError(f"Could not extract image URL for gallery {gid} page {page_num}")
