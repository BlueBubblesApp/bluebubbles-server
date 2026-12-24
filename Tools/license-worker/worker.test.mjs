#!/usr/bin/env node
//
// The issuer end to end, with Creem and KV faked: a purchase is reported, something happens to
// it, and a Mac asks. What is asserted is the answer the Mac gets, because that is what decides
// whether somebody keeps what they paid for.
//
//   node --test Tools/license-worker/worker.test.mjs
//
// The payloads have the shapes Creem documents, including a related object sent whole in one
// event and as a bare id in another. The ids are made up.

import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { beforeEach, test } from 'node:test';

import worker from './worker.js';

const SECRET = 'whsec_test';
const DAY = 86_400_000;
const NOW = Date.now();
const MACHINE = crypto.createHash('sha256').update('test-machine').digest('hex');
const SUBSCRIPTION = 'sub_1';
const MONTHLY = 'prod_73gitvKIG2UJPAgXoLxcQW';
const LIFETIME = 'prod_5W9lhdZqSNMk9Uu0x9vCKq';
const iso = (time) => new Date(time).toISOString();

let env;
/// What Creem says about each key. `active` throughout, as Creem itself leaves it.
let licenses;

beforeEach(() => {
  const entries = new Map();
  env = {
    CREEM_API_KEY: 'creem_test_x',
    CREEM_WEBHOOK_SECRET: SECRET,
    SIGNING_KEY: crypto.randomBytes(32).toString('base64'),
    entries,
    ACTIVATIONS: {
      get: async (key, type) => {
        const value = entries.get(key) ?? null;
        return type === 'json' && value !== null ? JSON.parse(value) : value;
      },
      put: async (key, value) => void entries.set(key, value),
      delete: async (key) => void entries.delete(key),
    },
  };
  licenses = {
    'KEY-M': { id: 'lk_m', product_id: MONTHLY, status: 'active', expires_at: null },
    'KEY-L': { id: 'lk_l', product_id: LIFETIME, status: 'active', expires_at: null },
  };
  globalThis.fetch = async (_url, init) => {
    const license = licenses[JSON.parse(init.body).key];
    return license
      ? Response.json({ ...license, instance: { id: 'lki_1' } })
      : Response.json({}, { status: 404 });
  };
  console.log = () => {};
});

/// Delivers an event as Creem does: the signature is over the exact bytes sent.
async function deliver(eventType, object, { secret = SECRET, tamper = false } = {}) {
  const body = JSON.stringify({ id: 'evt_1', eventType, created_at: Date.now(), object });
  const signature = crypto.createHmac('sha256', secret).update(body).digest('hex');
  const response = await worker.fetch(
    new Request('https://issuer.example/webhook', {
      method: 'POST',
      headers: { 'creem-signature': signature },
      body: tamper ? body.replace('evt_1', 'evt_2') : body,
    }),
    env,
  );
  return response.status;
}

/// What a Mac is told about a key: `revoked`, or the claims of the token it was given.
async function ask(key) {
  const response = await worker.fetch(
    new Request('https://issuer.example/', {
      method: 'POST',
      body: JSON.stringify({ key, machine_id: MACHINE, server_version: 'test' }),
    }),
    env,
  );
  assert.equal(response.status, 200);
  const { token, revoked } = await response.json();
  if (revoked) {
    assert.equal(token, null);
    return 'revoked';
  }
  return JSON.parse(Buffer.from(token.split('.')[1], 'base64url').toString());
}

const buyMonthly = () =>
  deliver('checkout.completed', {
    id: 'ch_1',
    order: { id: 'ord_m', type: 'recurring' },
    subscription: { id: SUBSCRIPTION, status: 'active' },
    license_keys: [{ id: 'lk_m' }],
  });
const buyLifetime = () =>
  deliver('checkout.completed', {
    id: 'ch_2',
    order: { id: 'ord_l', type: 'onetime' },
    license_keys: [{ id: 'lk_l' }],
  });
const subscription = (type, fields) =>
  deliver(`subscription.${type}`, {
    id: SUBSCRIPTION,
    current_period_end_date: iso(NOW + 30 * DAY),
    canceled_at: null,
    updated_at: iso(NOW),
    ...fields,
  });
