#!/usr/bin/env node
//
// The daily copy and what a restore puts back.
//
//   node --test Tools/license-worker/backup.test.mjs

import assert from 'node:assert/strict';
import { test } from 'node:test';

import { backUp } from './backup.js';
import { plan } from './restore.mjs';

const TIME = Date.UTC(2026, 11, 23, 9);
console.log = () => {};

/// KV and R2, with KV's own limits: a thousand names to a page, a hundred keys to a read.
function storage(entries) {
  const files = new Map();
  const names = [...entries.keys()];
  return {
    files,
    ACTIVATIONS: {
      list: async ({ cursor }) => {
        const start = Number(cursor ?? 0);
        const end = start + 1000;
        const isLast = end >= names.length;
        return {
          keys: names.slice(start, end).map((name) => ({ name })),
          list_complete: isLast,
          ...(isLast ? {} : { cursor: String(end) }),
        };
      },
      get: async (keys) => {
        assert.ok(keys.length <= 100);
        return new Map(keys.map((key) => [key, entries.get(key) ?? null]));
      },
    },
    BACKUPS: {
      put: async (name, body) => void files.set(name, body),
      delete: async (name) => void files.delete(name),
      // Two to a page, so that the cursor is followed.
      list: async ({ cursor }) => {
        const start = Number(cursor ?? 0);
        const all = [...files.keys()].sort();
        const truncated = start + 2 < all.length;
        return {
          objects: all.slice(start, start + 2).map((key) => ({ key })),
          truncated,
          ...(truncated ? { cursor: String(start + 2) } : {}),
        };
      },
    },
  };
}

const purchase = (id, subscription, order = null) => ({
  key: `purchase:${id}`,
  value: JSON.stringify({ subscription, order }),
});
const entry = (key) => ({ key, value: '{}' });
const keys = (entries) => entries.map(({ key }) => key);

test('every entry is copied, past one page, and every aged-out copy goes', async () => {
  const entries = new Map(Array.from({ length: 2345 }, (_, i) => [`k${i}`, `v${i}`]));
  const env = storage(entries);
  // Two that a missed run left behind, and one the backup did not write.
  for (const day of ['2026-08-01', '2026-09-20', '2026-09-24']) env.files.set(`${day}.json`, 'old');
  env.files.set('2026-01-01-by-hand.json', 'kept');
  env.files.set('2026-09-25.json', 'kept');
  await backUp(env, TIME);
  assert.deepEqual(
    [...env.files.keys()].sort(),
    ['2026-01-01-by-hand.json', '2026-09-25.json', '2026-12-23.json'],
  );
  const copy = JSON.parse(env.files.get('2026-12-23.json'));
  assert.deepEqual(new Map(copy.map(({ key, value }) => [key, value])), entries);
});

test('a failed read stores nothing', async () => {
  const env = storage(new Map([['a', '1']]));
  env.ACTIVATIONS.get = async () => {
    throw new Error('KV GET failed');
  };
  await assert.rejects(backUp(env, TIME));
  assert.equal(env.files.size, 0);
});

test('a total loss puts everything back, purchases last', () => {
  const copy = [purchase('lk', 'sub'), entry('hold:sub'), entry('ending:sub'), entry('abc')];
  const { restore, cleared } = plan(copy, []);
  assert.deepEqual(keys(restore), ['hold:sub', 'ending:sub', 'abc', 'purchase:lk']);
  assert.deepEqual(cleared, []);
});

test('what KV still has is left alone', () => {
  const copy = [purchase('lk', 'sub'), entry('hold:sub'), entry('abc')];
  assert.deepEqual(plan(copy, keys(copy)), { restore: [], cleared: [] });
});

test('a hold or an ending whose purchase is intact was cleared on purpose', () => {
  const copy = [
    purchase('lk_m', 'sub', 'ord_m'), entry('hold:sub'), entry('ending:sub'),
    purchase('lk_l', null, 'ord_l'), entry('hold:ord_l'),
  ];
  const { restore, cleared } = plan(copy, ['purchase:lk_m', 'purchase:lk_l']);
  assert.deepEqual(restore, []);
  assert.deepEqual(keys(cleared), ['hold:sub', 'ending:sub', 'hold:ord_l']);
});

test('one lost purchase comes back with its hold, and the others stay as they are', () => {
  const copy = [
    purchase('lk_1', 'sub_1'), entry('hold:sub_1'),
    purchase('lk_2', 'sub_2'), entry('hold:sub_2'),
  ];
  const { restore, cleared } = plan(copy, ['purchase:lk_2']);
  assert.deepEqual(keys(restore), ['hold:sub_1', 'purchase:lk_1']);
  assert.deepEqual(keys(cleared), ['hold:sub_2']);
});
