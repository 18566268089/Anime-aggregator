from __future__ import annotations

import io
from datetime import datetime, timezone
from pathlib import Path
from typing import Dict, List, Optional, Tuple

import httpx
import pytest
from PIL import Image

from app.core.config import Settings
from app.core.schemas import ContentRating, SafetyMode, UnifiedPost
from app.core.security import sign_proxy_params
from app.main import create_app
from app.services.aggregator import apply_danbooru_two_tag_strategy
from app.services.content_filter import (
    HARD_BLACKLIST,
    contains_hard_blacklisted_tags,
    filter_post,
    is_hard_blacklist_enabled,
    is_hard_blacklisted_tag,
    set_hard_blacklist_enabled,
)
from app.services.dedup import deduplicate_posts
from app.services.image_proxy import convert_to_webp_thumbnail, validate_proxy_target_url
from app.services.updater import is_newer_version, parse_semver_tuple


def _make_post(
    *,
    uid: str,
    source: str = "danbooru",
    rating: ContentRating = ContentRating.general,
    tags: Optional[List[str]] = None,
    md5: Optional[str] = None,
    width: int = 1200,
    height: int = 1600,
    score: int = 10,
) -> UnifiedPost:
    native_id = uid.split(":")[-1]
    return UnifiedPost(
        uid=uid,
        source=source,
        native_id=native_id,
        post_url=f"https://danbooru.donmai.us/posts/{native_id}",
        rating=rating,
        width=width,
        height=height,
        file_ext="jpg",
        md5=md5,
        thumb_url=f"https://cdn.donmai.us/preview/{native_id}.jpg",
        sample_url=f"https://cdn.donmai.us/sample/{native_id}.jpg",
        original_url=f"https://cdn.donmai.us/original/{native_id}.jpg",
        tags=tags if tags is not None else ["1girl", "hatsune_miku"],
        artists=["test_artist"],
        score=score,
        created_at=datetime(2026, 1, 1, 12, 0, tzinfo=timezone.utc),
    )


def test_hard_blacklist_matching_and_no_false_positives():
    assert len(HARD_BLACKLIST) >= 20
    assert is_hard_blacklisted_tag("loli") is True
    assert is_hard_blacklisted_tag("cat_loli") is True
    assert is_hard_blacklisted_tag("SHOTA_boy") is True
    assert is_hard_blacklisted_tag("guro") is True
    assert is_hard_blacklisted_tag("deepfake") is True
    # Must NOT produce false positives on normal anime tags like lollipop
    assert is_hard_blacklisted_tag("lollipop") is False
    assert is_hard_blacklisted_tag("hatsune_miku") is False
    assert contains_hard_blacklisted_tags(["1girl", "lollipop", "blue_hair"]) is False
    assert contains_hard_blacklisted_tags(["1girl", "guro"]) is True


def test_hard_blacklist_can_be_disabled():
    assert is_hard_blacklist_enabled() is True
    post = _make_post(
        uid="danbooru:777",
        rating=ContentRating.explicit,
        tags=["1girl", "loli"],
    )
    assert filter_post(post, safety_mode=SafetyMode.nsfw, soft_blocked_tags=set()) is False

    set_hard_blacklist_enabled(False)
    try:
        assert is_hard_blacklist_enabled() is False
        assert is_hard_blacklisted_tag("loli") is False
        assert contains_hard_blacklisted_tags(["1girl", "guro"]) is False
        assert filter_post(post, safety_mode=SafetyMode.nsfw, soft_blocked_tags=set()) is True
        # SFW rating isolation keeps working independently of the toggle
        assert filter_post(post, safety_mode=SafetyMode.sfw, soft_blocked_tags=set()) is False
    finally:
        set_hard_blacklist_enabled(True)

    assert is_hard_blacklist_enabled() is True
    assert is_hard_blacklisted_tag("loli") is True