// The transaction reads `paid` with nothing refunded, which is what Creem sends for a full
// refund: it is copied into the event before the refund is applied to it.
const refundMonthly = (transaction = {}, fields = {}) =>
  deliver('refund.created', {
    created_at: NOW,
    status: 'succeeded',
    refund_amount: 300,
    subscription: { id: SUBSCRIPTION },
    order: { id: 'ord_m' },
    transaction: {
      status: 'paid',
      amount_paid: 300,
      refunded_amount: null,
      period_end: NOW + 30 * DAY,
      ...transaction,
    },
    ...fields,
  });
const dispute = (at = NOW) =>
  deliver('dispute.created', {
    created_at: at,
    transaction: { order: 'ord_m', subscription: SUBSCRIPTION },
  });
const pay = (id, at) =>
  subscription('paid', { status: 'active', last_transaction: { id, created_at: at } });
const refundLifetime = (fields = {}) =>
  deliver('refund.created', {
    created_at: NOW,
    status: 'succeeded',
    refund_amount: 6000,
    order: { id: 'ord_l' },
    transaction: { status: 'paid', amount_paid: 6000, refunded_amount: null, order: 'ord_l' },
    ...fields,
  });

test('a healthy purchase is unaffected', async () => {
  await buyMonthly();
  await buyLifetime();
  await subscription('active', { status: 'active' });
  await subscription('paid', { status: 'active', last_transaction: { created_at: NOW } });
  assert.equal((await ask('KEY-M')).sub_end, undefined);
  const lifetime = await ask('KEY-L');
  assert.equal(lifetime.perp, true);
  assert.equal(lifetime.exp - lifetime.iat, 90 * 86_400);
});

test('a key bought before any webhook existed still works', async () => {
  assert.equal((await ask('KEY-M')).tier, 'pro');
});

test('canceled immediately ends now', async () => {
  await buyMonthly();
  await subscription('canceled', { status: 'canceled', canceled_at: iso(NOW - 1000) });
  assert.equal((await ask('KEY-M')).sub_end, Math.floor((NOW - 1000) / 1000));
});

test('canceled at the end of the period keeps what was paid for', async () => {
  await buyMonthly();
  await subscription('scheduled_cancel', { status: 'scheduled_cancel' });
  assert.equal((await ask('KEY-M')).sub_end, Math.floor((NOW + 30 * DAY) / 1000));
});

test('resuming a scheduled cancellation takes the end date away', async () => {
  await buyMonthly();
  await subscription('scheduled_cancel', { status: 'scheduled_cancel' });
  await subscription('active', { status: 'active', updated_at: iso(NOW + 1000) });
  assert.equal((await ask('KEY-M')).sub_end, undefined);
});

test('an unrelated update does not undo a scheduled cancellation', async () => {
  await buyMonthly();
  await subscription('scheduled_cancel', { status: 'scheduled_cancel' });
  await subscription('update', { status: 'scheduled_cancel', updated_at: iso(NOW + 1000) });
  assert.ok((await ask('KEY-M')).sub_end);
});

test('an older event arriving late changes nothing', async () => {
  await buyMonthly();
  await subscription('scheduled_cancel', { status: 'scheduled_cancel' });
  await subscription('active', { status: 'active', updated_at: iso(NOW - DAY) });
  assert.ok((await ask('KEY-M')).sub_end);
});

test('nothing brings a canceled subscription back', async () => {
  await buyMonthly();
  await subscription('canceled', { status: 'canceled', canceled_at: iso(NOW) });
  await subscription('active', { status: 'active', updated_at: iso(NOW + DAY) });
  assert.ok((await ask('KEY-M')).sub_end);
});

test('a failed renewal keeps the license while Creem retries', async () => {
  await buyMonthly();
  await subscription('past_due', { status: 'past_due' });
  await subscription('unpaid', { status: 'unpaid' });
  await subscription('expired', { status: 'active' });
  assert.equal((await ask('KEY-M')).sub_end, undefined);
});

test('a full refund turns the license off', async () => {
  await buyMonthly();
  await buyLifetime();
  await refundMonthly();
  assert.equal(await ask('KEY-M'), 'revoked');
  assert.equal((await ask('KEY-L')).tier, 'pro', 'the other purchase is untouched');
  await refundLifetime();
  assert.equal(await ask('KEY-L'), 'revoked');
});

