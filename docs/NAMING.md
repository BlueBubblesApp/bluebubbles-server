# Naming

One rule per namespace, and the reason for it. Where a namespace is inconsistent, this
document says whether that is a contract we are bound to or a bug to fix.

The last column names what holds each rule; a rule marked "not enforced" is held by review
alone. If you are adding a key and one of the named tests fails, this file is why.

## The short version

| Namespace | Convention | Enforced by |
|---|---|---|
| Database tables | `snake_case`, **singular** | `SchemaNamingTests` |
| Database columns | `snake_case`; `_at`, `_for`, `is_`, `<table>_id` | `SchemaNamingTests` |
| Settings keys | `snake_case` | `NamingConventionTests` |
| Feature flag ids | `snake_case` | `NamingConventionTests` |
| Socket.IO events | `kebab-case` | frozen: `SocketEventNameTests` |
| Diagnostic codes | `snake_case`, dotted (`access_control.blocked`) | not enforced |
| Diagnostic context keys | `snake_case` | `NamingConventionTests` |
| **`/api/v1` JSON** | **whatever Node emitted** | parity harness |
| **`/api/v2` JSON** | **`snake_case`** | `NamingConventionTests` |
| Swift identifiers | `camelCase` / `PascalCase`, American spelling | swift-format's lower-camel-case rule for the casing; `AmericanSpellingPolicyTests` for the spelling |

## Why v2 is snake_case

v2 cannot be uniform, and no choice available makes it uniform. Two things do not move:

- **`auth/*` is `snake_case` by RFC.** `access_token`, `token_type`, `expires_in`,
  `client_id`, and `client_secret` are OAuth 2.0 (RFC 6749) field names. A client's OAuth
  library reads those spellings. They are not ours to restyle.
- **Embedded iMessage entities are `camelCase` and frozen.** A message, chat, handle or
  attachment inside a v2 response comes out of the *same serializer v1 uses*. That sharing
  is the point: there is one definition of what a message looks like, and it means those
  objects carry v1's casing wherever they appear.

So the only real question is where the seam goes. Putting it at
**"our own fields vs. inherited entities"** gives a client one structural rule it can
actually hold in its head, and it lines up with the database, the settings store, the
feature flags and the OAuth endpoints: four of the five namespaces that were already
`snake_case`. The alternative seam, "camelCase everywhere except auth", is a carve-out with
no principle behind it, and it still leaves the entities to explain.

Concretely:

```
GET /api/v2/chat/:guid/mute        ->  { "is_muted": true, "muted_until": 1735689600000 }
GET /api/v2/chat/:guid?with=lastMessage
                                   ->  { "lastMessage": { "isFromMe": true, ... } }
                                          ^ inherited entity, keeps v1 casing
```

## Why v1 is left alone

`/api/v1` is 228 distinct keys across four conventions: `guid`, `isFromMe`,
`server_version`, `SMS`, `__kIMMessagePartAttributeName`. It reads as a mess because it is
one. It is also the contract: every one of those spellings is something a shipped client
switches on, and the parity harness diffs our table against the reference's in both
directions precisely so nobody "tidies" one.

**A bug fix belongs in v1. A naming preference does not.**

## What is not ours to rename

Three boundaries carry Apple's naming, and it stays camelCase on all of them. Renaming
anything here breaks a real interface:

- **IMCore selectors and class names**: `isMuted`, `filterCategory`, `horizontalAccuracy`
  as they appear in `Tests/HelperTests/IMCoreSelectorTests.swift` are Objective-C selectors
  we call. They are Apple's names for Apple's methods.
- **Plist keys we read**: `extensionIdentifier` and `isHighKey` in the `-watchBackground`
  cache are keys Messages wrote. We are a reader of that file, not its author.
- **The helper protocol**: `BBPrivateAPI` talks to the Objective-C helper in the helper's
  own vocabulary, which is IMCore's. `PrivateAPIClient` translating `isMuted` off the wire
  into `is_muted` in an HTTP response is the seam working correctly.

The rule is about names *we* choose. Where we are quoting someone else's interface, we
quote it exactly.

The same reasoning exempts one route. `GET /api/v2/facetime/:group_uuid/debug` forwards the
helper's dictionary unchanged (one of its keys is `getActiveLinks(createdOnly:false)`, an
Objective-C selector) so it is listed in `NamingConventionTests.passthroughRoutes` rather
than restyled. It is registered only in development builds. **Adding a route to that list
needs a reason of the same kind: the keys are genuinely another system's, not merely
inconvenient to rename.**

## Database

Tables are singular (`alert`, not `alerts`) because a row is one of the thing.

Columns:

- **`_at` for a time something happened**: `created_at`, `read_at`, `blocked_at`,
  `last_seen_at`, `occurred_at`. All of them, no exceptions.
- **`_for` for a time something is aimed at**: `scheduled_message.scheduled_for` and
  `first_scheduled_for`, the date a recurring series counts from. Neither is an event
  time: both may be in the future and may never arrive, and calling one `scheduled_at`
  would say the scheduling happened then, which is what `created_at` already says.
- **`is_` for booleans**: `is_secret`, `is_permanent`, `is_durable`.
- **`_count` for counts**: `occurrence_count`, `failure_count`, `offence_count`.
- **`<table>_id` for foreign keys**: `contact_address.contact_id`.

Column names leak. `blocked_client` is serialized field-for-field onto
`/api/v2/server/security/blocklist`, so a column named badly is a wire key named badly.
That is how `first_seen` and `blocked_at` ended up side by side in one JSON object as two
timestamps spelled two ways.

### Known exception: identity columns

Four spellings for the same idea survive from before this document:

| Table | Column | |
|---|---|---|
| `alert` | `uuid` | text UUID beside an int `id` |
| `device` | `identifier` | client-supplied |
| `contact` | `id` | text primary key |
| `paired_client` | `client_id` | text primary key |

These are **not** renamed. They are primary keys and foreign key targets, and the churn
buys nothing a comment cannot. **New tables use `id` for the primary key and `uuid` for a
UUID that is not it.**

## Migrations are append-only

Never edit a released migration: two installs on the same version would have different
schemas. Renaming a column means a *new* migration with `table.rename(column:to:)`.

## Spelling

American, in prose and in identifiers we own: `color`, `behavior`, `normalized`, `offense`,
`canceled`, `license`, `catalog`. `AppBehavior`, `SettingsCatalog`, `Offense`.

**A stored or sent value keeps the spelling it shipped with**, because renaming it for spelling
breaks whatever already holds it: the `offence_count` column and audit field, the released
migrations `addBlockOffenceCount` and `normaliseTimestampColumnNames`, the stored scheduled
message status (`case canceled = "cancelled"` on `ScheduledMessageStatus`), and the diagnostic
code `export.unrecognised_sections`. The Swift name around
such a value is renamed; the value is not. Apple's own names keep their spelling too
(`Task.isCancelled`, `_MSMessageCustomAcknowledgement`); do not fight the SDK.

`AmericanSpellingPolicyTests` bans a list of British spellings, word by word and inside
`camelCase` identifiers, across the code, the tools and the documentation. Each value above is
on its allowlist with the reason, and an entry that stops matching fails the build.
