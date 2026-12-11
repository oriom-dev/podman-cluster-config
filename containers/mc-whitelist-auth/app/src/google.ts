import { createHash } from 'node:crypto';
import { createRemoteJWKSet, jwtVerify, type JWTPayload, type JWTVerifyGetKey } from 'jose';

export const GOOGLE_AUTH_URL = 'https://accounts.google.com/o/oauth2/v2/auth';
export const GOOGLE_TOKEN_URL = 'https://oauth2.googleapis.com/token';
const GOOGLE_ISSUERS = ['https://accounts.google.com', 'accounts.google.com'];

let googleKeys: JWTVerifyGetKey | null = null;
const defaultKeys = (): JWTVerifyGetKey =>
  (googleKeys ??= createRemoteJWKSet(new URL('https://www.googleapis.com/oauth2/v3/certs')));

export const pkceChallenge = (verifier: string): string => createHash('sha256').update(verifier).digest('base64url');

export const authorizationUrl = (p: {
  clientId: string;
  redirectUri: string;
  state: string;
  nonce: string;
  codeVerifier: string;
  hostedDomain: string;
}): string => {
  const u = new URL(GOOGLE_AUTH_URL);
  u.search = new URLSearchParams({
    client_id: p.clientId,
    redirect_uri: p.redirectUri,
    response_type: 'code',
    scope: 'openid email profile',
    state: p.state,
    nonce: p.nonce,
    code_challenge: pkceChallenge(p.codeVerifier),
    code_challenge_method: 'S256',
    // Only narrows the account chooser; the hd claim is what we check.
    hd: p.hostedDomain,
    prompt: 'select_account'
  }).toString();
  return u.toString();
};

export type GoogleIdentity = { sub: string; email: string; name: string };

export type ClaimCheck =
  | { ok: true; identity: GoogleIdentity }
  | { ok: false; reason: 'nonce' | 'hd' | 'email_unverified' | 'email_domain' | 'denied' };

/**
 * The tenant's success criteria for Google Workspace, on an ID token whose signature,
 * issuer, audience and expiry were already verified:
 * - the nonce of this sign-in,
 * - `hd` equal to the hosted domain (only Workspace accounts of that domain carry it;
 *   the `hd` request parameter is a UI hint and proves nothing),
 * - a verified address in exactly that domain,
 * - not on the deny list (shared or group-like accounts).
 */
export const checkGoogleClaims = (
  claims: JWTPayload,
  expected: { nonce: string; hostedDomain: string; denyEmails: string[] }
): ClaimCheck => {
  if (typeof claims.nonce !== 'string' || claims.nonce !== expected.nonce) return { ok: false, reason: 'nonce' };
  if (claims.hd !== expected.hostedDomain) return { ok: false, reason: 'hd' };
  if (claims.email_verified !== true) return { ok: false, reason: 'email_unverified' };
  const email = typeof claims.email === 'string' ? claims.email.trim().toLowerCase() : '';
  const at = email.lastIndexOf('@');
  if (at < 1 || email.slice(at + 1) !== expected.hostedDomain) return { ok: false, reason: 'email_domain' };
  if (expected.denyEmails.includes(email)) return { ok: false, reason: 'denied' };
  if (typeof claims.sub !== 'string' || claims.sub.length === 0) return { ok: false, reason: 'hd' };
  return { ok: true, identity: { sub: claims.sub, email, name: typeof claims.name === 'string' ? claims.name : '' } };
};

export const verifyIdToken = async (
  idToken: string,
  clientId: string,
  keys: JWTVerifyGetKey = defaultKeys()
): Promise<JWTPayload> => {
  const { payload } = await jwtVerify(idToken, keys, {
    issuer: GOOGLE_ISSUERS,
    audience: clientId,
    algorithms: ['RS256'],
    clockTolerance: 60
  });
  return payload;
};

/** Authorization-code exchange (with PKCE); returns the ID token. */
export const exchangeCode = async (
  p: { code: string; clientId: string; clientSecret: string; redirectUri: string; codeVerifier: string },
  fetchImpl: typeof fetch = fetch
): Promise<string> => {
  const res = await fetchImpl(GOOGLE_TOKEN_URL, {
    method: 'POST',
    headers: { 'content-type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({
      grant_type: 'authorization_code',
      code: p.code,
      client_id: p.clientId,
      client_secret: p.clientSecret,
      redirect_uri: p.redirectUri,
      code_verifier: p.codeVerifier
    }),
    signal: AbortSignal.timeout(10_000)
  });
  if (!res.ok) throw new Error(`google token endpoint answered ${res.status}`);
  const body = (await res.json()) as { id_token?: unknown };
  if (typeof body.id_token !== 'string') throw new Error('google token response has no id_token');
  return body.id_token;
};
