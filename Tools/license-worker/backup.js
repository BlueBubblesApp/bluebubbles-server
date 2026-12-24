//  A dated copy of everything in KV, taken once a day.
//
//  KV has no history. A bad deploy or a mistyped `wrangler` command loses the record of which
//  purchase each key came from, and Creem states that once, in a webhook. `restore.mjs` puts a
//  copy back.
//
//  The file is the array `wrangler kv bulk put` reads, so it can be restored without this code.

const KEPT_DAYS = 90;
/// The most keys one KV read accepts.
const BATCH = 100;

/// Copies every entry to R2, and drops the copies that have aged out.
///
/// Any failure THROWS before the write, so a partial copy is never stored as if it were whole
/// and Cloudflare records the run as failed.
export async function backUp(env, time) {
  const entries = [];
  let cursor;
  do {
    const page = await env.ACTIVATIONS.list({ cursor });
    const names = page.keys.map((key) => key.name);
    for (let start = 0; start < names.length; start += BATCH) {
      const values = await env.ACTIVATIONS.get(names.slice(start, start + BATCH));
      // Null when it was deleted since the listing.
      for (const [key, value] of values) if (value !== null) entries.push({ key, value });
    }
    cursor = page.list_complete ? null : page.cursor;
  } while (cursor);

  await env.BACKUPS.put(fileName(time), JSON.stringify(entries));
  await dropAged(env, fileName(time - KEPT_DAYS * 86_400_000));
  console.log(`backed up ${entries.length} entries to ${fileName(time)}`);
}

/// Drops every copy up to and including `oldest`, not that day's alone: a run that failed or
/// never happened would otherwise leave one behind for good.
async function dropAged(env, oldest) {
  const aged = [];
  let cursor;
  do {
    const page = await env.BACKUPS.list({ cursor });
    for (const { key } of page.objects) {
      // Named by date, so they sort by date. Anything else in the bucket is not ours to drop.
      if (/^\d{4}-\d{2}-\d{2}\.json$/.test(key) && key <= oldest) aged.push(key);
    }
    cursor = page.truncated ? page.cursor : null;
  } while (cursor);
  for (const key of aged) await env.BACKUPS.delete(key);
}

function fileName(time) {
  return `${new Date(time).toISOString().slice(0, 10)}.json`;
}
