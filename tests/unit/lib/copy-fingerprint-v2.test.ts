import { describe, expect, it } from "vitest";
import {
  COPY_CHANGED_MESSAGE,
  COPY_SNAPSHOT_LEGACY_MESSAGE,
  COPY_SNAPSHOT_UNVERIFIED_MESSAGE,
  checkApprovalGuardVersion,
  buildCopySnapshot,
  checkApprovalCopySnapshot,
  copyFingerprintV2,
} from "@/lib/campaigns/copy-guard";

/**
 * Approval Guard v2: the copy fingerprint is computed and verified by the DATABASE (public.prompter_copy_fingerprint_v2). These golden
 * vectors were computed with python hashlib (independent of product code) and are the SAME values asserted in
 * supabase/tests/approval-guard/tests.sql (N22/N22b). If either side drifts, one of the two suites fails.
 */
const p = (headline: string, primary_text: string, cta: string) => ({ headline, primary_text, cta });

describe("copyFingerprintV2: golden vectors shared with the PostgreSQL suite", () => {
  it.each([
    [p("Kopi Robusta", "Rasakan kopi asli, pesan sekarang", "Beli Sekarang"), "d68c82e8bd2cabb5119a83575b9e37dd2f5eb27fa33508dd3c560282d7d943e4"],
    [p("ab", "c", "d"), "6e73693b49b937026f2172cc516664316e4edd290366e6449d4aa6fb0ac3c5e9"],
    [p("a", "bc", "d"), "804e34a7d2df7522b77ec933f2e0b140effa9bd9ff35cea082570e4dd418a6ac"],
    [p('Diskon 50% "hari ini" \\ ok', "baris1\nbaris2 \x1f ✓ 🔥", "Pesan"), "abec0bdc24934079b13dc652d575e931fdb13b4791145b0b75ed5346704fa842"],
    [p("1:a", "2:bc", "d"), "c3ee9835e72c99edb65a7bd9e438b3448428973e3aee12539fbbcfb51aa5604c"],
    // extra vectors (same values pinned in N22b of the SQL suite)
    [p("\t", "x", "y"), "ec0c2366fbeb0b7af45a43922924d0d944814a4297fd00419d93a718782cb66a"],
    [p("é", "日本", "🔥"), "6f0e699c60cbf2abb4db1639cb58e990531de1113c4909f112e0b3e384ade4ac"],
  ])("%j -> %s", (proposal, hash) => {
    expect(copyFingerprintV2(proposal)).toBe(hash);
  });

  it("is unambiguous: moving a character across a field boundary changes the hash", () => {
    expect(copyFingerprintV2(p("ab", "c", "d"))).not.toBe(copyFingerprintV2(p("a", "bc", "d")));
    expect(copyFingerprintV2(p("1:a", "2:bc", "d"))).not.toBe(copyFingerprintV2(p("1", "a2:bc", "d")));
  });

  it("counts UTF-8 BYTES, not UTF-16 units (multibyte text and emoji)", () => {
    // "é" = 2 bytes, "日本" = 6 bytes, "🔥" = 4 bytes, so the canonical text is "2:é6:日本4:🔥"
    expect(copyFingerprintV2(p("é", "日本", "🔥"))).toBe("6f0e699c60cbf2abb4db1639cb58e990531de1113c4909f112e0b3e384ade4ac");
  });

  it("returns null exactly where the database returns NULL (only spaces count as blank, like SQL btrim)", () => {
    expect(copyFingerprintV2(p("  ", "x", "y"))).toBeNull();
    expect(copyFingerprintV2(p("", "x", "y"))).toBeNull();
    expect(copyFingerprintV2(p("x", "", "y"))).toBeNull();
    expect(copyFingerprintV2(p("x", "y", " "))).toBeNull();
    expect(copyFingerprintV2({ headline: 1, primary_text: "a", cta: "b" })).toBeNull();
    expect(copyFingerprintV2({ headline: "a", cta: "b" })).toBeNull();
    expect(copyFingerprintV2(null)).toBeNull();
    expect(copyFingerprintV2("text")).toBeNull();
    expect(copyFingerprintV2([])).toBeNull();
    // a tab is NOT blank for btrim, so it must not be blank here either (this is the golden vector above)
    expect(copyFingerprintV2(p("\t", "x", "y"))).not.toBeNull();
  });

  it("does not trim or normalise: a trailing space changes the hash", () => {
    expect(copyFingerprintV2(p("a ", "b", "c"))).not.toBe(copyFingerprintV2(p("a", "b", "c")));
  });
});

