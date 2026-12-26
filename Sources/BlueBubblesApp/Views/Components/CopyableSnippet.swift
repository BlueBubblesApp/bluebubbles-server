//  CopyableSnippet
//  Several lines someone is going to paste somewhere else: a command, a block of
//  configuration.
//
//  `CopyableValue` is one line and truncates in the middle, which is right for an address and
//  wrong for a block of JSON: a truncated configuration is not a configuration. This is the
//  same control for text that has to be read whole, with the same Copy button, the same
//  tick, and the same door to the pasteboard.
//
//  What it shows may be a secret (a configuration with an access token in it). It draws and
//  copies, and does nothing else with the text.

import BlueBubblesAppCore
import SwiftUI

struct CopyableSnippet: View {

  /// The text, shown and copied exactly as given.
  let text: String
  /// What the Copy button is called, for VoiceOver and the tooltip: "Copy Configuration".
  let copyLabel: String
  let sensitivity: PasteboardSensitivity

  init(
    _ text: String, copyLabel: String = "Copy",
    sensitivity: PasteboardSensitivity = .standard
  ) {
    self.text = text
    self.copyLabel = copyLabel
    self.sensitivity = sensitivity
  }

  @State private var didCopy = false

  var body: some View {
    VStack(alignment: .trailing, spacing: 8) {
      Text(text)
        // Monospaced, because this is pasted into a terminal or a JSON file and the
        // indentation is part of it.
        .font(.system(.callout, design: .monospaced))
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(
          Color.secondary.opacity(0.08),
          in: RoundedRectangle(cornerRadius: SettingsMetrics.fieldCornerRadius))

      Button {
        Pasteboard.copy(text, sensitivity: sensitivity)
        didCopy = true
      } label: {
        // The tick is the only sign a clipboard write happened.
        Label(didCopy ? "Copied" : copyLabel, systemImage: didCopy ? "checkmark" : "doc.on.doc")
      }
      .controlSize(.small)
      .clearsCopiedTick($didCopy)
      // A tick left over another assistant's configuration would claim that one was copied.
      .onChange(of: text) { didCopy = false }
    }
  }
}
