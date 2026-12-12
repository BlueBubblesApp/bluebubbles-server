//  AppContextWiringTests
//  The late-binding points, asserted.
//
//  `AppContext` cannot take everything through its initializer: the HTTP handlers close over
//  the context, so building them first would require the context first. That knot is real.
//  What was not real was needing SIX separate places to untie it, none of them checked by
//  anything, and two of those six turned out never to be called at all:
//
//    - `contactsIngestor` was an optional, defaulted parameter on the Private API
//      publication. Nothing passed it, so `ContactRefresher.refresh` ran with nil for the
//      life of every process and answered "contact access has not been granted to this
//      server" on servers where it plainly had been.
//    - `updateInstaller` had a public setter with no callers and no conforming type, so
//      `server.installUpdate` always refused, while blaming headless operation, which it
//      could not know.
//
//  Both were invisible to the compiler and unreachable by a test, because there was no way to
//  build an `AppContext`. `AppContextFixture` is that way, and these are the assertions it
//  makes possible.

import BBBuiltIns
import BBContacts
import BBHTTPAPI
import BBPrivateAPIContract
import BBServiceKit
import BBTestSupport
import Foundation
import Logging
import Testing

@testable import BBInterfaces
@testable import BlueBubblesServerCore

@Suite("App context wiring")
struct AppContextWiringTests {

  // MARK: - Construction

  /// A context that skipped `finishWiring` looks healthy and fails obscurely later: no
  /// service resolves and no restart happens.
  @Test("A freshly built context reports itself unwired")
  func startsUnwired() async throws {
    let context = try await AppContextFixture.make()
    #expect(context.isWired == false)
    #expect(context.lifecycle == nil)
  }

  /// One call closes the cycle: the registry and the lifecycle it drives arrive together.
  @Test("finishWiring closes the cycle in a single call")
  func wiringIsOneCall() async throws {
    let context = try await AppContextFixture.make()
    let registry = ServiceRegistry<AppContext>(host: context)

    context.finishWiring(registry: registry)

    #expect(context.isWired)
    #expect(context.lifecycle != nil)
    #expect(context.control.callsBeforeWiring.isEmpty)
  }

  // MARK: - Calls before wiring

