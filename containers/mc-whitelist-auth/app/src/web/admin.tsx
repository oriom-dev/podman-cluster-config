import { Hono, type Context } from 'hono';
import { deleteCookie, getCookie, setCookie } from 'hono/cookie';
import type { Child } from 'hono/jsx';
import type { Config, Tenant } from '../config.ts';
import type { Db } from '../db.ts';
import {
  addDenyEmail,
  cancelInvite,
  issueInvite,
  listAudit,
  listDenyEmails,
  listInvites,
  listLinks,
  listUsers,
  removeDenyEmail,
  revokeLink,
  revokeTenant,
  revokeUser,
  tenantCounts
} from '../service.ts';
import { randomToken, RateLimiter, rateKey, safeEqual } from '../util.ts';
import { clientIp, fmtDate, Layout, securityHeaders } from './common.tsx';

/**
 * Admin port: published on the host's 127.0.0.1 only (reach it with an SSH tunnel),
 * never behind Caddy. Signing in needs the admin token (a sops secret) because other
 * accounts on the host can reach loopback too. Sessions live in memory (12 h) and end
 * on restart. Every form carries the session's CSRF token, the cookie is
 * SameSite=Strict, and POSTs must come from the same origin.
 */
const SESSION_COOKIE = 'mca_admin';
const SESSION_MS = 12 * 3_600_000;

type Session = { csrf: string; expires: number };
type Env = { Variables: { session: Session } };

