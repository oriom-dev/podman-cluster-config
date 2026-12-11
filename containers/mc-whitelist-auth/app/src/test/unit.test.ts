import assert from 'node:assert/strict';
import { describe, it } from 'node:test';
import { createLocalJWKSet, exportJWK, generateKeyPair, SignJWT } from 'jose';
import { parseTenants, withDbRole } from '../config.ts';
import { TENANTS } from './fixtures.ts';
import { authorizationUrl, checkGoogleClaims, pkceChallenge, verifyIdToken } from '../google.ts';
import {
  CHALLENGE_CODE_RE,
  newChallengeCode,
  newInviteCode,
  nextRenewal,
  normalizeHost,
  normalizeInviteCode,
  normalizeIp,
  normalizeMcName,
  normalizeUuid,
  RateLimiter,
  rateKey,
  safeEqual
} from '../util.ts';
import { parseDenyEmail } from '../service.ts';


describe('util', () => {
  it('normalizes hosts as Velocity reports them', () => {
    assert.equal(normalizeHost('MC.Oriom.dev.'), 'mc.oriom.dev');
    assert.equal(normalizeHost('mc.oriom.dev:25565'), 'mc.oriom.dev');
    assert.equal(normalizeHost('mc.oriom.dev\0FML3\0'), 'mc.oriom.dev');
    assert.equal(normalizeHost('[::1]:25565'), null);
    assert.equal(normalizeHost('bad host'), null);
    assert.equal(normalizeHost(''), null);
  });

  it('normalizes UUIDs and names', () => {
    assert.equal(normalizeUuid('069A79F444E94726A5BEFCA90E38AAF5'), '069a79f4-44e9-4726-a5be-fca90e38aaf5');
    assert.equal(normalizeUuid('069a79f4-44e9-4726-a5be-fca90e38aaf5'), '069a79f4-44e9-4726-a5be-fca90e38aaf5');
    assert.equal(normalizeUuid('not-a-uuid'), null);
    assert.equal(normalizeMcName('Notch_1'), 'Notch_1');
    assert.equal(normalizeMcName('<script>'), '?');
  });

  it('makes codes from the readable alphabet', () => {
    for (let i = 0; i < 200; i += 1) assert.match(newChallengeCode(), CHALLENGE_CODE_RE);
    const invite = newInviteCode();
    assert.match(invite, /^[2-9A-HJ-NP-Z]{4}-[2-9A-HJ-NP-Z]{4}-[2-9A-HJ-NP-Z]{4}$/);
    assert.equal(normalizeInviteCode(invite.toLowerCase().replace(/-/g, ' ')), invite.replace(/-/g, ''));
    assert.equal(normalizeInviteCode('O0O0-O0O0-O0O0'), null);
  });

  it('compares secrets', () => {
    assert.ok(safeEqual('abc', 'abc'));
    assert.ok(!safeEqual('abc', 'abd'));
    assert.ok(!safeEqual('abc', 'abcd'));
  });

  it('computes the next April renewal in Japan time with a grace period', () => {
    const r = { month: 4, day: 1, utcOffsetMinutes: 540, graceDays: 30 };
    // 2026-12-11 JST -> 2027-04-01 00:00 JST = 2027-03-31T15:00Z
    assert.equal(nextRenewal(new Date('2026-12-11T03:00:00Z'), r).toISOString(), '2027-03-31T15:00:00.000Z');
    // Signed up on 2027-03-20: less than 30 days left, so the next one after.
    assert.equal(nextRenewal(new Date('2027-03-20T03:00:00Z'), r).toISOString(), '2028-03-31T15:00:00.000Z');
    // Right after the renewal (2027-04-01 00:30 JST).
    assert.equal(nextRenewal(new Date('2027-03-31T15:30:00Z'), r).toISOString(), '2028-03-31T15:00:00.000Z');
    // 2027-01-01 00:30 JST is still in local year 2027 although UTC says 2026.
    assert.equal(nextRenewal(new Date('2026-12-31T15:30:00Z'), r).toISOString(), '2027-03-31T15:00:00.000Z');
  });

  it('normalizes IPv4 and IPv6 client addresses', () => {
    assert.equal(normalizeIp('192.0.2.1'), '192.0.2.1');
    assert.equal(normalizeIp(' ::ffff:192.0.2.1 '), '192.0.2.1');
    assert.equal(normalizeIp('::FFFF:192.0.2.1'), '192.0.2.1');
    assert.equal(normalizeIp('2406:8c00:0:3462:133:18:180:180'), '2406:8c00:0000:3462:0133:0018:0180:0180');
    assert.equal(normalizeIp('[2001:DB8::1]'), '2001:0db8:0000:0000:0000:0000:0000:0001');
    assert.equal(normalizeIp('fe80::1%eth0'), 'fe80:0000:0000:0000:0000:0000:0000:0001');
    assert.equal(normalizeIp('::1'), '0000:0000:0000:0000:0000:0000:0000:0001');
    assert.equal(normalizeIp('64:ff9b::192.0.2.1'), '0064:ff9b:0000:0000:0000:0000:c000:0201');
    assert.equal(normalizeIp('2001:db8::'), '2001:0db8:0000:0000:0000:0000:0000:0000');
    assert.equal(normalizeIp('unknown'), null);
    assert.equal(normalizeIp('192.0.2.1, 10.0.0.1'), null);
    assert.equal(normalizeIp('1.2.3.4:5678'), null);
  });

  it('rate-limits IPv6 clients per /64', () => {
    assert.equal(rateKey('192.0.2.1'), '192.0.2.1');
    assert.equal(rateKey('::ffff:192.0.2.1'), '192.0.2.1');
    assert.equal(rateKey('2001:db8:1:2:aaaa::1'), '2001:0db8:0001:0002::/64');
    assert.equal(rateKey('2001:db8:1:2:bbbb::2'), rateKey('2001:db8:1:2::9'));
    assert.notEqual(rateKey('2001:db8:1:2::1'), rateKey('2001:db8:1:3::1'));
  });

  it('rate-limits per key and window', () => {
    const l = new RateLimiter(2, 1000);
    assert.ok(l.take('a', 0));
    assert.ok(l.take('a', 1));
    assert.ok(!l.take('a', 2));
    assert.ok(l.take('b', 2));
    assert.ok(l.take('a', 1001));
  });
});