def test_danbooru_two_tag_strategy():
    upstream, remaining, excludes = apply_danbooru_two_tag_strategy(
        include_tags=["1girl", "hatsune_miku", "white_thighhighs", "highres"],
        exclude_tags=["monochrome"],
        safety_mode=SafetyMode.nsfw,
        has_credentials=False,
    )
    assert len(upstream) == 2
    # Should prioritize selective tags over generic 1girl/highres
    assert "hatsune_miku" in upstream
    assert "white_thighhighs" in upstream
    assert set(remaining) == {"1girl", "highres"}
    assert excludes == ["monochrome"]

    # In SFW mode, reserves 1 slot for rating:general
    up_sfw, rem_sfw, _ = apply_danbooru_two_tag_strategy(
        include_tags=["hatsune_miku", "twintails"],
        exclude_tags=[],
        safety_mode=SafetyMode.sfw,
        has_credentials=False,
    )
    assert "rating:general" in up_sfw
    assert len(up_sfw) == 2
    assert len(rem_sfw) == 1


def test_md5_dedup_keeps_higher_res_and_merges_alt_sources():
    p_low = _make_post(
        uid="gelbooru:100",
        source="gelbooru",
        md5="abc123def",
        width=800,
        height=600,
        tags=["1girl", "tag_from_gel"],
    )
    p_high = _make_post(
        uid="danbooru:200",
        source="danbooru",
        md5="ABC123DEF",
        width=2400,
        height=1800,
        tags=["1girl", "tag_from_dan"],
    )
    deduped, merged = deduplicate_posts([p_low, p_high])
    assert len(deduped) == 1
    assert merged == 1
    winner = deduped[0]
    assert winner.uid == "danbooru:200"
    assert len(winner.alt_sources) == 1
    assert winner.alt_sources[0].source == "gelbooru"
    assert "tag_from_gel" in winner.tags
    assert "tag_from_dan" in winner.tags


def test_proxy_ssrf_guard_and_webp_conversion():
    # Allowed image domains
    assert validate_proxy_target_url("https://cdn.donmai.us/sample/abc.jpg").startswith("https://")
    assert validate_proxy_target_url("https://w.wallhaven.cc/full/xx/wallhaven-1.png").startswith("https://")

    # Blocked SSRF targets
    for bad in [
        "http://127.0.0.1:8000/api/v1/settings",
        "http://localhost:3100/health",
        "http://192.168.1.1/admin",
        "http://169.254.169.254/latest/meta-data/",
        "file:///etc/passwd",
        "https://evil.example.com/image.jpg",
    ]:
        with pytest.raises(ValueError):
            validate_proxy_target_url(bad)

    # WebP thumbnail conversion
    buf = io.BytesIO()
    Image.new("RGB", (1200, 900), color=(40, 120, 220)).save(buf, format="PNG")
    webp_data = convert_to_webp_thumbnail(buf.getvalue(), max_edge=400)
    with Image.open(io.BytesIO(webp_data)) as out_img:
        assert out_img.format == "WEBP"
        assert max(out_img.size) == 400


