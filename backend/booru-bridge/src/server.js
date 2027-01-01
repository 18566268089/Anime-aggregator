import express from 'express';
import Booru from 'booru';
import { ProxyAgent, setGlobalDispatcher } from 'undici';

const HOST = process.env.BOORU_BRIDGE_HOST || '127.0.0.1';
const PORT = Number(process.env.BOORU_BRIDGE_PORT || 3100);
const PROXY_URL = process.env.HTTPS_PROXY || process.env.HTTP_PROXY || '';
const E621_UA =
  process.env.E621_USER_AGENT || 'AnimeAggregator/0.1 (personal-self-hosted)';

if (PROXY_URL) {
  try {
    setGlobalDispatcher(new ProxyAgent(PROXY_URL));
    console.log(`[booru-bridge] ProxyAgent enabled: ${PROXY_URL}`);
  } catch (err) {
    console.warn(`[booru-bridge] Invalid proxy URL ignored: ${err.message}`);
  }
}

const app = express();
app.use(express.json({ limit: '1mb' }));

// Per-site simple rate limiter (timestamps of last outbound request)
const lastRequestAt = new Map();

async function throttleSite(siteKey, rateLimitMs = 400) {
  const now = Date.now();
  const prev = lastRequestAt.get(siteKey) || 0;
  const wait = rateLimitMs - (now - prev);
  if (wait > 0 && wait < 5000) {
    await new Promise((r) => setTimeout(r, wait));
  }
  lastRequestAt.set(siteKey, Date.now());
}

function normalizeRating(raw, fallback = 'questionable') {
  if (!raw) return fallback;
  const v = String(raw).trim().toLowerCase();
  if (['g', 's', 'safe', 'general'].includes(v)) return 'general';
  if (['sensitive', 'sketchy'].includes(v)) return 'sensitive';
  if (['q', 'questionable'].includes(v)) return 'questionable';
  if (['e', 'explicit', 'nsfw'].includes(v)) return 'explicit';
  return fallback;
}

function extractExt(url, fallback = 'jpg') {
  if (!url) return fallback;
  try {
    const clean = url.split('?')[0];
    const m = clean.match(/\.([a-zA-Z0-9]{2,5})$/);
    return m ? m[1].toLowerCase() : fallback;
  } catch {
    return fallback;
  }
}

function toIsoDate(raw) {
  if (!raw) return new Date().toISOString();
  if (typeof raw === 'number') {
    const ms = raw < 1e12 ? raw * 1000 : raw;
    return new Date(ms).toISOString();
  }
  const d = new Date(raw);
  return Number.isNaN(d.getTime()) ? new Date().toISOString() : d.toISOString();
}

async function fetchJsonWithTimeout(url, options = {}, timeoutMs = 4000) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const resp = await fetch(url, {
      ...options,
      signal: controller.signal,
      headers: {
        'User-Agent':
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
        Accept: 'application/json, text/plain, */*',
        ...(options.headers || {}),
      },
    });
    if (!resp.ok) {
      throw new Error(`HTTP ${resp.status} ${resp.statusText}`);
    }
    const text = await resp.text();
    if (!text || !text.trim()) return [];
    return JSON.parse(text);
  } finally {
    clearTimeout(timer);
  }
}

