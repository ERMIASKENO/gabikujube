import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  PLACEHOLDER, cartLines, cartSummary, categoriesOf, categoryLabel, countOf, imagePath, money, pageTitle, parseRoute,
  priceParts, productsPath, rememberViewed, routeHref, sortProducts, viewedFrom,
} from '../src/shop.js';
import { PRODUCTS } from './browser.js';

const byId = new Map(PRODUCTS.map((p) => [p.id, p]));

test('an address says which page to show', () => {
  assert.deepEqual(parseRoute(''), { view: 'home' });
  assert.deepEqual(parseRoute('#/'), { view: 'home' });
  assert.deepEqual(parseRoute('#/p/sku-1001'), { view: 'product', id: 'sku-1001' });
  assert.deepEqual(parseRoute('#/c/footwear'), { view: 'category', category: 'footwear', sort: 'featured' });
  assert.deepEqual(parseRoute('#/c/footwear?sort=price-asc'), { view: 'category', category: 'footwear', sort: 'price-asc' });
  assert.deepEqual(parseRoute('#/search'), { view: 'search', q: '', category: '', sort: 'featured' });
  assert.deepEqual(parseRoute('#/search?q=rain+shell&c=apparel&sort=name'), { view: 'search', q: 'rain shell', category: 'apparel', sort: 'name' });
});

test('an address the shop never wrote shows "not found", not an error', () => {
  for (const hash of ['#/nowhere', '#/p', '#/p/', '#/p/a/b', '#/c', '#/search/extra', '#/p/%E0%A4%A', '#view']) {
    assert.deepEqual(parseRoute(hash), { view: 'notFound' }, hash);
  }
  for (const hash of ['#/d', '#/d/unknown', '#/d/constructor', '#/d/women/extra']) {
    assert.deepEqual(parseRoute(hash), { view: 'notFound' });
  }
  for (const from of ['https://outside.example', '/p/other', '/d/unknown']) {
    assert.deepEqual(parseRoute(`#/p/sku-1?from=${encodeURIComponent(from)}`), { view: 'product', id: 'sku-1' });
  }
  assert.equal(parseRoute('#/c/footwear?sort=constructor').sort, 'featured');
  assert.equal(parseRoute('#/c/footwear?sort=cheapest').sort, 'featured');
});

test('every route has an address that leads back to it', () => {
  const routes = [
    { view: 'home' },
    { view: 'product', id: 'sku 1/2' },
    { view: 'department', department: 'children', q: '', category: '', sort: 'featured' },
    { view: 'department', department: 'men', q: 'a & b + c', category: 'casual-shoes', sort: 'name' },
    { view: 'product', id: 'sku-1', from: { view: 'department', department: 'women', q: 'a & b + c', category: 'bags', sort: 'name' } },
    { view: 'product', id: 'sku-1', from: { view: 'search', q: 'bags?', category: 'bags', sort: 'name' } },
    { view: 'product', id: 'sku-1', from: { view: 'category', category: 'bags', sort: 'name' } },
    { view: 'category', category: 'home & office', sort: 'featured' },
    { view: 'category', category: 'bags', sort: 'price-desc' },
    { view: 'search', q: 'rain & shine?', category: '', sort: 'featured' },
    { view: 'search', q: '50% wool', category: 'apparel', sort: 'name' },
    { view: 'search', q: '', category: '', sort: 'featured' },
  ];
  for (const route of routes) assert.deepEqual(parseRoute(routeHref(route)), route, routeHref(route));
  assert.equal(routeHref({ view: 'home' }), '#/');
  assert.equal(routeHref({ view: 'search' }), '#/search');
  assert.equal(routeHref({ view: 'category', category: 'bags', sort: 'featured' }), '#/c/bags');
});

test('a category or search page asks the catalogue for exactly its products', () => {
  assert.equal(productsPath({ view: 'search', q: '', category: '' }), '/api/products');
  assert.equal(productsPath({ view: 'category', category: 'bags' }), '/api/products?category=bags');
  assert.equal(productsPath({ view: 'search', q: 'rain shell', category: 'apparel' }), '/api/products?category=apparel&q=rain+shell');
  assert.equal(productsPath({ view: 'search', q: 'a&b=c', category: '' }), '/api/products?q=a%26b%3Dc');
});

test('categories come from the catalogue, in its order, with a picture and a count', () => {
  assert.deepEqual(categoriesOf(PRODUCTS), [
    { id: 'footwear', label: 'Footwear', count: 1, imageUrl: '/img/shoes.svg' },
    { id: 'apparel', label: 'Apparel', count: 2, imageUrl: '/img/hoodie.svg' },
    { id: 'accessories', label: 'Accessories', count: 2, imageUrl: '/img/bottle.svg' },
    { id: 'bags', label: 'Bags', count: 1, imageUrl: '/img/pack.svg' },
  ]);
  assert.deepEqual(categoriesOf([]), []);
  assert.equal(categoryLabel('home-office'), 'Home office');
  assert.equal(categoryLabel(''), 'Other');
  assert.equal(categoryLabel(undefined), 'Other');
});

