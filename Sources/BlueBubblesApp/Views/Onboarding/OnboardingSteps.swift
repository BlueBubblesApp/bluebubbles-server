//  OnboardingSteps
//  One view per step, each built from the screens the app already has.
//
//  Nothing here is a second copy of a settings control. The permission rows, the generated
//  setting rows, the service form, the tool installer, the Firebase page and the webhooks
//  page are the same views the sidebar reaches: embedded, so setup and settings cannot drift
//  apart. What this file adds is the framing: why the person is looking at it, and what to
//  do with it now.
//
//  The switch in `OnboardingStepView` is exhaustive over `OnboardingStep.ID`. A step added
//  to the catalog without a view here does not compile.

import BBBuiltIns
import BBCore
import BBServiceKit
import BBSettings
import BBSystem
import BlueBubblesAppCore
import BlueBubblesServerCore
import SwiftUI

/// Places inside a step that something outside it has to be able to scroll to.
///
/// A string rather than a view's static, because `OnboardingView` owns the `ScrollView` and
/// the step that draws the target is private to this file.
enum OnboardingAnchor {
  /// The managed-program panel on the connection step.
  ///
  /// The download button exists and is easy to miss: the method cards put it below the
  /// fold, and a footer saying the program is missing does not say there is anywhere to go.
  /// The gate blocks on it, which is what makes someone look; this is what means they do
  /// not have to look far.
  static let requiredProgram = "onboarding.connection.requiredProgram"

  /// A step the chosen method is waiting on a person for, on the connection step.
  ///
  /// The same complaint, one stage later. A sign-in link arrives seconds after a download
  /// finishes, from a daemon nobody is watching, and the person is looking at the program
  /// panel, so a link that appeared without moving anything was a link nobody saw.
  static let pendingStep = "onboarding.connection.pendingStep"
}

struct OnboardingStepView: View {
  let step: OnboardingStep.ID
  let model: AppModel
  @Binding var password: String
  @Binding var acknowledgedSkip: Bool
  @Binding var acknowledgedToolSkip: Bool
  let passwordRejection: String?
  let hasStoredPassword: Bool
  let saveError: String?
  let mcpToken: MCPTokenCreation

  var body: some View {
    switch step {
    case .welcome:
      // The step's own sentence, which the shell's header draws for every other step.
      WelcomeStep(purpose: model.onboarding.current.purpose(model.onboarding.selections))
    case .goals: GoalsStep(onboarding: model.onboarding)
    case .permissions: PermissionsStep(model: model, acknowledgedSkip: $acknowledgedSkip)
    case .password:
      PasswordCard(
        password: $password, rejection: passwordRejection, saveError: saveError,
        hasStoredPassword: hasStoredPassword)
    case .connection:
      ConnectionMethodCards(model: model, acknowledgedToolSkip: $acknowledgedToolSkip)
    case .firebase: FirebaseStep(model: model)
    case .webhooks: WebhooksView(model: model)
    case .api: APIStep(model: model)
    case .mcp: MCPStep(model: model, creation: mcpToken)
    case .privateAPI: PrivateAPIStep(model: model)
    case .search: SearchStep(model: model)
    case .groupShortcut: GroupShortcutStep(model: model)
    case .finish: FinishStep(model: model)
    }
  }
}

// MARK: - Welcome

/// The first thing a new install shows: the product, what it does in a sentence, and the
/// three things somebody wants to know before pressing Continue.
///
/// It draws its own heading (`OnboardingStep.drawsOwnHeading`): the logo and the name at a
/// size that says which app this is, where the shell's header would say "Welcome" in the
/// same type as "Permissions".
private struct WelcomeStep: View {
  let purpose: String

  var body: some View {
    VStack(spacing: 28) {
      VStack(spacing: 14) {
        BrandLogo(size: Self.logoSize)
          // The logo's own blue, behind it: the mark sits in light rather than on a flat
          // sheet.
          .shadow(color: Branding.tint.opacity(0.45), radius: 28, y: 10)
        VStack(spacing: 6) {
          Text("Welcome to \(Branding.name)")
            .font(.largeTitle.weight(.semibold))
          Text(purpose)
            .font(.title3)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }
      }

      VStack(alignment: .leading, spacing: 18) {
        WelcomePoint(
          symbol: "clock", hue: .blue, title: "A couple of minutes",
          text: "Setup asks what you want to use the server for, and only walks you "
            + "through the parts that matter for that.")
        WelcomePoint(
          symbol: "slider.horizontal.3", hue: .indigo, title: "Change anything later",
          text: "Everything here can be changed later in Settings, and you can run this "
            + "walkthrough again from the BlueBubbles menu.")
        // Said up front rather than discovered later. Someone who does not want to
        // disable SIP should know now that they do not have to.
        WelcomePoint(
          symbol: "lock.shield", hue: .teal, title: "System Integrity Protection stays on",
          text: "The server runs without disabling it. Some features need it; sending and "
            + "receiving do not.")
      }
      .frame(maxWidth: Self.pointsWidth, alignment: .leading)
    }
    .frame(maxWidth: .infinity)
    .padding(.top, 20)
  }

