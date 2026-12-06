import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createApp, loadKeys } from '../src/app.js';
import { memoryStore } from '../src/store.js';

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
  const call = (path, body) => fetch(base + path, {
    method: body ? 'POST' : 'GET',
    headers: { 'content-type': 'application/json' },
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
