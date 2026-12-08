import { test } from 'node:test';
import assert from 'node:assert/strict';
import { cartLines, categoriesOf } from '../src/shop.js';
import {
  cartView, categoryNav, categoryOptions, errorView, esc, homeView, html, loadingView, notFoundView, priceView,
  productCard, productView, resultsView, shelf,
} from '../src/views.js';
import { PRODUCTS } from './browser.js';

const categories = categoriesOf(PRODUCTS);
const byId = new Map(PRODUCTS.map((p) => [p.id, p]));
const HOSTILE = '<img src=x onerror=alert(1)>"\'&';
const hostile = { id: HOSTILE, name: HOSTILE, description: HOSTILE, category: HOSTILE, priceCents: 100, currency: 'EUR', imageUrl: 'javascript:alert(1)' };

test('values are escaped, markup of the tag itself is not', () => {
  assert.equal(esc(HOSTILE), '&lt;img src=x onerror=alert(1)&gt;&quot;&#39;&amp;');
  assert.equal(String(html`<p title="${'"><script>'}">${'<b>'}${html`<i>${'&'}</i>`}${[html`<u>1</u>`, '<2>']}${null}${false}${undefined}${0}</p>`),
    '<p title="&quot;&gt;&lt;script&gt;">&lt;b&gt;<i>&amp;</i><u>1</u>&lt;2&gt;0</p>');
});

test('text of the catalogue never becomes markup, on any page', () => {
  const lines = cartLines([{ productId: HOSTILE, quantity: 1 }], new Map([[HOSTILE, hostile]]));
  const pages = [
    productCard(hostile), productView(hostile), shelf(HOSTILE, [hostile]), homeView({ products: [hostile], categories: categoriesOf([hostile]) }),
    resultsView({ route: { view: 'search', q: HOSTILE, category: HOSTILE, sort: 'featured' }, products: [hostile], categories: categoriesOf([hostile]) }),
    resultsView({ route: { view: 'search', q: HOSTILE, category: HOSTILE, sort: 'featured' }, products: [], categories: categoriesOf([hostile]) }),
    categoryNav(categoriesOf([hostile]), HOSTILE), categoryOptions(categoriesOf([hostile]), HOSTILE), cartView(lines),
    cartView(cartLines([{ productId: HOSTILE, quantity: 1 }], new Map())),
  ];
  for (const page of pages) {
    const text = String(page);
    assert.ok(!text.includes('<img src=x'), text);
    assert.ok(!/onerror=alert\(1\)>/.test(text), text);
    assert.ok(!text.includes('javascript:'), text);
  }
});

test('no page carries inline styles or inline handlers: the content policy refuses them', () => {
  const lines = cartLines([{ productId: 'sku-1001', quantity: 2 }], byId);
  const pages = [
    homeView({ products: PRODUCTS, categories }), productView(PRODUCTS[0]), shelf('You may also like', PRODUCTS), cartView(lines), cartView([]),
    resultsView({ route: { view: 'category', category: 'apparel', sort: 'name' }, products: PRODUCTS, categories }),
    resultsView({ route: { view: 'search', q: 'x', category: '', sort: 'featured' }, products: [], categories }),
    categoryNav(categories, 'bags'), categoryOptions(categories, 'bags'), notFoundView(), errorView(), loadingView(),
  ];
  for (const page of pages) {
    const text = String(page);
    assert.ok(!/\sstyle\s*=/i.test(text), text);
    assert.ok(!/\son[a-z]+\s*=/i.test(text), text);
    assert.ok(!/<script|<style/i.test(text), text);
  }
});

