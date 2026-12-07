import { createApp, loadKeys } from './app.js';
import { limitsFromEnv } from './limits.js';
import { memoryStore, postgresStore, poolOptions } from './store.js';

const log = (level, msg, extra = {}) => console.log(JSON.stringify({ level, msg, service: 'user', ...extra }));

async function openStore() {
  if (!process.env.DATABASE_URL) {
    log('warn', 'DATABASE_URL is not set: accounts are kept in memory and are lost at restart');
    return memoryStore();
  }
  const { default: pg } = await import('pg');
  const pool = new pg.Pool(poolOptions(process.env.DATABASE_URL));
  // an idle connection the server closed (failover, maintenance): the pool opens a new one
  pool.on('error', (error) => log('warn', 'a database connection was closed', { error: error.message }));
  return postgresStore(pool);
}

const state = { ready: false, stopping: false };
const limits = limitsFromEnv();
const store = await openStore();
const app = createApp({ keys: await loadKeys(), state, store, limits });
log('info', 'sign-in limits', {
  attemptsPerAccount: limits.signInAttempts,
  windowMinutes: limits.signInWindowMs / 60_000,
  requestsPerCallerPerMinute: limits.callerRequests,
  proxyHops: limits.proxyHops,
  countedIn: store.kind,
});
const server = app.listen(Number(process.env.PORT ?? 8080), () => log('info', 'starting'));

process.on('SIGTERM', () => {
  state.stopping = true;
  state.ready = false;
  setTimeout(() => server.close(() => store.close().catch(() => {}).finally(() => process.exit(0))), 5_000);
  setTimeout(() => process.exit(1), 25_000).unref();
});

// Not ready until the accounts table is there. /healthz answers meanwhile, so
// the pod is not restarted; a rollout waits here and the previous version
// keeps serving instead of sign-ins going to a pod that cannot answer them.
for (let attempt = 1; !state.ready && !state.stopping; attempt += 1) {
  try {
    await store.init();
    if (!state.stopping) state.ready = true;
    log('info', 'account store ready', { store: store.kind });
  } catch (error) {
    const wait = Math.min(attempt, 6) * 5;
    log('error', `account store not ready, next try in ${wait}s`, { attempt, error: error.message, code: error.code });
    await new Promise((resolve) => { setTimeout(resolve, wait * 1000); });
  }
}
