//  ContextCollaboratorTests
//  The two pieces of state `AppContext` hands to collaborators, and the rules they carry.

import BBContacts
import BBCore
import BBDiagnostics
import BBEvents
import BBPrivateAPIContract
import BBSerialization
import BBTestSupport
import Foundation
import Logging
import Testing

@testable import BlueBubblesServerCore

@Suite("Client activity tracker")
struct ClientActivityTrackerTests {

  @Test("Records the latest moment")
  func recordsLatest() {
    let tracker = ClientActivityTracker()
    #expect(tracker.last == nil)
    let first = Date(timeIntervalSince1970: 1_000)
    tracker.note(at: first)
    #expect(tracker.last == first)
  }

  @Test("Forwards at most once a minute, not once a request")
  func forwardsOncePerMinute() async throws {
    let tracker = ClientActivityTracker()
    let counter = Counter()
    tracker.setForwarder { await counter.increment() }

    let start = Date(timeIntervalSince1970: 10_000)
    tracker.note(at: start)
    tracker.note(at: start.addingTimeInterval(10))
    tracker.note(at: start.addingTimeInterval(59))
    tracker.note(at: start.addingTimeInterval(61))

    // The forwarder runs in a task of its own, so its count is waited for.
    try await waitUntil("two forwards") { await counter.value >= 2 }
    #expect(await counter.value == 2)
  }

  @Test("Nothing is forwarded once push has gone")
  func noForwarderAfterWithdrawal() async throws {
    let tracker = ClientActivityTracker()
    let counter = Counter()
    tracker.setForwarder { await counter.increment() }
    tracker.setForwarder(nil)
    tracker.note()
    try await Task.sleep(for: .milliseconds(20))
    #expect(await counter.value == 0)
  }

  private actor Counter {
    var value = 0
    func increment() { value += 1 }
  }
}

@Suite("Server address announcer")
struct ServerAddressAnnouncerTests {

  /// Records every ATTEMPT, not every success, and can be told to fail the first few.
  ///
  /// The distinction is the whole point of the retry tests: a spy that only recorded what it
  /// accepted could not tell "published once" from "published on the fourth try", which is
  /// exactly the difference being asserted.
  private actor Published {
    private var failuresRemaining: Int
    var addresses: [String] = []

    init(failuresRemaining: Int = 0) {
      self.failuresRemaining = failuresRemaining
    }

    func record(_ address: String) -> Bool {
      addresses.append(address)
      guard failuresRemaining > 0 else { return true }
      failuresRemaining -= 1
      return false
    }
  }

  /// Fast enough to run, and still ordered, so "the schedule steps up" is exercised rather
  /// than collapsed to a single interval.
  private static let fastSchedule: [Duration] = [.milliseconds(1), .milliseconds(2)]

  @Test("Announces once per change, as a bare string, and publishes the same address")
  func announcesOnChange() async {
    let bus = EventBus()
    let sink = RecordingSink(id: .socket, projection: .full)
    await bus.register(sink)
    let published = Published()
    let announcer = ServerAddressAnnouncer(events: bus, logger: Logger(label: "test"))

    #expect(await announcer.announce(" https://a.example ") { await published.record($0) })
    // The same address again, in any whitespace, is not a change.
    #expect(await !announcer.announce("https://a.example\n") { await published.record($0) })
    #expect(await announcer.announce("https://b.example") { await published.record($0) })
    await bus.settle()

    #expect(await sink.payloads == [.string("https://a.example"), .string("https://b.example")])
    #expect(await published.addresses == ["https://a.example", "https://b.example"])
  }

  @Test("An empty address is not an announcement")
  func ignoresEmpty() async {
    let announcer = ServerAddressAnnouncer(events: EventBus(), logger: Logger(label: "test"))
    let published = Published()
    #expect(await !announcer.announce("   ") { await published.record($0) })
    #expect(await published.addresses.isEmpty)
  }

  @Test("A failed publish is retried until it lands")
  func retriesUntilPublished() async {
    // The defect this covers: the address was recorded as announced BEFORE the write was
    // attempted, and a failed write was logged and dropped. One three-second blip during a
    // tunnel's URL rotation stranded every client that was asleep until the next restart.
    let published = Published(failuresRemaining: 2)
    let announcer = ServerAddressAnnouncer(
      events: EventBus(),
      retrySchedule: Self.fastSchedule,
      steadyRetryInterval: .milliseconds(2),
      logger: Logger(label: "test"))

    #expect(await announcer.announce("https://a.example") { await published.record($0) })
    await announcer.settle()

    // Three attempts for one address: the original and two retries, the last of which stuck.
    #expect(
      await published.addresses == [
        "https://a.example", "https://a.example", "https://a.example",
      ])
  }

  @Test("Retrying outlasts the stepped schedule and keeps going at the steady interval")
  func retriesPastTheSchedule() async {
    // Four failures against a two-entry schedule, so the fifth attempt can only have been
    // made on the steady interval. Without that tail the retry would stop after the last
    // scheduled delay, which is the same permanent-outage bug one step further out.
    let published = Published(failuresRemaining: 4)
    let announcer = ServerAddressAnnouncer(
      events: EventBus(),
      retrySchedule: Self.fastSchedule,
      steadyRetryInterval: .milliseconds(1),
      logger: Logger(label: "test"))

    #expect(await announcer.announce("https://a.example") { await published.record($0) })
    await announcer.settle()

    #expect(await published.addresses.count == 5)
  }

  @Test("A newer address supersedes a retry still chasing the old one")
  func newerAddressSupersedesRetry() async {
    // A tunnel that rotates twice while the network is down must not leave a task writing the
    // address from two rotations ago on top of the current one.
    let published = Published(failuresRemaining: 1)
    let announcer = ServerAddressAnnouncer(
      events: EventBus(),
      retrySchedule: [.milliseconds(80)],
      steadyRetryInterval: .milliseconds(80),
      logger: Logger(label: "test"))

    #expect(await announcer.announce("https://old.example") { await published.record($0) })
    // Arrives while the first retry is still asleep.
    #expect(await announcer.announce("https://new.example") { await published.record($0) })
    await announcer.settle()

    // The old address was attempted once and never again; the new one succeeded outright.
    #expect(
      await published.addresses == ["https://old.example", "https://new.example"])
  }

  @Test("Immediate publish of a newer address withdraws an alert raised for an earlier one")
  func immediatePublishWithdrawsEarlierAlert() async throws {
    let alerts = AlertCenter()
    let published = Published(failuresRemaining: 100)
    let announcer = ServerAddressAnnouncer(
      events: EventBus(),
      alerts: alerts,
      retrySchedule: [.milliseconds(1), .milliseconds(1), .milliseconds(1)],
      steadyRetryInterval: .milliseconds(5),
      logger: Logger(label: "test"))

    #expect(await announcer.announce("https://failing.example") { await published.record($0) })
    try await waitUntil("the unpublished address alert") {
      await alerts.all().contains { $0.dedupeKey == AlertKey.serverAddressUnpublished }
    }

    #expect(await announcer.announce("https://working.example") { _ in true })
    #expect(
      await alerts.all().contains { $0.dedupeKey == AlertKey.serverAddressUnpublished } == false,
      "an immediate publish after an earlier failure must dismiss the stale alert")
    await announcer.stop()
  }
}

