from __future__ import annotations

import os
from functools import lru_cache
from pathlib import Path
from typing import Optional

from pydantic_settings import BaseSettings, SettingsConfigDict


GATEWAY_DIR = Path(__file__).resolve().parents[2]
PROJECT_ROOT = GATEWAY_DIR.parent.parent


class Settings(BaseSettings):
    model_config = SettingsConfigDict(
        env_file=(
            str(PROJECT_ROOT / ".env"),
            str(GATEWAY_DIR / ".env"),
        ),
        env_file_encoding="utf-8",
        extra="ignore",
    )

    gateway_host: str = "0.0.0.0"
    gateway_port: int = 8000
    api_token: str = "dev-local-token-change-me"

    booru_bridge_host: str = "127.0.0.1"
    booru_bridge_port: int = 3100
    booru_bridge_url: str = "http://127.0.0.1:3100"

    http_proxy: Optional[str] = None
    https_proxy: Optional[str] = None

    sqlite_db_path: str = str(PROJECT_ROOT / "data" / "db" / "aggregator.db")
    image_cache_dir: str = str(PROJECT_ROOT / "data" / "cache")
    image_cache_max_gb: float = 5.0
    image_cache_ttl_days: int = 7

    # Site credentials (optional env defaults; can also be configured in SQLite via /api/v1/settings)
    gelbooru_api_key: Optional[str] = None
    gelbooru_user_id: Optional[str] = None
    rule34_api_key: Optional[str] = None
    rule34_user_id: Optional[str] = None
    danbooru_username: Optional[str] = None
    danbooru_api_key: Optional[str] = None
    e621_username: Optional[str] = None
    e621_api_key: Optional[str] = None
    e621_user_agent: str = "AnimeAggregator/0.1 (personal-self-hosted)"
    wallhaven_api_key: Optional[str] = None

    # Per-source request timeout in seconds
    source_timeout_seconds: float = 2.8

    # Hard blacklist enforcement (default ON). Setting HARD_BLACKLIST_ENABLED=false
    # turns off the built-in safety baseline; it can also be toggled at runtime
    # through PUT /api/v1/settings (hardBlacklistEnabled).
    hard_blacklist_enabled: bool = True

    # GitHub self-update hosting
    github_repo: str = "18566268089/Anime-aggregator"
    github_branch: str = "main"
    app_version: str = "3.0.3"

    # Phase 3: WD14 ONNX Tagger + Pixiv + X + ExHentai
    wd14_model_dir: str = str(GATEWAY_DIR / "models_onnx")
    wd14_use_gpu: bool = True
    pixiv_refresh_token: Optional[str] = None
    x_auth_token: Optional[str] = None
    x_ct0: Optional[str] = None
    eh_ipb_member_id: Optional[str] = None
    eh_ipb_pass_hash: Optional[str] = None
    eh_igneous: Optional[str] = None

    @property
    def resolved_db_path(self) -> Path:
        p = Path(self.sqlite_db_path)
        if not p.is_absolute():
            p = (GATEWAY_DIR / p).resolve()
        return p

    @property
    def resolved_cache_dir(self) -> Path:
        p = Path(self.image_cache_dir)
        if not p.is_absolute():
            p = (GATEWAY_DIR / p).resolve()
        return p

    @property
    def effective_proxy(self) -> Optional[str]:
        val = self.https_proxy or self.http_proxy or os.getenv("HTTPS_PROXY") or os.getenv("HTTP_PROXY")
        return val.strip() if val and val.strip() else None


@lru_cache
def get_settings() -> Settings:
    return Settings()
