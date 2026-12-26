//  MCPConnectGuide
//  A new access token, shown the one time it can be, and the steps that connect an assistant
//  with it, followed by whether the assistant has connected and, if not, why.
//
//  The same panel on the MCP Server page's sheet and on setup's step, so both hand over a
//  token the same way. The token is a `CopyableValue`; each step's configuration is a
//  `CopyableSnippet` with the token and this Mac's own address already in it
//  (`MCPClientSnippets`). Which steps, which buttons and what the status says are decided
//  off the view (`MCPConnectSteps`, `MCPConnectStatus`, `MCPRefusalHint`); what the panel reads
//  and does is `MCPConnectGuideModel`'s.
//
//  Followed, never polled: the status moves when the token table does (`MCPClientsModel`'s
//  version), the switch when its setting does, a refusal when the endpoint reports one, and
//  the Claude Desktop button when an app launches or quits. Nothing here writes the token
//  anywhere but the screen and, on a click, the pasteboard.

import BlueBubblesAppCore
import SwiftUI

struct MCPConnectGuide: View {

  @Bindable var creation: MCPTokenCreation
  /// The token table's version and the endpoint's newest refusal.
  let clients: MCPClientsModel
  /// For the Allow Claude Desktop switch's version.
  let settings: SettingsModel
  /// The port the HTTP listener is on, for the address in the configuration. Nil with no
  /// server, when there is no address to write.
  let port: Int?

  @BuiltOnce private var guide: MCPConnectGuideModel
  /// The switch's position while its write is in flight; see `OptimisticWrite`.
  @State private var pendingStdioBridge: OptimisticPending<Bool>?

  init(
    creation: MCPTokenCreation, pages: PageModels, clients: MCPClientsModel,
    settings: SettingsModel, port: Int?
  ) {
    self.creation = creation
    self.clients = clients
    self.settings = settings
    self.port = port
    _guide = BuiltOnce(wrappedValue: pages.mcpConnectGuide())
  }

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

        LabeledContent("Token") { CopyableValue(minted.token, sensitivity: .secret) }

        Divider()

        // A menu, not segments: five assistants do not fit a sheet's width as segments, and
        // the overflow widened the whole panel past both edges of the sheet.
        Picker("Assistant", selection: $creation.assistant) {
          ForEach(MCPAssistant.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.menu)
        .fixedSize()

        if let port {
          ForEach(
            MCPConnectSteps.steps(
              for: creation.assistant, port: port, token: minted.token,
              grants: minted.client.grants, host: guide.host)
          ) { step in
            stepView(step)
          }
          Text(MCPConnectSteps.note(for: creation.assistant))
            .font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          if let outcome = guide.runner.outcome { ActionOutcomeLine(outcome) }
          Divider()
          connection(clientID: minted.client.id, mintedAt: minted.client.createdAt)
        } else {
          SectionEmptyText("Nothing to configure until the server is running.")
        }
      }
      .task(id: clients.version) { await guide.readClient(id: minted.client.id) }
      .task(id: settings.version(of: [MCPConnectGuideModel.stdioBridgeKey])) {
        await guide.readStdioBridge()
      }
      .task { await guide.followClaudeDesktop() }
    }
  }

  // MARK: - Steps

  private func stepView(_ step: MCPConnectStep) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("\(step.number). \(step.instruction)")
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
      if let snippet = step.snippet {
        CopyableSnippet(snippet.text, copyLabel: snippet.copyLabel, sensitivity: .secret)
      }
      if !step.controls.isEmpty {
        // Trailing, under the snippet's own Copy button, so a step's buttons line up on one
        // edge instead of starting at the left under a copy button on the right.
        HStack(spacing: 10) {
          ForEach(step.controls) { control($0) }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
      }
    }
  }

  @ViewBuilder
  private func control(_ control: MCPConnectStep.Control) -> some View {
    switch control {
    case .allowClaudeDesktop:
      Toggle(
        control.title,
        isOn: .optimistic(
          guide.isStdioBridgeAllowed ?? false, pending: $pendingStdioBridge
        ) { allowed in
          await guide.setStdioBridge(allowed)
        }
      )
      .toggleStyle(.switch)
      .disabled(guide.isStdioBridgeAllowed == nil)
    case .openTerminal, .revealFile, .openFolder, .openClaudeDesktop, .restartClaudeDesktop:
      Button(control.title) { Task { await guide.perform(control) } }
        .controlSize(.small)
        .disabled(guide.runner.isRunning)
    }
  }

  // MARK: - Connection

  @ViewBuilder
  private func connection(clientID: Int64, mintedAt: Date) -> some View {
    let status = guide.status
    HStack(spacing: 8) {
      switch status {
      case .waiting: ProgressView().controlSize(.small)
      case .connected:
        Image(systemName: status.tone.symbol)
          .foregroundStyle(status.tone.tint)
          .accessibilityHidden(true)
      }
      Text(status.sentence(for: creation.assistant))
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }
    .accessibilityElement(children: .combine)

    if let problem = guide.readProblem {
      ErrorLine(problem)
    }

    if let refusal = MCPRefusalHint.relevant(
      clients.lastRefusal, clientID: clientID, mintedAt: mintedAt, status: status,
      isStdioBridgeAllowed: guide.isStdioBridgeAllowed == true)
    {
      NoticeBody(
        symbol: "exclamationmark.triangle.fill",
        title: MCPRefusalHint.title,
        tone: MCPRefusalHint.tone,
        messages: [MCPRefusalHint.sentence(for: refusal.reason, assistant: creation.assistant)])
    }
  }
}
