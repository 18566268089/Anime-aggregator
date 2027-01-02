from __future__ import annotations

import json
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

import aiosqlite

from app.core.config import Settings
from app.core.schemas import (
    ContentRating,
    FavoriteItem,
    SafetyMode,
    SiteConfigItem,
    SiteConfigUpdate,
    TagSuggestion,
    UnifiedPost,
)
from app.db.tag_dictionary import EXTENDED_TAG_ALIASES
from app.services.content_filter import HARD_BLACKLIST, is_hard_blacklisted_tag, normalize_tag


@dataclass(frozen=True)
class SiteMeta:
    site_key: str
    display_name: str
    protocol: str
    default_enabled: bool
    default_nsfw_enabled: bool
    nsfw_only: bool
    supports_sfw: bool
    default_rate_limit_ms: int
    credential_fields: Tuple[str, ...]


SITE_CATALOG: Tuple[SiteMeta, ...] = (
    SiteMeta("safebooru", "Safebooru", "gelbooru", True, False, False, True, 400, ()),
    SiteMeta("danbooru", "Danbooru", "danbooru_v2", True, True, False, True, 500, ("username", "api_key")),
    SiteMeta("gelbooru", "Gelbooru", "gelbooru", True, True, False, True, 500, ("api_key", "user_id")),
    SiteMeta("yandere", "Yande.re", "moebooru", True, True, False, True, 500, ()),
    SiteMeta("rule34", "Rule34.xxx", "gelbooru", True, True, True, False, 600, ("api_key", "user_id")),
    SiteMeta("konachan", "Konachan", "moebooru", True, True, False, True, 500, ()),
    SiteMeta("e621", "e621 / e926", "e621", False, True, False, True, 1000, ("username", "api_key")),
    SiteMeta("xbooru", "Xbooru", "gelbooru", True, True, True, False, 350, ()),
    SiteMeta("wallhaven", "Wallhaven", "wallhaven", True, True, False, True, 350, ("api_key",)),
    SiteMeta("pixiv", "Pixiv", "pixiv", True, True, False, True, 600, ("refresh_token",)),
    SiteMeta("x", "X / Twitter (追更)", "x", False, True, False, True, 1200, ("auth_token", "ct0")),
    SiteMeta("ehentai", "E-Hentai / ExHentai (图集)", "ehentai", True, True, False, True, 800, ("ipb_member_id", "ipb_pass_hash", "igneous")),
)

SITE_CATALOG_MAP: Dict[str, SiteMeta] = {m.site_key: m for m in SITE_CATALOG}

DEFAULT_TAG_ALIASES = EXTENDED_TAG_ALIASES


