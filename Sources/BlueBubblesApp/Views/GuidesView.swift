//  GuidesView
//  The "how do I…" page in the sidebar.
//
//  Deliberately NOT a browser pointed at the docs site. Every question here is about THIS
//  machine's current state (is the Private API on, which delivery routes are live, what
//  address are clients using) and a static web page cannot answer any of them. So each guide
//  reads live state and tells the user where they actually are before telling them what to do
//  next, and links out only for the parts that genuinely live elsewhere.
//
//  See `docs/agents/architecture.md`.

import BBBuiltIns
import BBPrivateAPI
import BBServiceKit
import BBSettings
import BlueBubblesAppCore
import SwiftUI

/// Everything the page's status says, as the app follows it, so the page reads again when any
/// of it moves: the server starting, the helper attaching or dropping, the Private API switch,
/// push being set up or taken down (the push service restarts on either), the Contacts switch,
/// and the contact table changing as an address book pass finishes.
private struct GuidanceTrigger: Equatable {
  let running: Bool
  let helper: PrivateAPIRuntime.State?
  let privateAPISetting: UInt64
  let push: ServiceHealth?
  let contactsEnabled: Bool
  let contacts: Int
}

struct GuidesView: View {

  let model: AppModel

  /// What the page has read about this Mac; see `GuidanceModel`. The address is not in it:
  /// that is followed on the model, so it moves while the page is open.
  @BuiltOnce private var guidance: GuidanceModel

  init(model: AppModel) {
    self.model = model
    _guidance = BuiltOnce(wrappedValue: model.pages.guidance())
  }

  private var status: GuidanceStatus? { guidance.status }

  private var trigger: GuidanceTrigger {
    GuidanceTrigger(
      running: model.phase.isRunning,
      helper: model.serviceState.privateAPIState,
      privateAPISetting: model.settings.version(of: [Settings.enablePrivateAPI.key]),
      push: model.serviceState.health(BuiltInManifests.ID.push),
      contactsEnabled: IntegrationCatalog.manifest(BuiltInManifests.ID.contacts)
        .map { model.integrations.isEnabled($0) } ?? true,
      contacts: model.tableVersions.contacts)
  }

  var body: some View {
    SettingsPage {
      if !model.phase.isRunning {
        ServerStoppedNotice(
          server: model.serverControl, placement: .card, purpose: "see guidance for this Mac")
      }

      // The same card the last step of setup ends with.
      PairingCard(model: model)
      privateAPIGuide
      notificationsGuide
      troubleshooting
      links
    }
    // Keyed on the phase for the reason `View.reloads` gives (the stopped-server card above
    // carries a Start button, and a read that ran once against no server would leave the
    // page empty for the rest of the visit), and on everything else the status says, which
    // moves while the server runs and the page is open.
    .task(id: trigger) { await guidance.reload() }
  }

  // MARK: - Guides

  private var privateAPIGuide: some View {
    TitledCard("Private API") {
      Text(
        """
        Adds reactions, editing and unsending, typing indicators, and group \
        management. It works by loading a small library inside Messages, which \
        macOS only permits with System Integrity Protection disabled.
        """
      )
      .font(.caption).foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)

      // The state that is genuinely confusing, called out rather than left for the
      // user to infer: the setting is on, so the UI offers the features, and none of
      // them work because nothing is actually injected.
      if let status, status.privateAPI, !status.helperConnected {
        Text(
          """
          Enabled but not connected. Messages needs to be restarted by the server \
          so the helper can load; check the Permissions page for SIP status \
          first, since the helper cannot load at all while SIP is on.
          """
        )
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
      }

      Button("Open Permissions") { model.navigate(to: .settings(.permissions)) }
        .controlSize(.small)
    } trailing: {
      if let status {
        Tag(
          status.helperConnected
            ? "connected"
            : status.privateAPI ? "enabled, not connected" : "off")
      }
    }
  }

  private var notificationsGuide: some View {
    TitledCard(FirebaseRole.notifications.title) {
      Text(FirebaseRole.summary)
        .font(.caption).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      Button("Open Firebase") { model.navigate(to: .page(.firebase)) }
        .controlSize(.small)
    } trailing: {
      if let status { Tag(status.pushConfigured ? "set up" : "not set up") }
    }
  }

  private var troubleshooting: some View {
    TitledCard("If something is not working") {
      guidance(
        "Messages show phone numbers instead of names",
        "Contacts access is missing, or the address book has not been indexed yet.",
        detail: status.map {
          GuidanceStatus.contactsDetail(for: $0.contactsIndexed, enabled: $0.contactsEnabled)
        }
      ) { model.navigate(to: .page(.contacts)) }

      guidance(
        "A client cannot reach the server",
        "Check the address above matches what the client has, and that the "
          + "connection method on Home is connected."
      ) { model.navigate(to: .page(.home)) }

      guidance(
        "A client suddenly stopped connecting",
        "Repeated failed logins block an address automatically. Blocks expire on "
          + "their own, and can be lifted immediately."
      ) { model.navigate(to: .settings(.security)) }

      // Opens the drawer this sentence describes, not the Logs page, so the words and the
      // button name the same place.
      guidance(
        "Something failed and I want the details",
        "Notifications carry a diagnostic report with secrets redacted, so it is safe "
          + "to paste into an issue. The raw log is on the Logs page."
      ) { model.alerts.isDrawerPresented = true }
    }
  }

  private var links: some View {
    TitledCard("Documentation") {
      // The genuinely external things: client downloads and the written guides.
      Link("BlueBubbles documentation", destination: URL(string: "https://docs.bluebubbles.app")!)
      Link("Download a client", destination: URL(string: "https://bluebubbles.app/downloads")!)
      Text("Opens in your browser.")
        .font(.caption).foregroundStyle(.secondary)
    }
  }

  // MARK: - Pieces

  @ViewBuilder
  private func guidance(
    _ title: String,
    _ body: String,
    detail: String? = nil,
    action: @escaping () -> Void
  ) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      HStack {
        Text(title).font(.subheadline.weight(.medium))
        Spacer()
        Button("Go") { action() }.controlSize(.small)
      }
      Text(body).font(.caption).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      if let detail {
        Text(detail).font(.caption2).foregroundStyle(.tertiary)
      }
    }
  }
}
