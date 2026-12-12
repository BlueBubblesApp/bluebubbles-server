# Decisions

Why things are the way they are. Read the file for the subsystem before proposing a change
that looks obviously correct: most of the obviously-correct changes here have already been
considered and turned down for a reason that is not visible in the code. For a one-line answer
to "was this tried?", with a link back to the paragraph that argues it, see
[`rejected.md`](rejected.md).

## The files

| Subsystem | File | What it argues |
|---|---|---|
| The compatibility contract | [`decisions/compatibility.md`](decisions/compatibility.md) | What a shipped client may rely on; the parity harness; why a v1 addition is drift |
| Security | [`decisions/security.md`](decisions/security.md) | What the security work closed, what needs a client change first, the rate limiter, the audit log |
| Structure and layering | [`decisions/architecture.md`](decisions/architecture.md) | Module placement, alerts, the JSON types, outbound HTTP, exhaustive walks, the plugin direction and boundary, spelling, localization |
| Services and unattended running | [`decisions/services.md`](decisions/services.md) | Manifests, managed tools, Tailscale, daemons, connection-method recovery, liveness, the launch agent, startup |
| Routes, sockets and events | [`decisions/api.md`](decisions/api.md) | Per-route and per-event wire choices: push against socket payloads, mark-read, app sessions, heartbeats, date brackets |
| Chats, services and the Private API | [`decisions/imessage.md`](decisions/imessage.md) | A requested `SMS;` GUID, availability through IDS, links, per-release pages |
| Attachments, uploads and Genmoji | [`decisions/media.md`](decisions/media.md) | Attachment metadata and GUIDs, streamed uploads, group icons, Genmoji generation and the library |
| Licensing | [`decisions/licensing.md`](decisions/licensing.md) | The subscription gate, tiers, the entitlement token, the issuer and the vendor |
| The MCP server | [`decisions/mcp.md`](decisions/mcp.md) | One route on the existing listener, its own tokens, a protocol layer of our own, free, HTTP only |
| Review passes | [`decisions/audit-passes.md`](decisions/audit-passes.md) | Findings of the review passes that changed a decision, each with the shape worth recognizing |

## Add a decision

Add a `##` section to the file for its subsystem, in the same change as the code. Its heading
is the decision as a sentence, and its first paragraph opens with a bold sentence stating it;
the reasoning and the failure it prevents follow. A decision taken on a known day carries the
date in its heading or its first sentence, in `YYYY-MM-DD` form. A subsystem with no file gets
one, with a row in the table above. Each file is held to the ceiling `docs/WRITING.md` gives a
`.claude/docs` page. A file that outgrows it is trimmed first (a restatement of the code, an
explanation given twice), never by deleting a superseded decision; it is split only when it has
come to hold two subsystems, and never exempted.

## Mark a superseded decision

A decision that later work replaced is never deleted or rewritten in place: the reasoning is
what stops the next person from walking back into the old answer, and a rewrite loses which
answer came first. The model is [`rejected.md`](rejected.md)'s "Reopen if" column: say exactly
what would change the answer, and link to where it changed.

1. Leave the old section's heading and text as they are.
2. Make the first line under its heading a bold sentence, on one line: `**Superseded`, the
   date in brackets, `by`, a link to the replacing section, and `.**`; then one sentence
   saying what replaced it. The plugin-manifest decision in
   [`decisions/architecture.md`](decisions/architecture.md#third-party-plugins-are-wanted-and-the-manifest-surface-is-frozen-until-they-are-built)
   is the worked example. When only one paragraph is replaced, open that paragraph with
   `**Superseded in part` and the same date and link instead.
3. Open the replacing section with "Supersedes" and a link back, so the link runs both
   ways.
4. Add a row to the table below.

The date is the day the replacement was decided. A rule stated in `CLAUDE.md`, a nested
`CLAUDE.md` or a file header follows the replacement, never the superseded text.
`DocumentationDriftTests` fails the build on a marker without a date or a link, and on a
marker missing from this table.

## Superseded decisions

| Superseded | By | Date |
|---|---|---|
| [The v1 contact routes keep their 503 without Full Disk Access](decisions/compatibility.md#the-v1-contact-routes-keep-their-503-without-full-disk-access) | [The v1 contact routes answer without Full Disk Access](decisions/compatibility.md#the-v1-contact-routes-answer-without-full-disk-access-2026-11-28) | 2026-11-28 |
| [A module is placed by what it would make its users link](decisions/architecture.md#a-module-is-placed-by-what-it-would-make-its-users-link), in part | [The serializers link no reader](decisions/architecture.md#the-serializers-link-no-reader-2026-11-28) | 2026-11-28 |
| [Spelling is British](decisions/architecture.md#spelling-is-british-in-prose-and-in-identifiers-we-own) | [Spelling is American, and a stored or sent value keeps its spelling](decisions/architecture.md#spelling-is-american-and-a-stored-or-sent-value-keeps-the-spelling-it-shipped-with-2026-11-26) | 2026-11-26 |
| [The manifest takes no speculative capability, and what nothing uses is deleted](decisions/architecture.md#the-manifest-takes-no-speculative-capability-and-what-nothing-uses-is-deleted-2026-11-26), in part | [The third-party plugin boundary is kept](decisions/architecture.md#the-third-party-plugin-boundary-is-kept-because-plugins-are-planned-2026-11-28) | 2026-11-28 |
| [The manifest surface is frozen until plugins are built](decisions/architecture.md#third-party-plugins-are-wanted-and-the-manifest-surface-is-frozen-until-they-are-built) | [The manifest takes no speculative capability](decisions/architecture.md#the-manifest-takes-no-speculative-capability-and-what-nothing-uses-is-deleted-2026-11-26) | 2026-11-26 |
| [A send is not a macOS notification banner](decisions/mcp.md#a-send-is-announced-through-the-alert-center-2026-11-26), in part | [The app posts a banner for each send the alert center announces](decisions/mcp.md#the-app-posts-a-banner-for-each-send-the-alert-center-announces-2026-11-27) | 2026-11-27 |
| [A request body costs one allocation](decisions/audit-passes.md#the-last-critical-and-the-restart-limit-that-did-not-survive-a-restart), for uploads | [Uploads are written to disk as they arrive](decisions/media.md#uploads-are-written-to-disk-as-they-arrive) | 2026-11-19 |
