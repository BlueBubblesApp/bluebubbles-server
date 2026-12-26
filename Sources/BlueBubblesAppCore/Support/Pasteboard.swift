//  Pasteboard
//  The one door to the general pasteboard.
//
//  Four places wrote `clearContents()` then `setString(_:forType:)` by hand (the copyable
//  value, the menu bar's address, the log viewer, a diagnostic report). Both halves are
//  needed: `setString` without the clear APPENDS a representation to whatever another app
//  put there, and the paste that follows can pick the other app's. One function, so no copy
//  forgets the clear. `SharedComponentPolicyTests` refuses `NSPasteboard` anywhere else.

import AppKit

/// Whether a copied value is ordinary text or a credential that clipboard history managers
/// should ignore (`org.nspasteboard.ConcealedType` + `org.nspasteboard.TransientType`).
package enum PasteboardSensitivity: Sendable {
  case standard
  case secret
}

package enum Pasteboard {
  private static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
  private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

  /// Replaces the general pasteboard's contents with `text`.
  ///
  /// Copying an empty string looks like it worked and pastes nothing, so a caller with
  /// nothing to copy disables its control rather than calling this; see `CopyableValue`.
  @MainActor
  package static func copy(_ text: String, sensitivity: PasteboardSensitivity = .standard) {
    let board = NSPasteboard.general
    board.clearContents()
    if sensitivity == .secret {
      board.declareTypes([.string, concealedType, transientType], owner: nil)
      board.setData(Data(), forType: concealedType)
      board.setData(Data(), forType: transientType)
    }
    board.setString(text, forType: .string)
  }

  /// Replaces the general pasteboard's contents with a secret, tagged concealed and transient
  /// so clipboard managers do not record it in plaintext history.
  @MainActor
  package static func copySecret(_ text: String) {
    copy(text, sensitivity: .secret)
  }
}
