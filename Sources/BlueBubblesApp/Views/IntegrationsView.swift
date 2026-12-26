//  IntegrationsView
//  Every service and plugin, with its own page.
//
//  Modeled on how an editor presents extensions: a list grouped by what things ARE, and a
//  detail page per item carrying its description, its permissions, its enable/disable control
//  and its configuration. Built-in services appear here alongside anything third-party,
//  because they are the same kind of thing (a seeded plugin) and giving them a separate,
//  nicer screen would be the first step towards a model plugins cannot actually use.
//
//  The permissions list is the part that earns its place. A user deciding whether to enable
//  something should be able to see that ngrok runs a program and talks to api.ngrok.com while
//  the LAN option does neither, and that comparison only exists because both declare it.
//
//  See `docs/EVENTS.md` and `docs/agents/architecture.md`.

import BBBuiltIns
import BBDiagnostics
import BBInterfaces
import BBServiceKit
import BBSettings
import BBSystem
import BlueBubblesAppCore
import BlueBubblesServerCore
import SwiftUI

struct IntegrationsView: View {

  @Bindable var model: AppModel

  var body: some View {
    // The stack lives HERE, not around the whole detail column. This is the only page
    // that pushes anything, and a stack wrapping every page broke the sidebar: a
    // split-view `NavigationLink` is meant to drive the detail column, and the stack
    // intercepted it instead.
    //
    // A stack rather than a sheet, because the detail page needs a real Back button: a
    // modal would strand someone who navigated in to configure a tunnel and then wanted
    // to check a setting behind it.
    NavigationStack(path: $model.detailPath) {
      Group {
        if !model.settings.isAvailable {
          ServerStoppedNotice(
            server: model.serverControl, placement: .page(symbol: "puzzlepiece.extension"),
            purpose: "manage integrations")
        } else {
          list
        }
      }
      .navigationDestination(for: ServiceIdentifier.self) { id in
        if let manifest = IntegrationCatalog.manifest(id), IntegrationCatalog.isListed(manifest) {
          IntegrationDetailView(manifest: manifest, model: model)
        }
      }
    }
  }

  private var list: some View {
    SettingsPage {
      explainer
      ForEach(IntegrationCatalog.categories, id: \.self) { category in
        let manifests = IntegrationCatalog.manifests(in: category)
        if !manifests.isEmpty {
          section(category, manifests)
        }
      }
    }
  }

  /// What this page IS, for somebody arriving from a server where none of it was a choice.
  ///
  /// Two things confuse people here and neither is a labeling problem. The first is that
  /// half this list is the program itself: the HTTP API, the socket, the message watcher and
  /// the Private API are fixed parts of the Electron server with no switch and no settings
  /// of their own, so finding them in a list called Integrations, beside ngrok, reads as
  /// though something has been demoted. It has not — everything is described by a manifest,
  /// and being built in does not mean being unconditional.
  ///
  /// The second is the one that actually gets asked: why some things are configured from a
  /// row here and others from a page somewhere else. The answer is just how much there is to
  /// say, and saying so is cheaper than letting each person work it out.
  ///
  /// A `PageIntro`: one line on the window, and the two paragraphs behind its button, so
  /// the list starts at the top of the page for the person who has read them.
  private var explainer: some View {
    PageIntro(
      summary: "Every part of the server is a service. See what each one is doing, and "
        + "configure it.",
      detailTitle: "Everything is a service",
      details: [
        "Nearly everything the server does is a service: each way clients reach it, each way "
          + "it sends notifications, and core pieces such as the HTTP API, the socket, webhooks "
          + "and scheduled messages. Each one has its own settings and its own status.",
        "This page lists every service, what it is doing now, and its settings. Most can also "
          + "be set up where you use them elsewhere in the app; this is where to find them all "
          + "in one place.",
      ]
    )
  }

  private func section(_ category: ServiceCategory, _ manifests: [ServiceManifest]) -> some View {
    // Stated where it applies, rather than discovered by trying. "Only one can be
    // active" is the whole reason picking ngrok turns Cloudflare off.
    // The count belongs on the header rather than being counted by eye, and it
    // is where "you have three of these and none enabled" becomes visible.
    SettingsSection(
      category.displayName,
      subtitle: category.summary
    ) {
      DividedForEach(manifests, id: \.id) { manifest in
        NavigationLink(value: manifest.id) {
          // Highlighted under the pointer: every row here opens a page.
          row(manifest).rowHover()
        }
        .buttonStyle(.plain)
      }
    } trailing: {
      HStack(spacing: 8) {
        if category.isExclusive { Tag("one at a time") }
        Text("\(manifests.count)")
          .font(.callout).foregroundStyle(.tertiary)
      }
    }
  }

