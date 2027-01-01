from __future__ import annotations

from datetime import datetime
from enum import Enum
from typing import Any, Dict, List, Literal, Optional

from pydantic import BaseModel, ConfigDict, Field


def to_camel(string: str) -> str:
    parts = string.split("_")
    return parts[0] + "".join(word.capitalize() for word in parts[1:])


class CamelModel(BaseModel):
    model_config = ConfigDict(
        alias_generator=to_camel,
        populate_by_name=True,
        from_attributes=True,
    )


class ContentRating(str, Enum):
    general = "general"
    sensitive = "sensitive"
    questionable = "questionable"
    explicit = "explicit"


class SafetyMode(str, Enum):
    sfw = "sfw"
    mixed = "mixed"
    nsfw = "nsfw"


class OrientationFilter(str, Enum):
    any = "any"
    portrait = "portrait"
    landscape = "landscape"
    square = "square"


class SortOrder(str, Enum):
    newest = "newest"
    score = "score"
    random = "random"


class AiFilterMode(str, Enum):
    all = "all"
    exclude = "exclude"
    only = "only"


class AltSource(CamelModel):
    source: str
    post_url: str
    original_url: str


class UnifiedPost(CamelModel):
    uid: str
    source: str
    native_id: str
    post_url: str
    rating: ContentRating
    width: int = 0
    height: int = 0
    file_ext: str = "jpg"
    md5: Optional[str] = None
    phash: Optional[str] = None

    thumb_url: str
    sample_url: str
    original_url: str

    tags: List[str] = Field(default_factory=list)
    artists: List[str] = Field(default_factory=list)
    score: int = 0
    created_at: datetime
    alt_sources: List[AltSource] = Field(default_factory=list)
    ai_tagged: bool = False


class SearchWarning(CamelModel):
    source: str
    code: str
    message: str


class SearchRequest(CamelModel):
    query: str = ""
    include_tags: List[str] = Field(default_factory=list)
    exclude_tags: List[str] = Field(default_factory=list)
    sources: List[str] = Field(default_factory=list)
    safety_mode: Optional[SafetyMode] = None
    ratings: List[ContentRating] = Field(default_factory=list)
    orientation: OrientationFilter = OrientationFilter.any
    min_width: Optional[int] = Field(default=None, ge=0)
    min_height: Optional[int] = Field(default=None, ge=0)
    sort: SortOrder = SortOrder.newest
    ai_filter: AiFilterMode = AiFilterMode.all
    limit: int = Field(default=40, ge=1, le=100)
    cursors: Dict[str, str] = Field(default_factory=dict)


class SearchResponse(CamelModel):
    items: List[UnifiedPost] = Field(default_factory=list)
    next_cursors: Dict[str, str] = Field(default_factory=dict)
    warnings: List[SearchWarning] = Field(default_factory=list)
    applied_safety_mode: SafetyMode = SafetyMode.sfw
    total_before_dedup: int = 0
    deduped_count: int = 0
    filtered_out_count: int = 0
    resolved_tags: List[str] = Field(default_factory=list)
    auto_corrected_note: Optional[str] = None


class TagSuggestion(CamelModel):
    tag: str
    alias: Optional[str] = None
    source: str = "local"
    category: str = "general"
    post_count: Optional[int] = None


class FavoriteCreateRequest(CamelModel):
    post: UnifiedPost
    collection_name: str = Field(default="default", min_length=1, max_length=64)


class FavoriteItem(CamelModel):
    uid: str
    source: str
    rating: ContentRating
    collection_name: str
    post: UnifiedPost
    created_at: str


class FavoritesResponse(CamelModel):
    items: List[FavoriteItem]
    collections: List[str]
    total: int


class SiteConfigItem(CamelModel):
    site_key: str
    display_name: str
    protocol: str
    enabled: bool = True
    nsfw_enabled: bool = True
    nsfw_only: bool = False
    supports_sfw: bool = True
    rate_limit_ms: int = 500
    has_credentials: bool = False
    credential_fields: List[str] = Field(default_factory=list)


class SiteConfigUpdate(CamelModel):
    site_key: str
    enabled: Optional[bool] = None
    nsfw_enabled: Optional[bool] = None
    rate_limit_ms: Optional[int] = Field(default=None, ge=100, le=10000)
    credentials: Optional[Dict[str, str]] = None


class SettingsResponse(CamelModel):
    safety_mode: SafetyMode
    soft_blocked_tags: List[str]
    hard_blacklist_count: int
    hard_blacklist_enforced: Literal[True] = True
    sites: List[SiteConfigItem]
    cache_stats: Dict[str, Any] = Field(default_factory=dict)


class SettingsUpdateRequest(CamelModel):
    safety_mode: Optional[SafetyMode] = None
    soft_blocked_tags: Optional[List[str]] = None
    sites: Optional[List[SiteConfigUpdate]] = None


class ReleaseAssetInfo(CamelModel):
    name: str
    download_url: str
    proxy_download_url: Optional[str] = None
    size_bytes: int = 0
    platform: str = "other"


class UpdateCheckResponse(CamelModel):
    repo: str
    repo_url: str
    releases_url: str
    branch: str
    git_available: bool = False
    current_commit: Optional[str] = None
    remote_commit: Optional[str] = None
    remote_commit_message: Optional[str] = None
    behind_commits: int = 0
    has_backend_update: bool = False
    current_client_version: Optional[str] = None
    latest_release_tag: Optional[str] = None
    latest_release_name: Optional[str] = None
    latest_release_notes: Optional[str] = None
    latest_release_url: Optional[str] = None
    latest_release_published_at: Optional[str] = None
    has_client_update: bool = False
    assets: List[ReleaseAssetInfo] = Field(default_factory=list)
    warning: Optional[str] = None


class UpdatePullResponse(CamelModel):
    success: bool
    updated: bool
    previous_commit: Optional[str] = None
    current_commit: Optional[str] = None
    message: str
    output: str = ""
    restart_required: bool = False
    deps_changed: bool = False


class SiteDiagnosticItem(CamelModel):
    site_key: str
    display_name: str
    enabled: bool
    ok: bool
    latency_ms: int = 0
    item_count: int = 0
    status_note: str = ""


class DiagnosticsResponse(CamelModel):
    gateway_ok: bool = True
    gateway_version: str
    booru_bridge_ok: bool = False
    proxy_configured: Optional[str] = None
    proxy_reachable: Optional[bool] = None
    safety_mode: SafetyMode
    sample_thumb_url: Optional[str] = None
    sites: List[SiteDiagnosticItem] = Field(default_factory=list)
