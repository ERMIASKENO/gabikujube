// Where accounts are kept. Two stores with the same functions:
//   memoryStore()        tests and local runs without a database
//   postgresStore(pool)  every deployed environment (DATABASE_URL from Key Vault)
//
// An e-mail address identifies one account whatever its capitals:
// Ada@Shop.io and ada@shop.io are the same account in both stores.

const sameEmail = (email) => String(email).toLowerCase();

export function memoryStore() {
  const accounts = new Map();
  return {
    kind: 'memory',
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
];

// Replicas that start together would otherwise create the table at the same
// moment, and PostgreSQL then fails one of them. The number only has to be
// the same in every replica of this service.
const SCHEMA_LOCK = 7306001;

export function postgresStore(pool) {
  return {
    kind: 'postgresql',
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
