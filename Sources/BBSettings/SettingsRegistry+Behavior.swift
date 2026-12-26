//  SettingsRegistry+Behavior
//  How the server behaves once it is reachable: search, start-up, polling, the dock, the
//  Find My window and the landing page.
//
//  Its own file so a reader tuning the server opens these declarations and not the rest of
//  the registry. The lists that make a setting exist (`Settings.renderable`,
//  `Settings.hidden`) stay in `SettingsRegistry.swift`.

import Foundation

extension Settings {

  // MARK: - Behavior

  /// Whether this Mac keeps a searchable word list of message text.
  ///
  /// **Off, and the default is the feature's whole security posture.** With it off the
  /// server persists no message content anywhere.
  ///
  /// It exists because macOS 26 stopped populating `message.text`, so a SQL `LIKE` finds
  /// almost nothing sent since; an index of our own is the only route that does not need the
  /// Private API. A plain setting and NOT a `FeatureFlag`: it adds no endpoint a client can
  /// detect, and it is configured during onboarding.
  ///
  /// Turning it off is not a pause: `SearchIndexStore.destroy()` removes the file, because the
  /// copy the user is shown says so. See `docs/SEARCH.md`.
  package static let searchIndexEnabled = Setting<Bool>(
    "search_index_enabled", default: false,
    presentation: .init(
      label: "Message Search Index",
      // WHY is the section's subtitle and WHAT it holds is the status card under this row,
      // so the row says what turning it on does.
      help: "Reads your history once, here on this Mac. It takes about a minute, nothing "
        + "is uploaded, and turning it off deletes the index.",
      section: .features, control: .toggle, isInternal: true)
  )

  /// A real Double. The Electron default is the string "0.0" only to survive its own type
  /// coercion.
  package static let startDelay = Setting<Double>(
    "start_delay", default: 0,
    validate: { value in
      guard value >= 0, value <= 600 else {
        throw SettingsError.validationFailed(key: "start_delay", reason: "must be 0-600 seconds")
      }
    },
    presentation: .init(
      label: "Startup Delay",
      help: "Seconds to wait when the server starts by itself at login, so the network, a VPN "
        + "or an external disk can come up first. Starting it yourself never waits.",
      section: .advanced, control: .number(range: 0...600))
  )

  /// How many chat.db reads may be in flight at once.
  ///
  /// **One by default**: a single SQLite connection, every read serialized through it:
  /// HTTP routes, the change detector's poll and the app alike.
  /// `Tests/BBIMessageTests/ReadConcurrencyBenchmark.swift` measures what that costs.
  ///
  /// **Measured 2026-09-14: Apple silicon MacBook Pro, macOS 26.5.2, arm64, release build.**
  /// queue(1) held 559-592 queries/second at every concurrency level; pool(4) went from 550
  /// at one reader to 1,096 at sixteen. Pool memory was +0.0 MB against a 29.5 MB baseline.
  /// The conditions are stated because a number with no machine beside it cannot be checked.
  /// On a SATA or spinning disk, where a single connection waits on the disk far more, the
  /// pool should help more; nobody has measured that.
  ///
  /// It stays at one because changing it changes behavior on every existing install, and the
  /// numbers come from one synthetic workload (deep-offset paging over a single chat): raising
  /// the default needs evidence from real servers.
  package static let chatDatabaseReaders = Setting<Int>(
    "chat_db_readers", default: 1,
    application: .composition,
    presentation: .init(
      label: "Concurrent Database Readers",
      help: "How many message-database reads run at once. 1 is the safe default; raising it "
        + "helps when several clients are active, and costs memory per reader.",
      section: .advanced, control: .number(range: 1...8))
  )

  /// Also a real Int. Under the reference's coercion a value of 0 or 1 comes back as a Bool.
  ///
  /// The key is the Electron server's poll period. Here it is the period of the BACKUP
  /// check: `PRAGMA data_version` asked whether the file watcher missed a
  /// commit, and changes are detected by the watcher the moment the file is written. The
  /// minimum is 30 seconds because anything shorter is polling again; a legacy value below
  /// it is raised on migration, and `ChangeDetectionService` clamps whatever it reads.
  package static let dbPollInterval = Setting<Int>(
    "db_poll_interval", default: 30_000,
    validate: { value in
      guard value >= 30_000 else {
        throw SettingsError.validationFailed(
          key: "db_poll_interval", reason: "minimum is 30 seconds (30000ms)")
      }
    },
    presentation: .init(
      label: "Backup Check Interval (ms)",
      help: "How often the server double-checks the message database for a change the file "
        + "watcher missed. Changes are normally noticed the instant the file is written; "
        + "this only bounds how late a missed one can be. Minimum 30 seconds.",
      section: .advanced, control: .number(range: 30_000...600_000))
  )

