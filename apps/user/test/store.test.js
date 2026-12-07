import { test } from 'node:test';
import assert from 'node:assert/strict';
import { memoryStore, postgresAttempts, postgresStore, poolOptions, SCHEMA } from '../src/store.js';

const ada = { id: '6f1c2a0e-0000-4000-8000-000000000001', email: 'Ada@Shop.io', name: 'Ada', hash: 'salt:key' };

test('memory store: one account per address, whatever its capitals', async () => {
  const store = memoryStore();
  assert.equal(await store.create(ada), true);
  assert.equal(await store.create({ ...ada, id: 'other', email: 'ada@shop.io' }), false);
  assert.equal((await store.findByEmail('ADA@SHOP.IO')).id, ada.id);
  assert.equal(await store.findByEmail('nobody@shop.io'), null);
});

// Stands in for pg.Pool: records every statement and answers from a list.
function fakePool(answers = []) {
  const seen = [];
  const released = [];
  const query = async (text, values) => {
    seen.push({ text: text.replace(/\s+/g, ' ').trim(), values });
    const answer = answers.shift() ?? { rows: [], rowCount: 0 };
    if (answer instanceof Error) throw answer;
    return answer;
  };
  return {
    seen,
    released,
    query,
    connect: async () => ({ query, release: (destroy) => released.push(Boolean(destroy)) }),
    end: async () => { seen.push({ text: 'END' }); },
  };
}

test('postgres store: prepares the table under a lock and gives the connection back', async () => {
  const pool = fakePool();
  await postgresStore(pool).init();
  const statements = pool.seen.map((s) => s.text);
  assert.match(statements[0], /^SELECT pg_advisory_lock\(\d+\)$/);
  assert.match(statements.at(-1), /^SELECT pg_advisory_unlock\(\d+\)$/);
  assert.equal(statements.length, SCHEMA.length + 2);
  assert.ok(statements.slice(1, -1).every((s) => /IF NOT EXISTS/.test(s)), 'every statement can run again');
  assert.deepEqual(pool.released, [false]);
});

test('postgres store: a failed preparation closes the connection and reports the reason', async () => {
  const pool = fakePool([{ rows: [] }, new Error('permission denied for schema public')]);
  await assert.rejects(postgresStore(pool).init(), /permission denied/);
  assert.deepEqual(pool.released, [true], 'closing the connection also gives the lock back');
});

test('postgres store: create reports whether the address was free', async () => {
  const pool = fakePool([{ rowCount: 1 }, { rowCount: 0 }]);
  const store = postgresStore(pool);
  assert.equal(await store.create(ada), true);
  assert.equal(await store.create({ ...ada, name: undefined }), false);
  assert.match(pool.seen[0].text, /^INSERT INTO accounts .* ON CONFLICT DO NOTHING$/);
  assert.deepEqual(pool.seen[0].values, [ada.id, ada.email, 'Ada', ada.hash]);
  assert.equal(pool.seen[1].values[2], null, 'no name is stored as NULL');
});

test('postgres store: finds an account by address, whatever its capitals', async () => {
  const row = { id: ada.id, email: ada.email, name: 'Ada', hash: ada.hash };
  const pool = fakePool([{ rows: [row] }, { rows: [] }]);
  const store = postgresStore(pool);
  assert.deepEqual(await store.findByEmail('ada@shop.io'), row);
  assert.equal(await store.findByEmail('nobody@shop.io'), null);
  assert.match(pool.seen[0].text, /WHERE lower\(email\) = lower\(\$1\)$/);
  assert.deepEqual(pool.seen[0].values, ['ada@shop.io']);
});

test('pool options: taken from DATABASE_URL, encrypted and verified by default', () => {
  const options = poolOptions('postgresql://shopadmin:s3cr%40t@psql-shop.postgres.database.azure.com:5432/users?sslmode=require');
  assert.equal(options.host, 'psql-shop.postgres.database.azure.com');
  assert.equal(options.port, 5432);
  assert.equal(options.database, 'users');
  assert.equal(options.user, 'shopadmin');
  assert.equal(options.password, 's3cr@t');
  assert.deepEqual(options.ssl, { rejectUnauthorized: true });
});

test('pool options: default port, and no encryption only when the URL says so', () => {
  const options = poolOptions('postgres://shop:shop@postgres/users?sslmode=disable');
  assert.equal(options.port, 5432);
  assert.equal(options.ssl, false);
  assert.deepEqual(poolOptions('postgresql://shop:shop@postgres/users').ssl, { rejectUnauthorized: true });
});

