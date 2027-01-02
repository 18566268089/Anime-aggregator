# 跨平台动漫图片在线聚合检索系统 — 定版技术架构文档

> [!NOTE]
> 本文档为**最终技术定版方案**，面向个人自用，已结合你的选型决策完成收敛：
> 1. **后端部署**：本地 Windows 电脑 / NAS（Docker 化部署，零服务器成本），通过 **Tailscale** 供手机远程安全访问；
> 2. **双端客户端**：**纯 Flutter** 原生跨端客户端（同时编译 Windows 桌面端与 Android 手机端）；
> 3. **AI 自动打标**：后端集成轻量 **WD14 / WD v3 Tagger (ONNX)**，按需为无标签/社交平台图片补全标准 Tag 与分级。

---

## 1. 总体架构与已定技术栈

### 1.1 系统架构拓扑

```mermaid
flowchart TD
    Win["Windows 客户端 (Flutter Desktop .exe)"] -->|"局域网 IP 或 127.0.0.1"| Gateway["本地聚合网关 (Windows / NAS · Docker)"]
    And["Android 客户端 (Flutter .apk)"] -->|"Wi-Fi 直连内网 / 在外走 Tailscale 100.x.x.x"| Gateway

    Gateway --> Booru["Booru 适配器集群 (Node · AtoraSuunva/booru)"]
    Gateway --> Pixiv["Pixiv 适配器 (Python · pixivpy)"]
    Gateway --> Social["社交画师同步 Worker (gallery-dl / twikit)"]
    Gateway --> Gallery["图集适配器 (E-Hentai 元数据 API)"]
    Gateway --> Proxy["防盗链图片反代 & WebP 缩略图 LRU 缓存"]
    Gateway --> Filter["统一分级校验 + 硬黑名单 + MD5/pHash 去重"]
    Gateway --> Tagger["WD14 Tagger (ONNX Runtime · 按需补标)"]

    Gateway --> DB[("SQLite WAL + FTS5 (收藏/屏蔽词/画师/标签映射)")]
```

### 1.2 定版技术选型表

| 模块 | 选定技术方案 | 核心作用与优势 |
| :--- | :--- | :--- |
| **Windows + Android 双端** | **Flutter**（单一 Dart 代码库分别编译 `.exe` 与 `.apk`） | 原生 GPU 渲染高刷瀑布流、双指缩放与手势返回、支持 Windows 本地目录批量归档与 Android 指纹锁/后台模糊遮罩；同时保留未来脱离网关直连部分 Booru 的扩展能力。 |
| **本地聚合网关** | **Python FastAPI**（主力）+ **Node.js 轻服务**（封装 `AtoraSuunva/booru`） | 一次配置所有站点 API Key、Cookie、代理与黑名单，双端零重复配置；`curl_cffi` 模拟浏览器 TLS 指纹，减轻端侧兼容压力。 |
| **AI 自动打标模块** | **WD14 / WD v3 Tagger (ONNX Runtime)**（如 `SmilingWolf/wd-vit-tagger-v3` 或 `wd-swinv2-tagger-v3`） | 约 300–400MB 轻量模型，**纯 CPU 即可运行**（有 N 卡更快）；无任何商业 API 审查拦截，天然输出标准 Booru 英文 Tag 与四级分级置信度。 |
| **数据库** | **SQLite**（开启 WAL 模式 + FTS5 全文检索） | 零运维单文件，双端收藏、历史、屏蔽词和画师订阅流实时一致，备份只需复制 `.db` 文件。 |
| **网络与远程互联** | **Windows / NAS 本地网络代理** + **Tailscale** 私有组网 | 零服务器费用；家中连内网 Wi-Fi 满速访问，出门开 Tailscale 加密穿透回家；随时可一键迁移至海外 VPS。 |

---

## 2. 多源站点接入矩阵（一般向 + 丰富成人向）

同一协议家族的站点共用同一套适配器模板，只需在配置表增加条目即可快速扩容。

### 2.1 单张插画 Booru 矩阵（主力实时检索源）

底层由 Node 子服务复用 **`AtoraSuunva/booru`** 与自研 FastAPI 适配器协同驱动：

