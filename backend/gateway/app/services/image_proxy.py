from __future__ import annotations

import asyncio
import hashlib
import io
import ipaddress
import os
import time
from collections import OrderedDict
from pathlib import Path
from typing import AsyncIterator, Dict, Iterable, Optional, Tuple
from urllib.parse import urlparse

import httpx
from PIL import Image

from app.core.config import Settings
from app.services.phash import compute_phash_hex

try:
    from curl_cffi.requests import AsyncSession as CurlAsyncSession

    HAS_CURL_CFFI = True
except Exception:
    CurlAsyncSession = None
    HAS_CURL_CFFI = False

# Allowed image CDN / source host suffixes (SSRF protection)
ALLOWED_IMAGE_HOST_SUFFIXES: Tuple[str, ...] = (
    "donmai.us",
    "danbooru.donmai.us",
    "gelbooru.com",
    "safebooru.org",
    "rule34.xxx",
    "xbooru.com",
    "yande.re",
    "konachan.com",
    "konachan.net",
    "e621.net",
    "e926.net",
    "wallhaven.cc",
    "pximg.net",
    "pixiv.net",
    "twimg.com",
    "bsky.app",
    "bsky.network",
    "zerochan.net",
    "sankakucomplex.com",
    "sankakuatic.com",
    "ehgt.org",
    "e-hentai.org",
    "exhentai.org",
    "hath.network",
    "imhentai.xxx",
)

SOURCE_REFERERS: Dict[str, str] = {
    "danbooru": "https://danbooru.donmai.us/",
    "gelbooru": "https://gelbooru.com/",
    "safebooru": "https://safebooru.org/",
    "rule34": "https://rule34.xxx/",
    "xbooru": "https://xbooru.com/",
    "yandere": "https://yande.re/",
    "konachan": "https://konachan.com/",
    "e621": "https://e621.net/",
    "wallhaven": "https://wallhaven.cc/",
    "pixiv": "https://www.pixiv.net/",
    "x": "https://x.com/",
    "ehentai": "https://e-hentai.org/",
    "imhentai": "https://imhentai.xxx/",
}

BROWSER_UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
    "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
)


def validate_proxy_target_url(url: str) -> str:
    """Strictly validates target URL to prevent SSRF against LAN/loopback/internal services."""
    parsed = urlparse(url)
    if parsed.scheme not in ("http", "https"):
        raise ValueError("Only http/https image URLs are allowed")
    host = (parsed.hostname or "").strip().lower()
    if not host:
        raise ValueError("Missing hostname")

    # Reject raw IP addresses (prevents 127.0.0.1, 192.168.x.x, 169.254.169.254, ::1, etc.)
    try:
        ipaddress.ip_address(host)
        raise ValueError("Direct IP targets are blocked for security")
    except ValueError as exc:
        if "Direct IP targets" in str(exc):
            raise

    if host in ("localhost",) or host.endswith(".local") or host.endswith(".internal"):
        raise ValueError("Localhost/internal hostnames are blocked")

    if not any(host == suffix or host.endswith(f".{suffix}") for suffix in ALLOWED_IMAGE_HOST_SUFFIXES):
        raise ValueError(f"Host '{host}' is not in the allowed image domain list")

    return url


def build_upstream_headers(source: str, url: str, settings: Settings) -> Dict[str, str]:
    headers = {
        "User-Agent": settings.e621_user_agent if source == "e621" else BROWSER_UA,
        "Accept": "image/avif,image/webp,image/apng,image/*,*/*;q=0.8",
    }
    referer = SOURCE_REFERERS.get(source)
    if not referer:
        parsed = urlparse(url)
        if parsed.scheme and parsed.netloc:
            referer = f"{parsed.scheme}://{parsed.netloc}/"
    if referer:
        headers["Referer"] = referer
    return headers


def convert_to_webp_thumbnail(raw_bytes: bytes, max_edge: int = 440, quality: int = 76) -> bytes:
    """Converts downloaded thumbnail bytes to fast, compact WebP in memory."""
    with Image.open(io.BytesIO(raw_bytes)) as img:
        if getattr(img, "is_animated", False):
            img.seek(0)
        if img.mode not in ("RGB", "RGBA"):
            img = img.convert("RGBA" if "A" in img.getbands() else "RGB")
        img.thumbnail((max_edge, max_edge), Image.Resampling.BILINEAR)
        out = io.BytesIO()
        # method=1 encodes ~4x faster than method=4 with minimal size difference
        img.save(out, format="WEBP", quality=quality, method=1)
        return out.getvalue()


