//  SettingsView
//  The settings screen, generated from the registry.
//
//  ONE row view plus a handful of bespoke ones, driven by the `SettingPresentation` each
//  setting already declares. A component per setting means adding a setting is also
//  remembering to add a component, and settings end up that no screen shows.
//
//  Here, declaring a setting with a presentation IS adding it to this screen.
//
//  See `.claude/docs/architecture.md`.

import BBCore
import BBPrivateAPI
import BBPrivateAPICatalog
import BBSettings
import BlueBubblesAppCore
import SwiftUI

struct SettingsView: View {

  @Bindable var model: AppModel

  /// What state the Private API is in, which the features card, the SIP note and the status
  /// card all follow; see `PrivateAPIPresence` for why three states and not two. Read off the
  /// model, never mirrored: the card once published it back up into a copy here.
  private var presence: PrivateAPIPresence { model.privateAPIPresence }

  var body: some View {
    Group {
      if model.settings.isAvailable || model.settingsTab.drawsWithoutServer {
        page
      } else {
        ServerStoppedNotice(
          server: model.serverControl, placement: .page(symbol: "gearshape"),
          purpose: "view and change settings")
      }
    }
    // Over the content, not beside it: the page scrolls underneath the bar.
    .overlay(alignment: .bottom) {
      FloatingBar(
        selection: $model.settingsTab,
        items: SettingsTab.allCases.map { tab in
          FloatingBarItem(
            value: tab,
            title: tab.title,
            symbol: tab.symbol,
            // Permissions live in settings rather than the sidebar, and this badge is the
            // one signal telling someone to look.
            badge: tab == .permissions ? model.permissions.unsatisfiedRequiredCount : 0
          )
        },
        // NOT collapsed on a timer, unlike the log-level filter this control is shared
        // with. There the bar is a secondary choice over content that scrolls beneath it;
        // here it IS the navigation, across seven tabs. Someone who arrives on General and
        // reads for five seconds was left with a pill saying "General" and had to hover it
        // to learn that Security exists.
        minimizeAfter: nil
      )
    }
  }

  /// The tab's blocks, each drawn by the one exhaustive switch below; see `SettingsTab.blocks`.
  ///
  /// Reached only with settings available, or on a tab that draws without a server: the
  /// `Group` in `body` shows the stopped notice otherwise.
  private var page: some View {
    let tab = model.settingsTab
    let renderable = Dictionary(
      Settings.renderableSections.map { ($0.section, $0.settings) },
      uniquingKeysWith: { first, _ in first })
    return SettingsPage(bottomInset: FloatingBar<SettingsTab>.reservedHeight) {
      ForEach(tab.blocks(placingUnclaimed: Array(renderable.keys)), id: \.self) { block in
        switch block {
        case .section(let section):
          // A section whose every member is internal renders nothing rather than an empty
          // card: the helper dylib paths on Advanced are that case.
          if let settings = renderable[section] {
            SettingsSection(section.title, subtitle: section.summary) {
              DividedForEach(settings) { setting in
                SettingRow(setting: setting, model: model)
              }
            }
          }
        case .panel(let panel):
          self.panel(panel)
        }
      }
    }
  }