  private static let logoSize: CGFloat = 92
  /// The points are a column under the centered heading, not the width of the sheet.
  private static let pointsWidth: CGFloat = 480
}

/// One of the welcome step's points: a tile, a few words, and the sentence behind them.
private struct WelcomePoint: View {
  let symbol: String
  let hue: IconHue
  let title: String
  let text: String

  var body: some View {
    HStack(alignment: .top, spacing: 14) {
      IconTile(symbol: symbol, hue: hue)
      VStack(alignment: .leading, spacing: 3) {
        Text(title).font(.headline)
        Text(text)
          .font(.callout)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    // One stop: the title and its sentence are one point.
    .accessibilityElement(children: .combine)
  }
}

// MARK: - Goals

private struct GoalsStep: View {
  @Bindable var onboarding: OnboardingModel

  var body: some View {
    ChoiceGrid {
      ForEach(UsageGoal.allCases) { goal in
        ChoiceCard(
          title: goal.title,
          summary: goal.summary,
          symbol: goal.symbol,
          isSelected: onboarding.selections.goals.contains(goal),
          isMultiSelect: true
        ) {
          if onboarding.selections.goals.contains(goal) {
            onboarding.selections.goals.remove(goal)
          } else {
            onboarding.selections.goals.insert(goal)
          }
        }
      }
    }
  }
}

// MARK: - Permissions

private struct PermissionsStep: View {
  let model: AppModel
  @Binding var acknowledgedSkip: Bool

  private var unmetRequired: [Permission] {
    model.permissions.list.filter { permission in
      permission.requirement.isRequired
        && (model.permissions.statuses[permission.id] ?? .notDetermined) != .granted
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Grant these now. Status updates as you change them in System Settings.")
        .foregroundStyle(.secondary)

      ContentCard {
        VStack(alignment: .leading, spacing: 0) {
          DividedForEach(model.permissions.list) { permission in
            PermissionRow(
              permission: permission,
              status: model.permissions.statuses[permission.id] ?? .notDetermined,
              permissions: model.permissions, relaunch: model.relaunch
            )
          }
        }
      }

      if !unmetRequired.isEmpty {
        Toggle(isOn: $acknowledgedSkip) {
          VStack(alignment: .leading, spacing: 2) {
            Text("Continue without \(unmetRequired.map(\.title).joined(separator: ", "))")
            Text("I understand the features that need them will not work.")
              .font(.caption).foregroundStyle(.secondary)
          }
        }
        .padding(.top, 8)
      }
    }
    // Setup is the other place status has to be live: the whole step is the user leaving
    // for System Settings and coming back to check.
    .permissionsLiveUpdates(model.permissions)
  }
}

// MARK: - Connection

/// The choice of method, and everything the chosen one still needs.
///
/// Cards rather than the Connection page's picker, because this is the moment the choice is
/// being explained and each one wants its summary beside it. Whole panels rather than that
/// page's lines and sheet, because this step has no other page to send anyone to: the sheet
/// is modal, and the bell behind it cannot be reached. What is needed is the same answer
/// (`ConnectionMethodNeeds`) and the panels are the same views the method's own page draws.
///
/// Three cards, and the rest behind "More options" (`ConnectionMethodChoices.featured`).
private struct ConnectionMethodCards: View {
  let model: AppModel
  @Binding var acknowledgedToolSkip: Bool

  @State private var showsMore = false

  private var manifests: [ServiceManifest] {
    ConnectionMethodChoices.available().compactMap { choice in
      IntegrationCatalog.manifest(ServiceIdentifier(choice.value))
    }
  }

  private var selected: ServiceManifest? {
    manifests.first { $0.id == model.integrations.selectedConnectionMethod }
  }

  var body: some View {
    // Every control below needs the running server: a card writes through it, an install runs
    // in it and a sign-in link comes from a service in it. The walkthrough can be up over a
    // server that is not, because Stop is in the menu bar and a sheet does not cover that, and
    // all of them would be buttons that do nothing. The notice has the button that does.
    if model.phase.isRunning {
      let choices = ConnectionMethodChoices.split(manifests)
      let lock = model.integrations.connectionMethodLock
      VStack(alignment: .leading, spacing: 22) {
        if let lock { IntegrationsLockLabel(lock) }
        cards(choices.featured).disabled(lock != nil)
        if !choices.more.isEmpty {
          DisclosureGroup("More options", isExpanded: $showsMore) {
            cards(choices.more).padding(.top, 10).disabled(lock != nil)
          }
          // Open when the chosen method is one of the hidden ones, so a re-run of setup over
          // a server on ngrok does not show three unselected cards and no sign of its own.
          .task(id: selected?.id) {
            if let selected, choices.more.contains(where: { $0.id == selected.id }) {
              showsMore = true
            }
          }
        }

        if let selected {
          needsPanels(selected, needs: model.connectionNeeds(of: selected))
        }
      }
    } else {
      ServerStoppedNotice(
        server: model.serverControl, placement: .section(title: "Connection Method"),
        purpose: "choose how clients reach this Mac")
    }
  }

  private func cards(_ manifests: [ServiceManifest]) -> some View {
    ChoiceGrid {
      ForEach(manifests, id: \.id) { manifest in
        ChoiceCard(
          title: ConnectionMethodChoices.label(for: manifest),
          summary: manifest.summary,
          symbol: manifest.symbol,
          isSelected: manifest.id == selected?.id,
          isMultiSelect: false
        ) {
          Task { await model.integrations.select(manifest) }
        }
      }
    }
  }

  /// Everything the chosen method still needs, right here: what it is doing, the steps only a
  /// person can take, the program it runs and the fields it reads. These are the service's own
  /// panels, not a summary of them.
  @ViewBuilder
  private func needsPanels(_ selected: ServiceManifest, needs: ConnectionMethodNeeds) -> some View {
    // Under the cards, where a person is looking, because this is what says a sign-in is on
    // its way in the seconds between a download finishing and the link arriving.
    if let status = needs.statusLine {
      ServiceStatusLine(status)
    }
    SwitchedOffMethodNotice(
      manifest: selected, integrations: model.integrations, placement: .inline)
    // Ahead of the program, in the order the method's own page uses: until it is done, a step
    // nobody else can take is the one thing here that matters.
    ConnectionMethodAttentionSection(needs: needs, alerts: model.alerts)
      .id(OnboardingAnchor.pendingStep)
    if selected.id == BuiltInManifests.ID.proxyTailscale {
      TailscaleOnThisMacSection(model: model, opensCustomURLPage: false)
    }
    if let tool = needs.tool {
      ManagedToolSection(descriptor: tool, tools: model.tools, server: model.serverControl)
        .id(OnboardingAnchor.requiredProgram)
      // The same acknowledgment the permissions step offers, and for the same reason: the
      // download can fail for something the person cannot fix right now, and this step has no
      // Skip. Shown only while the program is actually absent, so a Mac that already has it
      // never meets the question.
      if needs.isProgramMissing {
        Toggle(isOn: $acknowledgedToolSkip) {
          VStack(alignment: .leading, spacing: 2) {
            Text("Set \(tool.displayName) up later")
            Text("I understand nothing will be able to reach this Mac until it is installed.")
              .font(.caption).foregroundStyle(.secondary)
          }
        }
      }
    }
    if !selected.settings.isEmpty {
      ServiceFormView(manifest: selected, settings: model.settings)
    }
    // And what it produced, so the step ends with the address rather than a form.
    PublishedAddressSection(manifest: selected, model: model)
  }
}

// MARK: - Firebase

private struct FirebaseStep: View {
  let model: AppModel

  // The page itself, not a summary of it. Signing in, choosing a project, dropping the
  // credential files: all of it happens here exactly as it does from the sidebar. What
  // Firebase is for, for this person, is the step's own header (`FirebaseRole.explanation`),
  // so nothing above the page says it again.
  var body: some View {
    FirebaseView(model: model)
  }
}

// MARK: - API

private struct APIStep: View {
  let model: AppModel
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      ContentCard {
        VStack(alignment: .leading, spacing: SettingsMetrics.cardStackSpacing) {
          ServerAddressRow(shared: model.shareableAddress, label: "Base URL")
          LabeledContent("Local port") {
            Text(model.serviceState.clientAddress.port.map(String.init) ?? "-").font(
              .body.monospaced())
          }
          LabeledContent("Authentication") {
            Text("Add the server password as the `password` query parameter or header.")
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      }

      HStack(spacing: 12) {
        Button("Open API Reference") { openWindow(id: APIDocsView.windowID) }
          .buttonStyle(.borderedProminent)
        Link(
          "Read the docs",
          destination: URL(string: "https://docs.bluebubbles.app/server/")!)
      }
      Text(
        "The reference is generated from this server, so it describes exactly the routes "
          + "and fields this version answers with."
      )
      .font(.callout)
      .foregroundStyle(.secondary)
    }
  }
}

// MARK: - MCP

/// The assistant's way in: the service's state, a first token, and the configuration.
///
/// The token is read-only on purpose. Setup is where somebody says yes to an assistant
/// reading their messages; letting one send is a second decision with a second switch, made
/// on the service's own page where the risk is spelled out beside it.
private struct MCPStep: View {
  let model: AppModel
  @Bindable var creation: MCPTokenCreation

  private var manifest: ServiceManifest? {
    IntegrationCatalog.manifest(BuiltInManifests.ID.mcp)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      if let manifest, let status = model.statusLine(for: manifest) {
        ServiceStatusLine(status)
      }
      ContentCard {
        VStack(alignment: .leading, spacing: SettingsMetrics.cardStackSpacing) {
          if creation.minted == nil {
            Text(
              "Create a token for your assistant. This one can read chats and messages and "
                + "nothing else: it cannot send, and it cannot look up contacts. It lasts "
                + "90 days."
            )
            .fixedSize(horizontal: false, vertical: true)
            Button("Create Token") { Task { await creation.create() } }
              .buttonStyle(.borderedProminent)
              .disabled(!creation.canCreate || !model.phase.isRunning)
            if let outcome = creation.runner.outcome { ActionOutcomeLine(outcome) }
          } else {
            MCPConnectGuide(
              creation: creation, pages: model.pages, clients: model.mcpClients,
              settings: model.settings, port: model.serviceState.clientAddress.port)
          }
        }
      }
      Text(
        (model.onboarding.selections.mcpReachesBeyondThisMac == true
          ? "" : "Reachable from this Mac only. ")
          + "To let an assistant send, give it another token, or change where the endpoint "
          + "is reachable from, go to the Agent & MCP page."
      )
      .font(.callout)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
    }
  }
}

// MARK: - Private API

/// The message search index: one switch, and enough plain language to weigh it.
///
/// **The copy is the feature here.** What is being asked for is permission to derive a word
/// list from every message and keep it on disk, and somebody agreeing to that should know
/// what it is, where it goes, and how to undo it — in words that do not require knowing what
/// an index is. So: no "full-text index", no "FTS5", no "tokenized". "A word list, not your
/// conversations" is the same fact in terms a person can actually weigh.
///
/// The last paragraph states the cost of DECLINING in the same register as the benefit of
/// accepting. A step that only lists upsides is a consent screen that has already decided.
private struct SearchStep: View {
  let model: AppModel

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      if model.settings.isAvailable {
        // The generated row, not a `Toggle` of its own: the same control the Features
        // settings page draws, from the same declaration, so the two cannot disagree about
        // the label, the help text or what writing it does.
        ContentCard {
          SettingRow(setting: Settings.searchIndexEnabled.erased, model: model)
        }
      }

