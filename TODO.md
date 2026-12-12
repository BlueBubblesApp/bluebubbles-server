# Running list

Things to do or think about later. Not a backlog of everything: the docs hold the
design. This is for what we deliberately deferred, what we could not verify from here, and
what we learned late enough that it did not get folded in.

Each entry says what it is, why it is not done, and what "done" would look like, so it can be
picked up cold. Finished work is deleted, not struck through: git holds the history, and a
list that carries its own past stops being readable as a list.

**Ordered by priority.** Section 1 is what is wrong for a user or a contributor right now.
Section 2 is verification the plan claims and CI does not do, plus shipping surface no test
touches. Section 3 is designed-but-unbuilt surface. Section 4 is private-API features measured
from the sender's side and nowhere else. Section 5 is UI parity. Section 6 is housekeeping.
Within a section, worst first. Check an entry against the code before acting on it: an entry is
written when something is true, and the work that changes it does not always update it.

---

# 1. Wrong for users now

## Genmoji: verify the creator path on a Mac that allows it

`POST /api/v2/genmoji` is built and tested against a scripted generator, and the development
Mac (27.0.1) refuses every real generation through the creator, so that success path has
never run against Image Playground. Two things are unverified until it does, on a Mac on
macOS 15.4 through 26 with Apple Intelligence on (the Sequoia or Tahoe VM):

- **That a server in the background may generate at all.** `ImageCreator.Error` has a
  `backgroundCreationForbidden` case; `ImagePlaygroundGenmojiGenerator` maps it to a
  sentence rather than hiding it, so the first run says what happened. If it fires, the fix
  is unknown: the headless server has no window to bring forward.
- **The image's size and look** with the emoji style: the OpenAPI example says 1024 pixels
  and is illustrative. Record a fixture there and remove both routes from
  `docs/api/uncovered-routes.txt`.

The macOS 27 path is built and was verified through the route (`docs/MACOS_COMPATIBILITY.md`
§3d), with three things still open there: a `count` above one runs one hidden sheet per image
and was not measured past one; a failure in a later image fails the whole request and drops the
ones before it, which may be worth returning instead; and the CLI on 27 can only answer
`needs_app` unless it gains an AppKit event loop, which is a change to the headless binary of
its own.

Then the half that is deferred: sending a generated image INLINE, as the adaptive image glyph
Messages' own picker sends, rather than as a sticker. The pieces are dumped in the
`Messages genmoji` group of `hosts.conf` (`CKMediaObjectManager`'s
`transferWithFileURL:…adaptiveImageGlyphContentIdentifier:adaptiveImageGlyphContentDescription:…`
builds the transfer, `IMAttachmentBlastdoor` reads the glyph metadata, `CKEmojiImageMediaObject`
builds a glyph from a preview image). The HEIC itself is no longer the unknown: the sheet
route above hands it back whole, so the remaining work is the helper's send of it. Done means
a `POST /api/v2/genmoji` result can be sent through a route and arrives on an iPhone inline
in the text, not as an attachment. The dumps now say which door to use: the
`transferWithFileURL:…adaptiveImageGlyphContentIdentifier:adaptiveImageGlyphContentDescription:hideAttachment:isScreenshot:`
form is the same selector on 15.6.1, 26.6.2 and 27.0.1, and the glyph-carrying
`mediaObjectWithFileURL:` forms differ on each (`docs/MACOS_COMPATIBILITY.md` §3d). Sonoma has
no glyph surface at all, so the route needs a guard there. A send has been tried on no release.

The library routes (`GET /api/v2/genmoji/library` and the two image routes) read the sticker
store, and three things about what lands there are open:

- **On macOS 27 every image a request makes is saved to the person's library**, synced to
  their devices, including the variations of a `count` above one that they did not pick.
  `DELETE /api/v2/genmoji/library/:id` can now take them out, so a client can delete the ones
  not chosen; the server does not do it unasked.
- **`DELETE /api/v2/genmoji/library/:id` and `DELETE /api/v2/sticker/:id` are verified on
  27.0.1 only**, and the sticker route only for a recent row: a saved sticker's removal (with
  its recent copies) has run against a fixture, not a live store. The Genmoji route removed
  eight Genmoji live, both rows of each, and the store recorded the deletions for its iCloud export;
  whether they reach another device was not checked. The protocol it calls declares the same
  selector on all four dumps, so what is left on 15 and 26 is whether `stickersd` accepts it
  from Messages there, which a dump cannot say. Run it in the Sequoia or Tahoe VM.
- **Whether the creator path on 15.4 through 26 saves what it makes is unmeasured.** It hands
  back a `CGImage`, not a glyph, so most likely not, and the library would then hold only the
  Genmoji the person made through Apple's own picker. One hint from the dumps:
  `ImagePlaygroundInternal.StickerSaver` exists on 26.6.2 and 27.0.1 and not on 15.6.1, so on
  Sequoia nothing in Image Playground is named for saving one. Check in the Sequoia or Tahoe VM.
- **The client should send its credential in the `Authorization` header** on these routes, as
  this server already accepts, rather than in the query, which tunnels log.

## Access control writes are ordered; nothing retries a failed one

`AccessControlService` had one detached task per change, each carrying its own snapshot and
nothing sequencing them, so a block and the unblock that followed it raced and the OLDER
snapshot could land last: "I unblocked that address, and after a restart it was blocked
again". There is one writer now, it re-reads the live state immediately before each write,
and `ServerComposition.stop` flushes it so a change made seconds before a restart is not
lost. That was the last of the ten audit findings.

`AccessControlWriteOrderTests` holds the first write open while the second is made, which
is what makes the race deterministic — a plain delay did NOT: both writes finished in the
order they started and the suite passed against the broken implementation until the double
was rewritten. It fails against it now, with the address coming back blocked.

- [ ] **A failed write is logged and dropped.** Both the old code and this one treat a
      throwing `saveBlocked` as "log it and move on", on the reasoning that the next change
      rewrites the whole table anyway. That is true and it is not durability: if the write
      that fails is the LAST one, the durable state stays stale until something else changes,
      and nothing tells the operator. A retry with a bounded backoff, or an alert on a write
      that has failed repeatedly, is the shape; the alert center is already wired here for
      the block-raised warning.

## Spam counts only see the transcript Messages has already loaded

`-[IMChat allMessagesToReportAsSpam]` disassembles to one line:
`[self messagesToReportAsSpamFromChatItems:[self chatItems]]`, and `-chatItems` builds from
the chat's in-memory `_items` through `chatItemRulesClass`. **Nothing in that path queries
`chat.db`.** So `messagesToReportAsSpamCount()` answers about the loaded transcript window,
not the conversation:

- a chat the user has never opened in Messages reports **0 messages to report**, which a
  client reads as "nothing to report" and shows as a disabled button;
- a chat the user has scrolled a long way back in reports more than a freshly opened one;
- and `markAsSpam(count:)` is HANDED that number, so the count it records is whatever
  happened to be in memory.

Not a version difference: same selectors on 14.6.1, 15.6.1 and 26.5.2, and it is Messages'
own behavior rather than something this port does wrong: Messages never asks unless the
conversation is on screen. But this server is asked over HTTP about conversations nobody has
opened, which is the case Apple's implementation does not have.

`IMChat` carries `loadMessagesUpToGUID:`, `loadMessagesBeforeDate:` and
`loadUnreadMessagesWithLimit:` on all three releases. Nothing in `Helper/` calls any of them.

**A client can now tell, which was the second bullet here.**
`GET /api/v2/chat/:guid/presentation` reports ChatKit's own signals, including
`transcript_loaded` (`-[CKConversation completedInitialChatMessagesLoad]`): the count is
meaningful when it is true and worthless when it is false. MEASURED on 19 September 2026 —
false for every chat on this Mac, then true for one opened in Messages, so the flag tracks
what it says it tracks.

The third bullet, cross-checking the count against `chat.db`, was tried and DROPPED.
`-messagesToReportAsSpamFromChatItems:` has never been disassembled here, so which messages
Apple counts as reportable is unknown, and a SQL approximation of it would be a number that
looks authoritative and is invented — the same defect one layer along. ChatKit answers the
question directly; a reconstruction is not needed.

What is left is the first bullet, and it is better informed now:

- [ ] Decide whether the junk/spam routes should load the transcript first, and how far back.
      Still a product question: "report this conversation as junk" probably means the whole
      conversation, and loading one is unbounded on the old hardware § 10 is written for. A
      bounded load means the route promises "the last N", which it should SAY rather than
      imply. `loadMessagesBeforeDate:limit:loadImmediately:` is on all three releases, and
      the `loadImmediately:` idiom takes a completion block (`markAsSpam:` itself uses
      `_performQueryWithKey:loadImmediately:block:`), so this is a `ResumeOnce` wait rather
      than a line to insert.
- [ ] **`should_present_spam_reason_picker` has no positive reading yet.** It answered false
      for every chat measured, and so did `sms_spam_filtering_enabled`, because this Mac has
      no phone number linked and SMS spam filtering is therefore off. The plumbing is proven;
      that the field ever returns true is not. One call on a Mac with SMS configured settles
      it.
- [ ] **Whether reading the presentation state marks unread messages read is unmeasured.**
      Nothing moved in `chat.db` across three chats, so it is very likely inert, but every
      unread message on this Mac is iMessage and testing it would have sent real read
      receipts to a real person. An SMS chat with unread messages, where receipts do not
      exist, is the safe way to close it.

## An upload is kept for a day after the send that needed it

`UploadStore` sweeps: a day's age, a 2 GB ceiling oldest-first, behind the same hourly
`IntervalGate` the conversion cache uses. So growth is bounded, and what is left is a
duplicate of every file a client sends sitting on the disk for up to 24 hours — which on the
old Mac mini this project targets is the cost worth removing.

**MEASURED on 13 September 2026, because the obvious worry is that deleting our copy takes
the attachment out of Messages, and it does not.** A sent attachment exists three times:

| copy | where | referenced by `chat.db` |
| --- | --- | --- |
| ours | `Application Support/bluebubbles-server/uploads/<id>/` | **no row, ever**: 0 of 12083 |
| the helper's | Messages' own container, via `AttachmentStaging` | no |
| Apple's | `~/Library/Messages/Attachments/<xx>/<xx>/<guid>/` | yes: 1508 outgoing rows |

`attachment.filename` points at Apple's copy, which is a regular file with a link count of 1
— its own bytes, not a hardlink or a clone of ours — so nothing we delete can reach it. The
demonstration is the middle row: the helper's staging copy of a test attachment sent that day
is ALREADY swept, and the attachment still draws in the transcript.