| 站点 | 内容侧重 | 协议引擎 | 接入要求与策略 | 优先级 |
| :--- | :--- | :--- | :--- | :--- |
| **Gelbooru** | 一般向 + **极丰富成人向** | Gelbooru | 免费注册获取 `api_key` 与 `user_id`；支持多 Tag 组合不受限 | P0（必接） |
| **Rule34.xxx** | **纯成人向**（同人角色极其丰富） | Gelbooru / Shimmie 变体 | 标准 Booru 接口，配置基础 API Key 并控制请求频次 | P0（必接） |
| **Danbooru** | 一般向 + 高质量精选成人向 | Danbooru v2 | 免费账号单次查询**最多 2 个 Tag**，超出部分由网关内存二次过滤 | P0（必接） |
| **Yande.re** | 高清原画、画集扫图 + **高质量 R18** | Moebooru | JSON 接口规范，大图分辨率高、`rating` 准确 | P0（必接） |
| **Konachan** | 高清宽屏壁纸 + 成人向大图 | Moebooru | `.com`（含成人向）与 `.net`（纯一般向）按全局安全模式切换 | P1 |
| **Safebooru** | **纯一般向**（一般向模式核心底座） | Gelbooru | 无需登录认证，确保一般向模式纯净度 | P0（必接） |
| **e621 / e926** | 兽向 / Furry（e621 含成人，e926 一般向） | e621 API | 接口规范，请求头必须附带合规的自定义 `User-Agent` | P1 |
| **Xbooru** | 成人向与混合向补充图库 | Gelbooru | 兼容 Gelbooru 协议，低成本增加成人向覆盖面 | P1 |
| **Rule34 Paheal** | 欧美/二次元混合成人向补充 | Shimmie2 | 标签风格偏简短词组，适合作为模糊关键词补充源 | P2 |
| **Wallhaven** | 桌面/手机高清壁纸（SFW / Sketchy / NSFW） | Wallhaven REST API | 填免费 API Key 解锁 NSFW；入参自动将下划线转为空格分词 | P1 |
| **Zerochan** | 一般向角色高清美图 | 自定义 JSON / 解析 | 严格限流间隔，避免触发高频拦截 | P2 |
| **Sankaku Complex** | 综合二次元图库（成人向极其丰富） | 私有 API | Cloudflare 与频控较严，设为**默认关闭、手动勾选开启**的扩展源 | P3（可选） |

### 2.2 一手画师与社交平台

| 站点 | 内容类型 | 技术方案 | 关键策略 |
| :--- | :--- | :--- | :--- |
| **Pixiv** | 一般向 + **一手 R-18 原创/同人** | **`upbit/pixivpy`** + 个人 `refresh_token` | 按时间拉取前几页后在网关按 `total_bookmarks` 重排模拟热门排序；图片强制走网关反代加 `Referer` 头。 |
| **X (Twitter)** | 画师最新随笔、未搬运一手图 | **`mikf/gallery-dl`** 或 **`d60/twikit`** + **小号 Cookie** | **不做全站实时盲搜**；由后台 Worker 每 30–60 分钟低频同步关注画师媒体栏，拉回后过 **WD14 Tagger** 补齐 Tag 与分级。 |
| **Bluesky** | 海外画师公开动态（含 NSFW） | AT Protocol 公开 API | 协议开放，同步关注画师 Media Feed，同样走 WD14 补标入库。 |

### 2.3 漫画 / 同人志 / CG 画集（独立频道）

| 站点 | 内容类型 | 技术方案 | 界面交互 |
| :--- | :--- | :--- | :--- |
| **E-Hentai / ExHentai** | 成人向同人志、漫画、游戏 CG 集 | 官方元数据 JSON API + 个人 Cookie（严格限频） | Flutter 内置**独立“图集 Tab”**（画廊列表 → 漫画双页/条漫阅读器），不与单张插画混排。 |

---

## 3. 核心数据结构与接口规范

### 3.1 统一数据模型 (`UnifiedPost`)

网关将所有站点返回的数据归一化为统一 JSON，Flutter 端直接反序列化为 Dart 模型：

```dart
enum ContentRating { general, sensitive, questionable, explicit }

class AltSource {
  final String source;
  final String postUrl;
  final String originalUrl;
  const AltSource({required this.source, required this.postUrl, required this.originalUrl});
}

class UnifiedPost {
  final String uid;             // 全局唯一 ID: "${source}:${nativeId}"
  final String source;          // "danbooru" | "gelbooru" | "rule34" | "pixiv" | "x" ...
  final String nativeId;
  final String postUrl;
  final ContentRating rating;
  final int width;
  final int height;
  final String fileExt;
  final String? md5;
  final String? phash;

  // 统一指向网关反代与缓存地址，避免 Flutter 端直连防盗链域失败
  final String thumbUrl;
  final String sampleUrl;
  final String originalUrl;

  final List<String> tags;
  final List<String> artists;
  final int score;
  final DateTime createdAt;
  final List<AltSource> altSources;
  final bool aiTagged;          // 标记是否经 WD14 Tagger 补全过标签

  // ...
}
```

