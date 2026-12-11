import { serve, type ServerType } from '@hono/node-server';
import { readFileSync } from 'node:fs';
import { loadConfig } from './config.ts';
import { createPool, migrate, sweep } from './db.ts';
import { adminApp, STYLE } from './web/admin.tsx';
import { internalApp } from './web/internal.ts';
import { publicApp } from './web/public.tsx';

const root = new URL('../', import.meta.url);
const read = (rel: string) => readFileSync(new URL(rel, root), 'utf8');

const main = async () => {
  const cfg = loadConfig();
  const db = createPool(cfg.dbUrl);
  await migrate(db);

  const statics = {
    'style.css': { type: 'text/css; charset=utf-8', body: STYLE },
    'app.js': { type: 'text/javascript; charset=utf-8', body: read('static/app.js') },
    'webauthn.js': {
      type: 'text/javascript; charset=utf-8',
      body: read('node_modules/@simplewebauthn/browser/dist/bundle/index.umd.min.js')
    }
  };

  const servers: ServerType[] = [
    serve({ fetch: publicApp({ db, cfg, statics }).fetch, port: cfg.ports.public, hostname: '0.0.0.0' }),
    serve({ fetch: internalApp(db, cfg).fetch, port: cfg.ports.internal, hostname: '0.0.0.0' }),
    serve({ fetch: adminApp(db, cfg).fetch, port: cfg.ports.admin, hostname: '0.0.0.0' })
  ];
  const missing = [
    !cfg.secrets.authzToken && 'authz-token (Velocity API answers 503)',
    !cfg.secrets.adminToken && 'admin-token (admin sign-in disabled)',
    ...cfg.tenants
      .filter((t) => t.methods.includes('google-workspace') && !(t.google?.clientId && cfg.secrets.googleClientSecret.has(t.id)))
      .map((t) => `google client id/secret of ${t.id} (Google sign-in shows "準備中")`)
  ].filter(Boolean);
  console.log(
    `[mc-auth] listening: public ${cfg.ports.public}, internal ${cfg.ports.internal}, admin ${cfg.ports.admin}; ` +
      `tenants ${cfg.tenants.map((t) => `${t.id}(${t.hosts.join('/')})`).join(', ')}; trusted proxy ${cfg.trustedProxy ?? 'none'}`
  );
  for (const m of missing) console.warn(`[mc-auth] not configured: ${m}`);

  const timer = setInterval(() => void sweep(db).catch((e) => console.error('[mc-auth] sweep failed', e)), 3_600_000);
  const stop = () => {
    clearInterval(timer);
    for (const s of servers) s.close();
    void db.end().finally(() => process.exit(0));
  };
  process.on('SIGTERM', stop);
  process.on('SIGINT', stop);
};

main().catch((e) => {
  console.error('[mc-auth] failed to start', e);
  process.exit(1);
});
