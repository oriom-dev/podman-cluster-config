import { Hono, type Context } from 'hono';
import { deleteCookie, getCookie, setCookie } from 'hono/cookie';
import type { JWTPayload } from 'jose';
import {
  generateAuthenticationOptions,
  generateRegistrationOptions,
  verifyAuthenticationResponse,
  verifyRegistrationResponse
} from '@simplewebauthn/server';
import { randomBytes } from 'node:crypto';
import type { Config, Tenant } from '../config.ts';
import { tenantByWebHost } from '../config.ts';
import { audit, withTx, type Db } from '../db.ts';
import * as google from '../google.ts';
import {
  assertUsable,
  consumeAndLink,
  consumeInvite,
  createFlow,
  createPasskeyUser,
  findChallenge,
  findPasskey,
  findUsableInvite,
  LinkError,
  listDenyEmails,
  takeFlow,
  updatePasskeyCounter,
  upsertGoogleUser,
  type Challenge
} from '../service.ts';
import { normalizeHost, randomToken, RateLimiter, rateKey, safeEqual } from '../util.ts';
import { clientIp, csrfToken, csrfValid, fmtDate, Layout, sameOrigin, securityHeaders } from './common.tsx';

/** External calls, replaceable in tests. */
export type PublicDeps = {
  db: Db;
  cfg: Config;
  webauthn?: {
    verifyRegistrationResponse: typeof verifyRegistrationResponse;
    verifyAuthenticationResponse: typeof verifyAuthenticationResponse;
  };
  google?: {
    exchangeCode: (p: Parameters<typeof google.exchangeCode>[0]) => Promise<string>;
    verifyIdToken: (idToken: string, clientId: string) => Promise<JWTPayload>;
  };
  statics: Record<string, { type: string; body: string }>;
};

type Env = { Variables: { tenant: Tenant } };

const FLOW_COOKIE = 'mca_flow';

const LINK_ERRORS: Record<LinkError['code'], string> = {
  challenge_invalid: 'このURLは使えません。Minecraft でサーバーに接続し直して、新しいURLを受け取ってください。',
  challenge_expired: 'URLの有効期限（10分）が切れました。Minecraft でサーバーに接続し直してください。',
  challenge_used: 'このURLはもう使われています。Minecraft でサーバーに接続し直してください。',
  too_many_accounts: '1人で登録できる Minecraft アカウントの数を超えています。管理者に連絡してください。',
  linked_to_other: 'この Minecraft アカウントは別の人の登録になっています。管理者に連絡してください。',
  user_revoked: 'このアカウントは利用が止められています。管理者に連絡してください。',
  invite_invalid: '招待コードが正しくないか、使用済み・期限切れです。'
};

const GOOGLE_ERRORS: Record<string, string> = {
  hd: 'Google Workspace のアカウントでサインインしてください。',
  email_domain: 'この団体のメールアドレスのアカウントでサインインしてください。',
  email_unverified: 'メールアドレスが確認されていないアカウントです。',
  denied: 'このアカウントでは登録できません。個人のアカウントでサインインしてください。',
  nonce: 'サインインを確認できませんでした。最初からやり直してください。'
};

const secureOf = (t: Tenant) => t.origin.startsWith('https://');

