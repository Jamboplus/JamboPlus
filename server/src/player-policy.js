/**
 * Remote player policy.
 *
 * Everything the native player needs to tune (default quality, buffering, ABR,
 * network timeouts, request headers, per-host header rules, URL rewrites and an
 * optional WebView script) is served from here via `/v1/app/bootstrap`.
 *
 * Fixing playback therefore never needs an app update:
 *   - change DEFAULT_PLAYER_POLICY below, commit and push (server redeploys), or
 *   - edit overrides live in the admin app (stored in app_config.player_policy_json).
 *
 * Installed apps cache the bootstrap and refresh it on every launch / live-sync
 * tick, then hand the effective policy to the native player on each channel open.
 */

const CHROME_UA =
  'Mozilla/5.0 (Linux; Android 13; Mobile) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Mobile Safari/537.36';

const DEFAULT_PLAYER_POLICY = Object.freeze({
  version: 1,
  // Quality every channel starts at. One of 240p | 360p | 480p | 720p | 1080p | auto.
  defaultQuality: '480p',
  userAgent: CHROME_UA,
  // Gateways authorise the player through X-Requested-With.
  appPackage: 'com.jamboplus',
  // If the native player fails, retry once in the WebView player before showing an error.
  autoFallback: true,
  buffer: {
    // Start quickly, then keep a deep cushion so live streams do not stall.
    startBufferMs: 1500,
    rebufferMs: 4000,
    minBufferMs: 20000,
    maxBufferMs: 60000,
    backBufferMs: 0,
  },
  abr: {
    bandwidthFraction: 0.75,
    minDurationForQualityIncreaseMs: 15000,
    maxDurationForQualityDecreaseMs: 10000,
    minDurationToRetainAfterDiscardMs: 25000,
    // First segment is picked against this estimate, so playback starts at the
    // default quality instead of crawling up from the lowest rendition.
    initialBitrateEstimate: 2500000,
  },
  live: {
    targetOffsetMs: 4000,
    minOffsetMs: 1000,
    maxOffsetMs: 8000,
    minSpeed: 1.0,
    maxSpeed: 1.05,
  },
  network: {
    connectTimeoutSec: 10,
    readTimeoutSec: 15,
    writeTimeoutSec: 15,
    loadRetryCount: 5,
    maxSameFormatRetries: 4,
    maxPlaylistResetReloads: 4,
    maxRequestsPerHost: 10,
  },
  // Soft bitrate cap per quality height (bits per second).
  bitrateCaps: {
    240: 600000,
    360: 1200000,
    480: 2200000,
    720: 4000000,
    1080: 7000000,
  },
  // Headers added to every request (below channel / host rules).
  headers: {},
  // [{ match: 'cdn.example.com', headers: { Referer, Origin, 'User-Agent' }, quality: '360p', engine: 'webview' }]
  // engine ('exoplayer' | 'webview') forces the player used for matching streams.
  hostRules: [],
  // [{ find: 'regex', replace: 'text', flags: 'i' }] applied to the stream URL.
  urlRewrites: [],
  // Optional JS evaluated in the gateway WebView after the page is ready.
  webViewScript: '',
});

const QUALITIES = ['240p', '360p', '480p', '720p', '1080p', 'auto'];
const MAX_RULES = 50;
const MAX_SCRIPT = 20000;

const NUMERIC_LIMITS = {
  buffer: {
    startBufferMs: [250, 15000],
    rebufferMs: [500, 30000],
    minBufferMs: [2000, 120000],
    maxBufferMs: [5000, 300000],
    backBufferMs: [0, 60000],
  },
  abr: {
    bandwidthFraction: [0.3, 1],
    minDurationForQualityIncreaseMs: [1000, 60000],
    maxDurationForQualityDecreaseMs: [1000, 60000],
    minDurationToRetainAfterDiscardMs: [1000, 120000],
    initialBitrateEstimate: [200000, 20000000],
  },
  live: {
    targetOffsetMs: [500, 60000],
    minOffsetMs: [0, 60000],
    maxOffsetMs: [1000, 120000],
    minSpeed: [0.9, 1],
    maxSpeed: [1, 1.5],
  },
  network: {
    connectTimeoutSec: [3, 60],
    readTimeoutSec: [3, 120],
    writeTimeoutSec: [3, 120],
    loadRetryCount: [0, 20],
    maxSameFormatRetries: [0, 20],
    maxPlaylistResetReloads: [0, 20],
    maxRequestsPerHost: [2, 32],
  },
};

