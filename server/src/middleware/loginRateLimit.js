/**
 * Password-only admin login has no username to hide behind, so failed attempts
 * are limited per client IP: MAX_FAILURES wrong passwords lock that IP out for
 * LOCK_MS. A correct password clears the counter.
 */
const MAX_FAILURES = 5;
const WINDOW_MS = 15 * 60 * 1000;
const LOCK_MS = 15 * 60 * 1000;

function createLoginRateLimiter({ now = () => Date.now() } = {}) {
  const attempts = new Map(); // ip -> { failures, firstAt, lockedUntil }

  function entry(ip) {
    const current = attempts.get(ip);
    const t = now();
    if (current && current.lockedUntil <= t && t - current.firstAt > WINDOW_MS) {
      attempts.delete(ip);
      return null;
    }
    return current || null;
  }

  return {
    /** Seconds the caller must wait, or 0 when a login attempt is allowed. */
    retryAfterSeconds(ip) {
      const e = entry(ip);
      if (!e || e.lockedUntil <= now()) return 0;
      return Math.ceil((e.lockedUntil - now()) / 1000);
    },
    recordFailure(ip) {
      const t = now();
      const e = entry(ip) || { failures: 0, firstAt: t, lockedUntil: 0 };
      e.failures += 1;
      if (e.failures >= MAX_FAILURES) {
        e.lockedUntil = t + LOCK_MS;
        e.failures = 0;
        e.firstAt = t;
      }
      attempts.set(ip, e);
      // Opportunistic cleanup so the map cannot grow without bound.
      if (attempts.size > 5000) {
        for (const [key, value] of attempts) {
          if (value.lockedUntil <= t && t - value.firstAt > WINDOW_MS) attempts.delete(key);
        }
      }
    },
    recordSuccess(ip) {
      attempts.delete(ip);
    },
  };
}

module.exports = { createLoginRateLimiter, MAX_FAILURES, LOCK_MS };