test('a partial refund does not', async () => {
  await buyLifetime();
  await refundLifetime({ refund_amount: 1000 });
  assert.equal((await ask('KEY-L')).tier, 'pro');
});

test('refunding a month that is over does not end the current one', async () => {
  await buyMonthly();
  await refundMonthly({ period_end: NOW - 5 * DAY });
  assert.equal((await ask('KEY-M')).tier, 'pro');
});

test('a later payment answers a refund, an earlier one does not', async () => {
  await buyMonthly();
  await refundMonthly();
  await subscription('paid', { status: 'active', last_transaction: { created_at: NOW - DAY } });
  assert.equal(await ask('KEY-M'), 'revoked');
  await subscription('paid', { status: 'active', last_transaction: { created_at: NOW + DAY } });
  assert.equal((await ask('KEY-M')).tier, 'pro');
});

test('a dispute turns the license off, and a payment or a refund does not lift it', async () => {
  await buyMonthly();
  await dispute();
  assert.equal(await ask('KEY-M'), 'revoked');
  await refundMonthly();
  await subscription('paid', { status: 'active', last_transaction: { created_at: NOW + DAY } });
  assert.equal(await ask('KEY-M'), 'revoked');
});

test('a refund that arrives before its checkout still counts', async () => {
  await refundMonthly();
  await buyMonthly();
  assert.equal(await ask('KEY-M'), 'revoked');
});

test('a refund resent after the customer paid again changes nothing', async () => {
  await buyMonthly();
  const refund = () => refundMonthly({ id: 'tran_1', created_at: NOW - DAY });
  await refund();
  await pay('tran_2', NOW + DAY);
  await refund();
  assert.equal((await ask('KEY-M')).tier, 'pro');
});

test('refunding an earlier payment leaves the newer one standing, in either order', async () => {
  await buyMonthly();
  await pay('tran_2', NOW - 1000);
  await refundMonthly({ id: 'tran_1', created_at: NOW - 5000 });
  assert.equal((await ask('KEY-M')).tier, 'pro');
  await refundMonthly({ id: 'tran_2', created_at: NOW - 1000 });
  assert.equal(await ask('KEY-M'), 'revoked');
  await refundMonthly({ id: 'tran_1', created_at: NOW - 5000 });
  assert.equal(await ask('KEY-M'), 'revoked', 'the refund of the newer payment still counts');
});

test('the refunded payment, reported again, does not answer its own refund', async () => {
  await buyMonthly();
  await refundMonthly({ id: 'tran_1', created_at: NOW - 5000 });
  await pay('tran_1', NOW - 4000);
  assert.equal(await ask('KEY-M'), 'revoked');
});

test('a payment sent as a bare id answers a refund by its date', async () => {
  await buyMonthly();
  await refundMonthly({ id: 'tran_1', created_at: NOW - DAY });
  await subscription('paid', {
    status: 'active', last_transaction: 'tran_2', last_transaction_date: iso(NOW + DAY),
  });
  assert.equal((await ask('KEY-M')).tier, 'pro');
});

test('a refund that has not gone through does not turn the license off', async () => {
  await buyLifetime();
  await refundLifetime({ status: 'pending' });
  assert.equal((await ask('KEY-L')).tier, 'pro');
});

test('a cancellation resent after it was undone changes nothing', async () => {
  await buyMonthly();
  const cancel = () => subscription('scheduled_cancel', { status: 'scheduled_cancel' });
  await cancel();
  await subscription('active', { status: 'active', updated_at: iso(NOW + 1000) });
  await cancel();
  assert.equal((await ask('KEY-M')).sub_end, undefined);
});

test('a final cancellation counts even when it arrives late', async () => {
  await buyMonthly();
  await subscription('active', { status: 'active', updated_at: iso(NOW + 1000) });
  await subscription('canceled', { status: 'canceled', canceled_at: iso(NOW) });
  assert.equal((await ask('KEY-M')).sub_end, Math.floor(NOW / 1000));
});

