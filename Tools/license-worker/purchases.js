//  What happened to a purchase after it was made: canceled, refunded, disputed.
//
//  CREEM LEAVES THE KEY ON. Canceling a subscription and refunding a payment both leave the
//  license key `active`, measured in test mode for an immediate cancellation, a refunded
//  subscription payment and a refunded lifetime purchase. So the license's own status cannot
//  say that somebody stopped paying, and nothing on the license names the purchase it came
//  from. Creem's webhooks say both, and this file is what remembers them.
//
//  Four kinds of KV entry, one FACT each. A refund that also cancels the subscription sends two
//  events at once, and two events writing one entry is a lost update:
//
//    purchase:<license id>       {subscription, order}, from `checkout.completed`
//    ending:<subscription id>    {ends, status, at}, the newest state heard of; `ends` is null
//                                while it is not due to end
//    paid:<subscription id>      {transaction, at}, the newest payment heard of
//    hold:<purchase id>          {reason, at}, for a refund or a dispute. A refund's also names
//                                the payment it gave back, as {transaction, paid}
//
//  A purchase id is the subscription's for a recurring plan and the order's for a lifetime one.
//  These are filed under the PURCHASE rather than the license, so an event that arrives before
//  the checkout does is still found once it lands.
//
//  AN EVENT CAN ARRIVE TWICE, LATE, OR OUT OF ORDER. Creem retries for hours, promises no order,
//  and gives a delivery resent by hand a new id. So nothing here is deleted to undo it: an entry
//  that was deleted cannot say that an event is old news, and a refund or a cancellation resent
//  after the customer paid again would then turn them off. Each entry keeps the newest thing
//  known, dated by the purchase and never by the delivery, and `standing` works out what they
//  mean together.
//
//  Ids and dates only. The events carry a name and an email address; neither is stored or logged.
//
//  A LOST EVENT FAILS OPEN. A license with no entry here is treated as it was before this file
//  existed: somebody keeps features they stopped paying for, and the dashboard's Disable button
//  ends it. The other direction would cut off a paying customer over a delivery problem.

const PURCHASE = "purchase:";
const ENDING = "ending:";
const PAID = "paid:";
const HOLD = "hold:";

// MARK: - Receiving

/// One webhook delivery. Answers `{status, reason}`; a non-2xx makes Creem deliver it again,
/// four more times over about seven hours, so only a failure worth repeating may answer one.
export async function receive(request, env) {
  if (!env.CREEM_WEBHOOK_SECRET) {
    console.log("webhook refused: CREEM_WEBHOOK_SECRET is not set");
    return { status: 500, reason: "issuer_misconfigured" };
  }

  // The RAW bytes. The signature covers them, and a parsed and re-encoded body is different.
  const raw = await request.arrayBuffer();
  const signature = request.headers.get("creem-signature") ?? "";
  if (!(await isSigned(raw, signature, env.CREEM_WEBHOOK_SECRET))) {
    console.log("webhook refused: the signature does not match");
    return { status: 401, reason: "bad_signature" };
  }

  let event;
  try {
    event = JSON.parse(new TextDecoder().decode(raw));
  } catch {
    console.log("webhook refused: the body is not JSON");
    return { status: 400, reason: "malformed_request" };
  }
  const type = typeof event?.eventType === "string" ? event.eventType : "";
  const object = event?.object;
  if (!type || !object) {
    console.log("webhook refused: it names no event or carries no object");
    return { status: 400, reason: "malformed_request" };
  }

  if (type === "checkout.completed") await recordPurchase(object, env);
  else if (type === "refund.created") await recordRefund(object, env);
  else if (type === "dispute.created") await recordDispute(object, env);
  else if (type.startsWith("subscription.")) await recordSubscription(type, object, env);
  // Anything else is acknowledged: refusing an event nobody handles only has it sent again.
  return { status: 200, reason: null };
}

/// Whether `signature` is the hex HMAC-SHA256 of the body. `verify` compares in constant time.
async function isSigned(raw, signature, secret) {
  if (!/^[0-9a-f]{64}$/i.test(signature)) return false;
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["verify"]
  );
  const bytes = Uint8Array.from(signature.match(/../g), (pair) => parseInt(pair, 16));
  return crypto.subtle.verify("HMAC", key, bytes, raw);
}

