# Memory, processes and concurrency

Two things this codebase treats as constraints rather than qualities: **it must run comfortably on
an old Mac mini**, and **every child process and every async boundary here has already produced a
bug worth not repeating.**

---

## Memory budget

The target hardware is an old Mac mini left running as an always-on server. Headroom here is spent
easily and recovered slowly, so the budget is asserted rather than hoped for.

| Scenario | Target resident memory |
|---|---|
| Idle, headless, socket-only | < 60 MB |
| Idle with UI open | < 150 MB |
| Serving a 1000-message query | no more than **+40 MB over idle**, returning to baseline after |
| 24-hour soak under synthetic traffic | **flat**, no upward trend |

Two of these are asserted in CI on a fixture dataset
(`Tests/BBIMessageTests/MemoryBudgetTests.swift`, with the reading in
`Sources/BBCore/MemoryFootprint.swift` and the workload measurements in
`Tests/BBTestCore/MemoryFootprint+Measurement.swift`): the
query budget and the return to baseline. The two idle figures and the soak are NOT: a test
runner hosts the whole package's symbols, so "idle" there is nothing like a shipped headless
server's, and no soak runs anywhere. **The numbers are proposed rather than measured on real
hardware**, so adjust deliberately rather than raising one to make a test pass.

A budget only means something if the workload can approach it. The +40 MB query budget was asserted
against an actual figure so far below it that a twentyfold regression would have passed -- because
it measured only the repository call, stopping before projection, serialization and the response
buffer, and measured GROWTH after an autorelease drain, which cannot see a peak at all. The peak is
the number that matters on a machine with 4 GB, because exceeding it means swapping to a spinning
disk. `MemoryFootprint.peak` samples it, and `thousandMessagePagePeakBudget` asserts the whole path
against a recorded baseline with stated slack. **Do not quote a time or a size from one Mac as a
fact**: it is that Mac's, and re-measured elsewhere such figures have been twenty times off. Say
what grows with what, or name the benchmark a reader can run
([`docs/WRITING.md`](../WRITING.md)).

**Nothing here has ever been measured on x86_64**, and a large share of installs are 2012-2017 Intel
Macs running macOS 26 through OpenCore Legacy Patcher. CI builds and runs arm64 only; the x86_64
slice is compiled on a release tag and executed nowhere.

### The tactics

- **Stream, don't buffer, attachments.** A download is served in 64 KB chunks, read with
  `pread` on the NIO thread pool, so peak memory is the chunk and not the file. NOT sendfile
  and not a `FileRegion`: the bytes do pass through the heap; the bound is what holds. `Content-Length` is set, as the reference sets
  it, so a client can show progress.

  **An upload streams too.** A route declared `body: .file` reads its multipart body as it
  arrives: `UploadReceiver` writes each file part to disk on the NIO thread pool and the
  handler moves the file into place, so peak memory is one network buffer and the file is
  written once. Finding a delimiter that straddles two buffers is `MultipartStreamReader`'s
  job, and `MultipartStreamReaderTests` holds it to the buffered parser at every split.
  Every other body is collected, as a `.noCopy` `Data` over the collected buffer, under the
  100 MB ceiling; `HTTPListener` caps concurrent connections, so that ceiling bounds a total.

  **Conversion does not decode at full resolution either.** Every conversion goes through
  ImageIO's thumbnail path, with the image's own longest edge as the ceiling when the caller
  names none. A branch that decoded in full whenever no `width`/`height` was asked for (the
  common case on `GET /attachment/:guid/download`) turns a 12 MP HEIC into 48.8 MB of RGBA.
- **Queries ARE materialized, and the cap is the only thing preventing a blowup.** Every read
  is a `fetchAll`; there is no cursor-backed read path, so the `limit ≤ 1000` cap is
  load-bearing. Reading through cursors would be a real change to the read path. The
  serialization half holds: `JSONValue.serialize()` writes UTF-8 bytes directly, without a
  parallel Foundation tree.
