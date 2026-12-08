#!/usr/bin/env bash
# Builds a throw-away PostgreSQL with minimal Supabase stubs, applies every migration in order and runs every
# SQL regression test in supabase/tests (each against a fresh copy of the migrated database, so tests cannot
# affect one another). Needs PostgreSQL 14+ binaries (initdb, pg_ctl, psql); pgTAP is used when installed.
# Usage: bash supabase/local-test-harness/run-local.sh
#
# This harness lives outside supabase/tests on purpose: `supabase test db` runs every .sql file under
# supabase/tests through pg_prove, and the plain-PostgreSQL stub below must never run against a real stack.
# The live UAT templates (supabase/uat/*.sql) need real IDs and are run by scripts/run-g08/g11-*-uat.mjs.
set -uo pipefail
PGBIN="${PGBIN:-$(dirname "$(ls /usr/lib/postgresql/*/bin/initdb | sort -V | tail -1)")}"
DIR="$(mktemp -d)"; PORT="${PGPORT:-5441}"; HERE="$(cd "$(dirname "$0")/../.." && pwd)"
trap '"$PGBIN/pg_ctl" -D "$DIR/d" stop >/dev/null 2>&1 || true; rm -rf "$DIR"' EXIT
"$PGBIN/initdb" -D "$DIR/d" -A trust >/dev/null && "$PGBIN/pg_ctl" -D "$DIR/d" -o "-p $PORT -k $DIR" -l "$DIR/log" start >/dev/null
P=("$PGBIN/psql" -h "$DIR" -p "$PORT" -X -q -v ON_ERROR_STOP=1)
"${P[@]}" -d postgres -c "create database base" >/dev/null
"${P[@]}" -d base -f "$HERE/supabase/local-test-harness/supabase-stub.sql" >/dev/null
"${P[@]}" -d base -c "create extension if not exists pgtap with schema extensions" >/dev/null 2>&1 || echo "note: pgTAP not installed; runtime_contracts will be reported as failed"
"${P[@]}" -d base -c "create function public.rls_auto_enable() returns void language sql as 'select 1'" >/dev/null   # Supabase-managed helper
# Mirror Supabase's default privileges (ALL on new public objects for the API roles) so the replay is never
# more restrictive than production; migrations must REVOKE what has to stay private.
"${P[@]}" -d base -c "grant usage on schema public to anon, authenticated, service_role;
  alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
  alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;
  alter default privileges in schema public grant all on functions to anon, authenticated, service_role;" >/dev/null
for f in $(ls "$HERE"/supabase/migrations/*.sql | sort); do
  "${P[@]}" -d base -f "$f" >/dev/null 2>"$DIR/err" || { echo "MIGRATION FAILED: $f"; tail -5 "$DIR/err"; exit 1; }
done
failed=0
for t in "$HERE"/supabase/tests/*.sql; do
  name="$(basename "$t" .sql)"
  "${P[@]}" -d postgres -c "drop database if exists t" >/dev/null 2>&1
  "${P[@]}" -d postgres -c "create database t template base" >/dev/null
  if out="$("${P[@]}" -d t -f "$t" 2>&1)" && ! grep -q "not ok" <<<"$out"; then
    echo "PASS $name"
  else
    echo "FAIL $name"; grep -E "ERROR|not ok|#" <<<"$out" | head -5 | sed 's/^/     /'; failed=$((failed + 1))
  fi
done
echo "SQL regression: $failed failed"
exit $((failed > 0))
