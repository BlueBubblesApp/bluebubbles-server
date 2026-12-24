//  PairingCodeSheet
//  The QR code a phone scans in place of typing the address and password.
//
//  Shown only behind a button, because the code IS the password: anyone who can see the
//  screen can sign in with it. The password is read when the code appears and the image is
//  dropped when it goes; what the code holds and when there is none is `PairingCode`. Two
//  places show it: Home's sheet, and the card that ends setup. This file names no logger.

import BlueBubblesAppCore
import SwiftUI

struct PairingCodeSheet: View {

  let model: AppModel
  let onDone: () -> Void

  var body: some View {
    SheetScaffold(
      title: "Pair a Phone",
      subtitle: "Scan this from the BlueBubbles app's setup instead of typing the address and "
        + "password.",
      // `.detail`, not `.prompt`: the code and the warning under it are taller than a
      // prompt's height, and the warning is the part that must not be scrolled away.
      confirmTitle: "Done", cancel: .none, size: .detail, confirm: onDone
    ) {
      PairingCodeView(model: model)
        .frame(maxWidth: .infinity)
    }
  }
}

/// The code and the warning that it is the password. Built when it appears and dropped when
/// it goes, so the image never outlives what is showing it.
struct PairingCodeView: View {

  let model: AppModel

  @BuiltOnce private var code: ScreenModel<PairingCode.Content>

  init(model: AppModel) {
    self.model = model
    _code = BuiltOnce(wrappedValue: model.pages.pairingCode())
  }

  /// Pixels per module, and the side the image is drawn at.
  private static let side: CGFloat = 240

  var body: some View {
    content
      // Again when the address moves, so a tunnel republishing while the code is up does not
      // leave a code for an address that is gone.
      .reloads(code, following: model, alsoOn: model.addressToShare)
  }

  @ViewBuilder private var content: some View {
    switch code.state {
    case .loading, .idle:
      ProgressView()
        .frame(width: Self.side, height: Self.side)
    case .failed(let message):
      ErrorLine(message)
    case .loaded(.unavailable(let reason)):
      NoticeCard(
        symbol: "qrcode", title: "No code to show", tone: .attention,
        messages: [reason.explanation])
    case .loaded(.code(let image)):
      // The warning first: a card scrolled only as far as the code has shown the password
      // to whoever is looking before it said so.
      VStack(spacing: SettingsMetrics.cardStackSpacing) {
        NoticeCard(
          symbol: "lock.trianglebadge.exclamationmark", title: "This code is your password",
          tone: .attention,
          messages: [
            "Anyone who scans it can read your messages and send as you. Hide it before "
              + "sharing your screen."
          ])
        Image(decorative: image, scale: 1)
          .interpolation(.none)
          .resizable()
          .frame(width: Self.side, height: Self.side)
          .accessibilityLabel("QR code holding the server address and password")
      }
    }
  }
}