@pytest.mark.asyncio
async def test_gateway_api_safety_auth_favorites_and_search(tmp_path: Path):
    test_settings = Settings(
        api_token="test-secret-token",
        sqlite_db_path=str(tmp_path / "test.db"),
        image_cache_dir=str(tmp_path / "cache"),
        booru_bridge_url="http://127.0.0.1:39999",
    )
    app = create_app(test_settings)

    # Mock upstream responses for deterministic testing
    async def fake_search_site(**kwargs) -> Tuple[List[UnifiedPost], Optional[str]]:
        site = kwargs["site"]
        posts = [
            _make_post(
                uid=f"{site}:1",
                source=site,
                rating=ContentRating.general,
                tags=["1girl", "hatsune_miku", "twintails"],
                md5="md5_safe_001",
                width=1920,
                height=1080,
            ),
            _make_post(
                uid=f"{site}:2",
                source=site,
                rating=ContentRating.explicit,
                tags=["1girl", "hatsune_miku", "nsfw"],
                md5="md5_nsfw_002",
                width=1600,
                height=2400,
            ),
            _make_post(
                uid=f"{site}:3",
                source=site,
                rating=ContentRating.explicit,
                tags=["1girl", "loli", "hatsune_miku"],
                md5="md5_hard_003",
            ),
            _make_post(
                uid=f"{site}:4",
                source=site,
                rating=ContentRating.general,
                tags=["1girl", "guro", "hatsune_miku"],
                md5="md5_hard_004",
            ),
        ]
        return posts, "2"

    async def fake_wallhaven(**kwargs):
        return [], None

    async with app.router.lifespan_context(app):
        container = app.state.container
        container.booru_client.search_site = fake_search_site
        container.wallhaven.search = fake_wallhaven

        transport = httpx.ASGITransport(app=app)
        async with httpx.AsyncClient(transport=transport, base_url="http://test") as client:
            # 1. Health endpoint works without auth
            h = await client.get("/api/v1/health")
            assert h.status_code == 200
            assert h.json()["status"] == "ok"

            # 2. Protected endpoints reject missing/wrong token
            unauth = await client.get("/api/v1/settings")
            assert unauth.status_code == 401
            wrong = await client.get("/api/v1/settings", headers={"X-API-Token": "wrong"})
            assert wrong.status_code == 401

            headers = {"X-API-Token": "test-secret-token"}

            # 3. Default safety mode is SFW; hard blacklist is always enforced
            s_resp = await client.get("/api/v1/settings", headers=headers)
            assert s_resp.status_code == 200
            s_data = s_resp.json()
            assert s_data["safetyMode"] == "sfw"
            assert s_data["hardBlacklistEnforced"] is True

            # 4. SFW Search: must physically exclude explicit AND hard-blacklisted posts, AND resolve Chinese alias "初音未来"
            res_sfw = await client.post(
                "/api/v1/search",
                headers=headers,
                json={"query": "初音未来", "sources": ["danbooru", "rule34"]},
            )
            assert res_sfw.status_code == 200
            body_sfw = res_sfw.json()
            assert body_sfw["appliedSafetyMode"] == "sfw"
            # rule34 is nsfw_only, so only danbooru:1 (general) should appear!
            assert len(body_sfw["items"]) == 1
            assert body_sfw["items"][0]["uid"] == "danbooru:1"
            assert body_sfw["items"][0]["rating"] == "general"
            assert body_sfw["items"][0]["thumbUrl"].startswith("/api/v1/proxy/image?")

            # 5. NSFW Search: allows explicit (danbooru:2) and general (danbooru:1), but STILL blocks hard blacklist (3 & 4)
            res_nsfw = await client.post(
                "/api/v1/search",
                headers=headers,
                json={"query": "hatsune_miku", "sources": ["danbooru"], "safetyMode": "nsfw"},
            )
            assert res_nsfw.status_code == 200
            uids_nsfw = {item["uid"] for item in res_nsfw.json()["items"]}
            assert uids_nsfw == {"danbooru:1", "danbooru:2"}

            # 5b. Explicit-only adult filter returns ONLY explicit items (still blocking hard blacklist)
            res_explicit_only = await client.post(
                "/api/v1/search",
                headers=headers,
                json={
                    "query": "hatsune_miku",
                    "sources": ["safebooru", "danbooru"],
                    "safetyMode": "nsfw",
                    "ratings": ["explicit"],
                },
            )
            assert res_explicit_only.status_code == 200
            exp_items = res_explicit_only.json()["items"]
            assert len(exp_items) == 1
            assert exp_items[0]["uid"] == "danbooru:2"
            assert exp_items[0]["rating"] == "explicit"

            # 6. Querying a hard-blacklisted tag directly returns empty + warning
            res_hard_q = await client.post(
                "/api/v1/search",
                headers=headers,
                json={"query": "loli", "sources": ["danbooru"], "safetyMode": "nsfw"},
            )
            assert res_hard_q.status_code == 200
            assert res_hard_q.json()["items"] == []
            assert any(w["code"] == "hard_blacklist_rejected" for w in res_hard_q.json()["warnings"])

            # 7. Soft blacklist update cannot disable hard blacklist
            upd = await client.put(
                "/api/v1/settings",
                headers=headers,
                json={"softBlockedTags": ["monochrome", "loli"], "safetyMode": "mixed"},
            )
            assert upd.status_code == 200
            assert upd.json()["safetyMode"] == "mixed"
            assert upd.json()["softBlockedTags"] == ["monochrome"]  # loli stays in hard level, not soft

            # 8. Chinese tag autocomplete works via local tag_aliases
            ac = await client.get("/api/v1/tags/autocomplete?q=初音", headers=headers)
            assert ac.status_code == 200
            assert any(item["tag"] == "hatsune_miku" for item in ac.json())

            # 9. Favorites CRUD + SFW isolation on favorites + hard-blacklist rejection
            fav_ok = await client.post(
                "/api/v1/favorites",
                headers=headers,
                json={"post": body_sfw["items"][0], "collectionName": "miku"},
            )
            assert fav_ok.status_code == 201

            # Explicit favorite saved, then hidden when listing in SFW mode
            explicit_post = _make_post(uid="danbooru:99", rating=ContentRating.explicit, tags=["1girl"])
            fav_exp = await client.post(
                "/api/v1/favorites",
                headers=headers,
                json={"post": explicit_post.model_dump(by_alias=True, mode="json"), "collectionName": "r18"},
            )
            assert fav_exp.status_code == 201

            favs_sfw = await client.get("/api/v1/favorites?safetyMode=sfw", headers=headers)
            assert favs_sfw.status_code == 200
            assert favs_sfw.json()["total"] == 1
            assert favs_sfw.json()["items"][0]["uid"] == "danbooru:1"

            favs_nsfw = await client.get("/api/v1/favorites?safetyMode=nsfw", headers=headers)
            assert favs_nsfw.json()["total"] == 2

            # Hard-blacklisted post cannot be favorited
            hard_post = _make_post(uid="danbooru:666", rating=ContentRating.explicit, tags=["1girl", "guro"])
            fav_bad = await client.post(
                "/api/v1/favorites",
                headers=headers,
                json={"post": hard_post.model_dump(by_alias=True, mode="json")},
            )
            assert fav_bad.status_code == 403

            # Delete favorite
            del_resp = await client.delete("/api/v1/favorites/danbooru:1", headers=headers)
            assert del_resp.status_code == 200
            assert del_resp.json()["deleted"] is True

            # 10. Proxy endpoint rejects unauthorized and SSRF URLs even with valid signature
            bad_url = "http://127.0.0.1:8000/api/v1/health"
            bad_sig = sign_proxy_params(bad_url, "danbooru", "thumb", "test-secret-token")
            ssrf_resp = await client.get(
                f"/api/v1/proxy/image?url={bad_url}&source=danbooru&kind=thumb&sig={bad_sig}"
            )
            assert ssrf_resp.status_code == 400

            # 11. Release download relay strictly rejects non-repo URLs even with valid signature
            evil_rel = "https://github.com/evil/repo/releases/download/v1.0.0/malware.apk"
            evil_sig = sign_proxy_params(evil_rel, "github_release", "release", "test-secret-token")
            rel_resp = await client.get(
                f"/api/v1/updates/download?url={evil_rel}&name=malware.apk&sig={evil_sig}"
            )
            assert rel_resp.status_code == 400


