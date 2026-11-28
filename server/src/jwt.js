const jwt = require('jsonwebtoken');
const config = require('./config');

/** Admin sessions are absolute: they end 24 hours after login, no sliding renewal. */
const ADMIN_SESSION_HOURS = 24;
const ADMIN_SESSION_SECONDS = ADMIN_SESSION_HOURS * 60 * 60;

function issueAdminToken(claims, nowSeconds = Math.floor(Date.now() / 1000)) {
  const token = jwt.sign(
    {
      sub: claims.adminId,
      email: claims.email,
      role: claims.role,
      iat: nowSeconds,
      exp: nowSeconds + ADMIN_SESSION_SECONDS,
    },
    config.jwtSecret,
  );
  return { token, expiresAt: new Date((nowSeconds + ADMIN_SESSION_SECONDS) * 1000).toISOString() };
}

function verifyAdminToken(token) {
  const payload = jwt.verify(token, config.jwtSecret);
  return {
    adminId: payload.sub,
    email: payload.email,
    role: payload.role,
    expiresAt: new Date(payload.exp * 1000).toISOString(),
  };
}

module.exports = { issueAdminToken, verifyAdminToken, ADMIN_SESSION_HOURS, ADMIN_SESSION_SECONDS };