The real hazard is the one the old wording pointed at: deleting our copy while the transfer
is still READING it. A 200 from the send route does not mean imagent has finished copying the
bytes, which is why `AttachmentStaging` sweeps by age rather than on completion.

- [ ] Drop our copy once Apple has one, which the send path can already tell. The hydration
      wait holds the response until the row appears in `chat.db`; at that point the
      attachment row's `filename` can be read and checked for a non-empty file under
      `~/Library/Messages/Attachments`. That is a completion signal already in hand — no
      transfer-state observation, no new helper surface — and it degrades to the existing age
      sweep whenever the check does not come back cleanly. The cheaper alternative, if this
      is not worth the code: shorten the age limit and write down that a duplicate lives that
      long.

## A retry can still send twice once the first send has finished

`SendCache` closes the window that mattered: a `tempGuid` with a send IN FLIGHT is claimed,
and a second request carrying it is refused with the reference's own sentence ("Message is
already queued to be sent (Temp GUID: …)!") rather than putting a second message in
somebody's conversation. Measured live: three concurrent requests under one `tempGuid`
produced one send and two refusals, and the same id sent again once the first completed.

Not a transcription, and the entry that asked for one was right to call it a behavior
question. The reference's HTTP routes `add` and `remove` without ever calling `find`; the
only reader is its socket send path, which this server does not implement at all. So the
claim was applied where this server's clients actually send.

What is left is the case a claim cannot cover:

- [ ] **A retry that arrives after the first send finished sends twice, and always will
      under this design.** The claim is released when the send completes, so a client whose
      request timed out at 61 seconds — one second past the hydration ceiling — retries into
      an empty cache. Closing that needs the server to remember COMPLETED sends and answer a
      duplicate with the original response, which is an idempotency key rather than an
      in-flight guard: a different contract, with a different failure (a client that reuses
      a `tempGuid` deliberately would get the old message back instead of sending a new one).
      Worth doing only if a client reports the duplicate; the reference has the same gap and
      nobody has.

## The keychain is asserted at signing; the app still cannot say which one it is using

`KeychainSecretStore` writes to the data protection keychain, where access is decided by the
`keychain-access-groups` entitlement and a process outside the group is refused categorically,
with no prompt and no dialog to click through. That is what meets § Security #1 ("bound to the
app's code signature rather than readable by any same-user process"), and it is a stronger
property than the `SecAccessControl` this entry used to ask for: an ACL is the LEGACY
keychain's mechanism, it authorizes by PROMPTING, and a prompt on the TLS bind path is
invisible in a launchd process. `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` is honored
here, where the legacy keychain ignored it entirely; not `WhenUnlocked`, because `auto_lock_mac`
means the server has to keep serving behind a locked screen.

So #1 is met **in a signed release build**, and only there. `Packaging/sign-app.sh` now runs the
nested CLI's `check-keychain` after signing and fails the build if it fell back to the legacy
store, which closes the dangerous half: a release whose provisioning profile did not embed,
expired, or was issued for a different App ID can no longer ship silently putting every secret
in the weaker store. The check writes a probe item, reads it back and deletes it before
answering, because `usingDataProtection` resolves lazily, on the first call that returns
`errSecMissingEntitlement`; reading the flag without doing keychain work reports success on
exactly the builds the check exists to reject. Verified in both directions against real
signatures.

What is left is the runtime half, and the bytes the old builds left behind:

- [ ] Surface `KeychainSecretStore.usingDataProtection` on the Security or Permissions page and
      in `server/info`'s diagnostics, so "which keychain am I using" is answerable by a user
      rather than only by whoever signed the build. The signing assertion cannot cover a
      profile that expires on an already-installed copy.
- [ ] Decide what happens to items an older build wrote to the legacy keychain. Nothing reads
      them now, so they are dead bytes holding a password in a store this build no longer
      opens. They cannot be moved in place (read, delete, rewrite) and the honest options are
      a one-time sweep or leaving them and documenting it.

---

# 2. Verification the plan claims and CI does not do, and code nothing tests

## Network recovery: the live runs and the guesses that remain

`NetworkRecoveryService` restarts the HTTP listener on a network return, and on a route change
when the interface `bind_address` names has a new address (`AddressSelection`,
`ServiceRecovery.restartToFollowAddress`; `BindAddressFollowTests`). The decision is
"A picked interface is stored by name" in `.claude/docs/decisions/services.md`. A live Wi-Fi
toggle on 19 September 2026 proved the observer-to-restart chain on a proxy (Wi-Fi off to
`became_unavailable` in 3 s, back to `became_available` in 8 s, restart the same second) and
moved the lease, which is what exposed the defect the interface follow closes.

- [ ] **Exercise the HTTP path live.** Set Listen On to the Wi-Fi interface, toggle Wi-Fi under
      a headless server, and confirm the listener comes back on the new lease. No iMessage is
      sent. Also with Ethernet up, so the return is a `changed`, not a `became_available`.
- [ ] **`recoveryFloor` (30 s) is still a guess.** It also gates a follow: a lease that moves
      within 30 s of an earlier recovery pass waits for the next transition. A flapping link is
      what would show whether that matters, and nothing has produced one.
- [ ] Decide whether restarting a tunnel on a network return is too eager. `cloudflared` and
      `ngrok` reconnect on their own, so a proxy that reports `.failed` briefly during a
      handover would now be restarted underneath its own recovery. It is the right default
      and it is unwatched.

## Signing, notarization and stapling remain unverified

Unchanged since Phase 11, and the last thing standing between the build and a user installing
it. The scripts are written and exercised locally, but a Developer ID certificate and an App
Store Connect key are needed to prove them, and the first real tag is what does that. A
notarization failure is visible only to end users.

## The push token is minted with `cloud-platform`, which is not least privilege

`GoogleScope.serverRuntime` carries `cloud-platform` for the two administrative calls the running
server makes: security-rules remediation and the project lookup. Google's discovery documents
list the narrower `firebase` scope as accepted by every one of those methods (Rules
`projects.releases.get/create/patch`, `projects.rulesets.get/create`; Management v1beta1
`projects.get`), so it can replace `cloud-platform`. What is missing is a run against a live
project, including one on the Realtime Database, before shipping it: a call refused for scope
would surface as `RulesCheckError.permissionDenied`, whose remedy (grant a role) is the wrong one
for a missing scope.

## macOS versions other than the host

The floor is **macOS 14 (Sonoma)**, and the development host runs macOS 27. A pull request's
gate tests on `macos-26` and `macos-15`; the compatibility workflow, run by a release or by
hand, adds `macos-15-intel`, `macos-26-intel`, and Sonoma on a self-hosted runner once
`BB_SONOMA_RUNNER` is set; and the VM kit (`Tools/compat/vm-stage.sh`) runs the same bundles
on 14, 15 and 26. None of that drives Messages: a test passes on a release where the helper
was never injected. Most private-API findings here were measured on the host, and at least
one conclusion drawn that way has already turned out to be backwards. **These need headers or
a real machine per version, not more reasoning.**

- [ ] **`TUVideoDeviceControllerProvider` is the one class the idle-camera work rests on that
      no dump has seen.** The three `AVConference` classes are settled: all three releases
      carry `AVConferencePreview`, `VCCameraPreview` and `AVCamera`, and the two things that
      produced the void-return crash are answered in the headers rather than in a selector
      list — `stopPreview` is `- (void)` on 14.6.1, 15.6.1 and 26.5.2 alike, and
      `+AVConferencePreviewSingleton` is on all three. But `FaceTimeBridge` sends the stop to
      the DELEGATE, not to the preview, and the delegate's class is in no `hosts.conf` group,
      so it has never been dumped anywhere. Add it to the FaceTime group, regenerate all
      three, and read what it actually answers to.
- [ ] **Read `csr_get_active_config` on a Sonoma, a Sequoia and a Tahoe Mac after `csrutil disable`.**
      `SIPConfiguration` reads five bits, and only 27.0.1 has been measured (0x6f). A release whose
      `csrutil disable` leaves one of the five unset would be told to disable the rest of SIP when
      nothing more can be disabled, so this has to read 0x67 or more everywhere.
- [ ] **Find out which protections injection actually needs off.** It takes a boot into Recovery per
      combination, on a Mac that can be taken away from its work. The answer lets the Private API
      pages say which protections matter, instead of recommending all of them.
- [ ] **Find out which releases show FaceTime's "No Video" alert, and what starts it on a real
      Mac.** Only 27.0.1 has been read (`docs/headers/FACETIME.md`, "The No Video alert"). In a
      VM, `strings -a /System/Applications/FaceTime.app/Contents/PlugIns/FaceTimeMacHelper.bundle/Contents/MacOS/FaceTimeMacHelper | grep NO_FRAMES`
      settles the first half. The second needs a Mac it has happened on: which camera it lists,
      and whether the alert still appears now the idle-camera stop waits for the first frame.
- [ ] **Try `TUVideoDeviceControllerDidStartPreview` as the idle camera's rung 1.** It is posted
      on 27.0.1, and `keepPreviewOffWhileInactive` polls because no notification was found. If
      it holds on the other releases, the poll can go.
- [ ] **Re-check every `unavailableOnThisOS` branch per version.** Each was derived from
      Tahoe-only probing, so a branch may be exactly inverted on an older OS. Current sites:
      `shareNickname` (`IMNicknameController`), `setPinned` (falls back to
      `setPinnedConversationIdentifiers:withUpdateReason:`, which is what the reference targets
      and which Tahoe has REMOVED), and FindMy's two modern-session-only calls,
      `refreshFindMyLocation` and `requestFindMyLocationShare`, which report unavailable when
      `fmlSession` is nil: the branch most likely to be hit on an older OS.
- [ ] **ChatKit EXISTS on all three; whether the attachment path works pre-Tahoe is still the
      question.** Both halves of the old pair of bullets are answered by the dumps, and the
      answer is the reassuring one: `docs/headers/*/CKComposition.h` and
      `CKMediaObjectManager.h` are read from
      `/System/iOSSupport/…/ChatKit.framework` — the Catalyst copy Messages actually loads,
      not the native one — and every selector the helper sends it is on 14.6.1, 15.6.1 and
      26.5.2 alike: `mediaObjectWithFileURL:filename:transcoderUserInfo:`,
      `mediaObjectWithSticker:stickerUserInfo:`, `compositionByAppendingMediaObject:`,
      `compositionByAppendingText:` and `compositionWithMSMessage:appExtensionIdentifier:`.
      So the runtime fork this entry feared is not needed for the selectors to RESOLVE. What
      is unmeasured is whether the send goes through on Sonoma, where the IMCore path ChatKit
      replaced is not dead the way it is on Tahoe — which is one of the sends in "Verify the
      version ladders on real hardware" below, not a header question.
