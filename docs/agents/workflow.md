# Build, run, test

**Targets macOS 14 (Sonoma) and newer.** `Package.swift` declares `.macOS(.v14)`; nothing below
that is supported, and no code should branch for it.

Toolchain is pinned in `.swift-version` and asserted by `ToolchainFloorTests`. CI selects the
Xcode each runner image builds with in one place, `.github/actions/select-xcode/action.yml`,
which also fails a job whose Swift is below `.swift-version`; the macOS 26 SDK is a
compile-time requirement, because the app calls `glassEffect`. Rationale in
[`DEPENDENCIES.md`](../../DEPENDENCIES.md).
Human-facing setup (permissions, SIP, signing, releases) is in
[`CONTRIBUTING.md`](../../CONTRIBUTING.md).

---

## Build and test

```bash
swift build
swift test
python3 Tools/package-graph/affected-tests.py --run   # what this change can reach

# The strict build, in a build folder of its own; see "The strict build has its own folder".
STRICT=(-Xswiftc -warnings-as-errors -Xswiftc -Wwarning -Xswiftc DeprecatedDeclaration)
swift build --scratch-path .build/strict --build-tests "${STRICT[@]}"
```

**Two tiers.** Every commit takes the code tier: `swift build`, `affected-tests.py --run`, the
lint and the package-graph check. The full list in `AGENTS.md` (the strict build, the whole
`swift test` and the Periphery scan as well) runs once before a push or a pull request, which
is what CI would fail; a batch of local commits does not pay it per commit.

