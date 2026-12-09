// Storefront SPA. All calls go to same-origin /api/*; the Istio Gateway
// (HTTPRoute) fans them out to the right microservice, so the browser never
// needs CORS or to know internal service names.
//
// This file is the part that touches the page and the network. What a page
// shows is in views.js, what an address means and what a cart costs is in
// shop.js, the sign-in rules are in account.js.
import { accountMessage, checkoutMessage, liveSession, needsSignIn, orderHeaders, sessionFromLogin } from './account.js';
import {
  DEPARTMENTS, PLACEHOLDER, cartLines, cartSummary, categoriesOf, inDepartment, money, pageTitle, parseRoute, productsPath, rememberViewed,
  routeHref, sortProducts, viewedFrom,
} from './shop.js';
import {
  cartView, categoryNav, categoryOptions, departmentNav, errorView, homeView, loadingView, notFoundView, productView, resultsView, shelf,
} from './views.js';

// The cart belongs to this browser, signed in or not.
const userId = localStorage.getItem('uid') ?? crypto.randomUUID();
localStorage.setItem('uid', userId);

// The access token lives in memory only: it is gone when the page is closed
// or reloaded, and no script can read it from browser storage.
let session = null;
let checkoutAfterSignIn = false;

// The whole catalogue, loaded once: the header, the home page and the cart
// (which stores product numbers only) take names, pictures and prices from it.
const shop = { products: [], byId: new Map(), categories: [], cart: [] };

const RELATED = 4; // products on a "you may also like" shelf

const $ = (id) => document.getElementById(id);
const show = (id, markup) => { $(id).innerHTML = String(markup); };

async function api(path, { headers = {}, ...opts } = {}) {
  const res = await fetch(path, { ...opts, headers: { 'content-type': 'application/json', ...headers } });
  if (!res.ok) {
    const error = new Error(`${path} -> ${res.status}`);
    error.status = res.status;
    error.body = await res.json().catch(() => null);
    throw error;
  }
  return res.status === 204 ? null : res.json();
}

// ---------------------------------------------------------------- catalogue

async function loadCatalogue() {
  shop.products = await api('/api/products');
  shop.byId = new Map(shop.products.map((p) => [p.id, p]));
  shop.categories = categoriesOf(shop.products);
}

/** Products the recommendation service names for one product; none when it does not answer. */
async function related(productId) {
  try {
    const answer = await api(`/api/recommendations?productId=${encodeURIComponent(productId)}&limit=${RELATED}`);
    return answer.recommendations.map((id) => shop.byId.get(id)).filter(Boolean);
  } catch {
    return []; // a shelf less, never a broken page
  }
}

const viewed = () => viewedFrom(localStorage.getItem('viewed'));

// -------------------------------------------------------------------- pages

let turn = 0; // the latest address wins: a slow answer for an earlier one is dropped
let shownPage = '';
let typedHash; // an address written by the input itself must not move its caret

async function showRoute() {
  const route = parseRoute(window.location.hash);
  const mine = ++turn;
  const current = () => mine === turn;

  const scope = route.from ?? route;
  const categories = scope.department ? categoriesOf(inDepartment(shop.products, scope.department)) : shop.categories;
  show('departments', departmentNav(scope.department));
  show('categories', categoryNav(categories, scope.category, scope));
  show('search-category', categoryOptions(categories, scope.category));
  $('search').placeholder = scope.department ? `Search in ${DEPARTMENTS[scope.department]}` : 'Search ShopSphere';
  $('search-label').textContent = scope.department ? `Search products in ${DEPARTMENTS[scope.department]}` : 'Search products';
  if (typedHash !== window.location.hash || document.activeElement !== $('search')) $('search').value = scope.q ?? '';
  typedHash = undefined;

  // a new page starts at its top; typing in the search box stays where it is
  const page = `${route.view}/${scope.department ?? ''}/${route.id ?? route.category ?? ''}`;
  if (page !== shownPage) window.scrollTo(0, 0);
  shownPage = page;

  try {
    if (route.view === 'home') {
      document.title = pageTitle(route);
      show('view', homeView(shop));
      const history = viewed().map((id) => shop.byId.get(id)).filter(Boolean);
      show('recent', shelf('Recently viewed', history));
      if (history.length > 0) {
        const picks = await related(history[0].id);
        if (current()) show('for-you', shelf(`Because you viewed ${history[0].name}`, picks));
      }
    } else if (route.view === 'category' || route.view === 'search' || route.view === 'department') {
      document.title = pageTitle(route);
      if (route.department) show('view', loadingView());
      const products = await api(productsPath(route));
      if (!current()) return;
      const matches = route.department ? inDepartment(products, route.department) : products;
      show('view', resultsView({ route, products: sortProducts(matches, route.sort), categories }));
    } else if (route.view === 'product') {
      const product = shop.byId.get(route.id) ?? await api(`/api/products/${encodeURIComponent(route.id)}`);
      if (!current()) return;
      document.title = pageTitle(route, product);
      show('view', productView(product, route.from));
      localStorage.setItem('viewed', JSON.stringify(rememberViewed(viewed(), product.id)));
      const picks = await related(product.id);
      if (current()) show('related', shelf('You may also like', picks));
    } else {
      document.title = pageTitle(route);
      show('view', notFoundView());
    }
  } catch (e) {
    if (!current()) return;
    if (e.status === 404) {
      show('view', notFoundView());
    } else {
      console.error(e);
      show('view', errorView());
    }
  }
}