- [ ] **Check `IMChat.deleteChatItems:` on older versions.** We moved off the reference's
      `CKChatController.deleteChatItem:` because a headless controller silently deletes nothing
      on Tahoe. `deleteChatItems:` is the model-layer call and is likely older and more stable,
      but that is an assumption.

## Verify the version ladders on real hardware

All thirteen selector ladders are written and none is runtime-tested below macOS 26. They are
verified three ways: every rung resolves against the runtime dump for its release, each
release matches exactly one rung, and every call site was read rather than inferred from
`compare-releases.py`, but that is not the same as a message actually sending.

There is a VM for each: Sonoma 14.6.1 (23G93), Sequoia 15.6.1 (24G90) and Tahoe 26.6.2
(25G83), and all four releases were re-dumped from one `hosts.conf` on 5 November 2026.

- [ ] On Sequoia, exercise the four paths whose fallback that release actually takes: report
      junk, leave Junk, start a FaceTime call, edit a scheduled message. The first three are
      shared with Sonoma, so they cover both.
- [ ] On Sonoma: the above plus send a sticker, revoke a FaceTime link, send a named tapback,
      mute a chat, and send an app balloon (`+_compositionWithShelfPluginPayload:`): the five
      whose Sonoma rung nothing else exercises.

## Link previews (`ddScan`) are measured on macOS 27 and 15

A `ddScan` send is a ChatKit composition and nothing else; the helper runs no data detector and
fetches no preview (`docs/PRIVATE_API_SURFACE.md`, "Link previews"). On 27.0.1 all three shapes
clients send went out with a complete preview: a link alone and words around a link on
`/message/text`, and a link alone on `/message/multipart`. On 15.7.9 ChatKit fetches too, but
after the send rather than before it, and a link alone on `/message/text` twice went out as an
empty URL balloon (the page has the measurement). Both routes run the same helper code for a
single link, so the route is not the explanation; both empty ones were the first link sent
after a quiet spell, which is the hypothesis below.

- [ ] On Sequoia, after twenty minutes with no link sent, send a link alone on
      `/message/multipart` first and then on `/message/text` (`ddscan-probe.sh --cases
      multipart,text` with a link not sent before). If the multipart one comes out empty and
      the text one complete, it is the first send after idle, not the route.
- [ ] Read the two empty rows back later: whether `payload_data` ever filled says whether the
      fetch was slow or never finished.
- [ ] On Sequoia, paste a fresh link into Messages.app's own compose field and send it before
      the preview appears, to see whether Messages itself sends an empty balloon when rushed.
- [ ] Sonoma and Tahoe: run the probe once each.

## One Sonoma question left; two were closed by the 16 September re-dump

The Sonoma VM was restored and re-dumped, which answered both questions that only needed a
class list. What remains needs the VM *running*, not a dump of it.

- [x] ~~**The `IMNickname` avatar accessors on Sonoma.**~~ Closed. `-avatar`, `-imageExists`
      and `-imageFilePath` are all present on 14.6.1; see `docs/headers/macos-14.6.1/`
      `IMNickname.h` and `IMNicknameAvatarImage.h`. The `?` cells are gone from
      `docs/MACOS_COMPATIBILITY.md` §6.
- [x] ~~**The shape of `+[IMTapback tapbackWithAssociatedMessageType:messageSummaryInfo:]`.**~~
      Closed as a *measurement*: it is at `macos-14.6.1/IMTapback.h:21` taking
      `(long long, id)`, and Tahoe carries only the one-argument form. **The ladder is still
      unwritten** — see the reaction-path item below; this entry only means the shape is no
      longer a question.
- [ ] **Whether `-[IMChat setMuteUntilDate:]` on Sonoma writes where Messages reads.**
      `PRIVATE_API_SURFACE.md` §2 measured the `CKDNDList` defaults store on **Tahoe**, and
      that does not transfer. The Sonoma mute path is correct as written; what is unverified
      is whether Messages honors it, and "mute reports success and Messages still notifies"
      is the failure a user would find first.
- [ ] **Ladder the reaction path on Sonoma** instead of falling back to the association
      initializer: the fallback is correct but has coarser part ranges, which is what the
      sender path was introduced to improve. The selector's shape is now known (above), so
      this is code to write and run, not a question to measure.

## Whether muting reaches paired devices on macOS 14 is unmeasured

`IMMutedChatList` arrives in macOS 15 and carries `muteChat:untilDate:syncToPairedDevice:`.
The Sonoma path goes through `-[IMChat setMuteUntilDate:]`, which takes no such argument:
but that does not mean it fails to sync, only that this code cannot steer it. IMCore may
sync it anyway.

It matters because it is the difference between two sentences a user would read very
differently: "muting works" and "muting works but might not reach your iPhone". The
capability catalog deliberately carries neither, because a row there has to be a fact.

- [ ] Measure on a macOS 14 machine with a paired device: mute here, see whether the iPhone
      goes quiet. If it does not sync, add a `PrivateAPICapability` for it; if it does, this
      entry can be deleted.

## The change-detection backup is untested against the idle-FSEvents failure

The Electron server watched `chat.db` through `fs.watch`, which on macOS is FSEvents, and on
some Macs those stop arriving once the disk has been idle: users wrote "pokers" that touch
`chat.db` to wake them. The Swift server watches through kqueue on open descriptors and backs
that up with a `PRAGMA data_version` check every `db_poll_interval` (30 seconds at least),
which needs no file-system event at all, so on paper neither the failure nor the poker applies.
If the watcher does go deaf, three backup passes in a row that find unannounced commits tear it
down and re-arm it, logging "chat.db commits are arriving without file events". Nobody has
watched any of this on a Mac that actually exhibits the failure; the root cause was never
pinned down, and "a different kernel mechanism" is an argument, not a measurement.

- [ ] On a machine known to need a poker, run without one, leave it idle past the point
      where the old server went quiet, and confirm a message arrives within 30 seconds.
- [ ] Watch the log for the re-arm warning. If it appears, the descriptors went stale and
      the self-heal is doing its job; if messages are late and it never appears,
      `data_version` itself stopped moving, which is a different fix.

## Confirm the rung-2 handler is CALLED, not just registered

Registration is proven on macOS 26.5.2: the helper reports `events: "daemon-listener"` and the
server logs it, and `docs/OBSERVATION_LADDER.md` records both a probe run and an injected run
against that release. Delivery is not: an outgoing send does not fire `messageReceived:`, so
confirming it needs an inbound message from another device while the helper is injected.
Done = a `started-typing` event reaching the server when someone types in a chat. If the
handler turns out NOT to be called alongside Messages' own, rung 3 (swizzling
`IMChat._handleIncomingItem:`) is the fallback and `EventObservation` is where it goes.

This is also the run that fills in the rest of the ladder table (`docs/OBSERVATION_LADDER.md`
§ "Still open: needs an exercised run"). The rule it applies: resolve each inbound event to
the highest non-swizzle rung that works. § 3 used to carry a second copy of this ask; one
exercised run answers both, so there is one entry.

## The parity corpus is replayed; six things it still cannot see

`FixtureReplayTests` now mounts the shipping router in-process over the synthetic `chat.db` and
replays every recorded v1 fixture on each build, with
`Tests/CompatibilityTests/Fixtures/replay-baseline.json` as a two-way ratchet. That closed the
worst of this entry: the claim "the compatibility contract is mechanically enforced" is now
true rather than aspirational, and the first run found the envelope swap described below. What
it still does not do:

- [ ] **Nothing compares response HEADERS.** `Sources/BBParity` contains no occurrence of
      `header` outside the provenance sniff: the recorder captures them, the diff ignores them.
      So the "Misc" contract rows are asserted by nothing: wide-open CORS, `?pretty`, the 504
      timeout body, and `Content-Disposition` on file streams. **It has already diverged:** the
      recorded Node responses carry `access-control-allow-methods` on ordinary 200s, and
      `CORSMiddleware` sends that header only on `OPTIONS` while adding an `allow-headers` Node
      does not send. This is also what `RecordedFixture.recordedFrom` leans on to tell a
      Node recording from one of ours, so fixing the CORS divergence and recording the
      provenance explicitly have to happen together; see the entry below.
- [ ] **Record the write paths that touch only the server's own database.** `POST`/`DELETE`
      `/backup/theme` and `/backup/settings`, `POST /webhook` and `DELETE /webhook/:id`,
      `POST /server/alert/read`, `POST /fcm/device`, the four `/message/schedule` routes and the
      six `/contact` writes send nothing to anyone and can be recorded today against a throwaway
      server. `bb-openapi coverage --check` reports the gap and ratchets it.
- [ ] **Record the sends, carefully.** Sends, reactions, edits and group management are unpinned:
      exactly where the helper work lives. Needs a dedicated throwaway conversation and a
      driver that is explicit about what it will send. Note that the replay DENY-LISTS all of
      these (see below), so recording them buys `bb-parity` coverage, not CI coverage.
      `POST /message/attachment` is the one to do first, and it is now known to work: sent
      live on 13 September 2026 through the shipping route (200, `is_sent 1`, `error 0`, the
      attachment row carrying the bytes). What has no FIXTURE is the wire shape.
- [ ] **Capture the socket transcript.** The HTTP half is recorded; the handshake and frame
      sequence are not, and `Fixtures/` has no `socket/` directory yet.
- [ ] **Record an attachment with EXIF.** Every attachment in the corpus is a test PNG, and all
      three carry `metadata: {size, height, width}`, which is exactly what
      `AttachmentMetadataReader` now produces, so this reads as parity. It may not be: the
      reference maps forty-odd `kMDItem…` keys out of `mdls`, so a camera photo Spotlight has
      indexed could also carry `aperture`, `focalLength`, `deviceMake`, `orientation`. One
      recorded photo settles whether that is a gap. If it is, ImageIO's
      `kCGImagePropertyExifDictionary` is the same data without the subprocess, and worth
      weighing against the fact that the EXIF tail is the part most likely to carry something
      personal out of someone's picture.
- [ ] **Re-record after any Node-side change.** The fixture is a snapshot of a server that is
      still being maintained. Worth a note in the release process.

## The recorder does not stamp which server it recorded

Nothing in a fixture file says whether Node or this server answered, so `RecordedFixture`
infers it from a CORS header, which works only because the two happen to differ, and stops
working the moment `CORSMiddleware` is fixed to match. That inference is what
`CorpusProvenanceTests` rests on, and what found that **fifteen v1 routes have no reference
recording at all**: the group-management writes, `chat/:guid/leave`, the participant routes, the
group icon, the FaceTime session routes, the alias change, `POST /webhook`,
`DELETE /webhook/:id`. Diffing those compares this server against a photograph of itself.

