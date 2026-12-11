import type { Config, Tenant } from './config.ts';
import { tenantByHost } from './config.ts';
import { audit, withTx, type Db, type Queryable, type Tx } from './db.ts';
import {
  CHALLENGE_CODE_RE,
  newChallengeCode,
  newInviteCode,
  nextRenewal,
  normalizeHost,
  normalizeInviteCode,
  normalizeMcName,
  normalizeUuid,
  sha256
} from './util.ts';

export const CHALLENGE_TTL_MS = 10 * 60_000;
/** A pending challenge is handed out again while it has at least this long left. */
const CHALLENGE_REUSE_MIN_LEFT_MS = 3 * 60_000;
/** New challenges per player and tenant per hour. */
const CHALLENGES_PER_HOUR = 12;
export const INVITE_TTL_MS = 7 * 86_400_000;

export type AuthzRequest = { uuid: string; username: string; host: string; server?: string | undefined };

export type AuthzResult =
  | { allowed: true; tenant: string; servers: string[]; defaultServer: string | null; expiresAt: string | null }
  | {
      allowed: false;
      reason: 'invalid_request' | 'unknown_host' | 'not_linked' | 'expired' | 'server_not_allowed' | 'rate_limited';
      tenant?: string;
      /** Text for the disconnect screen. */
      message: string;
      url?: string;
      code?: string;
      expiresAt?: string;
    };

export type Challenge = {
  code: string;
  tenantId: string;
  mcUuid: string;
  mcName: string;
  host: string;
  expiresAt: Date;
  consumedAt: Date | null;
};

export class LinkError extends Error {
  constructor(
    readonly code:
      | 'challenge_invalid'
      | 'challenge_expired'
      | 'challenge_used'
      | 'too_many_accounts'
      | 'linked_to_other'
      | 'user_revoked'
      | 'invite_invalid'
  ) {
    super(code);
  }
}

type LiveLink = { id: string; user_id: string; expires_at: Date | null; user_revoked: boolean };

const liveLink = async (q: Queryable, tenantId: string, uuid: string): Promise<LiveLink | null> => {
  const { rows } = await q.query<LiveLink>(
    `SELECT l.id, l.user_id, l.expires_at, (u.revoked_at IS NOT NULL) AS user_revoked
       FROM mca_link l JOIN mca_user u ON u.id = l.user_id
      WHERE l.tenant_id = $1 AND l.mc_uuid = $2 AND l.revoked_at IS NULL`,
    [tenantId, uuid]
  );
  return rows[0] ?? null;
};

const isValid = (l: LiveLink, now: Date) => !l.user_revoked && (l.expires_at === null || l.expires_at > now);

/**
 * Decision for one login (or server switch) reported by Velocity. Unknown hosts and
 * servers outside the tenant are refused without a challenge; a player without a valid
 * link gets a one-time code (reused while it is fresh) and the URL to sign in at.
 */
export const authorize = async (db: Db, cfg: Config, req: AuthzRequest, now = new Date()): Promise<AuthzResult> => {
  const uuid = normalizeUuid(req.uuid);
  const host = normalizeHost(req.host);
  if (!uuid || !host) return { allowed: false, reason: 'invalid_request', message: '接続情報が正しくありません。' };
  const tenant = tenantByHost(cfg.tenants, host);
  if (!tenant) {
    return { allowed: false, reason: 'unknown_host', message: 'このアドレスでは参加できません。案内されたアドレスで接続してください。' };
  }
  if (req.server !== undefined && !tenant.servers.includes(req.server)) {
    return { allowed: false, reason: 'server_not_allowed', tenant: tenant.id, message: 'このサーバーには入れません。' };
  }

  const link = await liveLink(db, tenant.id, uuid);
  if (link && isValid(link, now)) {
    return {
      allowed: true,
      tenant: tenant.id,
      servers: tenant.servers,
      defaultServer: tenant.defaultServer,
      expiresAt: link.expires_at?.toISOString() ?? null
    };
  }
  const reason = link && !link.user_revoked ? 'expired' : 'not_linked';
  const challenge = await issueChallenge(db, tenant, uuid, normalizeMcName(req.username), host, now);
  if (!challenge) {
    return {
      allowed: false,
      reason: 'rate_limited',
      tenant: tenant.id,
      message: '認証の案内を出しすぎました。しばらくしてから接続し直してください。'
    };
  }
  const url = `${tenant.origin}/${challenge.code}`;
  const lead = reason === 'expired' ? '登録の期限が切れました。もう一度認証してください。' : 'このサーバーに参加するには認証が必要です。';
  return {
    allowed: false,
    reason,
    tenant: tenant.id,
    message: `${lead}\n10分以内に次のURLを開いてください:\n${url}`,
    url,
    code: challenge.code,
    expiresAt: challenge.expiresAt.toISOString()
  };
};

