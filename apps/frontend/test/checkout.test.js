// The storefront script against a stand-in for the browser: enough of the
// page for src/app.js to run, and a fetch that answers like the gateway does
// (orders need a token, everything else is open).
import { test } from 'node:test';
import assert from 'node:assert/strict';

const calls = [];
const elements = new Map();
const listeners = new Map();
const accounts = new Map();
let cart = [{ productId: 'sku-1001', quantity: 1 }];

function element(id) {
  if (!elements.has(id)) {
    elements.set(id, {
      id, hidden: id === 'cart' || id === 'account', textContent: '', value: '', children: [],
      addEventListener(type, fn) { listeners.set(`${id}:${type}`, fn); },
      replaceChildren(...nodes) { this.children = nodes; },
      reportValidity() { return true; },
      focus() {},
    });
  }
  return elements.get(id);
}

const answer = (status, body) => ({ ok: status >= 200 && status < 300, status, json: async () => body });

globalThis.__APP_VERSION__ = 'test';
globalThis.document = { getElementById: element, createElement: () => ({ textContent: '' }) };
// defined, not assigned: newer Node versions ship a localStorage of their own
Object.defineProperty(globalThis, 'localStorage', { value: { getItem: () => 'browser-1', setItem() {} }, configurable: true, writable: true });
globalThis.fetch = async (path, opts = {}) => {
  const body = opts.body ? JSON.parse(opts.body) : undefined;
  calls.push({ path, method: opts.method ?? 'GET', headers: opts.headers, body });
  if (path.startsWith('/api/products')) return answer(200, []);
  if (path === '/api/cart/browser-1') return answer(200, { items: cart });
  if (path === '/api/users/register') {
    if (accounts.has(body.email)) return answer(409, { error: 'already registered' });
    accounts.set(body.email, body.password);
    return answer(201, { id: 'u-1', email: body.email });
  }
  if (path === '/api/users/login') {
    return accounts.get(body.email) === body.password
      ? answer(200, { accessToken: 'token-1', tokenType: 'Bearer', expiresIn: 900 })
      : answer(401, { error: 'invalid credentials' });
  }
  if (path === '/api/orders') {
    if (opts.headers.authorization !== 'Bearer token-1') return answer(403, null);
    cart = [];
    return answer(201, { orderId: 'ord_1', status: 'paid', totalCents: 2599 });
  }
  return answer(404, null);
};

await import('../src/app.js');
const settle = () => new Promise((resolve) => { setTimeout(resolve, 0); });
const fire = async (id, type) => { await listeners.get(`${id}:${type}`)({ preventDefault() {} }); await settle(); };
const sent = (path) => calls.filter((c) => c.path === path);

test('checkout without a sign-in asks for one and sends no order', async () => {
  await settle();
  await fire('checkout', 'click');
  assert.equal(sent('/api/orders').length, 0);
  assert.equal(element('account').hidden, false);
  assert.equal(element('checkout-result').textContent, 'Sign in to place your order.');
});

test('a wrong password is explained and still sends no order', async () => {
  element('email').value = 'ada@example.com';
  element('password').value = 'not-registered';
  await fire('account-form', 'submit');
  assert.match(element('account-result').textContent, /Wrong e-mail or password/);
  assert.equal(sent('/api/orders').length, 0);
});

test('creating an account signs in and places the waiting order with the token', async () => {
  element('password').value = 'correct-horse-battery';
  await fire('create-account', 'click');
  assert.deepEqual(sent('/api/users/register')[0].body, { email: 'ada@example.com', password: 'correct-horse-battery', name: 'ada@example.com' });
  const [order] = sent('/api/orders');
  assert.equal(order.method, 'POST');
  assert.equal(order.headers.authorization, 'Bearer token-1');
  assert.equal(order.headers['content-type'], 'application/json');
  assert.match(order.headers['idempotency-key'], /^[0-9a-f-]{36}$/);
  assert.deepEqual(order.body, { userId: 'browser-1', country: 'PL', cardToken: 'tok_visa' });
  assert.match(element('checkout-result').textContent, /^Order ord_1: paid \(total €25\.99\)$/);
  assert.equal(element('account').hidden, true);
  assert.equal(element('password').value, '');
  assert.equal(element('account-button').textContent, 'Sign out (ada@example.com)');
  assert.equal(element('cart-count').textContent, 0);
});

test('signing out forgets the token: the next checkout asks again', async () => {
  await fire('account-button', 'click');
  assert.equal(element('account-button').textContent, 'Sign in');
  await fire('checkout', 'click');
  assert.equal(sent('/api/orders').length, 1);
  assert.equal(element('account').hidden, false);
});

test('an existing account signs in with the form', async () => {
  element('password').value = 'correct-horse-battery';
  await fire('account-form', 'submit');
  assert.equal(sent('/api/orders').length, 2);
  assert.equal(sent('/api/users/register').length, 1);
});