export const adminApp = (db: Db, cfg: Config) => {
  const sessions = new Map<string, Session>();
  const logins = new RateLimiter(5, 60_000);
  const app = new Hono<Env>();
  app.use('*', securityHeaders({ hsts: false }));

  const page = (title: string, body: Child) => (
    <Layout title={`mc-auth 管理: ${title}`}>
      <nav>
        <a href='/'>団体</a> · <a href='/audit'>監査ログ</a>
      </nav>
      <h1>{title}</h1>
      {body}
    </Layout>
  );

  const sameHostOrigin = (c: Context) => {
    const origin = c.req.header('origin');
    if (origin === undefined) return c.req.header('sec-fetch-site') === 'same-origin';
    try {
      return new URL(origin).host === c.req.header('host');
    } catch {
      return false;
    }
  };

  app.get('/healthz', (c) => c.text('ok'));
  app.get('/static/style.css', (c) => c.body(STYLE, 200, { 'Content-Type': 'text/css; charset=utf-8' }));

  app.get('/login', (c) =>
    c.html(
      <Layout title='mc-auth 管理: サインイン'>
        <h1>管理画面</h1>
        {cfg.secrets.adminToken ? (
          <form method='post' action='/login'>
            <label>
              管理トークン <input type='password' name='token' autocomplete='current-password' required />
            </label>
            <button type='submit'>サインイン</button>
          </form>
        ) : (
          <p class='warning'>管理トークン（sops の mc-auth-admin-token）が設定されていません。README を見てください。</p>
        )}
      </Layout>
    )
  );

  app.post('/login', async (c) => {
    const ip = clientIp(c, null);
    if (!logins.take(rateKey(ip))) return c.text('Too Many Requests', 429);
    if (!sameHostOrigin(c)) return c.text('Forbidden', 403);
    const form = await c.req.parseBody();
    const token = typeof form.token === 'string' ? form.token : '';
    if (!cfg.secrets.adminToken || !safeEqual(token, cfg.secrets.adminToken)) {
      await db.query("INSERT INTO mca_audit (actor, action, detail) VALUES ('admin', 'admin_login_failed', $1)", [
        JSON.stringify({ ip })
      ]);
      return c.text('Unauthorized', 401);
    }
    const sid = randomToken();
    sessions.set(sid, { csrf: randomToken(), expires: Date.now() + SESSION_MS });
    setCookie(c, SESSION_COOKIE, sid, { path: '/', httpOnly: true, sameSite: 'Strict', maxAge: SESSION_MS / 1000 });
    return c.redirect('/', 303);
  });

  // Everything below needs a session; POSTs also need the CSRF token and same origin.
  app.use('*', async (c, next) => {
    const sid = getCookie(c, SESSION_COOKIE);
    const s = sid ? sessions.get(sid) : undefined;
    if (!s || s.expires < Date.now()) {
      if (sid) sessions.delete(sid);
      return c.redirect('/login', 303);
    }
    if (c.req.method === 'POST') {
      const form = await c.req.parseBody();
      if (!sameHostOrigin(c) || typeof form.csrf !== 'string' || !safeEqual(form.csrf, s.csrf)) {
        return c.text('Forbidden', 403);
      }
    }
    c.set('session', s);
    await next();
  });

  const tenantOf = (c: Context): Tenant | undefined => cfg.tenants.find((t) => t.id === c.req.param('tenant'));
  const Csrf = (props: { c: Context<Env> }) => <input type='hidden' name='csrf' value={props.c.get('session').csrf} />;

  app.post('/logout', (c) => {
    const sid = getCookie(c, SESSION_COOKIE);
    if (sid) sessions.delete(sid);
    deleteCookie(c, SESSION_COOKIE, { path: '/' });
    return c.redirect('/login', 303);
  });

  app.get('/', async (c) => {
    const rows = await Promise.all(cfg.tenants.map(async (t) => ({ t, n: await tenantCounts(db, t.id) })));
    return c.html(
      page(
        '団体',
        <>
          <table>
            <tr>
              <th>団体</th>
              <th>接続先</th>
              <th>認証方法</th>
              <th>有効な登録</th>
              <th>人</th>
              <th>未使用の招待</th>
            </tr>
            {rows.map(({ t, n }) => (
              <tr>
                <td>
                  <a href={`/t/${t.id}`}>{t.name}</a>
                </td>
                <td>{t.hosts.join(', ')}</td>
                <td>{t.methods.join(', ')}</td>
                <td>{n.links}</td>
                <td>{n.users}</td>
                <td>{n.invites}</td>
              </tr>
            ))}
          </table>
          <form method='post' action='/logout'>
            <Csrf c={c} />
            <button type='submit'>サインアウト</button>
          </form>
        </>
      )
    );
  });

  app.get('/t/:tenant', async (c) => {
    const t = tenantOf(c);
    if (!t) return c.notFound();
    const [links, users, invites, denied] = await Promise.all([
      listLinks(db, t.id),
      listUsers(db, t.id),
      listInvites(db, t.id),
      t.google ? listDenyEmails(db, t.id) : Promise.resolve([])
    ]);
    const notice = c.req.query('notice');
    const now = new Date();
    return c.html(
      page(
        t.name,
        <>
          {notice && <p class='notice'>{notice}</p>}
          <p>
            接続先: {t.hosts.join(', ')} / 認証ページ: {t.origin} / 期限:{' '}
            {t.renewal ? `毎年 ${t.renewal.month}月${t.renewal.day}日に再認証` : 'なし'} / 1人あたり最大 {t.maxAccountsPerUser} アカウント
          </p>

          <h2>登録（Minecraft アカウント）</h2>
          <table>
            <tr>
              <th>名前</th>
              <th>UUID</th>
              <th>人</th>
              <th>登録</th>
              <th>期限</th>
              <th>状態</th>
              <th></th>
            </tr>
            {links.map((l) => {
              const state = l.revoked_at
                ? `失効（${l.revoke_reason ?? ''}）`
                : l.expires_at && l.expires_at <= now
                  ? '期限切れ'
                  : '有効';
              return (
                <tr>
                  <td>{l.mc_name}</td>
                  <td>
                    <code>{l.mc_uuid}</code>
                  </td>
                  <td>{l.user_label}</td>
                  <td>{fmtDate(l.renewed_at)}</td>
                  <td>{fmtDate(l.expires_at)}</td>
                  <td>{state}</td>
                  <td>
                    {!l.revoked_at && (
                      <form method='post' action={`/t/${t.id}/links/${l.id}/revoke`}>
                        <Csrf c={c} />
                        <button type='submit'>失効（再認証で戻れる）</button>
                      </form>
                    )}
                  </td>
                </tr>
              );
            })}
          </table>

          <h2>人</h2>
          <table>
            <tr>
              <th>方法</th>
              <th>メール / 表示名</th>
              <th>作成</th>
              <th>最後の認証</th>
              <th>有効な登録</th>
              <th></th>
            </tr>
            {users.map((u) => (
              <tr>
                <td>{u.kind}</td>
                <td>{u.email ?? u.display_name}</td>
                <td>{fmtDate(u.created_at)}</td>
                <td>{fmtDate(u.last_login_at)}</td>
                <td>{u.links}</td>
                <td>
                  {u.revoked_at ? (
                    `停止（${fmtDate(u.revoked_at)}）`
                  ) : (
                    <form method='post' action={`/t/${t.id}/users/${u.id}/revoke`}>
                      <Csrf c={c} />
                      <button type='submit'>この人を停止（全登録を失効、再認証も不可）</button>
                    </form>
                  )}
                </td>
              </tr>
            ))}
          </table>

          {t.methods.includes('invite-passkey') && (
            <>
              <h2>招待コード</h2>
              <form method='post' action={`/t/${t.id}/invites`}>
                <Csrf c={c} />
                <label>
                  メモ（誰に渡すか） <input name='note' maxlength={200} />
                </label>
                <button type='submit'>招待コードを発行</button>
              </form>
              <table>
                <tr>
                  <th>メモ</th>
                  <th>発行</th>
                  <th>期限</th>
                  <th>状態</th>
                  <th></th>
                </tr>
                {invites.map((i) => {
                  const live = !i.used_at && !i.canceled_at && i.expires_at > now;
                  return (
                    <tr>
                      <td>{i.note}</td>
                      <td>{fmtDate(i.created_at)}</td>
                      <td>{fmtDate(i.expires_at)}</td>
                      <td>{i.used_at ? `使用済み（${fmtDate(i.used_at)}）` : i.canceled_at ? '取り消し' : live ? '未使用' : '期限切れ'}</td>
                      <td>
                        {live && (
                          <form method='post' action={`/t/${t.id}/invites/${i.id}/cancel`}>
                            <Csrf c={c} />
                            <button type='submit'>取り消す</button>
                          </form>
                        )}
                      </td>
                    </tr>
                  );
                })}
              </table>
            </>
          )}

          {t.google && (
            <>
              <h2>サインインさせないアドレス（@{t.google.hostedDomain}）</h2>
              <p>共有アカウントやグループ用のアカウント（団体の代表アドレスなど）は、ここに足すと Google で登録できなくなります。</p>
              <form method='post' action={`/t/${t.id}/deny`}>
                <Csrf c={c} />
                <label>
                  アドレス <input name='email' type='email' required maxlength={254} />
                </label>{' '}
                <label>
                  メモ <input name='note' maxlength={200} />
                </label>{' '}
                <label>
                  <input type='checkbox' name='revoke' value='1' checked /> このアドレスの人の今の登録もすぐ失効させる
                </label>{' '}
                <button type='submit'>追加</button>
              </form>
              <table>
                <tr>
                  <th>アドレス</th>
                  <th>メモ</th>
                  <th>追加</th>
                  <th></th>
                </tr>
                {denied.map((d) => (
                  <tr>
                    <td>{d.email}</td>
                    <td>{d.note}</td>
                    <td>{fmtDate(d.created_at)}</td>
                    <td>
                      <form method='post' action={`/t/${t.id}/deny/remove`}>
                        <Csrf c={c} />
                        <input type='hidden' name='email' value={d.email} />
                        <button type='submit'>外す</button>
                      </form>
                    </td>
                  </tr>
                ))}
              </table>
            </>
          )}

          <h2>団体全体</h2>
          <form method='post' action={`/t/${t.id}/revoke-all`}>
            <Csrf c={c} />
            <label>
              確認のため団体ID（{t.id}）を入力 <input name='confirm' required />
            </label>
            <button type='submit'>この団体の登録をすべて失効（全員が再認証）</button>
          </form>
        </>
      )
    );
  });

  const back = (c: Context, t: Tenant, notice: string) => c.redirect(`/t/${t.id}?notice=${encodeURIComponent(notice)}`, 303);

  app.post('/t/:tenant/links/:id/revoke', async (c) => {
    const t = tenantOf(c);
    if (!t) return c.notFound();
    const ok = await revokeLink(db, t.id, c.req.param('id'), 'admin');
    return back(c, t, ok ? '登録を失効しました。' : '対象が見つかりません。');
  });

  app.post('/t/:tenant/users/:id/revoke', async (c) => {
    const t = tenantOf(c);
    if (!t) return c.notFound();
    const ok = await revokeUser(db, t.id, c.req.param('id'), 'admin');
    return back(c, t, ok ? 'この人を停止しました。' : '対象が見つかりません。');
  });

  app.post('/t/:tenant/revoke-all', async (c) => {
    const t = tenantOf(c);
    if (!t) return c.notFound();
    const form = await c.req.parseBody();
    if (form.confirm !== t.id) return back(c, t, '団体IDが一致しないため、何もしませんでした。');
    const n = await revokeTenant(db, t.id, 'admin');
    return back(c, t, `${n} 件の登録を失効しました。`);
  });

  app.post('/t/:tenant/invites', async (c) => {
    const t = tenantOf(c);
    if (!t || !t.methods.includes('invite-passkey')) return c.notFound();
    const form = await c.req.parseBody();
    const note = typeof form.note === 'string' ? form.note : '';
    const { code, expiresAt } = await issueInvite(db, t, note, 'admin');
    // Shown once, in this no-store response (not in a URL); only its hash is stored.
    return c.html(
      page(
        `${t.name}: 招待コード`,
        <>
          <p class='notice'>
            招待コード: <code class='big'>{code}</code>
          </p>
          <p>
            メモ: {note || '—'} / 期限: {fmtDate(expiresAt)}（1回限り）。この画面を閉じると、もう表示できません。
          </p>
          <p>
            <a href={`/t/${t.id}`}>戻る</a>
          </p>
        </>
      )
    );
  });

  app.post('/t/:tenant/deny', async (c) => {
    const t = tenantOf(c);
    if (!t || !t.google) return c.notFound();
    const form = await c.req.parseBody();
    const email = typeof form.email === 'string' ? form.email : '';
    const note = typeof form.note === 'string' ? form.note : '';
    const r = await addDenyEmail(db, t, email, note, form.revoke === '1', 'admin');
    if (!r) return back(c, t, `@${t.google.hostedDomain} のアドレスを入れてください。何も変えていません。`);
    const msg = r.added ? `${r.email} を追加しました。` : `${r.email} はすでに入っています。`;
    return back(c, t, r.revoked > 0 ? `${msg}今の登録 ${r.revoked} 件を失効しました。` : msg);
  });

  app.post('/t/:tenant/deny/remove', async (c) => {
    const t = tenantOf(c);
    if (!t || !t.google) return c.notFound();
    const form = await c.req.parseBody();
    const ok = await removeDenyEmail(db, t.id, typeof form.email === 'string' ? form.email : '', 'admin');
    return back(c, t, ok ? '外しました。失効した登録は戻りません（その人がもう一度サインインすれば登録できます）。' : '対象が見つかりません。');
  });

  app.post('/t/:tenant/invites/:id/cancel', async (c) => {
    const t = tenantOf(c);
    if (!t) return c.notFound();
    const ok = await cancelInvite(db, t.id, c.req.param('id'), 'admin');
    return back(c, t, ok ? '招待コードを取り消しました。' : '対象が見つかりません。');
  });

  app.get('/audit', async (c) => {
    const rows = await listAudit(db);
    return c.html(
      page(
        '監査ログ（新しい順 200 件）',
        <table>
          <tr>
            <th>日時</th>
            <th>団体</th>
            <th>誰が</th>
            <th>何を</th>
            <th>詳細</th>
          </tr>
          {rows.map((r) => (
            <tr>
              <td>{fmtDate(r.at)}</td>
              <td>{r.tenant_id ?? ''}</td>
              <td>{r.actor}</td>
              <td>{r.action}</td>
              <td>
                <code>{JSON.stringify(r.detail)}</code>
              </td>
            </tr>
          ))}
        </table>
      )
    );
  });

  app.onError((e, c) => {
    console.error('[mc-auth] admin request failed', e);
    return c.text('Internal Server Error', 500);
  });
  return app;
};

