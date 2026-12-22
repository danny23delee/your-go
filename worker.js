// Your Go: video storage. Paste into a Cloudflare Worker.
// Bindings needed (Worker > Settings):
//   BUCKET          R2 bucket binding
//   SUPABASE_URL    https://xxxx.supabase.co
//   SUPABASE_KEY    the publishable (anon) key
//   ALLOWED_ORIGIN  https://yourname.github.io   (no path, no trailing slash)
//   SIGNING_SECRET  any long random string, added as a Secret

const MAX_BYTES = 95 * 1024 * 1024; // Cloudflare's free plan rejects bodies over 100 MB
const LINK_SECONDS = 6 * 60 * 60;
const enc = new TextEncoder();

export default {
  async fetch(request, env) {
    const cors = {
      'Access-Control-Allow-Origin': env.ALLOWED_ORIGIN,
      'Access-Control-Allow-Methods': 'GET, POST, PUT, DELETE, OPTIONS',
      'Access-Control-Allow-Headers': 'Authorization, Content-Type',
      'Access-Control-Max-Age': '86400',
      Vary: 'Origin',
    };
    const reply = (body, status = 200) => Response.json(body, { status, headers: cors });
    if (request.method === 'OPTIONS') return new Response(null, { status: 204, headers: cors });

    try {
      const url = new URL(request.url);
      const [, route, ...rest] = url.pathname.split('/');

      if (request.method === 'GET' && route === 'v') return await play(request, env, url, rest.join('/'));

      const auth = request.headers.get('Authorization');
      if (!auth) return reply({ error: 'Not signed in' }, 401);

      if (request.method === 'PUT' && route === 'upload') {
        const size = Number(request.headers.get('Content-Length'));
        const type = (request.headers.get('Content-Type') || '').split(';')[0];
        if (!size) return reply({ error: 'Empty clip' }, 400);
        if (size > MAX_BYTES) return reply({ error: 'That clip is over 95 MB' }, 413);
        if (!type.startsWith('video/')) return reply({ error: 'That is not a video' }, 415);
        const prefix = await db(env, auth, 'rpc/upload_prefix', { method: 'POST', body: JSON.stringify({ g: rest[0] }) });
        const key = `${prefix}/${crypto.randomUUID()}`;
        await env.BUCKET.put(key, request.body, { httpMetadata: { contentType: type } });
        return reply({ key });
      }

      // Supabase only returns the clips this person is allowed to see.
      if (request.method === 'POST' && route === 'links') {
        const { group, day } = await request.json();
        const q = new URLSearchParams({ select: 'id,key,seconds', group_id: `eq.${group}`, day: `eq.${day}`, order: 'created_at' });
        const clips = await db(env, auth, `clips?${q}`);
        const exp = Math.floor(Date.now() / 1000) + LINK_SECONDS;
        return reply(await Promise.all(clips.map(async (c) => ({
          id: c.id,
          seconds: Number(c.seconds),
          url: `${url.origin}/v/${c.key}?exp=${exp}&sig=${await sign(env, c.key, exp)}`,
        }))));
      }

      if (request.method === 'DELETE' && route === 'clip') {
        const gone = await db(env, auth, `clips?${new URLSearchParams({ id: `eq.${rest[0]}`, select: 'key' })}`, {
          method: 'DELETE', headers: { Prefer: 'return=representation' },
        });
        if (!gone.length) return reply({ error: 'That is not your clip' }, 403);
        await env.BUCKET.delete(gone.map((c) => c.key));
        return reply({ ok: true });
      }

      return reply({ error: 'Not found' }, 404);
    } catch (e) {
      return reply({ error: e.message || 'Something went wrong' }, e.status || 500);
    }
  },
};

async function db(env, auth, path, init = {}) {
  const res = await fetch(`${env.SUPABASE_URL}/rest/v1/${path}`, {
    ...init,
    headers: { apikey: env.SUPABASE_KEY, Authorization: auth, 'Content-Type': 'application/json', ...init.headers },
  });
  const body = await res.json().catch(() => null);
  if (!res.ok) throw Object.assign(new Error(body?.message || 'Database error'), { status: res.status });
  return body;
}

const hmacKey = (env) =>
  crypto.subtle.importKey('raw', enc.encode(env.SIGNING_SECRET), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign', 'verify']);

async function sign(env, key, exp) {
  const mac = await crypto.subtle.sign('HMAC', await hmacKey(env), enc.encode(`${key}|${exp}`));
  return [...new Uint8Array(mac)].map((b) => b.toString(16).padStart(2, '0')).join('');
}

async function play(request, env, url, key) {
  const exp = Number(url.searchParams.get('exp'));
  const sig = url.searchParams.get('sig') || '';
  const bytes = new Uint8Array((sig.match(/../g) || []).map((h) => parseInt(h, 16)));
  const ok = exp > Date.now() / 1000 &&
    (await crypto.subtle.verify('HMAC', await hmacKey(env), bytes, enc.encode(`${key}|${exp}`)));
  if (!ok) return new Response('Link expired', { status: 403 });

  const headers = new Headers({ 'Accept-Ranges': 'bytes', 'Cache-Control': 'private, max-age=21600' });

  // iPhones only play video from servers that answer byte-range requests.
  const m = /^bytes=(\d*)-(\d*)$/.exec(request.headers.get('Range') || '');
  if (m && (m[1] || m[2])) {
    const head = await env.BUCKET.head(key);
    if (!head) return new Response('Not found', { status: 404 });
    const start = m[1] ? Number(m[1]) : Math.max(0, head.size - Number(m[2]));
    const end = m[1] && m[2] ? Math.min(Number(m[2]), head.size - 1) : head.size - 1;
    if (start > end) return new Response(null, { status: 416, headers: { 'Content-Range': `bytes */${head.size}` } });
    const part = await env.BUCKET.get(key, { range: { offset: start, length: end - start + 1 } });
    if (!part) return new Response('Not found', { status: 404 });
    headers.set('Content-Type', head.httpMetadata?.contentType || 'video/mp4');
    headers.set('Content-Range', `bytes ${start}-${end}/${head.size}`);
    headers.set('Content-Length', String(end - start + 1));
    return new Response(part.body, { status: 206, headers });
  }

  const obj = await env.BUCKET.get(key);
  if (!obj) return new Response('Not found', { status: 404 });
  headers.set('Content-Type', obj.httpMetadata?.contentType || 'video/mp4');
  headers.set('Content-Length', String(obj.size));
  return new Response(obj.body, { headers });
}
