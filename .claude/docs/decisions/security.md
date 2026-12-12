# Decisions: security

What the security work closed, what it deliberately left open because closing it needs a client
change, and how abuse is bounded without touching the contract. Auth modes and access control
are described in [`AUTH.md`](../../../docs/AUTH.md); the audit log in
[`AUDIT_LOG.md`](../../../docs/AUDIT_LOG.md).

The index, and how a superseded decision is marked, is [`decisions.md`](../decisions.md).

## Security work that shipped, and what it deliberately did not close

A 2023 external report found three chained vulnerabilities enabling a MitM that yields plaintext
messages; planning found a fourth (world-writable Firebase restart channel = unauthenticated
remote DoS).

**Remediations that shipped:**

- Secrets left the disk entirely: Keychain items with an ACL bound to the app's code signature,
  so a different unsigned process running as the same user is *denied*, not merely inconvenienced.
  An Electron install's plaintext files are imported, then deleted, by the migration's
  push-credentials and plaintext-secrets steps, which the user runs.

  Two things learned since, both in `SecretStore.swift`. **The fallback between the data
  protection keychain and the legacy one is not symmetric.** An unentitled build — every
  `swift build`, every ad-hoc `Tools/dev-bundle.sh` bundle — gets `errSecMissingEntitlement` (-34018)
  from a WRITE and `errSecItemNotFound` (-25300) from a READ. The fallback triggered on the
  first status only, so `set` latched and wrote to `login.keychain-db` while `get` believed
  the data protection keychain's "not there" and never looked. A password written by the
  process was read back as ABSENT, resolved to the declared default of `""`, and the
  Connection page showed an empty field with no alert, because nothing had failed. A lookup
  now falls through on not-found too, without latching on it. **And `CheckKeychain`
  could not catch it**: the probe writes before it reads, so its write latched and its read
  went straight to the legacy store. The app reads a password long before it writes one, and
  that ordering was the whole difference.

  **A secret is also read on demand rather than on sight.** The settings screen and the
  service form ask `SettingsStore.presence(ofSecretKey:)`, which answers stored / absent /
  unreadable from an attributes-only query, and materialize the value only when the person
  presses the reveal button. Two reasons: `kSecReturnData` against a legacy item whose ACL
  does not trust the current binary raises the system access panel, and an ad-hoc rebuild
  invalidates that trust every time; and a value nobody asked for should not sit in a SwiftUI
  `@State` string for the life of the view. `OnboardingView` had followed this rule from the
  start; the settings screen was the last place still reading eagerly.
- The blocklist covers `.unauthenticated` routes. `HTTPAPIBuilder.dispatch` used to skip the
  access-control stage entirely for a route that takes no credential, and `GET /` is the only
  such route — the one that reads whatever `landing_page_path` names off disk and returns its
  bytes. An address blocked everywhere else could still fetch it. `admit` runs for every route
  now and only the credential half is conditional; being unauthenticated is a statement about
  the credential, never about who is asking. The convenience `authenticate(_:)` that combined
  the two calls was deleted rather than left unused, because reaching for it is how the two
  came to be skipped together.
- Webhook delivery does not follow redirects unless the webhook says so. `URLSession` follows
  them by default, so the URL an operator approved was never the only address that could
  receive their messages: a 3xx from an approved endpoint re-points the POST, message content
  included, at anything this server can reach. Per-target (`webhook.follow_redirects`,
  `followRedirects` on the wire, a switch beside the URL in the settings window), off for a new
  webhook, and **`true` for one that predates the column** — those have been following
  redirects all along and an upgrade is not the place to change what a working integration
  does. Absent in a request means "leave it", because `createWebhook` upserts on the URL and a
  v1 client re-registering after a reinstall would otherwise disarm the switch by omission.
  ntfy keeps following them and has no switch; its endpoint is typed in by the operator and
  ntfy.sh redirects by design. See `docs/EVENTS.md`.