class ImageProxyService:
    def __init__(self, settings: Settings) -> None:
        self.settings = settings
        self.cache_dir: Path = settings.resolved_cache_dir
        self.cache_dir.mkdir(parents=True, exist_ok=True)
        self.max_bytes = int(settings.image_cache_max_gb * 1024 * 1024 * 1024)
        self.ttl_seconds = int(settings.image_cache_ttl_days * 86400)
        self._evict_lock = asyncio.Lock()
        self._last_evict_ts = 0.0

        # Hot in-memory LRU thumbnail cache (avoids even disk reads for active scroll session)
        self._mem_cache: OrderedDict[str, Tuple[bytes, str]] = OrderedDict()
        self._mem_cache_max = 300
        # Visual pHash cache (url -> 64-bit hex pHash) for cross-site perceptual deduplication
        self._phash_cache: OrderedDict[str, str] = OrderedDict()
        self._phash_cache_max = 2000

        # In-flight request deduplication (prevents duplicate upstream fetches when pre-warming + client collide)
        self._inflight: Dict[str, asyncio.Future[Tuple[bytes, str]]] = {}
        self._prewarm_sem = asyncio.Semaphore(8)

        # Persistent HTTP/1.1 keep-alive connection pool (avoids HTTP/2 tunnel resets through local HTTP proxy on Windows)
        self._httpx_client = httpx.AsyncClient(
            proxy=settings.effective_proxy,
            http2=False,
            follow_redirects=True,
            limits=httpx.Limits(max_connections=64, max_keepalive_connections=32),
            timeout=httpx.Timeout(10.0, connect=4.0),
        )
        # Lazy-initialized persistent curl_cffi TLS session (connection-pooled!)
        self._curl_session = None

    async def _get_curl_session(self):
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
                max_clients=32,
            )
        return self._curl_session

    async def close(self) -> None:
        await self._httpx_client.aclose()
        if self._curl_session is not None:
            try:
                await self._curl_session.close()
            except Exception:
                pass
            self._curl_session = None

    def _cache_path_for(self, url: str) -> Path:
        digest = hashlib.sha256(url.encode("utf-8")).hexdigest()
        subdir = self.cache_dir / digest[:2]
        subdir.mkdir(parents=True, exist_ok=True)
        return subdir / f"{digest}.webp"

    def _put_mem(self, url: str, data: bytes, ctype: str) -> None:
        self._mem_cache[url] = (data, ctype)
        self._mem_cache.move_to_end(url)
        while len(self._mem_cache) > self._mem_cache_max:
            self._mem_cache.popitem(last=False)

    def _put_phash(self, url: str, phash: Optional[str]) -> None:
        if not phash:
            return
        self._phash_cache[url] = phash
        self._phash_cache.move_to_end(url)
        while len(self._phash_cache) > self._phash_cache_max:
            self._phash_cache.popitem(last=False)

    def get_cached_phash(self, url: str) -> Optional[str]:
        val = self._phash_cache.get(url)
        if val is not None:
            self._phash_cache.move_to_end(url)
        return val

    async def fetch_image_bytes(self, url: str, source: str) -> bytes:
        """Fetches image bytes (preferring RAM/disk cache) for local AI tagging / pHash."""
        data, _, _ = await self.get_thumbnail_webp(url, source)
        return data

    def get_cache_stats(self) -> Dict[str, float | int]:
        total_bytes = 0
        file_count = 0
        if self.cache_dir.exists():
            for p in self.cache_dir.rglob("*.webp"):
                try:
                    total_bytes += p.stat().st_size
                    file_count += 1
                except OSError:
                    pass
        return {
            "fileCount": file_count,
            "sizeBytes": total_bytes,
            "sizeMb": round(total_bytes / (1024 * 1024), 2),
            "maxGb": self.settings.image_cache_max_gb,
            "ttlDays": self.settings.image_cache_ttl_days,
        }

    async def clear_cache(self) -> int:
        self._mem_cache.clear()
        removed = 0
        for p in self.cache_dir.rglob("*.webp"):
            try:
                p.unlink()
                removed += 1
            except OSError:
                pass
        return removed

    async def enforce_lru_eviction(self, force: bool = False) -> None:
        now = time.time()
        if not force and (now - self._last_evict_ts < 60.0):
            return
        async with self._evict_lock:
            self._last_evict_ts = time.time()
            entries: list[Tuple[float, int, Path]] = []
            total_bytes = 0
            cutoff = now - self.ttl_seconds

            for p in self.cache_dir.rglob("*.webp"):
                try:
                    st = p.stat()
                except OSError:
                    continue
                if st.st_mtime < cutoff:
                    try:
                        p.unlink()
                    except OSError:
                        pass
                    continue
                last_used = max(st.st_atime, st.st_mtime)
                entries.append((last_used, st.st_size, p))
                total_bytes += st.st_size

            if total_bytes > self.max_bytes:
                entries.sort(key=lambda item: item[0])
                for _, size, path in entries:
                    if total_bytes <= int(self.max_bytes * 0.85):
                        break
                    try:
                        path.unlink()
                        total_bytes -= size
                    except OSError:
                        pass

    async def _fetch_bytes(self, url: str, headers: Dict[str, str], source: str) -> Tuple[bytes, str]:
        # Try fast pooled httpx HTTP/2 first for standard CDNs; fall back to pooled curl_cffi for TLS-strict hosts
        if source not in ("danbooru", "pixiv", "imhentai"):
            try:
                resp = await self._httpx_client.get(url, headers=headers)
                if resp.status_code == 200:
                    return resp.content, resp.headers.get("content-type", "application/octet-stream")
            except Exception:
                pass

        curl_s = await self._get_curl_session()
        if curl_s is not None:
            try:
                resp = await curl_s.get(url, headers=headers)
                if resp.status_code == 200:
                    ctype = resp.headers.get("content-type", "application/octet-stream")
                    return resp.content, ctype
            except Exception:
                pass

        resp = await self._httpx_client.get(url, headers=headers)
        resp.raise_for_status()
        return resp.content, resp.headers.get("content-type", "application/octet-stream")

    async def get_thumbnail_webp(self, url: str, source: str) -> Tuple[bytes, str, bool]:
        """Returns (bytes, content_type, cache_hit)."""
        validate_proxy_target_url(url)

        # Tier 1: Hot RAM cache (<1ms)
        mem = self._mem_cache.get(url)
        if mem is not None:
            self._mem_cache.move_to_end(url)
            return mem[0], mem[1], True

        # Tier 2: Disk WebP cache (~2ms)
        cache_path = self._cache_path_for(url)
        now = time.time()
        if cache_path.exists():
            try:
                st = cache_path.stat()
                if now - st.st_mtime <= self.ttl_seconds:
                    data = await asyncio.to_thread(cache_path.read_bytes)
                    self._put_mem(url, data, "image/webp")
                    try:
                        os.utime(cache_path, (now, st.st_mtime))
                    except OSError:
                        pass
                    return data, "image/webp", True
            except OSError:
                pass

        # Tier 3: Coalesce concurrent requests for the same URL
        existing_fut = self._inflight.get(url)
        if existing_fut is not None:
            data, ctype = await asyncio.shield(existing_fut)
            return data, ctype, True

        loop = asyncio.get_running_loop()
        fut: asyncio.Future[Tuple[bytes, str]] = loop.create_future()
        self._inflight[url] = fut

        try:
            headers = build_upstream_headers(source, url, self.settings)
            raw, content_type = await self._fetch_bytes(url, headers, source)

            try:
                webp_bytes = await asyncio.to_thread(convert_to_webp_thumbnail, raw)
                phash_val = await asyncio.to_thread(compute_phash_hex, webp_bytes)
                self._put_phash(url, phash_val)
                tmp_path = cache_path.with_suffix(".tmp")
                await asyncio.to_thread(tmp_path.write_bytes, webp_bytes)
                await asyncio.to_thread(tmp_path.replace, cache_path)
                self._put_mem(url, webp_bytes, "image/webp")
                asyncio.create_task(self.enforce_lru_eviction())
                result = (webp_bytes, "image/webp")
            except Exception:
                self._put_mem(url, raw, content_type)
                result = (raw, content_type)

            if not fut.done():
                fut.set_result(result)
            return result[0], result[1], False
        except Exception as exc:
            if not fut.done():
                fut.set_exception(exc)
            raise
        finally:
            self._inflight.pop(url, None)

    def schedule_prewarm(self, items: Iterable[Tuple[str, str]], limit: int = 12) -> None:
        """Background pre-warming of top search thumbnails so mobile fetches hit cache immediately."""
        pairs = list(items)[:limit]
        if not pairs:
            return

        async def _warm_one(raw_url: str, src: str) -> None:
            async with self._prewarm_sem:
                try:
                    await self.get_thumbnail_webp(raw_url, src)
                except Exception:
                    pass

        for raw_url, src in pairs:
            asyncio.create_task(_warm_one(raw_url, src))

    async def stream_passthrough(
        self, url: str, source: str
    ) -> Tuple[AsyncIterator[bytes], str, Optional[str]]:
        """Streams sample/original images directly without filling local disk."""
        validate_proxy_target_url(url)
        headers = build_upstream_headers(source, url, self.settings)

        req = self._httpx_client.build_request("GET", url, headers=headers)
        resp = await self._httpx_client.send(req, stream=True)
        if resp.status_code >= 400:
            await resp.aclose()
            raw, ctype = await self._fetch_bytes(url, headers, source)

            async def _single_chunk() -> AsyncIterator[bytes]:
                yield raw

            return _single_chunk(), ctype, str(len(raw))

        content_type = resp.headers.get("content-type", "application/octet-stream")
        content_length = resp.headers.get("content-length")

        async def _iter() -> AsyncIterator[bytes]:
            try:
                async for chunk in resp.aiter_bytes(chunk_size=65536):
                    yield chunk
            finally:
                await resp.aclose()

        return _iter(), content_type, content_length