def test_semver_comparison_for_github_updates():
    assert parse_semver_tuple("v1.2.3") == (1, 2, 3)
    assert parse_semver_tuple("1.0.0+1") == (1, 0, 0)
    assert is_newer_version("v1.0.1", "1.0.0") is True
    assert is_newer_version("v1.0.0", "1.0.0") is False
    assert is_newer_version("v0.9.9", "1.0.0") is False
    assert is_newer_version("v2.0.0", "1.9.5") is True


def test_smart_query_cleaning_and_paren_stripping():
    from app.services.aggregator import parse_freeform_query, strip_tag_paren_suffix
    from app.core.schemas import AiFilterMode
    from app.services.content_filter import filter_post

    inc, exc, rats = parse_freeform_query("初音:，白丝 -黑白", [], [], [])
    assert inc == ["初音", "白丝"]
    assert exc == ["黑白"]
    assert rats == []
    assert strip_tag_paren_suffix("hu_tao_(genshin_impact)") == "hu_tao"
    assert strip_tag_paren_suffix("hatsune_miku") == "hatsune_miku"

    ai_post = _make_post(uid="xbooru:88", tags=["1girl", "ai_generated", "stable_diffusion"])
    human_post = _make_post(uid="yandere:89", tags=["1girl", "hatsune_miku"])
    assert filter_post(ai_post, safety_mode=SafetyMode.sfw, soft_blocked_tags=set(), ai_filter=AiFilterMode.exclude) is False
    assert filter_post(human_post, safety_mode=SafetyMode.sfw, soft_blocked_tags=set(), ai_filter=AiFilterMode.exclude) is True
    assert filter_post(ai_post, safety_mode=SafetyMode.sfw, soft_blocked_tags=set(), ai_filter=AiFilterMode.only) is True
    assert filter_post(human_post, safety_mode=SafetyMode.sfw, soft_blocked_tags=set(), ai_filter=AiFilterMode.only) is False


