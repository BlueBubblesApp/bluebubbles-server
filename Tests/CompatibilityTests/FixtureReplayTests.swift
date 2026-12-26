//  FixtureReplayTests
//  The corpus, replayed. This is the test `CompatibilityContractTests` said it was.
//
//  Its header opened with "Replays fixtures recorded from the running Node server against the
//  Swift server" and nothing in the suite did: one test counted the files, one scanned them
//  for personal data, and one unit-tested the diff against hand-built dictionaries. No test
//  fed a recorded request into this server. So "the compatibility contract is mechanically
//  enforced" meant "it was enforced once, by hand, on one Mac, in August".
//
//  What this can and cannot assert
//  -------------------------------
//  The fixtures were recorded against a real Mac holding real conversations. This runs
//  against a synthetic `chat.db` with three chats in it, so no count, GUID, address or body
//  text can agree, and comparing them would bury the findings under a wall of noise.
//
//  So the comparison is `.shape`: which keys exist, what type each one is, and the literal
//  strings that ARE the contract (`status`, `message`, `error.type`). That is the whole of
//  what a client parses before it looks at anyone's data, and every divergence found so far
//  has lived in it: the envelope's `message` and `error.message` being the wrong way round
//  on every error response, `POST /contact` answering with an object where the reference
//  answers with an array, three routes adding a `data` key the reference does not send.
//
//  Value-level parity needs two servers over one database, which is `bb-parity` and a Mac.
//  This is what can run on every commit, and running on every commit is the property that
//  was missing.
//
//  The baseline
//  ------------
//  Some fixtures cannot match here and are not bugs: the recorded chat does not exist in the
//  synthetic database, the helper is not connected, the reference reached iCloud. Those are
//  listed in `Fixtures/replay-baseline.json` with a reason each, and the list is a RATCHET:
//  a fixture that starts matching must be removed from it, or this suite fails. A baseline
//  that only ever grows is a suppression list; one that cannot grow silently is a to-do list.

import BBParity
import BBTestSupport
import Foundation
import Testing

@Suite("Fixture replay", .serialized)
struct FixtureReplayTests {

  @Test("The recorded corpus replays against this server")
  func replayCorpus() async throws {
    let ceiling = try ReplayTierSelection.ceiling()
    let results = try await Self.replay()
    let baseline = try Self.baseline()

    // PRINTED, every run, because the one thing a tiered suite must never do is cover less
    // than the reader believes. A run at the default ceiling and a run at `stub` both say
    // "4 tests passed", and without this line they are indistinguishable in a log.
    let aboveTier = results.filter { $0.skipped == .aboveTier }.count
    print(
      """

      fixture replay: \(ReplayTier.environmentKey)=\(ceiling.name)
        compared \(results.filter { $0.skipped == nil && $0.error == nil }.count) \
      of \(results.count) v1 fixtures
        \(aboveTier) withheld by the tier\
      \(aboveTier > 0 ? " (raise it with \(ReplayTier.environmentKey)=\(ReplayTier.privateAPIDouble.name))" : "")
        \(results.filter { $0.skipped == .destructive }.count) never replayed: they act on this Mac

      """)

    // A fixture whose REQUEST threw never reaches a comparison, so without these two the
    // suite's assertions run over an empty set and pass vacuously. Proved by pointing the
    // replay at a dead port: every fixture was refused, and this test went green in 75
    // milliseconds, taking the staleness check below with it, which then approved all
    // thirty-one baseline entries for fixtures it had not replayed.
    //
    // A transport error is a HARNESS failure, not a contract finding, which is exactly why
    // it must be loud: it means this suite stopped measuring the thing it exists to measure.
    let errored = results.filter { $0.skipped == nil && $0.error != nil }
    #expect(
      errored.isEmpty,
      """
      \(errored.count) fixture(s) could not be replayed at all. The harness is broken, not \
      the contract.

      \(errored.map { "\($0.fixture): \(String(describing: $0.error))" }.joined(separator: "\n"))
      """
    )