  private func row(_ manifest: ServiceManifest) -> some View {
    let isEnabled = model.integrations.isEnabled(manifest)
    let isSelectedButOff = model.integrations.isSelectedButOff(manifest)
    // The status line only for a service that is switched ON and is not running. Switched
    // off already says so through its tag or its dot, and a row reading "Running" on every
    // healthy service is a row people stop reading: at which point the one that says
    // something else is missed too.
    return ManifestRow(
      manifest: manifest,
      isActive: isEnabled,
      status: isEnabled ? model.statusLine(for: manifest) : nil,
      showsChevron: true
    ) {
      // In an exclusive category "enabled" means "the one in use", and a dot says that at
      // a glance where a tag among tags does not. Additive services keep the tag: several
      // can be on, and a row of dots would count rather than point. Green only for a method
      // that is allowed to run: the status line under it says the chosen one is switched off.
      if manifest.category.isExclusive {
        Circle()
          .fill(
            isSelectedButOff
              ? StatusTone.attention.tint
              : isEnabled ? StatusTone.good.tint : Color.secondary.opacity(0.25)
          )
          .frame(width: 8, height: 8)
          .accessibilityLabel(isEnabled ? "Selected" : "Not selected")
      }
      if manifest.isBuiltIn { Tag("built-in") }
      if ConnectionMethodChoices.isRecommended(manifest) { Tag("recommended") }
      if isEnabled, !manifest.category.isExclusive { Tag("enabled") }
    }
  }
}

// MARK: - Detail

struct IntegrationDetailView: View {

  let manifest: ServiceManifest
  let model: AppModel
  /// The sidebar row this is the page of, whose title it then takes. Nil when pushed from
  /// Integrations, where the service is where you are.
  var page: Destination?

  @State private var isConfirmingReset = false
  @State private var isConfirmingDisable = false
  @State private var isCommittingDisable = false
  /// The switch's position while its write is in flight or its confirmation is up; nil at
  /// rest, when the switch reads the model. See `OptimisticWrite`: without it, the one that
  /// asks for confirmation first snapped back instantly, which read as a switch that refused
  /// to move. Cancel in the dialog lets it go, which is the animation a person expects.
  @State private var pendingEnabled: OptimisticPending<Bool>?
  /// Reset to Defaults in flight, and what it cleared, run as the operator.
  @BuiltOnce private var resetRunner = ActionRunner()
  /// Try Again in flight, so a second press cannot queue a second restart, and what it said.
  @BuiltOnce private var retryRunner = ActionRunner()

  /// A service this one needs that is switched off. While there is one, this service
  /// cannot run whatever its own switch says.
  private var blockingDependency: ServiceManifest? {
    model.integrations.disabledDependency(of: manifest)
  }

  /// Why the control beside the title cannot be used in this run, when it has one that
  /// otherwise could be: the choice of method for a connection method, the switch for the rest.
  private var controlLock: IntegrationsLocked? {
    if manifest.category.isExclusive { return model.integrations.connectionMethodLock }
    guard IntegrationCatalog.settingControl(for: manifest.id) == nil,
      IntegrationCatalog.canDisable(manifest)
    else { return nil }
    return model.integrations.switchesLock
  }

  /// What it is doing, when that is not simply "running".
  private var status: ServiceStatusSummary.Line? { model.statusLine(for: manifest) }