/// `AppContext` holds and does not act: every stored member is a `let`. That is checked by
/// the compiler, not by this test, because the container is a `Sendable` final class, and a
/// stored `var` on one does not compile. What this holds is the declaration that makes the
/// compiler check it: an `actor` would accept a `var`, and `@unchecked Sendable` would stop
/// the compiler looking.
@Suite("AppContext member shapes")
struct AppContextMemberShapeTests {

  @Test("The container is a checked Sendable class, so a stored var cannot compile")
  func containerIsACheckedSendableClass() throws {
    let source = try Repository.read("Sources/BlueBubblesServerCore/Composition/AppContext.swift")
    #expect(source.contains("package final class AppContext: Sendable {"))
    #expect(!source.contains("@unchecked"))
    #expect(!source.contains("actor AppContext"))
  }
}

/// The cached interfaces are rebuilt by a write to a key they were built from, and only that.
///
/// Both halves matter. A write to a key the bundle read that did NOT rebuild it is the silent
/// failure the cache has always had to avoid: interfaces built before the helper connected
/// report the Private API as unavailable for the life of the process. A write to a key it
/// never read that DID rebuild it costs every client's next request a rebuild of every
/// interface whenever an unrelated service restarts.
@Suite("Runtime publications")
struct RuntimePublicationsTests {

  /// A reindex hook that does nothing, for a key the bundle never reads.
  private struct IdleReindexer: MessageReindexing {
    func reindex(rowIDs: [Int64]) async {}
  }

  @Test("A write to a key the interfaces never read leaves them cached")
  func unreadKeyDoesNotRebuild() async throws {
    let publications = try await AppContextFixture.make(withMessageAccess: true).publications
    _ = try #require(await publications.interfaces())
    #expect(await publications.interfaceBuilds == 1)

    await publications.publish(IdleReindexer(), at: .messageReindexer)
    await publications.withdraw(RuntimeKey<any MessageReindexing>.messageReindexer)
    _ = try #require(await publications.interfaces())

    #expect(await publications.interfaceBuilds == 1, "an unread key rebuilt the interfaces")
  }

  @Test("A write to a key the interfaces read rebuilds them")
  func readKeyRebuilds() async throws {
    let context = try await AppContextFixture.make(withMessageAccess: true)
    let publications = context.publications
    _ = try #require(await publications.interfaces())

    await publications.publish(
      PrivateAPIPublication(
        client: FailingPrivateAPI(), runtime: nil, enabledHelpers: [HelperHost.messages]),
      at: .privateAPI)
    _ = try #require(await publications.interfaces())

    #expect(await publications.interfaceBuilds == 2, "a read key left the interfaces stale")
  }

  /// The contacts ingestor is read by the one contact interface, per call, and not by the
  /// message bundle, so publishing it has no reason to rebuild every message interface.
  @Test("Publishing the contacts ingestor leaves the message interfaces as they were")
  func contactsIngestorIsNotAnInput() async throws {
    let context = try await AppContextFixture.make(withMessageAccess: true)
    let publications = context.publications
    _ = try #require(await publications.interfaces())

    await publications.publish(ContactsIngestor(index: context.contacts), at: .contactsIngestor)
    _ = try #require(await publications.interfaces())

    #expect(await publications.interfaceBuilds == 1, "an unread key rebuilt the interfaces")
  }

  @Test("A value is read back under its own key and type")
  func valuesAreKeyed() async throws {
    let context = try await AppContextFixture.make()
    let publications = context.publications
    #expect(await publications.value(.contactsIngestor) == nil)
    await publications.publish(ContactsIngestor(index: context.contacts), at: .contactsIngestor)
    #expect(await publications.value(.contactsIngestor) != nil)
    #expect(await publications.value(.messageReindexer) == nil, "keys share a slot")
    await publications.withdraw(RuntimeKey<ContactsIngestor>.contactsIngestor)
    #expect(await publications.value(.contactsIngestor) == nil)
  }
}
