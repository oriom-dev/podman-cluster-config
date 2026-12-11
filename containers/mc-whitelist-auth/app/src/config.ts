import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { normalizeHost, type Renewal } from './util.ts';

/**
 * Sign-in methods. Each tenant lists the ones its members may use; a link succeeds
 * when one of them succeeds (the method itself encodes the tenant's criteria).
 * - invite-passkey: a one-time invite code from the owner, then a passkey; later
 *   sign-ins use the passkey.
 * - google-workspace: Google sign-in whose ID token proves an account of the hosted
 *   domain (hd claim), with a verified address in that domain and not on the deny list.
 * - email-otp: reserved for mail sign-in (one-time code to an address of `emailDomain`).
 *   Not implemented yet: it needs an SMTP relay (Stalwart). See README "メール認証の足し方".
 */
export const METHODS = ['invite-passkey', 'google-workspace', 'email-otp'] as const;
export type Method = (typeof METHODS)[number];

export type Tenant = {
  id: string;
  name: string;
  /** Host names players connect with (exact match). */
  hosts: string[];
  /** Host of the sign-in pages, e.g. mc.oriom.dev. */
  webHost: string;
  /** https://<webHost> (or http://… in tests). */
  origin: string;
  methods: Method[];
  passkey: { rpId: string; rpName: string };
  google: { clientId: string | null; hostedDomain: string } | null;
  /** null: grants never expire. */
  renewal: Renewal | null;
  maxAccountsPerUser: number;
  /** Logical server names this tenant may join (registry in modules/minecraft.nix). */
  servers: string[];
  defaultServer: string | null;
};

export type Config = {
  tenants: Tenant[];
  dbUrl: string;
  ports: { public: number; internal: number; admin: number };
  /** Address whose X-Forwarded-For is trusted (Caddy, seen through the container gateway). */
  trustedProxy: string | null;
  secrets: {
    authzToken: string | null;
    adminToken: string | null;
    googleClientSecret: Map<string, string>;
  };
};

const fail = (msg: string): never => {
  throw new Error(`config: ${msg}`);
};

const str = (v: unknown, what: string): string =>
  typeof v === 'string' && v.length > 0 ? v : fail(`${what} must be a non-empty string`);

const strList = (v: unknown, what: string): string[] =>
  Array.isArray(v) && v.every((x) => typeof x === 'string') ? (v as string[]) : fail(`${what} must be a list of strings`);

/** Validates the tenant list rendered by the Nix module (see default.nix). */
export const parseTenants = (raw: unknown): Tenant[] => {
  if (!raw || typeof raw !== 'object' || !Array.isArray((raw as { tenants?: unknown }).tenants)) {
    fail('tenants file must be {"tenants": [...]}');
  }
  const seenHosts = new Set<string>();
  const seenIds = new Set<string>();
  return (raw as { tenants: unknown[] }).tenants.map((t, i) => {
    const o = (t ?? {}) as Record<string, unknown>;
    const id = str(o.id, `tenants[${i}].id`);
    if (!/^[a-z][a-z0-9-]{0,31}$/.test(id)) fail(`tenant id ${id} must match [a-z][a-z0-9-]*`);
    if (seenIds.has(id)) fail(`duplicate tenant ${id}`);
    seenIds.add(id);

    const hosts = strList(o.hosts, `${id}.hosts`).map((h) => normalizeHost(h) ?? fail(`${id}: bad host ${h}`));
    if (hosts.length === 0) fail(`${id}.hosts is empty`);
    for (const h of hosts) {
      if (seenHosts.has(h)) fail(`host ${h} belongs to two tenants`);
      seenHosts.add(h);
    }
    const webHost = normalizeHost(str(o.webHost ?? hosts[0], `${id}.webHost`)) ?? fail(`${id}: bad webHost`);
    const origin = str(o.origin ?? `https://${webHost}`, `${id}.origin`).replace(/\/+$/, '');

    const methods = strList(o.methods, `${id}.methods`) as Method[];
    for (const m of methods) {
      if (!METHODS.includes(m)) fail(`${id}: unknown method ${m}`);
      if (m === 'email-otp') fail(`${id}: email-otp is not implemented yet (needs SMTP); see README`);
    }
    if (methods.length === 0) fail(`${id}.methods is empty`);

    const pk = (o.passkey ?? {}) as Record<string, unknown>;
    const passkey = {
      rpId: normalizeHost(str(pk.rpId ?? webHost, `${id}.passkey.rpId`)) ?? fail(`${id}: bad rpId`),
      rpName: str(pk.rpName ?? o.name ?? id, `${id}.passkey.rpName`)
    };
    // WebAuthn: the RP ID must be the page's host or a registrable suffix of it.
    if (webHost !== passkey.rpId && !webHost.endsWith(`.${passkey.rpId}`)) {
      fail(`${id}: passkey.rpId ${passkey.rpId} does not cover ${webHost}`);
    }

    let google: Tenant['google'] = null;
    if (methods.includes('google-workspace')) {
      const g = (o.google ?? {}) as Record<string, unknown>;
      const hostedDomain = normalizeHost(str(g.hostedDomain, `${id}.google.hostedDomain`)) ?? fail(`${id}: bad hostedDomain`);
      google = {
        clientId: typeof g.clientId === 'string' && g.clientId.length > 0 ? g.clientId : null,
        hostedDomain
      };
      // The deny list lives in the database and is kept on the admin page.
      if (g.denyEmails !== undefined) fail(`${id}: google.denyEmails moved to the admin page (mca_deny_email)`);
    }

    let renewal: Renewal | null = null;
    if (o.renewal != null) {
      const r = o.renewal as Record<string, unknown>;
      const month = Number(r.month);
      const day = Number(r.day);
      if (!Number.isInteger(month) || month < 1 || month > 12) fail(`${id}.renewal.month`);
      if (!Number.isInteger(day) || day < 1 || day > 28) fail(`${id}.renewal.day must be 1..28`);
      renewal = {
        month,
        day,
        utcOffsetMinutes: Number(r.utcOffsetMinutes ?? 540),
        graceDays: Number(r.graceDays ?? 30)
      };
    }

    const maxAccountsPerUser = Number(o.maxAccountsPerUser ?? 3);
    if (!Number.isInteger(maxAccountsPerUser) || maxAccountsPerUser < 1) fail(`${id}.maxAccountsPerUser`);
    const servers = strList(o.servers ?? [], `${id}.servers`);
    const defaultServer = typeof o.defaultServer === 'string' ? o.defaultServer : null;
    if (defaultServer && !servers.includes(defaultServer)) fail(`${id}.defaultServer is not in servers`);

    return {
      id,
      name: str(o.name ?? id, `${id}.name`),
      hosts,
      webHost,
      origin,
      methods,
      passkey,
      google,
      renewal,
      maxAccountsPerUser,
      servers,
      defaultServer
    };
  });
};

