import type { Context, MiddlewareHandler } from 'hono';
import { getConnInfo } from '@hono/node-server/conninfo';
import { getCookie, setCookie } from 'hono/cookie';
import type { Child } from 'hono/jsx';
import { normalizeIp, randomToken, safeEqual } from '../util.ts';

export const Layout = (props: { title: string; children: Child }) => (
  <html lang='ja'>
    <head>
      <meta charset='utf-8' />
      <meta name='viewport' content='width=device-width, initial-scale=1' />
      <meta name='referrer' content='no-referrer' />
      <title>{props.title}</title>
      <link rel='stylesheet' href='/static/style.css' />
    </head>
    <body>
      <main>{props.children}</main>
    </body>
  </html>
);

/**
 * Security headers for every response. Pages carry one-time codes in their URL, so
 * no Referer may leave them (Google would otherwise see the code). form-action allows
 * Google because the sign-in form answers with a redirect there.
 */
export const securityHeaders =
  (opts: { hsts: boolean; formAction?: string }): MiddlewareHandler =>
  async (c, next) => {
    await next();
    const h = c.res.headers;
    h.set(
      'Content-Security-Policy',
      [
        "default-src 'none'",
        "script-src 'self'",
        "style-src 'self'",
        "img-src 'self'",
        "connect-src 'self'",
        `form-action 'self'${opts.formAction ? ` ${opts.formAction}` : ''}`,
        "frame-ancestors 'none'",
        "base-uri 'none'"
      ].join('; ')
    );
    h.set('Referrer-Policy', 'no-referrer');
    h.set('X-Content-Type-Options', 'nosniff');
    h.set('X-Frame-Options', 'DENY');
    h.set('Cross-Origin-Opener-Policy', 'same-origin');
    if (!h.has('Cache-Control')) h.set('Cache-Control', 'no-store');
    if (opts.hsts) h.set('Strict-Transport-Security', 'max-age=31536000');
  };

/**
 * Client address, IPv4 or IPv6 in canonical form (normalizeIp): the first
 * X-Forwarded-For entry when the peer is the trusted proxy (Caddy) and that entry is a
 * valid address, the peer otherwise. Caddy replaces any X-Forwarded-For the client
 * sent, so its first entry is the real client.
 */
export const clientIp = (c: Context, trustedProxy: string | null): string => {
  let raw = 'unknown';
  try {
    raw = getConnInfo(c).remote.address ?? 'unknown';
  } catch {
    // app.request() in tests has no socket
  }
  const peer = normalizeIp(raw) ?? 'unknown';
  if (trustedProxy && peer === normalizeIp(trustedProxy)) {
    const xff = c.req.header('x-forwarded-for')?.split(',')[0];
    const ip = xff ? normalizeIp(xff) : null;
    if (ip) return ip;
  }
  return peer;
};

/**
 * Same-origin check for state-changing requests: the Origin header must be the
 * expected origin; without Origin (old browsers), Sec-Fetch-Site must say same-origin.
 */
export const sameOrigin = (c: Context, expectedOrigin: string): boolean => {
  const origin = c.req.header('origin');
  if (origin !== undefined) return origin === expectedOrigin;
  return c.req.header('sec-fetch-site') === 'same-origin';
};

const CSRF_COOKIE = 'mca_csrf';

/** Double-submit token: a random cookie echoed in a form field or header. */
export const csrfToken = (c: Context, secure: boolean): string => {
  const existing = getCookie(c, CSRF_COOKIE, secure ? 'host' : undefined);
  if (existing && /^[A-Za-z0-9_-]{43}$/.test(existing)) return existing;
  const token = randomToken();
  setCookie(c, CSRF_COOKIE, token, {
    path: '/',
    httpOnly: true,
    secure,
    sameSite: 'Lax',
    ...(secure ? { prefix: 'host' as const } : {})
  });
  return token;
};

export const csrfValid = (c: Context, secure: boolean, provided: string | undefined | null): boolean => {
  const cookie = getCookie(c, CSRF_COOKIE, secure ? 'host' : undefined);
  return !!cookie && !!provided && safeEqual(cookie, provided);
};

export const fmtDate = (d: Date | null | undefined): string =>
  d ? new Date(d).toLocaleString('ja-JP', { timeZone: 'Asia/Tokyo', dateStyle: 'medium', timeStyle: 'short' }) : '—';
