const { DEFAULT_PLAYER_POLICY, effectivePolicy } = require('./player-policy');

function parseBool(value, defaultValue = false) {
  if (value == null) return defaultValue;
  if (typeof value === 'boolean') return value;
  if (typeof value === 'number') return value !== 0;
  if (typeof value === 'string') {
    return value.toLowerCase() === 'true' || value === '1';
  }
  return defaultValue;
}

function parseIntSafe(value, defaultValue = 0) {
  if (value == null) return defaultValue;
  if (typeof value === 'number') return Math.trunc(value);
  const n = Number.parseInt(String(value), 10);
  return Number.isNaN(n) ? defaultValue : n;
}

function parseDouble(value, defaultValue = 0) {
  if (value == null) return defaultValue;
  if (typeof value === 'number') return value;
  const n = Number.parseFloat(String(value));
  return Number.isNaN(n) ? defaultValue : n;
}

function channelToJson(row) {
  const json = {
    id: row.id,
    name: row.name,
    image: row.image,
    category: row.category,
    description: row.description,
    isPremium: row.is_premium === 1,
    isLive: row.is_live === 1,
    streamUrl: row.stream_url,
    sortOrder: row.sort_order,
    enabled: row.enabled === 1,
    watchCount: row.watch_count || 0,
  };
  if (row.player_engine != null) json.playerEngine = row.player_engine;
  if (row.drm_type != null) json.drmType = row.drm_type;
  if (row.drm_license_url != null) json.drmLicenseUrl = row.drm_license_url;
  if (row.drm_clear_key != null) json.drmClearKey = row.drm_clear_key;
  // Sent with every request for this channel's stream (empty = automatic).
  json.streamReferer = row.stream_referer || '';
  json.streamOrigin = row.stream_origin || '';
  json.streamUserAgent = row.stream_user_agent || '';
  return json;
}

function channelToAppJson(row) {
  const json = channelToJson(row);
  delete json.enabled;
  delete json.sortOrder;
  return json;
}

function carouselToJson(row) {
  return {
    id: row.id,
    image: row.image,
    title: row.title,
    link: row.link,
    sortOrder: row.sort_order,
    enabled: row.enabled === 1,
  };
}

function carouselToAppJson(row) {
  const json = {
    id: row.id,
    image: row.image,
    title: row.title,
  };
  if (row.link) json.link = row.link;
  return json;
}

function pricingToJson(row) {
  return {
    id: row.id,
    name: row.name,
    durationDays: row.duration_days,
    price: row.price,
    originalPrice: row.original_price,
    enabled: row.enabled === 1,
    sortOrder: row.sort_order,
  };
}

function pricingToAppJson(row) {
  return {
    id: row.id,
    name: row.name,
    durationDays: row.duration_days,
    price: row.price,
    originalPrice: row.original_price,
  };
}

function userToJson(row) {
  const phone = String(row.phone || '').trim();
  return {
    id: row.id,
    name: row.name,
    phone,
    packageType: row.package_type,
    expiryDate: row.expiry_date,
    createdAt: row.created_at,
    deviceId: row.device_id || null,
    lastOpenAt: row.last_open_at || null,
    fcmToken: row.fcm_token || null,
    platform: row.platform || '',
    appVersion: row.app_version || '',
    isRegistered: phone.length >= 9,
  };
}

function appConfigForBootstrap(row) {
  const playerPolicy = effectivePolicy(row);
  return {
    playerEngine: row.player_engine,
    drmType: row.drm_type,
    streamOrigin: row.stream_origin,
    streamReferer: row.stream_referer,
    // Always a real browser UA unless the admin chose another one.
    userAgent: playerPolicy.userAgent,
    playerPolicy,
    tokenRefreshUrl: row.token_refresh_url,
    streamUserId: row.stream_user_id,
    appApiKey: row.app_api_key,
    maintenanceMode: row.maintenance_mode === 1,
    whatsappNumber: row.whatsapp_number || '255712345678',
    whatsappMessage:
      row.whatsapp_message || 'Habari, ninahitaji msaada kutoka JamboPlus.',
    supportHours: row.support_hours || 'Jumatatu - Jumapili: 08:00 - 22:00',
  };
}

function appConfigForAdmin(row) {
  return {
    ...appConfigForBootstrap(row),
    appApiSecret: row.app_api_secret,
    // Raw admin overrides (what is stored); `playerPolicy` above is the effective result.
    playerPolicyOverrides: parseOverrides(row.player_policy_json),
    // Defaults shipped by this server version, shown in the admin editor.
    playerPolicyDefaults: DEFAULT_PLAYER_POLICY,
  };
}

function parseOverrides(raw) {
  try {
    const parsed = JSON.parse(raw || '{}');
    return parsed && typeof parsed === 'object' && !Array.isArray(parsed) ? parsed : {};
  } catch (_) {
    return {};
  }
}

module.exports = {
  parseBool,
  parseInt: parseIntSafe,
  parseDouble,
  channelToJson,
  channelToAppJson,
  carouselToJson,
  carouselToAppJson,
  pricingToJson,
  pricingToAppJson,
  userToJson,
  appConfigForBootstrap,
  appConfigForAdmin,
};
