//  ServiceManifest
//  What a service or plugin declares about itself, before any of its code runs.
//
//  Everything a service is: what it does, what it needs, what it may touch, what it can be
//  configured with: is DATA rather than code. That is the constraint the whole design hangs
//  on, and it is worth being explicit about why: a third-party plugin's manifest will arrive
//  as JSON from somewhere untrusted, and if first-party services describe themselves with
//  Swift closures then plugins can never express the same things. So a manifest holds no
//  behavior. Behavior lives in the `Service` implementation; the manifest is what the host
//  reads to decide whether to run it at all, and what to show a user before they agree.
//
//  Services are the seeded plugins: same manifest, same validation, same entitlement rules,
//  distinguished only by shipping enabled and being trusted enough to hold core entitlements.
//  If the built-in set cannot be expressed in this model, the model is wrong, which is why
//  every existing service declares one.
//
//  Third-party plugins are planned, NOT a capability. Nothing loads an external
//  manifest: `ServiceManifest` is deliberately not `Codable`, there is no loader and no
//  registration path for a service the compiler has not seen, and `Service.init(host:)`
//  requires a Swift type. So the "arrives as JSON from somewhere untrusted" argument above
//  describes what this model is BUILT FOR rather than what happens: worth knowing before
//  reading the validation as if it were guarding a live input surface.
//
//  What the validation earns its keep on is the built-in set: `ManifestValidator` runs over
//  every shipped manifest at start-up and catches malformed identifiers, entitlements a
//  built-in may not hold, dependency cycles, form fields with duplicate or dangling keys, and
//  tools declared without a verifiable build. Those are real failures it has to catch whether
//  or not a plugin ever loads.
//
//  THIS SURFACE TAKES NO SPECULATIVE CAPABILITY. A new entitlement kind, manifest field or
//  descriptor case goes in when a BUILT-IN service is blocked without it, never because a
//  future plugin might want it: every line here is paid for by the built-ins that have to
//  declare, validate and test against it, for a boundary no process boundary enforces. A part
//  that nothing exercises may be deleted, as the per-service settings migrations were, with
//  one exception: the plugin boundary itself (`isBuiltIn`, the entitlements reserved for
//  built-ins, `Codable` on the nested types) is kept on purpose, because it is what the loader
//  will be built against. Fixing a bug is always fair game.
//
//  What is kept is kept because it is used: `ProxyServices` models connection methods as
//  manifest-described services rather than an enum, which keeps every connection method
//  generic rather than subclassed, and is the only reason a third-party tunnel would be
//  expressible at all.
//
//  Making plugins real means: `Codable` on this type and everything it contains (its nested
//  types already are), a loader that validates BEFORE anything is constructed, and a decision
//  about what an untrusted manifest is allowed to declare.
//
//  See `.claude/docs/decisions/architecture.md`, `.claude/docs/architecture.md` and
//  `docs/EVENTS.md`.

import Foundation

// MARK: - Identity

/// A stable, reverse-DNS identifier: `app.bluebubbles.proxy.zrok`.
///
/// Distinct from the display name on purpose, and also the registry's key. This is what the settings
/// namespace and every granted entitlement key on, so it must never change: renaming it
/// orphans the plugin's stored configuration and silently re-prompts for permissions the user
/// already granted.
package struct ServiceIdentifier: Hashable, Sendable, RawRepresentable, CustomStringConvertible {
  package let rawValue: String
  package init(rawValue: String) { self.rawValue = rawValue }
  package init(_ rawValue: String) { self.rawValue = rawValue }
  package var description: String { rawValue }

  /// The last path component: `zrok` for `app.bluebubbles.proxy.zrok`.
  ///
  /// This is what `server/info` reports as `proxy_service`, and clients branch on those short
  /// strings, so it must not change.
  package var shortName: String {
    rawValue.split(separator: ".").last.map(String.init) ?? rawValue
  }

  /// The settings namespace this identifier owns.
  ///
  /// Every key a service writes without an entitlement lives under here, which is what makes
  /// "your own settings" enforceable rather than a convention: ownership is decided by the
  /// key's prefix, not by who happens to be asking.
  package var settingsNamespace: String { "\(rawValue)." }

  /// Whether this is a plausible identifier at all.
  ///
  /// Checked at load rather than trusted, because a third-party manifest supplies it: an id
  /// containing a path separator or a wildcard would let a plugin claim a namespace that is
  /// not its own.
  package var isWellFormed: Bool {
    !rawValue.isEmpty
      && rawValue.count <= 128
      && rawValue.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" }
      && !rawValue.hasPrefix(".")
      && !rawValue.hasSuffix(".")
      && !rawValue.contains("..")
  }
}