function mapGelbooruFamily(siteKey, baseUrl, rawPosts, forcedRating = null) {
  const list = Array.isArray(rawPosts)
    ? rawPosts
    : Array.isArray(rawPosts?.post)
      ? rawPosts.post
      : [];
  const results = [];
  for (const p of list) {
    const id = String(p.id ?? '');
    if (!id) continue;
    let fileUrl = p.file_url || p.image || '';
    if (fileUrl && !fileUrl.startsWith('http') && p.directory && p.image) {
      fileUrl = `${baseUrl}/images/${p.directory}/${p.image}`;
    }
    let sampleUrl = p.sample_url || fileUrl;
    if (sampleUrl && !sampleUrl.startsWith('http') && p.directory && p.image) {
      sampleUrl = `${baseUrl}/samples/${p.directory}/sample_${p.image}`;
    }
    let thumbUrl = p.preview_url || sampleUrl || fileUrl;
    if (thumbUrl && !thumbUrl.startsWith('http') && p.directory && p.image) {
      thumbUrl = `${baseUrl}/thumbnails/${p.directory}/thumbnail_${p.image}`;
    }
    if (!fileUrl) continue;
    const rawTags = typeof p.tags === 'string' ? p.tags.split(/\s+/).filter(Boolean) : [];
    results.push({
      uid: `${siteKey}:${id}`,
      source: siteKey,
      nativeId: id,
      postUrl: `${baseUrl}/index.php?page=post&s=view&id=${id}`,
      rating: forcedRating || normalizeRating(p.rating),
      width: Number(p.width || 0),
      height: Number(p.height || 0),
      fileExt: extractExt(fileUrl),
      md5: p.md5 || p.hash || null,
      thumbUrl,
      sampleUrl: sampleUrl || fileUrl,
      originalUrl: fileUrl,
      tags: rawTags,
      artists: [],
      score: Number(p.score || 0),
      createdAt: toIsoDate(p.created_at || p.change),
    });
  }
  return results;
}

async function queryDanbooru({ tags, page, limit, credentials, timeoutMs }) {
  const params = new URLSearchParams({
    limit: String(Math.min(limit, 100)),
    page: String(page),
  });
  if (tags.length > 0) {
    params.set('tags', tags.join(' '));
  }
  const headers = {};
  if (credentials?.username && credentials?.api_key) {
    const auth = Buffer.from(
      `${credentials.username}:${credentials.api_key}`
    ).toString('base64');
    headers.Authorization = `Basic ${auth}`;
  }
  const data = await fetchJsonWithTimeout(
    `https://danbooru.donmai.us/posts.json?${params.toString()}`,
    { headers },
    timeoutMs
  );
  if (!Array.isArray(data)) return [];
  const results = [];
  for (const p of data) {
    const originalUrl = p.file_url || p.large_file_url || '';
    if (!p.id || !originalUrl) continue;
    const thumbUrl = p.preview_file_url || p.large_file_url || originalUrl;
    const sampleUrl = p.large_file_url || originalUrl;
    const tagList = (p.tag_string || '').split(/\s+/).filter(Boolean);
    const artists = (p.tag_string_artist || '').split(/\s+/).filter(Boolean);
    results.push({
      uid: `danbooru:${p.id}`,
      source: 'danbooru',
      nativeId: String(p.id),
      postUrl: `https://danbooru.donmai.us/posts/${p.id}`,
      rating: normalizeRating(p.rating),
      width: Number(p.image_width || 0),
      height: Number(p.image_height || 0),
      fileExt: p.file_ext || extractExt(originalUrl),
      md5: p.md5 || null,
      thumbUrl,
      sampleUrl,
      originalUrl,
      tags: tagList,
      artists,
      score: Number(p.score || 0),
      createdAt: toIsoDate(p.created_at),
    });
  }
  return results;
}

async function queryMoebooru(siteKey, baseUrl, { tags, page, limit, timeoutMs }) {
  const params = new URLSearchParams({
    limit: String(Math.min(limit, 100)),
    page: String(page),
  });
  if (tags.length > 0) {
    params.set('tags', tags.join(' '));
  }
  const data = await fetchJsonWithTimeout(
    `${baseUrl}/post.json?${params.toString()}`,
    {},
    timeoutMs
  );
  if (!Array.isArray(data)) return [];
  const results = [];
  for (const p of data) {
    const originalUrl = p.file_url || p.jpeg_url || p.sample_url || '';
    if (!p.id || !originalUrl) continue;
    results.push({
      uid: `${siteKey}:${p.id}`,
      source: siteKey,
      nativeId: String(p.id),
      postUrl: `${baseUrl}/post/show/${p.id}`,
      rating: normalizeRating(p.rating),
      width: Number(p.width || 0),
      height: Number(p.height || 0),
      fileExt: p.file_ext || extractExt(originalUrl),
      md5: p.md5 || null,
      thumbUrl: p.preview_url || p.sample_url || originalUrl,
      sampleUrl: p.sample_url || p.jpeg_url || originalUrl,
      originalUrl,
      tags: (p.tags || '').split(/\s+/).filter(Boolean),
      artists: [],
      score: Number(p.score || 0),
      createdAt: toIsoDate(p.created_at),
    });
  }
  return results;
}

