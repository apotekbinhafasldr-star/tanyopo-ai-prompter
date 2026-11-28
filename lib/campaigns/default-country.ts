import { countryLabel } from "@/lib/i18n/countries";

export const FALLBACK_COUNTRY_LABEL = "Indonesia";

/**
 * Default value of the "Negara target" field: the tenant's own preference (`country_code` from onboarding) as an
 * Indonesian country name, else "Indonesia". Only a well-formed ISO 3166-1 alpha-2 code that Intl knows is used:
 * anything else (null, empty, 3 letters, digits, unknown region) falls back, so the field never shows a raw or
 * garbage code. The field stays visible and editable; this is only the starting value.
 */
export function resolveDefaultCountryLabel(countryCode: string | null | undefined): string {
  const code = (countryCode ?? "").trim().toUpperCase();
  if (!/^[A-Z]{2}$/.test(code)) return FALLBACK_COUNTRY_LABEL;
  const label = countryLabel(code, "id");
  return label === code || label.trim().length === 0 ? FALLBACK_COUNTRY_LABEL : label;
}