const rowToChallenge = (r: Record<string, unknown>): Challenge => ({
  code: r.code as string,
  tenantId: r.tenant_id as string,
  mcUuid: r.mc_uuid as string,
  mcName: r.mc_name as string,
  host: r.host as string,
  expiresAt: r.expires_at as Date,
  consumedAt: (r.consumed_at as Date | null) ?? null
});

/** Returns a fresh or reused challenge, or null when the player hit the hourly limit. */
export const issueChallenge = async (
  db: Db,
  tenant: Tenant,
  uuid: string,
  mcName: string,
  host: string,
  now: Date
): Promise<Challenge | null> => {
  const pending = await db.query(
    `SELECT * FROM mca_challenge
      WHERE tenant_id = $1 AND mc_uuid = $2 AND consumed_at IS NULL AND expires_at > $3
      ORDER BY expires_at DESC LIMIT 1`,
    [tenant.id, uuid, new Date(now.getTime() + CHALLENGE_REUSE_MIN_LEFT_MS)]
  );
  if (pending.rows[0]) return rowToChallenge(pending.rows[0]);

  const recent = await db.query<{ n: string }>(
    `SELECT count(*) AS n FROM mca_challenge WHERE tenant_id = $1 AND mc_uuid = $2 AND created_at > $3`,
    [tenant.id, uuid, new Date(now.getTime() - 3_600_000)]
  );
  if (Number(recent.rows[0]?.n ?? 0) >= CHALLENGES_PER_HOUR) return null;

  for (let attempt = 0; attempt < 8; attempt += 1) {
    const { rows } = await db.query(
      `INSERT INTO mca_challenge (code, tenant_id, mc_uuid, mc_name, host, created_at, expires_at)
       VALUES ($1, $2, $3, $4, $5, $6, $7) ON CONFLICT (code) DO NOTHING RETURNING *`,
      [newChallengeCode(), tenant.id, uuid, mcName, host, now, new Date(now.getTime() + CHALLENGE_TTL_MS)]
    );
    if (rows[0]) return rowToChallenge(rows[0]);
  }
  throw new Error('could not allocate a challenge code');
};

/** The challenge as shown on its page; null when the code is malformed or belongs to another tenant. */
export const findChallenge = async (q: Queryable, tenant: Tenant, code: string): Promise<Challenge | null> => {
  if (!CHALLENGE_CODE_RE.test(code)) return null;
  const { rows } = await q.query('SELECT * FROM mca_challenge WHERE code = $1 AND tenant_id = $2', [code, tenant.id]);
  return rows[0] ? rowToChallenge(rows[0]) : null;
};

/** Throws a LinkError unless the challenge can still be used. */
export const assertUsable = (c: Challenge | null, now: Date): Challenge => {
  if (!c) throw new LinkError('challenge_invalid');
  if (c.consumedAt) throw new LinkError('challenge_used');
  if (c.expiresAt <= now) throw new LinkError('challenge_expired');
  return c;
};

/**
 * Inside the caller's transaction: uses up the challenge and links its player to the
 * signed-in user. Fails when the user is blocked, has too many accounts in the tenant,
 * or the player is validly linked to someone else.
 */
