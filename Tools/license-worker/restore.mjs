#!/usr/bin/env node
//
// Puts back what KV has lost, from one of the daily copies `backup.js` takes.
//
//   node restore.mjs 2026-12-23            say what would be put back
//   node restore.mjs 2026-12-23 --apply    put it back
//
// It only ADDS. An entry KV already has is newer than the copy, so it is never overwritten.
//
// A MISSING ENTRY IS NOT ALWAYS A LOST ONE. The Worker deletes no `hold:` or `ending:`, but a
// person can, to turn a license back on, and putting one back would turn off a paying customer.
// So a hold or an ending is restored only when its purchase is missing too, which is what a loss
// looks like; the others are listed, and `--include-cleared` restores them as well.
//
// `--local` works on Wrangler's local storage instead of the live one.

import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const BUCKET = 'bluebubbles-license-backups';

/// Which of the copy's entries to put back, given the names KV holds now.
export function plan(copy, present) {
  const live = new Set(present);
  // The purchases KV still has, by the id their holds and endings are filed under.
  const intact = new Set();
  for (const { key, value } of copy) {
    if (!key.startsWith('purchase:') || !live.has(key)) continue;
    const { subscription, order } = JSON.parse(value);
    intact.add(subscription ?? order);
  }

  const restore = [];
  const cleared = [];
  for (const entry of copy) {
    if (live.has(entry.key)) continue;
    const [, id] = /^(?:hold|ending):(.*)$/.exec(entry.key) ?? [];
    (id && intact.has(id) ? cleared : restore).push(entry);
  }
  return { restore: purchasesLast(restore), cleared };
}

/// A purchase that is back marks its holds as cleared on purpose, so an interrupted restore has
/// to have written the holds first.
function purchasesLast(entries) {
  const isPurchase = (entry) => entry.key.startsWith('purchase:');
  return [...entries.filter((entry) => !isPurchase(entry)), ...entries.filter(isPurchase)];
}

function wrangler(...args) {
  return execFileSync('npx', ['wrangler', ...args], {
    cwd: fileURLToPath(new URL('.', import.meta.url)),
    encoding: 'utf8',
    env: { ...process.env, WRANGLER_HIDE_BANNER: 'true' },
    maxBuffer: 1 << 28,
    stdio: ['ignore', 'pipe', 'inherit'],
  });
}

function main(args) {
  const date = args.find((arg) => /^\d{4}-\d{2}-\d{2}$/.test(arg));
  const known = ['--apply', '--include-cleared', '--local'];
  if (!date || args.some((arg) => arg !== date && !known.includes(arg))) {
    console.error('usage: node restore.mjs YYYY-MM-DD [--apply] [--include-cleared] [--local]');
    process.exit(2);
  }
  const where = args.includes('--local') ? '--local' : '--remote';
  const folder = mkdtempSync(join(tmpdir(), 'license-restore-'));
  try {
    const file = join(folder, 'copy.json');
    wrangler('r2', 'object', 'get', `${BUCKET}/${date}.json`, '--file', file, where);
    const copy = JSON.parse(readFileSync(file, 'utf8'));
    const listed = wrangler('kv', 'key', 'list', '--binding', 'ACTIVATIONS', where);
    const present = JSON.parse(listed).map((key) => key.name);

    const { restore, cleared } = plan(copy, present);
    const chosen = args.includes('--include-cleared')
      ? purchasesLast([...restore, ...cleared])
      : restore;
    console.log(`${date}: ${copy.length} entries in the copy, ${present.length} in KV now.`);
    console.log(`${chosen.length} to put back.`);
    if (cleared.length && !args.includes('--include-cleared')) {
      console.log(`${cleared.length} left out, because they look cleared on purpose:`);
      for (const { key } of cleared) console.log(`  ${key}`);
    }
    if (!chosen.length) return;
    if (!args.includes('--apply')) {
      console.log('Nothing was changed. Add --apply to put them back.');
      return;
    }
    writeFileSync(file, JSON.stringify(chosen));
    wrangler('kv', 'bulk', 'put', file, '--binding', 'ACTIVATIONS', where);
    console.log('Done.');
  } catch (error) {
    // Wrangler has already said what went wrong; its stack trace here would only bury it.
    console.error(error.status ? 'Stopped: the Wrangler command above failed.' : error);
    process.exitCode = 1;
  } finally {
    rmSync(folder, { recursive: true, force: true });
  }
}

if (process.argv[1] === fileURLToPath(import.meta.url)) main(process.argv.slice(2));
