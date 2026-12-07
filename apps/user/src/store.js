// Where accounts are kept. Two stores with the same functions:
//   memoryStore()        tests and local runs without a database
//   postgresStore(pool)  every deployed environment (DATABASE_URL from Key Vault)
//
// An e-mail address identifies one account whatever its capitals:
// Ada@Shop.io and ada@shop.io are the same account in both stores.
//
// Both stores also count the sign-in attempts per account (limits.js):
// attempts() hands out a counter in the form express-rate-limit asks of a
// store (init, increment, decrement, resetKey). Every counter of one store
// shares its numbers, the way replicas share them through the database.

const sameEmail = (email) => String(email).toLowerCase();

// The store could not be reached: the caller did nothing wrong and can try again.
export const unavailable = (cause) => Object.assign(new Error('account store unavailable'), { status: 503, cause });

function memoryAttempts(counts) {
  let windowMs = 60_000;
  return {
    init(options) {
      windowMs = options.windowMs;
    },
    async increment(key) {
      const now = Date.now();
      if (counts.size > 10_000) {
        for (const [old, entry] of counts) if (entry.endsAt <= now) counts.delete(old);
      }
      let entry = counts.get(key);
      if (!entry || entry.endsAt <= now) {
        entry = { count: 0, endsAt: now + windowMs };
        counts.set(key, entry);
      }
      entry.count += 1;
      return { totalHits: entry.count, resetTime: new Date(entry.endsAt) };
    },
    async decrement(key) {
      const entry = counts.get(key);
      if (entry && entry.count > 0) entry.count -= 1;
    },
    async resetKey(key) {
      counts.delete(key);
    },
  };
}

export function memoryStore() {
  const accounts = new Map();
  const counts = new Map();
  return {
    kind: 'memory',
    attempts: () => memoryAttempts(counts),
    async init() {},
    // false = the address is already registered; nothing was stored
    async create(account) {
      const key = sameEmail(account.email);
      if (accounts.has(key)) return false;
      accounts.set(key, { ...account });
      return true;
    },
    async findByEmail(email) {
      return accounts.get(sameEmail(email)) ?? null;
    },
    async close() {},
  };
}

// Every statement can run any number of times, and a newer version may only
// add to it: during a rollout the previous version still uses the same table.
export const SCHEMA = [
  `CREATE TABLE IF NOT EXISTS accounts (
     id            UUID PRIMARY KEY,
     email         TEXT NOT NULL,
     name          TEXT,
     password_hash TEXT NOT NULL,
     created_at    TIMESTAMPTZ NOT NULL DEFAULT now())`,
  'CREATE UNIQUE INDEX IF NOT EXISTS accounts_email_key ON accounts (lower(email))',
  // One row per account somebody tried to sign in to, until its window ends.
  // account_key is a hash of the address: no address is kept here, and one
  // that has no account looks the same as one that has.
  `CREATE TABLE IF NOT EXISTS sign_in_attempts (
     account_key TEXT PRIMARY KEY,
     attempts    INTEGER NOT NULL,
     expires_at  TIMESTAMPTZ NOT NULL)`,
];

// Replicas that start together would otherwise create the table at the same
// moment, and PostgreSQL then fails one of them. The number only has to be
// the same in every replica of this service.
const SCHEMA_LOCK = 7306001;

// Counts in one statement, so two replicas that count the same account at the
// same moment cannot both read the old number. The clock is the database's:
// the window starts and ends at the same moment for every replica. A row whose
// window is over starts again at 1.
const COUNT_ATTEMPT = `
  INSERT INTO sign_in_attempts (account_key, attempts, expires_at)
  VALUES ($1, 1, now() + $2::double precision * interval '1 second')
  ON CONFLICT (account_key) DO UPDATE SET
    attempts = CASE WHEN sign_in_attempts.expires_at <= now() THEN 1
                    ELSE sign_in_attempts.attempts + 1 END,
    expires_at = CASE WHEN sign_in_attempts.expires_at <= now() THEN EXCLUDED.expires_at
                      ELSE sign_in_attempts.expires_at END
  RETURNING attempts, expires_at`;