const readSecret = (dir: string | undefined, name: string): string | null => {
  if (!dir) return null;
  const path = join(dir, name);
  if (!existsSync(path)) return null;
  const v = readFileSync(path, 'utf8').trim();
  return v.length > 0 ? v : null;
};

/** Default gateway of the container (/proc/net/route), i.e. where Caddy's forwarded connections come from. */
const defaultGateway = (): string | null => {
  try {
    for (const line of readFileSync('/proc/net/route', 'utf8').split('\n').slice(1)) {
      const f = line.trim().split(/\s+/);
      if (f[1] === '00000000' && f[2] && f[2] !== '00000000') {
        const n = Number.parseInt(f[2], 16);
        return [n & 255, (n >> 8) & 255, (n >> 16) & 255, (n >>> 24) & 255].join('.');
      }
    }
  } catch {
    // not Linux or no /proc: no trusted proxy
  }
  return null;
};

/**
 * Connect as the app's own role. Once the owner has added mc-auth-db-password, the Nix
 * module creates the non-superuser `mca_app` with it and gives the app a DB_URL without
 * credentials (postgresql://mca_app@host/db); the password is read from its secret
 * file here. Without it, DB_URL is the superuser's from the env file (legacy).
 */
export const withDbRole = (dbUrl: string, user: string | undefined, password: string | null): string => {
  if (!user || !password) return dbUrl;
  const u = new URL(dbUrl);
  u.username = encodeURIComponent(user);
  u.password = encodeURIComponent(password);
  return u.toString();
};

export const loadConfig = (env: NodeJS.ProcessEnv = process.env): Config => {
  const tenantsFile = str(env.MCA_TENANTS_FILE, 'MCA_TENANTS_FILE');
  const tenants = parseTenants(JSON.parse(readFileSync(tenantsFile, 'utf8')));
  const dir = env.MCA_SECRETS_DIR;
  const googleClientSecret = new Map<string, string>();
  for (const t of tenants) {
    const s = readSecret(dir, `google-client-secret-${t.id}`);
    if (s) googleClientSecret.set(t.id, s);
  }
  const port = (v: string | undefined, d: number) => (v ? Number(v) : d);
  return {
    tenants,
    dbUrl: withDbRole(str(env.DB_URL, 'DB_URL'), env.MCA_DB_USER, readSecret(dir, 'db-password')),
    ports: {
      public: port(env.MCA_PUBLIC_PORT, 3000),
      internal: port(env.MCA_INTERNAL_PORT, 3001),
      admin: port(env.MCA_ADMIN_PORT, 3002)
    },
    trustedProxy: env.MCA_TRUSTED_PROXY === 'none' ? null : (env.MCA_TRUSTED_PROXY ?? defaultGateway()),
    secrets: {
      authzToken: readSecret(dir, 'authz-token'),
      adminToken: readSecret(dir, 'admin-token'),
      googleClientSecret
    }
  };
};

export const tenantByHost = (tenants: Tenant[], host: string): Tenant | undefined =>
  tenants.find((t) => t.hosts.includes(host));

export const tenantByWebHost = (tenants: Tenant[], host: string): Tenant | undefined =>
  tenants.find((t) => t.webHost === host);
