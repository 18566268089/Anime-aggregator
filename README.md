# Anime Aggregator

自用跨平台（Windows + Android）动漫图片在线聚合检索系统。

- 架构与设计文档：[docs/TECH_SPEC.md](docs/TECH_SPEC.md)

## 核心特性

- **本地聚合网关（FastAPI + Node.js `booru-bridge`）**：支持 Safebooru、Danbooru（含 >2 Tag 内存二次过滤与 TLS 兼容）、Gelbooru、Yande.re、Rule34.xxx、Konachan、e621/e926、Xbooru、Wallhaven，单站 4s 超时隔离、MD5 跨站去重与 `altSources` 合并。
- **防盗链图片反代 & WebP LRU 缓存**：自动补全 `Referer` / 浏览器 TLS 指纹，缩略图转码 WebP 本地磁盘 LRU 缓存（默认 5GB / TTL 7 天），大图/原图流式转发，内置 SSRF 域名白名单校验。
- **严格分级隔离与合规防线**：`SFW 纯一般向 / 混合模糊 / 全量开放` 三档隔离，后端代码级硬编码全局黑名单不可关闭。
- **纯 Flutter 双端客户端（Windows + Android）**：LAN / Tailscale 自动择优探测、中/日/英标签别名补全、瀑布流与高级筛选抽屉、大图手势/Windows 快捷键/老板键、云端同步收藏夹、Android `FLAG_SECURE` 防窥与相册保存。
- **GitHub 托管自更新**：设置页内置「检查 GitHub 更新」「一键拉取后端更新 (`git pull --ff-only`)」「下载最新 GitHub Release 客户端安装包」，配套 `.github/workflows/release.yml` 自动编译发布 Android APK 与 Windows 客户端。

## 快速开始

### 1. 配置本地环境变量

```powershell
Copy-Item .env.example .env
# 编辑 .env 设置强随机 API_TOKEN 及可选 HTTP_PROXY / 站点 API Key
```

### 2. 启动本地后端网关

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\dev-start.ps1
```

或使用 Docker Compose 部署（方便迁移至海外 VPS）：

```bash
docker compose up -d --build
```

### 3. 构建双端客户端

本地构建脚本会自动从 `.env` 与本机网络注入 `API_TOKEN`、局域网 IP 及 Tailscale IP（不进入源码仓库）：

```powershell
# 构建 Android Release APK
powershell -ExecutionPolicy Bypass -File .\scripts\build-android.ps1

# 构建 Windows Release .exe（需开启开发人员模式与 Visual Studio C++ 桌面工作负载）
powershell -ExecutionPolicy Bypass -File .\scripts\build-windows.ps1
```

### 4. 通过 GitHub Releases 托管客户端更新

推送 `v*` 标签（例如 `git tag v1.0.1 && git push origin v1.0.1`）或在 GitHub Actions 手动触发 **Build and Release Anime Aggregator**，即可自动构建并发布 `app-release.apk` 与 Windows 压缩包至 Releases，客户端设置页可直接检测并拉取更新。