    let compared = results.filter { $0.skipped == nil && $0.error == nil }
    // The floor, in the shape `LogRedactionPolicyTests` uses. Measured: 117 v1 fixtures, 56
    // skipped by `FixtureReplay` (44 destructive, 7 self-recorded, 2 binary, 2 lossy, 1
    // non-JSON), 61 compared. Held a little below that so recording a fixture for a
    // destructive route does not fail the build, and far enough above zero that a corpus
    // that stopped loading, a server that stopped starting, or a filter that stopped
    // matching cannot pass as agreement.
    #expect(
      compared.count >= 55,
      """
      only \(compared.count) of \(results.count) fixtures were actually compared. \
      Something upstream stopped feeding this suite; it is not measuring the contract.
      """
    )

    let failing = compared.filter { !$0.isMatch }

    // A fixture that is failing and is not accounted for. This is the regression case, and
    // the report is printed in full because a name alone is not enough to act on.
    let unexpected = failing.filter { baseline[$0.fixture] == nil }
    #expect(
      unexpected.isEmpty,
      """
      \(unexpected.count) fixture(s) diverge from the reference and are not in the baseline.

      \(results.report())
      """
    )

    // A fixture that is passing and is still listed. Left alone, the baseline becomes a
    // suppression list nobody prunes, which is how a corpus stops being a contract.
    let stale = compared.filter { $0.isMatch && baseline[$0.fixture] != nil }
    let names = stale.map(\.fixture).sorted().joined(separator: ", ")
    #expect(
      stale.isEmpty,
      "these now match and must be removed from replay-baseline.json: \(names)"
    )
  }

  /// Nothing in the baseline may be a fixture that no longer exists.
  ///
  /// A stale entry silences a fixture that was renamed or re-recorded, and it does it
  /// invisibly: the suppression outlives the thing it was suppressing.
  @Test("Every baseline entry names a fixture that exists")
  func baselineHasNoGhosts() throws {
    let names = Set(
      try RecordedFixture.loadAll(from: FixtureCorpusTests.corpusRoot).map(\.name)
    )
    let ghosts = try Self.baseline().keys.filter { !names.contains($0) }.sorted()
    #expect(ghosts.isEmpty, "baselined fixtures that no longer exist: \(ghosts)")
  }

  // MARK: - Harness

  private static func replay() async throws -> [ReplayResult] {
    let fixtures = try RecordedFixture.loadAll(from: FixtureCorpusTests.corpusRoot)
    // THROWS on a tier that is unrecognized or not built, rather than falling back. A run
    // that quietly dropped to the default would report a pass over routes it never
    // replayed, which is the failure this ladder exists to prevent.
    let ceiling = try ReplayTierSelection.ceiling()
    return try await ReplayServer.run(
      succeeding: ReplayTierSelection.succeedingOperations(at: ceiling)
    ) { server in
      try await server.seedRecordedEntities()

      let replay = FixtureReplay(
        baseURL: server.baseURL, password: server.password, mode: .shape,
        ceiling: ceiling,
        routes: ReplayTierSelection.routeReach
      )
      return await replay.run(fixtures.filter(\.isV1).map(Self.pointedAtSomethingThatExists))
    }
  }

  /// Entities from the recording Mac, swapped for ones the synthetic database has.
  ///
  /// A recorded `GET /message/<guid>` names a message that exists on the Mac it was recorded
  /// on and nowhere else, so the replay answered 404 against the reference's 200 and the diff
  /// compared two error envelopes. The ENTITY shape — the whole reason that fixture is in the
  /// corpus — went unchecked, and six fixtures sat in the baseline saying so.
  ///
  /// The substitution is sound because the shape does not depend on which row was found; see
  /// `RecordedFixture.asking(about:)`. The identifiers below are read out of
  /// `ChatDBFixtures/chat-sonoma.db`, which is what `ReplayServer` mounts, and
  /// `substitutionsStillResolve` fails if one of them stops existing — otherwise a
  /// regenerated fixture database would quietly put these routes back to comparing 404s.
  ///
  /// An app.db-backed entity is here only when `ReplayServer.seedRecordedEntities` creates
  /// the row it names. `backup/*` and `contact/:id` are not yet, and are in the baseline.
  static let liveEntities: [String: String] = [
    "get_api_v1_message_:id-5baa61-200.json":
      "/api/v1/message/11111111-0000-0000-0000-000000000001",
    "get_api_v1_message_:id-0002fc-200.json":
      "/api/v1/message/11111111-0000-0000-0000-000000000002",
    // The seeded schedule is row 1 of a fresh `app.db`; the recording Mac's was row 4.
    // `ReplayServer.seedRecordedEntities` creates it, and the guard below fails if it stops
    // resolving.
    "get_api_v1_message_schedule_:id-5baa61-200.json": "/api/v1/message/schedule/1",
    "get_api_v1_chat_any;+;bcb9a1843dfc4b65bb47ce50afec8d32-5baa61-200.json":
      "/api/v1/chat/iMessage;+;chat000000000000000001",
    "get_api_v1_chat_any;-;person@example.com-5baa61-200-macos27.json":
      "/api/v1/chat/iMessage;-;+12025550143",
    "get_api_v1_chat_any;-;person@example.com_message-b7cb7c-200-macos27.json":
      "/api/v1/chat/iMessage;-;+12025550143/message",
    "get_api_v1_chat_any;-;person@example.com_message-0612ef-200.json":
      "/api/v1/chat/iMessage;-;+12025550143/message",
    // The seeded webhook is row 1; the recording's was row 2. The replay runs in name order,
    // so this deletes it before `get_api_v1_webhook`, whose recording is an empty list.
    "delete_api_v1_webhook_:id-5baa61-200.json": "/api/v1/webhook/1",
    "get_api_v1_attachment_at_0_0A23AC44-5B9E-46F8-B494-B4630F309644-5baa61-200.json":
      "/api/v1/attachment/22222222-0000-0000-0000-000000000001",
    // Only reachable at `BB_PARITY_TIER=stub`; at the default tier it is skipped before a
    // path is used and this is inert. It addresses its chat in the PATH, which is why it can
    // be pointed somewhere real at all — the reaction fixture names its target in the BODY,
    // which this mechanism does not rewrite, and is baselined instead.
    "put_api_v1_chat_any;+;49d0b618798a414c9a74291223a99b6e-5baa61-200.json":
      "/api/v1/chat/iMessage;+;chat000000000000000001",
  ]

  static func pointedAtSomethingThatExists(_ fixture: RecordedFixture) -> RecordedFixture {
    guard let path = liveEntities[fixture.name] else { return fixture }
    return fixture.asking(about: path)
  }

  @Test("Every substituted identifier still exists in the fixture database")
  func substitutionsStillResolve() async throws {
    // The substitutions are only sound while the rows are there. A regenerated fixture
    // database that dropped one would send these back to comparing 404 envelopes, silently,
    // which is the state this was written to get out of.
    try await ReplayServer.run { server in
      // Seeded first: one of the substitutions names a row `seedRecordedEntities` creates.
      try await server.seedRecordedEntities()

      for (name, path) in Self.liveEntities.sorted(by: { $0.key < $1.key }) {
        // A deletion is probed by deleting: a webhook has no route that reads one alone, and
        // on this throwaway server a 200 says the row was there.
        let method = name.hasPrefix("delete_") ? "DELETE" : "GET"
        let status = try await server.status(of: method, path)
        #expect(
          status == 200,
          "\(name): the substituted entity \(path) answered \(status); it is no longer in the fixture database"
        )
      }
    }
  }

  /// Fixture name to the reason it cannot match here.
  static func baseline() throws -> [String: String] {
    let url = Repository.url("Tests/CompatibilityTests/Fixtures/replay-baseline.json")
    let data = try Data(contentsOf: url)
    guard
      let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let entries = root["entries"] as? [String: String]
    else {
      throw CocoaError(.propertyListReadCorrupt)
    }
    return entries
  }
}