test('pool options: a value that is not a database URL is refused without repeating it', () => {
  for (const bad of ['', 'not a url', 'https://shop:hunter2hunter2@host/users', 'postgresql://shop:hunter2hunter2@host']) {
    assert.throws(() => poolOptions(bad), (error) => {
      assert.match(error.message, /DATABASE_URL must look like/);
      assert.doesNotMatch(error.message, /hunter2/);
      return true;
    });
  }
});

// ---------------------------------------------------------------- sign-in attempts per account

const KEY = 'a'.repeat(64);

test('memory store: every counter of one store shares the numbers, and a window ends', async () => {
  const store = memoryStore();
  const one = store.attempts();
  const other = store.attempts();
  one.init({ windowMs: 500 });
  other.init({ windowMs: 500 });
  assert.equal((await one.increment(KEY)).totalHits, 1);
  const second = await other.increment(KEY);
  assert.equal(second.totalHits, 2);
  assert.ok(second.resetTime instanceof Date && second.resetTime > new Date());
  assert.equal((await one.increment('b'.repeat(64))).totalHits, 1, 'another account has its own count');
  await other.resetKey(KEY);
  assert.equal((await one.increment(KEY)).totalHits, 1, 'cleared by a successful sign-in');
  await new Promise((resolve) => { setTimeout(resolve, 550); });
  assert.equal((await other.increment(KEY)).totalHits, 1, 'a new window starts at one');
});

test('postgres store: the accounts table and the attempts table are prepared together', () => {
  assert.ok(SCHEMA.some((statement) => /CREATE TABLE IF NOT EXISTS sign_in_attempts/.test(statement)));
});

test('postgres attempts: one statement counts, with the window in seconds and the clock of the database', async () => {
  const ends = new Date('2030-01-01T00:15:00Z');
  const pool = fakePool([{ rows: [{ attempts: 3, expires_at: ends }] }]);
  const counter = postgresStore(pool).attempts();
  counter.init({ windowMs: 900_000 });
  assert.deepEqual(await counter.increment(KEY), { totalHits: 3, resetTime: ends });
  assert.equal(pool.seen.length, 1);
  assert.match(pool.seen[0].text, /^INSERT INTO sign_in_attempts .* ON CONFLICT \(account_key\) DO UPDATE SET .* RETURNING attempts, expires_at$/);
  assert.match(pool.seen[0].text, /now\(\) \+ \$2::double precision \* interval '1 second'/);
  assert.doesNotMatch(pool.seen[0].text, /\$3/);
  assert.deepEqual(pool.seen[0].values, [KEY, 900]);
});

test('postgres attempts: clearing and taking one back name the account only', async () => {
  const pool = fakePool();
  const counter = postgresAttempts(pool);
  await counter.resetKey(KEY);
  await counter.decrement(KEY);
  assert.equal(pool.seen[0].text, 'DELETE FROM sign_in_attempts WHERE account_key = $1');
  assert.equal(pool.seen[1].text, 'UPDATE sign_in_attempts SET attempts = attempts - 1 WHERE account_key = $1 AND attempts > 0');
  assert.deepEqual(pool.seen.map((s) => s.values), [[KEY], [KEY]]);
});

test('postgres attempts: a database that cannot answer means 503, with the reason kept for the log', async () => {
  const counter = postgresAttempts(fakePool([new Error('relation "sign_in_attempts" does not exist')]));
  await assert.rejects(counter.increment(KEY), (error) => {
    assert.equal(error.status, 503);
    assert.equal(error.message, 'account store unavailable');
    assert.match(error.cause.message, /does not exist/);
    return true;
  });
});

test('postgres attempts: rows whose window is over are removed every ten minutes, not with every attempt', async () => {
  let now = 1_800_000_000_000;
  const row = { rows: [{ attempts: 1, expires_at: new Date(now) }] };
  const pool = fakePool([row, row, row, { rowCount: 7 }, row]);
  const counter = postgresAttempts(pool, () => now);
  await counter.increment(KEY);
  now += 9 * 60_000;
  await counter.increment(KEY);
  assert.equal(pool.seen.length, 2, 'nothing removed yet');
  now += 60_000;
  await counter.increment(KEY);
  assert.equal(pool.seen[3].text, 'DELETE FROM sign_in_attempts WHERE expires_at <= now()');
  await counter.increment(KEY);
  assert.equal(pool.seen.length, 5, 'and not again right away');
});
