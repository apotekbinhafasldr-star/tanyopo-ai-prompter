/**
 * Kill-switch for every LIVE (billed) AI call reachable from the public, no-login demo.
 *
 * FAIL-CLOSED: the live demo AI runs only when `DEMO_AI_ENABLED` is exactly the string "true". Unset, empty, "false",
 * "TRUE", "True", " true", "true ", "1", "yes" or anything else means OFF. There is no default-on path and no fallback to
 * another variable. Evaluated on every call (not cached at import) so a deploy that changes the value takes effect
 * without relying on module load order, and so tests can flip it.
 *
 * Enforcement point: the two server actions in features/demo/ai-actions.ts call this FIRST, before reading the demo
 * cookie, before the rate limiter, before any database write (lib/demo/ai-usage.ts) and before routeStructuredGeneration.
 * Server actions are reachable by a direct POST without the UI, so the UI message is a courtesy, never the control.
 *
 * Deliberately independent of DEMO_SESSION_SECRET: the static demo (/demo pages, canned content) keeps working while this
 * is off. Pure and dependency-free so it is unit-testable and safe to import from anywhere.
 */
export const DEMO_AI_ENABLED_ENV = "DEMO_AI_ENABLED";

export function isDemoAiEnabled(): boolean {
  return process.env.DEMO_AI_ENABLED === "true";
}