- **Every cache gets an eviction policy, not just a TTL.** TTL-only trimming lets a cache grow
  without bound under sustained load, because entries arrive faster than they expire. The
  byte budgets are real on DISK and are COUNTS in memory: `BoundedCache` caps entries, not
  bytes, so a cache of 20,000 fingerprints is megabytes and nothing in its declaration says so --
  measure an entry before choosing the count, as `ChangeDetector` did. There is no
  message cache and no avatar thumbnail cache; the caches are the contact index,
  the attachment conversion cache, the attachment metadata reader, the blurhash cache and the
  socket replay ring.
  - **A TTL that nothing sweeps is not an eviction policy.** With no caller of
    `BoundedCache.trim()`, every TTL is decorative and only the count cap reclaims: a quiet
    server holds every fingerprint it has ever taken. If a cache declares a TTL, something
    has to call `trim()` on a schedule.
  - **The rule applies to caches on DISK, and those are the ones that get missed.** An in-memory
    cache is bounded by a restart whether or not anyone wrote a policy; a disk cache is not, so
    an unbounded one is a slow leak that survives everything. `AttachmentConversion` was exactly
    this: one entry per image or voice note any client ever fetched, plus one per requested size
    of the same photo, keyed by hash, checked for staleness, and never deleted. It now sweeps to
    a size and age budget, triggered by an `IntervalGate` after a conversion is WRITTEN (the
    only moment the cache can grow) so the budget never costs a directory scan per download.
    A sweep must also match its own filenames rather than deleting whatever it finds: the cache
    directory is injectable, and the default sits under Application Support beside things that
    are not ours. The upload store, the conversion cache and the staging directory all sweep
    through one `DirectorySweeper` (`BBCore`), whose ownership predicate is a required
    argument, and a sweep started after a write runs on a `BackgroundSweep` the server's stop
    awaits.
- **`DatabaseQueue` over `DatabasePool`** by default: one SQLite connection, not N. Pooling is an
  opt-in setting for powerful machines.
