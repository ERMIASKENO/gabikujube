// What the storefront shows, as HTML text. No DOM and no network in here, so
// `node --test` covers it without a browser.
//
// Two rules keep the page safe:
//   - every value goes through html`...`, which escapes it; text of the
//     catalogue or of an address can never become markup;
//   - no style="" and no on...="" attributes: the Content-Security-Policy of
//     nginx.conf refuses both. Looks belong in styles.css, clicks are handled
//     in app.js through data-action.
import {
  DEPARTMENTS, SORTS, cartSummary, categoryLabel, countOf, departmentTitle, imagePath, money, priceParts, routeHref,
} from './shop.js';

/** Text that is safe inside an element and inside a quoted attribute. */
export const esc = (value) => String(value ?? '')
  .replace(/&/g, '&amp;')
  .replace(/</g, '&lt;')
  .replace(/>/g, '&gt;')
  .replace(/"/g, '&quot;')
  .replace(/'/g, '&#39;');

class Markup {
  constructor(text) { this.text = text; }
  toString() { return this.text; }
}

function piece(value) {
  if (value instanceof Markup) return value.text;
  if (Array.isArray(value)) return value.map(piece).join('');
  if (value === null || value === undefined || value === false) return '';
  return esc(value);
}

/** Template tag: escapes every value except markup made by this tag. */
export function html(strings, ...values) {
  let text = strings[0];
  values.forEach((value, i) => { text += piece(value) + strings[i + 1]; });
  return new Markup(text);
}

const categoryHref = (category, from) => routeHref(from?.view === 'department' ? { ...from, category } : { view: 'category', category });

export function priceView(cents, currency = 'EUR') {
  const { symbol, whole, fraction } = priceParts(cents, currency);
  return html`<p class="price"><span class="visually-hidden">${money(cents, currency)}</span><span aria-hidden="true"><span class="price-symbol">${symbol}</span><span class="price-whole">${whole}</span><span class="price-fraction">${fraction}</span></span></p>`;
}

export function productCard(p, from) {
  const href = routeHref({ view: 'product', id: p.id, from });
  return html`<article class="card">
  <a class="card-media" href="${href}" tabindex="-1" aria-hidden="true"><img src="${imagePath(p)}" alt="" width="400" height="300" loading="lazy" decoding="async" /></a>
  <div class="card-body">
    <a class="chip" href="${categoryHref(p.category, from)}">${categoryLabel(p.category)}</a>
    <h3><a href="${href}">${p.name}</a></h3>
    <p class="desc">${p.description}</p>
    ${priceView(p.priceCents, p.currency)}
    <button type="button" class="btn btn-buy" data-action="add" data-id="${p.id}">Add to cart</button>
  </div>
</article>`;
}

export function shelf(title, products, id = '') {
  if (products.length === 0) return html``;
  return html`<section class="shelf"${id ? html` id="${id}"` : ''}>
  <h2>${title}</h2>
  <div class="grid">${products.map((p) => productCard(p))}</div>
</section>`;
}

export function departmentNav(active) {
  return html`${Object.entries(DEPARTMENTS).map(([department, label]) => html`<a href="${routeHref({ view: 'department', department })}"${department === active ? html` aria-current="location"` : ''}>${label}</a>`)}`;
}

/** A category choice in a department keeps its search and sort. All products always leaves the department. */
export function categoryNav(categories, active = '', from) {
  const link = (href, label, current) => html`<a href="${href}"${current ? html` aria-current="page"` : ''}>${label}</a>`;
  const allCategories = from?.view === 'department' && categories.length > 0 ? link(categoryHref('', from), 'All categories', !active) : '';
  return html`${link(routeHref({ view: 'search' }), 'All products', false)}${allCategories}${categories.map((c) => link(categoryHref(c.id, from), c.label, c.id === active))}`;
}

/** The choices of the category box in the search bar. */
export function categoryOptions(categories, selected = '') {
  const option = (value, label) => html`<option value="${value}"${value === selected ? html` selected` : ''}>${label}</option>`;
  return html`${option('', 'All')}${categories.map((c) => option(c.id, c.label))}${selected && !categories.some((c) => c.id === selected) ? option(selected, categoryLabel(selected)) : ''}`;
}

export function homeView({ products, categories }) {
  return html`<section class="hero">
  <div class="hero-text">
    <h1>Find your everyday favorites</h1>
    <p>Explore shoes, clothing and essentials for work, play and weekends away.</p>
    <a class="btn btn-buy" href="${routeHref({ view: 'search' })}">Shop all products</a>
  </div>
  <img class="hero-art" src="/img/hero.svg" alt="" width="640" height="320" />
</section>
<section class="tiles" aria-label="Shop by category">
  ${categories.map((c) => html`<a class="tile" href="${categoryHref(c.id)}">
    <h2>${c.label}</h2>
    <img src="${c.imageUrl}" alt="" width="400" height="300" loading="lazy" decoding="async" />
    <span class="tile-link">Shop ${c.label.toLowerCase()}</span>
    <span class="tile-count">${countOf(c.count, 'product')}</span>
  </a>`)}
</section>
<div id="for-you"></div>
${shelf('All products', products)}
<div id="recent"></div>`;
}

function sortBox(sort) {
  return html`<label class="sort">Sort by
    <select data-action="sort">${Object.entries(SORTS).map(([value, label]) => html`<option value="${value}"${value === sort ? html` selected` : ''}>${label}</option>`)}</select>
  </label>`;
}

/** A category page or a search result. */
export function resultsView({ route, products, categories }) {
  const inCategory = route.category ? categoryLabel(route.category) : '';
  let title = 'All products';
  if (route.view === 'department') title = departmentTitle(route);
  else if (route.view === 'category') title = inCategory;
  else if (route.q) title = `Results for “${route.q}”`;
  else if (inCategory) title = inCategory;
  const scope = route.view === 'search' && route.q && inCategory ? ` in ${inCategory}` : '';
  const head = html`<nav class="crumbs" aria-label="Breadcrumb"><a href="#/">Home</a><span aria-hidden="true">›</span><span>${title}</span></nav>
<div class="results-head">
  <div>
    <h1>${title}</h1>
    <p class="count">${countOf(products.length, 'product')}${scope}</p>
  </div>
  ${products.length > 1 ? sortBox(route.sort) : ''}
</div>`;
  if (products.length > 0) return html`${head}<div class="grid">${products.map((p) => productCard(p, route))}</div>`;
  return html`${head}<div class="empty">
  <h2>${route.q ? `No products match “${route.q}”${scope}` : 'No products here yet'}</h2>
  <p>${route.q ? 'Try fewer words, choose another category, or browse all products.' : 'Browse all products or choose another department.'}</p>
  <p class="empty-links">${categoryNav(categories, route.category, route)}</p>
</div>`;
}

const QUANTITIES = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10];

export function productView(p, from) {
  const back = from ? html`<a href="${routeHref(from)}">Back to results</a>` : html`<a href="${categoryHref(p.category)}">${categoryLabel(p.category)}</a>`;
  return html`<nav class="crumbs" aria-label="Breadcrumb"><a href="#/">Home</a><span aria-hidden="true">›</span>${back}<span aria-hidden="true">›</span><span>${p.name}</span></nav>
<article class="product">
  <div class="product-media"><img src="${imagePath(p)}" alt="${p.name}" width="800" height="600" decoding="async" /></div>
  <div class="product-info">
    <h1>${p.name}</h1>
    <a class="chip" href="${categoryHref(p.category, from)}">${categoryLabel(p.category)}</a>
    ${priceView(p.priceCents, p.currency)}
    <h2>About this item</h2>
    <p class="desc">${p.description}</p>
    <p class="fine">Item number ${p.id}</p>
  </div>
  <div class="buybox">
    ${priceView(p.priceCents, p.currency)}
    <p class="fine">Shipping is added when you place the order.</p>
    <label for="quantity">Quantity</label>
    <select id="quantity">${QUANTITIES.map((n) => html`<option value="${n}">${n}</option>`)}</select>
    <button type="button" class="btn btn-buy btn-wide" data-action="add" data-id="${p.id}" data-quantity-from="quantity">Add to cart</button>
    <button type="button" class="btn btn-plain btn-wide" data-action="open-cart">View cart</button>
  </div>
</article>
<div id="related"></div>`;
}

export function notFoundView() {
  return html`<div class="empty">
  <h1>This page does not exist</h1>
  <p>The product may have left the shop, or the address is mistyped.</p>
  <p><a class="btn btn-buy" href="#/">Back to the shop</a></p>
</div>`;
}

export function loadingView() {
  return html`<p class="loading" role="status">Loading the shop…</p>`;
}

export function errorView() {
  return html`<div class="empty" role="alert">
  <h1>The shop did not answer</h1>
  <p>Nothing is lost: your cart is kept. Try again in a moment.</p>
  <p><button type="button" class="btn btn-buy" data-action="reload">Try again</button></p>
</div>`;
}

/** The lines of the cart panel with the price of the products below them. */
export function cartView(lines) {
  if (lines.length === 0) return html`<p class="cart-empty">Your cart is empty.</p>`;
  const summary = cartSummary(lines);
  return html`<ul class="lines">
  ${lines.map((l) => html`<li class="line">
    <img src="${l.imageUrl}" alt="" width="80" height="60" loading="lazy" decoding="async" />
    <div class="line-text">
      ${l.known ? html`<a href="${routeHref({ view: 'product', id: l.productId })}">${l.name}</a>` : html`<span>${l.name}</span>`}
      <span class="fine">${l.known ? `${money(l.unitCents, l.currency)} each` : 'No longer in the catalogue'}</span>
      <span class="quantity">Quantity ${l.quantity}${l.known ? html` <button type="button" class="btn btn-plain btn-small" data-action="add" data-id="${l.productId}" aria-label="Add one more ${l.name}">+ 1</button>` : ''}</span>
    </div>
    <strong class="line-total">${l.known ? money(l.lineCents, l.currency) : ''}</strong>
  </li>`)}
</ul>
<p class="subtotal">Subtotal (${countOf(summary.count, 'item')}): <strong>${money(summary.subtotalCents, summary.currency)}</strong></p>
<p class="fine">${summary.complete ? 'Shipping is added when you place the order.' : 'A product without a price is not in this subtotal. Shipping is added when you place the order.'}</p>`;
}
