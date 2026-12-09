// The storefront script against a stand-in for the browser (test/browser.js):
// what the pages ask the services for and what a shopper then sees.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { PRODUCTS, browser } from './browser.js';

const {
  backend, element, fire, go, listeners, location, press, sent, settle, storage,
} = browser({ products: PRODUCTS, cart: [{ productId: 'sku-1003', quantity: 1 }] });

await import('../src/app.js');
await settle();

const view = () => element('view').innerHTML;

test('the home page shows the catalogue, the categories and the cart of this browser', () => {
  assert.equal(sent('/api/products').length, 1);
  assert.match(view(), /Find your everyday favorites/);
  for (const p of PRODUCTS) assert.ok(view().includes(`href="#/p/${p.id}"`), p.id);
  assert.match(element('categories').innerHTML, /<a href="#\/c\/footwear">Footwear<\/a>/);
  assert.match(element('search-category').innerHTML, /<option value="bags">Bags<\/option>/);
  assert.equal(element('cart-count').textContent, 1);
  assert.match(element('cart-items').innerHTML, /Insulated Bottle 750ml/);
  assert.equal(element('checkout').disabled, false);
  assert.equal(globalThis.document.title, 'ShopSphere');
  // nothing viewed yet: no shelf is guessed
  assert.equal(element('recent').innerHTML, '');
  assert.equal(sent('/api/recommendations?productId=sku-1001&limit=4').length, 0);
});

test('a product page shows the product and what the recommendation service names', async () => {
  await go('#/p/sku-1001');
  assert.match(view(), /<h1>Trail Running Shoes<\/h1>/);
  assert.equal(globalThis.document.title, 'Trail Running Shoes | ShopSphere');
  assert.equal(sent('/api/recommendations?productId=sku-1001&limit=4').length, 1);
  const shelf = element('related').innerHTML;
  assert.match(shelf, /You may also like/);
  assert.match(shelf, /Merino Hoodie/);
  assert.ok(!shelf.includes('sku-gone'), 'a product the catalogue does not know is left out');
  assert.ok(!shelf.includes('Trail Running Shoes'));
  assert.equal(storage.get('viewed'), '["sku-1001"]');
  assert.equal(sent('/api/products/sku-1001').length, 0, 'the catalogue was loaded once already');
});

test('the home page then offers what was viewed and what goes with it', async () => {
  await go('#/');
  assert.match(element('recent').innerHTML, /Recently viewed/);
  assert.match(element('recent').innerHTML, /Trail Running Shoes/);
  assert.match(element('for-you').innerHTML, /Because you viewed Trail Running Shoes/);
  assert.equal(sent('/api/recommendations?productId=sku-1001&limit=4').length, 2);
});

test('a silent recommendation service costs a shelf, not the page', async () => {
  backend.recommendations = 'down';
  element('related').innerHTML = 'stale';
  await go('#/p/sku-1006');
  assert.match(view(), /<h1>Rain Shell Jacket<\/h1>/);
  assert.equal(element('related').innerHTML, '');
  assert.equal(storage.get('viewed'), '["sku-1006","sku-1001"]');
  backend.recommendations = 'up';
});

test('a category page asks the catalogue for that category', async () => {
  await go('#/c/apparel');
  assert.equal(sent('/api/products?category=apparel').length, 1);
  assert.match(view(), /<h1>Apparel<\/h1>/);
  assert.match(view(), /2 products/);
  assert.ok(view().indexOf('Merino Hoodie') < view().indexOf('Rain Shell Jacket'));
  assert.match(element('categories').innerHTML, /<a href="#\/c\/apparel" aria-current="page">Apparel<\/a>/);
  assert.equal(globalThis.document.title, 'Apparel | ShopSphere');
});

