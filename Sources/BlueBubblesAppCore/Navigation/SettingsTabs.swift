//  SettingsTabs
//  How the settings screen is divided.
//
//  One scrolling page of eleven sections was a page nobody read to the bottom of. Splitting it
//  means deciding what belongs together, which is a judgment this file states once rather than
//  leaving implicit in the order settings happen to be declared in.
//
//  Permissions live here rather than in the sidebar. They ARE settings (the answer to "what is
//  this app allowed to do on this Mac") and a top-level page for them put a permanent row in
//  the sidebar for something most people touch once during setup.
//
//  Deliberately NOT a View, so the mapping can be asserted from a test process. Touching a
//  SwiftUI `View` type from a test traps; the same reason `AlertActionRouting` is its own file.
//
//  A tab is a list of BLOCKS, the generated registry sections and the bespoke panels in the
//  order the page draws them. The page switches over a block exhaustively, once, so placing a
//  panel is a line here and a panel added to `SettingsPanel` does not compile until it is
//  drawn; `SettingsTabTests` proves each panel is placed exactly once. It was eleven
//  `settingsTab ==` comparisons on the view, one spliced into the generated loop, and
//  nothing said a panel appeared once, or at all.
//
//  See `docs/agents/architecture.md` and `docs/AUTH.md`.

import BBSettings

/// A settings panel drawn by its own view rather than generated from the registry.
package enum SettingsPanel: CaseIterable, Hashable {
  /// What the Private API gets you, the SIP note when it applies, and the connection status
  /// once there is one: `FeatureAvailabilityView` and the two cards it decides.
  case privateAPIStatus
  /// Message search's switch and the state of its index: `MessageSearchSection`.
  case messageSearch
  /// The HTTP listener's own settings: `HTTPSettingsSection`.
  case httpListener
  /// Push and ntfy, each with a way into its configuration: `NotificationDeliverySection`.
  case notificationDelivery
  /// Which keychain holds the secrets: `KeychainStatusSection`.
  case keychainStatus
  /// Certificates, blocks and the allowlist: `SecurityAdministration`.
  case securityAdministration
  /// Clearing the FaceTime links the Private API makes: `FaceTimeMaintenance`.
  case faceTimeMaintenance
  /// Export and import: `ServerArchiveSection`.
  case serverArchive
  /// The Shortcut that creates group chats without the Private API: `GroupChatShortcutSection`.
  case groupChatShortcut
  /// Running setup again: `SetupSection`.
  case setup
  /// The native grants: `PermissionsSettings`.
  case permissions
  /// The license and what it buys: `SubscriptionSettings`.
  case subscription
  /// Restarting, the converted-attachment cache, and erasing everything: `MaintenanceSection`.
  case maintenance
}

/// One block of a settings tab, in the order the tab draws them.
package enum SettingsBlock: Hashable {
  /// A registry section's generated rows.
  case section(SettingSection)
  case panel(SettingsPanel)
}

