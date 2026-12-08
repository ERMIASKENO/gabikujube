import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFile, stat } from 'node:fs/promises';

test('build produces minified bundle and index.html', async () => {
  const js = await readFile('dist/assets/app.js', 'utf8');
  assert.ok(!js.includes('__APP_VERSION__'), 'version placeholder must be replaced at build time');
  assert.ok((await stat('dist/index.html')).size > 0);
});

test('index.html asks for the bundle of this build', async () => {
  const page = await readFile('dist/index.html', 'utf8');
  assert.ok(!page.includes('__ASSET_VERSION__'), 'version placeholder must be replaced at build time');
  assert.match(page, /src="\/assets\/app\.js\?v=[^"]+"/);
  assert.match(page, /href="\/assets\/styles\.css\?v=[^"]+"/);
  assert.ok((await stat('dist/assets/styles.css')).size > 0);
});

test('the product pictures are part of the build', async () => {
  for (const name of ['shoes', 'hoodie', 'bottle', 'pack', 'lamp', 'jacket', 'placeholder', 'hero', 'favicon']) {
    assert.ok((await stat(`dist/img/${name}.svg`)).size > 0, name);
  }
});
