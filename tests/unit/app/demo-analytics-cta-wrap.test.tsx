import { afterEach, describe, expect, it, vi } from "vitest";
import { cleanup, render, screen } from "@testing-library/react";

vi.mock("next/link", () => ({
  default: ({ href, children, ...rest }: { href: string; children: React.ReactNode }) => (
    <a href={href} {...rest}>
      {children}
    </a>
  ),
}));
vi.mock("@/lib/demo/is-demo-request", () => ({ requireDemoSession: vi.fn(async () => undefined) }));

import DemoAnalyticsPage from "@/app/demo/analytics/page";

afterEach(() => cleanup());

// jsdom tidak mengukur layout: ini kontrak kelas (UNIT). Ukuran nyata dijaga harness mobile-360 (kunci viewport/overflowX).
describe("demo analytics: CTA berlabel panjang tidak melebarkan halaman di 360px", () => {
  it("tautan CTA boleh membungkus teks dan tidak nowrap", async () => {
    render(await DemoAnalyticsPage());
    const cta = screen.getByRole("link", { name: /Mulai Gratis dengan Data Anda Sendiri/ });
    const cls = cta.className.split(/\s+/);
    expect(cls).toEqual(expect.arrayContaining(["whitespace-normal", "h-auto", "min-h-12", "max-w-full", "text-center"]));
    expect(cls).not.toContain("whitespace-nowrap");
    expect(cta).toHaveAttribute("href", "/register");
  });
});
