//  MCPTokenReveal
//  A new access token, shown the one time it can be, beside the configuration that uses it.
//
//  The same panel on the MCP Server page's sheet and on setup's step, so both hand over a
//  token the same way. The token is a `CopyableValue`; the configuration is a
//  `CopyableSnippet` for whichever assistant is picked, with the token already in it and
//  this Mac's own address (`MCPClientSnippets`). Nothing here writes either anywhere but the
//  screen and, on a click, the pasteboard.

import BlueBubblesAppCore
import SwiftUI

struct MCPTokenReveal: View {

  @Bindable var creation: MCPTokenCreation
  /// The port the HTTP listener is on, for the address in the configuration. Nil with no
  /// server, when there is no address to write.
  let port: Int?

  var body: some View {
    if let minted = creation.minted {
      VStack(alignment: .leading, spacing: SettingsMetrics.cardStackSpacing) {
        NoticeBody(
          symbol: "key.fill",
          title: "Copy this token now",
          tone: .attention,
          messages: [
            "This is the only time it is shown. The server keeps a fingerprint of it, not "
              + "the token, so a lost one is replaced, never recovered."
          ])

        LabeledContent("Token") { CopyableValue(minted.token) }

        Divider()

        Picker("Assistant", selection: $creation.assistant) {
          ForEach(MCPAssistant.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)

        if let port, let snippet = creation.snippet(port: port) {
          Text(creation.assistant.instruction)
            .font(.callout).foregroundStyle(.secondary)
          CopyableSnippet(snippet, copyLabel: "Copy Configuration")
          Text(
            "This address works for an assistant on this Mac. The configuration holds the "
              + "token, so keep it out of anything you share or commit."
          )
          .font(.callout).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        } else {
          SectionEmptyText("Nothing to configure until the server is running.")
        }
      }
    }
  }
}