SCHEMA_SQL = """
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS site_configs (
    site_key TEXT PRIMARY KEY,
    enabled INTEGER NOT NULL DEFAULT 1,
    nsfw_enabled INTEGER NOT NULL DEFAULT 1,
    credentials_json TEXT,
    rate_limit_ms INTEGER DEFAULT 500,
    updated_at DATETIME DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE IF NOT EXISTS blocked_tags (
    tag TEXT PRIMARY KEY,
    level TEXT NOT NULL CHECK(level IN ('hard', 'soft')),
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE IF NOT EXISTS followed_artists (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    source TEXT NOT NULL,
    artist_handle TEXT NOT NULL,
    display_name TEXT,
    last_cursor TEXT,
    last_synced_at DATETIME,
    UNIQUE(source, artist_handle)
);

CREATE TABLE IF NOT EXISTS posts_store (
    uid TEXT PRIMARY KEY,
    source TEXT NOT NULL,
    rating TEXT NOT NULL,
    post_json TEXT NOT NULL,
    tags_text TEXT NOT NULL,
    phash TEXT,
    ai_tagged INTEGER DEFAULT 0,
    is_favorite INTEGER DEFAULT 0,
    collection_name TEXT DEFAULT 'default',
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP
);

CREATE VIRTUAL TABLE IF NOT EXISTS posts_fts USING fts5(
    uid UNINDEXED,
    tags_text,
    content='posts_store',
    content_rowid='rowid'
);

CREATE TRIGGER IF NOT EXISTS posts_store_ai AFTER INSERT ON posts_store BEGIN
    INSERT INTO posts_fts(rowid, uid, tags_text) VALUES (new.rowid, new.uid, new.tags_text);
END;

CREATE TRIGGER IF NOT EXISTS posts_store_ad AFTER DELETE ON posts_store BEGIN
    INSERT INTO posts_fts(posts_fts, rowid, uid, tags_text) VALUES('delete', old.rowid, old.uid, old.tags_text);
END;

CREATE TRIGGER IF NOT EXISTS posts_store_au AFTER UPDATE ON posts_store BEGIN
    INSERT INTO posts_fts(posts_fts, rowid, uid, tags_text) VALUES('delete', old.rowid, old.uid, old.tags_text);
    INSERT INTO posts_fts(rowid, uid, tags_text) VALUES (new.rowid, new.uid, new.tags_text);
END;

CREATE TABLE IF NOT EXISTS tag_aliases (
    alias_text TEXT PRIMARY KEY,
    booru_tag TEXT NOT NULL,
    pixiv_keyword TEXT
);

CREATE TABLE IF NOT EXISTS app_settings (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL,
    updated_at DATETIME DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE IF NOT EXISTS artist_posts (
    artist_id INTEGER NOT NULL,
    uid TEXT NOT NULL,
    synced_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (artist_id, uid)
);
"""