/// Says that an event this file handles could not be recorded.
///
/// It is still acknowledged, since the same bytes sent again record no better, so this line is
/// the only trace of a license that will not end, or will not be found, when it should.
function unrecorded(type, object, why) {
  console.log(`${type} ${idOf(object) ?? "with no id"} was not recorded: ${why}`);
}

/// Which purchase each key came from. An order for several units issues several keys.
async function recordPurchase(checkout, env) {
  const type = "checkout.completed";
  const purchase = { subscription: idOf(checkout.subscription), order: idOf(checkout.order) };
  if (!purchase.subscription && !purchase.order) {
    return unrecorded(type, checkout, "it names no subscription or order");
  }
  const licenses = (checkout.license_keys ?? []).map(idOf).filter(Boolean);
  if (!licenses.length) return unrecorded(type, checkout, "it names no license key");
  for (const license of licenses) await put(env, PURCHASE + license, purchase);
}

/// A subscription's state, read off its STATUS rather than off the event's name: an unrelated
/// `subscription.update` to one already due to end must not read as good news.
async function recordSubscription(type, subscription, env) {
  const id = idOf(subscription);
  if (!id) return unrecorded(type, subscription, "it names no subscription");
  if (type === "subscription.paid") await recordPayment(id, subscription, env);

  // Dated by the subscription, not by the event: a delivery resent by hand carries a new
  // timestamp, and an old cancellation would then outrank the resumption that followed it.
  const at = moment(subscription.updated_at);
  const status = subscription.status;
  const known = await read(env, ENDING + id);
  // `canceled` is terminal at Creem, and nothing after it brings a subscription back. So it is
  // taken whenever it arrives, and everything else only when it is news.
  if (known?.status === "canceled") return;
  if (status === "canceled") {
    const ends = moment(subscription.canceled_at) || at || Date.now();
    return put(env, ENDING + id, { ends, status, at });
  }
  if (known && at < known.at) return;

  if (status === "scheduled_cancel" || status === "paused") {
    // Paid for until the end of the period, so that is when it stops.
    const ends = moment(subscription.current_period_end_date);
    if (!ends) return unrecorded(type, subscription, "it does not say when the period ends");
    await put(env, ENDING + id, { ends, status, at });
  } else if (status === "active" || status === "trialing") {
    // Kept although nothing is ending, so that a cancellation from before it is seen to be old.
    await put(env, ENDING + id, { ends: null, status, at });
  }
  // `past_due` and `unpaid` change nothing. Creem is still trying to collect, and sends
  // `canceled` when it gives up.
}

/// The newest payment, which is what answers a refund of an earlier one.
async function recordPayment(id, subscription, env) {
  // Whole in some events and a bare id in others, with its date beside it either way.
  const last = subscription.last_transaction;
  const at = moment(last?.created_at) || moment(subscription.last_transaction_date);
  if (!at) return unrecorded("subscription.paid", subscription, "it does not date the payment");
  const known = await read(env, PAID + id);
  if (known && known.at >= at) return;
  await put(env, PAID + id, {
    transaction: idOf(last) ?? idOf(subscription.last_transaction_id),
    at,
  });
}