// MARK: - Category

/// What KIND of thing this is, for grouping and for exclusivity.
///
/// A closed enum rather than free text. Free text fragments immediately: "Reverse Proxy",
/// "reverse-proxy", "Proxy", and the UI groups on this, so three spellings become three
/// sections containing one item each.
package enum ServiceCategory: String, Sendable, CaseIterable, Codable {
  /// Publishes a reachable address for this server: ngrok, Cloudflare, zrok, LAN, dynamic DNS.
  case reverseProxy = "reverse-proxy"
  /// Delivers events outward: webhooks, ntfy, push.
  case eventSink = "event-sink"
  /// Sends or manipulates messages.
  case messaging
  /// Reads from or watches the message database.
  case messageSource = "message-source"
  /// Contacts, avatars, identity.
  case contacts
  /// The API surface itself: the HTTP server and the event socket.
  case networking
  /// Talks to the operating system: permissions, sleep, login items.
  case system
  /// Anything else a third party builds.
  case integration

  /// The glyph for a service in this category that declares none of its own.
  package var symbol: String {
    switch self {
    case .reverseProxy: "network"
    case .eventSink: "bell"
    case .messaging: "message"
    case .messageSource: "tray.full"
    case .contacts: "person.crop.circle"
    case .networking: "point.3.connected.trianglepath.dotted"
    case .system: "gearshape"
    case .integration: "puzzlepiece.extension"
    }
  }

  /// Whether only ONE service in this category may run at a time.
  ///
  /// This generalizes what `proxy_service` already does by hand. Two reverse proxies would
  /// each publish a different `server_address` and fight over it: last writer wins, which
  /// presents as an address that changes on its own. Event sinks are the opposite: webhooks,
  /// ntfy and push are all expected to run together, and forcing a choice there would be
  /// removing a feature.
  package var isExclusive: Bool {
    switch self {
    case .reverseProxy: true
    case .eventSink, .messaging, .messageSource, .contacts, .networking, .system,
      .integration:
      false
    }
  }

  /// One line explaining what belongs in this group, shown under the section header.
  package var summary: String {
    switch self {
    case .reverseProxy:
      "How clients reach this server. Only one can be active at a time."
    case .eventSink:
      "Where this server sends events as they happen. Any number can run together."
    case .messaging:
      "Sending messages and managing chats."
    case .messageSource:
      "Reading and watching the message database."
    case .contacts:
      "Turning phone numbers and addresses into names."
    case .networking:
      "The interfaces clients talk to. These are what the server IS; they cannot be "
        + "switched off."
    case .system:
      "How this server behaves on this Mac."
    case .integration:
      "Everything else."
    }
  }

  package var displayName: String {
    switch self {
    case .reverseProxy: "Connection Method"
    case .eventSink: "Notifications & Webhooks"
    case .messaging: "Messaging"
    case .messageSource: "Message Database"
    case .contacts: "Contacts"
    case .networking: "Networking"
    case .system: "System"
    case .integration: "Integrations"
    }
  }
}

// MARK: - Entitlements

