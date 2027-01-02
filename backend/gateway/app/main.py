from __future__ import annotations

import asyncio
import time
from contextlib import asynccontextmanager
from typing import Any, Dict, List, Optional

from fastapi import Depends, FastAPI, Header, HTTPException, Query, Response, status
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import StreamingResponse

from app.adapters.booru_client import BooruBridgeClient
from app.adapters.ehentai_adapter import EHentaiAdapter
from app.adapters.multi_gallery_adapter import MultiGalleryAdapter
from app.adapters.pixiv_adapter import PixivAdapter
from app.adapters.wallhaven_adapter import WallhavenAdapter
from app.adapters.x_adapter import XAdapter
from app.core.config import Settings, get_settings
from app.core.schemas import (
    AiFilterMode,
    ArtistFeedResponse,
    ArtistSyncResponse,
    ArtistSyncResultItem,
    DiagnosticsResponse,
    FavoriteCreateRequest,
    FavoriteItem,
    FavoritesResponse,
    FollowedArtistCreateRequest,
    FollowedArtistItem,
    GalleryDetailResponse,
    GalleryPageImageResponse,
    GallerySearchResponse,
    PixivOAuthExchangeRequest,
    PixivOAuthExchangeResponse,
    PixivOAuthStartResponse,
    SafetyMode,
    SearchRequest,
    SearchResponse,
    SettingsResponse,
    SettingsUpdateRequest,
    SiteConfigUpdate,
    SiteDiagnosticItem,
    TagSuggestion,
    UpdateCheckResponse,
    UpdatePullResponse,
    WD14StatusResponse,
    WD14TagPostRequest,
    WD14TagPostResponse,
)
from app.core.security import verify_api_token, verify_proxy_access
from app.db.sqlite import Database
from app.services.aggregator import AggregatorService
from app.services.content_filter import (
    HARD_BLACKLIST,
    contains_hard_blacklisted_tags,
    is_hard_blacklist_enabled,
    is_hard_blacklisted_tag,
    set_hard_blacklist_enabled,
)
from app.services.image_proxy import ImageProxyService
from app.services.phash import compute_phash_hex
from app.services.updater import UpdaterService
from app.services.wd14_tagger import WD14TaggerService
from app.workers.artist_sync import ArtistSyncWorker


class AppContainer:
    def __init__(self, settings: Settings) -> None:
        self.settings = settings
        self.db = Database(settings.resolved_db_path, settings)
        self.booru_client = BooruBridgeClient(settings)
        self.wallhaven = WallhavenAdapter(settings)
        self.pixiv = PixivAdapter(settings)
        self.x_adapter = XAdapter(settings)
        self.ehentai = EHentaiAdapter(settings)
        self.multi_gallery = MultiGalleryAdapter(settings)
        self.image_proxy = ImageProxyService(settings)
        self.wd14 = WD14TaggerService(settings)
        self.updater = UpdaterService(settings)
        self.aggregator = AggregatorService(
            settings=settings,
            db=self.db,
            booru_client=self.booru_client,
            wallhaven=self.wallhaven,
            image_proxy=self.image_proxy,
            pixiv=self.pixiv,
        )
        self.artist_sync = ArtistSyncWorker(
            settings=settings,
            db=self.db,
            booru_client=self.booru_client,
            wallhaven=self.wallhaven,
            pixiv=self.pixiv,
            x_adapter=self.x_adapter,
            image_proxy=self.image_proxy,
            wd14=self.wd14,
        )
        self.started_at = time.time()


