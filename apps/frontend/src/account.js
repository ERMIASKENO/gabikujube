// Sign-in state and wording for the storefront. No DOM and no network in
// here, so `node --test` covers it without a browser.
//
// Why the shop needs it: the gateway lets anyone browse and fill a cart, but
// refuses /api/orders without an access token of the user service
// (RequestAuthentication shop-jwt + AuthorizationPolicy require-jwt-for-orders).
// A checkout without that token ends in "403".

// Stop using a token this long before the gateway stops accepting it.
export const EXPIRY_MARGIN_MS = 30_000;

/** Session from the answer of POST /api/users/login ({accessToken, expiresIn}). */
export function sessionFromLogin(email, login, now = Date.now()) {
  if (!login || typeof login.accessToken !== 'string' || login.accessToken === '') {
    throw new Error('the sign-in answer carries no access token');
  }
  const seconds = Number.isFinite(login.expiresIn) ? login.expiresIn : 900;
  return { email, token: login.accessToken, expiresAt: now + seconds * 1000 - EXPIRY_MARGIN_MS };
}

/** The session when it can still be used, otherwise null. */
export function liveSession(session, now = Date.now()) {
  return session && session.expiresAt > now ? session : null;
}

/** Headers of an order request: the token, and a key that makes a retry safe. */
export function orderHeaders(session, idempotencyKey) {
  return { authorization: `Bearer ${session.token}`, 'idempotency-key': idempotencyKey };
}

/** True when the gateway turned an order down because of the token. */
export function needsSignIn(error) {
  return error?.status === 401 || error?.status === 403;
}

/** What to tell the shopper when signing in or creating an account failed. */
export function accountMessage(error) {
  switch (error?.status) {
    case 401: return 'Wrong e-mail or password. New here? Choose "Create account".';
    case 409: return 'This e-mail already has an account. Choose "Sign in".';
    case 422: return 'Enter a valid e-mail and a password of at least 10 characters.';
    case 429: return 'Too many attempts. Wait a few minutes, then try again.';
    default: return `Sign-in failed: ${error?.message ?? 'unknown error'}`;
  }
}

/** What to tell the shopper when an order was not placed. */
export function checkoutMessage(error) {
  if (needsSignIn(error)) return 'Sign in to place your order.';
  const detail = error?.body?.error ?? error?.body?.detail;
  if (typeof detail === 'string' && detail !== '') return `Checkout failed: ${detail}`;
  return `Checkout failed: ${error?.message ?? 'unknown error'}`;
}
