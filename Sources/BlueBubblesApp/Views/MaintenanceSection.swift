//  MaintenanceSection
//  Restarting, the converted-attachment cache, and erasing this installation.
//
//  Restart Server stops every service and starts them again in this process, which is what a
//  wedged service needs; Relaunch quits and reopens the app, which is what a grant that only
//  applies at launch needs. The cache is `AttachmentCacheModel`. Reset erases what
//  `InstallationReset` names and relaunches into first-launch setup, behind a confirmation
//  that says what goes and what stays.

import BlueBubblesAppCore
import SwiftUI

struct MaintenanceSection: View {

  let model: AppModel

  @BuiltOnce private var cache: AttachmentCacheModel
  @State private var isConfirmingReset = false

  init(model: AppModel) {
    self.model = model
    _cache = BuiltOnce(wrappedValue: model.pages.attachmentCache())
  }

  private var isRunning: Bool { model.phase.isRunning }
  private var cacheScreen: ScreenModel<AttachmentCacheModel.Usage> { cache.screen }

  var body: some View {
    SettingsSection(
      "Maintenance",
      subtitle: "Restarting, cached conversions, and starting again from nothing."
    ) {
      SettingsRow(
        title: "Restart the server",
        help: "Stops every service and starts them again without quitting the app. Clients "
          + "reconnect on their own."
      ) {
        Button("Restart Server") { Task { await model.restart() } }
          .disabled(!isRunning)
      }
      SettingsDivider()
      SettingsRow(
        title: "Relaunch BlueBubbles",
        help: "Quits and reopens the app, for a permission that only takes effect at launch."
      ) {
        Button("Relaunch") { Task { await model.relaunch() } }
          .disabled(model.phase.isBusy)
      }
      SettingsDivider()
      SettingsRow(
        title: "Converted attachments",
        help: cacheHelp
      ) {
        Button("Clear") { Task { await cache.clear() } }
          .disabled(!canClear)
      }
      cacheOutcome
      SettingsDivider()
      SettingsRow(
        title: "Reset BlueBubbles",
        help: "Erases every setting, password, device, webhook and token, then relaunches "
          + "into setup."
      ) {
        Button("Reset…", role: .destructive) { isConfirmingReset = true }
          .disabled(model.phase.isBusy)
      }
    }
    .reloads(cache.screen, following: model)
    .confirmationDialog(
      "Erase everything and start over?", isPresented: $isConfirmingReset,
      titleVisibility: .visible
    ) {
      Button("Erase and Relaunch", role: .destructive) {
        Task { await model.resetInstallation() }
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(
        "Every setting is erased, with the server password, the connection method, push "
          + "credentials, registered devices, webhooks, access tokens, the search index and "
          + "contacts clients uploaded. Phones paired with this server will need setting up "
          + "again.\n\nYour messages, your address book and the log are not touched. Export "
          + "first, above, if you may want any of it back. This cannot be undone.")
    }
  }

  /// What the last clear did, or why the size could not be read; nothing before either.
  @ViewBuilder private var cacheOutcome: some View {
    if let status = cache.status {
      ActionOutcomeLine(status)
    } else if let problem = cacheScreen.problem {
      ErrorLine(problem)
    } else {
      EmptyView()
    }
  }

  /// Nothing to clear with no server, while a clear runs, or once the cache is empty.
  private var canClear: Bool {
    isRunning && !cache.screen.isPerforming && cache.screen.state.value?.files != 0
  }

  /// The cache's size in the row's help, so the button is not the only way to learn it.
  private var cacheHelp: String {
    let base =
      "Copies of photos and voice notes converted for clients that cannot open the "
      + "originals. Rebuilt on demand, and kept under 2 GB on their own."
    switch cacheScreen.state {
    case .loaded(let usage): return base + " Now: \(usage.summary)."
    // Nothing said about the size until it has been read: "Empty" over a read still running
    // would be a guess.
    case .loading, .idle, .failed: return base
    }
  }
}
