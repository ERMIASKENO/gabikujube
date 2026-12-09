import { test } from 'node:test';
import assert from 'node:assert/strict';
import { browser, PRODUCTS } from './browser.js';

const item = (id, name, category, priceCents, departments) => ({ id, name, category, priceCents, departments, description: '' });
const products = [
  item('lace', 'City Lace', 'casual-shoes', 5500, ['women']),
  item('canvas', 'City Canvas', 'casual-shoes', 4000, ['women', 'men']),
  item('trail', 'Trail Slip-on', 'casual-shoes', 3000, ['women']),
  item('bag', 'City Bag', 'bags', 2300, ['women']),
  item('junior', 'City Junior', 'casual-shoes', 3800, ['children']),
  item('cap', 'Junior Cap', 'caps', 1000, ['children']),
  item('untagged', 'City Classic', 'casual-shoes', 3000, []),
];
const start = '#/d/women?c=casual-shoes&q=city&sort=price-asc';

let load = 0;
async function boot(hash, catalogue = products) {
  // The browser stub honors q and category but ignores department, like an older service.
  const b = browser({ hash, products: catalogue });
  await import(`../src/app.js?load=${++load}`);
  await b.settle();
  return b;
}
const cards = (b) => Array.from(b.element('view').innerHTML.matchAll(/data-action="add" data-id="([^"]+)"/g), (m) => m[1]);
function link(b, region, text) {
  const links = [...b.element(region).innerHTML.matchAll(/<a\b[^>]*href="([^"]+)"[^>]*>([^<]+)<\/a>/gi)];
  const found = links.find(([, , label]) => label === text);
  assert.ok(found, `Missing ${text} link in ${region}`);
  return found[1].replaceAll('&amp;', '&');
}

test('the top links open distinct departments; shared products belong to both, untagged products to neither', async () => {
  const b = await boot('#/');
  for (const [label, expected] of [['Women', ['lace', 'canvas', 'trail', 'bag']], ['Men', ['canvas']], ['Children', ['junior', 'cap']]]) {
    await b.go(link(b, 'departments', label));
    assert.deepEqual(cards(b), expected);
    assert.equal(b.sent(`/api/products?department=${label.toLowerCase()}`).length, 1);
    assert.match(b.element('departments').innerHTML, new RegExp(`aria-current="location">${label}</a>`));
  }
  assert.deepEqual([...b.storage.keys()], ['uid'], 'department choices are not saved to a shopper profile');
  await b.go(link(b, 'categories', 'All products'));
  assert.equal(b.location.hash, '#/search');
  assert.deepEqual(cards(b), products.map((p) => p.id));
});

test('a deep link requests intersecting filters, scopes category choices and keeps them when searching and sorting', async () => {
  const b = await boot(start);
  assert.equal(b.sent('/api/products?department=women&category=casual-shoes&q=city').length, 1);
  assert.equal(globalThis.document.title, 'Women · Casual shoes · Results for “city” | ShopSphere');
  assert.deepEqual(cards(b), ['canvas', 'lace']);
  assert.equal(b.element('search').value, 'city');
  assert.match(b.element('search-category').innerHTML, /value="casual-shoes" selected>Casual shoes/);
  assert.doesNotMatch(b.element('search-category').innerHTML, /Caps/);
  assert.equal(b.element('search-label').textContent, 'Search products in Women');
  assert.equal(link(b, 'categories', 'Bags'), '#/d/women?c=bags&q=city&sort=price-asc');
  await b.fire('view', 'change', { target: { dataset: { action: 'sort' }, value: 'price-desc' } });
  assert.equal(b.location.hash, '#/d/women?c=casual-shoes&q=city&sort=price-desc');
  assert.deepEqual(cards(b), ['lace', 'canvas']);
  b.element('search-category').value = 'casual-shoes';
  b.element('search').value = 'trail';
  await b.fire('search-form', 'submit');
  assert.equal(b.location.hash, '#/d/women?c=casual-shoes&q=trail&sort=price-desc');
  assert.deepEqual(cards(b), ['trail']);
  b.element('search').value = '';
  await b.fire('search-form', 'submit');
  assert.equal(b.location.hash, '#/d/women?c=casual-shoes&sort=price-desc');
  await b.go(link(b, 'categories', 'All categories'));
  assert.equal(b.location.hash, '#/d/women?sort=price-desc');
  assert.deepEqual(cards(b), ['lace', 'canvas', 'trail', 'bag']);
});

test('a copied product address retains its exact listing after a fresh load', async () => {
  const listing = await boot(start);
  const detail = await boot(link(listing, 'view', 'City Canvas'));
  assert.match(detail.element('view').innerHTML, /<h1>City Canvas<\/h1>/);
  assert.equal(link(detail, 'view', 'Back to results'), start);
  await detail.go(link(detail, 'view', 'Back to results'));
  assert.deepEqual(cards(detail), ['canvas', 'lace']);
});

test('an older catalogue is still browsable but never appears under a department', async () => {
  const b = await boot('#/d/women', [...PRODUCTS, { ...PRODUCTS[0], id: 'legacy', departments: 'women' }]);
  assert.deepEqual(cards(b), []);
  assert.match(b.element('view').innerHTML, /No products here yet/);
  assert.doesNotMatch(b.element('categories').innerHTML, /Footwear/);
  await b.go(link(b, 'view', 'All products'));
  assert.equal(cards(b).length, PRODUCTS.length + 1);
  await b.go(link(b, 'categories', 'Footwear'));
  assert.equal(b.location.hash, '#/c/footwear');
  assert.deepEqual(cards(b), ['sku-1001', 'legacy']);
});