test('a slow answer for a page the shopper already left is dropped', async () => {
  let release;
  backend.hold = { path: '/api/products?category=bags', until: new Promise((resolve) => { release = resolve; }) };
  await go('#/c/bags');
  await go('#/c/apparel');
  assert.match(view(), /<h1>Apparel<\/h1>/);
  release();
  await settle();
  assert.match(view(), /<h1>Apparel<\/h1>/, 'the late answer for Bags must not replace the page');
  assert.equal(globalThis.document.title, 'Apparel | ShopSphere');
  backend.hold = null;
});

test('choosing an order changes the address and the order on the page', async () => {
  await fire('view', 'change', { target: { dataset: { action: 'sort' }, value: 'price-desc' } });
  assert.equal(location.hash, '#/c/apparel?sort=price-desc');
  assert.ok(view().indexOf('Rain Shell Jacket') < view().indexOf('Merino Hoodie'));
  assert.match(view(), /<option value="price-desc" selected>/);
});

test('the search bar searches inside the chosen category', async () => {
  element('search').value = '  shell ';
  element('search-category').value = 'apparel';
  await fire('search-form', 'submit');
  assert.equal(location.hash, '#/search?q=shell&c=apparel');
  assert.equal(sent('/api/products?category=apparel&q=shell').length, 1);
  assert.match(view(), /Results for “shell”/);
  assert.match(view(), /1 product in Apparel/);
  assert.match(element('search-category').innerHTML, /<option value="apparel" selected>/);
});

test('a search without a match says so', async () => {
  element('search').value = 'kayak';
  element('search-category').value = '';
  await fire('search-form', 'submit');
  assert.match(view(), /No products match “kayak”/);
  assert.equal(globalThis.document.title, 'kayak | ShopSphere');
});

test('typing searches after a pause, without filling the Back button', async () => {
  const scrolls = globalThis.window.scrolls;
  const { steps } = location;
  element('search').value = 'head';
  globalThis.document.activeElement = element('search');
  await fire('search', 'input');
  assert.equal(location.hash, '#/search?q=kayak', 'not while the shopper is still typing');
  await new Promise((resolve) => { setTimeout(resolve, 300); });
  await settle();
  assert.equal(location.hash, '#/search?q=head');
  assert.match(view(), /Headlamp 400lm/);
  assert.equal(element('search').value, 'head', 'the box being typed in is left alone');
  assert.equal(globalThis.window.scrolls, scrolls, 'the page does not jump while typing');
  assert.equal(location.steps, steps, 'the address was replaced, not added');
  globalThis.document.activeElement = null;
});

test('an empty search box leads back home', async () => {
  element('search').value = '';
  await fire('search-form', 'submit');
  assert.equal(location.hash, '#/');
  assert.match(view(), /Find your everyday favorites/);
});

test('"Add to cart" on a card adds one and updates the cart from the answer', async () => {
  const reads = sent('/api/cart/browser-1', 'GET').length;
  await press('view', { action: 'add', id: 'sku-1001' });
  assert.deepEqual(sent('/api/cart/browser-1/items').at(-1).body, { productId: 'sku-1001', quantity: 1 });
  assert.equal(element('cart-count').textContent, 2);
  assert.match(element('cart-items').innerHTML, /Trail Running Shoes/);
  assert.match(element('cart-items').innerHTML, /Subtotal \(2 items\): <strong>€114\.98<\/strong>/);
  assert.equal(element('toast').textContent, 'Added to cart: Trail Running Shoes');
  assert.equal(element('toast').hidden, false);
  assert.equal(sent('/api/cart/browser-1', 'GET').length, reads, 'no second request for the cart');
});

test('a product page adds the chosen quantity', async () => {
  await go('#/p/sku-1004');
  element('quantity').value = '3';
  await press('view', { action: 'add', id: 'sku-1004', quantityFrom: 'quantity' });
  assert.deepEqual(sent('/api/cart/browser-1/items').at(-1).body, { productId: 'sku-1004', quantity: 3 });
  assert.equal(element('cart-count').textContent, 5);
  element('quantity').value = 'many';
  await press('view', { action: 'add', id: 'sku-1004', quantityFrom: 'quantity' });
  assert.deepEqual(sent('/api/cart/browser-1/items').at(-1).body, { productId: 'sku-1004', quantity: 1 });
});

