# Licensing

How this server decides what a paid subscription unlocks: the tier a route asks for, the
signed entitlement token that says which tier this Mac holds, the request-time stage that
answers **402 Payment Required**, the route a client asks first, the service that keeps the
token fresh, and the issuer that signs it. Everything here describes the code as built. Why
each part is shaped the way it is lives in
[`decisions/licensing.md`](agents/decisions/licensing.md).

The wire side of the 402, as a client author meets it, is in
[`api.md`](agents/api.md#402-is-the-one-error-with-a-typed-data-and-it-is-documented-per-route).
The audit records the license runtime writes are in
[`AUDIT_LOG.md`](AUDIT_LOG.md#license).

## Where the code lives

| Module or file | What it holds |
|---|---|
| `BBLicenseModel` | The vocabulary, with no I/O: `SubscriptionTier`, `EntitlementToken`, `TokenVerifier`, `LicensePublicKey`, `LicenseEvaluator`, `LicenseWindows`, `LicenseState`, `LicenseStatus`, `LicenseRefusal`, `LicenseLinks`. Also `PaidFeature`, the price list, and `SubscriptionGate`, which enforces it and throws `SubscriptionRequired` |
| `BBLicenseRuntime` | The machinery: `LicenseStore` (persisted state), `EntitlementClient` (the one call to the issuer), `MachineFingerprint`, `LicenseRuntime` (the live status), `LicenseAuditing` |
| `BBInterfaces` | The enforcement: every interface that performs a paid feature asks the gate first |
| `BBHTTPAPI` | `RouteDefinition.feature`, `RouteGroup.feature`, `LicenseStage`, the 402 `SubscriptionRequired` becomes, `ErrorType.paymentRequired` |
| `BBMCP` | `MCPTool.feature`, and the sentence `SubscriptionRequired` becomes for an assistant (`MCPSubscription`) |
| `LicenseService` | The daily refresh, its alerts and its health, under `Sources/BlueBubblesServerCore/Composition/Services/` |
| `SubscriptionReport` | The discovery route's projection, in `BBInterfaces` |
| `SubscriptionSettings`, `SubscriptionPolicy` | The app's Subscription tab and every sentence it shows |
| `Tools/license-worker/` | The issuer: a Cloudflare Worker that exchanges a Creem license key for a signed token |

## Tiers are ordered values

A tier is a `SubscriptionTier`: an `id` (stable, lowercase, on the wire), a `rank` (order
only) and a `displayName`. One tier ships, `SubscriptionTier.pro`, at rank 1, and
`SubscriptionTier.shipped` is the list a client is shown. Rank 1 rather than 0 leaves "no
license" below every tier without a sentinel.

Identity and order are separate questions. Two tiers are equal when their ids match, and
compare by rank alone; `satisfies(_:)` is `rank >= floor.rank`. The rank travels in the
token, and `SubscriptionTier.resolve(id:rank:)` keeps the token's rank even for a tier this
build knows, taking only the display name from the build. A tier id the build has never
heard of still orders, through `init(unknownID:rank:)`, so a higher tier sold after a server
shipped satisfies a lower floor on that server.

A `PaidFeature` asks for a minimum tier, and the gate compares tiers alone. The token's `feats`
claim carries feature ids granted beyond the tier, and nothing reads it.

## What is gated

**No v1 route carries a tier.** `SubscriptionGateTests` asserts that no group in
`RouteTable.groups`, and no route in one, declares a `feature`, and that the landing page is
free. `SubscriptionSchemaTests` asserts the same of the OpenAPI document: every gated route
documents a 402, and no v1 operation does. A client that has only called the Node-compatible
surface cannot receive a 402.

What is sold is the list in `Sources/BBLicenseModel/PaidFeature.swift`, each with the tier it
needs. A route group names the feature it serves, on the group so that a capability cannot be
half-declared:

| Paid | Free |
|---|---|
| `AdditiveRoutes.sendLater`, `AdditiveRoutes.appMessages`, `AdditiveRoutes.polls` | `AdditiveRoutes.auth`, `AdditiveRoutes.hydration`, `AdditiveRoutes.alerts` |
| `AdditiveRoutes.stickers`, `AdditiveRoutes.stickerLibrary`, `AdditiveRoutes.genmoji` | `AdditiveRoutes.contactList`, `AdditiveRoutes.contactAvatar`, `AdditiveRoutes.contactCard` |
| `AdditiveRoutes.chatPinning`, `AdditiveRoutes.chatControls` | `AdditiveRoutes.cloudSync`, `AdditiveRoutes.webhookEditing`, `AdditiveRoutes.security` |
| `AdditiveRoutes.faceTime`, `AdditiveRoutes.faceTimeIncoming` | `AdditiveRoutes.findMy`, `AdditiveRoutes.findMySharing`, `AdditiveRoutes.subscription`, `AdditiveRoutes.capabilities`, `AdditiveRoutes.chatTyping`, `AdditiveRoutes.chatContactSharing` |

`SubscriptionGateTests` holds the first column as an explicit list and fails on a group that
is gated without being on it, so moving a group into or out of the paid tier is an edit to
that test in the same change. The test's free list says why those groups stay free. `AdditiveRoutes.subscription` is free by construction; see
[Discovery](#discovery).

**The features card agrees with the route table.** A `PrivateAPICapability` names its own
`PaidFeature`, independent of its `minimumMacOS`, because most of the catalog is free v1
surface and the route table alone cannot say which card a paid group serves.
`SubscriptionCatalogTests` maps each capability id to the group that serves it and fails when
the two disagree in either direction. The capabilities marked paid in
`Sources/BBPrivateAPICatalog/CapabilityCatalog.swift` are the ones a person sees listed on the
Subscription tab.

## The entitlement token

A compact, JWS-shaped string: `base64url(header).base64url(claims).base64url(signature)`,
base64url without padding, signed with Ed25519 over the first two segments joined by a dot.
`TokenVerifier.verify(_:publicKey:)` checks the signature first, then requires the header to
name `EdDSA` (through `CompactToken`, which the access-token verifier shares), then decodes the
claims. The algorithm is fixed by the verifier; the token never chooses it. A claim format
above `TokenVerifier.supportedVersion` is refused rather than half-read.

### Claims

| Claim | Field on `EntitlementToken` | Meaning |
|---|---|---|
| `v` | `version` | Claim-format version |
| `sub` | `subject` | Opaque customer id. The issuer writes `lk_` and the license's id, never an email address |
| `tier`, `rank` | `tier` | The tier id and its rank, resolved as described in [Tiers](#tiers-are-ordered-values) |
| `feats` | `features` | Feature ids beyond the tier floor. Empty in normal operation |
| `machine` | `machine` | Lowercase hex SHA-256 of this Mac's identifier |
| `iat`, `exp` | `issuedAt`, `expiresAt` | Issued-at and token expiry, epoch seconds |
| `sub_end` | `subscriptionEndsAt` | When the subscription ends. Present only when it is due to end or has; absent while it renews |
| `jti` | `identifier` | Token id, for support and for recognizing a replayed refresh |
| `perp` | `isPerpetual` | Present and true only on a lifetime purchase; absent reads as a subscription |

The claim names are a contract with the issuer and are not the v2 JSON surface, so they do not
follow its casing rule. `exp` and `sub_end` answer different questions: `exp` is when this
token goes stale, and `sub_end` is when the subscription ends and is what a person is shown.

### Lifetimes

`LicenseWindows` is the one place the windows are declared:

| Constant | Value | What it governs |
|---|---|---|
| `LicenseWindows.refreshInterval` | 24 hours | How often `LicenseService` asks the issuer |
| `LicenseWindows.subscriptionTokenLifetime` | 7 days | The `exp` a recurring subscription's token carries |
| `LicenseWindows.perpetualTokenLifetime` | 90 days | The `exp` a lifetime purchase's token carries |
| `LicenseWindows.warningThresholds` | 3 and 5 days | Consecutive refresh failure at which the user is alerted |

The token lifetimes are what the issuer should mint. `worker.js` spells the same seven and
ninety days itself, and nothing but the convention ties the two together. A lifetime
purchase still carries an `exp` and still refreshes, so a refund remains revocable.

There is no offline grace past `exp`. Daily refresh against a seven-day token means seven
consecutive failures before gated routes refuse, and the alerts at three and five days come
first.

### The trust anchor

`LicensePublicKey.base64` is the raw 32-byte Ed25519 public key, compiled into the build. The
private half exists only as the Worker's `SIGNING_KEY` secret. Rotating the key means changing
the constant and shipping a release; the server never fetches a key.

**Enforcement is switched by `LicensePublicKey.isConfigured`.** `LicenseRuntime.gate()` answers
a `SubscriptionGate` over the live status only when the constant is non-empty, and
`SubscriptionGate.unenforced` otherwise, which gates nothing. Every holder of a gate gets it
there. An empty key would otherwise answer
402 to every caller of a gated route with no remedy. The key is set in this tree, so the gate
is enforced, and `TokenVerifierTests` asserts the compiled-in key is present and well formed.

### Machine binding

The composition root computes `MachineFingerprint.of(seed: MachineIdentity.stableSeed)`: the
SHA-256 of the IOKit platform UUID, falling back to the host name when there is none. It is
sent to the issuer as `machine_id`, signed into the `machine` claim, and compared by the
evaluator. A token for another Mac evaluates to `LicenseStatus.machineMismatch`. The issuer uses
the same hash as the Creem activation's instance name, so Creem's activation limit is what
counts Macs; the server never knows how many other Macs hold the key. The check runs in code
the user controls, so it stops casual key sharing and nothing else.

## How a status is decided

`LicenseEvaluator.status(of:)` takes a `LicenseState` (the verified token, the last successful
refresh, the revoked flag and whether a key exists) and a clock, and returns a
`LicenseStatus`. It does no I/O. The order of its checks is the design:

1. Revoked: `.revoked`, before the token is looked at, so a key refunded before this Mac ever
   held a token is reported as revoked rather than as no license.
2. No token: `.unverifiable(since:)` when a key has been entered, `.none` when it has not.
3. Token for another Mac: `.machineMismatch`.
4. `sub_end` in the past: `.expired(at:)`, before staleness, so a genuine end is reported as
   one.
5. `exp` in the past: `.unverifiable(since:)`. The license is not known to be bad.
6. Otherwise `.active` with the token.

`LicenseStatus.refusal(forRequired:)` is the only place a status becomes a decision. A `nil`
floor always passes. A status other than `.active` refuses outright through
`LicenseStatus.blanketRefusal`; an active one below the floor refuses with
`LicenseRefusal.insufficientTier`. Each `LicenseRefusal` owns its wire `reason` and its
sentence:

| `reason` | From | Sentence |
|---|---|---|
| `no_license` | `.none` | This feature requires a BlueBubbles subscription |
| `license_expired` | `.expired` | Your subscription ended on the date in the token |
| `license_revoked` | `.revoked` | This license is no longer active. Please contact support |
| `tier_insufficient` | `.active`, below the floor | This feature requires the required plan, naming the plan held |
| `machine_mismatch` | `.machineMismatch` | This license is activated on a different Mac |
| `validation_unavailable` | `.unverifiable` | Your subscription could not be confirmed. Check this Mac's internet connection |

The reason strings are API: once a client branches on one it is frozen. `LicenseEvaluatorTests`
drives every window against `ManualClock`, including a backwards clock jump, and asserts that
expired and unverifiable refuse with different reasons and different sentences.

## The request-time gate

### One gate, below every entrance

`SubscriptionGate.require(_:)` is the whole decision: it returns, or it throws
`SubscriptionRequired`. **The interface that performs a paid feature calls it first**, so a
route, an MCP tool, the app and whatever is added next are refused alike without any of them
checking. An interface takes the gate in its initializer with no default, so one built without
a decision about payment does not compile.

An entrance adds two things and decides neither:

- **The words its reader needs.** `SubscriptionRequired` is the 402 below for a client, and
  `MCPSubscription`'s sentence for an assistant.
- **An early ask, through the same gate**, where the order of refusals matters: `LicenseStage`
  before a body is read, and `MCPEndpoint` before a send is counted. Leaving one out changes
  when a caller is refused, never whether.

`SubscriptionEnforcementTests` calls every paid route's handler with no HTTP stage in front and
no license, and fails for one that answers anything else. It reads the route table, so a new
paid route is covered by being declared. The one it cannot call is `facetime/restart`, which
restarts an app on the Mac: that route is refused by its stage alone.

v1's three FaceTime routes share an interface with paid ones and are free, so they call
`FaceTimeInterface.V1`. Free is what a caller names, never a check it left out.

### Declaring a tier

`feature` is an optional `PaidFeature` on both `RouteGroup` and `RouteDefinition`, `nil` by
default. It is a value rather than a bit in `RouteRequirements`, because an option set cannot
carry an ordered payload. `ResolvedRoute.feature` takes the one of the two that needs the higher
tier, so a route can raise its group's floor and cannot lower it, and `ResolvedRoute.tierFloor`
is that feature's tier. The router and
the OpenAPI generator both read that one value; the generator writes it as an
`x-minimum-tier` extension on each gated operation.

### Where the stage sits

`HTTPAPIBuilder.dispatch` runs the stages in this order:

```
admit (blocklist) -> authenticate -> authorize (scope) -> license -> Private API -> route gates
      -> read body -> validate -> chat database -> handler
```

The license check comes after authentication and scope, so an unauthenticated caller learns
nothing about what this server pays for. It comes before the Private API check, because a
license problem is true whether or not a helper is connected and is the one a person can fix by
deciding something. All three come before the body is read, so a refusal costs no upload.

`LicenseStage.check(_:context:)` asks the gate, which returns at once for no feature and
otherwise reads the runtime's in-memory status: no settings read after the first, and never a
network call. A refusal is reported to the audit log through `LicenseRefusalAuditing`, with the
route template and the client address, and then rethrown.

### The 402 response

```jsonc
{
  "status": 402,
  "message": "This feature requires a BlueBubbles subscription",
  "error": {
    "type": "Payment Required",
    "message": "<the refusal's sentence>"
  },
  "data": {
    "reason": "license_expired",
    "required_tier": "pro",
    "current_tier": null,
    "purchase_url": "https://bluebubbles.app/pricing",
    "subscription_ended_at": 1773446400000
  }
}
```

- `message` is fixed; `error.message` is the `LicenseRefusal` sentence.
- `current_tier` is the held tier, which only an active license has, so it is non-null only on
  `tier_insufficient`.
- `subscription_ended_at` is epoch milliseconds and is present only on `license_expired`. It is
  omitted, never null, when no end is known.
- `purchase_url` is `LicenseLinks.purchase`, a constant rather than a setting.
- `data` carries no license key, no `sub` and no token. `SubscriptionSchemaTests` holds the
  documented `SubscriptionRefusal` schema to the reasons `LicenseRefusal` can produce.

`ErrorType.paymentRequired` is an addition to the reference's error vocabulary, and only a
route that serves a paid feature emits it.

## Services are not gated

The tier is a property of features. `ServiceManifest` has no tier field, no built-in service
declines to run for want of a subscription, and no connection method is paid. The rule any
service gate would have to follow is argued in
[Features carry a tier and services do not](agents/decisions/licensing.md#features-carry-a-tier-and-services-do-not).

## Discovery

### The endpoint

`GET /api/v2/server/subscription`, the `AdditiveRoutes.subscription` group, scope
`server:admin`. It is mounted unconditionally (`AdditiveRoutes.all`) and is never gated: an
unlicensed server's answer is the useful one. `AdminHandlers.registerSubscription(into:context:)`
answers it from `SubscriptionReport(status:)`:

```jsonc
{
  "tier": "pro",
  "status": "active",
  "is_perpetual": false,
  "features": [],
  "subscription_ends_at": 1773446400000,
  "available_tiers": [
    { "id": "pro", "rank": 1, "name": "Pro", "purchase_url": "https://bluebubbles.app/pricing" }
  ]
}
```

- `tier` is null with no entitlement.
- `status` is `LicenseStatus.name`: `none`, `active`, `expired`, `revoked`,
  `machine_mismatch` or `unverifiable`.
- `subscription_ends_at` and `refresh_failing_since` are epoch milliseconds and omitted when
  unknown. `refresh_failing_since` appears only on `unverifiable`, where it is the time of the
  last successful refresh; with no token in hand, `tier` is null and there is no end date.
- `is_perpetual` is reported separately because a missing end date does not mean lifetime.
- `available_tiers` is `SubscriptionTier.shipped`, as data, so a client renders the tiers it is
  given rather than hard-coding one. Each carries its own `purchase_url`.

No key, customer id or token appears. `SubscriptionReportTests` pins the projection.

`GET /api/v2/server/capabilities` (`AdditiveRoutes.capabilities`, free, `messages:read`)
answers the same question per feature: each capability with a `PaidFeature` carries its
`minimum_tier`, and when the license is what stands in the way, `needs_subscription` among its `reasons`
and the `reason` its routes' 402 would carry as `subscription_refusal`. That comes from
`LicenseStatus.refusal(forRequired:)`, the gate's own decision, so the two cannot disagree. It
carries no tier held and no status: those stay on this `server:admin` route. See
[`api/README.md`](api/README.md#capabilities-get-apiv2servercapabilities).

### In the app

The Subscription tab, `SettingsTab.subscription`, is `SubscriptionSettings`. It reads the
report through `model.subscription` (`SubscriptionAccess`) with a `ScreenModel` keyed on the
server phase, and does not poll. A key typed into the field is written to `license_key` and
exchanged at once through `SubscriptionAccess.refresh()`, as the operator; the field then
clears, and nothing reads the key back. Depending on the state, the page also offers **Check now** and
**Remove from this Mac**, and lists what the tier adds from
`PrivateAPICapability.subscriptionListing`, with a macOS picker. Every sentence is `SubscriptionPolicy`'s, and `SubscriptionPolicyTests` asserts that an
ended subscription and an unconfirmed one say different things.

On the Private API features card, `FeatureAvailability.needsSubscription` marks a paid
capability. Availability resolves the helper before the tier, so a server without the Private
API is never offered a subscription for something that still would not work. There is no
"manage subscription" link; see
[the decision](agents/decisions/licensing.md#there-is-no-link-to-the-vendors-billing-portal).

### `server/info` carries nothing

`GET /api/v1/server/info` has no license or subscription field. It is diffed by the parity
harness, which reports an added key as drift, so subscription state lives on the v2 route and
nowhere else.

## Settings and storage

Declared in `SettingsRegistry+Subscription.swift`:

| Key | Declaration | Kind | Notes |
|---|---|---|---|
| `license_key` | `Settings.licenseKey` | Secret | In the Keychain. No service may declare a read of it. Hidden |
| `license_token` | `Settings.licenseToken` | Confidential | The signed token. Not secret, so the evaluator reads it without a Keychain prompt; confidential, so an audit record of its daily rewrite withholds the value. Hidden |
| `license_last_check` | `Settings.licenseLastCheck` | Int | Epoch seconds of the last successful refresh; zero means never. Hidden |
| `license_disabled` | `Settings.licenseRevoked` | Bool | Set when the issuer reports the license disabled. Spelled apart from the wire reason `license_revoked`. Hidden |

The issuer is not a setting: a release build sends a key to `LicenseIssuer.defaultEndpoint`
and nowhere else, and only a debug build takes `--license-endpoint` for a local one
(`Sources/BBSettings/FixedEndpoints.swift`), because a key sent where a file or an imported
archive said is a key handed to whoever wrote it.

The Subscription tab writes `license_key`, and so does `--set license_key=…` on the command
line. Everything else goes through `LicenseStore`, which takes the `SettingsStore`
directly, because the secret is not declarable through `ScopedSettings`, and the composition
root builds it. A successful exchange writes the token, the timestamp and a cleared revoked
flag in one batch. A revocation keeps the token as evidence of what was bought. Removing the
license clears every key. A stored token that no longer verifies loads as absent.

`LicenseRuntime` is an actor over the store, the client and the evaluator. Its first
`status()` loads from disk, so a gated request is answered correctly before `LicenseService`
has started; later reads return the stored value. It has no method that returns the key: the
service can ask whether one exists, and the service and the app can ask for an exchange. It verifies a token
before storing it, so a token that fails verification is a failed refresh and the one in hand
stays. It reports each status change on `LicenseRuntime.statusChanges()`.

## The refresh service

`LicenseService`, manifest `BuiltInManifests.license`, identifier
`app.bluebubbles.core.license`. It is in `BuiltInManifests.alwaysOn` and not user-manageable:
the license key is its switch.

- **`canRun` is whether a key exists.** An unlicensed server runs no licensing code.
- **It watches `license_key` without reading it**, so entering, changing or removing a key
  restarts the service. `apply(_:)` answers `.restart`, and the keys it writes are not among
  those it watches.
- **The first check** comes two seconds after start when a key has no entitlement behind it,
  and thirty seconds otherwise (`LicenseService.firstCheckDelay(hasKey:hasEntitlement:)`).
  After that, every `LicenseWindows.refreshInterval`. There is no refresh on wake.
- **`restartPolicy` is `.never`.** A failed refresh is a network failure and the timer comes
  round again.
- **Entitlements**: `network(hosts:)` naming the default issuer host only, and reads and writes
  of the non-secret keys.
- **Alerts**, through `AlertCenter`: a failed refresh logs at debug and alerts only when a
  warning threshold is crossed; a key the issuer refuses alerts at once; a revocation and a
  token that grants nothing (an ended subscription, another Mac) each alert. Each kind has its
  own dedupe key, and the two threshold alerts share one, so the daily tick does not stack
  copies.
- **Health** maps the status: active is running, no key is inactive, every other status is
  degraded with a reason.

`EntitlementClient.exchange(key:machine:)` posts with a twenty-second timeout and a 64 KB
response cap. A 4xx other than 408 or 429 is `EntitlementClientError.rejected`, which the
runtime reports as `RefreshOutcome.refused`, a message about the key. A 5xx, 408 or 429 is
`EntitlementClientError.issuerUnavailable`, reported as `RefreshOutcome.failed`, a message about
the network. A `revoked: true` answer carries no token and is persisted.

## The issuer

`Tools/license-worker/` holds a Cloudflare Worker (`worker.js`, configured by `wrangler.toml`)
and is the only code that knows the vendor is Creem: `worker.js` calls its license API and
`purchases.js` reads its webhooks. Its own README covers its design.

### What it speaks

Two routes. `POST /webhook` is Creem's, and is described [below](#cancellations-and-refunds).
`POST /` is the server's, taking `{"key", "machine_id", "server_version"}`. `machine_id` must be 64
lowercase hex characters, because it is signed into the token.

| Outcome | Status | Body |
|---|---|---|
| Entitled, or an ended subscription | 200 | `{"token": "<compact token>", "revoked": false}` |
| License disabled at Creem, or its purchase refunded or disputed | 200 | `{"token": null, "revoked": true}` |
| Not a `POST` | 405 | `{"reason": "method_not_allowed"}` |
| Malformed request | 400 | `{"reason": "malformed_request"}` |
| Unknown license | 404 | `{"reason": "license_not_found"}` |
| Creem refused the license | 403 | `{"reason": "license_not_usable"}` |
| The Worker's own credentials or bindings are wrong | 500 or 502 | `{"reason": "issuer_misconfigured"}` |
| Creem unreachable or answering unexpectedly | 502 | `vendor_unreachable` or `vendor_response_unexpected` |

A reason is never forwarded to an API client. It reaches the Worker's log and the
`license.refresh_failed` audit record, and the alert `LicenseService` raises for a refused key
quotes it inside the client error's sentence.

### How it works

It activates the Mac with Creem's `/v1/licenses/activate` on first sight, using the machine hash
as the instance name, and validates with `/v1/licenses/validate` after that. The instance id is
kept in the `ACTIVATIONS` KV namespace under a SHA-256 of key and machine, written before the
response because there is no Creem call that recovers it. A 404 from validate clears the entry
and re-activates once. A `disabled` license answers revoked, and so does one whose purchase is
[refunded or disputed](#cancellations-and-refunds), whatever its status. Otherwise `active`,
`inactive` and `expired` each mint a token, so an ended subscription reaches the app with its
end date.

The `PRODUCTS` map turns a Creem product id into a tier, a rank and whether it is a lifetime
purchase. A product missing from the map is issued the fallback tier and logged. `sub_end` is
the earlier of Creem's `expires_at` and the end of a canceled or paused subscription, and is
absent when there is neither. `perp` comes from the product map alone.

`CREEM_API_BASE` selects the test or production Creem API and defaults to test when unset. The
three secrets are `SIGNING_KEY`, the raw 32-byte seed in base64, `CREEM_API_KEY`, and
`CREEM_WEBHOOK_SECRET`.

### Cancellations and refunds

Creem leaves a license key `active` after its subscription is canceled or its payment refunded,
so the key's status cannot say that somebody stopped paying. Creem reports those as webhooks,
and `purchases.js` records them in `ACTIVATIONS`: which purchase a license came from, when that
purchase ends, when it was last paid for, and whether it is refunded or disputed. It stores ids
and dates only.

| At Creem | What the Mac is told |
|---|---|
| Canceled at the end of the period, or paused | `sub_end` at the end of the paid period |
| Canceled immediately | `sub_end` at the cancellation, so the subscription has ended |
| Resumed | No `sub_end` |
| Renewal failed | Nothing changes until Creem gives up and cancels |
| Refunded in full | `revoked`, until there is a payment newer than the refunded one on the same subscription |
| Refunded in part, even if several refunds add up to the whole | Nothing changes |
| Refunded for a period already over, or for a payment since followed by another | Nothing changes |
| Refund not completed | Nothing changes |
| Disputed | `revoked`, until the hold is marked as lifted by hand |

**An event sent twice, late or out of order changes nothing that is newer.** Creem retries a
delivery for hours and promises no order. So nothing is deleted when a refund is answered by a
payment or a cancellation is undone: the record keeps its date, and an older event is recognized
as old. A final cancellation is the exception, taken whenever it arrives, because Creem never
revives one.

A change reaches a Mac at its next exchange. A webhook's `creem-signature` is checked against
`CREEM_WEBHOOK_SECRET` before its body is read. An event that cannot be recorded is acknowledged
and logged with its id. A license whose checkout was never recorded is
judged on its Creem status alone, so a lost webhook leaves features on rather than off.

`backup.js` copies `ACTIVATIONS` to an R2 bucket once a day and drops copies older than ninety days, and
`restore.mjs` puts back what KV has lost since.

### Keys and tests

`node keygen.mjs --selftest` generates the keypair once and checks that the halves match. The
public half goes into `LicensePublicKey.base64`; the private half goes into the Worker secret
and never into the repository.

`node selftest.mjs` mints a token through the Worker's own PKCS8 re-wrap of a raw seed and
prints it with its public key. `WorkerCompatibilityTests` verifies that output with the real
`TokenVerifier`, which is what catches a disagreement on padding, the signing input, the key
encoding or a claim spelling: each is silent when wrong.

`node --test Tools/license-worker/worker.test.mjs` runs the Worker against a faked Creem and KV,
and asserts what a Mac is told after each event above. `backup.test.mjs` beside it covers the
daily copy and what a restore puts back. CI runs both.

## Prices

No price is in this tree. They are set on the products in the Creem dashboard and shown on the
purchase page, `LicenseLinks.purchase`. `worker.js` maps three product ids to the `pro` tier,
one of them a lifetime purchase.

## Tests

| Test | What it holds |
|---|---|
| `SubscriptionGateTests` | No v1 group or route carries a tier; the paid set is exactly the declared list; floors combine upward |
| `SubscriptionCatalogTests` | The capability catalog and the route table agree on what is paid |
| `SubscriptionSchemaTests` | The OpenAPI 402 schema matches `LicenseRefusal`; every gated route documents a 402 and no v1 route does |
| `TokenVerifierTests`, `SubscriptionTierTests` | Signature, header, version and key handling; tier ordering and unknown tiers |
| `WorkerCompatibilityTests` | A token minted the Worker's way verifies in Swift |
| `LicenseEvaluatorTests` | Every window and the order of checks, against `ManualClock` |
| `LicenseRuntimeTests` | Storage, priming, refresh outcomes, revocation that the store fails to record |
| `SubscriptionEnforcementTests` | Every paid route's handler is refused by the interface behind it, with no HTTP stage in front; v1's FaceTime routes are not |
| `LicenseStageTests` | Free routes pass, the 402 and its reasons, the audit record |
| `LicenseServiceWiringTests`, `LicenseFirstCheckDelayTests` | Registration, `canRun`, the watched key, enforcement composed, audit wiring, the first-check delay |
| `SubscriptionReportTests` | The discovery projection |
| `SubscriptionPolicyTests` | The app's sentences keep ended and unconfirmed apart |
