// A stand-in for the browser: enough of the page for src/app.js to run, and a
// fetch that answers like the gateway does (orders need a token, everything
// else is open). One per test file: `node --test` runs each file on its own.

export const PRODUCTS = [
  { id: 'sku-1001', name: 'Trail Running Shoes', description: 'Lightweight shoes with grippy outsole', category: 'footwear', priceCents: 8999, currency: 'EUR', imageUrl: '/img/shoes.svg' },
  { id: 'sku-1002', name: 'Merino Hoodie', description: 'Warm, breathable, odour resistant', category: 'apparel', priceCents: 6999, currency: 'EUR', imageUrl: '/img/hoodie.svg' },
  { id: 'sku-1003', name: 'Insulated Bottle 750ml', description: 'Keeps drinks cold for 24h', category: 'accessories', priceCents: 2499, currency: 'EUR', imageUrl: '/img/bottle.svg' },
  { id: 'sku-1004', name: 'Daypack 22L', description: 'Water-resistant pack with laptop sleeve', category: 'bags', priceCents: 7499, currency: 'EUR', imageUrl: '/img/pack.svg' },
  { id: 'sku-1005', name: 'Headlamp 400lm', description: 'USB-C rechargeable headlamp', category: 'accessories', priceCents: 3999, currency: 'EUR', imageUrl: '/img/lamp.svg' },
  { id: 'sku-1006', name: 'Rain Shell Jacket', description: '3-layer waterproof shell', category: 'apparel', priceCents: 14999, currency: 'EUR', imageUrl: '/img/jacket.svg' },
];

const HIDDEN_AT_START = ['cart', 'account', 'backdrop', 'toast'];

export function browser({ hash = '', products = [], cart = [], stored = {} } = {}) {
  const calls = [];
  const elements = new Map();
  const listeners = new Map();
  const accounts = new Map();
  // what a test can change while the page runs
  // `hold` = { path, until }: the answer for that path waits for the promise
  const backend = { products, cart, recommendations: 'up', cartService: 'up', hold: null };
  const storage = new Map(Object.entries({ uid: 'browser-1', ...stored }));

  function element(id) {
    if (!elements.has(id)) {
      elements.set(id, {
        id, hidden: HIDDEN_AT_START.includes(id), disabled: false, textContent: '', innerHTML: '', value: '', dataset: {},
        addEventListener(type, fn) { listeners.set(`${id}:${type}`, fn); },
        reportValidity() { return true; },
        focus() { globalThis.document.activeElement = this; },
      });
    }
    return elements.get(id);
  }

  const answer = (status, body) => ({ ok: status >= 200 && status < 300, status, json: async () => body });

  // like a browser: the page hears about a new address a moment later
  const changed = () => queueMicrotask(() => listeners.get('window:hashchange')?.());
  const location = {
    current: hash,
    steps: 0, // addresses the Back button would walk through
    get hash() { return this.current; },
    set hash(value) { this.current = value; this.steps += 1; changed(); },
    replace(value) { this.current = value; changed(); },
  };

  globalThis.__APP_VERSION__ = 'test';
  globalThis.document = {
    title: '', activeElement: null, getElementById: element,
    addEventListener(type, fn) { listeners.set(`document:${type}`, fn); },
  };
  globalThis.window = { location, scrolls: 0, addEventListener(type, fn) { listeners.set(`window:${type}`, fn); }, scrollTo() { this.scrolls += 1; } };
  // defined, not assigned: newer Node versions ship a localStorage of their own
  Object.defineProperty(globalThis, 'localStorage', {
    value: { getItem: (key) => storage.get(key) ?? null, setItem: (key, value) => { storage.set(key, String(value)); } },
    configurable: true, writable: true,
  });
  globalThis.fetch = async (path, opts = {}) => {
    const body = opts.body ? JSON.parse(opts.body) : undefined;
    const method = opts.method ?? 'GET';
    calls.push({ path, method, headers: opts.headers, body });
    const url = new URL(path, 'https://shop.test');
    if (backend.hold?.path === path) await backend.hold.until;
    if (url.pathname === '/api/products') {
      const category = url.searchParams.get('category') ?? '';
      const q = (url.searchParams.get('q') ?? '').toLowerCase();
      return answer(200, backend.products.filter((p) => (category === '' || p.category === category)
        && (q === '' || `${p.name} ${p.description}`.toLowerCase().includes(q))));
    }
    if (url.pathname.startsWith('/api/products/')) {
      const product = backend.products.find((p) => p.id === decodeURIComponent(url.pathname.slice('/api/products/'.length)));
      return product ? answer(200, product) : answer(404, { error: 'product not found' });
    }
    if (url.pathname === '/api/recommendations') {
      if (backend.recommendations !== 'up') return answer(503, null);
      const id = url.searchParams.get('productId');
      const picks = backend.products.filter((p) => p.id !== id).map((p) => p.id).slice(0, Number(url.searchParams.get('limit') ?? 3));
      // one number the catalogue does not know: the page must leave it out
      return answer(200, { productId: id, recommendations: ['sku-gone', ...picks], source: 'catalog' });
    }
    if (url.pathname === '/api/cart/browser-1' && method === 'GET') return answer(200, { items: backend.cart });
    if (url.pathname === '/api/cart/browser-1' && method === 'DELETE') {
      if (backend.cartService !== 'up') return answer(500, { error: 'internal error' });
      backend.cart = [];
      return answer(204, null);
    }
    if (url.pathname === '/api/cart/browser-1/items' && method === 'POST') {
      if (backend.cartService !== 'up') return answer(500, { error: 'internal error' });
      const line = backend.cart.find((l) => l.productId === body.productId);
      if (line) line.quantity += body.quantity;
      else backend.cart.push({ productId: body.productId, quantity: body.quantity });
      return answer(201, { userId: 'browser-1', items: backend.cart });
    }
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
      backend.cart = [];
      return answer(201, { orderId: 'ord_1', status: 'paid', totalCents: 2599 });
    }
    return answer(404, null);
  };

  const settle = () => new Promise((resolve) => { setTimeout(resolve, 0); });
  const fire = async (id, type, event = {}) => {
    await listeners.get(`${id}:${type}`)({ preventDefault() {}, ...event });
    await settle();
  };
  /** A click on something inside `id` that carries data-action. */
  const press = (id, dataset) => fire(id, 'click', { target: { closest: () => ({ dataset }) } });
  const go = async (to) => { location.hash = to; await settle(); };
  const sent = (path, method) => calls.filter((c) => c.path === path && (method === undefined || c.method === method));

  return { backend, calls, element, fire, go, listeners, location, press, sent, settle, storage };
}
