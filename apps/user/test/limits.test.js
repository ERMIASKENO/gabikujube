import { test } from 'node:test';
import assert from 'node:assert/strict';
import { LIMITS, limitsFromEnv } from '../src/limits.js';

test('without settings the limits are five attempts per account in fifteen minutes and 120 requests per caller a minute', () => {
  assert.deepEqual(limitsFromEnv({}), {
    signInAttempts: 5, signInWindowMs: 900_000, callerRequests: 120, callerWindowMs: 60_000, proxyHops: 1,
  });
  assert.deepEqual(limitsFromEnv({ SIGN_IN_ATTEMPTS: '' }), { ...LIMITS }, 'an empty setting is no setting');
});

test('an environment replaces single limits', () => {
  const limits = limitsFromEnv({
    SIGN_IN_ATTEMPTS: '10', SIGN_IN_WINDOW_MINUTES: '5', CALLER_REQUESTS_PER_MINUTE: '600', TRUSTED_PROXY_HOPS: '2',
  });
  assert.deepEqual(limits, {
    signInAttempts: 10, signInWindowMs: 300_000, callerRequests: 600, callerWindowMs: 60_000, proxyHops: 2,
  });
  assert.equal(limitsFromEnv({ TRUSTED_PROXY_HOPS: '0' }).proxyHops, 0, 'no proxy in front (local run)');
  assert.equal(LIMITS.signInAttempts, 5, 'the defaults themselves do not change');
});

test('a setting that is not a usable number stops the start and names itself', () => {
  for (const [name, value] of [
    ['SIGN_IN_ATTEMPTS', '0'], ['SIGN_IN_ATTEMPTS', 'five'], ['SIGN_IN_WINDOW_MINUTES', '1.5'],
    ['CALLER_REQUESTS_PER_MINUTE', '-1'], ['TRUSTED_PROXY_HOPS', 'true'],
  ]) {
    assert.throws(() => limitsFromEnv({ [name]: value }), new RegExp(`^Error: ${name} must be a whole number of at least \\d, got "${value}"$`));
  }
});