describe('config', () => {
  it('switches the database role only when both the user and its password are set', () => {
    const url = 'postgresql://whitelist_auth:old@mc-whitelist-db.ts.home.arpa:5432/defaultdb?sslmode=disable';
    assert.equal(withDbRole(url, undefined, 'x'), url);
    assert.equal(withDbRole(url, 'mca_app', null), url);
    const u = new URL(withDbRole(url, 'mca_app', 'p@ss/word'));
    assert.equal(u.username, 'mca_app');
    assert.equal(decodeURIComponent(u.password), 'p@ss/word');
    assert.equal(u.host, 'mc-whitelist-db.ts.home.arpa:5432');
    assert.equal(u.pathname, '/defaultdb');
    assert.equal(u.search, '?sslmode=disable');
  });

  it('parses tenants with defaults', () => {
    const [oriom, tompedia] = parseTenants(TENANTS);
    assert.equal(oriom!.webHost, 'mc.oriom.dev');
    assert.equal(oriom!.origin, 'https://mc.oriom.dev');
    assert.equal(oriom!.passkey.rpId, 'mc.oriom.dev');
    assert.equal(oriom!.renewal, null);
    assert.equal(oriom!.google, null);
    assert.deepEqual(tompedia!.google, { clientId: 'client-1', hostedDomain: 'tompedia.jp' });
    assert.deepEqual(tompedia!.renewal, { month: 4, day: 1, utcOffsetMinutes: 540, graceDays: 30 });
  });

  it('rejects unsafe or ambiguous settings', () => {
    const base = TENANTS.tenants[0]!;
    const bad = (t: object) => () => parseTenants({ tenants: [{ ...base, ...t }] });
    assert.throws(bad({ passkey: { rpId: 'oriom.example' } }), /does not cover/);
    assert.throws(bad({ methods: ['email-otp'] }), /not implemented/);
    assert.throws(bad({ methods: ['password'] }), /unknown method/);
    assert.throws(bad({ defaultServer: 'nope' }), /defaultServer/);
    assert.throws(() => parseTenants({ tenants: [base, { ...base, id: 'other' }] }), /two tenants/);
    assert.throws(bad({ methods: ['google-workspace'] }), /hostedDomain/);
    assert.throws(bad({ methods: ['google-workspace'], google: { hostedDomain: 'tompedia.jp', denyEmails: [] } }), /admin page/);
  });
});