// Rows whose window is over mean nothing any more; they are removed now and then.
const SWEEP_EVERY_MS = 10 * 60_000;

export function postgresAttempts(pool, clock = Date.now) {
  let windowMs = 60_000;
  let swept = clock();
  // When the count cannot be read or written, the attempt is refused with 503
  // instead of let through uncounted. The accounts live in the same database,
  // so a sign-in could not have succeeded at that moment anyway.
  const run = async (text, values) => {
    try {
      return await pool.query(text, values);
    } catch (cause) {
      throw unavailable(cause);
    }
  };
  return {
    init(options) {
      windowMs = options.windowMs;
    },
    async increment(key) {
      const { rows } = await run(COUNT_ATTEMPT, [key, windowMs / 1000]);
      if (clock() - swept >= SWEEP_EVERY_MS) {
        swept = clock();
        // housekeeping only: a failure costs nothing and the next round tries again
        pool.query('DELETE FROM sign_in_attempts WHERE expires_at <= now()').catch(() => {});
      }
      return { totalHits: Number(rows[0].attempts), resetTime: new Date(rows[0].expires_at) };
    },
    async decrement(key) {
      await run('UPDATE sign_in_attempts SET attempts = attempts - 1 WHERE account_key = $1 AND attempts > 0', [key]);
    },
    async resetKey(key) {
      await run('DELETE FROM sign_in_attempts WHERE account_key = $1', [key]);
    },
  };
}

export function postgresStore(pool) {
  return {
    kind: 'postgresql',
    attempts: () => postgresAttempts(pool),
    async init() {
      const client = await pool.connect();
      let failed = false;
      try {
        await client.query(`SELECT pg_advisory_lock(${SCHEMA_LOCK})`);
        for (const statement of SCHEMA) await client.query(statement);
        await client.query(`SELECT pg_advisory_unlock(${SCHEMA_LOCK})`);
      } catch (error) {
        failed = true;
        throw error;
      } finally {
        // after a failure the connection is closed, which also gives the lock back
        client.release(failed);
      }
    },
    async create({ id, email, name, hash }) {
      const result = await pool.query(
        `INSERT INTO accounts (id, email, name, password_hash) VALUES ($1, $2, $3, $4)
         ON CONFLICT DO NOTHING`,
        [id, email, name ?? null, hash],
      );
      return result.rowCount === 1;
    },
    async findByEmail(email) {
      const result = await pool.query(
        'SELECT id, email, name, password_hash AS hash FROM accounts WHERE lower(email) = lower($1)',
        [email],
      );
      return result.rows[0] ?? null;
    },
    async close() {
      await pool.end();
    },
  };
}

// DATABASE_URL (postgresql://user:password@host:5432/database?sslmode=require)
// as options for pg.Pool. Taken apart here instead of handing the URL to pg,
// so what sslmode means does not change with the pg version: the connection is
// encrypted and the server certificate is checked, unless the URL says
// sslmode=disable (a database on the same machine, docker compose).
export function poolOptions(databaseUrl) {
  let url;
  try {
    url = new URL(databaseUrl);
  } catch {
    url = null;
  }
  const database = url ? decodeURIComponent(url.pathname.replace(/^\//, '')) : '';
  if (!url || !['postgresql:', 'postgres:'].includes(url.protocol) || !url.hostname || !database) {
    // the value itself holds a password: never put it into the message
    throw new Error('DATABASE_URL must look like postgresql://user:password@host:5432/database');
  }
  return {
    host: url.hostname,
    port: Number(url.port || 5432),
    database,
    user: decodeURIComponent(url.username),
    password: decodeURIComponent(url.password),
    ssl: url.searchParams.get('sslmode') === 'disable' ? false : { rejectUnauthorized: true },
    max: 5,
    idleTimeoutMillis: 30_000,
    connectionTimeoutMillis: 5_000,
    application_name: 'user',
  };
}