  package static let autoCaffeinate = Setting<Bool>(
    "auto_caffeinate", default: false,
    presentation: .init(
      label: "Keep Mac Awake",
      help: "Stops this Mac from sleeping while the server runs, so it stays reachable. The "
        + "display can still turn off.",
      section: .features, control: .toggle))
  /// Off by default. Registering a login item is something a user opts into: a server that
  /// silently starts itself after an install is a surprise, and an unwelcome one on a Mac
  /// someone else also uses.
  package static let autoStartMethod = Setting<AutoStartMethod>(
    "auto_start_method", default: .none,
    presentation: .init(
      label: "Start at Login",
      help: "Runs the server automatically when you log in to this Mac.",
      section: .features,
      control: .picker(
        options: AutoStartMethod.choices.map { .init(value: $0.rawValue, label: $0.label) }
      )
    ))
  package static let startMinimized = Setting<Bool>(
    "start_minimized", default: false,
    presentation: .init(
      label: "Start Minimized",
      help: "When the server starts at login, it opens in the Dock instead of showing its window.",
      section: .features, control: .toggle))
  package static let hideDockIcon = Setting<Bool>(
    "hide_dock_icon", default: false,
    presentation: .init(
      label: "Hide Dock Icon",
      help: "Runs from the menu bar only. Open the window again from the menu bar icon.",
      section: .features, control: .toggle))
  package static let dockBadge = Setting<Bool>(
    "dock_badge", default: true,
    presentation: .init(
      label: "Show Dock Badge",
      help: "Shows the number of unread alerts on the Dock icon.",
      section: .features, control: .toggle))
  package static let autoLockMac = Setting<Bool>(
    "auto_lock_mac", default: false,
    presentation: .init(
      label: "Lock Mac on Start",
      help: "Locks the screen when the server starts within five minutes of the Mac booting, "
        + "so a Mac that logs in by itself after a restart is not left unlocked.",
      section: .features, control: .toggle))
  /// OFF. Launching another application is not something a server does to someone's Mac
  /// without being asked, and on most supported releases it buys nothing anyway.
  ///
  /// What it does: opens FindMy.app so it rewrites the caches under
  /// `~/Library/Caches/com.apple.findmy.fmipcore` that `BBSystem.FindMy` reads. What it does
  /// NOT do, whatever the name suggests:
  ///
  /// - **Nothing for friends.** `FindMyInterface.refreshFriends` runs `throughMessages`
  ///   against the helper injected into Messages. FindMy.app is not a helper host — see
  ///   `HelperHost`, which is Messages and FaceTime — so whether it is running is irrelevant.
  /// - **Nothing on Sequoia or newer.** Apple encrypted `Devices.data` in 15, so
  ///   `FindMy.cacheIsEncrypted` makes `/findmy/devices` answer `null` whatever the cache
  ///   holds. The refresh it triggers cannot be read back.
  ///
  /// That leaves Sonoma device caches, which is a real but narrow use, and is why the switch
  /// survives rather than the behavior being deleted.
  ///
  /// The reference's key of this name means something else: it gates whether a FRIENDS
  /// refresh may open the app when the friends cache is empty, on a path entirely below this
  /// server's floor. Nothing here reproduces that.
  package static let openFindMyOnStartup = Setting<Bool>(
    "open_findmy_on_startup", default: false,
    presentation: .init(
      label: "Open FindMy on Startup",
      help: "Opens the FindMy app when the server starts, so it refreshes the device cache "
        + "this server reads. Does nothing on macOS 15 and newer, where Apple encrypts that "
        + "cache, and nothing for Find My friends on any release.",
      section: .advanced,
      control: .toggle
    ))
  /// What `GET /` answers. Not found by default, so the root says nothing about what is
  /// listening; see `RootPathResponse`.
  package static let rootPathResponse = Setting<RootPathResponse>(
    "root_path_response", default: .notFound,
    presentation: .init(
      label: "Server Root",
      help: "What a request for the server's bare address gets. No BlueBubbles client reads "
        + "it, and Not Found answers as though nothing were there.",
      section: .advanced,
      control: .picker(
        options: RootPathResponse.allCases.map { .init(value: $0.rawValue, label: $0.label) })
    ))

  /// The HTML file served at `GET /` when `rootPathResponse` is `.customPage`.
  ///
  /// `LandingHandlers` reads it, and `LandingPageFile` decides what it may name.
  package static let landingPagePath = Setting<String>(
    "landing_page_path", default: "",
    validate: { path in
      guard !path.isEmpty, let reason = LandingPageFile.refusal(forPath: path) else { return }
      throw SettingsError.validationFailed(key: "landing_page_path", reason: reason)
    },
    presentation: .init(
      label: "Custom Landing Page",
      help: "An .html file served at the server's root address when Server Root is Custom Page. "
        + "Anyone who reaches the server can read it, without a password.",
      section: .advanced,
      control: .path(fileExtensions: LandingPageFile.extensions.sorted())
    ))
}