### 3.2 网关核心 API 端点

所有请求头统一携带本地私有 `X-API-Token` 校验，防止局域网内误扫或未授权访问。

| 端点 | 方法 | 职责 |
| :--- | :--- | :--- |
| `/api/v1/health` | `GET` | Flutter 启动时并发探测本地局域网 IP 与 Tailscale IP，自动选择最快连通节点 |
| `/api/v1/search` | `POST` | 并发查询勾选站点，执行分级过滤、硬黑名单拦截、MD5/pHash 去重，返回结果与各站 `nextCursors` |
| `/api/v1/proxy/image` | `GET` | 自动补充目标站 `Referer` / `User-Agent` / `curl_cffi` TLS 指纹；缩略图自动转码 WebP 并命中本地磁盘 LRU 缓存 |
| `/api/v1/tags/autocomplete` | `GET` | 联合本地 `tag_aliases` 中/日/英词典与 Booru 联想接口返回标准 Tag 建议 |
| `/api/v1/artists/feed` | `GET` | 获取后台定时同步的 Pixiv / X / Bluesky 关注画师最新插画（已含 WD14 补标结果） |
| `/api/v1/galleries/search` | `GET` | E-Hentai 独立图集检索与画廊详情页数据 |
| `/api/v1/favorites` | `GET/POST/DELETE` | 双端同步的收藏夹与自定义分类分组管理 |
| `/api/v1/settings` | `GET/PUT` | 全局安全模式、屏蔽词库、站点开关、API Key 配置 |

---

## 4. 关键核心模块设计

### 4.1 本地 WD14 Tagger (ONNX) 按需打标流水线

为兼顾速度与本地 CPU/GPU 资源，WD14 不对 Booru 图片重复运行，仅做**按需触发**：

```mermaid
flowchart LR
    In["新拉取的图片条目"] --> Check{"是否有完整标准 Tag 与分级? (如 Booru 系)"}
    Check -->|"是"| Skip["跳过 AI 推理，直接使用原站 Tag & Rating"]
    Check -->|"否 (如 X / Bluesky / 本地导入 / 存疑图)"| Thumb["读取 448x448 缩略图"]
    Thumb --> ONNX["ONNX Runtime 推理 (SmilingWolf/wd-vit-tagger-v3)"]
    ONNX --> Output["提取置信度 >= 0.35 的标准英文 Tag + 四级 Rating 概率"]
    Output --> Guard["取源站分级与 AI 判定的更严格值 -> 写入本地缓存库"]
```

- **硬件与性能参考**：`wd-vit-tagger-v3` 或 `wd-swinv2-tagger-v3` 模型约 300–400MB；若宿主机无独立显卡，使用 `onnxruntime` CPU 推理单张图约 50–200ms；若有 NVIDIA 显卡安装 `onnxruntime-gpu`，单张约 10–25ms。
- **异步队列**：后台同步 X 画师新图时，逐张排队推理并持久化进 SQLite，因此你在手机上点开“画师动态”时已是秒开且可直接按 Tag 筛选的状态。

### 4.2 多源并发调度与跨站去重

- **超时隔离**：`asyncio.gather(..., return_exceptions=True)` 并发请求各站，单站设 `4s` 超时；某站限流或波动时仅在响应 `warnings` 字段返回提示，不影响其余站点展示。
- **Danbooru 2-Tag 限制绕过**：组合超过 2 个 Tag 时，取前 2 个区分度最高的 Tag 请求 Danbooru（`limit=100`），剩余 Tag 与排除词由网关内存过滤。
- **两级去重**：
  1. 相同 `md5` 直接合并；
  2. 无统一 MD5（如 Pixiv 对比 Danbooru）时，计算缩略图 **64-bit pHash**，汉明距离 `<= 5` 自动合并，保留高分辨率及 Tag 最全条目为主卡片，其他来源存入 `altSources`。

### 4.3 严格分级隔离与合规防线

