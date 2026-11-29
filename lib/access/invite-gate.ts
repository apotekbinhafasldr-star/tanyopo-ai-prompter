/**
 * Soft-launch invite gate (F-SOFTLAUNCH-ALLOWLIST, Opsi A): an env allowlist of exact e-mail addresses.
 *
 * LINOE_INVITE_ONLY (explicit, fail-closed rule):
 *   - unset or "" (empty)  -> gate OFF: behaviour identical to before this file existed.
 *   - exactly "false"      -> gate OFF (explicit).
 *   - exactly "true"       -> gate ON: the list below decides.
 *   - ANYTHING else ("True", "TRUE", "1", "yes", " ", " true", "off", typos...) -> gate ON in INVALID-FLAG mode:
 *     nobody is allowed (a misspelt flag must never silently open access). Fix the value and redeploy.
 *
 * LINOE_INVITE_EMAILS: comma-separated, trimmed, lower-cased, EXACT match (no wildcard, no domain, no dot/plus
 * folding), at most INVITE_MAX_EMAILS distinct ADDRESSES. The limit counts e-mail addresses, not tenants: a tenant
 * with several members needs one entry per person who must get in.
 *
 * FAIL-CLOSED: while the gate is on, an empty list, a list over the limit, any malformed entry, or any thrown error
 * means NOBODY is allowed (the Founder included). Recovery is to fix the env and redeploy.
 *
 * Sessions additionally require `email_confirmed_at` (taken from the user object returned by
 * supabase.auth.getUser(), which Supabase Auth validates server-side; never from a cookie or client value).
 *
 * Enforced server-side only (registerAction, requireSessionContext, onboarding). It never depends on UI state and
 * never touches Supabase Auth, which is shared with other Tanyopo products. Pure module: no I/O, no logging of
 * addresses.
 */

export const INVITE_MAX_EMAILS = 10;

/** One text for every refusal (account exists or not, wrong address or not): no enumeration, no promised date. */
export const INVITE_DENIED_MESSAGE =
  "LINOE sedang dalam peluncuran terbatas dan hanya dapat dipakai oleh pengguna yang diundang. Email ini belum termasuk undangan. Akun produk Tanyopo lain Anda tidak terpengaruh. Hubungi kami untuk meminta undangan.";

export const INVITE_ACCESS_PATH = "/akses-undangan";

const EMAIL_PATTERN = /^[^\s@,*]+@[^\s@,*]+\.[^\s@,*]+$/; // "*" is rejected so a wildcard-looking entry invalidates the list
const EMAIL_MAX_LENGTH = 254;

export type InviteListFailure = "empty" | "too_many" | "invalid_entry";
export type InviteListParse = { ok: true; emails: ReadonlySet<string> } | { ok: false; reason: InviteListFailure };

export function normalizeInviteEmail(value: unknown): string | null {
  if (typeof value !== "string") return null;
  const email = value.trim().toLowerCase();
  if (email.length === 0 || email.length > EMAIL_MAX_LENGTH || !EMAIL_PATTERN.test(email)) return null;
  return email;
}

/** Pure parser. Empty segments (e.g. a trailing comma) are ignored; duplicates collapse; one bad entry fails the list. */
export function parseInviteEmails(raw: string | undefined | null): InviteListParse {
  if (typeof raw !== "string") return { ok: false, reason: "empty" };
  const emails = new Set<string>();
  for (const part of raw.split(",")) {
    if (part.trim().length === 0) continue;
    const email = normalizeInviteEmail(part);
    if (email === null) return { ok: false, reason: "invalid_entry" };
    emails.add(email);
  }
  if (emails.size === 0) return { ok: false, reason: "empty" };
  if (emails.size > INVITE_MAX_EMAILS) return { ok: false, reason: "too_many" };
  return { ok: true, emails };
}

export type InviteGateMode = "off" | "on" | "invalid_flag";

export function getInviteGateMode(): InviteGateMode {
  const raw = process.env.LINOE_INVITE_ONLY;
  if (raw === undefined || raw === "" || raw === "false") return "off";
  if (raw === "true") return "on";
  return "invalid_flag";
}

/** True for "on" AND "invalid_flag": only unset, "" and "false" leave the app open. */
export function isInviteGateActive(): boolean {
  return getInviteGateMode() !== "off";
}

export type InviteDecision =
  | { allowed: true; reason: "gate_off" | "invited" }
  | { allowed: false; reason: "not_invited" | "no_email" | "not_confirmed" | "list_invalid" | "flag_invalid" | "error" };

type InviteSubject = {
  email?: string | null;
  email_confirmed_at?: string | null;
};

/**
 * Decision for an address. `requireConfirmed` (sessions) additionally demands a confirmed e-mail, so registering
 * someone else's invited address without owning it gives no access. Never throws: any error denies while active.
 */
export function evaluateInvite(
  subject: InviteSubject | null | undefined,
  options: { requireConfirmed?: boolean } = {},
): InviteDecision {
  try {
    const mode = getInviteGateMode();
    if (mode === "off") return { allowed: true, reason: "gate_off" };
    if (mode === "invalid_flag") return { allowed: false, reason: "flag_invalid" };
    const list = parseInviteEmails(process.env.LINOE_INVITE_EMAILS);
    if (!list.ok) return { allowed: false, reason: "list_invalid" };
    const email = normalizeInviteEmail(subject?.email);
    if (email === null) return { allowed: false, reason: "no_email" };
    if (!list.emails.has(email)) return { allowed: false, reason: "not_invited" };
    if (options.requireConfirmed && !subject?.email_confirmed_at) {
      return { allowed: false, reason: "not_confirmed" };
    }
    return { allowed: true, reason: "invited" };
  } catch {
    return { allowed: false, reason: "error" };
  }
}

/** Register-time check (address typed in the form, not yet confirmed). */
export function isEmailInvited(email: string | null | undefined): boolean {
  return evaluateInvite({ email }).allowed;
}

/** Session-time check: invited AND confirmed. */
export function isUserInvited(user: InviteSubject | null | undefined): boolean {
  return evaluateInvite(user, { requireConfirmed: true }).allowed;
}

/** Fixed-stage log line. Never receives or prints an address. */
export function logInviteDenied(stage: "register" | "session" | "onboarding", reason: string): void {
  console.warn("[invite-gate] invite_denied", { stage, reason });
}