def test_phash_visual_similarity_and_ehentai_hard_guard():
    import io
    from PIL import Image, ImageDraw
    from app.adapters.ehentai_adapter import _is_gallery_hard_blocked
    from app.services.dedup import hamming_distance_hex
    from app.services.phash import compute_phash_hex

    # Generate a structured image and a resized/recompressed copy -> small Hamming distance
    img1 = Image.new("RGB", (256, 256), (20, 30, 60))
    draw1 = ImageDraw.Draw(img1)
    draw1.rectangle([20, 20, 120, 220], fill=(240, 180, 50))
    draw1.ellipse([130, 60, 240, 200], fill=(70, 200, 240))
    buf1 = io.BytesIO()
    img1.save(buf1, format="PNG")

    img2 = img1.resize((128, 128), Image.Resampling.BILINEAR)
    buf2 = io.BytesIO()
    img2.save(buf2, format="JPEG", quality=75)

    # Distinct image -> large Hamming distance
    img3 = Image.new("RGB", (256, 256), (240, 240, 240))
    draw3 = ImageDraw.Draw(img3)
    draw3.polygon([(128, 10), (10, 240), (245, 240)], fill=(15, 15, 15))
    buf3 = io.BytesIO()
    img3.save(buf3, format="PNG")

    h1 = compute_phash_hex(buf1.getvalue())
    h2 = compute_phash_hex(buf2.getvalue())
    h3 = compute_phash_hex(buf3.getvalue())
    assert h1 and h2 and h3
    dist_same = hamming_distance_hex(h1, h2)
    dist_diff = hamming_distance_hex(h1, h3)
    assert dist_same is not None and dist_same <= 4
    assert dist_diff is not None and dist_diff > 10

    # E-Hentai hard blacklist guard
    assert _is_gallery_hard_blocked("Normal Artbook", ["female:long hair", "misc:artbook"]) is False
    assert _is_gallery_hard_blocked("Blocked Gallery", ["female:loli", "misc:cg"]) is True
    assert _is_gallery_hard_blocked("Extreme Guro Test", ["misc:artbook"]) is True


@pytest.mark.asyncio
async def test_phase3_artists_and_wd14_endpoints(tmp_path):
    from httpx import ASGITransport, AsyncClient

    settings = Settings(
        api_token="p3-secret",
        sqlite_db_path=str(tmp_path / "p3.db"),
        image_cache_dir=str(tmp_path / "cache"),
        wd14_model_dir=str(tmp_path / "models_onnx"),
    )
    app = create_app(settings)
    headers = {"X-API-Token": "p3-secret"}

    async with app.router.lifespan_context(app):
        container = app.state.container

        async def fake_booru_search(**kwargs):
            return [
                _make_post(uid="yandere:501", source="yandere", rating=ContentRating.general, tags=["1girl", "wlop"]),
                _make_post(uid="yandere:502", source="yandere", rating=ContentRating.explicit, tags=["1girl", "guro"]),
            ], None

        container.booru_client.search_site = fake_booru_search

        transport = ASGITransport(app=app)
        async with AsyncClient(transport=transport, base_url="http://test") as client:
            # 1. WD14 status endpoint returns cleanly even before model download
            st = await client.get("/api/v1/ai/wd14/status", headers=headers)
            assert st.status_code == 200
            assert st.json()["modelPresent"] is False

            # 2. Follow artist -> immediate sync stores clean post and drops hard-blacklisted post
            follow = await client.post(
                "/api/v1/artists",
                headers=headers,
                json={"source": "yandere", "artistHandle": "wlop", "displayName": "WLOP"},
            )
            assert follow.status_code == 201
            artist_id = follow.json()["id"]
            assert follow.json()["postCount"] == 1

            # 3. Artist feed returns proxied items respecting safety mode
            feed = await client.get(f"/api/v1/artists/feed?artistId={artist_id}&safetyMode=sfw", headers=headers)
            assert feed.status_code == 200
            assert len(feed.json()["items"]) == 1
            assert feed.json()["items"][0]["uid"] == "yandere:501"
            assert "/api/v1/proxy/image?" in feed.json()["items"][0]["thumbUrl"]

            # 4. Unfollow deletes artist & links cleanly
            unfollow = await client.delete(f"/api/v1/artists/{artist_id}", headers=headers)
            assert unfollow.status_code == 200
            assert unfollow.json()["deleted"] is True

            # 5. Pixiv PKCE OAuth start & callback code extraction
            pkce = await client.post("/api/v1/auth/pixiv/start", headers=headers)
            assert pkce.status_code == 200
            pkce_body = pkce.json()
            assert pkce_body["stateId"]
            assert "code_challenge=" in pkce_body["loginUrl"]
            assert container.pixiv.extract_oauth_code("pixiv://account/login?code=abc_123&via=login") == "abc_123"