test('a dispute lifted by hand stays lifted when it is resent, and a new one counts', async () => {
  await buyMonthly();
  await dispute(NOW - DAY);
  // What lifting a hold by hand stores.
  env.entries.set(`hold:${SUBSCRIPTION}`, JSON.stringify({ reason: 'lifted', at: NOW }));
  await dispute(NOW - DAY);
  assert.equal((await ask('KEY-M')).tier, 'pro');
  await dispute(NOW + DAY);
  assert.equal(await ask('KEY-M'), 'revoked');
});

test('a hold stored without its payment is answered by a payment after the refund', async () => {
  await buyMonthly();
  env.entries.set(`hold:${SUBSCRIPTION}`, JSON.stringify({ reason: 'refund', at: NOW }));
  await pay('tran_1', NOW - DAY);
  assert.equal(await ask('KEY-M'), 'revoked');
  await pay('tran_2', NOW + DAY);
  assert.equal((await ask('KEY-M')).tier, 'pro');
});

test('an event that cannot be recorded is acknowledged and logged by id', async () => {
  const lines = [];
  console.log = (line) => lines.push(line);
  const customer = { email: 'someone@example.com' };
  const unusable = [
    ['checkout.completed', { id: 'ch_1', customer }],
    ['checkout.completed', { id: 'ch_2', order: 'ord_1', customer }],
    ['refund.created', { id: 'ref_1', status: 'succeeded', customer }],
    ['refund.created', { id: 'ref_2', status: 'succeeded', order: 'ord_1', customer }],
    ['dispute.created', { id: 'disp_1', customer }],
    ['subscription.paid', { id: 'sub_9', status: 'active', customer }],
  ];
  for (const [type, object] of unusable) {
    lines.length = 0;
    assert.equal(await deliver(type, object), 200);
    assert.equal(lines.length, 1, `${type} ${object.id}`);
    assert.ok(lines[0].includes(object.id) && !lines[0].includes(customer.email), lines[0]);
  }
});

test('the key\'s own expiry and the subscription\'s end: the earlier wins', async () => {
  await buyMonthly();
  licenses['KEY-M'].expires_at = iso(NOW + 10 * DAY);
  assert.equal((await ask('KEY-M')).sub_end, Math.floor((NOW + 10 * DAY) / 1000));
  await subscription('canceled', { status: 'canceled', canceled_at: iso(NOW) });
  assert.equal((await ask('KEY-M')).sub_end, Math.floor(NOW / 1000));
});

test('an unsigned, wrongly signed or altered event is refused and changes nothing', async () => {
  await buyLifetime();
  const before = [...env.entries];
  const refund = { created_at: NOW, order: 'ord_l', transaction: { status: 'refunded' } };
  assert.equal(await deliver('refund.created', refund, { secret: 'wrong' }), 401);
  assert.equal(await deliver('refund.created', refund, { tamper: true }), 401);
  const unsigned = new Request('https://issuer.example/webhook', { method: 'POST', body: '{}' });
  assert.equal((await worker.fetch(unsigned, env)).status, 401);
  assert.deepEqual([...env.entries], before);
});

test('a missing secret or a failed write is a retry, never an acknowledgment', async () => {
  delete env.CREEM_WEBHOOK_SECRET;
  assert.equal(await buyMonthly(), 500);
  env.CREEM_WEBHOOK_SECRET = SECRET;
  env.ACTIVATIONS.put = async () => {
    throw new Error('KV PUT failed: 429 Too Many Requests');
  };
  await assert.rejects(buyMonthly());
});

test('an event nobody handles is acknowledged', async () => {
  assert.equal(await deliver('credits.granted', { id: 'x' }), 200);
});

test('no name or email address is stored', async () => {
  const customer = { id: 'cust_1', name: 'Test Person', email: 'someone@example.com' };
  await deliver('checkout.completed', {
    order: { id: 'ord_m' }, subscription: { id: SUBSCRIPTION, customer }, customer,
    license_keys: [{ id: 'lk_m', key: 'KEY-M' }],
  });
  await subscription('canceled', { status: 'canceled', canceled_at: iso(NOW), customer });
  const stored = JSON.stringify([...env.entries]);
  for (const secret of [customer.name, customer.email, 'KEY-M']) {
    assert.ok(!stored.includes(secret), secret);
  }
});