  /// One bespoke panel. Exhaustive, so a panel added to `SettingsPanel` does not compile until
  /// it is drawn here, and `SettingsTabTests` proves it is placed on exactly one tab.
  @ViewBuilder
  private func panel(_ panel: SettingsPanel) -> some View {
    switch panel {
    case .privateAPIStatus:
      // SIP is said once at the top rather than repeated per toggle. NOTHING on this tab
      // works without it disabled: every switch here injects a dylib, and a user who has not
      // done that will otherwise turn one on, see it fail, and have no idea the two are
      // connected.
      FeatureAvailabilityView(
        presence: presence,
        conditions: model.featureConditions(on: PrivateAPICapability.currentMacOSMajor))
      // Whether the SIP note is drawn at all depends on the helper as well as on SIP; see
      // `PrivateAPIPrerequisite.isShown`.
      if model.privateAPIPrerequisite.isShown(alongside: presence) {
        PrivateAPIPrerequisiteNote(prerequisite: model.privateAPIPrerequisite)
      }
      // And the connection status is only worth showing once there is a connection to have
      // an opinion about. Switched off, it would explain at length that nothing has been
      // injected, on a page already saying what injecting it would get you.
      if presence.showsStatusCard {
        PrivateAPIStatusCard(serviceState: model.serviceState)
      }
    case .messageSearch: MessageSearchSection(model: model)
    case .httpListener: HTTPSettingsSection(model: model)
    case .notificationDelivery: NotificationDeliverySection(model: model)
    case .securityAdministration:
      SecurityAdministration(
        accessControl: model.accessControl, server: model.serverControl, pages: model.pages)
    case .faceTimeMaintenance: FaceTimeMaintenance(model: model)
    case .serverArchive: ServerArchiveSection(archive: model.archive, server: model.serverControl)
    case .groupChatShortcut: GroupChatShortcutSection(model: model)
    case .setup: SetupSection(onboarding: model.onboarding, server: model.serverControl)
    case .permissions:
      PermissionsSettings(
        permissions: model.permissions, server: model.serverControl, relaunch: model.relaunch)
    case .subscription: SubscriptionSettings(model: model)
    }
  }
}

/// One setting, rendered from its declared presentation.
///
/// What the row DOES (reading, revealing a secret, committing, keeping an unsaved edit,
/// flashing a tick) is its `FieldEditor`, the same lifecycle the service form runs per field.
/// What it SHOWS is decided by `SettingRowState`, built from the editor on every render. Each
/// control is its own view (`SettingControls.swift`, and `SecretField` for a secret) handed a
/// binding and a commit.
struct SettingRow: View {

  let setting: AnySetting
  let model: AppModel

  /// Built on the row's first draw and never on a redraw: built in `init` as `@State`, a
  /// throwaway editor (and its `OwnedTask`) was allocated per row on every pass of the page.
  @BuiltOnce private var editor: FieldEditor<SettingBox>
  /// Where the value came from: an override makes the row read-only.
  @State private var source: SettingSource = .declaredDefault
  /// The switch to tell somebody to turn on; see `SettingRowState.blockingRequirement`.
  @State private var blockingRequirement: AnySetting?
  /// The field being edited, by setting key; nil when none is. Focus leaving it is its
  /// commit.
  @FocusState private var editing: String?

  init(setting: AnySetting, model: AppModel) {
    self.setting = setting
    self.model = model
    _editor = BuiltOnce(wrappedValue: model.pages.settingEditor(setting))
  }

  // A SECRET IS READ WHEN SOMEBODY ASKS FOR IT, AND NOT BEFORE.
  //
  // The editor's `load()` reads every other setting; for a secret it asks `presence`
  // instead, which answers "something is stored" without touching the value. Two reasons,
  // and the second is the one that was actually biting:
  //
  //   1. A read is not free and not silent. On the legacy Keychain — which is every
  //      unsigned development build, and any install whose items predate the entitlement —
  //      `kSecReturnData` raises the system access panel when the item's ACL does not
  //      already trust this binary, and an ad-hoc rebuild invalidates that trust every
  //      time. Opening the Connection tab meant a panel per secure field, before anyone had
  //      asked to see anything.
  //   2. `OnboardingView` already works this way and says why (`Sources/BlueBubblesApp/CLAUDE.md`):
  //      the stored password is never read back into a field, because that puts a real
  //      secret in a plain `@State` String for the life of the view.
  //
  // So the resting state of a secure field is bullets it did not read, and the eye is a
  // LOAD (`FieldEditor.reveal`), not a mask toggle. `SettingRowState.secretFootnote` says so
  // in words, because a field showing bullets it did not read is indistinguishable from one
  // showing nothing.

