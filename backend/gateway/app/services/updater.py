from __future__ import annotations

import asyncio
import os
import re
import shutil
from pathlib import Path
from typing import AsyncIterator, List, Optional, Tuple
from urllib.parse import urlencode

import httpx

from app.core.config import PROJECT_ROOT, Settings
from app.core.schemas import ReleaseAssetInfo, UpdateCheckResponse, UpdatePullResponse
from app.core.security import sign_proxy_params


def _find_git_executable() -> Optional[str]:
    found = shutil.which("git")
    if found:
        return found
    candidates = [
        Path.home() / "AppData" / "Local" / "AndroidTools" / "git" / "cmd" / "git.exe",
        Path(r"C:\Program Files\Git\cmd\git.exe"),
        Path(r"C:\Program Files (x86)\Git\cmd\git.exe"),
    ]
    for p in candidates:
        if p.exists():
            return str(p)
    return None


def parse_semver_tuple(raw: Optional[str]) -> Optional[Tuple[int, int, int]]:
    if not raw:
        return None
    cleaned = raw.strip().lstrip("vV")
    # Strip build number like 1.0.0+1 or prerelease suffix
    cleaned = cleaned.split("+")[0].split("-")[0]
    m = re.match(r"^(\d+)(?:\.(\d+))?(?:\.(\d+))?$", cleaned)
    if not m:
        return None
    return (
        int(m.group(1)),
        int(m.group(2) or 0),
        int(m.group(3) or 0),
    )


def is_newer_version(latest: Optional[str], current: Optional[str]) -> bool:
    lt = parse_semver_tuple(latest)
    ct = parse_semver_tuple(current)
    if lt is None or ct is None:
        return False
    return lt > ct


def _classify_asset_platform(name: str) -> str:
    lower = name.lower()
    if lower.endswith(".apk"):
        return "android"
    if "windows" in lower or lower.endswith(".exe") or lower.endswith(".msix"):
        return "windows"
    return "other"


