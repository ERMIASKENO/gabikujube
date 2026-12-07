import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createApp, loadKeys } from '../src/app.js';
import { memoryStore, postgresAttempts } from '../src/store.js';

test('register -> login -> me round trip with RS256 JWT', async () => {
  const app = createApp({ keys: await loadKeys() });
  const server = app.listen(0);
  const base = `http://127.0.0.1:${server.address().port}`;
  const json = (path, body, headers = {}) => fetch(base + path, {
    method: body ? 'POST' : 'GET',
    headers: { 'content-type': 'application/json', ...headers },
    body: body ? JSON.stringify(body) : undefined,
  });
  try {
    assert.equal((await json('/api/users/register', { email: 'a@b.io', password: 'correct-horse', name: 'Ada' })).status, 201);
    assert.equal((await json('/api/users/login', { email: 'a@b.io', password: 'wrong-password' })).status, 401);
    const { accessToken } = await (await json('/api/users/login', { email: 'a@b.io', password: 'correct-horse' })).json();
    const me = await (await json('/api/users/me', undefined, { authorization: `Bearer ${accessToken}` })).json();
    assert.equal(me.email, 'a@b.io');
    const jwks = await (await json('/.well-known/jwks.json')).json();
    assert.equal(jwks.keys[0].kty, 'RSA');
    assert.equal(jwks.keys[0].d, undefined, 'private part must never be published');
  } finally {
    server.close();
  }
});

// One running copy of the service; `call` posts JSON and returns the response.
async function running(options) {
  const server = createApp(options).listen(0);
  const base = `http://127.0.0.1:${server.address().port}`;
  const call = (path, body, headers = {}) => fetch(base + path, {
    method: body ? 'POST' : 'GET',
    headers: { 'content-type': 'application/json', ...headers },
    body: body ? JSON.stringify(body) : undefined,
  });
  return { call, stop: () => server.close() };
}

const ada = { email: 'Ada@Shop.io', password: 'correct-horse', name: 'Ada' };

test('an address is one account whatever its capitals', async () => {
  const app = await running({ keys: await loadKeys() });
  try {
    assert.equal((await app.call('/api/users/register', ada)).status, 201);
    assert.equal((await app.call('/api/users/register', { ...ada, email: 'ada@shop.io' })).status, 409);
    assert.equal((await app.call('/api/users/login', { email: 'ADA@shop.io', password: ada.password })).status, 200);
  } finally {
    app.stop();
  }
});

test('an account outlives the copy of the service that created it', async () => {
  const keys = await loadKeys();
  const store = memoryStore(); // stands in for the database both copies share
  const first = await running({ keys, store });
  assert.equal((await first.call('/api/users/register', ada)).status, 201);
  first.stop();
  const second = await running({ keys, store });
  try {
    const login = await second.call('/api/users/login', { email: ada.email, password: ada.password });
    assert.equal(login.status, 200);
    assert.equal(typeof (await login.json()).accessToken, 'string');
  } finally {
    second.stop();
  }
});

test('registration refuses values that are not text', async () => {
  const app = await running({ keys: await loadKeys() });
  try {
    for (const body of [
      { email: ['a@b.io'], password: 'correct-horse' },
      { email: 'a@b.io', password: 1234567890123 },
      { email: 'a@b.io', password: 'correct-horse', name: { first: 'Ada' } },
      { email: `${'a'.repeat(250)}@b.io`, password: 'correct-horse' },
    ]) {
      assert.equal((await app.call('/api/users/register', body)).status, 422, JSON.stringify(body).slice(0, 60));
    }
    assert.equal((await app.call('/api/users/login', { email: ['a@b.io'], password: 'correct-horse' })).status, 401);
  } finally {
    app.stop();
  }
});

