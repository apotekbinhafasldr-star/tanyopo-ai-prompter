import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { FALLBACK_COUNTRY_LABEL, resolveDefaultCountryLabel } from "@/lib/campaigns/default-country";
import { resolveTargetCountry } from "@/lib/campaigns/meta-launch-preflight";

describe("default negara target (preferensi tenant, fallback Indonesia)", () => {
  it("kode ISO valid menjadi nama negara berbahasa Indonesia", () => {
    expect(resolveDefaultCountryLabel("ID")).toBe("Indonesia");
    expect(resolveDefaultCountryLabel("MY")).toBe("Malaysia");
    expect(resolveDefaultCountryLabel("SG")).toBe("Singapura");
  });
  it("huruf kecil dan spasi dinormalkan", () => {
    expect(resolveDefaultCountryLabel("my")).toBe("Malaysia");
    expect(resolveDefaultCountryLabel("  sg ")).toBe("Singapura");
  });
  it("null, undefined, kosong -> Indonesia", () => {
    expect(resolveDefaultCountryLabel(null)).toBe(FALLBACK_COUNTRY_LABEL);
    expect(resolveDefaultCountryLabel(undefined)).toBe(FALLBACK_COUNTRY_LABEL);
    expect(resolveDefaultCountryLabel("")).toBe(FALLBACK_COUNTRY_LABEL);
    expect(resolveDefaultCountryLabel("   ")).toBe(FALLBACK_COUNTRY_LABEL);
  });
  it("kode tidak dikenal atau bentuk salah -> Indonesia, tidak pernah kode mentah", () => {
    for (const bad of ["ZZZ", "IDN", "1", "12", "I", "??", "Indonesia"]) {
      expect(resolveDefaultCountryLabel(bad)).toBe("Indonesia");
    }
  });
  it("fallback sendiri lolos resolver peluncuran (nilai bawaan tidak pernah memblokir)", () => {
    expect(resolveTargetCountry(FALLBACK_COUNTRY_LABEL).ok).toBe(true);
    expect(resolveTargetCountry(resolveDefaultCountryLabel("MY")).ok).toBe(true);
  });
  it("page.tsx memakai fungsi ini dan meneruskannya ke Quick Promote", () => {
    const src = readFileSync("app/(app)/promote/page.tsx", "utf8");
    expect(src).toContain("resolveDefaultCountryLabel(brand?.country_code)");
    expect(src).toMatch(/defaultCountry=\{defaultCountry\}/);
  });
});