export const consumeAndLink = async (
  tx: Tx,
  tenant: Tenant,
  code: string,
  userId: string,
  actor: string,
  now = new Date()
): Promise<{ mcUuid: string; mcName: string; expiresAt: Date | null }> => {
  const { rows } = await tx.query('SELECT * FROM mca_challenge WHERE code = $1 AND tenant_id = $2 FOR UPDATE', [
    code,
    tenant.id
  ]);
  const c = assertUsable(rows[0] ? rowToChallenge(rows[0]) : null, now);

  const user = await tx.query<{ revoked_at: Date | null }>(
    'SELECT revoked_at FROM mca_user WHERE id = $1 AND tenant_id = $2 FOR UPDATE',
    [userId, tenant.id]
  );
  if (!user.rows[0] || user.rows[0].revoked_at) throw new LinkError('user_revoked');

  const others = await tx.query<{ n: string }>(
    `SELECT count(*) AS n FROM mca_link
      WHERE tenant_id = $1 AND user_id = $2 AND revoked_at IS NULL AND mc_uuid <> $3`,
    [tenant.id, userId, c.mcUuid]
  );
  if (Number(others.rows[0]?.n ?? 0) >= tenant.maxAccountsPerUser) throw new LinkError('too_many_accounts');

  const expiresAt = tenant.renewal ? nextRenewal(now, tenant.renewal) : null;
  const existing = await liveLink(tx, tenant.id, c.mcUuid);
  if (existing && existing.user_id === userId) {
    await tx.query('UPDATE mca_link SET mc_name = $2, renewed_at = $3, expires_at = $4 WHERE id = $1', [
      existing.id,
      c.mcName,
      now,
      expiresAt
    ]);
  } else {
    if (existing) {
      if (isValid(existing, now)) throw new LinkError('linked_to_other');
      await tx.query("UPDATE mca_link SET revoked_at = $2, revoke_reason = 'replaced' WHERE id = $1", [existing.id, now]);
    }
    await tx.query(
      `INSERT INTO mca_link (tenant_id, mc_uuid, mc_name, user_id, created_at, renewed_at, expires_at)
       VALUES ($1, $2, $3, $4, $5, $5, $6)`,
      [tenant.id, c.mcUuid, c.mcName, userId, now, expiresAt]
    );
  }
  await tx.query('UPDATE mca_challenge SET consumed_at = $2, consumed_by_user_id = $3 WHERE code = $1', [
    code,
    now,
    userId
  ]);
  await tx.query('UPDATE mca_user SET last_login_at = $2 WHERE id = $1', [userId, now]);
  await audit(tx, {
    tenantId: tenant.id,
    actor,
    action: 'link',
    detail: { userId, mcUuid: c.mcUuid, mcName: c.mcName, expiresAt: expiresAt?.toISOString() ?? null }
  });
  return { mcUuid: c.mcUuid, mcName: c.mcName, expiresAt };
};

// ---- users ------------------------------------------------------------------

export type User = { id: string; revokedAt: Date | null };

/** Google user by its stable `sub`; creates it on first sign-in and keeps the address current. */
export const upsertGoogleUser = async (
  tx: Tx,
  tenant: Tenant,
  g: { sub: string; email: string; name: string },
  now: Date
): Promise<User> => {
  const { rows } = await tx.query<{ id: string; revoked_at: Date | null }>(
    `INSERT INTO mca_user (tenant_id, kind, subject, email, display_name, created_at)
     VALUES ($1, 'google', $2, $3, $4, $5)
     ON CONFLICT (tenant_id, kind, subject) DO UPDATE SET email = EXCLUDED.email, display_name = EXCLUDED.display_name
     RETURNING id, revoked_at`,
    [tenant.id, g.sub, g.email, g.name.slice(0, 100), now]
  );
  const r = rows[0]!;
  return { id: r.id, revokedAt: r.revoked_at };
};

export const createPasskeyUser = async (
  tx: Tx,
  tenant: Tenant,
  p: { userHandle: string; displayName: string; credentialId: string; publicKey: Uint8Array; counter: number; transports: string[] },
  now: Date
): Promise<string> => {
  const { rows } = await tx.query<{ id: string }>(
    `INSERT INTO mca_user (tenant_id, kind, subject, display_name, created_at) VALUES ($1, 'passkey', $2, $3, $4) RETURNING id`,
    [tenant.id, p.userHandle, p.displayName.slice(0, 100), now]
  );
  const id = rows[0]!.id;
  await tx.query(
    'INSERT INTO mca_passkey (id, user_id, public_key, counter, transports, created_at) VALUES ($1, $2, $3, $4, $5, $6)',
    [p.credentialId, id, Buffer.from(p.publicKey), p.counter, p.transports, now]
  );
  return id;
};

export type StoredPasskey = {
  id: string;
  userId: string;
  publicKey: Uint8Array<ArrayBuffer>;
  counter: number;
  transports: string[];
  userRevoked: boolean;
};

export const findPasskey = async (q: Queryable, tenant: Tenant, credentialId: string): Promise<StoredPasskey | null> => {
  const { rows } = await q.query(
    `SELECT p.id, p.user_id, p.public_key, p.counter, p.transports, (u.revoked_at IS NOT NULL) AS user_revoked
       FROM mca_passkey p JOIN mca_user u ON u.id = p.user_id
      WHERE p.id = $1 AND u.tenant_id = $2`,
    [credentialId, tenant.id]
  );
  const r = rows[0];
  if (!r) return null;
  return {
    id: r.id,
    userId: r.user_id,
    publicKey: Uint8Array.from(r.public_key as Buffer),
    counter: Number(r.counter),
    transports: r.transports,
    userRevoked: r.user_revoked
  };
};