@pytest.mark.asyncio
async def test_hard_blacklist_toggle_api_and_env_default(tmp_path):
    headers = {"X-API-Token": "toggle-secret"}
    base_kwargs = {
        "api_token": "toggle-secret",
        "image_cache_dir": str(tmp_path / "cache"),
        "booru_bridge_url": "http://127.0.0.1:39999",
    }

    # Explicit config/env value disables the hard blacklist on startup
    env_settings = Settings(
        sqlite_db_path=str(tmp_path / "env.db"),
        hard_blacklist_enabled=False,
        **base_kwargs,
    )
    env_app = create_app(env_settings)
    try:
        async with env_app.router.lifespan_context(env_app):
            transport = httpx.ASGITransport(app=env_app)
            async with httpx.AsyncClient(transport=transport, base_url="http://test") as client:
                s = await client.get("/api/v1/settings", headers=headers)
                assert s.status_code == 200
                assert s.json()["hardBlacklistEnforced"] is False
                assert is_hard_blacklisted_tag("loli") is False
                # Re-enable through the settings API
                upd = await client.put(
                    "/api/v1/settings",
                    headers=headers,
                    json={"hardBlacklistEnabled": True},
                )
                assert upd.status_code == 200
                assert upd.json()["hardBlacklistEnforced"] is True
                assert is_hard_blacklisted_tag("loli") is True
    finally:
        set_hard_blacklist_enabled(True)

    # Runtime toggle persists in SQLite across restarts
    runtime_settings = Settings(
        sqlite_db_path=str(tmp_path / "runtime.db"),
        **base_kwargs,
    )
    runtime_app = create_app(runtime_settings)
    try:
        async with runtime_app.router.lifespan_context(runtime_app):
            transport = httpx.ASGITransport(app=runtime_app)
            async with httpx.AsyncClient(transport=transport, base_url="http://test") as client:
                s = await client.get("/api/v1/settings", headers=headers)
                assert s.json()["hardBlacklistEnforced"] is True
                upd = await client.put(
                    "/api/v1/settings",
                    headers=headers,
                    json={"hardBlacklistEnabled": False},
                )
                assert upd.json()["hardBlacklistEnforced"] is False

        restarted_app = create_app(runtime_settings)
        async with restarted_app.router.lifespan_context(restarted_app):
            transport = httpx.ASGITransport(app=restarted_app)
            async with httpx.AsyncClient(transport=transport, base_url="http://test") as client:
                s2 = await client.get("/api/v1/settings", headers=headers)
                assert s2.json()["hardBlacklistEnforced"] is False
                upd2 = await client.put(
                    "/api/v1/settings",
                    headers=headers,
                    json={"hardBlacklistEnabled": True},
                )
                assert upd2.json()["hardBlacklistEnforced"] is True
    finally:
        set_hard_blacklist_enabled(True)
