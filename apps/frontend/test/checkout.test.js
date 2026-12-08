// The storefront script against a stand-in for the browser (test/browser.js):
// what the checkout does with and without a sign-in.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { browser } from './browser.js';

const { element, fire, sent, settle } = browser({ cart: [{ productId: 'sku-1001', quantity: 1 }] });

await import('../src/app.js');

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