export const updatePasskeyCounter = async (tx: Tx, id: string, counter: number, now: Date): Promise<void> => {
  await tx.query('UPDATE mca_passkey SET counter = $2, last_used_at = $3 WHERE id = $1', [id, counter, now]);
};

// ---- invites ----------------------------------------------------------------

export const issueInvite = async (
  db: Db,
  tenant: Tenant,
  note: string,
  actor: string,
  now = new Date()
): Promise<{ code: string; expiresAt: Date }> => {
  if (!tenant.methods.includes('invite-passkey')) throw new Error(`${tenant.id} does not use invites`);
  const code = newInviteCode();
  const expiresAt = new Date(now.getTime() + INVITE_TTL_MS);
  const { rows } = await db.query<{ id: string }>(
    'INSERT INTO mca_invite (tenant_id, code_hash, note, created_at, expires_at) VALUES ($1, $2, $3, $4, $5) RETURNING id',
    [tenant.id, sha256(normalizeInviteCode(code)!), note.slice(0, 200), now, expiresAt]
  );
  await audit(db, { tenantId: tenant.id, actor, action: 'invite_issue', detail: { inviteId: rows[0]!.id, note } });
  return { code, expiresAt };
};

/** Id of an unused, unexpired invite for the code, or null. Does not use it up. */
export const findUsableInvite = async (q: Queryable, tenant: Tenant, code: string, now = new Date()): Promise<string | null> => {
  const norm = normalizeInviteCode(code);
  if (!norm) return null;
  const { rows } = await q.query<{ id: string }>(
    `SELECT id FROM mca_invite WHERE tenant_id = $1 AND code_hash = $2
        AND used_at IS NULL AND canceled_at IS NULL AND expires_at > $3`,
    [tenant.id, sha256(norm), now]
  );
  return rows[0]?.id ?? null;
};

/** Uses the invite up inside the caller's transaction (fails if someone else did first). */
export const consumeInvite = async (tx: Tx, tenant: Tenant, inviteId: string, userId: string, now: Date): Promise<void> => {
  const { rowCount } = await tx.query(
    `UPDATE mca_invite SET used_at = $3, used_by_user_id = $4
      WHERE id = $1 AND tenant_id = $2 AND used_at IS NULL AND canceled_at IS NULL AND expires_at > $3`,
    [inviteId, tenant.id, now, userId]
  );
  if (rowCount !== 1) throw new LinkError('invite_invalid');
};

// ---- sign-in flows ----------------------------------------------------------

export type Flow = { id: string; tenantId: string; challengeCode: string; kind: string; data: Record<string, unknown> };

export const FLOW_TTL_MS = 10 * 60_000;

export const createFlow = async (
  q: Queryable,
  f: Flow,
  now = new Date()
): Promise<void> => {
  await q.query(
    'INSERT INTO mca_flow (id, tenant_id, challenge_code, kind, data, expires_at) VALUES ($1, $2, $3, $4, $5, $6)',
    [f.id, f.tenantId, f.challengeCode, f.kind, JSON.stringify(f.data), new Date(now.getTime() + FLOW_TTL_MS)]
  );
};

/** Deletes and returns the flow (single use); null if unknown, expired or of another kind. */
export const takeFlow = async (q: Queryable, id: string, tenant: Tenant, kind: string, now = new Date()): Promise<Flow | null> => {
  const { rows } = await q.query(
    'DELETE FROM mca_flow WHERE id = $1 RETURNING tenant_id, challenge_code, kind, data, expires_at',
    [id]
  );
  const r = rows[0];
  if (!r || r.tenant_id !== tenant.id || r.kind !== kind || (r.expires_at as Date) <= now) return null;
  return { id, tenantId: r.tenant_id, challengeCode: r.challenge_code, kind: r.kind, data: r.data };
};

// ---- admin ------------------------------------------------------------------

export type LinkRow = {
  id: string;
  mc_uuid: string;
  mc_name: string;
  user_id: string;
  user_label: string;
  created_at: Date;
  renewed_at: Date;
  expires_at: Date | null;
  revoked_at: Date | null;
  revoke_reason: string | null;
};