function navigate(route, { replace = false } = {}) {
  const hash = routeHref(route);
  if (hash === (window.location.hash || '#/')) return showRoute();
  // both raise "hashchange", which shows the page
  if (replace) window.location.replace(hash);
  else window.location.hash = hash;
  return undefined;
}

function search({ typing = false } = {}) {
  const q = $('search').value.trim();
  const category = $('search-category').value;
  const current = parseRoute(window.location.hash);
  const scope = current.from ?? current;
  let route = { view: 'home' };
  if (scope.department) route = { ...scope, q, category };
  else if (q) route = { view: 'search', q, category };
  else if (category) route = { view: 'category', category };
  if (typing) typedHash = routeHref(route);
  // Entering a search adds a Back step; further keystrokes replace that step.
  navigate(route, { replace: typing && (current.view === 'search' || (current.view === 'department' && !!current.q)) });
}

async function start() {
  show('view', loadingView());
  try {
    await loadCatalogue();
  } catch (e) {
    console.error(e);
    show('view', errorView());
    return;
  }
  renderCart(); // the names and prices of its lines are known now
  await showRoute();
}

// --------------------------------------------------------------------- cart

let toastTimer;

function toast(message) {
  $('toast').textContent = message;
  $('toast').hidden = false;
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => { $('toast').hidden = true; }, 3000);
  toastTimer.unref?.(); // Node only: a waiting toast must not keep a test run alive
}

function renderCart() {
  const lines = cartLines(shop.cart, shop.byId);
  const { count } = cartSummary(lines);
  $('cart-count').textContent = count;
  show('cart-items', cartView(lines));
  $('checkout').disabled = count === 0;
  $('empty-cart').hidden = count === 0;
}

async function loadCart() {
  shop.cart = (await api(`/api/cart/${userId}`)).items;
  renderCart();
}

async function addToCart(productId, quantity = 1) {
  try {
    const cart = await api(`/api/cart/${userId}/items`, { method: 'POST', body: JSON.stringify({ productId, quantity }) });
    shop.cart = cart.items;
    renderCart();
    toast(`Added to cart: ${shop.byId.get(productId)?.name ?? productId}`);
  } catch (e) {
    console.error(e);
    toast('The cart did not answer. Nothing was added: try again.');
  }
}

async function emptyCart() {
  try {
    await api(`/api/cart/${userId}`, { method: 'DELETE' });
    shop.cart = [];
    renderCart();
    $('checkout-result').textContent = '';
  } catch (e) {
    console.error(e);
    toast('The cart did not answer. Nothing was removed: try again.');
  }
}

// ------------------------------------------------------------------- panels

function syncBackdrop() {
  $('backdrop').hidden = $('cart').hidden && $('account').hidden;
}

function openCart() {
  $('cart').hidden = false;
  syncBackdrop();
}

function closeCart() {
  $('cart').hidden = true;
  syncBackdrop();
}

function closeAccount() {
  $('account').hidden = true;
  syncBackdrop();
}

/** Close what is on top: the account form first, then the cart. */
function closeTop() {
  if (!$('account').hidden) closeAccount();
  else if (!$('cart').hidden) closeCart();
}

// ------------------------------------------------------------------ account

function renderAccount() {
  session = liveSession(session);
  $('account-button').textContent = session ? `Sign out (${session.email})` : 'Sign in';
}

function showAccount(message = '') {
  $('account').hidden = false;
  syncBackdrop();
  $('account-result').textContent = message;
  $('email').focus();
}

function signOut() {
  session = null;
  checkoutAfterSignIn = false;
  renderAccount();
}

