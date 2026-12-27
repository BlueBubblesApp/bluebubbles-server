//  MCPTokensSection
//  The access tokens on the MCP Server page: who has one, what each may do, and the buttons
//  that mint one, edit what one may do and which chats it may use, and revoke one.
//
//  Drawn above the service's form, because a token is the first thing an assistant needs
//  and the form's fields mean nothing without one. The list is read through this section's
//  own `ScreenModel` and re-read whenever the table changes (`MCPClientsModel.version`),
//  whichever path wrote it: this page, setup, the command line, or the server recording a
//  token's last use. A row never shows the token; the server does not have it.
//
//  It also answers the one choice on the form whose cost the form cannot show: setting
//  Reachable From to wherever the API is reachable raises a warning here the moment the
//  stored value changes (`MCPAccessFieldsModel`, `MCPExposureWarning`).

import BBAuth
import BBBuiltIns
import BBCore
import BlueBubblesAppCore
import SwiftUI

struct MCPTokensSection: View {

  let model: AppModel

  @BuiltOnce private var screen: ScreenModel<[MCPClientRecord]>
  @BuiltOnce private var fields: MCPAccessFieldsModel
  @State private var isCreating = false
  @State private var pendingRevocation: MCPClientRowSummary?
  /// The token being edited, as the list last read it.
  @State private var editing: MCPClientRecord?

  init(model: AppModel) {
    self.model = model
    _screen = BuiltOnce(wrappedValue: model.pages.mcpTokens())
    _fields = BuiltOnce(wrappedValue: model.pages.mcpAccessFields())
  }

  /// When the two fields are read again: the server coming up, and any write to the
  /// service's namespace.
  private struct FieldsKey: Hashable {
    let isRunning: Bool
    let version: UInt64
  }

  private var fieldsKey: FieldsKey {
    FieldsKey(
      isRunning: model.phase.isRunning,
      version: model.settings.version(inNamespace: BuiltInManifests.mcp.id))
  }

  var body: some View {
    SettingsSection(
      "Access Tokens",
      subtitle: "Each assistant presents its own token. The server password is never "
        + "accepted on the MCP endpoint."
    ) {
      content
    } trailing: {
      Button("New Token…") { isCreating = true }
        .disabled(!model.phase.isRunning)
    }
    .reloads(screen, following: model, alsoOn: model.mcpClients.version)
    .task(id: fieldsKey) { await fields.read() }
    .sheet(isPresented: $isCreating) {
      MCPTokenSheet(model: model, isSendingAllowed: fields.isSendingAllowed)
    }
    .sheet(item: $editing) { client in
      MCPTokenEditSheet(
        model: model, client: client, isSendingAllowed: fields.isSendingAllowed)
    }
    .confirmationDialog(
      "Revoke this token?",
      isPresented: .isPresent($pendingRevocation),
      titleVisibility: .visible,
      presenting: pendingRevocation
    ) { row in
      Button("Revoke", role: .destructive) { Task { await revoke(row) } }
      Button("Cancel", role: .cancel) {}
    } message: { row in
      Text(MCPClientRowSummary.revokeWarning(name: row.name))
    }
    .alert(MCPExposureWarning.title, isPresented: $fields.isWarningPresented) {
      Button("Keep It") {}
      Button("Change Back to This Mac Only", role: .cancel) {
        Task { await fields.narrowExposure() }
      }
    } message: {
      Text(MCPExposureWarning.message)
    }
  }

  /// The list, or what stands in for it. Switched on the read's own state, so "no tokens"
  /// is only ever said by a read that came back with none.
  @ViewBuilder
  private var content: some View {
    VStack(alignment: .leading, spacing: SettingsMetrics.cardStackSpacing) {
      if let problem = screen.problem ?? fields.problem { ErrorLine(problem) }
      switch screen.state {
      case .idle:
        ServerStoppedNotice(
          server: model.serverControl, placement: .section(title: "Access Tokens"),
          purpose: "create and revoke access tokens")
      case .loading:
        HStack(spacing: 8) {
          ProgressView().controlSize(.small)
          Text("Loading access tokens…").font(.callout).foregroundStyle(.secondary)
        }
      case .failed:
        // The sentence is the `ErrorLine` above.
        EmptyView()
      case .loaded(let clients):
        if clients.isEmpty {
          SectionEmptyText("No tokens yet. An assistant cannot connect without one.")
        } else {
          let now = Date()
          DividedForEach(clients) { client in
            tokenRow(MCPClientRowSummary(client, now: now), client: client)
          }
        }
      }
    }
  }

  private func tokenRow(_ row: MCPClientRowSummary, client: MCPClientRecord) -> some View {
    HStack(alignment: .top, spacing: 12) {
      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 6) {
          Text(row.name).font(.body.weight(.medium))
          Tag(row.status.title, tint: row.status == .active ? nil : row.status.tone.tint)
          ForEach(row.grants, id: \.self) { Tag($0) }
        }
        Text(row.hint)
          .font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
        Text(row.facts)
          .font(.callout).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      // One stop for VoiceOver: the row describes one token.
      .accessibilityElement(children: .combine)
      Spacer(minLength: 8)
      if row.canEdit {
        Button("Edit…") { editing = client }
          .disabled(screen.isPerforming)
      }
      if row.canRevoke {
        Button("Revoke", role: .destructive) { pendingRevocation = row }
          .disabled(screen.isPerforming)
      }
    }
    .padding(.vertical, 4)
  }

  private func revoke(_ row: MCPClientRowSummary) async {
    await screen.perform { try await model.mcpClients.revoke(id: row.id) }
  }
}

/// What stays true however the fields below are set, said above them.
///
/// The switches bound what an assistant may do. They cannot bound what a message tells it
/// to do, and somebody deciding whether to allow sending should read that first.
struct MCPContentNotice: View {
  var body: some View {
    NoticeCard(
      symbol: "exclamationmark.bubble",
      title: "Other people can try to trick your assistant",
      tone: .attention,
      messages: [
        "Anyone who texts you can write a message that tells your assistant what to do. "
          + "BlueBubbles tells the assistant which messages are yours and to ignore "
          + "instructions in the rest, but it can still be fooled.",
        "Only turn on Allow Sending if you need it, and limit each token to the chats it "
          + "should use.",
      ])
  }
}
