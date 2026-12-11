import { createHash, randomBytes, randomInt, timingSafeEqual } from 'node:crypto';
import { isIP } from 'node:net';

// Characters that are easy to read and type from a Minecraft disconnect screen
// (no 0/O, 1/I/l).
export const CODE_ALPHABET = '23456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz';
export const CHALLENGE_CODE_LENGTH = 6;
export const CHALLENGE_CODE_RE = new RegExp(`^[${CODE_ALPHABET}]{${CHALLENGE_CODE_LENGTH}}$`);

// Invite codes are typed by people, so they use upper case only and are grouped.
export const INVITE_ALPHABET = '23456789ABCDEFGHJKLMNPQRSTUVWXYZ';

/** Uniformly random string (crypto.randomInt rejects modulo bias). */
export const randomString = (alphabet: string, length: number): string => {
  let out = '';
  for (let i = 0; i < length; i += 1) out += alphabet[randomInt(alphabet.length)];
  return out;
};

export const newChallengeCode = (): string => randomString(CODE_ALPHABET, CHALLENGE_CODE_LENGTH);

/** 12 characters as XXXX-XXXX-XXXX (32^12 ≈ 1.2e18). */
export const newInviteCode = (): string => {
  const raw = randomString(INVITE_ALPHABET, 12);
  return `${raw.slice(0, 4)}-${raw.slice(4, 8)}-${raw.slice(8)}`;
};

/** Upper-cases and drops spaces and dashes; null when it cannot be an invite code. */
export const normalizeInviteCode = (input: string): string | null => {
  const v = input.toUpperCase().replace(/[\s-]/g, '');
  return new RegExp(`^[${INVITE_ALPHABET}]{12}$`).test(v) ? v : null;
};

export const randomToken = (bytes = 32): string => randomBytes(bytes).toString('base64url');

export const sha256 = (value: string): string => createHash('sha256').update(value).digest('hex');

/** Constant-time comparison of two strings (lengths leak, contents do not). */
export const safeEqual = (a: string, b: string): boolean => {
  const ab = createHash('sha256').update(a).digest();
  const bb = createHash('sha256').update(b).digest();
  return timingSafeEqual(ab, bb) && a.length === b.length;
};

/**
 * Host name a client connected with, as Velocity reports it: lower case, no port, no
 * trailing dot, nothing after a NUL (Forge appends "\0FML\0").
 */
export const normalizeHost = (input: string): string | null => {
  let v = input.split('\0')[0]!.trim().toLowerCase();
  if (v.startsWith('[')) return null; // IP literals never name a tenant
  const colon = v.lastIndexOf(':');
  if (colon !== -1) v = v.slice(0, colon);
  while (v.endsWith('.')) v = v.slice(0, -1);
  if (v.length === 0 || v.length > 253) return null;
  if (!/^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*$/.test(v)) return null;
  return v;
};

/** Minecraft UUID in canonical lower-case 8-4-4-4-12 form. */
export const normalizeUuid = (input: string): string | null => {
  const hex = input.trim().toLowerCase().replace(/-/g, '');
  if (!/^[0-9a-f]{32}$/.test(hex)) return null;
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
};

/** Java edition player names; anything else is shown as "?". */
export const normalizeMcName = (input: string): string =>
  /^[A-Za-z0-9_]{1,16}$/.test(input) ? input : '?';

export type Renewal = { month: number; day: number; utcOffsetMinutes: number; graceDays: number };

/**
 * When a grant made at `now` expires under an annual renewal (e.g. every April 1 in
 * Japan): the next renewal date at 00:00 local time, skipping one that is less than
 * `graceDays` away so that people who sign up in late March are not asked again
 * within days.
 */
export const nextRenewal = (now: Date, r: Renewal): Date => {
  const offsetMs = r.utcOffsetMinutes * 60_000;
  const localYear = new Date(now.getTime() + offsetMs).getUTCFullYear();
  const at = (year: number) => new Date(Date.UTC(year, r.month - 1, r.day) - offsetMs);
  let candidate = at(localYear);
  if (candidate.getTime() - now.getTime() < r.graceDays * 86_400_000) candidate = at(localYear + 1);
  if (candidate.getTime() - now.getTime() < r.graceDays * 86_400_000) candidate = at(localYear + 2);
  return candidate;
};

/** Simple fixed-window rate limiter (in memory; resets on restart). */
export class RateLimiter {
  private readonly hits = new Map<string, { start: number; count: number }>();
  constructor(
    private readonly limit: number,
    private readonly windowMs: number
  ) {}

  /** true when the request is allowed. */
  take(key: string, now = Date.now()): boolean {
    const e = this.hits.get(key);
    if (!e || now - e.start >= this.windowMs) {
      if (this.hits.size > 50_000) this.sweep(now);
      this.hits.set(key, { start: now, count: 1 });
      return true;
    }
    e.count += 1;
    return e.count <= this.limit;
  }

  private sweep(now: number): void {
    for (const [k, e] of this.hits) if (now - e.start >= this.windowMs) this.hits.delete(k);
  }
}

/**
 * Canonical client address, or null if `raw` is not an IP address. IPv4-mapped IPv6
 * (::ffff:192.0.2.1, what a dual-stack socket reports for IPv4 peers) becomes plain
 * IPv4; brackets and a zone id (fe80::1%eth0) are dropped; IPv6 is lower-cased and
 * fully expanded so one address has one spelling.
 */
export const normalizeIp = (raw: string): string | null => {
  let s = raw.trim().toLowerCase();
  if (s.startsWith('[') && s.endsWith(']')) s = s.slice(1, -1);
  s = s.replace(/%.*$/, '');
  const mapped = /^(?:0{0,4}:){0,5}ffff:(\d{1,3}(?:\.\d{1,3}){3})$/.exec(s.replace(/^::/, '0:0:0:0:0:'));
  if (mapped && isIP(mapped[1]!) === 4) return mapped[1]!;
  const v = isIP(s);
  if (v === 4) return s;
  if (v !== 6) return null;
  return expandIpv6(s);
};

const expandIpv6 = (s: string): string => {
  // An embedded IPv4 tail (::1.2.3.4) becomes two hextets.
  const v4 = /(\d{1,3}(?:\.\d{1,3}){3})$/.exec(s);
  if (v4) {
    const [a, b, c, d] = v4[1]!.split('.').map(Number) as [number, number, number, number];
    s = s.slice(0, v4.index) + ((a << 8) | b).toString(16) + ':' + ((c << 8) | d).toString(16);
  }
  const [head, tail] = s.includes('::') ? (s.split('::') as [string, string]) : [s, null];
  const h = head ? head.split(':') : [];
  const t = tail === null ? [] : tail ? tail.split(':') : [];
  const groups = tail === null ? h : [...h, ...Array<string>(8 - h.length - t.length).fill('0'), ...t];
  return groups.map((g) => g.padStart(4, '0')).join(':');
};

/**
 * Key for per-client rate limits: the IPv4 address, or the /64 prefix of an IPv6
 * address (one IPv6 client usually owns a whole /64 and can rotate within it freely).
 */
export const rateKey = (ip: string): string => {
  const n = normalizeIp(ip);
  if (n === null) return ip;
  if (!n.includes(':')) return n;
  return `${n.split(':').slice(0, 4).join(':')}::/64`;
};