- [ ] Have `Tools/conformance-recorder` write `"recordedFrom": "node" | "swift"` into each file,
      backfill the existing corpus from the header sniff, and switch `RecordedFixture` to read
      the field. Then re-record the fifteen against a Node server.

## The replay harness locked the developer's Mac, and only a deny-list stops it

Its first run issued `POST /api/v1/mac/lock` against a real in-process server, on a machine
being used over a remote session, and went on to restart Messages and kick off a service
restart in the same pass. `FixtureReplay.destructiveRoutes` and the replay tiers (`ReplayTier`)
refuse them, and `ReplayDenyListTests` asserts it, but the protection lives in the DRIVER, and
anything else that ever replays this corpus has to remember it exists.

- [ ] Move the refusal somewhere a future harness cannot miss: a flag on `RouteDefinition`
      (`isDestructive`) that the route table declares once, that `FixtureReplay` reads instead
      of keeping its own list, and that `bb-parity`'s corpus can read too. Done = deleting
      `destructiveRoutes` from `FixtureReplay` changes nothing about what runs.

## The corpus scrubber destroyed an epoch timestamp it mistook for a phone number

`get_api_v1_message_count_updated-ad9b67-200.json` records the path
`/api/v1/message/count/updated?after=+15555550100`. `after` is epoch **milliseconds**; the
scrubber's phone-number rule matched the digits and replaced them, so the fixture asks about a
moment in 1970 rather than the one recorded. It replays as a match (the `+` decodes to a space,
and this server reads `after` as JavaScript's `Number()` does, trimming it), so it is no longer
in the replay baseline; but it no longer tests what it was recorded to test.

The adjacent half HAS been fixed: `selftest.mjs` pins that an ISO-8601 timestamp survives
scrubbing in five spellings, inside a larger value, and beside a real phone number that is
still scrubbed. The rule it does not have is the one this fixture needs.

- [ ] Narrow the scrubber so it does not rewrite numeric query values whose parameter is a known
      date field, add that case to `selftest.mjs` beside the timestamp ones, and re-record the
      fixture.

## Input validation: what is left after the sweep

A validation sweep on 13 September 2026 compared every rule in the reference's `validators/`
directory against this server. Six crashes and one v1 break were fixed, five paged routes
that read a negative `limit` as "no limit" were clamped, and a nameless
`DELETE /backup/theme` stopped deleting every theme. `RequestValidation` then landed the
DECLARATIVE half wholesale (31 rule sets over 46 v1 routes, diffed field-for-field against
the reference's own validators), and the BESPOKE half followed: the recurrence rules, the
webhook event allowlist, `contact/query`'s `addresses`, the poll option lists, an
out-of-range `partIndex`, the chat filter's `category`, `?wait=true` on the update install,
and the one-to-one rename. Each carries the reference's own sentence where the reference
refuses the same input.

What is left:

- [ ] **A v2 parameter-parity test exists; a v2 BEHAVIOR one does not.**
      `V2ParameterParityTests` asks whether every input `docs/api/openapi.json` promises on a
      v2 route is NAMED in the handler that serves it, which is the check that would have
      caught every "accepted and ignored" defect in this entry. What it cannot ask is whether
      the value is APPLIED — `category` was named and clamped to `>= 0` for months. The v1
      side has the same limit and answers it with per-behavior suites
      (`MessageCountParityTests`, `MessageFilterSQLTests`); the v2 routes that now validate
      have those, and the rest do not. Worth extending as each v2 route grows a behavior
      worth pinning, not in one pass.
- [ ] **Two v1 send fields are validated and not applied; the owner decides each.** `method`
      on `POST message/attachment` and `message/attachment/chunk`: the reference sends by
      AppleScript unless `method` is `private-api`, and this server uses the Private API
      whenever the helper is connected, so a client forcing AppleScript is not obeyed.
      `attributedBody` on `POST message/text`: the reference hands it to the helper, and this
      server reads it only for its presence. Both are documented as they behave
      (`MessageSendAttachmentInput`, `MessageSendTextInput.attributedBody`); applying either
      changes what a client that sends it gets.

Two things deliberately NOT done. `?role=` falling back to the preferred image on an unknown
value is documented and intended (`StickerHandlers.swift:181-192`), and the `filePath` body on
the send routes is an authenticated arbitrary-file-send that MATCHES the reference; restricting
it is a product decision, not a validation gap.

## Shipping surface with no test at all

Not plan-claimed, just never written. Each is code a user reaches today.

- [ ] **`NtfyProvider`'s wire shape.** The `matches` filter and the push-not-webhook routing
      are covered now (`NtfySubscriptionTests`, `NotificationSinkTests`), while § Verification
      names ntfy explicitly and the deployment matrix makes webhook/ntfy-only one of the four
      configurations. What has nothing on it is what actually reaches the phone: the
      title/tags/priority mapping, the endpoint join and the bearer header.
- [ ] **`HelperEventDecoder`, everything except FaceTime.** The typing branch (which
      tolerates BOTH `started-typing` and `typing` for the same thing) and `aliases-removed`
      (which tolerates a list or a bare string) are exactly the tolerant branches worth
      pinning, and are the ones with nothing on them. The event names are a compatibility
      contract with a binary we do not build.
- [ ] **Log rotation's shift and its cap.** `tail()` is covered (`LogTailBoundsTests`,
      including the bounds that used to trap) and so is clearing a file with rotations beside
      it (`FileSinkFollowTests`). What nothing exercises is the rotation itself: the
      `.2→.3, .1→.2, current→.1` shift, and the 10 MB cap that triggers it
      (`Logging.swift:207`). A sink written past its cap, twice, is the whole test.
- [ ] **Tailscale, end to end on a real tailnet.** `TailscaleTests` covers the arguments,
      the status parsing and the coordinator's pending state, and `MacPortsArchiveTests` the
      listing, signature and install path against a stubbed server. The install itself HAS
      been run for real: `TailscaleLiveInstallTests` (opt in with `BB_LIVE_TOOL_INSTALL=1`)
      fetches the recommended archive from `packages.macports.org`, verifies its signature
      against the shipped MacPorts key, and runs both `tailscaled --version` and the
      `tailscale` companion; passed for 1.104.4 on Apple Silicon on 2026-11-04. The 1.104.4
      pin is unmeasured against the flag floors in `BuiltInTools.tailscale`, which were
      taken on Homebrew's builds of earlier versions. What has NOT been run is the daemon
      signed in: the browser sign-in through the notification's link, an auth-key sign-in,
      `serve` and `funnel` against a tailnet with and without HTTPS certificates enabled,
      and a Funnel request from a phone with no Tailscale app. Those need a person with a
      tailnet at the Mac, and the Intel leg of the live test needs an Intel Mac.

## `Query.parse` is covered where it bit, and nowhere else

`MessageReader.Query.parse` and `ChatInterface.Query.parse` turn a client's request body
into a repository query: `with=` relation expansion, `limit`, `offset`, `sort`. The layer below
is covered hard (`MessageRepositoryTests`) and the layer above is too (`MessageSerializerTests`,
`WireFormatTests`). The translation between them is no longer bare: `PagingBoundsTests` pins
the negative-`limit` clamp on both implementations, `ChatQueryParticipantsTests` pins the
relation default that used to answer participants for a query that did not ask, and
`ChatPageCostTests` pins what `/chat/query` costs. Every one of those exists because it broke.

What has nothing on it is the rest of the translation, and a regression there changes what
every client receives while every unit test stays green.

- [ ] Table-test both `parse` implementations directly for the cases no defect has reached
      yet: each relation name, unknown names, missing keys, and `sort` casing.

## Only one `chat.db` query has its plan asserted

§ Verification asks CI to run `EXPLAIN QUERY PLAN` over every `chat.db` query and fail any that
full-scans `message`. `ReadOnlyDatabase.explainQueryPlan` has two callers, both the change
detector's: the date query asserted on both page shapes against a fixture carrying Apple's
`message_idx_date`, and the arrival query asserted to seek the integer primary key. The second
exists because the obvious way to merge them measured 12.478 ms against 0.005 ms on a real
421,941-row database — a `SCAN` where the seek was. Every other repository query is unasserted,
and that 2,500x is what the assertions are for.
We cannot add indexes to `chat.db`, so a query that misses the ones Apple ships is a defect,
and it is the kind that only hurts on the old hardware § 10 is written for.

- [ ] Enumerate the rest of the repository's SQL and assert each plan the same way. The
      fixture will need whichever of Apple's indexes each query is meant to use.

## The schema-profile matrix is not exercised

Four `SchemaProfile` constructions across the whole suite, three of them fixtures. § 6 and
§ Verification ask for the full read surface across all three profiles, asserting that columns
absent from a profile produce ABSENT fields rather than nulls, including the case that bites
hardest, a table present in Sonoma and gone in Sequoia (`message_processing_task`).

- [ ] Parameterize the serializer and repository tests over the three profiles.

## `AppDatabase` migrations only ever run on an empty database

Every test goes through `inMemory()`, which runs the whole migrator at once, so the
append-only rule the file insists on is never actually exercised: nothing builds a database at
migration N with rows in it and migrates it forward. The Electron `config.db` migration is well
covered; our own upgrade path is not.

- [ ] Build a database at each released migration with representative rows, migrate forward,
      and assert the rows survive.

## `chat.db` is never written: asserted now, on a representative read

`ChatDatabaseSafetyTests` closed the two halves § Verification asked for, one of them in a
stronger form than the ask. A write through the real `ReadOnlyDatabase` comes back
`SQLITE_READONLY` (8) from SQLite itself for an `UPDATE`, a `CREATE TABLE` and a `DELETE`,
which is a better assertion than the compile-failure test this entry used to want: it survives
someone adding a write API. And a read leaves the database, its `-wal` and its `-shm`
unchanged in size and mtime. Which layer delivers the refusal (`configuration.readonly`
versus GRDB's per-block `query_only`) is deliberately NOT pinned, with the measurement in the
file: both satisfy the rule, and asserting one would fail on a GRDB release that changed the
other.

- [ ] The read it runs is representative — tables, columns, two row fetches, a change token —
      not the full read surface § Verification names (every repository method, every poller
      pass, a complete serialization cycle). Widening it is mechanical.

## Two statuses the reference's `ValidStatuses` does not contain

`PayloadTooLarge` sends 413 and `ServiceUnavailable` sends 503; the reference's union is
`200 | 201 | 400 | 401 | 403 | 404 | 500 | 504`. Both are better descriptions than what Node
sends: a body past the limit is the client's constraint to respect, and "a thing this server
needs is not available" is not "this server is broken", and both are, strictly, statuses no
shipped client has ever been given. `GET /fcm/client` was moved back to the reference's 404
because the corpus caught it; the other call sites were not audited.

- [ ] Enumerate what still answers 413 or 503 on a v1 route and decide each. Neither is visible
      to the replay today: no fixture provokes them.

## Contact ids are UUIDs where the reference gives integers: decided, and kept

Examined and closed on the evidence: the client stringifies whatever it gets
(`nativeContactId: (map['id'] ?? displayName).toString()`), never sends the id back, and its
own comment already expects UUIDs from us; and the reference itself returns bare Contacts
UUIDs for address-book contacts (`identifier ?? id` in `mapContacts`), so no client can assume
an integer from these routes. Changing ours would cost a schema change plus a re-download of
every cached avatar on every client, since the filename derives from this id. The replay
baseline carries the decision as `DECIDED` rather than `OPEN`, which is where it should be
read from; the `macos:` prefix is gone from the wire, and `ContactIndex.contact(id:)` resolves
either spelling so an id from `GET /contact` still round-trips to `PUT`, `DELETE` and
`/contact/:id/avatar`.

- [ ] One thing is still unverified against a reference recording: no fixture contains an
      `api`-source contact, so "the reference sends the bare identifier" is what `mapContacts`
      SAYS rather than something the corpus has seen. Record a contact list from a Node server
      with the address book populated.

## Run the guided Firebase setup against real Google, once, start to finish

Everything below the HTTP boundary is exercised by `ProvisioningTests` against a scripted
Google, and that harness is what found three defects in a flow that had never executed. A
scripted Google only ever answers the way the script was written. Three things it cannot tell
us: whether the ordering waits are long enough on a real account (the service-account key takes
minutes to appear), whether `FirebaseProvisioner.requiredServices` is complete on a brand-new
project, and whether Firestore creation now hits the billing wall on every new project rather
than some. Done = a project created end to end and a notification received on a device.

- [ ] **Confirm the `addFirebase` 403 path** while doing it. The reference falls back to walking
      the user through creating the project by hand in the console. This port throws instead.
      If the fallback is still needed it belongs in `FirebaseView` as a guided step.

## The deployment matrix and the soak are unasserted

§ Verification: every phase's integration tests run against socket-only, webhook/ntfy-only,
full FCM, and each of those with and without the Private API. Sink independence is unit-tested
(`EventBusTests`) and that is a narrower claim; specifically missing is the assertion that a
socket-only install starts with **zero warnings**. Separately, `MemoryBudgetTests` covers the
+40 MB query budget and the no-accumulation property, but § 10's "< 60 MB idle, headless,
socket-only" and the 24-hour flat curve need the shipped binary and a soak harness that does
not exist.

- [ ] Make the matrix real, or write down that unit-level coverage is what we accept and why.
- [ ] Build the soak harness. This is the number the whole § 10 tactic list is justified by.

## `CallHistoryRepositoryTests` works around a `#require` crash

`try #require(try await CallHistoryRepository(path:))` segfaults in `initializeWithCopy` inside
the macro expansion: reproducibly, only in a full parallel run, taking the whole test process
and two hundred unfinished tests with it. Awaiting the value into a local and requiring that
is fine. Every site in the file is written that way with a comment on the first; the pattern
elsewhere in the suite does not crash, and why this struct does was not investigated.

- [ ] On the next toolchain, put one site back to the direct form and run the full suite. If
      it passes, restore the others.

## The concurrent-run guard in `FirebaseSetupModel` has no observable consequence

`start(push:_:)` guards on `operation.isRunning` so a second button press cannot begin a concurrent
run. Nothing can currently tell whether it works: `report(rejected:)` assigns the list rather than
appending, so one drop and two concurrent drops both leave exactly one entry, and `activity` ends
`.idle` either way. A test was written for it, passed, and then passed just as happily with the
guard deleted, so it was removed rather than shipped.

- [ ] Give the model something a test can count (a run counter, or make the transcript the
      observable) and then assert the guard. Not urgent: the guard is one line and obviously
      right by reading. What is not acceptable is a test claiming to cover it.

## What Creem answers at the activation limit is unrecorded

`call()` in `Tools/license-worker/worker.js` treats a Creem 403 as a refused license unless
the body names the API key or a permission, because Creem documents the under-scoped-key 403
and not the activation-limit one. A customer at their limit is therefore told the key was not
accepted, with no mention of the limit, and the sniffing is a guess about a body nobody has
seen.

- [ ] Exhaust a test license's activations against `https://test-api.creem.io`, write down the
      status and body, and make `call()` match on that rather than on the absence of the
      credential wording.

---

## Whether FileVault turns off the auto-login an unattended server relies on is unmeasured

An unattended server recovers from a restart only if the Mac logs its user in, because
Messages needs a GUI session. FileVault and automatic login are mutually exclusive, and macOS
26 is reported to turn FileVault on during an upgrade, which would leave an upgraded server
waiting at the login window after its next restart with nothing to say why.

- [ ] On a Mac upgraded to 26 or later, record whether FileVault was switched on and whether
      automatic login survived. If it does not survive, add a startup check that raises an
      alert naming the cause, and a line in `CONTRIBUTING.md`.

# 3. Designed but unbuilt

## Nothing stops the app running translocated

The download is a DMG (the reasons are under "Disk image, not installer package" in
`CONTRIBUTING.md`), so where the app runs from is the user's choice. Launched from the image
or from `~/Downloads` while still quarantined, macOS translocates it: the bundle runs from a
random read-only path that exists for that launch only. Everything the server records about
its own location then points nowhere next time: the launch agent `SMAppService` registers, the
helper library path the injector hands to Messages, the CLI path a launch daemon names. The
Electron build had the same hole and never guarded it. Nothing in `BlueBubblesApp` checks.

- [ ] At launch, before composition, detect a translocated bundle (`Bundle.main.bundleURL`
      under `/private/var/folders/…/AppTranslocation/`, or on a read-only or removable
      volume) and offer to move the app to `/Applications` and relaunch. Refuse to register
      the launch agent or write any self-referential path until the bundle is somewhere
      durable. Test the detection against a URL, not a real launch.

## Subtext: on-device model features, with Tasks and Ask first

Planned in [`docs/SUBTEXT.md`](docs/SUBTEXT.md): a shared model layer (provider interface,
availability gate, privacy gate, episodes, usage and cost), then Tasks (to-dos found in
conversations) and Ask (questions answered over the read tools). Nothing is built. It is not
started because the owner's decisions at the end of that page come first, and the shipping
gate is an evaluation nobody has run. Done looks like: phases 0 to 8 of that page landed, each
with the five checks, the evaluation gate met on this Mac and recorded on the page, and the
`docs/MACOS_COMPATIBILITY.md` row in place.

## New surface to move to v2

`/api/v1` is the Node server's table and nothing else; everything this server added lives under
`/api/v2`. Three things have nowhere to live yet:

- [ ] **`GET /chat/:guid/typing` has no route.** `checkTypingStatus` is implemented in the
      bridge and wired through the client, so it is dead code from a client's point of view.
      Node has only POST and DELETE on `:guid/typing`, so this belongs in `AdditiveRoutes`,
      alongside `chatPinning`, which is there for the same reason.
- [ ] **Permission state has nowhere to go.** § 17 wants it on `GET /server/info`, and the
      compatibility contract forbids adding a field there. An additive
      `GET /api/v2/server/permissions` is exactly what the split is for. Decide and build it,
      or write down that clients do not need it.
- [ ] **Advertise v2 to clients.** Nothing tells a client which versions this server speaks;
      it has to probe. `server/info` cannot carry it (the field set is frozen) so this is
      itself a v2 route, or a header, or both. Worth deciding before any client adopts v2.

## Socket replay stamps `seq` and can never be asked for it

The ring is maintained, `replay=1` is parsed, and a client that asks gets a `seq` on every
frame. What it cannot do is use it: `since` is parsed nowhere: `SocketClientOptions.parse`
reads `EIO`, `replay`, `transport` and `codecs` only, and `SocketServer.replay(since:)`
**has no caller**. The sequence number is already visible on the wire, so a client author could
reasonably build against a reconnect path that does not exist.

The SERVER half is built and tested: `SocketServer.replay(since:)` returns the tail or
`resyncRequired`, and `BroadcastEncodingTests` asserts both against a filled ring. It has no
production caller, because nothing parses the parameter that would reach it.

- [ ] Parse `since` in `SocketClientOptions.parse` beside `replay`, deliver the ring's tail
      before the live stream, and surface `resync-required` to the client. The reachable
      machinery is already there; this is the wire that reaches it.

## Per-device codec negotiation never reaches FCM

§ 4's negotiation table names `POST /api/v1/fcm/device`'s optional `supportedCodecs` /
`publicKey` as how an FCM device declares capability. The handler ignores both, and `PushSink`
resolves `negotiator.resolve(for: .legacy)` unconditionally with a comment saying so. So
`reference-v2` and `sealed-v2` are reachable over the socket and over enrollment and never over
push, which is the target they were designed for, since the whole point is that message
content stops transiting Google.

- [ ] Accept and store the two fields on device registration, and resolve per device in
      `PushSink`. Both codecs are default-off, so this is enabling a switch rather than
      flipping one.

## `aliases-removed` is never emitted, so `imessage-aliases-removed` never reaches a client

`new-findmy-location` reached rung 1 on 2026-11-02 (`Helper/BlueBubblesHelper/FindMyBridge+Observation.swift`
observes IMCore's notifications by name). `aliases-removed` reached no rung: the reference gets
it from a swizzle this helper does not install, so the Swift helper emits nothing and the v1
event is declared, routed and silent.

- [ ] **Measure the rung-1 candidate on removal, then wire it.**
      `__kIMAccountAliasesChangedNotification` IS in IMCore as a string literal (the earlier
      "not exported" finding was the `dlsym` false negative that stalled FindMy for a release),
      and it fires when an alias is added. Unknown: whether it fires on removal, and under
      which userInfo key the removed addresses arrive (the reference reads
      `__kIMAccountAliasesRemovedKey` off the swizzled notification). Settling it means
      removing an alias from a test Apple ID with the observation probe running (step 5 in
      `docs/OBSERVATION_LADDER.md`); never on a daily-driver account. Then:
      `FindMyBridge+Observation` is the shape to copy, an observer by name filtered to the
      iMessage account, emitting `aliases-removed` with the addresses under `WireKey.aliases`,
      which is what `HelperEventDecoder` reads. The translation should also drop an empty
      list rather than announce it, as the reference does.
- [ ] **It still needs a live test before it is wired.** Remove an alias from a TEST Apple ID
      (never a daily-driver account) while the helper logs the notifications it observes, and
      record whether `__kIMAccountAliasesChangedNotification` fires and what its userInfo
      carries. Until then the event is untested work, not a removal: `aliases-removed` and
      `imessage-aliases-removed` stay in the event list, declared and routed, so a client that
      subscribes to them keeps a subscription that is valid.

## FaceTime call status is announced but unmeasured

`FaceTimeBridge+CallStatus.swift` observes `TUCallCenterCallStatusChangedNotification` and
its video sibling inside FaceTime.app and emits `ft-call-status-changed`, which
`PrivateAPIGatedService` maps to `incoming-facetime` or `ft-call-status-changed`. Nothing
about it has met a live call: that the notification fires in an injected FaceTime.app, that
its object is the `TUCall`, and what `endedErrorString` and `endedReasonString` hold are
TelephonyUtilities' convention, not measurements.

- [ ] Measure one incoming call on macOS 27 end to end: the event, its payload, and that an
      answered call is not announced twice.

## Private API: still missing

- [ ] **`deny-nickname`.** Present upstream (`denyHandlesForNicknameSharing:`), absent from
      `BBPrivateAPIContract` entirely. The other two nickname actions are wired; this one was
      missed.

## The client audit that should shape the notification event list

`bluebubbles-app` references **11 of the 31** event types this server emits. The other 20 it
never mentions: not in its action handler's switch, not in the socket listeners, not in the
Android notification path:

    group-icon-changed        group-icon-removed        message-send-error
    server-update             server-update-downloading server-update-installing
    new-server                hello-world
    scheduled-message-{created,updated,deleted,sent,error}
    settings-backup-{created,updated,deleted}
    theme-backup-{created,updated,deleted}

All of them are the reference's events and all reach FCM today, so every one is a wake-up the
official client does nothing with. `message-send-error` is the interesting case: it looks
load-bearing and is not, because the client reads `message.error` off the ordinary
`new-message` / `updated-message` payloads instead.

Deliberately NOT acted on. `FirebaseProvider` and `NtfyProvider` ship with
`EventSubscription.all`, which is exactly today's behavior, so the split changed no delivery.
Narrowing is a behavior change for third-party clients too, and that is a judgment about
whose clients to break, not a refactor.

- [ ] Decide which of the 20 to drop from the default push subscription. The machinery is
      there: give the provider `.only([…])`. Worth checking a third-party client or two first
      (the audit above covers the official app only, and webhooks are unaffected either way
      since they route separately).

## Private API: design follow-ups

- [ ] **Consider routing text-only `sendMultipart` through IMCore.** It goes through ChatKit
      today for uniformity. ChatKit is the larger and less stable surface and text does not need
      it; narrowing the ChatKit dependency to attachments only would reduce the blast radius of
      a ChatKit change.
- [ ] **Decide whether FindMy DEVICE locations should refresh through IMCore too.** Devices come
      off the FindMy app's disk cache, so they are only as fresh as the last time that app ran:
      `open_findmy_on_startup` exists to paper over it. `IMFMFSession` has `activeDevice` and
      `makeThisDeviceActiveDevice` but no device-location read; that lives in FindMy's own
      frameworks, which Messages does not load. Probably a FindMy-hosted helper rather than
      anything the Messages helper can do: recorded as a conclusion rather than rediscovered.

## Plugin/service manifests: what is left

The model is enforced: `Service.manifest` is the single source of truth, `id`, `dependencies`
and `watchedSettings` derive from it, forms render, validation runs at startup, the
connection methods are services in one exclusive category, and every additive service has
an enable switch the registry honors. What remains:

- [ ] **A conflict found during composition cannot alert.** Validation runs before the alert
      center exists, so an exclusive-category conflict is logged and not raised, and nothing
      validates again once the center is up. Either move the center earlier or re-validate
      then.
- [ ] **`.network(hosts:)` is declarative only.** Nothing restricts egress, so it is an honest
      label rather than a control. Real enforcement needs § 12's out-of-process design; until
      then do not describe it to users as a restriction.
- [ ] **No consent flow.** Entitlements are declared and user-facing strings exist
      (`Entitlement.userFacingDescription`, `isSensitive`), but nothing shows them or records a
      grant. Needed before any third-party loading: show the list before enabling, re-prompt
      when an update asks for MORE than was granted, and store the decision.
- [ ] **Uninstall is not implemented**, deliberately: there is nothing to uninstall until
      third-party loading exists. Built-ins can only be disabled.
- [ ] **Third-party loading stays closed.** § 12's out-of-process RPC design is unbuilt and the
      sensitive entitlements are refused to non-built-ins by the validator. That refusal is a
      placeholder for a decision, not the decision itself.

## The MCP server: what is not built or not yet seen working

The service, the route, the tokens, the five read tools, the two sending tools, the app's
token list, setup's step and the `mcp token` commands exist ([`docs/MCP.md`](docs/MCP.md)).
What is outstanding:

- [ ] **Nobody has looked at the app's MCP screens.** The Access Tokens section, the New
      Token sheet, the token shown once and setup's AI assistant step are built from the
      shared components and their models are tested, but none has been opened in a running
      app. Done looks like: each opened once in light and dark, the chat list ticked with a
      real `chat.db` behind it, and VoiceOver read across a token row.
- [ ] **A send's macOS notification has not been seen.** The app posts one for each send's
      alert, and what it says is tested. Whether it appears, with the app in front and
      behind, needs a send made while the app is running: a headless server has no banner.
- [ ] **A token's chat allowlist cannot be changed after it is created.** The app and the
      command line set it at creation. Changing it means revoking the token and minting
      another, which also means reconfiguring the assistant.
- [ ] **Health that says something.** `MCPService.health` is `.running` and nothing more. The
      plan is the token count and when one was last used, reported through
      `HealthChangeReporting` when a token is created, revoked or first used.
- [ ] **Live verification, the rest of it.** Not yet seen against a running server:
      - An assistant choosing a tool by itself. Claude Code's handshake and tool list were
        seen, but no model made a call through it. Cursor and VS Code were not connected.
      - The headers each bundled connection method's program adds, recorded into
        `MCPExposureTests`, so the "this Mac only" check is measured against each tunnel
        rather than reasoned about. It needs each tunnel started, which rewrites the stored
        server address.
      - `send_message` without the Private API, which goes through AppleScript.
- [ ] **A send is not confirmed before it goes.** The protocol leaves confirmation to the
      client. A server-side confirmation is possible in the `2026-07-28` revision, as an
      `input_required` result carrying a form the client's user answers; whether clients
      render one is unchecked.

## MCP over stdio is not offered

The server speaks MCP over HTTP only, and Claude Desktop cannot connect to it directly. That
is from Anthropic's published documentation (read 2026-11-27), not from a run against the app:

- An entry in `claude_desktop_config.json` is a program to launch (`command`, `args`, `env`).
  The documentation for local servers shows no entry that takes a URL.
- A URL is added as a custom connector, and a custom connector is called from Anthropic's
  servers, not from the Mac: the server has to be on public HTTPS on port 443. `localhost`
  and a private address are out of its reach. A custom connector does accept a fixed request
  header, so an access token works for a server published that way without OAuth.

So a Claude Desktop user on the same Mac needs a stdio program in front of the URL. Today that
is `mcp-remote`, which `docs/MCP.md` names. The fix is a small adapter subcommand that reads
JSON-RPC on standard input and forwards each message to the route with the token, so it adds
a transport and no second server. Not checked: Claude Desktop itself launching `mcp-remote`
against this server, which means editing the owner's configuration.

## OAuth 2.1 for MCP clients that connect from the cloud

Not built. It earns its cost only for clients that connect from the cloud (claude.ai and
Claude Desktop custom connectors, ChatGPT), which need the server on public HTTPS on 443: a
tunnel, and Reachable From set to wherever the API is reachable. Every client on this Mac, and
every client that accepts a header, is served by MCP access tokens.

When it is built, the server is its own authorization server:

- Protected-resource and authorization-server metadata, root-mounted. PKCE S256 only, client
  ID metadata documents, the RFC 9207 `iss` parameter on the redirect, and no Dynamic Client
  Registration.
- An authorization page naming the client and the grants it asks for, where the person proves
  they own the server by entering the server password on the server's own page, rate limited
  by the same access controller. A one-time code shown in the app is the alternative for
  someone at the Mac.
- A token endpoint exchanging the code for a one-hour token on an `mcp_client` row and a
  rotating refresh token, both opaque and stored hashed, with the RFC 8707 `resource` recorded
  on the row and checked on every request.
- Fetching a client's metadata document is an outbound request to a URL a stranger chose:
  HTTPS only, public addresses only, a size and time ceiling, and a `.network(hosts:)`
  entitlement on the manifest.

Two things to settle first: a quick Cloudflare tunnel changes its URL and the audience is a
URL, and the authorization endpoints must be HTTPS, which the LAN method is not.

## Auth usage telemetry does not exist

§ Security: "the server records which connected clients authenticate how, so a future decision
about `auth_mode` rests on data rather than guesswork." Nothing records it. Purely
observational, changes nothing a client sees, and it is the evidence the deferred-migration
table would be argued from.

## There is no internal extension seam, and nothing needs one yet

A richer internal event stream with interception hooks was sketched during design and never
built. `EventSink` is the only extension point, and `WebhookSink` and `NotificationSink` go
through it with no special-casing, which is the standing proof it is expressive enough.

- [ ] Only if a concrete consumer appears: a service that must intercept an outgoing message
      before dispatch is the obvious one. Two properties are non-negotiable if it happens: a
      subscriber must not be able to stall the poller, and interception must fail **open** so a
      hook that throws or times out is skipped and the send proceeds.

---

## Tunnel binaries

The four connection methods that wrap someone else's program — ngrok, cloudflared, zrok,
Tailscale — are managed by `BBTooling`: fetched on demand, verified, version-pinned, and, since
the discovery pass, taken from a copy already on the Mac when there is a usable one. Two
descriptor fields carry the version policy and they answer different questions.
`recommended` is the single build we download. `compatible` is the span of builds the code in
`Tunnels.swift`, `TailscaleOptions` and `TailscaleCLI` can actually drive, and it is what
decides whether a pre-existing copy is used. Both are measured against real downloads, never
read off a changelog: a floor fails closed and refuses a copy that works, a ceiling fails open
and adopts one that does not.

What is outstanding:

- [ ] **Port zrok to 2.x, then move its ceiling.** zrok 2 renamed the binary to `zrok2` and
      removed `zrok share reserved`, which `ZrokOptions.arguments` invokes; the recommendation
      is therefore pinned at 1.1.11 and `compatible` stops below 2.0.0, so a 2.x copy already
      on a Mac is found, named and refused. The port replaces `reserve` with
      `create`/`share public -n`. Done looks like: the new command set behind the same
      `ZrokEnvironment` surface, the pin and the ceiling moved together, and
      `BuiltInToolTests.zrokExcludesTheBreakingMajor` rewritten rather than deleted, since its
      job is to make raising that ceiling a deliberate act.
- [ ] **zrok's floor is the oldest version anyone CHECKED, not the oldest that works.** 1.1.11
      is where the subcommands and flags were confirmed present in help output. Lowering it is
      a measurement — fetch older releases, run them — and would let more existing installs be
      used.
- [ ] **cloudflared's floor, 2022.6.1, is the oldest release tested**, not a boundary anyone
      found: every flag this server emits is accepted from there through the current build.
      Nothing is claimed about older releases except that nobody ran them. Worth knowing when
      revisiting: `--protocol` is absent from `tunnel --help` on every build including the one
      we ship, so this has to be measured by trying the flag, with a deliberately invalid flag
      as a control.
- [ ] **ngrok's ceiling is a policy, not a measurement.** `<4.0.0` excludes a major nobody has
      run; there is no ngrok 4. It is the only tool whose source cannot address a version, so
      nothing else stands between an unseen major and a tunnel that will not start.
- [ ] **Keep the pins from going stale.** A stale `recommended` does not break an install — the
      resolver falls back to the current release and says so on the page — but it quietly hands
      users an untested build, which is what the pin exists to prevent. Bumping one means
      re-reading the digests off a real download. Tailscale is at 1.102.3 with 1.102.4
      published.
- [ ] **Nothing has yet adopted a copy on a real machine end to end.** The scan, the range
      checks and the refusals are covered by tests using the shipped descriptors, and a live
      run has only ever been exercised on a Mac with none of the four installed, where the
      correct answer is to find nothing. `brew install cloudflared` and a headless start is the
      check.

## A self-hosted organization tier was explored and is not planned

A second product on the same license machinery: a team inbox served by this app, with
employee accounts, entirely on the customer's Mac and with no service of ours holding their
data. What was settled: one application rather than an orchestrator beside it; an
organization license as a signed file with an annual expiry, verified offline, priced per line
per year with unlimited users on that line, because the contract rather than the code is what
binds an organization; and the existing scopes and token auth (`Scope`, `TokenAuthService`)
as the start of its authorization. What is not: one Mac is one Apple ID is one number, and
macOS logs only one user in automatically, so more lines need a VM per number. Whether
Messages and the Private API work in a macOS guest is untested, and that gates the VM
approach entirely; if they do not, a second Mac is the answer.

- [ ] Nothing, unless the tier is taken up. Then: measure Messages and the Private API in a
      guest first.

# 4. Private API features verified from the sender's side only

## Reply threading has only been measured on macOS 26

`IMThreads` resolves a reply's `threadIdentifier` from the target part the way the
Objective-C helper has since Big Sur (`IMCreateThreadIdentifierForMessagePartChatItem`, or
the part's existing thread). Verified on 26.5.2 only; the shipping helper's four years on
Big Sur through Ventura are the evidence for the older releases.

- [ ] On a macOS 14 or 15 machine, send one reply through `/message/text` with the Private
      API and confirm `thread_originator_guid` is set. Done = one row.

## Text formatting: what the first pass left out

`textFormatting` on `/message/text` and per part on `/message/multipart` sends the four
styles and the eight menu effects (`.claude/docs/api.md` § Text formatting). Verified on
26.5.2 from the sender's side.

- [ ] Nobody has watched an effect play on a receiving device. The attribute and number
      match what iOS-sent rows carry, so it should, but "should" is the word.
- [ ] The read side reports the raw attribute keys and the effect NUMBER. A v2 read could
      add a decoded `formatting` array using `TextEffect(attributeValue:)`; v1 is frozen.
- [ ] The Flutter client neither renders nor sends these yet.

## Emoji reactions: what the first pass left out

`reaction: emoji` on `/message/react` sends through `IMTapbackSender` (`docs/PRIVATE_API_SURFACE.md`
§ Tapbacks). Verified on 26.5.2 from the sender's side.

- [ ] Nothing has looked at an emoji reaction on a receiving device.
- [ ] The read side reports `associatedMessageType: "2006"` (the reference's numeric
      fallback) plus our `associatedMessageEmoji`. A v2 read could spell the type `emoji`;
      v1 stays as it is.
- [ ] The Flutter client neither renders nor sends emoji reactions.
- [ ] Sticker tapbacks are built (`tapback: true` on the sticker route). Ours carry the
      placed-sticker geometry in `sticker_user_info` where Apple's carry almost none;
      harmless so far, but if one renders oddly on another device that is the difference.

## Stickers: what the first pass left out

`POST /api/v2/message/sticker` (additive, Private API) places a sticker on a message part
through the chain Messages itself runs; `docs/PRIVATE_API_SURFACE.md` § Stickers has the
selectors and the disassembly they came from. Sent twice from this Mac on 2 September 2026
to a test address; both rows landed with `associated_message_type 1000`, `is_sticker 1`,
the full `sticker_user_info`, `is_delivered 1`. What was verified is the SENDER's side.

- [ ] Look at one on a receiving device. chat.db here says the geometry, attribution and
      association are what an incoming iOS sticker carries, but the balloon has not been seen
      drawn. One difference is known: the sent `sticker_user_info` carries
      `stickerEffectType = -1` (what a bare `IMSticker` reports) where iOS-sent stickers omit
      the key. If the receiving device draws it wrong, `setStickerEffectType:0` on the
      `IMSticker` is the first thing to try.
- [ ] `stickerEffectType`, and animated stickers. `mediaObjectWithSticker:` picks
      `CKAnimatedStickerMediaObject` for an animated file and an `animatedImageCacheURL`
      travels with the transfer; nothing here sets either. A GIF/APNG sticker has not been
      tried.
- [ ] Emoji stickers (`associatedMessageType` 1001, `IMEmojiSticker`) are a different object
      and are not built. Sticker TAPBACKS are — `IMStickerTapback` through
      `IMTapbackSender`, gated to macOS 15 because that is where the class arrives (measured
      on all three releases) — so what is left of this bullet is the emoji form alone.
- [ ] **Find out how Messages actually draws a placed sticker.** We serve the five numbers
      as `stickerPlacement`, but nobody has lined them up against what Messages shows on
      screen. Three things are open: what `yScalar` is measured from (it's often above 1 on a
      one-line message), whether `scale` sizes the sticker's width or its longer side, and
      which way a positive `rotation` turns. To settle it, place a few stickers from an iPhone
      at known corners and angles, read the rows back, and write the answer into
      `docs/STICKER_LIBRARY.md` under "Where a received sticker sits". While you're there,
      check whether `spv` changes any of it: we've seen 0, 1 and 2.
- [ ] Work out the three `sticker_user_info` keys nobody can explain: `shash` (sixteen hex
      digits, but a hash of what?), `sir` (a boolean) and `sai` (always 0 so far). None of
      them is served and no client has asked. If one turns out to matter for drawing, it goes
      in the key table in `docs/STICKER_LIBRARY.md`.
- [ ] Repositioning: `-[IMChat repositionSticker:associatedChatItem:]` exists. Not built.
- [ ] The fallback reaction path still passes the bare message GUID and `(partIndex, 1)`.
      Sonoma reaches it not for want of `IMTapbackSender` — that class IS on 14.6.1, and
      `IMTapbacks.canBuild(_:)` exists because keying on it broke every reaction there — but
      because Apple narrowed `+[IMTapback tapbackWithAssociatedMessageType:]` to the
      two-argument forms on 14. Closing it is the Sonoma reaction ladder in § 2.
- [ ] Record a fixture. The route sits in `docs/api/uncovered-routes.txt` because the
      conformance recorder runs against the Node server, which has no sticker route.
- [ ] An `NSException` raised inside an IMCore call surfaces as
      `PrivateAPIError.unavailableOnThisOS` (via `IMCoreLookupError.raised`), so a bad
      argument read as "requires a newer macOS" during this work. The two are different
      things to a user. Worth a distinct case.
- [ ] Client side: nothing in the Flutter app sends a sticker yet. It needs a sticker
      picker/drag target that knows the balloon's width to fill `parentPreviewWidth` and
      the scalars.
- [ ] **A sticker can be added to recents but not to the saved drawer.** The only write
      `_STKMessagesObjCStoreFacade` exposes is a donation to recents; creating a saved
      sticker is a Stickers-extension UI flow. Worth another look at whether `stickersd` has
      an XPC interface that takes one, since "save this to my stickers" is the thing a user
      would actually ask for. See `docs/STICKER_LIBRARY.md` § 2.

## Send Later and polls: what is left

Send Later schedules through Apple (`docs/PRIVATE_API_SURFACE.md` § Send Later). Polls are
built, sent and render on this Mac ([`docs/POLLS.md`](docs/POLLS.md)). Both have been
checked from the sending side only.

- [ ] **Polls: look at one on someone else's phone.** We've created and voted on polls from
      here, and both render on this Mac. Neither row got a delivery receipt within two
      minutes, where a text gets one in seconds. That may just be how app messages report.
      One look on a phone settles it.
- [ ] Polls: try a titled poll and a multi-select one. Every poll we've seen has an empty
      title and one vote per person. If Messages can make either, capture what the JSON
      looks like.
- [ ] Polls: find out whether the `ai` icon matters. Every poll carries about 4 KB of
      app-icon JPEG. Does the receiving device need it, or does it fall back to the installed
      extension's icon?
- [ ] Polls: editing an option's text isn't built, only adding one. The JSON allows it
      (`canBeEdited`), and it would be the same type-2 re-send that adding uses
      (`docs/POLLS.md` § 6).
- [ ] **Send Later: watch one actually arrive.** Every test so far canceled the message or
      sent it early, so nobody has seen one go out at its scheduled time. The mechanism is
      Apple's and should work, but we haven't watched it.
- [ ] Send Later: find out what state a delivered scheduled message ends in.
      `GET /api/v2/message/send-later` lists rows with `schedule_state` 1 or 2, the only
      values we've seen on pending rows. If a delivered message ever shows up in that list,
      the filter is the place to look.
- [ ] Send Later: try it on macOS 15. The routes treat 15 as the floor because that's where
      `scheduleType` appeared, but nobody has run it there.
- [ ] Send Later doesn't cover attachments or multipart: only `sendMessage` carries
      `scheduledFor`. The same composition trick should work on `sendMultipart`.
- [ ] We don't ask IMChat's `_supportsSendLater` or `_supportsPolls` before trying. An SMS
      chat, which can't schedule, fails at ChatKit's `canSend` instead of being refused up
      front with a clear error.

## Game Pigeon: what is left

Reading, sending and playing all work: two games were played end to end with a phone
(`docs/GAME_PIGEON.md` § 6). What's left is mostly what the other end sees.

- [ ] **Look at a linked turn on a phone.** Since later turns started naming the first one's
      session, nobody has checked what the phone draws for them. The rows match a phone's
      own. Play one game through a client that sends `sessionId` on every move.
- [ ] **Find out whether a recipient ever sees our image.** An 8 Ball invite with an image
      was delivered, and the phone drew Game Pigeon's own board instead. A genuine image (an
      Archery target, from a phone) does show on the sender's side, so it's not clear
      whether the recipient's app ever draws one, or only in some games or layouts. Until
      then, the doc tells clients not to promise it.
- [ ] Send `build` and `avatar2`. Every genuine payload has them and we send neither. They
      aren't needed to play, but a short field set is what triggers the "update to the latest
      version" message, and these are the last two common fields we don't fill. First we
      need to know what a valid `build` looks like.
- [ ] Give clients the server's own `sender`. A client needs it to fill `player2` on an
      invite, and before its first game it has no way to get it. A read-only field somewhere
      like server info would fix that without modeling any game.
- [ ] Say on a read whether a balloon was live. `AppMessagePayload.hasLiveLayout` knows,
      but neither `GET app/:guid` nor `appPayload` carries it.
- [ ] Try the image send on Sonoma, Sequoia and Tahoe. `CKBrowserItemPayload` hasn't been
      dumped on those, and `LiveAppMessageSendTests` hasn't run green there. It's the check
      to run first on each release.
- [ ] Our archive leaves out the `ai` app-icon blob that Apple's carry.
- [ ] Some games send attachments alongside the payload, and nothing reads them.

---

# 5. UI parity and cleanup

## Home page

The old Home was the connect-a-client page; the new one is a status grid.

- [ ] **Server URL with a copy button, and the QR code.** The QR code does not exist anywhere
      in the Swift app, and pairing by hand-typing an ngrok URL into a phone is the worst
      version of setup. `GuidesView` shows the address with a Copy button, but nobody looks
      there first.
- [ ] **The insecure-connection warning.** Old Home warned, at length, when the address was
      plain HTTP.
- [ ] **Computer ID.** Present in `/server/info`, shown nowhere.

## Actions the old UI had and the new one does not

- [ ] **Restart controls.** `AppModel.restart()` has exactly one caller, the `.restartServer`
      alert action. The old Debug & Logs page offered *Restart Services*, *Full Restart* and
      *Restart via Terminal*; the new UI has only Start/Stop, so recovering from a wedged
      service means quitting the app.
- [ ] **Contacts: Add Contact, Import VCF, Clear Local Contacts.** The new page can only refresh
      from the Address Book. `ContactDialog` (first/last/display name, addresses) has no
      counterpart, and `POST /contact/import/vcf` exists server-side.
- [ ] **Logs: Open Log Location, Open App Location, Copy Binary Path, Clear Logs, Show Messages
      App Logs.** The new page has level, filter, follow and copy.
- [ ] **Attachment cache info and clear.** Old `AttachmentCacheBox` showed attachment count and
      cache size in MB with a clear button. `AttachmentConversion` sweeps on a budget now; the
      readout and the button are UI only.
- [ ] **Danger Zone.** Old `ResetSettings` offered *Reset Tutorial* and *Reset App* (wipe all
      configuration and restart). Per-service "Reset to Defaults" and the onboarding reset
      exist; a whole-app reset does not.

## Other app gaps

- [ ] **Alert actions are only reachable from the bell.** The remedy renders where the problem
      is reported, which is the § 17 requirement, but macOS notification banners carry no
      actions, so an alert raised while the app is in the background still needs the user to
      open the app and find it. `UNNotificationAction`s mapping to the same `AlertAction`
      cases would close it.
- [ ] **`GuidesView` follows the server's phase and nothing else.** It re-reads when the
      server starts or stops (`.task(id: model.phase.isRunning)`), which is the case
      `ScreenReloadPolicyTests` enforces. What still goes stale under a watching user is
      everything that moves WITHOUT a phase change: a tunnel reconnecting, the helper
      attaching, contacts finishing an index. Drive those from the same observation the Home
      page uses.
- [ ] **The dock badge counts unread ALERTS, not messages.** The Electron server badged a
      notification count that meant roughly the same thing, but this is worth a decision rather
      than an assumption.

## Deliberate relocations, not gaps

The standalone Notifications page (now the toolbar bell); the Permissions and Security pages
(now settings tabs); ngrok/zrok settings pages (now manifest-driven Integrations pages).

---

# 6. Housekeeping

## Localization, if it is ever wanted

Not a goal: the decision is
[Localization is not a goal](.claude/docs/decisions/architecture.md#localization-is-not-a-goal-2026-11-28).
This entry is what adopting it later would take, so nobody starts it blind.

- [ ] **A String Catalog for the app.** A `Localizable.xcstrings` in the app's resources,
      a default localization in `Package.swift`, and every person-facing string turned into a
      key. Most of the app's wording lives in `Sources/BlueBubblesAppCore/Policy/` as Swift
      string values rather than in views, so the work is concentrated there, and the policy
      tests that assert those sentences would assert keys or the English rendering instead.
- [ ] **Rewrite the sentences built from fragments.** A sentence assembled from clauses, or a
      plural chosen in code (`Counting`), cannot be translated piece by piece: each becomes one
      whole-sentence key with format arguments and a plural variation.
- [ ] **Decide the server's text separately.** Alerts, error `body` sentences and
      `DiagnosticText` reach clients through the API, so localizing them is a wire question,
      not an app one; the v1 envelope's wording stays English either way.

## `@unchecked Sendable` not re-audited, and the helper's statics

Five `nonisolated(unsafe)` statics remain: `ResumeOnce` and `AttachmentStaging` in the
helper side, each written once at load before any listener exists and saying so, plus
`SecretStore`'s `entitlementIsMissing` latch (two, guarded and commented) and
`MessagesScripts.serviceCache`. 36 `@unchecked Sendable` conformances remain in
`Sources`+`Helper`, six more than at the last sweep; the ones touched in the lock pass carry a precise comment, the rest were
not re-read. Done looks like: each `@unchecked` names the invariant that makes it safe, or
becomes an `OSAllocatedUnfairLock`, and the three server statics are re-read on purpose.

## Behavior still living in the composition root

`BBBuiltIns` took the service declarations out of `BlueBubblesServerCore/Composition`, and the
listener (`BBHTTPServer`), the metrics sampler (`BBMetrics`), recurrence
(`ScheduleInterface.nextOccurrence`), event hydration (`EventHydrator`) and helper-event
translation (`HelperEventTranslator`) have gone to the modules that own their concern. Two
things there are still behavior rather than wiring:

- [ ] `TLSProvisioning`: certificate lookup, adoption and self-signed renewal. Not beside
      `CertificateStore`: `BBCertificates` is a leaf the listener links, and provisioning
      raises alerts and reads scoped settings. `BBSystem` reaches both (through
      `BBServiceKit`) and can link `BBCertificates`; what it still imports from above
      `BBSystem` is `BBInterfaces` and `BBBuiltIns`, and the move starts by removing those.

- [ ] Two connection methods still decide in `Services/Proxy/`. ngrok, LAN, dynamic DNS and
      Tailscale read their fields and hand `BBProxy` an options value; `ZrokMethod` also
      reserves, reuses and forgets a share (`reservedShareToken`, `forgetReservedShare`), and
      `CloudflareMethod` writes the named tunnel's config file (`generatedConfigFile`). Both
      belong beside their providers in `BBProxy`, with the method reading settings and handing
      the result over.

`ServerAddressAnnouncer` is owned by `ServerLifecycle` and stays.

## Consolidations the maintainability audit found and this pass left

Each is the same logic written twice, found by the October audit, and deferred because
merging it is a refactor with no defect behind it today. None is wrong now; each is a place
two copies can drift.

- [ ] One JSON-file store for the small state files (`ToolStore`, the FaceTime links file),
      each with its own read, write-aside and atomic replace.
- [ ] The remaining `AsyncStream` fan-outs onto `Broadcaster` (BBCore), each still keeping its
      own continuation dictionary: `ServiceRegistry`, `ToolManager`, `PrivateAPIRuntime`,
      `SocketTransport`, `LicenseRuntime`, `Permissions`, `NetworkPathObserver` and
      `ServerMetrics`. Each needs its backlog policy decided, not defaulted: `.latest` for
      a snapshot, `.coalescing` for a change, `.newest` for a record that cannot merge.
- [ ] One `ServiceHealth.classification` for the six readers that decide whether a state is
      a problem (`ServiceStatusSummary`, `ServiceHealthObservation`, `BackgroundActivity`,
      `APIReachability`, `HomeDashboard`); `ServiceHealth.Reason` and its `isRoutine` replaced
      the reason strings they matched, and the readers still disagree on `.inactive` and
      `.stopped`.

## `_STKStickerObjCFacade` resolves on no release

A `class` line in `hosts.conf` that is absent on 14.6.1, 15.6.1 and 26.5.2 alike. Surfaced by
a load-failure audit: every other `Stickers` class dumped on all three, so the framework
loaded and this absence is real rather than an artifact.

- [ ] Either chase where it went with
      `probe.sh --host "Messages stickers" classes Sticker`, or delete the line.

## Small tasks

- [ ] **A test asserting every setting with a `presentation:` has a READER.** The existing
      `RenderableSettingsTests` catches the adjacent mistake: a presented setting missing from
      `renderable`. It cannot be a grep from inside the test process, but a build-time script
      over `Sources/` wired into CI is the same shape as the coverage check that already exists.
- [ ] **Say what an ad-hoc re-sign does to the Keychain, in `Tools/dev-bundle.sh`'s header.**
      It explains the TCC consequence and not the Keychain one: the login-Keychain ACL on
      `app.bluebubbles.server / password` is granted to a specific code identity, a rebuild
      changes that identity, and the read then fails on an item that is perfectly intact. The
      auth path names the Keychain distinctly now ("The server password could not be read from
      the Keychain", as against "No server password is configured"), so it is no longer silent
      — but the script is where somebody hits it.
- [ ] **Test group 481** ("Renamed By Swift Helper", `any;+;bcb9a1843dfc4b65bb47ce50afec8d32`)
      is left in the user's Messages with the user departed from it. Delete when convenient.