function isPlainObject(value) {
  return value != null && typeof value === 'object' && !Array.isArray(value);
}

function clone(value) {
  return JSON.parse(JSON.stringify(value));
}

function deepMerge(base, extra) {
  if (!isPlainObject(extra)) return base;
  const out = { ...base };
  for (const [key, value] of Object.entries(extra)) {
    if (isPlainObject(value) && isPlainObject(base[key])) {
      out[key] = deepMerge(base[key], value);
    } else {
      out[key] = value;
    }
  }
  return out;
}

function clampNumber(value, [min, max], fallback) {
  const n = typeof value === 'number' ? value : Number.parseFloat(value);
  if (!Number.isFinite(n)) return fallback;
  return Math.min(max, Math.max(min, n));
}

function cleanText(value, max = 2000) {
  return typeof value === 'string' ? value.trim().slice(0, max) : '';
}

function cleanHeaders(raw) {
  const out = {};
  if (!isPlainObject(raw)) return out;
  for (const [name, value] of Object.entries(raw)) {
    const key = String(name).trim();
    const text = cleanText(value == null ? '' : String(value), 4000);
    // Header names are tokens; reject anything that could split a request.
    if (!/^[A-Za-z0-9!#$%&'*+.^_`|~-]+$/.test(key) || !text || /[\r\n]/.test(text)) continue;
    out[key] = text;
  }
  return out;
}

function normalizeQuality(value, fallback) {
  const text = cleanText(value, 12).toLowerCase();
  if (text === 'auto') return 'auto';
  const digits = text.replace(/[^0-9]/g, '');
  const candidate = digits ? `${digits}p` : '';
  return QUALITIES.includes(candidate) ? candidate : fallback;
}

function validRegex(source, flags) {
  try {
    new RegExp(source, flags);
    return true;
  } catch (_) {
    return false;
  }
}

/** Clamp and validate a (possibly partial) policy so a bad edit can never break playback. */
function sanitizePolicy(input) {
  const base = DEFAULT_PLAYER_POLICY;
  const src = isPlainObject(input) ? input : {};
  const out = clone(base);

  out.defaultQuality = normalizeQuality(src.defaultQuality, base.defaultQuality);
  out.userAgent = cleanText(src.userAgent, 500) || base.userAgent;
  out.appPackage = cleanText(src.appPackage, 120) || base.appPackage;
  out.autoFallback = typeof src.autoFallback === 'boolean' ? src.autoFallback : base.autoFallback;

  for (const [section, limits] of Object.entries(NUMERIC_LIMITS)) {
    const given = isPlainObject(src[section]) ? src[section] : {};
    for (const [field, range] of Object.entries(limits)) {
      out[section][field] = clampNumber(given[field], range, base[section][field]);
    }
  }

  // Keep ExoPlayer's invariants: start <= min <= max, and live offsets ordered.
  const buf = out.buffer;
  buf.minBufferMs = Math.min(buf.minBufferMs, buf.maxBufferMs);
  buf.startBufferMs = Math.min(buf.startBufferMs, buf.minBufferMs);
  buf.rebufferMs = Math.min(Math.max(buf.rebufferMs, buf.startBufferMs), buf.minBufferMs);
  const live = out.live;
  live.minOffsetMs = Math.min(live.minOffsetMs, live.targetOffsetMs);
  live.maxOffsetMs = Math.max(live.maxOffsetMs, live.targetOffsetMs);
  out.network.connectTimeoutSec = Math.round(out.network.connectTimeoutSec);
  out.network.readTimeoutSec = Math.round(out.network.readTimeoutSec);
  out.network.writeTimeoutSec = Math.round(out.network.writeTimeoutSec);
  out.network.loadRetryCount = Math.round(out.network.loadRetryCount);
  out.network.maxSameFormatRetries = Math.round(out.network.maxSameFormatRetries);
  out.network.maxPlaylistResetReloads = Math.round(out.network.maxPlaylistResetReloads);
  out.network.maxRequestsPerHost = Math.round(out.network.maxRequestsPerHost);

  const caps = isPlainObject(src.bitrateCaps) ? src.bitrateCaps : {};
  out.bitrateCaps = {};
  for (const height of Object.keys(base.bitrateCaps)) {
    out.bitrateCaps[height] = Math.round(
      clampNumber(caps[height], [100000, 50000000], base.bitrateCaps[height]),
    );
  }

  out.headers = cleanHeaders(src.headers);

  out.hostRules = [];
  if (Array.isArray(src.hostRules)) {
    for (const rule of src.hostRules.slice(0, MAX_RULES)) {
      if (!isPlainObject(rule)) continue;
      const match = cleanText(rule.match, 200).toLowerCase();
      if (!match) continue;
      const entry = { match, headers: cleanHeaders(rule.headers) };
      if (rule.quality != null && cleanText(String(rule.quality))) {
        entry.quality = normalizeQuality(rule.quality, out.defaultQuality);
      }
      const engine = cleanText(rule.engine, 12).toLowerCase();
      if (engine === 'exoplayer' || engine === 'webview') entry.engine = engine;
      out.hostRules.push(entry);
    }
  }

  out.urlRewrites = [];
  if (Array.isArray(src.urlRewrites)) {
    for (const rule of src.urlRewrites.slice(0, MAX_RULES)) {
      if (!isPlainObject(rule)) continue;
      const find = cleanText(rule.find, 500);
      const flags = cleanText(rule.flags, 6).replace(/[^gimsuy]/g, '');
      if (!find || !validRegex(find, flags)) continue;
      out.urlRewrites.push({
        find,
        replace: typeof rule.replace === 'string' ? rule.replace.slice(0, 1000) : '',
        flags,
      });
    }
  }

  out.webViewScript = typeof src.webViewScript === 'string' ? src.webViewScript.slice(0, MAX_SCRIPT) : '';
  out.version = base.version;
  return out;
}

function parseStored(raw) {
  if (raw == null || raw === '') return {};
  if (isPlainObject(raw)) return raw;
  try {
    const parsed = JSON.parse(String(raw));
    return isPlainObject(parsed) ? parsed : {};
  } catch (_) {
    return {};
  }
}

/** Effective policy = server defaults + stored overrides (+ legacy admin User-Agent). */
function effectivePolicy(row) {
  const overrides = parseStored(row && row.player_policy_json);
  const merged = deepMerge(clone(DEFAULT_PLAYER_POLICY), overrides);
  const legacyUa = cleanText(row && row.user_agent, 500);
  if (legacyUa && !overrides.userAgent) merged.userAgent = legacyUa;
  return sanitizePolicy(merged);
}

/** Only keep values that differ from the defaults so later default fixes still reach everyone. */
function diffFromDefaults(policy, base = DEFAULT_PLAYER_POLICY) {
  const out = {};
  for (const [key, value] of Object.entries(policy)) {
    if (key === 'version') continue;
    const def = base[key];
    if (isPlainObject(value) && isPlainObject(def)) {
      const nested = diffFromDefaults(value, def);
      if (Object.keys(nested).length) out[key] = nested;
    } else if (JSON.stringify(value) !== JSON.stringify(def)) {
      out[key] = value;
    }
  }
  return out;
}

/** Parse an admin payload (object or JSON string) into the overrides to persist. */
function overridesFromAdminInput(input) {
  let value = input;
  if (typeof value === 'string') {
    const text = value.trim();
    if (!text) return {};
    try {
      value = JSON.parse(text);
    } catch (_) {
      throw new Error('playerPolicy is not valid JSON');
    }
  }
  if (!isPlainObject(value)) throw new Error('playerPolicy must be a JSON object');
  return diffFromDefaults(sanitizePolicy(deepMerge(clone(DEFAULT_PLAYER_POLICY), value)));
}

module.exports = {
  CHROME_UA,
  DEFAULT_PLAYER_POLICY,
  sanitizePolicy,
  effectivePolicy,
  diffFromDefaults,
  overridesFromAdminInput,
};
