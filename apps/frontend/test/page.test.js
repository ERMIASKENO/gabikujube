// The files nginx serves as they are: the page shell and the pictures.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFile, readdir } from 'node:fs/promises';
import { PLACEHOLDER } from '../src/shop.js';
import { PRODUCTS } from './browser.js';

const page = await readFile('src/index.html', 'utf8');
const script = await readFile('src/app.js', 'utf8');
const pictures = await readdir('src/img');

test('the page loads one script and one style sheet, both from this shop', () => {
  assert.deepEqual(page.match(/<script[^>]*>/gi), ['<script type="module" src="/assets/app.js?v=__ASSET_VERSION__">']);
  assert.match(page, /<link rel="stylesheet" href="\/assets\/styles\.css\?v=__ASSET_VERSION__" \/>/);
  assert.ok(!/<style/i.test(page));
  assert.ok(!/\sstyle\s*=/i.test(page), 'inline styles are refused by the content policy');
  assert.ok(!/\son[a-z]+\s*=/i.test(page), 'inline handlers are refused by the content policy');
  assert.ok(!/https?:\/\//.test(page), 'nothing is loaded from another site');
});

test('every element the script reaches for by name is on the page or drawn by a view', async () => {
  const views = await readFile('src/views.js', 'utf8');
  const wanted = new Set([...script.matchAll(/\$\('([a-z-]+)'\)/g)].map((m) => m[1]));
  wanted.add('quantity'); // reached through data-quantity-from
  assert.ok(wanted.size > 20);
  for (const id of wanted) {
    assert.ok(page.includes(`id="${id}"`) || views.includes(`id="${id}"`), `no element with id="${id}"`);
  }
  const ids = [...page.matchAll(/\sid="([^"]+)"/g)].map((m) => m[1]);
  assert.equal(new Set(ids).size, ids.length, 'an id is used once');
});

test('the pictures the page and the catalogue name are shipped', () => {
  const named = [PLACEHOLDER, '/img/hero.svg', '/img/favicon.svg', ...PRODUCTS.map((p) => p.imageUrl)];
  for (const path of named) assert.ok(pictures.includes(path.slice('/img/'.length)), path);
});

test('pictures are plain drawings: no script, no styles, nothing from elsewhere', async () => {
  for (const name of pictures) {
    const svg = await readFile(`src/img/${name}`, 'utf8');
    assert.match(svg, /^<svg xmlns="http:\/\/www\.w3\.org\/2000\/svg" viewBox="0 0 \d+ \d+">/, name);
    assert.ok(!/<script|<style|\sstyle\s*=|\son[a-z]+\s*=|href\s*=|url\(/i.test(svg), name);
  }
});
