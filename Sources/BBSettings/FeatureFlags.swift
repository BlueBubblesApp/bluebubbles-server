//  FeatureFlags
//  Capabilities that ship switched off.
//
//  WHY THIS IS NOT JUST `Setting<Bool>`
//  It is one underneath: a flag is a boolean setting with a `feature_` key, stored, layered
//  and overridable exactly like every other. What the wrapper adds is three things a bare
//  setting cannot express:
//
//    1. THEY ARE ENUMERABLE. `Features.all` is the list, so the server can report which
//       capabilities exist and which are on without anyone maintaining a second copy. A
//       client that wants to explain "location sharing is available but disabled" needs that
//       list; deriving it by grepping the settings registry for a prefix would work right up
//       until someone names a setting `feature_` for another reason.
//
//    2. THEY CARRY A REASON. Not help text for a form; the reason a capability is off, in a
//       sentence a person can act on. It is shown in the settings UI, returned by the
//       capability endpoint, and put into the error when a route refuses. Those three
//       explanations agreeing is the whole point: a flag whose "why" lives only in a code
//       comment gets turned on by someone who never read it.
//
//    3. THEY ARE ALL DEFAULT-OFF, AND THAT IS CHECKED. `FeatureFlagTests` asserts it. A flag
//       that shipped on by accident is indistinguishable from a feature, and the default
//       route table has to stay identical to the Node server's.
//
//  A flag is NOT a settings toggle by another name. Use one when a capability is complete but
//  should not be reachable yet, because it is unproven, because it changes what the API
//  exposes, or because it does something the user needs to consent to knowingly. Anything a
//  user is expected to configure as part of ordinary setup is a plain setting and belongs in
//  `SettingsRegistry`.

import BBCore
import Foundation

package struct FeatureFlag: Sendable, Hashable, Identifiable {

  /// Stable identifier, without the `feature_` prefix. This is what appears in the
  /// capability report, so it is API and must not be renamed.
  package let id: String

  /// One line: what turning this on gives you.
  package let summary: String

  /// Why it is off. Written for the person deciding whether to turn it on, and surfaced
  /// verbatim when a route refuses, so it has to read as an explanation, not a scold.
  package let rationale: String

  package let section: SettingSection

  /// Whether what the flag gates is built only into a development build. Such a flag has no
  /// row in a release build: a switch that turns on nothing reads as a feature that is
  /// broken. It is still declared there, so a value already stored is kept.
  package let isDevelopmentOnly: Bool

  package init(
    id: String, summary: String, rationale: String, section: SettingSection = .features,
    isDevelopmentOnly: Bool = false
  ) {
    self.id = id
    self.summary = summary
    self.rationale = rationale
    self.section = section
    self.isDevelopmentOnly = isDevelopmentOnly
  }

  /// The persisted key. Prefixed so a flag is recognizable in an exported config and in a
  /// support conversation without cross-referencing anything.
  package var key: String { "feature_\(id)" }

  /// The backing setting.
  ///
  /// Built here rather than stored so a flag cannot be declared with a default of `true`:
  /// there is no parameter for it. That is the constraint the tests assert, expressed in
  /// the type instead of only in a test.
  package var setting: Setting<Bool> {
    Setting<Bool>(
      key, default: false,
      // A flag decides which route GROUPS are mounted, which is settled when the
      // composition is assembled.
      application: .composition,
      presentation: .init(
        label: summary,
        help: rationale,
        section: section,
        control: .toggle,
        isInternal: isDevelopmentOnly && !BuildFlavor.isDevelopment
      )
    )
  }

  package static func == (lhs: FeatureFlag, rhs: FeatureFlag) -> Bool { lhs.id == rhs.id }
  package func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

package enum Features {

  /// The FindMy surface that goes beyond what the previous server had: status, per-person
  /// refresh, and asking someone to share.
  ///
  /// Off by default for the same reason every additive group is: a default-configured
  /// server's route table has to match the Node server's exactly, and these paths are
  /// visible to anyone who probes for them.
  package static let findMy = FeatureFlag(
    id: "findmy_enhanced",
    summary: "Enhanced Find My",
    rationale: "Adds Find My status, per-person location refresh, and location-share "
      + "requests. Off by default because it adds endpoints the previous server did "
      + "not have, which a client can detect.",
    section: .findMy
  )

  /// Sharing THIS MAC's location out. Opt-in rather than merely additive: the position IMCore
  /// shares is the Mac's, not that of the device that asked, so a client's "share my location"
  /// would share where the Mac sits, indefinitely.
  ///
  /// Requires `findMy` as well: the sharing routes live inside the same group.
  ///
  /// **The routes it gates are `#if DEBUG` and are not in a release build**
  /// (`AdditiveRoutes.findMySharing`). The flag stays because it still gates them in a
  /// development build, and deleting a declared flag strands a value already stored.
  package static let findMyLocationSharing = FeatureFlag(
    id: "findmy_location_sharing",
    summary: "Find My location sharing",
    rationale: "Development only: the routes this would enable are not built into a "
      + "release server. The location shared is THIS MAC's, not the location of the "
      + "device that asked, and nothing can change it, so a phone asking to share its "
      + "location would instead share wherever this Mac sits, indefinitely.",
    section: .findMy,
    isDevelopmentOnly: true
  )

  package static let all: [FeatureFlag] = [
    findMy, findMyLocationSharing,
  ]

  package static func flag(id: String) -> FeatureFlag? {
    all.first { $0.id == id }
  }

  /// Keys for the settings registry's migration list.
  package static var allKeys: [String] { all.map(\.key) }
}

// MARK: - Reading

extension SettingsStore {

  /// Whether a capability is switched on.
  ///
  /// Reads through the ordinary settings layers, so a flag can be forced on for one run
  /// from the command line without persisting it, which is how these are meant to be
  /// tried before being committed to.
  package func isEnabled(_ flag: FeatureFlag) -> Bool {
    get(flag.setting)
  }

  /// Every flag with its current state, for the capability report.
  package func featureStates() -> [FeatureFlag: Bool] {
    Dictionary(uniqueKeysWithValues: Features.all.map { ($0, get($0.setting)) })
  }
}
