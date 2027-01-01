from __future__ import annotations

import time
from contextlib import asynccontextmanager
from typing import Any, Dict, List, Optional

from fastapi import Depends, FastAPI, Header, HTTPException, Query, Response, status
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import StreamingResponse

from app.adapters.booru_client import BooruBridgeClient
from app.adapters.wallhaven_adapter import WallhavenAdapter
from app.core.config import Settings, get_settings
from app.core.schemas import (
    DiagnosticsResponse,
    FavoriteCreateRequest,
    FavoriteItem,
    FavoritesResponse,
    SafetyMode,
    SearchRequest,
    SearchResponse,
    SettingsResponse,
    SettingsUpdateRequest,
    SiteDiagnosticItem,
    TagSuggestion,
    UpdateCheckResponse,
    UpdatePullResponse,
)
from app.core.security import verify_api_token, verify_proxy_access
from app.db.sqlite import Database
from app.services.aggregator import AggregatorService
from app.services.content_filter import (
    HARD_BLACKLIST,
    contains_hard_blacklisted_tags,
    is_hard_blacklisted_tag,
)
from app.services.image_proxy import ImageProxyService
from app.services.updater import UpdaterService


class AppContainer:
    def __init__(self, settings: Settings) -> None:
        self.settings = settings
        self.db = Database(settings.resolved_db_path, settings)
        self.booru_client = BooruBridgeClient(settings)
        self.wallhaven = WallhavenAdapter(settings)
        self.image_proxy = ImageProxyService(settings)
        self.updater = UpdaterService(settings)
        self.aggregator = AggregatorService(
            settings=settings,
            db=self.db,
            booru_client=self.booru_client,
            wallhaven=self.wallhaven,
            image_proxy=self.image_proxy,
        )
        self.started_at = time.time()


def create_app(custom_settings: Optional[Settings] = None) -> FastAPI:
    settings = custom_settings or get_settings()
    container = AppContainer(settings)

    @asynccontextmanager
    async def lifespan(app: FastAPI):
        await container.db.connect()
        app.state.container = container
        try:
            yield
        finally:
            await container.booru_client.close()
            await container.wallhaven.close()
            await container.image_proxy.close()
            await container.updater.close()
            await container.db.close()

    app = FastAPI(
        title="Anime Aggregator Gateway",
        version="0.1.0",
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
            "version": "0.1.0",
            "uptimeSeconds": round(time.time() - c.started_at, 1),
            "booruBridgeOk": bridge_ok,
            "hardBlacklistCount": len(HARD_BLACKLIST),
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
            t0 = time.perf_counter()
            _, posts, _, warn = await c.aggregator._query_single_source(
                site_key=sk,
                runtime_cfg=cfg,
                include_tags=[],
                exclude_tags=[],
                safety_mode=SafetyMode.sfw if not meta.nsfw_only else SafetyMode.nsfw,
                requested_ratings=[],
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

    return app


app = create_app()
