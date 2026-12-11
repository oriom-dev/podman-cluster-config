// End-to-end flows against a real PostgreSQL (TEST_DATABASE_URL; scripts/test.sh starts
// a throwaway one). WebAuthn and Google are stubbed at their verification step; the
// rest (HTTP, CSRF, cookies, transactions, SQL) is the production code.
import assert from 'node:assert/strict';
import { after, before, beforeEach, describe, it } from 'node:test';
import { parseTenants, type Config } from '../config.ts';
import { createPool, migrate, type Db } from '../db.ts';
import { authorize } from '../service.ts';
import { adminApp } from '../web/admin.tsx';
import { internalApp } from '../web/internal.ts';
import { publicApp, type PublicDeps } from '../web/public.tsx';
import { TENANTS } from './fixtures.ts';

const url = process.env.TEST_DATABASE_URL;

const P1 = '11111111-1111-4111-8111-111111111111';
const P2 = '22222222-2222-4222-8222-222222222222';
const P3 = '33333333-3333-4333-8333-333333333333';

/** Minimal cookie jar for app.request(). */
class Jar {
  readonly cookies = new Map<string, string>();
  store(res: Response) {
    for (const line of res.headers.getSetCookie()) {
      const [pair] = line.split(';');
      const eq = pair!.indexOf('=');
      const name = pair!.slice(0, eq);
      const value = pair!.slice(eq + 1);
      if (value === '' || /max-age=0/i.test(line)) this.cookies.delete(name);
      else this.cookies.set(name, value);
    }
  }
  header() {
    return [...this.cookies].map(([k, v]) => `${k}=${v}`).join('; ');
  }
}