  var body: some View {
    SettingsPage {
      header
      SwitchedOffMethodNotice(
        manifest: manifest, integrations: model.integrations, placement: .card)
      // Directly under the title: a step only the person can take (a sign-in link, a
      // feature to switch on) is the one thing on this page that matters until it is
      // done, and it is what someone who came here from the notification is looking for.
      // The service withdraws it from here and from the drawer once the step is taken.
      ConnectionMethodAttentionSection(
        needs: model.connectionNeeds(of: manifest), alerts: model.alerts)
      recovery
      settingControl
      // Above the permissions and the form on purpose: for a connection method that
      // runs someone else's program, "is that program here" is the first question, and
      // configuring a tunnel whose binary is missing is filling in a form for nothing.
      // Above the program it would make unnecessary, and drawn only when there is a
      // Tailscale of the person's own on this Mac to say anything about.
      if manifest.id == BuiltInManifests.ID.proxyTailscale {
        TailscaleOnThisMacSection(model: model, opensCustomURLPage: true)
      }
      ForEach(manifest.tools, id: \.id) { tool in
        ManagedToolSection(descriptor: tool, tools: model.tools, server: model.serverControl)
      }
      // The tokens before the form: an assistant needs one before any field below matters.
      if manifest.id == BuiltInManifests.ID.mcp {
        MCPTokensSection(model: model)
        MCPContentNotice()
      }
      permissions
      // The outcome, beside the fields that decide it: a connection method's page is where
      // someone changes a name or a port, and the address is what that changes.
      if manifest.category == .reverseProxy {
        PublishedAddressSection(manifest: manifest, model: model)
      }
      if !manifest.settings.isEmpty { configuration }
    }
    .navigationTitle(page?.title ?? manifest.name)
  }

  /// The page's title block, outside a card: it identifies the page rather than being one
  /// more group of settings on it.
  private var header: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(alignment: .top, spacing: 16) {
        IconTile(
          symbol: manifest.symbol, hue: IconHue(manifest.category), size: IconTile.titleSize)
        VStack(alignment: .leading, spacing: 4) {
          // A breadcrumb rather than a bare title: this page is reached from the
          // settings screen as well as from the list, so it has to say what kind
          // of thing it is without relying on where you came from.
          Text(manifest.category.displayName)
            .font(.callout).foregroundStyle(.secondary)
          Text(manifest.name).font(.largeTitle.weight(.semibold))
          HStack(spacing: 8) {
            Text("Version \(manifest.version)")
            if manifest.isBuiltIn { Tag("built-in") }
            if ConnectionMethodChoices.isRecommended(manifest) { Tag("recommended") }
          }
          .font(.callout).foregroundStyle(.tertiary)
        }
        Spacer(minLength: 12)
        enableControl
      }

      if !manifest.details.isEmpty {
        Text(manifest.details)
          .font(.body)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }

      // What it is actually doing, beside what it is configured to do. This page showed a
      // toggle and no state at all, so a service stranded behind a switched-off dependency
      // looked identical to one that was working. Not for a chosen method that is switched
      // off, which the notice under this header says with the button that fixes it.
      if model.integrations.isEnabled(manifest), !model.integrations.isSelectedButOff(manifest),
        let status
      {
        ServiceStatusLine(status)
      }
      // Why the control beside the title will not move.
      if let controlLock { IntegrationsLockLabel(controlLock) }