/// Something a service asks permission to do, shown to the user before they agree.
///
/// **Operations, not secrets.** The most important rule here, and the one that is easy to get
/// backwards: there is no entitlement that hands over the server password, an ngrok key, or
/// any other credential. A service that needs to check a password gets
/// `.authenticateRequests` and asks the host to do the comparison, so a hostile or merely
/// compromised plugin never holds the secret at all. `readSettings` REFUSES secret keys at
/// validation time for the same reason.
///
/// Phrased for a person, because the whole point is that a user reads these and decides.
/// A macOS permission a service needs, why it needs it, and how much it matters.
///
/// **A permission is never a boundary BETWEEN services, and cannot become one.** macOS grants
/// TCC permissions to an APPLICATION, not to code within it: once the user gives BlueBubbles
/// Full Disk Access, every line in the process has it. Nothing here can prevent a service from
/// benefiting from a grant it never declared.
///
/// **That is a different claim from "not enforced", and conflating the two reads a live gate
/// as decoration.** `.required` IS enforced, at the one place it can be:
/// `ServiceRegistry.performStart` checks each `requiredPermissions` entry before the instance
/// is made and returns early, leaving the service inactive with a stated reason, rather than
/// starting something that cannot work. `.recommended` and `.feature` gate nothing. A grant is
/// routed back by `ServiceRegistry.permissionsGranted(_:)`, from this same declaration, so a
/// refused service starts when the permission arrives.
///
/// What every requirement is for, gate or not, is the thing the user actually needs: knowing,
/// before they enable something, what it will be able to reach. It is shown on a service's
/// page today, and it is what a third-party plugin's approval screen will be built from. That
/// makes accuracy a correctness property whatever the requirement: a manifest that
/// under-declares is a manifest that lies to the person deciding whether to trust it.
///
/// A struct rather than an enum on purpose. Permissions gain attributes over time: a
/// deep link, a minimum OS, a "this one needs a relaunch" flag, and a struct absorbs those
/// without breaking every exhaustive `switch` a plugin author wrote against last year's
/// version.
package struct ServicePermission: Hashable, Sendable, Codable {

  package let id: PermissionID
  /// Whether the service simply cannot run without it, runs in a reduced form, or needs it
  /// only for one named feature.
  package let requirement: PermissionRequirement
  /// THIS service's reason, in its own words, not the permission's generic description.
  ///
  /// "so it can watch your message database for new messages" says something the app-wide
  /// catalog entry for Full Disk Access cannot: which of the things that permission allows
  /// is the one this service actually does. Required to be non-empty, because a permission
  /// with no stated reason is one a user can only refuse or blindly accept.
  package let purpose: String

  package init(_ id: PermissionID, _ requirement: PermissionRequirement, purpose: String) {
    self.id = id
    self.requirement = requirement
    self.purpose = purpose
  }

  /// One sentence for the permissions list.
  ///
  /// Takes a resolver, unlike `Entitlement.userFacingDescription`, because a permission has
  /// no storage key to name it by: its human title lives in the layer that can probe it, and
  /// a manifest must be describable without importing that layer. An unrecognized id renders
  /// as its raw identifier rather than vanishing from the list.
  package func userFacingDescription(namingPermission resolve: (PermissionID) -> String) -> String {
    let name = resolve(id)
    return switch requirement {
    case .required: "\(name): required, \(purpose)"
    case .recommended: "\(name): optional, \(purpose)"
    case .feature(let feature): "\(name): needed for \(feature), \(purpose)"
    }
  }
}

