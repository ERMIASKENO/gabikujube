import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, readdir, readFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { writeCatalogImages } from '../catalog-media.mjs';

test('all catalogue images are emitted as JPEG files without a browser-side decoder', async () => {
  const output = await mkdtemp(join(tmpdir(), 'shop-images-'));
  try {
    await writeCatalogImages('catalog-media', output);
    const sources = await readdir('catalog-media');
    assert.deepEqual((await readdir(output)).sort(), sources.map((p) => p.slice(0, -4)).sort());
    for (const name of await readdir(output)) {
      const image = await readFile(join(output, name));
      assert.equal(image.readUInt16BE(0), 0xffd8, name);
      assert.equal(image.readUInt16BE(image.length - 2), 0xffd9, name);
    }
  } finally { await rm(output, { recursive: true, force: true }); }
});
