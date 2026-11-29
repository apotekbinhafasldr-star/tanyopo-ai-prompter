import type { Metadata } from "next";
import { redirect } from "next/navigation";
import { logoutAction } from "@/features/auth/actions";
import { Button } from "@/components/ui/button";
import { LEGAL } from "@/features/legal/legal-meta";
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from "@/components/ui/card";
import { createClient } from "@/lib/supabase/server";
import { INVITE_DENIED_MESSAGE, isUserInvited } from "@/lib/access/invite-gate";

export const metadata: Metadata = {
  title: "Peluncuran Terbatas — LINOE",
};

/**
 * Landing page for a signed-in person who is not on the soft-launch invite list (lib/access/invite-gate.ts).
 * Lives in the (auth) group, outside the (app) layout, so it can never redirect back to itself. Someone who IS
 * allowed (or when the gate is off) is sent on to the dashboard.
 */
export default async function InviteOnlyPage() {
  const supabase = await createClient();
  const {
    data: { user },
  } = await supabase.auth.getUser();

  if (user && isUserInvited(user)) {
    redirect("/dashboard");
  }

  return (
    <Card>
      <CardHeader>
        <CardTitle>Peluncuran terbatas</CardTitle>
        <CardDescription>{INVITE_DENIED_MESSAGE}</CardDescription>
      </CardHeader>
      <CardContent className="flex flex-col gap-3 pt-6">
        <form action={logoutAction}>
          <Button type="submit" className="w-full">
            Keluar
          </Button>
        </form>
        <p className="text-center text-xs text-muted-foreground">
          Minta undangan:{" "}
          <a href={`mailto:${LEGAL.contactEmail}`} className="font-medium text-brand hover:underline">
            {LEGAL.contactEmail}
          </a>
        </p>
      </CardContent>
    </Card>
  );
}
