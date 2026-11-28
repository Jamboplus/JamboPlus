const test = require('node:test');
const assert = require('node:assert/strict');
const {
  DEFAULT_PLAYER_POLICY,
  sanitizePolicy,
  effectivePolicy,
  diffFromDefaults,
  overridesFromAdminInput,
} = require('../src/player-policy');

test('default quality is 480p with a browser User-Agent', () => {
  const policy = effectivePolicy({});
  assert.equal(policy.defaultQuality, '480p');
  assert.match(policy.userAgent, /^Mozilla\/5\.0 .*Chrome\//);
  assert.equal(policy.appPackage, 'com.jamboplus');
  assert.equal(policy.autoFallback, true);
});

test('stored overrides are merged over server defaults', () => {
  const policy = effectivePolicy({
    player_policy_json: JSON.stringify({ defaultQuality: '720p', buffer: { startBufferMs: 3000 } }),
  });
  assert.equal(policy.defaultQuality, '720p');
  assert.equal(policy.buffer.startBufferMs, 3000);
  // untouched fields keep following the server defaults
  assert.equal(policy.buffer.maxBufferMs, DEFAULT_PLAYER_POLICY.buffer.maxBufferMs);
});

test('legacy admin User-Agent is used unless the policy sets one', () => {
  assert.equal(effectivePolicy({ user_agent: 'Custom/9' }).userAgent, 'Custom/9');
  const policy = effectivePolicy({
    user_agent: 'Custom/9',
    player_policy_json: JSON.stringify({ userAgent: 'FromPolicy/1' }),
  });
  assert.equal(policy.userAgent, 'FromPolicy/1');
});

test('corrupt stored JSON falls back to defaults', () => {
  const policy = effectivePolicy({ player_policy_json: '{not json' });
  assert.deepEqual(policy, sanitizePolicy({}));
});

test('numbers are clamped and ExoPlayer buffer invariants hold', () => {
  const policy = sanitizePolicy({
    defaultQuality: '999p',
    buffer: { startBufferMs: 999999, minBufferMs: 90000, maxBufferMs: 10000, rebufferMs: 1 },
    abr: { bandwidthFraction: 5 },
    network: { connectTimeoutSec: 0 },
  });
  assert.equal(policy.defaultQuality, '480p');
  assert.ok(policy.buffer.minBufferMs <= policy.buffer.maxBufferMs);
  assert.ok(policy.buffer.startBufferMs <= policy.buffer.minBufferMs);
  assert.ok(policy.buffer.rebufferMs >= policy.buffer.startBufferMs);
  assert.equal(policy.abr.bandwidthFraction, 1);
  assert.equal(policy.network.connectTimeoutSec, 3);
});

test('quality accepts "auto" and bare numbers', () => {
  assert.equal(sanitizePolicy({ defaultQuality: 'Auto' }).defaultQuality, 'auto');
  assert.equal(sanitizePolicy({ defaultQuality: '360' }).defaultQuality, '360p');
});

test('headers drop unsafe names and values', () => {
  const policy = sanitizePolicy({
    headers: { Referer: 'https://a.example/', 'Bad Name': 'x', Origin: 'https://a.example\r\nX: 1', Empty: '' },
    hostRules: [
      { match: ' CDN.Example.com ', headers: { 'User-Agent': 'UA/1' }, quality: '360' },
      { match: '', headers: { A: 'b' } },
    ],
  });
  assert.deepEqual(policy.headers, { Referer: 'https://a.example/' });
  assert.equal(policy.hostRules.length, 1);
  assert.equal(policy.hostRules[0].match, 'cdn.example.com');
  assert.equal(policy.hostRules[0].quality, '360p');
});

test('invalid URL rewrite patterns are discarded', () => {
  const policy = sanitizePolicy({
    urlRewrites: [
      { find: '^http://', replace: 'https://' },
      { find: '([', replace: 'x' },
    ],
  });
  assert.equal(policy.urlRewrites.length, 1);
  assert.equal(policy.urlRewrites[0].find, '^http://');
});

test('admin input stores only the difference from defaults', () => {
  assert.deepEqual(overridesFromAdminInput(sanitizePolicy({})), {});
  const overrides = overridesFromAdminInput({ defaultQuality: '360p', buffer: { startBufferMs: 2500 } });
  assert.deepEqual(overrides, { defaultQuality: '360p', buffer: { startBufferMs: 2500 } });
  assert.deepEqual(diffFromDefaults(sanitizePolicy(overrides)), overrides);
});

test('admin input accepts JSON text and rejects garbage', () => {
  assert.deepEqual(overridesFromAdminInput('{"defaultQuality":"720p"}'), { defaultQuality: '720p' });
  assert.deepEqual(overridesFromAdminInput(''), {});
  assert.throws(() => overridesFromAdminInput('{oops'), /not valid JSON/);
  assert.throws(() => overridesFromAdminInput('[1]'), /JSON object/);
});

test('host rules can force an engine and autoFallback can be switched off', () => {
  const policy = sanitizePolicy({
    autoFallback: false,
    hostRules: [
      { match: 'Bad.Example.com', engine: 'WebView', headers: { Referer: 'https://x.test/' } },
      { match: 'ok.example.com', engine: 'flash' },
    ],
  });
  assert.equal(policy.autoFallback, false);
  assert.equal(policy.hostRules[0].engine, 'webview');
  assert.equal(policy.hostRules[0].match, 'bad.example.com');
  assert.equal(policy.hostRules[1].engine, undefined);
});

test('engine rules survive the admin round trip as overrides', () => {
  const overrides = overridesFromAdminInput({
    hostRules: [{ match: 'cdn.test', engine: 'webview' }],
  });
  const policy = effectivePolicy({ player_policy_json: JSON.stringify(overrides) });
  assert.equal(policy.hostRules[0].engine, 'webview');
  assert.equal(policy.defaultQuality, '480p');
});