/// Which of the reference's v1 routes the corpus can actually hold to account.
///
/// A recorded fixture is only a contract if the REFERENCE recorded it. Thirteen of the
/// reference's ninety-eight v1 routes have no fixture except one this server produced:
/// diffing those compares the candidate against a photograph of the candidate, which cannot
/// fail and proves nothing. Nothing in the suite could see that, because nothing decoded a
/// fixture: `FixtureCorpusTests` counts files and greps them for email addresses.
///
/// The recording source is the file's own `recordedFrom`, which the recorder writes from its
/// required `--from`; see `RecordedFixture.recordedFrom`.
@Suite("Corpus provenance")
struct CorpusProvenanceTests {

  /// v2 is ours, so a v2 fixture recorded from this server is correct and expected. This is
  /// only about v1, where a reference exists to be recorded.
  @Test("The self-recorded v1 fixtures are the known set, and it does not grow")
  func selfRecordedV1IsPinned() throws {
    let fixtures = try RecordedFixture.loadAll(from: FixtureCorpusTests.corpusRoot)
    let selfRecorded = Set(
      fixtures.filter { $0.isV1 && $0.recordedFrom == .swift }.map(\.name)
    )

    let added = selfRecorded.subtracting(Self.knownSelfRecorded).sorted()
    #expect(
      added.isEmpty,
      """
      These v1 fixtures were recorded from THIS server, not the reference, so they pin \
      nothing. Re-record them against a Node server, or add them here with a reason: \
      \(added)
      """
    )