test('a product card links to its page and its category and offers the cart', () => {
  const card = String(productCard(PRODUCTS[0]));
  assert.match(card, /<h3><a href="#\/p\/sku-1001">Trail Running Shoes<\/a><\/h3>/);
  assert.match(card, /<a class="chip" href="#\/c\/footwear">Footwear<\/a>/);
  assert.match(card, /<img src="\/img\/shoes\.svg" alt=""/);
  assert.match(card, /<button type="button" class="btn btn-buy" data-action="add" data-id="sku-1001">Add to cart<\/button>/);
  assert.match(card, /<span class="visually-hidden">€89\.99<\/span>/);
  assert.match(String(priceView(8999)), /price-symbol">€<.*price-whole">89<.*price-fraction">99</);
});

test('the home page shows every category and every product', () => {
  const page = String(homeView({ products: PRODUCTS, categories }));
  for (const c of categories) assert.ok(page.includes(`<a class="tile" href="#/c/${c.id}">`), c.id);
  assert.match(page, /2 products/);
  assert.match(page, /1 product</);
  for (const p of PRODUCTS) assert.ok(page.includes(`href="#/p/${p.id}"`), p.id);
  assert.match(page, /<div id="for-you"><\/div>/);
  assert.match(page, /<div id="recent"><\/div>/);
});

test('a shelf without products is not drawn', () => {
  assert.equal(String(shelf('You may also like', [])), '');
  assert.match(String(shelf('You may also like', PRODUCTS.slice(0, 2))), /<h2>You may also like<\/h2>/);
});

test('a result page names what it shows, counts it and offers an order', () => {
  const apparel = PRODUCTS.filter((p) => p.category === 'apparel');
  const page = String(resultsView({ route: { view: 'category', category: 'apparel', sort: 'price-desc' }, products: apparel, categories }));
  assert.match(page, /<h1>Apparel<\/h1>/);
  assert.match(page, /<p class="count">2 products<\/p>/);
  assert.match(page, /<option value="price-desc" selected>Price: high to low<\/option>/);
  assert.match(page, /<select data-action="sort">/);

  const found = String(resultsView({ route: { view: 'search', q: 'shell', category: 'apparel', sort: 'featured' }, products: [PRODUCTS[5]], categories }));
  assert.match(found, /<h1>Results for “shell”<\/h1>/);
  assert.match(found, /<p class="count">1 product in Apparel<\/p>/);
  assert.ok(!found.includes('data-action="sort"'), 'one product needs no order');

  const all = String(resultsView({ route: { view: 'search', q: '', category: '', sort: 'featured' }, products: PRODUCTS, categories }));
  assert.match(all, /<h1>All products<\/h1>/);
});

test('a search without a match says so and points to the categories', () => {
  const page = String(resultsView({ route: { view: 'search', q: 'kayak', category: '', sort: 'featured' }, products: [], categories }));
  assert.match(page, /No products match “kayak”/);
  assert.match(page, /<a href="#\/c\/bags">Bags<\/a>/);
  assert.ok(!page.includes('class="grid"'));
  const empty = String(resultsView({ route: { view: 'category', category: 'tents', sort: 'featured' }, products: [], categories }));
  assert.match(empty, /<h1>Tents<\/h1>/);
  assert.match(empty, /No products here yet/);
});

test('a product page shows the product, a quantity and the way back', () => {
  const page = String(productView(PRODUCTS[5]));
  assert.match(page, /<h1>Rain Shell Jacket<\/h1>/);
  assert.match(page, /<a href="#\/c\/apparel">Apparel<\/a>/);
  assert.match(page, /<img src="\/img\/jacket\.svg" alt="Rain Shell Jacket"/);
  assert.match(page, /<select id="quantity"><option value="1">1<\/option>/);
  assert.match(page, /data-action="add" data-id="sku-1006" data-quantity-from="quantity"/);
  assert.match(page, /Item number sku-1006/);
  assert.match(page, /<div id="related"><\/div>/);
});

test('the header marks the category on show', () => {
  const nav = String(categoryNav(categories, 'bags'));
  assert.match(nav, /<a href="#\/search">All products<\/a>/);
  assert.match(nav, /<a href="#\/c\/bags" aria-current="page">Bags<\/a>/);
  assert.equal(nav.match(/aria-current/g).length, 1);
  assert.ok(!String(categoryNav(categories)).includes('aria-current'));
  const options = String(categoryOptions(categories, 'apparel'));
  assert.match(options, /^<option value="">All<\/option>/);
  assert.match(options, /<option value="apparel" selected>Apparel<\/option>/);
});

test('the cart lists each product with its price and the sum of the products', () => {
  const cart = String(cartView(cartLines([{ productId: 'sku-1001', quantity: 2 }, { productId: 'sku-1003', quantity: 1 }], byId)));
  assert.match(cart, /<a href="#\/p\/sku-1001">Trail Running Shoes<\/a>/);
  assert.match(cart, /€89\.99 each/);
  assert.match(cart, /Quantity 2 <button type="button" class="btn btn-plain btn-small" data-action="add" data-id="sku-1001" aria-label="Add one more Trail Running Shoes">\+ 1<\/button>/);
  assert.match(cart, /<strong class="line-total">€179\.98<\/strong>/);
  assert.match(cart, /Subtotal \(3 items\): <strong>€204\.97<\/strong>/);
  assert.match(String(cartView([])), /Your cart is empty/);
});

test('a cart line the catalogue no longer knows is shown without a price or a link', () => {
  const cart = String(cartView(cartLines([{ productId: 'sku-gone', quantity: 1 }, { productId: 'sku-1003', quantity: 1 }], byId)));
  assert.match(cart, /<span>sku-gone<\/span>/);
  assert.match(cart, /No longer in the catalogue/);
  assert.match(cart, /A product without a price is not in this subtotal/);
  assert.ok(!cart.includes('data-id="sku-gone"'), 'nothing to add more of');
  assert.ok(cart.includes('data-id="sku-1003"'));
});