      VStack(alignment: .leading, spacing: 10) {
        Self.paragraph(
          "What it does",
          "BlueBubbles reads your message history once and notes which words appear in which "
            + "message. It takes about a minute and happens entirely on this Mac.")
        Self.paragraph(
          "What gets stored",
          "A word list, not your conversations. The index can answer \u{201C}message 4,182 "
            + "contains the word dinner\u{201D}. It does not keep the message.")
        Self.paragraph(
          "Where it lives",
          "In BlueBubbles\u{2019} own folder on this Mac, readable only by your account. "
            + "Nothing is uploaded, and turning this off deletes it.")
        Self.paragraph(
          "If you leave it off",
          "Everything else works exactly the same. Searching message text will keep missing "
            + "anything sent since your Mac updated.")
      }
      .padding(.horizontal, 2)
    }
  }

  /// A labeled paragraph. Combined into one accessibility element, because a heading and
  /// its sentence are one thing to read and two stops is two stops too many.
  @ViewBuilder
  private static func paragraph(_ heading: String, _ body: String) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(heading).font(.subheadline).fontWeight(.semibold)
      Text(body).font(.callout).foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
  }
}

private struct PrivateAPIStep: View {
  let model: AppModel

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      PrivateAPIPrerequisiteNote(prerequisite: model.privateAPIPrerequisite)
      switch model.privateAPIPrerequisite {
      case .met, .partial:
        PrivateAPIStatusCard(
          serviceState: model.serviceState, serverIsRunning: model.phase.isRunning)
        if model.settings.isAvailable {
          // ONE card, and no section headers: the step's own title and purpose sentence are
          // directly above and already say what Messages and FaceTime each get. The rows are
          // the same `SettingRow` the settings tab draws, from the same declarations.
          //
          // Two switches, one per app: Messages and FaceTime are independent capabilities
          // (`PrivateAPIGatedService.canRun()` starts on EITHER), and those are the decisions
          // setup asks for. FaceTime's own options wait for the settings tab, where they sit
          // under the switch they depend on; the line below names them, and says what turning
          // FaceTime on does to this Mac's camera, which is the one thing a person deciding
          // here needs to know about them.
          ContentCard {
            VStack(alignment: .leading, spacing: 0) {
              DividedForEach(Self.toggles) { setting in
                SettingRow(setting: setting, model: model)
              }
            }
          }
          Text(
            "With FaceTime on, FaceTime stays open, and by default its camera is off while "
              + "FaceTime is in the background. Call hand-off, outgoing calls and the camera "
              + "are under Settings › Private API."
          )
          .font(.callout)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        }
      case .unmet:
        Text(
          "Nothing is broken. Sending, receiving, attachments, contacts and notifications "
            + "all work without it. Skip this, or come back to it under Settings › "
            + "Private API once SIP is disabled."
        )
        .font(.callout)
        .foregroundStyle(.secondary)
      case .unknown:
        // The note says all there is to say until the read lands: no switches, because
        // they might be useless, and no "once SIP is disabled", because it might be.
        EmptyView()
      }
    }
  }

  /// What this step switches on, in the order the settings tab shows them.
  ///
  /// The declarations, not copies of them: the label, the help sentence and the control all
  /// come from `SettingsRegistry`, so this screen cannot end up calling a switch something
  /// the settings page does not.
  private static let toggles: [AnySetting] = [
    Settings.enablePrivateAPI.erased,
    Settings.enableFaceTimePrivateAPI.erased,
  ]
}

