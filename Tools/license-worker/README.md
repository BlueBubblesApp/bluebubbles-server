# License issuer

Exchanges a Creem license key for a signed entitlement token. The only thing in the system
that knows there is a vendor: the server verifies an Ed25519 token against a key compiled into
it, so changing payment processor is a rewrite of `worker.js` and `purchases.js` rather than a
server release every user has to install.

Runs on Cloudflare Workers. Its only storage is a small KV namespace and a daily copy of it in
R2, holding ids and dates and no name, email address or license key. Deploying it is the
maintainer's job, and nothing here is needed to build or run the server.

## Why it exists at all

Creem's license endpoints require an `x-api-key`, and that is an **account** credential rather
than a license-scoped one. Shipping it inside a Mac app anybody can unzip would hand every user
a credential against the store. So the Worker is structurally required here, and two further
reasons stand on their own:

- A direct integration would have to cache the vendor's plain JSON to honor the offline window
  ([`docs/LICENSING.md`](../../docs/LICENSING.md#lifetimes)). That cache is an editable text file: change a
  date and you have a permanent license. A signed token can be cached and still not forged.
- The product → tier/lifetime map is configuration here, so repricing or adding a tier is an
  edit and a redeploy with nothing for a user to install.

## What it speaks

The contract is `EntitlementClient` on the server side.

**Request** — `POST /`

```json
{ "key": "…", "machine_id": "<64 hex chars>", "server_version": "1.2.3" }
```

**Response** — `200`

```json
{ "token": "<compact JWS>", "revoked": false }
```

A refused request answers a non-2xx with `{"reason": "…"}`. That reason reaches a log, never a
person: the sentence a customer reads comes from `LicenseRefusal` on the Mac, and the wire
values a client branches on are documented in `docs/api/openapi.json` under
`SubscriptionRefusal`.

`POST /webhook` is Creem's: it reports purchases, cancellations, refunds and disputes, and
`purchases.js` records them. What each one does to a license is in
[`docs/LICENSING.md`](../../docs/LICENSING.md#cancellations-and-refunds).

## Working on it

The tests run without a network or an account:

```bash
node --test worker.test.mjs backup.test.mjs
```

`selftest.mjs` mints a token through the same path the Worker uses, including the PKCS8 re-wrap
of the raw seed, and `Tests/BBLicenseModelTests/WorkerCompatibilityTests.swift` verifies it with
the real `TokenVerifier`. The two sides agree on base64url-without-padding, on the signature
covering `header.claims` rather than the whole token, on raw 32-byte keys rather than DER, and
on the claim spellings. Every one of those is silent when wrong. Regenerate the fixture with
`node selftest.mjs` and paste the three values into that test.

A debug build of the server takes `--license-endpoint` to use another issuer. A release build
sends a license key to the issuer compiled into it, `LicenseIssuer.defaultEndpoint`, and nowhere
else: the key is paid for, so nothing a config file, a stored row or an imported archive holds
may redirect it (`Sources/BBSettings/FixedEndpoints.swift`).

## Things that will bite

- **Creem does not turn a key off when its purchase is canceled or refunded.** The key stays
  `active`, so the webhook is the only thing that ends a license. Handling the same delivery
  twice is safe: each record is dated, and an older event never replaces a newer one.
- **Activation is a prerequisite of validation, not bookkeeping.** `validate` requires an
  `instance_id` that only exists once the machine has been activated, so a customer who has
  spent every activation slot cannot be validated at all.
- **A refused activation says the key was not accepted, never why.** Whatever 4xx Creem sends
  for an exhausted activation limit, the worker answers `403` with `license_not_usable`, unless
  a 403's body mentions an API key or a permission, which it answers as `issuer_misconfigured`
  instead. `EntitlementClient` throws that as a rejection, and `LicenseRuntime` reports it as
  `RefreshOutcome.refused`. Nothing names the device limit, because the worker cannot tell it
  from any other refusal. Telling the person why means a distinct wire reason and a
  `LicenseRefusal` case.
- **KV is load-bearing, not a cache.** No call asks "which instance belongs to this machine", so
  the entry is the only record. The write is awaited rather than deferred for that reason, and a
  404 from validate clears the entry and re-activates once: without that, an instance deleted
  in the dashboard would 404 forever.
- **`expires_at` is null for a subscription, not only for a lifetime purchase.** Inferring
  "perpetual" from a missing date tells every healthy monthly subscriber they bought the
  software outright. The product map is the only thing that knows; the `perp` claim is stated.
- **Only `disabled`, a full refund and a dispute turn a license off.** They answer `revoked`,
  which the Mac stores. `expired` still mints a token carrying the end date, because that is
  what lets the app say "ended on 14 March" instead of "could not confirm".