def create_app(custom_settings: Optional[Settings] = None) -> FastAPI:
    settings = custom_settings or get_settings()
    container = AppContainer(settings)

    @asynccontextmanager
    async def lifespan(app: FastAPI):
        await container.db.connect()
        set_hard_blacklist_enabled(await container.db.get_hard_blacklist_enabled())
        container.artist_sync.start_background_loop()
        app.state.container = container
        try:
            yield
        finally:
            await container.artist_sync.stop()
            await container.booru_client.close()
            await container.wallhaven.close()
            await container.pixiv.close()
            await container.x_adapter.close()
            await container.ehentai.close()
            await container.multi_gallery.close()
            await container.image_proxy.close()
            await container.updater.close()
            await container.db.close()

    app = FastAPI(
        title="Anime Aggregator Gateway",
        version=settings.app_version,
        lifespan=lifespan,
    )

    app.add_middleware(
        CORSMiddleware,
        allow_origins=["*"],
        allow_credentials=False,
        allow_methods=["*"],
        allow_headers=["*"],
    )

    def get_container() -> AppContainer:
        return container

    def get_app_settings() -> Settings:
        return settings

    def require_token(
        x_api_token: Optional[str] = Header(default=None, alias="X-API-Token"),
        token_query: Optional[str] = Query(default=None, alias="token"),
    ) -> str:
        return verify_api_token(
            x_api_token=x_api_token,
            token_query=token_query,
            settings=settings,
        )

    @app.get("/api/v1/health")
    async def health_check(c: AppContainer = Depends(get_container)) -> Dict[str, Any]:
        bridge_ok = False
        bridge_info: Optional[Dict[str, Any]] = None
        try:
            bridge_info = await c.booru_client.health()
            bridge_ok = bridge_info.get("status") == "ok"
        except Exception:
            bridge_ok = False
        return {
            "status": "ok",
            "service": "anime-aggregator-gateway",
            "version": settings.app_version,
            "uptimeSeconds": round(time.time() - c.started_at, 1),
            "booruBridgeOk": bridge_ok,
            "hardBlacklistCount": len(HARD_BLACKLIST),
            "wd14Ready": c.wd14.is_ready,
        }

    @app.get("/api/v1/diagnostics", response_model=DiagnosticsResponse)
    async def run_diagnostics(
        _token: str = Depends(require_token),
        c: AppContainer = Depends(get_container),
        s: Settings = Depends(get_app_settings),
    ) -> DiagnosticsResponse:
        import asyncio
        import socket
        from urllib.parse import urlparse

        bridge_ok = False
        try:
            b_info = await c.booru_client.health()
            bridge_ok = b_info.get("status") == "ok"
        except Exception:
            bridge_ok = False

        proxy_url = s.effective_proxy
        proxy_ok: Optional[bool] = None
        if proxy_url:
            try:
                p = urlparse(proxy_url)
                host = p.hostname or "127.0.0.1"
                port = p.port or 7890
                with socket.create_connection((host, port), timeout=1.5):
                    proxy_ok = True
            except Exception:
                proxy_ok = False

        safety_mode = await c.db.get_safety_mode()
        site_map = await c.db.get_site_runtime_map()

        async def _probe_site(sk: str, cfg: Dict[str, Any]):
            meta = cfg["meta"]
            if not cfg["enabled"]:
                return (
                    SiteDiagnosticItem(
                        site_key=sk,
                        display_name=meta.display_name,
                        enabled=False,
                        ok=True,
                        status_note="未启用",
                    ),
                    None,
                )
            if sk == "x":
                has_creds = bool(cfg["credentials"].get("auth_token") and cfg["credentials"].get("ct0"))
                return (
                    SiteDiagnosticItem(
                        site_key=sk,
                        display_name=meta.display_name,
                        enabled=True,
                        ok=has_creds,
                        status_note="已配置 Cookie（画师追更可用）" if has_creds else "需配置 auth_token / ct0",
                    ),
                    None,
                )
            if sk == "ehentai":
                t0 = time.perf_counter()
                try:
                    g_items, _ = await c.ehentai.search_galleries(
                        query="",
                        page=1,
                        safety_mode=SafetyMode.sfw,
                        credentials=cfg["credentials"],
                        soft_blocked_tags=[],
                    )
                    ms = int((time.perf_counter() - t0) * 1000)
                    return (
                        SiteDiagnosticItem(
                            site_key=sk,
                            display_name=meta.display_name,
                            enabled=True,
                            ok=len(g_items) > 0,
                            latency_ms=ms,
                            item_count=len(g_items),
                            status_note="图集通道正常" if g_items else "返回空图集列表",
                        ),
                        None,
                    )
                except Exception as exc:
                    ms = int((time.perf_counter() - t0) * 1000)
                    return (
                        SiteDiagnosticItem(
                            site_key=sk,
                            display_name=meta.display_name,
                            enabled=True,
                            ok=False,
                            latency_ms=ms,
                            status_note=str(exc)[:120],
                        ),
                        None,
                    )
            t0 = time.perf_counter()
            _, posts, _, warn = await c.aggregator._query_single_source(
                site_key=sk,
                runtime_cfg=cfg,
                include_tags=[],
                exclude_tags=[],
                safety_mode=SafetyMode.sfw if not meta.nsfw_only else SafetyMode.nsfw,
                requested_ratings=[],
                ai_filter=AiFilterMode.all,
                page=1,
                per_source_limit=3,
            )
            ms = int((time.perf_counter() - t0) * 1000)
            thumb_sample = None
            if posts:
                thumb_sample = c.aggregator._make_proxy_url(posts[0].thumb_url, posts[0].source, "thumb")
            if warn:
                return (
                    SiteDiagnosticItem(
                        site_key=sk,
                        display_name=meta.display_name,
                        enabled=True,
                        ok=False,
                        latency_ms=ms,
                        item_count=len(posts),
                        status_note=f"{warn.code}: {warn.message}",
                    ),
                    thumb_sample,
                )
            return (
                SiteDiagnosticItem(
                    site_key=sk,
                    display_name=meta.display_name,
                    enabled=True,
                    ok=len(posts) > 0,
                    latency_ms=ms,
                    item_count=len(posts),
                    status_note="正常" if posts else "返回空列表（可能需要 API Key）",
                ),
                thumb_sample,
            )

        results = await asyncio.gather(
            *[_probe_site(sk, cfg) for sk, cfg in site_map.items()],
            return_exceptions=False,
        )
        site_items = [r[0] for r in results]
        sample_thumb = next((r[1] for r in results if r[1]), None)

        return DiagnosticsResponse(
            gateway_ok=True,
            gateway_version=s.app_version,
            booru_bridge_ok=bridge_ok,
            proxy_configured=proxy_url,
            proxy_reachable=proxy_ok,
            safety_mode=safety_mode,
            sample_thumb_url=sample_thumb,
            sites=site_items,
        )

    @app.post("/api/v1/search", response_model=SearchResponse)
    async def search_posts(
        req: SearchRequest,
        _token: str = Depends(require_token),
        c: AppContainer = Depends(get_container),
    ) -> SearchResponse:
        return await c.aggregator.search(req)

    @app.get("/api/v1/proxy/image")
    async def proxy_image(
        url: str = Query(..., description="Target image URL"),
        source: str = Query(default="generic"),
        kind: str = Query(default="thumb", pattern="^(thumb|sample|original)$"),
        sig: Optional[str] = Query(default=None),
        token: Optional[str] = Query(default=None),
        x_api_token: Optional[str] = Header(default=None, alias="X-API-Token"),
        c: AppContainer = Depends(get_container),
        s: Settings = Depends(get_app_settings),
    ):
        verify_proxy_access(
            url=url,
            source=source,
            kind=kind,
            sig=sig,
            x_api_token=x_api_token,
            token_query=token,
            settings=s,
        )
        try:
            if kind == "thumb":
                data, content_type, hit = await c.image_proxy.get_thumbnail_webp(url, source)
                return Response(
                    content=data,
                    media_type=content_type,
                    headers={
                        "Cache-Control": "public, max-age=86400",
                        "X-Image-Cache": "HIT" if hit else "MISS",
                    },
                )
            stream, content_type, content_length = await c.image_proxy.stream_passthrough(url, source)
            headers = {"Cache-Control": "public, max-age=3600"}
            if content_length:
                headers["Content-Length"] = content_length
            return StreamingResponse(stream, media_type=content_type, headers=headers)
        except ValueError as exc:
            raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail=str(exc)) from exc
        except Exception as exc:
            raise HTTPException(
                status_code=status.HTTP_502_BAD_GATEWAY,
                detail=f"Failed to fetch upstream image: {exc}",
            ) from exc

    @app.get("/api/v1/tags/autocomplete", response_model=List[TagSuggestion])
    async def autocomplete_tags(
        q: str = Query(..., min_length=1, max_length=100),
        limit: int = Query(default=12, ge=1, le=30),
        _token: str = Depends(require_token),
        c: AppContainer = Depends(get_container),
    ) -> List[TagSuggestion]:
        local_matches = await c.db.search_tag_aliases(q, limit=limit)
        seen: set[str] = set()
        merged: List[TagSuggestion] = []
        for m in local_matches:
            if m.tag not in seen:
                seen.add(m.tag)
                merged.append(m)

        # Query Booru autocomplete for ASCII/English prefixes
        if q.isascii() and len(merged) < limit:
            remote = await c.booru_client.autocomplete(q, limit=limit)
            for r in remote:
                if is_hard_blacklisted_tag(r.tag) or r.tag in seen:
                    continue
                seen.add(r.tag)
                merged.append(r)
                if len(merged) >= limit:
                    break
        return merged[:limit]

    @app.get("/api/v1/favorites", response_model=FavoritesResponse)
    async def list_favorites(
        collection: Optional[str] = Query(default=None),
        q: Optional[str] = Query(default=None),
        safety_mode: Optional[SafetyMode] = Query(default=None, alias="safetyMode"),
        limit: int = Query(default=100, ge=1, le=500),
        offset: int = Query(default=0, ge=0),
        _token: str = Depends(require_token),
        c: AppContainer = Depends(get_container),
    ) -> FavoritesResponse:
        effective_mode = safety_mode or await c.db.get_safety_mode()
        items, collections, total = await c.db.list_favorites(
            safety_mode=effective_mode,
            collection_name=collection,
            query=q,
            limit=limit,
            offset=offset,
        )
        return FavoritesResponse(items=items, collections=collections, total=total)

    @app.post("/api/v1/favorites", response_model=FavoriteItem, status_code=status.HTTP_201_CREATED)
    async def add_favorite(
        req: FavoriteCreateRequest,
        _token: str = Depends(require_token),
        c: AppContainer = Depends(get_container),
    ) -> FavoriteItem:
        if contains_hard_blacklisted_tags(req.post.tags):
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail="Cannot save post containing prohibited hard-blacklisted tags.",
            )
        return await c.db.upsert_favorite(req.post, collection_name=req.collection_name)

    @app.delete("/api/v1/favorites/{uid:path}")
    async def remove_favorite(
        uid: str,
        _token: str = Depends(require_token),
        c: AppContainer = Depends(get_container),
    ) -> Dict[str, Any]:
        deleted = await c.db.delete_favorite(uid)
        if not deleted:
            raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Favorite not found")
        return {"deleted": True, "uid": uid}

    @app.get("/api/v1/settings", response_model=SettingsResponse)
    async def get_all_settings(
        _token: str = Depends(require_token),
        c: AppContainer = Depends(get_container),
    ) -> SettingsResponse:
        return SettingsResponse(
            safety_mode=await c.db.get_safety_mode(),
            soft_blocked_tags=await c.db.get_soft_blocked_tags(),
            hard_blacklist_count=len(HARD_BLACKLIST),
            hard_blacklist_enforced=is_hard_blacklist_enabled(),
            sites=await c.db.get_site_configs(),
            cache_stats=c.image_proxy.get_cache_stats(),
        )

    @app.put("/api/v1/settings", response_model=SettingsResponse)
    async def update_all_settings(
        req: SettingsUpdateRequest,
        _token: str = Depends(require_token),
        c: AppContainer = Depends(get_container),
    ) -> SettingsResponse:
        if req.safety_mode is not None:
            await c.db.set_safety_mode(req.safety_mode)
        if req.soft_blocked_tags is not None:
            await c.db.replace_soft_blocked_tags(req.soft_blocked_tags)
        if req.hard_blacklist_enabled is not None:
            await c.db.set_hard_blacklist_enabled(req.hard_blacklist_enabled)
            set_hard_blacklist_enabled(req.hard_blacklist_enabled)
        if req.sites:
            await c.db.update_site_configs(req.sites)
        c.aggregator.invalidate_caches()
        return await get_all_settings(_token=_token, c=c)

    @app.delete("/api/v1/cache")
    async def clear_image_cache(
        _token: str = Depends(require_token),
        c: AppContainer = Depends(get_container),
    ) -> Dict[str, Any]:
        removed = await c.image_proxy.clear_cache()
        return {"clearedFiles": removed, "cacheStats": c.image_proxy.get_cache_stats()}

    @app.get("/api/v1/updates/check", response_model=UpdateCheckResponse)
    async def check_github_updates(
        client_version: Optional[str] = Query(default=None, alias="clientVersion"),
        _token: str = Depends(require_token),
        c: AppContainer = Depends(get_container),
    ) -> UpdateCheckResponse:
        return await c.updater.check_updates(client_version=client_version)

    @app.post("/api/v1/updates/pull", response_model=UpdatePullResponse)
    async def pull_github_updates(
        _token: str = Depends(require_token),
        c: AppContainer = Depends(get_container),
    ) -> UpdatePullResponse:
        return await c.updater.pull_backend_updates()

    @app.get("/api/v1/updates/download")
    async def download_release_asset_proxy(
        url: str = Query(..., description="Official GitHub Release asset URL"),
        name: str = Query(default="app-release.apk"),
        sig: Optional[str] = Query(default=None),
        token: Optional[str] = Query(default=None),
        x_api_token: Optional[str] = Header(default=None, alias="X-API-Token"),
        c: AppContainer = Depends(get_container),
        s: Settings = Depends(get_app_settings),
    ):
        verify_proxy_access(
            url=url,
            source="github_release",
            kind="release",
            sig=sig,
            x_api_token=x_api_token,
            token_query=token,
            settings=s,
        )
        safe_name = "".join(ch for ch in name if ch.isalnum() or ch in "._-") or "release-asset.bin"
        try:
            stream, content_type, content_length = await c.updater.stream_release_asset(
                url=url, file_name=safe_name
            )
            headers = {
                "Content-Disposition": f'attachment; filename="{safe_name}"',
                "Cache-Control": "no-store",
            }
            if content_length:
                headers["Content-Length"] = content_length
            return StreamingResponse(stream, media_type=content_type, headers=headers)
        except ValueError as exc:
            raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail=str(exc)) from exc
        except Exception as exc:
            raise HTTPException(
                status_code=status.HTTP_502_BAD_GATEWAY,
                detail=f"Failed to relay GitHub release asset: {exc}",
            ) from exc

    # ---- Phase 3: Followed Artists & Sync Feed ----

    @app.get("/api/v1/artists", response_model=List[FollowedArtistItem])
    async def list_artists(
        _token: str = Depends(require_token),
        c: AppContainer = Depends(get_container),
    ) -> List[FollowedArtistItem]:
        rows = await c.db.list_followed_artists()
        return [FollowedArtistItem(**r) for r in rows]

    @app.post("/api/v1/artists", response_model=FollowedArtistItem, status_code=status.HTTP_201_CREATED)
    async def follow_artist(
        req: FollowedArtistCreateRequest,
        _token: str = Depends(require_token),
        c: AppContainer = Depends(get_container),
    ) -> FollowedArtistItem:
        if is_hard_blacklisted_tag(req.artist_handle):
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail="Prohibited artist identifier rejected by safety policy.",
            )
        row = await c.db.follow_artist(
            source=req.source,
            artist_handle=req.artist_handle,
            display_name=req.display_name,
        )
        # Trigger an immediate non-blocking sync for this newly followed artist
        try:
            await c.artist_sync.sync_artist(row)
            rows = await c.db.list_followed_artists()
            for r in rows:
                if r["id"] == row["id"]:
                    row = r
                    break
        except Exception:
            pass
        return FollowedArtistItem(**row)

    @app.delete("/api/v1/artists/{artist_id}")
    async def unfollow_artist(
        artist_id: int,
        _token: str = Depends(require_token),
        c: AppContainer = Depends(get_container),
    ) -> Dict[str, Any]:
        deleted = await c.db.unfollow_artist(artist_id)
        if not deleted:
            raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Artist not found")
        return {"deleted": True, "artistId": artist_id}

    @app.post("/api/v1/artists/sync", response_model=ArtistSyncResponse)
    async def sync_followed_artists(
        artist_id: Optional[int] = Query(default=None, alias="artistId"),
        _token: str = Depends(require_token),
        c: AppContainer = Depends(get_container),
    ) -> ArtistSyncResponse:
        raw_results = await c.artist_sync.sync_all(artist_id=artist_id)
        items = [
            ArtistSyncResultItem(
                artist_id=r["artistId"],
                source=r["source"],
                artist_handle=r["artistHandle"],
                synced_count=r["syncedCount"],
                ai_tagged_count=r["aiTaggedCount"],
                error=r["error"],
            )
            for r in raw_results
        ]
        return ArtistSyncResponse(
            results=items,
            total_synced=sum(i.synced_count for i in items),
        )

    @app.get("/api/v1/artists/feed", response_model=ArtistFeedResponse)
    async def get_artist_feed(
        artist_id: Optional[int] = Query(default=None, alias="artistId"),
        safety_mode: Optional[SafetyMode] = Query(default=None, alias="safetyMode"),
        limit: int = Query(default=40, ge=1, le=100),
        offset: int = Query(default=0, ge=0),
        _token: str = Depends(require_token),
        c: AppContainer = Depends(get_container),
    ) -> ArtistFeedResponse:
        effective_mode = safety_mode or await c.db.get_safety_mode()
        posts = await c.artist_sync.get_feed(
            safety_mode=effective_mode,
            artist_id=artist_id,
            limit=limit,
            offset=offset,
        )
        proxied = [c.aggregator._rewrite_post_urls(p) for p in posts]
        artists = [FollowedArtistItem(**r) for r in await c.db.list_followed_artists()]
        return ArtistFeedResponse(
            items=proxied,
            artists=artists,
            applied_safety_mode=effective_mode,
        )

    # ---- Phase 3: Multi-Source Galleries & Manga Reader (Yande.re / Konachan Pools, IMHentai, E-Hentai) ----

    def _gallery_proxy_source(gallery_source: str) -> str:
        if gallery_source == "yandere_pool":
            return "yandere"
        if gallery_source == "konachan_pool":
            return "konachan"
        if gallery_source == "imhentai":
            return "imhentai"
        return "ehentai"

    @app.get("/api/v1/galleries/search", response_model=GallerySearchResponse)
    async def search_galleries(
        q: str = Query(default=""),
        page: int = Query(default=1, ge=1, le=200),
        source: str = Query(default="yandere_pool"),
        safety_mode: Optional[SafetyMode] = Query(default=None, alias="safetyMode"),
        _token: str = Depends(require_token),
        c: AppContainer = Depends(get_container),
    ) -> GallerySearchResponse:
        effective_mode = safety_mode or await c.db.get_safety_mode()
        site_map = await c.db.get_site_runtime_map()
        eh_creds = (site_map.get("ehentai") or {}).get("credentials") or {}
        using_ex = bool(
            source == "ehentai"
            and eh_creds.get("ipb_member_id")
            and eh_creds.get("ipb_pass_hash")
            and eh_creds.get("igneous")
        )
        soft_blocked = await c.db.get_soft_blocked_tags()

        # Translate non-ASCII Chinese query for gallery search as well
        search_q = q.strip()
        if search_q and not search_q.isascii():
            mapped = await c.db.resolve_alias(search_q)
            if mapped:
                search_q = mapped.replace("_", " ")

        proxy_src = _gallery_proxy_source(source)
        try:
            warning: Optional[str] = None
            if source in ("yandere_pool", "konachan_pool"):
                items, next_cursor = await c.multi_gallery.search_moebooru_pools(
                    source=source,
                    query=search_q,
                    page=page,
                    safety_mode=effective_mode,
                    soft_blocked_tags=soft_blocked,
                )
            elif source == "imhentai":
                items, next_cursor, warning = await c.multi_gallery.search_imhentai(
                    query=search_q,
                    page=page,
                    safety_mode=effective_mode,
                    soft_blocked_tags=soft_blocked,
                )
            else:
                items, next_cursor = await c.ehentai.search_galleries(
                    query=search_q,
                    page=page,
                    safety_mode=effective_mode,
                    credentials=eh_creds,
                    soft_blocked_tags=soft_blocked,
                )

            # Rewrite cover thumbnails through signed local WebP proxy
            for g in items:
                if g.thumb_url:
                    g.thumb_url = c.aggregator._make_proxy_url(g.thumb_url, proxy_src, "thumb")
            return GallerySearchResponse(
                source=source,
                items=items,
                next_cursor=next_cursor,
                applied_safety_mode=effective_mode,
                using_exhentai=using_ex,
                warning=warning,
            )
        except Exception as exc:
            return GallerySearchResponse(
                source=source,
                items=[],
                next_cursor=None,
                applied_safety_mode=effective_mode,
                using_exhentai=using_ex,
                warning=f"图集拉取失败: {exc}",
            )

    @app.get("/api/v1/galleries/{gid}/{token}", response_model=GalleryDetailResponse)
    async def get_gallery_detail(
        gid: int,
        token: str,
        page: int = Query(default=1, ge=1, le=200),
        source: str = Query(default="ehentai"),
        safety_mode: Optional[SafetyMode] = Query(default=None, alias="safetyMode"),
        _token: str = Depends(require_token),
        c: AppContainer = Depends(get_container),
    ) -> GalleryDetailResponse:
        # Backward compatibility for v3.0.0/v3.0.1 clients that don't pass `?source=`
        if source == "ehentai" and token in ("yandere_pool", "konachan_pool", "imhentai"):
            source = token
        effective_mode = safety_mode or await c.db.get_safety_mode()
        site_map = await c.db.get_site_runtime_map()
        eh_creds = (site_map.get("ehentai") or {}).get("credentials") or {}
        soft_blocked = await c.db.get_soft_blocked_tags()
        proxy_src = _gallery_proxy_source(source)
        try:
            if source in ("yandere_pool", "konachan_pool"):
                detail = await c.multi_gallery.get_moebooru_pool_detail(
                    source=source,
                    gid=gid,
                    safety_mode=effective_mode,
                    soft_blocked_tags=soft_blocked,
                )
            elif source == "imhentai":
                detail = await c.multi_gallery.get_imhentai_detail(
                    gid=gid,
                    safety_mode=effective_mode,
                    soft_blocked_tags=soft_blocked,
                )
            else:
                detail = await c.ehentai.get_gallery_detail(
                    gid=gid,
                    token=token,
                    page=page,
                    safety_mode=effective_mode,
                    credentials=eh_creds,
                )
            if detail.gallery.thumb_url:
                detail.gallery.thumb_url = c.aggregator._make_proxy_url(
                    detail.gallery.thumb_url, proxy_src, "thumb"
                )
            for pg in detail.pages:
                if pg.image_url:
                    pg.image_url = c.aggregator._make_proxy_url(pg.image_url, proxy_src, "sample")
            return detail
        except PermissionError as exc:
            raise HTTPException(status_code=status.HTTP_403_FORBIDDEN, detail=str(exc)) from exc
        except ValueError as exc:
            raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail=str(exc)) from exc
        except Exception as exc:
            raise HTTPException(status_code=status.HTTP_502_BAD_GATEWAY, detail=str(exc)) from exc

    @app.get("/api/v1/galleries/{gid}/{page_token}/page/{page_num}", response_model=GalleryPageImageResponse)
    async def get_gallery_page_image(
        gid: int,
        page_token: str,
        page_num: int,
        _token: str = Depends(require_token),
        c: AppContainer = Depends(get_container),
    ) -> GalleryPageImageResponse:
        # Backward compatibility for v3.0.0/v3.0.1 clients opening multi-source galleries
        if ":" in page_token and len(page_token.split(":")) == 4:
            srv, d, lid, ext = page_token.split(":")
            raw_img_url = f"https://m{srv}.imhentai.xxx/{d}/{lid}/{page_num}.{ext}"
            proxied_url = c.aggregator._make_proxy_url(raw_img_url, "imhentai", "sample")
            return GalleryPageImageResponse(gid=gid, page_num=page_num, image_url=proxied_url)
        if page_token.isdigit():
            # Moebooru pool post ID (yandere / konachan)
            for src in ("yandere_pool", "konachan_pool"):
                cached_pool = c.multi_gallery._pool_cache.get((src, gid))
                if cached_pool:
                    for post in cached_pool[1].get("posts") or []:
                        if str(post.get("id")) == page_token:
                            raw_img_url = str(post.get("sample_url") or post.get("file_url") or "")
                            if raw_img_url.startswith("//"):
                                raw_img_url = f"https:{raw_img_url}"
                            if raw_img_url:
                                p_src = "konachan" if src == "konachan_pool" else "yandere"
                                proxied_url = c.aggregator._make_proxy_url(raw_img_url, p_src, "sample")
                                return GalleryPageImageResponse(gid=gid, page_num=page_num, image_url=proxied_url)
            # Fallback: fetch Yande.re pool detail directly
            detail = await c.multi_gallery.get_moebooru_pool_detail(
                source="yandere_pool",
                gid=gid,
                safety_mode=SafetyMode.nsfw,
                soft_blocked_tags=[],
            )
            for pg in detail.pages:
                if pg.page_token == page_token and pg.image_url:
                    proxied_url = c.aggregator._make_proxy_url(pg.image_url, "yandere", "sample")
                    return GalleryPageImageResponse(gid=gid, page_num=page_num, image_url=proxied_url)

        site_map = await c.db.get_site_runtime_map()
        eh_creds = (site_map.get("ehentai") or {}).get("credentials") or {}
        try:
            raw_img_url = await c.ehentai.resolve_page_image_url(
                gid=gid,
                page_token=page_token,
                page_num=page_num,
                credentials=eh_creds,
            )
            proxied_url = c.aggregator._make_proxy_url(raw_img_url, "ehentai", "sample")
            return GalleryPageImageResponse(
                gid=gid,
                page_num=page_num,
                image_url=proxied_url,
            )
        except Exception as exc:
            raise HTTPException(status_code=status.HTTP_502_BAD_GATEWAY, detail=str(exc)) from exc

    # ---- Phase 3: Local WD14 / WD v3 ONNX Auto-Tagger ----

    @app.get("/api/v1/ai/wd14/status", response_model=WD14StatusResponse)
    async def wd14_status(
        _token: str = Depends(require_token),
        c: AppContainer = Depends(get_container),
    ) -> WD14StatusResponse:
        return WD14StatusResponse(**c.wd14.status_dict())

    @app.post("/api/v1/ai/wd14/download", response_model=WD14StatusResponse)
    async def wd14_download_model(
        _token: str = Depends(require_token),
        c: AppContainer = Depends(get_container),
    ) -> WD14StatusResponse:
        return WD14StatusResponse(**c.wd14.start_download_background())

    @app.post("/api/v1/ai/wd14/tag", response_model=WD14TagPostResponse)
    async def wd14_tag_post(
        req: WD14TagPostRequest,
        _token: str = Depends(require_token),
        c: AppContainer = Depends(get_container),
    ) -> WD14TagPostResponse:
        if not c.wd14.is_ready:
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="WD14 模型尚未就绪，请先在「设置 → 本地 AI 打标引擎」中点击一键下载模型。",
            )
        # Extract raw upstream URL if client passed a proxied /api/v1/proxy/image?url=... URL
        from urllib.parse import parse_qs, urlparse

        target_url = req.post.sample_url or req.post.thumb_url or req.post.original_url
        if "/api/v1/proxy/image" in target_url:
            qs = parse_qs(urlparse(target_url).query)
            if qs.get("url"):
                target_url = qs["url"][0]

        try:
            img_bytes = await c.image_proxy.fetch_image_bytes(target_url, req.post.source)
            phash_val = await asyncio.to_thread(compute_phash_hex, img_bytes)
            res = await c.wd14.tag_image(
                img_bytes,
                general_threshold=req.general_threshold,
                character_threshold=req.character_threshold,
            )
        except Exception as exc:
            raise HTTPException(status_code=status.HTTP_502_BAD_GATEWAY, detail=f"WD14 推理失败: {exc}") from exc

        existing = set(req.post.tags)
        added = [t for t in res.tags if t not in existing]
        merged = list(req.post.tags) + added

        updated_post = req.post.model_copy(deep=True)
        updated_post.tags = merged
        updated_post.phash = phash_val or updated_post.phash
        if not res.hard_blacklisted:
            await c.db.update_post_ai_tags(post=updated_post, phash=phash_val)

        return WD14TagPostResponse(
            uid=req.post.uid,
            added_tags=added,
            all_tags=merged,
            characters=res.characters,
            inferred_rating=res.rating,
            rating_scores=res.rating_scores,
            hard_blacklisted=res.hard_blacklisted,
            phash=phash_val,
            provider=res.provider,
        )

    # ---- Phase 3.1: In-App Pixiv OAuth PKCE Login ----

    @app.post("/api/v1/auth/pixiv/start", response_model=PixivOAuthStartResponse)
    async def pixiv_oauth_start(
        _token: str = Depends(require_token),
        c: AppContainer = Depends(get_container),
    ) -> PixivOAuthStartResponse:
        info = c.pixiv.start_pkce_login()
        return PixivOAuthStartResponse(
            state_id=info["stateId"],
            login_url=info["loginUrl"],
            callback_prefix=info["callbackPrefix"],
        )

    @app.post("/api/v1/auth/pixiv/exchange", response_model=PixivOAuthExchangeResponse)
    async def pixiv_oauth_exchange(
        req: PixivOAuthExchangeRequest,
        _token: str = Depends(require_token),
        c: AppContainer = Depends(get_container),
    ) -> PixivOAuthExchangeResponse:
        try:
            res = await c.pixiv.exchange_pkce_code(
                state_id=req.state_id,
                raw_code=req.code,
            )
        except ValueError as exc:
            raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail=str(exc)) from exc
        except Exception as exc:
            raise HTTPException(status_code=status.HTTP_502_BAD_GATEWAY, detail=str(exc)) from exc

        token_val = res["refreshToken"]
        await c.db.update_site_configs(
            [
                SiteConfigUpdate(
                    site_key="pixiv",
                    enabled=True,
                    credentials={"refresh_token": token_val},
                )
            ]
        )
        c.aggregator.invalidate_caches()
        preview = (
            f"{token_val[:6]}...{token_val[-4:]}" if len(token_val) > 12 else "***"
        )
        display_user = res["userName"] or res["account"] or res["userId"]
        return PixivOAuthExchangeResponse(
            success=True,
            user_id=res["userId"],
            user_name=res["userName"],
            account=res["account"],
            token_preview=preview,
            message=f"Pixiv 账号「{display_user}」登录成功，refresh_token 已自动保存并生效！",
        )

    return app


app = create_app()
