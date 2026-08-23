/**
 * Same-origin proxy for the Storage.to control-plane API.
 *
 * Why this exists: storage.to's /api/* endpoints (init, parts,
 * complete-multipart, confirm, collection, ...) may not send
 * Access-Control-Allow-Origin for third-party domains — only for
 * storage.to's own web app. Calling them directly from a different
 * origin (e.g. your-app.pages.dev) then fails in the browser with a
 * CORS error, which surfaces as a generic "status 0 / network error".
 *
 * This function runs server-side (no browser CORS rules apply) and
 * simply forwards the request to storage.to, then relays the response
 * back to the browser from the SAME origin as the page — no CORS
 * involved at all.
 *
 * The actual file bytes are NOT proxied here: those go straight from
 * the browser to the presigned Cloudflare R2 URL returned by /init,
 * which is designed for direct browser PULL/PUT and is CORS-enabled.
 * Only the small JSON control-plane calls go through this proxy.
 *
 * Route: /api/* -> https://storage.to/api/*
 *
 * Optional: if you set the STORAGE_TO_API_KEY environment variable
 * (Cloudflare Pages > Settings > Environment variables), it is used
 * as a fallback Authorization header for requests that don't already
 * carry one from the client (e.g. if you want every visitor on your
 * site to upload under your own account instead of anonymously).
 * Leave it unset to keep uploads anonymous by default.
 */

const UPSTREAM_BASE = 'https://storage.to/api';

export async function onRequest(context) {
  const { request, params, env } = context;

  const path = Array.isArray(params.path) ? params.path.join('/') : (params.path || '');
  const incomingUrl = new URL(request.url);
  const upstreamUrl = `${UPSTREAM_BASE}/${path}${incomingUrl.search}`;

  // Forward safe headers only; don't forward Host/Origin/Cookie etc.
  const forwardHeaders = new Headers();
  const passthrough = ['content-type', 'authorization', 'x-visitor-token', 'x-owner-token'];
  for (const key of passthrough) {
    const value = request.headers.get(key);
    if (value) forwardHeaders.set(key, value);
  }
  // Fallback to server-held API key only if the client didn't supply one.
  if (!forwardHeaders.has('authorization') && env.STORAGE_TO_API_KEY) {
    forwardHeaders.set('authorization', `Bearer ${env.STORAGE_TO_API_KEY}`);
  }
  // Some upstream WAF/bot-protection layers block server-to-server requests
  // that lack a browser-like User-Agent/Accept, replying with an HTML
  // challenge page (403) instead of reaching the real API. Set both so the
  // request looks like a normal client call.
  if (!forwardHeaders.has('user-agent')) {
    forwardHeaders.set('user-agent', 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36');
  }
  if (!forwardHeaders.has('accept')) {
    forwardHeaders.set('accept', 'application/json');
  }

  const init = {
    method: request.method,
    headers: forwardHeaders,
  };
  if (!['GET', 'HEAD'].includes(request.method)) {
    init.body = await request.text();
  }

  let upstreamResponse;
  try {
    upstreamResponse = await fetch(upstreamUrl, init);
  } catch (err) {
    return new Response(JSON.stringify({ success: false, error: 'Không thể kết nối tới Storage.to.' }), {
      status: 502,
      headers: { 'content-type': 'application/json' },
    });
  }

  const responseBody = await upstreamResponse.text();
  const responseHeaders = new Headers();
  const contentType = upstreamResponse.headers.get('content-type');
  if (contentType) responseHeaders.set('content-type', contentType);

  return new Response(responseBody, {
    status: upstreamResponse.status,
    headers: responseHeaders,
  });
}
