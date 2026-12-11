import pg from 'pg';

export type Db = pg.Pool;
export type Tx = pg.PoolClient;
export type Queryable = pg.Pool | pg.PoolClient;

export const createPool = (url: string): Db =>
  new pg.Pool({ connectionString: url, max: 5, idleTimeoutMillis: 30_000 });

export const withTx = async <T>(db: Db, fn: (tx: Tx) => Promise<T>): Promise<T> => {
  const tx = await db.connect();
  try {
    await tx.query('BEGIN');
    const out = await fn(tx);
    await tx.query('COMMIT');
    return out;
  } catch (e) {
    await tx.query('ROLLBACK').catch(() => undefined);
    throw e;
  } finally {
    tx.release();
  }
};

/**
 * Schema, applied in order and recorded in mca_schema_version. Tables of the previous
 * app (Better Auth's user/session/account/verification, minecraft_*, user_domain_grant,
 * audit_log) are left alone; they were empty when this replaced them (README).
 */
const MIGRATIONS: string[] = [
  `
  CREATE TABLE mca_user (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant_id text NOT NULL,
    kind text NOT NULL CHECK (kind IN ('passkey', 'google', 'email')),
    -- passkey: WebAuthn user handle; google: the sub claim; email: the address
    subject text NOT NULL,
    email text,
    display_name text NOT NULL DEFAULT '',
    created_at timestamptz NOT NULL DEFAULT now(),
    last_login_at timestamptz,
    revoked_at timestamptz,
    revoke_reason text,
    UNIQUE (tenant_id, kind, subject)
  );

  CREATE TABLE mca_passkey (
    id text PRIMARY KEY,
    user_id uuid NOT NULL REFERENCES mca_user (id) ON DELETE CASCADE,
    public_key bytea NOT NULL,
    counter bigint NOT NULL,
    transports text[] NOT NULL DEFAULT '{}',
    created_at timestamptz NOT NULL DEFAULT now(),
    last_used_at timestamptz
  );
  CREATE INDEX mca_passkey_user ON mca_passkey (user_id);

  CREATE TABLE mca_invite (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant_id text NOT NULL,
    code_hash text NOT NULL UNIQUE,
    note text NOT NULL DEFAULT '',
    created_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz NOT NULL,
    used_at timestamptz,
    used_by_user_id uuid REFERENCES mca_user (id),
    canceled_at timestamptz
  );

  CREATE TABLE mca_challenge (
    code text PRIMARY KEY,
    tenant_id text NOT NULL,
    mc_uuid uuid NOT NULL,
    mc_name text NOT NULL,
    host text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz NOT NULL,
    consumed_at timestamptz,
    consumed_by_user_id uuid REFERENCES mca_user (id)
  );
  CREATE INDEX mca_challenge_player ON mca_challenge (tenant_id, mc_uuid, created_at);

  CREATE TABLE mca_link (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant_id text NOT NULL,
    mc_uuid uuid NOT NULL,
    mc_name text NOT NULL,
    user_id uuid NOT NULL REFERENCES mca_user (id),
    created_at timestamptz NOT NULL DEFAULT now(),
    renewed_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz,
    revoked_at timestamptz,
    revoke_reason text
  );
  -- At most one live link per player and tenant.
  CREATE UNIQUE INDEX mca_link_live ON mca_link (tenant_id, mc_uuid) WHERE revoked_at IS NULL;
  CREATE INDEX mca_link_user ON mca_link (user_id);

  -- A sign-in in progress (Google redirect or WebAuthn ceremony), single use.
  CREATE TABLE mca_flow (
    id text PRIMARY KEY,
    tenant_id text NOT NULL,
    challenge_code text NOT NULL REFERENCES mca_challenge (code) ON DELETE CASCADE,
    kind text NOT NULL,
    data jsonb NOT NULL,
    expires_at timestamptz NOT NULL
  );

  CREATE TABLE mca_audit (
    id bigserial PRIMARY KEY,
    at timestamptz NOT NULL DEFAULT now(),
    tenant_id text,
    actor text NOT NULL,
    action text NOT NULL,
    detail jsonb NOT NULL DEFAULT '{}'
  );
  CREATE INDEX mca_audit_at ON mca_audit (at DESC);
  `,
  `
  -- Addresses that may not sign in to a tenant (shared or group-like accounts), kept by
  -- the owner on the admin page. Stored lower-cased.
  CREATE TABLE mca_deny_email (
    tenant_id text NOT NULL,
    email text NOT NULL CHECK (email = lower(email)),
    note text NOT NULL DEFAULT '',
    created_at timestamptz NOT NULL DEFAULT now(),
    created_by text NOT NULL,
    PRIMARY KEY (tenant_id, email)
  );
  CREATE INDEX mca_user_email ON mca_user (tenant_id, lower(email));
  `
];

export const migrate = async (db: Db): Promise<void> => {
  await withTx(db, async (tx) => {
    // One migrator at a time (two replicas starting together).
    await tx.query('SELECT pg_advisory_xact_lock(727274001)');
    await tx.query(`CREATE TABLE IF NOT EXISTS mca_schema_version (
      version int PRIMARY KEY, applied_at timestamptz NOT NULL DEFAULT now())`);
    const { rows } = await tx.query<{ v: number | null }>('SELECT max(version) AS v FROM mca_schema_version');
    const current = rows[0]?.v ?? 0;
    for (let v = current + 1; v <= MIGRATIONS.length; v += 1) {
      await tx.query(MIGRATIONS[v - 1]!);
      await tx.query('INSERT INTO mca_schema_version (version) VALUES ($1)', [v]);
    }
  });
};

export const audit = async (
  q: Queryable,
  entry: { tenantId: string | null; actor: string; action: string; detail?: Record<string, unknown> }
): Promise<void> => {
  await q.query('INSERT INTO mca_audit (tenant_id, actor, action, detail) VALUES ($1, $2, $3, $4)', [
    entry.tenantId,
    entry.actor,
    entry.action,
    JSON.stringify(entry.detail ?? {})
  ]);
};

/** Removes expired challenges and flows (called periodically). */
export const sweep = async (db: Db): Promise<void> => {
  await db.query("DELETE FROM mca_flow WHERE expires_at < now()");
  await db.query("DELETE FROM mca_challenge WHERE expires_at < now() - interval '7 days'");
};