- A webhook signing secret is a Keychain item the row names by a random reference, never a
  column and never the row id. `app.db` is readable by any process running as this user, which
  is `SecretStore`'s threat model, and a signing secret is exactly what forges a delivery the
  receiver trusts; SQLite reuses row ids, so an id-named item could attach a deleted webhook's
  secret to the next one. A signed webhook whose secret cannot be read FAILS its delivery
  rather than posting unsigned. The secret is never returned over the API and exports only in
  its own sealed section. See `docs/EVENTS.md` § "Signed webhooks".
- `Content-Disposition` escapes the filename. `transfer_name` comes out of `chat.db` and for an
  incoming attachment it is the SENDER's chosen name, pasted into a quoted string: a `"` closed
  it early and truncated the name a client saved under. Not a response split — `swift-http-types`
  legalizes a field value, so CR and LF never reach a socket — so a truncated filename was the
  whole of it. RFC 6266, and the `filename*` half only for a non-ASCII name, so an ordinary
  attachment's header is byte-identical to the reference's. A non-ASCII name's quoted half is
  folded to ASCII (`Ünicöde.jpg` to `Unicode.jpg`, U+202F to a space, the unspellable to `_`)
  so the whole header is printable ASCII; raw UTF-8 there was opaque `obs-text` that each
  recipient decoded its own way. The shipped client never reads this header (its download
  service names a file from the attachment's `transferName`, and nothing in the app names
  `Content-Disposition`), so neither half is a client contract.
- A downloaded tool's executable is confined to its unpack directory. `tar` and `unzip` each
  refuse a `..` component by default (the zip branch by NOT being given `-:`, which is why it
  reads as absence of a flag), and the next thing done to whatever comes back is `chmod 0755`
  plus a quarantine strip — not a step to point at a path this process has not checked itself.
- Firebase rules tightened to least privilege and **auto-remediated on startup**: the FCM service
  fetches the live ruleset, compares, republishes if permissive, and raises a `UserAlert` saying
  what changed.
- Failure-only rate limiting and lockout, per-IP and global, with exponential backoff.

  **Global throttling does not refuse anyone, and that is the correction rather than the
  design.** `AuthenticationStage.admit` and both socket entry points matched
  `case .blocked, .throttled:` and refused both. `.blocked` names one client that has already
  failed ten times; `.throttled` is returned only for `.unresolved`, which is *every* client
  behind a proxy that does not identify them — on the shipped trust policy, any tunnel that
  forwards no `X-Forwarded-For`, since loopback is trusted and there is nothing to read
  through it. So `globalThreshold` bad guesses logged out the entire install, correct password
  included, for a rolling window an attacker can hold open indefinitely from anywhere. On the
  socket it was worse: refused, retried, refused, with the event stream down throughout.

  The cost of fixing it is real and is not recoverable: an unattributable attacker is no
  longer capped at `globalThreshold` guesses per window. **That cap cannot be kept** — you
  cannot both bound guessing and guarantee a correct password works when the two callers are
  indistinguishable — so what replaces it is telling the operator. `raiseThrottleAlert` fires
  and points at `trusted_proxies`, which is the setting that restores attribution and with it
  real per-client blocking. Reaching `.unresolved` on the default policy also means the peer
  is loopback, so the caller already has code running on this Mac.

  One question, asked of `AccessDecision.refusesBeforeCredential` rather than re-derived at
  each of the three call sites, so a new case has to answer it once.
- The chunked upload route has a size ceiling. `POST /message/attachment/chunk` checked
  `index < total` and nothing else, and `total` is the client's own number: declare a billion
  chunks and append until the disk is full. `maximumBodySize` bounds one request; nothing
  bounded the file every request appends to, and the reclaiming sweep ran only on chunk 0
  behind an hourly gate, so an hour was an hour of unbounded writes. `UploadStore` now caps
  one transfer at `defaultMaximumTransferBytes` (1 GB, the same as one whole-file upload may
  be, so unreachable by any shipped client) and deletes the partial file when it refuses
  — leaving it for the sweep would mean the refusal cost an attacker nothing. Transfer ids are
  unbounded, so a per-file cap alone is not a bound on the DIRECTORY: sweeps are now triggered
  by volume (`defaultSweepByteTrigger`) as well as by the clock.
- Minimum password entropy enforced **only when a password is set or changed**: an existing weak
  password keeps working and no client is ever forced to re-authenticate.