describe('google', () => {
  const claims = { nonce: 'n1', hd: 'tompedia.jp', email: 'Taro@tompedia.jp', email_verified: true, sub: '123', name: 'Taro' };
  const expected = { nonce: 'n1', hostedDomain: 'tompedia.jp', denyEmails: ['shared@tompedia.jp'] };

  it('accepts a verified Workspace account of the domain', () => {
    assert.deepEqual(checkGoogleClaims(claims, expected), {
      ok: true,
      identity: { sub: '123', email: 'taro@tompedia.jp', name: 'Taro' }
    });
  });

  it('rejects everything else', () => {
    const r = (c: object) => {
      const out = checkGoogleClaims({ ...claims, ...c }, expected);
      return out.ok ? 'ok' : out.reason;
    };
    assert.equal(r({ nonce: 'other' }), 'nonce');
    assert.equal(r({ hd: undefined }), 'hd'); // consumer account
    assert.equal(r({ hd: 'evil.jp' }), 'hd');
    assert.equal(r({ email_verified: false }), 'email_unverified');
    assert.equal(r({ email: 'taro@sub.tompedia.jp' }), 'email_domain');
    assert.equal(r({ email: 'taro@tompedia.jp.evil.com' }), 'email_domain');
    assert.equal(r({ email: 'shared@tompedia.jp' }), 'denied');
  });

  it('builds the authorization URL with PKCE and the hd hint', () => {
    const u = new URL(
      authorizationUrl({ clientId: 'c', redirectUri: 'https://mc.tompedia.jp/auth/google/callback', state: 's', nonce: 'n', codeVerifier: 'v', hostedDomain: 'tompedia.jp' })
    );
    assert.equal(u.origin, 'https://accounts.google.com');
    assert.equal(u.searchParams.get('code_challenge'), pkceChallenge('v'));
    assert.equal(u.searchParams.get('code_challenge_method'), 'S256');
    assert.equal(u.searchParams.get('hd'), 'tompedia.jp');
    assert.equal(u.searchParams.get('nonce'), 'n');
  });

  it('verifies the ID token signature, issuer and audience', async () => {
    const { privateKey, publicKey } = await generateKeyPair('RS256');
    const jwk = { ...(await exportJWK(publicKey)), kid: 'k1', alg: 'RS256' };
    const keys = createLocalJWKSet({ keys: [jwk] });
    const sign = (iss: string, aud: string) =>
      new SignJWT({ ...claims })
        .setProtectedHeader({ alg: 'RS256', kid: 'k1' })
        .setIssuer(iss)
        .setAudience(aud)
        .setIssuedAt()
        .setExpirationTime('5m')
        .sign(privateKey);
    const ok = await verifyIdToken(await sign('https://accounts.google.com', 'client-1'), 'client-1', keys);
    assert.equal(ok.sub, '123');
    await assert.rejects(verifyIdToken(await sign('https://evil.example', 'client-1'), 'client-1', keys));
    await assert.rejects(verifyIdToken(await sign('https://accounts.google.com', 'client-2'), 'client-1', keys));
    const other = await generateKeyPair('RS256');
    const forged = await new SignJWT({ ...claims })
      .setProtectedHeader({ alg: 'RS256', kid: 'k1' })
      .setIssuer('https://accounts.google.com')
      .setAudience('client-1')
      .setExpirationTime('5m')
      .sign(other.privateKey);
    await assert.rejects(verifyIdToken(forged, 'client-1', keys));
  });
});

describe('deny list', () => {
  it('keeps only addresses of the tenant domain, lower-cased', () => {
    assert.equal(parseDenyEmail('  General@Tompedia.JP ', 'tompedia.jp'), 'general@tompedia.jp');
    assert.equal(parseDenyEmail('someone@gmail.com', 'tompedia.jp'), null);
    assert.equal(parseDenyEmail('a@sub.tompedia.jp', 'tompedia.jp'), null);
    assert.equal(parseDenyEmail('tompedia.jp', 'tompedia.jp'), null);
    assert.equal(parseDenyEmail('a b@tompedia.jp', 'tompedia.jp'), null);
    assert.equal(parseDenyEmail(`${'a'.repeat(250)}@tompedia.jp`, 'tompedia.jp'), null);
  });
});
