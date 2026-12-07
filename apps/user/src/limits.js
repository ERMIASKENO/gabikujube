// How sign-in is limited, and how an environment tunes it.
//
// Two counts guard /api/users. Both answer "429 Too Many Requests" with a
// Retry-After header:
//
//   per account  Attempts to sign in to one e-mail address: right or wrong
//                password, registered address or not. Counted in the account
//                store (PostgreSQL when deployed), so every replica sees the
//                same number and a restart does not clear it. A successful
//                sign-in clears it.
//   per caller   Requests of one caller address to /api/users. Counted in
//                memory by each replica: a ceiling that turns a flood away
//                before it reaches password hashing or the database, not an
//                exact number.
//
// The caller's address is the one the gateway saw. Every proxy in front of
// this service adds the address it was called from to X-Forwarded-For;
// proxyHops says how many proxies do that (1 = the gateway of the cluster).
// Whatever stands further left in that header was sent by the caller and is
// ignored.
export const LIMITS = Object.freeze({
  signInAttempts: 5,
  signInWindowMs: 15 * 60_000,
  callerRequests: 120,
  callerWindowMs: 60_000,
  proxyHops: 1,
});

// environment variable, limit, smallest value, what one unit is worth
const SETTINGS = [
  ['SIGN_IN_ATTEMPTS', 'signInAttempts', 1, 1],
  ['SIGN_IN_WINDOW_MINUTES', 'signInWindowMs', 1, 60_000],
  ['CALLER_REQUESTS_PER_MINUTE', 'callerRequests', 1, 1],
  ['TRUSTED_PROXY_HOPS', 'proxyHops', 0, 1],
];

// The limits of this environment: the defaults above, each replaced by its
// variable when that is set. A value that is not a whole number is an error
// rather than a silent default: a limit nobody meant is worse than a service
// that does not start (the rollout stops and the previous version keeps serving).
export function limitsFromEnv(env = process.env) {
  const limits = { ...LIMITS };
  for (const [name, key, smallest, unit] of SETTINGS) {
    const raw = env[name];
    if (raw === undefined || raw === '') continue;
    const value = Number(raw);
    if (!Number.isInteger(value) || value < smallest) {
      throw new Error(`${name} must be a whole number of at least ${smallest}, got "${raw}"`);
    }
    limits[key] = value * unit;
  }
  return limits;
}