async function queryGelbooruSite(siteKey, baseUrl, { tags, page, limit, credentials, timeoutMs, forcedRating = null }) {
  const params = new URLSearchParams({
    page: 'dapi',
    s: 'post',
    q: 'index',
    json: '1',
    limit: String(Math.min(limit, 100)),
    pid: String(Math.max(0, page - 1)),
  });
  if (tags.length > 0) {
    params.set('tags', tags.join(' '));
  }
  if (credentials?.api_key && credentials?.user_id) {
    params.set('api_key', credentials.api_key);
    params.set('user_id', credentials.user_id);
  }
  const url = `${baseUrl}/index.php?${params.toString()}`;
  const data = await fetchJsonWithTimeout(url, {}, timeoutMs);
  return mapGelbooruFamily(siteKey, baseUrl, data, forcedRating);
}

async function queryE621({ tags, page, limit, safetyMode, credentials, timeoutMs }) {
  const domain = safetyMode === 'sfw' ? 'https://e926.net' : 'https://e621.net';
  const params = new URLSearchParams({
    limit: String(Math.min(limit, 100)),
    page: String(page),
  });
  if (tags.length > 0) {
    params.set('tags', tags.join(' '));
  }
  const headers = { 'User-Agent': E621_UA };
  if (credentials?.username && credentials?.api_key) {
    const auth = Buffer.from(
      `${credentials.username}:${credentials.api_key}`
    ).toString('base64');
    headers.Authorization = `Basic ${auth}`;
  }
  const data = await fetchJsonWithTimeout(
    `${domain}/posts.json?${params.toString()}`,
    { headers },
    timeoutMs
  );
  const posts = Array.isArray(data?.posts) ? data.posts : [];
  const results = [];
  for (const p of posts) {
    const originalUrl = p.file?.url || p.sample?.url || '';
    if (!p.id || !originalUrl) continue;
    const allTags = [
      ...(p.tags?.general || []),
      ...(p.tags?.character || []),
      ...(p.tags?.copyright || []),
      ...(p.tags?.species || []),
      ...(p.tags?.artist || []),
    ];
    results.push({
      uid: `e621:${p.id}`,
      source: 'e621',
      nativeId: String(p.id),
      postUrl: `${domain}/posts/${p.id}`,
      rating: normalizeRating(p.rating),
      width: Number(p.file?.width || 0),
      height: Number(p.file?.height || 0),
      fileExt: p.file?.ext || extractExt(originalUrl),
      md5: p.file?.md5 || null,
      thumbUrl: p.preview?.url || p.sample?.url || originalUrl,
      sampleUrl: p.sample?.url || originalUrl,
      originalUrl,
      tags: allTags,
      artists: p.tags?.artist || [],
      score: Number(p.score?.total || 0),
      createdAt: toIsoDate(p.created_at),
    });
  }
  return results;
}

async function queryViaAtoraBooru(siteKey, { tags, limit }) {
  const aliasMap = {
    safebooru: 'sb',
    danbooru: 'db',
    gelbooru: 'gb',
    yandere: 'yd',
    rule34: 'r34',
    konachan: 'kc',
    e621: 'e6',
    xbooru: 'xb',
  };
  const booruAlias = aliasMap[siteKey] || siteKey;
  const posts = await Booru.search(booruAlias, tags, { limit: Math.min(limit, 100) });
  return posts
    .filter((p) => p.fileUrl)
    .map((p) => ({
      uid: `${siteKey}:${p.id}`,
      source: siteKey,
      nativeId: String(p.id),
      postUrl: p.postView || p.fileUrl,
      rating: normalizeRating(p.rating),
      width: Number(p.width || 0),
      height: Number(p.height || 0),
      fileExt: extractExt(p.fileUrl),
      md5: p.data?.md5 || null,
      thumbUrl: p.sampleUrl || p.fileUrl,
      sampleUrl: p.sampleUrl || p.fileUrl,
      originalUrl: p.fileUrl,
      tags: Array.isArray(p.tags) ? p.tags : [],
      artists: [],
      score: Number(p.score || 0),
      createdAt: toIsoDate(p.createdAt),
    }));
}