package enum Entitlement: Hashable, Sendable, Codable {
  /// Read specific settings belonging to someone else. Non-secret keys only.
  case readSettings(keys: Set<String>)
  /// Write specific settings belonging to someone else.
  ///
  /// Deliberately separate from reading: writing `server_address` redirects every client,
  /// which is a hijack, while reading it is harmless.
  case writeSettings(keys: Set<String>)
  /// Read message content from the database.
  case readMessages
  case sendMessages
  case readContacts
  case receiveEvents(names: Set<String>)
  /// Make outbound network connections to the named hosts.
  ///
  /// Hosts rather than a blanket flag: "connects to api.ngrok.com" is something a user can
  /// judge, "uses the network" is not.
  case network(hosts: Set<String>)
  /// Run a bundled or downloaded executable: the tunnels all need this.
  case spawnProcess
  /// Ask the host whether a presented credential is valid, WITHOUT being given the
  /// credential. See the note above; this is the shape every secret-adjacent need should
  /// take.
  case authenticateRequests
  /// Read and write files under the service's own storage directory. Its own only.
  case ownStorage

  /// One sentence, written for the person deciding.
  ///
  /// A SETTING IS NAMED BY ITS STORAGE KEY, deliberately, not by its settings-screen label.
  /// The key is unique, exists for every setting (most keys a service writes have no screen),
  /// and is the string the reader meets in the config file, in `--set`, in the API and in the
  /// logs. A label is presentation: rewording a settings row would quietly change what this
  /// list claims a service can touch. `Settings.label(forKey:)` serves the restart notice, a
  /// different reader with a different question.
  package var userFacingDescription: String {
    func named(_ keys: some Sequence<String>) -> String {
      keys.sorted().joined(separator: ", ")
    }

    return switch self {
    case .readSettings(let keys):
      "Read these server settings: \(named(keys))"
    case .writeSettings(let keys):
      "Change these server settings: \(named(keys))"
    case .readMessages:
      "Read your messages, including their contents"
    case .sendMessages:
      "Send messages as you"
    case .readContacts:
      "Read your contacts"
    case .receiveEvents(let names):
      names.isEmpty
        ? "Receive all server events"
        : "Receive these events: \(names.sorted().joined(separator: ", "))"
    case .network(let hosts):
      "Connect to \(hosts.sorted().joined(separator: ", "))"
    case .spawnProcess:
      "Run a program on this Mac"
    case .authenticateRequests:
      "Check whether a password is correct (without being able to read it)"
    case .ownStorage:
      "Store files of its own"
    }
  }

  /// Whether this is one a user should look twice at. Drives emphasis in the UI.
  package var isSensitive: Bool {
    switch self {
    case .readMessages, .sendMessages, .readContacts, .writeSettings, .spawnProcess: true
    case .readSettings, .receiveEvents, .network, .authenticateRequests, .ownStorage: false
    }
  }
}

// MARK: - Configuration form

/// One element of a service's settings form, including display elements that carry no value,
/// so an explanation (what a zrok account token is) need not be smuggled into a field's help.
package enum FormElement: Sendable, Codable, Equatable {
  case field(FieldDescriptor)
  /// A section title.
  case header(String)
  /// A section title whose contents start folded away.
  ///
  /// Everything `.header` is, plus the one thing it could not say: that what follows is
  /// tuning most people should never have to look at. Without it "Advanced" is just a word
  /// above a card that is always open, which labels the options rather than getting them out
  /// of the way, and a connection method's form is read by people whose only goal is to
  /// pick one and move on.
  ///
  /// A separate case rather than an associated flag on `.header`, because `FormElement` is
  /// `Codable` and part of the surface a third-party manifest is written against: adding a
  /// payload to an existing case breaks decoding of every manifest already published against
  /// the old shape, while adding a case leaves them decoding exactly as before.
  case collapsedHeader(String)
  /// Body text. A minimal Markdown subset (`**bold**`, `*italic*`, `[text](url)`) is
  /// rendered; anything else is shown literally rather than interpreted, so a manifest
  /// cannot inject arbitrary presentation.
  case paragraph(String)
  /// Secondary, smaller text: a caveat or a hint.
  case note(String)
  case divider
}

