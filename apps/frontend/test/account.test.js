import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  EXPIRY_MARGIN_MS, accountMessage, checkoutMessage, liveSession, needsSignIn, orderHeaders, sessionFromLogin,
} from '../src/account.js';

const NOW = 1_800_000_000_000;

test('a login answer becomes a session that ends shortly before the token does', () => {
  const session = sessionFromLogin('ada@example.com', { accessToken: 'abc', tokenType: 'Bearer', expiresIn: 900 }, NOW);
  assert.deepEqual(session, { email: 'ada@example.com', token: 'abc', expiresAt: NOW + 900_000 - EXPIRY_MARGIN_MS });
  assert.equal(liveSession(session, NOW + 869_000), session);
  assert.equal(liveSession(session, NOW + 871_000), null);
});

test('a login answer without a lifetime is treated as fifteen minutes', () => {
  assert.equal(sessionFromLogin('a@b', { accessToken: 'abc' }, NOW).expiresAt, NOW + 900_000 - EXPIRY_MARGIN_MS);
});

test('a login answer without a token is refused', () => {
  assert.throws(() => sessionFromLogin('a@b', {}, NOW), /no access token/);
  assert.throws(() => sessionFromLogin('a@b', null, NOW), /no access token/);
});

test('nobody is signed in without a session', () => {
  assert.equal(liveSession(null, NOW), null);
  assert.equal(liveSession(undefined, NOW), null);
});

test('an order carries the token and an idempotency key', () => {
  assert.deepEqual(orderHeaders({ token: 'abc' }, 'key-1'), { authorization: 'Bearer abc', 'idempotency-key': 'key-1' });
});

test('401 and 403 from the gateway mean: sign in (again)', () => {
  assert.equal(needsSignIn({ status: 401 }), true);
  assert.equal(needsSignIn({ status: 403 }), true);
  assert.equal(needsSignIn({ status: 409 }), false);
  assert.equal(needsSignIn(new Error('network')), false);
  assert.equal(checkoutMessage({ status: 403, message: '/api/orders -> 403' }), 'Sign in to place your order.');
});

test('an order that fails for another reason says why', () => {
  assert.equal(checkoutMessage({ status: 422, body: { error: 'cart is empty' } }), 'Checkout failed: cart is empty');
  assert.equal(checkoutMessage({ status: 409, body: { error: 'downstream: Conflict' } }), 'Checkout failed: downstream: Conflict');
  assert.equal(checkoutMessage({ status: 502, body: null, message: '/api/orders -> 502' }), 'Checkout failed: /api/orders -> 502');
});

test('sign-in problems are explained in plain words', () => {
  assert.match(accountMessage({ status: 401 }), /Wrong e-mail or password/);
  assert.match(accountMessage({ status: 409 }), /already has an account/);
  assert.match(accountMessage({ status: 422 }), /at least 10 characters/);
  assert.equal(accountMessage({ status: 429, message: '/api/users/login -> 429' }), 'Too many attempts. Wait a few minutes, then try again.');
  assert.equal(accountMessage({ status: 503, message: '/api/users/login -> 503' }), 'Sign-in failed: /api/users/login -> 503');
});