- `Authorization` header accepted even under `auth_mode = password`.
- Constant-time comparison against `SecureString`.
- Restart rate limiting (one per hour), freshness validation, and an alert on every remote
  restart.

**Two things that look like holes and are deliberate:**

- **Read on `serverUrl` stays open.** Unauthenticated clients need it, and there is no
  authentication mechanism without Firebase Auth. **Write** is the half that enables the attack,
  and write is what got denied: invisible to every client, because the server writes that
  document through the Admin SDK, which bypasses rules entirely.
- **`/server/commands` stays writable.** It backs the "restart server" button in the app;
  locking it would break a shipping feature, which the contract forbids. The *damage* is bounded
  server-side instead.

- `Access-Control-Allow-Origin` is a setting (`cors_allowed_origin`), default `*`. Previously a
  hardcoded wildcard recorded as accepted residual risk; the reason it stayed was that nobody
  could enumerate which origins real clients use. That reason does not survive contact with what
  CORS actually is — a browser mechanism, invisible to every non-browser client — so narrowing it
  can lock nobody out, and the only question left was whether to offer the switch. The socket
  takes the same policy, because it is on the same port and an operator would reasonably expect
  it to. The socket's `Access-Control-Allow-Headers: *` went with it: the REST side had already
  closed that (a browser must not be able to assert `X-Forwarded-For`) and the socket had gone
  on reflecting the wildcard on the same listener.

**Residual risk, stated plainly:** `serverUrl` is still readable by anyone who enumerates a
project ID; clients still trust the URL they read; remote restart can still be forced (capped,
replay-protected, alerted); the password still travels in query strings for existing clients;
browser origins are wide open until an operator narrows them, because the default has to be
what shipped clients have always seen;
existing installs keep low-entropy project IDs, since GCP project IDs cannot be renamed.

## Deferred: each requires a client change

Do not implement any of these as a default. They are recorded so a future API-version bump
starts from a list rather than a rediscovery exercise.

| Deferred | Closes | What the client must do |
|---|---|---|
| Sign `serverUrl` with the enrollment key | MitM redirection | Verify against the key from enrollment |
| Restart via the authenticated HTTP endpoint | The DoS, completely | Call `/api/v1/server/restart/hard` |
| Encrypt `serverUrl` before publishing | Enumeration, Google-side visibility | Decrypt with the enrollment key |
| Require Firebase Auth for config reads | Same, differently | Authenticate with a server-minted custom token |
| `auth_mode = token` as default | Makes credentials revocable per device | Enroll, then send `Authorization: Bearer` |
| `sealed-v2` as default | Plaintext exposure to Google, Cloudflare, any MitM | Register a public key and decrypt payloads |
| Drop query-param auth | Credentials in logs | Use the `Authorization` header |

**Ordering matters if this is ever tackled: enrollment is the prerequisite for most of the
list**, because it is what puts a server public key and a device key on the client.

## The rate limiter counts an address the peer told us about

`AccessControl`'s resolution rules are careful about *which* forwarded hop to believe — the
rightmost untrusted one, never the leftmost. What neither they nor the counters questioned is
whether a peer should be believed at all when it names a *different* address each time.

Behind a trusted proxy the attributed address is a header, and loopback is trusted by default
because the bundled tunnels connect over it. So any local process got a fresh `failureTimes`
bucket per request by varying `X-Forwarded-For`, and `perClientThreshold` was never reached.
`globalThreshold` did not catch it either: that bucket only ever counted `.unresolved`.

**Volume cannot separate attack from accident.** A password change storms every real client at
once, and twenty clients failing ten times each is two hundred failures that are entirely
legitimate. Counting all failures into the global bucket would have throttled exactly that, and
`.throttled` is served as a 401 — a real client with the right password turned away. This file's
first principle is that a self-inflicted outage is worse than the attack.

**Distinct-address churn can.** Real clients are bounded by how many there are, and each stops
counting once it blocks; rotation is unbounded addresses that never block. So the ceiling is on
distinct *failing* addresses behind one peer, and tripping it degrades that peer to
`.unresolved` — an existing, deliberately unblockable path — rather than inventing enforcement.