export const listLinks = async (db: Db, tenantId: string): Promise<LinkRow[]> =>
  (
    await db.query<LinkRow>(
      `SELECT l.id, l.mc_uuid, l.mc_name, l.user_id,
              coalesce(u.email, u.display_name, '') || CASE WHEN u.revoked_at IS NOT NULL THEN '（停止中）' ELSE '' END AS user_label,
              l.created_at, l.renewed_at, l.expires_at, l.revoked_at, l.revoke_reason
         FROM mca_link l JOIN mca_user u ON u.id = l.user_id
        WHERE l.tenant_id = $1
        ORDER BY (l.revoked_at IS NULL) DESC, l.renewed_at DESC
        LIMIT 500`,
      [tenantId]
    )
  ).rows;

export type UserRow = {
  id: string;
  kind: string;
  email: string | null;
  display_name: string;
  created_at: Date;
  last_login_at: Date | null;
  revoked_at: Date | null;
  links: string;
};

export const listUsers = async (db: Db, tenantId: string): Promise<UserRow[]> =>
  (
    await db.query<UserRow>(
      `SELECT u.id, u.kind, u.email, u.display_name, u.created_at, u.last_login_at, u.revoked_at,
              (SELECT count(*) FROM mca_link l WHERE l.user_id = u.id AND l.revoked_at IS NULL) AS links
         FROM mca_user u WHERE u.tenant_id = $1 ORDER BY u.created_at DESC LIMIT 500`,
      [tenantId]
    )
  ).rows;

export type InviteRow = {
  id: string;
  note: string;
  created_at: Date;
  expires_at: Date;
  used_at: Date | null;
  canceled_at: Date | null;
};

export const listInvites = async (db: Db, tenantId: string): Promise<InviteRow[]> =>
  (
    await db.query<InviteRow>(
      `SELECT id, note, created_at, expires_at, used_at, canceled_at FROM mca_invite
        WHERE tenant_id = $1 ORDER BY created_at DESC LIMIT 200`,
      [tenantId]
    )
  ).rows;

export const tenantCounts = async (db: Db, tenantId: string, now = new Date()) => {
  const { rows } = await db.query<{ links: string; users: string; invites: string }>(
    `SELECT
       (SELECT count(*) FROM mca_link l JOIN mca_user u ON u.id = l.user_id
         WHERE l.tenant_id = $1 AND l.revoked_at IS NULL AND u.revoked_at IS NULL
           AND (l.expires_at IS NULL OR l.expires_at > $2)) AS links,
       (SELECT count(*) FROM mca_user WHERE tenant_id = $1 AND revoked_at IS NULL) AS users,
       (SELECT count(*) FROM mca_invite WHERE tenant_id = $1 AND used_at IS NULL AND canceled_at IS NULL AND expires_at > $2) AS invites`,
    [tenantId, now]
  );
  const r = rows[0]!;
  return { links: Number(r.links), users: Number(r.users), invites: Number(r.invites) };
};

/** Ends one player's access; the player may sign in again to get a new link. */
export const revokeLink = async (db: Db, tenantId: string, linkId: string, actor: string): Promise<boolean> => {
  const { rowCount } = await db.query(
    "UPDATE mca_link SET revoked_at = now(), revoke_reason = 'admin' WHERE id = $1 AND tenant_id = $2 AND revoked_at IS NULL",
    [linkId, tenantId]
  );
  if (rowCount) await audit(db, { tenantId, actor, action: 'revoke_link', detail: { linkId } });
  return rowCount === 1;
};

/** Blocks a person: all their links end and they can no longer sign in to this tenant. */
export const revokeUser = async (db: Db, tenantId: string, userId: string, actor: string): Promise<boolean> => {
  const { rowCount } = await db.query(
    "UPDATE mca_user SET revoked_at = now(), revoke_reason = 'admin' WHERE id = $1 AND tenant_id = $2 AND revoked_at IS NULL",
    [userId, tenantId]
  );
  if (!rowCount) return false;
  await db.query(
    "UPDATE mca_link SET revoked_at = now(), revoke_reason = 'user_revoked' WHERE user_id = $1 AND tenant_id = $2 AND revoked_at IS NULL",
    [userId, tenantId]
  );
  await audit(db, { tenantId, actor, action: 'revoke_user', detail: { userId } });
  return true;
};

