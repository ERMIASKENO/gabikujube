// Bundles + minifies the SPA and bakes the build version in at compile time.
// File names carry no fingerprint (nginx sets cache headers by path instead);
// index.html asks for the bundle with ?v=<version>, so a browser that kept the
// files of the previous release fetches the new ones.
import { build } from 'esbuild';
import { cp, mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import { writeCatalogImages } from './catalog-media.mjs';

const version = process.env.APP_VERSION ?? 'dev';

await rm('dist', { recursive: true, force: true });
await mkdir('dist/assets', { recursive: true });
await build({
  entryPoints: ['src/app.js', 'src/styles.css'],
  outdir: 'dist/assets',
  bundle: true,
  minify: true,
  sourcemap: false,
  target: ['es2022'],
  define: { __APP_VERSION__: JSON.stringify(version) },
});
// product pictures: the catalogue names them as /img/<file>.svg
await cp('src/img', 'dist/img', { recursive: true });
await writeCatalogImages('catalog-media', 'dist/img/catalog');
const page = await readFile('src/index.html', 'utf8');
await writeFile('dist/index.html', page.replaceAll('__ASSET_VERSION__', encodeURIComponent(version)));
console.log('built dist/');