Two details are load-bearing and each has a test that fails without it. Churn is recorded
**before** the allowlist check, or naming an allowlisted address is the bypass, which is what
`trust_local_network` defaulting to `true` handed out for free — the two findings were fixed
together because fixing either alone leaves the hole. And the ceiling applies only to
**trusted-proxy** peers: through `identity()` an untrusted peer always resolves to itself so the
trust check looks redundant, but `recordFailure` takes peer and identity separately, and without
it a caller pairing an untrusted peer with another address trips a peer that claimed nothing.

## The audit log ships off, and what nothing attributed belongs to nobody

Two decisions in the audit log look like oversights and are not.

**It ships switched off.** Every state-changing request becomes a row in `app.db`, and with
read-only requests included a polling client is a row a second. A default that grows the
server's own database for a record most installs never read is the wrong default; a site
that wants the record switches it on, and `audit.recording_started` marks the point from
which the record is complete. It is in `BuiltInManifests.disabledByDefault` beside ntfy, and
the app shows the Audit Log page only while it is on, so a row for an empty table is not the
first thing every install sees.

"Ships off" has to hold on an upgrade too, and the seed alone does not do that: it runs only
while `disabled_services` is absent, which is a fresh install. Every other install already has
a list, written before the audit log existed, that does not name it, so it would come up
recording. `ServerComposition.seedDisabledServices` therefore also adds to the STORED list
each `disabledByDefault` service whose `__version` stamp is absent: one this install has never
prepared. The stamp is written for every manifest on the start that first knows it, so the
amendment happens once, and a person who then switches the service on stays switched on. The
same in-use evidence that spares a working ntfy on a fresh seed spares it here.

**A record nothing attributed is `unattributed`.** `AuditContext` is a task-local set at the
boundaries that know who is acting: the HTTP dispatcher (a client), the registry around
`start` and `stop` (a service), `ScopedSettings` around a service's own writes, the
composition root around assembly and shutdown, and the app around every change a person makes
(`asOperator`). Nothing defaults to a person.

It was the operator once, on the argument that the code left over was the app's views, and
that "nobody did it" is the wrong answer to "who turned this off". Both halves failed on
inspection. The left-over code was not only the app: a tunnel republishing its address from a
daemon's termination handler ran outside every boundary, and so did the app's own version
bookkeeping, and each was recorded as the person at the Mac. And the answer to "who turned
this off" is better given by naming the person where they act than by assuming them wherever
nobody was named: the app now does the first, `OperatorAttributionPolicyTests` fails the build
on an app write that does not, and what is left is genuinely untraced. An `unattributed` row is
a finding about the code, filterable and fixable; an `operator` row that was not the operator
is an accusation in a forensic record, and nothing on the page tells the two apart.

**What a record may carry** follows from where it goes. It is the one artifact built to leave
the Mac, so it holds no message content, no address other than a client's (a route is always
its template), and no secret value. The settings bridge records that a secret changed with
`••••` on both sides; the webhook bridge runs the URL through `Redaction.url`. The syslog body
is the whole JSON document rather than a key-value rendering, because a receiver already has
tooling for a JSON body and a second format would be a second thing to keep in step; and
`MSGID` is the category rather than the kind because the field is capped at 32 characters and
several kinds are longer.

## An import's expansion is bounded while it is written (2026-11-28)

An import takes a ZIP from outside this server, and a few kilobytes of DEFLATE, or members
that share one run of compressed bytes, can expand to enough to fill the disk under `$TMPDIR`
before anything reads the result. `ZipArchive.extract` holds each member to
`ZipArchive.Limits.export` (one gibibyte a member, two in all) by what it declares, before a
byte is written, and then inflates each member in chunks and refuses it the moment it produces
more than it declared. A refusal removes what the extraction wrote.

That is why the archive is inflated in this process (raw DEFLATE through the Compression
framework) rather than by `ditto`, which still makes every archive. `ditto` cannot be stopped
part way through a member, so a bound on it is a bound on what is left once it finishes or is
killed: checking the destination afterwards, or polling its size while `ditto` runs, lets the
disk pay for the overshoot first. Only stored and deflated members are accepted, which is what
`ditto` and every export write.