test('sorting leaves the catalogue order alone unless asked', () => {
  const ids = (sort) => sortProducts(PRODUCTS, sort).map((p) => p.id.slice(-1)).join('');
  assert.equal(ids('featured'), '123456');
  assert.equal(ids('price-asc'), '352416');
  assert.equal(ids('price-desc'), '614253');
  assert.equal(ids('name'), '453261');
  assert.equal(ids('unknown'), '123456');
  assert.equal(PRODUCTS[0].id, 'sku-1001', 'the list handed in is not reordered');
});

test('only pictures of this shop are shown', () => {
  assert.equal(imagePath({ imageUrl: '/img/shoes.svg' }), '/img/shoes.svg');
  for (const imageUrl of [undefined, '', 'https://elsewhere.example/x.png', '//elsewhere.example/x.png', '/img/../api/orders', 'javascript:alert(1)', '/img/a b.svg', '/img/x.svg?y=1', 42]) {
    assert.equal(imagePath({ imageUrl }), PLACEHOLDER, String(imageUrl));
  }
  assert.equal(imagePath(undefined), PLACEHOLDER);
});

test('prices are printed as money', () => {
  assert.equal(money(8999), '€89.99');
  assert.equal(money(500, 'USD'), '$5.00');
  assert.deepEqual(priceParts(8999), { symbol: '€', whole: '89', fraction: '99' });
  assert.deepEqual(priceParts(123456789), { symbol: '€', whole: '1,234,567', fraction: '89' });
  assert.deepEqual(priceParts(5), { symbol: '€', whole: '0', fraction: '05' });
  assert.equal(countOf(1, 'product'), '1 product');
  assert.equal(countOf(0, 'item'), '0 items');
});

test('the cart gets names and prices from the catalogue', () => {
  const lines = cartLines([{ productId: 'sku-1001', quantity: 2 }, { productId: 'sku-1003', quantity: 1 }], byId);
  assert.deepEqual(lines.map((l) => [l.name, l.unitCents, l.lineCents, l.imageUrl]), [
    ['Trail Running Shoes', 8999, 17998, '/img/shoes.svg'],
    ['Insulated Bottle 750ml', 2499, 2499, '/img/bottle.svg'],
  ]);
  assert.deepEqual(cartSummary(lines), { count: 3, subtotalCents: 20497, currency: 'EUR', complete: true });
  assert.deepEqual(cartSummary([]), { count: 0, subtotalCents: 0, currency: 'EUR', complete: true });
});

test('a cart line the catalogue no longer knows is counted but has no price', () => {
  const lines = cartLines([{ productId: 'sku-gone', quantity: 2 }, { productId: 'sku-1003', quantity: 1 }], byId);
  assert.equal(lines[0].known, false);
  assert.equal(lines[0].name, 'sku-gone');
  assert.equal(lines[0].imageUrl, PLACEHOLDER);
  assert.deepEqual(cartSummary(lines), { count: 3, subtotalCents: 2499, currency: 'EUR', complete: false });
});

test('the browser remembers the last products viewed, newest first, once each', () => {
  assert.deepEqual(rememberViewed([], 'a'), ['a']);
  assert.deepEqual(rememberViewed(['a', 'b', 'c'], 'b'), ['b', 'a', 'c']);
  assert.deepEqual(rememberViewed(['a', 'b', 'c'], 'd', 3), ['d', 'a', 'b']);
  assert.deepEqual(viewedFrom(null), []);
  assert.deepEqual(viewedFrom('["a","b"]'), ['a', 'b']);
  assert.deepEqual(viewedFrom('{"a":1}'), []);
  assert.deepEqual(viewedFrom('not json'), []);
  assert.deepEqual(viewedFrom('["a",5,null,"b"]'), ['a', 'b']);
  assert.equal(viewedFrom(JSON.stringify(Array.from({ length: 50 }, (_, i) => `p${i}`))).length, 6);
});

test('the browser tab names the page', () => {
  assert.equal(pageTitle({ view: 'home' }), 'ShopSphere');
  assert.equal(pageTitle({ view: 'product', id: 'sku-1001' }, PRODUCTS[0]), 'Trail Running Shoes | ShopSphere');
  assert.equal(pageTitle({ view: 'category', category: 'bags' }), 'Bags | ShopSphere');
  assert.equal(pageTitle({ view: 'search', q: 'rain' }), 'rain | ShopSphere');
  assert.equal(pageTitle({ view: 'search', q: '' }), 'All products | ShopSphere');
  assert.equal(pageTitle({ view: 'notFound' }), 'ShopSphere');
});
