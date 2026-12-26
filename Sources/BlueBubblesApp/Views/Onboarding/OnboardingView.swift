//  OnboardingView
//  The setup walkthrough: a rail of steps, the current step, and the way forward.
//
//  What is asked and in what order comes from `OnboardingCatalog` via `OnboardingModel`;
//  what the sheet holds while it is up (the typed password, the acknowledgments)
//  and what Continue does is `OnboardingSession`, over the doors `OnboardingSession.Doors.live`
//  hands it. This file is the shell: it draws them and builds the `OnboardingProgress` a
//  step's gate decides on.
//
//  See `Onboarding/OnboardingFlow.swift` for the rules and `docs/agents/architecture.md`.

import BBBuiltIns
import BBCore
import BBServiceKit
import BBSettings
import BBSystem
import BlueBubblesAppCore
import BlueBubblesServerCore
import Logging
import SwiftUI

struct OnboardingView: View {

  let model: AppModel

  @BuiltOnce private var session: OnboardingSession
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  init(model: AppModel) {
    self.model = model
    _session = BuiltOnce(wrappedValue: model.pages.onboardingSession())
  }

  private var onboarding: OnboardingModel { model.onboarding }
  private var step: OnboardingStep { onboarding.current }

  var body: some View {
    HStack(spacing: 0) {
      rail
      Divider()
      VStack(alignment: .leading, spacing: 0) {
        if !step.drawsOwnHeading {
          header
          Divider()
        }
        content
        Divider()
        footer
      }
    }
    // Minimum and ideal rather than a fixed size, so the sheet can be resized when the text
    // is larger than the default and so it fits inside a window at its minimum height,
    // which is set to hold it (see `BlueBubblesApp`).
    .sheetFrame(.onboarding)
    .task { await model.permissions.refresh() }
    .task(id: model.phase.isRunning) { await session.readStoredPassword() }
    // Keyed on the phase, because it reads from the server and the walkthrough can be
    // reopened from the menu over a server that is still starting. Re-running is harmless:
    // `hasSeededGoalsFromServer` makes it a no-op after the first time it succeeds.
    .task(id: model.phase.isRunning) { await session.seedGoalsFromServer() }
    // Read on appearance and whenever the switch is written, so the plan drops or adds the
    // group-chat Shortcut step the moment the toggle on the Private API step moves.
    .task(id: model.settings.version(of: [Settings.enablePrivateAPI.key])) {
      await session.mirrorPrivateAPIState()
    }
    // Read on appearance and whenever the MCP service's fields are written, so the
    // connection step joins the plan the moment the endpoint is opened beyond this Mac.
    .task(id: model.settings.version(inNamespace: BuiltInManifests.ID.mcp)) {
      await session.mirrorMCPExposure()
    }
  }

  // MARK: - The rail