class UpdaterService:
    def __init__(self, settings: Settings, repo_root: Path = PROJECT_ROOT) -> None:
        self.settings = settings
        self.repo_root = repo_root
        self._client = httpx.AsyncClient(
            proxy=settings.effective_proxy,
            timeout=httpx.Timeout(10.0, connect=4.0),
            headers={
                "Accept": "application/vnd.github+json",
                "User-Agent": "AnimeAggregator-Updater/1.0",
            },
        )

    async def close(self) -> None:
        await self._client.aclose()

    async def _run_git(self, *args: str, timeout: float = 20.0) -> Tuple[int, str, str]:
        git_exe = _find_git_executable()
        if not git_exe:
            return 127, "", "git executable not found"

        env = os.environ.copy()
        if self.settings.effective_proxy:
            env.setdefault("HTTP_PROXY", self.settings.effective_proxy)
            env.setdefault("HTTPS_PROXY", self.settings.effective_proxy)

        proc = await asyncio.create_subprocess_exec(
            git_exe,
            *args,
            cwd=str(self.repo_root),
            env=env,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        try:
            stdout_b, stderr_b = await asyncio.wait_for(proc.communicate(), timeout=timeout)
        except asyncio.TimeoutError:
            proc.kill()
            return 124, "", f"git {' '.join(args)} timed out"
        return (
            proc.returncode or 0,
            stdout_b.decode("utf-8", errors="replace").strip(),
            stderr_b.decode("utf-8", errors="replace").strip(),
        )

    async def _fetch_github_latest_release(self) -> Tuple[Optional[dict], Optional[str]]:
        repo = self.settings.github_repo
        try:
            resp = await self._client.get(
                f"https://api.github.com/repos/{repo}/releases/latest"
            )
            if resp.status_code == 200:
                return resp.json(), None
            if resp.status_code == 404:
                # Fallback to listing releases (in case only prereleases exist)
                list_resp = await self._client.get(
                    f"https://api.github.com/repos/{repo}/releases",
                    params={"per_page": 1},
                )
                if list_resp.status_code == 200:
                    items = list_resp.json()
                    if isinstance(items, list) and items:
                        return items[0], None
                return None, None
            return None, f"GitHub API HTTP {resp.status_code}"
        except Exception as exc:
            return None, f"GitHub Release 查询失败: {exc}"

    async def _fetch_github_head_commit(self) -> Tuple[Optional[str], Optional[str]]:
        repo = self.settings.github_repo
        branch = self.settings.github_branch
        try:
            resp = await self._client.get(
                f"https://api.github.com/repos/{repo}/commits/{branch}"
            )
            if resp.status_code == 200:
                data = resp.json()
                sha = str(data.get("sha") or "")[:7] or None
                msg = str((data.get("commit") or {}).get("message") or "").splitlines()[0]
                return sha, msg
        except Exception:
            pass
        return None, None

    async def check_updates(
        self, client_version: Optional[str] = None
    ) -> UpdateCheckResponse:
        repo = self.settings.github_repo
        branch = self.settings.github_branch
        repo_url = f"https://github.com/{repo}"
        releases_url = f"{repo_url}/releases"

        warnings: List[str] = []
        git_available = False
        current_commit: Optional[str] = None
        remote_commit: Optional[str] = None
        remote_msg: Optional[str] = None
        behind_commits = 0

        git_task = None
        if (self.repo_root / ".git").exists() and _find_git_executable():
            rc, out, _ = await self._run_git("rev-parse", "--short", "HEAD")
            if rc == 0 and out:
                git_available = True
                current_commit = out
                git_task = asyncio.create_task(
                    self._run_git("fetch", "origin", branch, "--quiet", timeout=12.0)
                )

        release_task = asyncio.create_task(self._fetch_github_latest_release())

        if git_task is not None:
            frc, _, ferr = await git_task
            if frc == 0:
                _, r_sha, _ = await self._run_git("rev-parse", "--short", f"origin/{branch}")
                if r_sha:
                    remote_commit = r_sha
                _, r_msg, _ = await self._run_git("log", "-1", "--pretty=%s", f"origin/{branch}")
                if r_msg:
                    remote_msg = r_msg
                crc, cnt_out, _ = await self._run_git(
                    "rev-list", "--count", f"HEAD..origin/{branch}"
                )
                if crc == 0 and cnt_out.isdigit():
                    behind_commits = int(cnt_out)
            elif ferr:
                warnings.append(f"git fetch 警告: {ferr.splitlines()[0]}")

        release_data, rel_warn = await release_task
        if rel_warn:
            warnings.append(rel_warn)

        if not remote_commit:
            gh_sha, gh_msg = await self._fetch_github_head_commit()
            remote_commit = gh_sha
            if gh_msg and not remote_msg:
                remote_msg = gh_msg

        latest_tag: Optional[str] = None
        latest_name: Optional[str] = None
        latest_notes: Optional[str] = None
        latest_url: Optional[str] = None
        latest_pub: Optional[str] = None
        assets: List[ReleaseAssetInfo] = []

        if release_data:
            latest_tag = release_data.get("tag_name")
            latest_name = release_data.get("name") or latest_tag
            latest_notes = release_data.get("body")
            latest_url = release_data.get("html_url") or releases_url
            latest_pub = release_data.get("published_at")
            for a in release_data.get("assets") or []:
                dl = a.get("browser_download_url")
                name = a.get("name")
                if dl and name:
                    sig = sign_proxy_params(
                        url=dl,
                        source="github_release",
                        kind="release",
                        secret=self.settings.api_token,
                    )
                    proxy_qs = urlencode({"url": dl, "name": name, "sig": sig})
                    assets.append(
                        ReleaseAssetInfo(
                            name=name,
                            download_url=dl,
                            proxy_download_url=f"/api/v1/updates/download?{proxy_qs}",
                            size_bytes=int(a.get("size") or 0),
                            platform=_classify_asset_platform(name),
                        )
                    )

        has_backend_update = behind_commits > 0 or (
            bool(current_commit and remote_commit and current_commit != remote_commit)
        )
        effective_client_ver = client_version or self.settings.app_version
        has_client_update = is_newer_version(latest_tag, effective_client_ver)

        return UpdateCheckResponse(
            repo=repo,
            repo_url=repo_url,
            releases_url=releases_url,
            branch=branch,
            git_available=git_available,
            current_commit=current_commit,
            remote_commit=remote_commit,
            remote_commit_message=remote_msg,
            behind_commits=behind_commits,
            has_backend_update=has_backend_update,
            current_client_version=effective_client_ver,
            latest_release_tag=latest_tag,
            latest_release_name=latest_name,
            latest_release_notes=latest_notes,
            latest_release_url=latest_url,
            latest_release_published_at=latest_pub,
            has_client_update=has_client_update,
            assets=assets,
            warning=" | ".join(warnings) if warnings else None,
        )

    async def pull_backend_updates(self) -> UpdatePullResponse:
        if not (self.repo_root / ".git").exists():
            return UpdatePullResponse(
                success=False,
                updated=False,
                message="当前后端目录不是 Git 仓库，无法执行 git pull。",
            )
        if not _find_git_executable():
            return UpdatePullResponse(
                success=False,
                updated=False,
                message="未在宿主机检测到 git 可执行文件。",
            )

        branch = self.settings.github_branch
        _, prev_sha, _ = await self._run_git("rev-parse", "--short", "HEAD")

        # Refuse to pull if tracked files have uncommitted local modifications
        _, status_out, _ = await self._run_git("status", "--porcelain", "--untracked-files=no")
        if status_out:
            return UpdatePullResponse(
                success=False,
                updated=False,
                previous_commit=prev_sha or None,
                current_commit=prev_sha or None,
                message="检测到本地有未提交的源码改动，为防止冲突已中止拉取。请先在电脑提交或暂存更改。",
                output=status_out,
            )

        frc, fout, ferr = await self._run_git("fetch", "origin", branch, timeout=25.0)
        if frc != 0:
            return UpdatePullResponse(
                success=False,
                updated=False,
                previous_commit=prev_sha or None,
                current_commit=prev_sha or None,
                message="从 GitHub 拉取远程引用失败（请检查本机网络或代理）。",
                output="\n".join(x for x in (fout, ferr) if x),
            )

        prc, pout, perr = await self._run_git("pull", "--ff-only", "origin", branch, timeout=30.0)
        _, curr_sha, _ = await self._run_git("rev-parse", "--short", "HEAD")
        combined = "\n".join(x for x in (pout, perr) if x)

        if prc != 0:
            return UpdatePullResponse(
                success=False,
                updated=False,
                previous_commit=prev_sha or None,
                current_commit=curr_sha or None,
                message="无法以 fast-forward 方式自动合并更新，请在电脑端手动执行 git pull。",
                output=combined,
            )

        updated = bool(prev_sha and curr_sha and prev_sha != curr_sha)
        deps_changed = False
        if updated:
            _, diff_files, _ = await self._run_git("diff", "--name-only", prev_sha, curr_sha)
            changed_list = diff_files.splitlines()
            deps_changed = any(
                f.endswith("requirements.txt") or f.endswith("package.json")
                for f in changed_list
            )

        return UpdatePullResponse(
            success=True,
            updated=updated,
            previous_commit=prev_sha or None,
            current_commit=curr_sha or None,
            message=(
                f"已成功从 GitHub 更新至 {curr_sha}，请重启本地网关使新代码生效。"
                if updated
                else "当前后端代码已是 GitHub 最新版本，无需更新。"
            ),
            output=combined or "Already up to date.",
            restart_required=updated,
            deps_changed=deps_changed,
        )

    def validate_release_asset_url(self, url: str) -> str:
        allowed_prefix = f"https://github.com/{self.settings.github_repo}/releases/download/"
        if not url.startswith(allowed_prefix):
            raise ValueError("Only official release assets from the configured GitHub repository are allowed.")
        return url

    async def stream_release_asset(
        self, url: str, file_name: str
    ) -> Tuple[AsyncIterator[bytes], str, Optional[str]]:
        self.validate_release_asset_url(url)
        stream_client = httpx.AsyncClient(
            proxy=self.settings.effective_proxy,
            follow_redirects=True,
            timeout=httpx.Timeout(120.0, connect=10.0),
            headers={"User-Agent": "AnimeAggregator-Updater/1.0"},
        )
        req = stream_client.build_request("GET", url)
        resp = await stream_client.send(req, stream=True)
        if resp.status_code >= 400:
            status_code = resp.status_code
            await resp.aclose()
            await stream_client.aclose()
            raise RuntimeError(f"GitHub asset download HTTP {status_code}")

        if file_name.lower().endswith(".apk"):
            content_type = "application/vnd.android.package-archive"
        else:
            content_type = resp.headers.get("content-type", "application/octet-stream")
        content_length = resp.headers.get("content-length")

        async def _iter() -> AsyncIterator[bytes]:
            try:
                async for chunk in resp.aiter_bytes(chunk_size=131072):
                    yield chunk
            finally:
                await resp.aclose()
                await stream_client.aclose()

        return _iter(), content_type, content_length