app.get('/health', (_req, res) => {
  res.json({
    status: 'ok',
    service: 'booru-bridge',
    booruSitesLoaded: Object.keys(Booru.sites || {}).length,
    proxyConfigured: Boolean(PROXY_URL),
  });
});

app.post('/search', async (req, res) => {
  const {
    site,
    tags = [],
    page = 1,
    limit = 40,
    safetyMode = 'sfw',
    credentials = {},
    rateLimitMs = 400,
    timeoutMs = 3800,
  } = req.body || {};

  if (!site) {
    return res.status(400).json({ error: 'Missing site parameter' });
  }

  try {
    await throttleSite(site, rateLimitMs);
    let posts = [];
    const safePage = Math.max(1, Number(page) || 1);
    const safeLimit = Math.min(100, Math.max(1, Number(limit) || 40));

    switch (site) {
      case 'danbooru':
        posts = await queryDanbooru({ tags, page: safePage, limit: safeLimit, credentials, timeoutMs });
        break;
      case 'safebooru':
        posts = await queryGelbooruSite('safebooru', 'https://safebooru.org', {
          tags,
          page: safePage,
          limit: safeLimit,
          credentials,
          timeoutMs,
          forcedRating: 'general',
        });
        break;
      case 'gelbooru':
        posts = await queryGelbooruSite('gelbooru', 'https://gelbooru.com', {
          tags,
          page: safePage,
          limit: safeLimit,
          credentials,
          timeoutMs,
        });
        break;
      case 'rule34':
        posts = await queryGelbooruSite('rule34', 'https://api.rule34.xxx', {
          tags,
          page: safePage,
          limit: safeLimit,
          credentials,
          timeoutMs,
        });
        break;
      case 'xbooru':
        posts = await queryGelbooruSite('xbooru', 'https://xbooru.com', {
          tags,
          page: safePage,
          limit: safeLimit,
          credentials,
          timeoutMs,
        });
        break;
      case 'yandere':
        posts = await queryMoebooru('yandere', 'https://yande.re', {
          tags,
          page: safePage,
          limit: safeLimit,
          timeoutMs,
        });
        break;
      case 'konachan': {
        const domain = safetyMode === 'sfw' ? 'https://konachan.net' : 'https://konachan.com';
        posts = await queryMoebooru('konachan', domain, {
          tags,
          page: safePage,
          limit: safeLimit,
          timeoutMs,
        });
        break;
      }
      case 'e621':
        posts = await queryE621({
          tags,
          page: safePage,
          limit: safeLimit,
          safetyMode,
          credentials,
          timeoutMs,
        });
        break;
      default:
        posts = await queryViaAtoraBooru(site, { tags, limit: safeLimit });
        break;
    }

    return res.json({
      site,
      posts,
      nextCursor: posts.length > 0 ? String(safePage + 1) : null,
    });
  } catch (err) {
    const isAbort = err.name === 'AbortError';
    return res.status(isAbort ? 504 : 502).json({
      site,
      error: isAbort ? 'Upstream request timed out' : err.message || 'Upstream error',
      posts: [],
    });
  }
});

app.get('/autocomplete', async (req, res) => {
  const q = String(req.query.q || '').trim();
  const limit = Math.min(20, Math.max(1, Number(req.query.limit || 10)));
  if (!q) return res.json({ suggestions: [] });

  try {
    const params = new URLSearchParams({
      'search[query]': q,
      'search[type]': 'tag_query',
      limit: String(limit),
    });
    const data = await fetchJsonWithTimeout(
      `https://danbooru.donmai.us/autocomplete.json?${params.toString()}`,
      {},
      2500
    );
    const catMap = { 0: 'general', 1: 'artist', 3: 'copyright', 4: 'character', 5: 'meta' };
    const suggestions = Array.isArray(data)
      ? data.map((item) => ({
          tag: item.value || item.label,
          source: 'danbooru',
          category: catMap[item.category] || 'general',
          postCount: item.post_count ?? null,
        }))
      : [];
    return res.json({ suggestions });
  } catch (err) {
    return res.json({ suggestions: [], warning: err.message });
  }
});

app.listen(PORT, HOST, () => {
  console.log(`[booru-bridge] Listening on http://${HOST}:${PORT}`);
});
