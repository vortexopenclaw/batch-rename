// Public, read-only delivery of one release from this Worker's own static assets.
// scripts/stage-worker.py stages the published bytes. The app verifies authenticity itself.
const PREFIX = '/batch-rename';
const common = { 'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff' };
const fail = (text, status) => new Response(text, { status, headers: common });
export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (!['GET', 'HEAD'].includes(request.method)) return fail('Method not allowed', 405);
    if (url.search || ![`${PREFIX}/manifest.json`, `${PREFIX}/download`].includes(url.pathname)) return fail('Not found', 404);
    const asset = (name, method = 'GET') => env.ASSETS.fetch(new Request(`https://assets.local/${name}`, { method }));
    try {
      const stored = await asset('manifest.json');
      if (stored.status !== 200) return fail('Release unavailable', 503);
      const text = await stored.text();
      let manifest;
      try { manifest = JSON.parse(text); } catch { return fail('Invalid release', 503); }
      const match = typeof manifest?.assetKey === 'string' && /^batch-rename\/releases\/(batch-rename-[A-Za-z0-9_-]+\.zip)$/.exec(manifest.assetKey);
      if (!match || manifest.downloadURL !== `${url.origin}${PREFIX}/download`) return fail('Invalid release', 503);
      if (url.pathname.endsWith('/manifest.json')) return new Response(request.method === 'HEAD' ? null : text, { headers: { ...common, 'Content-Type': 'application/json' } });
      const archive = await asset(match[1], request.method);
      if (archive.status !== 200) return fail('Asset unavailable', 503);
      const headers = { ...common, 'Content-Type': 'application/zip', 'Content-Disposition': `attachment; filename="${match[1]}"` };
      const length = archive.headers.get('Content-Length');
      if (length && /^\d+$/.test(length)) headers['Content-Length'] = length;
      return new Response(request.method === 'HEAD' ? null : archive.body, { headers });
    } catch (error) {
      console.error('asset read failed', error);
      return fail('Release unavailable', 503);
    }
  }
};
