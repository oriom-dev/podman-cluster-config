import { Hono } from 'hono';
import type { Config } from '../config.ts';
import type { Db } from '../db.ts';
import { authorize } from '../service.ts';
import { safeEqual } from '../util.ts';

/**
 * Internal port (never published, never behind Caddy): the authorization API for
 * Velocity on the `mc-whitelist` Podman network.
 *
 *   POST /v1/authorize
 *   Authorization: Bearer <authz-token>
 *   {"uuid": "...", "username": "...", "host": "mc.oriom.dev", "server": "oriom-lobby"}
 *
 * `server` is optional: send it when a player switches servers (portal, /server) so the
 * tenant's server list is enforced. The answer is always 200 with `allowed`; when it
 * is false, `message` is the text for the disconnect screen.
 */
export const internalApp = (db: Db, cfg: Config) => {
  const app = new Hono();

  app.get('/healthz', async (c) => {
    await db.query('SELECT 1');
    return c.text('ok');
  });

  app.post('/v1/authorize', async (c) => {
    const expected = cfg.secrets.authzToken;
    if (!expected) return c.json({ error: 'authz token is not configured' }, 503);
    const auth = c.req.header('authorization') ?? '';
    if (!auth.startsWith('Bearer ') || !safeEqual(auth.slice(7), expected)) {
      return c.json({ error: 'unauthorized' }, 401);
    }
    let body: Record<string, unknown>;
    try {
      body = (await c.req.json()) as Record<string, unknown>;
    } catch {
      return c.json({ error: 'body must be JSON' }, 400);
    }
    const s = (v: unknown) => (typeof v === 'string' ? v : '');
    const result = await authorize(db, cfg, {
      uuid: s(body.uuid),
      username: s(body.username),
      host: s(body.host),
      server: typeof body.server === 'string' ? body.server : undefined
    });
    return c.json(result);
  });

  app.notFound((c) => c.json({ error: 'not found' }, 404));
  app.onError((e, c) => {
    console.error('[mc-auth] authorize failed', e);
    return c.json({ error: 'internal error' }, 500);
  });
  return app;
};
