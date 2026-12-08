// Type-checks every Supabase Edge Function with Deno.
//
// `supabase functions deploy` bundles without type checking, so type errors (and the real bugs they often hide,
// e.g. reading a field the provider never sends) reached production unnoticed. This gate runs `deno check` on
// each function's index.ts using the same import map as the edge integration harness (supabase-js from npm,
// edge-runtime types stubbed), so it works without esm.sh/jsr access.
//
// Requires Deno 2 on PATH (or DENO_BIN). In CI, .github/workflows/ci.yml installs it with denoland/setup-deno.
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';

const root = process.cwd();
const functionsDir = path.join(root, 'supabase', 'functions');
const importMap = path.join(root, 'tests', 'integration', 'edge', 'import_map.json');
const deno = process.env.DENO_BIN || 'deno';

const probe = spawnSync(deno, ['--version'], { encoding: 'utf8' });
if (probe.error || probe.status !== 0) {
  console.error(`BLOCKED: Deno is not available (${deno}). Install Deno 2 (https://deno.com) or set DENO_BIN.`);
  process.exit(process.env.CI ? 1 : 2);
}

const functions = fs.readdirSync(functionsDir, { withFileTypes: true })
  .filter((entry) => entry.isDirectory() && !entry.name.startsWith('_') && fs.existsSync(path.join(functionsDir, entry.name, 'index.ts')))
  .map((entry) => entry.name)
  .sort();

let failed = 0;
for (const name of functions) {
  const result = spawnSync(deno, ['check', '--quiet', `--import-map=${importMap}`, path.join(functionsDir, name, 'index.ts')], { encoding: 'utf8', env: { ...process.env, NO_COLOR: '1' } });
  if (result.status === 0) {
    console.log(`PASS ${name}`);
  } else {
    failed += 1;
    console.log(`FAIL ${name}`);
    console.log(`${result.stdout}${result.stderr}`.split('\n').filter((line) => /TS\d+|error/i.test(line)).slice(0, 10).map((line) => `     ${line}`).join('\n'));
  }
}
console.log(`Edge function type check: ${functions.length - failed}/${functions.length} passed, ${failed} failed.`);
if (failed) process.exit(1);