export const publicApp = (deps: PublicDeps) => {
  const { db, cfg } = deps;
  const wa = deps.webauthn ?? { verifyRegistrationResponse, verifyAuthenticationResponse };
  const g = deps.google ?? { exchangeCode: (p) => google.exchangeCode(p), verifyIdToken: (t, id) => google.verifyIdToken(t, id) };
  const pages = new RateLimiter(60, 60_000);
  const posts = new RateLimiter(20, 60_000);

  const app = new Hono<Env>();

  app.get('/healthz', async (c) => {
    await db.query('SELECT 1');
    return c.text('ok');
  });

  app.use('*', async (c, next) => {
    const host = normalizeHost(c.req.header('host') ?? '');
    const tenant = host ? tenantByWebHost(cfg.tenants, host) : undefined;
    if (!tenant) return c.text('Not Found', 404);
    c.set('tenant', tenant);
    const ip = clientIp(c, cfg.trustedProxy);
    const limiter = c.req.method === 'GET' ? pages : posts;
    if (!limiter.take(`${tenant.id}|${rateKey(ip)}`)) return c.text('Too Many Requests', 429);
    await next();
  });
  app.use('*', securityHeaders({ hsts: true, formAction: 'https://accounts.google.com' }));

  app.get('/static/:file', (c) => {
    const f = deps.statics[c.req.param('file')];
    if (!f) return c.text('Not Found', 404);
    c.header('Cache-Control', 'public, max-age=3600');
    return c.body(f.body, 200, { 'Content-Type': f.type });
  });

  app.get('/', (c) => {
    const t = c.get('tenant');
    return c.html(
      <Layout title={`${t.name} Minecraft`}>
        <h1>{t.name} の Minecraft サーバー</h1>
        <p>
          Minecraft（Java 版）で <code>{t.hosts[0]}</code> に接続してください。はじめての人には、登録用のURLが表示されます。
        </p>
      </Layout>
    );
  });

  const message = (c: Context<Env>, text: string, status: 200 | 400 | 403 | 404 = 400) =>
    c.html(
      <Layout title={c.get('tenant').name}>
        <h1>{c.get('tenant').name} の Minecraft サーバー</h1>
        <p class='warning'>{text}</p>
      </Layout>,
      status
    );

  const done = (t: Tenant, r: { mcName: string; expiresAt: Date | null }) =>
    `${r.mcName} を登録しました。Minecraft で ${t.hosts[0]} に接続し直してください。` +
    (r.expiresAt ? `（登録の期限: ${fmtDate(r.expiresAt)}）` : '');

  // ---- challenge page ------------------------------------------------------

  app.get('/:code{[A-Za-z0-9]{6}}', async (c) => {
    const t = c.get('tenant');
    let ch: Challenge;
    try {
      ch = assertUsable(await findChallenge(db, t, c.req.param('code')), new Date());
    } catch (e) {
      if (e instanceof LinkError) return message(c, LINK_ERRORS[e.code], 404);
      throw e;
    }
    const csrf = csrfToken(c, secureOf(t));
    const base = `/${ch.code}`;
    const googleReady = t.google?.clientId && cfg.secrets.googleClientSecret.has(t.id);
    return c.html(
      <Layout title={`${t.name} Minecraft 登録`}>
        <h1>{t.name} の Minecraft サーバー</h1>
        <p>
          Minecraft アカウント <strong>{ch.mcName}</strong>（<code>{ch.mcUuid}</code>）を登録します。
        </p>
        <p class='note'>
          サーバーに接続したときに自分の画面に表示されたURLのときだけ進んでください。他人から送られたURLで登録すると、その人のアカウントがあなたの名前で登録されます。
          このURLの期限: {fmtDate(ch.expiresAt)}
        </p>
        {t.methods.includes('google-workspace') && (
          <section>
            <h2>Google でサインイン</h2>
            {googleReady ? (
              <form method='post' action={`${base}/google`}>
                <input type='hidden' name='csrf' value={csrf} />
                <button type='submit'>@{t.google!.hostedDomain} の Google アカウントで登録する</button>
              </form>
            ) : (
              <p class='warning'>Google サインインは準備中です。</p>
            )}
          </section>
        )}
        {t.methods.includes('invite-passkey') && (
          <>
            <section>
              <h2>はじめての人（招待コード）</h2>
              <form data-passkey='register' data-base={base}>
                <input type='hidden' name='csrf' value={csrf} />
                <label>
                  招待コード <input name='invite' autocomplete='off' required placeholder='XXXX-XXXX-XXXX' />
                </label>
                <button type='submit'>パスキーを作って登録する</button>
              </form>
            </section>
            <section>
              <h2>パスキーを登録済みの人</h2>
              <form data-passkey='login' data-base={base}>
                <input type='hidden' name='csrf' value={csrf} />
                <button type='submit'>パスキーでサインインして登録する</button>
              </form>
            </section>
          </>
        )}
        <p id='status' role='status'></p>
        <script src='/static/webauthn.js' defer></script>
        <script src='/static/app.js' defer></script>
      </Layout>
    );
  });

  // Checks shared by every state-changing endpoint.
  const guard = async (c: Context<Env>, provided: string | undefined | null) => {
    const t = c.get('tenant');
    if (!sameOrigin(c, t.origin) || !csrfValid(c, secureOf(t), provided)) return 'forbidden' as const;
    return null;
  };

  const json = async (c: Context<Env>): Promise<Record<string, unknown> | null> => {
    if (!(c.req.header('content-type') ?? '').startsWith('application/json')) return null;
    try {
      const v = await c.req.json();
      return v && typeof v === 'object' ? (v as Record<string, unknown>) : null;
    } catch {
      return null;
    }
  };

  const setFlowCookie = (c: Context<Env>, id: string) =>
    setCookie(c, FLOW_COOKIE, id, {
      path: '/',
      httpOnly: true,
      secure: secureOf(c.get('tenant')),
      sameSite: 'Lax',
      maxAge: 600,
      ...(secureOf(c.get('tenant')) ? { prefix: 'host' as const } : {})
    });
  const flowCookie = (c: Context<Env>) => getCookie(c, FLOW_COOKIE, secureOf(c.get('tenant')) ? 'host' : undefined);
  const clearFlowCookie = (c: Context<Env>) =>
    deleteCookie(c, FLOW_COOKIE, {
      path: '/',
      secure: secureOf(c.get('tenant')),
      ...(secureOf(c.get('tenant')) ? { prefix: 'host' as const } : {})
    });

  const usableChallenge = async (c: Context<Env>) =>
    assertUsable(await findChallenge(db, c.get('tenant'), c.req.param('code') ?? ''), new Date());

  const jsonError = (c: Context<Env>, e: unknown) => {
    if (e instanceof LinkError) return c.json({ error: LINK_ERRORS[e.code] }, 400);
    console.error('[mc-auth] request failed', e);
    return c.json({ error: '処理に失敗しました。時間をおいてやり直してください。' }, 500);
  };

  // ---- Google Workspace ----------------------------------------------------

  app.post('/:code{[A-Za-z0-9]{6}}/google', async (c) => {
    const t = c.get('tenant');
    const form = await c.req.parseBody();
    if (await guard(c, typeof form.csrf === 'string' ? form.csrf : null)) return message(c, '画面を開き直してやり直してください。', 403);
    const clientId = t.google?.clientId;
    const secret = cfg.secrets.googleClientSecret.get(t.id);
    if (!t.methods.includes('google-workspace') || !clientId || !secret) return message(c, 'Google サインインは準備中です。');
    let ch: Challenge;
    try {
      ch = await usableChallenge(c);
    } catch (e) {
      if (e instanceof LinkError) return message(c, LINK_ERRORS[e.code]);
      throw e;
    }
    const flowId = randomToken();
    const data = { state: randomToken(), nonce: randomToken(), verifier: randomToken(48) };
    await createFlow(db, { id: flowId, tenantId: t.id, challengeCode: ch.code, kind: 'google', data });
    setFlowCookie(c, flowId);
    return c.redirect(
      google.authorizationUrl({
        clientId,
        redirectUri: `${t.origin}/auth/google/callback`,
        state: data.state,
        nonce: data.nonce,
        codeVerifier: data.verifier,
        hostedDomain: t.google!.hostedDomain
      }),
      303
    );
  });

  app.get('/auth/google/callback', async (c) => {
    const t = c.get('tenant');
    const id = flowCookie(c);
    clearFlowCookie(c);
    const flow = id ? await takeFlow(db, id, t, 'google') : null;
    const state = c.req.query('state') ?? '';
    if (!flow || !safeEqual(state, String(flow.data.state))) {
      return message(c, 'サインインの途中の情報が見つかりません。登録用のURLを開き直してください。');
    }
    if (c.req.query('error') || !c.req.query('code')) return message(c, 'サインインが取り消されました。登録用のURLを開き直してください。');
    const clientId = t.google?.clientId;
    const secret = cfg.secrets.googleClientSecret.get(t.id);
    if (!clientId || !secret || !t.google) return message(c, 'Google サインインは準備中です。');

    let claims: JWTPayload;
    try {
      const idToken = await g.exchangeCode({
        code: c.req.query('code')!,
        clientId,
        clientSecret: secret,
        redirectUri: `${t.origin}/auth/google/callback`,
        codeVerifier: String(flow.data.verifier)
      });
      claims = await g.verifyIdToken(idToken, clientId);
    } catch (e) {
      console.error('[mc-auth] google sign-in failed', e);
      return message(c, 'Google との通信に失敗しました。登録用のURLを開き直してください。');
    }
    const check = google.checkGoogleClaims(claims, {
      nonce: String(flow.data.nonce),
      hostedDomain: t.google.hostedDomain,
      denyEmails: (await listDenyEmails(db, t.id)).map((r) => r.email)
    });
    if (!check.ok) {
      await audit(db, { tenantId: t.id, actor: 'google', action: 'google_rejected', detail: { reason: check.reason, email: claims.email ?? null } });
      return message(c, GOOGLE_ERRORS[check.reason] ?? 'このアカウントでは登録できません。', 403);
    }
    try {
      const now = new Date();
      const r = await withTx(db, async (tx) => {
        const user = await upsertGoogleUser(tx, t, check.identity, now);
        if (user.revokedAt) throw new LinkError('user_revoked');
        return consumeAndLink(tx, t, flow.challengeCode, user.id, `google:${check.identity.email}`, now);
      });
      return message(c, done(t, r), 200);
    } catch (e) {
      if (e instanceof LinkError) return message(c, LINK_ERRORS[e.code]);
      throw e;
    }
  });

  // ---- invite + passkey ----------------------------------------------------

  const passkeyGuard = async (c: Context<Env>) => {
    const t = c.get('tenant');
    if (!t.methods.includes('invite-passkey')) return c.json({ error: 'この団体ではパスキーを使いません。' }, 404);
    if (await guard(c, c.req.header('x-csrf-token'))) return c.json({ error: '画面を開き直してやり直してください。' }, 403);
    return null;
  };

  app.post('/:code{[A-Za-z0-9]{6}}/passkey/register/options', async (c) => {
    const blocked = await passkeyGuard(c);
    if (blocked) return blocked;
    const t = c.get('tenant');
    const body = await json(c);
    try {
      const ch = await usableChallenge(c);
      const inviteId = await findUsableInvite(db, t, typeof body?.invite === 'string' ? body.invite : '');
      if (!inviteId) throw new LinkError('invite_invalid');
      const userId = new Uint8Array(randomBytes(32));
      const options = await generateRegistrationOptions({
        rpName: t.passkey.rpName,
        rpID: t.passkey.rpId,
        userName: ch.mcName,
        userDisplayName: ch.mcName,
        userID: userId,
        attestationType: 'none',
        authenticatorSelection: { residentKey: 'required', userVerification: 'required' },
        timeout: 120_000
      });
      const flowId = randomToken();
      await createFlow(db, {
        id: flowId,
        tenantId: t.id,
        challengeCode: ch.code,
        kind: 'passkey-register',
        data: { inviteId, challenge: options.challenge, userHandle: Buffer.from(userId).toString('base64url') }
      });
      setFlowCookie(c, flowId);
      return c.json(options);
    } catch (e) {
      return jsonError(c, e);
    }
  });

  app.post('/:code{[A-Za-z0-9]{6}}/passkey/register/verify', async (c) => {
    const blocked = await passkeyGuard(c);
    if (blocked) return blocked;
    const t = c.get('tenant');
    const body = await json(c);
    const id = flowCookie(c);
    clearFlowCookie(c);
    const flow = id ? await takeFlow(db, id, t, 'passkey-register') : null;
    if (!flow || flow.challengeCode !== c.req.param('code')) return c.json({ error: '最初からやり直してください。' }, 400);
    try {
      const v = await wa.verifyRegistrationResponse({
        response: body?.response as Parameters<typeof verifyRegistrationResponse>[0]['response'],
        expectedChallenge: String(flow.data.challenge),
        expectedOrigin: t.origin,
        expectedRPID: t.passkey.rpId,
        requireUserVerification: true
      });
      if (!v.verified) return c.json({ error: 'パスキーを確認できませんでした。' }, 400);
      const cred = v.registrationInfo.credential;
      const now = new Date();
      const r = await withTx(db, async (tx) => {
        const ch = assertUsable(await findChallenge(tx, t, flow.challengeCode), now);
        const userId = await createPasskeyUser(
          tx,
          t,
          {
            userHandle: String(flow.data.userHandle),
            displayName: ch.mcName,
            credentialId: cred.id,
            publicKey: cred.publicKey,
            counter: cred.counter,
            transports: cred.transports ?? []
          },
          now
        );
        await consumeInvite(tx, t, String(flow.data.inviteId), userId, now);
        await audit(tx, { tenantId: t.id, actor: `passkey:${userId}`, action: 'passkey_register', detail: { inviteId: flow.data.inviteId } });
        return consumeAndLink(tx, t, flow.challengeCode, userId, `passkey:${userId}`, now);
      });
      return c.json({ ok: true, message: done(t, r) });
    } catch (e) {
      if (!(e instanceof LinkError)) {
        console.error('[mc-auth] passkey registration failed', e);
        return c.json({ error: 'パスキーを確認できませんでした。' }, 400);
      }
      return jsonError(c, e);
    }
  });

  app.post('/:code{[A-Za-z0-9]{6}}/passkey/login/options', async (c) => {
    const blocked = await passkeyGuard(c);
    if (blocked) return blocked;
    const t = c.get('tenant');
    try {
      const ch = await usableChallenge(c);
      const options = await generateAuthenticationOptions({
        rpID: t.passkey.rpId,
        userVerification: 'required',
        timeout: 120_000
      });
      const flowId = randomToken();
      await createFlow(db, { id: flowId, tenantId: t.id, challengeCode: ch.code, kind: 'passkey-login', data: { challenge: options.challenge } });
      setFlowCookie(c, flowId);
      return c.json(options);
    } catch (e) {
      return jsonError(c, e);
    }
  });

  app.post('/:code{[A-Za-z0-9]{6}}/passkey/login/verify', async (c) => {
    const blocked = await passkeyGuard(c);
    if (blocked) return blocked;
    const t = c.get('tenant');
    const body = await json(c);
    const id = flowCookie(c);
    clearFlowCookie(c);
    const flow = id ? await takeFlow(db, id, t, 'passkey-login') : null;
    if (!flow || flow.challengeCode !== c.req.param('code')) return c.json({ error: '最初からやり直してください。' }, 400);
    const response = body?.response as Parameters<typeof verifyAuthenticationResponse>[0]['response'] | undefined;
    const pk = typeof response?.id === 'string' ? await findPasskey(db, t, response.id) : null;
    if (!pk || !response) return c.json({ error: 'このパスキーは登録されていません。はじめての人は招待コードで登録してください。' }, 400);
    if (pk.userRevoked) return c.json({ error: LINK_ERRORS.user_revoked }, 403);
    try {
      const v = await wa.verifyAuthenticationResponse({
        response,
        expectedChallenge: String(flow.data.challenge),
        expectedOrigin: t.origin,
        expectedRPID: t.passkey.rpId,
        credential: { id: pk.id, publicKey: pk.publicKey, counter: pk.counter, transports: pk.transports },
        requireUserVerification: true
      });
      if (!v.verified) return c.json({ error: 'パスキーを確認できませんでした。' }, 400);
      const now = new Date();
      const r = await withTx(db, async (tx) => {
        await updatePasskeyCounter(tx, pk.id, v.authenticationInfo.newCounter, now);
        return consumeAndLink(tx, t, flow.challengeCode, pk.userId, `passkey:${pk.userId}`, now);
      });
      return c.json({ ok: true, message: done(t, r) });
    } catch (e) {
      if (!(e instanceof LinkError)) {
        console.error('[mc-auth] passkey sign-in failed', e);
        return c.json({ error: 'パスキーを確認できませんでした。' }, 400);
      }
      return jsonError(c, e);
    }
  });

  app.onError((e, c) => {
    console.error('[mc-auth] unhandled', e);
    return c.text('Internal Server Error', 500);
  });

  return app;
};
