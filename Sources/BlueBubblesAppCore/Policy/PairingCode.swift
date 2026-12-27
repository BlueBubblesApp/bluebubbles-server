//  PairingCode
//  The QR code a phone scans in place of typing the server address and password.
//
//  The payload is the JSON array `[password, address]`, in that order, because that is what
//  the BlueBubbles app's scanner decodes: a list of at least two strings, the first taken as
//  the password and the second as the address. Nothing else goes in. The phone fetches its
//  Firebase configuration from the server after it has signed in, so the code carries no
//  project details, and a longer array would be a format of our own that the scanner ignores.
//
//  The code IS the password, readable by any camera pointed at the screen, so it is drawn only
//  when somebody asks for it and is built from the stored password at that moment, never
//  held. This file names no logger, and nothing here keeps the payload once the image exists.
//
//  With `auth_mode` set to `token` the server refuses a password, so a code would sign nobody
//  in: there is no code then, and the reason says so.

import BBCore
import BBSettings
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

package enum PairingCode {

  /// Why there is no code to draw, in words for the sheet.
  package enum Unavailable: Equatable, Sendable {
    /// The server accepts only access tokens, which a phone pairs through enrollment.
    case passwordsRefused
    /// No password is stored, so there is nothing a phone could sign in with.
    case noPassword
    /// Nothing is serving the address clients are given yet.
    case noAddress

    package var explanation: String {
      switch self {
      case .passwordsRefused:
        "This server accepts access tokens only, so a code holding the password would not "
          + "sign a phone in. Pair the phone with an access token instead."
      case .noPassword:
        "Set a server password first. The code carries it, and a phone cannot sign in "
          + "without one."
      case .noAddress:
        "There is no address to hand a phone yet. Start the server, and wait for the "
          + "connection method to publish its address."
      }
    }
  }

  /// Whether a code can be drawn, decided before the password is read, so a server that
  /// would refuse it is never asked for it.
  package static func unavailable(authMode: AuthMode, address: String) -> Unavailable? {
    if authMode == .token { return .passwordsRefused }
    if address.trimmingCharacters(in: .whitespaces).isEmpty { return .noAddress }
    return nil
  }

  /// What the sheet draws: the code, or why there is none.
  package enum Content: Sendable {
    case code(CGImage)
    case unavailable(Unavailable)
  }

  /// Decides, then reads the password only if a code could use it, and builds the image.
  /// The password is a door rather than a value so a server that refuses passwords, or has
  /// no address to give, is never asked for one. It runs on the caller's actor, so the door
  /// can be the main actor's settings model.
  package static func content(
    authMode: AuthMode, address: String,
    password: () async throws -> SecureString?,
    isolation _: isolated (any Actor)? = #isolation
  ) async throws -> Content {
    if let reason = unavailable(authMode: authMode, address: address) {
      return .unavailable(reason)
    }
    guard let secret = try await password(), !secret.isEmpty else {
      return .unavailable(.noPassword)
    }
    guard let image = image(encoding: try payload(password: secret, address: address)) else {
      throw CodeNotDrawn()
    }
    return .code(image)
  }

  /// CoreImage returned no image for a payload it accepted. Not expected for a payload of
  /// this size; said rather than drawn as an empty square.
  package struct CodeNotDrawn: BBError {
    package var code: String { "app.pairing_code_not_drawn" }
    package var domain: Subsystem { .app }
    package var title: String { "The QR code could not be drawn" }
    package var body: String {
      "The QR code could not be drawn. Enter the server address and password in the app instead."
    }
  }

  /// The bytes the code encodes. Slashes are written plainly, as the reference wrote them,
  /// although the scanner's JSON decoder would read either form.
  package static func payload(password: SecureString, address: String) throws -> Data {
    try JSONSerialization.data(
      withJSONObject: [password.unsafeStringValue(), address], options: [.withoutEscapingSlashes])
  }

  /// The code as an image whose modules are `moduleSize` pixels square, with the quiet zone
  /// the generator adds. Medium error correction: the payload is short, and a code on a
  /// screen is scanned whole.
  package static func image(encoding payload: Data, moduleSize: CGFloat = 8) -> CGImage? {
    let filter = CIFilter.qrCodeGenerator()
    filter.message = payload
    filter.correctionLevel = "M"
    guard let output = filter.outputImage else { return nil }
    let scaled = output.transformed(by: CGAffineTransform(scaleX: moduleSize, y: moduleSize))
    return CIContext().createCGImage(scaled, from: scaled.extent)
  }
}
