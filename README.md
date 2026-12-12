# BlueBubbles Server: Swift

A native Swift macOS server and app that reads the local iMessage database, serves an HTTP and
Socket.IO API to BlueBubbles clients, and drives Messages.app for sending.

Requires **macOS 14 (Sonoma)** or newer.

- **Working on it:** [`CLAUDE.md`](CLAUDE.md) routes to the architecture, database, API and
  decision documents.
- **Getting set up:** [`CONTRIBUTING.md`](CONTRIBUTING.md)
- **Dependencies and the toolchain pin:** [`DEPENDENCIES.md`](DEPENDENCIES.md)

## The one rule

Client compatibility outranks everything else, including security hardening. A
default-configured Swift server must present the same route table, the same response
envelopes, and the same event payloads as the Node server it replaces. Anything that would
require a client to behave differently ships behind a setting or is deferred.

`Tests/CompatibilityTests` enforces this mechanically by diffing recorded fixtures **strictly in
both directions**: an added key fails the same as a missing one.

## Layout

Every target under `Sources/` has a row, saying what it is for, in the module table of
[`.claude/docs/architecture.md`](.claude/docs/architecture.md#modules); a test fails the build
on a target without one. The helper's targets are described in
[`Helper/CLAUDE.md`](Helper/CLAUDE.md). The top-level directories:

| Path | What it is |
|---|---|
| `Sources/` | The server, the app, the CLI and the tools, one directory per target |
| `Helper/` | The contract shared by the server and the injected helper, and the helpers injected into Messages.app and FaceTime.app |
| `Tools/` | Conformance recorder, chat.db fixture generator, Private API header tooling |
| `Tests/` | The suites, including the compatibility harness described above |
| `Fixtures/` | The recorded request/response corpus the parity tests diff against |
| `Packaging/` | Build, sign, notarize and disk-image scripts, and `VERSION` |
| `Artwork/` | Brand artwork. `Artwork/Icons/` holds every icon size and its editable sources |
| `docs/` | Subsystem references, the API spec, and the macOS header dumps |
| `electron/` | The Electron/TypeScript server this one replaces, still maintained |

`electron/` is the original server, and it is not an archive. It still ships bug fixes,
because this server requires macOS 14 and it reaches further back; and it is the reference the
compatibility harness is written against, so the route-table and validation-rule generators and
several tests read it on every CI run. Its v1 wire is the frozen contract; its code is not.
It is Apache 2.0 and stays Apache 2.0; everything outside it is licensed under
[`LICENSE.md`](LICENSE.md). See [`CONTRIBUTING.md`](CONTRIBUTING.md) for what that means for a
pull request.

## Build

```sh
swift build
swift test
```

Requires the toolchain pinned in `.swift-version`. See `DEPENDENCIES.md` for why.
