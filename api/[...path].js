/**
 * Vercel serverless equivalent of functions/api/[[path]].js.
 *
 * Why this file exists (in addition to the Cloudflare Pages version):
 * storage.to runs behind Cloudflare's own bot-protection/WAF. A proxy
 * hosted on Cloudflare Pages/Workers calling storage.to's API gets
 * blocked by that WAF — the request is recognizable as
 * Cloudflare-infrastructure-to-Cloudflare-infrastructure traffic and
 * comes back as an HTML "Attention Required! | Cloudflare — Sorry,
 * you have been blocked" page (403), no matter what headers
 * (User-Agent etc.) the Worker sends. This is a fingerprinting issue
 * at the network/TLS level, not something fixable in application code
 * running on Cloudflare's own edge.
 *
 * Running the exact same proxy logic on Vercel's serverless
 * infrastructure instead avoids that fingerprint entirely, since the
 * traffic no longer originates from Cloudflare's network.
 *
 * Route: /api/* -> https://storage.to/api/*
 * Same behavior as the Cloudflare version: only the small JSON
 * control-plane calls go through here. File bytes still go straight
 * from the browser to the presigned R2 URL.
 *
 * Deploy: put this repo on Vercel as-is (this file already follows
 * Vercel's `api/[...path].js` catch-all convention — no config
 * needed). CONFIG.API_BASE_URL in app.js stays '/api', unchanged.
 *
 * Optional: set STORAGE_TO_API_KEY in Vercel > Project > Settings >
 * Environment Variables if you want every visitor to upload under
 * your own account instead of anonymously.
 */

const UPSTREAM_BASE = 'https://storage.to/api';

module.exports = async function handler(req, res) {
  const pathParts = Array.isArray(req.query.path) ? req.query.path : [req.query.path].filter(Boolean);
  const path = pathParts.join('/');

  // Preserve any query string beyond the catch-all `path` param.
  const url = new URL(req.url, 'http://placeholder');
  url.searchParams.delete('path');
  const search = url.searchParams.toString();
  const upstreamUrl = `${UPSTREAM_BASE}/${path}${search ? `?${search}` : ''}`;

  // Forward safe headers only; don't forward Host/Origin/Cookie etc.
  const forwardHeaders = {};
  const passthrough = ['content-type', 'authorization', 'x-visitor-token', 'x-owner-token'];
  for (const key of passthrough) {
    const value = req.headers[key];
    if (value) forwardHeaders[key] = value;
  }
  if (!forwardHeaders.authorization && process.env.STORAGE_TO_API_KEY) {
    forwardHeaders.authorization = `Bearer ${process.env.STORAGE_TO_API_KEY}`;
  }
  // Look like a normal browser/client request, not a serverless probe.
  if (!forwardHeaders['user-agent']) {
    forwardHeaders['user-agent'] = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36';
  }
  if (!forwardHeaders.accept) {
    forwardHeaders.accept = 'application/json';
  }

  const init = { method: req.method, headers: forwardHeaders };
  if (!['GET', 'HEAD'].includes(req.method)) {
    // Vercel's Node runtime gives a parsed body for JSON content-type;
    // re-serialize it to forward as raw JSON text.
    init.body = typeof req.body === 'string' ? req.body : JSON.stringify(req.body || {});
  }

  let upstreamResponse;
  try {
    upstreamResponse = await fetch(upstreamUrl, init);
  } catch (err) {
    res.status(502).json({ success: false, error: 'Không thể kết nối tới Storage.to.' });
    return;
  }

  const bodyText = await upstreamResponse.text();
  const contentType = upstreamResponse.headers.get('content-type');
  if (contentType) res.setHeader('content-type', contentType);
  res.status(upstreamResponse.status).send(bodyText);
}
