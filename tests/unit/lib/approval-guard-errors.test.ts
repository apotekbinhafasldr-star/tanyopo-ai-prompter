import { describe, expect, it } from "vitest";
import { ALREADY_SUBMITTED_MESSAGE, describeApprovalGuardError } from "@/lib/campaigns/approval-guard-errors";

describe("describeApprovalGuardError", () => {
  it("maps the unique violation (code or index name) to the already-submitted message", () => {
    expect(describeApprovalGuardError({ code: "23505", message: "duplicate key" })).toBe(ALREADY_SUBMITTED_MESSAGE);
    expect(describeApprovalGuardError({ message: 'violates unique constraint "prompter_approvals_one_active_launch"' })).toBe(ALREADY_SUBMITTED_MESSAGE);
  });

  it.each([
    ["approval_role", /tidak diizinkan/],
    ["approval_owner_only", /Hanya Owner/],
    ["approval_tenant_mismatch", /tenant/],
    ["approval_campaign_not_found", /tidak ditemukan/],
    ["approval_campaign_status", /Draft/],
    ["approval_resource_invalid", /tidak valid/],
    ["approval_copy_incomplete", /Teks iklan belum lengkap/],
    ["approval_destination_invalid", /Tujuan iklan/],
    ["approval_campaign_changed", /TIDAK dikonsumsi/],
    ["approval_transition_invalid", /tidak diizinkan/],
    ["approval_immutable_column", /tidak dapat diubah/],
    ["approval_delete_forbidden", /tidak dapat dihapus/],
    ["approval_no_identity", /Sesi tidak dikenali/],
    ["approval_trusted_close_only", /hanya boleh menutup/],
  ])("maps %s to an Indonesian message", (code, expected) => {
    expect(describeApprovalGuardError({ code: "P0001", message: code })).toMatch(expected);
  });

  it("maps the lock-down error (rollback revoked writes) to a clear message that nothing was saved", () => {
    expect(describeApprovalGuardError({ code: "42501", message: "permission denied for table prompter_approvals" })).toMatch(/dikunci sementara.*Tidak ada perubahan yang disimpan/);
  });

  it("returns null for anything else so the caller keeps its generic message", () => {
    expect(describeApprovalGuardError(null)).toBeNull();
    expect(describeApprovalGuardError(undefined)).toBeNull();
    expect(describeApprovalGuardError({ message: "connection reset" })).toBeNull();
    expect(describeApprovalGuardError({ code: "42501", message: "new row violates row-level security policy" })).toBeNull();
  });
});
