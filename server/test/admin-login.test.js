const test = require('node:test');
const assert = require('node:assert/strict');
const http = require('node:http');

// Must be set before the server modules read config.
process.env.DB_PATH = ':memory:';
process.env.ADMIN_PASSWORD = 'correct horse battery';
process.env.ADMIN_EMAIL = 'boss@example.com';
process.env.JWT_SECRET = 'test-secret';

const express = require('express');
const { openDatabase } = require('../src/db');
const { createAdminRoutes } = require('../src/routes/admin');
const { issueAdminToken, ADMIN_SESSION_SECONDS } = require('../src/jwt');

let server;
let base;
let db;

test.before(async () => {
  db = openDatabase();
  const app = express();
  app.set('trust proxy', 1);
  app.use(express.json());
  app.use('/v1/admin', createAdminRoutes(db));
  server = http.createServer(app);
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  base = `http://127.0.0.1:${server.address().port}`;
});

test.after(async () => {
  server.closeAllConnections?.();
  await new Promise((r) => server.close(r));
  db.close();
});

const login = (body, ip) =>
  fetch(`${base}/v1/admin/login`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', ...(ip ? { 'X-Forwarded-For': ip } : {}) },
    body: JSON.stringify(body),
  });

test('password alone logs in and returns a 24h session', async () => {
  const res = await login({ password: 'correct horse battery' }, '10.0.0.1');
  assert.equal(res.status, 200);
  const data = await res.json();
  assert.ok(data.token);
  assert.equal(data.expiresInHours, 24);
  const lifetime = new Date(data.expiresAt).getTime() - Date.now();
  assert.ok(Math.abs(lifetime - 24 * 3600 * 1000) < 10_000, `lifetime ${lifetime}`);
  assert.equal(data.admin.email, 'boss@example.com');
});

test('token works on protected routes and /session reports expiry', async () => {
  const { token } = await (await login({ password: 'correct horse battery' }, '10.0.0.2')).json();
  const res = await fetch(`${base}/v1/admin/session`, { headers: { Authorization: `Bearer ${token}` } });
  assert.equal(res.status, 200);
  const data = await res.json();
  assert.ok(new Date(data.expiresAt) > new Date());
  const dash = await fetch(`${base}/v1/admin/dashboard`, { headers: { Authorization: `Bearer ${token}` } });
  assert.equal(dash.status, 200);
});

test('wrong password and missing password are rejected', async () => {
  assert.equal((await login({ password: 'nope' }, '10.0.0.3')).status, 401);
  assert.equal((await login({}, '10.0.0.3')).status, 400);
  assert.equal((await login({ password: 12345 }, '10.0.0.3')).status, 400);
});

test('legacy email + password still works, wrong email does not', async () => {
  assert.equal(
    (await login({ email: 'boss@example.com', password: 'correct horse battery' }, '10.0.0.4')).status,
    200,
  );
  assert.equal(
    (await login({ email: 'other@example.com', password: 'correct horse battery' }, '10.0.0.4')).status,
    401,
  );
});

test('a session older than 24 hours is rejected, a 23h one is accepted', async () => {
  const claims = { adminId: 'x', email: 'boss@example.com', role: 'superadmin' };
  const now = Math.floor(Date.now() / 1000);

  const expired = issueAdminToken(claims, now - ADMIN_SESSION_SECONDS - 60).token;
  const r1 = await fetch(`${base}/v1/admin/session`, { headers: { Authorization: `Bearer ${expired}` } });
  assert.equal(r1.status, 401);

  const almost = issueAdminToken(claims, now - ADMIN_SESSION_SECONDS + 3600).token;
  const r2 = await fetch(`${base}/v1/admin/session`, { headers: { Authorization: `Bearer ${almost}` } });
  assert.equal(r2.status, 200);
});

test('no token is rejected', async () => {
  assert.equal((await fetch(`${base}/v1/admin/dashboard`)).status, 401);
});

test('5 wrong passwords lock that IP out, even for the right password', async () => {
  const ip = '10.9.9.9';
  for (let i = 0; i < 5; i += 1) {
    assert.equal((await login({ password: `bad${i}` }, ip)).status, 401);
  }
  const locked = await login({ password: 'correct horse battery' }, ip);
  assert.equal(locked.status, 429);
  assert.ok(Number(locked.headers.get('retry-after')) > 0);
  // Another client is unaffected.
  assert.equal((await login({ password: 'correct horse battery' }, '10.9.9.10')).status, 200);
});
