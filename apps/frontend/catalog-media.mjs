// The demo catalogue reuses the JPEG payloads from the approved design previews.
// Keep them inside the frontend's Docker build context. Serve normal same-origin
// JPEG files; no embedded image data in the JS, HTML, or catalogue response.
import { mkdir, readFile, readdir, writeFile } from 'node:fs/promises';
import { join } from 'node:path';

export async function writeCatalogImages(source, target) {
  await mkdir(target, { recursive: true });
  const names = (await readdir(source)).sort();
  if (!names.length) throw new Error('Empty catalogue image collection');
  for (const name of names) {
    if (!/^[a-z0-9]+(?:-[a-z0-9]+)*\.jpg\.b64$/.test(name)) throw new Error(`Unexpected catalogue asset: ${name}`);
    const encoded = (await readFile(join(source, name), 'ascii')).trim();
    const jpeg = Buffer.from(encoded, 'base64');
    if (jpeg.length < 4 || jpeg.toString('base64') !== encoded || jpeg.readUInt16BE(0) !== 0xffd8 || jpeg.readUInt16BE(jpeg.length - 2) !== 0xffd9) {
      throw new Error(`Invalid catalogue JPEG: ${name}`);
    }
    await writeFile(join(target, name.slice(0, -4)), jpeg);
  }
}