/** Ends every link of the tenant (everyone signs in again); people are not blocked. */
export const revokeTenant = async (db: Db, tenantId: string, actor: string): Promise<number> => {
  const { rowCount } = await db.query(
    "UPDATE mca_link SET revoked_at = now(), revoke_reason = 'tenant_revoked' WHERE tenant_id = $1 AND revoked_at IS NULL",
    [tenantId]
  );
  await audit(db, { tenantId, actor, action: 'revoke_tenant', detail: { links: rowCount ?? 0 } });
  return rowCount ?? 0;
};

export const cancelInvite = async (db: Db, tenantId: string, inviteId: string, actor: string): Promise<boolean> => {
  const { rowCount } = await db.query(
    'UPDATE mca_invite SET canceled_at = now() WHERE id = $1 AND tenant_id = $2 AND used_at IS NULL AND canceled_at IS NULL',
    [inviteId, tenantId]
  );
  if (rowCount) await audit(db, { tenantId, actor, action: 'invite_cancel', detail: { inviteId } });
  return rowCount === 1;
};

export type AuditRow = { at: Date; tenant_id: string | null; actor: string; action: string; detail: unknown };

// ---- deny list -------------------------------------------------------------

const EMAIL_RE = /^[a-z0-9.!#$%&'*+/=?^_`{|}~-]+@[a-z0-9.-]+$/;

/**
 * The address as stored on the deny list (trimmed, lower-cased), or null when it is not
 * an address of the tenant's Google Workspace domain.
 */
export const parseDenyEmail = (input: string, hostedDomain: string): string | null => {
  const email = input.trim().toLowerCase();
  if (email.length > 254 || !EMAIL_RE.test(email)) return null;
  return email.slice(email.lastIndexOf('@') + 1) === hostedDomain ? email : null;
};

export type DenyRow = { email: string; note: string; created_at: Date; created_by: string };

export const listDenyEmails = async (q: Queryable, tenantId: string): Promise<DenyRow[]> =>
  (
    await q.query<DenyRow>(
      'SELECT email, note, created_at, created_by FROM mca_deny_email WHERE tenant_id = $1 ORDER BY email',
      [tenantId]
    )
  ).rows;

/**
 * Puts an address on the tenant's deny list (no-op if it is already there). With
 * revokeNow, the live links of people signed in with that address end at once
 * (reason denied_email); otherwise they last until their expiry or the next revocation.
 */
export const addDenyEmail = async (
  db: Db,
  tenant: Tenant,
  input: string,
  note: string,
  revokeNow: boolean,
  actor: string
): Promise<{ email: string; added: boolean; revoked: number } | null> => {
  if (!tenant.google) return null;
  const email = parseDenyEmail(input, tenant.google.hostedDomain);
  if (!email) return null;
  return withTx(db, async (tx) => {
    const ins = await tx.query(
      `INSERT INTO mca_deny_email (tenant_id, email, note, created_by) VALUES ($1, $2, $3, $4)
       ON CONFLICT (tenant_id, email) DO NOTHING`,
      [tenant.id, email, note.slice(0, 200), actor]
    );
    let revoked = 0;
    if (revokeNow) {
      const r = await tx.query(
        `UPDATE mca_link SET revoked_at = now(), revoke_reason = 'denied_email'
          WHERE tenant_id = $1 AND revoked_at IS NULL
            AND user_id IN (SELECT id FROM mca_user WHERE tenant_id = $1 AND lower(email) = $2)`,
        [tenant.id, email]
      );
      revoked = r.rowCount ?? 0;
    }
    const added = ins.rowCount === 1;
    if (added || revoked > 0) {
      await audit(tx, { tenantId: tenant.id, actor, action: 'deny_email_added', detail: { email, added, revokedLinks: revoked } });
    }
    return { email, added, revoked };
  });
};

export const removeDenyEmail = async (db: Db, tenantId: string, input: string, actor: string): Promise<boolean> => {
  const email = input.trim().toLowerCase();
  const { rowCount } = await db.query('DELETE FROM mca_deny_email WHERE tenant_id = $1 AND email = $2', [tenantId, email]);
  if (rowCount) await audit(db, { tenantId, actor, action: 'deny_email_removed', detail: { email } });
  return rowCount === 1;
};

export const listAudit = async (db: Db, limit = 200): Promise<AuditRow[]> =>
  (await db.query<AuditRow>('SELECT at, tenant_id, actor, action, detail FROM mca_audit ORDER BY at DESC LIMIT $1', [limit]))
    .rows;