/// A FULL refund turns the license off. A partial one is a discount.
///
/// Judged by the refund's OWN amount. The transaction inside the event is a copy from before
/// the refund: a fully refunded payment arrives as `paid`, with nothing refunded. Both amounts
/// are in the currency the customer paid in.
///
/// Several partial refunds that add up to the whole are not noticed; Disable ends those.
async function recordRefund(refund, env) {
  const type = "refund.created";
  // No other status is documented, and money that has not gone back is no refund.
  if (refund.status !== "succeeded") {
    return unrecorded(type, refund, `its status is ${refund.status}`);
  }
  const id = purchaseOf(refund);
  if (!id) return unrecorded(type, refund, "it names no subscription or order");

  const transaction = refund.transaction ?? {};
  const isRefunded = transaction.status === "refunded";
  if (!isRefunded && !(transaction.amount_paid > 0)) {
    return unrecorded(type, refund, "it does not say what was paid");
  }
  if (!isRefunded && !(refund.refund_amount >= transaction.amount_paid)) {
    console.log(`refund ${refund.id} is partial; the license stays on`);
    return;
  }

  const at = moment(refund.created_at);
  // Refunding a month that is already over says nothing about the one being paid for now.
  const isRecurring = Boolean(idOf(refund.subscription) || idOf(transaction.subscription));
  if (isRecurring && transaction.period_end && moment(transaction.period_end) < at) return;

  const paid = moment(transaction.created_at) || at;
  const known = await read(env, HOLD + id);
  // A dispute outlasts a refund: it is lifted by hand, and a refund is answered by a payment.
  if (known?.reason === "dispute") return;
  if (known?.reason === "lifted" && at <= known.at) return;
  // The refund of the newer payment is the one that counts.
  if (known?.reason === "refund" && paidFor(known) > paid) return;
  await put(env, HOLD + id, { reason: "refund", at, transaction: idOf(transaction), paid });
}

/// A chargeback. Nothing from Creem says one was won, so it is lifted by hand.
/// What is written then is `{reason: "lifted", at}` over the hold, so that the same dispute
/// resent is known to be settled.
async function recordDispute(dispute, env) {
  const id = purchaseOf(dispute);
  if (!id) return unrecorded("dispute.created", dispute, "it names no subscription or order");
  const at = moment(dispute.created_at);
  const known = await read(env, HOLD + id);
  if (known?.reason === "lifted" && at <= known.at) return;
  await put(env, HOLD + id, { reason: "dispute", at });
}

// MARK: - Asking

/// What is known about the purchase behind a license: `{isHeld, ends}`, with `ends` in epoch
/// seconds or null.
///
/// A KV failure THROWS rather than reading as "nothing known". The Mac then keeps the token it
/// has and asks again, where a guess would have issued a fresh one to a refunded license.
export async function standing(licenseID, env) {
  const nothing = { isHeld: false, ends: null };
  if (!licenseID) return nothing;
  const purchase = await read(env, PURCHASE + licenseID);
  if (!purchase) return nothing;

  const { subscription, order } = purchase;
  const [hold, ending, payment] = await Promise.all([
    read(env, HOLD + (subscription ?? order)),
    subscription ? read(env, ENDING + subscription) : null,
    subscription ? read(env, PAID + subscription) : null,
  ]);
  return {
    isHeld: isHeld(hold, payment),
    ends: ending?.ends ? Math.floor(ending.ends / 1000) : null,
  };
}

/// Whether a refund or a dispute still stands. A payment newer than the one refunded answers the
/// refund: somebody refunded a month and left subscribed is paying again once the next one is
/// collected, and a refund of an earlier payment never touched the current one. Nothing but a
/// person answers a dispute.
function isHeld(hold, payment) {
  if (hold?.reason === "dispute") return true;
  if (hold?.reason !== "refund") return false;
  const isSamePayment = Boolean(hold.transaction) && hold.transaction === payment?.transaction;
  return isSamePayment || !(payment?.at > paidFor(hold));
}

/// When the payment a refund gave back was made. A hold written before this was kept has only
/// the refund's own date, which is later.
function paidFor(hold) {
  return hold.paid ?? hold.at;
}

// MARK: - Reading Creem's shapes

/// Creem sends a related object whole in one event and as a bare id in another.
function idOf(value) {
  return (typeof value === "string" ? value : value?.id) || null;
}

function purchaseOf(object) {
  const transaction = object.transaction ?? {};
  return (
    idOf(object.subscription) ??
    idOf(transaction.subscription) ??
    idOf(object.order) ??
    idOf(transaction.order)
  );
}

/// Epoch milliseconds from either spelling: a number on some objects, ISO 8601 on others.
/// Zero when there is none, which orders before everything.
function moment(value) {
  const time = typeof value === "number" ? value : Date.parse(value ?? "");
  return Number.isFinite(time) ? time : 0;
}

function read(env, key) {
  return env.ACTIVATIONS.get(key, "json");
}

function put(env, key, value) {
  return env.ACTIVATIONS.put(key, JSON.stringify(value));
}