- **Change detection never polls the table on a quiet Mac.** File events are the trigger; the
  30-second backup asks `PRAGMA data_version` (a shared-memory read) and queries only when it
  moved, or when the seven-day reconcile is owed for a commit a fast tick already read. The
  reconcile is gated the same way: never without a commit since the last one. A timer that queries unconditionally
  is the thing that pinned CPU on old hardware, and it must not come back. When it does query,
  it reads fingerprints (ten narrow columns, keyset-paged on the date index) and hydrates full
  rows only for what changed. See [`database.md`](database.md#change-detection).
- **`BoundedCache` evicts in O(1).** Insertion order is a queue with a head index and
  tombstones, not an array searched and shifted per removal. The detector evicts thousands of
  fingerprints per reconcile pass; the linear version made that quadratic.
- **Autorelease pool discipline** in every long enumeration. The classic Foundation footgun;
  shows up as sawtooth growth. Applied in the contacts ingest, which is the only enumeration
  that has it: attachment scans and message batches do not, and whether they need it is
  unmeasured.
- **Value types and `Sendable` structs** for domain models. They are the right default, but
  they are not what keeps serialization from allocating a parallel tree of boxed Foundation
  objects for every message: `JSONValue.serialize()` emitting bytes is.
- **Bounded concurrency on fan-out**: per-token FCM sends and webhook dispatch run through a
  limited task group, never unbounded `Promise.all`-style parallelism. Attachment conversion
  goes through `ConversionGate`, because N concurrent downloads with no limiter are N
  full-resolution decodes at 15 MB each, and a test asserts the converter reaches it, because
  a claimed limiter nothing calls is indistinguishable from no limiter.

If you add a cache, a fan-out, or a query that can return an unbounded number of rows, one of the
above applies to it.

---

## Never construct `Process`

[`Sources/BBCore/Subprocess.swift`](../../Sources/BBCore/Subprocess.swift) is the only place that
runs a child process to completion. A module that builds its own `Process()` re-decides the
same four things, and the history of getting them wrong is in
[`decisions/architecture.md`](decisions/architecture.md#structural-decisions):

- whether to drain the pipe before waiting (**getting it wrong deadlocks past 64 KB**)
- whether to detach stdin (`unzip` prompts when an archive contains a name that already exists)
- whether to have a timeout at all
- whether the blocking wait happens on a cooperative-pool thread

`Subprocess.run` is async and takes a **required** timeout, no default, deliberately, so the
decision is made once per call site rather than forgotten. There is no blocking form. `launch`
starts something and does not wait. A tool it runs has to be part of a stock macOS, because the
`xcode-select` stubs (`sdef`, `lipo`, `git`) offer a person a developer-tools install instead of
running, and `sdef` needs a full Xcode on top of that; `StockToolPolicyTests` checks each one.

**`BBProxy/DaemonProcess` is the exception and stays one.** Supervising a long-running tunnel
needs streaming output, readiness signals, its own process group and a termination handler, none
of which belong in a run-to-completion helper.

`ProcessConstructionPolicyTests` holds both: it fails the build on a `Process` constructed, or
started through `Process.run` or `Process.launchedProcess`, anywhere under `Sources/` or
`Helper/` other than those two files. It does not read `Tests/`, where spawning the CLI under
test or a helper binary a test built is what the test is for.

---

## Six traps `DaemonProcess` surfaced

Recorded because each is a **general** async trap, not a detail of that file. A mocked process
would have hidden all six.

1. **A canceled task suspended on a continuation is never resumed.** `withThrowingTaskGroup`
   waits for every child before returning, so racing a wait against a timeout deadlocks the group
   unless the cancellation handler resumes the continuation itself. The readiness timeout appeared
   to work and in fact waited for the process to exit.
2. **Registering a waiter asynchronously races the thing it waits for.** The continuation is
   installed from a detached task, and a fast daemon prints its URL inside that window: the match
   was discarded and a healthy tunnel timed out. Early signals must be buffered.
3. **When you buffer one edge of a race, buffer both.** Trap 2 was solved for the success case;
   the same window drops a *termination*. A daemon that dies in milliseconds (bad authtoken, port
   already forwarded) exits before the waiter exists, so nothing resumes it and the caller waits
   out the **entire** readiness timeout and then reports the wrong reason. Found by running sixty
   early-exit daemons concurrently (hit up to 20 in 60); invisible in a serial test.
4. **Handing bytes to an actor through a `Task` loses them.** A readability handler that reads
   `availableData` synchronously and forwards it with `Task { await ingest(…) }` loses the output
   of a process that prints and exits: termination is handled first, and the drain finds a pipe the
   handler already emptied, so the failure is reported with **no output at all**, the one thing
   the user needed. Capture into a lock-protected buffer, holding the lock **across the read** as
   well as the append; locking only the append leaves the same race in a smaller window.
5. **Never signal a process *group* you are in.** `Process` starts its child as the leader of a
   new group (measured on macOS 27, pinned by a test), so `DaemonProcess.signalTree` ends a
   daemon's children with `killpg`, but only after `leadsOwnGroup` confirms the group is the
   daemon's and not this process's: signaling our own group signals the server, and under a test
   runner the test runner. A child that shares our group gets SIGTERM to itself alone, which
   costs at worst an orphan.
6. **A readability handler left installed at EOF spins.** A pipe at EOF is always readable, so
   Foundation calls the handler again at once, about a million times a second (measured), until
   something removes it. Each call forwarded a `Task` to the actor, queued ahead of the
   termination, so with twenty daemons on a three-core Mac the exit was handled after the
   readiness wait had timed out. `PipeBuffer.follow` removes the handler at EOF; so does the
   drain in `Subprocess`.

Also from that investigation: **a handler released only in `stop()` leaks when the process exits
on its own.** Every crash left a dispatch source and the pipe's read descriptor alive for the life
of the server. Release on the termination path too.

The drain never waits: an orphaned grandchild can hold the pipe's write end open long after the
daemon has gone, which `cloudflared` can produce, so each read asks `poll` first.

---

## Async boundaries that have already bitten

- **`NSAppleScript` pumps a nested run loop**, re-entering the executor on the same thread. Passing
  a cache `inout` across that boundary made the second entry take exclusive access again and the
  Swift runtime trapped, on the ordinary path of a non-SIP user sending two messages close
  together. See [`imessage.md`](imessage.md#applescript-is-osakit-not-a-shell-out).
- **`performSelector:onThread:waitUntilDone:YES` parks a cooperative-pool thread** for the length
  of the call. Post with `NO` and bridge with `withCheckedContinuation`.
- **GRDB's async `read` silently resolves to the synchronous overload** when the closure's result
  is not `Sendable`: it blocks while still reading as `await`. This is why `AppDatabase` does not
  expose its queue. See [`database.md`](database.md).
- **A synchronous call that runs for seconds holds a pool thread for all of them.** The pool
  has a thread per core, so on a two-core Mac one such call is half the server: a whole
  address-book pass, which takes tens of seconds on a slow disk, left every HTTP request and
  service start queued behind it. Work like that runs through `onOwnThread`
  (`BBCore/OwnThread.swift`), which waits for it on a thread of its own and hands the body a
  cancellation flag, because a thread with no task never sees `Task.isCancelled`. Where
  overlapping two such passes doubles the cost, `OneAtATime` (`BBCore/OneAtATime.swift`) runs them in turn.
  `BlockingCallPolicyTests` holds the address book and `SMAppService` to it.
- **`EventBus.emit` queues and returns.** Each sink drains its own lane with a per-event
  timeout (30s default), so the message poller never waits on a webhook. Do not spawn a
  detached task to emit; the bus already does not block.

---

## Locks

`Locked<State>` (`BBCore`, over `OSAllocatedUnfairLock`) for anything shared across threads
that an actor cannot own: the repository caches, the keychain latch, `OwnedTask`'s handle. The
state is reachable only inside `withLock`, so an unguarded access does not compile and the
holder needs neither `@unchecked` nor `nonisolated(unsafe)`. A result delivered once, possibly
before anyone waits, is a `OnceContinuation` (`BBCore/Timeout.swift`); in the helper, which does
not link BBCore, a completion block is a `ResumeOnce` (`Helper/HelperShared`). `NSLock` beside a
`var`, and `nonisolated(unsafe) var`, are the smell.

## The wiring lesson

> A phase is not done when its module is tested. It is done when something in the composition root
> calls it **and a test asserts that call exists.**

`Tests/CompositionTests/EventDeliveryWiringTests.swift` is the pattern: it asserts *wiring*
rather than behavior, because behavior was never the part that was broken.

Three defects were reachable only by booting the server, and none had any test that could have
found them: the `AppleScriptRunner` re-entrancy trap, a `ChangeDetector` fault, and TLS hostname
selection: where a SAN dNSName is an ASN.1 IA5String and the macOS default computer name is
`<Name>’s MacBook Pro` with a **U+2019 apostrophe**, so certificate generation threw on a stock
Mac and HTTPS silently degraded.

**When you finish a module, add the wiring test before you call it done.**

## Timeouts, waits, retries and long-running tasks each have one door

`BBCore/Timeout.swift` has `withTimeout(_:operation:)`; six copies of the same task group
existed before it. A wait that SOMEBODY ELSE resumes (a helper reply, a daemon's readiness line,
a browser callback) uses `awaitContinuation(timeout:timeoutError:register:abandon:)` beside it
and stores the `OnceContinuation` it is handed: a task group racing a bare continuation against
a sleep cannot finish when the sleep wins, which is how the Firebase sign-in's five-minute
timeout never fired. A raw `withCheckedContinuation` is left only for a callback that resumes
exactly once and needs no deadline (a queue hop, an item provider's load, a gate's release);
`CodePatternPolicyTests` counts those outside BBCore and the helper's `ResumeOnce`, and the count
only comes down. The one shape that genuinely differs stays
where it is and says why in place: the permission probe races a `Thread` and answers rather than
throwing.

A deadline that passes throws `TimedOut`, never a struct of your own; but a BACKEND's timeout (a
helper that did not reply, a killed child, a sign-in window) keeps its own case, because inside a
request `TimedOut` is answered as the route's 504.

The same family holds the two other shapes that kept being rewritten. A loop that tries again on
a schedule is `retrying` / `poll` with a `RetrySchedule` (`BBCore/Polling.swift`; injectable
clock, cancellation always ends it). A long-running task something owns is an `OwnedTask`
(`BBCore/OwnedTask.swift`), which cancels on replace and clears its own handle when its body
ends, so `isAlive` can be read from it. Two shapes of on-demand work have doors beside it, because an
`OwnedTask` clears its handle only once its body has left its owner, and work arriving in that
gap finds a task apparently running and starts nothing. A task started on demand, such as a
listener restart or a start attempt, is a `SingleFlightTask`
(`BBCore/SingleFlightTask.swift`), whose body runs ON its owner and whose handle clears in the
same step as the body returns. Work marked as owed and written by one drainer, such as the
access-control tables, the audit flush and the syslog sender, is a `DrainLane`
(`BBCore/DrainLane.swift`): a mark during a pass is picked up by the next pass, a debounce or a
backoff waits before one, and `flush()` makes one attempt now and settles. It is not
`DeliveryLane`, which is a bounded queue of elements each delivered once. An async mutex, where
an actor's own awaits split a read from the write that depends on it, is `OneAtATime`
(`BBCore/OneAtATime.swift`), whose operation runs on the caller's isolation.

A stream that more than one follower reads is a `Broadcaster` (`BBCore/Broadcaster.swift`), never
a dictionary of continuations, because the backlog a follower that stopped reading may hold is a
decision, and the dictionaries left it at whatever each author typed, unbounded twice. Pick it
from what an element IS: `.latest` when each is the whole state (service health, the license
status, a metrics snapshot), `.coalescing` when elements merge without loss (the tool manager's
statuses, keyed by tool), `.newest(capacity, dropped:)` when each stands alone and order matters
(Private API events, network transitions), with the drop logged. A follower that should see the
current state before the first change takes `stream(startingWith:)` (the permission statuses).

A small state file kept as JSON is a `JSONFile` (`BBCore/JSONFile.swift`): the tool records and
the FaceTime and daemon ledgers. It sets an undecodable file aside as `<name>.unreadable` before
anything can save over it, which the FaceTime ledger had not been doing.

A stored bare `Task` is refused anywhere under `Sources/` and `Helper/`, whether it is held
directly, in a nested type, in a collection or in a lock's state; a service's `stop()` must
`await` the `stop()` of each `OwnedTask` it holds, so a stop that returns has nothing of the
service still running, and an app model's `detach()` is held to the same rule, so nothing it
followed writes after it has cleared. `OwnedTaskPolicyTests` scans for all three and lists the
few declarations that keep a bare task, with the reason; `ContinuationDeadlinePolicyTests` holds
the continuation shape.