// MARK: - Group chat Shortcut

private struct GroupShortcutStep: View {
  let model: AppModel

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      // A `LocalizedStringKey`, so the bold renders: a `String` built by concatenation
      // reaches `Text` as plain text and shows the asterisks.
      Text(
        LocalizedStringKey(
          "macOS makes you do two things yourself: confirm the Shortcut when the Shortcuts "
            + "app asks, then send one test message and choose **Always Allow**, which lets "
            + "the server create groups from then on.")
      )
      .font(.callout)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      // The same panel Settings › General shows when the Private API is off, without the
      // header sentence this step's purpose already says.
      GroupChatShortcutSection(model: model, explainsItself: false)
    }
  }
}

// MARK: - Finish

private struct FinishStep: View {
  let model: AppModel

  private var settings: [AnySetting] {
    OnboardingCatalog.finishSettingKeys.compactMap { key in
      Settings.all.first { $0.key == key }
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 20) {
      Label("The server is running.", systemImage: "checkmark.circle.fill")
        .foregroundStyle(StatusTone.good.tint)
        .font(.headline)

      // First, because it is the reason anyone set the server up: a walkthrough that ends
      // without saying how to connect the app leaves the person hunting for the address.
      if OnboardingRules.includesTheApp(model.onboarding.selections.goals) {
        PairingCard(model: model)
      }

      if !model.onboarding.selections.goals.isEmpty {
        TitledCard("Set up for") {
          ForEach(UsageGoal.allCases.filter { model.onboarding.selections.goals.contains($0) }) {
            goal in
            Label(goal.title, systemImage: goal.symbol).font(.callout)
          }
          Text("Anything needing attention will show up under the bell at the top right.")
            .font(.callout)
            .foregroundStyle(.secondary)
        }
      }

      if model.settings.isAvailable {
        // Rendered by the same rows the settings screen uses, from a list in the
        // catalog: adding a preference here is adding a key there.
        SettingsSection("Preferences", subtitle: "Changeable later under Settings › General.") {
          DividedForEach(settings) { setting in
            SettingRow(setting: setting, model: model)
          }
        }
      }
    }
  }
}