describe("buildCopySnapshot / checkApprovalCopySnapshot: only a matching version 2 snapshot launches", () => {
  const proposal = p("Kopi Robusta", "Rasakan kopi asli, pesan sekarang", "Beli Sekarang");
  // what the approvals guard trigger stores: the snapshot plus the stamp only the trigger can write
  const stamped = (x: unknown = proposal) => ({ ...(buildCopySnapshot(x) as object), source: "db" });

  it("builds the v2 snapshot the database writes", () => {
    expect(buildCopySnapshot(proposal)).toEqual({
      version: 2,
      algorithm: "sha256-netstring",
      hash: "d68c82e8bd2cabb5119a83575b9e37dd2f5eb27fa33508dd3c560282d7d943e4",
    });
    expect(buildCopySnapshot({ headline: "x" })).toBeNull();
  });

  it("accepts the snapshot of the same copy (also with the extra database stamp)", () => {
    const ctx = { copy_snapshot: stamped(), guard: { version: 2, source: "db" } };
    expect(checkApprovalCopySnapshot(ctx, proposal)).toEqual({ ok: true });
  });

  it("refuses a different copy with the changed-copy message", () => {
    const ctx = { copy_snapshot: stamped() };
    expect(checkApprovalCopySnapshot(ctx, { ...proposal, cta: "Lain" })).toEqual({ ok: false, message: COPY_CHANGED_MESSAGE });
    expect(checkApprovalCopySnapshot(ctx, { ...proposal, headline: "" })).toEqual({ ok: false, message: COPY_CHANGED_MESSAGE });
  });

  it.each([
    ["no context", null],
    ["a non-object context", "x"],
    ["an array context", []],
    ["no snapshot (every approval made before Approval Guard v2)", { daily_budget: 1 }],
    ["a null snapshot", { copy_snapshot: null }],
    ["a snapshot that is an array", { copy_snapshot: [] }],
    ["a version 1 snapshot", { copy_snapshot: { version: 1, algorithm: "sha256", hash: "a".repeat(64) } }],
    ["version 2 with the old algorithm name", { copy_snapshot: { version: 2, algorithm: "sha256", hash: "a".repeat(64) } }],
    ["version \"2\" as a string", { copy_snapshot: { version: "2", algorithm: "sha256-netstring", hash: "a".repeat(64) } }],
  ])("refuses %s with the clear legacy-approval message", (_name, ctx) => {
    const result = checkApprovalCopySnapshot(ctx, proposal);
    expect(result).toEqual({ ok: false, message: COPY_SNAPSHOT_LEGACY_MESSAGE });
  });

  it("the legacy message is Indonesian, says what to do and promises no side effect", () => {
    expect(COPY_SNAPSHOT_LEGACY_MESSAGE).toMatch(/snapshot copy versi 2/);
    expect(COPY_SNAPSHOT_LEGACY_MESSAGE).toMatch(/dibuat sebelum copy dicatat/);
    expect(COPY_SNAPSHOT_LEGACY_MESSAGE).toMatch(/Kembalikan ke Draft/);
    expect(COPY_SNAPSHOT_LEGACY_MESSAGE).toMatch(/Tidak ada yang dikirim ke platform/);
    expect(COPY_SNAPSHOT_LEGACY_MESSAGE).toMatch(/tidak diubah otomatis/);
  });

  it("refuses a non-string or wrong hash and an incomplete current copy", () => {
    expect(checkApprovalCopySnapshot({ copy_snapshot: { version: 2, algorithm: "sha256-netstring", hash: 42, source: "db" } }, proposal).ok).toBe(false);
    expect(checkApprovalCopySnapshot({ copy_snapshot: { version: 2, algorithm: "sha256-netstring", hash: "0".repeat(64), source: "db" } }, proposal).ok).toBe(false);
    expect(checkApprovalCopySnapshot({ copy_snapshot: stamped() }, null).ok).toBe(false);
  });

  it.each([
    ["no stamp (written while the migration was not applied)", undefined],
    ["a stamp that is not exactly db", "app"],
    ["a stamp of the wrong case", "DB"],
    ["a non-string stamp", true],
    ["a null stamp", null],
  ])("a v2 snapshot with the RIGHT hash but %s is refused as unverified (the client cannot be trusted to write it)", (_name, source) => {
    const snap = { ...(buildCopySnapshot(proposal) as object), ...(source === undefined ? {} : { source }) };
    expect(checkApprovalCopySnapshot({ copy_snapshot: snap, guard: { version: 2, source: "db" } }, proposal)).toEqual({ ok: false, message: COPY_SNAPSHOT_UNVERIFIED_MESSAGE });
  });

  it("the unverified message is Indonesian, says how to recover and promises no side effect", () => {
    expect(COPY_SNAPSHOT_UNVERIFIED_MESSAGE).toMatch(/belum diverifikasi database/);
    expect(COPY_SNAPSHOT_UNVERIFIED_MESSAGE).toMatch(/Kembalikan ke Draft.*ajukan dan setujui ulang/);
    expect(COPY_SNAPSHOT_UNVERIFIED_MESSAGE).toMatch(/Tidak ada yang dikirim ke platform/);
  });
});

describe("checkApprovalGuardVersion: only the number 2 written by the database trigger is proof", () => {
  it("accepts 2", () => expect(checkApprovalGuardVersion(2)).toEqual({ ok: true }));
  it.each([[null], [undefined], [1], [3], ["2"], [true], [{}]])("refuses %j with the unverified message", (v) => {
    expect(checkApprovalGuardVersion(v)).toEqual({ ok: false, message: COPY_SNAPSHOT_UNVERIFIED_MESSAGE });
  });
});
