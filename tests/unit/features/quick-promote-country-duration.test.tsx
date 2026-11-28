import { afterEach, describe, expect, it, vi } from "vitest";
import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import type { ReactNode } from "react";

vi.mock("next/link", () => ({
  default: ({ href, children }: { href: string; children: ReactNode }) => <a href={href}>{children}</a>,
}));
vi.mock("@/features/promote/actions", () => ({
  generateQuickCampaignDraftAction: vi.fn(async () => ({ error: null })),
}));
vi.mock("@/features/promote/purchase-destination-field", () => ({
  PurchaseDestinationField: ({ onValidityChange }: { onValidityChange: (ok: boolean) => void }) => (
    <button type="button" onClick={() => onValidityChange(true)}>
      destinasi-valid
    </button>
  ),
}));

import { QuickPromoteWizard } from "@/features/promote/quick-promote-wizard";
import { primaryGoals } from "@/schemas/onboarding";

afterEach(cleanup);

const products = [
  { id: "550e8400-e29b-41d4-a716-446655440000", name: "Kopi Robusta", product_type: "PHYSICAL_PRODUCT", price: 25000, currency: "IDR" },
];

function toStep2(props: { defaultCountry?: string } = {}) {
  const view = render(<QuickPromoteWizard products={products} {...props} />);
  fireEvent.click(screen.getByRole("button", { name: /Kopi Robusta/ }));
  fireEvent.click(screen.getByRole("button", { name: /Lanjut/ }));
  fireEvent.click(screen.getByRole("button", { name: primaryGoals[0].label }));
  fireEvent.click(screen.getByRole("button", { name: "destinasi-valid" }));
  return view;
}
const hidden = (c: HTMLElement, name: string) => (c.querySelector(`input[type="hidden"][name="${name}"]`) as HTMLInputElement).value;
const metaWarnings = () => screen.queryAllByRole("status").some((n) => /Meta/.test(n.textContent ?? ""));
const submit = () => screen.getByRole("button", { name: /Buat Strategi dengan AI/ });

describe("Quick Promote: negara terlihat dengan default, durasi 7/14/30/Atur sendiri", () => {
  it("negara terlihat di langkah 2 (tanpa membuka Lanjutan), default Indonesia, dapat diubah", () => {
    const { container } = toStep2();
    const country = screen.getByLabelText("Negara target") as HTMLInputElement;
    expect(country.value).toBe("Indonesia");
    expect(hidden(container, "targetCountry")).toBe("Indonesia");
    fireEvent.change(country, { target: { value: "Malaysia" } });
    expect(hidden(container, "targetCountry")).toBe("Malaysia");
  });

  it("default mengikuti preferensi tenant bila diberikan", () => {
    toStep2({ defaultCountry: "Malaysia" });
    expect((screen.getByLabelText("Negara target") as HTMLInputElement).value).toBe("Malaysia");
  });

  it("negara tidak lagi digandakan di Pengaturan Lanjutan", () => {
    toStep2();
    fireEvent.click(screen.getByRole("button", { name: /Pengaturan Lanjutan/ }));
    expect(screen.getAllByLabelText(/^Negara/)).toHaveLength(1);
  });

  it("tanpa pilihan durasi: kosong dan tombol tetap aktif (organik tidak diblokir)", () => {
    const { container } = toStep2();
    expect(hidden(container, "durationDays")).toBe("");
    expect(submit()).toBeEnabled();
  });

  it("tombol 7, 14, 30 hari mengisi durasi dan dapat dibatalkan; tidak ada pilihan 1 hari", () => {
    const { container } = toStep2();
    expect(screen.queryByRole("button", { name: /^1 hari$/ })).toBeNull();
    for (const [label, value] of [["7 hari", "7"], ["14 hari", "14"], ["30 hari", "30"]]) {
      fireEvent.click(screen.getByRole("button", { name: label }));
      expect(hidden(container, "durationDays")).toBe(value);
      expect(screen.getByRole("button", { name: label })).toHaveAttribute("aria-pressed", "true");
    }
    fireEvent.click(screen.getByRole("button", { name: "30 hari" }));
    expect(hidden(container, "durationDays")).toBe("");
  });

  it("Atur sendiri organik (tanpa budget): 1 hari DITERIMA, di luar 1..365 atau desimal ditolak; tidak ada peringatan Meta", () => {
    const { container } = toStep2();
    fireEvent.click(screen.getByRole("button", { name: "Atur sendiri" }));
    const input = screen.getByLabelText("Durasi sendiri (hari)");
    expect(submit()).toBeDisabled(); // dipilih tetapi kosong
    for (const bad of ["0", "366", "2.5", "-3"]) {
      fireEvent.change(input, { target: { value: bad } });
      expect(submit(), bad).toBeDisabled();
      expect(input).toHaveAttribute("aria-invalid", "true");
    }
    for (const good of ["1", "2", "45", "365"]) {
      fireEvent.change(input, { target: { value: good } });
      expect(submit(), good).toBeEnabled();
      expect(hidden(container, "durationDays")).toBe(good);
    }
    expect(metaWarnings()).toBe(false);
  });

  it("Atur sendiri dengan budget harian (Meta mungkin): 1 hari ditolak dengan pesan Meta, 2 diterima", () => {
    toStep2();
    fireEvent.change(screen.getByPlaceholderText("Budget harian (IDR)"), { target: { value: "50000" } });
    fireEvent.click(screen.getByRole("button", { name: "Atur sendiri" }));
    const input = screen.getByLabelText("Durasi sendiri (hari)");
    fireEvent.change(input, { target: { value: "1" } });
    expect(submit()).toBeDisabled();
    expect(metaWarnings()).toBe(true);
    fireEvent.change(input, { target: { value: "2" } });
    expect(submit()).toBeEnabled();
  });

  it("budget harian + channel non-Meta (TikTok saja): 1 hari diterima, tanpa peringatan Meta", () => {
    toStep2();
    fireEvent.change(screen.getByPlaceholderText("Budget harian (IDR)"), { target: { value: "50000" } });
    fireEvent.click(screen.getByRole("button", { name: /Pengaturan Lanjutan/ }));
    fireEvent.click(screen.getByRole("button", { name: "TikTok" }));
    fireEvent.click(screen.getByRole("button", { name: "Atur sendiri" }));
    fireEvent.change(screen.getByLabelText("Durasi sendiri (hari)"), { target: { value: "1" } });
    expect(submit()).toBeEnabled();
    expect(metaWarnings()).toBe(false);
  });

  it("budget total tanpa durasi (Meta mungkin) memblokir; memilih 7 hari membuka", () => {
    toStep2();
    fireEvent.change(screen.getByLabelText("Budget total (IDR)"), { target: { value: "500000" } });
    expect(submit()).toBeDisabled();
    fireEvent.click(screen.getByRole("button", { name: "7 hari" }));
    expect(submit()).toBeEnabled();
  });
});