test('"+ 1" in the cart adds one more of that product', async () => {
  await press('cart-items', { action: 'add', id: 'sku-1003' });
  assert.deepEqual(sent('/api/cart/browser-1/items').at(-1).body, { productId: 'sku-1003', quantity: 1 });
  assert.match(element('cart-items').innerHTML, /Quantity 2 <button[^>]*data-id="sku-1003"/);
});

test('a cart service that fails says so and changes nothing on the page', async () => {
  backend.cartService = 'down';
  const before = element('cart-items').innerHTML;
  await press('view', { action: 'add', id: 'sku-1002' });
  assert.match(element('toast').textContent, /Nothing was added/);
  assert.equal(element('cart-items').innerHTML, before);
  await fire('empty-cart', 'click');
  assert.match(element('toast').textContent, /Nothing was removed/);
  assert.equal(element('cart-items').innerHTML, before);
  backend.cartService = 'up';
});

test('the cart opens and closes, with the backdrop behind it', async () => {
  assert.equal(element('cart').hidden, true);
  await fire('cart-button', 'click');
  assert.equal(element('cart').hidden, false);
  assert.equal(element('backdrop').hidden, false);
  await fire('account-button', 'click');
  assert.equal(element('account').hidden, false);
  // Escape and the backdrop close what is on top first
  await listeners.get('document:keydown')({ key: 'Escape' });
  assert.equal(element('account').hidden, true);
  assert.equal(element('cart').hidden, false);
  assert.equal(element('backdrop').hidden, false);
  await fire('backdrop', 'click');
  assert.equal(element('cart').hidden, true);
  assert.equal(element('backdrop').hidden, true);
  await press('view', { action: 'open-cart' });
  assert.equal(element('cart').hidden, false);
  await fire('cart-close', 'click');
  assert.equal(element('cart').hidden, true);
});

test('"Empty the cart" empties it at the cart service', async () => {
  await fire('empty-cart', 'click');
  assert.equal(sent('/api/cart/browser-1', 'DELETE').length, 2);
  assert.equal(element('cart-count').textContent, 0);
  assert.match(element('cart-items').innerHTML, /Your cart is empty/);
  assert.equal(element('checkout').disabled, true);
  assert.equal(element('empty-cart').hidden, true);
});

test('an unknown address or product shows "not found"', async () => {
  await go('#/nowhere');
  assert.match(view(), /This page does not exist/);
  await go('#/p/sku-9999');
  assert.equal(sent('/api/products/sku-9999').length, 1);
  assert.match(view(), /This page does not exist/);
  assert.ok(!storage.get('viewed').includes('sku-9999'));
});

test('a picture that does not load is replaced once', () => {
  const img = { tagName: 'IMG', dataset: {}, src: '/img/missing.svg' };
  listeners.get('document:error')({ target: img });
  assert.equal(img.src, '/img/placeholder.svg');
  img.src = '/img/still-missing.svg';
  listeners.get('document:error')({ target: img });
  assert.equal(img.src, '/img/still-missing.svg', 'no endless loop when the placeholder is missing too');
  listeners.get('document:error')({ target: { tagName: 'SCRIPT', dataset: {} } });
});

test('a catalogue that does not answer offers "Try again", and that works', async () => {
  const good = backend.products;
  const realFetch = globalThis.fetch;
  globalThis.fetch = async (path, opts) => (path === '/api/products' ? { ok: false, status: 503, json: async () => null } : realFetch(path, opts));
  await press('view', { action: 'reload' });
  assert.match(view(), /The shop did not answer/);
  globalThis.fetch = realFetch;
  backend.products = good;
  await go('#/');
  await press('view', { action: 'reload' });
  assert.match(view(), /Find your everyday favorites/);
});