describe('flows', { skip: !url && 'TEST_DATABASE_URL is not set' }, () => {
  let db: Db;
  let cfg: Config;
  let pub: ReturnType<typeof publicApp>;
  let internal: ReturnType<typeof internalApp>;
  let admin: ReturnType<typeof adminApp>;
  let nextClaims: Record<string, unknown>;
  let webauthnOk = true;

  before(async () => {
    db = createPool(url!);
    await db.query('DROP SCHEMA public CASCADE; CREATE SCHEMA public');
    await migrate(db);
    await migrate(db); // idempotent
    cfg = {
      tenants: parseTenants(TENANTS),
      dbUrl: url!,
      ports: { public: 0, internal: 0, admin: 0 },
      trustedProxy: null,
      secrets: { authzToken: 'authz-secret', adminToken: 'admin-secret', googleClientSecret: new Map([['tompedia', 'g-secret']]) }
    };
    const deps: PublicDeps = {
      db,
      cfg,
      statics: {},
      webauthn: {
        verifyRegistrationResponse: (async (o: { expectedOrigin: unknown; expectedRPID: unknown }) => {
          assert.equal(o.expectedOrigin, 'https://mc.oriom.dev');
          assert.equal(o.expectedRPID, 'mc.oriom.dev');
          return webauthnOk
            ? {
                verified: true,
                registrationInfo: { credential: { id: `cred-${Math.random()}`, publicKey: new Uint8Array([1, 2, 3]), counter: 0, transports: ['internal'] } }
              }
            : { verified: false };
        }) as never,
        verifyAuthenticationResponse: (async () => ({ verified: webauthnOk, authenticationInfo: { newCounter: 5 } })) as never
      },
      google: {
        exchangeCode: async (p) => {
          assert.equal(p.clientSecret, 'g-secret');
          assert.equal(p.redirectUri, 'https://mc.tompedia.jp/auth/google/callback');
          return 'id-token';
        },
        verifyIdToken: async () => nextClaims
      }
    };
    pub = publicApp(deps);
    internal = internalApp(db, cfg);
    admin = adminApp(db, cfg);
  });

  after(async () => {
    await db.end();
  });

  beforeEach(() => {
    webauthnOk = true;
  });

  const authz = async (body: object, token = 'authz-secret') =>
    internal.request('http://mc-whitelist-auth:3001/v1/authorize', {
      method: 'POST',
      headers: { authorization: `Bearer ${token}`, 'content-type': 'application/json' },
      body: JSON.stringify(body)
    });
  const authzJson = async (body: object) => (await (await authz(body)).json()) as Record<string, string>;

  const page = (host: string, path: string, jar: Jar, init: RequestInit = {}) =>
    pub.request(`https://${host}${path}`, {
      ...init,
      headers: { host, cookie: jar.header(), ...(init.headers as Record<string, string>) }
    });

  /** Opens the challenge page (GET) and returns its CSRF token. */
  const openChallenge = async (host: string, code: string, jar: Jar) => {
    const res = await page(host, `/${code}`, jar);
    assert.equal(res.status, 200);
    jar.store(res);
    const html = await res.text();
    return /name="csrf" value="([^"]+)"/.exec(html)![1]!;
  };

  const passkeyPost = (code: string, step: string, jar: Jar, csrf: string, body: object, origin = 'https://mc.oriom.dev') =>
    page('mc.oriom.dev', `/${code}/passkey/${step}`, jar, {
      method: 'POST',
      headers: { origin, 'content-type': 'application/json', 'x-csrf-token': csrf },
      body: JSON.stringify(body)
    });

  /** Signs in to the admin port; post() sends a same-origin form with the session's CSRF token. */
  const adminSession = async () => {
    const jar = new Jar();
    const login = await admin.request('http://127.0.0.1:3004/login', {
      method: 'POST',
      headers: { host: '127.0.0.1:3004', origin: 'http://127.0.0.1:3004', 'content-type': 'application/x-www-form-urlencoded' },
      body: 'token=admin-secret'
    });
    assert.equal(login.status, 303);
    jar.store(login);
    const get = async (path: string) =>
      (await admin.request(`http://127.0.0.1:3004${path}`, { headers: { host: '127.0.0.1:3004', cookie: jar.header() } })).text();
    const csrf = /name="csrf" value="([^"]+)"/.exec(await get('/t/oriom'))![1]!;
    const post = (path: string, form: Record<string, string>) =>
      admin.request(`http://127.0.0.1:3004${path}`, {
        method: 'POST',
        headers: { host: '127.0.0.1:3004', origin: 'http://127.0.0.1:3004', cookie: jar.header(), 'content-type': 'application/x-www-form-urlencoded' },
        body: new URLSearchParams({ csrf, ...form }).toString()
      });
    return { get, post };
  };

  const issueInviteViaAdmin = async () => {
    const jar = new Jar();
    const login = await admin.request('http://127.0.0.1:3004/login', {
      method: 'POST',
      headers: { host: '127.0.0.1:3004', origin: 'http://127.0.0.1:3004', 'content-type': 'application/x-www-form-urlencoded' },
      body: 'token=admin-secret'
    });
    assert.equal(login.status, 303);
    jar.store(login);
    const t = await admin.request('http://127.0.0.1:3004/t/oriom', { headers: { host: '127.0.0.1:3004', cookie: jar.header() } });
    const csrf = /name="csrf" value="([^"]+)"/.exec(await t.text())![1]!;
    const res = await admin.request('http://127.0.0.1:3004/t/oriom/invites', {
      method: 'POST',
      headers: {
        host: '127.0.0.1:3004',
        origin: 'http://127.0.0.1:3004',
        cookie: jar.header(),
        'content-type': 'application/x-www-form-urlencoded'
      },
      body: `csrf=${encodeURIComponent(csrf)}&note=friend`
    });
    assert.equal(res.status, 200);
    return /class="big">([2-9A-Z-]{14})</.exec(await res.text())![1]!;
  };

  it('protects the authorization API', async () => {
    assert.equal((await authz({ uuid: P1, host: 'mc.oriom.dev' }, 'wrong')).status, 401);
    const r = await authzJson({ uuid: P1, username: 'Alice', host: 'unknown.example' });
    assert.equal(r.reason, 'unknown_host');
    assert.equal(r.code, undefined);
    assert.equal((await authzJson({ uuid: 'x', host: 'mc.oriom.dev' })).reason, 'invalid_request');
  });

  it('issues one reusable challenge per player, and the page does not use it up', async () => {
    const a = await authzJson({ uuid: P1, username: 'Alice', host: 'mc.oriom.dev' });
    assert.equal(a.allowed, false as never);
    assert.equal(a.reason, 'not_linked');
    assert.match(a.url!, /^https:\/\/mc\.oriom\.dev\/[A-Za-z0-9]{6}$/);
    assert.match(a.message!, /mc\.oriom\.dev\//);
    const b = await authzJson({ uuid: P1, username: 'Alice', host: 'mc.oriom.dev' });
    assert.equal(b.code, a.code);

    const jar = new Jar();
    await openChallenge('mc.oriom.dev', a.code!, jar);
    await openChallenge('mc.oriom.dev', a.code!, jar);
    const { rows } = await db.query('SELECT consumed_at FROM mca_challenge WHERE code = $1', [a.code]);
    assert.equal(rows[0].consumed_at, null);
    // Not visible from the other tenant's site.
    assert.equal((await page('mc.tompedia.jp', `/${a.code}`, new Jar())).status, 404);
    // Unknown site.
    assert.equal((await page('evil.example', `/${a.code}`, new Jar())).status, 404);
  });

  it('refuses state changes without the CSRF token or from another origin', async () => {
    const { code } = await authzJson({ uuid: P1, username: 'Alice', host: 'mc.oriom.dev' });
    const jar = new Jar();
    const csrf = await openChallenge('mc.oriom.dev', code!, jar);
    assert.equal((await passkeyPost(code!, 'login/options', jar, 'wrong', {})).status, 403);
    assert.equal((await passkeyPost(code!, 'login/options', jar, csrf, {}, 'https://evil.example')).status, 403);
    assert.equal((await passkeyPost(code!, 'login/options', new Jar(), csrf, {})).status, 403); // no cookie
    assert.equal((await passkeyPost(code!, 'login/options', jar, csrf, {})).status, 200);
  });

  it('registers with a one-time invite and a passkey, then lets the player in', async () => {
    const invite = await issueInviteViaAdmin();
    const { code } = await authzJson({ uuid: P1, username: 'Alice', host: 'mc.oriom.dev' });
    const jar = new Jar();
    const csrf = await openChallenge('mc.oriom.dev', code!, jar);

    const badInvite = await passkeyPost(code!, 'register/options', jar, csrf, { invite: 'AAAA-AAAA-AAAA' });
    assert.equal(badInvite.status, 400);

    const opt = await passkeyPost(code!, 'register/options', jar, csrf, { invite: invite.toLowerCase() });
    assert.equal(opt.status, 200);
    jar.store(opt);
    const options = (await opt.json()) as { rp: { id: string }; authenticatorSelection: { userVerification: string } };
    assert.equal(options.rp.id, 'mc.oriom.dev');
    assert.equal(options.authenticatorSelection.userVerification, 'required');

    const v = await passkeyPost(code!, 'register/verify', jar, csrf, { response: { id: 'x' } });
    assert.equal(v.status, 200, await v.clone().text());
    jar.store(v);

    const r = await authzJson({ uuid: P1, username: 'Alice', host: 'mc.oriom.dev' });
    assert.equal(r.allowed, true as never);
    assert.equal(r.tenant, 'oriom');
    assert.equal(r.expiresAt, null as never);
    // Servers outside the tenant are refused; the tenant's own are fine.
    assert.equal((await authzJson({ uuid: P1, username: 'Alice', host: 'mc.oriom.dev', server: 'tompedia-lobby' })).reason, 'server_not_allowed');
    assert.equal((await authzJson({ uuid: P1, username: 'Alice', host: 'mc.oriom.dev', server: 'oriom-main' })).allowed, true as never);
    // Not in the other tenant.
    assert.equal((await authzJson({ uuid: P1, username: 'Alice', host: 'mc.tompedia.jp' })).reason, 'not_linked');

    // The invite is used up: a second registration with it fails.
    const { code: code2 } = await authzJson({ uuid: P2, username: 'Bob', host: 'mc.oriom.dev' });
    const jar2 = new Jar();
    const csrf2 = await openChallenge('mc.oriom.dev', code2!, jar2);
    assert.equal((await passkeyPost(code2!, 'register/options', jar2, csrf2, { invite })).status, 400);
    // The used challenge cannot be opened again.
    assert.equal((await page('mc.oriom.dev', `/${code}`, new Jar())).status, 404);
  });

  it('adds a second account with an existing passkey and replays nothing', async () => {
    const { rows } = await db.query("SELECT id FROM mca_passkey LIMIT 1");
    const credId = rows[0].id as string;
    const { code } = await authzJson({ uuid: P2, username: 'Bob', host: 'mc.oriom.dev' });
    const jar = new Jar();
    const csrf = await openChallenge('mc.oriom.dev', code!, jar);
    const opt = await passkeyPost(code!, 'login/options', jar, csrf, {});
    jar.store(opt);
    const v = await passkeyPost(code!, 'login/verify', jar, csrf, { response: { id: credId } });
    assert.equal(v.status, 200, await v.clone().text());
    jar.store(v);
    // The flow is single use: verifying again fails.
    const again = await passkeyPost(code!, 'login/verify', jar, csrf, { response: { id: credId } });
    assert.equal(again.status, 400);
    assert.equal((await authzJson({ uuid: P2, username: 'Bob', host: 'mc.oriom.dev' })).allowed, true as never);
    const counter = await db.query('SELECT counter FROM mca_passkey WHERE id = $1', [credId]);
    assert.equal(Number(counter.rows[0].counter), 5);
  });

  it('does not link when the passkey does not verify', async () => {
    webauthnOk = false;
    const { rows } = await db.query("SELECT id FROM mca_passkey LIMIT 1");
    const { code } = await authzJson({ uuid: P3, username: 'Carol', host: 'mc.oriom.dev' });
    const jar = new Jar();
    const csrf = await openChallenge('mc.oriom.dev', code!, jar);
    jar.store(await passkeyPost(code!, 'login/options', jar, csrf, {}));
    const v = await passkeyPost(code!, 'login/verify', jar, csrf, { response: { id: rows[0].id } });
    assert.equal(v.status, 400);
    assert.equal((await authzJson({ uuid: P3, username: 'Carol', host: 'mc.oriom.dev' })).allowed, false as never);
  });

  const googleSignIn = async (uuid: string, name: string, claims: Record<string, unknown>) => {
    const { code } = await authzJson({ uuid, username: name, host: 'mc.tompedia.jp' });
    const jar = new Jar();
    const csrf = await openChallenge('mc.tompedia.jp', code!, jar);
    const start = await page('mc.tompedia.jp', `/${code}/google`, jar, {
      method: 'POST',
      headers: { origin: 'https://mc.tompedia.jp', 'content-type': 'application/x-www-form-urlencoded' },
      body: `csrf=${encodeURIComponent(csrf)}`
    });
    assert.equal(start.status, 303);
    jar.store(start);
    const to = new URL(start.headers.get('location')!);
    assert.equal(to.searchParams.get('hd'), 'tompedia.jp');
    nextClaims = { ...claims, nonce: to.searchParams.get('nonce') };
    const cb = await page('mc.tompedia.jp', `/auth/google/callback?code=c&state=${to.searchParams.get('state')}`, jar);
    return { status: cb.status, html: await cb.text(), code: code! };
  };

  const member = { hd: 'tompedia.jp', email: 'hanako@tompedia.jp', email_verified: true, sub: 'g-hanako', name: 'Hanako' };

  it('signs in with Google Workspace and sets the April expiry', async () => {
    const r = await googleSignIn(P1, 'Alice', member);
    assert.equal(r.status, 200, r.html);
    assert.match(r.html, /登録しました/);
    const a = await authzJson({ uuid: P1, username: 'Alice', host: 'mc.tompedia.jp' });
    assert.equal(a.allowed, true as never);
    assert.match(a.expiresAt!, /-03-31T15:00:00\.000Z$/);
  });

  it('rejects non-members, deny-listed accounts and a wrong state', async () => {
    const a = await adminSession();
    assert.equal((await a.post('/t/tompedia/deny', { email: 'Shared@tompedia.jp', note: 'shared' })).status, 303);
    const consumer = await googleSignIn(P3, 'Carol', { ...member, hd: undefined, email: 'carol@gmail.com', sub: 'g-carol' });
    assert.equal(consumer.status, 403);
    const shared = await googleSignIn(P3, 'Carol', { ...member, email: 'shared@tompedia.jp', sub: 'g-shared' });
    assert.equal(shared.status, 403);
    assert.equal((await authzJson({ uuid: P3, username: 'Carol', host: 'mc.tompedia.jp' })).allowed, false as never);

    const { code } = await authzJson({ uuid: P3, username: 'Carol', host: 'mc.tompedia.jp' });
    const jar = new Jar();
    const csrf = await openChallenge('mc.tompedia.jp', code!, jar);
    jar.store(
      await page('mc.tompedia.jp', `/${code}/google`, jar, {
        method: 'POST',
        headers: { origin: 'https://mc.tompedia.jp', 'content-type': 'application/x-www-form-urlencoded' },
        body: `csrf=${encodeURIComponent(csrf)}`
      })
    );
    const cb = await page('mc.tompedia.jp', '/auth/google/callback?code=c&state=forged', jar);
    assert.equal(cb.status, 400);
  });

  it('keeps the deny list on the admin page, per tenant, audited, with optional revocation', async () => {
    const P4 = '44444444-4444-4444-8444-444444444444';
    const jiro = { hd: 'tompedia.jp', email: 'jiro@tompedia.jp', email_verified: true, sub: 'g-jiro', name: 'Jiro' };
    assert.equal((await googleSignIn(P4, 'Dave', jiro)).status, 200);
    const allowed = async () => (await authzJson({ uuid: P4, username: 'Dave', host: 'mc.tompedia.jp' })).allowed;
    assert.equal(await allowed(), true as never);

    const a = await adminSession();
    // Only addresses of the tenant's domain; tenants without Google have no list.
    const wrong = await a.post('/t/tompedia/deny', { email: 'jiro@gmail.com' });
    assert.match(decodeURIComponent(wrong.headers.get('location')!), /何も変えていません/);
    assert.equal((await a.post('/t/oriom/deny', { email: 'jiro@tompedia.jp' })).status, 404);

    // Added without revoking: the current link stays until it ends, a new sign-in is refused.
    const added = await a.post('/t/tompedia/deny', { email: 'Jiro@tompedia.jp', note: 'group account' });
    assert.match(decodeURIComponent(added.headers.get('location')!), /jiro@tompedia\.jp を追加しました/);
    assert.equal(await allowed(), true as never);
    assert.match(await a.get('/t/tompedia'), /jiro@tompedia\.jp<\/td><td>group account/);

    // Added again with "revoke now": the live link ends at once.
    const again = await a.post('/t/tompedia/deny', { email: 'jiro@tompedia.jp', revoke: '1' });
    assert.match(decodeURIComponent(again.headers.get('location')!), /1 件を失効/);
    assert.equal(await allowed(), false as never);
    const link = (await db.query('SELECT revoke_reason FROM mca_link WHERE mc_uuid = $1', [P4])).rows[0];
    assert.equal(link.revoke_reason, 'denied_email');
    const denied = await googleSignIn(P4, 'Dave', jiro);
    assert.equal(denied.status, 403);
    assert.match(denied.html, /個人のアカウント/);

    // Removed: the person can sign in again.
    assert.equal((await a.post('/t/tompedia/deny/remove', { email: 'jiro@tompedia.jp' })).status, 303);
    assert.equal((await googleSignIn(P4, 'Dave', jiro)).status, 200);
    assert.equal(await allowed(), true as never);

    const audit = (await db.query("SELECT action, detail FROM mca_audit WHERE action LIKE 'deny_email_%' ORDER BY id")).rows;
    assert.deepEqual(
      audit.map((r) => [r.action, r.detail.email, r.detail.revokedLinks ?? null]),
      [
        ['deny_email_added', 'shared@tompedia.jp', 0],
        ['deny_email_added', 'jiro@tompedia.jp', 0],
        ['deny_email_added', 'jiro@tompedia.jp', 1],
        ['deny_email_removed', 'jiro@tompedia.jp', null]
      ]
    );
  });

  it('enforces one owner per player and the per-person account limit', async () => {
    // P1 is validly linked to Hanako in tompedia; someone else cannot take it over.
    // (authorize allows P1, so craft a challenge directly as a race would.)
    await db.query(
      `INSERT INTO mca_challenge (code, tenant_id, mc_uuid, mc_name, host, expires_at)
       VALUES ('Race22', 'tompedia', $1, 'Alice', 'mc.tompedia.jp', now() + interval '5 minutes')`,
      [P1]
    );
    const jar = new Jar();
    const csrf = await openChallenge('mc.tompedia.jp', 'Race22', jar);
    const start = await page('mc.tompedia.jp', '/Race22/google', jar, {
      method: 'POST',
      headers: { origin: 'https://mc.tompedia.jp', 'content-type': 'application/x-www-form-urlencoded' },
      body: `csrf=${encodeURIComponent(csrf)}`
    });
    jar.store(start);
    const to = new URL(start.headers.get('location')!);
    nextClaims = { ...member, email: 'jiro@tompedia.jp', sub: 'g-jiro', nonce: to.searchParams.get('nonce') };
    const cb = await page('mc.tompedia.jp', `/auth/google/callback?code=c&state=${to.searchParams.get('state')}`, jar);
    assert.match(await cb.text(), /別の人の登録/);

    // Hanako may have 2 accounts in tompedia (P1 + P2); a third is refused.
    assert.equal((await googleSignIn(P2, 'Bob', member)).status, 200);
    const third = await googleSignIn(P3, 'Carol', member);
    assert.match(third.html, /数を超えています/);
  });

  it('re-asks when the grant expired', async () => {
    await db.query("UPDATE mca_link SET expires_at = now() - interval '1 second' WHERE tenant_id = 'tompedia' AND mc_uuid = $1", [P2]);
    const r = await authorize(db, cfg, { uuid: P2, username: 'Bob', host: 'mc.tompedia.jp' });
    assert.equal(r.allowed, false);
    assert.equal(r.allowed === false && r.reason, 'expired');
    assert.equal((await googleSignIn(P2, 'Bob', member)).status, 200);
    assert.equal((await authzJson({ uuid: P2, username: 'Bob', host: 'mc.tompedia.jp' })).allowed, true as never);
  });

  it('lets the owner revoke a person and a whole tenant from the admin port only', async () => {
    // Not reachable through the public app.
    assert.equal((await pub.request('https://mc.oriom.dev/login', { headers: { host: 'mc.oriom.dev' } })).status, 404);
    assert.equal((await pub.request('https://mc.oriom.dev/v1/authorize', { method: 'POST', headers: { host: 'mc.oriom.dev' } })).status, 404);

    const unauth = await admin.request('http://127.0.0.1:3004/t/tompedia', { headers: { host: '127.0.0.1:3004' } });
    assert.equal(unauth.status, 303);
    const bad = await admin.request('http://127.0.0.1:3004/login', {
      method: 'POST',
      headers: { host: '127.0.0.1:3004', origin: 'http://127.0.0.1:3004', 'content-type': 'application/x-www-form-urlencoded' },
      body: 'token=nope'
    });
    assert.equal(bad.status, 401);

    const jar = new Jar();
    const login = await admin.request('http://127.0.0.1:3004/login', {
      method: 'POST',
      headers: { host: '127.0.0.1:3004', origin: 'http://127.0.0.1:3004', 'content-type': 'application/x-www-form-urlencoded' },
      body: 'token=admin-secret'
    });
    jar.store(login);
    const view = await admin.request('http://127.0.0.1:3004/t/tompedia', { headers: { host: '127.0.0.1:3004', cookie: jar.header() } });
    const html = await view.text();
    const csrf = /name="csrf" value="([^"]+)"/.exec(html)![1]!;
    const hanako = (await db.query("SELECT id FROM mca_user WHERE subject = 'g-hanako'")).rows[0].id as string;
    const post = (path: string, body: string, origin = 'http://127.0.0.1:3004') =>
      admin.request(`http://127.0.0.1:3004${path}`, {
        method: 'POST',
        headers: { host: '127.0.0.1:3004', origin, cookie: jar.header(), 'content-type': 'application/x-www-form-urlencoded' },
        body
      });

    // CSRF and cross-origin posts are refused.
    assert.equal((await post(`/t/tompedia/users/${hanako}/revoke`, 'csrf=wrong')).status, 403);
    assert.equal((await post(`/t/tompedia/users/${hanako}/revoke`, `csrf=${csrf}`, 'https://evil.example')).status, 403);

    assert.equal((await post(`/t/tompedia/users/${hanako}/revoke`, `csrf=${csrf}`)).status, 303);
    assert.equal((await authzJson({ uuid: P1, username: 'Alice', host: 'mc.tompedia.jp' })).allowed, false as never);
    // A blocked person cannot link again.
    const again = await googleSignIn(P1, 'Alice', member);
    assert.match(again.html, /止められています/);

    // Tenant-wide revocation (oriom): everyone has to sign in again.
    assert.equal((await authzJson({ uuid: P1, username: 'Alice', host: 'mc.oriom.dev' })).allowed, true as never);
    assert.equal((await post('/t/oriom/revoke-all', `csrf=${csrf}&confirm=wrong`)).status, 303);
    assert.equal((await authzJson({ uuid: P1, username: 'Alice', host: 'mc.oriom.dev' })).allowed, true as never);
    assert.equal((await post('/t/oriom/revoke-all', `csrf=${csrf}&confirm=oriom`)).status, 303);
    assert.equal((await authzJson({ uuid: P1, username: 'Alice', host: 'mc.oriom.dev' })).allowed, false as never);
    assert.equal((await authzJson({ uuid: P2, username: 'Bob', host: 'mc.oriom.dev' })).allowed, false as never);

    const actions = (await db.query('SELECT action FROM mca_audit')).rows.map((r) => r.action as string);
    for (const a of ['invite_issue', 'passkey_register', 'link', 'google_rejected', 'revoke_user', 'revoke_tenant', 'admin_login_failed']) {
      assert.ok(actions.includes(a), `audit has ${a}`);
    }
  });

  it('limits challenges per player per hour', async () => {
    const P4 = '44444444-4444-4444-8444-444444444444';
    await db.query(
      `INSERT INTO mca_challenge (code, tenant_id, mc_uuid, mc_name, host, created_at, expires_at)
       SELECT 'Rl' || lpad(i::text, 4, '0'), 'oriom', $1, 'Dan', 'mc.oriom.dev', now(), now()
         FROM generate_series(1, 12) AS i`,
      [P4]
    );
    assert.equal((await authzJson({ uuid: P4, username: 'Dan', host: 'mc.oriom.dev' })).reason, 'rate_limited');
  });
});
