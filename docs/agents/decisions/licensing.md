# Decisions: licensing

Why the subscription machinery in the Swift server is shaped the way it is. Each section
states a decision that holds in the code and the failure it prevents; how the parts work is
[`LICENSING.md`](../../LICENSING.md). Most servers will never hold a license, so nothing here
may cost an unlicensed server anything.

The index, and how a superseded decision is marked, is [`decisions.md`](../decisions.md).

## The gate runs at request time, never at composition time

**A gated route is mounted, routed and authenticated, and then refused with a 402 that says
why.** A feature flag decides which groups are mounted, once, at composition, and a route in
an unmounted group answers 404. A 404 tells a client the endpoint does not exist, which reads
exactly like a server from before the route existed, and it is the one answer that cannot carry "this needs a
subscription". The answer also changes while the server runs: a key is entered, a
subscription lapses, a refresh succeeds. So `SubscriptionGate` resolves the status at call
time, the way `PrivateAPIStage` does, and is never a composition decision.

The stage sits after authentication and scope, so an unauthenticated prober learns nothing
about what this server pays for, and before the Private API check, because a license problem
is the one a person can fix by deciding something. See
[the request-time gate](../../LICENSING.md#the-request-time-gate).

## The interface refuses, not the entrance (2026-12-23)

**A paid feature is refused by the interface that performs it, through `SubscriptionGate`, and
every entrance only words the refusal.** Enforced at an entrance, the price is a rule each new
entrance has to remember: with the check in the HTTP stage alone, an assistant's poll tool
reached the interface without passing it and gave the feature away. A second check written into
the MCP endpoint closes that hole and leaves the next one open, with two copies of a decision
and a test to keep them in step.

So the gate is a required argument of every interface that does paid work, the price is one
list (`PaidFeature`), and the refusal is one error. The HTTP stage and the MCP endpoint still
ask early, through the same gate, because the order of refusals is theirs to choose: a 402
belongs before a body is read, and a refused send must not spend a token's budget.

## Tiers are ordered values, and the rank travels in the token

**A tier is a value with a rank, a route asks for a minimum, and there is no is-pro boolean anywhere.**
One tier ships, and the types do not know that. A boolean is the shape that would have to be
torn out the day a second tier exists; an ordered value makes that day a declaration. A
route names a floor and never a feature, so the route table expresses one thing. Feature ids
ride in the token for one-off grants the tier model cannot express.

The rank is in the token, not only in the build, because the issuer moves faster than installed
servers do. Without it, a customer on a tier introduced after their server shipped presents an
id the server has never heard of and is refused everything: the customer who paid the most.
With it, an unknown tier still orders. The token's rank wins over the build's for the same
reason: a build whose idea of a rank has drifted must not re-rank a paid entitlement.

## No v1 route ever requires a license

**Gating a route a shipped client already calls is a compatibility break, whatever the license
says.** A client built against the reference has no concept of a 402 on a v1 route, and clients
are not under this project's control. So no group in `RouteTable.groups` may carry a tier,
`SubscriptionGateTests` asserts it, and `SubscriptionSchemaTests` asserts that no v1 operation
documents a 402. The rule is enforced mechanically because the tempting mistake, gating one v1
route because the feature behind it feels premium, is invisible in review.

Additive surface is different. Several v2 groups that were reachable for free before the tier
existed, among them stickers, pinning and muting, are in the paid set. That was a product
decision taken knowingly, and it belongs in release notes rather than being discovered. What
a client cannot be broken by is a v1 route it was built against changing its answer.

## A capability card is one claim about one feature

**If a card covers free and paid surface at once, the split is wrong, not the label.** v1
already reads Find My devices and friends for nothing. The additive Find My group is the same
act done better, and a tier on it charges for a finer-grained version of a free call, which
reads as taking something away. So Find My stays free, and a paid capability is one whose
routes are all in a gated group. `SubscriptionCatalogTests` holds the catalog to the route
table in both directions, because a card that says "subscription" over free routes advertises
a paywall that does not exist, and the reverse refuses a feature the card promised.

A feature compiled out of release builds is not priced either. The Find My sharing group is
debug-only, so a tier on it would price something not in the binary.

## Ungated surface fails open and gated surface fails closed

**A license that cannot be confirmed has no effect on anything ungated, and refuses everything
gated.** No network, an issuer that is down, a corrupt cached token or a clock that jumped:
messaging, notifications, the socket and the UI are untouched. On the gated surface,
unconfirmable means refused, because an entitlement nobody can confirm is not an entitlement
and an offline Mac must not be a way to hold paid features for ever.

Failing closed is proportionate only because base functionality is never gated: the worst case
is a server that still does everything it did before the subscription existed, minus the
extras. The seven-day token is an operational margin, not a grace period. It absorbs a Mac
asleep for a weekend, a rebooted router and a transient issuer failure; shorter turns
infrastructure noise into support tickets, and longer starts to be a loophole. The alerts at
three and five days are what make it defensible, because nobody should discover a lapse by a
feature vanishing.

The cost is that the issuer's uptime becomes every subscriber's uptime. That argues for the
issuer being simple and boringly hosted, not for a wider window.

**The license check never blocks start-up and never makes a network call on the request path.**
The stage reads a value `LicenseRuntime` already holds; the refresh runs on a timer in a
service. A license check that could block would put every gated request behind the network.

## A build with no trust anchor gates nothing

**`LicensePublicKey.isConfigured` decides whether the gate enforces at all.** A build that
cannot verify a token cannot evaluate a license, so enforcing in it would answer 402 to every
caller of a gated route with no possible remedy. Unconfigured answers `SubscriptionGate.unenforced`
rather than a stand-in status that claims to be a license. Putting a key in the constant is
the whole of turning enforcement on.

## Expired and unconfirmed are different answers

**The server says a subscription ended only when it holds a token that says so.** The two are
the same outcome, a refusal, and opposite sentences. "Your subscription ended on 14 March" is
something a person can act on. Saying it to someone whose Mac has been offline for a week tells
a paying customer something false about their own money. That is why `sub_end` is a claim
separate from `exp`, why `license_expired` and `validation_unavailable` are separate reasons,
and why `SubscriptionPolicyTests` pins that the unconfirmed sentences never say the
subscription ended.

The evaluator's order serves the same distinction. The subscription's end is checked before the
token's staleness, so a genuine end is not reported as "could not confirm". Revocation is
checked before the token is even looked at, so a key refunded before this Mac held a token is
not reported as no license and sent to the subscribe button. A key with no token is
unconfirmed rather than unlicensed, so a customer who pasted a valid key on a Mac that could
not reach the issuer is not offered a subscription they paid for moments before. And the issuer
mints a token for an ended subscription, so the end date can reach the screen.

The client error makes the same split one layer down. A refused key and an issuer outage are
different `EntitlementClientError` cases, because folding them told a person with a mistyped
key to check their internet connection indefinitely.

## Perpetual is a claim, never an absent date

**A lifetime purchase is marked by the `perp` claim, never inferred from an absent end date.**
Active recurring subscriptions can also omit an expiry date, so inferring "lifetime" from a
missing end date misclassifies monthly subscribers. An absent claim reads as a subscription,
which is the safe direction.

A lifetime token still expires and refreshes, on a ninety-day window, so a refund or a
chargeback stays revocable. Ninety days exceeds a typical refund window while asking only that
the Mac reach the internet a few times a year.

## A license belongs to a server, never to a client

**One Mac, one license: never per connected client, device token, address or enrolled
principal.** Several people share one server through one tunnel, and an entitlement keyed to a
client would lock out everyone but whoever activated it. Each Mac that activates a license
holds its own machine-bound token verified against `MachineFingerprint`.

## A refusal is discoverable before it happens

**A client can ask what this server holds and what each tier unlocks before calling anything
gated.** That is the same rule the Private API capability report follows. The discovery route is
free and answers on an unlicensed server, because gating the endpoint that explains the gate
would be a closed loop. Its `available_tiers` is data, so a second tier is a non-event for a
client that renders what it is given.

The purchase URL is a constant (`LicenseLinks.purchase`), not a setting, so a server cannot be
pointed at an arbitrary purchase page.

Subscription state is not added to `server/info`. That response is diffed by the parity harness
and an added key is drift that becomes contract the moment a client reads it, so the v2 route
holds it alone.

The same rule applies inside the app. The features card resolves the helper before the tier,
because offering to sell a feature to someone whose Private API is not set up sells them
something that would still not work.

## Features carry a tier and services do not

**No service, and no connection method, is gated, and `ServiceManifest` has no tier field.** A
service has no request to refuse, so the request-time gate does not reach it, and the failure
modes are different in kind. A connection method is how clients reach the server: stopping one
when a license lapses drops the tunnel, strands every client, and does it on a machine that is
often headless and remote. Worse, the license is refreshed over the network, so a gated tunnel
that stopped whenever the license could not be confirmed could cut off the path the server confirms
it over, and the operator's path to fix it. That failure sustains itself.

So any service gate added later has two rules to follow. It gates adoption, never continuation:
an unlicensed server never starts the service, and a licensed one whose subscription lapses
keeps it running and is told. And it never falls back automatically to another connection
method, because methods differ in exposure, and an unattended switch from a private tunnel to a
public one changes who can reach the server without anyone asking. The plugin manifest surface
is frozen, so the tier field arrives only with the first built-in service that needs it.

## A balance never lives in the entitlement token

**Metered features, if any are built, are a second mechanism and not an extension of the
token.** The token is a static grant, cached and verified offline. A balance is mutable and
authoritative, and a balance spent from a cache can be spent twice. A metered check belongs
inside the operation, atomic with the work and the decrement, on this project's side of a
network call; a check in the request chain has gone stale by the time the work runs.

That is also the one category where enforcement is real: removing a metering check from a build
gains nothing when the credits are not in the build. It changes the project's posture from
software that runs on the user's Mac to a service with uptime, per-use cost and abuse handling,
which is a decision to take on purpose. `EntitlementToken`'s header states the constraint where
someone adding a balance would read it.
