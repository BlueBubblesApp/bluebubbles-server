//  HomeConnectionSummary
//  How clients reach this server, in Home's header.
//
//  On Home rather than only on Guides because it is the answer to the question people open
//  this app to ask. The Guides page and a read-only settings row are not where someone looks
//  after starting the server. And in the header rather than a card further down, because
//  "is it up, and what do I type" is one question.
//
//  Reads nothing itself. The method is `IntegrationsModel`'s, and the address and port are
//  the model's followed `clientAddress`, so the block moves when a tunnel republishes while
//  the page is open, the same moment every other place showing the address moves.
//
//  The pairing code is behind a button and in a sheet, because it holds the password; see
//  `PairingCodeSheet`. Whether the address warrants a warning is `AddressExposure`.

import BBServiceKit
import BlueBubblesAppCore
import SwiftUI

struct HomeConnectionSummary: View {

  let model: AppModel

  @State private var isShowingCode = false

  /// The method's own name, from its manifest: "Cloudflare Tunnel", "Local Network". Falls
  /// back to the raw identifier, which is the honest answer for a method this build does not
  /// have installed, and to `-` with no server.
  private var method: String {
    guard let selected = model.integrations.selectedConnectionMethod else { return "-" }
    return IntegrationCatalog.manifest(selected)?.name ?? selected.rawValue
  }

  var body: some View {
    VStack(alignment: .leading, spacing: SettingsMetrics.cardStackSpacing) {
      HStack(spacing: 8) {
        Label("Connection", systemImage: "network").font(.headline)
        // The method as a tag: a fixed piece of vocabulary rather than a sentence, and the
        // context that makes the address below make sense.
        Tag(method)
        Spacer(minLength: 8)
        // Straight to the tab that owns the method picker, not to Settings' first tab.
        Button("Change") { model.navigate(to: .settings(.connection)) }
          .controlSize(.small)
      }

      // A grid, so the three values start on one line down the block whatever the length
      // of their labels.
      Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 8) {
        GridRow {
          label("Server URL")
          ServerAddressRow(shared: model.shareableAddress, label: nil)
        }
        GridRow {
          label("Local port")
          Text(model.serviceState.clientAddress.port.map(String.init) ?? "-")
            .font(.system(.body, design: .monospaced))
        }
        GridRow {
          label("Computer ID")
          CopyableValue(HomeDashboard.computerIdentifier)
        }
      }

      if let warning = AddressExposure.of(model.addressToShare).warning {
        Label(warning, systemImage: "exclamationmark.triangle")
          .font(.caption)
          .foregroundStyle(StatusTone.attention.tint)
          .fixedSize(horizontal: false, vertical: true)
      }

      // The reachability note replaces this sentence rather than sitting beside it: with
      // nothing listening, "the URL to enter" is an instruction to type a dead address.
      if model.apiReachability.note == nil {
        Text("This is the URL to enter in the BlueBubbles app, with your server password.")
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        Button("Show QR Code") { isShowingCode = true }
          .disabled(model.addressToShare.isEmpty)
      }
    }
    .sheet(isPresented: $isShowingCode) {
      PairingCodeSheet(model: model, onDone: { isShowingCode = false })
    }
  }

  private func label(_ text: String) -> some View {
    Text(text).foregroundStyle(.secondary).gridColumnAlignment(.leading)
  }
}