  // TEXT IS EDITED AS A DRAFT AND COMMITTED ON RETURN OR FOCUS LOSS, not per keystroke.
  //
  // Binding a field straight to a write saves once per character. For `server_address` that
  // announces a half-typed address to Firebase as the server's real address. The password
  // is worse: every prefix is written, the short ones bounce off `PasswordPolicy`, and the
  // first prefix long enough to PASS becomes the live password and disconnects every client,
  // then the next keystroke does it again.
  //
  // Commit-on-blur rather than a debounce, because a debounce still writes prefixes; it only
  // writes fewer of them. And rather than a Save button, because the field is one of thirty
  // on a page and macOS already means "committed" by Enter and by clicking away.
  //
  // And NOT on the way out. Leaving the page with an edit uncommitted keeps the edit
  // (`FieldEditor.keep`) rather than writing it, because a row being torn down is the one
  // place that cannot show what a write refused: a rejected password would sit in a field
  // nobody can see, saved as far as anyone could tell. It comes back with the row, under
  // "Not saved yet", where Return or clicking away commits it and a refusal is shown.

  /// Everything the row decides, from what the editor holds.
  private var state: SettingRowState {
    var state = SettingRowState(setting: setting)
    state.value = editor.stored
    state.source = source
    state.draft = editor.draft
    state.numberDraft = Int(editor.draft) ?? 0
    state.blockingRequirement = blockingRequirement
    state.error = editor.error
    state.pending = editor.pending
    state.secretPresence = editor.secretPresence
    return state
  }

  var body: some View {
    let state = state
    Group {
      if state.isCustom {
        // A bespoke row lays itself out: it may need more than one control, or a second
        // line of its own, so it is given the whole width and supplies its own label. The
        // shared footnotes still apply, and are rendered underneath.
        VStack(alignment: .leading, spacing: 6) {
          SettingCustomControl(setting: setting, model: model, selection: state.displayValue) {
            value in
            commit(.string(value))
          }
          .disabled(state.isLocked)
          ForEach(state.footnotes) { note in note }
        }
        // No vertical padding here: every bespoke row is built from `SettingsRow`, which
        // already carries the row rhythm.
        .frame(maxWidth: .infinity, alignment: .leading)
      } else {
        // Two columns (label and explanation on the left, control on the right) rather than
        // a control with its help crushed underneath. The help text is often the difference
        // between a setting someone changes confidently and one they leave alone.
        SettingsRow(
          title: setting.presentation.label,
          help: setting.presentation.help,
          footnotes: state.footnotes,
          controlWidth: state.reservesControlColumn ? SettingsMetrics.controlWidth : nil
        ) {
          control
            // A value set on the command line or in the YAML file cannot be usefully changed
            // here: `write` targets the persisted layer, which the override outranks, so the
            // save would appear to succeed and change nothing. The other half is a row whose
            // parent switch is off: see `readRequirements`.
            .disabled(state.isLocked)
            .labelsHidden()
        }
      }
    }
    // Read when the row appears, and again on every write to its own key for a row that
    // follows it (`SettingRowState.followsOwnValue`). Then the edit it was holding when it
    // was last torn down, if there is one.
    .task(id: ownVersion) {
      await load()
      editor.restoreKeptDraft()
    }
    .task(id: requirementsVersion) { await readRequirements() }
    .onDisappear { editor.keep(self.state.uncommittedText) }
    // Focus loss is a commit. Clicking away from a field is how macOS says "done with this
    // one", and it is the case a Save button would exist to catch.
    .onChange(of: editing) { previous, now in
      if previous != nil, now == nil { commitDraft() }
    }
  }