**No check is timed.** How long the suite takes depends on the Mac running it, so nothing
fails on it; [`docs/TESTING.md`](../TESTING.md#no-check-depends-on-the-machine-that-runs-it)
says what replaced the time budget.

### The banned patterns run inside `swift build`

**A banned pattern fails the build, not a test.** Before every build that includes `BBCore`
(every server and app product, and every test build), the `BannedPatterns` plugin runs
SwiftLint once over `Sources/` and `Helper/` against `.swiftlint.yml`, and an error there stops
the build with `path:line:column: error: … Violation: <the rule> Fix: … Rule: …` lines an
editor jumps to. SwiftLint keeps its cache in the plugin's work directory, so a build that
changed nothing lints nothing again. The helper's arm64e build links no `BBCore` and does
not run it. The rules, how an exception is written and the measurements are
[`docs/TESTING.md`](../TESTING.md#banned-patterns).

The binary is SwiftLint's release artifact, which SwiftPM fetches and checks against its
checksum on the first resolve, like any other dependency. `swift build` from the command line
runs a dependency's build-tool plugin with no trust prompt; `xcodebuild` would need
`-skipPackagePluginValidation`, which nothing here runs.

### Run only what a change can reach

The whole `swift test` is the gate before a push. For a commit and while you iterate, run the
tests your change can affect:

```bash
python3 Tools/package-graph/affected-tests.py --run
python3 Tools/package-graph/affected-tests.py --run --no-scanners
python3 Tools/package-graph/affected-tests.py --base master
```

It maps each changed file to the target that holds it, and runs every test target that depends
on one through the graph `Package.swift` declares. It also adds the suites that read the
repository, because those fail on a line in any module, but only those whose target spells a
path the change falls under: a change to `docs/WRITING.md` runs the documentation checks and
not the suites that read `Fixtures/http`. A change to the manifest, `Package.resolved` or
`.swift-version` runs everything.

**The scanners are most of a selected run's cost**, since several of them read every file in
the tree. They live together in `SourcePolicyTests`, so a run reads and lexes the tree once.
`--no-scanners` leaves every tree-reading suite out for the inner loop of editing one module;
the gate still runs them.

**A change low in the graph selects more than it looks.** `BBTestSupport` links most of the
domain modules for its fakes, so a change to one of them reaches every target that uses a fake.
A target that needs only the scanner, the clock or the waits depends on `BBTestCore` instead,
and is not selected. A change to `BBCore` still reaches everything, because every module
depends on it.

### Tell slow from stuck

**A `swift test` that produces no output for 90 seconds is not a slow build, it is a hang.**
The rule is the silence, not the total, which depends on the machine. The test runs print
as they go, and a build prints as it compiles. The natural
assumption is the opposite one, that a quiet `swift test` must still be compiling, and it is
the wrong one when a stream has gone quiet (`FileSinkFollowTests` is the worked example). Two
ways to tell in one command:

```bash
ps -Ao etime,%cpu,comm | grep -E 'swift-frontend|swiftpm-testing-helper'
```

`swift-frontend` processes burning CPU means it is compiling. `swiftpm-testing-helper` alive
at 0% CPU, with the output not growing, means a test is waiting on something that will never
arrive. **An `await` on an `AsyncStream` or a continuation is the usual culprit**, and it hangs
the whole process rather than failing one test, so the run reports nothing about which test is
stuck. A test that awaits a stream bounds the wait (`withTimeout` in `BBCore`) so a
regression fails with a name on it instead. `FileSinkFollowTests` is the worked example.

### The strict build has its own folder

**`--scratch-path .build/strict`, always, on a development machine.** The strict build passes
compiler flags the plain one does not, and SwiftPM keys its cache on the flags, so in one shared
`.build` each recompiles the whole package after the other: the strict build threw away the plain
build's cache, and the next `swift build` or `swift test` threw away the strict one's. In a folder
of its own each stays incremental, and a one-file edit rebuilds what it touched rather than the
whole package. It costs the disk of a second debug build, a few gigabytes, as `.build/periphery`
already does for the same reason. CI builds only strict, so its runner keeps the default folder.

---

## Running it

**Two ways, and they are not interchangeable.**

### CLI: for server work

```bash
swift run bluebubbles-server --headless --set socket_port=1234 --set password=dev-password
swift run bluebubbles-server --headless --set log_level=debug
swift run bluebubbles-server clear-blocklist           # recover from a lockout
swift run bluebubbles-server mcp token list            # MCP access tokens: create, list, revoke
swift run bluebubbles-server --help                    # every subcommand: migrate, export, import, …
```

`--set key=value` layers over the stored value for that run and is **never persisted**, so your
real configuration is safe to develop against. `--config PATH` reads YAML (default
`~/bluebubbles.yml`) for anything you want to keep.

Everything server-side works here: HTTP, socket, `chat.db` reads, webhooks, tunnels.

### App bundle: for anything permission-shaped

```bash
Tools/dev-bundle.sh --run
```

**macOS grants permissions to a BUNDLE, never to a loose binary.** `swift run` produces a process
with no bundle identifier and no signature, so TCC has nothing to attribute a grant to: it never
prompts, `authorizationStatus` answers `denied`, and no amount of clicking in System Settings
fixes it. Contacts, Full Disk Access, Automation and notifications are **all** untestable that
way.

Two rules:

- **Launch with `open`** (which `--run` does), not by executing the binary from a shell. A
  shell-spawned process is attributed to your *terminal* and sees the terminal's permissions.
- **A rebuild invalidates any grant.** Ad-hoc signatures have no stable identity, so TCC's
  recorded requirement stops matching, and the symptom is confusing, because `TCC.db` still says
  allowed. Fix:
  ```bash
  tccutil reset AddressBook com.BlueBubbles.BlueBubbles-Server
  ```
  Avoid it entirely with a stable self-signed identity:
  `DEV_SIGNING_IDENTITY="My Dev Cert" Tools/dev-bundle.sh`.

**The bundle is also the only build with the right SDK stamp.** Xcode 27's SwiftPM writes the
deployment target into the `sdk` field of `LC_BUILD_VERSION`, so every binary claims it was
built against macOS 14, and AppKit draws such an app with the macOS 14 sidebar, toolbar and
controls on every OS: the explicit `glassEffect` cards render, the window chrome around them
does not. `Tools/sdk-stamp.sh` gives the linker the right numbers when the packaging scripts
build, and they verify every bundled binary, so judge how the app LOOKS only through
`dev-bundle.sh`, never through a plain `swift build` of `BlueBubblesApp`.
`vtool -show-build <binary>` shows both fields.

**The bundle is also the only build that launches on Sonoma and Sequoia.** The linker names a
Swift library that is newer than the deployment target by `@rpath`, and the app has to ship it:
`libswiftCompatibilitySpan.dylib` is part of the OS only from macOS 26. Xcode embeds such
libraries; SwiftPM does not. `Tools/swift-runtime.sh` copies them into each `.app`'s
`Contents/Frameworks`, removes the rpath into the build machine's toolchain, and fails the
bundle build on any `@rpath` dependency that nothing inside the bundle provides. Nothing on
this Mac can show the failure: macOS 26 and later have the library in the shared cache, and a
`.build` binary has an rpath to Xcode's copy. Only a launch on macOS 14 or 15 proves the fix.

---

## What CI will fail you on

Everything below runs on every pull request into `master` or `development`, in the merge
queue, and before every release: `.github/workflows/swift-pr.yml` calls the gate,
`.github/workflows/swift-gate.yml`, which the release workflow calls too. **Swift CI runs on
pull requests and releases only**, plus a manual `workflow_dispatch`: no workflow has a
`schedule`, and a push to a branch starts nothing. Run the relevant ones locally before
handing work back.

```bash
# Run the full local pre-push gate in one command (uses `.build/strict`, partitions tests
# like CI, invokes `bb-docs` and `bb-openapi` directly, and skips `Tools/send-probe` when
# its inputs did not change against `master`). Add `--full` or `--periphery` when needed.
Tools/ci/local-gate.sh

# Or run the individual gate steps by hand. Locally, pass `--scratch-path .build/strict`
# so the plain build's cache survives.
STRICT=(-Xswiftc -warnings-as-errors -Xswiftc -Wwarning -Xswiftc DeprecatedDeclaration)
swift build --scratch-path .build/strict --build-tests "${STRICT[@]}"
BIN_PATH="$(swift build --scratch-path .build/strict --show-bin-path "${STRICT[@]}")"

PARALLEL='^(SourcePolicyTests|BBAppStoreTests|BBBuiltInsTests|BBDocsTests|BBGenmojiTests|BBHTTPAPITests|BBHTTPClientTests|BBLicenseModelTests|BBMediaTests|BBMetricsTests|BBOpenAPITests|BBParityTests|BBPrivateAPICatalogTests|BBSerializationTests|BBShortcutsTests|BBUpdatesTests|BlueBubblesServerTests|CompatibilityTests)\.'
swift test --scratch-path .build/strict --skip-build --filter "$PARALLEL" "${STRICT[@]}"
swift test --scratch-path .build/strict --skip-build --skip "$PARALLEL" --no-parallel "${STRICT[@]}"

"$BIN_PATH/bb-openapi" infer-schemas --check   # schemas match the recorded corpus
"$BIN_PATH/bb-openapi" emit --check            # openapi.json is current
"$BIN_PATH/bb-openapi" coverage --check        # fixture ratchet

swift format lint --strict --recursive Sources Tests Helper
python3 Tools/package-graph/check.py                 # Package.swift matches the imports, and its layering holds

node   Tools/conformance-recorder/selftest.mjs
python3 Tools/chatdb-fixtures/generate.py --self-test
python3 Tools/package-graph/check.py --self-test
python3 Tools/package-graph/affected-tests.py --self-test

# The static check against the macOS 14 floor, on the products the build made.
# See "Checked against the macOS 14 floor".
python3 Tools/compat/check.py --self-test
python3 Tools/compat/check.py

# Nothing in the gate builds for Intel or runs on macOS 15; `swift-compat.yml` does, before a
# release. For a change about either, build the slice here and start it under Rosetta, or
# dispatch that workflow on the branch: `gh workflow run swift-compat.yml --ref <branch>`.
swift build --arch x86_64 --build-tests "${STRICT[@]}"
arch -x86_64 .build/x86_64-apple-macosx/debug/bluebubbles-server --help

# A newer local Xcode compiles what the gate's cannot. When the Command Line Tools carry the
# gate's Swift (`DEVELOPER_DIR=/Library/Developer/CommandLineTools swift --version`), a strict
# build with that DEVELOPER_DIR and its own --scratch-path shows those failures before a push.

# Not Swift, and run by the gate all the same, so the checks above passing locally is
# not the whole of it. Pinned versions, because a new release of either should not fail a
# build that changed neither, and pinned by hash in Tools/ci/lint-requirements.txt.
#   pip install --require-hashes --only-binary ':all:' -r Tools/ci/lint-requirements.txt
find Packaging Tools -name '*.sh' -not -path '*/.build/*' -print0 \
  | xargs -0 shellcheck -x --source-path=SCRIPTDIR
shellcheck -x Tools/hooks/pre-commit
ruff check Tools --exclude '**/.build' --select E9,F,B,SIM115

# The workflows' own inline shell, and the two out-of-tree tool packages. The gate runs the
# actionlint release its tools job pins by SHA-256, with `.github/actionlint.yaml`.
actionlint
swift build --package-path Tools/observation-probe
swift build --package-path Tools/send-probe
```

Notes that save a confusing failure:

- **The `bb-openapi` checks run in DEBUG**, which is what `swift build` produces and what the
  committed document was generated from. `AdditiveRoutes.security`, the FaceTime diagnostics
  and FindMy location sharing are `#if DEBUG`, so a release build legitimately emits fewer
  routes.
- **Order matters**: schemas are inferred from the corpus, and the document is built from the
  schemas. Infer first.
- **`shellcheck` and `ruff` gate every pull request too.** They are not Swift, so they are easy
  to forget, and the gate fails a change on them like any other check. `ruff`'s rule set is deliberately narrow — syntax
  errors, pyflakes, bugbear, and the one file-handle rule — because the point is catching a
  script that is broken, not failing a commit that touched no Python on a preference.
- **`Tools/send-probe/Package.resolved` is a copy of the root one.** Copy it across whenever the
  root pins move. A build that rewrites it means it is behind, and one that is behind makes
  SwiftPM resolve again, against whatever was released that day: the gate then fails on a
  change nobody here made.
- **`package-graph/check.py` catches what the compiler cannot**: a declared-but-unused dependency
  silently widens what a target is *allowed* to import; an imported-but-undeclared module compiles
  only while some other target happens to pull it in; and a target that reaches, through any
  chain of dependencies, what its layer forbids breaks the direction of the graph. The last is
  the `LAYERS` table in the script, and its failure prints the path. Run it after touching any
  `import`.
- Some things can only be tested on a real Mac: Private API, permissions, AppleScript. **A green
  PR is meaningful but not sufficient before a release.**

### The workflow policy

```bash
python3 Tools/ci/workflow-policy.py               # one line per problem, each naming its fix
python3 Tools/ci/workflow-policy.py --self-test   # breaks a copy of a workflow for each rule
```

**A workflow runs third-party code with the repository's token, so every workflow is
held to a script, not to review.** It reads every `.github/workflows/*.yml` (including
`cla.yml`) and every `.github/actions/*/action.yml`. The gate's tools job runs it, and so does
`WorkflowPolicyTests` inside `swift test`, which also fails when the script stops reading a
workflow the tree holds. It refuses:

| Rule | Refuses | Why |
|---|---|---|
| `pin` | A `uses:` that is not `owner/repo@<40-hex SHA> # vX.Y.Z` | A tag can be moved to other code; a SHA cannot |
| `allowlist` | An action outside `ALLOWED_ACTIONS` in the script, which holds GitHub's own and nothing else | An action runs with the job's token and the checkout, and a pin freezes its code without anyone reading it |
| `local` | A `uses: ./…` that names nothing in the tree | The call would fail at run time, on the one trigger that reaches it |
| `permissions` | No top-level `permissions:`, a top-level `write`, a job-level `write` outside the release signing job and `cla.yml`, or any write scope in `cla.yml` outside `{contents, pull-requests, statuses}` | The token defaults to the repository's setting, which nothing here controls; `cla.yml` must never hold `actions: write` |
| `trigger` | `schedule`, `push` (other than the release's `push: tags:`), `workflow_run`, `pull_request_target` outside `cla.yml`, or `closed` inside `cla.yml`'s `pull_request_target.types` | Swift CI runs on pull requests and releases only; `cla.yml` checks open PRs and signing comments without checking out PR code |
| `checkout` | `actions/checkout` without `persist-credentials: false`, or a `ref:` on `actions/checkout` inside `cla.yml` | A persisted token sits in `.git/config` for every later step, and `cla.yml` must only ever check out the base/default branch |
| `secret` | `secrets.` or `secrets: inherit` outside the release workflow (`cla.yml` may pass only `secrets.GITHUB_TOKEN`) | The release's `release` job is the one place a stored secret is read |
| `environment` | A job that reads a stored secret (anything but the run's own `GITHUB_TOKEN`) and names no `environment:` | A repository secret is readable by any workflow file on any pushed branch; an environment's are released only once its rules pass. The reviewer and the stored secrets are repository settings |
| `build-secret` | Any job that holds a stored secret, names an `environment:`, or grants `write` permissions and also runs `swift build`, `swift run`, `swift test`, `swift package`, `build-app.sh` or `dmg-background.swift` in any step | Step-level `env:` scoping inside one VM is not an isolation boundary; building runs in a separate secret-free, read-only job |
| `injection` | `${{ github.event.* }}`, `${{ github.head_ref }}`, `${{ inputs.* }}`, `${{ needs.*.outputs.* }}` or `${{ steps.*.outputs.* }}` inside a `run:` script | The value is spliced into the script before the shell sees it; through `env:` it is data |
| `xcode` | A versioned Xcode path anywhere but `.github/actions/select-xcode/action.yml`, or a use of that action whose `image:` is not the job's `runs-on` | Each image's Xcode is declared once, and a release is built with the one the gate checked |

The workflows are read by the script's own block-YAML reader, from the standard library alone,
so the check runs anywhere `python3` does. It refuses a construct it does not handle by name
rather than guessing.

### The pre-commit hook

```bash
git config core.hooksPath Tools/hooks       # enable it in this checkout
git config --unset core.hooksPath           # disable it
git commit --no-verify                      # skip it for one commit
```

**Opt-in, and fast enough to leave on**: it checks only what an ordinary commit
staged. `Tools/hooks/pre-commit` runs `swift format lint
--strict` on the staged Swift files under `Sources`, `Tests` and `Helper` (the index's copy,
not the working tree's), `Tools/package-graph/check.py` when a Swift file or the manifest is
staged, `bb-docs check` with the binary the last build left (one line says it was skipped
when there is none), the workflow policy, the version agreement below, `shellcheck` on staged
shell scripts, `ruff` on staged Python tools, and the self-tests of `Tools/ci/cla.py` and
`Tools/ci/pr-scope.py` when either is staged. It never builds
and never runs `swift test`: those are the gate's. A failing check prints its own lines, then
one line naming the command that fixes it. `ToolScriptTests` holds what it runs, and the gate
shellchecks it.

### One place for each version

```bash
python3 Tools/ci/version-agreement.py               # one line per disagreement
python3 Tools/ci/version-agreement.py --self-test   # breaks a copy of each spelling
```

**`Package.swift` declares the macOS floor, and every other spelling is checked against it.**
The files that cannot read the manifest (`.swiftlint.yml`, `Packaging/Info.plist`,
`Tools/compat/check.py`, the two tool packages' manifests and the appcast's default
`minimumSystemVersion`) are each a row in the script's `SPELLINGS`, found by a pattern that
must match exactly once. `Tools/sdk-stamp.sh` and `Tools/compat/kit.py` derive the floor
instead, so they are not listed. **The CI Xcode is declared once**, per runner image, in
`.github/actions/select-xcode/action.yml`, which also compares its Swift with
`.swift-version`; the workflow policy refuses an Xcode path elsewhere under `.github/`, and
this script refuses one in a document or a script. `VersionAgreementTests` runs it inside
`swift test`, and the gate's tools job runs it too.

---

## Checked against the macOS 14 floor

**Building on a newer macOS is fine; the products have to RUN on the older ones.** The gate
builds and tests on `macos-26`, and this Mac is newer still, so nothing in the gate ever
loads a binary on 14 or 15. The compiler's availability checking catches an API used above the
deployment target without `#available`, and weak-links what it allows. It does not catch a
framework that is absent on the floor and linked strongly, a symbol Apple left unannotated, a
library that macOS 14 lacks and the bundle forgot to carry, or a behavior that differs while
the symbol exists.

**What runs when, and it is tiered on purpose.** Each tier answers a question that changes at
a different rate, and the expensive ones change when Apple or Xcode does, not when a pull
request does:

| When | What | Proves |
|---|---|---|
| Every build, here and in the gate | The compiler's availability checks, and `Tools/compat/check.py` on the products the build made (the gate's build job runs it after its strict build) | Every Mach-O says `minos 14.0`; no pin declares a higher platform and no binary artifact a higher `minos`; every system library loaded strongly has SDK evidence of existing on 14; no strong bind to a C or Objective-C declaration the SDK introduces after 14; every SQL feature in a literal under `Sources/` is in the SQLite 14 ships, or is detected at runtime |
| Before a release, and after a macOS or Xcode update: the maintainer, in a Sonoma VM | `bash compat-vm.sh`: the start-up check of the shipped build (launch, which binds every strong symbol; a fresh `app.db` migrated from empty; `GET /api/v1/ping` on localhost; read-only requests against the VM's own Messages database when the terminal has Full Disk Access), then only the OS-dependent test bundles | The products the gate's Xcode built start, migrate and serve on the floor itself, and every bundle whose result can depend on the release passes there |
| On demand (`workflow_dispatch`); never in the pull request gate or automatic on every tag | `.github/workflows/swift-compat.yml`: the full kit on `macos-15` and `macos-15-intel`, a plain build and `swift test` on `macos-15` with that image's own, older Xcode, a native `swift test` on `macos-26-intel`, the self-hosted Sonoma runner when one is registered, and the static check of the injected helpers | Everything above, on every slice, with every bundle |

So a pull request runs **one macOS job**, the build-and-test job, with the formatting and
package-graph checks as its first steps, and one Linux job for the tooling. Hosted Macs are
the scarce part: a job that finds none free within fifteen minutes is canceled, so each macOS
job a workflow requests is another chance of a red run nothing in the change caused. A
release runs the gate again on the tagged commit, then its unsigned universal `build` job,
then its `release` signing job sequentially — requesting at most one macOS runner at a time.
A green gate proves the floor statically and nothing more: dispatch `swift-compat.yml` by
hand before a major stable release or after a change to an availability guard, an `#if arch`,
the toolchain, or a dependency.

**The OS-dependent subset is one list**, `Tools/compat/os-dependent-bundles.txt`, one bundle per
line with the reason its result can depend on the release: SQLite and the schema profiles,
Foundation's formatting and Codable, Contacts, sockets and NIO, the keychain and Security, the
file system and the system's own tools, ImageIO, and the helper's IMCore lookups. A bundle that
is pure logic, or reads the source tree, gives the same answer on every release and is left
out of it and listed in `Tools/compat/os-independent-bundles.txt` instead, with its reason: the
source-scanning suites, the route table and OpenAPI, the catalogs and manifests, the app's
models. Every test target is in exactly one of the two, and `BundleClassificationTests` fails
the build on one in neither. `kit.py` refuses a kit whose build has no bundle for a name on the list, so a
rename cannot shrink the subset quietly. Add a bundle there when it starts exercising the OS.

### The static check

```bash
python3 Tools/compat/check.py                                 # the debug products
python3 Tools/compat/check.py --include .build/dev/BlueBubbles.app
python3 Tools/compat/check.py --self-test                     # the parsers, no build needed
```

It reads the load commands itself, so `vtool` and `otool` output formats do not matter, and
it reads the SDK for evidence. **What it cannot see** is stated in its header and on every
run: the availability of a Swift symbol (the compiler's job; the count of strong Swift imports
is printed), a declaration Apple left unannotated, a selector sent by name, and behavior. Those
take a run on the release itself.

The SQLite floor it checks against is 3.38, and the evidence for that number is in its
header: GRDB's own mapping of SQLite releases onto macOS availability, the Sonoma VM
measurement in [`docs/SEARCH.md`](../SEARCH.md), and the SDK's `sqlite3.h`, which
puts the 3.43 C API at macOS 14.2. No measurement records the exact version macOS 14.0 ships.

### A kit

```bash
python3 Tools/compat/kit.py --out /tmp/kit                  # the host slice
python3 Tools/compat/kit.py --out /tmp/kit-x86 --arch x86_64
/tmp/kit/run.sh --help
```

A kit is the debug products and test bundles, the testing runtime copied out of the build
machine's Xcode (`XCTest.framework`, `Testing.framework` and the libraries they name), the
back-deployment library `libswiftCompatibilitySpan.dylib`, a universal test host
(`Tools/compat/test-host.c`) and the runner (`Tools/compat/run-kit.sh`). **Nothing in it needs
Xcode, Python or a toolchain on the target.** The copied libraries sit beside the bundles,
where their own `@loader_path` rpaths find them, so no `DYLD_` variable is involved. The
testing runtime the gate's Xcode ships says `minos 14.0`, which is what makes this possible at
all; `check.py` reports it on every kit.

Two facts shape it, and both are measured:

- **A SwiftPM test bundle does not load outside `swift test`.** It names `XCTest.framework` and
  `Testing.framework` by `@rpath` and carries no rpath that finds them; `swift test` supplies
  them from the selected Xcode. And `swiftpm-testing-helper`, which runs a Swift Testing
  bundle, ships only as arm64 inside the toolchain. The test host does what the helper does
  (open the bundle, call the `main` SwiftPM links into it, with the same arguments) on either
  slice, which is what lets an x86_64 bundle run at all.
- **The tests read the checkout through `#filePath`**, an absolute path compiled in, and
  `Repository.root` stops the run when no `Package.swift` is there. The kit records the root
  it was built from. Every hosted macOS runner checks out to the same workspace path, so CI
  needs nothing; a VM gets the tree from the kit, restored to the path it was built at.

### CI

The gate (`.github/workflows/swift-gate.yml`) runs the static check in its build job, for a
pull request and a release alike. The runs on an older release or on Intel are
`.github/workflows/swift-compat.yml`, which a person dispatches by hand after a macOS or
Xcode update, a dependency bump, or before a major stable release; it does not run
automatically on every release tag. Its header lists each job and what it proves. GitHub
retired its macOS 14 images on 2 November 2026, so macOS 14 on CI needs a self-hosted runner;
the job for one is opt-in through the repository variable `BB_SONOMA_RUNNER` and never runs
for a pull request from a fork.

### In a VM

```bash
Tools/compat/vm-stage.sh Sonoma             # build a relocated kit, stage it in the share
# In the VM: open <share>/Sonoma/compat/, then
#   bash compat-vm.sh                       # start-up check + the OS-dependent bundles
#   bash compat-vm.sh --all                 # start-up check + every bundle
Tools/compat/vm-stage.sh --list             # the results, back on the host
```

The default is the release check: the start-up check, then only the bundles in
`os-dependent-bundles.txt`. `--all` is the full set, the same the compatibility workflow runs, for when a
bundle outside the list is suspected. Sequoia and Tahoe shares work the same way.

The same pattern as the header dumps: a share folder per release, a runner that refuses the
wrong release, and a provenance file that refuses a stale archive. The kit is built from a copy
of the tracked files at `/Users/Shared/bluebubbles-compat/src`, a path every Mac has, so the
VM can put the tree where the tests look. That copy and its build stay on this Mac; delete
`/Users/Shared/bluebubbles-compat` to reclaim the space. Test the staging into a scratch
`--root`, never into the real share, when changing the script.

**The start-up check reads the VM's own Messages database, read-only, only when it can.** The
server opens `~/Library/Messages/chat.db` and has no setting that points it elsewhere, and
none is added for this. With the server up, the runner asks
`GET /api/v2/server/capabilities` whether the database was readable; if it was, it asks for
the chat, handle and message counts and one chat and one message through the v1 query
routes, and records each answer's status code and nothing else (the bodies are deleted
unread). If it was not, the step is a `skip`, which is not a failure. For it to run, the
terminal app `compat-vm.sh` is started from needs Full Disk Access in the VM (System Settings,
Privacy & Security, Full Disk Access); the share's `README.md` says the same. Without it the
check proves the binary starts, migrates its own database and answers on the socket, not that
it reads a `chat.db` on that release; the test bundles read the committed fixtures either way.

---

## When a crash appears out of nowhere

If `swift test` starts dying with **SIGBUS or SIGSEGV in a test that has nothing to do with
your change** (a destroy, a `RefCounts::doDecrementSlow`, an unrelated module's repository)
suspect the incremental build before you suspect your code:

```bash
swift package clean && swift build && swift test
```

Library evolution is off, so a public struct's LAYOUT is baked into every module that stores
one. Change a stored property on, say, `ReadOnlyDatabase`, and SwiftPM may not rebuild
`BBSystem` (which stores one inside `CallHistoryRepository`) leaving it reading the old
layout and corrupting memory on release. It presents as a flaky crash in a distant test, and
it survives repeated runs, which makes it look like a race in whatever you touched.

Reproduced deliberately, twice over: adding one stored property to `ReadOnlyDatabase` and
building incrementally crashed 3 runs out of 3; the same change after `swift package clean`
passed 3 out of 3. The crash lands in `CallHistoryRepositoryTests`, which stores a
`CallHistoryRepository`, which stores a `ReadOnlyDatabase`: a module nothing about the change
mentions.

**CI is not exposed to it.** The gate caches only the SwiftPM dependency clones
(`~/Library/Caches/org.swift.swiftpm`), never `.build`, so every run builds from clean products
and a layout change cannot meet a stale module there.

## The test suites

| Suite | Covers |
|---|---|
| `CompatibilityTests` | The contract: route table diff, naming conventions, **test-data policy** |
| `BBParityTests` | Response diffing against the recorded Node corpus |
| `CompositionTests` | **Wiring only**: the graph: manifests, capabilities, alert wiring, service start order, end-to-end routes. It does not link `BlueBubblesApp`; a suite naming an app type goes in `BlueBubblesAppTests` |
| `BBOpenAPITests` | Document generation, schema inference, fixture coverage |
| `BBIMessageTests` | `chat.db` repositories, change detection, schema profiles, **memory budget** (see [`performance.md`](performance.md)) |
| `BBSerializationTests` | Attributed body, message and attachment serializers |
| `BBSocketIOTests` | Socket codec and transport |
| `BBHTTPAPITests` | Multipart, request bodies, the response envelope |
| `BBHandlersTests` | Request parsing and the controller helpers; the routed handlers on a real listener (`TestHTTPServer`), the wire shapes, and the failure walks (`*FailureTests`), each asserting the envelope an interface's refusal renders as |
| `BBBuiltInsTests` | The built-in manifests: their tools, fields, scoped settings and enablement |
| `BlueBubblesAppTests` | The SwiftUI layer: the shell, launch options, catalogs, and the models that name `AppModel` or the composition root |
| `BlueBubblesAppCoreTests` | The app's models and decisions in `BlueBubblesAppCore`, built without the views |
| `BBPrivateAPITests` | Every helper action through the real socket to a recording bridge, the protocol fingerprint, the transport |
| `HelperTests` | `IMCoreRuntime`, selector existence, socket location |
| Per-module `BB*Tests` | The module |

**One rule: a unit test goes in `<Module>Tests`.** `CompositionTests` is for assertions that
cannot live in any single module: that the composition root wires something up, that services
start in the right order, that a request survives the whole stack. If a test only needs one
module, it does not belong there. `CompositionRootImportPolicyTests` holds it: every file in
`CompositionTests` imports `BlueBubblesServerCore` and names a type it declares, or is listed
with the reason it stays, and the list only shrinks. A suite that starts a listener takes `TestHTTPServer` from `BBTestHTTP`,
which any test target can link, so the listener is no reason to live here.

### The parity harness is the important one

It replays recorded response fixtures and diffs them **strictly in both directions**: an added
key fails exactly like a missing one. That is what mechanically enforces the compatibility
contract instead of relying on everyone remembering it.

The corpus lives in `Fixtures/http/` and **is committed**, because the scrubber
covers what can leak from a recording: multipart bodies, link-local IPv6 addresses (which
embed the interface MAC) and absolute `/Users/<name>` paths in stack traces. What it scrubs and
why is [`docs/TESTING.md`](../TESTING.md#the-corpus-is-committed-and-scrubbed).

Recording more requires a real Mac and a running reference server, with the recorder proxying
in front of it. **Run the reference with its own data folder.** By default it keeps `config.db`
in `~/Library/Application Support/bluebubbles-server/`, the folder this server uses, and a
`config.db` there is what migration reads as an Electron install to adopt. Every setting is a
flag, and a fresh config would otherwise start a Cloudflare tunnel and the setup OAuth flow:

```bash
# terminal 1, from the reference server package, after its development webpack build if dist/ is stale
NODE_ENV=development ../../node_modules/.bin/electron ./dist/main.js \
  --user-data-dir="$SCRATCH/node-ref" --headless true --tutorial-is-done true \
  --socket-port 1240 --password dev-password --proxy-service dynamic-dns \
  --server-address http://127.0.0.1:1240 --check-for-updates false \
  --enable-private-api false --enable-ft-private-api false
# terminal 2, from the repository root
node Tools/conformance-recorder/record.mjs --from node --target http://127.0.0.1:1240 --port 1241 --out "$SCRATCH/rec"
```

Then point a client at the recorder's port instead of the server's and exercise it. Every
exchange is written as a fixture. Record into a scratch folder and read every file before
copying it into `Fixtures/http/`. A recording replaces the fixture of the same name, and schema
inference takes the union of every 200 for a route, so replacing one throws away whatever
variety it carried: add a recording beside it with a suffix (`…-200-macos27.json`) when it
carries something the other does not.

**If you record against a live server, re-audit before pushing.** The scrubber is a filter, not a
guarantee, and it has been wrong before.

---

## Test data: never real addresses

`Tests/SourcePolicyTests/TestDataPolicyTests.swift` fails the build on real-looking phone
numbers and emails. Chat GUIDs and message content are the same policy, but nothing checks
them: keep them out yourself.

Use the fixture generators:

```bash
python3 Tools/chatdb-fixtures/generate.py --out Tests/BBIMessageTests/ChatDBFixtures
```

Deterministic and byte-identical on regeneration, so they never appear as diff noise, which is
why they are **committed** rather than rebuilt: `swift test` then needs no Python. The
generator's `--self-test` proves the determinism.

---

## Private API work

The helper must match the slice Messages runs, which on Apple Silicon is **arm64e**, and a plain
`swift build` produces arm64:

```bash
swift build --arch arm64e --product BlueBubblesHelper
vmmap "$(pgrep -x Messages)" | grep BlueBubblesHelper    # verify; dyld will not tell you
```

The scripts never spell that build out themselves. `bb_build_injected` in
`Tools/helper-build.sh` is the one implementation of the second build and its `lipo` slice
check: `Packaging/build-app.sh` calls it with `--slices release` (`arm64e + x86_64`),
`Tools/dev-bundle.sh` and `Tools/observation-probe/run-probe.sh` with `--slices host` (the one
slice this Mac's Messages runs). Change the build there, and `ToolScriptTests` fails a script
that grows its own copy.

**dyld does not report declining a mismatched library.** Messages simply starts without it. The
other confirmation is `server/info` reporting `helper_connected: true`, which also proves the
socket handshake and peer code-signature check passed.

The helper's log is in the unified log: `/usr/bin/log stream --predicate 'subsystem ==
"com.bluebubbles.helper"'`, with the full path because zsh has a `log` builtin
([`Helper/AGENTS.md`](../../Helper/AGENTS.md)).

### The observation probe

```bash
cd Tools/observation-probe && ./run-probe.sh
```

A read-only dylib injected into Messages that works out how each inbound event should be observed
(see [`docs/OBSERVATION_LADDER.md`](../OBSERVATION_LADDER.md)). It observes only: no
swizzles, no mutation, nothing sent. Needs SIP disabled.

**Worth running on every macOS beta.** Its rung-3/4 section tells you whether the selectors the
shipping helper swizzles still exist. When one vanishes the helper silently stops delivering that
event, and the only symptom is a user saying typing indicators stopped working.

---

## Other tools

| Tool | Purpose |
|---|---|
| `Tools/route-table/extract.py` | Regenerates the reference route-table fixture |
| `Tools/package-graph/check.py` | `Package.swift` vs. actual imports, and the layering table against the transitive graph |
| `Tools/chatdb-fixtures/generate.py` | Deterministic `chat.db` fixtures |
| `Tools/conformance-recorder/` | Records Node responses as parity fixtures |
| `Tools/observation-probe/` | Read-only Messages observation (separate package) |
| `Tools/send-probe/` | Send-path experimentation |
| `Tools/protocol-vectors/` | Reference implementations for protocol test vectors |
| `Tools/private-api/` | Private API investigation helpers |
| `Tools/dev-bundle.sh` | Assembles and launches `.build/dev/BlueBubbles.app` |
| `Tools/helper-build.sh` | Sourced, never run: `bb_build_injected`, the second `swift build` for the injected helpers, and `bb_assert_slices`, the one `lipo` slice check for every shipped Mach-O, shared by `build-app.sh`, `dev-bundle.sh` and `run-probe.sh` |
| `Tools/app-bundle.sh` | Sourced, never run: `bb_assemble_bundle`, the bundle layout (the app, the nested CLI bundle, the launch agent, the helpers, Sparkle, the Swift runtime, the resource bundles, the icon and both `Info.plist`s) shared by `build-app.sh` and `dev-bundle.sh`, so the bundle a contributor tests in is the release's. `ToolScriptTests` fails a script that assembles a part of it itself |
| `Tools/app-signing.sh` | Sourced, never run: `bb_sign_app`, the inside-out signing (hardened runtime, entitlements, profile) shared by `sign-app.sh` and `dev-bundle.sh` |
| `Tools/compat/check.py` | The static check against the macOS 14 floor: `minos`, dependency platforms, framework and symbol linkage, SQL features |
| `Tools/compat/kit.py` | Packs the test products and the testing runtime into a kit that runs on a Mac without Xcode |
| `Tools/compat/vm-stage.sh` | Stages a kit into the VM shares; `compat-vm.sh` is its VM-side runner |
| `Tools/deps/update.py` | `swift package update` in the checkout, and what moved: each pin's old and new version and revision with its repository, packages that entered or left, binary checksums that changed. Commits nothing; see `DEPENDENCIES.md`, "Policy" |
| `Tools/ci/local-gate.sh` | Local pre-push mirror of `swift-gate.yml`: Phase 0 tooling, strict build in `.build/strict`, partitioned tests, direct `bb-docs`/`bb-openapi` calls, and scope-aware `send-probe` |
| `Tools/ci/pr-scope.py` | Classifies changed files (for a PR or `--base <ref>`) into `run_swift` and `run_send_probe` |
| `Tools/ci/workflow-policy.py` | The Swift workflows' rules: pinned and allowlisted actions, read-only tokens, triggers, credentials, secrets (in the release job's environment, and never beside a build), script injection, the one Xcode declaration |
| `Tools/ci/version-agreement.py` | Every spelling of the macOS floor against `Package.swift`, and no Xcode path in a document or script |
| `Tools/hooks/pre-commit` | The opt-in pre-commit hook; see "The pre-commit hook" |
| `Tools/periphery/scan.sh` | Unused-code detection, one of the six checks before a push; see "Unused code" below |

### Unused code

```bash
Tools/periphery/scan.sh            # the findings against the baseline, exactly
Tools/periphery/scan.sh --record   # make the baseline match; write each new entry's reason
```

**One of the six checks before a push or a pull request, run locally and not in CI.** It fetches a
pinned Periphery release into `.build/periphery/`, checks the archive's SHA-256 before unpacking it,
and builds the package into a scratch path of its own with the index store Periphery reads. The
first run builds the whole package; after an ordinary edit it is an incremental build.

**The baseline is exact both ways, and every entry says why it stays.**
`Tools/periphery/baseline.json` lists each unused declaration that is kept, by file, with its
USR and one sentence of reason. `Tools/periphery/baseline.py` fails the scan on a finding the
file does not list, on an entry nothing matches any more, and on an entry with no reason. So
code an agent replaced and did not delete fails the change that left it, and deleting code
that was listed fails until the entry goes too. `--record` makes the file match the scan, but
writes every new entry with an empty reason, which fails until a person fills it in: nothing
is accepted silently. `PeripheryBaselineTests` checks the reasons and the tool's self-test in
every `swift test`, so CI holds the file's shape even though it does not scan.

**Delete before you list.** An entry is for what Periphery cannot see: an `isolation`
parameter, a parameter a protocol or closure shape requires, a name looked up by string, a
member only a test fake carries for its protocol. A finding that is dead is removed, with its
protocol requirement and every conformer. The script's header says which false positives the
scan retains wholesale and why unused imports are not analyzed.

**Not in CI**, because the scan needs a second build of the whole package with SwiftPM's
deprecated `--build-system native`, the only one that writes the index store; that is minutes
on every pull request for a check a local run already makes. If dead code reaches `master`
anyway, a pull-request job is the next step.
| `swift run bb-appcast` | Appcast generation for releases |
| `swift run bb-parity` | Parity diffing outside the test suite |
