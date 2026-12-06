// Storefront SPA. All calls go to same-origin /api/*; the Istio Gateway
// (HTTPRoute) fans them out to the right microservice, so the browser never
// needs CORS or to know internal service names.
import { accountMessage, checkoutMessage, liveSession, needsSignIn, orderHeaders, sessionFromLogin } from './account.js';

// The cart belongs to this browser, signed in or not.
const userId = localStorage.getItem('uid') ?? crypto.randomUUID();
localStorage.setItem('uid', userId);

// The access token lives in memory only: it is gone when the page is closed
// or reloaded, and no script can read it from browser storage.
let session = null;
let checkoutAfterSignIn = false;

const $ = (id) => document.getElementById(id);
const money = (cents, cur = 'EUR') => new Intl.NumberFormat('en', { style: 'currency', currency: cur }).format(cents / 100);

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

async function renderProducts(q = '') {
  const products = await api(`/api/products${q ? `?q=${encodeURIComponent(q)}` : ''}`);
  $('products').replaceChildren(...products.map((p) => {
    const card = document.createElement('article');
    card.className = 'card';
    card.innerHTML = `<h3></h3><p class="desc"></p><p class="price"></p><button type="button">Add to cart</button>`;
    card.querySelector('h3').textContent = p.name;
    card.querySelector('.desc').textContent = p.description;
    card.querySelector('.price').textContent = money(p.priceCents, p.currency);
    card.querySelector('button').onclick = () => addToCart(p.id);
    return card;
  }));
}

async function renderCart() {
  const cart = await api(`/api/cart/${userId}`);
  $('cart-count').textContent = cart.items.reduce((n, i) => n + i.quantity, 0);
  $('cart-items').replaceChildren(...cart.items.map((i) => {
    const li = document.createElement('li');
    li.textContent = `${i.productId} × ${i.quantity}`;
    return li;
  }));
}

async function addToCart(productId) {
  await api(`/api/cart/${userId}/items`, { method: 'POST', body: JSON.stringify({ productId, quantity: 1 }) });
  await renderCart();
}

function renderAccount() {
  session = liveSession(session);
  $('account-button').textContent = session ? `Sign out (${session.email})` : 'Sign in';
}

function showAccount(message = '') {
  $('account').hidden = false;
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
  $('account').hidden = true;
  renderAccount();
  if (checkoutAfterSignIn) {
    checkoutAfterSignIn = false;
    await checkout();
  }
}

async function checkout() {
  $('cart').hidden = false;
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
    await renderCart();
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

let t;
$('search').addEventListener('input', (e) => { clearTimeout(t); t = setTimeout(() => renderProducts(e.target.value), 250); });
$('cart-button').addEventListener('click', () => { $('cart').hidden = !$('cart').hidden; });
$('checkout').addEventListener('click', checkout);
$('account-button').addEventListener('click', () => {
  if (liveSession(session)) {
    signOut();
  } else if ($('account').hidden) {
    showAccount();
  } else {
    $('account').hidden = true;
  }
});
$('account-form').addEventListener('submit', (e) => { e.preventDefault(); signIn(false); });
$('create-account').addEventListener('click', () => signIn(true));
$('build').textContent = __APP_VERSION__; // eslint-disable-line no-undef

renderAccount();
renderProducts().catch(console.error);
renderCart().catch(console.error);