      if !manifest.dependencies.isEmpty {
        // Named, not identified. These read as "Needs HTTP API", not "Needs
        // app.bluebubbles.core.http": a string that means nothing to the person deciding
        // whether to turn something off, and that names no row they can go to.
        // Through the catalog, so a dependency on something loaded from elsewhere is named
        // by its own manifest rather than falling back to its id.
        Label(
          "Needs "
            + manifest.dependencies
            .map { IntegrationCatalog.manifest($0)?.name ?? $0.rawValue }
            .joined(separator: ", "),
          systemImage: "arrow.triangle.branch"
        )
        .font(.callout).foregroundStyle(.secondary)
      }
    }
    .padding(.horizontal, 4)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  /// What this service is missing, and the way to try again, where a person can act on both.
  ///
  /// The rows are the Permissions tab's own, buttons included, so someone does not have to go
  /// there to fix what this page has just told them. Only for a service that is meant to be on:
  /// with its setting off, nothing is waiting for the permission.
  @ViewBuilder
  private var recovery: some View {
    let isOn = model.integrations.isEnabled(manifest)
    let unmet = isOn ? model.permissions.unmet(by: manifest) : []
    let offersRetry =
      isOn
      && ServiceStatusSummary.offersRetry(
        for: model.serviceState.health(manifest.id),
        isAwaitingPermission: model.permissions.isAwaitingRequired(manifest))
    if !unmet.isEmpty || offersRetry {
      SettingsSection(
        unmet.isEmpty ? "\(manifest.name) Is Not Running" : "What \(manifest.name) Needs",
        subtitle: unmet.isEmpty
          ? "Trying again starts it from the beginning."
          : "Grant it here or in System Settings, and \(manifest.name) picks it up as soon as "
            + "macOS reports it."
      ) {
        VStack(alignment: .leading, spacing: SettingsMetrics.cardStackSpacing) {
          DividedForEach(unmet) { permission in
            PermissionRow(
              permission: permission,
              status: model.permissions.statuses[permission.id] ?? .notDetermined,
              permissions: model.permissions, relaunch: model.relaunch
            )
          }
          if offersRetry { retryRow }
        }
      }
      // Live for as long as this is drawn: the whole of this section is somebody going to
      // System Settings and coming back to see.
      .permissionsLiveUpdates(model.permissions)
    }
  }

  private var retryRow: some View {
    VStack(alignment: .leading, spacing: 6) {
      Button("Try Again") { Task { await retry() } }
        .disabled(retryRunner.isRunning)
      if let retryOutcome = retryRunner.outcome { ActionOutcomeLine(retryOutcome) }
    }
  }

  private func retry() async {
    await retryRunner.perform {
      await model.restartService(manifest.id)
      // Said, because an attempt that meets the same refusal changes nothing else on this
      // page.
      return .done("Tried again just now. The line under the title says how it went.")
    }
  }

  /// The one on/off control a service without a switch of its own has: the setting's own row.
  ///
  /// Message Search draws its section, which is that row with the index's state under it. The
  /// same view as the General tab's, so there is no second description of either.
  @ViewBuilder
  private var settingControl: some View {
    if manifest.id == BuiltInManifests.ID.messageSearch {
      MessageSearchSection(model: model, isOnServicePage: true)
    } else if let control = IntegrationCatalog.settingControl(for: manifest.id) {
      SettingsSection(
        "Setting", subtitle: "\(manifest.name) does what this says. It has no other switch."
      ) {
        SettingRow(setting: control.setting, model: model)
      }
    }
  }

  @ViewBuilder
  private var enableControl: some View {
    if IntegrationCatalog.settingControl(for: manifest.id) != nil {
      // Nothing beside the title: `settingControl` below is the one control this has, and a
      // switch here would be the second on/off state that rules out.
    } else if page == .connection {
      // This page is the chosen method's, whichever that is, so what sits beside the title
      // is the choice.
      ConnectionMethodPicker(integrations: model.integrations)
    } else if manifest.category.isExclusive {
      // In an exclusive category, enabling is a CHOICE between siblings rather than a
      // switch: a toggle would leave "off" meaning "nothing is selected", which for a
      // connection method is a server nobody can reach.
      if model.integrations.isEnabled(manifest) {
        Text("Selected").font(.caption.weight(.medium))
          .foregroundStyle(
            model.integrations.isSelectedButOff(manifest)
              ? StatusTone.attention.tint : StatusTone.good.tint)
      } else {
        Button("Use This") { Task { await model.integrations.select(manifest) } }
          .controlSize(.small)
          .disabled(controlLock != nil)
      }
    } else {
      // A built-in cannot be uninstalled, only switched off, which is why this is a
      // toggle and not a Remove button. Removing something the server ships would leave
      // a gap nothing could fill.
      Toggle(
        "Enabled",
        isOn: .optimistic(
          model.integrations.isEnabled(manifest), pending: $pendingEnabled,
          asksFirst: { isOn in
            // Switching something ON is never surprising, so it never asks. Only the off
            // direction can have a consequence someone cannot see from here.
            guard !isOn, IntegrationCatalog.disableWarning(for: manifest) != nil else {
              return false
            }
            isConfirmingDisable = true
            return true
          },
          write: { isOn in await model.integrations.setEnabled(manifest, to: isOn) }
        )
      )
      .toggleStyle(.switch)
      .labelsHidden()
      // Frozen while a dependency is off, because moving it then decides nothing: this
      // service cannot run either way until that one is back. Frozen too while the command
      // line or the config file holds the list, which outranks anything saved here. The
      // reason sits under the header, so the switch is not silently dead.
      .disabled(
        (manifest.isBuiltIn && !IntegrationCatalog.canDisable(manifest))
          || blockingDependency != nil || controlLock != nil
      )
      .help(
        blockingDependency.map {
          "\(manifest.name) cannot run while \($0.name) is switched off."
        } ?? ""
      )
      .confirmationDialog(
        "Turn off \(manifest.name)?",
        isPresented: $isConfirmingDisable,
        titleVisibility: .visible
      ) {
        Button("Turn Off", role: .destructive) {
          isCommittingDisable = true
          Task {
            defer { isCommittingDisable = false }
            // A refused write is reported by `setEnabled` and leaves the model where it was,
            // so letting go of the held position puts the switch back beside that report.
            await OptimisticWrite.perform(false, pending: $pendingEnabled) { _ in
              await model.integrations.setEnabled(manifest, to: false)
            }
          }
        }
        // Escape and a click outside run the cancel action too, so every way out of the
        // dialog that is not Turn Off puts the switch back.
        Button("Cancel", role: .cancel) { pendingEnabled = nil }
      } message: {
        if let warning = IntegrationCatalog.disableWarning(for: manifest) {
          Text(warning)
        }
      }
      .onChange(of: isConfirmingDisable) { _, showing in
        if !showing && !isCommittingDisable { pendingEnabled = nil }
      }
    }
  }

  private var permissions: some View {
    SettingsSection(
      "Permissions",
      subtitle: "What this can reach on your Mac and on the network."
    ) {
      if manifest.entitlements.isEmpty && manifest.permissions.isEmpty {
        SectionEmptyText("This needs no special access.")
      } else {
        VStack(alignment: .leading, spacing: 12) {
          // macOS permissions first: they are the ones a person has to go and grant, and
          // the ones that cost something to refuse. Nothing enforces them; see
          // `ServicePermission`, so this list IS the feature.
          ForEach(manifest.permissions, id: \.id) { permission in
            Label {
              Text(
                permission.userFacingDescription(
                  namingPermission: PermissionsService.title(for:)
                )
              )
              .fixedSize(horizontal: false, vertical: true)
            } icon: {
              Image(
                systemName: permission.requirement.isRequired
                  ? "lock.fill" : "lock.open"
              )
              .foregroundStyle(
                permission.requirement.isRequired ? StatusTone.attention.tint : .secondary)
            }
            .font(.callout)
          }
          ForEach(manifest.entitlements, id: \.self) { entitlement in
            Label {
              // Settings named by their storage key, which is what a person can go
              // and check in the config file, in `--set` and in the logs. The
              // reasoning is on `Entitlement.userFacingDescription`.
              Text(entitlement.userFacingDescription)
                .fixedSize(horizontal: false, vertical: true)
            } icon: {
              Image(
                systemName: entitlement.isSensitive
                  ? "exclamationmark.triangle.fill" : "checkmark.circle"
              )
              .foregroundStyle(entitlement.isSensitive ? StatusTone.attention.tint : .secondary)
            }
            .font(.callout)
          }
        }
        .padding(.vertical, 4)
      }
    }
  }

  private var configuration: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .firstTextBaseline) {
        if let resetOutcome = resetRunner.outcome { ActionOutcomeLine(resetOutcome) }
        Spacer()
        // Destructive and confirmed, because it clears credentials too: a token
        // someone pasted from a dashboard they would have to go back and find again.
        Button("Reset to Defaults", role: .destructive) { isConfirmingReset = true }
          .disabled(resetRunner.isRunning)
      }
      .padding(.horizontal, 4)

      // `id:` forces the form to rebuild after a reset. It loads its values once in
      // `.task`, so without this the fields would keep showing what was just cleared.
      //
      // Not wrapped in a scroll view of its own: it emits sections into THIS page, so a
      // long manifest scrolls with the rest of the page rather than inside a pane.
      // Follows its own namespace, so a reset below shows in it without rebuilding it.
      ServiceFormView(manifest: manifest, settings: model.settings)
    }
    .confirmationDialog(
      "Reset \(manifest.name) to its defaults?",
      isPresented: $isConfirmingReset,
      titleVisibility: .visible
    ) {
      Button("Reset", role: .destructive) { Task { await reset() } }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(
        manifest.fields.contains(where: \.isSecret)
          ? "This clears its settings on this Mac, including any tokens you have "
            + "entered. Nothing is changed on the service's own website."
          : "This clears its settings on this Mac.")
    }
  }

  private func reset() async {
    await resetRunner.perform {
      let cleared: Int
      do {
        cleared = try await model.settings.reset(manifest)
      } catch {
        // The reason goes to the alert center, where the diagnostic report is; the line here
        // says only that it did not happen.
        await model.report(error, while: "reset \(manifest.name)")
        return .failed("The settings could not be cleared. See Alerts for the reason.")
      }
      // Says what happened rather than claiming success either way: "nothing to reset" is a
      // real outcome and the button gives no other feedback.
      return .done(
        cleared == 0
          ? "Nothing was stored, so nothing changed." : "Cleared \(cleared.counted("setting")).")
    }
  }

}
