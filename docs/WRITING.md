# Writing

How documentation in this repository is written: every `AGENTS.md`, every file header, every
page under `docs/`, every skill, and every comment long enough to make an
argument. It applies to agents and to people equally.

Naming — identifiers, keys, columns, spelling — is [`NAMING.md`](NAMING.md). This page is about
prose.

## Precedence

Three tiers, in this order. The first tier that answers a question wins.

1. **This file and [`NAMING.md`](NAMING.md).**
2. **The [Google developer documentation style guide](https://developers.google.com/style).**
   Everything below that is not marked as a deviation is taken from it.
3. **Merriam-Webster, the Chicago Manual of Style, the Microsoft Writing Style Guide**, which
   are what Google defers to.

That order is Google's own: it puts project-specific style above itself and says to depart from
it when departing improves the content. The deviations this repository takes are listed at the
end, with the reason for each. A deviation that is not listed there is a mistake, not a license.

## First, what kind of document is this?

Length and register follow from the answer, and most disagreements about a document are really
disagreements about which row it is in.

| Kind | Job | Length |
|---|---|---|
| Source file header | The decision this file embodies, and the failure it prevents | 10–25 lines |
| Declaration comment (`///`) | What this type or member is for, and what a caller must know | 1–10 lines |
| Nested `AGENTS.md` | The rules for editing one module, for someone already inside it | Under 600 lines |
| `AGENTS.md` | A router. Only what every task needs; everything else is a link | Under 300 lines |
| `docs/agents/*.md` | One subsystem, in the depth a task needs before editing it | Under 1,200 lines |
| `docs/*.md` | Reference: measured facts, matrices, per-release detail (the pages under `docs/agents/` are the row above) | No ceiling; write for grep |
| A plan under `docs/` | What will be built, in what order, and what is still open, before it exists | No ceiling; a **Status:** line first |
| A file under `docs/agents/decisions/` | Why something is the way it is, and what history explains it: one file per subsystem, indexed by `decisions.md` | Append a section; under 1,200 lines per file |
| `docs/agents/rejected.md` | An approach that was turned down: why, what would reopen it, where it is argued | Append a row |
| `.agents/skills/*/SKILL.md` | The order to do a multi-step job in, and what goes wrong | Under 300 lines |

Two consequences worth stating plainly. A reference page is allowed to be long, but it is read
by section, so every section has to stand alone. A router is not allowed to be long, and the
fix for a router that has grown is a link, never a smaller font.

**A plan has a status and an exit.** A reader who lands mid-page from a search cannot tell a
design from a description, so a plan says which it is, and stops being a plan once it is built:

- Its first paragraph after the title is a **Status:** line: `plan` (nothing built), `partly
  built` (naming what exists and where), or `built`. The change that builds part of it updates
  the line.
- It is written in the future or the conditional ("the store will", "a client would"), and a
  name it proposes is plain prose, not code font (rule 7). Present tense is for what exists.
- Its order of work, open questions and owner decisions are the plan's; nothing else holds them.
- When the last part is built, the plan becomes reference in that change or the next: the title
  and status say so, sections say what the code does rather than what to build, progress
  markers ("done", step numbers) come out, what is left becomes an issue, what was turned
  down goes to `docs/agents/rejected.md`, and the story of how it changed goes to the
  decisions files.
- Source code cites a plan only for the part that is built.

**A document over its length is trimmed, not split.** Cut what the code or a nearer document
already says, history (it belongs in git and the decisions files), and an explanation given
twice; keep every decision and the failure it prevents. Split a file only when it has two
subjects, and then along the subjects, never at a line count: two halves of one subject are two
files a reader has to know to open, and the ceiling is a guard against growth, not a size to
fill. `DocumentationDriftTests` holds each tier to its ceiling.

## The rules that outrank style

These are about what a document may claim. They are not negotiable, and no amount of good prose
substitutes for them.

1. **State the wire as a fact, and name what holds it.** A statement about the reference
   server's behavior is a claim about the v1 wire: a status code, an envelope key, an error
   string, a payload shape. Write it in the present tense as a fact, and name the recorded
   fixture or the parity test that fails if it stops being true. Never point into another
   repository's source: no TypeScript or Dart file name, no Objective-C helper file, no line
   number, no path into the reference, the client or the helper. This repository is the source
   of truth; a pointer into another tree cannot be acted on from here and rots the moment that
   tree moves. The same goes for the client and the helper: say what the client reads or what
   the helper did, as a fact. `ReferenceCitationPolicyTests` fails the build on a pointer.
   Every statement about this server traces to the code. The procedure for checking a claim
   is the `verify-a-claim` skill.
2. **State the decision and the failure it prevents. Do not narrate history.** What the code
   used to do belongs in git and in the decisions file for its subsystem, indexed by
   [`docs/agents/decisions.md`](agents/decisions.md). A decision that later work
   replaced is marked superseded there, never rewritten.
   A narrative above a declaration rots the moment the declaration changes.
3. **Write timelessly.** No `currently`, `now`, `new`, `newer`, `old`, `latest`, `soon`,
   `eventually`, `as of this writing`, `does not yet`, `the current code`,
   `the current implementation`, and no narrative `used to`. Write "the emulator supports
   these filters", not "the emulator now supports these filters". Release notes and
   the decisions files are the exceptions, and there a date or a version is required, not
   optional.
4. **Don't count what the tree holds.** A count of routes, tests, targets, fixtures, files,
   rules or call sites goes stale with the next unrelated change, and every change then has to
   edit prose it did not touch. Write the sentence so it is true without the number ("each
   route that needs the helper says `requires: .privateAPI`"), or name the command or the
   artifact that prints it. A number that is a behavior, such as a limit, a timeout or a
   ceiling, is a fact rather than a count: state it where the code declares it, and a test
   may hold the two together. A measurement follows rule 6.
5. **A "never" says what holds it**: the type, the lint rule or the test, by name. A rule
   nothing holds is written as guidance, not as a "never". Whether it needs a test at all is
   decided by `AGENTS.md`: a type first, and a scanning test only for a silent, severe
   breach.
6. **Say what was measured, and under what conditions.** "Measured on macOS 26.5.2" is a fact.
   "Should work" is not a claim anyone can check. **What one Mac holds or how fast it is is not a
   fact about the server**: a row count, a page count or a time from somebody's own `chat.db` is
   true nowhere else. Say what the cost grows with, how two ways compare, or which benchmark
   prints it. A dated record of one probe may keep its numbers if it says whose they are.
7. **Code font is a claim that the thing exists.** A name in backticks is a pointer a reader
   follows without reading further: the type, member, test or file has to exist in this tree
   under that name, and `CommentReferencePolicyTests` fails the build when it does not. A
   former name, a rejected design and a type in another codebase are written in plain prose,
   which tells the reader there is nothing to open. A name that is Apple's, JavaScript's or
   Dart's and that code never spells goes in that test's `external` table with whose it is.
   This matters most for the sentence "enforced by `XTests`": a test named that does not
   exist is a rule nothing holds.
8. **Say a fact once, where the reader is when it matters.** The rule a reader is about to
   break belongs at the point they would break it: the file header, the declaration, the enum
   case. State it there in full, once; everywhere else, link to it. Two statements of one fact
   drift apart, and the reader of the stale one has no signal that it is the stale one. A
   document read in full is rare; a header read by someone about to change the code under it
   is the common case, and a rule that lives three files away is a rule that reader never
   sees.

## Voice

- **Second person.** Address the reader as `you`. Use the imperative for instructions: "Run the
  probe", not "The probe should be run" and not "We then run the probe".
- **Name the actor instead of writing `we`.** This repository has several, and which one is
  meant is usually the point: *this server*, *the reference*, *the helper*, *the client*, *the
  registry*. `we` blurs exactly the distinction the sentence exists to make.
- **Active voice.** Make it clear what performs the action. Passive is allowed when the actor is
  genuinely unknown or irrelevant.
- **Present tense.** "The server sends an acknowledgment." Use the future only for something
  that genuinely happens later: "The file is archived the next time the backup runs."
- **No condescension.** Cut `simply`, `just`, `easy`, `obvious`, `of course`, `quickly`. If a
  step is easy, saying so adds nothing; if it is not, saying so is an insult with a footnote.
- **No `please`, no exclamation marks, no jokes, no idiom, no pop culture.** Not because the
  tone would be wrong, but because they do not survive translation or a reader skimming under
  pressure.
- **One idea per sentence.** A sentence that needs two independent clauses to state a rule is
  two sentences. This is the rule most often broken here, and it is the one that costs the most
  when a document is read in a hurry.
- Contractions are fine and are preferred for negatives: `don't` is harder to skim past than
  `do not`.

## Structure

- **Sentence case** for every heading and title.
- **Headings are descriptive and unique.** Prefer a noun phrase ("Chat GUIDs are not stable") or
  a bare infinitive ("Add a route") over an `-ing` form. Do not number them for sequence; the
  hierarchy is the sequence.
- **One `h1` per document**, and no skipped levels. Never stack two headings with nothing
  between them.
- **Put conditions before instructions.** "If the helper is not connected, run the probe", not
  "Run the probe if the helper is not connected."
- **Lists.** Numbered for a sequence, bulleted otherwise. Introduce one with a complete
  sentence. Keep items grammatically parallel. Never use a list for a single item.
- **Tables for lookup and for decisions**, which is the shape most of this repository's hard-won
  knowledge takes: symptom to cause, claim to verdict, state to fix. A table with one row is a
  sentence.
- **The failure comes last in the paragraph, not first.** State the rule, then what breaks
  without it. A paragraph that opens with the anecdote makes the reader hold it until the rule
  arrives.

## Formatting

**Code font** (`` ` ``) for anything typed verbatim or named in code: identifiers, type and
member names, filenames and paths, settings keys, wire keys, selectors, environment variables,
CLI commands and flags, HTTP status codes and methods, placeholders. Not for product names,
service names, domain names, or URLs.

Do not inflect a code item or use one as a verb. Write "send a `POST` request", not "`POST` the
data"; write "the `get` method", not "`get`s the value".

**Bold** for the load-bearing clause of a paragraph, as a run-in heading: the sentence a reader
who reads nothing else must come away with. One per paragraph. This is a deliberate deviation;
see below.

**Uppercase** for contrast, where the contrast is the point and a reader skimming would
otherwise invert the meaning: a MISSING field against an extra one, what a rule does NOT cover.
One or two words, never a clause, and never twice in a paragraph. Also a deliberate deviation.

*Italics* only for defining a term on first use, or for a mathematical or version variable.
Never for emphasis, which is what the bold run-in is for.

Em dashes are fine in prose. Commit messages use `--` instead; see
[`CONTRIBUTING.md`](../CONTRIBUTING.md).

**Links** carry descriptive text that makes sense out of context. Never "click here", "this
page", or a bare URL. Link to a repository path relative to the linking file, so it resolves on
GitHub and in an editor. For a standalone cross-reference, write "For more information, see
[`AUTH.md`](AUTH.md)."

## Words

- **American spelling**, in prose and in identifiers we own. A stored or wire value keeps the
  spelling it shipped with, and Apple's API names keep theirs. See
  [`NAMING.md`](NAMING.md#spelling).
- **No Latin abbreviations.** Write "for example" for *e.g.*, "that is" for *i.e.*, and "and so
  on" for *etc.*, or rewrite the sentence so it needs none.
- **Expand an abbreviation on first use in a document**, except for ones every reader of this
  repository already holds: API, HTTP, JSON, SQL, URL, UI, CLI, TLS, GUID, and this project's
  own vocabulary (the Private API, the helper, the reference, a rung, a ladder, a ratchet).
- **Inclusive terms.** Allowlist and blocklist, which is already what the access-control code
  and its settings are called. Controller and replica, or parent and child. "Final check" rather
  than "sanity check"; "placeholder" rather than "dummy". No ableist figures of speech: `crazy`,
  `insane`, `blind to`, `cripple`. A third-party API name that uses another term is not ours to
  rename — `sqlite_master` stays `sqlite_master`.

## Deliberate deviations from Google

Each of these is a considered departure, kept because it earns its place here.

| Deviation | Why |
|---|---|
| **Bold for the load-bearing clause**, not only for UI elements | These documents are read by someone mid-task who will skim. The bolded clause is functionally a run-in heading, which Google does permit; the deviation is how often one appears |
| **Uppercase for contrast** | Reserved for the handful of places where a skimming reader would otherwise read the opposite of what is meant. Constrained above rather than banned |
| **Long-form argued prose in reference pages** | The expensive mistakes here came from rules that were stated without their reasons and then "cleaned up" by someone who could not see what they held. The reason is the load-bearing part |
| **No admonition blocks** (Note, Caution, Warning) | Nothing renders them consistently across a terminal, GitHub and an editor. The underlying rule still holds: never put something a reader needs in an aside, and never stack asides |
| **Second person is relaxed in file headers** | A header addresses no one; it describes a decision. Instructions still take the imperative |

## What a test checks, and what it cannot

`DocumentationStyleTests` scans both corpora — every document above, and the comments in every
Swift file — for the three groups that need no judgment: time-anchored words, Latin
abbreviations, and non-inclusive terms. It reports a file and a line. Code is exempt: fenced
blocks, inline spans and lines of Swift are stripped or skipped before a line is read. The
same suite holds the comments under `Sources/` and `Helper/` to a ceiling on `used to`, which
has an honest sense a scan cannot tell from narration, so the count may only fall.

`CommentReferencePolicyTests` reads the inline spans those scans skip, and checks rule 7: a
span shaped like a symbol or a source file resolves to something in the tree. It too reports a
file and a line, and says what kind of pointer is dangling.

Everything else here is yours to hold. A scan cannot tell a run-in heading from shouting, an
argued paragraph from a war story, or a citation from a guess, and a scanner that tried would be
switched off within a week.

## A reference table is generated, never written by hand

A table or list that enumerates what the code declares (the audit kinds, the settings, the MCP
tools, the policy suites, the lint rules) is rendered from those declarations by a program, so
it cannot miss the next one. It sits between two markers, and only what is between them is
generated; the prose around it stays yours:

```
<!-- BEGIN GENERATED: audit-kinds (swift run bb-docs emit) -->
<!-- END GENERATED: audit-kinds -->
```

`swift run bb-docs emit` rewrites every section from its renderer in `DocsCatalog.sections`;
`swift run bb-docs check`, and `GeneratedDocsTests` inside `swift test`, fail when a committed
section differs, naming the file and the section. **A failed check means running `emit`, not
editing the section**: the next `emit` would undo the edit. Text a row needs and the code lacks
goes on the declaration once (a `documentation` on the case, a `reference` on the tool), never
in a side table. A section may sit in any document under `docs/` and never
in an `AGENTS.md`, which an agent loads whole. How the markers are read is the header of
`Sources/BBDocs/GeneratedSections.swift`.

## Before you commit a document

- Every claim about the reference, the client or the helper names the fixture, test or method
  that holds it, and never a file in another repository.
- No time-anchored words, and no count of what the tree holds.
- Every heading is sentence case, descriptive, and in a hierarchy with no gaps.
- Code font is on every identifier, path, key and flag; off every product and domain name.
- Every name in code font exists under that name; a former or foreign name is in plain prose.
- The fact you are stating is stated nowhere else, or this is the place it lives and the
  other place links here.
- One bolded clause per paragraph, at most.
- The document is in the right row of the table at the top, and is the length that row allows.
- If you added a "never", you added the test that enforces it.
- A table that lists declarations is a generated section, and `swift run bb-docs check` passes.
