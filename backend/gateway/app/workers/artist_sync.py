from __future__ import annotations

import asyncio
from datetime import datetime, timezone
from typing import Any, Dict, List, Optional

from app.adapters.booru_client import BooruBridgeClient
from app.adapters.pixiv_adapter import PixivAdapter
from app.adapters.wallhaven_adapter import WallhavenAdapter
from app.adapters.x_adapter import XAdapter
from app.core.config import Settings
from app.core.schemas import SafetyMode, UnifiedPost
from app.db.sqlite import Database
from app.services.content_filter import (
    contains_hard_blacklisted_tags,
    filter_post,
)
from app.services.image_proxy import ImageProxyService
from app.services.phash import compute_phash_hex
from app.services.wd14_tagger import WD14TaggerService


class ArtistSyncWorker:
    """
    Background scheduler & on-demand sync engine for followed artists across
    Pixiv, X (Twitter), and Booru sites (Danbooru, Yande.re, Safebooru, Konachan, Gelbooru).
    Automatically enriches untagged Pixiv/X posts via local WD14 ONNX Tagger when ready,
    computes visual pHash, and enforces immutable hard blacklist before saving.
    """

    def __init__(
        self,
        *,
        settings: Settings,
        db: Database,
        booru_client: BooruBridgeClient,
        wallhaven: WallhavenAdapter,
        pixiv: PixivAdapter,
        x_adapter: XAdapter,
        image_proxy: ImageProxyService,
        wd14: WD14TaggerService,
    ) -> None:
        self.settings = settings
        self.db = db
        self.booru_client = booru_client
        self.wallhaven = wallhaven
        self.pixiv = pixiv
        self.x_adapter = x_adapter
        self.image_proxy = image_proxy
        self.wd14 = wd14
        self._bg_task: Optional[asyncio.Task] = None
        self._sync_lock = asyncio.Lock()

    def start_background_loop(self, interval_seconds: int = 1800) -> None:
        if self._bg_task is not None and not self._bg_task.done():
            return
        self._bg_task = asyncio.create_task(self._loop(interval_seconds))

    async def stop(self) -> None:
        if self._bg_task is not None and not self._bg_task.done():
            self._bg_task.cancel()
            try:
                await self._bg_task
            except asyncio.CancelledError:
                pass
            self._bg_task = None

    async def _loop(self, interval_seconds: int) -> None:
        # Initial short delay so gateway startup finishes cleanly first
        await asyncio.sleep(20)
        while True:
            try:
                artists = await self.db.list_followed_artists()
                if artists:
                    await self.sync_all()
            except asyncio.CancelledError:
                raise
            except Exception:
                pass
            await asyncio.sleep(interval_seconds)

    async def sync_artist(self, artist_row: Dict[str, Any]) -> Dict[str, Any]:
        artist_id = int(artist_row["id"])
        source = str(artist_row["source"]).lower()
        handle = str(artist_row["artist_handle"]).strip()
        site_map = await self.db.get_site_runtime_map()
        creds = (site_map.get(source) or {}).get("credentials") or {}

        posts: List[UnifiedPost] = []
        detected_name: Optional[str] = None
        error_msg: Optional[str] = None

        try:
            if source == "pixiv":
                posts, detected_name = await self.pixiv.fetch_user_illusts(
                    user_id=handle, credentials=creds, limit=24
                )
            elif source == "x":
                posts, detected_name = await self.x_adapter.fetch_artist_media(
                    handle=handle, credentials=creds, limit=20
                )
            elif source == "wallhaven":
                posts, _ = await self.wallhaven.search(
                    include_tags=[handle],
                    exclude_tags=[],
                    page=1,
                    safety_mode=SafetyMode.nsfw,
                    credentials=creds,
                    timeout_seconds=8.0,
                )
            else:
                # Any Booru source (safebooru / yandere / konachan / danbooru / gelbooru / etc.)
                posts, _ = await self.booru_client.search_site(
                    site=source,
                    tags=[handle.lower().replace(" ", "_")],
                    page=1,
                    limit=20,
                    safety_mode=SafetyMode.nsfw,
                    credentials=creds,
                    rate_limit_ms=400,
                    timeout_seconds=8.0,
                )
        except Exception as exc:
            error_msg = str(exc)

        saved_count = 0
        ai_tagged_count = 0
        for post in posts:
            # Strict compliance guard BEFORE storage
            if contains_hard_blacklisted_tags([*post.tags, *post.artists]):
                continue

            ai_tagged = False
            phash_val = post.phash
            # For social/untagged posts (X or Pixiv with sparse tags), auto-tag with local WD14 if ready
            needs_ai = (source in ("x", "pixiv") and len(post.tags) < 6) and self.wd14.is_ready
            if needs_ai:
                try:
                    img_bytes = await self.image_proxy.fetch_image_bytes(post.thumb_url, post.source)
                    phash_val = phash_val or await asyncio.to_thread(compute_phash_hex, img_bytes)
                    tag_res = await self.wd14.tag_image(img_bytes)
                    if tag_res.hard_blacklisted:
                        continue
                    merged_tags = list(post.tags)
                    for t in tag_res.tags:
                        if t not in merged_tags:
                            merged_tags.append(t)
                    post.tags = merged_tags
                    # Upgrade safety rating conservatively if WD14 sees higher severity
                    severity = {"general": 0, "sensitive": 1, "questionable": 2, "explicit": 3}
                    if severity.get(tag_res.rating.value, 0) > severity.get(post.rating.value, 0):
                        post.rating = tag_res.rating
                    ai_tagged = True
                    ai_tagged_count += 1
                except Exception:
                    pass

            post.phash = phash_val
            await self.db.save_artist_post(
                artist_id=artist_id,
                post=post,
                ai_tagged=ai_tagged,
            )
            saved_count += 1

        now_iso = datetime.now(timezone.utc).isoformat()
        await self.db.update_artist_sync_meta(
            artist_id=artist_id,
            display_name=detected_name or artist_row.get("display_name") or handle,
            last_synced_at=now_iso,
        )
        return {
            "artistId": artist_id,
            "source": source,
            "artistHandle": handle,
            "syncedCount": saved_count,
            "aiTaggedCount": ai_tagged_count,
            "error": error_msg,
        }

    async def sync_all(self, artist_id: Optional[int] = None) -> List[Dict[str, Any]]:
        async with self._sync_lock:
            artists = await self.db.list_followed_artists()
            if artist_id is not None:
                artists = [a for a in artists if int(a["id"]) == artist_id]
            results: List[Dict[str, Any]] = []
            for a in artists:
                results.append(await self.sync_artist(a))
            return results

    async def get_feed(
        self,
        *,
        safety_mode: SafetyMode,
        artist_id: Optional[int] = None,
        limit: int = 40,
        offset: int = 0,
    ) -> List[UnifiedPost]:
        raw_posts = await self.db.list_artist_feed_posts(
            artist_id=artist_id,
            limit=limit * 2,
            offset=offset,
        )
        soft_blocked = set(await self.db.get_soft_blocked_tags())
        filtered: List[UnifiedPost] = []
        for post in raw_posts:
            allowed = filter_post(
                post,
                safety_mode=safety_mode,
                soft_blocked_tags=soft_blocked,
            )
            if not allowed:
                continue
            filtered.append(post)
            if len(filtered) >= limit:
                break
        return filtered