async function signIn(createAccount) {
  const form = $('account-form');
  if (!form.reportValidity()) return;
  const email = $('email').value.trim();
  const password = $('password').value;
  $('account-result').textContent = createAccount ? 'Creating your account…' : 'Signing in…';
  try {
    if (createAccount) {
      await api('/api/users/register', { method: 'POST', body: JSON.stringify({ email, password, name: $('name').value.trim() || email }) });
    }
    const login = await api('/api/users/login', { method: 'POST', body: JSON.stringify({ email, password }) });
    session = sessionFromLogin(email, login);
  } catch (e) {
    $('account-result').textContent = accountMessage(e);
    return;
  }
  $('password').value = '';
  $('account-result').textContent = '';
  closeAccount();
  renderAccount();
  if (checkoutAfterSignIn) {
    checkoutAfterSignIn = false;
    await checkout();
  }
}

async function checkout() {
  openCart();
  renderAccount();
  if (!session) {
    // The gateway refuses orders without a token: ask before sending one.
    checkoutAfterSignIn = true;
    $('checkout-result').textContent = 'Sign in to place your order.';
    showAccount('Sign in, or create an account, to place your order.');
    return;
  }
  $('checkout-result').textContent = 'Placing order…';
  try {
    const order = await api('/api/orders', {
      method: 'POST',
      headers: orderHeaders(session, crypto.randomUUID()),
      body: JSON.stringify({ userId, country: 'PL', cardToken: 'tok_visa' }),
    });
    $('checkout-result').textContent = `Order ${order.orderId}: ${order.status} (total ${money(order.totalCents)})`;
    await loadCart();
  } catch (e) {
    $('checkout-result').textContent = checkoutMessage(e);
    if (needsSignIn(e)) {
      // the token ran out or is no longer accepted: start over
      signOut();
      checkoutAfterSignIn = true;
      showAccount('Your sign-in is no longer valid. Sign in again to place your order.');
    }
  }
}

// ------------------------------------------------------------------- events

// Products, shelves and cart lines are redrawn all the time, so their buttons
// carry data-action and one listener per region does the work.
function onAction(e) {
  const el = e.target.closest?.('[data-action]');
  if (!el) return undefined;
  switch (el.dataset.action) {
    case 'add': {
      const box = el.dataset.quantityFrom ? $(el.dataset.quantityFrom) : null;
      const quantity = Number.parseInt(box?.value ?? '1', 10);
      return addToCart(el.dataset.id, Number.isInteger(quantity) && quantity >= 1 && quantity <= 99 ? quantity : 1);
    }
    case 'open-cart': return openCart();
    case 'reload': return start();
    default: return undefined;
  }
}

function onChange(e) {
  if (e.target.dataset?.action !== 'sort') return;
  const route = parseRoute(window.location.hash);
  if (route.view === 'category' || route.view === 'search' || route.view === 'department') navigate({ ...route, sort: e.target.value });
}

let typing;
$('view').addEventListener('click', onAction);
$('view').addEventListener('change', onChange);
$('cart-items').addEventListener('click', onAction);
$('search-form').addEventListener('submit', (e) => { e.preventDefault(); clearTimeout(typing); search(); });
$('search').addEventListener('input', () => { clearTimeout(typing); typing = setTimeout(() => search({ typing: true }), 250); });
$('search-category').addEventListener('change', () => search());
$('cart-button').addEventListener('click', () => { if ($('cart').hidden) openCart(); else closeCart(); });
$('cart-close').addEventListener('click', closeCart);
$('empty-cart').addEventListener('click', emptyCart);
$('checkout').addEventListener('click', checkout);
$('account-button').addEventListener('click', () => {
  if (liveSession(session)) {
    signOut();
  } else if ($('account').hidden) {
    showAccount();
  } else {
    closeAccount();
  }
});
$('account-close').addEventListener('click', closeAccount);
$('account-form').addEventListener('submit', (e) => { e.preventDefault(); signIn(false); });
$('create-account').addEventListener('click', () => signIn(true));
$('backdrop').addEventListener('click', closeTop);
$('skip').addEventListener('click', (e) => { e.preventDefault(); $('view').focus(); });
$('to-top').addEventListener('click', () => window.scrollTo(0, 0));
document.addEventListener('keydown', (e) => { if (e.key === 'Escape') closeTop(); });
// A picture that does not load is replaced once. "error" does not bubble, so
// this listens on the way down (capture).
document.addEventListener('error', (e) => {
  const img = e.target;
  if (img?.tagName === 'IMG' && !img.dataset.fallback) {
    img.dataset.fallback = 'true';
    img.src = PLACEHOLDER;
  }
}, true);
window.addEventListener('hashchange', () => { clearTimeout(typing); return showRoute(); });
$('build').textContent = __APP_VERSION__; // eslint-disable-line no-undef

renderAccount();
renderCart();
start().catch(console.error);
loadCart().catch(console.error);