- **前端三档安全模式**（双端同步或支持设备端独立锁死）：
  - `SFW 安全模式`：网关物理过滤，仅输出 `general`，不回传任何敏感缩略图 URL。
  - `混合模式`：`questionable / explicit` 默认模糊遮罩，点击临时解锁查看。
  - `全量模式`：直接显示全部内容（Windows 支持快捷键一键切回安全模式）。
- **后端全局硬黑名单（Hard Blacklist，默认开启）**：
  - 默认无论搜一般向还是成人向，后端强制剔除涉及未成年外观色情、真实人物 Deepfake 换脸、极端血腥虐杀等高危违禁标签；可通过 `HARD_BLACKLIST_ENABLED=false` 或设置接口 `hardBlacklistEnabled` 关闭，关闭后安全分级隔离仍然生效。**不接入搬运未授权付费墙内容的盗版站**。

### 4.4 本地图片代理与磁盘缓存控制

- 缩略图经 `/api/v1/proxy/image` 统一转成 `WebP` 缓存在本地磁盘，设置 **LRU 上限（例如默认 5GB / TTL 7 天）**，自动淘汰旧缓存。
- 预览大图与原图下载采用**流式转发（Streaming）**，不长期占满硬盘（只有用户主动点“收藏”且开启“本地持久化备份”时才落盘保存原图）。

---

## 5. 纯 Flutter 双端设计规范（Windows + Android）

### 5.1 双端网络自动切换策略（Zero-Config 连接）

Flutter 客户端内置多端点列表（例如 `[局域网 IP:8000, Tailscale IP:8000]`）：
- **在家里 Wi-Fi 下**：`192.168.x.x` 最先响应，App 自动走千兆局域网直连，看原图零延迟。
- **出门在外**：局域网超时后（500ms）自动无缝切换至 Tailscale 分配的 `100.x.x.x` 虚拟内网 IP。

> [!IMPORTANT]
> **Android 端 Tailscale 与手机代理 App 的 `VpnService` 冲突提示**：
> 未 Root 的 Android 手机同一时刻只能运行 1 个占用系统 `VpnService` 的应用（如虚拟网关/TUN 模式的代理软件与 Tailscale 会互相顶掉）。
> - **日常推荐用法**：由于抓海外图站全部由家里的 Windows/NAS 网关代劳，你在外用手机刷自建图库时，**只需开启 Tailscale（关闭手机代理 App）**即可流畅看图；平时刷其他外网再切回代理 App（1 秒切换）。
> - **进阶无冲突**：若未来希望免切换并发使用，可将网关迁移至海外小 VPS + HTTPS 域名 + Token 鉴权，手机端即可彻底卸载 Tailscale。

### 5.2 双端核心交互与端侧专属功能

- **共享体验**：瀑布流虚拟列表（支持多列切换）、动态搜索框（支持 `+包含` `-排除` `rating:` 快捷胶囊与中文别名自动补全）、精细筛选抽屉（分级、源站勾选、竖屏/横屏比例、最低分辨率、排序）。
- **Windows 桌面端专属**：
  - 鼠标滚轮缩放列数、悬停预览、右键菜单（复制 Tag / 打开原站 / 加入屏蔽词）；
  - 键盘快捷键：`←/→` 切图、`F` 收藏、`S` 保存原图、`Space` 开关安全遮罩、`Esc` 关闭大图、`B` 老板键一键切为纯一般向或最小化；
  - 调用本地文件系统 API，支持自定义模板（如 `D:\AnimeGallery\{rating}\{artist}\{source}_{id}.{ext}`）一键批量下载归档。
- **Android 手机端专属**：
  - 原生级高刷双列/三列瀑布流、大图双指捏合无级缩放、左右滑动切图、下滑手势关闭预览；
  - 长按图片弹出快捷面板（保存至系统相册 / 收藏到指定分类 / 一键屏蔽该画师或敏感 Tag）；
  - 接入 Android 系统生物识别（指纹/面容锁）+ `FLAG_SECURE` 切后台自动防截屏/隐藏多任务缩略图预览。

---

## 6. 数据库 Schema 设计 (SQLite)