/// No raw value: the case is the identity, and the title is a label that can be reworded
/// without renaming what a tab is selected or routed by.
package enum SettingsTab: CaseIterable, Identifiable, Hashable {
  case general
  case connection
  case privateAPI
  case notifications
  case security
  case permissions
  /// The subscription, and the key that buys it.
  ///
  /// Its own tab rather than a card under General: a person arrives at this one for one
  /// reason, and it is the one page in the app that answers "what am I paying for".
  case subscription
  case advanced

  package var id: Self { self }

  package var title: String {
    switch self {
    case .general: "General"
    case .connection: "Connection"
    case .privateAPI: "Private API"
    case .notifications: "Notifications"
    case .security: "Security"
    case .permissions: "Permissions"
    case .subscription: "Subscription"
    case .advanced: "Advanced"
    }
  }

  package var symbol: String {
    switch self {
    case .general: "gearshape"
    case .connection: "network"
    case .privateAPI: "wand.and.rays"
    case .notifications: "bell"
    case .security: "lock.shield"
    case .permissions: "hand.raised"
    case .subscription: "star.circle"
    case .advanced: "wrench.and.screwdriver"
    }
  }

  /// What this tab draws, in order: its registry sections and its panels.
  ///
  /// Named explicitly rather than derived, because the grouping is editorial: the three
  /// helper-backed sections sit on the Private API tab not because of anything in their
  /// declarations but because that is what someone looking for them would consider them
  /// part of. `SettingSection` and `SettingsPanel` cases, and `SettingsTabTests` proves every
  /// section and every panel is claimed exactly once, so one that is added and not placed
  /// fails the suite rather than silently falling through.
  package var blocks: [SettingsBlock] {
    switch self {
    // Message search directly under Features rather than after every section on the tab,
    // which would put Updates between a capability and the settings it belongs with. It
    // draws its own switch (`MessageSearchPanel`), because the switch and the state it turns
    // on are one thing to read: as a row in Features with its status in a section further
    // down, neither half was found.
    case .general:
      [
        .section(.features), .panel(.messageSearch), .section(.updates),
        .panel(.groupChatShortcut), .panel(.setup),
      ]
    // The listener, under the connection settings rather than among them: what it binds to
    // and whether it terminates TLS are the HTTP service's configuration, not two more ways
    // of reaching this server.
    case .connection: [.section(.connection), .panel(.httpListener)]
    // Grouped by the APP each block configures, not by the mechanism they share. Every
    // setting here does the same thing under the hood (inject a dylib and talk to it) so a
    // "Private API" section listing all of them told the user nothing about which app a
    // toggle affected. New hosts get a section of their own rather than another line in a
    // shared list. Find My belongs here for the same reason the other two do: its routes
    // require the helper, so it is a third app whose Private API surface is configured.
    //
    // The features card FIRST: "what does this get me" is the question somebody arrives
    // with, and it is the one that makes the rest of the page worth reading. The FaceTime
    // maintenance follows the toggles that produce the links it clears.
    case .privateAPI:
      [
        .panel(.privateAPIStatus), .section(.messages), .section(.faceTime),
        .section(.findMy), .panel(.faceTimeMaintenance),
      ]
    // The whole tab is the panel: ntfy's settings live in the ntfy integration, and the
    // generated section draws nothing at all.
    case .notifications: [.section(.notifications), .panel(.notificationDelivery)]
    // Certificates, blocks and the allowlist, under the settings that cause them. Where the
    // password and keys are kept sits straight under the settings that store them.
    case .security:
      [.section(.security), .panel(.keychainStatus), .panel(.securityAdministration)]
    // Native grants, not stored settings: this tab has no registry sections at all.
    case .permissions: [.panel(.permissions)]
    // The five license settings are all hidden: a key is pasted into a field the page owns,
    // and the other four are bookkeeping nobody edits. So this tab draws no registry
    // sections either.
    case .subscription: [.panel(.subscription)]
    // The helper dylib paths are every member of `.privateAPI`, all internal, so that
    // section never renders; it is placed here so the placement is stated rather than
    // falling through. The archive is here because carrying a server's configuration to
    // another Mac is not something anybody does by accident, and maintenance, with the
    // reset at its foot, for the same reason.
    case .advanced:
      [
        .section(.advanced), .section(.debug), .section(.privateAPI), .panel(.serverArchive),
        .panel(.maintenance),
      ]
    }
  }

  /// Whether the tab draws anything without a running server. Permissions reads this Mac's
  /// grants, not the server's settings, so it is the one that does.
  package var drawsWithoutServer: Bool { self == .permissions }

  /// The registry sections this tab shows, in the order it shows them.
  package var sections: [SettingSection] {
    blocks.compactMap { block in
      if case .section(let section) = block { return section }
      return nil
    }
  }

  /// The panels this tab shows, in the order it shows them.
  package var panels: [SettingsPanel] {
    blocks.compactMap { block in
      if case .panel(let panel) = block { return panel }
      return nil
    }
  }

  /// What the page draws for this tab: `blocks`, and on Advanced any of `renderable` that no
  /// tab names, so a section the registry adds and nobody places still appears rather than
  /// vanishing (`containing(section:)` is the same fallback). `SettingsTabTests` proves no
  /// section is in that state today.
  package func blocks(placingUnclaimed renderable: [SettingSection]) -> [SettingsBlock] {
    guard self == .advanced else { return blocks }
    let claimed = Set(Self.allCases.flatMap(\.sections))
    let unclaimed = SettingSection.allCases.filter {
      renderable.contains($0) && !claimed.contains($0)
    }
    return blocks + unclaimed.map(SettingsBlock.section)
  }

  /// The tab a section belongs to.
  ///
  /// Still TOTAL, with Advanced as the fallback, even though `SettingsTabTests` proves every
  /// case is claimed: a section added to the registry and forgotten here would otherwise
  /// vanish from the app entirely (a setting that exists, is saved, is read by the server,
  /// and has no screen) and the test only runs once someone runs it.
  package static func containing(section: SettingSection) -> SettingsTab {
    allCases.first { $0.sections.contains(section) } ?? .advanced
  }
}
