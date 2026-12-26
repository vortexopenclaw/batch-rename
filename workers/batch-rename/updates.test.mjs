import test from 'node:test';
import assert from 'node:assert/strict';
import worker from './updates.mjs';
// Synthetic release identity, independent of whichever release is current.
const ASSET = 'batch-rename-2_3_4-17-' + 'a'.repeat(64) + '.zip';
const origin = 'https://batch-rename-updates.vortexradar.workers.dev';
const manifest = { assetKey: 'batch-rename/releases/' + ASSET, downloadURL: origin + '/batch-rename/download', signature: 'fixture' };
const text = JSON.stringify(manifest) + '\n';
const assets = files => ({ ASSETS: { fetch: async request => {
 const name = new URL(request.url).pathname.slice(1);
 return name in files ? new Response(request.method === 'HEAD' ? null : files[name]) : new Response('missing', { status: 404 });
} } });
const get = (route, env, init) => worker.fetch(new Request(origin + '/batch-rename/' + route, init), env);
test('exact manifest and archive bytes are served without any network request', async () => {
 const original = globalThis.fetch;
 globalThis.fetch = async () => { throw new Error('unexpected network request'); };
 try {
  const env = assets({ 'manifest.json': text, [ASSET]: 'zip-bytes' });
  const response = await get('manifest.json', env);
  assert.equal(response.status, 200); assert.equal(await response.text(), text);
  assert.equal(response.headers.get('Content-Type'), 'application/json');
  const archive = await get('download', env);
  assert.equal(archive.status, 200); assert.equal(await archive.text(), 'zip-bytes');
  assert.equal(archive.headers.get('Cache-Control'), 'no-store');
  for (const route of ['manifest.json', 'download']) {
   const head = await get(route, env, { method: 'HEAD' });
   assert.equal(head.status, 200); assert.equal(await head.text(), '');
  }
 } finally { globalThis.fetch = original; }
});
test('malformed metadata is rejected on both routes', async () => {
 for (const bad of ['{broken', 'null', '[]', 'true', '42', '"release"', '{}', JSON.stringify({ ...manifest, assetKey: [manifest.assetKey] }), JSON.stringify({ ...manifest, assetKey: '../secret.zip' }), JSON.stringify({ ...manifest, downloadURL: null })])
  for (const route of ['manifest.json', 'download']) assert.equal((await get(route, assets({ 'manifest.json': bad, [ASSET]: 'zip' }))).status, 503, bad);
});
test('unsafe routes, queries and methods are rejected', async () => {
 const env = assets({ 'manifest.json': text, [ASSET]: 'zip' });
 for (const path of ['/other', '/manifest.json', '/' + ASSET, '/batch-rename/download?x=1']) assert.equal((await worker.fetch(new Request(origin + path), env)).status, 404, path);
 assert.equal((await get('download', env, { method: 'POST' })).status, 405);
});
test('missing assets and binding errors stay closed', async () => {
 assert.equal((await get('manifest.json', assets({}))).status, 503);
 assert.equal((await get('download', assets({ 'manifest.json': text }))).status, 503);
 assert.equal((await get('download', { ASSETS: { fetch: async () => { throw new Error('down'); } } })).status, 503);
});