  /// The row's control, from the shared vocabulary (`FieldControl`), drawn by the one
  /// renderer the service form uses too.
  private var control: some View {
    FieldControlView(
      control: FieldControl(setting.presentation.control),
      inputs: FieldInputs(
        draft: $editor.draft, focus: $editing, focusKey: setting.key,
        justSaved: editor.justSaved, submit: commitDraft,
        isOn: optimistic(default: .bool(false)).switchPosition,
        choice: optimistic(default: .string("")).choice,
        number: numberDraft, step: { commit(.int($0)) },
        stored: editor.stored?.stringValue ?? "",
        secret: SecretInputs(
          presence: editor.secretField(fallback: "Not set"),
          reveal: editor.reveal, forget: editor.forget,
          generator: setting.presentation.canGenerate
            ? .serverPassword(make: { PasswordPolicy.generate() }, onGenerated: commitDraft)
            : nil)))
  }

  /// A number row's draft as a number. The draft is its digits, so the kept-draft and
  /// unsaved-edit rules are the text rules.
  private var numberDraft: Binding<Int> {
    Binding(
      get: { Int(editor.draft) ?? 0 },
      set: { editor.draft = String($0) }
    )
  }

  /// A switch or picker's binding: the value being written shows until the write ends, and
  /// a refused one snaps back beside the error. Text fields never go through this; see the
  /// draft comment above.
  private func optimistic(default fallback: SettingBox) -> Binding<SettingBox> {
    .optimistic(editor.stored ?? fallback, pending: $editor.pending) { newValue in
      await save(newValue)
    }
  }

  /// Moves on every write to this row's own key, for a row that follows it; constant
  /// otherwise. Read only when it can move, because reading it is what subscribes.
  private var ownVersion: UInt64 {
    let keys = state.followedKeys
    return keys.isEmpty ? 0 : model.settings.version(of: keys)
  }

  /// Moves on every write to a switch this row hangs off. Constant for the settings that
  /// declare none, which is nearly all of them, so those subscribe to nothing.
  private var requirementsVersion: UInt64 {
    let keys = state.requirementKeys
    return keys.isEmpty ? 0 : model.settings.version(of: keys)
  }

  // MARK: - Reading

  private func load() async {
    do {
      // Not over the field being typed in: see `FieldEditor.load`.
      try await editor.load(keepingDraft: editing != nil)
      // A secret's source comes from its presence: `source` would resolve the value to
      // answer, which is the read being avoided. An override is a lookup in two
      // dictionaries, and everything else is the persisted layer or nothing.
      source =
        setting.isSecret
        ? editor.secretPresence.source ?? .declaredDefault
        : try await model.settings.source(setting)
    } catch {
      editor.report(error)
    }
  }

  /// Reads the switches this row hangs off: the whole chain, not just the parent.
  ///
  /// `auto_install_hour` hangs off the automatic install, which hangs off the daily check,
  /// and a row that read one link would draw itself live under a switch that is grayed out.
  /// Which switch to name is `Settings.blockingRequirement`'s decision. Followed rather than
  /// read once (`requirementsVersion`), because the switches are rows on this same page,
  /// usually directly above: reading once meant turning the FaceTime Private API on and
  /// watching the four rows under it stay gray until the tab was left and re-entered.
  private func readRequirements() async {
    let chain = Settings.requirementChain(for: setting)
    guard !chain.isEmpty else { return }
    do {
      var values: [String: Bool] = [:]
      for parent in chain {
        // A parent of some other type answers nil and is treated as on, which cannot
        // happen: `SettingDependencyTests` refuses a non-Bool parent.
        values[parent.key] = try await model.settings.read(parent).boolValue ?? true
      }
      blockingRequirement = Settings.blockingRequirement(for: setting) {
        values[$0] ?? true
      }
    } catch {
      editor.report(error)
    }
  }

  // MARK: - Writing

  /// Writes the draft, if it actually differs from what is stored.
  private func commitDraft() {
    guard let newValue = state.draftToCommit else { return }
    commit(newValue)
  }

  private func commit(_ newValue: SettingBox) {
    Task { await save(newValue) }
  }

  /// Writes, then reads the row again so its source and value are the store's. A refusal is
  /// the validator's own sentence under the row; see `FieldEditor.save`.
  private func save(_ newValue: SettingBox) async {
    await editor.save(newValue)
    await load()
  }
}
