// swift-tools-version: 6.1
// The tools version is pinned deliberately: GRDB 7 requires Swift 6.1 / Xcode 16.3.
// See DEPENDENCIES.md before changing it.

import PackageDescription

// Applied to every target. Strict concurrency is on from the first commit:
// retrofitting Sendable later is far more expensive than starting with it.
let swiftSettings: [SwiftSetting] = [
  .swiftLanguageMode(.v6),
  .enableUpcomingFeature("ExistentialAny"),
]

let package = Package(
  name: "BlueBubbles",
  platforms: [
    // macOS 14 (Sonoma).
    //
    // Raised from the originally-planned Ventura floor because Hummingbird 2.x gates its
    // entire public API behind `@available(macOS 14)` via an availability macro: its
    // manifest says `.macOS(.v11)`, which is what the plan originally read and which is
    // misleading. Read availability macros, not just `platforms:`, when checking a floor.
    .macOS(.v14)
  ],
  products: [
    .executable(name: "bluebubbles-server", targets: ["BlueBubblesServer"]),

    // What ships in BlueBubbles.app. The CLI above stays as its own product: a genuinely
    // headless server should not need a WindowServer connection at all, and CI runs it
    // without one.
    .executable(name: "BlueBubblesApp", targets: ["BlueBubblesApp"]),

    // Injected into Messages.app via DYLD_INSERT_LIBRARIES. Must be dynamic.
    .library(name: "BlueBubblesHelper", type: .dynamic, targets: ["BlueBubblesHelper"]),
    // The FaceTime helper is its own injectable dylib; see the target for why.
    .library(
      name: "BlueBubblesFaceTimeHelper", type: .dynamic, targets: ["BlueBubblesFaceTimeHelper"]),

    // Shared by the server and the injected helper. Kept as its own product so the
    // helper never links anything else from the server.
    .library(name: "BBPrivateAPIContract", targets: ["BBPrivateAPIContract"]),

    // Exposed so Tools/send-probe can drive the real send path. That check cannot live
    // in a test: AppleScript's remote send waits on the Carbon event loop, which the
    // `swift test` bundle host does not pump. See Tests/BBAppleScriptTests. What the probe
    // calls is `public`; everything else in both modules is `package`, because nothing
    // else outside this package links them.
    .library(name: "BBAppleScript", targets: ["BBAppleScript"]),
    .library(name: "BBCore", targets: ["BBCore"]),

    // The development tools.
    //
    // Declared as PRODUCTS so the target can have a Swift module name and the command
    // can keep the name people type. They used to be executable targets called
    // `bb-openapi` and friends, which SwiftPM turns into modules named `bb_openapi`:
    // not a valid identifier anyone would choose, and the only targets in the package
    // that were not PascalCase. `swift run bb-openapi` is unchanged, which is what
    // CONTRIBUTING.md and both workflows invoke.
    .executable(name: "bb-openapi", targets: ["OpenAPITool"]),
    .executable(name: "bb-parity", targets: ["ParityTool"]),
    .executable(name: "bb-appcast", targets: ["AppcastTool"]),
    .executable(name: "bb-docs", targets: ["DocsTool"]),
  ],
  dependencies: [
    .package(url: "https://github.com/apple/swift-log.git", from: "1.6.0"),
    .package(url: "https://github.com/apple/swift-crypto.git", from: "5.0.0"),
    .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
    .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
    .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.11.0"),
    // Engine.IO's second transport. Socket.IO clients open on polling and UPGRADE to
    // websocket; advertising the upgrade without being able to serve it makes every
    // client wait out `upgradeTimeout` (30s) before falling back, on every connect.
    .package(
      url: "https://github.com/hummingbird-project/hummingbird-websocket.git", from: "2.7.0"),
    // Used directly by the Private API transports, not only through Hummingbird: the
    // helper connections are raw TCP and Unix-domain sockets with their own framing.
    .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0"),
    // Self-signed certificate generation for the HTTPS listener.
    .package(url: "https://github.com/apple/swift-certificates.git", from: "1.0.0"),
    // Already in the graph under HummingbirdTLS. Declared because BBAudit imports NIOSSL
    // directly: the syslog forwarder is a TLS CLIENT with a client certificate, which the
    // listener's server-side configuration has no spelling for.
    .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.27.0"),
    // For the raw-bytes IP address in a certificate's SAN extension.
    .package(url: "https://github.com/apple/swift-asn1.git", from: "1.0.0"),
    // Replaces google-libphonenumber. Verified against the macOS 14 floor as the
    // dependency policy requires: platforms: .macOS(.v10_15), and, per the lesson
    // Hummingbird taught, NO availability macros, so its declared floor is its real one.
    //
    // `PhoneNumberKit/PhoneNumberKit`, NOT `marmelroy/PhoneNumberKit`. The project moved
    // organization and the old repository says so from inside the compiler: every
    // `PhoneNumberUtility()` against 4.x raised "no longer maintained here. See the
    // README to migrate", which is why `DeprecatedDeclaration` was held at warning level
    // for this one call site. The old repository still takes commits, so neither its
    // archived flag nor its last-pushed date says what its own deprecation message does.
    .package(url: "https://github.com/PhoneNumberKit/PhoneNumberKit.git", from: "5.0.0"),
    // Both of the following are already in the graph underneath Hummingbird. They are
    // declared HERE because BBSocketIO imports them DIRECTLY: `HTTPFields` for the CORS
    // headers, and `WebSocketInboundStream`/`WebSocketOutboundWriter` for the Engine.IO
    // upgrade. Relying on the transitive path would mean a Hummingbird upgrade that
    // reorganized its own dependencies could break this package for a reason nothing in
    // the manifest hinted at.
    .package(url: "https://github.com/apple/swift-http-types.git", from: "1.6.0"),
    .package(url: "https://github.com/hummingbird-project/swift-websocket.git", from: "1.6.1"),
    // Already resolved transitively through swift-websocket; declared because BBHTTPAPI
    // imports CompressNIO directly to gzip JSON responses.
    .package(url: "https://github.com/adam-fowler/compress-nio.git", from: "1.4.0"),
    // The app's updater. A prebuilt xcframework (macOS 10.13+, no availability macros
    // above the floor). Linked by the BlueBubblesApp target ONLY: the headless CLI has
    // nothing to relaunch, and the appcast tool writes the feed without the framework.
    .package(url: "https://github.com/sparkle-project/Sparkle.git", from: "2.9.6"),
    // SwiftLint as a prebuilt, checksummed release binary, for the banned-pattern lint
    // (`.swiftlint.yml`). A build tool, never linked: the source package would compile
    // swift-syntax into every clean build. See DEPENDENCIES.md.
    .package(url: "https://github.com/SimplyDanny/SwiftLintPlugins.git", from: "0.65.1"),
  ],
  targets: [

    // MARK: - Foundation layer

    .target(
      name: "BBCore",
      swiftSettings: swiftSettings,
      // The banned-pattern lint for the whole tree, not for BBCore alone: every server and
      // app product builds this target, so one SwiftLint run covers every build. See the
      // plugin's header for why it is here and nowhere else.
      plugins: ["BannedPatterns"]
    ),

    // MARK: - Build tools

    // SwiftLint's release binary, run over `Sources/` and `Helper/` against `.swiftlint.yml`.
    // A build tool only: nothing links it, and no product carries it.
    .plugin(
      name: "BannedPatterns",
      capability: .buildTool(),
      dependencies: [.product(name: "SwiftLintBinary", package: "SwiftLintPlugins")]
    ),

    // Every outbound HTTP request: one protocol and its one URLSession implementation. A
    // leaf over BBCore, so a client of any layer can take it, and the composition root
    // builds the one instance every client is handed.
    .target(
      name: "BBHTTPClient",
      dependencies: ["BBCore"],
      swiftSettings: swiftSettings
    ),

    // The licensing vocabulary: tiers, tokens, statuses and the pure evaluator.
    //
    // A LEAF on purpose. BBHTTPAPI needs to name a tier on a route, and its dependency list
    // is deliberately minimal — the header of HTTPAPIBuilder.swift explains what happens when
    // that layer can reach the domain. Nothing here does I/O, so depending on it costs the
    // HTTP layer nothing it should not already have.
    .target(
      name: "BBLicenseModel",
      dependencies: [
        "BBCore",
        .product(name: "Crypto", package: "swift-crypto"),
      ],
      swiftSettings: swiftSettings
    ),

    // The licensing machinery: storage, the issuer client, and the live status the gate
    // reads. Separate from BBLicenseModel because that one is a leaf the HTTP layer depends on,
    // and this one reaches settings and the network.
    .target(
      name: "BBLicenseRuntime",
      dependencies: [
        "BBLicenseModel", "BBCore", "BBSettings", "BBHTTPClient",
        .product(name: "Crypto", package: "swift-crypto"),
      ],
      swiftSettings: swiftSettings
    ),

    .target(
      name: "BBDiagnostics",
      dependencies: ["BBCore", .product(name: "Logging", package: "swift-log")],
      swiftSettings: swiftSettings
    ),

    .target(
      name: "BBPersistence",
      dependencies: [
        "BBCore",
        .product(name: "GRDB", package: "GRDB.swift"),
        .product(name: "Logging", package: "swift-log"),
      ],
      // Agent guidance, not a build input. Declared so SwiftPM stops warning
      // about an unhandled file on every build.
      exclude: ["AGENTS.md", "CLAUDE.md"],
      swiftSettings: swiftSettings
    ),

    .target(
      name: "BBSettings",
      dependencies: [
        "BBCore", "BBDiagnostics", "BBPersistence",
        // GRDB as well as BBPersistence: `SettingsRepository` reaches the app
        // database through `AppDatabase` but writes the `setting` table's SQL,
        // `SettingsSchema` declares that table to the migrator, and
        // `LegacyConfigMigration` opens the ELECTRON server's database, a foreign
        // file `AppDatabase` has no business owning.
        .product(name: "GRDB", package: "GRDB.swift"),
        .product(name: "Logging", package: "swift-log"),
      ],
      // Agent guidance, not a build input.
      exclude: ["AGENTS.md", "CLAUDE.md"],
      swiftSettings: swiftSettings
    ),

    .target(
      name: "BBServiceKit",
      dependencies: [
        "BBCore", "BBSettings",
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    // MARK: - macOS integration

    // The facts `server/info` reports about this Mac and the LAN address the connection
    // methods publish: hostname, iCloud account, interface addresses, clock offset. Its own
    // target, on BBCore alone, because BBProxy and BBBuiltIns need an address and nothing
    // else from the system layer; reaching it through BBSystem would link the call log, the
    // permission probes and GRDB into both.
    .target(
      name: "BBHostInfo",
      dependencies: ["BBCore"],
      swiftSettings: swiftSettings
    ),

    .target(
      name: "BBSystem",
      dependencies: [
        // The FindMy friends cache stores the contract's `FindMyFriend`, so the
        // helper's reply and the cached copy are one type rather than two that have
        // to be kept in step. The contract itself depends on nothing but Foundation.
        "BBCore", "BBServiceKit", "BBPrivateAPIContract",
        // The network path observer reads this Mac's addresses beside the path monitor.
        "BBHostInfo",
        // The FaceTime recents API reads the macOS call log, a Core Data SQLite store
        // owned by another process, so it goes through the same read-only handle
        // chat.db does. See CallHistoryRepository.
        "BBPersistence",
        // TLS provisioning: the PEM pair from the leaf, the Keychain item through
        // `SecretStore`, the provenance rows, and the alerts it raises. See TLSProvisioning.
        "BBCertificates", "BBSettings", "BBDiagnostics",
        .product(name: "GRDB", package: "GRDB.swift"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    // The TLS material: generating a self-signed certificate, validating an imported one, and
    // the legacy `Certs/` files an install is adopted from. Its own target, on BBCore and the
    // certificate packages alone, because the listener needs `CertificateStore.Material` and
    // nothing else from the system layer; reaching it through BBSystem linked the call log,
    // FindMy, the permission probes and Image Playground into `BBHTTPServer`. The Keychain
    // store is the composition root's (`CertificateKeychainStore`): it needs `SecretStore`.
    .target(
      name: "BBCertificates",
      dependencies: [
        "BBCore",
        // Self-signed certificates for the HTTPS listener, replacing node-forge
        // plus @peculiar/x509.
        .product(name: "X509", package: "swift-certificates"),
        .product(name: "SwiftASN1", package: "swift-asn1"),
        .product(name: "Crypto", package: "swift-crypto"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    // Making a Genmoji: the support decision and the two ways Image Playground is driven, its
    // headless creator and, on macOS 27, its hidden sheet. Its own target because only the
    // Genmoji interface and the composition root use it, and every other user of BBSystem
    // would otherwise link Image Playground and the sheet's AppKit host.
    .target(
      name: "BBGenmoji",
      dependencies: [
        "BBCore",
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    // The Shortcuts boundary. Group chat creation without the Private API, which
    // AppleScript cannot do on any supported macOS. Separate from BBAppleScript
    // because it shares nothing with it: a different tool, a different failure mode,
    // and a user-installed artifact rather than a compiled script.
    .target(
      name: "BBShortcuts",
      dependencies: [
        "BBCore",
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    .target(
      name: "BBAppleScript",
      dependencies: [
        "BBCore", "BBDiagnostics",
        .product(name: "PhoneNumberKit", package: "PhoneNumberKit"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    // MARK: - iMessage data

    // An Objective-C exception barrier around NSUnarchiver, for the TESTS only. The server
    // reads typedstream with its own parser (`TypedStreamReader`), because NSUnarchiver
    // instantiates any class an archive names; the tests keep NSUnarchiver as the reference
    // that parser is held to. Objective-C because @try/@catch exists only there: an uncaught
    // NSArchiverArchiveInconsistency on a torn row would end the test run.
    // `nothing-ships-nsunarchiver` in the package-graph check keeps every product off it.
    .target(
      name: "BBTypedStreamShim"
    ),

    // What a chat.db row and a message filter ARE: the row types, `SchemaColumn`, the decoded
    // `attributedBody` and the `where` vocabulary. A LEAF below the readers, so a module that
    // only reads a row (the MCP tools above all) can name one without linking GRDB or any
    // reader: `imessage-model-is-a-leaf` and `mcp-reads-through-the-interfaces` in the
    // package-graph check. Filling a row from a statement's cells stays in BBIMessage.
    .target(
      name: "BBIMessageModel",
      dependencies: [
        "BBCore",
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    .target(
      name: "BBIMessage",
      dependencies: [
        "BBCore", "BBDiagnostics", "BBPersistence", "BBIMessageModel",
        .product(name: "GRDB", package: "GRDB.swift"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    .target(
      name: "BBContacts",
      dependencies: [
        "BBCore", "BBDiagnostics", "BBPersistence",
        .product(name: "GRDB", package: "GRDB.swift"),
      ],
      swiftSettings: swiftSettings
    ),

    // What an attachment's file says about itself (dimensions, duration, the header facts) and
    // what a download turns it into. A leaf below both readers: the serializers report it and
    // the media converters perform it, so neither has to link the other to agree.
    .target(
      name: "BBMediaFacts",
      swiftSettings: swiftSettings
    ),

    .target(
      name: "BBSerialization",
      dependencies: [
        // The row types it serializes, and nothing that reads them: a serializer is handed
        // rows, so it cannot open chat.db.
        "BBCore", "BBIMessageModel",
        // The attachment facts and the delivery decision an attachment's JSON reports.
        "BBMediaFacts",
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    // MARK: - Private API (server side of the boundary)

    // MARK: - Capabilities

    .target(
      name: "BBPrivateAPICatalog",
      // The contract, for the helper-action enums: a capability names the actions it
      // covers with the real cases rather than strings, so a renamed one is a compile
      // error instead of a silently stale entry. The contract itself links nothing, so
      // this costs nothing.
      //
      // The dependency runs this way ONLY. Nothing here may end up in
      // BBPrivateAPIContract, whose whole constraint is that it is injected into
      // Messages.app and links nothing extra.
      dependencies: [
        "BBPrivateAPIContract",
        // The tier a gated capability names. A leaf with no I/O, and it does NOT
        // travel into Messages.app: only the contract above does.
        "BBLicenseModel",
      ],
      swiftSettings: swiftSettings
    ),

    .target(
      name: "BBPrivateAPIContract",
      // Nothing but Foundation, deliberately: this type travels into Messages.app's
      // address space, so anything it links, the injected helper links too.
      path: "Helper/BBPrivateAPIContract",
      swiftSettings: swiftSettings
    ),

    .target(
      name: "BBPrivateAPI",
      dependencies: [
        "BBPrivateAPIContract", "BBServiceKit", "BBDiagnostics",
        "BBCore",
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOPosix", package: "swift-nio"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    // MARK: - Delivery

    .target(
      name: "BBEvents",
      dependencies: [
        "BBCore", "BBSerialization", "BBDiagnostics", "BBHTTPClient",
        .product(name: "Crypto", package: "swift-crypto"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    .target(
      name: "BBPushKit",
      dependencies: [
        "BBEvents", "BBSettings", "BBDiagnostics", "BBCore",
        .product(name: "Crypto", package: "swift-crypto"),
        // RS256 for the service-account JWT. RSA lives in CryptoExtras rather than
        // Crypto, and its PEM initializer reads the PKCS#8 key Google issues without
        // any unwrapping of our own.
        .product(name: "CryptoExtras", package: "swift-crypto"),
        // The Google APIs are REST over the shared transport; NIO is the OAuth callback
        // listener on localhost, which Google's registered redirect URI fixes in place.
        "BBHTTPClient",
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOPosix", package: "swift-nio"),
        .product(name: "NIOHTTP1", package: "swift-nio"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    // Managing external programs a service depends on: download, verify, install,
    // version-check. Depends on BBServiceKit because a tool is DECLARED in a manifest:
    // the machinery is here, the declaration is data, and that split is what lets a
    // third-party plugin have a managed binary too.
    .target(
      name: "BBTooling",
      dependencies: [
        "BBServiceKit", "BBDiagnostics", "BBCore", "BBHTTPClient",
        .product(name: "Crypto", package: "swift-crypto"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),
    .target(
      name: "BBProxy",
      dependencies: [
        // BBHostInfo for the LAN address the dynamic-DNS method publishes.
        "BBServiceKit", "BBHostInfo", "BBCore",
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    // MARK: - API surface

    .target(
      name: "BBAuth",
      dependencies: [
        "BBCore", "BBSettings", "BBPersistence", "BBDiagnostics",
        // The `ResponseShape`s the security and auth routes answer with, which the services'
        // own projections build.
        "BBRouteContract",
        .product(name: "Crypto", package: "swift-crypto"),
        // scrypt for client-secret hashing, and Ed25519 lives in Crypto. See
        // EnrolledDevice for why scrypt rather than the Argon2id the plan named.
        .product(name: "CryptoExtras", package: "swift-crypto"),
        // `AccessControlStore` holds its own `DatabaseQueue`, as `SettingsStore` does.
        .product(name: "GRDB", package: "GRDB.swift"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    // What a route reads from its request, and what a v2 route answers with, declared once
    // where both sides of the transport can see it.
    //
    // BELOW BBHTTPAPI and BBInterfaces alike, and that is why it is a target of its own:
    // the route table (transport) validates and documents from these declarations and the
    // request mappers (domain) read through them, and neither of those may reach the other.
    // A LEAF over BBCore; `Tools/package-graph/check.py` holds it there.
    .target(
      name: "BBRouteContract",
      dependencies: ["BBCore"],
      swiftSettings: swiftSettings
    ),

    .target(
      name: "BBHTTPAPI",
      dependencies: [
        // For `BBError`, which the mount and multipart failures conform to.
        "BBCore",
        // What each route reads and answers with, which the route table carries and the
        // validation stage runs.
        "BBRouteContract",
        // The route table, the middleware stages and the response envelope, and NOTHING
        // from the domain: not chat.db, not the serializers, not the event bus.
        // `Tools/package-graph/check.py` refuses any path from here to them, transitive
        // ones included. Controllers live in BBHandlers; that is where the domain is
        // reachable.
        "BBAuth", "BBDiagnostics",
        // The tier vocabulary a route declares, and the refusal a gate produces.
        // A leaf with no I/O: see the BBLicenseModel target.
        "BBLicenseModel",
        .product(name: "Hummingbird", package: "hummingbird"),
        .product(name: "HummingbirdCore", package: "hummingbird"),
        // `HTTPFields`, imported directly by CORS.swift so the origin policy can
        // write headers onto a response it did not build. Declared rather than
        // taken transitively through Hummingbird, per the package graph check.
        .product(name: "HTTPTypes", package: "swift-http-types"),
        .product(name: "NIOCore", package: "swift-nio"),
        // gzip for JSON responses, negotiated per request. Already in the graph
        // under swift-websocket (permessage-deflate); declared here because this
        // target imports it directly. See `ResponseCompression.swift`.
        .product(name: "CompressNIO", package: "compress-nio"),
        // `FileBodySequence` runs its reads on `NIOThreadPool.singleton`: `read(2)`
        // is a blocking syscall and a large download issues thousands of them, which
        // inline would park a cooperative thread apiece.
        .product(name: "NIOPosix", package: "swift-nio"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    .target(
      name: "BBSocketIO",
      dependencies: [
        "BBEvents", "BBAuth", "BBCore",
        .product(name: "Hummingbird", package: "hummingbird"),
        .product(name: "HummingbirdCore", package: "hummingbird"),
        .product(name: "HummingbirdWebSocket", package: "hummingbird-websocket"),
        // The websocket stream types and `HTTPFields`, imported directly by
        // SocketIOTransport. See the package dependency list for why they are
        // declared rather than taken transitively.
        .product(name: "WSCore", package: "swift-websocket"),
        .product(name: "HTTPTypes", package: "swift-http-types"),
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    // The built-in services as DATA, and the rules for applying any manifest to the
    // settings store: the manifests, the tool descriptors, enablement, scoped settings
    // and the settings bridge. Out of the composition root so the app and the tests can
    // name a manifest without linking the wiring, and so a service's declaration is
    // something the root reads rather than something it owns.
    .target(
      name: "BBBuiltIns",
      dependencies: [
        "BBServiceKit", "BBSettings", "BBDiagnostics",
        // `AlertIdentity+BuiltIns.swift` extends BBCore's alert identity types.
        "BBCore",
        // The LAN connection method lists this Mac's interfaces in its own form.
        "BBHostInfo",
        .product(name: "Logging", package: "swift-log"),
      ],
      // Agent guidance, not a build input.
      exclude: ["AGENTS.md", "CLAUDE.md"],
      swiftSettings: swiftSettings
    ),

    // FaceTime as a subsystem: link minting, hand-off tracking and cleanup. Its own
    // target because it needs the Private API runtime (`BBPrivateAPI`), and because it is a
    // coordinator with its own state rather than a domain interface over chat.db:
    // `BBInterfaces` names it and does not own it. It owns its link ledger too, which is
    // why it has no `BBSystem` edge.
    .target(
      name: "BBFaceTime",
      dependencies: [
        "BBCore", "BBDiagnostics", "BBPrivateAPI", "BBPrivateAPIContract",
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    // MARK: - Composition root

    // The wiring, as a LIBRARY.
    //
    // SwiftPM cannot test an executable target, and the composition root is precisely
    // the thing worth testing: it is where "this route is not registered by default"
    // and "these services start in this order" are decided. The executable below is a
    // thin shell over it.
    // The domain layer; see the dependency list for what it deliberately omits.
    // Media handling: converting an attachment, staging an upload, a blurhash, the
    // transcript background. Split out of `BBInterfaces` because none of it is domain
    // logic: it is infrastructure the domain layer happens to call, and while it lived
    // there "the domain layer" also meant "and media transcoding", which stopped the
    // rule about where logic goes from guiding anything. It also cost every module
    // downstream of `BBInterfaces` a transitive dependency on `BBSystem`.
    .target(
      name: "BBMedia",
      dependencies: [
        // BBMediaFacts, not BBSerialization: a conversion needs the header facts and the
        // delivery decision, never a chat.db row.
        "BBCore", "BBMediaFacts",
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    // The `app.db` repositories: scheduled messages, alerts, webhooks, devices, backups,
    // and the schema they contribute. Split out of `BBInterfaces` for the same reason as
    // `BBMedia`: these are storage, not domain logic, and while they lived there the
    // module that every other layer is told to route logic INTO also meant "and the app
    // database". A repository is not what `BBInterfaces` vends — it vends interfaces.
    //
    // Not BBSerialization: a record's v1 projection is the domain layer's (`Webhook.json`
    // and `ScheduledMessage.json` are in BBInterfaces), and a not-found names its table
    // rather than carrying the reference's sentence, so storage reaches no wire vocabulary
    // and, through it, none of the chat.db readers.
    .target(
      name: "BBAppStore",
      dependencies: [
        "BBCore", "BBPersistence", "BBEvents", "BBDiagnostics",
        // `SecretStore`, for `WebhookSigningKeyring`: a signing secret is a Keychain item the
        // `webhook` row names, never a column.
        "BBSettings",
        .product(name: "GRDB", package: "GRDB.swift"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    // The audit log: the record, its table, retention, the CSV export and the syslog
    // forwarder. Below the domain layer, because the interfaces EMIT records and the
    // module that defines a record cannot depend on the module that writes one. Depends
    // on nothing above persistence for the same reason: a record about a settings change
    // must not have to link the message schema to say what changed.
    .target(
      name: "BBAudit",
      dependencies: [
        "BBCore", "BBPersistence",
        .product(name: "GRDB", package: "GRDB.swift"),
        .product(name: "Logging", package: "swift-log"),
        // The syslog forwarder: a TCP or UDP client with optional TLS, over the same
        // library the Private API transport uses.
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOPosix", package: "swift-nio"),
        .product(name: "NIOSSL", package: "swift-nio-ssl"),
      ],
      // Agent guidance, not a build input.
      exclude: ["AGENTS.md", "CLAUDE.md"],
      swiftSettings: swiftSettings
    ),

    .target(
      name: "BBExport",
      dependencies: [
        // Reads every table and the settings store, seals secrets, drives `ditto`. BBContacts
        // and BBAuth for their `ArchiveContributor`s: the modules that own a table read and
        // write its rows, never this one.
        "BBCore", "BBPersistence", "BBSettings", "BBAppStore", "BBAuth", "BBContacts",
        // The manifests say which service fields an archive carries; see `ExportedKeys`.
        "BBServiceKit",
        .product(name: "GRDB", package: "GRDB.swift"),
        .product(name: "Crypto", package: "swift-crypto"),
        .product(name: "CryptoExtras", package: "swift-crypto"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    .target(
      name: "BBInterfaces",
      dependencies: [
        // The domain layer: what an operation MEANS, independent of how it was asked
        // for. Deliberately does NOT depend on BBHTTPAPI: it throws `InterfaceError`
        // and the projection onto status codes lives one target up. That absence is
        // the point of this target existing. The compiler does not enforce it, since it
        // resolves any module reachable transitively; `Tools/package-graph/check.py`
        // does, and refuses a path to the transport however indirect.
        "BBPrivateAPICatalog", "BBIMessage", "BBIMessageModel", "BBContacts", "BBSerialization",
        "BBPersistence",
        "BBPrivateAPI", "BBPrivateAPIContract", "BBAppleScript", "BBShortcuts",
        "BBSystem", "BBHostInfo", "BBSettings", "BBPushKit", "BBEvents", "BBDiagnostics",
        "BBMedia", "BBMediaFacts", "BBAppStore",
        // The Genmoji generator the Genmoji interface is handed and the support decision it
        // reports.
        "BBGenmoji",
        // The outbound transport, handed in by the composition root, never built here.
        "BBHTTPClient",
        // The admin and schedule interfaces record what they change.
        "BBAudit",
        // `UpdateInstalling` names `AppcastItem`; the app conforms, a handler consumes.
        "BBUpdates",
        // `Capabilities.swift` names the FaceTime coordinator. The auth, tooling and
        // update modules it used to name for three handler-only protocols are not
        // here any more: those protocols live in `BBHandlers/HandlerCapabilities`.
        "BBFaceTime",
        "BBCore",
        // The declared request fields the v1 and v2 mappers read through.
        "BBRouteContract",
        // The tier vocabulary and the license status `SubscriptionReport` projects.
        // A leaf with no I/O: the domain layer gains nothing it should not have.
        "BBLicenseModel",
        .product(name: "Logging", package: "swift-log"),
        .product(name: "GRDB", package: "GRDB.swift"),
      ],
      // Agent guidance, not a build input. Declared so SwiftPM stops warning
      // about an unhandled file on every build.
      exclude: ["AGENTS.md", "CLAUDE.md"],
      swiftSettings: swiftSettings
    ),

    // The HTTP controllers, and the capability protocols that say what one may reach.
    //
    // Sits between the domain and the composition root so that "a handler must not touch
    // a repository directly" is a compile error rather than a review comment.
    //
    // No edge to chat.db, the app database's storage, the helper client, FaceTime, push or
    // contacts: a handler reaches each through an interface. The two infrastructure edges
    // left are for the error translations (`UploadError+HTTP`, `StoreError+HTTP`) and the
    // one multipart reader that lands a file in the upload store (`UploadedFileBody`).
    .target(
      name: "BBHandlers",
      dependencies: [
        "BBAppStore",
        "BBMedia",
        // Each route's declared fields, which a handler reads through.
        "BBRouteContract",
        "BBInterfaces",
        "BBHTTPAPI", "BBSerialization", "BBAuth", "BBSettings",
        "BBPrivateAPIContract", "BBSystem",
        "BBDiagnostics", "BBEvents", "BBUpdates",
        // The chat listing's values (`ArchivedChats`, `ChatOrder`) a read handler passes.
        "BBIMessageModel",
        // `SendCache` is a `BoundedCache` with a TTL; see `AsyncPrimitives`.
        "BBCore",
      ],
      // Agent guidance, not a build input. Declared so SwiftPM stops warning
      // about an unhandled file on every build.
      exclude: ["AGENTS.md", "CLAUDE.md"],
      swiftSettings: swiftSettings
    ),

    // The Model Context Protocol endpoint: JSON-RPC, the two protocol eras, the tool
    // registry and the read tools, behind one function (`MCPEndpoint.handle`).
    //
    // ABOVE the domain and BELOW every transport: it calls the interfaces and is handed a
    // request that has already been authenticated, so it names no route, no response
    // envelope and no listener. `mcp-is-not-a-transport` in the package-graph check holds
    // that. It reads through the interfaces and never beside them: it takes the row types and
    // the filter vocabulary from the leaf, and `mcp-reads-through-the-interfaces` refuses an
    // edge to BBIMessage, BBPersistence, BBAppStore or GRDB, so a chat.db reader is a name it
    // cannot import. `MCPLayeringPolicyTests` holds the two things a graph cannot see.
    .target(
      name: "BBMCP",
      dependencies: [
        "BBInterfaces",
        // The row types a projection reads, and the search filter vocabulary.
        "BBIMessageModel",
        // `ContactRecord`, for `find_contact`.
        "BBContacts",
        // The tier a tool asks for, and the refusal a license answers with.
        "BBLicenseModel",
        "BBCore",
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    // Binding the port: the Hummingbird application, the websocket upgrade and TLS around
    // the router BBHTTPAPI builds. Out of the composition root because it is a transport
    // with a lifecycle of its own (bind, wait, shut down, report an exit nobody asked for),
    // not wiring, and below the domain: `listener-below-domain` in the package-graph check.
    .target(
      name: "BBHTTPServer",
      dependencies: [
        "BBHTTPAPI", "BBSocketIO", "BBCore",
        // `CertificateStore.Material`, the PEM pair TLS is configured from.
        "BBCertificates",
        .product(name: "Hummingbird", package: "hummingbird"),
        .product(name: "HummingbirdCore", package: "hummingbird"),
        .product(name: "HummingbirdTLS", package: "hummingbird"),
        .product(name: "HummingbirdWebSocket", package: "hummingbird-websocket"),
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    // What the server is doing, sampled, rolled up a minute at a time and kept for thirty
    // days. The sources it reads are closures the composition root supplies, so it names
    // the counters' TYPES and nothing that produces them.
    .target(
      name: "BBMetrics",
      dependencies: [
        "BBAppStore", "BBEvents", "BBHTTPAPI", "BBPrivateAPIContract", "BBPushKit", "BBCore",
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    // The composition root: builds the graph, owns AppContext, registers the services.
    .target(
      name: "BlueBubblesServerCore",
      dependencies: [
        "BBAppStore",
        "BBAudit",
        // The archive format: storage hands out the exporter and importer the app and the
        // CLI both run, so neither builds its own from storage's fields.
        "BBExport",
        "BBMedia",
        "BBInterfaces", "BBHandlers", "BBBuiltIns", "BBFaceTime",
        "BBTooling", "BBHTTPClient",
        "BBServiceKit", "BBSettings", "BBDiagnostics", "BBHTTPAPI", "BBSocketIO",
        "BBHTTPServer", "BBMetrics",
        "BBEvents", "BBPushKit", "BBProxy", "BBIMessage", "BBIMessageModel", "BBContacts",
        "BBPrivateAPI", "BBPrivateAPIContract", "BBSystem", "BBHostInfo",
        "BBCertificates", "BBGenmoji",
        "BBShortcuts", "BBAppleScript",
        "BBAuth", "BBSerialization", "BBPersistence", "BBCore",
        // The MCP endpoint, which `MCPService` builds and adapts to the route's seam.
        "BBMCP",
        // The tier vocabulary, and the runtime that keeps the entitlement current.
        // The root builds the runtime because it owns the license key, which is a
        // secret no service may declare a read of.
        "BBLicenseModel", "BBLicenseRuntime",
        .product(name: "Logging", package: "swift-log"),
        // The router type the HTTP service builds and hands to the listener in
        // BBHTTPServer, which owns the channel, the websocket upgrade and TLS.
        .product(name: "Hummingbird", package: "hummingbird"),
        .product(name: "GRDB", package: "GRDB.swift"),
      ],
      // Agent guidance, not a build input. Declared so SwiftPM stops warning
      // about an unhandled file on every build.
      exclude: ["AGENTS.md", "CLAUDE.md"],
      swiftSettings: swiftSettings
    ),

    .executableTarget(
      name: "BlueBubblesServer",
      dependencies: [
        "BlueBubblesServerCore",
        // The one-shot subcommands that must not build a server name their types
        // themselves. BBAuth is for `clear-blocklist`, which clears the stored list
        // directly. BBCore and BBSettings are for `check-keychain`, which reaches the
        // secret store directly: the entitlement is a property of this binary's
        // signature, so the question has to be asked without composing a server.
        // BBExport names the sections `export` and `import` take.
        "BBAuth", "BBCore", "BBSettings", "BBExport",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings,
      // The nested bundle's own `Contents/Frameworks`, where the bundle scripts put the
      // Swift back-deployment libraries this binary links by `@rpath`
      // (`libswiftCompatibilitySpan.dylib`, part of the OS only from macOS 26). Without the
      // rpath the CLI aborts in dyld on Sonoma and Sequoia; see Tools/swift-runtime.sh.
      linkerSettings: [
        .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])
      ]
    ),

    // MARK: - Injected helper
    //
    // Runs inside Messages.app. Depends on BBPrivateAPIContract and nothing else:
    // it must not pull server code into another process's address space.

    // Four lines of C, because Swift cannot declare a dylib constructor and something
    // has to run when Messages.app loads us: it will never call in on its own.
    .target(
      name: "HelperBootstrap",
      path: "Helper/HelperBootstrap"
    ),
    // The FaceTime helper's constructor, with its own symbol so both dylibs can link into
    // one test binary. See Helper/HelperBootstrapFaceTime/bootstrap.c.
    .target(
      name: "HelperBootstrapFaceTime",
      path: "Helper/HelperBootstrapFaceTime"
    ),
    // The Objective-C exception barrier and NSInvocation bridge. Swift can do neither,
    // and an uncaught ObjC exception inside Messages.app terminates the user's Messages.
    .target(
      name: "HelperObjC",
      path: "Helper/HelperObjC"
    ),

    // Host-agnostic plumbing shared by BOTH injected helpers: the Messages one and the
    // FaceTime one. `IMCoreRuntime` (safe dynamic dispatch against private classes) and
    // `HelperSocketClient` (the length-prefixed socket transport + protocol) are identical
    // whichever app they run in, so they live here rather than being duplicated or forcing
    // one helper to link the other.
    .target(
      name: "HelperShared",
      dependencies: ["BBPrivateAPIContract", "HelperObjC"],
      path: "Helper/HelperShared",
      swiftSettings: swiftSettings
    ),

    .target(
      name: "BlueBubblesHelper",
      // HelperObjC is named DIRECTLY as well as arriving through HelperShared, which
      // owns the runtime shim: the send paths call `BBSuppressSendSoundFor` and the
      // load path calls `BBInstallSendSoundSuppression`, so this target imports it
      // itself rather than relying on a transitive edge.
      dependencies: [
        "BBPrivateAPIContract", "HelperBootstrap", "HelperObjC", "HelperShared",
      ],
      path: "Helper/BlueBubblesHelper",
      swiftSettings: swiftSettings
    ),

    // The FaceTime helper. A SEPARATE dylib, injected into FaceTime.app rather than
    // Messages.app, because TelephonyUtilities' call machinery is registered with the call
    // daemons by FaceTime.app and traps in any other host. Same paradigms as the Messages
    // helper (bootstrap constructor, socket client, runtime shim) reached through
    // `HelperShared`. It provides its own `bluebubbles_helper_main`; each dylib resolves
    // the constructor's symbol to its own copy.
    .target(
      name: "BlueBubblesFaceTimeHelper",
      dependencies: [
        "BBPrivateAPIContract", "HelperBootstrapFaceTime", "HelperObjC", "HelperShared",
      ],
      path: "Helper/BlueBubblesFaceTimeHelper",
      swiftSettings: swiftSettings
    ),

    // MARK: - Tests

    .testTarget(
      name: "BBPrivateAPICatalogTests",
      dependencies: [
        "BBPrivateAPICatalog", "BBPrivateAPIContract", "BBTestCore",
        // `CapabilityAssessmentTests` assesses against a license status.
        "BBLicenseModel",
      ],
      swiftSettings: swiftSettings
    ),

    .testTarget(
      name: "BBShortcutsTests",
      dependencies: ["BBShortcuts"],
      swiftSettings: swiftSettings
    ),
    .testTarget(
      name: "BBLicenseRuntimeTests",
      dependencies: [
        "BBLicenseRuntime", "BBLicenseModel", "BBCore", "BBSettings", "BBPersistence",
        "BBHTTPClient",
        "BBTestCore",
        // `TestSettings` for the store every suite here reads the license through.
        "BBTestSupport",
        .product(name: "Crypto", package: "swift-crypto"),
      ],
      swiftSettings: swiftSettings
    ),

    .testTarget(
      name: "BBLicenseModelTests",
      // Crypto directly: the verifier tests MINT tokens, which is the one place a
      // private key exists in this package at all.
      dependencies: [
        "BBLicenseModel", "BBCore",
        .product(name: "Crypto", package: "swift-crypto"),
      ],
      swiftSettings: swiftSettings
    ),

    .testTarget(
      name: "BBHTTPClientTests",
      dependencies: ["BBHTTPClient", "BBCore"],
      swiftSettings: swiftSettings
    ),
    .testTarget(
      name: "BBCoreTests",
      // BBTestCore for `TestClock`, which drives the polling and periodic loops, and for
      // `SourceScanner`, which the policy tests here read through.
      dependencies: ["BBCore", "BBTestCore"],
      swiftSettings: swiftSettings
    ),

    // Declared late: the directory existed, held tests, and was not a target, so
    // nothing in it had ever compiled. A test directory that implies coverage it does
    // not have is worse than no directory, because it is the thing a reader checks.
    .testTarget(
      name: "BBDiagnosticsTests",
      dependencies: [
        "BBCore",
        "BBDiagnostics",
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    // BBProxy is every command line this server hands to a program that is not
    // installed on a CI runner, so nothing in it fails to compile and nothing in it is
    // exercised by another suite. It had no test target at all.
    .testTarget(
      name: "BBProxyTests",
      dependencies: [
        "BBCore",
        "BBProxy",
        // `ServiceIdentifier`, which a test double of a provider has to name.
        "BBServiceKit",
        // `TestClock`, which the supervisor's waits run on, and `waitUntil`.
        "BBTestCore",
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    .testTarget(
      name: "BBSettingsTests",
      dependencies: [
        "BBSettings", "BBPersistence", "BBDiagnostics", "BBCore",
        // `TestSettings` for the suites that need A store rather than testing how one is
        // built; the construction tests (config file, command line) still build their own.
        "BBTestSupport",
        .product(name: "GRDB", package: "GRDB.swift"),
      ],
      swiftSettings: swiftSettings
    ),

    .testTarget(
      name: "BBServiceKitTests",
      dependencies: ["BBServiceKit", "BBSettings", "BBCore", "BBTestCore"],
      swiftSettings: swiftSettings
    ),

    // Rate limiting behind a tunnel is the change most likely to cause an outage rather
    // than prevent one, so its tests gate CI like any other.
    .testTarget(
      name: "BBAuthTests",
      dependencies: [
        "BBAuth", "BBSettings", "BBPersistence", "BBDiagnostics", "BBCore",
        // `RecordingAlerts` and `CapturingAuditor`, for what a block raises and records.
        "BBTestSupport",
        .product(name: "Crypto", package: "swift-crypto"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    .testTarget(
      name: "BBContactsTests",
      dependencies: [
        // `withTimeout`, which bounds the wait on a change stream.
        "BBContacts", "BBCore", "BBPersistence",
        .product(name: "GRDB", package: "GRDB.swift"),
      ],
      swiftSettings: swiftSettings
    ),

    // The wire format IS the compatibility contract, so its invariants are asserted
    // rather than assumed: absent-vs-null, epoch-millisecond dates, the frozen renames,
    // and the attributedBody decoder that stands between a Ventura message and having no
    // text at all.
    .testTarget(
      name: "BBSerializationTests",
      dependencies: [
        "BBSerialization", "BBMediaFacts", "BBIMessage", "BBIMessageModel", "BBPersistence",
        "BBCore", "BBTestCore", "BBTypedStreamShim",
        .product(name: "GRDB", package: "GRDB.swift"),
      ],
      swiftSettings: swiftSettings
    ),

    // The wiring. What the composition root is responsible for is exactly the thing
    // no unit test of a module can check: which routes exist, which services start, and
    // in what order.
    // Fixtures two test targets share.
    //
    // A LIBRARY target rather than files duplicated into both, because the split below is
    // what forced the question: `InterfaceFixtures` and `FailingPrivateAPI` are used by the
    // interface suites AND by `AppContextFixture`/`AppContextWiringTests`, which stay with
    // the composition root. Two copies of a fake is how the two copies drift, and a fake
    // that has drifted is worse than no fake: both suites go on passing.
    //
    // It lives under `Tests/` and belongs to no product, so nothing ships it. Everything in
    // it uses `package` API only; there is no `@testable` here, which is what lets it be a
    // plain target at all.
    .target(
      name: "BBTestSupport",
      dependencies: [
        "BBTestCore",
        "BBIMessage", "BBPersistence", "BBSerialization", "BBPrivateAPIContract",
        // `InterfaceFixtures.staging`, which keeps a test's attachment copies out of
        // Messages' container.
        "BBPrivateAPI",
        // `InterfaceFixtures.noSender` and `noShortcuts`, which keep a test off Messages.
        "BBAppleScript", "BBShortcuts",
        // `InterfaceFixtures.machine` and `UnreachablePermissionProbe`: the Mac a composed test
        // server reports on, and the permissions it has there.
        "BBHostInfo", "BBServiceKit", "BBSystem",
        // `TestSettings` builds a store; `RecordingAlerts` and `RecordingSink` take BBCore types.
        "BBSettings", "BBCore",
        // The fakes more than one target needs, each against the protocol it stands in
        // for: `RecordingAlerts` (BBDiagnostics' `AlertRaising`), `RecordingSink`
        // (BBEvents' `EventSink`), and `CapturingAuditor`'s conformances to BBAuth's two
        // auditing seams. A fake only one target uses stays in that target.
        "BBDiagnostics", "BBEvents", "BBAuth",
        // `InterfaceFixtures` materializes the empty chat.db it hands back, and
        // `CommittedChatDB` converts a copy to WAL with a writer held open:
        // creating or writing a file is something `ReadOnlyDatabase` correctly cannot do.
        .product(name: "GRDB", package: "GRDB.swift"),
      ],
      path: "Tests/BBTestSupport",
      swiftSettings: swiftSettings
    ),

    // The real listener and router around a test's body: `TestHTTPServer`, the placeholder
    // controllers, the open and password authentication stages and `boundPortOrFail`.
    //
    // Its own target so a suite that starts a listener can live with the module it is about
    // rather than beside the composition root, which is where this harness used to be and
    // where every listener test followed it. It links the HTTP stack and nothing above it, so
    // a target that depends on it is not selected by a change to the domain modules. No
    // `@testable` here, for the reason `BBTestSupport` gives.
    .target(
      name: "BBTestHTTP",
      dependencies: [
        "BBHTTPAPI", "BBHTTPServer", "BBAuth", "BBCore", "BBSocketIO", "BBCertificates",
        "BBSerialization",
        .product(name: "Hummingbird", package: "hummingbird"),
      ],
      path: "Tests/BBTestHTTP",
      swiftSettings: swiftSettings
    ),

    // The test support that needs nothing above BBCore: `SourceScanner`, `Repository`,
    // `PolicyRule`, `TestClock` and the waits.
    //
    // Its own target because of what a dependency means to the test selector
    // (`Tools/package-graph/affected-tests.py`): a test target depending on `BBTestSupport`
    // depends on every domain module that target links, so a change to `BBSettings` or
    // `BBIMessage` selected suites that only ever used the scanner or the clock. A target
    // that needs nothing else depends on this one. `BBTestSupport` re-exports it, so a target
    // that needs the fakes as well keeps one import.
    .target(
      name: "BBTestCore",
      // BBHTTPClient for `FakeHTTPTransport`, the one fake every outbound client is tested with.
      dependencies: ["BBCore", "BBHTTPClient"],
      path: "Tests/BBTestCore",
      swiftSettings: swiftSettings
    ),

    // The tests that read the repository as text: the source-scanning policy tests, the
    // documentation checks, and the wiring checks that look for a line in a file.
    //
    // One target rather than one per module they police, for two reasons a reader cannot
    // see from any one of them. They read the whole tree whatever module they are about, so
    // the module they sat beside told the test selector nothing. And `SourceScanner` caches
    // what it has read and lexed per process, so spread over sixteen targets the tree was
    // read and lexed sixteen times a run. Nothing here links a module of this package: a test
    // that needs one to compile stays in that module's target.
    .testTarget(
      name: "SourcePolicyTests",
      // BBLintConfiguration for `.swiftlint.yml`, read the way `bb-docs` reads it.
      dependencies: ["BBTestCore", "BBLintConfiguration"],
      swiftSettings: swiftSettings
    ),

    // The domain layer on its own.
    //
    // These suites were in `CompositionTests` because that is where the fakes were, not
    // because they needed a composition root, and BBInterfaces, the largest module in the
    // package, had no test target of its own as a result. Every suite here stands up one
    // interface against a repository and a helper double; none builds an `AppContext`.
    //
    // What that buys is a failure that points at the interface rather than at the wiring,
    // and a test that does not pay for the whole graph to ask one question.
    .testTarget(
      name: "BBInterfacesTests",
      dependencies: [
        "BBMedia", "BBMediaFacts",
        "BBAppStore",
        "BBTestSupport",
        // `MessageAnnouncementPinTests` reads its recorded payloads through `Repository`.
        "BBTestCore",
        "BBInterfaces", "BBFaceTime", "BBIMessage", "BBIMessageModel", "BBPersistence",
        "BBSerialization",
        "BBLicenseModel",
        "BBPrivateAPIContract", "BBContacts", "BBCore", "BBDiagnostics",
        // The `ResponseShape`s the projections build, read back as the JSON a route sends.
        "BBRouteContract",
        // `ScreenUnknownSendersGateTests` asserts the gate reads its floor from the
        // capability rather than from a version literal, which means naming the
        // capability.
        "BBPrivateAPICatalog",
        // `GenmojiInterfaceTests` scripts a `GenmojiGenerating` and names the support
        // decision, both of which are BBGenmoji's.
        "BBGenmoji",
        // `UpdateAnnouncerTests` stands up a real bus with a recording sink.
        "BBEvents",
        // `UpdateWaitTests` drives the update-install seam, whose types are here.
        "BBUpdates",
        // `SendReadBackTests` checks an AppleScript send is handed a path under
        // `AttachmentStaging.root`.
        "BBPrivateAPI",
        // `GroupChatCreationTests` covers the Shortcut path, which is how a group
        // is created without the Private API, and hands the one-to-one path a recording
        // runner so that it never reaches Messages.
        "BBShortcuts",
        "BBAppleScript",
        // `SendShapeTests` diffs the send response against the recorded reference
        // fixture; the send routes are deny-listed in the parity replay, so this is
        // the only place that comparison happens.
        "BBParity",
        // `PushCredentialProblemTests` builds a `PushInterface` over a refusing credential
        // store, and several suites build a settings store; BBInterfaces links both already.
        "BBPushKit", "BBSettings",
        // `WebhookSigningSecretTests` round-trips a signing secret through an export and a
        // restore, which are the exporter's.
        "BBExport",
        .product(name: "GRDB", package: "GRDB.swift"),
        // `ThroughMessagesTests` conforms a probe to `MessagesBackedInterface`, which
        // requires a logger.
        .product(name: "Logging", package: "swift-log"),
      ],
      // The event payloads `MessageAnnouncementPinTests` holds the projections to, read by
      // path in the tree; nothing reads a copy in the bundle.
      exclude: ["Fixtures"],
      swiftSettings: swiftSettings
    ),

    // The audit log on its own: the record, the table, retention, the CSV and the
    // syslog framing. None of it needs a server.
    .testTarget(
      name: "BBAuditTests",
      dependencies: [
        "BBAudit", "BBCore", "BBPersistence", "BBTestCore",
        // `AuditRecorderTests` asserts what a stop LOGS: it used to log an error on
        // every stop, which only a captured log can see.
        .product(name: "Logging", package: "swift-log"),
        // `AuditRepositoryTests` asks SQLite which index the page query uses.
        .product(name: "GRDB", package: "GRDB.swift"),
      ],
      swiftSettings: swiftSettings
    ),

    // The archive format on its own: what a member path may be and what an unpack refuses.
    .testTarget(
      name: "BBExportTests",
      // `BBCore` for `DiagnosticText`, the sentence a refused archive is read back as.
      dependencies: ["BBExport", "BBCore"],
      swiftSettings: swiftSettings
    ),

    // FaceTime's coordination on its own: the link ledger, the hand-off between a call and its
    // link, and what a cleanup that fails reports. Each stands the coordinator up against a
    // helper double; none needs a server.
    .testTarget(
      name: "BBFaceTimeTests",
      dependencies: [
        "BBFaceTime", "BBPrivateAPIContract", "BBTestSupport",
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    // What the built-in services declare: the manifests, their tools, their fields and
    // enablement. Data a test can read without the composition root that consumes it.
    .testTarget(
      name: "BBBuiltInsTests",
      dependencies: [
        "BBBuiltIns", "BBServiceKit", "BBSettings", "BBPersistence", "BBHostInfo",
        // `TestSettings`, the store an enablement test writes `disabled_services` into.
        "BBTestSupport",
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    // The app database's own records, as the wire carries them.
    .testTarget(
      name: "BBAppStoreTests",
      dependencies: [
        "BBAppStore", "BBPersistence",
        .product(name: "GRDB", package: "GRDB.swift"),
      ],
      swiftSettings: swiftSettings
    ),

    .testTarget(
      name: "CompositionTests",
      dependencies: [
        // `TestHTTPServer`, for the suites that serve the composed router.
        "BBTestHTTP",
        "BBHTTPServer",
        "BBMetrics",
        "BBMedia",
        "BBAppStore",
        // `AuditWiringTests` drives the recorder and reads the table.
        "BBAudit",
        // `MCPServiceWiringTests` names the endpoint's types.
        "BBMCP",
        "BBTestSupport",
        // `MountDecisionTests` names the `ResponseDeclaration` a gated route answers with.
        "BBRouteContract",
        // `BindAddressFollowTests` hands the listener an `AddressSelection`.
        "BBHostInfo",
        // `ServiceSettingsDeclarationTests` reads each service's source against its manifest,
        // which needs the manifests, so it is a scanner that lives here.
        "BBTestCore",
        // NOT `BlueBubblesApp`. This suite asserts the server's wiring, and linking the
        // SwiftUI app made every app change rebuild it. A test that needs an app type
        // goes in `BlueBubblesAppTests`, which already depends on the server targets.
        // The three targets the composition root is now split across. Reaching all of
        // them from one suite is expected: what this suite tests IS the wiring.
        "BBLicenseModel", "BBLicenseRuntime",
        "BlueBubblesServerCore", "BBBuiltIns", "BBInterfaces", "BBHandlers",
        "BBHTTPAPI", "BBSocketIO", "BBAuth", "BBEvents",
        // `RouteRegistrationTests` compares the generated catalog against what the
        // composition root actually mounts, which needs both sides in one suite.
        "BBOpenAPI",
        // `CapabilityReportWiringTests` reads the capability report the container assembles.
        "BBPrivateAPICatalog",
        "BBSettings", "BBServiceKit", "BBTooling", "BBPushKit", "BBPersistence",
        "BBDiagnostics", "BBSerialization", "BBCore",
        // `ProxyAttentionAlertTests` drives a `ProxyService` through a fake
        // `ProxyProviding`, which is a BBProxy protocol.
        "BBProxy",
        "BBPrivateAPI",
        "BBContacts", "BBIMessage", "BBIMessageModel", "BBPrivateAPIContract", "BBSystem",
        // The TLS suites generate, adopt and validate certificates.
        "BBCertificates",
        .product(name: "GRDB", package: "GRDB.swift"),
        .product(name: "Hummingbird", package: "hummingbird"),
        .product(name: "Logging", package: "swift-log"), "BBExport",
      ],
      // Section files a released exporter wrote, which `ArchiveFormatTests` reads by path in
      // the tree; nothing reads a copy in the bundle.
      exclude: ["ArchiveFixtures"],
      swiftSettings: swiftSettings
    ),

    // System integration: permissions, certificates, and the tunnel supervisor.
    // The read path against a real SQLite chat.db. See ChatDatabaseFixture; the SQL is
    // the thing under test, so a mock repository would prove nothing.
    .target(
      name: "BBParity",
      swiftSettings: swiftSettings
    ),
    .target(
      name: "BBUpdates",
      dependencies: [
        "BBCore", "BBHTTPClient",
        .product(name: "Crypto", package: "swift-crypto"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),
    // The app's state and decisions, without its views: the models with a lifetime, the
    // policy that decides what a page says, where the window can go, and what is followed
    // from the server.
    //
    // A target of its own because touching a SwiftUI `View` from a test process traps, so
    // the decisions are written off the views to be testable, and a test of them should not
    // have to build the views to run. It imports no SwiftUI and links neither the app nor
    // the composition root (`app-core-below-the-views` in Tools/package-graph/check.py), so
    // `BlueBubblesAppCoreTests` builds against the domain modules alone.
    .target(
      name: "BlueBubblesAppCore",
      dependencies: [
        "BBCore", "BBDiagnostics", "BBSettings", "BBServiceKit", "BBBuiltIns", "BBInterfaces",
        "BBAppStore", "BBAudit", "BBAuth", "BBContacts", "BBEvents", "BBFaceTime",
        "BBHTTPClient", "BBHostInfo", "BBIMessage", "BBLicenseModel", "BBLicenseRuntime",
        "BBPrivateAPI", "BBPrivateAPICatalog", "BBPushKit", "BBShortcuts", "BBSystem",
        "BBTooling", "BBUpdates",
        // `HelperHost`, for the features cards' conditions (`FeatureConditions.swift`).
        "BBPrivateAPIContract",
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    // The SwiftUI application.
    //
    // A SwiftPM executable rather than an Xcode project target: the repository is
    // SwiftPM-based, `@main struct App` needs no project file, and Packaging/build-app.sh
    // wraps the product in the bundle. An .xcodeproj here would be a second, diverging
    // description of the same build.
    .executableTarget(
      name: "BlueBubblesApp",
      dependencies: [
        "BlueBubblesAppCore",
        "BBMetrics",
        // The subscription page: the tier vocabulary it renders, and the runtime it
        // asks for a status. Neither reaches the license KEY — there is no method
        // that returns one.
        "BBLicenseModel", "BBLicenseRuntime",
        "BBAppStore",
        // The Audit Log page reads the table and exports it.
        "BBAudit",
        // The converted-attachment cache's size and Clear button, on the Advanced tab.
        "BBMedia",
        "BlueBubblesServerCore", "BBBuiltIns", "BBFaceTime", "BBIMessage", "BBInterfaces",
        "BBSettings",
        "BBSystem", "BBAuth", "BBPrivateAPICatalog",
        // The certificate import sheet reads a PEM pair as `CertificateStore.Material`.
        "BBCertificates",
        "BBServiceKit", "BBDiagnostics", "BBUpdates", "BBHTTPClient",
        // The Private API status card and the FaceTime maintenance screen name
        // `PrivateAPIRuntime.StartOutcome` and the contract's reply types directly.
        "BBPrivateAPI", "BBPrivateAPIContract",
        // Guided Firebase provisioning runs in-process; see FirebaseSetupModel.
        "BBPushKit",
        // The managed-tool rows drive ToolManager directly.
        "BBTooling",
        // The group chat settings card installs and tests the Shortcut, and names
        // its manager and the shortcut's own name.
        "BBShortcuts",
        // The export/import section draws its checkboxes from `ExportSection` and
        // drives the exporter and importer directly; see `ArchiveModel`.
        "BBExport",
        // The contacts screen renders `ContactRecord` values rather than the wire
        // JSON, so the record type has to be nameable here.
        "BBContacts",
        // For the webhook event vocabulary: the picker offers what
        // `EventName.webhookSubscribable` declares rather than a second list of
        // strings that can drift from the events actually emitted.
        "BBEvents",
        // The API reference window generates the OpenAPI document in-process, from
        // RouteCatalog, which reads the same route table and AdditiveRoutes.all the
        // router mounts from. See APIDocsView; the committed docs/api/openapi.json is
        // a CI artifact and deliberately not what the viewer reads.
        "BBOpenAPI",
        // `APIDocsRelay` holds the reference window's request relay to the same
        // forbidden-header list the CORS middleware enforces, rather than a second
        // copy of it that can drift. Linked already, through BlueBubblesServerCore.
        "BBHTTPAPI",
        "BBCore",
        .product(name: "Logging", package: "swift-log"),
        // The updater. See `SparkleUpdater.swift` for why it is an app concern.
        .product(name: "Sparkle", package: "Sparkle"),
      ],
      // The module's own guide. Every other target with one excludes it; this one
      // did not, which is the "1 file(s) which are unhandled" warning the build
      // emitted.
      exclude: ["AGENTS.md", "CLAUDE.md"],
      resources: [
        // Scalar, vendored. `.copy` and not `.process`: this is a third-party
        // bundle that must reach the app byte-for-byte, and the directory layout
        // is what `loadFileURL(_:allowingReadAccessTo:)` scopes access to.
        .copy("Resources/APIDocs"),
        // The product logo, drawn at the head of the sidebar. `.copy` so the
        // lookup path is exactly `Branding/Logo.png`: `.process` may rename or
        // recompress an image asset, and `Branding.logo` resolves it by name.
        .copy("Resources/Branding"),
      ],
      swiftSettings: swiftSettings,
      // Sparkle is a dynamic framework, and SwiftPM links it against the copy in
      // `.build/artifacts` with an rpath to THAT location, which is fine for
      // `swift run` and useless once the binary is inside a bundle. The packaging
      // scripts copy the framework into `Contents/Frameworks`; this is the rpath that
      // finds it there. Without it the packaged app dies at load with an
      // "image not found" for a path inside a build directory on the release runner.
      // The same rpath finds the Swift back-deployment libraries the bundle scripts put
      // beside Sparkle; see Tools/swift-runtime.sh.
      linkerSettings: [
        .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])
      ]
    ),
    // MARK: - API documentation

    // Emits the OpenAPI document from the route table, and measures fixture coverage.
    //
    // Its own target rather than part of BBHTTPAPI: nothing the server does at runtime
    // depends on it, and the server binary should not carry a document generator. It
    // depends on BBHTTPAPI (for the table) and nothing else that BBHTTPAPI does not
    // already pull in.
    .target(
      name: "BBOpenAPI",
      // BBLicenseModel for `SubscriptionTier` and `LicenseLinks`: the 402 a gated route
      // answers names the tier it wants and the two URLs it sends people to, and both
      // are declared there rather than restated here.
      dependencies: ["BBCore", "BBRouteContract", "BBHTTPAPI", "BBAuth", "BBLicenseModel"],
      // Inferred payload schemas, generated by `bb-openapi infer-schemas` and
      // committed. A RESOURCE rather than a read of Fixtures/ because the app renders
      // this document too, and the corpus is not in the app bundle. See FixtureSchemas.
      resources: [.copy("Resources/schemas.json")],
      swiftSettings: swiftSettings
    ),

    .executableTarget(
      name: "OpenAPITool",
      dependencies: [
        "BBOpenAPI",
        // `OrderedJSON`, the document's ordered representation.
        "BBRouteContract",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
      ],
      swiftSettings: swiftSettings
    ),

    // MARK: - Generated documentation

    // Renders the reference tables in the documentation from the declarations they list, and
    // checks the committed text against them; see `Sources/BBDocs/GeneratedSections.swift`.
    // A library so `GeneratedDocsTests` runs the same check inside `swift test` that
    // `bb-docs check` runs. Nothing the server ships links it (`docs-generator-ships-nowhere`
    // in `Tools/package-graph/check.py`).
    .target(
      name: "BBDocs",
      dependencies: [
        "BBAudit", "BBBuiltIns", "BBCore", "BBEvents", "BBLintConfiguration", "BBMCP",
        "BBPrivateAPICatalog", "BBPushKit", "BBServiceKit", "BBSettings",
      ],
      swiftSettings: swiftSettings
    ),

    // `.swiftlint.yml` read in the shape it is written in, by the two readers that are not
    // SwiftLint: `bb-docs` and `SwiftLintConfigPolicyTests`. A leaf of its own because the
    // policy tests may not link `BBDocs`; nothing that ships links it (both rules in
    // `Tools/package-graph/check.py`).
    .target(name: "BBLintConfiguration", swiftSettings: swiftSettings),

    .executableTarget(
      name: "DocsTool",
      dependencies: [
        "BBDocs",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
      ],
      swiftSettings: swiftSettings
    ),

    .executableTarget(
      name: "ParityTool",
      dependencies: [
        "BBParity",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
      ],
      swiftSettings: swiftSettings
    ),
    .executableTarget(
      name: "AppcastTool",
      dependencies: [
        "BBUpdates", "BBCore",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
        .product(name: "Crypto", package: "swift-crypto"),
      ],
      swiftSettings: swiftSettings
    ),
    // The helper's dispatch machinery. The IMCore call sites cannot be tested without
    // Messages.app and SIP disabled; the runtime underneath them can be, and that is
    // where a mistake terminates the user's Messages rather than failing a request.
    .testTarget(
      name: "HelperTests",
      // BBTestCore for `SourceScanner` only: the policy scans read `Helper/` as text, and
      // nothing it links reaches the helper targets under test.
      dependencies: ["BlueBubblesHelper", "BBPrivateAPIContract", "HelperShared", "BBTestCore"],
      swiftSettings: swiftSettings
    ),
    // The CLI's own surface: which flags exist, and what `--set` turns into. A test
    // target CAN depend on an executable target, and doing so tests the real command
    // rather than a copy of its option list.
    .testTarget(
      name: "BlueBubblesServerTests",
      dependencies: [
        "BlueBubblesServer", "BlueBubblesServerCore",
        // `ImportSectionTests` names the sections an archive holds.
        "BBExport",
        // `MCPCommandTests` mints through the real registry over an in-memory database,
        // to hold what `mcp token create` writes to each stream.
        "BBAuth", "BBCore", "BBPersistence",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
      ],
      swiftSettings: swiftSettings
    ),
    .testTarget(
      name: "BBParityTests",
      dependencies: ["BBParity"],
      swiftSettings: swiftSettings
    ),
    // The managed-tool machinery. Driven against real files and real archives rather than
    // a mocked filesystem: the things worth testing here are what `tar` produces, what a
    // symlink swap does, and whether a digest mismatch is caught, none of which a double
    // would exercise.
    .testTarget(
      name: "BBToolingTests",
      // BBTestSupport for `RecordingAlerts`, for what discovery and pinning raise; BBBuiltIns
      // for `TailscaleLiveInstallTests`, which installs through the shipped manifest.
      dependencies: [
        "BBTooling", "BBServiceKit", "BBDiagnostics", "BBCore", "BBTestSupport", "BBHTTPClient",
        "BBBuiltIns",
      ],
      swiftSettings: swiftSettings
    ),
    .testTarget(
      name: "BBUpdatesTests",
      dependencies: [
        // `FixedEndpointTests` reads the feed and issuer BBSettings fixes.
        "BBUpdates", "BBCore", "BBTestCore", "BBSettings",
        .product(name: "Crypto", package: "swift-crypto"),
      ],
      swiftSettings: swiftSettings
    ),
    .testTarget(
      name: "BBIMessageTests",
      dependencies: [
        "BBIMessage", "BBIMessageModel", "BBPersistence", "BBCore", "BBSerialization",
        "BBTestCore",
        // `CommittedChatDB`, for a private copy of a committed chat.db.
        "BBTestSupport",
        .product(name: "GRDB", package: "GRDB.swift"),
      ],
      // Real Apple schemas, one database per supported macOS release, generated by
      // Tools/chatdb-fixtures/generate.py. Committed rather than generated at test
      // time: the generator is deterministic and needs Python, which the Swift test
      // run should not depend on. Excluded rather than bundled: every suite that
      // reads one, in this target and three others, reaches it by path in the tree
      // (`CommittedChatDB`), so a copy inside the test bundle had no reader.
      exclude: ["ChatDBFixtures"],
      swiftSettings: swiftSettings
    ),
    .testTarget(
      name: "BBHostInfoTests",
      dependencies: ["BBHostInfo"],
      swiftSettings: swiftSettings
    ),
    .testTarget(
      name: "BBMediaTests",
      dependencies: ["BBMedia"],
      swiftSettings: swiftSettings
    ),
    .testTarget(
      name: "BBSystemTests",
      dependencies: [
        "BBSystem", "BBHostInfo", "BBProxy", "BBServiceKit", "BBCore", "BBTestCore",
        "BBPrivateAPIContract",
        // The TLS provisioning suites: the PEM pair, a settings store scoped to the HTTP
        // service's real manifest, an in-memory secret store, and the alerts it raises.
        "BBCertificates", "BBSettings", "BBPersistence", "BBDiagnostics", "BBBuiltIns",
        "BBTestSupport",
        // `DaemonLedgerTests` hands the ledger a logger.
        .product(name: "Logging", package: "swift-log"),
        // The call-history tests build a synthetic CallHistoryDB to read back.
        .product(name: "GRDB", package: "GRDB.swift"),
      ],
      swiftSettings: swiftSettings
    ),
    .testTarget(
      name: "BBCertificatesTests",
      dependencies: [
        "BBCertificates",
        // `CertificateTests` reads back the extensions a generated certificate carries.
        .product(name: "X509", package: "swift-certificates"),
      ],
      swiftSettings: swiftSettings
    ),
    .testTarget(
      name: "BBGenmojiTests",
      dependencies: ["BBGenmoji"],
      swiftSettings: swiftSettings
    ),

    // The alternate payload codecs. `sealed-v2` is verified by decrypting what it
    // produced and by proving a tampered envelope fails closed: a codec checked only
    // against itself proves nothing.
    .testTarget(
      name: "BBCodecTests",
      dependencies: [
        "BBCore", "BBEvents",
        .product(name: "Crypto", package: "swift-crypto"),
      ],
      swiftSettings: swiftSettings
    ),

    // Push. The JWT and the Firebase security rules are the two things here that fail
    // silently and remotely, so both are pinned hard.
    .testTarget(
      name: "BBPushKitTests",
      // BBEvents for `SharedNotificationSinkTests`, which registers the push sink on a bus.
      dependencies: [
        "BBPushKit", "BBSettings", "BBCore", "BBTestCore", "BBHTTPClient", "BBEvents",
      ],
      swiftSettings: swiftSettings
    ),

    // The helper transports. The legacy wire format is a compatibility contract with a
    // binary we do not build, so its decoding rules are pinned rather than trusted.
    .testTarget(
      name: "BBPrivateAPITests",
      dependencies: [
        "BBPrivateAPI", "BBPrivateAPIContract", "BlueBubblesHelper", "BBTestCore", "BBCore",
        "BlueBubblesFaceTimeHelper", "HelperShared",
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOPosix", package: "swift-nio"),
        // `TransactionStore` is constructed with a logger, so the ordering tests
        // name one directly.
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    // The send path that works with SIP enabled, plus the macOS 26 chat-GUID migration.
    .testTarget(
      name: "BBAppleScriptTests",
      dependencies: [
        "BBAppleScript", "BBCore", "BBIMessage", "BBPersistence", "BBTestSupport",
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    // Replays recorded fixtures against the Swift server and diffs strictly in both
    // directions. This is what enforces the compatibility contract; see
    // `docs/agents/decisions/compatibility.md`.
    .testTarget(
      name: "CompatibilityTests",
      dependencies: [
        "BBHTTPServer", "BBTestCore",
        "BBParity", "BBHTTPAPI", "BBLicenseModel", "BBLicenseRuntime",
        "BBPrivateAPICatalog",
        // `RouteCatalog.routes`, every route the server can mount, which the replay
        // classifies by tier; see `ReplayTierSelection`.
        "BBOpenAPI",
        // The replay mounts the REAL router over the real handler registry, which
        // means it needs the composition root. A hand-rolled router would prove
        // that a hand-rolled router matches the fixtures.
        "BlueBubblesServerCore", "BBHandlers", "BBInterfaces", "BBAuth", "BBEvents",
        "BBSettings", "BBSerialization", "BBPersistence", "BBIMessage", "BBContacts",
        "BBSocketIO", "BBTooling", "BBSystem", "BBServiceKit", "BBDiagnostics",
        // The replay builds the shared services by hand, recorder and daemon ledger
        // included.
        "BBAudit", "BBProxy",
        // The replay publishes a stub Private API so the helper-backed routes are
        // diffed rather than refused: BBTestSupport for `FailingPrivateAPI` and the
        // contract for the payloads its closures return.
        "BBTestSupport", "BBPrivateAPIContract",
        .product(name: "Hummingbird", package: "hummingbird"),
        .product(name: "Logging", package: "swift-log"),
      ],
      resources: [.copy("Fixtures")],
      swiftSettings: swiftSettings
    ),

    // The property every sink relies on (a slow subscriber must not delay
    // message detection) is asserted here rather than assumed.
    .testTarget(
      name: "BBEventsTests",
      // BBTestSupport for `RecordingSink`, the bus's subscriber double; BBTestCore for
      // `waitUntil`, which watches one lane drain while another is held; BBDiagnostics for
      // the alert a persistently failing webhook raises.
      dependencies: [
        "BBCore", "BBDiagnostics", "BBEvents", "BBSerialization", "BBTestCore", "BBTestSupport",
        "BBHTTPClient",
      ],
      swiftSettings: swiftSettings
    ),

    // The generated document and the coverage report. What is asserted here is what
    // silently rots otherwise: that operation IDs stay unique as routes are added, that
    // the output is byte-stable across runs, and that every additive group reaches the
    // catalog rather than being quietly undocumented.
    .testTarget(
      name: "BBOpenAPITests",
      // BBInterfaces so the documented `POST message/query` examples can be run
      // through the parser the handler calls: `where` is SQL text in a hand-written
      // table, and a shape check cannot tell an accepted statement from a refused one.
      // BBLicenseModel for `SubscriptionSchemaTests`, which diffs the documented 402 reasons
      // against the ones `LicenseRefusal` can actually produce.
      dependencies: [
        "BBCore", "BBOpenAPI", "BBHTTPAPI", "BBInterfaces", "BBLicenseModel", "BBRouteContract",
        "BBTestCore",
      ],
      swiftSettings: swiftSettings
    ),

    // `bb-docs check` inside `swift test`, and the markers' own rules.
    .testTarget(
      name: "BBDocsTests",
      dependencies: ["BBDocs", "BBTestCore"],
      swiftSettings: swiftSettings
    ),

    // `ProtocolTests` used to hold both of the following. It was one target covering two
    // modules, which is how "where does this test go" stopped having an answer; see
    // CompositionTests above.
    .testTarget(
      name: "BBHTTPAPITests",
      // BBCore for `JSONValue`, which request validation reads; BBAuth for
      // `Scope` and `AuthenticatedPrincipal`, which the scope-enforcement tests build;
      // NIOCore for `ByteBuffer`, which `FileStreamingTests` reads chunks out of.
      dependencies: [
        "BBHTTPAPI", "BBCore", "BBAuth", "BBLicenseModel", "BBRouteContract",
        // `CapturingAuditor`, for what the authentication and license stages record.
        "BBTestSupport",
        .product(name: "NIOCore", package: "swift-nio"),
        // `ResponseCompressionTests` DECOMPRESSES what the server produced, so the
        // round trip is asserted rather than the header alone.
        .product(name: "CompressNIO", package: "compress-nio"),
        // `CacheValidationTests` reads the `ETag` and `Cache-Control` fields of a rendered
        // response by their `HTTPField.Name`.
        .product(name: "HTTPTypes", package: "swift-http-types"),
      ],
      swiftSettings: swiftSettings
    ),

    .testTarget(
      name: "BBSocketIOTests",
      dependencies: [
        "BBSocketIO", "BBAuth", "BBEvents", "BBSettings", "BBCore",
        // `CapturingAuditor`, for what a refused handshake records.
        "BBTestSupport",
        // `SocketPostBodyTests` builds the error `collect(upTo:)` raises at the limit.
        .product(name: "NIOCore", package: "swift-nio"),
        // `SocketReplayTests` decrypts `sealed-v2` replay frames with a real X25519 keypair.
        .product(name: "Crypto", package: "swift-crypto"),
      ],
      // Recorded Engine.IO/Socket.IO frames and typedstream payloads, diffed against
      // what this implementation produces.
      resources: [.copy("ProtocolFixtures")],
      swiftSettings: swiftSettings
    ),

    // The MCP protocol layer against a scripted data source, its adapter against the
    // committed chat.db fixture, and the conformance harness, which serves the endpoint on a
    // loopback port for the protocol's own conformance suite.
    .testTarget(
      name: "BBMCPTests",
      dependencies: [
        "BBMCP", "BBMedia", "BBTestSupport", "BBTestCore", "BBTestHTTP",
        "BBInterfaces", "BBIMessage", "BBContacts", "BBPersistence", "BBSerialization", "BBCore",
        // The conformance harness mounts the endpoint on a real listener.
        "BBHTTPAPI", "BBHTTPServer",
        // `MCPDocumentationTests` holds `docs/MCP.md` to the MCP service's manifest and its
        // reach field, which are the built-in manifests'.
        "BBBuiltIns", "BBServiceKit",
        // The bundle id that makes a row a poll.
        "BBPrivateAPIContract",
        // A license to refuse with, and one to run under.
        "BBLicenseModel",
        .product(name: "Hummingbird", package: "hummingbird"),
        .product(name: "HTTPTypes", package: "swift-http-types"),
        .product(name: "GRDB", package: "GRDB.swift"),
      ],
      swiftSettings: swiftSettings
    ),

    .testTarget(
      name: "BBHandlersTests",
      // Beyond the handlers themselves: `BBIMessage` and `BBSystem` for the
      // sticker-library tests (the row types come from the repository, the MIME
      // derivation from `FileTypes`), and `BBInterfaces` plus
      // `BBPrivateAPIContract` for the app-balloon refusal, which is interface
      // logic checked against the Polls bundle id in the contract.
      // `BBOpenAPI` so the response SHAPES a handler builds can be checked against
      // what the document declares. Nothing else connects the two: the schema tables
      // are hand-written for routes with no recorded fixture, so without a test that
      // executes the serializer they are testimony nothing cross-examines.
      dependencies: [
        "BBHandlers", "BBHTTPAPI", "BBCore", "BBIMessage",
        "BBInterfaces", "BBPrivateAPIContract", "BBOpenAPI", "BBRouteContract",
        // The two modules split out of `BBInterfaces`: the upload store a send body
        // names a file in, and the app-database repositories a handler reads.
        "BBMedia", "BBAppStore",
        // `ContactSyncHandlerTests` drives the v2 contact handlers over a real index and
        // a picture store in a temporary directory.
        "BBContacts", "BBPersistence",
        // The route suites serve a hand-built handler registry through the real router:
        // the listener comes from `BBTestHTTP`, the fakes from `BBTestSupport`, and the
        // parameter-parity scans read the tree through `BBTestCore`.
        "BBTestHTTP", "BBTestSupport", "BBTestCore",
        "BBSerialization", "BBAppleScript", "BBAuth", "BBSettings",
        // The value types the v2 response pins project: an alert, a subscription, a
        // FaceTime cleanup and a call-log entry.
        "BBDiagnostics", "BBLicenseModel", "BBFaceTime", "BBSystem",
        // `DeviceRegistrationTests` posts a codec declaration to `fcm/device` (the
        // capabilities it reads back are BBEvents', listed below), and the credential
        // store the push routes compose is BBPushKit's.
        "BBPushKit",
        // The suites that serve the routed handlers on a real listener: the socket's two
        // transports, the listener's signal ownership, its port per account, and HTTPS and
        // wss on one port (`TLSTests`: its NIO client completes a TLS handshake and then stops
        // reading, the one way to make a listener's stop meet a peer that never answers
        // close_notify).
        // All of them reach this target through `BBTestHTTP` already.
        "BBSocketIO", "BBHTTPServer", "BBEvents", "BBCertificates",
        // `CapabilityRouteTests` counts the catalog's capabilities in the route's answer.
        "BBPrivateAPICatalog",
        .product(name: "GRDB", package: "GRDB.swift"),
        .product(name: "Hummingbird", package: "hummingbird"),
        .product(name: "Logging", package: "swift-log"),
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOPosix", package: "swift-nio"),
        .product(name: "NIOSSL", package: "swift-nio-ssl"),
      ],
      swiftSettings: swiftSettings
    ),

    // The app's models and decisions on their own: a suite here names nothing from the
    // views or the composition root, so it builds without SwiftUI and without the server
    // wiring, and a change to a view never selects it.
    .testTarget(
      name: "BlueBubblesAppCoreTests",
      dependencies: [
        "BlueBubblesAppCore",
        // `TestSettings` and the waits, for the models attached to a real settings store.
        "BBTestSupport", "BBTestCore",
        "BBCore", "BBDiagnostics", "BBSettings", "BBServiceKit", "BBBuiltIns", "BBInterfaces",
        "BBAppStore", "BBAudit", "BBAuth", "BBContacts", "BBEvents", "BBIMessage", "BBMedia",
        "BBPersistence", "BBLicenseModel", "BBLicenseRuntime", "BBPrivateAPICatalog",
        "BBPushKit", "BBShortcuts", "BBSystem", "BBTooling",
        // `FeatureConditionsTests` builds a runtime state with a helper's report.
        "BBPrivateAPI", "BBPrivateAPIContract",
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),

    // The app layer's own tests, including the ones that stand an app model up against a
    // real server type or read the built-in manifests: `CompositionTests` does not link
    // the app, so anything naming an app type belongs here. A suite that needs only the
    // app's models and decisions goes in `BlueBubblesAppCoreTests`.
    .testTarget(
      name: "BlueBubblesAppTests",
      dependencies: [
        // `TestSettings` for the store each model under test is attached to, and
        // `SourceScanner`, which the app's policy scans read through.
        "BBTestSupport", "BBTestCore",
        "BBLicenseRuntime",
        "BBAppStore",
        "BlueBubblesApp", "BlueBubblesAppCore", "BlueBubblesServerCore", "BBBuiltIns",
        "BBHandlers", "BBInterfaces",
        // `PageModelsTests` and `StubServer` stand the Audit Log page's model up over a real
        // recorder.
        "BBAudit",
        // `APIDocsRelayPolicyTests` diffs the reference window's forbidden-header
        // list against `CORSHeaderPolicy.forbidden`, which is the point of it.
        "BBHTTPAPI",
        "BBAuth", "BBCore", "BBDiagnostics", "BBEvents",
        "BBServiceKit", "BBSettings", "BBSystem", "BBHostInfo",
        // `ConnectionMethodNeedsTests` builds the statuses a method's program can be in.
        "BBTooling",
        // `ServiceStateModelTests` follows a real, switched-off Private API runtime.
        "BBPrivateAPI",
        // `ArchiveModelTests` names the sections the export and import halves tick.
        "BBExport",
        // `FirebaseSetupModelTests` stands the model up against a real `PushInterface`
        // over an empty in-memory store: `PushCredentialStore` is a BBPushKit type,
        // and file inspection needs no network.
        "BBPersistence", "BBPushKit",
        // `StubServer` assembles a real `AppContext` for `AppModelStartTests` to start: the
        // contact index, the daemon ledger, the socket transport and the search index it is
        // built from.
        "BBContacts", "BBProxy", "BBSocketIO", "BBIMessage",
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: swiftSettings
    ),
  ]
)
