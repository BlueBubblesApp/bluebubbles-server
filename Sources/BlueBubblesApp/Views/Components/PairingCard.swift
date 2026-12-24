//  PairingCard
//  How to connect the BlueBubbles app: the address, and the QR code behind a button.
//
//  One card, drawn by the last step of setup and by Guides, so the two places that answer
//  "how do I connect my phone" give the same answer: an address alone sent a phone user to
//  type a URL that the QR code would have filled in. The code is behind a button because it
//  holds the password; see `PairingCodeView`.

import SwiftUI

struct PairingCard: View {
  let model: AppModel

  @State private var isShowingCode = false

  var body: some View {
    TitledCard("Connect the BlueBubbles app") {
      Text(
        "In the app's setup, scan the QR code, or enter this address with your server "
          + "password."
      )
      .font(.callout)
      .fixedSize(horizontal: false, vertical: true)
      ServerAddressRow(shared: model.shareableAddress)
      if isShowingCode {
        PairingCodeView(model: model)
          .frame(maxWidth: .infinity)
        Button("Hide QR Code") { isShowingCode = false }
      } else {
        Button("Show QR Code") { isShowingCode = true }
          .disabled(model.addressToShare.isEmpty)
      }
    }
  }
}