  /// REGRESSION. Every forward to the registry and the lifecycle was an optional chain, so
  /// `requestFullRestart` on a container nobody had wired was answered and did nothing, and
  /// nothing said so. It still answers (the caller is a request that must not crash), but it
  /// is recorded and logged as an error.
  @Test("A call before wiring is recorded rather than dropped in silence")
  func unwiredCallsAreRecorded() async throws {
    let context = try await AppContextFixture.make()

    await context.requestFullRestart()
    await context.serviceHealthDidChange(BuiltInManifests.ID.http)
    #expect(await context.serviceRecovery().isEmpty)

    #expect(
      context.control.callsBeforeWiring == [
        "requestFullRestart", "serviceHealthDidChange", "serviceRecovery",
      ])
  }

  /// The error-level line is the half a person reads: a support log shows the call that
  /// reached an unwired server by name.
  @Test("A call before wiring is logged at error level, naming the call")
  func unwiredCallsAreLoggedAsErrors() async throws {
    let lines = CapturedLog()
    let control = ServiceControl(logger: Logger(label: "test") { _ in lines })

    await control.restartPush()

    let logged = lines.entries
    #expect(logged.count == 1)
    #expect(logged.first?.level == .error)
    #expect(logged.first?.call == "restartPush")
  }

  /// A registry that has gone is a server being torn down, which is ordinary: a late health
  /// report answers nothing and is not counted as a wiring bug.
  @Test("A call after the registry is released is not a wiring error")
  func releasedRegistryIsNotAWiringError() async throws {
    let context = try await AppContextFixture.make()
    do {
      let registry = ServiceRegistry<AppContext>(host: context)
      context.finishWiring(registry: registry)
    }
    #expect(await context.control.serviceHealth().isEmpty)
    #expect(context.control.callsBeforeWiring.isEmpty)
  }

  // MARK: - The Private API pair

  /// The connection and the process control are published together and withdrawn together.
  ///
  /// As four separate calls they drift: put the two clears either side of `runtime.stop()`
  /// and for the length of that await the runtime is already gone while the client is still
  /// published, so `isHelperConnected` answers for a helper being torn down.
  @Test("Publishing and withdrawing the Private API moves both halves together")
  func privateAPIPairIsAtomic() async throws {
    let context = try await AppContextFixture.make()
    #expect(await context.privateAPIRuntime == nil)
    #expect(await context.isHelperConnected == false)

    await context.publish(
      PrivateAPIPublication(
        client: FailingPrivateAPI(), runtime: nil,
        enabledHelpers: [HelperHost.messages, HelperHost.faceTime]),
      at: .privateAPI)
    // The client is published even with no runtime: that is the injection-managed case,
    // where the helper connects to a Messages the server did not launch.
    #expect(await context.privateAPIClient() != nil)

    await context.withdraw(RuntimeKey<PrivateAPIPublication>.privateAPI)
    #expect(await context.privateAPIClient() == nil)
    #expect(await context.privateAPIRuntime == nil)
    #expect(await context.isHelperConnected == false)
  }

  // MARK: - The cache the published state feeds

  /// REGRESSION GUARD, for a bug that has not happened. `interfaces()` caches, and what it
  /// caches holds whatever the Private API was when it was built. An interface built before
  /// the helper connected holds nil and would go on reporting the Private API as unavailable
  /// for the life of the process: a working helper that looks broken.
  ///
  /// The invalidation is a `didSet` on the one value every site that changes the published
  /// state writes, rather than a line written by hand at each site, so a new field cannot
  /// forget it. This asserts the behavior that arrangement exists to guarantee.
  @Test("Interfaces built before the Private API arrives are rebuilt after it does")
  func publishingRebuildsTheInterfaces() async throws {
    let context = try await AppContextFixture.make(withMessageAccess: true)

    let before = try #require(await context.interfaces())
    #expect(await before.sender.availableBackend() == .appleScript)

    await context.publish(
      PrivateAPIPublication(
        client: FailingPrivateAPI(), runtime: nil,
        enabledHelpers: [HelperHost.messages, HelperHost.faceTime]),
      at: .privateAPI)

    let after = try #require(await context.interfaces())
    #expect(await after.sender.availableBackend() == .privateAPI)
  }

  /// And back, so a helper going away is equally visible. Withdrawing without invalidating
  /// would leave every interface holding a client whose transport has stopped.
  @Test("Withdrawing the Private API rebuilds them again")
  func withdrawingRebuildsTheInterfaces() async throws {
    let context = try await AppContextFixture.make(withMessageAccess: true)
    await context.publish(
      PrivateAPIPublication(
        client: FailingPrivateAPI(), runtime: nil,
        enabledHelpers: [HelperHost.messages, HelperHost.faceTime]),
      at: .privateAPI)
    _ = await context.interfaces()

    await context.withdraw(RuntimeKey<PrivateAPIPublication>.privateAPI)

    let after = try #require(await context.interfaces())
    #expect(await after.sender.availableBackend() == .appleScript)
  }

  /// The same property for the other published slot, and the one whose absence actually
  /// shipped: `contact/refresh` refused on every server because the ingestor was never
  /// published. The one contact interface is built before the Contacts service publishes,
  /// and asks for the ingestor per call, so a publication after it exists has to reach it,
  /// on a server with no message access as on one with it.
  @Test("Publishing the contacts ingestor reaches the contact interface already built")
  func publishingIngestorReachesTheContactInterface() async throws {
    let context = try await AppContextFixture.make()
    #expect(await context.interfaces() == nil, "the fixture was meant to have no chat.db")

    let contacts = context.contactInterface
    await #expect(throws: InterfaceError.self) { _ = try await contacts.refresher.refresh() }

    await context.publish(ContactsIngestor(index: context.contacts), at: .contactsIngestor)

    // Reaches the ingestor. It may still fail for its own reason (a test process has no
    // Contacts access) but not with the refusal for a service that never started.
    do {
      _ = try await contacts.refresher.refresh()
    } catch let error as InterfaceError {
      #expect(error != ContactsServiceUnavailable.error)
    } catch {
      // Any other error means it got past the nil check, which is what is being asserted.
    }
  }

  // MARK: - The two that were never called

  /// REGRESSION. `contact/refresh` (the API route and the app's "Refresh from Address
  /// Book" button) refused on every server, because the ingestor was never published.
  /// `ContactInterface` throws `.unavailable` when it holds nil, which is what every user
  /// saw regardless of their actual Contacts permission.
  @Test("The contacts ingestor is nil until something publishes it")
  func contactsIngestorMustBePublished() async throws {
    let context = try await AppContextFixture.make()
    #expect(await context.publications.value(.contactsIngestor) == nil)

    await context.publish(ContactsIngestor(index: context.contacts), at: .contactsIngestor)

    #expect(await context.publications.value(.contactsIngestor) != nil)
  }

  /// The only conforming type is the app's `SparkleUpdater`, supplied by `AppModel.start`
  /// and only on a build that carries a signing key. The server composed on its own, which
  /// is this fixture and every headless install, has nothing to relaunch and stays nil, so
  /// `POST /server/update/install` refuses there rather than pretending.
  @Test("The server on its own wires no update installer")
  func noUpdateInstallerIsWired() async throws {
    let context = try await AppContextFixture.make()
    #expect(await context.updateInstaller == nil)
  }

}

/// Every line logged through it, with the `call` metadata the service control writes.
private final class CapturedLog: LogHandler, @unchecked Sendable {
  struct Entry {
    let level: Logger.Level
    let call: String?
  }
  private let lock = NSLock()
  private var stored: [Entry] = []
  var entries: [Entry] { lock.withLock { stored } }

  var metadata: Logger.Metadata = [:]
  var logLevel: Logger.Level = .trace
  subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { metadata[key] }
    set { metadata[key] = newValue }
  }

  func log(event: LogEvent) {
    let call = event.metadata?["call"].map { "\($0)" }
    lock.withLock { stored.append(Entry(level: event.level, call: call)) }
  }
}