/// A rule a field's value must satisfy before it is stored.
///
/// **Data rather than a closure, for the same reason `FieldCondition` is: a third-party
/// manifest has to be able to express it.** That rules out handing each service a validator
/// function, and it is why this carries a pattern instead.
///
/// The rule it exists for is zrok's reserved share name, which zrok states as "must be
/// lowercase alphanumeric, between 4 and 32 characters in length, screened for profanity".
/// Without it, an invalid name is accepted by the form, refused by zrok, and reported only
/// as an alert: on one Mac a `bb-test` typed into that field produced 175 failed reserve
/// attempts in 71 seconds behind a drawer nobody had open.
///
/// The profanity screen is deliberately NOT modeled. It is zrok's list, it is not published,
/// and a guess at it would refuse names zrok accepts. This checks what can be checked and
/// leaves the rest to the server, which is why a failure from zrok still has to be reported.
package struct FieldValidation: Sendable, Codable, Equatable {
  /// An `NSRegularExpression` the whole value must match. Anchoring is the pattern's job.
  package let pattern: String
  /// What is wrong, in the user's terms. Shown under the field, so it says what a valid
  /// value looks like rather than naming the rule that refused it.
  package let message: String
  /// Whether an empty value is acceptable, which for an optional field it usually is:
  /// zrok generates a name when none is given, so empty means "you choose" and not "invalid".
  package let allowsEmpty: Bool

  package init(pattern: String, message: String, allowsEmpty: Bool = true) {
    self.pattern = pattern
    self.message = message
    self.allowsEmpty = allowsEmpty
  }

  /// The reason this value is unacceptable, or nil when it is fine.
  ///
  /// A pattern that does not compile answers nil: a manifest with a bad rule must not make
  /// its field impossible to fill in, which would be a worse failure than the one this
  /// prevents. The rule is then simply not enforced, and the service still reports what its
  /// own backend says.
  package func failure(for value: String) -> String? {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return allowsEmpty ? nil : message }
    guard let expression = try? NSRegularExpression(pattern: pattern) else { return nil }
    let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
    let match = expression.firstMatch(in: trimmed, options: [.anchored], range: range)
    // `.anchored` pins the START only, so the match must also reach the end, or `bb-test`
    // passes on the strength of its first two characters.
    guard let match, match.range == range else { return message }
    return nil
  }
}

package struct FieldDescriptor: Sendable, Codable, Equatable {
  /// Unique within the service. The stored key is `<service id>.<key>`, assembled by the
  /// host: a manifest never supplies a fully-qualified key, which is what stops one
  /// service from declaring a field in another's namespace.
  package let key: String
  package let label: String
  package let help: String?
  package let kind: FieldKind
  /// Stored in the Keychain rather than the database, and redacted everywhere.
  package let isSecret: Bool
  /// Stored and shown normally, but withheld from anything built to leave this Mac: the value
  /// says how to reach this server. See `Setting.isConfidential`, which this mirrors. A
  /// built-in needs it: the audit log forwards
  /// settings changes to a syslog receiver, and a tunnel's public hostname must not go with
  /// them.
  package let isConfidential: Bool
  /// The service will not start without it.
  package let isRequired: Bool
  /// Shown only when another field in the same form has a given value.
  ///
  /// Data rather than a closure so a third-party manifest can express it. zrok is the
  /// motivating case: the reserved name only makes sense once "reserve a tunnel" is on, and
  /// showing it unconditionally invites people to fill in a field that does nothing.
  package let visibleWhen: FieldCondition?

  /// Shown but NOT editable when another field has a given value.
  ///
  /// Distinct from `visibleWhen` on purpose. Hiding a field answers "what can I change?";
  /// graying one out answers "why can't I change this?", and the second question is the one
  /// a user asks when a control they remember has stopped working. Cloudflare's config-file
  /// mode is the motivating case: the tunnel's own `config.yml` owns those settings, and a
  /// field that vanished would look like a bug.
  package let disabledWhen: FieldCondition?
  /// Why the field is disabled, shown in its place.
  ///
  /// Required in practice: a grayed-out control with no explanation is worse than no
  /// control, because it looks broken rather than deliberate.
  package let disabledReason: String?

  package let validation: FieldValidation?

  package init(
    key: String,
    label: String,
    help: String? = nil,
    kind: FieldKind,
    isSecret: Bool = false,
    isConfidential: Bool = false,
    isRequired: Bool = false,
    visibleWhen: FieldCondition? = nil,
    disabledWhen: FieldCondition? = nil,
    disabledReason: String? = nil,
    validation: FieldValidation? = nil
  ) {
    self.key = key
    self.label = label
    self.help = help
    self.kind = kind
    self.isSecret = isSecret
    self.isConfidential = isConfidential
    self.isRequired = isRequired
    self.visibleWhen = visibleWhen
    self.disabledWhen = disabledWhen
    self.disabledReason = disabledReason
    self.validation = validation
  }
}