    let cleared = Self.knownSelfRecorded.subtracting(selfRecorded).sorted()
    #expect(cleared.isEmpty, "re-recorded against the reference; remove from the list: \(cleared)")
  }

  /// The v1 fixtures this server recorded.
  ///
  /// Most are the thirteen routes whose only recording is this server's. Every one is a
  /// Private-API-backed write (group management, leave, participants, the group icon, the
  /// FaceTime session routes, the alias change), which is exactly the surface a recording run
  /// against a real Mac is most reluctant to exercise, and exactly the surface where the
  /// helper work is happening. They need the reference's helper, a throwaway conversation
  /// and a deliberate recording session.
  ///
  /// The rest are kept beside a reference recording of the same route, because schema
  /// inference takes the union of every 200 and these carry what the reference's do not: the
  /// address-book contacts (UUID ids, birthdays, nicknames) and a chat as macOS 26 wrote it.
  static let knownSelfRecorded: Set<String> = [
    "delete_api_v1_chat_any;+;621276cd60bf47129edc6273b6bf76c2-5baa61-200.json",
    "delete_api_v1_chat_any;+;bcb9a1843dfc4b65bb47ce50afec8d32_:id-5baa61-200.json",
    "delete_api_v1_chat_any;+;bcb9a1843dfc4b65bb47ce50afec8d32_icon-5baa61-200.json",
    "delete_api_v1_chat_any;+;bcb9a1843dfc4b65bb47ce50afec8d32_participant-5baa61-200.json",
    "get_api_v1_chat_any;-;person@example.com-5baa61-200.json",
    "get_api_v1_chat_any;-;person@example.com_message-b7cb7c-200.json",
    "get_api_v1_contact-5baa61-200.json",
    "get_api_v1_fcm_client-5baa61-200.json",
    "get_api_v1_handle_person@example.com_focus-5baa61-200.json",
    "post_api_v1_chat_any;+;621276cd60bf47129edc6273b6bf76c2_leave-5baa61-500.json",
    "post_api_v1_chat_any;+;bcb9a1843dfc4b65bb47ce50afec8d32_icon-5baa61-200.json",
    "post_api_v1_chat_any;+;bcb9a1843dfc4b65bb47ce50afec8d32_leave-5baa61-200.json",
    "post_api_v1_chat_any;+;bcb9a1843dfc4b65bb47ce50afec8d32_participant-5baa61-200.json",
    "post_api_v1_chat_any;+;bcb9a1843dfc4b65bb47ce50afec8d32_participant_add-5baa61-200.json",
    "post_api_v1_chat_any;+;bcb9a1843dfc4b65bb47ce50afec8d32_participant_add-5baa61-500.json",
    "post_api_v1_chat_any;+;bcb9a1843dfc4b65bb47ce50afec8d32_participant_remove-5baa61-200.json",
    "post_api_v1_facetime_answer_:id-5baa61-500.json",
    "post_api_v1_facetime_leave_:id-5baa61-201.json",
    "post_api_v1_facetime_session-5baa61-200.json",
    "post_api_v1_icloud_account_alias-5baa61-200.json",
    "post_api_v1_icloud_account_alias-5baa61-400.json",
  ]
}