export const STYLE = `
body { font-family: system-ui, sans-serif; margin: 0; background: #f6f7f9; color: #1d1f23; }
main { max-width: 56rem; margin: 0 auto; padding: 1.5rem 1rem; }
h1 { font-size: 1.4rem; } h2 { font-size: 1.1rem; margin-top: 2rem; }
section { background: #fff; border: 1px solid #dde1e6; border-radius: 8px; padding: 1rem; margin: 1rem 0; }
button { font: inherit; padding: .5rem 1rem; border-radius: 6px; border: 1px solid #3b5bdb; background: #3b5bdb; color: #fff; cursor: pointer; }
input { font: inherit; padding: .4rem; margin: 0 .5rem; }
table { border-collapse: collapse; width: 100%; background: #fff; font-size: .9rem; }
th, td { border: 1px solid #dde1e6; padding: .3rem .5rem; text-align: left; vertical-align: top; }
td form { margin: 0; } td button { padding: .2rem .5rem; font-size: .8rem; }
.warning { color: #b02a37; } .note { color: #555; font-size: .9rem; } .notice { background: #e7f5ff; padding: .5rem; }
code.big { font-size: 1.3rem; }
@media (prefers-color-scheme: dark) {
  body { background: #16181c; color: #e6e8eb; }
  section, table { background: #1f2227; border-color: #33373d; } th, td { border-color: #33373d; }
  .note { color: #aab; } .notice { background: #1c3550; }
}
`;