/// What kind of control a field is, and what values it accepts.
package enum FieldKind: Sendable, Codable, Equatable {
  case text(placeholder: String? = nil)
  /// Multi-line free text.
  case paragraph
  case number(range: ClosedRange<Int>? = nil)
  case decimal(range: ClosedRange<Double>? = nil)
  /// - Parameter default: what an install starts with, seeded on first run, because an unset
  ///   flag reads as `false` and a toggle whose safe position is ON has to be able to say so.
  case toggle(default: Bool = false)
  case date
  case select(options: [FieldOption])
  case multiSelect(options: [FieldOption])
  /// A filesystem path, with a chooser.
  case path
  case url
  /// Which server events a delivery target receives.
  ///
  /// Stored as the comma-separated wire form the event sinks use, where `*` means everything
  /// INCLUDING events a later server version adds, which a `multiSelect` over the known event
  /// names cannot express.
  ///
  /// A field a BUILT-IN needs, under the rule at the top of this file: ntfy is an event sink whose configuration IS an
  /// event subscription, and it cannot describe itself without this.
  case eventSubscription
}

package struct FieldOption: Sendable, Codable, Equatable {
  package let value: String
  package let label: String
  package init(value: String, label: String) {
    self.value = value
    self.label = label
  }
}

/// "Show this field only when another one has this value."
package struct FieldCondition: Sendable, Codable, Equatable {
  package let field: String
  package let equals: String
  /// Further values that also reveal the field.
  ///
  /// A single `equals` could not describe a form with three modes where one input belongs to
  /// two of them: Cloudflare's public hostname is needed by a token tunnel and by an
  /// imported configuration, but not by a quick tunnel.
  package let orEquals: [String]

  package init(field: String, equals: String, orEquals: [String] = []) {
    self.field = field
    self.equals = equals
    self.orEquals = orEquals
  }

  /// Whether a sibling field's current value reveals this one.
  ///
  /// The single place the rule lives, so the form and the required-field check cannot come to
  /// different conclusions about whether the user was ever asked for something.
  package func isSatisfied(by value: String) -> Bool {
    value == equals || orEquals.contains(value)
  }

  // Decoded by hand purely so `orEquals` may be absent. A manifest written against the
  // one-value shape is still valid and still decodes; synthesized conformance would reject it
  // for a missing key.
  private enum CodingKeys: String, CodingKey {
    case field, equals, orEquals
  }

  package init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    field = try container.decode(String.self, forKey: .field)
    equals = try container.decode(String.self, forKey: .equals)
    orEquals = try container.decodeIfPresent([String].self, forKey: .orEquals) ?? []
  }
}

// MARK: - The manifest

