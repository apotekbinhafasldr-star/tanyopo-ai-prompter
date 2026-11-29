import type { Metadata } from "next";
import { redirect } from "next/navigation";
import { OnboardingWizard } from "@/features/onboarding/onboarding-wizard";
import { LinoeLogo } from "@/components/brand/linoe-logo";
import { createClient } from "@/lib/supabase/server";
import { evaluateInvite, INVITE_ACCESS_PATH, isInviteGateActive, logInviteDenied } from "@/lib/access/invite-gate";

export const metadata: Metadata = {
  title: "Onboarding — LINOE",
  robots: { index: false, follow: false },
};

export default async function OnboardingPage() {
  // Soft-launch invite gate (onboarding is outside requireSessionContext). No-op while LINOE_INVITE_ONLY is off;
  // a visitor without a session is left to proxy.ts as before.
  if (isInviteGateActive()) {
    const supabase = await createClient();
    const {
      data: { user },
    } = await supabase.auth.getUser();
    if (user) {
      const decision = evaluateInvite(user, { requireConfirmed: true });
      if (!decision.allowed) {
        logInviteDenied("onboarding", decision.reason);
        redirect(INVITE_ACCESS_PATH);
      }
    }
  }

  return (
    <div className="flex min-h-screen flex-col items-center justify-center gap-8 bg-background px-4 py-12">
      <LinoeLogo href={null} />
      <OnboardingWizard />
    </div>
  );
}
