//  CoreHandlers
//  `ping` and `server/info`: the two routes a client calls before anything else.
//
//  Every other controller is registered by the group for its role. The composition root
//  refuses to start while any route in the table has no controller (`RunningServer.start`),
//  so a route added to the table without one fails at launch rather than answering.

import BBCore
import BBHTTPAPI
import BBInterfaces
import BBSerialization
import BBSettings
import Foundation

package enum CoreHandlers {

  /// The macOS marketing version, `major.minor.patch`.
  ///
  /// Built from `operatingSystemVersion`, which is the structured form, rather than parsed
  /// out of the display string: the display string is localized and its shape is not
  /// contractual.
  static var osVersion: String {
    let version = ProcessInfo.processInfo.operatingSystemVersion
    return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
  }

  package static func register(
    into registry: inout HandlerRegistry,
    context: some ServerStatusProviding & SettingsProviding
  ) {
    registry.register(.generalPing) { _ in .data(.string("pong")) }
    registry.register(.serverInfo) { _ in try await serverInfo(context: context) }
  }

  /// `GET /api/v1/server/info`.
  ///
  /// The capability report clients use to decide what to offer. `ServerInfoResponse` is
  /// Node's field set exactly; two things are merged on top, each declared to the parity
  /// diff, which reports an addition just as it reports a missing key. The server's own
  /// identification (`ServerVersion.identification`), always. The codec advertisement, only
  /// when a non-legacy codec is enabled.
  private static func serverInfo(
    context: some ServerStatusProviding & SettingsProviding
  ) async throws -> RouteResult {
    let system = await context.systemInfo.snapshot()

    let response = ServerInfoResponse(
      computerIdentifier: system.computerIdentifier,
      // "26.5.2": the version and nothing else.
      //
      // `operatingSystemVersionString` is a HUMAN-READABLE string:
      // "Version 26.5.2 (Build 25F84)". Apple's own documentation says it is not
      // appropriate for parsing, and the reference sends a bare version from
      // `macos-version`. A client comparing this against a minimum, or splitting it on
      // ".", gets nonsense from the long form.
      //
      // Found by RUNNING the server and reading the response, not by the parity harness:
      // `os_version` is in its volatile-field allowlist, which type-checks a value
      // without comparing it. Two strings both being strings is all that was asserted.
      osVersion: Self.osVersion,
      // The v1 feature level, NOT this build's version; see `ServerVersion.advertised`,
      // which carries the whole reason.
      serverVersion: ServerVersion.advertised,
      // Reported, not hardcoded: clients hide reactions, edit and unsend on the strength
      // of this field.
      privateAPIEnabled: await context.settings.get(Settings.enablePrivateAPI),
      proxyService: await context.connectionMethodName(),
      helperConnected: await context.isHelperConnected,
      icloudAccount: system.icloudAccount,
      iMessageAccount: system.iMessageAccount,
      timeSync: system.timeSync,
      localIPv4: system.localIPv4,
      localIPv6: system.localIPv6
    )

    // Node's fields, then this server's identification, then the codec advertisement,
    // which a default server leaves empty.
    var fields = response.fields()
    for (key, value) in ServerVersion.identification {
      fields[key] = value
    }
    for (key, value) in context.codecs.advertisement.fields() {
      fields[key] = value
    }
    return .data(.object(fields))
  }
}

package enum ServerVersion {
  /// THIS BUILD's version (`AppVersion.current`), and the update path's: `UpdateChecker`
  /// compares it against the appcast to decide whether a release is newer. It is
  /// deliberately NOT what `GET /server/info` reports; see `advertised`.
  package static var current: String { AppVersion.current }

  /// What `GET /server/info` reports, and the ONLY place it is used.
  ///
  /// **Clients treat `server_version` as a feature level, not an identity.** The app turns it
  /// into `serverVersionCode = major * 100 + minor * 21 + patch` and gates fourteen features
  /// on thresholds of that number: 148 for edit and unsend, 205 for
  /// scheduled messages, 226 for row-id incremental sync and group management, 268 for
  /// creating a group chat. Reporting this server's own `0.1.1` yields **22**, below every
  /// one of them, so a client talking to a server that implements all of it is told it can
  /// use none of it: no edit or unsend, no scheduled messages, no handle sync, no group
  /// management, and the slowest of the three incremental-sync algorithms. `2.0.0` is no
  /// cure: it scores **200**, because a minor weighs 21, and still loses everything from
  /// scheduled messages (205) up. This server's own version goes out as
  /// `server_build_version` instead; see `identification`.
  ///
  /// So this reports the v1 FEATURE LEVEL: the version of the Electron server whose
  /// behavior this one implements, which is the question the field is actually asked.
  /// `1.9.9` is that server's current release and scores 298, clearing every gate.
  ///
  /// Two things this deliberately is not. It is not `current`, so the updater still compares
  /// real build versions against the appcast and a released 2.0.1 still supersedes 2.0.0.
  /// And it is not a lie a user sees: the app's own title bar and the About window read the
  /// bundle version, and this string only ever reaches a client deciding what to offer.
  ///
  /// Raising it is a deliberate act: it says this server implements everything the named
  /// Electron release does. `ServerVersionAdvertisementTests` holds it against the gate
  /// table so a future feature gate above 298 fails the build rather than shipping dark.
  static let advertised = "1.9.9"

  /// What this server adds to `GET /server/info` so a client can tell it apart from the
  /// Electron server without reading anything into `server_version`, which is a feature
  /// level and has to stay one (see `advertised`).
  ///
  /// - `api_versions`: the API versions this server serves, `[1, 2]` today, from
  ///   `RouteTable.latestVersion`. The question a client asks before calling a v2 route; the
  ///   Electron server sends no such key, so its absence answers "v1 only".
  /// - `server_build_version`: this build's own version (`current`), for a client to show
  ///   and a support thread to quote. Never a feature level: a client that gates on it
  ///   re-creates the problem `advertised` exists to solve.
  ///
  /// Added on every server, not behind a switch: a client needs it BEFORE it knows what to
  /// switch on, and an unknown key is ignored by every shipped client. Declared in
  /// `acceptedDifferences` (`BBParity`) by path, and a contract from the first client that
  /// reads it.
  static var identification: [String: JSONValue] {
    [
      "api_versions": .array((1...RouteTable.latestVersion).map { .int($0) }),
      "server_build_version": .string(current),
    ]
  }
}