```sql
PRAGMA journal_mode = WAL;

-- 1. 站点配置与凭据
CREATE TABLE site_configs (
    site_key TEXT PRIMARY KEY,
    enabled INTEGER NOT NULL DEFAULT 1,
    nsfw_enabled INTEGER NOT NULL DEFAULT 1,
    credentials_json TEXT,
    rate_limit_ms INTEGER DEFAULT 500,
    updated_at DATETIME DEFAULT CURRENT_TIMESTAMP
);

-- 2. 全局屏蔽词（hard 默认开启、可通过设置关闭；soft 用户可增删）
CREATE TABLE blocked_tags (
    tag TEXT PRIMARY KEY,
    level TEXT NOT NULL CHECK(level IN ('hard', 'soft')),
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP
);

-- 3. 关注画师（用于 Pixiv / X / Bluesky 后台低频同步）
CREATE TABLE followed_artists (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    source TEXT NOT NULL,
    artist_handle TEXT NOT NULL,
    display_name TEXT,
    last_cursor TEXT,
    last_synced_at DATETIME,
    UNIQUE(source, artist_handle)
);

-- 4. 收藏与后台同步作品池（含 WD14 补标结果）
CREATE TABLE posts_store (
    uid TEXT PRIMARY KEY,               -- `${source}:${nativeId}`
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

-- 全文索引加速多标签与关键词检索
CREATE VIRTUAL TABLE posts_fts USING fts5(uid UNINDEXED, tags_text, content='posts_store', content_rowid='rowid');

-- 5. 中/日/英标签映射表
CREATE TABLE tag_aliases (
    alias_text TEXT PRIMARY KEY,
    booru_tag TEXT NOT NULL,
    pixiv_keyword TEXT
);
```

---

## 7. 推荐工程目录结构与实施路线

### 7.1 项目目录规划

```text
anime-aggregator/
├── docker-compose.yml              # 一键启动 gateway + booru-bridge + 数据卷挂载
├── backend/
│   ├── gateway/                    # Python FastAPI 主网关
│   │   ├── app/
│   │   │   ├── main.py
│   │   │   ├── adapters/           # pixiv_adapter.py, x_adapter.py, eh_adapter.py, booru_client.py
│   │   │   ├── services/           # aggregator.py, dedup_phash.py, wd14_tagger.py, image_proxy.py
│   │   │   ├── db/                 # sqlite.py, models.py, hard_blacklist.txt
│   │   │   └── workers/            # artist_sync_scheduler.py
│   │   └── models_onnx/            # 存放 SmilingWolf/wd-vit-tagger-v3 (model.onnx + selected_tags.csv)
│   └── booru-bridge/               # 轻量 Node.js 服务 (封装 AtoraSuunva/booru 15+ 站点)
└── flutter_app/                    # 纯 Flutter 双端客户端 (Windows + Android)
    ├── lib/
    │   ├── core/                   # 网关自动探测(LAN/Tailscale)、API Client、本地鉴权锁
    │   ├── features/
    │   │   ├── search/             # 瀑布流、高级筛选抽屉、Tag 自动补全
    │   │   ├── viewer/             # 跨端大图浏览、手势缩放、键盘快捷键
    │   │   ├── artists/            # Pixiv / X 画师关注流
    │   │   ├── galleries/          # E-Hentai 独立漫画阅读器
    │   │   ├── favorites/          # 双端同步收藏夹与分类管理
    │   │   └── settings/           # 安全分级、站点开关、本地保存目录配置
    │   └── main.dart
    ├── windows/
    └── android/
```

### 7.2 分阶段实施计划

1. **Phase 1：本地网关底座 + 主力 Booru 矩阵（第 1–3 天）**
   - 在 Windows / NAS 跑通 `booru-bridge` + `FastAPI`；
   - 接入 `Gelbooru`、`Rule34`、`Danbooru`、`Yande.re`、`Safebooru`、`e621`、`Wallhaven`；
   - 完成 `/api/v1/proxy/image` WebP 缩略图缓存、统一分级校验、硬编码黑名单和 SQLite 初始化。
2. **Phase 2：Flutter 双端 MVP 上线（第 4–7 天）**
   - 搭建 Flutter 工程，打通 LAN / Tailscale 自动切换探测、瀑布流检索、高级筛选、收藏分类同步与大图手势/快捷键浏览；
   - 分别打通 Windows 桌面运行与 Android 真机 `.apk` 安装调试。
3. **Phase 3：Pixiv + X 追更 + WD14 Tagger + E-Hentai 完整体（第 2–3 周）**
   - 接入 `pixivpy` 与 Pixiv 防盗链反代；
   - 启动 `gallery-dl` / `twikit` 后台定时追更画师流，并挂载本地 **WD14 Tagger (ONNX)** 自动补标与 pHash 跨站去重；
   - 补充 Flutter 端“图集阅读器 Tab”（E-Hentai）、Windows 批量目录归档及 Android 指纹应用锁。