test('a store that cannot be reached answers 503 and keeps its reason to the log', async () => {
  const down = async () => { throw Object.assign(new Error('connect ECONNREFUSED 10.10.18.4:5432'), { code: 'ECONNREFUSED' }); };
  const logged = [];
  const realError = console.error;
  console.error = (line) => logged.push(line);
  const app = await running({ keys: await loadKeys(), store: { create: down, findByEmail: down } });
  try {
    for (const path of ['/api/users/register', '/api/users/login']) {
      const res = await app.call(path, ada);
      assert.equal(res.status, 503, path);
      assert.deepEqual(await res.json(), { error: 'account store unavailable' });
    }
    assert.equal(logged.length, 2);
    assert.match(logged[0], /ECONNREFUSED/);
    // the JWKS does not need the store: the gateway can still check tokens
    assert.equal((await app.call('/.well-known/jwks.json')).status, 200);
  } finally {
    console.error = realError;
    app.stop();
  }
});

test('/readyz follows the state the server sets once the store is prepared', async () => {
  const state = { ready: false };
  const app = await running({ keys: await loadKeys(), state });
  try {
    assert.equal((await app.call('/readyz')).status, 503);
    assert.equal((await app.call('/healthz')).status, 200);
    state.ready = true;
    assert.equal((await app.call('/readyz')).status, 200);
  } finally {
    app.stop();
  }
});

// ---------------------------------------------------------------- sign-in limits (src/limits.js)

const grace = { email: 'grace@shop.io', password: 'correct-battery', name: 'Grace' };
const guess = (email) => ({ email, password: 'not-the-password' });

// the statuses of `times` sign-in attempts, one after the other
async function signIns(app, body, times) {
  const statuses = [];
  for (let i = 0; i < times; i += 1) statuses.push((await app.call('/api/users/login', body)).status);
  return statuses;
}

// what the service wrote to its log while `work` ran
async function logged(stream, work) {
  const lines = [];
  const real = console[stream];
  console[stream] = (line) => lines.push(line);
  try {
    await work();
  } finally {
    console[stream] = real;
  }
  return lines;
}

test('an account takes five sign-in attempts in fifteen minutes; after that not even the right password', async () => {
  const app = await running({ keys: await loadKeys() });
  try {
    assert.equal((await app.call('/api/users/register', ada)).status, 201);
    assert.deepEqual(await signIns(app, guess(ada.email), 5), [401, 401, 401, 401, 401]);
    let refused;
    const lines = await logged('log', async () => {
      refused = await app.call('/api/users/login', ada);
      assert.deepEqual(await signIns(app, ada, 2), [429, 429]);
    });
    assert.equal(refused.status, 429);
    assert.deepEqual(await refused.json(), { error: 'too many sign-in attempts for this account, try again later' });
    const wait = Number(refused.headers.get('retry-after'));
    assert.ok(wait > 0 && wait <= 900, `Retry-After says ${wait} seconds`);
    // one line in the log per account and window, and never the address
    assert.equal(lines.length, 1);
    const line = JSON.parse(lines[0]);
    assert.equal(line.msg, 'sign-in attempts limit reached for an account');
    assert.deepEqual(Object.keys(line).sort(), ['account', 'level', 'msg', 'service']);
    assert.match(line.account, /^[0-9a-f]{12}$/, 'a short hash stands for the account');
    assert.match(await (await app.call('/metrics')).text(), /user_logins_total\{result="limited"\} 3/);
  } finally {
    app.stop();
  }
});

test('the count belongs to the account: capitals open no second count, another account is not touched', async () => {
  const app = await running({ keys: await loadKeys() });
  try {
    assert.equal((await app.call('/api/users/register', ada)).status, 201);
    assert.equal((await app.call('/api/users/register', grace)).status, 201);
    assert.deepEqual(await signIns(app, guess('ADA@SHOP.IO'), 3), [401, 401, 401]);
    assert.deepEqual(await signIns(app, guess('ada@shop.io'), 3), [401, 401, 429]);
    assert.equal((await app.call('/api/users/login', grace)).status, 200);
  } finally {
    app.stop();
  }
});

test('an address without an account is counted the same way: the answer does not tell them apart', async () => {
  const app = await running({ keys: await loadKeys() });
  try {
    assert.deepEqual(await signIns(app, guess('nobody@shop.io'), 6), [401, 401, 401, 401, 401, 429]);
  } finally {
    app.stop();
  }
});

