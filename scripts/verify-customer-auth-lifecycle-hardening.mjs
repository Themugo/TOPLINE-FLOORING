import fs from 'node:fs';
import path from 'node:path';

const read = (file) => fs.readFileSync(path.join(process.cwd(), file), 'utf8');
const migrations = fs.readdirSync(path.join(process.cwd(), 'supabase/migrations')).sort();
const authMigrationName = migrations.find((name) => name.includes('customer_auth_trigger_order_hardening'));
const migration = authMigrationName ? read(`supabase/migrations/${authMigrationName}`) : '';
const portal = read('src/pages/portal.tsx');
const customerAuth = read('src/lib/customer-portal.ts');
const adminAuth = read('src/hooks/use-data.ts');
const adminGuard = read('src/components/admin/AdminGuard.tsx');
const failures = [];
let passed = 0;
const check = (ok, label) => {
  if (ok) { passed += 1; console.log(`PASS ${label}`); }
  else failures.push(label);
};

check(Boolean(authMigrationName), 'Migration exists to make customer auth trigger order deterministic');
// Supabase no longer lets migrations change triggers on auth.users (42501 "must be owner of relation users"),
// so the ordering fix lives in Topline's own functions (2026-12-08): both trigger functions share one linker.
check(!/\b(CREATE|DROP)\s+TRIGGER\b[^;]*ON\s+auth\.users/i.test(migration),
  'Fix performs no auth.users trigger DDL (not permitted on Supabase)');
check(/CREATE OR REPLACE FUNCTION public\.link_customer_portal_identity\(/.test(migration) &&
  /FUNCTION public\.link_customer_portal_user\(\)[\s\S]*?PERFORM public\.link_customer_portal_identity\(NEW\.id, NEW\.email, NEW\.email_confirmed_at\)/.test(migration),
  'Portal trigger function uses the shared linker');
check(/FUNCTION public\.prepare_customer_registration\(\)[\s\S]*?INSERT INTO public\.customers[\s\S]*?PERFORM public\.link_customer_portal_identity\(NEW\.id, NEW\.email, NEW\.email_confirmed_at\)/.test(migration),
  'Registration links an auto-confirmed signup right after creating the customer, whatever the trigger order');
check(/REVOKE ALL ON FUNCTION public\.link_customer_portal_identity\(uuid, text, timestamptz\) FROM PUBLIC, anon, authenticated/.test(migration),
  'Shared linker is not callable from the browser');
check(/const latestDashboardRequest = useRef\(0\)/.test(portal) &&
  /const requestId = \+\+latestDashboardRequest\.current/.test(portal) &&
  /if \(!isCurrentRequest\(\)\) return/.test(portal),
  'Customer portal dashboard ignores stale auth/data responses');
check(/latestDashboardRequest\.current \+= 1/.test(portal),
  'Customer portal invalidates pending requests on unmount');
check(/onAuthStateChange\(\(event\) =>[\s\S]*?window\.setTimeout\(\(\) => \{[\s\S]*?loadDashboard\(\)/.test(portal),
  'Customer portal defers Supabase calls outside the auth callback lock');
check(/onAuthStateChange\(\(_event, session\) =>[\s\S]*?window\.setTimeout\(\(\) => \{[\s\S]*?checkCurrentStaff\(session\)/.test(adminAuth),
  'Admin auth hook defers Supabase calls outside the auth callback lock');
check(/latestAuthCheck = useRef\(0\)/.test(adminAuth) &&
  /requestId !== latestAuthCheck\.current/.test(adminAuth),
  'Admin auth hook ignores stale profile checks after sign-out or identity changes');
check(/catch \{[\s\S]*?Sign-in could not be completed\. Check your connection and try again\./.test(adminAuth),
  'Admin sign-in handles thrown network failures without leaving loading state stuck');
check(/latestVerification = useRef\(0\)/.test(adminGuard) &&
  /requestId !== latestVerification\.current/.test(adminGuard),
  'Admin route guard ignores stale authorization results');
check(/email: email\.trim\(\)\.toLowerCase\(\)/.test(customerAuth),
  'Customer sign-in normalizes email consistently');
check(/email: input\.email\.trim\(\)\.toLowerCase\(\)/.test(customerAuth),
  'Customer registration normalizes email consistently');
check(/marketing_email_opt_in: input\.marketingEmailOptIn === true/.test(customerAuth),
  'Marketing consent is explicit and opt-in only');
check(/verifyOtp\(\{ token_hash: tokenHash, type \}\)/.test(customerAuth),
  'Email links are confirmed only by explicit token-hash verification action');

if (failures.length) {
  for (const failure of failures) console.error(`FAIL ${failure}`);
  process.exit(1);
}
console.log(`Customer registration and account-access hardening: ${passed}/${passed + failures.length} passed.`);