package struct ServiceManifest: Sendable {

  package let id: ServiceIdentifier
  /// Shown in lists and section headers.
  package let name: String
  /// One line, shown next to the name.
  package let summary: String
  /// What it does, in a paragraph or two. Shown before a user enables it.
  package let details: String
  package let category: ServiceCategory
  /// An SF Symbol name, shown wherever the service is offered as a choice.
  ///
  /// On the manifest rather than in a switch over identifiers in the app: a picker that
  /// chose glyphs by built-in id would show a third-party connection method a generic one
  /// while the registry ran it like any other. Defaults to the category's glyph.
  package let symbol: String
  /// The service's own version, for display and for update decisions.
  package let version: String
  /// Services that must be running first. The registry topologically sorts these and
  /// refuses a cycle at launch.
  package let dependencies: [ServiceIdentifier]
  /// Everything it may do beyond its own namespace. Deny by default: an entitlement that is
  /// not listed is not available, and asking at runtime fails rather than prompting.
  package let entitlements: [Entitlement]
  /// The macOS permissions it needs, and for `.required` a gate on starting at all:
  /// `ServiceRegistry.performStart` refuses a service whose required permission is missing
  /// and records why. `.recommended` and `.feature` are declarations only. See
  /// `ServicePermission` for what a permission can and cannot be.
  package let permissions: [ServicePermission]
  /// Its configuration form. Keys are relative to the service's own namespace.
  package let settings: [FormElement]
  /// The typed handles for the form's fields, which is how the service names one.
  ///
  /// A type rather than a list because the handles are reached by key path
  /// (`\ZrokFields.accountToken`), so a read of a field the set does not declare does not
  /// compile. `ManifestValidator` holds the set to the form in both directions. Nil for a
  /// manifest with no fields. See `ManifestField`.
  package let fieldSet: (any ServiceFields.Type)?
  /// External programs this needs, declared as data so a plugin can need one too.
  ///
  /// The host installs, verifies, version-checks and updates whatever is listed here; the
  /// service asks for a path and gets one. See `ToolRequirement` for why this is a
  /// declaration rather than a downloader compiled into each service.
  package let tools: [ManagedToolDescriptor]
  /// Seeded services ship enabled and may hold core entitlements. Third-party plugins are
  /// neither, which is the only place the two are treated differently.
  package let isBuiltIn: Bool
  /// Whether this has an Integrations switch of its own, in `disabled_services`.
  ///
  /// Some services exist only to carry out a setting: Keep Awake holds a power assertion
  /// when `auto_caffeinate` is on, Start at Login registers a login item when
  /// `auto_start_method` is set. A switch for those gave each a SECOND on/off state that did
  /// not agree with the first, and Permissions is worse: it tracks what macOS has granted, so
  /// "disable" is not a thing it can meaningfully do.
  ///
  /// They are still services: they have a lifecycle and dependencies, they are just not
  /// things a user installs, enables or configures. The setting is the control.
  ///
  /// False does not mean unfindable. One that can be in a state a person has to act on is
  /// still listed, with the setting as its only control: see `IntegrationCatalog.settingControl`
  /// in the app, which is where that is decided, since no other reader needs a field for it.
  package let isUserManageable: Bool
  /// Whether this connection method reaches a THIRD PARTY to become reachable.
  ///
  /// True for a tunnel: ngrok, Cloudflare, zrok and Tailscale each open a session with
  /// somebody else's infrastructure and hold it open, so the session dropping is a thing
  /// that happens to them and "Connected" is a true thing to say.
  ///
  /// False for Local Network and Custom URL, and the distinction is the SESSION rather than
  /// how public the address is. Custom URL may well publish a public one — a Dynamic DNS
  /// hostname, a static address, something in front of a router — but this server does not
  /// reach anything to make that so: the record is maintained by the person or their
  /// router, and all the method does is say where clients should look. There is nothing to
  /// be connected to, and nothing that can disconnect.
  ///
  /// **Declared rather than inferred, and that is the point of it existing.** The obvious
  /// heuristic is "does it run a program", read off `tools` or `.spawnProcess`, and it gets
  /// Custom URL wrong in one direction and would get a future toolless tunnel wrong in the
  /// other. This codebase has already been bitten once by exactly that inference: an
  /// `OnboardingRules` method, since removed, classified LAN as a fixed address because it
  /// runs no binary, and the consequence was a desktop client never offered Firebase. A
  /// method knows what it does; asking it is cheaper than guessing from its shape.
  ///
  /// Meaningless outside `.reverseProxy`, and false there, which is why it needs no
  /// validation: nothing asks it of a service that is not a connection method.
  ///
  /// A field a built-in needs, not one a hypothetical plugin might want: the rule in this
  /// file's header.
  package let connectsToExternalService: Bool
  /// Whether this can run at all on this host: a plugin built against a newer host API is
  /// refused rather than crashed into.
  package let minimumHostVersion: Int

  package init(
    id: ServiceIdentifier,
    name: String,
    summary: String,
    details: String = "",
    category: ServiceCategory,
    symbol: String? = nil,
    version: String = "1.0.0",
    dependencies: [ServiceIdentifier] = [],
    entitlements: [Entitlement] = [],
    permissions: [ServicePermission] = [],
    fields fieldSet: (any ServiceFields.Type)? = nil,
    settings: [FormElement] = [],
    tools: [ManagedToolDescriptor] = [],
    // DEFAULTS TO THE PRIVILEGED VALUE, which is the wrong direction for a trust flag and
    // is kept deliberately rather than by oversight.
    //
    // Every call site is in this repository and is a built-in, so the default is right for
    // all of them and removing it would be one edit per manifest asserting what is already
    // true. It is safe only because this type is NOT `Codable` and there is no
    // loader: a manifest cannot arrive from outside this binary, so nothing can decline to
    // state the flag and be trusted for it.
    //
    // **The day either changes, this default must go.** A decoded manifest omitting the key
    // would be trusted as a built-in, which is the one field where the generous answer is
    // the dangerous one. `ServiceManifest.swift`'s header keeps speculative fields out of
    // this surface; this is the same rule pointed at an existing one.
    isBuiltIn: Bool = true,
    isUserManageable: Bool = true,
    connectsToExternalService: Bool = false,
    minimumHostVersion: Int = ServiceManifest.hostAPIVersion
  ) {
    self.id = id
    self.name = name
    self.summary = summary
    self.details = details
    self.category = category
    self.symbol = symbol ?? category.symbol
    self.connectsToExternalService = connectsToExternalService
    self.version = version
    self.dependencies = dependencies
    self.entitlements = entitlements
    self.permissions = permissions
    self.fieldSet = fieldSet
    self.settings = settings
    self.tools = tools
    self.isBuiltIn = isBuiltIn
    self.isUserManageable = isUserManageable
    self.minimumHostVersion = minimumHostVersion
  }

  /// A minimal manifest, for tests and services with nothing to declare. The validator checks
  /// it like any other.
  package static func minimal(
    id: String,
    dependencies: [ServiceIdentifier] = [],
    category: ServiceCategory = .system,
    permissions: [ServicePermission] = []
  ) -> ServiceManifest {
    ServiceManifest(
      id: ServiceIdentifier(id),
      name: id,
      summary: "\(id) service.",
      category: category,
      dependencies: dependencies,
      permissions: permissions
    )
  }

  /// The host's plugin API version.
  ///
  /// Bumped when a change would break a plugin compiled against the old shape. A plugin
  /// declaring a higher `minimumHostVersion` than this is refused at load with a message
  /// naming the version it wants, rather than being started and failing somewhere strange.
  package static let hostAPIVersion = 1

  /// Every value field, flattened out of the form's display elements.
  package var fields: [FieldDescriptor] {
    settings.compactMap { if case .field(let field) = $0 { return field } else { return nil } }
  }

  package func tool(_ id: String) -> ManagedToolDescriptor? {
    tools.first { $0.id == id }
  }

  package func storageKey(for field: String) -> String {
    "\(id.settingsNamespace)\(field)"
  }

  /// Every key no service may be granted: the core secrets, and each manifest's secret
  /// fields under its own namespace.
  ///
  /// A service still reads ITS OWN secret fields (`SettingsScope` checks ownership first);
  /// what this closes is another service declaring one of them and being handed it.
  package static func secrets(core: Set<String>, of manifests: [ServiceManifest]) -> Set<String> {
    core.union(
      manifests.flatMap { manifest in
        manifest.fields.filter(\.isSecret).map { manifest.storageKey(for: $0.key) }
      })
  }

  /// The settings this service must be told about when they change: its own fields, and
  /// every core key it declared it READS.
  ///
  /// Derived from the declarations rather than listed beside them, so a service cannot read
  /// a setting it never watches or watch one it never reads.
  ///
  /// Keys the service declared it WRITES are deliberately not here. A service that watched
  /// what it writes would restart on its own writes: every connection method publishes
  /// `server_address`, and a restart on each publish is a loop.
  package var watchedSettingKeys: Set<String> {
    var keys = Set(fields.map { storageKey(for: $0.key) })
    var written: Set<String> = []
    for entitlement in entitlements {
      switch entitlement {
      case .readSettings(let read): keys.formUnion(read)
      case .writeSettings(let write): written.formUnion(write)
      default: break
      }
    }
    return keys.subtracting(written)
  }
}
