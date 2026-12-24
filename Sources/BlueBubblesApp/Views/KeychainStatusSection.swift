//  KeychainStatusSection
//  Which keychain holds the server's secrets, on the Security tab.
//
//  On Security rather than Permissions: Permissions is this Mac's grants to the app, and
//  draws without a server; this is where the password and keys the settings above it store
//  actually live, and it is answered by the server's own store. The words and the rule that
//  an unresolved answer never reads as the data protection keychain are
//  `KeychainStatusSummary`'s.
//
//  Read once and not followed: the answer is fixed for the life of the process, and the
//  first read is the probe that resolves it.
//
//  See `Sources/BlueBubblesApp/AGENTS.md`.

import BBSettings
import BlueBubblesAppCore
import SwiftUI

struct KeychainStatusSection: View {

  let model: AppModel

  @BuiltOnce private var location: ScreenModel<SecretStorageLocation>

  init(model: AppModel) {
    self.model = model
    _location = BuiltOnce(wrappedValue: model.pages.keychainStatus())
  }

  var body: some View {
    let notice = KeychainStatusSummary.notice(for: location.state)
    SettingsSection("Secret storage", subtitle: "Where the password and keys are kept.") {
      VStack(alignment: .leading, spacing: 10) {
        NoticeBody(
          symbol: notice.symbol, title: notice.title, tone: notice.tone,
          messages: notice.messages
        )
        // The headline and its explanation are one statement, so one stop.
        .accessibilityElement(children: .combine)

        switch location.state {
        case .failed:
          // A probe that failed keeps nothing, so asking again runs it again.
          Button("Check Again") { Task { await location.reload() } }
            .disabled(location.isReading)
        case .loading, .idle, .loaded:
          // Checking says so in the notice above, and a resolved answer is kept for the
          // life of the process: there is nothing to ask again.
          EmptyView()
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.vertical, SettingsMetrics.rowSpacing / 2)
    }
    .reloads(location, following: model)
  }
}
