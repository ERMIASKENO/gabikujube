import { test } from 'node:test';
import assert from 'node:assert/strict';
import { memoryStore, postgresStore, poolOptions, SCHEMA } from '../src/store.js';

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