class Database:
    def __init__(self, db_path: Path, settings: Settings) -> None:
        self.db_path = db_path
        self.settings = settings
        self._conn: Optional[aiosqlite.Connection] = None

    async def connect(self) -> None:
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self._conn = await aiosqlite.connect(str(self.db_path))
        self._conn.row_factory = aiosqlite.Row
        await self._conn.executescript(SCHEMA_SQL)
        await self._seed_defaults()
        await self._conn.commit()

    async def close(self) -> None:
        if self._conn is not None:
            await self._conn.close()
            self._conn = None

    @property
    def conn(self) -> aiosqlite.Connection:
        if self._conn is None:
            raise RuntimeError("Database is not connected")
        return self._conn

    def _env_credentials_for(self, site_key: str) -> Dict[str, str]:
        creds: Dict[str, str] = {}
        if site_key == "gelbooru":
            if self.settings.gelbooru_api_key:
                creds["api_key"] = self.settings.gelbooru_api_key
            if self.settings.gelbooru_user_id:
                creds["user_id"] = self.settings.gelbooru_user_id
        elif site_key == "rule34":
            if self.settings.rule34_api_key:
                creds["api_key"] = self.settings.rule34_api_key
            if self.settings.rule34_user_id:
                creds["user_id"] = self.settings.rule34_user_id
        elif site_key == "danbooru":
            if self.settings.danbooru_username:
                creds["username"] = self.settings.danbooru_username
            if self.settings.danbooru_api_key:
                creds["api_key"] = self.settings.danbooru_api_key
        elif site_key == "e621":
            if self.settings.e621_username:
                creds["username"] = self.settings.e621_username
            if self.settings.e621_api_key:
                creds["api_key"] = self.settings.e621_api_key
        elif site_key == "wallhaven":
            if self.settings.wallhaven_api_key:
                creds["api_key"] = self.settings.wallhaven_api_key
        elif site_key == "pixiv":
            if self.settings.pixiv_refresh_token:
                creds["refresh_token"] = self.settings.pixiv_refresh_token
        elif site_key == "x":
            if self.settings.x_auth_token:
                creds["auth_token"] = self.settings.x_auth_token
            if self.settings.x_ct0:
                creds["ct0"] = self.settings.x_ct0
        elif site_key == "ehentai":
            if self.settings.eh_ipb_member_id:
                creds["ipb_member_id"] = self.settings.eh_ipb_member_id
            if self.settings.eh_ipb_pass_hash:
                creds["ipb_pass_hash"] = self.settings.eh_ipb_pass_hash
            if self.settings.eh_igneous:
                creds["igneous"] = self.settings.eh_igneous
        return creds

    async def _seed_defaults(self) -> None:
        # 1. Default safety mode: SFW (strict safe default)
        await self.conn.execute(
            "INSERT OR IGNORE INTO app_settings(key, value) VALUES ('safety_mode', ?)",
            (SafetyMode.sfw.value,),
        )

        # 2. Hard blacklist runtime toggle. An explicitly configured value
        # (env / constructor) always wins; otherwise seed ON and let the
        # settings API persist changes.
        hard_enabled_value = "1" if self.settings.hard_blacklist_enabled else "0"
        if "hard_blacklist_enabled" in self.settings.model_fields_set:
            await self.conn.execute(
                """
                INSERT INTO app_settings(key, value, updated_at)
                VALUES ('hard_blacklist_enabled', ?, CURRENT_TIMESTAMP)
                ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=CURRENT_TIMESTAMP
                """,
                (hard_enabled_value,),
            )
        else:
            await self.conn.execute(
                "INSERT OR IGNORE INTO app_settings(key, value) VALUES ('hard_blacklist_enabled', ?)",
                (hard_enabled_value,),
            )

        # 3. Seed site configs
        for meta in SITE_CATALOG:
            env_creds = self._env_credentials_for(meta.site_key)
            creds_json = json.dumps(env_creds) if env_creds else None
            await self.conn.execute(
                """
                INSERT OR IGNORE INTO site_configs
                    (site_key, enabled, nsfw_enabled, credentials_json, rate_limit_ms)
                VALUES (?, ?, ?, ?, ?)
                """,
                (
                    meta.site_key,
                    1 if meta.default_enabled else 0,
                    1 if meta.default_nsfw_enabled else 0,
                    creds_json,
                    meta.default_rate_limit_ms,
                ),
            )

        # 4. Keep the hard blacklist synced into DB as level='hard'
        for tag in HARD_BLACKLIST:
            await self.conn.execute(
                "INSERT OR REPLACE INTO blocked_tags(tag, level) VALUES (?, 'hard')",
                (tag,),
            )

        # 5. Seed starter tag aliases
        await self.conn.executemany(
            "INSERT OR IGNORE INTO tag_aliases(alias_text, booru_tag, pixiv_keyword) VALUES (?, ?, ?)",
            DEFAULT_TAG_ALIASES,
        )

    async def get_safety_mode(self) -> SafetyMode:
        cursor = await self.conn.execute(
            "SELECT value FROM app_settings WHERE key = 'safety_mode'"
        )
        row = await cursor.fetchone()
        if not row:
            return SafetyMode.sfw
        try:
            return SafetyMode(row["value"])
        except ValueError:
            return SafetyMode.sfw

    async def set_safety_mode(self, mode: SafetyMode) -> None:
        await self.conn.execute(
            """
            INSERT INTO app_settings(key, value, updated_at)
            VALUES ('safety_mode', ?, CURRENT_TIMESTAMP)
            ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=CURRENT_TIMESTAMP
            """,
            (mode.value,),
        )
        await self.conn.commit()

    async def get_hard_blacklist_enabled(self) -> bool:
        cursor = await self.conn.execute(
            "SELECT value FROM app_settings WHERE key = 'hard_blacklist_enabled'"
        )
        row = await cursor.fetchone()
        if not row:
            return self.settings.hard_blacklist_enabled
        return str(row["value"]).strip().lower() in ("1", "true", "yes", "on")

    async def set_hard_blacklist_enabled(self, enabled: bool) -> None:
        await self.conn.execute(
            """
            INSERT INTO app_settings(key, value, updated_at)
            VALUES ('hard_blacklist_enabled', ?, CURRENT_TIMESTAMP)
            ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=CURRENT_TIMESTAMP
            """,
            ("1" if enabled else "0",),
        )
        await self.conn.commit()

    async def get_soft_blocked_tags(self) -> List[str]:
        cursor = await self.conn.execute(
            "SELECT tag FROM blocked_tags WHERE level = 'soft' ORDER BY tag ASC"
        )
        rows = await cursor.fetchall()
        return [r["tag"] for r in rows]

    async def replace_soft_blocked_tags(self, tags: List[str]) -> List[str]:
        """Replaces ONLY soft-level blocked tags. Hard-level tags are left untouched."""
        cleaned: List[str] = []
        for raw in tags:
            nt = normalize_tag(raw)
            if not nt or is_hard_blacklisted_tag(nt):
                continue
            if nt not in cleaned:
                cleaned.append(nt)

        await self.conn.execute("DELETE FROM blocked_tags WHERE level = 'soft'")
        for tag in cleaned:
            await self.conn.execute(
                "INSERT OR IGNORE INTO blocked_tags(tag, level) VALUES (?, 'soft')",
                (tag,),
            )
        # Re-assert hard blacklist invariants
        for htag in HARD_BLACKLIST:
            await self.conn.execute(
                "INSERT OR REPLACE INTO blocked_tags(tag, level) VALUES (?, 'hard')",
                (htag,),
            )
        await self.conn.commit()
        return cleaned

    async def get_site_configs(self) -> List[SiteConfigItem]:
        cursor = await self.conn.execute("SELECT * FROM site_configs")
        rows = {r["site_key"]: r for r in await cursor.fetchall()}
        result: List[SiteConfigItem] = []
        for meta in SITE_CATALOG:
            row = rows.get(meta.site_key)
            creds = self._merged_credentials(meta.site_key, row["credentials_json"] if row else None)
            result.append(
                SiteConfigItem(
                    site_key=meta.site_key,
                    display_name=meta.display_name,
                    protocol=meta.protocol,
                    enabled=bool(row["enabled"]) if row else meta.default_enabled,
                    nsfw_enabled=bool(row["nsfw_enabled"]) if row else meta.default_nsfw_enabled,
                    nsfw_only=meta.nsfw_only,
                    supports_sfw=meta.supports_sfw,
                    rate_limit_ms=int(row["rate_limit_ms"]) if row else meta.default_rate_limit_ms,
                    has_credentials=any(bool(v) for v in creds.values()),
                    credential_fields=list(meta.credential_fields),
                )
            )
        return result

    def _merged_credentials(self, site_key: str, db_json: Optional[str]) -> Dict[str, str]:
        merged = self._env_credentials_for(site_key)
        if db_json:
            try:
                parsed = json.loads(db_json)
                if isinstance(parsed, dict):
                    for k, v in parsed.items():
                        if isinstance(v, str) and v.strip():
                            merged[k] = v.strip()
            except json.JSONDecodeError:
                pass
        return merged

    async def get_site_runtime_map(self) -> Dict[str, Dict[str, Any]]:
        cursor = await self.conn.execute("SELECT * FROM site_configs")
        rows = {r["site_key"]: r for r in await cursor.fetchall()}
        out: Dict[str, Dict[str, Any]] = {}
        for meta in SITE_CATALOG:
            row = rows.get(meta.site_key)
            out[meta.site_key] = {
                "meta": meta,
                "enabled": bool(row["enabled"]) if row else meta.default_enabled,
                "nsfw_enabled": bool(row["nsfw_enabled"]) if row else meta.default_nsfw_enabled,
                "rate_limit_ms": int(row["rate_limit_ms"]) if row else meta.default_rate_limit_ms,
                "credentials": self._merged_credentials(
                    meta.site_key, row["credentials_json"] if row else None
                ),
            }
        return out

    async def update_site_configs(self, updates: List[SiteConfigUpdate]) -> None:
        for upd in updates:
            if upd.site_key not in SITE_CATALOG_MAP:
                continue
            cursor = await self.conn.execute(
                "SELECT * FROM site_configs WHERE site_key = ?", (upd.site_key,)
            )
            existing = await cursor.fetchone()
            meta = SITE_CATALOG_MAP[upd.site_key]

            enabled = (
                int(upd.enabled)
                if upd.enabled is not None
                else (int(existing["enabled"]) if existing else int(meta.default_enabled))
            )
            nsfw_enabled = (
                int(upd.nsfw_enabled)
                if upd.nsfw_enabled is not None
                else (int(existing["nsfw_enabled"]) if existing else int(meta.default_nsfw_enabled))
            )
            rate_limit_ms = (
                int(upd.rate_limit_ms)
                if upd.rate_limit_ms is not None
                else (int(existing["rate_limit_ms"]) if existing else meta.default_rate_limit_ms)
            )

            existing_creds: Dict[str, str] = {}
            if existing and existing["credentials_json"]:
                try:
                    existing_creds = json.loads(existing["credentials_json"])
                except json.JSONDecodeError:
                    existing_creds = {}

            if upd.credentials is not None:
                for k, v in upd.credentials.items():
                    if v is None or not str(v).strip():
                        existing_creds.pop(k, None)
                    else:
                        existing_creds[k] = str(v).strip()

            creds_json = json.dumps(existing_creds) if existing_creds else None
            await self.conn.execute(
                """
                INSERT INTO site_configs(site_key, enabled, nsfw_enabled, credentials_json, rate_limit_ms, updated_at)
                VALUES (?, ?, ?, ?, ?, CURRENT_TIMESTAMP)
                ON CONFLICT(site_key) DO UPDATE SET
                    enabled=excluded.enabled,
                    nsfw_enabled=excluded.nsfw_enabled,
                    credentials_json=excluded.credentials_json,
                    rate_limit_ms=excluded.rate_limit_ms,
                    updated_at=CURRENT_TIMESTAMP
                """,
                (upd.site_key, enabled, nsfw_enabled, creds_json, rate_limit_ms),
            )
        await self.conn.commit()

    # ---- Favorites CRUD ----

    async def upsert_favorite(self, post: UnifiedPost, collection_name: str = "default") -> FavoriteItem:
        tags_text = " ".join(post.tags + post.artists)
        post_json = post.model_dump_json(by_alias=True)
        await self.conn.execute(
            """
            INSERT INTO posts_store(uid, source, rating, post_json, tags_text, phash, ai_tagged, is_favorite, collection_name)
            VALUES (?, ?, ?, ?, ?, ?, ?, 1, ?)
            ON CONFLICT(uid) DO UPDATE SET
                rating=excluded.rating,
                post_json=excluded.post_json,
                tags_text=excluded.tags_text,
                is_favorite=1,
                collection_name=excluded.collection_name
            """,
            (
                post.uid,
                post.source,
                post.rating.value,
                post_json,
                tags_text,
                post.phash,
                1 if post.ai_tagged else 0,
                collection_name,
            ),
        )
        await self.conn.commit()
        cursor = await self.conn.execute(
            "SELECT * FROM posts_store WHERE uid = ?", (post.uid,)
        )
        row = await cursor.fetchone()
        return FavoriteItem(
            uid=row["uid"],
            source=row["source"],
            rating=ContentRating(row["rating"]),
            collection_name=row["collection_name"],
            post=UnifiedPost.model_validate_json(row["post_json"]),
            created_at=str(row["created_at"]),
        )

    async def delete_favorite(self, uid: str) -> bool:
        cursor = await self.conn.execute(
            "DELETE FROM posts_store WHERE uid = ? AND is_favorite = 1", (uid,)
        )
        await self.conn.commit()
        return cursor.rowcount > 0

    async def list_favorites(
        self,
        *,
        safety_mode: SafetyMode,
        collection_name: Optional[str] = None,
        query: Optional[str] = None,
        limit: int = 100,
        offset: int = 0,
    ) -> Tuple[List[FavoriteItem], List[str], int]:
        where_clauses = ["p.is_favorite = 1"]
        params: List[Any] = []

        if safety_mode == SafetyMode.sfw:
            where_clauses.append("p.rating = 'general'")
        if collection_name and collection_name != "all":
            where_clauses.append("p.collection_name = ?")
            params.append(collection_name)

        join_sql = ""
        if query and query.strip():
            # Safe FTS5 prefix search fallback to LIKE for special characters
            clean_q = query.strip().replace('"', "")
            where_clauses.append("p.tags_text LIKE ?")
            params.append(f"%{clean_q}%")

        where_sql = " AND ".join(where_clauses)

        count_cur = await self.conn.execute(
            f"SELECT COUNT(*) AS cnt FROM posts_store p {join_sql} WHERE {where_sql}",
            params,
        )
        total = int((await count_cur.fetchone())["cnt"])

        col_cur = await self.conn.execute(
            "SELECT DISTINCT collection_name FROM posts_store WHERE is_favorite = 1 ORDER BY collection_name ASC"
        )
        collections = [r["collection_name"] for r in await col_cur.fetchall()]
        if "default" not in collections:
            collections.insert(0, "default")

        rows_cur = await self.conn.execute(
            f"""
            SELECT p.* FROM posts_store p {join_sql}
            WHERE {where_sql}
            ORDER BY p.created_at DESC
            LIMIT ? OFFSET ?
            """,
            [*params, limit, offset],
        )
        items: List[FavoriteItem] = []
        for row in await rows_cur.fetchall():
            post = UnifiedPost.model_validate_json(row["post_json"])
            items.append(
                FavoriteItem(
                    uid=row["uid"],
                    source=row["source"],
                    rating=ContentRating(row["rating"]),
                    collection_name=row["collection_name"],
                    post=post,
                    created_at=str(row["created_at"]),
                )
            )
        return items, collections, total

    # ---- Tag Aliases ----

    async def search_tag_aliases(self, q: str, limit: int = 12) -> List[TagSuggestion]:
        term = q.strip().lower()
        if not term:
            return []
        pattern = f"%{term}%"
        cursor = await self.conn.execute(
            """
            SELECT alias_text, booru_tag, pixiv_keyword
            FROM tag_aliases
            WHERE LOWER(alias_text) LIKE ? OR LOWER(booru_tag) LIKE ? OR LOWER(COALESCE(pixiv_keyword, '')) LIKE ?
            ORDER BY
                CASE WHEN LOWER(alias_text) = ? THEN 0
                     WHEN LOWER(alias_text) LIKE ? THEN 1
                     ELSE 2 END,
                alias_text ASC
            LIMIT ?
            """,
            (pattern, pattern, pattern, term, f"{term}%", limit),
        )
        suggestions: List[TagSuggestion] = []
        for row in await cursor.fetchall():
            booru_tag = row["booru_tag"]
            if is_hard_blacklisted_tag(booru_tag):
                continue
            suggestions.append(
                TagSuggestion(
                    tag=booru_tag,
                    alias=row["alias_text"],
                    source="local_alias",
                    category="alias",
                )
            )
        return suggestions

    async def resolve_alias(self, term: str) -> Optional[str]:
        clean = term.strip().lower()
        if not clean:
            return None
        cursor = await self.conn.execute(
            "SELECT booru_tag FROM tag_aliases WHERE LOWER(alias_text) = ? OR LOWER(COALESCE(pixiv_keyword, '')) = ? LIMIT 1",
            (clean, clean),
        )
        row = await cursor.fetchone()
        if row:
            return row["booru_tag"]
        # Prefix / substring fuzzy fallback for non-ASCII terms (e.g. "初音未" -> hatsune_miku)
        if not clean.isascii() and len(clean) >= 2:
            cur2 = await self.conn.execute(
                """
                SELECT booru_tag FROM tag_aliases
                WHERE LOWER(alias_text) LIKE ? OR ? LIKE '%' || LOWER(alias_text) || '%'
                ORDER BY LENGTH(alias_text) DESC
                LIMIT 1
                """,
                (f"{clean}%", clean),
            )
            row2 = await cur2.fetchone()
            if row2:
                return row2["booru_tag"]
        return None

    async def resolve_compound_aliases(self, term: str) -> List[str]:
        """Splits unspaced Chinese compound queries like '初音白丝' into ['hatsune_miku', 'white_thighhighs']."""
        clean = term.strip().lower()
        if not clean or clean.isascii() or len(clean) < 3:
            return []
        cursor = await self.conn.execute(
            "SELECT alias_text, booru_tag FROM tag_aliases WHERE LENGTH(alias_text) >= 2 ORDER BY LENGTH(alias_text) DESC"
        )
        rows = await cursor.fetchall()
        remaining = clean
        matched: List[str] = []
        for row in rows:
            alias = str(row["alias_text"]).lower()
            if alias in remaining:
                tag = str(row["booru_tag"])
                if tag not in matched:
                    matched.append(tag)
                remaining = remaining.replace(alias, " ", 1)
                if not remaining.strip():
                    break
        return matched if len(matched) >= 2 else []

    async def save_tag_alias(self, alias_text: str, booru_tag: str) -> None:
        clean_alias = alias_text.strip().lower()
        clean_tag = booru_tag.strip().lower()
        if not clean_alias or not clean_tag or is_hard_blacklisted_tag(clean_tag):
            return
        await self.conn.execute(
            "INSERT OR IGNORE INTO tag_aliases(alias_text, booru_tag, pixiv_keyword) VALUES (?, ?, ?)",
            (clean_alias, clean_tag, alias_text.strip()),
        )
        await self.conn.commit()

    # ---- Phase 3: Followed Artists & Synced Feed ----

    async def list_followed_artists(self) -> List[Dict[str, Any]]:
        cursor = await self.conn.execute(
            """
            SELECT a.id, a.source, a.artist_handle, a.display_name, a.last_synced_at,
                   COUNT(ap.uid) AS post_count
            FROM followed_artists a
            LEFT JOIN artist_posts ap ON ap.artist_id = a.id
            GROUP BY a.id
            ORDER BY a.id DESC
            """
        )
        rows = await cursor.fetchall()
        return [
            {
                "id": int(r["id"]),
                "source": str(r["source"]),
                "artist_handle": str(r["artist_handle"]),
                "display_name": str(r["display_name"] or r["artist_handle"]),
                "post_count": int(r["post_count"] or 0),
                "last_synced_at": str(r["last_synced_at"]) if r["last_synced_at"] else None,
            }
            for r in rows
        ]

    async def follow_artist(
        self,
        *,
        source: str,
        artist_handle: str,
        display_name: Optional[str] = None,
    ) -> Dict[str, Any]:
        src = source.strip().lower()
        handle = artist_handle.strip()
        if src == "x":
            handle = handle.lstrip("@")
        name = (display_name or handle).strip()
        await self.conn.execute(
            """
            INSERT INTO followed_artists(source, artist_handle, display_name)
            VALUES (?, ?, ?)
            ON CONFLICT(source, artist_handle) DO UPDATE SET
                display_name = COALESCE(excluded.display_name, followed_artists.display_name)
            """,
            (src, handle, name),
        )
        await self.conn.commit()
        cursor = await self.conn.execute(
            """
            SELECT a.id, a.source, a.artist_handle, a.display_name, a.last_synced_at,
                   COUNT(ap.uid) AS post_count
            FROM followed_artists a
            LEFT JOIN artist_posts ap ON ap.artist_id = a.id
            WHERE a.source = ? AND a.artist_handle = ?
            GROUP BY a.id
            """,
            (src, handle),
        )
        r = await cursor.fetchone()
        return {
            "id": int(r["id"]),
            "source": str(r["source"]),
            "artist_handle": str(r["artist_handle"]),
            "display_name": str(r["display_name"] or r["artist_handle"]),
            "post_count": int(r["post_count"] or 0),
            "last_synced_at": str(r["last_synced_at"]) if r["last_synced_at"] else None,
        }

    async def unfollow_artist(self, artist_id: int) -> bool:
        await self.conn.execute("DELETE FROM artist_posts WHERE artist_id = ?", (artist_id,))
        cur = await self.conn.execute("DELETE FROM followed_artists WHERE id = ?", (artist_id,))
        await self.conn.commit()
        return cur.rowcount > 0

    async def update_artist_sync_meta(
        self,
        *,
        artist_id: int,
        display_name: Optional[str],
        last_synced_at: str,
    ) -> None:
        await self.conn.execute(
            """
            UPDATE followed_artists
            SET display_name = COALESCE(?, display_name),
                last_synced_at = ?
            WHERE id = ?
            """,
            (display_name, last_synced_at, artist_id),
        )
        await self.conn.commit()

    async def save_artist_post(
        self,
        *,
        artist_id: int,
        post: UnifiedPost,
        ai_tagged: bool = False,
    ) -> None:
        tags_text = " ".join(post.tags + post.artists)
        post_json = post.model_dump_json(by_alias=True)
        await self.conn.execute(
            """
            INSERT INTO posts_store(uid, source, rating, post_json, tags_text, phash, ai_tagged, is_favorite)
            VALUES (?, ?, ?, ?, ?, ?, ?, 0)
            ON CONFLICT(uid) DO UPDATE SET
                post_json = excluded.post_json,
                tags_text = excluded.tags_text,
                rating = excluded.rating,
                phash = COALESCE(excluded.phash, posts_store.phash),
                ai_tagged = MAX(posts_store.ai_tagged, excluded.ai_tagged)
            """,
            (
                post.uid,
                post.source,
                post.rating.value,
                post_json,
                tags_text,
                post.phash,
                1 if ai_tagged else 0,
            ),
        )
        await self.conn.execute(
            "INSERT OR IGNORE INTO artist_posts(artist_id, uid) VALUES (?, ?)",
            (artist_id, post.uid),
        )
        await self.conn.commit()

    async def list_artist_feed_posts(
        self,
        *,
        artist_id: Optional[int] = None,
        limit: int = 40,
        offset: int = 0,
    ) -> List[UnifiedPost]:
        if artist_id is not None:
            cur = await self.conn.execute(
                """
                SELECT p.post_json
                FROM artist_posts ap
                JOIN posts_store p ON p.uid = ap.uid
                WHERE ap.artist_id = ?
                ORDER BY ap.synced_at DESC, p.created_at DESC
                LIMIT ? OFFSET ?
                """,
                (artist_id, limit, offset),
            )
        else:
            cur = await self.conn.execute(
                """
                SELECT DISTINCT p.post_json, ap.synced_at
                FROM artist_posts ap
                JOIN posts_store p ON p.uid = ap.uid
                ORDER BY ap.synced_at DESC, p.created_at DESC
                LIMIT ? OFFSET ?
                """,
                (limit, offset),
            )
        items: List[UnifiedPost] = []
        for row in await cur.fetchall():
            try:
                items.append(UnifiedPost.model_validate_json(row["post_json"]))
            except Exception:
                continue
        return items

    async def update_post_ai_tags(
        self,
        *,
        post: UnifiedPost,
        phash: Optional[str] = None,
    ) -> None:
        tags_text = " ".join(post.tags + post.artists)
        post_json = post.model_dump_json(by_alias=True)
        await self.conn.execute(
            """
            INSERT INTO posts_store(uid, source, rating, post_json, tags_text, phash, ai_tagged, is_favorite)
            VALUES (?, ?, ?, ?, ?, ?, 1, 0)
            ON CONFLICT(uid) DO UPDATE SET
                post_json = excluded.post_json,
                tags_text = excluded.tags_text,
                rating = excluded.rating,
                phash = COALESCE(excluded.phash, posts_store.phash),
                ai_tagged = 1
            """,
            (post.uid, post.source, post.rating.value, post_json, tags_text, phash or post.phash),
        )
        await self.conn.commit()