test('signing in clears the count of the account', async () => {
  const app = await running({ keys: await loadKeys() });
  try {
    assert.equal((await app.call('/api/users/register', ada)).status, 201);
    assert.deepEqual(await signIns(app, guess(ada.email), 4), [401, 401, 401, 401]);
    assert.equal((await app.call('/api/users/login', ada)).status, 200);
    assert.deepEqual(await signIns(app, guess(ada.email), 6), [401, 401, 401, 401, 401, 429]);
  } finally {
    app.stop();
  }
});

test('the count ends with its window', async () => {
  const app = await running({ keys: await loadKeys(), limits: { signInAttempts: 2, signInWindowMs: 1000 } });
  try {
    // an address without an account: no password to check, so the three
    // attempts fit into one window on the slowest machine
    assert.deepEqual(await signIns(app, guess('nobody@shop.io'), 3), [401, 401, 429]);
    await new Promise((resolve) => { setTimeout(resolve, 1100); });
    assert.deepEqual(await signIns(app, guess('nobody@shop.io'), 1), [401]);
  } finally {
    app.stop();
  }
});

test('the count is kept by the store: another copy of the service sees it and a restart does not clear it', async () => {
  const keys = await loadKeys();
  const store = memoryStore(); // stands in for the database both copies share
  const first = await running({ keys, store });
  assert.equal((await first.call('/api/users/register', ada)).status, 201);
  assert.deepEqual(await signIns(first, guess(ada.email), 5), [401, 401, 401, 401, 401]);
  first.stop();
  const second = await running({ keys, store });
  try {
    assert.equal((await second.call('/api/users/login', ada)).status, 429);
  } finally {
    second.stop();
  }
});

test('when the count cannot be kept, sign-in answers 503 instead of letting attempts through uncounted', async () => {
  const pool = { query: async () => { throw new Error('Connection terminated unexpectedly'); } };
  const store = { ...memoryStore(), attempts: () => postgresAttempts(pool) };
  const app = await running({ keys: await loadKeys(), store });
  try {
    assert.equal((await app.call('/api/users/register', ada)).status, 201);
    let res;
    const lines = await logged('error', async () => { res = await app.call('/api/users/login', ada); });
    assert.equal(res.status, 503);
    assert.deepEqual(await res.json(), { error: 'account store unavailable' });
    assert.equal(lines.length, 1);
    assert.match(lines[0], /Connection terminated unexpectedly/);
  } finally {
    app.stop();
  }
});

test('one caller gets a ceiling across /api/users; what the cluster itself asks is not counted', async () => {
  const app = await running({ keys: await loadKeys(), limits: { callerRequests: 3 } });
  try {
    assert.equal((await app.call('/api/users/me')).status, 401);
    assert.equal((await app.call('/api/users/register', ada)).status, 201);
    assert.equal((await app.call('/api/users/login', ada)).status, 200);
    const refused = await app.call('/api/users/me');
    assert.equal(refused.status, 429);
    assert.deepEqual(await refused.json(), { error: 'too many requests, try again later' });
    const wait = Number(refused.headers.get('retry-after'));
    assert.ok(wait > 0 && wait <= 60, `Retry-After says ${wait} seconds`);
    assert.equal((await app.call('/api/users/login', ada)).status, 429);
    for (const path of ['/healthz', '/readyz', '/metrics', '/.well-known/jwks.json']) {
      assert.equal((await app.call(path)).status, 200, path);
    }
  } finally {
    app.stop();
  }
});

test('the caller is the address the gateway reports, not one the caller writes into the header', async () => {
  const app = await running({ keys: await loadKeys(), limits: { callerRequests: 2 } });
  const from = async (forwardedFor) => (await app.call('/api/users/me', undefined, { 'x-forwarded-for': forwardedFor })).status;
  try {
    // the gateway adds the address it was called from at the right end
    assert.deepEqual([await from('203.0.113.7'), await from('203.0.113.7'), await from('203.0.113.7')], [401, 401, 429]);
    assert.equal(await from('192.0.2.1, 203.0.113.7'), 429, 'claiming another address changes nothing');
    assert.equal(await from('203.0.113.7, 198.51.100.9'), 401, 'another caller has its own count');
  } finally {
    app.stop();
  }
});