  private var rail: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text("Setup")
        .font(.title3.weight(.semibold))
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
      ForEach(Array(onboarding.plan.enumerated()), id: \.element.id) { index, entry in
        railRow(entry, index: index)
      }
      Spacer()
    }
    .padding(16)
    .frame(width: 210)
  }

  private func railRow(_ entry: OnboardingStep, index: Int) -> some View {
    let isCurrent = entry.id == step.id
    let isPassed = index < onboarding.position
    // A step passed with "Skip for now" is not done, and a green tick would say it was.
    let isSkipped = isPassed && onboarding.skipped.contains(entry.id)
    let isDone = isPassed && !isSkipped
    return Button {
      onboarding.jump(to: entry.id)
    } label: {
      HStack(spacing: 10) {
        Image(
          systemName: isDone
            ? "checkmark.circle.fill" : isSkipped ? "arrow.uturn.forward.circle" : entry.symbol
        )
        .foregroundStyle(
          isDone ? StatusTone.good.tint : isCurrent ? Color.accentColor : .secondary
        )
        .frame(width: SettingsMetrics.iconColumnWidth)
        .help(isSkipped ? "Skipped" : "")
        Text(entry.railTitle)
          .font(isCurrent ? .body.weight(.semibold) : .body)
          .foregroundStyle(isCurrent || isDone ? .primary : .secondary)
          .lineLimit(1)
        Spacer(minLength: 0)
      }
      .accessibilityElement(children: .combine)
      .accessibilityValue(isDone ? "Done" : isSkipped ? "Skipped" : "")
      .padding(.horizontal, 12)
      .padding(.vertical, 7)
      // The system's own selection fill, as a sidebar row has, rather than a tint of the
      // accent color picked here: it follows the accent and the appearance on its own.
      .background(
        RoundedRectangle(cornerRadius: SettingsMetrics.rowCornerRadius, style: .continuous)
          .fill(isCurrent ? AnyShapeStyle(.selection) : AnyShapeStyle(.clear))
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    // Only steps already walked are reachable from the rail; the ones ahead depend on
    // answers not given yet.
    .disabled(index > onboarding.position)
  }

  // MARK: - The step

  private var header: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(step.title).font(.title.weight(.semibold))
      let purpose = step.purpose(onboarding.selections)
      if !purpose.isEmpty {
        Text(purpose)
          .font(.callout)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(24)
  }

  @ViewBuilder
  private var content: some View {
    let stepView = OnboardingStepView(
      step: step.id,
      model: model,
      password: $session.password,
      acknowledgedSkip: $session.acknowledgedSkip,
      acknowledgedToolSkip: $session.acknowledgedToolSkip,
      passwordRejection: session.passwordRejection,
      hasStoredPassword: session.hasStoredPassword,
      saveError: session.saveError,
      mcpToken: session.mcpToken
    )
    if step.scrollsItself {
      stepView
    } else {
      ScrollViewReader { proxy in
        ScrollView {
          stepView
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // Brings the download into view the moment it is known to be needed.
        //
        // Keyed on the FACT rather than on the selection, because the tool's status arrives
        // on a stream a moment after the method is chosen, so scrolling on the click would
        // scroll before there was anything to say. Choosing a method whose program is
        // already installed scrolls nowhere, which is right: there is nothing down there to
        // do. `scrollTo` on an id that is not on screen is a no-op, so this is safe on every
        // other step.
        .onChange(of: progress.connection.toolMissing) { _, isMissing in
          guard isMissing else { return }
          withAnimation(reduceMotion ? nil : .default) {
            proxy.scrollTo(OnboardingAnchor.requiredProgram, anchor: .top)
          }
        }
        // And to a step the moment one arrives, which is a while after anybody pressed
        // anything. Keyed on the step rather than on whether there is one, because one is
        // withdrawn when the next arrives ("sign in", then "enable certificates"), and the
        // second is as easy to miss as the first.
        .onChange(of: connectionNeeds?.steps.first?.id) { _, step in
          guard step != nil else { return }
          withAnimation(reduceMotion ? nil : .default) {
            proxy.scrollTo(OnboardingAnchor.pendingStep, anchor: .top)
          }
        }
      }
    }
  }

  private var footer: some View {
    let gate = step.gate(progress)
    return VStack(alignment: .leading, spacing: 10) {
      // A read that failed, beside the button it may be holding shut, rather than on the
      // card of whichever step happens to be showing.
      if let problem = session.readProblem {
        ErrorLine(problem)
      }
      if let message = gate.message {
        SettingsFootnote(
          text: message,
          symbol: gate.isOpen ? "info.circle" : "exclamationmark.triangle.fill",
          tone: gate.isOpen ? .attention : .problem
        )
      }
      HStack {
        // THE ONLY WAY OUT. This is a sheet, so it is modal to the window and the main
        // menu is disabled while it is up, which takes ⌘Q and the Quit menu item with it.
        // It terminates rather than dismissing: dismissing would drop the user into an app
        // whose server may have no password, which is the state the password gate exists
        // to prevent. The walkthrough returns on the next launch, because completion is
        // only recorded by finishing.
        Button("Quit") { quit() }
          .help("Quit BlueBubbles. Setup will start again next time you open it.")
        if !onboarding.isAtStart {
          Button("Back") { onboarding.back() }
        }
        Spacer()
        if step.isSkippable, !onboarding.isAtEnd, !step.isFinished(progress) {
          Button("Skip for now") { onboarding.skip() }
            .help("Come back to this any time from the sidebar.")
        }
        Button(onboarding.isAtEnd ? "Finish" : "Continue") {
          Task {
            await session.advance(
              gateIsOpen: { step.gate(progress).isOpen },
              unmetRequired: { unmetRequired.map(\.id.rawValue) })
          }
        }
        .keyboardShortcut(.defaultAction)
        .disabled(
          session.isAdvancing || !gate.isOpen
            || (step.id == .goals && onboarding.selections.goals.isEmpty))
      }
    }
    .padding(24)
  }

  // MARK: - Gates

  private var unmetRequired: [Permission] {
    model.permissions.list.filter { permission in
      permission.requirement.isRequired
        && (model.permissions.statuses[permission.id] ?? .notDetermined) != .granted
    }
  }

  private var connectionManifest: ServiceManifest? {
    // The store's choice, as the connection step writes it; never a copy of it.
    model.integrations.selectedConnectionMethod.flatMap(IntegrationCatalog.manifest)
  }

  private var connectionNeeds: ConnectionMethodNeeds? {
    connectionManifest.map { model.connectionNeeds(of: $0) }
  }

  /// The facts every gate decides on, read fresh from the model on each render.
  private var progress: OnboardingProgress {
    let needs = connectionNeeds
    return OnboardingProgress(
      permissions: .init(
        unmetRequired: unmetRequired.map(\.title), acknowledgedSkip: session.acknowledgedSkip),
      password: .init(problem: session.passwordRejection),
      connection: .init(
        method: model.integrations.selectedConnectionMethod,
        methodName: connectionManifest?.name,
        missingFields: needs?.missingFields.map(\.label) ?? [],
        toolMissing: needs?.isProgramMissing ?? false,
        toolName: needs?.tool?.displayName,
        acknowledgedToolSkip: session.acknowledgedToolSkip,
        pendingStep: needs?.steps.first?.title,
        methodIsLocalOnly: connectionManifest.map(ConnectionMethodChoices.isLocalOnly) ?? false,
        clientsLeaveHome: OnboardingRules.includesTheApp(onboarding.selections.goals)
      ),
      mcp: .init(hasCreatedToken: session.mcpToken.minted != nil),
      privateAPI: .init(isOn: onboarding.selections.messagesPrivateAPI == true)
    )
  }

  /// Quits. `AppTermination.quit` closes the window under this sheet first, so the main
  /// window is never shown behind a server that may have no password, which is the state
  /// the comment on the button warns about.
  private func quit() {
    // `debug`: one line per unit of work, and the one that says a person pressed the
    // button at all. Without it, "Quit did nothing" and "Quit was never pressed" are the
    // same silence — which is exactly the ambiguity this bug was hiding in.
    Logger(label: "bluebubbles.app").debug("Quit pressed during setup")
    AppTermination.quit()
  }
}
