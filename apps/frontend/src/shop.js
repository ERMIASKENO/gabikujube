// Catalogue, routes and cart arithmetic of the storefront. No DOM and no
// network in here, so `node --test` covers it without a browser.
//
// The shop is one page; the part after "#" says what it shows:
//   #/                       home
//   #/c/<category>           one category
//   #/search?q=<words>&c=<category>
//   #/p/<product id>         one product
// A category or search address can carry &sort=<one of SORTS>.

export const SORTS = {
  featured: 'Featured',
  'price-asc': 'Price: low to high',
  'price-desc': 'Price: high to low',
  name: 'Name: A to Z',
};
export const DEFAULT_SORT = 'featured';

// Shown for a product without a picture, or with one the shop does not ship.
export const PLACEHOLDER = '/img/placeholder.svg';

// How many products the "recently viewed" shelf remembers in this browser.
export const VIEWED_MAX = 6;

export function money(cents, currency = 'EUR') {
  return new Intl.NumberFormat('en', { style: 'currency', currency }).format(cents / 100);
}

/** A price in the pieces the shop prints in different sizes: € 89 99. */
export function priceParts(cents, currency = 'EUR') {
  const parts = new Intl.NumberFormat('en', { style: 'currency', currency }).formatToParts(cents / 100);
  const pick = (...types) => parts.filter((p) => types.includes(p.type)).map((p) => p.value).join('');
  return { symbol: pick('currency'), whole: pick('minusSign', 'integer', 'group'), fraction: pick('fraction') };
}

/** "3 products", "1 item". */
export function countOf(n, word) {
  return `${n} ${word}${n === 1 ? '' : 's'}`;
}

/** The name of a category as the catalogue stores it ("home-office"), for people ("Home office"). */
export function categoryLabel(category) {
  const words = String(category ?? '').replace(/[-_]+/g, ' ').trim();
  return words === '' ? 'Other' : words[0].toUpperCase() + words.slice(1);
}

/** The categories of a product list, in the order the catalogue first names them. */
export function categoriesOf(products) {
  const found = new Map();
  for (const p of products) {
    const entry = found.get(p.category) ?? { id: p.category, label: categoryLabel(p.category), count: 0, imageUrl: imagePath(p) };
    entry.count += 1;
    found.set(p.category, entry);
  }
  return [...found.values()];
}

/** A copy of the list in the chosen order; "featured" is the order of the catalogue. */
export function sortProducts(products, sort = DEFAULT_SORT) {
  const list = [...products];
  switch (sort) {
    case 'price-asc': return list.sort((a, b) => a.priceCents - b.priceCents);
    case 'price-desc': return list.sort((a, b) => b.priceCents - a.priceCents);
    case 'name': return list.sort((a, b) => a.name.localeCompare(b.name, 'en'));
    default: return list;
  }
}

/**
 * The picture of a product. Only a path under /img/ is used: the page loads
 * pictures from this shop alone, whatever a catalogue entry says.
 */
export function imagePath(product) {
  const url = product?.imageUrl;
  return typeof url === 'string' && /^\/img\/[\w./-]+$/.test(url) && !url.includes('..') ? url : PLACEHOLDER;
}

function decode(part) {
  try {
    return decodeURIComponent(part);
  } catch {
    return ''; // "%E0%A4%A": not an address this shop wrote
  }
}

/** What the address asks for. Anything unknown is { view: 'notFound' }. */
export function parseRoute(hash = '') {
  const text = String(hash).replace(/^#/, '');
  const at = text.indexOf('?');
  const path = at === -1 ? text : text.slice(0, at);
  const params = new URLSearchParams(at === -1 ? '' : text.slice(at + 1));
  const parts = path.split('/').filter((p) => p !== '').map(decode);
  const asked = params.get('sort') ?? '';
  const sort = Object.hasOwn(SORTS, asked) ? asked : DEFAULT_SORT;
  if (parts.length === 0) return { view: 'home' };
  if (parts.length === 2 && parts[0] === 'p' && parts[1] !== '') return { view: 'product', id: parts[1] };
  if (parts.length === 2 && parts[0] === 'c' && parts[1] !== '') return { view: 'category', category: parts[1], sort };
  if (parts.length === 1 && parts[0] === 'search') {
    return { view: 'search', q: (params.get('q') ?? '').trim(), category: params.get('c') ?? '', sort };
  }
  return { view: 'notFound' };
}

function query(pairs) {
  const text = new URLSearchParams(pairs.filter(([, value]) => value)).toString();
  return text === '' ? '' : `?${text}`;
}

/** The address of a route: the reverse of parseRoute. */
export function routeHref(route) {
  const sort = route.sort && route.sort !== DEFAULT_SORT ? route.sort : '';
  switch (route.view) {
    case 'product': return `#/p/${encodeURIComponent(route.id)}`;
    case 'category': return `#/c/${encodeURIComponent(route.category)}${query([['sort', sort]])}`;
    case 'search': return `#/search${query([['q', route.q], ['c', route.category], ['sort', sort]])}`;
    default: return '#/';
  }
}

/** The catalogue request behind a category or search page: the service does the filtering. */
export function productsPath({ q = '', category = '' } = {}) {
  return `/api/products${query([['category', category], ['q', q]])}`;
}

/** The cart of the cart service ({productId, quantity}) with names, pictures and prices. */
export function cartLines(items, productsById) {
  return items.map(({ productId, quantity }) => {
    const product = productsById.get(productId);
    if (!product) {
      // no longer in the catalogue: shown by its number, without a price
      return { productId, quantity, known: false, name: productId, imageUrl: PLACEHOLDER, unitCents: 0, lineCents: 0, currency: 'EUR' };
    }
    return {
      productId, quantity, known: true, name: product.name, imageUrl: imagePath(product),
      unitCents: product.priceCents, lineCents: product.priceCents * quantity, currency: product.currency ?? 'EUR',
    };
  });
}

/** Number of items and the price of the products; `complete` is false when a line has no price. */
export function cartSummary(lines) {
  return {
    count: lines.reduce((n, l) => n + l.quantity, 0),
    subtotalCents: lines.reduce((n, l) => n + l.lineCents, 0),
    currency: lines.find((l) => l.known)?.currency ?? 'EUR',
    complete: lines.every((l) => l.known),
  };
}

/** The list of viewed products with `id` moved to the front. */
export function rememberViewed(list, id, max = VIEWED_MAX) {
  return [id, ...list.filter((other) => other !== id)].slice(0, max);
}

/** The list a browser stored, or an empty one when it holds something else. */
export function viewedFrom(stored) {
  try {
    const list = JSON.parse(stored ?? '[]');
    return Array.isArray(list) ? list.filter((id) => typeof id === 'string').slice(0, VIEWED_MAX) : [];
  } catch {
    return [];
  }
}

/** The title of the browser tab. */
export function pageTitle(route, product) {
  switch (route.view) {
    case 'product': return product ? `${product.name} | ShopSphere` : 'ShopSphere';
    case 'category': return `${categoryLabel(route.category)} | ShopSphere`;
    case 'search': return route.q ? `${route.q} | ShopSphere` : 'All products | ShopSphere';
    default: return 'ShopSphere';
  }
}
